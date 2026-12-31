source("setup.R")

# --- default limits are enabled ---
app_def = Application$new(content_type = "text/plain")
priv_def = app_def$.__enclos_env__$private
expect_equal(priv_def$max_body, 1048576)
expect_equal(priv_def$max_headers, 100L)
expect_equal(priv_def$max_header_bytes, 16384L)
expect_equal(priv_def$max_query_params, 256L)
expect_equal(priv_def$max_query_bytes, 8192L)
expect_equal(priv_def$max_multipart_parts, 128L)
expect_equal(priv_def$max_multipart_header_bytes, 8192L)
app_nolim = Application$new(content_type = "text/plain", max_body = NULL,
                            max_multipart_parts = NULL,
                            max_multipart_header_bytes = NULL)
expect_null(app_nolim$.__enclos_env__$private$max_body)
expect_null(app_nolim$.__enclos_env__$private$max_multipart_parts)

# --- form-urlencoded and multipart parsing limits ---
split_default = getOption("Ciro.headers.split", character())
rq_lim = Request$new()
req_form = list(
  method = "POST", uri = "/",
  headers = c("Content-Type" = "application/x-www-form-urlencoded"),
  body = charToRaw("a=1&b=2&c=3")
)
expect_error(
  Ciro:::cpp_set_request(rq_lim, req_form, split_default, max_form_params = 2L),
  "too many form parameters"
)

mp_two = charToRaw(paste0(
  "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\na\r\n",
  "--b\r\nContent-Disposition: form-data; name=\"y\"\r\n\r\nb\r\n",
  "--b--\r\n"
))
expect_equal(length(Ciro:::cpp_parse_multipart_body(mp_two, "b", 2L)$values), 2L)
expect_error(Ciro:::cpp_parse_multipart_body(mp_two, "b", 1L),
             "too many multipart parts")
expect_error(Ciro:::cpp_parse_multipart_body(mp_two, "b", -1L, 5L),
             "multipart header too large")

# --- multipart Content-Disposition parameter parsing and filename* ---
mp_param = charToRaw(paste0(
  "--b\r\n",
  "Content-Disposition: form-data; filename=\"x; name=admin\"; name=\"real\"; ",
  "filename*=\"UTF-8''file%20name.txt\"\r\n",
  "Content-Type: text/plain\r\n\r\nDATA\r\n--b--\r\n"
))
parsed_param = Ciro:::cpp_parse_multipart_body(mp_param, "b")
expect_equal(names(parsed_param$files), "real")
expect_equal(parsed_param$files$real$filename, "file name.txt")
expect_equal(length(parsed_param$values), 0L)

# --- multipart boundary prefix must be a real delimiter ---
mp_prefix = charToRaw(paste0(
  "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\n",
  "line1\r\n--bX\r\nline2\r\n--b--\r\n"
))
parsed_prefix = Ciro:::cpp_parse_multipart_body(mp_prefix, "b")
expect_equal(parsed_prefix$values$x, "line1\r\n--bX\r\nline2")

expect_error(
  Ciro:::cpp_parse_multipart_body(
    charToRaw("--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nvalue\r\n"),
    "b"
  ),
  "Boundary"
)
expect_error(Ciro:::cpp_parse_multipart_boundary("multipart/form-data; boundary=a\r\nb"),
             "Invalid boundary")
expect_error(Ciro:::cpp_parse_multipart_body(mp_two, "bad boundary\x01"),
             "Invalid boundary")

# --- duplicate multipart field names are preserved in order ---
mp_dup = charToRaw(paste0(
  "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\na\r\n",
  "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nb\r\n",
  "--b--\r\n"
))
parsed_dup = Ciro:::cpp_parse_multipart_body(mp_dup, "b")
expect_equal(names(parsed_dup$values), c("x", "x"))
expect_equal(as.character(parsed_dup$values), c("a", "b"))

# --- cookie parsing order/duplicates/trim ---
parsed_cookies = Ciro:::cpp_parse_cookies(c(" a = 1", "b=2", "a=3"))
expect_equal(names(parsed_cookies), c("a", "b"))
expect_equal(parsed_cookies$a, "1")
expect_equal(parsed_cookies$b, "2")

# --- cookie formatting bounds and attribute injection ---
fmt_cookies = Ciro:::cpp_format_cookies
expect_error(
  fmt_cookies(list(list(name = "a", value = "1", max_age = 1e300))),
  "max_age"
)
expect_error(
  fmt_cookies(list(list(name = "a", value = "1", expires = "x; HttpOnly"))),
  "expires"
)
ok_exp = fmt_cookies(list(list(
  name = "a", value = "1", max_age = 2147483647L,
  expires = "Thu, 01 Jan 1970 00:00:00 GMT"
)))
expect_true(grepl("Max-Age=2147483647", ok_exp, fixed = TRUE))

# --- router: shorter prefix fallback, encoded parameters, trailing slash ---
app_router = Application$new(content_type = "text/plain")
app_router$logger$set_log_level("off")
app_router$add_get("/api/{id}", function(request, response) {
  response$set_body(paste0("tpl:", request$get_param_path("id")))
}, match = "regex")
app_router$add_get("/", function(request, response) {
  response$set_body("root-partial")
}, match = "partial")
r_fallback = app_router$process_request(Request$new(path = "/api/x/y"))
expect_equal(r_fallback$status_code, 200L)
expect_equal(r_fallback$body, "root-partial")

app_router2 = Application$new(content_type = "text/plain")
app_router2$logger$set_log_level("off")
app_router2$add_get("/users/{id}", function(request, response) {
  response$set_body(request$get_param_path("id"))
}, match = "regex")
r_encoded = app_router2$process_request(Request$new(path = "/users/a%2Fb"))
expect_equal(r_encoded$status_code, 200L)
expect_equal(r_encoded$body, "a/b")
r_empty = app_router2$process_request(Request$new(path = "/users//x"))
expect_equal(r_empty$status_code, 404L)

app_exact = Application$new(content_type = "text/plain")
app_exact$logger$set_log_level("off")
app_exact$add_get("/foo", function(request, response) response$set_body("foo"))
expect_equal(app_exact$process_request(Request$new(path = "/foo/"))$status_code, 200L)
expect_equal(app_exact$process_request(Request$new(path = "/foo"))$body, "foo")

cleanup_app()
