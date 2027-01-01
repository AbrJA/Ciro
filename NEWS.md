# Ciro 0.3.1
* Breaking cleanup (pre-CRAN): removed the RestRserve-derived authentication
  classes (`AuthBackendBasic`, `AuthBackendBearer`, `AuthMiddleware`; use route
  guards as shown in the rewritten `Authentication` vignette),
  `RateLimitMiddleware` (`serve(rate_limit = )` nginx rate limiting remains),
  the `CiroServe` message bus (`Application$on_message()`,
  `CiroServe$broadcast()`, `CiroServe$update_shared()`),
  `Application$add_swagger_ui()` and the bundled Swagger UI assets (docs UIs
  load assets from the CDN via `add_docs()`), `Response$set_response()`,
  `Request$accept_json`/`Request$accept_xml` and the S4 `HTTPDate` class
  (internal date helpers remain).
* `EncodeDecodeMiddleware` now owns content handlers directly through
  `set_encode()`, `set_decode()`, `get_encode()`, `get_decode()` and `reset()`;
  the `ContentHandlersFactory` class was removed.
* Internal cleanup: removed legacy `R/openapi.R` helpers and other dead code,
  dropped the `uuid`, `base64enc` and `methods` dependencies, simplified the
  `Logger` implementation and the shared response wire header builder.

# Ciro 0.3.0
* Middleware stages: `Middleware$new(..., stage = )` supports `"pre"` (before
  default request middleware such as body decoding), `"default"` (existing
  registration order semantics) and `"post_encode"` (after response encoding).
  The response pipeline now orders middlewares by stage deterministically.
* Request validation: routes accept `schema =` (a JSON Schema for the body, or
  a named list with `body`, `query`, `params`, `headers`, `response` and
  `body_required`). Bodies/queries/path parameters are validated in sync,
  async (coordinator when `parse_body = TRUE`, worker when `FALSE`), batch
  (per item) and response paths. Query/path string values are coerced to
  schema scalar types. Validation failures return `422 Unprocessable Entity`
  with structured JSON `list(error = "validation_failed", details = ...)`;
  response validation failures return `500` with
  `error = "response_validation_failed"`. Router inherits/overrides schemas.
* OpenAPI: new `Application$openapi_config()`, `openapi_schema()`,
  `openapi_spec(version = "3.1.0" | "3.0.3")`, generated `add_openapi()`
  endpoints (JSON canonical, YAML when the `yaml` Suggests package is
  installed) and `add_docs(ui = "swagger" | "redoc" | "rapidoc")`. Generated
  specs include path/query/header parameters, request bodies, responses,
  validation error schemas, components/security schemes, tags and per-route
  metadata (`openapi = list(summary=, description=, tags=, operation_id=,
  deprecated=, security=, responses=, hidden=, ...)`). `add_swagger_ui()` uses
  a pinned CDN version and temporary HTML files by default; static file
  `add_openapi(file_path = )` remains supported.
* Rate limiting: `RateLimitMiddleware$new(limit, window, by = "ip" | "header"
  | "global", key =, trust_proxy =, skip_paths =, now =, store =)` uses a
  per-process sliding-window store with periodic cleanup, `RateLimit-*`
  headers, `429` + `Retry-After` and a structured error body. `serve()` and
  `serve_background()` accept `rate_limit = list(rate, burst, nodelay,
  zone_size)` and generate nginx `limit_req_zone`/`limit_req` rules shared
  across worker processes.
* Compression: `CompressionMiddleware$new(min_size, algorithms = "gzip",
  types)` compresses responses after encoding (base R `memCompress("gzip")`),
  honouring `Accept-Encoding` q-values, `Vary: Accept-Encoding`, skipping
  streams/bodyless/already-encoded/no-transform/non-compressible responses.
  `ETagMiddleware` now runs in the `post_encode` stage and hashes the final
  (encoded/compressed) response body by default (sha256).
