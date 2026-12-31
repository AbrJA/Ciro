source("setup.R")

# --- middleware stages: pre before decode, post_encode after encode ---
events = character(0)
mw_default = Middleware$new(
  process_request = function(request, response) {
    events <<- c(events, "default-req")
    expect_equal(request$body, list(a = 1L))
    TRUE
  },
  process_response = function(request, response) {
    events <<- c(events, "default-resp")
    TRUE
  },
  id = "default"
)
mw_pre = Middleware$new(
  process_request = function(request, response) {
    events <<- c(events, "pre-req")
    expect_true(is.raw(request$body))
    TRUE
  },
  process_response = function(request, response) {
    events <<- c(events, "pre-resp")
    TRUE
  },
  id = "pre",
  stage = "pre"
)
mw_post = Middleware$new(
  process_request = function(request, response) {
    events <<- c(events, "post-req")
    TRUE
  },
  process_response = function(request, response) {
    events <<- c(events, "post-resp")
    expect_true(is.raw(response$body))
    TRUE
  },
  id = "post",
  stage = "post_encode"
)
app_stage = Application$new(
  content_type = "application/json",
  middleware = list(EncodeDecodeMiddleware$new(), mw_default, mw_pre, mw_post)
)
app_stage$logger$set_log_level("off")
app_stage$add_post("/x", function(request, response) {
  events <<- c(events, "handler")
  response$set_body(list(ok = TRUE))
})
rs_stage = app_stage$process_request(Request$new(
  path = "/x", method = "POST",
  body = charToRaw('{"a": 1}'), content_type = "application/json"
))
expect_equal(rs_stage$status_code, 200L)
expect_equal(events, c("pre-req", "default-req", "post-req", "handler",
                       "pre-resp", "default-resp", "post-resp"))

# existing default middleware order is preserved
events2 = character(0)
mk = function(id) Middleware$new(
  process_request = function(request, response) {
    events2 <<- c(events2, paste0("req-", id)); TRUE
  },
  process_response = function(request, response) {
    events2 <<- c(events2, paste0("resp-", id)); TRUE
  },
  id = id
)
app_order = Application$new(content_type = "text/plain",
                            middleware = list(EncodeDecodeMiddleware$new(), mk("a"), mk("b")))
app_order$logger$set_log_level("off")
app_order$add_get("/x", function(request, response) {
  events2 <<- c(events2, "handler"); response$set_body("ok")
})
rs_order = app_order$process_request(Request$new(path = "/x"))
expect_equal(events2, c("req-a", "req-b", "handler", "resp-b", "resp-a"))

# --- Accept-Encoding q-value parsing ---
expect_equal(Ciro:::.parse_q_list("gzip, deflate;q=0.5, br;q=0")$token,
             c("gzip", "deflate", "br"))
expect_equal(Ciro:::.parse_q_list("gzip, deflate;q=0.5, br;q=0")$q,
             c(1, 0.5, 0))
expect_equal(Ciro:::.encoding_q("gzip, br;q=0.8", "gzip"), 1)
expect_equal(Ciro:::.encoding_q("gzip;q=0, br", "gzip"), 0)
expect_true(Ciro:::.accepts_encoding("br, gzip;q=0.5", "gzip"))
expect_false(Ciro:::.accepts_encoding("gzip;q=0", "gzip"))
expect_true(Ciro:::.accepts_encoding("*;q=0.5", "gzip"))
expect_equal(Ciro:::.encoding_q(NULL, "gzip"), 0)
expect_equal(Ciro:::.encoding_q("", "identity"), 0)

# --- Request remote addr fields and Backend population ---
rq_remote = Request$new(remote_addr = "203.0.113.5", remote_port = 1234L)
expect_equal(rq_remote$remote_addr, "203.0.113.5")
expect_equal(rq_remote$remote_port, 1234L)
rq_remote$reset()
expect_null(rq_remote$remote_addr)
backend_remote = Ciro:::BackendNanonext$new()
rq_backend = backend_remote$set_request(list(
  method = "GET", uri = "/", headers = character(0), body = raw(),
  remote_addr = "198.51.100.7", remote_port = "4321"
))
expect_equal(rq_backend$remote_addr, "198.51.100.7")
expect_equal(rq_backend$remote_port, 4321L)
rq_backend2 = backend_remote$set_request(list(
  method = "GET", uri = "/", headers = character(0), body = raw()
))
expect_null(rq_backend2$remote_addr)

# --- schema validator core ---
schema = list(
  type = "object",
  required = c("name", "age"),
  properties = list(
    name = list(type = "string", minLength = 2, maxLength = 10),
    age = list(type = "integer", minimum = 0, maximum = 150),
    email = list(type = "string", format = "email"),
    tags = list(type = "array", items = list(type = "string"), minItems = 1),
    role = list(enum = c("user", "admin")),
    kind = list(type = c("string", "null"))
  ),
  additionalProperties = FALSE
)
ok_val = list(name = "Ana", age = 30L, email = "a@b.com",
              tags = list("x"), role = "user", kind = NULL)
res_ok = Ciro:::.schema_validate(ok_val, schema)
expect_true(res_ok$valid)

bad = Ciro:::.schema_validate(list(name = "A", age = 200L, email = "bad",
                            tags = list(), role = "root", extra = 1L), schema)
expect_false(bad$valid)
paths = vapply(bad$errors, `[[`, character(1), "path")
expect_true("#/name" %in% paths)
expect_true("#/age" %in% paths)
expect_true("#/email" %in% paths)
expect_true("#/tags" %in% paths)
expect_true("#/role" %in% paths)
expect_true("#/extra" %in% paths)

root = list(
  "$defs" = list(
    id = list(type = "integer", minimum = 1),
    user = list(type = "object", required = "id",
                properties = list(id = list(`$ref` = "#/$defs/id")))
  )
)
expect_true(Ciro:::.schema_validate(5L, list(`$ref` = "#/$defs/id"), root)$valid)
expect_false(Ciro:::.schema_validate(0L, list(`$ref` = "#/$defs/id"), root)$valid)
expect_true(Ciro:::.schema_validate(list(id = 2L), list(`$ref` = "#/$defs/user"), root)$valid)
expect_false(Ciro:::.schema_validate(list(id = 0L), list(`$ref` = "#/$defs/user"), root)$valid)
expect_false(Ciro:::.schema_validate(c(1L, 2L), list(type = "integer", enum = list(1L)))$valid)
expect_true(Ciro:::.schema_validate(3L, list(oneOf = list(list(type = "string"),
                                                   list(type = "integer"))))$valid)
expect_false(Ciro:::.schema_validate(3L, list(oneOf = list(list(type = "integer"),
                                                    list(minimum = 0))))$valid)
expect_true(Ciro:::.schema_validate(3L, list(anyOf = list(list(type = "string"),
                                                   list(type = "integer"))))$valid)
expect_true(Ciro:::.schema_validate("x", list(allOf = list(list(type = "string"),
                                                    list(minLength = 1))))$valid)
expect_equal(Ciro:::.schema_coerce("42", list(type = "integer")), 42L)
expect_equal(Ciro:::.schema_coerce("3.5", list(type = "number")), 3.5)
expect_equal(Ciro:::.schema_coerce("true", list(type = "boolean")), TRUE)
expect_equal(Ciro:::.schema_coerce("abc", list(type = "string")), "abc")

cleanup_app()
