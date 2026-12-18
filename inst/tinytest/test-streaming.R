# Tests for chunked streaming responses (Stream, Response$set_stream, backend)

options(Ciro.runtime.asserts = TRUE)

new_mock_conn = function(id = 1L) {
  state = new.env(parent = emptyenv())
  state$id = id
  state$status = NULL
  state$headers = list()
  state$chunks = list()
  state$closed = FALSE
  state$conn_closes = 0L
  state$send_result = 0L
  state$set_status = function(code) {
    state$status = code
    invisible()
  }
  state$set_header = function(name, value) {
    state$headers[[name]] = value
    invisible()
  }
  state$send = function(data) {
    state$chunks[[length(state$chunks) + 1L]] = data
    state$send_result
  }
  state$close = function() {
    state$closed = TRUE
    state$conn_closes = state$conn_closes + 1L
    invisible()
  }
  state
}

# --- Stream: lazy headers, send variants, close semantics ---
conn = new_mock_conn(7L)
s = Stream$new(
  conn,
  status = 201L,
  headers = c("Content-Type" = "text/event-stream", "Cache-Control" = "no-cache")
)
expect_equal(s$id, 7L)
expect_false(s$closed)
expect_false(s$sent)
expect_null(conn$status)
expect_equal(length(conn$headers), 0L)

expect_true(s$send("data: a\n\n"))
expect_true(s$sent)
expect_equal(conn$status, 201L)
expect_equal(conn$headers[["Content-Type"]], "text/event-stream")
expect_equal(conn$headers[["Cache-Control"]], "no-cache")
expect_equal(length(conn$chunks), 1L)
expect_equal(conn$chunks[[1L]], "data: a\n\n")

expect_true(s$send("data: b\n\n"))
expect_equal(length(conn$chunks), 2L)

# multi-element character vectors are collapsed (nanonext's conn$send only
# transmits the first element)
expect_true(s$send(c("data: ", "c\n\n")))
expect_equal(conn$chunks[[3L]], "data: c\n\n")

# raw chunks are passed through
expect_true(s$send(charToRaw("raw-chunk")))
expect_true(is.raw(conn$chunks[[4L]]))
expect_equal(conn$chunks[[4L]], charToRaw("raw-chunk"))

# empty data is ignored (an empty send would terminate the chunked response)
n_chunks = length(conn$chunks)
expect_true(s$send(""))
expect_true(s$send(character(0)))
expect_true(s$send(raw(0)))
expect_equal(length(conn$chunks), n_chunks)

# only character or raw data is accepted
expect_error(s$send(123))
expect_error(s$send(list()))
expect_false(s$closed)

# on_close handlers run once on close, in registration order
called = 0L
s$on_close(function() called <<- called + 1L)
s$on_close(function() called <<- called + 10L)
expect_true(s$close())
expect_true(s$closed)
expect_true(conn$closed)
expect_equal(conn$conn_closes, 1L)
expect_equal(called, 11L)

# close() and send() are idempotent after close
expect_false(s$close())
expect_false(s$send("late"))
expect_equal(called, 11L)
expect_equal(conn$conn_closes, 1L)

# on_close registered after close runs immediately
s$on_close(function() called <<- called + 100L)
expect_equal(called, 111L)

# state bindings are read-only
expect_error(s$closed <- TRUE)
expect_error(s$sent <- TRUE)

# --- Stream: close without sending emits an empty chunked response ---
conn2 = new_mock_conn(8L)
s2 = Stream$new(conn2, status = 200L, headers = c("Content-Type" = "text/plain"))
expect_true(s2$close())
expect_equal(conn2$status, 200L)
expect_equal(conn2$headers[["Content-Type"]], "text/plain")
expect_equal(length(conn2$chunks), 1L)
expect_identical(conn2$chunks[[1L]], "")
expect_true(conn2$closed)

# --- Stream: connection failure detected from errorValue return ---
conn3 = new_mock_conn(9L)
conn3$send_result = structure(7L, class = c("errorValue", "try-error"))
s3 = Stream$new(conn3)
closed_calls = 0L
s3$on_close(function() closed_calls <<- closed_calls + 1L)
expect_false(s3$send("data: x\n\n"))
expect_true(s3$closed)
expect_equal(closed_calls, 1L)
# the failed send does not try to close the connection again
expect_false(conn3$closed)