* Request/Remote metadata: `Request$remote_addr` and `Request$remote_port`
  fields populated when the backend request provides them. Header q-value
  parser helpers are shared by compression/Accept-Encoding.
* Test suite: added real HTTP integration coverage for validation `422`,
  generated OpenAPI/docs endpoints, gzip compression and rate limiting over
  HTTP; widened worker-lifecycle shutdown-log waits to avoid CI flakes.
* Performance and safety follow-ups: public `process_request()`/`request()`
  return detached copies while internal async/batch request and response
  objects are pooled safely behind active proxy bindings; OpenAPI specs are
  cached and invalidated on route/schema registration; remote-address
  assignment in the sync backend is skipped unless the request provides it;
  batch handlers no longer receive items that failed schema validation; the
  rate-limiting `by = "ip"` limitation without a trusted proxy/nginx is
  documented.
* Dependencies: `yaml` added to Suggests (for optional `.yaml` OpenAPI
  output); no new runtime Imports. Generated JSON specs are syntax-checked in
  tests with `jsonlite`/`yyjsonr` and structural checks, avoiding the heavy
  `jsonvalidate`/V8 dependency.
* R 4.3 support: package-local `%||%` (base R only provides it since 4.4) and
  test-suite adjustments so the package and tests run on the declared floor
  (verified with the full suite and `R CMD check` on R 4.3.3).
* Stricter API validation: unexpected `...` arguments are rejected by
  `Application$new()`, `add_route()` and verb shorthands, `Router$add_route()`,
  `Request$new()`, `Response$new()` and `BackendNanonext$new()/start()`;
  `Response$json()`/`$text()` validate `status` instead of truncating it.
* HTTP fixes: multiple cookies are emitted as separate `Set-Cookie` header
  lines (no comma joining); `serve()`/`serve_background()` use short `ipc://`
  paths so IPC works on macOS (Unix socket path length limit);
  `cpp_url_decode()`/`cpp_url_encode()` preserve `NA` inputs; `RateLimit-Reset`
  is tested/documented as delta-seconds per the IETF RateLimit draft.
* Internal cleanup: mizu completion hooks use the public `promises` API
  (`promises::then()`/`as.promise()`), nanonext hook detection is cached,
  dead helpers removed, NAMESPACE imports reduced to what is used, router
  template build preallocated and `Accept-Encoding` q-list parsing uses
  plain vectors.

# Ciro 0.2.0
* Production-hardening release (breaking changes allowed). C++ and HTTP core:
  request header parsing is unified between the production fast path and the
  reference parser (trimmed values, token/CTL validation, deterministic
  duplicate merging, quote-aware splitting, cookie pairs on `;`);
  `Content-Type` matching is media-type based (case-insensitive, parameters
  allowed, `charset=...` forms supported); multipart parser rewritten with
  quote-aware `Content-Disposition` parameters, `filename*` decoding, strict
  boundary delimiters, duplicate field preservation, no URL-decoding of
  multipart values, and configurable part/header limits; form-urlencoded
  bodies reuse `max_query_params`; R/C++ environment access caches symbols and
  validates attributes; router falls back across prefix groups, percent-decodes
  path parameters, rejects empty template segments and normalizes trailing
  slashes on exact routes; `url_encode`/`url_decode` no longer touch RNG state.
* Safer defaults: `Ciro.runtime.asserts` is enabled unless explicitly disabled,
  `max_body` defaults to 1 MiB, and new `max_multipart_parts = 128` /
  `max_multipart_header_bytes = 8192` limits are enabled by default (all
  limits remain opt-out with `NULL`). Critical `Response` invariants (status
  code 100..599, content type, header names/values) are validated regardless
  of the assertion option.
