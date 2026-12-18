# Ciro

Named in honor of **Ciro Jaimes**.

<!-- badges: start -->
[![R build status](https://github.com/AbrJA/ciro/workflows/R-CMD-check/badge.svg)](https://github.com/AbrJA/ciro/actions)
[![License](https://eddelbuettel.github.io/badges/GPL2+.svg)](http://www.gnu.org/licenses/gpl-2.0.html)
<!-- badges: end -->

[Ciro](https://github.com/AbrJA/ciro) is an R web API framework for building
**high-performance** and **robust** microservices and backends. It combines a
C-level HTTP engine with compiled C++ dispatch, native asynchronous workers,
non-blocking I/O and a small, expressive R API:

- Requests are served by the [nanonext](https://github.com/shikokuchuo/nanonext)
  HTTP/1.1 server (C/NNG, keep-alive, TLS, cross-platform Linux/macOS/Windows).
- Routing, request parsing and response assembly run in compiled C++ (Rcpp);
  handlers receive familiar `Request` / `Response` R6 objects.
- Heavy handlers run asynchronously on [mirai](https://github.com/shikokuchuo/mirai)
  daemons or a local [mizu](https://github.com/shikokuchuo/mizu) shared-memory
  pool, with optional **micro-batching** for vectorized workloads.
- Non-blocking outbound HTTP (`defer = TRUE`), native chunked streaming
  (SSE/NDJSON), shared state through [mori](https://github.com/shikokuchuo/mori),
  fast JSON via [yyjsonr](https://github.com/coolbutuseless/yyjsonr), and
  production serving with nginx, graceful drain, metrics and worker lifecycle
  hooks.

## Contents

- [Installation](#installation)
- [Quick start](#quick-start)
- [Features](#features)
- [Handlers and responses](#handlers-and-responses)
- [Guards, plugins and route groups](#guards-plugins-and-route-groups)
- [Asynchronous handlers](#asynchronous-handlers)
- [Micro-batching for async routes](#micro-batching-for-async-routes)
- [Non-blocking outbound HTTP (deferred handlers)](#non-blocking-outbound-http-deferred-handlers)
- [Streaming responses (SSE / NDJSON)](#streaming-responses-sse--ndjson)
- [Serving and deployment](#serving-and-deployment)
- [Backpressure, timeouts, limits and metrics](#backpressure-timeouts-limits-and-metrics)
- [Worker-local state and lifecycle hooks](#worker-local-state-and-lifecycle-hooks)
- [Performance](#performance)
- [Ecosystem patterns](#ecosystem-patterns)
- [Learn Ciro](#learn-ciro)
- [Contributing](#contributing)
- [Acknowledgements](#acknowledgements)
- [Known limitations](#known-limitations)
- [Related projects](#related-projects)

## Installation

Ciro is not on CRAN yet; install it from GitHub:

```r
# with pak
pak::pak("AbrJA/ciro")

# or with remotes
remotes::install_github("AbrJA/ciro")
```

Requires R >= 4.3.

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

# Development / single process (built-in nanonext backend):
app$run(port = 8080)

# Production / multiple worker processes behind nginx:
# serve(app, port = 8080, workers = 4)
```

Test it with `curl`:

```sh
curl localhost:8080/health
# OK
curl -H "Content-Type: application/json" -d '{"x":10}' localhost:8080/addone
# {"x":11}
```

`app$run(port = ...)` and `serve(app, port = ...)` are the public entry points;
`BackendNanonext` remains exported as a lower-level API for direct control of
the server lifecycle in a single process.

Use `.req` and `.res` as handler argument names to get IDE autocompletion in
RStudio/Positron. `.res$json(x, status = 200L)` sets
`Content-Type: application/json` and serializes `x` (lists, data frames,
vectors); `.res$text(x, status = 200L)` sets a text body. A plain `list` body is
serialized as JSON only when the response content type is `application/json`
(set it with `Application$new(content_type = "application/json")` or per
response with `.res$set_content_type()` / `.res$json()`).

## Features

- **HTTP engine**: nanonext/NNG HTTP/1.1 server with keep-alive, TLS and
  chunked streaming; hybrid transport keeps synchronous routes on a regular
  keep-alive handler and C++ fast path while async/deferred/streaming routes
  use nanonext's streaming handler.
- **Execution modes**: synchronous handlers, `mirai` daemons, `mizu`
  shared-memory pool, deferred event-loop promises, micro-batching for
  vectorized async workloads and native SSE/NDJSON streaming.
- **Performance**: C++ router, request parser and response assembly;
  single-call sync fast path; pooled `Request`/`Response` objects; cached
  `yyjsonr` options; direct completion hooks for `mirai`/`mizu`.
- **Production**: blocking, supervised multi-process `serve()` with generated
  nginx configuration and `serve_background()` handles, graceful drain on
  `SIGTERM`/`SIGINT`, per-route timeouts (`504`),
  backpressure (`503` + `Retry-After`), body/stream limits (`413`/`503`),
  Prometheus/JSON metrics and per-worker metrics aggregation, built-in
  `/health` and `/ready` routes, explicit rolling `$reload()` for background
  handles, parent-to-worker message bus for hot shared-state updates, and a
  Docker production recipe with Caddy TLS/ACME and smoke tests.
- **Application architecture**: declarative route `guards` (reusable or inline),
  composable plugins via `app$attach()` with lifecycle hooks, and prefixed
  nested route groups via `Router` + `app$mount()` flattened at registration.
- **Application toolkit**: middlewares, CORS, ETag caching, basic/bearer
  authentication, static files, multipart/form-data, cookies, OpenAPI spec
  exposure with Swagger/Redoc/RapiDoc helpers, worker-local state and lifecycle
  hooks (`worker_setup`, `on_worker_start`, `on_shutdown`).
- **Cross-platform**: Linux, macOS and Windows (no `fork()` required), tested
  in CI across all three platforms.

## Handlers and responses

Routes are registered with `add_get()`, `add_post()` or the generic
`add_route(path, method, handler, ...)`. A handler takes two arguments: a
`Request` and a `Response`. It mutates the response in place or returns a
`Response`; errors can be raised with `stop()` or `raise(HTTPError$...)`:

```r
app$add_get("/users/{id}", function(.req, .res) {
  id = .req$parameters_path[["id"]]
  if (!nzchar(id)) raise(HTTPError$bad_request(body = "missing id"))
  .res$json(list(id = id), status = 200L)
}, match = "regex")
```

Common extras already built in: middlewares (`Middleware$new()`,
`append_middleware()`), CORS (`CORSMiddleware`), ETag caching, basic/token
authentication (`AuthBackendBasic`, `AuthBackendBearer`), static files
(`add_static()`), OpenAPI (`add_openapi()`) and Swagger/Redoc/RapiDoc helpers.
See [inst/examples](https://github.com/AbrJA/ciro/tree/main/inst/examples) for
runnable applications.

### Guards, plugins and route groups

Reusable guards, small composable plugins and prefixed route groups are
declarative registration-time sugar: mounting flattens everything into plain
routes, so the C++ router and fast path see no extra indirection at runtime.

```r
# Reusable guard: return TRUE to continue or FALSE to stop the request
app$guard("auth", function(.req, .res) {
  token <- .req$get_header("authorization")
  if (!identical(token, paste("Bearer", api_token))) {
    .res$json(list(error = "unauthorized"), status = 401L)
    return(FALSE)
  }
  .req$context$user <- "alice"
  TRUE
})

app$add_get("/me", function(.req, .res) {
  .res$json(list(user = .req$context$user))
}, guards = "auth")   # also accepts inline guards or list("auth", fun)

# Small composable plugin: install(app) + optional lifecycle hooks
app$attach(list(
  name = "cors",
  install = function(app) app$append_middleware(CORSMiddleware$new()),
  worker_setup = function() new.env(parent = emptyenv()),
  on_worker_start = function(state) { state$ready <- TRUE },
  on_shutdown = function(state) { state$ready <- FALSE },
  on_message = function(message) cache$clear()
))

# Prefixed route group with inherited guards and scalar defaults
v1 <- Router$new(prefix = "/api/v1", guards = "auth",
                 async = TRUE, timeout = 2)
v1$add_get("/users", function(.req, .res) .res$json(list(users = list())))
v1$add_post("/predict", function(reqs, ctx) lapply(reqs, function(b) list(ok = TRUE)),
            batch = list(max_size = 32L, max_wait_ms = 5L))

admin <- Router$new(prefix = "/admin", guards = "require_admin")
admin$add_get("/stats", function(.req, .res) .res$json(list(ok = TRUE)),
              async = FALSE)
v1$mount(admin)
app$mount(v1)   # flattens to /api/v1/users, /api/v1/predict, /api/v1/admin/stats
```

- **Guards**: registered names are validated when a route is registered (typos
  fail early). Routes without guards keep the exact C++ fast path. Sync and
  streaming routes wrap the handler with guards; async, deferred and batch
  routes run guards in the coordinator before dispatching/queueing, so a
  `401`/`403` never consumes a worker, batch slot or `max_in_flight` slot.
- **Plugins**: `attach()` calls `plugin$install(app)` and chains optional
  `worker_setup`, `on_worker_start`, `on_shutdown` and `on_message` fields with
  the application's own hooks. A `name` avoids double attachment (warns and
  skips). Plugin worker state is available to handlers as
  `.req$context$plugins[[name]]` (`.ctx$plugins[[name]]` in batch handlers);
  plugin hooks receive that state when `worker_setup` is present, otherwise
  the application worker state.
- **Routers**: prefixes are normalized (`/api/` + `ping` -> `/api/ping`);
  guards concatenate parent -> child -> route; scalar defaults (`async`,
  `timeout`, `parse_body`, `batch`, `match`) are inherited with child/route
  overrides. `Router$new()` and `app$mount()` add no runtime overhead because
  routes are registered as ordinary flat `add_route()` calls.

## Asynchronous handlers

Heavy handlers run in background workers without blocking the server. Mark a
route with `async = TRUE` or set the executor for the whole application:

```r
app = Application$new(executor = "mirai", n_workers = 4)

# Register a big object once; workers read it from shared memory (zero-copy).
app$share("model", trained_model)

app$add_post("/predict", function(.req, .res) {
  model = .req$context$shared[["model"]]
  .res$json(list(score = predict(model, .req$body)))
}, async = TRUE)

# Decode large JSON bodies in the worker instead of the coordinator:
app$add_post("/predict-lazy", function(.req, .res) {
  model = .req$context$shared[["model"]]
  .res$json(list(score = predict(model, .req$body)))
}, async = TRUE, parse_body = FALSE, timeout = 5)
```

- `executor = "sync"` (default) runs handlers inline for cheap endpoints.
- `executor = "mirai"` runs handlers on separate processes (no `fork()`; safe
  with OpenBLAS/data.table/torch; scales to local or remote daemons).
- `executor = "mizu"` runs handlers on a local shared-memory pool with
  ultra-low dispatch latency and native task cancellation.

Shared objects registered with `app$share()` are available through
`.req$context$shared` in synchronous handlers, async workers and `serve()`
worker processes.

With `parse_body = FALSE` the coordinator passes the raw request body to the
worker, which decodes it there with the default content handlers. This keeps
JSON parsing off the event loop that serves `/ping` and `/health`; request
middlewares see the raw body for such routes. Custom decoders registered on
`EncodeDecodeMiddleware$ContentHandlers` are not propagated for
`parse_body = FALSE` (the worker uses the default content handlers).

**Hybrid transport**: in an application with an async executor (or any
`async = TRUE` / `stream = TRUE` route), routes marked `async = FALSE` are
still served through the regular HTTP/1.1 keep-alive handler and the C++
synchronous fast path. Only async, deferred and streaming routes use
nanonext's streaming handler. This is the recommended production shape:

```r
app = Application$new(executor = "mizu", n_workers = 2)

app$add_get("/health", function(.req, .res) {
  .res$json(list(ok = TRUE))
}, async = FALSE)

app$add_post("/predict", function(.req, .res) {
  .res$json(list(score = run_model(.req$body)))
}, async = TRUE)
```

`serve()` generates matching per-location nginx configuration: streaming
routes get dedicated `HTTP/1.0 + Connection: close` locations without proxy
buffering, while the rest of the application keeps the upstream keepalive
pool. Regex-template streaming routes are covered by their static prefix; a
catch-all pattern (for example a template whose first segment is a parameter)
falls back to streaming mode for the whole server.

## Micro-batching for async routes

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
  # .reqs: ordered list of request bodies (decoded in the worker by default)
  # .ctx: list(shared = ..., worker = ..., content_type = ...)
  X <- do.call(rbind, .reqs)
  preds <- predict(.ctx$shared[["model"]], X)
  as.list(preds)   # one response element per request, same order
}, async = TRUE, timeout = 5,
   batch = list(max_size = 32L, max_wait_ms = 5L))
```

- **Handler contract**: `function(.reqs, .ctx)`. Return a list or atomic vector
  of length `length(.reqs)`. Each element answers one HTTP request: a plain
  value uses `200` and the app/route content type (`batch$content_type`
  overrides it), a `Response`/`HTTPError` gives a per-element status/headers,
  and an error condition gives that element a `500` without failing the rest.
  A length mismatch or an uncaught handler exception returns `500` for the
  whole batch. Streaming responses are not supported in batch handlers.
- **Timeout/cap/backpressure**: each HTTP request counts toward
  `max_in_flight` (keep `max_in_flight >= max_size` so batches can fill by
  size), `status_*`, `in_flight` and `timeouts_504` metrics. The batch task
  timeout is the earliest remaining request deadline; queued items that expire
  before the batch flushes receive `504` directly. Timeout cancels the batch
  task once (`mirai`/`mizu` native cancellation) and late results are ignored.
- **Transport**: batch routes are async streaming-handler routes (kept in
  hybrid nginx locations alongside other async routes), while `/ping` and
  other synchronous routes keep the C++ keep-alive fast path. On graceful
  drain any partial pending batch is flushed immediately before waiting for
  in-flight batches.
- `batch` is only allowed on asynchronous routes (resolved `async = TRUE`, or
  `async = NULL` with a `mirai`/`mizu` executor); it cannot be combined with
  `stream = TRUE` or `defer = TRUE`. On batch routes `parse_body` defaults to
  `FALSE` (pass `parse_body = TRUE` explicitly to decode bodies in the
  coordinator instead of the worker).

## Non-blocking outbound HTTP (deferred handlers)

For endpoints that mostly wait on an external API, webhook or microservice,
register the route with `defer = TRUE` and return a promise. The handler runs
on the server's event loop (no `mirai`/`mizu` worker is occupied while
waiting); `nanonext::ncurl_aio()` performs the outbound request in NNG's C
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
available for custom promise composition:

```r
promises::then(
  promises::as.promise(nanonext::ncurl_aio(url, timeout = 5000L)),
  function(value) .res$json(value$data)
)
```

The handler receives per-request `Request`/`Response` objects (safe to use from
promise callbacks) and may either update that response or resolve to a new
`Response`. Deferred routes use nanonext's streaming handler (chunked response,
connection closed after the promise resolves) while synchronous routes keep the
regular keep-alive handler. Use `defer = TRUE` with `nanonext::ncurl_aio()` or
`curl::new_pool()`/promises for fan-out I/O; heavy CPU work still belongs in
`async = TRUE` workers. Deferred handlers cannot be combined with
`async = TRUE` or `stream = TRUE`.

## Streaming responses (SSE / NDJSON)

Register a route with `stream = TRUE` and mark the response with
`.res$set_stream(producer)`. The producer receives a `Stream` object, pushes
chunks with `stream$send()` (character or raw) and finishes with
`stream$close()`; HTTP headers are sent with the first chunk:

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

Chunks are delivered as they are sent (chunked transfer-encoding). Producers can
emit data immediately and/or schedule later sends (`later::later()`, timers);
there is no implicit close when the producer returns, so it must call
`stream$close()`. If the client disconnects, the next `stream$send()` returns
`FALSE`, marks the stream closed and runs `on_close()` handlers; periodic
producers should check `stream$closed`. If the producer throws before the first
chunk the client receives a regular 500 response; afterwards the stream is
terminated. For NDJSON use `content_type = "application/x-ndjson"` and send
`paste0(to_json(x), "\n")` per event.

Streaming routes always execute synchronously on the server's event loop and
cannot be combined with `async = TRUE`. Only `stream = TRUE`, async and
deferred routes use nanonext's streaming handler (chunked encoding, no HTTP
keep-alive); the rest of a hybrid application keeps the regular keep-alive
handler and C++ fast path. A catch-all streaming route pattern falls back to
streaming mode for the whole server.

## Serving and deployment

`serve()` starts several worker processes, each with its own HTTP server, and
writes an nginx configuration for a single public port. This is the R
equivalent of `gunicorn -w N` / `uvicorn --workers N` and it is how request
parsing, routing and responses scale across CPU cores:

```r
serve(app, port = 8080, workers = 4)
# nginx gets started when available; otherwise the generated config is
# printed together with the per-worker ports
```

`serve()` blocks and supervises the workers (restarting crashed ones when
`supervise = TRUE`). For tests, programmatic orchestration, metrics and hot
reload, use `handle <- serve_background(...)`: it starts the same workers and
nginx, returns immediately with a live `CiroServe` handle and requires the
parent R process to stay alive. Without nginx the workers listen on
`port + 1`, `port + 2`, ... and their process ids are exposed through the
handle (`$pids`, `$stop()`).

`SIGTERM`/`SIGINT` triggers a graceful drain: the server stops accepting new
clients, workers answer new requests with `503 Service Unavailable`, and
in-flight asynchronous/deferred requests (including partial micro-batches) are
allowed to finish for up to `shutdown_timeout` seconds (default `30`) before
active streams are closed and the process exits. The generated nginx
configuration sets `worker_shutdown_timeout` from the same value, and
`handle$stop()` sends `SIGTERM` to the workers and waits for them to exit (use
`handle$stop(signal = 9L)` to terminate immediately). The production entrypoint
traps `SIGTERM` and drains nginx and the workers in parallel within
`DRAIN_TIMEOUT` seconds.

A production-ready Docker recipe (`r-minimal` + nginx + several workers,
including the generated nginx configuration, Caddy TLS/ACME compose file and a
container smoke test) lives in
[`examples/production`](examples/production/README.md).

### Health, readiness and rolling reload

Unless the application already defines them, `serve()` and
`serve_background()` register lightweight `GET /health` (liveness, `"ok"`) and
`GET /ready` (readiness, `"ready"`; returns `503` while draining) routes.
When nginx is used and `/health` was added automatically, nginx answers it
directly at the edge so liveness stays healthy while workers drain; custom
`/health`/`/ready` handlers always take precedence.

`serve()` supervises workers continuously. `serve_background()` does not run
a background supervisor, but its `CiroServe` handle offers an explicit
rolling restart one worker at a time (`handle$reload(timeout = NULL)`): the
old worker exits gracefully, the new one starts on the same port and the
method waits for readiness before continuing. With nginx and more than one
worker, traffic keeps flowing through the remaining workers.

### Hot reload and worker messages

`serve_background()` returns a handle with a small parent-to-workers message
bus built on `nanonext` IPC pub/sub. Use `handle$update_shared()` to replace
shared objects in every worker process without restarting, and
`handle$broadcast()` to trigger callbacks registered with
`Application$on_message()` (for example to invalidate a worker-local cache):

```r
app$share("model", model_v1)
app$on_message(function(message) {
  if (identical(message$type, "invalidate-cache")) cache$clear()
})

handle = serve_background(app, port = 8080, workers = 4)

# later, from the process holding the handle:
handle$update_shared("model", model_v2)   # mori shared, all workers reload
handle$broadcast(list(type = "invalidate-cache"))
```

Shared objects published with `update_shared()` are converted with
`mori::share()` and kept alive by the handle for the lifetime of the server;
workers receive them as shared-memory references. The bus is local to the
`serve_background()` host (workers are local processes); with the in-process
`mirai`/`mizu` executors, updating `app$share()` in the coordinator is already
picked up by new requests/tasks. Blocking `serve()` does not expose a handle;
use `serve_background()` when you need to broadcast or reload at runtime.

## Backpressure, timeouts, limits and metrics

Asynchronous and deferred work shares a configurable in-flight cap
(`max_in_flight`), per-route timeouts (`timeout` in seconds; the application
default can be set in `Application$new()`), body/stream limits and lightweight
metrics:

```r
app = Application$new(
  executor = "mizu", n_workers = 4,
  max_in_flight = 64,   # fast-fail above this with 503 + Retry-After: 1
  timeout = 10,         # default task/deferred timeout -> 504 Gateway Timeout
  max_body = 1024 * 1024, # 413 Payload Too Large above this
  max_streams = 32      # 503 + Retry-After above this
)

# Override the timeout for a specific async or deferred route:
app$add_get("/predict", function(.req, .res) {
  .res$json(list(ok = TRUE))
}, async = TRUE, timeout = 5)

app$add_get("/proxy", function(.req, .res) {
  promises::then(
    ciro_fetch("https://api.example.com/data", .req = .req, response = TRUE),
    function(value) .res$json(value$data)
  )
}, defer = TRUE, timeout = 5)

app$add_metrics("/metrics")  # Prometheus text (default) or format = "json"
```

- **Backpressure**: when `max_in_flight` is reached, new `async`/`defer`
  requests fail fast with `503 Service Unavailable` and `Retry-After: 1`
  instead of queueing in memory. For `mizu`, submission is non-blocking
  (`.timeout = 0`) and injection-ring / result-slot exhaustion also maps to
  `503`. Synchronous and streaming routes are not counted against the cap.
- **Timeouts**: tasks and deferred promises exceeding their timeout are
  finalized with `504 Gateway Timeout`; late worker results or promise
  settlements are ignored (never double-sent). Timeouts cancel `mirai` and
  `mizu` tasks through their native APIs. For deferred handlers,
  `.req$context$timeout_ms` carries the timeout in milliseconds so it can be
  passed directly to `nanonext::ncurl_aio()` (or used through `ciro_fetch()`);
  outbound NNG timeouts are also reported as `504`.
- **Metrics**: `app$metrics()` returns a named list with `in_flight`,
  `queue_depth`, `rejected_503`, `timeouts_504`, `status_4xx` and `status_5xx`
  counters updated on the hot path (the `in_flight` counter is shared with
  graceful drain). `app$add_metrics(path, format = "prometheus")` exposes them
  as a synchronous endpoint (`format = "json"` is also available). In
  `serve()`/`serve_background()` deployments counters are per worker process;
  the `CiroServe` handle from `serve_background()` aggregates them on demand
  over a dedicated per-worker IPC socket without going through nginx:
  `handle$metrics(timeout = 1)` returns `list(total = ..., workers = ...)`.
- **Request/stream limits**: `Application$new(max_body = ...)` rejects bodies
  larger than the limit with `413 Payload Too Large` before parsing;
  `max_streams = ...` rejects extra concurrent streaming responses with `503`
  and `Retry-After: 1`. Binary payloads (`application/octet-stream`) are passed
  through raw without decoding. The generated nginx configuration sets
  `client_max_body_size 1m;` to match nanonext/NNG and return a clean `413` at
  the edge.

## Worker-local state and lifecycle hooks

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

- `serve()` / `serve_background()` workers: each worker process runs `worker_setup()` and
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
(return an environment for mutable state). Register setup/hooks before starting
workers or calling `serve()` so every worker gets the same contract.

## Performance

Measured with `inst/bench.R` on a 16-core Linux machine (`oha` with `-z 2s`–`5s`, `-c 64`,
100% successful requests). These numbers are indicative - always benchmark your
own endpoints and machine:

| Scenario | Requests/second |
|---|---|
| Synchronous lightweight route, plain text (one process) | ~18,000-19,000 |
| Synchronous JSON route (one process) | ~10,000-10,900 |
| Async handler, 4 `mirai` workers (light route, one process) | ~1,400-1,500 |
| Async handler, 4 `mizu` workers (light route, one process) | ~1,200-1,400 |
| Async handler, 4 workers, 10 ms handler (400 req/s ceiling) | ~380-410 |
| Micro-batched handler, 10 ms per batch (max 32), 4 workers | ~1,500-1,650 |
| Raw nanonext regular handler (HTTP engine ceiling) | ~43,000 |
| Raw nanonext stream handler (engine ceiling) | ~8,800 |

The in-process pipeline (sync, single request at a time) takes ~19 us for a
plain text route and ~53 us for a JSON route. For reference, `plumber` measured
~765 req/s and `httpuv` ~1.4K req/s on the same machine. Public `Rserve` tables
(~40K) are not directly comparable: some measure its raw HTTP hook/minimal
server without framework overhead (and others its binary RPC protocol); the raw
nanonext HTTP ceiling above is the relevant HTTP comparison for Ciro. Memory:
~100-150 MB per worker (the full R + nanonext + mirai/mizu stack preloaded).

Run the benchmark yourself (the HTTP part needs
[`oha`](https://github.com/hatoo/oha) on the PATH):

```sh
Rscript inst/bench.R --duration 5 --concurrency 64 --workers 4
# Include a POST /batch upload benchmark (1 MiB by default):
Rscript inst/bench.R --duration 5 --concurrency 64 --workers 4 --batch-mb 1
```

`/predict_batch` benchmarks a 10 ms vectorized batch handler (`max_size = 32`,
`max_wait_ms = 5`); it is reported for `mirai` and `mizu` and shows the gain
over `/work` (10 ms per request). `POST /batch` measures upload throughput:
nanonext/NNG's HTTP server rejects request bodies larger than 1 MiB with
`400 Bad Request` before reaching Ciro (see Known limitations), so
`--batch-mb > 1` only shows that failure. Use `--batch-mb 0` to skip the upload
column and `--no-http` for the in-process pipeline only.

In-process, task dispatch is much cheaper on `mizu` (~10 us blocking round trip
vs ~225 us for `mirai`, and ~2x faster Ciro `process_task` pipeline), but HTTP
async routes are dominated by request parsing, the streaming handler and the
coordinator event loop (~1 ms per request on both executors), so they deliver
similar HTTP throughput on light routes. `mizu` is most useful for local
fine-grained tasks and `mori`-shared data (including cancellation on timeout);
`mirai` remains the choice for remote/distributed daemons and larger ecosystem
integrations.

**Deployment rule of thumb**: keep lightweight routes (healthchecks, cached
JSON lookups) synchronous and send heavy work (ML inference, SQL, handlers
taking more than a few ms) to `async = TRUE` workers; for batched vectorized
inference use `batch = list(max_size, max_wait_ms)`. In R, IPC processes cannot
match an in-process event loop for trivial async routes, while heavy routes
scale with workers (4 workers with a 10 ms handler reach ~400 req/s, close to
the 400 req/s ceiling); micro-batching amortizes the per-task overhead across
requests. Hybrid transport keeps both worlds in one application without paying
the streaming penalty on light routes.

For synchronous routes with the default middleware the hot path is a single C++
dispatch (`src/fast_path.cpp`, `src/request_parse.cpp`): pooled request parsing,
routing, middleware fast path, handler invocation and wire response assembly.
Custom middleware, async/deferred/streaming routes, debug/trace logging,
expanded tracebacks, shared state, cookies/files fall back to the appropriate
R/streaming pipeline. `yyjsonr` options are cached per type; async tasks reuse
pooled `Request`/`Response` objects, transfer plain data lists converted in C++,
and hook completion directly (mirai via nanonext promise contexts, mizu via its
promise waiter) with a `promises::then()` fallback.

## Ecosystem patterns

Ciro keeps its core dependency set small; these optional packages compose well
when an application needs more:

- **Outbound HTTP I/O**: `ciro_fetch()` / `nanonext::ncurl_aio()` with deferred
  handlers (`defer = TRUE`, above) or `curl::new_pool()`/`curl::multi_run()`
  for HTTP/2 multiplexing and connection reuse without occupying workers.
- **Background queues**: `crew` (elastic `mirai` pools/profiles) or `redux` +
  `rrq` (persistent Redis queues surviving restarts and shared across machines)
  can be called from handlers; Ciro's strategy-style executors remain simple
  local `mirai`/`mizu` pools.
- **Shared data**: `mori` shared memory is built in for `app$share()`; use
  `duckdb`/Parquet for read-only analytics/feature lookups and `pool` for
  per-worker DBI connection pooling (open connections inside `worker_setup()` so
  each worker process keeps its own pool and closes it in `on_shutdown()`).

## Learn Ciro

- Quick start and articles: https://github.com/AbrJA/ciro
- Vignettes: `vignette("Ciro")`, `vignette("Authentication")`,
  `vignette("ContentHandlers")`, `vignette("Logging")`,
  `vignette("Middleware")`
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
  Use `Application$share()` (shared memory via mori) for large or shared state
  and `worker_setup()` for per-worker mutable resources.
- The synchronous executor runs handlers on the server thread: use the
  asynchronous executors for CPU-heavy work.
- Asynchronous applications and applications with streaming routes are served
  through nanonext's streaming handler: those responses use chunked
  transfer-encoding (no `Content-Length`) and cannot keep the HTTP/1.1
  connection alive. Pure synchronous applications use regular responses with
  keep-alive.
- nanonext/NNG's HTTP server rejects request bodies larger than 1 MiB with
  `400 Bad Request` before Ciro sees them. `max_body` (`413 Payload Too Large`)
  works for limits up to 1 MiB; the generated nginx configuration explicitly
  sets `client_max_body_size 1m;` so clients get a clean `413` at the proxy
  edge. Larger uploads should use presigned object-storage URLs or a dedicated
  upload service; streaming request bodies are not supported yet.
- Streaming handlers execute on the server's event loop: background workers
  (`mirai`/`mizu`) return a single response, so they cannot stream partial
  chunks (e.g. token-by-token model output computed inside a worker).
- WebSockets are supported at the nanonext layer but Ciro does not yet expose a
  public WebSocket route API.
- `Request` and `Response` objects are pooled per request in the synchronous
  server path (and reused across tasks in workers): copy the values you need
  before scheduling `later()` callbacks or keeping references across requests.
  Deferred handlers (`defer = TRUE`) receive dedicated per-request objects
  instead.
- Deferred handlers and the `serve_background()` message bus rely on the
  `later` event loop; the blocking `serve()` does not expose a handle for
  `$broadcast()`/`$update_shared()`. The message bus is local to one host.
  `serve_background()` also does not supervise workers itself; use blocking
  `serve()`, an external process supervisor, or the explicit `$reload()`
  rolling restart method on the handle.
- A single public port for `serve()` requires nginx; transparent multi-process
  binding (SO_REUSEPORT) is not exposed by nanonext yet.

## Related projects

- [Rook](https://github.com/jeffreyhorner/Rook)
- [FastRWeb](https://CRAN.R-project.org/package=FastRWeb)
- [opencpu](https://www.opencpu.org/)
- [plumber](https://www.rplumber.io/)
- [fiery](https://github.com/thomasp85/fiery)
- [jug](https://github.com/Bart6114/jug) (development discontinued)
