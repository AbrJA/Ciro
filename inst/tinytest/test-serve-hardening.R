source("setup.R")

# nginx config quoting and validation
expect_equal(Ciro:::.nginx_quote("/tmp/a b"), "\"/tmp/a b\"")
expect_equal(Ciro:::.nginx_quote("a\"b"), "\"a\\\"b\"")
expect_equal(Ciro:::.nginx_quote("a\\b"), "\"a\\\\b\"")
expect_equal(Ciro:::.nginx_location_token("/api/events"), "/api/events")
expect_equal(Ciro:::.nginx_location_token("/api/my events"), "\"/api/my events\"")
expect_error(Ciro:::.nginx_location_token("no-slash"), "invalid nginx location")
expect_error(Ciro:::.nginx_location_token("/bad\npath"), "control character")

cfg = Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro cfg",
  host = "::1",
  port = 18080L,
  worker_ports = c(18081L),
  stream_locations = list(list(path = "/my events", prefix = FALSE, method = "*"))
)
txt = paste(cfg, collapse = "\n")
expect_true(grepl('error_log "/tmp/ciro cfg/nginx-error.log";', txt, fixed = TRUE))
expect_true(grepl('client_body_temp_path "/tmp/ciro cfg/client_body";', txt, fixed = TRUE))
expect_true(grepl("listen [::1]:18080;", txt, fixed = TRUE))
expect_true(grepl('location = "/my events" {', txt, fixed = TRUE))
expect_true(grepl("proxy_read_timeout 3600s;", txt, fixed = TRUE))
expect_error(Ciro:::build_nginx_config(
  config_dir = "/tmp/ciro-cfg", host = "127.0.0.1", port = 8080L,
  worker_ports = c(8081L),
  stream_locations = list(list(path = "bad", prefix = FALSE, method = "*"))
), "invalid nginx location")

# serve startup input validation
app_v = Application$new(content_type = "text/plain")
app_v$logger$set_log_level("off")
app_v$add_get("/ping", function(request, response) response$set_text("pong"))
expect_error(
  suppressMessages(serve_background(app_v, port = 18301L, workers = 1L,
                                    config_dir = tempfile("bad;dir"))),
  "invalid characters"
)
expect_error(
  suppressMessages(serve_background(app_v, port = 18301L, workers = 1L,
                                    host = "127.0.0.1; bad")),
  "host"
)
expect_error(
  suppressMessages(serve_background(app_v, port = 65535L, workers = 2L)),
  "exceeds"
)
expect_true("ready_file" %in% names(formals(BackendNanonext$public_methods$start)))
expect_null(formals(BackendNanonext$public_methods$start)$ready_file)

# update_shared keeps only the latest version per name
bus_path = Ciro:::.ipc_tempfile("ciro-test-bus-")
expect_true(nchar(paste0("ipc://", bus_path)) < 104L)
bus = nanonext::socket("pub", listen = paste0("ipc://", bus_path))
on.exit({
  try(close(bus), silent = TRUE)
  unlink(bus_path)
}, add = TRUE)
h = CiroServe$new(pids = integer(0), ports = integer(0), bus = bus)
h$update_shared("model", list(name = "one"))
h$update_shared("model", list(name = "two"))
h$update_shared("other", list(name = "x"))
expect_equal(sort(ls(h$shared)), c("model", "other"))
obs = h$shared[["model"]]
expect_equal(if (is.list(obs)) obs$name else obs, "two")

# reload is unavailable after stop()
h2 = CiroServe$new(pids = integer(0), ports = integer(0),
                   control = list(startup_timeout = 1))
expect_silent(h2$stop())
expect_error(h2$reload(), "after stop")

cleanup_app()