* Error handling and ownership: `apply_error()` now supports plain `Response`
  objects passed to `raise()` and resets all response state (cookies/streams/
  context) before applying errors; async/deferred/batch finalization is
  centralized and exception-safe (`in_flight` and request state are always
  released); public `process_request()`/`request()` return detached copies;
  task/deferred/batch requests are no longer pooled while still referenced;
  guard errors on async/deferred routes are converted to HTTP errors; timeout
  detection uses structured codes/classes instead of substring matching.
* Worker and backend lifecycle: `start_workers()`/`stop_workers()` work for
  `executor = "sync"` applications with `async = TRUE` routes;
  `BackendNanonext$start(background = TRUE)` no longer starts workers in the
  parent process and foreground servers clean up workers on exit; backend
  callbacks have a global error boundary and safe response rendering;
  graceful drain waits for active streams; `serve()`/`serve_background()` keep
  the application `n_workers` when `n_workers = NULL`; `CiroServe$stop()` is
  idempotent, sends `SIGQUIT` to nginx on Unix, derives its timeout from
  `shutdown_timeout`, and `wait = FALSE` no longer closes IPC sockets.
* Middleware pipeline and JSON API polish: response-phase, middleware
  application, error application and response copy/adoption helpers moved to
  `middleware_pipeline`; `from_json()` is now exported alongside `to_json()`
  and `add_static()` documents forwarded `add_route()` options.
* Internal refactor and API polish: route registration moved to a dedicated
  `route_registry` collaborator with atomic mutation on validation/duplicate
  errors and lazy compiled-router rebuilds (no O(n^2) rebuilding per route);
  async/deferred/batch finalization and error conversion moved to
  `task_coordinator`; `Application` now provides `add_put()`, `add_delete()`,
  `add_patch()`, `add_options()` and `add_head()` shorthands matching
  `Router`; `add_get(..., add_head = )` moved before `...` (breaking positional
  callers); removed unused route-table columns and dead internal methods.
* Production serving hardening: generated nginx paths/locations are validated
  and quoted (including IPv6 listen addresses and streaming proxy timeouts);
  workers signal readiness via a ready file written after the HTTP server has
  bound (used by `serve()`, supervisor restarts and `CiroServe$reload()`);
  startup failures roll back workers, nginx and IPC sockets; worker logs are
  split into stdout/stderr files; `update_shared()` keeps only the latest
  version per name and replays shared objects to restarted/reloaded workers.
* HTTP semantics: synchronous handlers returning a `Response` are honored
  (including the C++ fast path); empty request bodies are not passed to JSON
  decoders; `Response` header getters/setters/deleters are case-insensitive
  and managed hop-by-hop headers are rejected; header control-character
  validation matches the C++ rules; CORS middleware gains origin allowlists,
  credentials, exposed/allowed headers, `Vary: Origin`, error-response headers
  and correct multi-value preflight handling; ETag uses sha256 by default,
  strong/weak comparison per RFC, quote-aware token parsing, method-aware
  `If-Modified-Since`, locale-independent HTTP dates and skips sensitive
  responses.

# Ciro 0.1.1
* Worker/batch error contract and automatic rehydration: async handler errors
  remain `500`; dead or unavailable `mirai`/`mizu` workers return `503 Service
  Unavailable` with `Retry-After: 1` (all items of a failed batch task receive
  `503`) and increment `rejected_503`. `mirai` daemons are reset/relaunched
  (re-running worker lifecycle hooks) and dead `mizu` worker slots are
  respawned without stopping surviving workers; a ~1 s periodic liveness
  check recovers idle worker deaths, and timeouts with no live workers return
  `503` instead of `504`. `mizu` worker-death conditions are preserved through
  `process_task()`/`resolve`.
* HTTP request limits enforced before parsing in the nanonext backend:
  `max_headers` (100) and `max_header_bytes` (16 KiB) return `431 Request
  Header Fields Too Large`; `max_query_params` (256) and `max_query_bytes`
  (8 KiB) return `414 URI Too Long`. All are `Application$new()` options
  (`NULL` disables), apply to sync and streaming handlers, and `/health`,
  `/ready` and `/metrics` are documented/tested as synchronous routes that
  bypass `max_in_flight` backpressure.
