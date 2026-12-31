# Worker setup and lifecycle hooks (worker_setup, on_worker_start, on_shutdown)

make_lifecycle_hooks = function(dir) {
  local({
    d = dir
    list(
      setup = function() {
        st = new.env(parent = emptyenv())
        st$pid = Sys.getpid()
        st$n = 0L
        st$started = FALSE
        st
      },
      on_start = function(st) {
        st$started = TRUE
        cat(st$pid, "\n", file = file.path(d, "start.log"), append = TRUE)
      },
      on_shutdown = function(st) {
        cat(st$pid, "\n", file = file.path(d, "stop.log"), append = TRUE)
      }
    )
  })
}

# --- validation ---
app_v = Application$new(content_type = "text/plain")
expect_error(app_v$worker_setup(function(x) x))
expect_error(app_v$worker_setup(1))
expect_error(app_v$on_worker_start(function(x, y) NULL))
expect_error(app_v$on_shutdown(function(x, y) NULL))
expect_error(Application$new(max_body = -1))
expect_error(Application$new(max_streams = 0L))

# --- coordinator (sync + deferred) lifecycle ---
d_sync = tempfile("ciro-wl-sync-")
dir.create(d_sync)
h_sync = make_lifecycle_hooks(d_sync)
app_sync = Application$new(content_type = "application/json")
app_sync$logger$set_log_level("off")
app_sync$worker_setup(h_sync$setup)
app_sync$on_worker_start(h_sync$on_start)
app_sync$on_shutdown(h_sync$on_shutdown)
app_sync$add_get("/state", function(request, response) {
  st = request$context$worker
  st$n = st$n + 1L
  response$set_body(list(pid = st$pid, n = st$n, started = st$started))
})
app_sync$add_get("/defer-state", function(request, response) {
  st = request$context$worker
  st$n = st$n + 1L
  promises::promise(function(resolve, reject) {
    response$set_body(list(pid = st$pid, n = st$n, started = st$started))
    resolve(NULL)
  })
}, defer = TRUE)
r1 = app_sync$process_request(Request$new(path = "/state"))
b1 = yyjsonr::read_json_raw(r1$body)
expect_equal(as.integer(b1$pid), Sys.getpid())
expect_equal(as.integer(b1$n), 1L)
expect_true(isTRUE(b1$started))
r2 = app_sync$process_request(Request$new(path = "/state"))
b2 = yyjsonr::read_json_raw(r2$body)
expect_equal(as.integer(b2$pid), Sys.getpid())
expect_equal(as.integer(b2$n), 2L)
dd = app_sync$process_request(Request$new(path = "/defer-state"))
rd = app_sync$finalize_deferred(dd, NULL)
bd = yyjsonr::read_json_raw(rd$body)
expect_equal(as.integer(bd$pid), Sys.getpid())
expect_equal(as.integer(bd$n), 3L)
expect_true(file.exists(file.path(d_sync, "start.log")))
expect_equal(length(readLines(file.path(d_sync, "start.log"))), 1L)
app_sync$.__enclos_env__$private$shutdown_worker_context()
expect_true(file.exists(file.path(d_sync, "stop.log")))
expect_equal(as.integer(readLines(file.path(d_sync, "stop.log"))), Sys.getpid())

# --- mizu worker: persistent state across tasks, fresh task environment ---
wait_log_pid = function(path, pid, timeout = 10) {
  deadline = Sys.time() + timeout
  repeat {
    if (file.exists(path)) {
      vals = suppressWarnings(as.integer(readLines(path, warn = FALSE)))
      if (pid %in% vals) return(TRUE)
    }
    if (Sys.time() >= deadline) return(FALSE)
    Sys.sleep(0.05)
  }
}

d_mizu = tempfile("ciro-wl-mizu-")
dir.create(d_mizu)
h_mizu = make_lifecycle_hooks(d_mizu)
app_mizu = Application$new(content_type = "application/json",
                           executor = "mizu", n_workers = 1L)