# --- Stream: connection send throwing an error is handled the same way ---
conn4 = new_mock_conn(10L)
conn4$send = function(data) stop("send failed")
s4 = Stream$new(conn4)
expect_false(s4$send("x"))
expect_true(s4$closed)

# --- Stream: abort() closes the stream without touching the connection ---
conn5 = new_mock_conn(11L)
s5 = Stream$new(conn5, headers = c("Content-Type" = "text/plain"))
abort_calls = 0L
s5$on_close(function() abort_calls <<- abort_calls + 1L)
expect_true(s5$abort())
expect_true(s5$closed)
expect_false(conn5$closed)
expect_null(conn5$status)
expect_equal(abort_calls, 1L)
expect_false(s5$abort())
expect_equal(abort_calls, 1L)

# --- Response: set_stream / reset / validation ---
rs = Response$new()
expect_null(rs$stream)
producer = function(stream) stream$close()
rs$set_stream(producer)
expect_identical(rs$stream, producer)
rs$reset()
expect_null(rs$stream)
expect_error(Response$new()$set_stream("not a function"))
expect_error(Response$new()$set_stream(function(a, b) NULL))

# --- Application: stream = TRUE routes ---
app = Application$new(content_type = "text/plain")
expect_false(app$stream_enabled)
expect_error(app$add_route("/a", "GET", function(rq, rs) NULL, stream = TRUE, async = TRUE))

app$add_get("/events", function(request, response) {
  response$set_content_type("text/event-stream")
  response$set_header("Cache-Control", "no-cache")
  response$set_stream(function(stream) {
    stream$send("data: hi\n\n")
    stream$close()
  })
}, stream = TRUE)
expect_true(app$stream_enabled)

rs = app$process_request(Request$new(path = "/events"))
expect_true(inherits(rs, "Response"))
expect_true(is.function(rs$stream))
expect_equal(rs$content_type, "text/event-stream")
expect_equal(rs$headers[["Cache-Control"]], "no-cache")
# EncodeDecodeMiddleware must not touch streaming responses
expect_null(rs$body)

# pooled response is reset: stream field does not leak between requests
app$add_get("/plain", function(request, response) {
  response$set_body("plain")
})
rs_plain = app$process_request(Request$new(path = "/plain"))
expect_null(rs_plain$stream)
expect_equal(rs_plain$body, "plain")
rs_events = app$process_request(Request$new(path = "/events"))
expect_true(is.function(rs_events$stream))

# streaming routes always run synchronously, even with an async executor
app_async = Application$new(content_type = "text/plain", executor = "mirai")
app_async$add_get("/events", function(request, response) {
  response$set_stream(function(stream) {
    stream$send("x")
    stream$close()
  })
}, stream = TRUE)
rs = app_async$process_request(Request$new(path = "/events"))
expect_true(inherits(rs, "Response"))
expect_true(is.function(rs$stream))

# --- Application: set_stream inside an async worker is rejected ---
app_async2 = Application$new(content_type = "text/plain", executor = "mirai")
app_async2$logger$set_log_level("off")
app_async2$add_get("/wants-stream", function(request, response) {
  response$set_stream(function(stream) stream$close())
})
task = app_async2$process_request(Request$new(path = "/wants-stream"))
expect_true(inherits(task, "CiroTask"))
rs = app_async2$process_task(task)
expect_equal(rs$status_code, 500L)
app_async2$stop_workers()
try(mirai::daemons(0), silent = TRUE)

# --- BackendNanonext: stream dispatch internals with mock connections ---
backend = BackendNanonext$new()
priv = backend$.__enclos_env__$private
quiet_app = Application$new(content_type = "text/plain")
quiet_app$logger$set_log_level("off")
rq = Request$new(path = "/stream")

