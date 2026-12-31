# Regression tests for hardening/security/logic fixes

source("setup.R")

# --- static directory path traversal ---
root = tempfile("ciro-static-root-")
dir.create(root, recursive = TRUE)
writeLines("public", file.path(root, "public.txt"))
secret_dir = tempfile("ciro-static-secret-")
dir.create(secret_dir, recursive = TRUE)
secret_file = file.path(secret_dir, "secret.txt")
writeLines("TOP SECRET", secret_file)

app_static = Application$new()
app_static$logger$set_log_level("off")
app_static$add_static("/static", root)
r_ok = app_static$process_request(Request$new(path = "/static/public.txt"))
expect_equal(r_ok$status_code, 200L)
expect_equal(readLines(r_ok$body, n = 1L), "public")

traversal_path = paste0("/static/..", substring(secret_file, nchar(dirname(secret_file)) + 1L))
r_trav = app_static$process_request(Request$new(path = traversal_path))
expect_equal(r_trav$status_code, 404L)

# --- status code coercion and wire conversion ---
r_status = Response$new(body = "x")
r_status$set_status_code(304)
expect_true(is.integer(r_status$status_code))
expect_equal(r_status$status_code, 304L)
backend_test = Ciro:::BackendNanonext$new()
expect_equal(backend_test$convert_response(r_status)$status, 304L)
r_status$status_code = 304
expect_equal(backend_test$convert_response(r_status)$status, 304L)

# --- 204/304 responses are not JSON-encoded ---
app_204 = Application$new(content_type = "application/json")
app_204$logger$set_log_level("off")
app_204$add_get("/empty", function(.req, .res) .res$set_status_code(204L))
app_204$add_get("/cached", function(.req, .res) .res$set_status_code(304L))
expect_null(app_204$process_request(Request$new(path = "/empty"))$body)
expect_null(app_204$process_request(Request$new(path = "/cached"))$body)

# --- multi-value headers and response header validation ---
r_hdr = Response$new(body = "x")
r_hdr$append_header("X-Test", "a")
r_hdr$append_header("X-Test", "b")
expect_equal(backend_test$convert_response(r_hdr)$headers[["X-Test"]], "a, b")
expect_error(r_hdr$set_header("Bad Name", "x"))
expect_error(r_hdr$set_header("X-Test", "bad\r\nInjected: 1"))
expect_error(r_hdr$append_header("X-Test", "bad\nInjected"))
expect_error(r_hdr$set_content_type("text/plain\r\nX: 1"))
expect_error(Response$new(headers = list("Bad Name" = "x")))
expect_error(Response$new(headers = list("X-Test" = "bad\r\nX: 1")))

fmt_headers = Ciro:::cpp_format_headers
expect_error(fmt_headers(list("Bad Name" = "x")), "invalid")
expect_error(fmt_headers(list("X-Test" = "bad\r\nInjected: 1")), "invalid")
expect_equal(fmt_headers(list(a = "1", b = "")), "a: 1")
expect_equal(fmt_headers(list(a = "1", b = "2")), "a: 1\r\nb: 2")

# --- cookie formatting attributes and validation ---
fmt_cookies = Ciro:::cpp_format_cookies
cookies = list(
  list(name = "a", value = "1", expires = "Thu, 01 Jan 1970 00:00:00 GMT",
       max_age = 60, path = "/", domain = "example.com",
       secure = FALSE, http_only = FALSE),
  list(name = "b", value = "2", secure = TRUE, http_only = TRUE)
)
parsed_cookies = strsplit(fmt_cookies(cookies), "\r\n", fixed = TRUE)[[1L]]
expect_equal(parsed_cookies[[1L]],
             "Set-Cookie: a=1; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=60; Path=/; Domain=example.com")
