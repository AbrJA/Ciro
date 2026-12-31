source("setup.R")

app = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  CompressionMiddleware$new(min_size = 16L)
))
app$logger$set_log_level("off")
payload = strrep("hello world ", 30L)
app$add_get("/big", function(request, response) response$set_body(payload))
app$add_get("/small", function(request, response) response$set_body("tiny"))
app$add_get("/json", function(request, response) response$json(list(x = payload)))
app$add_get("/already", function(request, response) {
  response$set_header("Content-Encoding", "br")
  response$set_body(payload)
})
app$add_get("/binary", function(request, response) {
  response$set_content_type("image/png")
  response$set_body(charToRaw(payload))
})
app$add_get("/nostore", function(request, response) {
  response$set_header("Cache-Control", "no-transform")
  response$set_body(payload)
})
app$add_get("/stream", function(request, response) {
  response$set_stream(function(stream) { stream$send("chunk"); stream$close() })
}, stream = TRUE)

r_gz = app$request("GET", "/big", headers = list("Accept-Encoding" = "gzip"))
expect_equal(r_gz$status_code, 200L)
expect_equal(r_gz$get_header("Content-Encoding"), "gzip")
expect_true("Accept-Encoding" %in% trimws(strsplit(r_gz$get_header("Vary"), ",")[[1L]]))
expect_true(is.raw(r_gz$body))
expect_equal(rawToChar(memDecompress(r_gz$body, "gzip")), payload)

# no Accept-Encoding / q=0 / small body
r_no = app$request("GET", "/big")
expect_false(r_no$has_header("Content-Encoding"))
expect_equal(r_no$body, payload)
r_q0 = app$request("GET", "/big", headers = list("Accept-Encoding" = "gzip;q=0"))
expect_false(r_q0$has_header("Content-Encoding"))
expect_equal(r_q0$body, payload)
r_small = app$request("GET", "/small", headers = list("Accept-Encoding" = "gzip"))
expect_false(r_small$has_header("Content-Encoding"))
expect_equal(r_small$body, "tiny")

# JSON gets encoded first then compressed
r_json = app$request("GET", "/json", headers = list("Accept-Encoding" = "br, gzip;q=0.8"))
expect_equal(r_json$get_header("Content-Encoding"), "gzip")
decoded = yyjsonr::read_json_str(rawToChar(memDecompress(r_json$body, "gzip")))
expect_equal(decoded$x, payload)

# already encoded / binary / no-transform / streaming skip
expect_false(app$request("GET", "/already",
  headers = list("Accept-Encoding" = "gzip"))$get_header("Content-Encoding") == "gzip")
r_bin = app$request("GET", "/binary", headers = list("Accept-Encoding" = "gzip"))
expect_false(r_bin$has_header("Content-Encoding"))
r_nt = app$request("GET", "/nostore", headers = list("Accept-Encoding" = "gzip"))
expect_false(r_nt$has_header("Content-Encoding"))

# ETag + compression: ETag hashes compressed representation
app_both = Application$new(content_type = "application/json", middleware = list(
  EncodeDecodeMiddleware$new(),
  ETagMiddleware$new(routes = "/data", match = "exact"),
  CompressionMiddleware$new(min_size = 16L)
))
app_both$logger$set_log_level("off")
app_both$add_get("/data", function(request, response) {
  response$json(list(value = payload))
})
r_both = app_both$request("GET", "/data", headers = list("Accept-Encoding" = "gzip"))
expect_equal(r_both$get_header("Content-Encoding"), "gzip")
expected_etag = paste0('"', digest::digest(r_both$body, algo = "sha256"), '"')
expect_equal(r_both$get_header("ETag"), expected_etag)
r_both_cached = app_both$request("GET", "/data", headers = list(
  "Accept-Encoding" = "gzip", "If-None-Match" = expected_etag
))
expect_equal(r_both_cached$status_code, 304L)

cleanup_app()
