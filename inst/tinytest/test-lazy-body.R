# Lazy request body decoding in async workers (parse_body = FALSE)

app_lazy = Application$new(content_type = "application/json",
                           executor = "mizu", n_workers = 1L)
app_lazy$logger$set_log_level("off")
app_lazy$add_post("/lazy", function(request, response) {
  response$json(list(x = request$body$x + 1L,
                     body_class = class(request$body)[1L],
                     worker_pid = Sys.getpid()))
}, async = TRUE, parse_body = FALSE)
app_lazy$add_post("/normal", function(request, response) {
  response$json(list(x = request$body$x + 1L,
                     body_class = class(request$body)[1L]))
}, async = TRUE)

rq = Request$new(
  path = "/lazy", method = "POST",
  content_type = "application/json",
  body = charToRaw('{"x":10}')
)
task_lazy = app_lazy$process_request(rq)
expect_true(inherits(task_lazy, "CiroTask"))
# coordinator request data still carries the raw body (not parsed in coordinator)
expect_true(is.raw(task_lazy$request$body))
rs_lazy = app_lazy$process_task(task_lazy)
expect_equal(rs_lazy$status_code, 200L)
body_lazy = if (is.raw(rs_lazy$body)) {
  yyjsonr::read_json_raw(rs_lazy$body)
} else {
  yyjsonr::read_json_str(paste(rs_lazy$body, collapse = ""))
}
expect_equal(as.integer(body_lazy$x), 11L)
expect_equal(body_lazy$body_class, "list")
expect_true(as.integer(body_lazy$worker_pid) != Sys.getpid())

rq2 = Request$new(
  path = "/normal", method = "POST",
  content_type = "application/json",
  body = charToRaw('{"x":10}')
)
task_normal = app_lazy$process_request(rq2)
expect_true(inherits(task_normal$request$body, "list"))
rs_normal = app_lazy$process_task(task_normal)
expect_equal(rs_normal$status_code, 200L)
body_normal = if (is.raw(rs_normal$body)) {
  yyjsonr::read_json_raw(rs_normal$body)
} else {
  yyjsonr::read_json_str(paste(rs_normal$body, collapse = ""))
}
expect_equal(as.integer(body_normal$x), 11L)

# invalid JSON is decoded in the worker and still returns 400
rq_bad = Request$new(
  path = "/lazy", method = "POST",
  content_type = "application/json",
  body = charToRaw('{"x":')
)
task_bad = app_lazy$process_request(rq_bad)
rs_bad = app_lazy$process_task(task_bad)
expect_equal(rs_bad$status_code, 400L)
app_lazy$stop_workers()

# parse_body = FALSE is restricted to async routes
app_val = Application$new(content_type = "text/plain")
expect_error(app_val$add_get("/s", function(request, response) NULL,
                             async = FALSE, parse_body = FALSE))
expect_error(app_val$add_get("/d", function(request, response) NULL,
                             defer = TRUE, parse_body = FALSE))
expect_error(app_val$add_get("/st", function(request, response) NULL,
                             stream = TRUE, parse_body = FALSE))
