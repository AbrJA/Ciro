source("setup.R")

# --- route registration is atomic on validation/path errors ---
app_atomic = Application$new(content_type = "text/plain")
app_atomic$logger$set_log_level("off")
handler = function(request, response) response$set_body("ok")
app_atomic$add_get("/dup", handler, add_head = FALSE)
n_before = app_atomic$.__enclos_env__$private$route_table$n
expect_error(app_atomic$add_route("/dup", "GET", handler, stream = TRUE))
expect_equal(app_atomic$.__enclos_env__$private$route_table$n, n_before)
expect_false(isTRUE(app_atomic$stream_enabled))
expect_error(app_atomic$add_route("/dup", "GET", handler, async = TRUE))
expect_false(isTRUE(app_atomic$async_enabled))

# --- compiled router pointers are rebuilt lazily, not per route ---
app_lazy = Application$new(content_type = "text/plain")
app_lazy$logger$set_log_level("off")
priv_lazy = app_lazy$.__enclos_env__$private
expect_true(priv_lazy$routes_dirty)
for (i in 1:20) {
  app_lazy$add_get(sprintf("/r%d", i), function(request, response) {
    response$set_body("ok")
  })
}
expect_true(priv_lazy$routes_dirty)
r_first = app_lazy$process_request(Request$new(path = "/r20"))
expect_equal(r_first$status_code, 200L)
expect_false(priv_lazy$routes_dirty)
app_lazy$add_get("/r21", handler)
expect_true(priv_lazy$routes_dirty)
r_new = app_lazy$process_request(Request$new(path = "/r21"))
expect_equal(r_new$status_code, 200L)
expect_equal(r_new$body, "ok")
expect_false(priv_lazy$routes_dirty)

# --- HTTP verb shorthands on Application ---
app_verbs = Application$new(content_type = "text/plain")
app_verbs$logger$set_log_level("off")
for (verb in c("put", "delete", "patch", "options", "head")) {
  fn = app_verbs[[paste0("add_", verb)]]
  expect_true(is.function(fn))
}
app_verbs$add_put("/things", function(request, response) response$set_body("put"))
app_verbs$add_delete("/things", function(request, response) response$set_body("delete"))
app_verbs$add_patch("/things", function(request, response) response$set_body("patch"))
app_verbs$add_options("/things", function(request, response) response$set_body("options"))
app_verbs$add_head("/things", function(request, response) response$set_body("head"))
expect_equal(app_verbs$process_request(Request$new(path = "/things", method = "PUT"))$body, "put")
expect_equal(app_verbs$process_request(Request$new(path = "/things", method = "DELETE"))$body, "delete")
expect_equal(app_verbs$process_request(Request$new(path = "/things", method = "PATCH"))$body, "patch")
expect_equal(app_verbs$process_request(Request$new(path = "/things", method = "OPTIONS"))$body, "options")
expect_equal(app_verbs$process_request(Request$new(path = "/things", method = "HEAD"))$body, "head")

# --- add_get(..., add_head) accepts add_head positionally before ... ---
app_head = Application$new(content_type = "text/plain")
app_head$logger$set_log_level("off")
app_head$add_get("/nohead", handler, "exact", FALSE)
expect_equal(app_head$process_request(Request$new(path = "/nohead"))$body, "ok")
r_head = app_head$process_request(Request$new(path = "/nohead", method = "HEAD"))
expect_equal(r_head$status_code, 405L)
expect_equal(r_head$get_header("Allow"), "GET")

# --- print lists middleware capabilities correctly and unused table columns are gone ---
app_print = Application$new(content_type = "text/plain")
out = capture.output(print(app_print))
expect_true(any(grepl("[request][response]: EncodeDecodeMiddleware", out, fixed = TRUE)))
priv_print = app_print$.__enclos_env__$private
expect_true("method" %in% ls(priv_print$route_table))
expect_true("path" %in% ls(priv_print$route_table))
expect_true("match" %in% ls(priv_print$route_table))
expect_true("schema" %in% ls(priv_print$route_table))
expect_true("openapi" %in% ls(priv_print$route_table))

cleanup_app()