* Opt-in `X-Request-Id` support via `Application$new(request_id = TRUE)`:
  accepts a validated inbound `X-Request-Id` token as `request$id` (otherwise
  generates one), sets `X-Request-Id` on final responses (including errors,
  async, deferred, batch and streaming), and propagates request ids into
  async/deferred/batch task requests and worker `Request` objects (also when
  opt-in is disabled, keeping task/response middleware logs correlated).
* TLS configuration sugar: `Application$run(tls = ...)`, `serve(..., tls = ...)`
  and `serve_background(..., tls = ...)` accept a PEM file path, `c(cert, key)`
  (paths or PEM strings), `list(cert = , key = , pass = , auth = )`, or a
  `nanonext::tls_config()` object; `app$run()` reports an `https://` URL.
* Added `Application$request(method, path, query, headers, body, content_type)`
  in-memory helper that builds a `Request` and runs the full request pipeline
  (guards, middleware, routing and error responses) for fast unit tests without
  sockets; list/data.frame bodies are JSON-encoded automatically.
* RFC conformance quick wins: quoted `ETag` values and validators included
  on `304 Not Modified`; omit `Content-Length` and message bodies on `204`,
  `1xx` and `304` responses; Basic authentication challenges include a
  configurable `realm`; URL-encoded query/form parsing preserves keys with
  empty values (`?a=&b=1`); `Response$set_status_code()` restricted to
  `100..599`.
* Internal route metadata refactored to a Structure-of-Arrays `RouteTable`
  indexed by integer route IDs; `PathRouter` and the C++ router return integer
  IDs directly. Missing-method handling is centralized in
  `Application$miss_error()`: it returns `405 Method Not Allowed` with an
  `Allow` header when the path exists for other methods, and `404 Not Found`
  otherwise (empty applications now return `404`).
* Performance improvements for the synchronous request pipeline: fast exact
  lookup for content handlers (JSON responses), per-method lazy body detection
  so async batch routes do not penalize sync routes, cached shared-state list
  with C++ fast path support for `app$share()`, cached header splitting rules
  and hoisted per-request response recording in the backend.

# Ciro 0.1.0
* Initial release. Ciro is a new R web API framework derived from RestRserve
  1.2.4 (https://github.com/rexyai/RestRserve, GPL-2; original RestRserve
  authors and contributors: Dmitry Selivanov, Artem Klevtsov and David
  Zimmermann; copyright holder: rexy.ai) and named in honor of Ciro Jaimes.
* Hardening and correctness: reject CRLF/control characters in HTTP headers
  and cookies, prevent static-directory traversal, enforce full-segment
  template matching, RFC-compliant Basic/Bearer challenges, fix cookie
  attributes/multi-value headers/status coercion, harden C++ parsing and
  bounds handling, and run the `NOT_CRAN` HTTP/worker integration suite in
  CI.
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
* JSON encoding and decoding use `yyjsonr` (fast C JSON serialization);
  `to_json()` is exported as a convenience encoder with the same options used
  for HTTP responses.
* The legacy `Rserve` backend and its fork-based execution engine were
  removed.
* Fixed a latent buffer access in multipart parsing (`strip_quotes()` called
  on an empty optional regex group).
* `serve()` starts several worker processes (one HTTP server each) behind a
  generated nginx configuration - the R equivalent of `gunicorn -w N` /
  `uvicorn --workers N`, for horizontal scaling across CPU cores.