app_mizu$logger$set_log_level("off")
app_mizu$worker_setup(h_mizu$setup)
app_mizu$on_worker_start(h_mizu$on_start)
app_mizu$on_shutdown(h_mizu$on_shutdown)
app_mizu$add_get("/state", function(request, response) {
  st = request$context$worker
  st$n = st$n + 1L
  response$set_body(list(pid = st$pid, syspid = Sys.getpid(),
                         n = st$n, started = st$started))
})
results = list()
for (i in 1:2) {
  task = app_mizu$process_request(Request$new(path = "/state"))
  rs = app_mizu$process_task(task)
  results[[i]] = yyjsonr::read_json_raw(rs$body)
}
worker_pid = as.integer(results[[2L]]$pid)
expect_true(worker_pid != Sys.getpid())
expect_equal(as.integer(results[[1L]]$syspid), worker_pid)
expect_equal(as.integer(results[[1L]]$pid), worker_pid)
expect_equal(as.integer(results[[2L]]$pid), worker_pid)
expect_equal(as.integer(results[[1L]]$n), 1L)
expect_equal(as.integer(results[[2L]]$n), 2L)
expect_true(isTRUE(results[[2L]]$started))
expect_true(wait_log_pid(file.path(d_mizu, "start.log"), worker_pid))
app_mizu$stop_workers()
expect_true(wait_log_pid(file.path(d_mizu, "stop.log"), worker_pid, timeout = 15))

# --- mirai worker: persistent state, start/stop hooks ---
d_mirai = tempfile("ciro-wl-mirai-")
dir.create(d_mirai)
h_mirai = make_lifecycle_hooks(d_mirai)
app_mirai = Application$new(content_type = "application/json",
                            executor = "mirai", n_workers = 1L)
app_mirai$logger$set_log_level("off")
app_mirai$worker_setup(h_mirai$setup)
app_mirai$on_worker_start(h_mirai$on_start)
app_mirai$on_shutdown(h_mirai$on_shutdown)
app_mirai$add_get("/state", function(request, response) {
  st = request$context$worker
  st$n = st$n + 1L
  response$set_body(list(pid = st$pid, syspid = Sys.getpid(),
                         n = st$n, started = st$started))
})
results = list()
for (i in 1:2) {
  task = app_mirai$process_request(Request$new(path = "/state"))
  rs = app_mirai$process_task(task)
  results[[i]] = yyjsonr::read_json_raw(rs$body)
}
mirai_pid = as.integer(results[[2L]]$pid)
expect_true(mirai_pid != Sys.getpid())
expect_equal(as.integer(results[[1L]]$syspid), mirai_pid)
expect_equal(as.integer(results[[1L]]$pid), mirai_pid)
expect_equal(as.integer(results[[2L]]$pid), mirai_pid)
expect_equal(as.integer(results[[1L]]$n), 1L)
expect_equal(as.integer(results[[2L]]$n), 2L)
expect_true(isTRUE(results[[2L]]$started))
expect_true(wait_log_pid(file.path(d_mirai, "start.log"), mirai_pid))
app_mirai$stop_workers()
expect_true(wait_log_pid(file.path(d_mirai, "stop.log"), mirai_pid, timeout = 15))

