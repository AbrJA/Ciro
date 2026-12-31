source("setup.R")

detail_paths = function(details) {
  if (is.data.frame(details)) return(as.character(details$path))
  vapply(details, function(x) x$path, character(1))
}

body_schema = list(
  type = "object",
  required = c("name", "age"),
  properties = list(
    name = list(type = "string", minLength = 2L),
    age = list(type = "integer", minimum = 0L),
    role = list(enum = c("user", "admin"))
  ),
  additionalProperties = FALSE
)

app = Application$new(content_type = "application/json")
app$logger$set_log_level("off")
app$add_post("/users", function(request, response) {
  response$json(list(ok = TRUE, name = request$body$name,
                     age = request$body$age))
}, schema = body_schema)

rs_ok = app$request("POST", "/users", body = list(name = "Ana", age = 30L))
expect_equal(rs_ok$status_code, 200L)
expect_equal(yyjsonr::read_json_raw(rs_ok$body), list(ok = TRUE, name = "Ana", age = 30L))

rs_bad = app$request("POST", "/users", body = list(name = "A", age = -1L, extra = TRUE))
expect_equal(rs_bad$status_code, 422L)
expect_equal(rs_bad$content_type, "application/json")
bad_body = yyjsonr::read_json_raw(rs_bad$body)
expect_equal(bad_body$error, "validation_failed")
paths = detail_paths(bad_body$details)
expect_true("#/name" %in% paths)
expect_true("#/age" %in% paths)
expect_true("#/extra" %in% paths)

# missing body required / optional
app_req = Application$new(content_type = "application/json")
app_req$logger$set_log_level("off")
app_req$add_post("/required", function(request, response) response$json(list(ok = TRUE)),
                 schema = list(body = list(type = "object")))
expect_equal(app_req$request("POST", "/required")$status_code, 422L)
app_req$add_post("/optional", function(request, response) response$json(list(ok = TRUE)),
                 schema = list(body = list(type = "object"), body_required = FALSE))
expect_equal(app_req$request("POST", "/optional")$status_code, 200L)

# query/path coercion and validation
app_qp = Application$new(content_type = "text/plain")
app_qp$logger$set_log_level("off")
app_qp$add_get("/items/{id}", function(request, response) {
  id = request$parameters_path$id
  limit = request$parameters_query$limit
  response$set_body(paste0(typeof(id), ":", id, ":", typeof(limit), ":", limit))
}, match = "regex", schema = list(
  params = list(type = "object", required = "id",
                properties = list(id = list(type = "integer", minimum = 1L))),
  query = list(type = "object", required = "limit",
               properties = list(limit = list(type = "integer", minimum = 1L,
                                              maximum = 100L)))
))
rs_qp = app_qp$request("GET", "/items/42", query = list(limit = "10"))
expect_equal(rs_qp$status_code, 200L)
expect_equal(rs_qp$body, "integer:42:integer:10")
rs_qp_bad = app_qp$request("GET", "/items/abc", query = list(limit = "500"))
expect_equal(rs_qp_bad$status_code, 422L)
details = yyjsonr::read_json_raw(rs_qp_bad$body)$details
paths = detail_paths(details)
expect_true("#/params/id" %in% paths)
expect_true("#/query/limit" %in% paths)

# guards run before validation
app_guard = Application$new(content_type = "application/json")
app_guard$logger$set_log_level("off")
app_guard$add_post("/secure", function(request, response) response$json(list(ok = TRUE)),
                   guards = list(function(.req, .res) {
                     raise(HTTPError$unauthorized(body = "denied"))
                   }), schema = body_schema)
expect_equal(app_guard$request("POST", "/secure", body = list(name = "A"))$status_code, 401L)