* Ergonomics and API polish:
  * Built-in (conditional) `/health` liveness and `/ready` readiness routes
    for `serve()`/`serve_background()`; nginx answers an auto-added `/health`
    directly and the generated nginx config sets `client_max_body_size 1m;`
    for clean edge `413` responses. Added `CiroServe$reload()` for explicit
    rolling worker restarts from background handles, plus Caddy TLS/ACME
    compose recipe and container smoke test in `examples/production`.
  * Serving API split: `serve()` now always blocks, supervises workers and
    handles graceful drain (production entry point); `serve_background()`
    starts the same server and returns a live `CiroServe` handle for tests,
    orchestration, metrics and hot reload. The `background` argument was
    removed.
  * First-release API cleanup: route registration uses `handler` instead of
    `FUN` (`add_route()`, `add_get()`, `add_post()`); `BackendNanonext$start()`
    uses `port` only (the `http_port` compatibility alias was removed) and the
    unused abstract `Backend` R6 interface was removed (single concrete
    `BackendNanonext`).
  * `Application$run(port = ..., host = ..., tls = ..., ...)` starts the
    built-in single-process server directly (`app$run(port = 8080)`), so the
    Quick start no longer needs `BackendNanonext$new()$start()`.
  * Documentation: README restructured around the common path with detailed
    guides moved to new vignettes (`Routing`, `Async`, `Production`) alongside
    the existing `Authentication`, `Middleware`, `ContentHandlers`, `Logging`
    and `Ciro` vignettes.
  * `Response$json(body, status = NULL)` and `Response$text(body, status =
    NULL)` helpers set the content type and body in one call.
  * Deferred handlers can pass `request$context$timeout_ms` directly to
    `nanonext::ncurl_aio()` to match the route timeout.
  * Async routes support `parse_body = FALSE` (`add_route`/`add_get`/
    `add_post`): the coordinator passes the raw body to the worker and the
    worker decodes it with the default content handlers, avoiding JSON parsing
    on the event loop.
  * `mirai` adapter now uses native `.timeout` (resolved errorValue 5 mapped to
    `504`) and official `mirai::stop_mirai()` cancellation; capability
    `cancel` is now `TRUE` for both executors.
* Micro-batching for asynchronous routes:
  `add_route(..., batch = list(max_size = 32L, max_wait_ms = 5L,
  content_type = NULL))`: requests are queued per route in the coordinator
  (one timer per open batch), sent as a single worker task via the executor
  adapter, and fanned out per request. Batch handlers receive
  `function(.reqs, .ctx)` (ordered bodies + `list(shared, worker,
  content_type)`), return a list/vector of the same length, and each element
  can be a plain value, a [Response]/[HTTPError] or an error condition.
  Includes per-item response middleware/fan-out, length mismatch/global errors,
  timeout/cancellation with `504` per request, queued-item expiry, worker-side
  decoding (`parse_body` defaults to `FALSE` on batch routes unless set to
  `TRUE`), `max_in_flight` accounting per HTTP request and immediate flush of
  partial batches on graceful drain. `inst/bench.R` adds a `/predict_batch`
  benchmark route (10 ms vectorized handler, batch size 32).
* Worker lifecycle and local state: `Application$worker_setup()` returns a
  worker-local state object (for example a DBI pool) exposed by reference as
  `request$context$worker`; `on_worker_start()` and `on_shutdown()` hooks run
  once per worker process. `mizu` tasks (fresh environment per task) look up a
  persistent namespace context keyed by application/version and inject the
  state into each Request; `mirai` daemons initialize through
  `mirai::everywhere()`; `serve()` workers initialize their own context and
  run shutdown hooks during graceful drain. Shutdown hooks in background
  async workers run as `onexit` finalizers.
* Request and stream limits: `Application$new(max_body = ...)` rejects
  oversized bodies with `413 Payload Too Large` before parsing;
  `max_streams = ...` rejects extra concurrent streaming responses with `503`
  + `Retry-After: 1`. `application/octet-stream` is passed through raw
  (identity encode/decode) for binary payloads.