# --- executor adapter contract ---
expect_equal(Ciro:::.get_executor_adapter("mizu")$name, "mizu")
expect_equal(Ciro:::.get_executor_adapter("mirai")$name, "mirai")
expect_error(Ciro:::.get_executor_adapter("nope"))
expect_true(Ciro:::.executor_capabilities("mizu")$cancel)
expect_true(Ciro:::.executor_capabilities("mizu")$shared_memory)
expect_true(Ciro:::.executor_capabilities("mirai")$cancel)
expect_true(Ciro:::.executor_capabilities("mirai")$timeout)

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  run_serve_lifecycle_metrics = function() {
    port = 12899L
    worker_ports = c(port + 1L, port + 2L)
    cfg_dir = tempfile("ciro-wl-serve-")
    dir.create(cfg_dir, recursive = TRUE)
    log_dir = tempfile("ciro-wl-serve-logs-")
    dir.create(log_dir, recursive = TRUE)
    h = make_lifecycle_hooks(log_dir)
    app = Application$new(content_type = "application/json")
    app$logger$set_log_level("off")
    app$worker_setup(h$setup)
    app$on_worker_start(h$on_start)
    app$on_shutdown(h$on_shutdown)
    app$add_get("/state", function(request, response) {
      st = request$context$worker
      st$n = st$n + 1L
      response$set_body(list(pid = st$pid, n = st$n, started = st$started))
    }, async = FALSE)
    handle = suppressMessages(serve_background(
      app, port = port, workers = 2L, n_workers = 1L, host = "127.0.0.1",
      config_dir = cfg_dir, nginx = FALSE,
      startup_timeout = 25, shutdown_timeout = 5, log_level = "off"
    ))
    on.exit({
      try(handle$stop(signal = 9L, wait = FALSE, timeout = 0), silent = TRUE)
      unlink(cfg_dir, recursive = TRUE)
      unlink(log_dir, recursive = TRUE)
    }, add = TRUE)
    bases = sprintf("http://127.0.0.1:%d", worker_ports)
    deadline = Sys.time() + 25
    ready = c(FALSE, FALSE)
    while (any(!ready) && Sys.time() < deadline) {
      for (i in which(!ready)) {
        res = tryCatch(curl::curl_fetch_memory(paste0(bases[[i]], "/state")), error = function(e) NULL)
        if (!is.null(res) && res$status_code == 200L) {
          ready[[i]] = TRUE
        }
      }
      if (any(!ready)) Sys.sleep(0.1)
    }
    expect_true(all(ready))
    pids = integer(2L)
    for (i in 1:2) {
      r1 = curl::curl_fetch_memory(paste0(bases[[i]], "/state"))
      b1 = yyjsonr::read_json_raw(r1$content)
      pids[[i]] = as.integer(b1$pid)
      expect_true(pids[[i]] != Sys.getpid())
      expect_true(isTRUE(b1$started))
      r2 = curl::curl_fetch_memory(paste0(bases[[i]], "/state"))
      b2 = yyjsonr::read_json_raw(r2$content)
      expect_equal(as.integer(b2$pid), pids[[i]])
      expect_equal(as.integer(b2$n), as.integer(b1$n) + 1L)
      r404 = curl::curl_fetch_memory(paste0(bases[[i]], "/missing"))
      expect_equal(r404$status_code, 404L)
    }
    expect_true(pids[[1L]] != pids[[2L]])
    m = handle$metrics(timeout = 2)
    expect_equal(length(m$workers), 2L)
    expect_equal(as.integer(m$total$status_4xx), 2L)
    worker_pids = vapply(m$workers, function(w) as.integer(w$pid), integer(1))
    expect_equal(sort(worker_pids), sort(pids))
    expect_true(all(vapply(m$workers, function(w) {
      as.integer(w$metrics$status_4xx) == 1L
    }, logical(1))))
    handle$stop()
    for (pid in pids) {
      expect_true(wait_log_pid(file.path(log_dir, "stop.log"), pid, timeout = 15))
    }
  }
  run_serve_lifecycle_metrics()

  run_serve_reload_health = function() {
    wait_ok = function(url, timeout = 25) {
      deadline = Sys.time() + timeout
      while (Sys.time() < deadline) {
        res = tryCatch(curl::curl_fetch_memory(url), error = function(e) NULL)
        if (!is.null(res) && res$status_code == 200L) return(TRUE)
        Sys.sleep(0.1)
      }
      FALSE
    }
    port = 12948L
    worker_ports = c(port + 1L, port + 2L)
    cfg_dir = tempfile("ciro-serve-reload-")
    dir.create(cfg_dir, recursive = TRUE)
    app = Application$new(content_type = "application/json")
    app$logger$set_log_level("off")
    app$add_get("/whoami", function(request, response) {
      response$set_body(list(pid = Sys.getpid()))
    }, async = FALSE)
    handle = suppressMessages(serve_background(
      app, port = port, workers = 2L, n_workers = 1L, host = "127.0.0.1",
      config_dir = cfg_dir, nginx = FALSE,
      startup_timeout = 25, shutdown_timeout = 5, log_level = "off"
    ))
    on.exit({
      try(handle$stop(signal = 9L, wait = FALSE, timeout = 0), silent = TRUE)
      unlink(cfg_dir, recursive = TRUE)
    }, add = TRUE)
    bases = sprintf("http://127.0.0.1:%d", worker_ports)
    for (b in bases) {
      expect_true(wait_ok(paste0(b, "/health")))
      h = curl::curl_fetch_memory(paste0(b, "/health"))
      expect_equal(rawToChar(h$content), "ok")
      r = curl::curl_fetch_memory(paste0(b, "/ready"))
      expect_equal(r$status_code, 200L)
      expect_equal(rawToChar(r$content), "ready")
    }
    old_pids = handle$pids
    expect_true(is.function(handle$reload))
    expect_true(identical(handle$reload(), handle))
    expect_true(all(handle$pids != old_pids))
    expect_true(all(vapply(handle$pids, function(pid) {
      isTRUE(suppressWarnings(tools::pskill(pid, 0L)))
    }, logical(1))))
    for (b in bases) {
      expect_true(wait_ok(paste0(b, "/ready")))
      r = curl::curl_fetch_memory(paste0(b, "/whoami"))
      expect_equal(r$status_code, 200L)
      expect_true(as.integer(yyjsonr::read_json_raw(r$content)$pid) %in%
                    handle$pids)
      expect_equal(curl::curl_fetch_memory(paste0(b, "/health"))$status_code, 200L)
    }
    handle$stop()
  }
  run_serve_reload_health()
}