# stream produced successfully
conn = new_mock_conn(20L)
rs = Response$new(content_type = "text/event-stream")
rs$set_header("Cache-Control", "no-cache")
rs$set_stream(function(stream) {
  stream$send("data: 1\n\n")
  stream$send(charToRaw("data: 2\n\n"))
  stream$close()
})
priv$dispatch_response(conn, rs, quiet_app, rq)
expect_equal(conn$status, 200L)
expect_equal(conn$headers[["Content-Type"]], "text/event-stream")
expect_equal(conn$headers[["Cache-Control"]], "no-cache")
expect_equal(conn$headers[["Connection"]], "close")
expect_equal(length(conn$chunks), 2L)
expect_equal(conn$chunks[[1L]], "data: 1\n\n")
expect_equal(conn$chunks[[2L]], charToRaw("data: 2\n\n"))
expect_true(conn$closed)
expect_equal(length(ls(priv$streams)), 0L)

# regular response through the same dispatch path
conn_r = new_mock_conn(21L)
rs_r = Response$new(body = "ok", content_type = "text/plain")
priv$dispatch_response(conn_r, rs_r, quiet_app, rq)
expect_equal(conn_r$status, 200L)
expect_equal(conn_r$headers[["Content-Type"]], "text/plain")
expect_equal(conn_r$headers[["Connection"]], "close")
expect_equal(conn_r$chunks[[1L]], "ok")
expect_true(conn_r$closed)

# producer error before the first chunk -> regular 500 response
conn = new_mock_conn(22L)
rs = Response$new(content_type = "text/plain")
rs$set_stream(function(stream) stop("producer failed"))
priv$dispatch_response(conn, rs, quiet_app, rq)
expect_equal(conn$status, 500L)
expect_true(length(conn$chunks) >= 1L)
expect_true(conn$closed)
expect_equal(length(ls(priv$streams)), 0L)

# producer error after the first chunk -> stream is terminated
conn = new_mock_conn(23L)
rs = Response$new(content_type = "text/plain")
rs$set_stream(function(stream) {
  stream$send("partial")
  stop("late failure")
})
priv$dispatch_response(conn, rs, quiet_app, rq)
expect_equal(conn$status, 200L)
expect_equal(conn$chunks[[1L]], "partial")
expect_equal(length(conn$chunks), 1L)
expect_true(conn$closed)
expect_equal(length(ls(priv$streams)), 0L)

# producer scheduling later sends: stream stays open and closes on request
conn = new_mock_conn(24L)
box = new.env(parent = emptyenv())
rs = Response$new(content_type = "text/event-stream")
rs$set_stream(function(stream) {
  box$stream = stream
})
priv$dispatch_response(conn, rs, quiet_app, rq)
expect_false(conn$closed)
expect_false(box$stream$closed)
expect_equal(length(ls(priv$streams)), 1L)
# simulated connection close callback from nanonext
priv$close_stream(conn$id)
expect_true(box$stream$closed)
expect_true(conn$closed)
expect_equal(length(ls(priv$streams)), 0L)

# handler list with stream_delayed close: on_close cleanup callback on disconnect
conn = new_mock_conn(25L)
box2 = new.env(parent = emptyenv())
rs = Response$new(content_type = "text/event-stream")
rs$set_stream(function(stream) {
  box2$stream = stream
  stream$on_close(function() box2$cleaned = TRUE)
})
priv$dispatch_response(conn, rs, quiet_app, rq)
conn$send_result = structure(7L, class = c("errorValue", "try-error"))
expect_false(box2$stream$send("data: x\n\n"))
expect_true(box2$stream$closed)
expect_true(box2$cleaned)
expect_equal(length(ls(priv$streams)), 0L)

# stream_wire: status, content type, headers, cookies and defaults
rs = Response$new(content_type = "application/x-ndjson", status_code = 201L)
rs$set_header("X-Test", "yes")
rs$set_cookie("session", "abc")
wire = priv$stream_wire(rs)
expect_equal(wire$status, 201L)
expect_equal(unname(wire$headers[["Content-Type"]]), "application/x-ndjson")
expect_equal(wire$headers[["X-Test"]], "yes")
expect_equal(unname(wire$headers[["Connection"]]), "close")
expect_true("Set-Cookie" %in% names(wire$headers))
wire_default = priv$stream_wire(list(
  status_code = NULL, headers = list(), cookies = list(),
  content_type = "text/plain"
))
expect_equal(wire_default$status, 200L)
expect_equal(unname(wire_default$headers[["Content-Type"]]), "text/plain")
expect_equal(unname(wire_default$headers[["Connection"]]), "close")

