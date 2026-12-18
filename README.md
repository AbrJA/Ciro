# Ciro

Named in honor of **Ciro Jaimes**.

<!-- badges: start -->
[![R build status](https://github.com/AbrJA/ciro/workflows/R-CMD-check/badge.svg)](https://github.com/AbrJA/ciro/actions)
[![License](https://eddelbuettel.github.io/badges/GPL2+.svg)](http://www.gnu.org/licenses/gpl-2.0.html)
<!-- badges: end -->

[Ciro](https://github.com/AbrJA/ciro) is an R web API framework for building
**high-performance** and **robust** microservices and app backends:

- Requests are served by the [nanonext](https://github.com/shikokuchuo/nanonext)
  HTTP server (C level, keep-alive, cross-platform Linux/macOS/Windows, TLS and
  streaming; WebSockets are supported at the nanonext layer but Ciro does not
  yet expose a WebSocket route API).
- Heavy handlers run asynchronously in background workers:
  [mirai](https://github.com/shikokuchuo/mirai) daemons (no `fork()`, safe with
  OpenBLAS/data.table/torch, can scale to remote machines) or a local
  [mizu](https://github.com/shikokuchuo/mizu) pool (shared memory, ultra-low
  dispatch latency).
- State is shared with zero copies through
  [mori](https://github.com/shikokuchuo/mori) shared memory.
- JSON is (de)serialized with [yyjsonr](https://github.com/coolbutuseless/yyjsonr).
- Routing, request parsing and response assembly run in compiled C++ (Rcpp);
  handlers still receive the familiar `Request` / `Response` R6 objects.

## Quick start

```r
library(Ciro)

app = Application$new()

app$add_get("/health", function(.req, .res) {
  .res$text("OK")
})

app$add_post("/addone", function(.req, .res) {
  .res$json(list(x = .req$body$x + 1L))
})

# Development / single process (uses the built-in nanonext backend):
app$run(port = 8080)

# Production / multiple processes behind nginx:
# serve(app, port = 8080, workers = 4)
```

`serve(app, port = 8080)` and `app$run(port = 8080)` are the public entry
points; `BackendNanonext` remains exported as a lower-level API for direct
control of the server lifecycle in a single process.

Response helpers: `.res$json(x, status = 200L)` sets
`Content-Type: application/json` and serializes `x` (lists, data frames,
vectors); `.res$text(x, status = 200L)` sets a text body. In general a `list`
body is serialized as JSON only when the response content type is
`application/json` (set it at the app level with
`Application$new(content_type = "application/json")` or per response with
`.res$set_content_type()` / `.res$json()`).

Test it with `curl`:

```sh
curl localhost:8080/health
# OK
curl -H "Content-Type: application/json" -d '{"x":10}' localhost:8080/addone
# {"x":11}
```

### Asynchronous handlers

Heavy handlers run in background workers without blocking the server. Mark
routes with `async = TRUE` (or set the executor for the whole app):

```r
app = Application$new(executor = "mirai", n_workers = 4)

# register a big object once - workers read it from shared memory (zero-copy)
app$share("model", trained_model)

app$add_post("/predict", function(.req, .res) {
  model = .req$context$shared[["model"]]
  .res$json(list(score = predict(model, .req$body)))
}, async = TRUE)

# Heavy JSON bodies can be decoded in the worker instead of the coordinator:
app$add_post("/predict-lazy", function(.req, .res) {
  model = .req$context$shared[["model"]]
  .res$json(list(score = predict(model, .req$body)))
}, async = TRUE, parse_body = FALSE, timeout = 5)
```

Use `executor = "mizu"` for the fastest local dispatch, or `"sync"` (and
`async = FALSE` per route) for cheap endpoints that should answer inline.
Shared objects registered with `app$share()` are available through
`.req$context$shared` in synchronous handlers, asynchronous workers and
`serve()` worker processes.

With `parse_body = FALSE` on an `async = TRUE` route the coordinator does not
decode the request body (for example JSON); it passes the raw body to the
worker, which decodes it there with the default content handlers before
calling the handler. This keeps parsing off the event loop that serves
`/ping` and `/health`; request middlewares see the raw body for those routes.
Custom decoders registered on `EncodeDecodeMiddleware$ContentHandlers` are not
propagated for `parse_body = FALSE` (the worker uses the default content
handlers).

**Hybrid transport**: in an application with an async executor (or any
`async = TRUE` / `stream = TRUE` route), routes marked `async = FALSE` are
still served through the regular HTTP/1.1 keep-alive handler and the C++
synchronous fast path - only asynchronous and streaming routes use
nanonext's chunked streaming handler. This is the recommended production
shape:

```r
app = Application$new(executor = "mizu", n_workers = 2)

app$add_get("/health", function(.req, .res) {
  .res$json(list(ok = TRUE))
}, async = FALSE)

app$add_post("/predict", function(.req, .res) {
  .res$json(list(score = run_model(.req$body)))
}, async = TRUE)
```

`serve()` generates matching per-location nginx configuration: the streaming
routes get dedicated `HTTP/1.0 + Connection: close` locations without proxy
buffering while the rest of the application keeps the upstream keepalive
pool. Regex-template streaming routes are covered by their static prefix;
a catch-all pattern (for example a template whose first segment is a
parameter) falls back to streaming mode for the whole server.

### Micro-batching for async routes

For vectorized work (ML inference, batch SQL, DataFrame transforms) a single
`predict()` call on a small batch can be far cheaper than one call per request.
Add `batch = list(max_size, max_wait_ms)` to an asynchronous route; requests
are collected in the coordinator and sent to one worker task when `max_size`
requests are queued or `max_wait_ms` elapses since the first queued request:

```r
app = Application$new(
  content_type = "application/json",
  executor = "mizu", n_workers = 4
)
app$share("model", trained_model)

app$add_post("/predict_batch", function(.reqs, .ctx) {
  # .reqs: ordered list of request bodies (decoded; with parse_body = FALSE
  # JSON is decoded in the worker before the handler runs)
  # .ctx: list(shared = ..., worker = ..., content_type = ...)
  X <- do.call(rbind, .reqs)
  preds <- predict(.ctx$shared[["model"]], X)
  as.list(preds)   # one response element per request, same order
}, async = TRUE, timeout = 5, parse_body = FALSE,
   batch = list(max_size = 32L, max_wait_ms = 5L))
```

- **Handler contract**: `function(.reqs, .ctx)`. Return a list or atomic vector
  of length `length(.reqs)`. Each element answers one HTTP request:
  a plain value uses `200` and the app/route content type (`batch$content_type`
  overrides it), a [Response]/[HTTPError] gives a per-element status/headers,
  and an error condition gives that element a `500` without failing the rest.
  A length mismatch or an uncaught handler exception returns `500` for the
  whole batch. Streaming responses are not supported in batch handlers.
- **Timeout/cap/backpressure**: each HTTP request counts toward
  `max_in_flight` (keep `max_in_flight >= max_size` so batches can fill by
  size), `status_*`, `in_flight` and `timeouts_504` metrics. The batch task
  timeout is the earliest remaining request deadline; queued items that expire
  before the batch flushes receive `504` directly. Timeout cancels the batch
  task once (`mirai`/`mizu` native cancellation) and late results are ignored.
- **Transport**: batch routes are asynchronous streaming-handler routes (kept
  in hybrid nginx locations alongside other async routes), while `/ping` and
  other synchronous routes keep the C++ keep-alive fast path. On graceful
  drain any partial pending batch is flushed immediately before waiting for
  in-flight batches.
- `batch` is only allowed on asynchronous routes (resolved `async = TRUE`, or
  `async = NULL` with a `mirai`/`mizu` executor); it cannot be combined with
  `stream = TRUE` or `defer = TRUE`. On batch routes `parse_body` defaults to
  `FALSE` (pass `parse_body = TRUE` explicitly to decode bodies in the
  coordinator instead of the worker).

### Non-blocking outbound HTTP (deferred handlers)

For endpoints that mostly wait on an external API, webhook or microservice,
register the route with `defer = TRUE` and return a promise. The handler runs
on the server's event loop (no `mirai`/`mizu` worker is occupied while
waiting) and `nanonext::ncurl_aio()` performs the outbound request in NNG's C
threads:

```r
app$add_get("/proxy", function(.req, .res) {
  promises::then(
    ciro_fetch("https://api.example.com/data", .req = .req, response = TRUE),
    function(value) {
      .res$json(list(status = value$status, data = value$data))
    }
  )
}, defer = TRUE, timeout = 5)
```

`ciro_fetch(url, .req = .req, ...)` is a convenience wrapper around
`nanonext::ncurl_aio()` that returns a promise directly and inherits the route
timeout from `.req$context$timeout_ms` (milliseconds). The explicit form remains
available when you need custom promise composition:

```r
promises::then(
  promises::as.promise(nanonext::ncurl_aio(url, timeout = 5000L)),
  function(value) .res$json(value$data)
)
```

The handler receives per-request `Request`/`Response` objects (safe to use
from promise callbacks) and may either update that response or resolve to a
new [Response]. Deferred routes are served through nanonext's streaming
handler (chunked response, connection closed after the promise resolves)
while synchronous routes keep the regular keep-alive handler. Use
`defer = TRUE` with `nanonext::ncurl_aio()` or `curl::new_pool()`/promises for
fan-out I/O; heavy CPU work still belongs in `async = TRUE` workers. Deferred
handlers cannot be combined with `async = TRUE` or `stream = TRUE`.

### Streaming responses (SSE / NDJSON)

Register a route with `stream = TRUE` and mark the response with
`.res$set_stream(producer)`. The producer receives a `Stream` object, pushes
chunks with `stream$send()` (character or raw) and finishes with
`stream$close()` - HTTP headers are sent with the first chunk:

```r
app$add_get("/events", function(.req, .res) {
  .res$set_content_type("text/event-stream")
  .res$set_header("Cache-Control", "no-cache")
  .res$set_stream(function(stream) {
    stream$send(nanonext::format_sse(data = "hello", id = "1"))
    later::later(function() {
      if (!stream$closed) {
        stream$send(nanonext::format_sse(data = "world", id = "2"))
      }
      stream$close()
    }, 1)
  })
}, stream = TRUE)
```

Chunks are delivered as they are sent (chunked transfer-encoding). Producers
can emit data immediately and/or schedule later sends (`later::later()`,
timers); there is no implicit close when the producer returns, so it must
call `stream$close()`. If the client disconnects, the next `stream$send()`
returns `FALSE`, marks the stream as closed and runs `on_close()` handlers -
periodic producers should check `stream$closed`. If the producer throws
before the first chunk the client gets a regular 500 response; afterwards
the stream is terminated. For NDJSON use
`content_type = "application/x-ndjson"` and send `paste0(to_json(x), "\n")`
per event.

Streaming routes always execute synchronously on the server's event loop
(they are never dispatched to background workers; combining `stream = TRUE`
with `async = TRUE` is an error). Only routes registered as `stream = TRUE`,
plus async and deferred routes, use nanonext's streaming handler (chunked
encoding, no HTTP keep-alive; `serve()` generates matching per-location nginx
configuration); the rest of a hybrid application keeps the regular
HTTP/1.1 keep-alive handler and C++ fast path. Only a catch-all streaming
route pattern (for example a template whose first segment is a parameter)
falls back to using the streaming handler for the whole server.

### Serving with multiple workers

`serve()` starts several worker processes - each with its own HTTP server -
and writes an nginx configuration for a single public port. This is the R
equivalent of `gunicorn -w N` / `uvicorn --workers N` and it is how request
parsing, routing and responses scale across CPU cores:

```r
serve(app, port = 8080, workers = 4)
# nginx gets started when available; otherwise the generated config is
# printed together with the per-worker ports
```

Without nginx the workers listen on `port + 1`, `port + 2`, ... and their
process ids are exposed through the returned `CiroServe` handle
(`$pids`, `$stop()`). In blocking mode (`background = FALSE`) the workers
are supervised and restarted if they crash.

`SIGTERM`/`SIGINT` triggers a graceful drain: the server stops accepting new
clients, workers answer new requests with `503 Service Unavailable`, and
in-flight asynchronous/deferred requests are allowed to finish for up to
`shutdown_timeout` seconds (default `30`) before active streams are closed and
the process exits. The generated nginx configuration sets
`worker_shutdown_timeout` from the same value, and `handle$stop()` sends
`SIGTERM` to the workers and waits for them to exit (use
`handle$stop(signal = 9L)` to terminate immediately). The production
entrypoint traps `SIGTERM` and drains nginx and the workers in parallel within
`DRAIN_TIMEOUT` seconds.

A production-ready Docker recipe (`r-minimal` + nginx + several workers,
including the generated nginx configuration and measured numbers) lives in
[`examples/production`](examples/production/README.md).

### Hot reload and worker messages

`serve(background = TRUE)` returns a handle with a small parent-to-workers
message bus built on `nanonext` IPC pub/sub. Use `handle$update_shared()` to
replace shared objects in every worker process without restarting, and
`handle$broadcast()` to trigger callbacks registered with
`Application$on_message()` (for example to invalidate a worker-local cache):

```r
app$share("model", model_v1)
app$on_message(function(message) {
  if (identical(message$type, "invalidate-cache")) cache$clear()
})

handle = serve(app, port = 8080, workers = 4, background = TRUE)

# later, from the process holding the handle:
handle$update_shared("model", model_v2)   # mori shared, all workers reload
handle$broadcast(list(type = "invalidate-cache"))
```

Shared objects published with `update_shared()` are converted with
`mori::share()` and kept alive by the handle for the lifetime of the server;
workers receive them as shared-memory references. The bus is local to the
`serve()` host (workers are local processes); with the in-process `mirai`/
`mizu` executors, updating `app$share()` in the coordinator is already picked
up by new requests/tasks. In blocking mode (`background = FALSE`) the handle is
internal to `serve()`, so call `serve(background = TRUE)` when you need to
broadcast or reload at runtime.

### Backpressure, timeouts and metrics

Asynchronous and deferred work shares a configurable in-flight cap
(`max_in_flight`) and per-route timeouts (`timeout` in seconds; the
application-level default can be set in `Application$new()`):

```r
app = Application$new(
  executor = "mizu", n_workers = 4,
  max_in_flight = 64,   # fast-fail above this with 503 + Retry-After: 1
  timeout = 10          # default task/deferred timeout -> 504 Gateway Timeout
)

# override the timeout for a specific async or deferred route
app$add_get("/predict", function(.req, .res) {
  .res$json(list(ok = TRUE))
}, async = TRUE, timeout = 5)

app$add_get("/proxy", function(.req, .res) {
  promises::then(
    ciro_fetch("https://api.example.com/data", .req = .req, response = TRUE),
    function(value) .res$json(value$data)
  )
}, defer = TRUE, timeout = 5)

app$add_metrics("/metrics")            # Prometheus text (default) or format = "json"
```

- **Backpressure**: when `max_in_flight` is reached, new `async`/`defer`
  requests fail fast with `503 Service Unavailable` and `Retry-After: 1`
  instead of queueing in memory. For `mizu`, submission is non-blocking
  (`.timeout = 0`) and injection-ring / result-slot exhaustion also maps to
  `503`. Synchronous and streaming routes are not counted against the cap.
- **Timeouts**: tasks and deferred promises exceeding their timeout are
  finalized with `504 Gateway Timeout`; late worker results or promise
  settlements are ignored (never double-sent). Timed-out `mizu` tasks are
  cancelled when supported. For deferred handlers, `.req$context$timeout_ms`
  carries the timeout in milliseconds so it can be passed directly to
  `nanonext::ncurl_aio()`; outbound NNG timeouts are also reported as `504`.
- **Metrics**: `app$metrics()` returns a named list with `in_flight`,
  `queue_depth`, `rejected_503`, `timeouts_504`, `status_4xx` and `status_5xx`
  counters updated on the hot path (the `in_flight` counter is the same one
  used by graceful drain). `app$add_metrics(path, format = "prometheus")`
  exposes them as a synchronous endpoint (`format = "json"` is also
  available). In `serve()` deployments counters are per worker process; the
  background `CiroServe` handle aggregates them on demand over a dedicated
  per-worker IPC socket without going through nginx:
  `handle$metrics(timeout = 1)` returns `list(total = ..., workers = ...)`.
- **Request/stream limits**: `Application$new(max_body = ...)` rejects bodies
  larger than the limit with `413 Payload Too Large` before parsing;
  `max_streams = ...` rejects extra concurrent streaming responses with `503`
  and `Retry-After: 1`. Binary payloads (`application/octet-stream`) are
  passed through raw without decoding.

### Worker-local state and lifecycle hooks

`app$share()` is for read-only objects shared across every worker through
`mori` (models, lookup tables). For resources that must be private to each
worker process - a DBI connection pool, a worker-local cache, a Python client -
use `worker_setup()`: it runs once per worker process and its return value is
kept by reference in a persistent worker context exposed to handlers as
`.req$context$worker`:

```r
app$worker_setup(function() {
  st = new.env(parent = emptyenv())
  st$pool = pool::dbPool(DBI::dbConnect(RSQLite::SQLite(), "app.db"))
  st$hits = 0L
  st
})

app$on_worker_start(function(state) {
  DBI::dbGetQuery(state$pool, "select 1")  # warm/validate before first request
})

app$on_shutdown(function(state) {
  try(pool::poolClose(state$pool), silent = TRUE)
})

app$add_get("/items", function(.req, .res) {
  st = .req$context$worker
  st$hits = st$hits + 1L
  .res$json(DBI::dbGetQuery(st$pool, "select * from items"))
}, async = FALSE)
```

Lifecycle semantics per process:

- `serve()` workers: each worker process runs `worker_setup()` and
  `on_worker_start()` before accepting requests; `on_shutdown()` runs during
  graceful shutdown after the worker drains and stops its async workers.
- `mirai` daemons: setup and start hooks run once per daemon (eagerly through
  `mirai::everywhere()` when workers are prepared); shutdown hooks run as
  `onexit` finalizers when the daemon exits.
- `mizu` workers: every task evaluates in a fresh environment, so the returned
  state is stored in a persistent namespace environment keyed by application +
  lifecycle version and injected by reference into `.req$context$worker` on
  each task; setup/start hooks run once per `mizu` worker process on its first
  task, and shutdown hooks run as `onexit` finalizers when the pool stops.
- The process running the server event loop (useful for synchronous, deferred
  and streaming routes and middlewares) has its own worker context initialized
  before serving.

The state object is never serialized per request; handlers mutate it in place
(return an environment for mutable state). Register setup/hooks before
starting workers or calling `serve()` so every worker gets the same contract.

### Autocomplete

Using the convenient `.req` / `.res` names for handler arguments enables
autocompletion in RStudio/Positron.

## Features

- Concise and intuitive syntax inspired by Express / Flask / RestRserve
- Compiled hot path: C++ router (exact hash + template matching), request
  parsing (URI/query/headers/forms/cookies/multipart), response assembly and
  a single-call synchronous dispatch fast path
- Keep-alive HTTP/1.1 server in C (nanonext/NNG) with TLS and chunked
  streaming
- Native chunked streaming responses for Server-Sent Events and NDJSON
  (`stream = TRUE`, `Response$set_stream()`, `Stream`)
- Deferred event-loop handlers for non-blocking outbound I/O (`defer = TRUE`,
  `nanonext::ncurl_aio()` + promises) and a parent-to-workers pub/sub bus for
  hot shared-state reload and cache invalidation (`CiroServe$update_shared()`,
  `$broadcast()`, `Application$on_message()`)
- Asynchronous handlers on `mirai` daemons or a `mizu` pool, with a simple
  per-route `async` flag and a strategy-style `executor` choice
- Micro-batching for async routes (`batch = list(max_size, max_wait_ms)`),
  with worker-side body decoding (`parse_body = FALSE`) and per-element fan-out
- Zero-copy shared state with `mori` (`app$share()`)
- Fast JSON with `yyjsonr` (raw-to-raw for responses)
- Middlewares, CORS, ETag caching, basic/token authentication
- Meaningful HTTP errors (`raise(HTTPError$...)`)
- OpenAPI exposure plus Swagger/Redoc/RapiDoc UI helpers
- Multi-process serving (`serve()`) with an nginx configuration generator
  and graceful shutdown/drain on `SIGTERM`/`SIGINT`
- Backpressure (`max_in_flight` -> `503` + `Retry-After`), per-route
  timeouts (`timeout` -> `504`), and lightweight per-process metrics
  (`Application$metrics()`, `add_metrics()` Prometheus/JSON endpoint)
- Worker-local lifecycle: `worker_setup()` (per-worker state exposed as
  `.req$context$worker`), `on_worker_start()`, `on_shutdown()`
- Request body and stream limits (`max_body` -> `413`, `max_streams` -> `503`)
  and aggregated metrics in `serve()` (`CiroServe$metrics()`)
- Natively supported on Linux, macOS and Windows (no `fork()` required)

## Performance

Measured with `inst/bench.R` on a 16-core Linux machine (`oha -z 5s -c 64`,
100% successful requests). These numbers are indicative - always benchmark
your own endpoints and machine:

| Scenario | Requests/second |
|---|---|
| Synchronous lightweight route, plain text (one process) | ~19,000 |
| Synchronous JSON route (one process) | ~10,550 |
| Async handler, 4 `mirai` workers (light route, one process) | ~1,535 |
| Async handler, 4 `mizu` workers (light route, one process) | ~1,385 |
| Async handler, 4 workers, 10 ms handler (4 workers = 400 ceiling) | ~380-395 |
| Raw nanonext regular handler (HTTP engine ceiling) | ~43,000 |
| Raw nanonext stream handler (engine ceiling) | ~8,800 |

The in-process pipeline (sync, single request at a time) takes ~19 us for a
plain text route and ~53 us for a JSON route. For reference, `plumber`
measured ~765 req/s and `httpuv` ~1.4K req/s on the same machine. Public
`Rserve` tables (~40K) are not directly comparable: some measure its raw HTTP
hook/minimal server without framework overhead (and others its binary RPC
protocol); the raw nanonext HTTP ceiling above is the relevant HTTP
comparison for Ciro.
Memory: ~100-150 MB per worker (the full R + nanonext + mirai/mizu stack
preloaded).

Run the benchmark yourself (the HTTP part needs
[`oha`](https://github.com/hatoo/oha) on the PATH):

```sh
Rscript inst/bench.R --duration 5 --concurrency 64 --workers 4
# add a POST /batch upload of 1 MiB (default) or another size:
Rscript inst/bench.R --duration 5 --batch-mb 1
```

`POST /batch` measures upload throughput. Note that nanonext/NNG's HTTP server
currently rejects request bodies larger than 1 MiB with `400 Bad Request`
before reaching Ciro (see Known limitations); `--batch-mb > 1` only shows that
failure. In-process, task dispatch is much cheaper on `mizu` (~10 us blocking
round trip vs ~225 us for `mirai`, and ~2x faster Ciro `process_task` pipeline),
but HTTP async routes are dominated by request parsing, the streaming handler
and the coordinator event loop (~1 ms per request on both executors), so they
deliver similar HTTP throughput on light routes. `mizu` is most useful for
local fine-grained tasks and `mori`-shared data (including cancellation on
timeout); `mirai` remains the choice for remote/distributed daemons and larger
ecosystem integrations.

**Deployment rule of thumb**: keep lightweight routes (healthchecks, cached
JSON lookups) synchronous and send heavy work (ML inference, SQL, handlers
taking more than a few ms) to `async = TRUE` workers; in R, IPC processes
cannot match an in-process event loop for trivial async routes, while heavy
routes scale linearly with workers (4 workers with a 10 ms handler reach
~393 req/s, close to the 400 req/s ceiling). Hybrid transport keeps both
worlds in one application without paying the streaming penalty on light
routes.

For synchronous routes with the default middleware the request path is a
single C++ dispatch (`src/fast_path.cpp`, `src/request_parse.cpp`): pooled
request parsing, routing, middleware fast paths, handler invocation and wire
response assembly. Custom middleware, asynchronous handlers, debug/trace
logging, expanded tracebacks, shared state, cookies/files and streaming fall
back to the appropriate R/streaming pipeline. `yyjsonr` option objects are
cached instead of rebuilt per response. Asynchronous tasks reuse pooled
`Request`/`Response` objects in workers and the coordinator, transfer plain
data lists converted in C++, and hook worker completion directly (mirai via
nanonext promise contexts, mizu via its promise waiter) with a
`promises::then()` fallback.

## Ecosystem patterns

Ciro keeps its core dependency set small; these optional packages compose
well when an application needs more:

- **Outbound HTTP I/O**: `nanonext::ncurl_aio()` with deferred handlers
  (`defer = TRUE`, above) or `curl::new_pool()`/`curl::multi_run()` for
  HTTP/2 multiplexing and connection reuse without occupying workers.
- **Background queues**: `crew` (elastic `mirai` pools/profiles) or
  `redux` + `rrq` (persistent Redis queues surviving restarts and shared
  across machines) can be called from handlers; Ciro's strategy-style
  executors remain simple local `mirai`/`mizu` pools.
- **Shared data**: `mori` shared memory is built in for `app$share()`; use
  `duckdb`/Parquet for read-only analytics/feature lookups and `pool` for
  per-worker DBI connection pooling (open connections lazily inside handlers
  or worker-local state so each worker process keeps its own pool).

## Installation

Ciro is not on CRAN yet; install it from GitHub:

```r
# with pak
pak::pak("AbrJA/ciro")

# or with remotes
remotes::install_github("AbrJA/ciro")
```

Requires R >= 4.3.

## Learn Ciro

- Quick start and articles: https://github.com/AbrJA/ciro
- Runnable examples: [inst/examples](https://github.com/AbrJA/ciro/tree/main/inst/examples)

## Contributing

Guidelines for filing issues / pull requests:
[CONTRIBUTING.md](https://github.com/AbrJA/ciro/blob/main/CONTRIBUTING.md).

## Acknowledgements

- [Dmitry Selivanov](https://github.com/dselivanov), [Artem Klevtsov](https://github.com/artemklevtsov)
  and [David Zimmermann](https://github.com/DavZim) - authors of RestRserve,
  the framework Ciro takes its design inspiration from.
- [Charlie Gao](https://github.com/shikokuchuo) (@shikokuchuo) for `nanonext`,
  `mirai`, `mizu` and `mori`.
- [Jeff Allen](https://github.com/trestletech) (@trestletech) for his work on
  Swagger UI in [plumber](https://github.com/rstudio/plumber) (from where we
  took inspiration for our implementation).
- [Brodie Gaslam](https://github.com/brodieG) (@brodieG) for help with
  understanding how to get tracebacks from try-catch function calls. Also
  thanks [Hadley Wickham](https://github.com/hadley) (@hadley) for
  `evaluate::try_capture_stack` which we use for this purpose.

## Known limitations

- For the `mirai`/`mizu` executors, handler closures are serialized to worker
  processes: they must not rely on variables of the server global environment.
  Use `Application$share()` (shared memory via mori) for large or shared state.
- The synchronous executor runs handlers on the server thread: use the
  asynchronous executors for CPU-heavy work.
- Asynchronous applications and applications with streaming routes are
  served through nanonext's streaming handler: those responses use chunked
  transfer-encoding (no `Content-Length`) and cannot keep the HTTP/1.1
  connection alive. Pure synchronous applications use regular responses with
  keep-alive.
- nanonext/NNG's HTTP server rejects request bodies larger than 1 MiB with
  `400 Bad Request` before Ciro sees them. `max_body` (`413 Payload Too Large`)
  works for limits up to 1 MiB; nginx's default `client_max_body_size 1m`
  matches this limit. Larger uploads require streaming request bodies or a
  nanonext/NNG option that is not exposed today.
- Streaming handlers execute on the server's event loop: background workers
  (`mirai`/`mizu`) return a single response, so they cannot stream partial
  chunks (e.g. token-by-token model output computed inside a worker).
- `Request` and `Response` objects are pooled per request in the synchronous
  server path (and reused across tasks in workers): copy the values you need
  before scheduling `later()` callbacks or keeping references across
  requests. Deferred handlers (`defer = TRUE`) receive dedicated per-request
  objects instead.
- Deferred handlers and the `serve()` message bus rely on the `later` event
  loop (`serve(background = FALSE)` does not expose the handle for
  `$broadcast()`/`$update_shared()`). The message bus is local to one host.
- A single public port for `serve()` requires nginx; transparent multi-process
  binding (SO_REUSEPORT) is not exposed by nanonext yet.

## Related projects

- [Rook](https://github.com/jeffreyhorner/Rook)
- [FastRWeb](https://CRAN.R-project.org/package=FastRWeb)
- [opencpu](https://www.opencpu.org/)
- [plumber](https://www.rplumber.io/)
- [fiery](https://github.com/thomasp85/fiery)
- [jug](https://github.com/Bart6114/jug) (development discontinued)
