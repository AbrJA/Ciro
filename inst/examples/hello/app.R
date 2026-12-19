#!/usr/bin/env Rscript

## ---- load packages ----

library(Ciro)


## ---- create handler for the HTTP requests ----

# simple response
hello_handler = function(request, response) {
  response$body = "Hello, World!"
}

# handle query parameter
hello_query_handler = function(request, response) {
  # user name
  nm = request$parameters_query[["name"]]
  # default value
  if (is.null(nm)) {
    nm = "anonym"
  }
  response$body = sprintf("Hello, %s!", nm)
}

# handle path variable
hello_path_handler = function(request, response) {
  # user name
  nm = request$parameters_path[["name"]]
  response$body = sprintf("Hello, %s!", nm)
}


## ---- create application -----

app = Application$new(
  content_type = "text/plain"
)


## ---- register endpoints and corresponding R handlers ----

app$add_get(
  path = "/hello",
  handler = hello_handler
)

app$add_get(
  path = "/hello/query",
  handler = hello_query_handler
)

app$add_get(
  path = "/hello/path/{name}",
  handler = hello_path_handler,
  match = "regex"
)


## ---- start application ----
backend = BackendNanonext$new()
# backend$start(app, port = 8080)