# async validation: coordinator when parse_body = TRUE, worker when FALSE
if (requireNamespace("mizu", quietly = TRUE)) {
  app_async = Application$new(content_type = "application/json",
                              executor = "mizu", n_workers = 1L)
  app_async$logger$set_log_level("off")
  app_async$add_post("/echo", function(request, response) {
    response$json(list(name = request$body$name))
  }, async = TRUE, schema = body_schema)
  r_async_bad = app_async$request("POST", "/echo", body = list(name = "A"))
  expect_true(inherits(r_async_bad, "Response"))
  expect_equal(r_async_bad$status_code, 422L)
  task_async = app_async$request("POST", "/echo", body = list(name = "Ana", age = 3L))
  rs_async = app_async$process_task(task_async)
  expect_equal(rs_async$status_code, 200L)
  expect_equal(yyjsonr::read_json_raw(rs_async$body)$name, "Ana")

  app_lazy = Application$new(content_type = "application/json",
                             executor = "mizu", n_workers = 1L)
  app_lazy$logger$set_log_level("off")
  app_lazy$add_post("/lazy", function(request, response) {
    response$json(list(age = request$body$age))
  }, async = TRUE, parse_body = FALSE, schema = body_schema)
  task_lazy_bad = app_lazy$request("POST", "/lazy", body = list(name = "A", age = 2L))
  expect_true(inherits(task_lazy_bad, "CiroTask"))
  rs_lazy_bad = app_lazy$process_task(task_lazy_bad)
  expect_equal(rs_lazy_bad$status_code, 422L)
  task_lazy_ok = app_lazy$request("POST", "/lazy", body = list(name = "Ana", age = 2L))
  rs_lazy_ok = app_lazy$process_task(task_lazy_ok)
  expect_equal(rs_lazy_ok$status_code, 200L)
  expect_equal(yyjsonr::read_json_raw(rs_lazy_ok$body)$age, 2L)

  # batch per-item validation
  app_batch = Application$new(content_type = "application/json",
                              executor = "mizu", n_workers = 1L)
  app_batch$logger$set_log_level("off")
  app_batch$add_post("/batch", function(reqs, ctx) {
    lapply(reqs, function(b) list(name = b$name, age = b$age, n = length(reqs)))
  }, async = TRUE, schema = body_schema,
  batch = list(max_size = 2L, max_wait_ms = 50L))
  item_bad = app_batch$request("POST", "/batch", body = list(name = "A", age = 1L))
  item_ok = app_batch$request("POST", "/batch", body = list(name = "Ana", age = 2L))
  deadline = Sys.time() + 10
  while (Sys.time() < deadline &&
         !(isTRUE(item_bad$state$completed) && isTRUE(item_ok$state$completed))) {
    later::run_now(0.05)
  }
  expect_true(isTRUE(item_bad$state$completed))
  expect_true(isTRUE(item_ok$state$completed))
  expect_equal(item_bad$state$final_response$status_code, 422L)
  expect_equal(item_ok$state$final_response$status_code, 200L)
  ok_body = yyjsonr::read_json_raw(item_ok$state$final_response$body)
  expect_equal(ok_body$age, 2L)
  # the handler only received the valid item, not the invalid one
  expect_equal(ok_body$n, 1L)

  # all-invalid batch does not call the handler at all
  item_bad2 = app_batch$request("POST", "/batch", body = list(name = "A", age = 1L))
  deadline = Sys.time() + 10
  while (Sys.time() < deadline && !isTRUE(item_bad2$state$completed)) {
    later::run_now(0.05)
  }
  expect_true(isTRUE(item_bad2$state$completed))
  expect_equal(item_bad2$state$final_response$status_code, 422L)
  expect_equal(yyjsonr::read_json_raw(item_bad2$state$final_response$body)$error,
               "validation_failed")
  app_async$stop_workers()
  app_lazy$stop_workers()
  app_batch$stop_workers()
}

# response validation
app_resp = Application$new(content_type = "application/json")
app_resp$logger$set_log_level("off")
app_resp$add_get("/bad", function(request, response) {
  response$json(list(answer = "not-an-integer"))
}, schema = list(response = list(type = "object",
                                 properties = list(answer = list(type = "integer")))))
rs_resp_bad = app_resp$request("GET", "/bad")
expect_equal(rs_resp_bad$status_code, 500L)
expect_equal(yyjsonr::read_json_raw(rs_resp_bad$body)$error,
             "response_validation_failed")
app_resp$add_get("/good", function(request, response) {
  response$json(list(answer = 42L))
}, schema = list(response = list(type = "object",
                                 properties = list(answer = list(type = "integer")))))
expect_equal(app_resp$request("GET", "/good")$status_code, 200L)

# Router propagates schema
router = Router$new(prefix = "/api", schema = list(query = list(
  type = "object", properties = list(n = list(type = "integer"))
)))
router$add_get("/x", function(request, response) {
  response$text(paste(typeof(request$parameters_query$n),
                      request$parameters_query$n))
})
app_router = Application$new(content_type = "text/plain")
app_router$logger$set_log_level("off")
app_router$mount(router)
r_router = app_router$request("GET", "/api/x", query = list(n = "5"))
expect_equal(r_router$body, "integer 5")
r_router_bad = app_router$request("GET", "/api/x", query = list(n = "abc"))
expect_equal(r_router_bad$status_code, 422L)

cleanup_app()
