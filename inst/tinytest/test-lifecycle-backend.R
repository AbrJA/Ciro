source("setup.R")

# --- start_workers()/stop_workers() work for sync apps with async routes ---
if (requireNamespace("mirai", quietly = TRUE)) {
  before_connections = mirai::status()$connections
  app_sw = Application$new(content_type = "text/plain", executor = "sync")
  app_sw$logger$set_log_level("off")
  app_sw$add_get("/async", function(request, response) {
    response$set_body("async-ok")
  }, async = TRUE)
  app_sw$start_workers(2L)
  expect_equal(app_sw$n_workers, 2L)
  st = mirai::status()
  expect_true(isTRUE(as.integer(st$connections) >= 2L))
  task_sw = app_sw$request("GET", "/async")
  expect_true(inherits(task_sw, "CiroTask"))
  rs_sw = app_sw$process_task(task_sw)
  expect_equal(rs_sw$body, "async-ok")
  app_sw$stop_workers()
  expect_equal(mirai::status()$connections, 0L)
  app_sw$stop_workers()
  # sync-only app ignores worker startup without error
  app_sync_only = Application$new(content_type = "text/plain")
  app_sync_only$logger$set_log_level("off")
  app_sync_only$start_workers(1L)
  app_sync_only$stop_workers()
  expect_equal(app_sync_only$process_request(Request$new(path = "/missing"))$status_code, 404L)
  if (before_connections == 0L) {
    mirai::daemons(0L)
  }
}

# --- serve()/serve_background() keep application n_workers when NULL ---
expect_null(formals(serve)$n_workers)
expect_null(formals(serve_background)$n_workers)
expect_null(formals(Ciro:::BackendNanonext$public_methods$start)$n_workers)

# --- CiroServe$stop(): SIGQUIT default, derived timeout, idempotent ---
stop_formals = formals(CiroServe$public_methods$stop)
expect_null(stop_formals$timeout)
h_idle = CiroServe$new(
  pids = integer(0), ports = integer(0),
  control = list(shutdown_timeout = 5)
)
expect_silent(h_idle$stop())
expect_true(isTRUE(h_idle$stopped))
expect_silent(h_idle$stop())
expect_error(h_idle$stop(timeout = -1))

# --- backend error boundary: bad response headers become 500 over HTTP ---
if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  wait_http = function(url, timeout = 20) {
    deadline = Sys.time() + timeout
    while (Sys.time() < deadline) {
      res = tryCatch(curl::curl_fetch_memory(url), error = function(e) NULL)
      if (!is.null(res)) return(res)
      Sys.sleep(0.1)
    }
    NULL
  }

  app_http_err = Application$new(content_type = "text/plain")
  app_http_err$logger$set_log_level("off")
  app_http_err$add_get("/ping", function(request, response) {
    response$set_body("pong")
  })
  app_http_err$add_get("/badheader", function(request, response) {
    response$headers = list("Bad Name" = "x")
    response$set_body("x")
  })
  app_http_err$add_get("/stream-error", function(request, response) {
    response$set_stream(function(stream) stop("stream boom"))
  }, stream = TRUE)
  port = 18731L
  proc = BackendNanonext$new()$start(
    app_http_err, port = port, host = "127.0.0.1",
    background = TRUE, shutdown_timeout = 2
  )
  on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
  base = sprintf("http://127.0.0.1:%d", port)
  res_ping = wait_http(paste0(base, "/ping"))
  expect_false(is.null(res_ping))
  expect_equal(res_ping$status_code, 200L)
  expect_equal(rawToChar(res_ping$content), "pong")

  res_bad = curl::curl_fetch_memory(paste0(base, "/badheader"))
  expect_equal(res_bad$status_code, 500L)
  res_stream_err = curl::curl_fetch_memory(paste0(base, "/stream-error"))
  expect_equal(res_stream_err$status_code, 500L)
  expect_true(grepl("Internal Server Error", rawToChar(res_stream_err$content), fixed = TRUE))
  try(proc$kill(9L), silent = TRUE)

  # background start() must not spawn async workers in the parent process
  if (requireNamespace("mirai", quietly = TRUE)) {
    connections_before = mirai::status()$connections
    app_bg = Application$new(content_type = "text/plain", executor = "mirai",
                             n_workers = 1L)
    app_bg$logger$set_log_level("off")
    app_bg$add_get("/ping", function(request, response) {
      response$set_body("bg-pong")
    })
    port_bg = 18732L
    proc_bg = BackendNanonext$new()$start(
      app_bg, port = port_bg, host = "127.0.0.1",
      n_workers = 2L, background = TRUE, shutdown_timeout = 2
    )
    on.exit(try(proc_bg$kill(9L), silent = TRUE), add = TRUE)
    expect_equal(mirai::status()$connections, connections_before)
    res_bg = wait_http(sprintf("http://127.0.0.1:%d/ping", port_bg), timeout = 20)
    expect_false(is.null(res_bg))
    expect_equal(res_bg$status_code, 200L)
    expect_equal(rawToChar(res_bg$content), "bg-pong")
    try(proc_bg$kill(9L), silent = TRUE)
  }
}

cleanup_app()
