# Tests for opt-in X-Request-Id propagation

# --- disabled by default: header is ignored and no response header is set ---
app_off = Application$new(content_type = "application/json")
app_off$logger$set_log_level("off")
app_off$add_get("/id", function(.req, .res) .res$json(list(id = .req$id)))
rs_off = app_off$request("GET", "/id", headers = list("X-Request-Id" = "client-id-1"))
expect_equal(rs_off$status_code, 200L)
expect_true(is.null(rs_off$get_header("X-Request-Id")))
expect_false(identical(yyjsonr::read_json_raw(rs_off$body)$id, "client-id-1"))

# --- enabled: valid inbound header is accepted and echoed ---
app_on = Application$new(content_type = "application/json", request_id = TRUE)
app_on$logger$set_log_level("off")
app_on$add_get("/id", function(.req, .res) .res$json(list(id = .req$id)))
rs_on = app_on$request("GET", "/id", headers = list("x-request-id" = "client-id-2"))
expect_equal(rs_on$status_code, 200L)
expect_equal(yyjsonr::read_json_raw(rs_on$body)$id, "client-id-2")
expect_equal(rs_on$get_header("X-Request-Id"), "client-id-2")

# --- enabled without header: generated id matches body and response header ---
rs_gen = app_on$request("GET", "/id")
expect_equal(rs_gen$status_code, 200L)
gen_id = yyjsonr::read_json_raw(rs_gen$body)$id
expect_true(is.character(gen_id) && nzchar(gen_id))
expect_equal(rs_gen$get_header("X-Request-Id"), gen_id)

# --- invalid incoming header is ignored (falls back to generated id) ---
rs_bad = app_on$request("GET", "/id",
                        headers = list("X-Request-Id" = "bad id\r\nInjected: 1"))
bad_id = yyjsonr::read_json_raw(rs_bad$body)$id
expect_false(identical(bad_id, "bad id\r\nInjected: 1"))
expect_equal(rs_bad$get_header("X-Request-Id"), bad_id)
rs_long = app_on$request("GET", "/id",
                         headers = list("X-Request-Id" = strrep("a", 200L)))
expect_false(identical(yyjsonr::read_json_raw(rs_long$body)$id, strrep("a", 200L)))

# --- error responses (404/405) still carry X-Request-Id ---
app_on$add_post("/only-post", function(.req, .res) .res$text("ok"))
rs_404 = app_on$request("GET", "/missing", headers = list("X-Request-Id" = "err-404"))
expect_equal(rs_404$status_code, 404L)
expect_equal(rs_404$get_header("X-Request-Id"), "err-404")
rs_405 = app_on$request("GET", "/only-post")
expect_equal(rs_405$status_code, 405L)
expect_true(nzchar(rs_405$get_header("X-Request-Id")))

# --- explicit user response header is preserved ---
app_custom = Application$new(content_type = "text/plain", request_id = TRUE)
app_custom$logger$set_log_level("off")
app_custom$add_get("/h", function(.req, .res) {
  .res$set_header("X-Request-Id", "user-set")
  .res$set_body("ok")
})
rs_custom = app_custom$request("GET", "/h", headers = list("X-Request-Id" = "in-1"))
expect_equal(rs_custom$get_header("X-Request-Id"), "user-set")

# --- cpp request data round-trip preserves request id ---
rq_id = Request$new(path = "/id")
rq_id$set_id("round-trip-id")
data_id = Ciro:::.request_to_data(rq_id)
expect_equal(data_id$id, "round-trip-id")
rq_id2 = Request$new(path = "/id")
Ciro:::cpp_fill_request_from_data(rq_id2, data_id)
expect_equal(rq_id2$id, "round-trip-id")

# --- async worker request gets coordinator id and response gets header ---
if (requireNamespace("mirai", quietly = TRUE)) {
  app_async = Application$new(content_type = "text/plain", executor = "mirai",
                              n_workers = 1L, request_id = TRUE)
  app_async$logger$set_log_level("off")
  app_async$add_get("/async-id", function(.req, .res) {
    .res$set_body(.req$id)
  }, async = TRUE)
  task_id = app_async$request("GET", "/async-id",
                              headers = list("X-Request-Id" = "async-req-1"))
  expect_true(inherits(task_id, "CiroTask"))
  rs_async = app_async$process_task(task_id)
  expect_equal(rs_async$status_code, 200L)
  expect_equal(rs_async$body, "async-req-1")
  expect_equal(rs_async$get_header("X-Request-Id"), "async-req-1")
  app_async$stop_workers()
}

# --- worker request id propagation works even when opt-in is disabled ---
app_prop = Application$new(content_type = "text/plain", executor = "mirai",
                           n_workers = 1L)
app_prop$logger$set_log_level("off")
app_prop$add_get("/echo-id", function(.req, .res) .res$set_body(.req$id),
                 async = TRUE)
rq_prop = Request$new(path = "/echo-id")
rq_prop$set_id("propagated-id")
task_prop = app_prop$process_request(rq_prop)
rs_prop = app_prop$process_task(task_prop)
expect_equal(rs_prop$body, "propagated-id")
expect_equal(task_prop$request$id, "propagated-id")
expect_true(is.null(rs_prop$get_header("X-Request-Id")))
app_prop$stop_workers()

# --- deferred handler request keeps id ---
app_def = Application$new(content_type = "text/plain", request_id = TRUE)
app_def$logger$set_log_level("off")
app_def$add_get("/defer-id", function(.req, .res) {
  id = .req$id
  promises::promise(function(resolve, reject) {
    .res$set_body(id)
    resolve(NULL)
  })
}, defer = TRUE)
d_id = app_def$request("GET", "/defer-id",
                       headers = list("X-Request-Id" = "defer-req-1"))
expect_true(inherits(d_id, "CiroDeferred"))
rs_def = app_def$finalize_deferred(d_id, NULL)
expect_equal(rs_def$body, "defer-req-1")
expect_equal(rs_def$get_header("X-Request-Id"), "defer-req-1")

# --- batch item request keeps id and final response carries header ---
app_batch = Application$new(content_type = "application/json",
                            executor = "mizu", n_workers = 1L,
                            request_id = TRUE)
app_batch$logger$set_log_level("off")
app_batch$add_post("/batch-id", function(reqs, ctx) {
  lapply(reqs, function(b) list(x = b$x))
}, async = TRUE, batch = list(max_size = 1L, max_wait_ms = 0L))
item_id = app_batch$request("POST", "/batch-id",
                            headers = list("X-Request-Id" = "batch-req-1"),
                            body = list(x = 7L))
expect_true(inherits(item_id, "CiroBatchItem"))
deadline = Sys.time() + 10
while (!isTRUE(item_id$state$completed) && Sys.time() < deadline) {
  later::run_now(0.05)
}
expect_true(isTRUE(item_id$state$completed))
rs_batch = item_id$state$final_response
expect_equal(rs_batch$status_code, 200L)
expect_equal(rs_batch$get_header("X-Request-Id"), "batch-req-1")
expect_equal(yyjsonr::read_json_raw(rs_batch$body)$x, 7L)
app_batch$stop_workers()
