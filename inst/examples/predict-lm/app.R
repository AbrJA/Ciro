#!/usr/bin/env Rscript

## ---- load packages ---

library(Ciro)


## ---- train model ----

set.seed(0)
x = rnorm(100)
y = x + rnorm(100)
model = lm(y ~ x)
rm(x, y)


## ---- create handler for the HTTP requests ----

get_handler = function(request, response) {
  x = as.numeric(request$parameters_query[["x"]])
  if (!is.numeric(x) || length(x) != 1L) {
    raise(HTTPError$bad_request())
  }
  response$body = predict(model, data.frame(x = x))
}

post_handler = function(request, response) {
  rq_cnt = request$content_type
  rq_body = request$body
  is_json = isTRUE(any(grepl("application/json", rq_cnt)))
  if (length(rq_body) == 0L || !is_json) {
    raise(HTTPError$bad_request())
  }
  x = if (is.raw(rq_body)) jsonlite::fromJSON(rawToChar(rq_body)) else rq_body
  if (!is.list(x)) {
    x = as.list(x)
  }
  if (!identical(names(x), "x") || !is.numeric(x[["x"]])) {
    raise(HTTPError$bad_request())
  }
  response$body = predict(model, data.frame(x = x[["x"]]))
}


## ---- create application ----

app = Application$new(
  content_type = "application/json"
)


## ---- register endpoints and corresponding R handlers ----

app$add_get(
  path = "/predict",
  handler = get_handler
)

app$add_post(
  path = "/predict",
  handler = post_handler
)


## ---- start application ----
backend = BackendNanonext$new()

# backend$start(app, port = 8080)
