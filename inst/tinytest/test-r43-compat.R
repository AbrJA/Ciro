source("setup.R")

# --- R 4.3 compatibility: %||% is not part of base R before 4.4.0 ---
expect_true(exists("%||%", envir = asNamespace("Ciro"), inherits = FALSE))
expect_identical(Ciro:::`%||%`(NULL, "default"), "default")
expect_identical(Ciro:::`%||%`("value", "default"), "value")
expect_null(Ciro:::`%||%`(NULL, NULL))

# openapi_spec() relies on %||% internally and must work on every supported R
app_spec = Application$new()
app_spec$logger$set_log_level("off")
app_spec$add_get("/ping", function(request, response) response$text("pong"))
spec = app_spec$openapi_spec()
expect_true(is.list(spec))
expect_equal(spec$openapi, "3.1.0")
expect_true("/ping" %in% names(spec$paths))

# --- character bodies under non-fast-listed content types ---
# The file-path check in EncodeDecodeMiddleware must not mis-handle unnamed
# scalar bodies (names() is NULL) and file/tmpfile bodies must stay untouched.
app = Application$new(content_type = "application/json")
app$logger$set_log_level("off")
app$add_get("/str", function(request, response) {
  response$set_content_type("application/json")
  response$encode = identity
  response$set_body('{"a": 1}')
})
r_str = app$request("GET", "/str")
expect_equal(r_str$status_code, 200L)
expect_equal(r_str$body, '{"a": 1}')

app$add_get("/str2", function(request, response) {
  response$set_content_type("application/json")
  response$set_body("already-json")
})
expect_equal(app$request("GET", "/str2")$status_code, 200L)

app$add_get("/custom", function(request, response) {
  response$set_content_type("application/vnd.ciro+custom")
  response$encode = identity
  response$set_body("x")
})
expect_equal(app$request("GET", "/custom")$status_code, 200L)

# unknown content type with no registered encoder is a 500 by design
app$add_get("/no-encoder", function(request, response) {
  response$set_content_type("application/vnd.ciro+unknown")
  response$set_body("x")
})
expect_equal(app$request("GET", "/no-encoder")$status_code, 500L)

# prometheus metrics endpoint uses text/plain with parameters
app_p = Application$new()
app_p$logger$set_log_level("off")
app_p$add_metrics("/metrics")
rp = app_p$request("GET", "/metrics")
expect_equal(rp$status_code, 200L)
expect_true(grepl("ciro_in_flight 0", paste(as.character(rp$body), collapse = "\n"),
                  fixed = TRUE))

# generated openapi.json endpoint
app_o = Application$new()
app_o$logger$set_log_level("off")
app_o$add_get("/ping", function(request, response) response$json(list(ok = TRUE)))
app_o$add_openapi("/openapi.json")
ro = app_o$request("GET", "/openapi.json")
expect_equal(ro$status_code, 200L)
expect_true(grepl("\"openapi\"", ro$body, fixed = TRUE))

cleanup_app()