expect_equal(parsed_cookies[[2L]], "Set-Cookie: b=2; Secure; HttpOnly")
expect_error(fmt_cookies(list(list(name = "a", value = "x\r\nInjected: 1"))), "invalid")
expect_error(fmt_cookies(list(list(name = "a;bad", value = "1"))), "invalid")
r_cookie = Response$new()
expect_error(r_cookie$set_cookie("a;bad", "1"))
expect_error(r_cookie$set_cookie("a", "x;y"))
expect_error(r_cookie$set_cookie("a", "1", path = "x\r\ny"))
r_cookie$set_cookie("a", "1", expires = as.POSIXct(0, tz = "GMT"), max_age = 60L,
                    secure = FALSE, http_only = TRUE)
expect_equal(r_cookie$cookies[["a"]]$secure, FALSE)
expect_equal(r_cookie$cookies[["a"]]$http_only, TRUE)
wire_cookie = backend_test$convert_response(r_cookie)$headers[["Set-Cookie"]]
expect_true(grepl("Max-Age=60", wire_cookie, fixed = TRUE))
expect_false(grepl("Secure", wire_cookie, fixed = TRUE))
expect_true(grepl("HttpOnly", wire_cookie, fixed = TRUE))

# --- Request validation, files and printing ---
expect_error(Request$new(path = "no-leading-slash"))
expect_error(Request$new(headers = 1))
r_files = Request$new()
r_files$files = list(f = list(content_type = "text/plain", offset = 1L,
                              length = 3L, filename = "f.txt"))
r_files$body = charToRaw("abc")
f = r_files$get_file("f")
expect_equal(attr(f, "filename"), "f.txt")
expect_equal(attr(f, "content-type"), "text/plain")
out_print = capture.output(print(r_files))
expect_true(any(grepl("Body Files", out_print, fixed = TRUE)))

# --- Basic authentication edge cases and auth middleware matching ---
basic_ok = function(user, password) identical(user, "user") && identical(password, "pa:ss")
backend_basic = AuthBackendBasic$new(basic_ok)
rq_basic = Request$new(headers = list(Authorization = paste(
  "Basic", base64enc::base64encode(charToRaw("user:pa:ss"))
)))
rs_basic = Response$new()
expect_true(backend_basic$authenticate(rq_basic, rs_basic))
rq_empty_pass = Request$new(headers = list(Authorization = paste(
  "Basic", base64enc::base64encode(charToRaw("user:"))
)))
backend_empty_pass = AuthBackendBasic$new(function(u, p) identical(u, "user") && identical(p, ""))
expect_true(backend_empty_pass$authenticate(rq_empty_pass, Response$new()))
rq_empty_header = Request$new(headers = list(Authorization = ""))
e_empty = tryCatch(backend_basic$authenticate(rq_empty_header, Response$new()),
                   error = function(e) e)
expect_equal(e_empty$response$status_code, 401L)
expect_equal(e_empty$response$headers[["WWW-Authenticate"]], "Basic realm=\"Restricted\"")

backend_bearer = AuthBackendBearer$new(function(token) identical(token, "ok"))
rq_bearer_empty = Request$new(headers = list(Authorization = "   "))
e_bearer_empty = tryCatch(backend_bearer$authenticate(rq_bearer_empty, Response$new()),
                          error = function(e) e)
expect_equal(e_bearer_empty$response$headers[["WWW-Authenticate"]], "Bearer")

app_auth_mw = Application$new(middleware = list(
  EncodeDecodeMiddleware$new(),
  AuthMiddleware$new(AuthBackendBasic$new(function(u, p) identical(u, "u") && identical(p, "p")),
                     routes = "/secure/", match = "exact")
))
app_auth_mw$logger$set_log_level("off")
app_auth_mw$add_get("/secure", function(.req, .res) .res$text("ok"))
app_auth_mw$add_get("/secure/extra", function(.req, .res) .res$text("extra"))
r_mw1 = app_auth_mw$process_request(Request$new(path = "/secure"))
expect_equal(r_mw1$status_code, 401L)
r_mw2 = app_auth_mw$process_request(Request$new(path = "/secure/"))
expect_equal(r_mw2$status_code, 401L)
r_mw3 = app_auth_mw$process_request(Request$new(path = "/secure/extra"))
expect_equal(r_mw3$status_code, 200L)

