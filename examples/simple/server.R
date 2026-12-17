library(Ciro)

args = commandArgs(trailingOnly = TRUE)
mode = if (length(args) >= 1L) args[[1L]] else "sync"
port = if (length(args) >= 2L) as.integer(args[[2L]]) else 8090L
workers = if (length(args) >= 3L) as.integer(args[[3L]]) else 3L

if (!mode %in% c("sync", "mirai", "mizu", "serve")) {
  stop("mode must be one of: sync, mirai, mizu, serve")
}

executor = if (mode == "serve") "mirai" else mode
n_workers = if (mode == "sync") 1L else if (mode == "serve") 2L else 4L
executor_label = executor

set.seed(1)
x = rnorm(100)
y = 2 + 3 * x + rnorm(100, sd = 0.1)
model = lm(y ~ x)

app = Application$new(
  executor = executor,
  n_workers = n_workers,
  content_type = "application/json"
)

app$share("model", model)

app$add_get(
  path = "/health",
  FUN = local({
    label = executor_label
    function(.req, .res) {
      .res$set_body(list(status = "ok", executor = label))
    }
  }),
  async = FALSE
)

app$add_get(
  path = "/healthz",
  FUN = local({
    label = executor_label
    function(.req, .res) {
      .res$set_body(list(status = "ok", executor = label))
    }
  }),
  async = TRUE
)

app$add_post(
       path = "/addone",
       FUN = function(.req, .res) {
         .res$set_body(list(x = .req$body$x + 1L))
       },
       async = FALSE
     )
     
)))))app$add_get(
       path = "/model",
  FUN = function(.req, .res) {
    model = .req$context$shared[["model"]]
    .res$set_body(list(
      model = class(model)[[1L]],
      coefficients = as.list(coef(model)),
      r_squared = summary(model)$r.squared
    ))
  },
  async = FALSE
)

app$add_get(
  path = "/pid",
  FUN = function(.req, .res) {
    .res$set_body(list(server_process = Sys.getpid()))
  },
  async = FALSE
)

app$add_post(
  path = "/predict",
  FUN = local({
    label = executor_label
    function(.req, .res) {
      model = .req$context$shared[["model"]]
      x = as.numeric(.req$body$x)
      delay = if (is.null(.req$body$delay)) 0 else as.numeric(.req$body$delay)
      if (delay > 0) Sys.sleep(delay)
      .res$set_body(list(
        executor = label,
        prediction = unname(predict(model, newdata = data.frame(x = x))),
        worker = Sys.getpid()
      ))
    }
  })
)

if (mode == "serve") {
  handle = serve(
    app,
    port = port,
    workers = workers,
    n_workers = n_workers,
    nginx = FALSE,
    background = TRUE
  )
  print(handle)
  tryCatch(
    repeat Sys.sleep(3600),
    interrupt = function(e) handle$stop()
  )
} else {
  backend = BackendNanonext$new()
  backend$start(app, http_port = port, n_workers = n_workers)
}
