# Executable checks for the main API snippets in README.md

app = Application$new()
app$add_get("/health", function(.req, .res) .res$text("OK"))
app$add_post("/addone", function(.req, .res) {
  .res$json(list(x = .req$body$x + 1L))
})
expect_equal(app$process_request(Request$new(path = "/health"))$body, "OK")
r_add = app$process_request(Request$new(
  path = "/addone", method = "POST",
  content_type = "application/json", body = charToRaw('{"x":10}')
))
expect_equal(as.integer(yyjsonr::read_json_raw(r_add$body)$x), 11L)

app_core = Application$new(content_type = "application/json")
app_core$logger$set_log_level("off")
app_core$add_get("/users/{id}", function(.req, .res) {
  id = .req$parameters_path[["id"]]
  if (!nzchar(id)) raise(HTTPError$bad_request(body = "missing id"))
  .res$json(list(id = id))
}, match = "regex")
r_user = app_core$process_request(Request$new(path = "/users/42"))
expect_equal(r_user$status_code, 200L)
expect_equal(yyjsonr::read_json_raw(r_user$body)$id, "42")

app_guard = Application$new(content_type = "application/json")
app_guard$logger$set_log_level("off")
app_guard$guard("auth", function(.req, .res) {
  if (!identical(.req$get_header("authorization"), "Bearer secret")) {
    .res$json(list(error = "unauthorized"), status = 401L)
    return(FALSE)
  }
  TRUE
})
app_guard$add_get("/me", function(.req, .res) .res$json(list(ok = TRUE)),
                  guards = "auth")
expect_equal(app_guard$process_request(Request$new(path = "/me"))$status_code, 401L)
expect_equal(app_guard$process_request(Request$new(
  path = "/me", headers = list("authorization" = "Bearer secret")
))$status_code, 200L)

app_guard$attach(list(
  name = "readme-plugin",
  install = function(app) app$append_middleware(CORSMiddleware$new()),
  worker_setup = function() new.env(parent = emptyenv()),
  on_worker_start = function(state) { state$ready <- TRUE },
  on_shutdown = function(state) { state$ready <- FALSE }
))
expect_equal(app_guard$process_request(Request$new(
  path = "/me", headers = list("authorization" = "Bearer secret")
))$status_code, 200L)

api = Router$new(prefix = "/api/v1", guards = "auth", async = TRUE, timeout = 2)
api$add_get("/users", function(.req, .res) .res$json(list(users = list())))
api$add_post("/predict", function(.reqs, .ctx) lapply(.reqs, function(b) list(ok = TRUE)),
             batch = list(max_size = 32L, max_wait_ms = 5L))
admin = Router$new(prefix = "/admin", guards = "require_admin")
admin$add_get("/stats", function(.req, .res) .res$json(list(ok = TRUE)), async = FALSE)
api$mount(admin)
app_guard$guard("require_admin", function(.req, .res) TRUE)
app_guard$mount(api)

expect_true(is.function(serve))
expect_true(is.function(serve_background))
expect_true(inherits(Router, "R6ClassGenerator"))
expect_true(is.function(ciro_fetch))
expect_true(all(c("url", "timeout", "...", ".req") %in% names(formals(ciro_fetch))))
