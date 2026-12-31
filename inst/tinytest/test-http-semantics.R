source("setup.R")

# --- empty JSON (and other) bodies are not decoded / rejected ---
app_empty = Application$new(content_type = "text/plain")
app_empty$logger$set_log_level("off")
app_empty$add_post("/noop", function(request, response) {
  response$set_body("ok")
})
r_empty1 = app_empty$process_request(Request$new(
  path = "/noop", method = "POST",
  body = raw(0), content_type = "application/json"
))
expect_equal(r_empty1$status_code, 200L)
expect_equal(r_empty1$body, "ok")
r_empty2 = app_empty$process_request(Request$new(
  path = "/noop", method = "POST",
  body = NULL, content_type = "application/json"
))
expect_equal(r_empty2$status_code, 200L)

# --- sync handlers returning a Response (fast path, full path, expanded) ---
app_ret = Application$new(content_type = "text/plain")
app_ret$logger$set_log_level("off")
app_ret$add_get("/new", function(request, response) {
  Response$new(body = "fresh", status_code = 201L)
})
app_ret$add_get("/plain", function(request, response) {
  response$set_body("plain-ok")
})
r_new = app_ret$process_request(Request$new(path = "/new"))
expect_equal(r_new$status_code, 201L)
expect_equal(r_new$body, "fresh")
old_tb = getOption("Ciro.runtime.traceback", FALSE)
options(Ciro.runtime.traceback = TRUE)
r_plain = app_ret$process_request(Request$new(path = "/plain"))
expect_equal(r_plain$status_code, 200L)
expect_equal(r_plain$body, "plain-ok")
r_new2 = app_ret$process_request(Request$new(path = "/new"))
expect_equal(r_new2$status_code, 201L)
expect_equal(r_new2$body, "fresh")
options(Ciro.runtime.traceback = old_tb)

mw_custom = Middleware$new(
  process_request = function(request, response) TRUE,
  process_response = function(request, response) {
    response$set_header("X-MW", "1")
    TRUE
  },
  id = "custom"
)
app_ret_mw = Application$new(content_type = "text/plain",
                             middleware = list(EncodeDecodeMiddleware$new(), mw_custom))
app_ret_mw$logger$set_log_level("off")
app_ret_mw$add_get("/new", function(request, response) {
  Response$new(body = "mw-fresh", status_code = 202L)
})
r_new_mw = app_ret_mw$process_request(Request$new(path = "/new"))
expect_equal(r_new_mw$status_code, 202L)
expect_equal(r_new_mw$body, "mw-fresh")
expect_equal(r_new_mw$get_header("X-MW"), "1")

# --- Response headers are case-insensitive and managed headers validated ---
r_hdr = Response$new()
r_hdr$set_header("X-Test", "a")
expect_equal(r_hdr$get_header("x-test"), "a")
expect_true(r_hdr$has_header("X-TEST"))
r_hdr$set_header("x-test", "b")
expect_equal(r_hdr$get_header("X-Test"), "b")
r_hdr$append_header("X-Test", "c")
expect_equal(r_hdr$get_header("x-test"), c("b", "c"))
r_hdr$delete_header("X-TEST")
expect_false(r_hdr$has_header("x-test"))
expect_error(Response$new(headers = list("Content-Length" = "10")), "managed")
expect_error(Response$new(headers = list("Connection" = "close")), "managed")
expect_warning(r_hdr$set_header("Transfer-Encoding", "chunked"), "managed")
expect_false(r_hdr$has_header("Transfer-Encoding"))
expect_error(r_hdr$set_header("X-Test", "bad\x01value"))
r_hdr$set_header("X-Tab", "a\tb")

old_asserts = getOption("Ciro.runtime.asserts", TRUE)
options(Ciro.runtime.asserts = FALSE)
expect_error(r_hdr$set_status_code(600L))
expect_error(r_hdr$set_status_code(99L))
expect_error(r_hdr$set_response(600L, "x"))
expect_error(r_hdr$set_content_type("not-a-media-type"))
expect_error(Response$new(status_code = 700L))
options(Ciro.runtime.asserts = old_asserts)

