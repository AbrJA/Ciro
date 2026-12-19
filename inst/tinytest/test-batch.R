# Micro-batching for async routes (batch = list(max_size, max_wait_ms, ...))

# --- registration validation (runs in normal tests) ---
app_v = Application$new(content_type = "application/json")
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, async = FALSE,
                            batch = list(max_size = 2L, max_wait_ms = 5L)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, stream = TRUE,
                            batch = list(max_size = 2L, max_wait_ms = 5L)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, defer = TRUE,
                            batch = list(max_size = 2L, max_wait_ms = 5L)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, async = TRUE,
                            batch = list(max_size = 0L, max_wait_ms = 5L)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, async = TRUE,
                            batch = list(max_size = 2L, max_wait_ms = -1)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, async = TRUE,
                            batch = list(max_size = 2L)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, async = TRUE,
                            batch = list(max_wait_ms = 5L)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, async = TRUE,
                            batch = list(max_size = 2L, max_wait_ms = 5L, unknown = 1)))
expect_error(app_v$add_post("/b", function(reqs, ctx) NULL, async = TRUE,
                            batch = list(max_size = 2L, max_wait_ms = 5L,
                                         content_type = "bad")))
app_ok = Application$new(content_type = "application/json", executor = "mizu")
expect_silent(app_ok$add_post("/sync-default", function(reqs, ctx) NULL,
                              batch = list(max_size = 2L, max_wait_ms = 5L)))
expect_silent(app_ok$add_post("/explicit", function(reqs, ctx) NULL, async = TRUE,
                              batch = list(max_size = 2L, max_wait_ms = 5L,
                                           content_type = "text/plain")))
# batch routes default to parse_body = FALSE unless explicitly overridden
priv_ok = app_ok$.__enclos_env__$private
expect_false(priv_ok$route_table$parse_body[1L])
expect_false(priv_ok$route_table$parse_body[2L])
app_ok$add_post("/parse-explicit", function(reqs, ctx) NULL, async = TRUE,
                parse_body = TRUE, batch = list(max_size = 2L, max_wait_ms = 5L))
