# Ciro 0.1.0
* Initial release. Ciro is a new R web API framework inspired by RestRserve
  1.2.4 (https://github.com/rexyai/RestRserve, GPL-2) and named in honor of
  Ciro Jaimes.
* HTTP engine: `BackendNanonext` serves requests with the `nanonext` HTTP
  server (C level, cross-platform Linux/macOS/Windows, TLS and WebSockets).
* Asynchronous handlers: `Application$new(executor = "mirai" | "mizu" | "sync")`
  and the per-route `async` flag. Handlers run in background `mirai` daemons
  (no `fork()`, safe with OpenBLAS/data.table/torch, scales to remote
  machines) or a local `mizu` pool (shared memory, sub-microsecond dispatch).
  Responses are delivered through nanonext streaming handlers (chunked
  transfer-encoding): the server callback returns immediately and the
  response is sent when the worker resolves, so the event loop keeps
  serving other requests.
* `Application$share()` registers objects in shared memory via `mori`,
  consumed by workers with zero-copy (`request$context$shared`).
* `Application$process_task()` resolves asynchronous tasks returned by
  `process_request()` (handled automatically by the `BackendNanonext` server).
* `to_json()` / `from_json()` use `yyjsonr` (fast C JSON serialization) with
  fallback to `jsonlite`.
* The legacy `Rserve` backend and its fork-based execution engine were
  removed.
* Fixed a latent buffer access in multipart parsing (`strip_quotes()` called
  on an empty optional regex group).
* `serve()` starts several worker processes (one HTTP server each) behind a
  generated nginx configuration - the R equivalent of `gunicorn -w N` /
  `uvicorn --workers N`, for horizontal scaling across CPU cores.
* The router matching, request parsing (URI/query/headers/forms/cookies,
  filling the pooled Request object) and response assembly run in C++
  (Rcpp); the request pipeline is guarded by a single `tryCatch` unless the
  expanded traceback option is enabled.
* Request ids are generated in C++, log-level checks are computed once per
  request, and the per-handler async flag avoids an extra method call.
* JSON responses are encoded straight to a raw vector with `yyjsonr`
  (`write_json_raw`), avoiding an extra string copy for large payloads.
* Shared state (`Application$share()`) is exposed to every handler through
  `request$context$shared` - including synchronous handlers and
  `serve()` worker processes - so multi-process deployments read shared
  memory with zero copies.
* Cleaner design: `Backend` has a real interface
  (`start(app, http_port = 8080, ...)`), `serve()` accepts a `backend`
  object, generates worker specs loaded by a packaged worker entry point
  (`Ciro:::serve_worker`), supports process supervision in blocking mode and
  stops workers/nginx on exit; `backend$start(background = TRUE)` now spawns
  a fresh R process instead of forking with `parallel::mcparallel()`.
* `Application$n_workers` is readable; `BackendNanonext$start(n_workers =
  NULL)` keeps the application configuration by default and only overrides
  it when provided. `Application$async_enabled` reports whether the app may
  dispatch to background workers; synchronous-only applications use regular
  keep-alive HTTP responses instead of chunked streaming.
* Streaming responses: register a route with `stream = TRUE` and mark the
  response with `Response$set_stream(producer)`. Ciro passes a `Stream`
  object to the producer (`$send()` character/raw chunks, `$close()`,
  `$on_close()`, read-only `$closed`/`$sent`) and serves it through
  nanonext's chunked streaming handler - Server-Sent Events (with
  `nanonext::format_sse()`), NDJSON and custom formats. Headers are applied
  with the first chunk; producer errors before the first chunk produce a
  regular 500 response, later errors terminate the stream; client
  disconnects are detected on the next send (`$send()` returns `FALSE` and
  `on_close()` handlers run). Streaming routes always run synchronously on
  the event loop (never dispatched to workers; `async = TRUE` with
  `stream = TRUE` is an error and `set_stream()` inside an asynchronous
  worker returns 500); the encode and ETag middlewares skip streaming
  responses, and `serve()` adapts the nginx configuration for streaming
  applications.
* Performance: `KeepSource: true` was removed from the package metadata and
  asynchronous handler closures are stored with a pruned environment (only
  the bindings referenced by the handler, computed with
  `codetools::findGlobals()`, with parse-tree source references stripped).
  Handlers of apps built inside factory functions no longer carry the whole
  `Application` object in every worker dispatch payload (~3 MB -> a few
  hundred bytes for a simple handler) and serialized R6 objects are ~40x
  smaller (`Request`/`Response` ~26 KB instead of ~1 MB).
* Chunked streaming responses (async handlers and streaming routes) now
  include `Connection: close`: nanonext closes streaming connections after
  each response and telling HTTP/1.1 clients avoids races caused by reusing
  closed sockets.
* New `inst/bench.R` benchmark script: in-process request pipeline latency
  plus HTTP throughput for the sync, `mirai` and `mizu` executors via `oha`,
  reporting the success rate of each run.
* Performance: runtime asserts and expanded tracebacks are opt-in
  (`options(Ciro.runtime.asserts = TRUE)` /
  `options(Ciro.runtime.traceback = TRUE)`); the request object is pooled in
  the default backend; log context building is skipped when the level is
  disabled. The worker task expression is parsed without source references
  (the srcref attributes added ~3 MB to every dispatch payload).
