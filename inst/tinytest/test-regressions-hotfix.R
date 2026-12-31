source("setup.R")

# --- fast path skips default request middleware when not needed ---
app_fast = Application$new(content_type = "text/plain")
app_fast$logger$set_log_level("off")
app_fast$add_get("/ping", function(request, response) {
  response$set_body("pong")
})
called = 0L
priv_fast = app_fast$.__enclos_env__$private
priv_fast$mw_request_funs[[1L]] = function(request, response) {
  called <<- called + 1L
  invisible(TRUE)
}
rs_ping = app_fast$process_request(Request$new(path = "/ping"))
expect_equal(rs_ping$status_code, 200L)
expect_equal(rs_ping$body, "pong")
expect_equal(called, 0L)

called2 = 0L
app_fast$add_post("/echo", function(request, response) {
  response$set_body("ok")
})
priv_fast$mw_request_funs[[1L]] = function(request, response) {
  called2 <<- called2 + 1L
  invisible(TRUE)
}
rs_echo = app_fast$process_request(Request$new(
  path = "/echo", method = "POST",
  body = charToRaw("x"), content_type = "text/plain"
))
expect_equal(rs_echo$body, "ok")
expect_equal(called2, 1L)

# --- apply_error: plain Response passed to raise() and full state reset ---
app_err = Application$new(content_type = "text/plain")
app_err$logger$set_log_level("off")
app_err$add_get("/raise-response", function(request, response) {
  raise(Response$new(body = "teapot", status_code = 418L))
})
rs_raise = app_err$process_request(Request$new(path = "/raise-response"))
expect_equal(rs_raise$status_code, 418L)
expect_equal(rs_raise$body, "teapot")

app_err$add_get("/stale-state", function(request, response) {
  response$set_cookie("sid", "secret")
  response$set_stream(function(stream) stream$close())
  raise(HTTPError$bad_request(body = "bad"))
})
rs_stale = app_err$process_request(Request$new(path = "/stale-state"))
expect_equal(rs_stale$status_code, 400L)
expect_equal(rs_stale$body, "bad")
expect_equal(length(rs_stale$cookies), 0L)
expect_null(rs_stale$stream)

app_err$add_get("/defer-raise-response", function(request, response) {
  raise(Response$new(body = "deferred-teapot", status_code = 418L))
}, defer = TRUE)
rs_def_raise = app_err$process_request(Request$new(path = "/defer-raise-response"))
expect_true(inherits(rs_def_raise, "Response"))
expect_equal(rs_def_raise$status_code, 418L)
expect_equal(rs_def_raise$body, "deferred-teapot")

app_err$add_get("/defer-stale", function(request, response) {
  response$set_cookie("sid", "secret")
  response$set_stream(function(stream) stream$close())
  promises::promise(function(resolve, reject) {
    reject(simpleError("boom"))
  })
}, defer = TRUE)
d_stale = app_err$process_request(Request$new(path = "/defer-stale"))
rs_def_stale = app_err$finalize_deferred(d_stale, simpleError("boom"))
expect_equal(rs_def_stale$status_code, 500L)
expect_equal(length(rs_def_stale$cookies), 0L)
expect_null(rs_def_stale$stream)

# --- guards raising in async/deferred fast paths are converted to HTTP errors ---
raised_guard = 0L
guard_deny = function(request, response) {
  raised_guard <<- raised_guard + 1L
  raise(HTTPError$unauthorized(body = "denied"))
}
app_guard = Application$new(content_type = "text/plain")
app_guard$logger$set_log_level("off")
app_guard$add_get("/defer-guard", function(request, response) {
  response$set_body("should not run")
}, defer = TRUE, guards = list(guard_deny))
app_guard$add_get("/async-guard", function(request, response) {
  response$set_body("should not run")
}, async = TRUE, guards = list(guard_deny))
rs_gd = app_guard$process_request(Request$new(path = "/defer-guard"))
expect_true(inherits(rs_gd, "Response"))
expect_equal(rs_gd$status_code, 401L)
expect_equal(rs_gd$body, "denied")
rs_ga = app_guard$process_request(Request$new(path = "/async-guard"))
expect_true(inherits(rs_ga, "Response"))
expect_equal(rs_ga$status_code, 401L)
expect_equal(rs_ga$body, "denied")
expect_equal(raised_guard, 2L)