expect_true(priv_ok$route_table$parse_body[3L])

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  batch_post = function(base, path, bodies, content_type = "application/json") {
    aios = lapply(bodies, function(b) {
      data = if (is.character(b)) b else paste0(b)
      nanonext::ncurl_aio(
        paste0(base, path),
        method = "POST",
        headers = c("Content-Type" = content_type),
        data = data,
        response = TRUE,
        timeout = 5000L
      )
    })
    lapply(aios, function(a) {
      nanonext::call_aio(a)
      list(status = as.integer(a$status), data = paste(a$data, collapse = ""))
    })
  }
  batch_json = function(resp) {
    if (is.null(resp$data) || !nzchar(resp$data)) return(NULL)
    yyjsonr::read_json_str(resp$data)
  }
  wait_http = function(url, timeout = 25) {
    deadline = Sys.time() + timeout
    while (Sys.time() < deadline) {
      res = tryCatch(curl::curl_fetch_memory(url), error = function(e) NULL)
      if (!is.null(res) && res$status_code == 200L) return(TRUE)
      Sys.sleep(0.1)
    }
    FALSE
  }

  run_batch_http = function() {
    port = 12945L
    base = sprintf("http://127.0.0.1:%d", port)
    app = Application$new(content_type = "application/json",
                          executor = "mizu", n_workers = 2L)
    app$logger$set_log_level("error")
    app$add_metrics("/metrics", format = "json")
    app$add_get("/ping", function(.req, .res) .res$text("pong"), async = FALSE)
    app$share("model", list(name = "demo-model"))
    app$worker_setup(function() {
      st = new.env(parent = emptyenv())
      st$pid = Sys.getpid()
      st
    })
    app$add_post("/predict", function(reqs, ctx) {
      k = length(reqs)
      lapply(reqs, function(b) list(score = b$x * 2L, batch = k))
    }, async = TRUE, batch = list(max_size = 4L, max_wait_ms = 30L))
    app$add_post("/lazy", function(reqs, ctx) {
      k = length(reqs)
      lapply(reqs, function(b) list(x = b$x + 1L, batch = k))
    }, async = TRUE, parse_body = FALSE,
    batch = list(max_size = 2L, max_wait_ms = 30L))
    app$add_post("/partial", function(reqs, ctx) {
      k = length(reqs)
      lapply(reqs, function(b) {
        if (b$x < 0) {
          HTTPError$bad_request(body = paste0("negative-batch-", k))
        } else {
          list(ok = TRUE, x = b$x, batch = k)
        }
      })
    }, async = TRUE, batch = list(max_size = 2L, max_wait_ms = 30L))
    app$add_post("/mismatch", function(reqs, ctx) list(1L),
                 async = TRUE, batch = list(max_size = 2L, max_wait_ms = 30L))
    app$add_post("/boom", function(reqs, ctx) stop("boom"),
                 async = TRUE, batch = list(max_size = 2L, max_wait_ms = 30L))
    app$add_post("/slow", function(reqs, ctx) {
      Sys.sleep(0.6)
      lapply(reqs, function(b) list(ok = TRUE))
    }, async = TRUE, timeout = 0.15,
    batch = list(max_size = 2L, max_wait_ms = 20L))
    app$add_post("/wait", function(reqs, ctx) {
      k = length(reqs)
      lapply(reqs, function(b) list(n = k, x = b$x))
    }, async = TRUE, batch = list(max_size = 10L, max_wait_ms = 80L))
    app$add_post("/ctx", function(reqs, ctx) {
      k = length(reqs)
      lapply(reqs, function(b) list(
        model = ctx$shared[["model"]]$name,
        worker_pid = ctx$worker$pid,
        content_type = ctx$content_type,
        batch = k
      ))
    }, batch = list(max_size = 2L, max_wait_ms = 30L))
    app$add_post("/drain_batch", function(reqs, ctx) {
      lapply(reqs, function(b) list(x = b$x))
    }, async = TRUE, batch = list(max_size = 10L, max_wait_ms = 2000L))
    app$add_post("/mixed", function(reqs, ctx) {
      lapply(reqs, function(b) {
        if (identical(b$c, "resp")) {
          Response$new(body = "created", status_code = 201L,
                       content_type = "text/plain")
        } else if (identical(b$c, "err")) {
          simpleError("item boom")
        } else {
          b$x * 10L
        }
      })
    }, async = TRUE, batch = list(max_size = 3L, max_wait_ms = 30L))
    app$add_post("/queue_expire", function(reqs, ctx) {
      lapply(reqs, function(b) list(ok = TRUE))
    }, async = TRUE, timeout = 0.05,
    batch = list(max_size = 5L, max_wait_ms = 500L))

    proc = BackendNanonext$new()$start(
      app, port = port, host = "127.0.0.1",
      background = TRUE, shutdown_timeout = 5
    )
    on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
    expect_true(wait_http(paste0(base, "/ping")))

    # single request and concurrent requests batched together
    r1 = batch_post(base, "/predict", list('{"x":5}'))
    expect_equal(r1[[1L]]$status, 200L)
    b1 = batch_json(r1[[1L]])
    expect_equal(as.integer(b1$score), 10L)
    expect_equal(as.integer(b1$batch), 1L)

    r2 = batch_post(base, "/predict", list('{"x":5}', '{"x":7}'))
    expect_equal(vapply(r2, `[[`, integer(1), "status"), c(200L, 200L))
    b21 = batch_json(r2[[1L]])
    b22 = batch_json(r2[[2L]])
    expect_equal(as.integer(b21$score), 10L)
    expect_equal(as.integer(b22$score), 14L)
    expect_equal(as.integer(b21$batch), 2L)
    expect_equal(as.integer(b22$batch), 2L)

    # parse_body = FALSE: JSON decoded in the worker in batch
    rl = batch_post(base, "/lazy", list('{"x":1}', '{"x":2}'))
    expect_equal(vapply(rl, `[[`, integer(1), "status"), c(200L, 200L))
    expect_equal(as.integer(batch_json(rl[[1L]])$x), 2L)
    expect_equal(as.integer(batch_json(rl[[2L]])$x), 3L)
    expect_equal(as.integer(batch_json(rl[[1L]])$batch), 2L)

    # partial per-item HTTPError keeps the rest at 200
    rp = batch_post(base, "/partial", list('{"x":3}', '{"x":-1}'))
    expect_equal(rp[[1L]]$status, 200L)
    expect_equal(rp[[2L]]$status, 400L)
    bp1 = batch_json(rp[[1L]])
    expect_true(isTRUE(bp1$ok))
    expect_equal(as.integer(bp1$x), 3L)
    expect_equal(as.integer(bp1$batch), 2L)
    expect_equal(rp[[2L]]$data, "negative-batch-2")

    # length mismatch -> all requests get 500
    rm = batch_post(base, "/mismatch", list('{"x":1}', '{"x":2}'))
    expect_equal(vapply(rm, `[[`, integer(1), "status"), c(500L, 500L))

    # uncaught handler error -> all requests get 500
    rb = batch_post(base, "/boom", list('{"x":1}', '{"x":2}'))
    expect_equal(vapply(rb, `[[`, integer(1), "status"), c(500L, 500L))

    # ctx exposes shared mori state, worker-local state and content type
    rc = batch_post(base, "/ctx", list('{"x":1}', '{"x":2}'))
    expect_equal(vapply(rc, `[[`, integer(1), "status"), c(200L, 200L))
    bc1 = batch_json(rc[[1L]])
    expect_equal(bc1$model, "demo-model")
    expect_equal(bc1$content_type, "application/json")
    expect_true(as.integer(bc1$worker_pid) != Sys.getpid())
    expect_equal(as.integer(bc1$batch), 2L)

    # max_wait_ms window collects concurrent requests
    rw = batch_post(base, "/wait", list('{"x":1}', '{"x":2}'))
    expect_equal(vapply(rw, `[[`, integer(1), "status"), c(200L, 200L))
    expect_equal(as.integer(batch_json(rw[[1L]])$n), 2L)
    expect_equal(as.integer(batch_json(rw[[2L]])$n), 2L)
    rw2 = batch_post(base, "/wait", list('{"x":3}'))
    expect_equal(as.integer(batch_json(rw2[[1L]])$n), 1L)

    # mixed per-item response forms: plain value (JSON), Response, error
    rx = batch_post(base, "/mixed", list(
      '{"c":"num","x":3}', '{"c":"resp"}', '{"c":"err"}'
    ))
    expect_equal(rx[[1L]]$status, 200L)
    expect_equal(rx[[1L]]$data, "30")
    expect_equal(rx[[2L]]$status, 201L)
    expect_equal(rx[[2L]]$data, "created")
    expect_equal(rx[[3L]]$status, 500L)

    # a queued item whose own timeout expires before max_wait_ms gets 504
    t_q = Sys.time()
    rq_exp = batch_post(base, "/queue_expire", list('{"x":1}'))
    elapsed_q = as.numeric(difftime(Sys.time(), t_q, units = "secs"))
    expect_equal(rq_exp[[1L]]$status, 504L)
    expect_true(elapsed_q < 0.3)

    # timeout: all requests of the batch get 504, metrics counted per item
    rs = batch_post(base, "/slow", list('{"x":1}', '{"x":2}'))
    expect_equal(vapply(rs, `[[`, integer(1), "status"), c(504L, 504L))
    Sys.sleep(0.7)

    mres = curl::curl_fetch_memory(paste0(base, "/metrics"))
    expect_equal(mres$status_code, 200L)
    m = yyjsonr::read_json_raw(mres$content)
    expect_equal(as.integer(m$in_flight), 0L)
    expect_equal(as.integer(m$timeouts_504), 3L)
    expect_true(as.integer(m$status_4xx) >= 1L)
    expect_true(as.integer(m$status_5xx) >= 7L)

    # graceful drain flushes a pending partial batch immediately
    aio = nanonext::ncurl_aio(
      paste0(base, "/drain_batch"),
      method = "POST",
      headers = c("Content-Type" = "application/json"),
      data = '{"x":42}',
      response = TRUE,
      timeout = 5000L
    )
    Sys.sleep(0.1)
    t0 = Sys.time()
    tools::pskill(proc$pid, 15L)
    nanonext::call_aio(aio)
    elapsed = as.numeric(difftime(Sys.time(), t0, units = "secs"))
    expect_equal(as.integer(aio$status), 200L)
    expect_equal(as.integer(yyjsonr::read_json_str(paste(aio$data, collapse = ""))$x), 42L)
    expect_true(elapsed < 1.5)
    deadline = Sys.time() + 5
    while (isTRUE(suppressWarnings(tools::pskill(proc$pid, 0L))) && Sys.time() < deadline) {
      Sys.sleep(0.05)
    }
    expect_false(isTRUE(suppressWarnings(tools::pskill(proc$pid, 0L))))
  }

  run_batch_http()

  # --- max_in_flight counts each queued HTTP request ---
  run_batch_cap = function() {
    port = 12946L
    base = sprintf("http://127.0.0.1:%d", port)
    app = Application$new(content_type = "application/json",
                          executor = "mirai", n_workers = 1L,
                          max_in_flight = 1L)
    app$logger$set_log_level("off")
    app$add_get("/ping", function(.req, .res) .res$text("pong"), async = FALSE)
    app$add_post("/cap", function(reqs, ctx) {
      k = length(reqs)
      lapply(reqs, function(b) list(x = b$x, batch = k))
    }, async = TRUE, batch = list(max_size = 4L, max_wait_ms = 150L))
    proc = BackendNanonext$new()$start(
      app, port = port, host = "127.0.0.1",
      background = TRUE, shutdown_timeout = 5
    )
    on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
    expect_true(wait_http(paste0(base, "/ping")))

    aio = nanonext::ncurl_aio(
      paste0(base, "/cap"),
      method = "POST",
      headers = c("Content-Type" = "application/json"),
      data = '{"x":1}',
      response = TRUE,
      timeout = 5000L
    )
    Sys.sleep(0.03)
    res = curl::curl_fetch_memory(
      paste0(base, "/cap"),
      handle = curl::new_handle(
        postfields = '{"x":2}',
        httpheader = "Content-Type: application/json"
      )
    )
    expect_equal(res$status_code, 503L)
    expect_true(grepl("retry-after: 1", rawToChar(res$headers), ignore.case = TRUE))
    nanonext::call_aio(aio)
    expect_equal(as.integer(aio$status), 200L)
    expect_equal(as.integer(yyjsonr::read_json_str(paste(aio$data, collapse = ""))$x), 1L)
  }

  run_batch_cap()
}
