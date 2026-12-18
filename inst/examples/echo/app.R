#!/usr/bin/env Rscript

## ---- load packages ----

library(Ciro)


## ---- create handler for the HTTP requests ----

echo_handler = function(request, response) {
  response$body = list(
    path = request$path,
    headers = request$headers,
    parameters = list(
      query = request$parameters_query,
      body = request$parameters_body,
      path = request$parameters_path
    ),
    body = list(
      attributes = attributes(request$body),
      rtpye = typeof(request$body)
    )
  )
}

## ---- create application -----

app = Application$new(
  content_type = "application/json"
)


## ---- register endpoints and corresponding R handlers ----

app$add_get(
  path = "/echo",
  handler = echo_handler
)

app$add_post(
  path = "/echo",
  handler = echo_handler
)


## ---- start application ----
backend = BackendNanonext$new()
# backend$start(app, port = 8080)
