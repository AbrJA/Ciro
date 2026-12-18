# Metrics counters, backpressure (503 + Retry-After) and timeout (504)

# --- default metrics snapshot and configuration validation ---
app0 = Application$new(content_type = "text/plain")
app0$logger$set_log_level("off")
m0 = app0$metrics()
expect_equal(names(m0), c("in_flight", "queue_depth", "rejected_503",
                              "timeouts_504", "status_4xx", "status_5xx"))
expect_true(all(vapply(m0, identical, logical(1), 0L)))
expect_error(Application$new(max_in_flight = 0L))
expect_error(Application$new(timeout = -1))
expect_error(app0$add_get("/bad-timeout", function(request, response) NULL, timeout = -1))

# --- route/app timeouts exposed via CiroDeferred and context timeout_ms ---
app_t = Application$new(content_type = "text/plain", timeout = 0.5)
app_t$logger$set_log_level("off")
app_t$add_get("/app-default", function(request, response) {
  promises::promise(function(resolve, reject) {})
}, defer = TRUE)
app_t$add_get("/override", function(request, response) {
  promises::promise(function(resolve, reject) {})
}, defer = TRUE, timeout = 0.1)
d_default = app_t$process_request(Request$new(path = "/app-default"))
expect_equal(d_default$timeout, 0.5)
expect_equal(d_default$request$context$timeout_ms, 500L)
expect_equal(d_default$request$context$timeout, 0.5)
d_override = app_t$process_request(Request$new(path = "/override"))
expect_equal(d_override$timeout, 0.1)
expect_equal(d_override$request$context$timeout_ms, 100L)
rs_d = app_t$finalize_deferred(d_override, NULL)
expect_equal(rs_d$status_code, 200L)
rs_d = app_t$finalize_deferred(d_default, NULL)
expect_equal(rs_d$status_code, 200L)
expect_equal(app_t$metrics()$in_flight, 0L)

# --- deferred backpressure: cap, 503 + Retry-After, metrics, recovery ---
app_cap = Application$new(content_type = "text/plain", max_in_flight = 1L)
app_cap$logger$set_log_level("off")
app_cap$add_get("/pending", function(request, response) {
  response$set_body("ok")
  promises::promise(function(resolve, reject) {})
}, defer = TRUE)
d = app_cap$process_request(Request$new(path = "/pending"))
expect_true(inherits(d, "CiroDeferred"))
expect_equal(app_cap$metrics()$in_flight, 1L)
expect_equal(app_cap$metrics()$queue_depth, 1L)

r503 = app_cap$process_request(Request$new(path = "/pending"))
expect_true(inherits(r503, "Response"))
expect_equal(r503$status_code, 503L)
expect_equal(r503$headers[["Retry-After"]], "1")
expect_equal(app_cap$metrics()$rejected_503, 1L)
expect_equal(app_cap$metrics()$in_flight, 1L)

rs = app_cap$finalize_deferred(d, NULL)
expect_equal(rs$status_code, 200L)
expect_equal(app_cap$metrics()$in_flight, 0L)
expect_equal(app_cap$metrics()$queue_depth, 0L)
d2 = app_cap$process_request(Request$new(path = "/pending"))
expect_true(inherits(d2, "CiroDeferred"))
rs = app_cap$finalize_deferred(d2, NULL)
expect_equal(rs$status_code, 200L)

# --- deferred timeout: timeout error maps to 504 once, late result ignored ---
app_to = Application$new(content_type = "text/plain", timeout = 0.2)
app_to$logger$set_log_level("off")
app_to$add_get("/pending", function(request, response) {
  response$set_body("late")
  promises::promise(function(resolve, reject) {})
}, defer = TRUE)
dt = app_to$process_request(Request$new(path = "/pending"))
expect_equal(app_to$metrics()$in_flight, 1L)
r504 = app_to$finalize_deferred(dt, simpleError("5 | Timed out"))
expect_equal(r504$status_code, 504L)
expect_equal(app_to$metrics()$timeouts_504, 1L)
expect_equal(app_to$metrics()$in_flight, 0L)
# a late resolution returns the already finalized 504 and does not re-count
r_late = app_to$finalize_deferred(dt, NULL)
expect_equal(r_late$status_code, 504L)
expect_equal(app_to$metrics()$timeouts_504, 1L)
expect_equal(app_to$metrics()$in_flight, 0L)
expect_true(Ciro:::.is_timeout_error(simpleError("5 | Timed out")))
expect_false(Ciro:::.is_timeout_error(simpleError("boom")))

# --- async backpressure with mizu and task timeout fields ---
app_async = Application$new(content_type = "text/plain", executor = "mizu",
                            n_workers = 1L, max_in_flight = 1L)
