# Tests for the BackendNanonext (nanonext::http_server based backend)

backend = BackendNanonext$new()

# --- set_request: basic GET with query string ---
req = list(
  method = "GET",
  uri = "/hello?name=world&x=1&empty=",
  headers = c("Host" = "127.0.0.1:8080", "Accept" = "*/*", "Accept-Language" = "en-US, en;q=0.9", "X-Multi" = "a, b, c"),
  body = raw()
)
rq = backend$set_request(Application$new(), req)
expect_equal(rq$path, "/hello")
expect_equal(rq$method, "GET")
expect_equal(rq$parameters_query, list(name = "world", x = "1"))
expect_equal(rq$headers[["host"]], "127.0.0.1:8080")
# comma-separated headers from the standard split list are split
expect_equal(rq$headers[["accept-language"]], c("en-US", "en;q=0.9"))
# custom headers are not split
expect_equal(rq$headers[["x-multi"]], "a, b, c")

# --- set_request: POST with JSON body ---
req = list(
  method = "POST",
  uri = "/json",
  headers = c("Content-Type" = "application/json"),
  body = charToRaw('{"a": 1}')
)
rq = backend$set_request(Application$new(), req)
expect_equal(rq$method, "POST")
expect_equal(rq$content_type, "application/json")
expect_equal(rq$body, charToRaw('{"a": 1}'))

# --- set_request: form urlencoded body ---
req = list(
  method = "POST",
  uri = "/form",
  headers = c("Content-Type" = "application/x-www-form-urlencoded"),
  body = charToRaw("foo=bar&a=b")
)
rq = backend$set_request(Application$new(), req)
expect_equal(rq$parameters_body, list(foo = "bar", a = "b"))

# --- set_request: url encoded values ---
req = list(
  method = "GET",
  uri = "/x?msg=hello+world&p=%2Fpath%2F",
  headers = c("Host" = "h"),
  body = raw()
)
rq = backend$set_request(Application$new(), req)
expect_equal(rq$parameters_query, list(msg = "hello world", p = "/path/"))

# --- set_request: cookies ---
req = list(
  method = "GET",
  uri = "/",
  headers = c("Cookie" = "a=1; b=2"),
  body = raw()
)
rq = backend$set_request(Application$new(), req)
expect_equal(rq$cookies[["a"]], "1")
expect_equal(rq$cookies[["b"]], "2")

# --- convert_response: basic ---
rs = Response$new(body = "OK", content_type = "text/plain", status_code = 200L)
res = backend$convert_response(rs)
expect_equal(res$status, 200L)
expect_equal(res$body, "OK")
expect_true("Content-Type" %in% names(res$headers))
expect_equal(res$headers[["Content-Type"]], "text/plain")

# --- convert_response: raw body ---
rs = Response$new(body = charToRaw("abc"), content_type = "application/octet-stream")
res = backend$convert_response(rs)
expect_equal(res$body, charToRaw("abc"))

# --- convert_response: cookies ---
rs = Response$new(body = "OK")
rs$set_cookie("session", "123")
res = backend$convert_response(rs)
expect_true("Set-Cookie" %in% names(res$headers))
expect_true(grepl("session=123", res$headers[["Set-Cookie"]], fixed = TRUE))

# --- convert_response: file body ---
tmp = tempfile(fileext = ".txt")
writeLines("file-content", tmp)
rs = Response$new(body = c(file = tmp), content_type = "text/plain")
res = backend$convert_response(rs)
expect_equal(res$body, charToRaw(paste0("file-content", "\n")))

# --- convert_response: tmpfile body is deleted after serving ---
tmp = tempfile(fileext = ".txt")
writeLines("tmp-content", tmp)
rs = Response$new(body = c(tmpfile = tmp), content_type = "text/plain")
res = backend$convert_response(rs)
expect_equal(res$body, charToRaw(paste0("tmp-content", "\n")))
expect_false(file.exists(tmp))

# --- convert_response: invalid body ---
rs = Response$new(body = list(not = "serializable-here"))
res = backend$convert_response(rs)
expect_equal(res$status, 500L)
