# Ciro micro-benchmarks for the hot request/response paths.
#
# Run from the package root with an installed Ciro:
#   Rscript bench/benchmark.R [iterations]
#
# Covers the in-memory pipeline (routing, middleware, JSON encode/decode,
# response wire assembly) because that is where the C++ fast paths live.
# Socket-level throughput should be measured separately (e.g. wrk/oha against
# an `app$run()` server).

args = commandArgs(trailingOnly = TRUE)
iterations = if (length(args) >= 1L) as.integer(args[[1L]]) else 2000L
if (is.na(iterations) || iterations < 1L) iterations = 2000L

suppressPackageStartupMessages(library(Ciro))

timeit = function(label, expr, n = iterations) {
  expr = substitute(expr)
  env = parent.frame()
  warmup = min(50L, n)
  for (i in seq_len(warmup)) eval(expr, env)
  elapsed = system.time(for (i in seq_len(n)) eval(expr, env))[["elapsed"]]
  cat(sprintf("%-46s %9.2f us/op\n", label, 1e6 * elapsed / n))
  invisible(elapsed)
}

cat(sprintf("Ciro %s  R %s  iterations: %d\n",
            as.character(packageVersion("Ciro")),
            as.character(getRversion()),
            iterations))

# --- app: plain text + JSON routes ---
app = Application$new()
app$logger$set_log_level("off")
app$add_get("/hello", function(request, response) response$text("hello"))
app$add_post("/echo", function(request, response) {
  response$json(list(ok = TRUE, n = length(request$body)))
})
app$add_get("/users/{id}", function(request, response) {
  response$text(request$parameters_path$id)
}, match = "regex")
app$add_get("/missing-target", function(request, response) response$text("x"))

timeit("GET /hello (text/plain fast path)", app$request("GET", "/hello"))
timeit("POST /echo (JSON decode + encode)",
       app$request("POST", "/echo", body = list(a = 1L, b = "two")))
timeit("GET /users/42 (regex template match)", app$request("GET", "/users/42"))
timeit("GET /nope (404 miss)",
       app$request("GET", "/nope"))

many_headers = as.list(stats::setNames(rep("value", 20L), paste0("X-H", seq_len(20L))))
timeit("GET /hello with 20 request headers",
       app$request("GET", "/hello", headers = many_headers))

# --- gzip compression middleware on a 1 MiB body ---
app_gz = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  CompressionMiddleware$new(min_size = 64L)
))
app_gz$logger$set_log_level("off")
big_body = strrep("abcdefghij", 100000L) # 1 MB
app_gz$add_get("/big", function(request, response) response$text(big_body))
timeit("GET /big gzip compress 1 MiB (100 iters)",
       app_gz$request("GET", "/big", headers = list("Accept-Encoding" = "gzip")),
       n = min(100L, iterations))

# --- ETag middleware (sha256 of the response body) ---
app_etag = Application$new(content_type = "text/plain", middleware = list(
  EncodeDecodeMiddleware$new(),
  ETagMiddleware$new(routes = "/data")
))
app_etag$logger$set_log_level("off")
app_etag$add_get("/data", function(request, response) response$text("payload"))
timeit("GET /data ETag sha256 middleware", app_etag$request("GET", "/data"))
