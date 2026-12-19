# Worker/batch error contract: handler errors -> 500, worker death -> 503 + Retry-After + rehydration

# --- error classification helpers ---
err_reset = structure(19L, class = c("errorValue", "try-error"))
err_timeout = structure(5L, class = c("errorValue", "try-error"))
err_handler = structure("boom", class = c("miraiError", "errorValue", "try-error"))
expect_true(Ciro:::.executor_is_worker_unavailable("mirai", err_reset))
expect_false(Ciro:::.executor_is_worker_unavailable("mirai", err_timeout))
expect_false(Ciro:::.executor_is_worker_unavailable("mirai", err_handler))
died = structure(list(message = "died"), class = c("mizu_error_worker_died", "mizu_error", "error", "condition"))
lost = structure(list(message = "lost"), class = c("mizu_error_task_lost", "mizu_error", "error", "condition"))
expect_true(Ciro:::.executor_is_worker_unavailable("mizu", died))
expect_true(Ciro:::.executor_is_worker_unavailable("mizu", lost))
expect_false(Ciro:::.executor_is_worker_unavailable("mizu", err_handler))

wait_item = function(item, timeout = 8) {
  end = Sys.time() + timeout
  while (!isTRUE(item$state$completed) && Sys.time() < end) {
    later::run_now(0.05)
  }
  item$state$final_response
}

# --- async handler error stays 500 (not 503) ---
app_err = Application$new(content_type = "text/plain", executor = "mizu", n_workers = 1L)
app_err$logger$set_log_level("off")
on.exit(try(app_err$stop_workers(), silent = TRUE), add = TRUE)
app_err$add_get("/boom", function(req, res) stop("handler boom"), async = TRUE)
r_err = app_err$process_task(app_err$request("GET", "/boom"))
expect_equal(r_err$status_code, 500L)
expect_equal(app_err$metrics()$rejected_503, 0L)
app_err$stop_workers()

# --- batch handler error stays 500; per-item errors stay 500 ---
app_berr = Application$new(content_type = "application/json", executor = "mizu", n_workers = 1L)
app_berr$logger$set_log_level("off")
on.exit(try(app_berr$stop_workers(), silent = TRUE), add = TRUE)
app_berr$add_post("/batch-boom", function(reqs, ctx) stop("batch boom"),
                  async = TRUE, batch = list(max_size = 1L, max_wait_ms = 0L))
app_berr$add_post("/batch-item-err", function(reqs, ctx) {
  lapply(reqs, function(b) simpleError("item boom"))
}, async = TRUE, batch = list(max_size = 1L, max_wait_ms = 0L))
it_boom = app_berr$request("POST", "/batch-boom", body = list(x = 1L))
rs_boom = wait_item(it_boom)
expect_equal(rs_boom$status_code, 500L)
it_item = app_berr$request("POST", "/batch-item-err", body = list(x = 1L))
rs_item = wait_item(it_item)
expect_equal(rs_item$status_code, 500L)
expect_equal(app_berr$metrics()$rejected_503, 0L)
app_berr$stop_workers()

