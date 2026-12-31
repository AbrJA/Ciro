source("setup.R")

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE)) {
  wait_ready = function(url, timeout = 25) {
    deadline = Sys.time() + timeout
    while (Sys.time() < deadline) {
      res = tryCatch(curl::curl_fetch_memory(url), error = function(e) NULL)
      if (!is.null(res) && res$status_code == 200L) return(TRUE)
      Sys.sleep(0.1)
    }
    FALSE
  }
  port = 12976L
  app = Application$new(
    content_type = "application/json",
    middleware = list(
      EncodeDecodeMiddleware$new(),
      RateLimitMiddleware$new(limit = 2, window = 60,
                              routes = "/lim", by = "header",
                              header = "X-API-Key"),
      CompressionMiddleware$new(min_size = 64L)
    )
  )
  app$logger$set_log_level("off")
  app$openapi_config(info = list(title = "HTTP Test API", version = "1.0.0"))
  user_schema = list(
    type = "object",
    required = "name",
    properties = list(name = list(type = "string", minLength = 2L)),
    additionalProperties = FALSE
  )
  app$add_post("/users", function(request, response) {
    response$json(list(ok = TRUE, name = request$body$name))
  }, schema = list(body = user_schema),
  openapi = list(summary = "Create user", tags = list("users")))
  big_text = strrep("abcdefghij", 100L)
  app$add_get("/big", function(request, response) {
    response$text(big_text)
  })
  app$add_get("/lim", function(request, response) {
    response$text("ok")
  })
  app$add_openapi("/openapi.json")
  app$add_docs("/docs", ui = "redoc", path_openapi = "/openapi.json")

  proc = BackendNanonext$new()$start(
    app, port = port, host = "127.0.0.1",
    background = TRUE, shutdown_timeout = 2
  )
  on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
  base = sprintf("http://127.0.0.1:%d", port)
  expect_true(wait_ready(paste0(base, "/lim")))

  # validation over HTTP -> 422 structured JSON
  res_bad = curl::curl_fetch_memory(
    paste0(base, "/users"),
    handle = curl::new_handle(
      postfields = '{"name":"A"}',
      httpheader = "Content-Type: application/json"
    )
  )
  expect_equal(res_bad$status_code, 422L)
  bad_body = yyjsonr::read_json_raw(res_bad$content)
  expect_equal(bad_body$error, "validation_failed")
  expect_true(length(bad_body$details) >= 1L)
  res_ok = curl::curl_fetch_memory(
    paste0(base, "/users"),
    handle = curl::new_handle(
      postfields = '{"name":"Ana"}',
      httpheader = "Content-Type: application/json"
    )
  )
  expect_equal(res_ok$status_code, 200L)
  expect_equal(yyjsonr::read_json_raw(res_ok$content)$name, "Ana")

  # generated OpenAPI + docs over HTTP
  res_spec = curl::curl_fetch_memory(paste0(base, "/openapi.json"))
  expect_equal(res_spec$status_code, 200L)
  spec = yyjsonr::read_json_raw(res_spec$content)
  expect_equal(spec$openapi, "3.1.0")
  expect_true("/users" %in% names(spec$paths))
  expect_false("/openapi.json" %in% names(spec$paths))
  res_docs = curl::curl_fetch_memory(paste0(base, "/docs"))
  expect_equal(res_docs$status_code, 200L)
  expect_true(grepl("/openapi.json", rawToChar(res_docs$content), fixed = TRUE))

  # gzip compression over HTTP
  res_gz = curl::curl_fetch_memory(
    paste0(base, "/big"),
    handle = curl::new_handle(httpheader = "Accept-Encoding: gzip")
  )
  expect_equal(res_gz$status_code, 200L)
  hdr = tolower(rawToChar(res_gz$headers))
  expect_true(grepl("content-encoding: gzip", hdr, fixed = TRUE))
  expect_true(grepl("vary:.*accept-encoding", hdr))
  # libcurl transparently decodes gzip when Accept-Encoding is requested;
  # the wire headers show the compressed Content-Length.
  expect_equal(rawToChar(res_gz$content), big_text)
  m_len = regmatches(hdr, regexpr("content-length: [0-9]+", hdr))
  expect_true(length(m_len) == 1L &&
              as.integer(sub("content-length: ", "", m_len)) < nchar(big_text))

  # rate limiting over HTTP (429 + headers + body)
  req_lim = function(key = "k1") {
    curl::curl_fetch_memory(
      paste0(base, "/lim"),
      handle = curl::new_handle(httpheader = paste0("X-API-Key: ", key))
    )
  }
  r1 = req_lim("k1"); expect_equal(r1$status_code, 200L)
  r2 = req_lim("k1"); expect_equal(r2$status_code, 200L)
  r3 = req_lim("k1"); expect_equal(r3$status_code, 429L)
  hdr3 = tolower(rawToChar(r3$headers))
  expect_true(grepl("retry-after:", hdr3, fixed = TRUE))
  expect_true(grepl("ratelimit-remaining: 0", hdr3, fixed = TRUE))
  expect_equal(yyjsonr::read_json_raw(r3$content)$error, "rate_limit_exceeded")
  r_other = req_lim("k2"); expect_equal(r_other$status_code, 200L)

  try(proc$kill(9L), silent = TRUE)
}

cleanup_app()
