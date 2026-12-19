# Request header/query limits and max_in_flight bypass for built-in routes

# --- defaults and validation ---
app_lim = Application$new(content_type = "text/plain")
priv_lim = app_lim$.__enclos_env__$private
expect_equal(priv_lim$max_headers, 100L)
expect_equal(priv_lim$max_header_bytes, 16384L)
expect_equal(priv_lim$max_query_params, 256L)
expect_equal(priv_lim$max_query_bytes, 8192L)
expect_error(Application$new(max_headers = -1L))
expect_error(Application$new(max_header_bytes = -1L))
expect_error(Application$new(max_query_params = -1L))
expect_error(Application$new(max_query_bytes = -1L))
expect_error(Application$new(max_headers = "10"))
app_dis = Application$new(content_type = "text/plain",
                          max_headers = NULL, max_header_bytes = NULL,
                          max_query_params = NULL, max_query_bytes = NULL)
priv_dis = app_dis$.__enclos_env__$private
expect_null(priv_dis$max_headers)
expect_null(priv_dis$max_header_bytes)
expect_null(priv_dis$max_query_params)
expect_null(priv_dis$max_query_bytes)

# --- C++ limit checker ---
req_lim = list(
  uri = "/x?a=1&b=2",
  headers = c(Host = "h", `X-Test` = "123")
)
expect_equal(Ciro:::cpp_check_request_limits(req_lim, -1L, -1L, -1L, -1L), 0L)
expect_equal(Ciro:::cpp_check_request_limits(req_lim, 2L, -1L, -1L, -1L), 0L)
expect_equal(Ciro:::cpp_check_request_limits(req_lim, 1L, -1L, -1L, -1L), 1L)
# bytes: Host(4)+X-Test(6)+h(1)+123(3) = 14
expect_equal(Ciro:::cpp_check_request_limits(req_lim, -1L, 14L, -1L, -1L), 0L)
expect_equal(Ciro:::cpp_check_request_limits(req_lim, -1L, 13L, -1L, -1L), 1L)
# query a=1&b=2 => 7 bytes, 2 params
expect_equal(Ciro:::cpp_check_request_limits(req_lim, -1L, -1L, 2L, 7L), 0L)
expect_equal(Ciro:::cpp_check_request_limits(req_lim, -1L, -1L, 1L, 7L), 2L)
expect_equal(Ciro:::cpp_check_request_limits(req_lim, -1L, -1L, 2L, 6L), 2L)
expect_equal(Ciro:::cpp_check_request_limits(req_lim, -1L, -1L, 0L, -1L), 2L)
expect_equal(Ciro:::cpp_check_request_limits(list(uri = "/noquery", headers = character()), -1L, -1L, 0L, 0L), 0L)
expect_equal(Ciro:::cpp_check_request_limits(list(uri = "/x?", headers = NULL), 0L, 0L, 0L, 0L), 0L)
expect_equal(Ciro:::cpp_check_request_limits(list(uri = NA_character_, headers = NULL), 0L, 0L, 0L, 0L), 0L)

# --- /health, /ready and /metrics bypass max_in_flight ---
app_bp = Application$new(content_type = "text/plain", executor = "mizu",
                         n_workers = 1L, max_in_flight = 1L)
app_bp$logger$set_log_level("off")
Ciro:::.serve_add_builtin_route(app_bp, "/health", "ok")
Ciro:::.serve_add_builtin_route(app_bp, "/ready", "ready")
app_bp$add_metrics("/metrics", format = "json")
app_bp$add_get("/slow", function(.req, .res) {
  Sys.sleep(0.3)
  .res$set_body("slow")
}, async = TRUE, timeout = 2)

task_bp = app_bp$request("GET", "/slow")
expect_true(inherits(task_bp, "CiroTask"))
expect_equal(as.integer(app_bp$metrics()$in_flight), 1L)

r_h = app_bp$request("GET", "/health")
expect_equal(r_h$status_code, 200L)
expect_equal(as.character(r_h$body), "ok")
r_r = app_bp$request("GET", "/ready")
expect_equal(r_r$status_code, 200L)
expect_equal(as.character(r_r$body), "ready")
r_m = app_bp$request("GET", "/metrics")
expect_equal(r_m$status_code, 200L)
m_bp = yyjsonr::read_json_raw(r_m$body)
expect_equal(as.integer(m_bp$in_flight), 1L)
expect_equal(as.integer(m_bp$rejected_503), 0L)

# a regular async request is still rejected while the slot is occupied
r_busy = app_bp$request("GET", "/slow")
expect_equal(r_busy$status_code, 503L)
expect_equal(as.integer(app_bp$metrics()$rejected_503), 1L)
rs_bp = app_bp$process_task(task_bp)
expect_equal(rs_bp$status_code, 200L)
expect_equal(app_bp$metrics()$in_flight, 0L)
app_bp$stop_workers()

# --- HTTP edge enforcement (431 headers, 414 query) ---
if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  run_limits_http = function() {
    port = 12963L
    app = Application$new(content_type = "text/plain",
                          max_headers = 4L, max_header_bytes = 1024L,
                          max_query_params = 2L, max_query_bytes = 20L)
    app$logger$set_log_level("off")
    app$add_get("/ok", function(request, response) {
      response$set_body("ok")
    }, async = FALSE)
    app$add_get("/stream", function(request, response) {
      response$set_stream(function(stream) {
        stream$send("data: x\n\n")
        stream$close()
      })
    }, stream = TRUE)
    proc = BackendNanonext$new()$start(
      app, port = port, host = "127.0.0.1",
      background = TRUE, shutdown_timeout = 5
    )
    on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
    base = sprintf("http://127.0.0.1:%d", port)
    deadline = Sys.time() + 25
    ready = FALSE
    while (Sys.time() < deadline) {
      res = tryCatch(curl::curl_fetch_memory(paste0(base, "/ok")),
                     error = function(e) NULL)
      if (!is.null(res) && res$status_code == 200L) {
        ready = TRUE
        break
      }
      Sys.sleep(0.1)
    }
    expect_true(ready)

    res_ok = curl::curl_fetch_memory(paste0(base, "/ok?a=1"))
    expect_equal(res_ok$status_code, 200L)

    # too many headers (2 custom + curl defaults > 4) -> 431
    res_hcount = curl::curl_fetch_memory(
      paste0(base, "/ok"),
      handle = curl::new_handle(httpheader = c("X-A: 1", "X-B: 2"))
    )
    expect_equal(res_hcount$status_code, 431L)

    # oversized header value -> 431
    res_hsize = curl::curl_fetch_memory(
      paste0(base, "/ok"),
      handle = curl::new_handle(httpheader = paste0("X-Long: ", strrep("a", 2000L)))
    )
    expect_equal(res_hsize$status_code, 431L)

    # too many query parameters -> 414
    res_qcount = curl::curl_fetch_memory(paste0(base, "/ok?a=1&b=2&c=3"))
    expect_equal(res_qcount$status_code, 414L)

    # oversized query string -> 414
    res_qsize = curl::curl_fetch_memory(
      paste0(base, "/ok?x=", strrep("a", 30L))
    )
    expect_equal(res_qsize$status_code, 414L)

    # streaming route handler applies the same query limit before parsing
    res_stream = curl::curl_fetch_memory(paste0(base, "/stream?a=1&b=2&c=3"))
    expect_equal(res_stream$status_code, 414L)
  }
  run_limits_http()
}
