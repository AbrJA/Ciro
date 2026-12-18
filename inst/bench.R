#!/usr/bin/env Rscript
# Benchmark Ciro: in-process request pipeline and HTTP throughput for the
# sync, mirai and mizu executors.
#
# Usage:
#   Rscript inst/bench.R [--duration 5] [--concurrency 64] [--workers 4]
#                        [--pipeline 10000] [--batch-mb 1] [--no-http]
#
# HTTP benchmarks require `oha` (https://github.com/hatoo/oha) on PATH.

library(Ciro)

args = commandArgs(trailingOnly = TRUE)
arg_value = function(name, default) {
  idx = match(name, args)
  if (is.na(idx) || idx == length(args)) {
    return(default)
  }
  args[[idx + 1L]]
}

duration = as.numeric(arg_value("--duration", 5))
concurrency = as.integer(arg_value("--concurrency", 64))
workers = as.integer(arg_value("--workers", 4))
n_pipeline = as.integer(arg_value("--pipeline", 10000))
batch_mb = as.numeric(arg_value("--batch-mb", 1))
skip_http = "--no-http" %in% args || !nzchar(Sys.which("oha"))

new_bench_app = function(executor = "sync", n_workers = 1L) {
  app = Application$new(
    content_type = "text/plain",
    executor = executor,
    n_workers = n_workers
  )
  app$logger$set_log_level("off")
  app$add_get("/hello", function(request, response) {
    response$set_body("Hello, World!")
  })
  app$add_get("/work", function(request, response) {
    Sys.sleep(0.01)
    response$set_body("done")
  })
  app$add_get("/json", function(request, response) {
    response$set_content_type("application/json")
    response$set_body(list(a = 1:10, ok = TRUE))
  })
  app$add_post("/batch", function(request, response) {
    body = request$body
    n = if (is.raw(body)) length(body) else nchar(body, type = "bytes")
    response$set_body(as.character(n))
  })
  if (!identical(executor, "sync")) {
    app$add_post("/predict_batch", function(reqs, ctx) {
      Sys.sleep(0.01)
      lapply(reqs, function(b) "ok")
    }, async = TRUE, parse_body = FALSE,
    batch = list(max_size = 32L, max_wait_ms = 5L))
  }
  app
}

bench_pipeline = function(n) {
  app = new_bench_app("sync")
  rq_plain = Request$new(path = "/hello")
  rq_json = Request$new(path = "/json")
  for (i in seq_len(100L)) {
    app$process_request(rq_plain)
    app$process_request(rq_json)
  }
  time_us = function(rq) {
    t0 = proc.time()[["elapsed"]]
    for (i in seq_len(n)) {
      app$process_request(rq)
    }
    (proc.time()[["elapsed"]] - t0) / n * 1e6
  }
  list(
    plain = time_us(rq_plain),
    json = time_us(rq_json)
  )
}

wait_ready = function(port, timeout = 30) {
  url = sprintf("http://127.0.0.1:%d/hello", port)
  deadline = Sys.time() + timeout
  repeat {
    res = tryCatch(
      nanonext::ncurl(url, timeout = 2000L),
      error = function(e) NULL
    )
    if (!is.null(res) && identical(as.integer(res$status), 200L)) {
      return(invisible(TRUE))
    }
    if (Sys.time() > deadline) {
      stop(sprintf("server on port %d did not become ready", port))
    }
    Sys.sleep(0.25)
  }
}

measure_rps = function(url, duration, concurrency, method = "GET",
                       body_file = NULL, content_type = NULL) {
  oha_args = c("--no-tui", "-z", paste0(duration, "s"), "-c", concurrency)
  if (!identical(method, "GET")) {
    oha_args = c(oha_args, "-m", method)
  }
  if (!is.null(content_type)) {
    oha_args = c(oha_args, "-T", content_type)
  }
  if (!is.null(body_file)) {
    oha_args = c(oha_args, "-D", body_file)
  }
  oha_args = c(oha_args, url)
  out = suppressWarnings(system2(
    "oha",
    oha_args,
    stdout = TRUE,
    stderr = TRUE
  ))
  status = attr(out, "status")
  if (!is.null(status) && status != 0L) {
    stop(sprintf("oha failed for %s:\n%s", url, paste(out, collapse = "\n")))
  }
  text = paste(out, collapse = "\n")
  parse_value = function(pattern) {
    m = regexpr(pattern, text, perl = TRUE)
    if (m[1L] < 0L) {
      stop(sprintf("cannot parse oha output for %s", url))
    }
    as.numeric(sub(".*:\\s+", "", regmatches(text, m)))
  }
  list(
    rps = parse_value("Requests/sec:\\s+[0-9.]+"),
    success = parse_value("Success rate:\\s+[0-9.]+")
  )
}

