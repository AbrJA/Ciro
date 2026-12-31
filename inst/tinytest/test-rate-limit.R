source("setup.R")

clock = new.env(parent = emptyenv())
clock$t = 1000
now_fn = function() clock$t

app = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  RateLimitMiddleware$new(limit = 2, window = 10, now = now_fn)
))
app$logger$set_log_level("off")
app$add_get("/limited", function(request, response) response$set_body("ok"))
app$add_post("/limited", function(request, response) response$set_body("ok"))
app$add_get("/free", function(request, response) response$set_body("free"))

r1 = app$process_request(Request$new(path = "/limited", remote_addr = "1.2.3.4"))
expect_equal(r1$status_code, 200L)
expect_equal(r1$get_header("RateLimit-Limit"), "2")
expect_equal(r1$get_header("RateLimit-Remaining"), "1")
# RateLimit-Reset is delta-seconds until the window resets (IETF draft)
expect_equal(r1$get_header("RateLimit-Reset"), "10")
r2 = app$process_request(Request$new(path = "/limited", remote_addr = "1.2.3.4"))
expect_equal(r2$status_code, 200L)
expect_equal(r2$get_header("RateLimit-Remaining"), "0")
r3 = app$process_request(Request$new(path = "/limited", remote_addr = "1.2.3.4"))
expect_equal(r3$status_code, 429L)
expect_equal(r3$content_type, "application/json")
expect_equal(r3$get_header("RateLimit-Remaining"), "0")
expect_true(as.integer(r3$get_header("Retry-After")) >= 1L)
expect_equal(r3$get_header("RateLimit-Reset"), "10")
err = yyjsonr::read_json_raw(r3$body)
expect_equal(err$error, "rate_limit_exceeded")
expect_true(as.integer(err$retry_after) >= 1L)

# other client IP is independent
r_other = app$process_request(Request$new(path = "/limited", remote_addr = "5.6.7.8"))
expect_equal(r_other$status_code, 200L)

# window expiry
clock$t = 1011
r_after = app$process_request(Request$new(path = "/limited", remote_addr = "1.2.3.4"))
expect_equal(r_after$status_code, 200L)

# stage "pre" rejects before body decoding (invalid JSON still 429)
clock$t = 2000
app_pre = Application$new(content_type = "application/json", middleware = list(
  EncodeDecodeMiddleware$new(),
  RateLimitMiddleware$new(limit = 1, window = 10, now = now_fn)
))
app_pre$logger$set_log_level("off")
app_pre$add_post("/x", function(request, response) response$json(list(ok = TRUE)))
r_pre1 = app_pre$process_request(Request$new(
  path = "/x", method = "POST", body = charToRaw("{}"),
  content_type = "application/json", remote_addr = "9.9.9.9"
))
expect_equal(r_pre1$status_code, 200L)
r_pre2 = app_pre$process_request(Request$new(
  path = "/x", method = "POST", body = charToRaw("{broken"),
  content_type = "application/json", remote_addr = "9.9.9.9"
))
expect_equal(r_pre2$status_code, 429L)

# skip paths and routes gating
clock$t = 3000
app_skip = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  RateLimitMiddleware$new(limit = 1, window = 10, now = now_fn,
                          routes = "/api", skip_paths = "/api/health")
))
app_skip$logger$set_log_level("off")
app_skip$add_get("/api/x", function(request, response) response$set_body("x"))
app_skip$add_get("/api/health", function(request, response) response$set_body("h"))
app_skip$add_get("/other", function(request, response) response$set_body("o"))
for (i in 1:2) {
  expect_equal(app_skip$request("GET", "/api/health")$status_code, 200L)
  expect_equal(app_skip$request("GET", "/other")$status_code, 200L)
}
expect_equal(app_skip$request("GET", "/api/x")$status_code, 200L)
expect_equal(app_skip$request("GET", "/api/x")$status_code, 429L)

# header/global key and trusted proxy
clock$t = 4000
app_hdr = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  RateLimitMiddleware$new(limit = 1, window = 10, by = "header",
                          header = "X-API-Key", now = now_fn)
))
app_hdr$logger$set_log_level("off")
app_hdr$add_get("/h", function(request, response) response$set_body("ok"))
expect_equal(app_hdr$request("GET", "/h", headers = list("X-API-Key" = "a"))$status_code, 200L)
expect_equal(app_hdr$request("GET", "/h", headers = list("X-API-Key" = "a"))$status_code, 429L)
expect_equal(app_hdr$request("GET", "/h", headers = list("X-API-Key" = "b"))$status_code, 200L)

clock$t = 5000
app_proxy = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  RateLimitMiddleware$new(limit = 1, window = 10, trust_proxy = TRUE, now = now_fn)
))
app_proxy$logger$set_log_level("off")
app_proxy$add_get("/p", function(request, response) response$set_body("ok"))
expect_equal(app_proxy$request("GET", "/p",
  headers = list("X-Forwarded-For" = "203.0.113.1, 10.0.0.1"))$status_code, 200L)
expect_equal(app_proxy$request("GET", "/p",
  headers = list("X-Forwarded-For" = "203.0.113.1, 10.0.0.2"))$status_code, 429L)
expect_equal(app_proxy$request("GET", "/p",
  headers = list("X-Forwarded-For" = "203.0.113.2"))$status_code, 200L)

# nginx limit_req generation
cfg = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg", host = "127.0.0.1", port = 8080L,
  worker_ports = c(8081L, 8082L),
  rate_limit = list(rate = "5r/s", burst = 10L, nodelay = FALSE)
)
txt = paste(cfg, collapse = "\n")
expect_true(grepl("limit_req_zone $binary_remote_addr zone=ciro_limit:10m rate=5r/s;",
                  txt, fixed = TRUE))
expect_true(grepl("limit_req zone=ciro_limit burst=10;", txt, fixed = TRUE))
expect_true(grepl("limit_req_status 429;", txt, fixed = TRUE))
cfg_default = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg", host = "127.0.0.1", port = 8080L,
  worker_ports = c(8081L), rate_limit = list()
)
expect_true(grepl("limit_req_zone $binary_remote_addr zone=ciro_limit:10m rate=10r/s;",
                  paste(cfg_default, collapse = "\n"), fixed = TRUE))
expect_true(grepl("nodelay", paste(cfg_default, collapse = "\n"), fixed = TRUE))
expect_error(Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg", host = "127.0.0.1", port = 8080L,
  worker_ports = c(8081L), rate_limit = list(rate = "bad")
), "rate")

cleanup_app()
