source("setup.R")

# from_json exported counterpart of to_json
expect_equal(from_json(to_json(list(a = 1L, b = "x"))), list(a = 1L, b = "x"))
expect_equal(from_json(charToRaw('{"x":true}')), list(x = TRUE))

# middleware response pipeline ordering and error handling via collaborator
order = character(0)
mw1 = Middleware$new(
  process_request = function(request, response) {
    order <<- c(order, "req1")
    TRUE
  },
  process_response = function(request, response) {
    order <<- c(order, "resp1")
    response$set_header("X-One", "1")
    TRUE
  },
  id = "mw1"
)
mw2 = Middleware$new(
  process_request = function(request, response) {
    order <<- c(order, "req2")
    TRUE
  },
  process_response = function(request, response) {
    order <<- c(order, "resp2")
    response$set_header("X-Two", "2")
    TRUE
  },
  id = "mw2"
)
app = Application$new(content_type = "text/plain",
                      middleware = list(EncodeDecodeMiddleware$new(), mw1, mw2))
app$logger$set_log_level("off")
app$add_get("/x", function(request, response) {
  order <<- c(order, "handler")
  response$set_body("ok")
})
rs = app$process_request(Request$new(path = "/x"))
expect_equal(rs$status_code, 200L)
expect_equal(rs$body, "ok")
expect_equal(order, c("req1", "req2", "handler", "resp2", "resp1"))
expect_equal(rs$get_header("X-One"), "1")
expect_equal(rs$get_header("X-Two"), "2")

# response middleware errors are converted without leaking stale state
mw_bad = Middleware$new(
  process_request = function(request, response) TRUE,
  process_response = function(request, response) {
    response$set_cookie("sid", "leak")
    stop("mw boom")
  },
  id = "mw-bad"
)
app_bad = Application$new(content_type = "text/plain",
                          middleware = list(EncodeDecodeMiddleware$new(), mw_bad))
app_bad$logger$set_log_level("off")
app_bad$add_get("/x", function(request, response) response$set_body("ok"))
rs_bad = app_bad$process_request(Request$new(path = "/x"))
expect_equal(rs_bad$status_code, 500L)
expect_equal(length(rs_bad$cookies), 0L)

# output includes both middleware capabilities
out = capture.output(print(app))
expect_true(any(grepl("[request][response]: mw1", out, fixed = TRUE)))

cleanup_app()
