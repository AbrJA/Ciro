source("setup.R")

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