run_executor = function(executor, port, batch_file = NULL) {
  app = new_bench_app(executor, workers)
  proc = BackendNanonext$new()$start(
    app,
    port = port,
    host = "127.0.0.1",
    background = TRUE
  )
  on.exit(try(proc$kill(15L), silent = TRUE), add = TRUE)
  wait_ready(port)
  base = sprintf("http://127.0.0.1:%d", port)
  res = list(
    hello = measure_rps(paste0(base, "/hello"), duration, concurrency),
    json = measure_rps(paste0(base, "/json"), duration, concurrency),
    work = measure_rps(paste0(base, "/work"), duration, concurrency)
  )
  if (!is.null(batch_file)) {
    res$batch = measure_rps(
      paste0(base, "/batch"), duration, concurrency,
      method = "POST", body_file = batch_file, content_type = "application/octet-stream"
    )
  }
  if (!identical(executor, "sync")) {
    res$predict_batch = measure_rps(
      paste0(base, "/predict_batch"), duration, concurrency,
      method = "POST"
    )
  }
  res
}

cat(sprintf(
  "Ciro benchmark | R %s | duration %ss | concurrency %d | async workers %d | pipeline n %d\n\n",
  getRversion(), duration, concurrency, workers, n_pipeline
))

us = bench_pipeline(n_pipeline)
cat("In-process pipeline (sync, single request at a time):\n")
cat(sprintf("  GET /hello : %8.1f us/request\n", us$plain))
cat(sprintf("  GET /json  : %8.1f us/request\n", us$json))
cat("\n")

if (skip_http) {
  cat("HTTP benchmark skipped (install `oha` on PATH or remove --no-http to run it).\n")
} else {
  batch_file = NULL
  if (is.finite(batch_mb) && batch_mb > 0) {
    if (batch_mb > 1) {
      warning(
        "nanonext/NNG HTTP server rejects request bodies larger than 1 MiB ",
        "with 400 Bad Request; --batch-mb > 1 will not reach Ciro handlers"
      )
    }
    batch_file = tempfile("ciro-bench-batch-", fileext = ".bin")
    writeBin(as.raw(rep(97L, round(batch_mb * 1024^2))), batch_file)
  }
  specs = list(
    list(executor = "sync", port = 3111L),
    list(executor = "mirai", port = 3112L),
    list(executor = "mizu", port = 3113L)
  )
  results = list()
  for (spec in specs) {
    cat(sprintf("Running HTTP benchmark: %s ...\n", spec$executor))
    results[[spec$executor]] = run_executor(spec$executor, spec$port, batch_file)
  }
  cat(sprintf(
    "\nHTTP throughput (oha -z %ss -c %d):\n",
    duration, concurrency
  ))
  format_result = function(x) {
    sprintf("%.1f (%.0f%% ok)", x$rps, x$success)
  }
  format_batch_predict = function(x) {
    if (is.null(x)) "-" else format_result(x)
  }
  if (!is.null(batch_file)) {
    batch_label = sprintf("/batch %gMB req/s", batch_mb)
    cat(sprintf(
      "%-8s %22s %22s %22s %22s %24s\n",
      "executor", "/hello req/s", "/json req/s", "/work 10ms req/s",
      batch_label, "/predict_batch req/s"
    ))
    for (nm in names(results)) {
      cat(sprintf(
        "%-8s %22s %22s %22s %22s %24s\n",
        nm,
        format_result(results[[nm]]$hello),
        format_result(results[[nm]]$json),
        format_result(results[[nm]]$work),
        format_result(results[[nm]]$batch),
        format_batch_predict(results[[nm]]$predict_batch)
      ))
    }
  } else {
    cat(sprintf(
      "%-8s %22s %22s %22s %24s\n",
      "executor", "/hello req/s", "/json req/s", "/work 10ms req/s",
      "/predict_batch req/s"
    ))
    for (nm in names(results)) {
      cat(sprintf(
        "%-8s %22s %22s %22s %24s\n",
        nm,
        format_result(results[[nm]]$hello),
        format_result(results[[nm]]$json),
        format_result(results[[nm]]$work),
        format_batch_predict(results[[nm]]$predict_batch)
      ))
    }
  }
}