# --- finalization is exception-safe (in_flight released on internal errors) ---
app_fin = Application$new(content_type = "text/plain")
app_fin$logger$set_log_level("off")
app_fin$add_get("/pending", function(request, response) {
  response$set_body("late")
  promises::promise(function(resolve, reject) {})
}, defer = TRUE)
priv_fin = app_fin$.__enclos_env__$private
d_fin = app_fin$process_request(Request$new(path = "/pending"))
expect_equal(app_fin$metrics()$in_flight, 1L)
unlockBinding("run_response_phase", priv_fin)
priv_fin$run_response_phase = function(...) stop("finalization boom")
rs_fin = app_fin$finalize_deferred(d_fin, NULL)
expect_equal(rs_fin$status_code, 500L)
expect_equal(app_fin$metrics()$in_flight, 0L)

# apply_request_id failure also cleans up state and returns a response
app_id = Application$new(content_type = "text/plain", request_id = TRUE)
app_id$logger$set_log_level("off")
app_id$add_get("/pending", function(request, response) {
  response$set_body("late")
  promises::promise(function(resolve, reject) {})
}, defer = TRUE)
priv_id = app_id$.__enclos_env__$private
d_id = app_id$process_request(Request$new(path = "/pending"))
expect_equal(app_id$metrics()$in_flight, 1L)
unlockBinding("apply_request_id", priv_id)
priv_id$apply_request_id = function(request, response) stop("id boom")
rs_id = app_id$finalize_deferred(d_id, NULL)
expect_equal(rs_id$status_code, 500L)
expect_equal(app_id$metrics()$in_flight, 0L)

# --- public process_request()/request() return independent Response objects ---
app_own = Application$new(content_type = "text/plain")
app_own$logger$set_log_level("off")
app_own$add_get("/one", function(request, response) response$set_body("one"))
app_own$add_get("/two", function(request, response) response$set_body("two"))
r1 = app_own$request("GET", "/one")
r2 = app_own$request("GET", "/two")
expect_false(identical(r1, r2))
expect_equal(r1$body, "one")
expect_equal(r2$body, "two")

# --- task/deferred requests are owned and not reused by later requests ---
app_req = Application$new(content_type = "text/plain")
app_req$logger$set_log_level("off")
app_req$add_get("/pending/{id}", function(request, response) {
  promises::promise(function(resolve, reject) {})
}, match = "regex", defer = TRUE)
d1 = app_req$process_request(Request$new(path = "/pending/one"))
rs1 = app_req$finalize_deferred(d1, NULL)
d2 = app_req$process_request(Request$new(path = "/pending/two"))
expect_equal(d1$request$path, "/pending/one")
expect_equal(d2$request$path, "/pending/two")
expect_false(identical(d1$request, d2$request))
expect_false(identical(rs1, d2$response))

# --- process_task() returns cached completed response without resolving ---
app_tk = Application$new(content_type = "text/plain")
app_tk$logger$set_log_level("off")
priv_tk = app_tk$.__enclos_env__$private
fake_state = new.env(parent = emptyenv())
fake_state$completed = FALSE
fake_state$final_response = NULL
fake_state$timer = NULL
fake_task = structure(list(
  request = Request$new(path = "/fake"),
  state = fake_state,
  mw_called = integer(0),
  executor = NULL,
  timeout = NULL,
  deadline = NULL,
  worker_generation = NULL
), class = "CiroTask")
r_to = priv_tk$timeout_task(fake_task)
expect_equal(r_to$status_code, 504L)
unlockBinding("resolve_task", priv_tk)
priv_tk$resolve_task = function(task) stop("resolve_task must not be called")
r_cached = app_tk$process_task(fake_task)
expect_equal(r_cached$status_code, 504L)
expect_equal(app_tk$metrics()$in_flight, 0L)

# --- timeout classification does not match arbitrary user errors ---
expect_true(Ciro:::.is_timeout_error(simpleError("5 | Timed out")))
expect_true(Ciro:::.is_timeout_error(structure(5L, class = "errorValue")))
expect_false(Ciro:::.is_timeout_error(simpleError("user timeout in handler")))
expect_false(Ciro:::.is_timeout_error(simpleError("boom")))
custom_timeout = simpleError("operation failed")
class(custom_timeout) = c("timeout", class(custom_timeout))
expect_true(Ciro:::.is_timeout_error(custom_timeout))

cleanup_app()
