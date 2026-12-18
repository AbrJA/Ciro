# Real HTTP integration tests for asynchronous applications (mirai / mizu)

run_async_http = function(executor, port) {
  tmp_dir = tempfile("ciro-async-http-")
  dir.create(tmp_dir, recursive = TRUE)
  server_script = file.path(tmp_dir, "server.R")
  code = sprintf('
  library(Ciro)
  app = Application$new(content_type = "application/json", executor = "%s", n_workers = 2L)
  app$logger$set_log_level("off")
  app$share("model", list(name = "demo-model", coef = 1:3))
  app$add_get("/ok", function(request, response) {
    response$set_body(list(ok = TRUE, pid = Sys.getpid()))
  })
  app$add_post("/echo", function(request, response) {
    response$set_body(list(title = request$body$title, q = request$parameters_query[["q"]]))
  })
  app$add_get("/shared", function(request, response) {
    model = request$context$shared[["model"]]
    response$set_body(list(name = model$name))
  })
  app$add_get("/err", function(request, response) stop("boom"))
  app$add_get("/raise", function(request, response) {
    raise(HTTPError$bad_request(body = list(error = "bad")))
  })
  backend = BackendNanonext$new()
  backend$start(app, port = %d, host = "127.0.0.1")
  ', executor, port)
  writeLines(code, server_script)
  pid = sys::exec_background(
    file.path(R.home("bin"), "Rscript"),
    args = server_script,
    std_out = FALSE,
    std_err = FALSE
  )
  on.exit({
    tools::pskill(pid)
    unlink(tmp_dir, recursive = TRUE)
  }, add = TRUE)
  base_url = sprintf("http://127.0.0.1:%d", port)
  ready = FALSE
  deadline = Sys.time() + 25
  while (Sys.time() < deadline) {
    res = tryCatch(
      curl::curl_fetch_memory(paste0(base_url, "/ok")),
      error = function(e) NULL
    )
    if (!is.null(res) && res$status_code == 200L) {
      ready = TRUE
      break
    }
    Sys.sleep(0.1)
  }
  expect_true(ready)

  # pooled worker Request/Response reuse across repeated requests
  for (i in 1:5) {
    res = curl::curl_fetch_memory(paste0(base_url, "/ok"))
    expect_equal(res$status_code, 200L)
    body = yyjsonr::read_json_raw(res$content)
    expect_true(isTRUE(body$ok))
    expect_true(body$pid != Sys.getpid())
  }

  # POST JSON body + query string decoded in the coordinator, handler in worker
  res = curl::curl_fetch_memory(
    paste0(base_url, "/echo?q=hello"),
    handle = curl::new_handle(
      postfields = '{"title":"hi"}',
      httpheader = "Content-Type: application/json"
    )
  )
  expect_equal(res$status_code, 200L)
  body = yyjsonr::read_json_raw(res$content)
  expect_equal(body$title, "hi")
  expect_equal(body$q, "hello")

  # shared state in worker
  res = curl::curl_fetch_memory(paste0(base_url, "/shared"))
  expect_equal(res$status_code, 200L)
  expect_equal(yyjsonr::read_json_raw(res$content)$name, "demo-model")

  # worker errors produce error responses and the server keeps working
  res = curl::curl_fetch_memory(paste0(base_url, "/err"))
  expect_equal(res$status_code, 500L)
  res = curl::curl_fetch_memory(paste0(base_url, "/raise"))
  expect_equal(res$status_code, 400L)
  expect_true(grepl("bad", rawToChar(res$content), fixed = TRUE))
  res = curl::curl_fetch_memory(paste0(base_url, "/ok"))
  expect_equal(res$status_code, 200L)
}

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  run_async_http("mirai", 12874L)
  run_async_http("mizu", 12875L)
}
