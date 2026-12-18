# Graceful shutdown / drain on SIGTERM/SIGINT

drain_body = function(data) {
  if (is.raw(data)) rawToChar(data) else paste(data, collapse = "")
}

drain_ready = function(url, timeout = 25) {
  deadline = Sys.time() + timeout
  while (Sys.time() < deadline) {
    res = tryCatch(curl::curl_fetch_memory(url), error = function(e) NULL)
    if (!is.null(res) && res$status_code == 200L) return(TRUE)
    Sys.sleep(0.1)
  }
  FALSE
}

drain_wait_dead = function(pid, timeout = 5) {
  deadline = Sys.time() + timeout
  repeat {
    if (!isTRUE(suppressWarnings(tools::pskill(pid, 0L)))) return(TRUE)
    status = tryCatch(sys::exec_status(pid, wait = FALSE), error = function(e) NULL)
    if (is.numeric(status) && length(status) == 1L && !is.na(status)) return(TRUE)
    if (Sys.time() >= deadline) return(FALSE)
    Sys.sleep(0.05)
  }
}

# nginx config carries worker_shutdown_timeout derived from shutdown_timeout
cfg = Ciro:::build_nginx_config(
  config_dir = tempfile("ciro-nginx-drain-"),
  host = "127.0.0.1",
  port = 18080L,
  worker_ports = c(18081L, 18082L),
  shutdown_timeout = 12
)
expect_true(any(grepl("worker_shutdown_timeout 12000ms;", cfg, fixed = TRUE)))
expect_true("shutdown_timeout" %in% names(formals(serve)))
expect_true("shutdown_timeout" %in% names(formals(BackendNanonext$public_methods$start)))
expect_false(Ciro:::cpp_shutdown_requested())

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  # 1. Background worker drains in-flight async requests on SIGTERM and
  #    rejects new requests with 503 until it exits.
  drain_test_background = function() {
    app = Application$new(content_type = "text/plain", executor = "mizu", n_workers = 1L)
    app$logger$set_log_level("off")
    app$add_get("/slow", function(request, response) {
      Sys.sleep(1.0)
      response$set_body("done")
    })
    app$add_get("/ping", function(request, response) response$set_body("pong"), async = FALSE)
    port = 12891L
    proc = BackendNanonext$new()$start(
      app, port = port, host = "127.0.0.1",
      background = TRUE, shutdown_timeout = 5
    )
    on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
    base = sprintf("http://127.0.0.1:%d", port)
    expect_true(drain_ready(paste0(base, "/ping")))

    aio = nanonext::ncurl_aio(paste0(base, "/slow"), response = TRUE)
    Sys.sleep(0.25)
    tools::pskill(proc$pid, 15L)
    Sys.sleep(0.35)
    res = curl::curl_fetch_memory(paste0(base, "/ping"))
    expect_equal(res$status_code, 503L)
    expect_equal(rawToChar(res$content), "503 Service Unavailable")
    nanonext::call_aio(aio)
    expect_equal(as.integer(aio$status), 200L)
    expect_equal(drain_body(aio$data), "done")
    expect_true(drain_wait_dead(proc$pid, 5))
  }

  # 2. shutdown_timeout bounds the drain when an in-flight request exceeds it.
  drain_test_timeout = function() {
    app = Application$new(content_type = "text/plain", executor = "mizu", n_workers = 1L)
    app$logger$set_log_level("off")
    app$add_get("/very_slow", function(request, response) {
      Sys.sleep(6)
      response$set_body("done")
    })
    app$add_get("/ping", function(request, response) response$set_body("pong"), async = FALSE)
    port = 12892L
    proc = BackendNanonext$new()$start(
      app, port = port, host = "127.0.0.1",
      background = TRUE, shutdown_timeout = 0.4
    )
    on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
    base = sprintf("http://127.0.0.1:%d", port)
    expect_true(drain_ready(paste0(base, "/ping")))

    aio = nanonext::ncurl_aio(paste0(base, "/very_slow"), response = TRUE)
    Sys.sleep(0.25)
    t0 = Sys.time()
    tools::pskill(proc$pid, 15L)
    expect_true(drain_wait_dead(proc$pid, 6))
    elapsed = as.numeric(difftime(Sys.time(), t0, units = "secs"))
    expect_true(elapsed < 3.5)
    try(nanonext::call_aio(aio), silent = TRUE)
  }

  # 3. serve_background() handle$stop() asks workers to drain and waits.
  drain_test_serve_handle = function() {
    app = Application$new(content_type = "text/plain", executor = "mizu", n_workers = 1L)
    app$logger$set_log_level("off")
    app$add_get("/slow", function(request, response) {
      Sys.sleep(1.0)
      response$set_body("done")
    })
    app$add_get("/ping", function(request, response) response$set_body("pong"), async = FALSE)
    cfg_dir = tempfile("ciro-serve-drain-bg-")
    dir.create(cfg_dir, recursive = TRUE)
    port = 12893L
    worker_port = port + 1L
    handle = suppressMessages(serve_background(
      app, port = port, workers = 1L, n_workers = 1L, host = "127.0.0.1",
      config_dir = cfg_dir, nginx = FALSE,
      startup_timeout = 25, shutdown_timeout = 5, log_level = "off"
    ))
    on.exit({
      try(handle$stop(signal = 9L, wait = FALSE, timeout = 0), silent = TRUE)
      unlink(cfg_dir, recursive = TRUE)
    }, add = TRUE)
    worker_base = sprintf("http://127.0.0.1:%d", worker_port)
    expect_true(drain_ready(paste0(worker_base, "/ping")))
    aio = nanonext::ncurl_aio(paste0(worker_base, "/slow"), response = TRUE)
    Sys.sleep(0.25)
    handle$stop()
    nanonext::call_aio(aio)
    expect_equal(as.integer(aio$status), 200L)
    expect_equal(drain_body(aio$data), "done")
    expect_true(all(vapply(handle$pids, function(pid) {
      !isTRUE(suppressWarnings(tools::pskill(pid, 0L)))
    }, logical(1))))
  }

  # 4. Blocking serve() installs a SIGTERM handler, drains workers, and exits.
  drain_test_serve_runner = function() {
    tmp_dir = tempfile("ciro-serve-drain-")
    dir.create(tmp_dir, recursive = TRUE)
    script = file.path(tmp_dir, "runner.R")
    port = 12895L
    worker_port = port + 1L
    code = sprintf('
    library(Ciro)
    app = Application$new(content_type = "text/plain", executor = "mizu", n_workers = 1L)
    app$logger$set_log_level("off")
    app$add_get("/slow", function(request, response) {
      Sys.sleep(1.5)
      response$set_body("done")
    })
    app$add_get("/ping", function(request, response) response$set_body("pong"), async = FALSE)
    serve(app, port = %d, workers = 1L, n_workers = 1L, host = "127.0.0.1",
          config_dir = %s, nginx = FALSE,
          startup_timeout = 25, shutdown_timeout = 5, log_level = "off")
    ', port, shQuote(file.path(tmp_dir, "cfg")))
    writeLines(code, script)
    runner_pid = sys::exec_background(
      file.path(R.home("bin"), "Rscript"),
      args = script,
      std_out = FALSE, std_err = FALSE
    )
    worker_pid = NA_integer_
    on.exit({
      tools::pskill(runner_pid, 9L)
      if (!is.na(worker_pid)) tools::pskill(worker_pid, 9L)
      unlink(tmp_dir, recursive = TRUE)
    }, add = TRUE)
    worker_base = sprintf("http://127.0.0.1:%d", worker_port)
    expect_true(drain_ready(paste0(worker_base, "/ping"), timeout = 30))
    worker_pid = suppressWarnings(as.integer(
      readLines(file.path(tmp_dir, "cfg", sprintf("worker-%d.pid", worker_port)), warn = FALSE)[1L]
    ))
    aio = nanonext::ncurl_aio(paste0(worker_base, "/slow"), response = TRUE)
    Sys.sleep(0.25)
    tools::pskill(runner_pid, 15L)
    Sys.sleep(0.5)
    res = curl::curl_fetch_memory(paste0(worker_base, "/ping"))
    expect_equal(res$status_code, 503L)
    nanonext::call_aio(aio)
    expect_equal(as.integer(aio$status), 200L)
    expect_equal(drain_body(aio$data), "done")
    expect_true(drain_wait_dead(runner_pid, 6))
    expect_true(drain_wait_dead(worker_pid, 6))
  }

  drain_test_background()
  drain_test_timeout()
  drain_test_serve_handle()
  drain_test_serve_runner()
}