# --- guard must fail closed on non-TRUE returns ---
app_guard = Application$new(content_type = "application/json")
app_guard$logger$set_log_level("off")
app_guard$guard("bad-return", function(.req, .res) {
  .res$set_status_code(403L)
  NULL
})
app_guard$add_get("/guarded", function(.req, .res) .res$json(list(ok = TRUE)),
                  guards = "bad-return")
expect_equal(app_guard$process_request(Request$new(path = "/guarded"))$status_code, 403L)

# --- ContentHandlers form encoding with charset ---
factory = Ciro:::ContentHandlersFactory$new()
dec = factory$get_decode("application/x-www-form-urlencoded; charset=UTF-8")
expect_true(identical(dec, identity))
expect_error(factory$get_decode("multipart/form-datax"))
expect_true(is.raw(factory$get_encode("application/json; charset=bad")(list(a = 1))))

# --- HTTPError helpers ---
expect_equal(HTTPError$error(404L)$body, list(error = "404 Not Found"))
expect_equal(HTTPError$bad_request("msg")$body, "msg")
expect_equal(HTTPError$bad_request(body = "msg")$body, "msg")

# --- logging / utilities ---
lg = Logger$new("off")
expect_false(lg$enabled("off"))
expect_false(Logger$new("info")$enabled("off"))
lg_all = Logger$new("info")
expect_false(lg_all$enabled("all"))
lg_all$set_log_level("all")
expect_true(lg_all$enabled("all"))
expect_true(lg_all$enabled("info"))
expect_equal(names(Ciro:::list_named(2, c("a", "b"))), c("a", "b"))
try_err = try(stop("boom"), silent = TRUE)
tb = Ciro:::get_traceback(try_err)
expect_equal(tb$error, "boom")
expect_true(is.character(tb$call))

# --- OpenAPI helpers ---
expect_equal(Ciro:::openapi_contact(email = "a@b.com")$email, "a@b.com")
expect_equal(Ciro:::openapi_license(url = "https://example.com")$url, "https://example.com")
srv = Ciro:::openapi_server(variables = list(env = list(default = "prod")))
expect_equal(srv$variables$env$default, "prod")

# --- Router matching, normalization and cycles ---
PathRouter_cls = Ciro:::PathRouter
pr = PathRouter_cls$new()
pr$add_path("/users/{id}", "regex", 1L)
expect_null(pr$match_path("/users/users/42"))
matched = pr$match_path("/users/42")
expect_equivalent(matched, 1L)
expect_equal(attr(matched, "parameters_path"), list(id = "42"))
pr$add_path("/{p1}/{p2}", "regex", 2L)
expect_null(pr$match_path("/a/b/c"))
pr2 = PathRouter_cls$new()
pr2$add_path("/test1/{var1}", "regex", 1L)
expect_null(pr2$match_path("/test1/test1/foo"))

app_r = Application$new()
app_r$logger$set_log_level("off")
root_r = Router$new()
root_r$add_get("ping", function(.req, .res) .res$text("pong"))
app_r$mount(root_r)
expect_equal(app_r$process_request(Request$new(path = "/ping"))$body, "pong")
expect_error(root_r$mount(root_r), "cycle|itself")

# --- URL decoding edge cases and raw_slice bounds ---
expect_equal(Ciro:::cpp_url_decode(c("%ZZ", "%", "%A", "%2", "a%00b", "%2F")),
             c("%ZZ", "%", "%A", "%2", "a%00b", "/"))
expect_error(Ciro:::raw_slice(charToRaw("abc"), 0, 1))
expect_error(Ciro:::raw_slice(charToRaw("abc"), 4, 1))
expect_error(Ciro:::raw_slice(charToRaw("abc"), 1, 4))
expect_equal(Ciro:::raw_slice(charToRaw("abc"), 1, 0), raw())
expect_equal(Ciro:::raw_slice(charToRaw("abc"), 2, 2), charToRaw("bc"))

