# Exercise examples that are not covered by the dedicated app tests,
# and make sure every shipped example parses.

source("setup.R")

example_files = list.files(
  system.file("examples", package = "Ciro"),
  pattern = "[.]R$", recursive = TRUE, full.names = TRUE
)
expect_true(length(example_files) > 0L)
for (f in example_files) {
  expect_silent(parse(f))
}

# echo
app = ex_app("echo")
app$logger$set_log_level("off")
r = app$process_request(Request$new(
  path = "/echo", method = "POST", content_type = "application/json",
  body = charToRaw('{"a":1}')
))
expect_equal(r$status_code, 200L)
expect_true(all(c("path", "headers", "parameters", "body") %in%
                  names(yyjsonr::read_json_raw(r$body))))

# fibonacci-numbers
app = ex_app("fibonacci-numbers")
app$logger$set_log_level("off")
r = app$process_request(Request$new(path = "/fib", parameters_query = list(n = "10")))
expect_equal(r$status_code, 200L)
expect_equal(r$body, "55")

# predict-lm
if (requireNamespace("jsonlite", quietly = TRUE)) {
  app = ex_app("predict-lm")
  app$logger$set_log_level("off")
  r_get = app$process_request(Request$new(path = "/predict", parameters_query = list(x = "1")))
  expect_equal(r_get$status_code, 200L)
  r_post = app$process_request(Request$new(
    path = "/predict", method = "POST", content_type = "application/json",
    body = charToRaw('{"x":1}')
  ))
  expect_equal(r_post$status_code, 200L)
  r_bad = app$process_request(Request$new(
    path = "/predict", method = "POST", content_type = "application/json",
    body = charToRaw('{"y":1}')
  ))
  expect_equal(r_bad$status_code, 400L)
}

# multipart
app = ex_app("multipart")
app$logger$set_log_level("off")
tmp_csv = tempfile(fileext = ".csv")
writeLines(c("a,b", "1,2"), tmp_csv)
body = make_multipart_body(list(), list(csv = list(path = tmp_csv, ctype = "text/csv")))
backend = Ciro:::BackendNanonext$new()
rq = backend$set_request(list(
  uri = "/echo_csv", method = "POST",
  headers = c("Content-Type" = attr(body, "content-type")),
  body = body
))
r = app$process_request(rq)
expect_equal(r$status_code, 200L)
expect_equal(r$content_type, "text/csv")
expect_true(is.character(r$body) && file.exists(r$body))
expect_true(grepl("1,2", paste(readLines(r$body), collapse = "\n"), fixed = TRUE))
unlink(tmp_csv)

# html-form and html-page (optional htmltools/knitr)
if (requireNamespace("htmltools", quietly = TRUE)) {
  app = ex_app("html-form")
  app$logger$set_log_level("off")
  r_form = app$process_request(Request$new(path = "/form"))
  expect_equal(r_form$status_code, 200L)
  expect_true(grepl("Enter your name", r_form$body, fixed = TRUE))
  r_sent = app$process_request(Request$new(
    path = "/sent", parameters_query = list(uname = "Ana", num = "5")
  ))
  expect_equal(r_sent$status_code, 200L)
  expect_true(grepl("Your number", r_sent$body, fixed = TRUE))
  if (requireNamespace("knitr", quietly = TRUE)) {
    app = ex_app("html-page")
    app$logger$set_log_level("off")
    r_page = app$process_request(Request$new(path = "/iris"))
    expect_equal(r_page$status_code, 200L)
    expect_true(grepl("Iris dataset", r_page$body, fixed = TRUE))
  }
}

# compression (no extra dependencies)
app = ex_app("compression")
app$logger$set_log_level("off")
r_plain = app$process_request(Request$new(path = "/text"))
expect_equal(r_plain$status_code, 200L)
expect_equal(r_plain$body, "text answer")
r_gzip = app$process_request(Request$new(
  path = "/text", headers = list("Accept-Encoding" = "gzip")
))
expect_equal(r_gzip$status_code, 200L)
expect_equal(r_gzip$get_header("Content-Encoding"), "gzip")
expect_equal(as.integer(r_gzip$body[1:2]), c(0x1f, 0x8b))
tmp_gz = tempfile()
writeBin(r_gzip$body, tmp_gz)
con = gzfile(tmp_gz, "rb")
gz_text = readChar(con, nchars = 100)
close(con)
unlink(tmp_gz)
expect_equal(gz_text, "text answer")

cleanup_app()