# --- Integration: real nanonext server (same gate as test-cl-application.R) ---
run_stream_integration = function() {
  port = 12873L
  tmp_dir = tempfile("ciro-stream-")
  dir.create(tmp_dir, recursive = TRUE)
  server_script = file.path(tmp_dir, "server.R")
  code = sprintf('
  library(Ciro)
  app = Application$new(content_type = "text/plain")
  app$logger$set_log_level("off")
  app$share("model", list(name = "demo-model"))
  app$add_get("/shared", function(request, response) {
    response$set_body(request$context$shared[["model"]]$name)
  })
  app$add_get("/json", function(request, response) {
    response$set_content_type("application/json")
    response$set_body(list(ok = TRUE))
  })
  app$add_get("/cookie", function(request, response) {
    response$set_cookie("session", "abc")
    response$set_body("ck")
  })
  app$add_get("/sse", function(request, response) {
    response$set_content_type("text/event-stream")
    response$set_header("Cache-Control", "no-cache")
    response$set_stream(function(stream) {
      stream$send(nanonext::format_sse(data = "one", id = "1"))
      later::later(function() {
        if (!stream$closed) {
          stream$send(nanonext::format_sse(data = "two", id = "2"))
        }
        stream$close()
      }, 0.05)
    })
  }, stream = TRUE)
  app$add_get("/ndjson", function(request, response) {
    response$set_content_type("application/x-ndjson")
    response$set_stream(function(stream) {
      stream$send(charToRaw("{\\"i\\":1}\\n"))
      stream$send("{\\"i\\":2}\\n")
      stream$close()
    })
  }, stream = TRUE)
  app$add_get("/boom", function(request, response) {
    response$set_stream(function(stream) stop("producer failed"))
  }, stream = TRUE)
  app$add_get("/plain", function(request, response) {
    response$set_body("plain body")
  })
  backend = BackendNanonext$new()
  backend$start(app, port = %d, host = "127.0.0.1")
  ', port)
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
  deadline = Sys.time() + 20
  while (Sys.time() < deadline) {
    res = tryCatch(
      curl::curl_fetch_memory(paste0(base_url, "/plain")),
      error = function(e) NULL
    )
    if (!is.null(res) && res$status_code == 200L) {
      ready = TRUE
      break
    }
    Sys.sleep(0.1)
  }
  expect_true(ready)

  res = curl::curl_fetch_memory(paste0(base_url, "/sse"))
  expect_equal(res$status_code, 200L)
  body = rawToChar(res$content)
  expect_true(grepl("data: one", body, fixed = TRUE))
  expect_true(grepl("data: two", body, fixed = TRUE))
  headers_txt = rawToChar(res$headers)
  expect_true(grepl("text/event-stream", headers_txt, fixed = TRUE))
  expect_true(grepl("chunked", headers_txt, ignore.case = TRUE))
  expect_true(grepl("Connection: close", headers_txt, ignore.case = TRUE))

  res = curl::curl_fetch_memory(paste0(base_url, "/ndjson"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), '{"i":1}\n{"i":2}\n')
  expect_true(grepl("application/x-ndjson", rawToChar(res$headers), fixed = TRUE))

  res = curl::curl_fetch_memory(paste0(base_url, "/boom"))
  expect_equal(res$status_code, 500L)

  res = curl::curl_fetch_memory(paste0(base_url, "/plain"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "plain body")

  # shared state in the sync fast path
  res = curl::curl_fetch_memory(paste0(base_url, "/shared"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "demo-model")

  # JSON response (response middleware fast path)
  res = curl::curl_fetch_memory(paste0(base_url, "/json"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), '{"ok":true}')

  # cookies (wire conversion R fallback)
  res = curl::curl_fetch_memory(paste0(base_url, "/cookie"))
  expect_equal(res$status_code, 200L)
  expect_equal(rawToChar(res$content), "ck")
  expect_true(grepl("Set-Cookie: session=abc", rawToChar(res$headers), fixed = TRUE))
}

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  run_stream_integration()
}
