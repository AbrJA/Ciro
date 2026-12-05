# Tests for asynchronous handlers (mirai / mizu executors)

# --- executor default is sync ---
app = Application$new(content_type = "text/plain")
expect_equal(app$executor, "sync")

# --- handler-level async = TRUE works even with sync executor ---
app$add_get("/async", function(request, response) {
  response$body = "async-result"
}, async = TRUE)
rq = Request$new(path = "/async")
task = app$process_request(rq)
expect_true(inherits(task, "CiroTask"))
expect_true(inherits(task$task, "mirai"))
rs = app$process_task(task)
expect_equal(rs$body, "async-result")
expect_equal(rs$status_code, 200L)

# --- handler-level async = FALSE forces sync ---
app2 = Application$new(content_type = "text/plain", executor = "mirai")
app2$add_get("/sync", function(request, response) {
  response$body = "sync-result"
}, async = FALSE)
rq = Request$new(path = "/sync")
rs = app2$process_request(rq)
expect_true(inherits(rs, "Response"))
expect_equal(rs$body, "sync-result")

# --- executor = mirai: handlers are async by default ---
app3 = Application$new(content_type = "application/json", executor = "mirai")
app3$add_post("/echo", function(request, response) {
  response$set_body(request$body)
})
rq = Request$new(path = "/echo", method = "POST", body = charToRaw('{"x": 1}'), content_type = "application/json")
task = app3$process_request(rq)
expect_true(inherits(task, "CiroTask"))
rs = app3$process_task(task)
expect_equivalent(yyjsonr::read_json_str(rs$body), list(x = 1))
expect_equal(rs$content_type, "application/json")

# --- HTTPError raised inside a daemon ---
app3$add_get("/raise", function(request, response) {
  raise(HTTPError$bad_request(body = list(error = "bad")))
})
rq = Request$new(path = "/raise")
task = app3$process_request(rq)
rs = app3$process_task(task)
expect_equal(rs$status_code, 400L)
expect_true(grepl("bad", rs$body, fixed = TRUE))

# --- plain R error inside a daemon -> 500 ---
app3$add_get("/boom", function(request, response) {
  stop("kaboom")
})
rq = Request$new(path = "/boom")
task = app3$process_request(rq)
rs = app3$process_task(task)
expect_equal(rs$status_code, 500L)

# --- response middlewares run after the daemon finishes ---
mw = Middleware$new(
  process_request = function(request, response) TRUE,
  process_response = function(request, response) {
    response$headers[["X-MW"]] = "applied"
    TRUE
  },
  id = "mw"
)
app4 = Application$new(content_type = "text/plain", executor = "mirai", middleware = list(mw))
app4$add_get("/mw", function(request, response) {
  response$body = "ok"
})
rq = Request$new(path = "/mw")
task = app4$process_request(rq)
rs = app4$process_task(task)
expect_equal(rs$body, "ok")
expect_equal(rs$headers[["X-MW"]], "applied")

# --- path parameters available in daemons ---
app3$add_get("/say/{name}", function(request, response) {
  response$set_body(list(hello = request$parameters_path[["name"]]))
}, match = "regex")
rq = Request$new(path = "/say/world")
task = app3$process_request(rq)
rs = app3$process_task(task)
expect_equivalent(yyjsonr::read_json_str(rs$body), list(hello = "world"))

# --- share() registers objects (mori backed) ---
app5 = Application$new(content_type = "application/json", executor = "mirai")
app5$share("model", list(coefficients = 1:10, name = "m1"))
expect_equal(names(app5$shared), "model")
expect_equal(app5$shared$model$name, "m1")
expect_true(mori::is_shared(app5$shared$model) ||
            mori::is_shared(app5$shared$model$coefficients))

# --- shared state available in daemons via request$context$shared ---
app5$add_get("/model", function(request, response) {
  model = request$context$shared[["model"]]
  response$set_body(list(name = model$name, n = length(model$coefficients)))
})
rq = Request$new(path = "/model")
task = app5$process_request(rq)
rs = app5$process_task(task)
expect_equivalent(yyjsonr::read_json_str(rs$body), list(name = "m1", n = 10L))

# --- handler returning a new Response object ---
app6 = Application$new(content_type = "text/plain", executor = "mirai")
app6$add_get("/fresh", function(request, response) {
  Response$new(body = "fresh", status_code = 201L)
})
rq = Request$new(path = "/fresh")
task = app6$process_request(rq)
rs = app6$process_task(task)
expect_equal(rs$body, "fresh")
expect_equal(rs$status_code, 201L)

# --- executor = mizu ---
app7 = Application$new(content_type = "application/json", executor = "mizu")
app7$add_post("/mizu", function(request, response) {
  response$set_body(list(engine = "mizu", worker = Sys.getpid()))
})
rq = Request$new(path = "/mizu", method = "POST")
task = app7$process_request(rq)
expect_true(inherits(task, "CiroTask"))
expect_true(inherits(task$task, "mizu_task"))
rs = app7$process_task(task)
body = yyjsonr::read_json_str(rs$body)
expect_equal(body$engine, "mizu")
expect_true(body$worker != Sys.getpid())

# --- cleanup ---
app7$stop_workers()
try(mirai::daemons(0), silent = TRUE)