# --- multipart parsing edge cases ---
mp = Ciro:::cpp_parse_multipart_body
expect_equal(Ciro:::cpp_parse_multipart_boundary("multipart/form-data; Boundary=abc"), "abc")
expect_equal(Ciro:::cpp_parse_multipart_boundary("multipart/form-data; boundary=\"abc\"; charset=utf-8"), "abc")
expect_equal(Ciro:::cpp_parse_multipart_boundary("multipart/form-data; boundary= abc "), "abc")
expect_error(Ciro:::cpp_parse_multipart_boundary("multipart/form-data; boundary="), "Boundary")
mp_body = charToRaw(paste0(
  "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n",
  "Content-Type: text/plain\r\n\r\nvalue\r\n--b--\r\n"
))
parsed_mp = mp(mp_body, "b")
expect_equal(parsed_mp$values$x, "value")
malformed = charToRaw("--b\r\nContent-Disposition: form-data; name=x; filename=y\r\n\r\n--b--\r\n")
parsed_bad = tryCatch(mp(malformed, "b"), error = function(e) e)
if (inherits(parsed_bad, "error")) {
  expect_true(TRUE)
} else {
  expect_true(is.null(parsed_bad$files$x) || parsed_bad$files$x$length <= nchar("--b--\r\n"))
}

# --- header parser validation ---
parse_headers = Ciro:::cpp_parse_headers
expect_error(parse_headers("Host : x"))
expect_error(parse_headers(": value"))
expect_error(parse_headers("X-Test: bad\rvalue"))
expect_equal(parse_headers("X-Test: value")[["x-test"]], "value")
unlink(root, recursive = TRUE)
unlink(secret_dir, recursive = TRUE)

# --- CORS and ETag middleware route/error gating ---
app_cors = Application$new(middleware = list(
  EncodeDecodeMiddleware$new(),
  CORSMiddleware$new(routes = "/api", match = "exact")
))
app_cors$logger$set_log_level("off")
app_cors$add_get("/api", function(.req, .res) .res$text("ok"))
app_cors$add_get("/other", function(.req, .res) .res$text("ok"))
r_cors_bad = app_cors$process_request(Request$new(path = "/apifoo"))
expect_false(r_cors_bad$has_header("Access-Control-Allow-Origin"))
r_cors_ok = app_cors$process_request(Request$new(path = "/api"))
expect_equal(r_cors_ok$get_header("Access-Control-Allow-Origin"), "*")
app_cors_err = Application$new(middleware = list(
  EncodeDecodeMiddleware$new(),
  CORSMiddleware$new(routes = "/api", match = "exact")
))
app_cors_err$logger$set_log_level("off")
app_cors_err$add_get("/api", function(.req, .res) {
  .res$set_status_code(500L)
  .res$set_body("fail")
})
r_cors_err = app_cors_err$process_request(Request$new(path = "/api"))
expect_equal(r_cors_err$get_header("Access-Control-Allow-Origin"), "*")

app_etag = Application$new(middleware = list(
  EncodeDecodeMiddleware$new(),
  ETagMiddleware$new(routes = "/data", match = "exact")
))
app_etag$logger$set_log_level("off")
app_etag$add_get("/data", function(.req, .res) .res$set_body("payload"))
app_etag$add_get("/error", function(.req, .res) {
  .res$set_status_code(500L)
  .res$set_body("fail")
})
r_etag = app_etag$process_request(Request$new(path = "/data"))
expect_true(r_etag$has_header("ETag"))
expect_true(r_etag$has_header("Last-Modified"))
r_etag_star = app_etag$process_request(Request$new(
  path = "/data", headers = list("If-None-Match" = "*")
))
expect_equal(r_etag_star$status_code, 304L)
r_etag_baddate = app_etag$process_request(Request$new(
  path = "/data", headers = list("If-Modified-Since" = "not-a-date")
))
expect_equal(r_etag_baddate$status_code, 200L)
r_etag_err = app_etag$process_request(Request$new(path = "/error"))
expect_false(r_etag_err$has_header("ETag"))
r_etag_err2 = app_etag$process_request(Request$new(
  path = "/error", headers = list("If-None-Match" = "*")
))
expect_equal(r_etag_err2$status_code, 500L)
expect_false(r_etag_err2$has_header("ETag"))

