# Tests for hybrid sync/async/streaming transport routing

# --- route transport specs: exact/partial/regex/global/legacy ---
routes = list(
  list(path = "/events", method = "GET", match = "exact", kind = "async"),
  list(path = "/api", method = "POST", match = "partial", kind = "async"),
  list(path = "/users/{id}/events", method = "GET", match = "regex", kind = "async"),
  list(path = "/users/{id}/items", method = "GET", match = "regex", kind = "stream")
)
specs = Ciro:::.route_transport_specs(routes)
expect_false(specs$global)
paths = vapply(specs$specs, `[[`, character(1), "path")
expect_true(all(c("/events", "/api/", "/users/") %in% paths))
expect_equal(sum(paths == "/events"), 1L)
expect_equal(sum(paths == "/users/"), 1L)
events_spec = specs$specs[[which(paths == "/events")]]
expect_false(events_spec$prefix)

routes_two_methods = c(
  list(list(path = "/events", method = "GET", match = "exact", kind = "async")),
  list(list(path = "/events", method = "HEAD", match = "exact", kind = "async")),
  routes[-1L]
)
specs_nm = Ciro:::.route_transport_specs(routes_two_methods, ignore_method = TRUE)
paths_nm = vapply(specs_nm$specs, `[[`, character(1), "path")
expect_equal(sum(paths_nm == "/events"), 1L)
expect_true(all(vapply(specs_nm$specs, `[[`, character(1), "method") == "*"))

global_specs = Ciro:::.route_transport_specs(list(
  list(path = "/{id}/events", method = "GET", match = "regex", kind = "async")
))
expect_true(global_specs$global)
expect_equal(length(global_specs$specs), 0L)

global_specs2 = Ciro:::.route_transport_specs(list(
  list(path = "/", method = "GET", match = "partial", kind = "async")
))
expect_true(global_specs2$global)

expect_null(Ciro:::.route_transport_specs(NULL))

# --- Application records route transport metadata ---
app = Application$new(content_type = "text/plain", executor = "mirai", n_workers = 1L)
app$logger$set_log_level("off")
app$add_get("/sync", function(request, response) {
  response$set_body("sync")
}, async = FALSE)
app$add_get("/health", function(request, response) {
  response$set_body("health")
}, async = FALSE)
app$add_get("/events", function(request, response) {
  response$set_body("events")
})
app$add_get("/stream", function(request, response) {
  response$set_stream(function(stream) {
    stream$send("x")
    stream$close()
  })
}, stream = TRUE)
stream_routes = app$.__enclos_env__$private$stream_routes
route_paths = vapply(stream_routes, `[[`, character(1), "path")
expect_true(all(c("/events", "/stream") %in% route_paths))
expect_false("/sync" %in% route_paths)
expect_false("/health" %in% route_paths)
kinds = vapply(stream_routes, `[[`, character(1), "kind")
expect_true("async" %in% kinds)
expect_true("stream" %in% kinds)

# --- sync route in an async app still uses the synchronous C++ fast path ---
rs_sync = app$process_request(Request$new(path = "/sync"))
expect_true(inherits(rs_sync, "Response"))
expect_equal(rs_sync$body, "sync")
expect_equal(rs_sync$status_code, 200L)

task_async = app$process_request(Request$new(path = "/events"))
expect_true(inherits(task_async, "CiroTask"))
rs_async = app$process_task(task_async)
expect_equal(rs_async$body, "events")
expect_equal(rs_async$status_code, 200L)
app$stop_workers()
try(mirai::daemons(0), silent = TRUE)

# --- build_nginx_config: sync / hybrid / global streaming layouts ---
base_cfg = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg",
  host = "0.0.0.0",
  port = 8080L,
  worker_ports = c(8081L, 8082L)
)
txt = paste(base_cfg, collapse = "\n")
expect_true(grepl("worker_processes auto;", txt, fixed = TRUE))
expect_true(grepl("multi_accept on;", txt, fixed = TRUE))
expect_true(grepl("keepalive 256;", txt, fixed = TRUE))
expect_true(grepl("proxy_http_version 1.1;", txt, fixed = TRUE))
expect_false(grepl("proxy_http_version 1.0;", txt, fixed = TRUE))
expect_true(grepl("client_max_body_size 1m;", txt, fixed = TRUE))
expect_true(grepl("location / {", txt, fixed = TRUE))

hybrid_cfg = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg",
  host = "0.0.0.0",
  port = 8080L,
  worker_ports = c(8081L, 8082L),
  global_stream = FALSE,
  stream_locations = list(
    list(path = "/events", prefix = FALSE, method = "*"),
    list(path = "/api/", prefix = TRUE, method = "*")
  )
)
htxt = paste(hybrid_cfg, collapse = "\n")
expect_true(grepl("keepalive 256;", htxt, fixed = TRUE))
expect_true(grepl("location = /events {", htxt, fixed = TRUE))
expect_true(grepl("location /api/ {", htxt, fixed = TRUE))
expect_true(grepl("proxy_http_version 1.0;", htxt, fixed = TRUE))
expect_true(grepl("proxy_buffering off;", htxt, fixed = TRUE))
expect_true(grepl("location / {", htxt, fixed = TRUE))

global_cfg = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg",
  host = "0.0.0.0",
  port = 8080L,
  worker_ports = c(8081L),
  global_stream = TRUE
)
gtxt = paste(global_cfg, collapse = "\n")
expect_false(grepl("keepalive 256;", gtxt, fixed = TRUE))
expect_true(grepl("proxy_http_version 1.0;", gtxt, fixed = TRUE))
expect_true(grepl("location / {", gtxt, fixed = TRUE))

# built-in liveness endpoint is served directly by nginx when requested
health_cfg = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg",
  host = "0.0.0.0",
  port = 8080L,
  worker_ports = c(8081L),
  builtin_health = TRUE
)
health_txt = paste(health_cfg, collapse = "\n")
expect_true(grepl("location = /health {", health_txt, fixed = TRUE))
expect_true(grepl("return 200 \"ok\\n\";", health_txt, fixed = TRUE))
