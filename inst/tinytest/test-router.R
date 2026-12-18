# Public Router groups: prefixes, nested routers, guards and option inheritance

app = Application$new(content_type = "application/json")
app$logger$set_log_level("off")
app$guard("auth", function(.req, .res) {
  if (!identical(.req$get_header("x-auth"), "secret")) {
    .res$set_status_code(401L)
    .res$json(list(error = "auth"))
    return(FALSE)
  }
  TRUE
})
app$guard("admin", function(.req, .res) {
  if (!identical(.req$get_header("x-role"), "admin")) {
    .res$set_status_code(403L)
    .res$json(list(error = "admin"))
    return(FALSE)
  }
  TRUE
})

api = Router$new(prefix = "/api/v1", guards = "auth", async = FALSE, timeout = 2)
api$add_get("/users", function(.req, .res) .res$json(list(path = .req$path)))
api$add_post("/items", function(.req, .res) .res$json(list(path = .req$path)),
             guards = "admin", timeout = 1)
api$add_get("/async", function(.req, .res) .res$json(list(ok = TRUE)), async = TRUE)
api$add_post("/batch", function(reqs, ctx) lapply(reqs, function(b) "ok"),
             async = TRUE, batch = list(max_size = 2L, max_wait_ms = 5L))
api$add_get("/lazy", function(.req, .res) .res$json(list(body = .req$body)),
            async = TRUE, parse_body = FALSE)

admin = Router$new(prefix = "/admin", guards = "admin")
admin$add_get("/stats", function(.req, .res) .res$json(list(stats = TRUE)))
api$mount(admin)

# prefix normalization helper
root = Router$new(prefix = "/api/")
root$add_get("ping", function(.req, .res) .res$text("pong"))

app$mount(api)
app$mount(root)

# normal route with inherited auth guard
r1 = app$process_request(Request$new(path = "/api/v1/users"))
expect_equal(r1$status_code, 401L)
r2 = app$process_request(Request$new(
  path = "/api/v1/users", headers = list("x-auth" = "secret")
))
expect_equal(r2$status_code, 200L)
expect_equal(yyjsonr::read_json_raw(r2$body)$path, "/api/v1/users")

# route-level guard concatenated with router guard (auth -> admin)
r3 = app$process_request(Request$new(
  path = "/api/v1/items", method = "POST", headers = list("x-auth" = "secret")
))
expect_equal(r3$status_code, 403L)
r4 = app$process_request(Request$new(
  path = "/api/v1/items", method = "POST",
  headers = list("x-auth" = "secret", "x-role" = "admin")
))
expect_equal(r4$status_code, 200L)

# nested router inherits parent prefix/guard and appends its own guard
r5 = app$process_request(Request$new(path = "/api/v1/admin/stats"))
expect_equal(r5$status_code, 401L)
r6 = app$process_request(Request$new(
  path = "/api/v1/admin/stats", headers = list("x-auth" = "secret")
))
expect_equal(r6$status_code, 403L)
r7 = app$process_request(Request$new(
  path = "/api/v1/admin/stats",
  headers = list("x-auth" = "secret", "x-role" = "admin")
))
expect_equal(r7$status_code, 200L)
expect_true(isTRUE(yyjsonr::read_json_raw(r7$body)$stats))

# root router with trailing slash prefix normalizes path
r8 = app$process_request(Request$new(path = "/api/ping"))
expect_equal(r8$status_code, 200L)
expect_equal(r8$body, "pong")

# inherited / overridden scalar options are recorded in handler metadata
priv = app$.__enclos_env__$private
# users, items, async, batch, lazy, stats, ping GET+HEAD...
inspect = function(id_name) list(
  async = priv$handler_async[[id_name]],
  timeout = priv$handler_timeout[[id_name]],
  parse_body = priv$handler_parse_body[[id_name]],
  has_batch = !is.null(priv$handler_batch[[id_name]]),
  guards = length(priv$handler_guards[[id_name]] %||% list())
)
meta = lapply(ls(priv$handlers, all.names = TRUE), function(id) inspect(id))
timeouts = vapply(meta, function(x) x$timeout, numeric(1))
expect_true(all(c(2, 1) %in% timeouts))
expect_true(any(vapply(meta, function(x) identical(x$parse_body, FALSE), logical(1))))
expect_true(any(vapply(meta, function(x) x$has_batch, logical(1))))
expect_true(any(vapply(meta, function(x) isTRUE(x$async), logical(1))))
expect_true(any(vapply(meta, function(x) isFALSE(x$async), logical(1))))

# batch route default parse_body = FALSE through Router
batch_meta = meta[[which(vapply(meta, function(x) x$has_batch, logical(1)))[1L]]]
expect_false(batch_meta$parse_body)
# async lazy route has guards inherited (stored for coordinator execution)
lazy_id = NULL
for (id in ls(priv$handlers, all.names = TRUE)) {
  if (isTRUE(priv$handler_async[[id]]) && identical(priv$handler_parse_body[[id]], FALSE) &&
      is.null(priv$handler_batch[[id]])) {
    lazy_id = id
    break
  }
}
expect_true(!is.null(lazy_id))
expect_equal(length(priv$handler_guards[[lazy_id]]), 1L)

# unknown guard name fails early at mount
bad_router = Router$new(prefix = "/bad", guards = "does-not-exist")
bad_router$add_get("/x", function(.req, .res) .res$text("x"))
app_bad = Application$new()
expect_error(app_bad$mount(bad_router), "unknown guard")
expect_error(app_bad$mount(1))
expect_error(Router$new(prefix = 1))

# HEAD route added by Router$add_get is registered
rh = app$process_request(Request$new(path = "/api/v1/users", method = "HEAD",
                                    headers = list("x-auth" = "secret")))
expect_equal(rh$status_code, 200L)
