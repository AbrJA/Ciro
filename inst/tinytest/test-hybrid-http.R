# Real HTTP integration test for hybrid transport (sync keep-alive routes
# alongside async/streaming routes) through serve() with worker processes.

run_hybrid_http = function() {
  port = 12880L
  tmp_dir = tempfile("ciro-hybrid-http-")
  dir.create(tmp_dir, recursive = TRUE)
  on.exit(unlink(tmp_dir, recursive = TRUE), add = TRUE)

  worker_url = sprintf("http://127.0.0.1:%d", port + 1L)
  app = Application$new(content_type = "application/json", executor = "mizu", n_workers = 1L)
  app$logger$set_log_level("off")
  app$share("model", list(name = "demo-model"))
  worker_box = new.env(parent = emptyenv())
  worker_box$label = "initial"
  app$on_message(function(message) {
    if (identical(message$type, "set_label")) {
      worker_box$label = message$value
    }
  })
  app$add_get("/label", function(request, response) {
    response$set_content_type("text/plain")
    response$set_body(worker_box$label)
  }, async = FALSE)
  app$add_get("/ping", function(request, response) {
    response$set_content_type("text/plain")
    response$set_body("pong")
  }, async = FALSE)
  app$add_get("/health", function(request, response) {
    response$set_body(list(status = "ok"))
  }, async = FALSE)
  app$add_get("/shared", function(request, response) {
    response$set_body(list(name = request$context$shared[["model"]]$name))
  }, async = FALSE)
  app$add_post("/echo", function(request, response) {
    response$set_body(list(title = request$body$title, q = request$parameters_query[["q"]]))
  })
  # exact sync route under a prefix shared with an async regex route
  app$add_get("/items/list", function(request, response) {
    response$set_content_type("text/plain")
    response$set_body("items-list")
  }, async = FALSE)
  app$add_get("/items/{id}/events", function(request, response) {
    response$set_body(list(id = request$parameters_path[["id"]]))
  }, match = "regex")
  app$add_get("/sse", function(request, response) {
    response$set_content_type("text/event-stream")
    response$set_stream(function(stream) {
      stream$send(nanonext::format_sse(data = "hello", id = "1"))
      stream$close()
    })
  }, stream = TRUE)
  app$add_get("/err", function(request, response) stop("boom"))
  # deferred handler: outbound non-blocking HTTP to the same worker's /ping
  app$add_get("/defer", function(request, response) {
    promises::then(
      promises::as.promise(nanonext::ncurl_aio(paste0(worker_url, "/ping"), timeout = 5000L)),
      function(value) {
        response$set_content_type("text/plain")
        response$set_body(paste0("proxied:", value$data))
      }
    )
  }, defer = TRUE)

  # serve_background() returns after workers are ready and writes the nginx
  # configuration even when nginx is not started.
  handle = serve_background(
    app,
    port = port,
    workers = 1L,
    n_workers = 1L,
    config_dir = tmp_dir,
    nginx = FALSE,
    log_level = "off"
  )
  on.exit(try(handle$stop(), silent = TRUE), add = TRUE)

  nginx_conf = readLines(file.path(tmp_dir, "nginx.conf"), warn = FALSE)
  conf_txt = paste(nginx_conf, collapse = "\n")
  expect_true(grepl("keepalive 256;", conf_txt, fixed = TRUE))
  expect_true(grepl("location = /echo {", conf_txt, fixed = TRUE))
  expect_true(grepl("location = /sse {", conf_txt, fixed = TRUE))
  expect_true(grepl("location = /defer {", conf_txt, fixed = TRUE))
  expect_true(grepl("location /items/ {", conf_txt, fixed = TRUE))
  expect_true(grepl("proxy_http_version 1.0;", conf_txt, fixed = TRUE))

  deadline = Sys.time() + 20
  ready = FALSE
  while (Sys.time() < deadline) {
    res = tryCatch(
      curl::curl_fetch_memory(paste0(worker_url, "/ping")),
      error = function(e) NULL
    )
    if (!is.null(res) && res$status_code == 200L) {
      ready = TRUE
      break
    }
    Sys.sleep(0.1)
  }
  expect_true(ready)

  # sync plain-text route keeps the regular handler (Content-Length, no
  # chunked transfer encoding)
  res = curl::curl_fetch_memory(paste0(worker_url, "/ping"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "pong")
  hdr = rawToChar(res$headers)
  expect_true(grepl("Content-Length", hdr, fixed = TRUE))
  expect_false(grepl("Transfer-Encoding", hdr, ignore.case = TRUE))

  # sync JSON route
  res = curl::curl_fetch_memory(paste0(worker_url, "/health"))
  expect_equal(res$status_code, 200L)
  expect_equal(yyjsonr::read_json_raw(res$content)$status, "ok")

  # sync route with shared state
  res = curl::curl_fetch_memory(paste0(worker_url, "/shared"))
  expect_equal(res$status_code, 200L)
  expect_equal(yyjsonr::read_json_raw(res$content)$name, "demo-model")

  # async route (POST JSON + query)
  res = curl::curl_fetch_memory(
    paste0(worker_url, "/echo?q=hello"),
    handle = curl::new_handle(
      postfields = '{"title":"hi"}',
      httpheader = "Content-Type: application/json"
    )
  )
  expect_equal(res$status_code, 200L)
  body = yyjsonr::read_json_raw(res$content)
  expect_equal(body$title, "hi")
  expect_equal(body$q, "hello")

  # sync exact route under the async regex prefix still resolves correctly
  res = curl::curl_fetch_memory(paste0(worker_url, "/items/list"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "items-list")

  # async regex-template route
  res = curl::curl_fetch_memory(paste0(worker_url, "/items/42/events"))
  expect_equal(res$status_code, 200L)
  expect_equal(yyjsonr::read_json_raw(res$content)$id, "42")

  # streaming route served by the true streaming handler
  res = curl::curl_fetch_memory(paste0(worker_url, "/sse"))
  expect_equal(res$status_code, 200L)
  expect_true(grepl("data: hello", rawToChar(res$content), fixed = TRUE))
  expect_true(grepl("chunked", rawToChar(res$headers), ignore.case = TRUE))

  # deferred handler resolved via ncurl_aio on the event loop
  res = curl::curl_fetch_memory(paste0(worker_url, "/defer"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "proxied:pong")

  # async error and recovery
  res = curl::curl_fetch_memory(paste0(worker_url, "/err"))
  expect_equal(res$status_code, 500L)
  res = curl::curl_fetch_memory(paste0(worker_url, "/ping"))
  expect_equal(res$status_code, 200L)

  # parent-to-workers bus: broadcast triggers on_message callbacks in workers
  Sys.sleep(0.5)
  expect_equal(rawToChar(curl::curl_fetch_memory(paste0(worker_url, "/label"))$content), "initial")
  handle$broadcast(list(type = "set_label", value = "from-parent"))
  deadline = Sys.time() + 10
  label_ok = FALSE
  while (Sys.time() < deadline) {
    r = tryCatch(curl::curl_fetch_memory(paste0(worker_url, "/label")), error = function(e) NULL)
    if (!is.null(r) && r$status_code == 200L && identical(rawToChar(r$content), "from-parent")) {
      label_ok = TRUE
      break
    }
    Sys.sleep(0.1)
  }
  expect_true(label_ok)

  # hot shared-state reload propagates to worker processes
  handle$update_shared("model", list(name = "updated-model"))
  deadline = Sys.time() + 10
  shared_ok = FALSE
  while (Sys.time() < deadline) {
    r = tryCatch(curl::curl_fetch_memory(paste0(worker_url, "/shared")), error = function(e) NULL)
    if (!is.null(r) && r$status_code == 200L &&
        identical(yyjsonr::read_json_raw(r$content)$name, "updated-model")) {
      shared_ok = TRUE
      break
    }
    Sys.sleep(0.1)
  }
  expect_true(shared_ok)

  # unmatched path/method on the regular fallback handler (Ciro returns 404
  # when the method has routes registered but not for this path)
  res = curl::curl_fetch_memory(paste0(worker_url, "/missing"))
  expect_equal(res$status_code, 404L)
  res = curl::curl_fetch_memory(
    paste0(worker_url, "/ping"),
    handle = curl::new_handle(postfields = "x")
  )
  expect_equal(res$status_code, 404L)
}

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  run_hybrid_http()
}
