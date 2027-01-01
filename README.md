# Ciro

Named in honor of **Ciro Jaimes**.

<!-- badges: start -->
[![R build status](https://github.com/AbrJA/Ciro/workflows/R-CMD-check/badge.svg)](https://github.com/AbrJA/Ciro/actions)
[![License](https://eddelbuettel.github.io/badges/GPL2+.svg)](http://www.gnu.org/licenses/gpl-2.0.html)
<!-- badges: end -->

Ciro is an R web API framework for building **high-performance** HTTP
services with familiar `Request` / `Response` R6 objects. Requests are served
by the [nanonext](https://github.com/r-lib/nanonext) HTTP/1.1 server (C/NNG,
keep-alive, TLS), routing and request/response handling run in compiled C++,
and heavy handlers scale across [`mirai`](https://github.com/r-lib/mirai)
daemons or a local [`mizu`](https://github.com/shikokuchuo/mizu)
shared-memory pool.

Highlights: routing with path templates; middlewares, CORS, ETag, rate
limiting, gzip compression and basic/bearer auth; JSON Schema request/response
validation and generated OpenAPI 3.1 docs with Swagger/Redoc/RapiDoc UIs;
async, deferred (non-blocking outbound HTTP), micro-batched and chunked
streaming (SSE/NDJSON) handlers; shared memory (`mori`) and fast JSON
(`yyjsonr`); multi-process production serving (`serve()`) with nginx, graceful
drain, health/readiness checks, metrics and worker lifecycle hooks.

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

```sh
curl localhost:8080/health
# OK
curl -H "Content-Type: application/json" -d '{"x":10}' localhost:8080/addone
# {"x":11}
```

Handlers take `(request, response)` — name them `.req`/`.res` for IDE
autocompletion — mutate the response in place or return a `Response`, and
signal errors with `stop()` or `raise(HTTPError$...)`. `app$request(method,
path, query, headers, body)` runs the full pipeline in memory (no sockets)
for tests. `serve()` adds `/health` and `/ready` routes only if the application
does not define them.

## Core API

Routes are registered with `add_get()`, `add_post()` or
`add_route(path, method, handler, ...)`; `match = "exact" | "partial" | "regex"`
selects exact, prefix or `{template}` matching. Responses offer `$json()`
(`application/json` via yyjsonr), `$text()`, `$set_body()`,
`$set_content_type()`, `$set_status_code()`, headers, cookies and streaming.

```r
app$add_get("/users/{id}", function(.req, .res) {
  id = .req$parameters_path[["id"]]
  if (!nzchar(id)) raise(HTTPError$bad_request(body = "missing id"))
  .res$json(list(id = id))
}, match = "regex")
```

Built-in middlewares and helpers: `Middleware$new()`, `CORSMiddleware`,
`ETagMiddleware`, `CompressionMiddleware`, `RateLimitMiddleware`,
`AuthMiddleware` with `AuthBackendBasic`/`AuthBackendBearer`,
`EncodeDecodeMiddleware` (custom content handlers), static files
(`add_static()`), multipart/forms/cookies, JSON Schema request/response
validation (`schema =`, `422` structured errors), generated OpenAPI
(`add_openapi()`, `add_docs()`) and Prometheus/JSON metrics (`add_metrics()`).

**Async, streaming and batching**: choose `executor = "sync"` (default),
`"mirai"` or `"mizu"`. Per-route `async = TRUE`, `defer = TRUE` (non-blocking
promises, e.g. `nanonext::ncurl_aio()`), `stream = TRUE` with
`.res$set_stream()` (SSE/NDJSON) and `batch = list(max_size, max_wait_ms)` for
vectorized micro-batching. `parse_body = FALSE` moves JSON decoding to the
worker; `app$share()` exposes read-only `mori` shared memory as
`.req$context$shared`; `max_in_flight`, `timeout`, `max_body` and `max_streams`
provide backpressure and limits; worker failures return `503`/`504` with
automatic rehydration.

```r
# Micro-batched, shared-memory inference
app = Application$new(executor = "mirai", n_workers = 4)
app$share("model", trained_model)
app$add_post("/predict", function(.reqs, .ctx) {
  as.list(predict(.ctx$shared[["model"]], do.call(rbind, .reqs)))
}, async = TRUE, timeout = 5, batch = list(max_size = 32L, max_wait_ms = 5L))
```

**Composition**: `app$guard()` registers named route guards (`guards =`);
`Router$new(prefix, guards, async, timeout, batch, ...)` groups routes with
inherited defaults and nested children (`mount()`), flattened at mount time;
`app$attach()` adds composable plugins with worker lifecycle hooks
(`worker_setup`, `on_worker_start`, `on_shutdown`, `on_message`).

**Production**: `serve(app, port, workers)` runs independent worker processes
behind nginx (graceful drain, health/readiness routes, request limits, optional
shared rate limiting); `serve_background()` returns a `CiroServe` handle with
`metrics()`, `reload()` (rolling restart), `broadcast()` and `update_shared()`.
See the `Production` vignette and
[`examples/production`](https://github.com/AbrJA/Ciro/tree/main/examples/production).

## Performance

Indicative numbers (`inst/bench.R`, 16-core Linux, `oha -c 64`):

| Scenario | Requests/second |
|---|---|
| Synchronous plain-text route (one process) | ~18,000-19,000 |
| Synchronous JSON route (one process) | ~10,000-10,900 |
| Async handler, 4 `mirai` workers (light route) | ~1,400-1,500 |
| Micro-batched handler, 10 ms/batch (max 32), 4 workers | ~1,500-1,650 |
| Raw nanonext regular handler (HTTP engine ceiling) | ~43,000 |

Rule of thumb: keep healthchecks and lightweight/lookup routes synchronous
(`async = FALSE`); use `async`, deferred handlers or micro-batching for heavy
or I/O-bound work. Run it yourself (needs
[`oha`](https://github.com/hatoo/oha)):

```sh
Rscript inst/bench.R --duration 5 --concurrency 64 --workers 4
```

## Learn Ciro

- `vignette("Ciro")` — quick start
- `vignette("Routing")` — routing, guards, plugins, route groups
- `vignette("Async")` — async, deferred, batch, streaming, metrics
- `vignette("Production")` — multi-process deployment and lifecycle
- `vignette("Authentication")`, `vignette("ContentHandlers")`,
  `vignette("Logging")`, `vignette("Middleware")`
- Runnable examples:
  [`inst/examples`](https://github.com/AbrJA/Ciro/tree/main/inst/examples)

## Known limitations

- Handler closures for `mirai`/`mizu` are serialized to workers and must not
  rely on server global variables; use `app$share()` (shared memory) or
  `worker_setup()` / plugin `worker_setup` for per-worker state.
- The synchronous executor runs handlers on the server thread; use async
  executors for CPU-heavy work.
- Async/deferred/streaming routes use chunked transfer-encoding (no
  `Content-Length`, no HTTP keep-alive); pure sync applications keep HTTP/1.1
  keep-alive.
- nanonext/NNG rejects request bodies larger than 1 MiB before Ciro sees them
  (`max_body` works up to 1 MiB and generated nginx configs return a clean
  `413`). Streaming request bodies are not supported yet.
- Streaming handlers run on the event loop; background workers return one
  response and cannot stream partial chunks (e.g. token-by-token LLM output).
- WebSockets are supported at the nanonext layer but Ciro does not expose a
  public WebSocket route API yet.
- Synchronous hot paths reuse internal `Request`/`Response` objects; public
  `process_request()`/`request()` return detached copies. Deferred handlers and
  streaming producers must not hold references to pooled objects beyond the
  current request (copy values before scheduling `later()` callbacks).
- A single public port for `serve()` requires nginx; `serve_background()` does
  not continuously supervise workers (use blocking `serve()`, external
  supervision or `handle$reload()`), and its message bus is local to one host.
- `serve(..., rate_limit = )` and `RateLimitMiddleware` need a trusted proxy or
  nginx for per-client IP limits (`request$remote_addr` comes from the
  backend/proxy, or `trust_proxy = TRUE` with `X-Forwarded-For`).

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

## Related projects

- [RestRserve](https://github.com/rexyai/RestRserve) - framework Ciro is
  derived from
- [plumber](https://www.rplumber.io/) and
  [plumber2](https://plumber2.posit.co/) - R API frameworks
- [ambiorix](https://ambiorix.dev/) - lightweight R web framework
- [httpuv](https://github.com/rstudio/httpuv) - low-level HTTP/WebSocket server