app_async$logger$set_log_level("off")
app_async$add_get("/slow", function(request, response) {
  Sys.sleep(0.2)
  response$set_body("ok")
}, async = TRUE, timeout = 2)
task = app_async$process_request(Request$new(path = "/slow"))
expect_true(inherits(task, "CiroTask"))
expect_equal(task$timeout, 2)
expect_true(is.numeric(task$deadline))
expect_equal(app_async$metrics()$in_flight, 1L)
r503 = app_async$process_request(Request$new(path = "/slow"))
expect_true(inherits(r503, "Response"))
expect_equal(r503$status_code, 503L)
expect_equal(r503$headers[["Retry-After"]], "1")
expect_equal(app_async$metrics()$rejected_503, 1L)
rs = app_async$process_task(task)
expect_equal(rs$status_code, 200L)
expect_equal(as.character(rs$body), "ok")
expect_equal(app_async$metrics()$in_flight, 0L)
expect_equal(app_async$metrics()$queue_depth, 0L)
app_async$stop_workers()

# --- task timeout helper marks state and releases in-flight once ---
app_tk = Application$new(content_type = "text/plain", executor = "mizu", n_workers = 1L)
app_tk$logger$set_log_level("off")
app_tk$add_get("/slow", function(request, response) {
  Sys.sleep(0.1)
  response$set_body("late")
}, async = TRUE)
task = app_tk$process_request(Request$new(path = "/slow"))
expect_equal(app_tk$metrics()$in_flight, 1L)
r504_task = app_tk$.__enclos_env__$private$timeout_task(task)
expect_equal(r504_task$status_code, 504L)
expect_equal(app_tk$metrics()$timeouts_504, 1L)
expect_equal(app_tk$metrics()$in_flight, 0L)
# late completion is ignored and does not decrement/count again
r_late_task = app_tk$finalize_task(task, list(body = "late", status_code = 200L))
expect_equal(r_late_task$status_code, 504L)
expect_equal(app_tk$metrics()$timeouts_504, 1L)
expect_equal(app_tk$metrics()$in_flight, 0L)
app_tk$stop_workers()

# --- mirai native timeout (.timeout) maps to 504 ---
app_my = Application$new(content_type = "text/plain", executor = "mirai", n_workers = 1L)
app_my$logger$set_log_level("off")
app_my$add_get("/slow", function(request, response) {
  Sys.sleep(1.5)
  response$set_body("late")
}, async = TRUE, timeout = 0.15)
task_my = app_my$process_request(Request$new(path = "/slow"))
t0 = Sys.time()
rs_my = app_my$process_task(task_my)
elapsed_my = as.numeric(difftime(Sys.time(), t0, units = "secs"))
expect_equal(rs_my$status_code, 504L)
expect_equal(app_my$metrics()$timeouts_504, 1L)
expect_equal(app_my$metrics()$in_flight, 0L)
expect_true(elapsed_my < 1.0)
app_my$stop_workers()

# --- mizu capacity exhaustion maps to 503 (no blocking submit) ---
app_m = Application$new(content_type = "text/plain", executor = "mizu", n_workers = 1L)
app_m$logger$set_log_level("off")
app_m$add_get("/slow", function(request, response) {
  Sys.sleep(0.2)
  response$set_body("ok")
}, async = TRUE)
priv_m = app_m$.__enclos_env__$private
priv_m$exec_state$mizu_pool = mizu::mizu_pool(
  n_workers = 1L, injection_cap = 2L, per_worker_cap = 2L, result_slots = 64L
)
tasks_m = list()
r503_m = NULL
for (i in 1:8) {
  res = app_m$process_request(Request$new(path = "/slow"))
  if (inherits(res, "Response")) {
    r503_m = res
    break
  }
  tasks_m[[length(tasks_m) + 1L]] = res
}
expect_true(!is.null(r503_m))
expect_equal(r503_m$status_code, 503L)
expect_equal(r503_m$headers[["Retry-After"]], "1")
expect_equal(app_m$metrics()$rejected_503, 1L)
for (t in tasks_m) {
  expect_equal(app_m$process_task(t)$status_code, 200L)
}
expect_equal(app_m$metrics()$in_flight, 0L)
app_m$stop_workers()

# --- add_metrics: Prometheus and JSON endpoints ---
app_p = Application$new(content_type = "text/plain")
app_p$logger$set_log_level("off")
app_p$add_metrics("/metrics")
rp = app_p$process_request(Request$new(path = "/metrics"))
expect_equal(rp$status_code, 200L)
expect_true(grepl("text/plain; version=0.0.4", rp$content_type, fixed = TRUE))
body_txt = paste(as.character(rp$body), collapse = "\n")
expect_true(grepl("ciro_in_flight 0", body_txt, fixed = TRUE))
expect_true(grepl("ciro_rejected_503 0", body_txt, fixed = TRUE))
expect_true(grepl("ciro_timeouts_504 0", body_txt, fixed = TRUE))

app_j = Application$new(content_type = "text/plain")
app_j$logger$set_log_level("off")
app_j$add_metrics("/metrics", format = "json")
rj = app_j$process_request(Request$new(path = "/metrics"))
expect_equal(rj$status_code, 200L)
expect_equal(rj$content_type, "application/json")
mj = yyjsonr::read_json_raw(rj$body)
expect_equal(as.integer(mj$in_flight), 0L)
expect_equal(as.integer(mj$timeouts_504), 0L)