* Aggregated serve() metrics: each worker answers metrics queries over a
  dedicated IPC REQ/REP socket; `CiroServe$metrics()` returns
  `list(total = ..., workers = ...)` without routing through nginx.
* Executor adapters (`R/executor.R`) isolate mirai/mizu worker management,
  submission, cancellation, synchronous resolution, capacity errors and
  `.when_task_done()` completion hooks behind a capability descriptor
  (`submit`, `cancel`, `when_done`, `timeout`, `shared_memory`), with a
  `promises::then()` fallback.
* `inst/bench.R` adds a `POST /batch` payload benchmark (`--batch-mb`).
* Backpressure, timeouts and metrics:
  * `Application$new(max_in_flight = ...)` caps concurrent `async`/`defer`
    requests; above the cap new requests fail fast with
    `503 Service Unavailable` and `Retry-After: 1` (no unbounded queueing).
    `mizu` submissions are non-blocking (`.timeout = 0`) and ring/slot
    exhaustion errors also map to `503`.
  * `Application$new(timeout = ...)` sets the default per-task/deferred
    timeout and `add_route(..., timeout = ...)` overrides it per route. Tasks
    and deferred promises exceeding the timeout finalize with
    `504 Gateway Timeout`; late worker results/promise settlements are
    ignored without double-sending, `mizu` tasks are cancelled when
    supported, and deferred handlers can pass
    `request$context$timeout_ms` to `nanonext::ncurl_aio(..., timeout = ...)`
    (outbound NNG timeouts map to `504`).
  * `Application$metrics()` exposes lightweight per-process counters
    (`in_flight`, `queue_depth`, `rejected_503`, `timeouts_504`,
    `status_4xx`, `status_5xx`); `Application$add_metrics()` registers a
    synchronous Prometheus (default) or JSON metrics endpoint. The
    `in_flight` counter is shared with graceful drain.
* Graceful shutdown/drain: `serve()` and `BackendNanonext$start()` accept
  `shutdown_timeout` (default `30` seconds). On `SIGTERM`/`SIGINT` the server
  stops accepting new work, workers answer new requests with
  `503 Service Unavailable`, in-flight asynchronous/deferred requests are
  allowed to finish (bounded by `shutdown_timeout`), and active streams are
  closed. `CiroServe$stop()` waits for workers to drain, the generated nginx
  configuration sets `worker_shutdown_timeout`, and the production Docker
  entrypoint drains nginx and workers on `SIGTERM`.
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
* Multi-process serving: `serve()` accepts a `BackendNanonext` object,
  generates worker specs loaded by a packaged worker entry point
  (`Ciro:::serve_worker`), supports process supervision in blocking mode and
  stops workers/nginx on exit; `serve_background()` returns a live
  `CiroServe` handle instead of detaching a background process.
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
* Performance: synchronous applications with the default middleware now use
  a single-call C++ fast path (`cpp_http_sync`) performing request parsing,
  routing, response reset, middleware fast paths, handler invocation,
  response encoding and wire assembly in one step, with cached response
  header templates, pooled request headers updated in place, lazy request
  ids, cached middleware callbacks and hoisted logging/option checks. Sync
  throughput improved from ~3.9K to ~18.7K req/s on the benchmark machine
  (~5x), with an in-process pipeline of ~21 us for plain text and ~117 us
  for JSON. Custom middleware, async apps, debug/trace logging, expanded
  tracebacks, shared state, cookies/files and streaming automatically use
  the regular R pipeline.
* Performance: asynchronous handlers reuse pooled Request/Response objects
  in workers and in the coordinator (filled by C++ helpers), transfer plain
  request/response data lists built in C++, skip synchronous fast-path
  probes, cache worker readiness, and register completion callbacks directly
  on the underlying worker mechanisms (nanonext promise contexts for mirai,
  the mizu waiter hook for mizu) with a `promises::then()` fallback - no
  promise chain per request. Async throughput improved from ~470-560 req/s
  to ~1.4-1.6K req/s on light routes (~380-395 req/s for a 10 ms handler
  with 4 workers, close to the 400 req/s ceiling).
