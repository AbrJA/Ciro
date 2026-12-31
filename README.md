# Ciro

Named in honor of **Ciro Jaimes**.

<!-- badges: start -->
[![R build status](https://github.com/AbrJA/Ciro/workflows/R-CMD-check/badge.svg)](https://github.com/AbrJA/Ciro/actions)
[![License](https://eddelbuettel.github.io/badges/GPL2+.svg)](http://www.gnu.org/licenses/gpl-2.0.html)
<!-- badges: end -->

[Ciro](https://github.com/AbrJA/Ciro) is an R web API framework for building
**high-performance** and **robust** microservices and backends:

- Requests are served by the [nanonext](https://github.com/r-lib/nanonext)
  HTTP/1.1 server (C/NNG, keep-alive, TLS, cross-platform).
- Routing, request parsing and response assembly run in compiled C++ (Rcpp);
  handlers receive familiar `Request` / `Response` R6 objects.
- Heavy handlers run on [mirai](https://github.com/r-lib/mirai) daemons or
  a local [mizu](https://github.com/shikokuchuo/mizu) shared-memory pool, with
  optional **micro-batching** for vectorized workloads.
- Non-blocking outbound HTTP (`defer = TRUE`), native chunked streaming
  (SSE/NDJSON), shared state via [mori](https://github.com/r-lib/mori) and
  fast JSON via [yyjsonr](https://github.com/coolbutuseless/yyjsonr).
- Production serving with nginx, graceful drain, health/readiness, metrics,
  worker lifecycle hooks, route guards, plugins and prefixed route groups.

## Contents

- [Installation](#installation)
- [Quick start](#quick-start)
- [Core API](#core-api)
- [Async, streaming and batching](#async-streaming-and-batching)
- [Guards, plugins and route groups](#guards-plugins-and-route-groups)
- [Production serving](#production-serving)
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
pak::pak("AbrJA/Ciro")

# or with remotes
remotes::install_github("AbrJA/Ciro")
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
`BackendNanonext` remains exported as a lower-level API for direct server
lifecycle control. Use `.req` and `.res` as handler argument names for IDE
autocompletion in RStudio/Positron.

`serve()` adds built-in `/health` and `/ready` endpoints only when the
application does not define them; the custom `/health` route above is kept
as-is.

## Core API

Routes are registered with `add_get()`, `add_post()` or
`add_route(path, method, handler, ...)`. A handler takes a `Request` and a
`Response`, mutates the response in place or returns a `Response`, and can
raise errors with `stop()` or `raise(HTTPError$...)`:

```r
app$add_get("/users/{id}", function(.req, .res) {
  id = .req$parameters_path[["id"]]
  if (!nzchar(id)) raise(HTTPError$bad_request(body = "missing id"))
  .res$json(list(id = id))
}, match = "regex")
```

Response helpers: `.res$json(x, status = 200L)` sets
`Content-Type: application/json` and serializes lists, data frames and vectors
with `yyjsonr`; `.res$text(x, status = 200L)` sets a text body. A plain `list`
body is serialized as JSON only when the response content type is
`application/json` (set it at the app level with
`Application$new(content_type = "application/json")` or per response with
`.res$set_content_type()` / `.res$json()`).

Built-in extras: middlewares (`Middleware$new()`, `append_middleware()`), CORS
(`CORSMiddleware`), ETag caching, basic/bearer authentication, static files
(`add_static()`), multipart/forms/cookies, OpenAPI spec serving
(`add_openapi()`) and Swagger UI (`add_swagger_ui()`). The `openapi` example
also shows static Redoc and RapiDoc pages. See the `Routing`, `Authentication`,
`Middleware` and `ContentHandlers` vignettes for details.

For in-memory tests without sockets, `app$request()` builds a `Request` and
runs the full pipeline (guards, middleware, routing and error responses):

```r
app$request("GET", "/health")$status_code
app$request("POST", "/addone", body = list(x = 10))$body
```

`Application$new(request_id = TRUE)` opts in to request-id propagation: a
valid inbound `X-Request-Id` header becomes `request$id` (otherwise a UUID is
generated), the final response includes `X-Request-Id` (including error and
async/deferred/batch responses), and the id is propagated to worker requests
and logs.

## Validation, OpenAPI, rate limiting and compression

Routes can declare a JSON Schema (or per-target schemas) used both for runtime
validation (`422` with structured JSON errors) and OpenAPI generation:

```r
app$add_post("/users", handler, schema = list(
  body = list(type = "object", required = "name",
              properties = list(name = list(type = "string", minLength = 2L))),
  response = list(type = "object",
                  properties = list(id = list(type = "integer")))
), openapi = list(summary = "Create user", tags = list("users")))

app$openapi_config(info = list(title = "My API", version = "1.0.0"))
app$add_openapi("/openapi.json")          # generated OpenAPI 3.1 (3.0.3 opt-in)
app$add_docs("/docs", ui = "swagger")     # swagger / redoc / rapidoc
```

Rate limiting and gzip compression are opt-in middlewares:

```r
app$append_middleware(RateLimitMiddleware$new(limit = 100, window = 60))
app$append_middleware(CompressionMiddleware$new(min_size = 1024))
# Multi-process aggregated limit in serve():
# serve(app, rate_limit = list(rate = "100r/s", burst = 200L, nodelay = TRUE))
```

## Async, streaming and batching

```r
# Background worker (mirai daemons or local mizu pool)
app = Application$new(executor = "mirai", n_workers = 4)
app$share("model", trained_model)
app$add_post("/predict", function(.req, .res) {
  model = .req$context$shared[["model"]]
  .res$json(list(score = predict(model, .req$body)))
}, async = TRUE)
```

- `executor = "sync"` (default), `"mirai"` (processes, scalable to remote
  daemons) or `"mizu"` (local shared-memory pool).
- **Hybrid transport**: sync routes (`async = FALSE`) keep the HTTP/1.1
  keep-alive handler and C++ fast path even in async applications; only async,
  deferred and streaming routes use nanonext's streaming handler.
- **`parse_body = FALSE`** offloads JSON decoding from the coordinator to the
  worker (default on batch routes).
- **Error contract and rehydration**: handler errors return `500`; dead or
  unavailable workers return `503` + `Retry-After: 1` (for a batch task, every
  item in that failed task) and increment `rejected_503`. Ciro automatically
  rehydrates: `mirai` daemons are reset/re-launched with worker lifecycle hooks
  re-run, and dead `mizu` slots are respawned without stopping surviving
  workers; a periodic (~1 s) liveness check recovers idle worker deaths.

**Micro-batching** amortizes vectorized work over a small window of requests:

```r
app$add_post("/predict_batch", function(.reqs, .ctx) {
  X <- do.call(rbind, .reqs)                # .ctx$shared / .ctx$worker / .ctx$plugins
  as.list(predict(.ctx$shared[["model"]], X)) # one result per request, same order
}, async = TRUE, timeout = 5,
   batch = list(max_size = 32L, max_wait_ms = 5L))
```

**Deferred handlers** wait on outbound I/O without occupying a worker:

```r
app$add_get("/proxy", function(.req, .res) {
  req_aio = nanonext::ncurl_aio(
    "https://api.example.com/data",
    timeout = 4000L,          # or .req$context$timeout_ms for the route timeout
    response = TRUE
  )
  promises::then(req_aio, function(resp) {
    .res$json(list(status = resp$status, data = resp$data))
  })
}, defer = TRUE, timeout = 5)
```

**Streaming (SSE / NDJSON)** via `.res$set_stream()` and `stream = TRUE`:

```r
app$add_get("/events", function(.req, .res) {
  .res$set_content_type("text/event-stream")
  .res$set_stream(function(stream) {
    stream$send(nanonext::format_sse(data = "hello", id = "1"))
    stream$close()
  })
}, stream = TRUE)
```

Ciro also supports backpressure (`max_in_flight` -> `503` + `Retry-After`),
per-route timeouts (`timeout` -> `504`), request/stream limits (`max_body` ->
`413`, `max_streams` -> `503`), worker-death recovery (`503` + automatic
rehydration), Prometheus/JSON metrics (`metrics()`, `add_metrics()`), and
worker-local state/lifecycle hooks (`worker_setup()`, `on_worker_start()`,
`on_shutdown()` exposed as `.req$context$worker`). See the `Async` vignette for
the complete contracts and examples.

## Guards, plugins and route groups

```r
app$guard("auth", function(.req, .res) {
  if (!identical(.req$get_header("authorization"), "Bearer secret")) {
    .res$json(list(error = "unauthorized"), status = 401L)
    return(FALSE)
  }
  TRUE
})
app$add_get("/me", function(.req, .res) .res$json(list(ok = TRUE)),
            guards = "auth")   # names, inline functions or lists

# Small composable plugin with lifecycle hooks
app$attach(list(
  name = "my-plugin",
  install = function(app) app$append_middleware(CORSMiddleware$new()),
  worker_setup = function() new.env(parent = emptyenv()),
  on_worker_start = function(state) { state$ready <- TRUE },
  on_shutdown = function(state) { state$ready <- FALSE }
))

# Prefixed/nested route group, flattened at mount time
api = Router$new(prefix = "/api/v1", guards = "auth", async = TRUE, timeout = 2)
api$add_get("/users", function(.req, .res) .res$json(list(users = list())))
api$add_post("/predict", function(.reqs, .ctx) lapply(.reqs, function(b) list(ok = TRUE)),
             batch = list(max_size = 32L, max_wait_ms = 5L))
admin = Router$new(prefix = "/admin", guards = "require_admin")
admin$add_get("/stats", function(.req, .res) .res$json(list(ok = TRUE)), async = FALSE)
api$mount(admin)
app$guard("require_admin", function(.req, .res) TRUE)
app$mount(api)
```

Routes without guards keep the C++ fast path unchanged. Async, deferred and
batch guards run in the coordinator before dispatching/queueing work. Plugins
chain `install(app)`, `worker_setup`, `on_worker_start`, `on_shutdown` and
`on_message`; plugin worker state is exposed as `.req$context$plugins[[name]]`
(`.ctx$plugins` in batch). Routers inherit prefixes, guards and scalar options
(`async`, `timeout`, `parse_body`, `batch`, `match`) with child/route overrides.
See the `Routing` vignette for all composition rules.

## Production serving

`serve()` starts worker processes (each with its own HTTP server) and (when
available) nginx in front of them. It blocks, supervises crashed workers and
handles graceful drain; `serve_background()` returns a live `CiroServe` handle
for tests, orchestration, metrics, hot reload and explicit rolling restarts:

```r
# Production (foreground, supervised)
serve(app, port = 8080, workers = 4)

# Programmatic handle (blocking serve is preferred in production)
handle = serve_background(app, port = 8080, workers = 4, nginx = FALSE)
handle$metrics(timeout = 1)
handle$reload()   # rolling restart one worker at a time
handle$stop()
```

- **Graceful drain**: `SIGTERM`/`SIGINT` stops accepting clients, returns
  `503` for new requests, lets in-flight async/deferred work (and pending
  micro-batches) finish up to `shutdown_timeout` (default 30 s), then closes
  streams. nginx receives `worker_shutdown_timeout` from the same value.
- **Health/readiness**: `GET /health` (liveness) and `GET /ready` (readiness,
  `503` during drain) are added if the app does not define them; with nginx an
  auto-added `/health` is answered directly at the edge. `/health`, `/ready`
  and `Application$add_metrics()` routes are synchronous and bypass
  `max_in_flight` backpressure.
- **Request limits**: the HTTP backend rejects oversized requests before
  parsing: `max_headers = 100L` and `max_header_bytes = 16384L` return `431
  Request Header Fields Too Large`; `max_query_params = 256L` and
  `max_query_bytes = 8192L` return `414 URI Too Long`. Each limit is an
  `Application$new()` argument and can be set to `NULL` to disable it.
- **Hot reload/messages**: on a `serve_background()` handle,
  `handle$update_shared("model", v2)` reloads shared mori objects in all
  workers and `handle$broadcast(msg)` triggers `Application$on_message()`
  callbacks.
- **Hybrid nginx config**: sync routes keep upstream keepalive; async,
  deferred and streaming routes get dedicated `HTTP/1.0 + Connection: close`
  locations; `client_max_body_size 1m;` returns a clean edge `413` matching
  NNG's limit.
- **Docker/TLS/smoke test**: [`examples/production`](https://github.com/AbrJA/Ciro/tree/main/examples/production)
  provides `r-minimal` + nginx + workers, a Caddy TLS/ACME compose file, and a
  container smoke test covering health/ready, sync/async requests, the 1 MiB
  limit and SIGTERM drain.
- **Direct TLS**: pass `tls = list(cert = "cert.pem", key = "key.pem")` (or a
  `nanonext::tls_config()` object / combined PEM path) to `app$run()` for
  single-process HTTPS. With multi-process `serve()`, terminate TLS at nginx;
  `serve(..., nginx = FALSE, tls = ...)` makes each worker serve HTTPS on its
  own port (`port + seq_len(workers)`).

See the `Production` vignette for deployment details.

## Performance

Measured with `inst/bench.R` on a 16-core Linux machine (`oha` with `-z 2s`–`5s`,
`-c 64`, 100% successful requests; indicative numbers):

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

Run it yourself (HTTP part needs [`oha`](https://github.com/hatoo/oha)):

```sh
Rscript inst/bench.R --duration 5 --concurrency 64 --workers 4
Rscript inst/bench.R --duration 5 --concurrency 64 --workers 4 --batch-mb 1
```

**Deployment rule of thumb**: keep healthchecks and lightweight/lookup routes
synchronous (`async = FALSE`); send heavy or I/O-bound handlers to
`async = TRUE`, deferred handlers or micro-batches. R worker processes cannot
beat the in-process event loop for trivial async routes, while heavy routes
scale with workers (4 workers x 10 ms -> ~400 req/s; micro-batching amortizes
per-task overhead across requests).

## Ecosystem patterns

- **Outbound HTTP I/O**: `nanonext::ncurl_aio()` with deferred handlers
  (compose with `promises::then()`), or `curl::new_pool()`/`curl::multi_run()`
  for HTTP/2 multiplexing.
- **Background queues**: `crew` (elastic `mirai` pools) or `redux` + `rrq`
  (persistent Redis queues) called from handlers.
- **Shared data**: `mori` built into `app$share()`; `duckdb`/Parquet for
  read-only analytics; `pool` for per-worker DBI pools opened in
  `worker_setup()` and closed in `on_shutdown()`.

## Learn Ciro

- Quick start: `vignette("Ciro")`
- Routing, guards, plugins and groups: `vignette("Routing")`
- Async, streaming, batching and metrics: `vignette("Async")`
- Production serving and deployment: `vignette("Production")`
- `vignette("Authentication")`, `vignette("ContentHandlers")`,
  `vignette("Logging")`, `vignette("Middleware")`
- Runnable examples:
  [inst/examples](https://github.com/AbrJA/Ciro/tree/main/inst/examples)

## Contributing

Guidelines for filing issues / pull requests:
[CONTRIBUTING.md](https://github.com/AbrJA/Ciro/blob/main/CONTRIBUTING.md).

## Acknowledgements

- [Dmitry Selivanov](https://github.com/dselivanov) and
  [Artem Klevtsov](https://github.com/artemklevtsov) - authors of
  [RestRserve](https://github.com/rexyai/RestRserve), the GPL-2 framework
  Ciro is derived from;
  [David Zimmermann](https://github.com/DavZim) contributed to RestRserve and
  [rexy.ai](https://rexy.ai/) is its original copyright holder.
- [Charlie Gao](https://github.com/shikokuchuo) (@shikokuchuo) for `nanonext`,
  `mirai`, `mizu` and `mori`.
- [Jeff Allen](https://github.com/trestletech) (@trestletech) for his work on
  Swagger UI in [plumber](https://github.com/rstudio/plumber).
- [Brodie Gaslam](https://github.com/brodieG) (@brodieG) for help with
  tracebacks from try-catch calls, and
  [Hadley Wickham](https://github.com/hadley) (@hadley) for
  `evaluate::try_capture_stack`.

## Known limitations

- Handler closures for `mirai`/`mizu` are serialized to worker processes and
  must not rely on server global-environment variables. Use `app$share()`
  (mori shared memory) or `worker_setup()` / plugin `worker_setup` for
  per-worker mutable state.
- The synchronous executor runs handlers on the server thread; use async
  executors for CPU-heavy work.
- Async/deferred/streaming routes use chunked transfer-encoding (no
  `Content-Length`, no HTTP keep-alive); pure sync applications keep HTTP/1.1
  keep-alive.
- nanonext/NNG rejects request bodies larger than 1 MiB with `400 Bad Request`
  before Ciro sees them. `max_body` works up to 1 MiB and generated nginx
  configs set `client_max_body_size 1m;` for a clean `413`; larger uploads
  should use presigned object-storage URLs or a dedicated upload service
  (streaming request bodies are not supported yet).
- nanonext/NNG overwrites duplicate header names in `set_header()`, so multiple
  cookies are combined into one `Set-Cookie` header with commas instead of
  separate RFC 6265 `Set-Cookie` headers; prefer a single cookie per response
  when strict client/proxy compliance is required.
- Streaming handlers run on the event loop; background workers return one
  response and cannot stream partial chunks (e.g. token-by-token LLM output).
- WebSockets are supported at the nanonext layer but Ciro does not yet expose
  a public WebSocket route API.
- Internal `Request`/`Response` objects are reused in synchronous hot paths
  and public `process_request()`/`request()` return detached copies. Copy any
  values you need before scheduling `later()` callbacks or streaming
  producers; deferred handlers receive dedicated per-request objects.
- Deferred handlers and the `serve_background()` message bus rely on `later`;
  blocking `serve()` has no handle for `$broadcast()`/`$update_shared()` and
  `serve_background()` does not supervise workers continuously (use blocking
  `serve()`, external supervision, or `handle$reload()`). The message bus is
  local to one host.
- A single public port for `serve()` requires nginx; transparent multi-process
  binding (`SO_REUSEPORT`) is not exposed by nanonext yet.

## Related projects

- [RestRserve](https://github.com/rexyai/RestRserve) - framework Ciro is
  derived from
- [plumber](https://www.rplumber.io/) - widely used R API framework built on
  [httpuv](https://github.com/rstudio/httpuv)
- [plumber2](https://plumber2.posit.co/) - next-generation plumber with async
  handlers and OpenAPI support
- [ambiorix](https://ambiorix.dev/) - lightweight R web framework
- [httpuv](https://github.com/rstudio/httpuv) - low-level HTTP/WebSocket server
  used by several R web frameworks
