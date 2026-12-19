#!/usr/bin/env Rscript

## ---- load packages ----

library(Ciro)


## ---- create handler for the HTTP requests ----

echo_handler = function(request, response) {
  # Ciro parses multipart body when process the incoming request.
  # As result you have a raw request$body and metatdata in the request$files.
  # Request object also provides a get_file method to extract body content.

  # extract multipart body field
  cnt = request$get_file("csv") # 'csv' from the upload form field
  # parse CSV
  dt = utils::read.csv(text = rawToChar(cnt), stringsAsFactors = FALSE)
  # write result to temp file
  tmp = tempfile(fileext = ".csv")
  utils::write.csv(dt, tmp, row.names = FALSE)
  # set output body and content type
  response$set_content_type("text/csv")
  response$set_body(c(tmpfile = tmp))
}


## ---- create application -----

app = Application$new(
  content_type = "text/csv"
)


## ---- register endpoints and corresponding R handlers ----

app$add_post(
  path = "/echo_csv",
  handler = echo_handler
)


## ---- start application ----
backend = BackendNanonext$new()
# backend$start(app, port = 8080)
