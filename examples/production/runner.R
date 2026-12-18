# Starts N worker processes (each with its own HTTP server) and keeps the
# process alive while nginx (started by the entrypoint) proxies the public
# port. Configuration is read from environment variables.
port = as.integer(Sys.getenv("PORT", "8080"))
workers = as.integer(Sys.getenv("WORKERS", "4"))
inproc_workers = as.integer(Sys.getenv("INPROC_WORKERS", "1"))
executor = Sys.getenv("CIRO_EXECUTOR", "mirai")
config_dir = Sys.getenv("CONFIG_DIR", "/etc/ciro")
log_level = Sys.getenv("CIRO_LOG_LEVEL", "off")
predict_delay_ms = as.numeric(Sys.getenv("CIRO_PREDICT_DELAY_MS", "5"))

library(Ciro)

app = Application$new(
  content_type = "application/json",
  executor = executor,
  n_workers = inproc_workers
)
app$logger$set_log_level(log_level)

# state shared with zero copies across worker processes and mirai/mizu daemons
app$share("model", list(
  name = "demo-model",
  coef = runif(100),
  delay_ms = predict_delay_ms
))

app$add_get("/health", function(request, response) {
  response$set_body(list(status = "ok"))
}, async = FALSE)

# lightweight plain-text route (recommended for healthchecks / fast paths)
app$add_get("/ping", function(request, response) {
  response$set_content_type("text/plain")
  response$set_body("pong")
}, async = FALSE)

app$add_post("/predict", function(request, response) {
  model = request$context$shared[["model"]]
  if (is.finite(model$delay_ms) && model$delay_ms > 0) {
    Sys.sleep(model$delay_ms / 1000)
  }
  response$set_body(list(model = model$name, score = sum(model$coef)))
}, async = !identical(executor, "sync"))

serve(
  app,
  port = port,
  workers = workers,
  n_workers = inproc_workers,
  config_dir = config_dir,
  nginx = FALSE,
  log_level = log_level
)