* Performance: `yyjsonr` write/read option objects are cached instead of
  being rebuilt on every encode/decode call (~50 us saved per JSON response);
  the in-process JSON pipeline dropped from ~117 us to ~61 us and JSON HTTP
  throughput from ~5.8K to ~10.6K req/s on the benchmark machine.
* `serve()`'s generated nginx configuration uses `worker_processes auto`,
  `multi_accept`, client keepalive tuning (`keepalive_timeout`,
  `keepalive_requests`) and an upstream keepalive pool of 256 connections
  with `proxy_socket_keepalive` for synchronous applications.
* Production Docker example: r-minimal's Makeconf compiles packaged C/C++
  code without optimization (`CFLAGS = -D__MUSL__ $(LTO)` with an empty LTO),
  so the image now sets `-O2` Makevars for all packages; added a plain-text
  `/ping` route and refreshed measurements (4 workers + nginx: ~20.1K req/s
  plain text, ~14.2K req/s JSON; mizu `/predict` 5 ms ~650 req/s).
* Hybrid transport: routes that need nanonext's streaming handler
  (asynchronous handlers and `stream = TRUE` routes) are registered as
  per-route streaming handlers, while synchronous routes keep the regular
  HTTP/1.1 keep-alive handler and the C++ synchronous fast path - even when
  the application uses an async executor or mixes sync/async routes.
  Synchronous routes in async applications no longer lose keep-alive or the
  fast path; `serve()` generates matching per-location nginx configuration
  (HTTP/1.0 + `Connection: close` and no buffering only for streaming
  routes, upstream keepalive pool for everything else). In the production
  container with the mizu executor, sync routes through nginx improved from
  ~7.2K to ~21.2K req/s (plain text) and from ~5.6K to ~13.8K req/s (JSON).
  Regex-template streaming routes are covered by their static path prefix;
  catch-all patterns fall back to whole-application streaming.
* Internal simplification: the complex in-place pooled request header reuse
  was removed in favour of the direct header parser (fewer copy-on-write
  subtleties for ~3% throughput), and C++ temporary objects in the fast
  dispatch are scoped before R evaluations so R error longjmps cannot leak
  them.
* Deferred event-loop handlers: `Application$add_route(..., defer = TRUE)`
  runs a handler on the server's event loop and resolves the returned promise
  without occupying a `mirai`/`mizu` worker - designed for non-blocking
  outbound HTTP with `nanonext::ncurl_aio()` (composed with
  `promises::then()`). Deferred handlers receive dedicated per-request
  `Request`/`Response` objects, use nanonext's streaming transport via the
  hybrid router (nginx location generated automatically), and finalize
  through `Application$finalize_deferred()` (response middleware, errors,
  rejection handling, pooled object release). They cannot be combined with
  `async = TRUE` or `stream = TRUE`.
* Parent-to-workers message bus for `serve()`: `Application$on_message(fun)`
  registers callbacks executed on every worker's event loop;
  `CiroServe$broadcast(message)` sends arbitrary messages (cache invalidation,
  reload signals) and `CiroServe$update_shared(name, object)` hot-reloads a
  shared object in all worker processes (object is `mori::share()`d and kept
  alive by the handle). Implemented with a nanonext IPC pub/sub socket
  subscribed by workers before the backend starts; available on handles
  returned by `serve_background()`.
* Performance: runtime asserts and expanded tracebacks are opt-in
  (`options(Ciro.runtime.asserts = TRUE)` /
  `options(Ciro.runtime.traceback = TRUE)`); the request object is pooled in
  the default backend; log context building is skipped when the level is
  disabled. The worker task expression is parsed without source references
  (the srcref attributes added ~3 MB to every dispatch payload).
