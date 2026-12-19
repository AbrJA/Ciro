# Test app "Hello, World!"

# source helpers
source("setup.R")

# import application example
app = ex_app("content-handlers")

request_json = Request$new(path = "/json")
rs = app$process_request(request_json)
expect_equal(rs$body, charToRaw("{\"answer\":\"json\"}"))
expect_equal(rs$content_type, "application/json")

request_text = Request$new(path = "/text")
rs = app$process_request(request_text)
expect_equal(rs$body, "text")
expect_equal(rs$content_type, "text/plain")

request_xwfu = Request$new(path = "/x-www-form-urlencoded", method = "POST",
                           content_type = "application/x-www-form-urlencoded",
                           body = "foo=bar&a=b")
rs = app$process_request(request_xwfu)
expect_equal(unserialize(rs$body), list(answer = "x-www-form-urlencoded"))
expect_equal(rs$content_type, "application/x-www-form-urlencoded")

request_uct = Request$new(path = "/unknown-content-type")
rs = app$process_request(request_uct)
expect_equal(rs$body, "unknown-content-type")

request_csv = Request$new(path = "/csv")
rs = app$process_request(request_csv)
expect_equal(rs$body, "head1,head2\nval1,val2")
expect_equal(rs$content_type, "text/csv")

request_rds = Request$new(path = "/rds")
rs = app$process_request(request_rds)
expect_equal(unserialize(rs$body), list(answer = "rds"))

request_rds2 = Request$new(path = "/rds2")
rs = app$process_request(request_rds2)
expect_equal(unserialize(rs$body), list(answer = "rds2"))

HTTPError$set_content_type("application/json")
ContentHandlers = Ciro:::ContentHandlersFactory$new()
HTTPError$set_encode(ContentHandlers$get_encode("application/json"))
request_404 = Request$new(path = "/404")
rs = app$process_request(request_404)
expect_equal(rs$body, charToRaw("{\"error\":\"404 Not Found\"}"))
expect_equal(rs$content_type, "application/json")

# Test reset method
HTTPError$reset()
rq = Request$new(
  path = "/json",
  method = "POST",
  body = charToRaw("{\"hello\" : \"world\"}"),
  content_type = "application/json"
)
rs = app$process_request(rq)
expect_equal(unserialize(rs$body), list(hello = "world"))

# Test decode invalid JSON decode
rq = Request$new(
  path = "/json",
  method = "POST",
  body = charToRaw("{\"bad\" : json}"),
  content_type = "application/json"
)
rs = app$process_request(rq)
err_msg = "Error parsing JSON [Loc: 9]: unexpected character, expected a JSON value"
expect_equal(rs$body, err_msg)
expect_equal(rs$content_type, "text/plain")

# Test static files
files = c("test.R", "test.txt", "testdata.csv", "testdata.rds", "testplot.jpg",
          "testplot.pdf", "testplot.png")
request_static_files = Request$new(path = "/list_static_files")
rs = app$process_request(request_static_files)
expect_equal(sort(yyjsonr::read_json_raw(rs$body)), sort(files))

for (file in files) {
  request_file = Request$new(path = paste0("/static/", file))
  rs = app$process_request(request_file)
  expect_true(grepl(paste0(file, "$"), rs$body))
  mime = mime::guess_type(file)
  expect_equal(rs$content_type, mime)
}

cleanup_app()