# --- real worker death: rehydration and 503 contract ---
if (.Platform$OS.type != "windows") {
  run_mizu_death = function() {
    app = Application$new(content_type = "application/json", executor = "mizu", n_workers = 1L)
    app$logger$set_log_level("off")
    on.exit(try(app$stop_workers(), silent = TRUE), add = TRUE)
    app$worker_setup(function() list(pid = Sys.getpid()))
    app$add_get("/pid", function(req, res) {
      res$json(list(pid = req$context$worker$pid))
    }, async = TRUE, timeout = 2)
    app$add_get("/slow", function(req, res) {
      Sys.sleep(2)
      res$json(list(ok = TRUE))
    }, async = TRUE, timeout = 2)

    r0 = app$process_task(app$request("GET", "/pid"))
    expect_equal(r0$status_code, 200L)
    pid0 = as.integer(yyjsonr::read_json_raw(r0$body)$pid)

    task = app$request("GET", "/slow")
    Sys.sleep(0.25)
    tools::pskill(pid0, 9L)
    r_down = app$process_task(task)
    expect_equal(r_down$status_code, 503L)
    expect_equal(r_down$get_header("Retry-After"), "1")
    expect_equal(app$metrics()$rejected_503, 1L)
    expect_equal(app$metrics()$timeouts_504, 0L)

    r1 = app$process_task(app$request("GET", "/pid"))
    expect_equal(r1$status_code, 200L)
    pid1 = as.integer(yyjsonr::read_json_raw(r1$body)$pid)
    expect_false(pid1 == pid0)

    # idle worker death is also recovered by periodic rehydration
    tools::pskill(pid1, 9L)
    Sys.sleep(1.2)
    r2 = app$process_task(app$request("GET", "/pid"))
    expect_equal(r2$status_code, 200L)
    pid2 = as.integer(yyjsonr::read_json_raw(r2$body)$pid)
    expect_false(pid2 == pid1)
    app$stop_workers()
  }

  run_mirai_death = function() {
    app = Application$new(content_type = "application/json", executor = "mirai", n_workers = 1L)
    app$logger$set_log_level("off")
    on.exit(try(app$stop_workers(), silent = TRUE), add = TRUE)
    app$worker_setup(function() list(pid = Sys.getpid()))
    app$add_get("/pid", function(req, res) {
      res$json(list(pid = req$context$worker$pid))
    }, async = TRUE, timeout = 2)
    app$add_get("/slow", function(req, res) {
      Sys.sleep(2)
      res$json(list(ok = TRUE))
    }, async = TRUE, timeout = 2)

    r0 = app$process_task(app$request("GET", "/pid"))
    expect_equal(r0$status_code, 200L)
    pid0 = as.integer(yyjsonr::read_json_raw(r0$body)$pid)

    task = app$request("GET", "/slow")
    Sys.sleep(0.25)
    tools::pskill(pid0, 9L)
    r_down = app$process_task(task)
    expect_equal(r_down$status_code, 503L)
    expect_equal(r_down$get_header("Retry-After"), "1")
    expect_equal(app$metrics()$rejected_503, 1L)

    r1 = app$process_task(app$request("GET", "/pid"))
    expect_equal(r1$status_code, 200L)
    pid1 = as.integer(yyjsonr::read_json_raw(r1$body)$pid)
    expect_false(pid1 == pid0)

    # idle daemon death is recovered by the periodic liveness check
    tools::pskill(pid1, 9L)
    Sys.sleep(1.2)
    r2 = app$process_task(app$request("GET", "/pid"))
    expect_equal(r2$status_code, 200L)
    pid2 = as.integer(yyjsonr::read_json_raw(r2$body)$pid)
    expect_false(pid2 == pid1)
    app$stop_workers()
  }

  run_batch_death = function() {
    app = Application$new(content_type = "application/json", executor = "mizu", n_workers = 1L)
    app$logger$set_log_level("off")
    on.exit(try(app$stop_workers(), silent = TRUE), add = TRUE)
    app$add_get("/pid", function(req, res) res$json(list(pid = Sys.getpid())),
                async = TRUE, timeout = 2)
    app$add_post("/batch", function(reqs, ctx) {
      Sys.sleep(0.5)
      lapply(reqs, function(b) list(ok = TRUE, x = b$x))
    }, async = TRUE, timeout = 3, batch = list(max_size = 1L, max_wait_ms = 0L))

    r0 = app$process_task(app$request("GET", "/pid"))
    pid0 = as.integer(yyjsonr::read_json_raw(r0$body)$pid)
    item = app$request("POST", "/batch", body = list(x = 1L))
    Sys.sleep(0.2)
    tools::pskill(pid0, 9L)
    rs_down = wait_item(item)
    expect_equal(rs_down$status_code, 503L)
    expect_equal(rs_down$get_header("Retry-After"), "1")
    expect_equal(app$metrics()$rejected_503, 1L)

    item2 = app$request("POST", "/batch", body = list(x = 2L))
    rs_ok = wait_item(item2)
    expect_equal(rs_ok$status_code, 200L)
    expect_equal(as.integer(yyjsonr::read_json_raw(rs_ok$body)$x), 2L)
    r1 = app$process_task(app$request("GET", "/pid"))
    expect_equal(r1$status_code, 200L)
    pid1 = as.integer(yyjsonr::read_json_raw(r1$body)$pid)
    expect_false(pid1 == pid0)
    app$stop_workers()
  }

  run_batch_death_mirai = function() {
    app = Application$new(content_type = "application/json", executor = "mirai", n_workers = 1L)
    app$logger$set_log_level("off")
    on.exit(try(app$stop_workers(), silent = TRUE), add = TRUE)
    app$add_get("/pid", function(req, res) res$json(list(pid = Sys.getpid())),
                async = TRUE, timeout = 2)
    app$add_post("/batch", function(reqs, ctx) {
      Sys.sleep(0.5)
      lapply(reqs, function(b) list(ok = TRUE, x = b$x))
    }, async = TRUE, timeout = 3, batch = list(max_size = 1L, max_wait_ms = 0L))

    r0 = app$process_task(app$request("GET", "/pid"))
    pid0 = as.integer(yyjsonr::read_json_raw(r0$body)$pid)
    item = app$request("POST", "/batch", body = list(x = 1L))
    Sys.sleep(0.2)
    tools::pskill(pid0, 9L)
    rs_down = wait_item(item)
    expect_equal(rs_down$status_code, 503L)
    expect_equal(rs_down$get_header("Retry-After"), "1")
    expect_equal(app$metrics()$rejected_503, 1L)

    item2 = app$request("POST", "/batch", body = list(x = 2L))
    rs_ok = wait_item(item2)
    expect_equal(rs_ok$status_code, 200L)
    expect_equal(as.integer(yyjsonr::read_json_raw(rs_ok$body)$x), 2L)
    app$stop_workers()
  }

  run_mizu_death()
  run_mirai_death()
  run_batch_death()
  run_batch_death_mirai()
}
