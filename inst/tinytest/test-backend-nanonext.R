# Tests for the BackendNanonext (nanonext::http_server based backend)

backend = BackendNanonext$new()

# --- set_request: basic GET with query string ---
req = list(
  method = "GET",
  uri = "/hello?name=world&x=1&empty=",
  headers = c("Host" = "127.0.0.1:8080", "Accept" = "*/*", "Accept-Language" = "en-US, en;q=0.9", "X-Multi" = "a, b, c"),
  body = raw()
)
rq = backend$set_request(req)
expect_equal(rq$path, "/hello")
expect_equal(rq$method, "GET")
expect_equal(rq$parameters_query, list(name = "world", x = "1", empty = ""))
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
rq = backend$set_request(req)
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
rq = backend$set_request(req)
expect_equal(rq$parameters_body, list(foo = "bar", a = "b"))

# --- set_request: url encoded values ---
req = list(
  method = "GET",
  uri = "/x?msg=hello+world&p=%2Fpath%2F",
  headers = c("Host" = "h"),
  body = raw()
)
rq = backend$set_request(req)
expect_equal(rq$parameters_query, list(msg = "hello world", p = "/path/"))

# --- set_request: cookies ---
req = list(
  method = "GET",
  uri = "/",
  headers = c("Cookie" = "a=1; b=2"),
  body = raw()
)
rq = backend$set_request(req)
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
writeBin(charToRaw("file-content\n"), tmp)
rs = Response$new(body = c(file = tmp), content_type = "text/plain")
res = backend$convert_response(rs)
expect_equal(res$body, charToRaw(paste0("file-content", "\n")))

# --- convert_response: tmpfile body is deleted after serving ---
tmp = tempfile(fileext = ".txt")
writeBin(charToRaw("tmp-content\n"), tmp)
rs = Response$new(body = c(tmpfile = tmp), content_type = "text/plain")
res = backend$convert_response(rs)
expect_equal(res$body, charToRaw(paste0("tmp-content", "\n")))
expect_false(file.exists(tmp))

# --- convert_response: invalid body ---
rs = Response$new(body = list(not = "serializable-here"))
res = backend$convert_response(rs)
expect_equal(res$status, 500L)

# --- pooled request reuse: changing headers/cookies/body do not leak ---
req1 = list(
  method = "GET",
  uri = "/hello?x=1",
  headers = c("Host" = "h", "Accept-Language" = "en-US, es;q=0.9", "Cookie" = "a=1; b=2"),
  body = raw()
)
rq1 = backend$set_request(req1)
expect_equal(rq1$headers[["accept-language"]], c("en-US", "es;q=0.9"))
expect_equal(rq1$cookies[["a"]], "1")
expect_equal(rq1$cookies[["b"]], "2")
expect_equal(rq1$parameters_query[["x"]], "1")

req2 = list(
  method = "GET",
  uri = "/hello",
  headers = c("Host" = "h"),
  body = raw()
)
rq2 = backend$set_request(req2)
expect_true(identical(rq2, rq1))
expect_null(rq2$headers[["accept-language"]])
expect_equal(length(rq2$cookies), 0L)
expect_equal(length(rq2$parameters_query), 0L)
expect_equal(length(rq2$parameters_body), 0L)
expect_null(rq2$content_type)

req3 = list(
  method = "POST",
  uri = "/form",
  headers = c("Host" = "h", "Content-Type" = "application/x-www-form-urlencoded"),
  body = charToRaw("foo=bar&a=b")
)
rq3 = backend$set_request(req3)
expect_equal(rq3$content_type, "application/x-www-form-urlencoded")
expect_equal(rq3$parameters_body, list(foo = "bar", a = "b"))
rq4 = backend$set_request(req2)
expect_equal(length(rq4$parameters_body), 0L)
expect_null(rq4$content_type)
expect_equal(rq4$body, raw())

# --- pooled request headers are updated when values change ---
req5 = list(
  method = "GET",
  uri = "/hello",
  headers = c("Host" = "other", "Accept-Encoding" = "gzip, br"),
  body = raw()
)
rq5 = backend$set_request(req5)
expect_equal(rq5$headers[["host"]], "other")
expect_equal(rq5$headers[["accept-encoding"]], c("gzip", "br"))

# --- convert_response: cached default headers do not leak custom headers ---
rs_def = Response$new(body = "ok", content_type = "text/plain")
res_def = backend$convert_response(rs_def)
expect_equal(unname(res_def$headers[["Content-Type"]]), "text/plain")

rs_custom = Response$new(body = "ok", content_type = "text/plain")
rs_custom$headers[["X-Custom"]] = "yes"
res_custom = backend$convert_response(rs_custom)
expect_equal(res_custom$headers[["X-Custom"]], "yes")

rs_again = Response$new(body = "ok", content_type = "text/plain")
res_again = backend$convert_response(rs_again)
expect_false("X-Custom" %in% names(res_again$headers))

# --- convert_response: non-character header value falls back to R path ---
rs_num = Response$new(body = "ok", content_type = "text/plain")
rs_num$headers[["X-Num"]] = 10L
res_num = backend$convert_response(rs_num)
expect_equal(res_num$status, 200L)
expect_equal(res_num$headers[["X-Num"]], "10")