# --- CiroServe handle error paths ---
h_empty = CiroServe$new(pids = integer(0), ports = integer(0))
expect_error(h_empty$broadcast("x"), "not available")
expect_error(h_empty$update_shared("x", 1), "not available")
expect_error(h_empty$reload(), "not available")
expect_error(h_empty$stop(timeout = -1))
m_empty = h_empty$metrics(timeout = 0)
expect_equal(m_empty$workers, list())
expect_equal(m_empty$total$in_flight, 0L)
h_bad = CiroServe$new(pids = NA_integer_, ports = 12345L,
                      metrics_urls = "ipc:///nonexistent/ciro-test-metrics")
m_bad = h_bad$metrics(timeout = 0.05)
expect_equal(length(m_bad$workers), 1L)
expect_true(!is.null(m_bad$workers[[1L]]$error))

# --- response printing with cookies ---
r_p = Response$new()
r_p$set_cookie("session", "abc")
expect_silent(invisible(capture.output(print(r_p))))

# --- sync shared state directly through process_request ---
app_sync_shared = Application$new(content_type = "text/plain")
app_sync_shared$logger$set_log_level("off")
app_sync_shared$share("answer", 42L)
app_sync_shared$add_get("/shared", function(.req, .res) {
  .res$text(as.character(.req$context$shared[["answer"]]))
})
r_sync_shared = app_sync_shared$process_request(Request$new(path = "/shared"))
expect_equal(r_sync_shared$status_code, 200L)
expect_equal(r_sync_shared$body, "42")

# --- lazy async body route must not break sync routes in the same app ---
app_hybrid_lazy = Application$new(content_type = "text/plain")
app_hybrid_lazy$logger$set_log_level("off")
app_hybrid_lazy$add_get("/ok", function(.req, .res) .res$text("ok"))
app_hybrid_lazy$add_post("/batch_lazy", function(.reqs, .ctx) {
  lapply(.reqs, function(b) "ok")
}, async = TRUE, parse_body = FALSE,
batch = list(max_size = 2L, max_wait_ms = 5L))
r_hybrid = app_hybrid_lazy$process_request(Request$new(path = "/ok"))
expect_equal(r_hybrid$status_code, 200L)
expect_equal(r_hybrid$body, "ok")

# --- centralized 404 vs 405 + Allow header ---
app_405 = Application$new(content_type = "text/plain")
app_405$logger$set_log_level("off")
app_405$add_get("/health", function(.req, .res) .res$text("ok"))
app_405$add_get("/users/{id}", function(.req, .res) .res$text(.req$get_param_path("id")),
                match = "regex")
app_405$add_post("/items", function(.req, .res) .res$text("item"))
app_405$add_post("/async", function(.req, .res) .res$text("async"), async = TRUE)

r_wrong_method = app_405$process_request(Request$new(path = "/items"))
expect_equal(r_wrong_method$status_code, 405L)
expect_equal(r_wrong_method$get_header("Allow"), "POST")
r_param_method = app_405$process_request(Request$new(
  path = "/users/42", method = "POST"
))
expect_equal(r_param_method$status_code, 405L)
expect_equal(r_param_method$get_header("Allow"), "GET, HEAD")
r_async_method = app_405$process_request(Request$new(path = "/async"))
expect_equal(r_async_method$status_code, 405L)
expect_equal(r_async_method$get_header("Allow"), "POST")
r_missing = app_405$process_request(Request$new(path = "/does-not-exist", method = "POST"))
expect_equal(r_missing$status_code, 404L)
expect_false(r_missing$has_header("Allow"))


