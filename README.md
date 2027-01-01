# Ciro

**Fast HTTP APIs in R** — nanonext speed, R6 familiarity.

Named in honor of **Ciro Jaimes**.

<!-- badges: start -->
[![R build status](https://github.com/AbrJA/Ciro/workflows/R-CMD-check/badge.svg)](https://github.com/AbrJA/Ciro/actions)
[![License](https://eddelbuettel.github.io/badges/GPL2+.svg)](http://www.gnu.org/licenses/gpl-2.0.html)
<!-- badges: end -->

Ciro is a high-performance HTTP framework for R: requests are served by the
[nanonext](https://github.com/r-lib/nanonext) server (C/NNG), routing and
request/response handling run in compiled C++, and handlers are plain R
functions receiving `Request` / `Response` objects.

- ⚡ **Fast** — C++ router/parser with a single C++ fast path for sync requests
- 🧵 **Async** — [`mirai`](https://github.com/r-lib/mirai) daemons or a local [`mizu`](https://github.com/shikokuchuo/mizu) shared-memory pool, plus micro-batching
- 📡 **Streaming** — native SSE / NDJSON responses (`stream = TRUE`)
- 🧩 **Batteries** — JSON Schema validation, OpenAPI 3.1 + Swagger/Redoc/RapiDoc, CORS, auth, rate limiting, gzip, ETag, static files, metrics
- 🚀 **Production** — multi-process `serve()` with nginx, graceful drain and health checks

```mermaid
flowchart LR
  C([client]) --> N["nanonext HTTP<br/>C/NNG server"]
  N --> R["C++ router<br/>+ request parser"]
  R --> H["sync handler<br/>C++ fast path"]
  R --> W["async worker<br/>mirai / mizu"]
  R --> S["streaming<br/>SSE / NDJSON"]
  H --> P["C++ response<br/>assembly"]
  W --> P
  S --> P
  P --> C
```

## Install

```r
pak::pak("AbrJA/Ciro")
# or
remotes::install_github("AbrJA/Ciro")
```

Requires R >= 4.3. Not on CRAN yet.

## Hello, Ciro

```r
library(Ciro)

app <- Application$new()

app$add_get("/hello/{name}", function(.req, .res) {
  .res$text(paste("Hello,", .req$parameters_path$name))
}, match = "regex")

app$run(port = 8080)                    # development: in-process nanonext backend
# serve(app, port = 8080, workers = 4)  # production: nginx + 4 worker processes
```

```sh
curl localhost:8080/hello/ada
# Hello, ada
```

Use `.req` / `.res` as handler argument names for IDE autocompletion.
`app$request(method, path, query, headers, body)` runs the full pipeline in
memory (no sockets) for tests.

## ✨ Quick tour

**🚏 Routing & parameters** — `exact`, prefix (`partial`) or `{template}` (`regex`):

```r
app$add_get("/users/{id}", function(.req, .res) {
  id <- .req$parameters_path[["id"]]
  if (!nzchar(id)) raise(HTTPError$bad_request(body = "missing id"))
  .res$json(list(id = id))
}, match = "regex")
```

**🧾 JSON + schema validation** — structured `422` errors and OpenAPI metadata:

```r
app$add_post("/users", function(.req, .res) {
  .res$json(list(id = 1L, name = .req$body$name), status = 201L)
}, schema = list(
  body = list(type = "object", required = "name",
              properties = list(name = list(type = "string", minLength = 2L)))
), openapi = list(summary = "Create user", tags = list("users")))
```

**📖 OpenAPI + docs UI**:

```r
app$openapi_config(info = list(title = "My API", version = "1.0.0"))
app$add_openapi("/openapi.json")   # generated OpenAPI 3.1 (3.0.3 available)
app$add_docs("/docs")              # Swagger UI (or ui = "redoc" / "rapidoc")
```

**⚙️ Async with shared memory** — heavy handlers on `mirai` daemons or `mizu` pool:

```r
app <- Application$new(executor = "mirai", n_workers = 4)
app$share("model", trained_model)

app$add_post("/predict", function(.req, .res) {
  model <- .req$context$shared[["model"]]
  .res$json(list(score = predict(model, .req$body)))
}, async = TRUE, timeout = 5)
```

**📦 Micro-batching** — amortize vectorized work over a short window:

```r
app$add_post("/predict_batch", function(.reqs, .ctx) {
  as.list(predict(.ctx$shared[["model"]], do.call(rbind, .reqs)))
}, async = TRUE, batch = list(max_size = 32L, max_wait_ms = 5L))
```

**📡 Streaming (SSE / NDJSON)**:

```r
app$add_get("/events", function(.req, .res) {
  .res$set_content_type("text/event-stream")
  .res$set_stream(function(stream) {
    stream$send(nanonext::format_sse(data = "hello", id = "1"))
    stream$close()
  })
}, stream = TRUE)
```

**🔐 Guards**:

```r
app$guard("auth", function(.req, .res) {
  ok <- identical(.req$get_header("authorization"), "Bearer secret")
  if (!ok) .res$json(list(error = "unauthorized"), status = 401L)
  ok
})
app$add_get("/me", function(.req, .res) .res$json(list(ok = TRUE)), guards = "auth")
```

**🚀 Production serving**:

```r
serve(app, port = 8080, workers = 4)   # supervised workers + nginx, graceful drain

handle <- serve_background(app, port = 8080, workers = 4)
handle$metrics(); handle$reload(); handle$stop()
```

## 🧰 Cheat sheet

| Feature | API |
|---|---|
| Static files | `app$add_static("/public", "path/to/dir")` |
| CORS / ETag / gzip | `CORSMiddleware$new()`, `ETagMiddleware$new()`, `CompressionMiddleware$new()` |
| Auth | `AuthMiddleware$new(AuthBackendBearer$new(fun), routes = "/admin")` |
| Rate limit | `app$append_middleware(RateLimitMiddleware$new(limit = 100, window = 60))` |
| Metrics | `app$add_metrics("/metrics")` (Prometheus; `format = "json"` also available) |
| Request IDs | `Application$new(request_id = TRUE)` |
| Route groups | `Router$new(prefix = "/api/v1")`, `app$mount(router)` |
| Plugins / hooks | `app$attach()`, `app$worker_setup()`, `app$on_worker_start()`, `app$on_shutdown()` |
| Deferred I/O | `add_route(..., defer = TRUE)` + `nanonext::ncurl_aio()` / `promises` |

## ⚡ Performance

Indicative numbers from `inst/bench.R` (16-core Linux, `oha -c 64`):

| Scenario | Requests/second |
|---|---|
| Synchronous plain-text route (one process) | ~18,000-19,000 |
| Synchronous JSON route (one process) | ~10,000-10,900 |
| Async handler, 4 `mirai` workers (light route) | ~1,400-1,500 |
| Micro-batched handler, 10 ms/batch (max 32), 4 workers | ~1,500-1,650 |
| Raw nanonext regular handler (HTTP engine ceiling) | ~43,000 |

Keep healthchecks and lightweight routes synchronous; send heavy or I/O-bound
handlers to `async`, deferred handlers or batches.

```sh
Rscript inst/bench.R --duration 5 --concurrency 64 --workers 4
```

## 📚 Learn Ciro

| Vignette | What is inside |
|---|---|
| `vignette("Ciro")` | Quick start and core concepts |
| `vignette("Routing")` | Routes, guards, plugins, route groups |
| `vignette("Async")` | Async, deferred, batching, streaming, metrics |
| `vignette("Production")` | `serve()`, nginx, drain, TLS, deployment |
| `vignette("Authentication")` | Basic / bearer auth backends |
| `vignette("ContentHandlers")` | Custom encode/decode content handlers |
| `vignette("Middleware")` | Middleware pipeline and stages |
| `vignette("Logging")` | Logger and request logging |

Runnable examples: [`inst/examples`](https://github.com/AbrJA/Ciro/tree/main/inst/examples)

<details>
<summary><b>🧱 Known limitations</b></summary>

- Handler closures for `mirai`/`mizu` are serialized to workers: use `app$share()` or `worker_setup()` for shared/per-worker state.
- The synchronous executor runs handlers on the server thread; use async executors for CPU-heavy work.
- Async/deferred/streaming routes use chunked transfer-encoding (no keep-alive); sync applications keep HTTP/1.1 keep-alive.
- nanonext/NNG rejects bodies > 1 MiB (`max_body` applies up to 1 MiB; nginx returns `413`). Streaming request bodies not supported yet.
- Streaming handlers run on the event loop; background workers return one response (no partial streaming from workers).
- No public WebSocket route API yet (nanonext supports it at the lower layer).
- Synchronous hot paths reuse internal `Request`/`Response` objects; copy values before scheduling `later()` callbacks in deferred handlers or stream producers.
- `serve()` needs nginx for a single public port; `serve_background()` does not supervise workers continuously (use blocking `serve()` or `handle$reload()`).
- IP-based rate limiting needs a trusted proxy or nginx (`X-Forwarded-For` + `trust_proxy = TRUE`).

</details>

<details>
<summary><b>🙏 Acknowledgements</b></summary>

- [Dmitry Selivanov](https://github.com/dselivanov) and [Artem Klevtsov](https://github.com/artemklevtsov) — authors of [RestRserve](https://github.com/rexyai/RestRserve), the GPL-2 framework Ciro is derived from; [David Zimmermann](https://github.com/DavZim) contributed to RestRserve and [rexy.ai](https://rexy.ai/) is its original copyright holder.
- [Charlie Gao](https://github.com/shikokuchuo) for `nanonext`, `mirai`, `mizu` and `mori`.
- [Jeff Allen](https://github.com/trestletech) for his work on Swagger UI in [plumber](https://github.com/rstudio/plumber).
- [Brodie Gaslam](https://github.com/brodieG) for help with tracebacks, and [Hadley Wickham](https://github.com/hadley) for `evaluate::try_capture_stack`.

</details>

<details>
<summary><b>🔗 Related projects</b></summary>

- [RestRserve](https://github.com/rexyai/RestRserve) — framework Ciro is derived from
- [plumber](https://www.rplumber.io/) / [plumber2](https://plumber2.posit.co/) — R API frameworks
- [ambiorix](https://ambiorix.dev/) — lightweight R web framework
- [httpuv](https://github.com/rstudio/httpuv) — low-level HTTP/WebSocket server

</details>

## Contributing

Issues and PRs: [CONTRIBUTING.md](https://github.com/AbrJA/Ciro/blob/main/CONTRIBUTING.md).
