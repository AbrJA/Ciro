#!/usr/bin/env Rscript

## ---- load packages ----

library(Ciro)


## ---- create application with mirai executor ----

# handlers run in background 'mirai' daemons (no fork(), safe with
# OpenBLAS/data.table/torch etc.) - the server keeps accepting requests
# while workers compute
app = Application$new(
  executor = "mirai",
  n_workers = 4L,
  content_type = "application/json"
)


## ---- share heavy state in shared memory (mori) ----

# a "model" we don't want to copy into every worker
model = list(
  coefficients = runif(1000),
  metadata = list(
    name = "dummy-model",
    version = "0.1.0"
  )
)

# zero-copy for all mirai workers: serialized as ~30-byte identifier
app$share("model", model)


## ---- synchronous fast path (runs on the server thread) ----

app$add_get(
  path = "/health",
  handler = function(request, response) {
    response$set_body(list(status = "ok"))
    response$set_status_code(200L)
  },
  async = FALSE
)


## ---- asynchronous heavy handler (runs in a mirai daemon) ----

predict_handler = function(request, response) {
  # shared memory object: mapped with zero copy in this worker
  model = request$context$shared[["model"]]

  # simulate heavy compute (inference, data loading, ...)
  Sys.sleep(0.1)

  score = sum(model$coefficients[1:100])
  response$set_body(list(
    model = model$metadata$name,
    score = score,
    worker = Sys.getpid()
  ))
}

app$add_post(
  path = "/predict",
  handler = predict_handler,
  async = TRUE
)


## ---- start application ----

backend = BackendNanonext$new()
# backend$start(app, port = 8080, n_workers = 4L)