# --- RFC quick wins: status code range, 204/1xx Content-Length, Basic realm ---
r_range = Response$new()
expect_error(Response$new(status_code = 600L))
expect_error(r_range$set_status_code(600L))
expect_error(r_range$set_status_code(99L))
expect_error(r_range$set_response(600L, "x"))
r_range$set_status_code(599L)
expect_equal(r_range$status_code, 599L)
r_204 = Response$new(body = "ignored", content_type = "text/plain", status_code = 204L)
wire_204 = backend_test$convert_response(r_204)
expect_equal(wire_204$status, 204L)
expect_false("Content-Length" %in% names(wire_204$headers))
expect_length(wire_204$body, 0L)
r_1xx = Response$new(body = "ignored", content_type = "text/plain", status_code = 100L)
wire_1xx = backend_test$convert_response(r_1xx)
expect_equal(wire_1xx$status, 100L)
expect_false("Content-Length" %in% names(wire_1xx$headers))
expect_length(wire_1xx$body, 0L)
r_304 = Response$new(body = "ignored", content_type = "text/plain", status_code = 304L)
wire_304 = backend_test$convert_response(r_304)
expect_false("Content-Length" %in% names(wire_304$headers))
expect_length(wire_304$body, 0L)
r_200_empty = Response$new(body = NULL, content_type = "text/plain", status_code = 200L)
wire_200_empty = backend_test$convert_response(r_200_empty)
expect_equal(wire_200_empty$headers[["Content-Length"]], "0")

backend_realm = AuthBackendBasic$new(function(u, p) FALSE, realm = "Admin Area")
e_realm = tryCatch(backend_realm$authenticate(Request$new(), Response$new()),
                   error = function(e) e)
expect_equal(e_realm$response$headers[["WWW-Authenticate"]],
             "Basic realm=\"Admin Area\"")


# --- app$request() in-memory helper ---
app_req = Application$new(content_type = "application/json")
app_req$logger$set_log_level("off")
app_req$add_get("/hello/{name}", function(.req, .res) {
  .res$json(list(name = .req$get_param_path("name"),
                 x = .req$get_param_query("x")))
}, match = "regex")
app_req$add_post("/echo", function(.req, .res) .res$json(list(x = .req$body$x)))
r_req_get = app_req$request("get", "/hello/Ana", query = list(x = "1"))
expect_equal(r_req_get$status_code, 200L)
expect_equal(yyjsonr::read_json_raw(r_req_get$body)$name, "Ana")
expect_equal(yyjsonr::read_json_raw(r_req_get$body)$x, "1")
r_req_post = app_req$request("POST", "/echo", body = list(x = 5L))
expect_equal(r_req_post$status_code, 200L)
expect_equal(as.integer(yyjsonr::read_json_raw(r_req_post$body)$x), 5L)
r_req_405 = app_req$request("GET", "/echo")
expect_equal(r_req_405$status_code, 405L)
expect_equal(r_req_405$get_header("Allow"), "POST")
r_req_404 = app_req$request("GET", "/missing")
expect_equal(r_req_404$status_code, 404L)
expect_error(app_req$request("POST", "/echo", body = list(x = 1L),
                             content_type = "text/plain"))
expect_error(app_req$request("BAD", "/hello/Ana"))

# --- TLS configuration normalization ---
expect_null(Ciro:::.normalize_tls(NULL))
empty_cfg = nanonext::tls_config()
expect_identical(Ciro:::.normalize_tls(empty_cfg), empty_cfg)
expect_error(Ciro:::.normalize_tls(list(cert = "/nonexistent/cert.pem",
                                        key = "/nonexistent/key.pem")),
             "does not exist")
expect_error(Ciro:::.normalize_tls(list(cert = "x")), "cert.*key")
expect_error(serve_background(app_req, port = 18999L, workers = 1L,
                              nginx = TRUE, tls = empty_cfg),
             "applied directly to worker listeners")
