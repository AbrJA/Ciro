# Real HTTP integration tests for metrics counters, backpressure, and timeouts

run_metrics_http = function() {
  port = 12897L
  worker_url = sprintf("http://127.0.0.1:%d", port)
  app = Application$new(
    content_type = "text/plain",
    executor = "mizu",
    n_workers = 2L,
    max_in_flight = 1L,
    max_body = 1024L,
    max_streams = 1L
  )
  app$logger$set_log_level("off")
  app$add_metrics("/metrics", format = "json")
  Ciro:::.serve_add_builtin_route(app, "/health", "ok")
  Ciro:::.serve_add_builtin_route(app, "/ready", "ready")
  app$add_get("/ping", function(request, response) {
    response$set_body("pong")
  }, async = FALSE)
  app$add_get("/err", function(request, response) {
    stop("boom")
  }, async = FALSE)
  app$add_get("/slow", function(request, response) {
    Sys.sleep(0.45)
    response$set_body("late")
  }, async = TRUE, timeout = 0.12)
  app$add_get("/hold", function(request, response) {
    Sys.sleep(0.35)
    response$set_body("held")
  }, async = TRUE)
  app$add_get("/fast", function(request, response) {
    response$set_body("fast")
  }, async = TRUE)
  app$add_get("/pending", function(request, response) {
    promises::promise(function(resolve, reject) {
      later::later(function() {
        response$set_body("late-defer")
        resolve(NULL)
      }, 0.35)
    })
  }, defer = TRUE, timeout = 0.12)
  app$add_get("/defer_hold", function(request, response) {
    promises::promise(function(resolve, reject) {
      later::later(function() {
        response$set_body("defer-held")
        resolve(NULL)
      }, 0.25)
    })
  }, defer = TRUE, timeout = 0.8)
  app$add_post("/upload", function(request, response) {
    response$set_body(paste0("len:", length(request$body)))
  }, async = FALSE)
  app$add_get("/fetch_ping", function(request, response) {
    req_aio = nanonext::ncurl_aio(
      paste0(worker_url, "/ping"),
      timeout = request$context$timeout_ms,
      response = TRUE
    )
    promises::then(req_aio, function(value) {
      response$json(list(status = value$status, data = value$data))
    })
  }, defer = TRUE, timeout = 0.8)
  app$add_get("/stream", function(request, response) {
    response$set_content_type("text/event-stream")
    response$set_stream(function(stream) {
      stream$send("data: hi\n\n")
      later::later(function() try(stream$close(), silent = TRUE), 0.35)
    })
  }, stream = TRUE)

  proc = BackendNanonext$new()$start(
    app, port = port, host = "127.0.0.1",
    background = TRUE, shutdown_timeout = 5
  )
  on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
  base = sprintf("http://127.0.0.1:%d", port)

  deadline = Sys.time() + 25
  ready = FALSE
  while (Sys.time() < deadline) {
    res = tryCatch(curl::curl_fetch_memory(paste0(base, "/ping")), error = function(e) NULL)
    if (!is.null(res) && res$status_code == 200L) {
      ready = TRUE
      break
    }
    Sys.sleep(0.1)
  }
  expect_true(ready)

  get_metrics = function() {
    res = curl::curl_fetch_memory(paste0(base, "/metrics"))
    expect_equal(res$status_code, 200L)
    yyjsonr::read_json_raw(res$content)
  }
  wait_inflight = function(target = 0L, timeout = 3) {
    end = Sys.time() + timeout
    repeat {
      m = get_metrics()
      if (as.integer(m$in_flight) == target || Sys.time() >= end) {
        return(m)
      }
      Sys.sleep(0.05)
    }
  }

  # HTTP error counters (4xx and 5xx)
  res = curl::curl_fetch_memory(paste0(base, "/missing"))
  expect_equal(res$status_code, 404L)
  res = curl::curl_fetch_memory(paste0(base, "/err"))
  expect_equal(res$status_code, 500L)

  # max_body: small POST passes, oversized POST is rejected with 413
  small = curl::curl_fetch_memory(
    paste0(base, "/upload"),
    handle = curl::new_handle(
      postfields = strrep("a", 100L),
      httpheader = "Content-Type: application/octet-stream"
    )
  )
  expect_equal(small$status_code, 200L)
  expect_equal(rawToChar(small$content), "len:100")
  big = curl::curl_fetch_memory(
    paste0(base, "/upload"),
    handle = curl::new_handle(
      postfields = strrep("a", 2048L),
      httpheader = "Content-Type: application/octet-stream"
    )
  )
  expect_equal(big$status_code, 413L)

  # async task timeout -> 504, late worker result ignored
  t0 = Sys.time()
  res = curl::curl_fetch_memory(paste0(base, "/slow"))
  elapsed = as.numeric(difftime(Sys.time(), t0, units = "secs"))
  expect_equal(res$status_code, 504L)
  expect_true(elapsed < 1.0)
  m = get_metrics()
  expect_equal(as.integer(m$timeouts_504), 1L)
  expect_equal(as.integer(m$status_4xx), 2L)
  expect_equal(as.integer(m$status_5xx), 2L)
  expect_equal(as.integer(m$in_flight), 0L)
  Sys.sleep(0.5)
  m = wait_inflight(0L)
  expect_equal(as.integer(m$timeouts_504), 1L)
  expect_equal(as.integer(m$status_5xx), 2L)

  # deferred timeout -> 504, late promise resolution ignored (no double send)
  res = curl::curl_fetch_memory(paste0(base, "/pending"))
  expect_equal(res$status_code, 504L)
  Sys.sleep(0.45)
  m = wait_inflight(0L)
  expect_equal(as.integer(m$timeouts_504), 2L)
  expect_equal(as.integer(m$status_5xx), 3L)
  expect_equal(as.integer(m$in_flight), 0L)
  res = curl::curl_fetch_memory(paste0(base, "/ping"))
  expect_equal(res$status_code, 200L)

  # async backpressure: max_in_flight = 1 -> 503 + Retry-After while busy
  aio = nanonext::ncurl_aio(paste0(base, "/hold"), response = TRUE)
  Sys.sleep(0.08)
  res = curl::curl_fetch_memory(paste0(base, "/fast"))
  expect_equal(res$status_code, 503L)
  expect_true(grepl("retry-after: 1", rawToChar(res$headers), ignore.case = TRUE))
  # built-in observability routes bypass max_in_flight while saturated
  res = curl::curl_fetch_memory(paste0(base, "/health"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "ok")
  res = curl::curl_fetch_memory(paste0(base, "/ready"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "ready")
  res = curl::curl_fetch_memory(paste0(base, "/metrics"))
  expect_equal(res$status_code, 200L)
  m_sat = yyjsonr::read_json_raw(res$content)
  expect_equal(as.integer(m_sat$in_flight), 1L)
  expect_equal(as.integer(m_sat$rejected_503), 1L)
  m = get_metrics()
  expect_equal(as.integer(m$rejected_503), 1L)
  expect_equal(as.integer(m$status_5xx), 4L)
  expect_equal(as.integer(m$in_flight), 1L)
  nanonext::call_aio(aio)
  expect_equal(as.integer(aio$status), 200L)
  expect_equal(paste(aio$data, collapse = ""), "held")
  m = wait_inflight(0L)
  expect_equal(as.integer(m$in_flight), 0L)
  expect_equal(as.integer(m$rejected_503), 1L)
  expect_equal(as.integer(m$status_5xx), 4L)
  res = curl::curl_fetch_memory(paste0(base, "/fast"))
  expect_equal(res$status_code, 200L)
  m = wait_inflight(0L)
  expect_equal(as.integer(m$in_flight), 0L)

  # the same max_in_flight guard covers deferred handlers
  aio = nanonext::ncurl_aio(paste0(base, "/defer_hold"), response = TRUE)
  Sys.sleep(0.08)
  res = curl::curl_fetch_memory(paste0(base, "/fast"))
  expect_equal(res$status_code, 503L)
  expect_true(grepl("retry-after: 1", rawToChar(res$headers), ignore.case = TRUE))
  nanonext::call_aio(aio)
  expect_equal(as.integer(aio$status), 200L)
  expect_equal(paste(aio$data, collapse = ""), "defer-held")
  m = wait_inflight(0L)
  expect_equal(as.integer(m$in_flight), 0L)
  expect_equal(as.integer(m$rejected_503), 2L)
  expect_equal(as.integer(m$status_5xx), 5L)
  expect_equal(as.integer(m$timeouts_504), 2L)

  # deferred outbound HTTP via nanonext::ncurl_aio() inherits the route
  # timeout from request$context$timeout_ms
  res = curl::curl_fetch_memory(paste0(base, "/fetch_ping"))
  expect_equal(res$status_code, 200L)
  body_fetch = yyjsonr::read_json_raw(res$content)
  expect_equal(as.integer(body_fetch$status), 200L)
  expect_equal(body_fetch$data, "pong")

  # max_streams = 1: second concurrent stream is rejected with 503 + Retry-After
  aio_stream = nanonext::ncurl_aio(paste0(base, "/stream"), response = TRUE)
  Sys.sleep(0.08)
  res = curl::curl_fetch_memory(paste0(base, "/stream"))
  expect_equal(res$status_code, 503L)
  expect_true(grepl("retry-after: 1", rawToChar(res$headers), ignore.case = TRUE))
  nanonext::call_aio(aio_stream)
  expect_equal(as.integer(aio_stream$status), 200L)
  expect_true(grepl("data: hi", paste(aio_stream$data, collapse = ""), fixed = TRUE))
  m = get_metrics()
  expect_equal(as.integer(m$rejected_503), 3L)
  expect_equal(as.integer(m$status_5xx), 6L)

  # Prometheus format endpoint parses into text exposition lines
  app_prom = Application$new(content_type = "text/plain")
  app_prom$logger$set_log_level("off")
  app_prom$add_metrics("/metrics")
  mw = app_prom$process_request(Request$new(path = "/metrics"))
  expect_equal(mw$status_code, 200L)
  body_txt = paste(as.character(mw$body), collapse = "\n")
  expect_true(grepl("ciro_status_5xx 0", body_txt, fixed = TRUE))
}

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  run_metrics_http()
}