# --- CORS: allowlist, credentials, expose headers, multi requested headers ---
app_cors2 = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  CORSMiddleware$new(
    routes = "/api", match = "partial",
    allow_origin = c("https://app.example"),
    allow_credentials = TRUE,
    expose_headers = c("X-Total", "X-Next")
  )
))
app_cors2$logger$set_log_level("off")
app_cors2$add_get("/api/data", function(request, response) {
  response$set_body("cors-ok")
})
app_cors2$add_route("/api/data", "OPTIONS", function(request, response) {
  response$set_header("Allow", "GET, OPTIONS")
  response$set_body("")
})
r_cors_ok = app_cors2$process_request(Request$new(
  path = "/api/data", headers = list(Origin = "https://app.example")
))
expect_equal(r_cors_ok$status_code, 200L)
expect_equal(r_cors_ok$get_header("Access-Control-Allow-Origin"), "https://app.example")
expect_equal(r_cors_ok$get_header("Access-Control-Allow-Credentials"), "true")
expect_equal(r_cors_ok$get_header("Access-Control-Expose-Headers"), "X-Total, X-Next")
expect_true("Origin" %in% strsplit(r_cors_ok$get_header("Vary"), ", ")[[1L]])
r_cors_evil = app_cors2$process_request(Request$new(
  path = "/api/data", headers = list(Origin = "https://evil.example")
))
expect_false(r_cors_evil$has_header("Access-Control-Allow-Origin"))
r_preflight = app_cors2$process_request(Request$new(
  path = "/api/data", method = "OPTIONS",
  headers = list(
    Origin = "https://app.example",
    "Access-Control-Request-Method" = "GET",
    "Access-Control-Request-Headers" = c("X-One", "X-Two")
  )
))
expect_equal(r_preflight$status_code, 200L)
expect_equal(r_preflight$get_header("Access-Control-Allow-Headers"), "X-One, X-Two")
expect_equal(r_preflight$get_header("Access-Control-Allow-Methods"), "GET, OPTIONS")
expect_false(r_preflight$has_header("Allow"))
expect_error(CORSMiddleware$new(allow_origin = "*", allow_credentials = TRUE))

app_cors_err = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  CORSMiddleware$new(routes = "/api", match = "exact")
))
app_cors_err$logger$set_log_level("off")
app_cors_err$add_get("/api", function(request, response) {
  response$set_status_code(500L)
  response$set_body("fail")
})
r_cors_err = app_cors_err$process_request(Request$new(path = "/api"))
expect_equal(r_cors_err$get_header("Access-Control-Allow-Origin"), "*")

# --- ETag: strong/weak comparison, methods, sensitivity, no locale mutation ---
locale_before = Sys.getlocale("LC_TIME")
app_etag2 = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  ETagMiddleware$new(routes = "/data", match = "exact")
))
expect_equal(Sys.getlocale("LC_TIME"), locale_before)
app_etag2$logger$set_log_level("off")
app_etag2$add_get("/data", function(request, response) response$set_body("payload"))
app_etag2$add_post("/data", function(request, response) response$set_body("posted"))
app_etag2$add_get("/cookie", function(request, response) {
  response$set_cookie("sid", "1")
  response$set_body("ck")
})
app_etag2$add_get("/nostore", function(request, response) {
  response$set_header("Cache-Control", "no-store")
  response$set_body("secret")
})
r_etag = app_etag2$process_request(Request$new(path = "/data"))
etag_val = r_etag$get_header("ETag")
expect_true(grepl('^".*"$', etag_val))
expect_equal(r_etag$get_header("Last-Modified") |> class(), "character")
expect_equal(
  app_etag2$process_request(Request$new(
    path = "/data", headers = list("If-None-Match" = paste0("W/", etag_val))
  ))$status_code,
  304L
)
expect_equal(
  app_etag2$process_request(Request$new(
    path = "/data", headers = list("If-Match" = paste0("W/", etag_val))
  ))$status_code,
  412L
)
expect_equal(
  app_etag2$process_request(Request$new(
    path = "/data", headers = list("If-Match" = etag_val)
  ))$status_code,
  200L
)
future_http_date = Ciro:::.http_date_format(as.POSIXct(Sys.time() + 86400, tz = "GMT"))
expect_equal(
  app_etag2$process_request(Request$new(
    path = "/data", method = "POST",
    headers = list("If-Modified-Since" = future_http_date)
  ))$status_code,
  200L
)
expect_false(
  app_etag2$process_request(Request$new(path = "/cookie"))$has_header("ETag")
)
expect_false(
  app_etag2$process_request(Request$new(path = "/nostore"))$has_header("ETag")
)
expect_false(
  app_etag2$process_request(Request$new(
    path = "/data", headers = list(Authorization = "Bearer x")
  ))$has_header("ETag")
)
expect_equal(Ciro:::.etag_parse(c('"a,b", "c"'))$value, c("a,b", "c"))
expect_true(Ciro:::.is_timeout_error(simpleError("5 | Timed out")))

cleanup_app()
