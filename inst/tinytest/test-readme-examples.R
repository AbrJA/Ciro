# Executable checks for the main API snippets in README.md

# --- Hello, Ciro ---
app = Application$new()
app$logger$set_log_level("off")
app$add_get("/hello/{name}", function(.req, .res) {
  .res$text(paste("Hello,", .req$parameters_path$name))
}, match = "regex")
r_hello = app$request("GET", "/hello/ada")
expect_equal(r_hello$status_code, 200L)
expect_equal(r_hello$body, "Hello, ada")

# --- Routing & parameters ---
app$add_get("/users/{id}", function(.req, .res) {
  id = .req$parameters_path[["id"]]
  if (!nzchar(id)) raise(HTTPError$bad_request(body = "missing id"))
  .res$json(list(id = id))
}, match = "regex")
r_user = app$request("GET", "/users/42")
expect_equal(r_user$status_code, 200L)
expect_equal(yyjsonr::read_json_raw(r_user$body)$id, "42")

# --- JSON + schema validation ---
app$add_post("/users", function(.req, .res) {
  .res$json(list(id = 1L, name = .req$body$name), status = 201L)
}, schema = list(
  body = list(type = "object", required = "name",
              properties = list(name = list(type = "string", minLength = 2L)))
), openapi = list(summary = "Create user", tags = list("users")))
r_created = app$request("POST", "/users", body = list(name = "Ada"))
expect_equal(r_created$status_code, 201L)
created = yyjsonr::read_json_raw(r_created$body)
expect_equal(as.integer(created$id), 1L)
expect_equal(created$name, "Ada")
expect_equal(app$request("POST", "/users", body = list(name = "A"))$status_code, 422L)

# --- OpenAPI + docs UI ---
app$openapi_config(info = list(title = "My API", version = "1.0.0"))
app$add_openapi("/openapi.json")
app$add_docs("/docs")
r_spec = app$request("GET", "/openapi.json")
expect_equal(r_spec$status_code, 200L)
spec = yyjsonr::read_json_str(r_spec$body)
expect_equal(spec$info$title, "My API")
expect_true("/users" %in% names(spec$paths))
expect_equal(app$request("GET", "/docs")$status_code, 200L)

# --- Guards ---
app$guard("auth", function(.req, .res) {
  ok = identical(.req$get_header("authorization"), "Bearer secret")
  if (!ok) .res$json(list(error = "unauthorized"), status = 401L)
  ok
})
app$add_get("/me", function(.req, .res) .res$json(list(ok = TRUE)), guards = "auth")
expect_equal(app$request("GET", "/me")$status_code, 401L)
expect_equal(app$request("GET", "/me",
                         headers = list(Authorization = "Bearer secret"))$status_code,
             200L)

# --- Streaming (SSE) route registration ---
app$add_get("/events", function(.req, .res) {
  .res$set_content_type("text/event-stream")
  .res$set_stream(function(stream) {
    stream$send(nanonext::format_sse(data = "hello", id = "1"))
    stream$close()
  })
}, stream = TRUE)
expect_equal(app$request("GET", "/events")$status_code, 200L)

# --- Cheat sheet API ---
app$append_middleware(CORSMiddleware$new())
app$append_middleware(ETagMiddleware$new())
app$append_middleware(CompressionMiddleware$new(min_size = 1024))
app$append_middleware(RateLimitMiddleware$new(limit = 100, window = 60))
app$append_middleware(AuthMiddleware$new(AuthBackendBearer$new(function(token) TRUE),
                                         routes = "/admin"))
app$add_metrics("/metrics")
app$worker_setup(function() new.env(parent = emptyenv()))
app$on_worker_start(function(state) TRUE)
app$on_shutdown(function(state) TRUE)
rtr = Router$new(prefix = "/api/v1")
app$mount(rtr)
app$attach(list(name = "readme-demo", install = function(app) invisible(NULL)))
expect_true(is.function(serve))
expect_true(is.function(serve_background))
expect_true(inherits(Router, "R6ClassGenerator"))

cleanup_app()
