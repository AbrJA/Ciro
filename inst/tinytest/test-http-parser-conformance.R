source("setup.R")

backend = Ciro:::BackendNanonext$new()

# --- Content-Type: case-insensitive media type with parameters ---
form_body = charToRaw("a=1&b=hello+world&empty=")
rq_form = backend$set_request(list(
  method = "POST", uri = "/form",
  headers = c("Content-Type" = "Application/X-WWW-Form-Urlencoded; charset=UTF-8"),
  body = form_body
))
expect_equal(rq_form$parameters_body, list(a = "1", b = "hello world", empty = ""))

mp_body = charToRaw(paste0(
  "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\n",
  "a+b%20c\r\n--b--\r\n"
))
rq_mp = backend$set_request(list(
  method = "POST", uri = "/mp",
  headers = c("Content-Type" = "Multipart/Form-Data; boundary=b"),
  body = mp_body
))
expect_equal(rq_mp$parameters_body$x, "a+b%20c")
expect_equal(rq_mp$content_type, "Multipart/Form-Data; boundary=b")

# --- header splitting: OWS trim, quote-aware commas, cookie semicolons ---
rq_hdr = backend$set_request(list(
  method = "GET", uri = "/",
  headers = c(
    "Accept" = " text/html , application/json ;q=0.5 ",
    "If-Match" = "\"a,b\", \"c\"",
    "Cookie" = "a=1; b=2",
    "X-Trim" = "  value  "
  ),
  body = raw()
))
expect_equal(rq_hdr$headers[["accept"]], c("text/html", "application/json ;q=0.5"))
expect_equal(rq_hdr$headers[["if-match"]], c("\"a,b\"", "\"c\""))
expect_equal(rq_hdr$headers[["cookie"]], c("a=1", "b=2"))
expect_equal(rq_hdr$headers[["x-trim"]], "value")
expect_equal(rq_hdr$cookies, list(a = "1", b = "2"))

# --- duplicate headers are merged deterministically ---
rq_dup = backend$set_request(list(
  method = "GET", uri = "/",
  headers = structure(
    c("one", "two", "a=1", "b=2"),
    names = c("X-Dup", "X-Dup", "Cookie", "Cookie")
  ),
  body = raw()
))
expect_equal(rq_dup$headers[["x-dup"]], "one, two")
expect_equal(rq_dup$headers[["cookie"]], c("a=1", "b=2"))
expect_equal(rq_dup$cookies, list(a = "1", b = "2"))

# --- invalid headers are dropped by the production parser ---
rq_bad = backend$set_request(list(
  method = "GET", uri = "/",
  headers = structure(
    c("ok", "bad\r\nvalue"),
    names = c("Good-Header", "Bad Name")
  ),
  body = raw()
))
expect_equal(rq_bad$headers[["good-header"]], "ok")
expect_null(rq_bad$headers[["bad name"]])

# --- slow reference parser uses the same splitting rules ---
parse_headers = Ciro:::cpp_parse_headers
split_default = getOption("Ciro.headers.split", character())
parsed = parse_headers(paste(
  "Accept: text/html, application/json",
  "If-Match: \"a,b\", \"c\"",
  "Cookie: a=1; b=2",
  "X-Dup: one",
  "X-Dup: two",
  sep = "\r\n"
), split_default)
expect_equal(parsed[["accept"]], c("text/html", "application/json"))
expect_equal(parsed[["if-match"]], c("\"a,b\"", "\"c\""))
expect_equal(parsed[["cookie"]], c("a=1", "b=2"))
expect_equal(parsed[["x-dup"]], "one, two")

# --- malformed names attributes do not crash C++ fillers ---
rq_mal = Request$new()
data_mal = list(path = "/x", headers = list())
attr(data_mal, "names") = 1L
expect_silent(Ciro:::cpp_fill_request_from_data(rq_mal, data_mal))
expect_null(rq_mal$path)

cleanup_app()
