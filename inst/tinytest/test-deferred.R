# Tests for deferred event-loop handlers (defer = TRUE, promises / ncurl_aio)

# --- basic deferred handler with a synchronously resolved promise ---
app = Application$new(content_type = "text/plain")
app$logger$set_log_level("off")
app$add_get("/defer", function(request, response) {
  promises::promise(function(resolve, reject) {
    response$set_body("deferred-ok")
    resolve(NULL)
  })
}, defer = TRUE)

deferred = app$process_request(Request$new(path = "/defer"))
expect_true(inherits(deferred, "CiroDeferred"))
rs = app$finalize_deferred(deferred, NULL)
expect_true(inherits(rs, "Response"))
expect_equal(rs$status_code, 200L)
expect_equal(rs$body, "deferred-ok")

# --- response middleware (JSON encoding) runs on finalize ---
app_json = Application$new(content_type = "application/json")
app_json$logger$set_log_level("off")
app_json$add_get("/defer-json", function(request, response) {
  promises::promise(function(resolve, reject) {
    response$set_body(list(ok = TRUE, n = 1L))
    resolve(NULL)
  })
}, defer = TRUE)
d_json = app_json$process_request(Request$new(path = "/defer-json"))
rs_json = app_json$finalize_deferred(d_json, NULL)
expect_equal(rs_json$status_code, 200L)
expect_equivalent(yyjsonr::read_json_raw(rs_json$body), list(ok = TRUE, n = 1L))

# --- deferred handler errors: sync error, invalid return, rejection ---
app_err = Application$new(content_type = "text/plain")
app_err$logger$set_log_level("off")
app_err$add_get("/stop", function(request, response) stop("boom"), defer = TRUE)
app_err$add_get("/not-promise", function(request, response) 42, defer = TRUE)
app_err$add_get("/reject", function(request, response) {
  promises::promise(function(resolve, reject) {
    reject(simpleError("rejected"))
  })
}, defer = TRUE)

rs_stop = app_err$process_request(Request$new(path = "/stop"))
expect_true(inherits(rs_stop, "Response"))
expect_equal(rs_stop$status_code, 500L)

rs_bad = app_err$process_request(Request$new(path = "/not-promise"))
expect_true(inherits(rs_bad, "Response"))
expect_equal(rs_bad$status_code, 500L)

# rejected promise: backend passes the rejection condition to finalize_deferred
d_rej = app_err$process_request(Request$new(path = "/reject"))
expect_true(inherits(d_rej, "CiroDeferred"))
rs_rej = app_err$finalize_deferred(d_rej, simpleError("rejected"))
expect_equal(rs_rej$status_code, 500L)

# --- returning a Response directly uses it and keeps the status code ---
app_ret = Application$new(content_type = "text/plain")
app_ret$logger$set_log_level("off")
app_ret$add_get("/ret", function(request, response) {
  Response$new(body = "fresh", status_code = 201L)
}, defer = TRUE)
rs_ret = app_ret$process_request(Request$new(path = "/ret"))
expect_true(inherits(rs_ret, "Response"))
expect_equal(rs_ret$status_code, 201L)
expect_equal(rs_ret$body, "fresh")

# --- custom middleware response phase runs for deferred responses ---
mw = Middleware$new(
  process_request = function(request, response) TRUE,
  process_response = function(request, response) {
    response$headers[["X-Deferred-MW"]] = "yes"
    TRUE
  },
  id = "mw"
)
app_mw = Application$new(content_type = "text/plain", middleware = list(mw))
app_mw$logger$set_log_level("off")
app_mw$add_get("/defer-mw", function(request, response) {
  promises::promise(function(resolve, reject) {
    response$set_body("ok")
    resolve(NULL)
  })
}, defer = TRUE)
d_mw = app_mw$process_request(Request$new(path = "/defer-mw"))
rs_mw = app_mw$finalize_deferred(d_mw, NULL)
expect_equal(rs_mw$body, "ok")
expect_equal(rs_mw$headers[["X-Deferred-MW"]], "yes")

# --- interleaved deferred requests keep independent Request/Response objects ---
app_int = Application$new(content_type = "text/plain")
app_int$logger$set_log_level("off")
counter = 0L
app_int$add_get("/pending", function(request, response) {
  counter <<- counter + 1L
  label = as.character(counter)
  response$set_body(paste0("pending-", label))
  promises::promise(function(resolve, reject) {
    # promise deliberately left pending
  })
}, defer = TRUE)
d1 = app_int$process_request(Request$new(path = "/pending"))
d2 = app_int$process_request(Request$new(path = "/pending"))
expect_true(inherits(d1, "CiroDeferred"))
expect_true(inherits(d2, "CiroDeferred"))
expect_false(identical(d1$response, d2$response))
expect_false(identical(d1$request, d2$request))
rs2 = app_int$finalize_deferred(d2, NULL)
rs1 = app_int$finalize_deferred(d1, NULL)
expect_equal(rs2$body, "pending-2")
expect_equal(rs1$body, "pending-1")

# --- route metadata / names two/three specs / nginx locations ---
expect_error(app$add_route("/bad1", "GET", function(request, response) NULL,
                           defer = TRUE, async = TRUE))
expect_error(app$add_route("/bad2", "GET", function(request, response) NULL,
                           defer = TRUE, stream = TRUE))

stream_routes = app$.__enclos_env__$private$stream_routes
kinds = vapply(stream_routes, `[[`, character(1), "kind")
expect_true("defer" %in% kinds)
specs = Ciro:::.route_transport_specs(stream_routes, ignore_method = TRUE)
paths = vapply(specs$specs, `[[`, character(1), "path")
expect_true("/defer" %in% paths)
conf = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg",
  host = "0.0.0.0",
  port = 8080L,
  worker_ports = c(8081L),
  global_stream = FALSE,
  stream_locations = specs$specs
)
conf_txt = paste(conf, collapse = "\n")
expect_true(grepl("location = /defer {", conf_txt, fixed = TRUE))
expect_true(grepl("proxy_http_version 1.0;", conf_txt, fixed = TRUE))
