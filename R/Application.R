#' @title Creates application - Ciro usage starts from here
#'
#' @description
#' Creates Application object.
#' Application provides an interface for building high-performance
#' REST API by registering R functions as handlers http requests.
#' @details
#' There are several advanced options to control how HTTP headers are
#' processed:
#' - `options("Ciro.headers.server")` controls response `"Server"` header
#' - `options("Ciro.headers.split")` controls which header values
#' split by comma during parsing. See
#' [https://en.wikipedia.org/wiki/List_of_HTTP_header_fields](),
#' [https://stackoverflow.com/a/29550711/3048453]()
#'
#' There is also an option to switch-off runtime types validation in
#' the Request/Response handlers. This might provide some performance gains,
#' but ultimately leads to less robust applications. Use at your own risk!
#' See `options("Ciro.runtime.asserts")`
#' @export
#'
#' @seealso [HTTPError] [Middleware]
#'          [Request] [Response]
#'
#' @examples
#' # init logger
#' app_logger = Logger$new()
#' # set log level for the middleware
#' app_logger$set_log_level("debug")
#' # set logger name
#' app_logger$set_name("MW Logger")
#' # init middleware to logging
#' mw = Middleware$new(
#'   process_request = function(rq, rs) {
#'     app_logger$info(sprintf("Incomming request (id %s): %s", rq$id, rq$path))
#'   },
#'   process_response = function(rq, rs) {
#'     app_logger$info(sprintf("Outgoing response (id %s): %s", rq$id, rs$status))
#'   },
#'   id = "awesome-app-logger"
#' )
#'
#' # init application
#' app = Application$new(middleware = list(mw))
#'
#' # set internal log level
#' app$logger$set_log_level("error")
#'
#' # define simply request handler
#' status_handler = function(rq, rs) {
#'   rs$set_body("OK")
#'   rs$set_content_type("text/plain")
#'   rs$set_status_code(200L)
#' }
#' # add route
#' app$add_get("/status", status_handler, "exact")
#'
#' # add static file handler
#' desc_file = system.file("DESCRIPTION", package = "Ciro")
#' # add route
#' app$add_static("/desc", desc_file, "text/plain")
#'
#' # define say message handler
#' say_handler = function(rq, rs) {
#'   who = rq$parameters_path[["user"]]
#'   msg = rq$parameters_query[["message"]]
#'   if (is.null(msg)) msg = "Hello"
#'   rs$set_body(paste(who, "say", dQuote(msg)))
#'   rs$set_content_type("text/plain")
#'   rs$set_status_code(200L)
#' }
#' # add route
#' app$add_get("/say/{user}", say_handler, "regex")
#'
#' # print application info
#' app
#'
#' # test app
#' # simulate requests
#' not_found_rq = Request$new(path = "/no")
#' status_rq = Request$new(path = "/status")
#' desc_rq = Request$new(path = "/desc")
#' say_rq = Request$new(path = "/say/anonym", parameters_query = list("message" = "Hola"))
#' # process prepared requests
#' app$process_request(not_found_rq)
#' app$process_request(status_rq)
#' app$process_request(desc_rq)
#' app$process_request(say_rq)
#'
#' # run app
#' \donttest{
#' if (interactive()) {
#'   app$run(port = 8080)
#' }
#' }
#'
Application = R6::R6Class(
  classname = "Application",
  public = list(
    #' @field logger Logger object which records events during request processing.
    #'   Alternatively user can use loggers from lgr package as a drop-in
    #'   replacement - `Logger` methods and loggers created by `lgr` share
    #'   function signatures.
    logger = NULL,

    #' @field content_type Default response body content type.
    content_type = NULL,

    #' @field HTTPError Class which raises HTTP errors.
    #'   Global [HTTPError] is used by default. In theory user can replace it with
    #'   his own class (see `Ciro:::HTTPErrorFactory`). However we believe
    #'   in the majority of the cases using [HTTPError] will be enough.
    HTTPError = NULL,

    #' @field executor Execution engine used to run handlers:
    #'   `"sync"`, `"mirai"` or `"mizu"`. Set at construction. Read only.
    executor = NULL,

    #' @field shared Environment with objects registered via
    #'   `Application$share()`. Shared objects are backed by shared memory
    #'   (`mori`) and are available inside asynchronous handlers through
    #'   `request$context$shared`.
    shared = NULL,

    #' @field async_enabled `TRUE` when the application may dispatch handlers
    #'   to background workers (async executor or at least one route with
    #'   `async = TRUE`). Read only.
    async_enabled = NULL,

    #' @field stream_enabled `TRUE` when at least one route was registered
    #'   with `stream = TRUE` (chunked streaming responses). Read only.
    stream_enabled = NULL,

    #' @description
    #' Creates Application object.
    #' @param middleware List of [Middleware] objects.
    #' @param content_type Default response body content (media) type. `"text/plain"` by default.
    #' @param executor Execution engine used to run handlers:
    #'   * `"sync"` - handlers run on the server (main) thread. Fast for trivial
    #'     handlers but blocks other requests. Default for backward compatibility.
    #'   * `"mirai"` - handlers run in background `mirai` daemons (separate
    #'     processes, no `fork()`). Recommended default for production: scales
    #'     from local daemons to remote machines/Kubernetes without code changes.
    #'   * `"mizu"` - handlers run in a local `mizu` pool on shared memory
    #'     (lock-free queue, sub-microsecond dispatch). Fastest option on a
    #'     single machine; also supports Python workers (`mizu_py_launcher`).
    #'
    #'   The executor can be overridden per-route with the `async` argument of
    #'   `Application$add_route()` and friends.
    #' @param n_workers Number of background workers started when the executor
    #'   is `"mirai"` or `"mizu"`. Can be adjusted later with
    #'   `Application$start_workers()`. Ignored when `executor = "sync"`.
    #' @param max_in_flight Maximum number of concurrent asynchronous/deferred
    #'   requests in flight. When reached, new asynchronous/deferred requests
    #'   fail fast with `503 Service Unavailable` and a `Retry-After: 1` header
    #'   instead of queueing without bound. `NULL` (default) disables the cap.
    #'   Synchronous and streaming routes are not affected.
    #' @param timeout Default timeout in seconds for asynchronous and deferred
    #'   handlers (`NULL` disables it). When a task or deferred promise exceeds
    #'   the timeout the request is finalized with `504 Gateway Timeout`; late
    #'   results are ignored. Individual routes can override this with
    #'   `Application$add_route(timeout = ...)`. For deferred handlers the
    #'   timeout in milliseconds is also available as
    #'   `request$context$timeout_ms` so it can be passed to
    #'   `nanonext::ncurl_aio(..., timeout = ...)`.
    #' @param max_body Maximum accepted request body size in bytes. Larger
    #'   requests are rejected with `413 Payload Too Large` before parsing.
    #'   Default `1048576L` (1 MiB); `NULL` disables the limit.
    #' @param max_streams Maximum number of concurrent streaming responses
    #'   (`stream = TRUE`). Additional stream requests are rejected with
    #'   `503 Service Unavailable` and `Retry-After: 1`. `NULL` (default)
    #'   disables the limit.
    #' @param max_headers Maximum number of HTTP request header fields accepted
    #'   by the HTTP backend. Requests exceeding it are rejected with
    #'   `431 Request Header Fields Too Large` before parsing. Default `100L`;
    #'   `NULL` disables the check.
    #' @param max_header_bytes Maximum total bytes of HTTP request header names
    #'   and values accepted by the HTTP backend (`431` when exceeded). Default
    #'   `16384L` (16 KiB); `NULL` disables the check.
    #' @param max_query_params Maximum number of query parameters accepted.
    #'   Exceeding requests are rejected with `414 URI Too Long` before parsing
    #'   query values. Default `256L`; `NULL` disables the check.
    #' @param max_query_bytes Maximum size in bytes of the query string (the part
    #'   after `?`). Larger query strings are rejected with `414 URI Too Long`.
    #'   Default `8192L` (8 KiB); `NULL` disables the check.
    #' @param max_multipart_parts Maximum number of parts accepted in a
    #'   `multipart/form-data` request body. Default `128L`; `NULL` disables the
    #'   check. Form-urlencoded bodies use `max_query_params` as their field
    #'   count limit.
    #' @param max_multipart_header_bytes Maximum size in bytes of the MIME
    #'   headers of each multipart part. Default `8192L` (8 KiB); `NULL`
    #'   disables the check.
    #' @param request_id Logical; opt in to `X-Request-Id` propagation. When
    #'   `TRUE`, an inbound `X-Request-Id` request header is accepted as
    #'   `request$id` if it is a valid token (1-128 visible ASCII characters from
    #'   `[A-Za-z0-9._:/+=-]`, starting with an alphanumeric), otherwise a new
    #'   id is generated; the final response includes `X-Request-Id`. The id is
    #'   also propagated to asynchronous, deferred and batch worker requests and
    #'   to coordinator task/deferred requests. Default `FALSE` disables header
    #'   parsing and response header emission.
    #' @param ... Not used at the moment.
    initialize = function(middleware = list(EncodeDecodeMiddleware$new()), content_type = "text/plain",
                          executor = c("sync", "mirai", "mizu"), n_workers = 1L,
                          max_in_flight = NULL, timeout = NULL,
                          max_body = 1048576, max_streams = NULL,
                          max_headers = 100L, max_header_bytes = 16384L,
                          max_query_params = 256L, max_query_bytes = 8192L,
                          max_multipart_parts = 128L,
                          max_multipart_header_bytes = 8192L,
                          request_id = FALSE, ...) {
      default_mw = missing(middleware)
      private$routes = new.env(parent = emptyenv())
      private$route_ptrs = new.env(parent = emptyenv())
      private$route_table = .new_route_table()
      private$batch_states = new.env(parent = emptyenv())
      private$guards = new.env(parent = emptyenv())
      private$attached_plugins = character(0)
      private$plugin_worker_setups = list()
      private$plugin_start_hooks = list()
      private$plugin_shutdown_hooks = list()
      private$plugin_seq = 0L
      private$coordinator_worker_plugin_states = NULL
      private$has_lazy_body = FALSE
      private$lazy_body_methods = new.env(parent = emptyenv())
      private$max_in_flight = checkmate::assert_int(max_in_flight, lower = 1L, null.ok = TRUE)
      checkmate::assert_number(timeout, lower = 0, finite = TRUE, null.ok = TRUE)
      checkmate::assert_number(max_body, lower = 0, finite = TRUE, null.ok = TRUE)
      checkmate::assert_int(max_streams, lower = 1L, null.ok = TRUE)
      private$timeout = timeout
      private$max_body = max_body
      private$max_streams = max_streams
      private$max_headers = checkmate::assert_int(max_headers, lower = 0L, null.ok = TRUE)
      private$max_header_bytes = checkmate::assert_int(max_header_bytes, lower = 0L, null.ok = TRUE)
      private$max_query_params = checkmate::assert_int(max_query_params, lower = 0L, null.ok = TRUE)
      private$max_query_bytes = checkmate::assert_int(max_query_bytes, lower = 0L, null.ok = TRUE)
      private$max_multipart_parts = checkmate::assert_int(max_multipart_parts, lower = 0L, null.ok = TRUE)
      private$max_multipart_header_bytes = checkmate::assert_int(max_multipart_header_bytes, lower = 0L, null.ok = TRUE)
      private$request_id_enabled = checkmate::assert_flag(request_id)
      private$metrics_env = new.env(parent = emptyenv())
      m = private$metrics_env
      m$in_flight = 0L
      m$queue_depth = 0L
      m$rejected_503 = 0L
      m$timeouts_504 = 0L
      m$status_4xx = 0L
      m$status_5xx = 0L

      self$executor = match.arg(executor)
      private$default_workers = checkmate::assert_int(n_workers, lower = 1L)
      private$exec_state = new.env(parent = emptyenv())
      private$exec_state$mizu_pool = NULL
      private$exec_state$mirai_ready = FALSE
      private$exec_state$daemons_prepared = FALSE
      private$exec_state$mirai_generation = 0L
      private$exec_state$mirai_last_check = NA_real_
      private$exec_state$mizu_generation = 0L
      private$exec_state$mizu_last_check = NA_real_
      private$worker_id = uuid::UUIDgenerate()
      private$worker_ctx_version = 0L
      private$async_request_pool = list()
      private$async_response_pool = list()
      private$stream_routes = list()
      private$bus_callbacks = list()
      private$bus_socket = NULL

      self$async_enabled = !identical(self$executor, "sync")
      self$stream_enabled = FALSE
      self$logger = Logger$new("info", name = "Application")
      self$content_type = content_type
      self$HTTPError = HTTPError
      self$shared = new.env(parent = emptyenv())

      private$response = Response$new(content_type = self$content_type)
      private$pooled_request = Request$new()


      checkmate::assert_list(middleware, types = "Middleware", unique = TRUE)
      private$middleware = list()
      private$mw_ids = character(0)
      private$mw_request_funs = list()
      private$mw_response_funs = list()

      for (mw in middleware) {
        self$append_middleware(mw)
      }
      private$default_mw = default_mw

      return(invisible(self))
    },

    #' @description
    #' Adds endpoint and register user-supplied R function as a handler.
    #' @param path Endpoint path.
    #' @param method HTTP method. Allowed methods at the moment:
    #'   `GET`, `HEAD`, `POST`, `PUT`, `DELETE`, `OPTIONS`, `PATCH`.
    #' @param handler User function to handle requests. It **must** take two arguments:
    #'   first is `request` ([Request]) and second is `response` ([Response]).\cr
    #'   The goal of the user function is to **modify** `response` or throw
    #'   exception (call [raise()] or [stop()]).\cr
    #'   Both `response` and `request` objects modified in-place and internally
    #'   passed further to Ciro execution pipeline.
    #' @param match Defines how route will be processed. Allowed values:
    #'   * `exact` - match route as is. Returns 404 if route is not matched.
    #'   * `partial` - match route as prefix. Returns 404 if prefix are not matched.
    #'   * `regex` - match route as template. Returns 404 if template pattern not matched.
    #' @param async Whether the handler runs asynchronously in a background
    #'   worker (`mirai` daemon or `mizu` pool). `NULL` (default) inherits the
    #'   application `executor` (`"sync"`/`"mirai"`/`"mizu"`). `TRUE` forces
    #'   asynchronous execution (using the `"mirai"` executor when the
    #'   application executor is `"sync"`); `FALSE` forces synchronous
    #'   execution on the server thread. Asynchronous handlers must not rely
    #'   on the response object they receive - instead they can either
    #'   mutate the `response` passed to them (it is sent to the worker and
    #'   returned once done) or return a new [Response] object.
    #'
    #'   Hybrid applications: routes with `async = FALSE` are served through
    #'   nanonext's regular HTTP/1.1 handler (keep-alive) even when the
    #'   application has asynchronous routes or an async executor. Only
    #'   asynchronous routes use the streaming handler (chunked responses,
    #'   connection closed after the response), so lightweight endpoints keep
    #'   full synchronous throughput. See [BackendNanonext] for matching
    #'   details for `partial`/`regex` routes.
    #' @param stream Whether the route can send chunked streaming responses
    #'   (Server-Sent Events, NDJSON, etc.). The handler marks a streaming
    #'   response with `response$set_stream(producer)` (see
    #'   [Response]`$set_stream()` and [Stream]). Streaming routes always run
    #'   synchronously in the server process (they are never dispatched to
    #'   background workers and cannot be combined with `async = TRUE`). They
    #'   are served through nanonext's streaming handler while other
    #'   synchronous routes keep the regular keep-alive handler (unless a
    #'   streaming route pattern requires a catch-all streaming handler).
    #' @param defer Whether the handler returns a promise to be resolved on the
    #'   server's event loop without occupying a background worker - useful
    #'   for non-blocking outbound HTTP calls with `nanonext::ncurl_aio()`
    #'   (composed with `promises::then()`). The handler runs synchronously in
    #'   the server process and receives per-request `Request`/`Response`
    #'   objects; the promise should update that response (or resolve to a
    #'   new [Response] object). Deferred routes use nanonext's streaming
    #'   handler (chunked response, connection close) and cannot be combined
    #'   with `async = TRUE` or `stream = TRUE`.
    #' @param timeout Timeout in seconds for asynchronous or deferred handlers.
    #'   `NULL` (default) uses the application `timeout`. When exceeded the
    #'   request is answered with `504 Gateway Timeout`. Ignored for
    #'   synchronous and streaming routes.
    #' @param parse_body Whether the default request body decoding (for example
    #'   JSON parsing) runs in the coordinator before dispatch. Set
    #'   `parse_body = FALSE` on an `async = TRUE` route to pass the raw body
    #'   to the worker and decode it there with the default content handlers,
    #'   keeping JSON parsing off the coordinator event loop. Only supported
    #'   for asynchronous routes; request middlewares see the raw body for
    #'   such routes. Default `TRUE`, except on routes with `batch` where it
    #'   defaults to `FALSE` unless explicitly set to `TRUE`.
    #' @param batch Optional micro-batching configuration for asynchronous
    #'   routes: `list(max_size = 32L, max_wait_ms = 5L, content_type = NULL)`.
    #'   Requests for the route are collected in the coordinator until
    #'   `max_size` requests are queued or `max_wait_ms` elapses since the
    #'   first queued request, then sent as one background task. The handler
    #'   then receives `function(.reqs, .ctx)`: `.reqs` is the ordered list of
    #'   request bodies and `.ctx` is `list(shared, worker, content_type)`.
    #'   It must return a list/vector of the same length; each element is
    #'   answered separately (plain value with the route/app content type, a
    #'   [Response]/[HTTPError] for a custom status, or an error condition for
    #'   a per-element 500). All `max_size`, `max_wait_ms` are validated at
    #'   registration; batching cannot be combined with `stream`, `defer` or
    #'   synchronous routes. Each HTTP request counts toward `max_in_flight`
    #'   and its timeout; `parse_body = FALSE` is recommended for JSON batches
    #'   so bodies are decoded in the worker. Default `NULL`.
    #' @param guards Optional guard(s) for the route: a registered guard name
    #'   (see `Application$guard()`), a function `function(.req, .res)` that
    #'   returns `TRUE`/`FALSE` (returning `FALSE` stops the request), or a
    #'   list mixing both. On asynchronous, deferred and batch routes guards
    #'   run in the coordinator before dispatching/queueing work; on sync and
    #'   streaming routes they run inline before the handler. `NULL` (default)
    #'   adds no guard and leaves the C++ fast path untouched.
    #' @param ... Not used.
    add_route = function(path, method, handler, match = c("exact", "partial", "regex"),
                         async = NULL, stream = FALSE, defer = FALSE,
                         timeout = NULL, parse_body = TRUE, batch = NULL,
                         guards = NULL, ...) {
      parse_body_missing = missing(parse_body)
      checkmate::assert_string(path, min.chars = 1L, pattern = "^/")
      checkmate::assert_choice(method, private$supported_methods)
      checkmate::assert_function(handler, nargs = 2L)
      checkmate::assert_flag(async, null.ok = TRUE)
      checkmate::assert_flag(stream)
      checkmate::assert_flag(defer)
      checkmate::assert_number(timeout, lower = 0, finite = TRUE, null.ok = TRUE)
      checkmate::assert_flag(parse_body)
      if (!is.null(batch) && parse_body_missing) {
        parse_body = FALSE
      }
      if (!is.null(batch) && (isTRUE(stream) || isTRUE(defer))) {
        stop("batch is only supported for asynchronous routes (async = TRUE)")
      }
      if (isTRUE(stream) && isTRUE(async)) {
        stop("streaming handlers cannot run asynchronously: use stream = TRUE with async = FALSE or omit async")
      }
      if (isTRUE(defer) && (isTRUE(stream) || isTRUE(async))) {
        stop("deferred handlers cannot be combined with stream = TRUE or async = TRUE")
      }
      match = match.arg(match)
      resolved_guards = private$resolve_guards(guards)
      is_async = if (is.null(async)) !identical(self$executor, "sync") else isTRUE(async)
      batch_spec = NULL
      if (!is.null(batch)) {
        if (!is_async || isTRUE(stream) || isTRUE(defer)) {
          stop("batch is only supported for asynchronous routes (async = TRUE)")
        }
        batch_spec = .batch_parse_config(batch, self$content_type)
      }

      # Validate route mode before mutating router or table state
      if ((isTRUE(stream) || isTRUE(defer)) && !isTRUE(parse_body)) {
        stop("parse_body = FALSE is only supported for asynchronous routes (async = TRUE)")
      }
      if (!isTRUE(parse_body) && !isTRUE(stream) && !isTRUE(defer) && !is_async) {
        stop("parse_body = FALSE is only supported for asynchronous routes (async = TRUE)")
      }

      route_kind = NULL
      is_lazy_body = FALSE
      if (isTRUE(stream)) {
        self$stream_enabled = TRUE
        handler = compiler::cmpfun(handler)
        if (length(resolved_guards) > 0L) {
          handler = private$wrap_guards(handler, resolved_guards)
        }
        route_kind = "stream"
      } else if (isTRUE(defer)) {
        handler = compiler::cmpfun(handler)
        route_kind = "defer"
      } else {
        if (!isTRUE(parse_body)) {
          is_lazy_body = TRUE
        }
        handler = compiler::cmpfun(handler)
        if (is_async) {
          # keep the serialized handler payload small when the closure
          # captures its factory environment (which may contain the app)
          handler = .prune_handler_env(handler)
        } else if (length(resolved_guards) > 0L) {
          handler = private$wrap_guards(handler, resolved_guards)
        }
        if (is_async) {
          route_kind = "async"
        }
        if (isTRUE(async)) {
          self$async_enabled = TRUE
        }
      }

      # Add router if not exists, then register in the SoA route table
      router = private$routes[[method]]
      if (is.null(router)) {
        router = PathRouter$new()
        private$routes[[method]] = router
      }
      table = private$route_table
      id = table$n + 1L
      router$add_path(path, match, id)
      private$route_ptrs[[method]] = router$get_ptr()
      is_async_route = if (isTRUE(stream) || isTRUE(defer)) FALSE else is_async
      .route_table_add(
        table,
        handler = handler,
        async = is_async_route,
        defer = isTRUE(defer),
        stream = isTRUE(stream),
        parse_body = isTRUE(parse_body),
        timeout = timeout,
        batch = batch_spec,
        guards = resolved_guards,
        method = method,
        path = path,
        match = match
      )
      if (is_lazy_body) {
        private$has_lazy_body = TRUE
        private$lazy_body_methods[[method]] = TRUE
      }
      if (!is.null(route_kind)) {
        private$stream_routes[[length(private$stream_routes) + 1L]] = list(
          path = path, method = method, match = match, kind = route_kind
        )
      }
      return(invisible(self))
    },
    #' @description
    #' Shorthand to `Application$add_route()` with `GET` method.
    #' @param path Endpoint path.
    #' @param handler User function to handle requests. It **must** take two arguments:
    #'   first is `request` ([Request]) and second is `response` ([Response]).\cr
    #'   The goal of the user function is to **modify** `response` or throw
    #'   exception (call [raise()] or [stop()]).\cr
    #'   Both `response` and `request` objects modified in-place and internally
    #'   passed further to Ciro execution pipeline.
    #' @param match Defines how route will be processed. Allowed values:
    #'   * `exact` - match route as is. Returns 404 if route is not matched.
    #'   * `partial` - match route as prefix. Returns 404 if prefix are not matched.
    #'   * `regex` - match route as template. Returns 404 if template pattern not matched.
    #' @param ... Passed to `Application$add_route()` (for example
    #'   `async = TRUE` or `stream = TRUE`).
    #' @param add_head Adds HEAD method.
    add_get = function(path, handler, match = c("exact", "partial", "regex"), ..., add_head = TRUE) {
      if (isTRUE(add_head)) {
        self$add_route(path, "HEAD", handler, match, ...)
      }
      self$add_route(path, "GET", handler, match, ...)
      return(invisible(self))
    },
    #' @description
    #' Shorthand to `Application$add_route()` with `POST` method.
    #' @param path Endpoint path.
    #' @param handler User function to handle requests. It **must** take two arguments:
    #'   first is `request` ([Request]) and second is `response` ([Response]).\cr
    #'   The goal of the user function is to **modify** `response` or throw
    #'   exception (call [raise()] or [stop()]).\cr
    #'   Both `response` and `request` objects modified in-place and internally
    #'   passed further to Ciro execution pipeline.
    #' @param match Defines how route will be processed. Allowed values:
    #'   * `exact` - match route as is. Returns 404 if route is not matched.
    #'   * `partial` - match route as prefix. Returns 404 if prefix are not matched.
    #'   * `regex` - match route as template. Returns 404 if template pattern not matched.
    #' @param ... Passed to `Application$add_route()` (for example
    #'   `async = TRUE` or `stream = TRUE`).
    add_post = function(path, handler, match = c("exact", "partial", "regex"), ...) {
      self$add_route(path, "POST", handler, match, ...)
      return(invisible(self))
    },
    #' @description
    #' Adds `GET` method to serve file or directory at `file_path`.
    #' @param path Endpoint path.
    #' @param file_path Path file or directory.
    #' @param content_type MIME-type for the content.\cr
    #'   If `content_type = NULL` then MIME code `content_type`  will be inferred
    #'   automatically (from file extension).\cr
    #'   If it will be impossible to guess about file type then `content_type` will
    #'   be set to `application/octet-stream`.
    #' @param ... Not used.
    add_static = function(path, file_path, content_type = NULL, ...) {
      handler = private$static_handler(url_path = path, file_path = file_path, content_type = content_type)
      self$add_route(path, "GET", handler, attr(handler, "match"), ...)
      return(invisible(self))
    },
    #' @description
    #' Adds endpoint to serve [OpenAPI](https://openapis.org/) description of
    #'   available methods.
    #' @param path path Endpoint path.
    #' @param file_path Path to the OpenAPI specification file.
    add_openapi = function(path = "/openapi.yaml", file_path = "openapi.yaml") {
      checkmate::assert_string(path, pattern = "/.*")
      file_path = path.expand(file_path)
      checkmate::assert_file_exists(file_path, extension = c("yaml", "yml", "json"))

      content_type = switch(
        tools::file_ext(file_path),
        json = "application/json",
        "text/plain"
      )

      self$add_static(path = path, file_path = file_path, content_type = content_type)
      return(invisible(self))
    },
    #' @description
    #' Adds endpoint to show [Swagger UI](https://swagger.io/open-source/swagger-ui/).
    #' @param path path Endpoint path.
    #' @param path_openapi Path to the OpenAPI specification file.
    #' @param use_cdn Use CDN to load Swagger UI libraries.
    #' @param path_swagger_assets Swagger UI asstes endpoint.
    #' @param file_path Path to Swagger UI HTML file.
    add_swagger_ui = function(path = "/swagger", path_openapi = "/openapi.yaml",
                              use_cdn = TRUE, path_swagger_assets = "/__swagger__/",
                              file_path = "swagger-ui.html") {
      # check openapi defenition is already added
      checkmate::assert_choice(path_openapi, self$endpoints$GET[names(self$endpoints$GET) == "exact"])
      checkmate::assert_string(file_path)
      checkmate::assert_string(path_swagger_assets, pattern = "^/")
      checkmate::assert_flag(use_cdn)
      file_path = path.expand(file_path)

      file_dir = dirname(file_path)
      if (!dir.exists(file_dir)) {
        dir.create(file_dir, recursive = TRUE)
      }

      html = readLines(system.file("swagger", "index.html", package = packageName()))
      html = gsub("{path_openapi}", path_openapi, html, fixed = TRUE)

      if (use_cdn) {
        cdn_url = "https://cdn.jsdelivr.net/npm/swagger-ui-dist@latest"
        html = gsub("{path_swagger_assets}", cdn_url, html, fixed = TRUE)
      } else {
        path_swagger_assets = sub("/$", "", path_swagger_assets)
        html = gsub("{path_swagger_assets}", path_swagger_assets, html, fixed = TRUE)
        self$add_static(path_swagger_assets, system.file("swagger", package = packageName()))
      }
      writeLines(html, file_path)
      self$add_static(path, file_path, "text/html")
      return(invisible(self))
    },
    #' @description
    #' Appends middleware to handlers pipeline.
    #' @param mw [Middleware] object.
    append_middleware = function(mw) {
      checkmate::assert_r6(mw, classes = "Middleware")
      private$middleware = append(private$middleware, mw)
      private$mw_ids = c(private$mw_ids, mw$id)
      private$mw_request_funs = c(private$mw_request_funs, list(mw$process_request))
      private$mw_response_funs = c(private$mw_response_funs, list(mw$process_response))
      private$default_mw = FALSE
      return(invisible(self))
    },
    #' @description
    #' Registers a reusable route guard. A guard is a function
    #' `function(.req, .res)` that runs before the handler and returns `TRUE`
    #' to continue or `FALSE` to stop the request (typically after setting an
    #' error status/body on `.res`); it may also throw via `stop()` or
    #' `raise(HTTPError$...)`. Guards are resolved when routes are registered
    #' (`add_route(..., guards = ...)`) so unknown names fail early and routes
    #' without guards keep the C++ fast path unchanged.
    #' @param name Unique guard name.
    #' @param fun Guard function `function(.req, .res)`.
    #' @return `self` invisibly.
    guard = function(name, fun) {
      checkmate::assert_string(name, min.chars = 1L)
      checkmate::assert_function(fun, nargs = 2L)
      private$guards[[name]] = fun
      return(invisible(self))
    },
    #' @description
    #' Attaches a small composable plugin. A plugin is a list (or R6 object /
    #' environment) with an `install(app)` function and optional lifecycle
    #' fields: `name` (string, avoids attaching twice), `worker_setup`
    #' (zero-argument function returning per-worker plugin state),
    #' `on_worker_start`/`on_shutdown` (functions taking zero or one argument,
    #' receiving the plugin state when `worker_setup` is present, otherwise
    #' the application worker state) and `on_message` (broadcast callback).
    #' Plugin worker state is exposed to handlers as
    #' `request$context$plugins[[name]]` (and `.ctx$plugins[[name]]` in batch
    #' handlers); plugin lifecycle hooks are chained with the application's
    #' own hooks.
    #' @param plugin Plugin list/environment with `install(app)`.
    #' @return `self` invisibly.
    attach = function(plugin) {
      if (!(is.list(plugin) || is.environment(plugin))) {
        stop("plugin must be a list or environment with an install(app) function", call. = FALSE)
      }
      field = function(name) {
        tryCatch(plugin[[name]], error = function(e) NULL)
      }
      install_fun = field("install")
      if (!is.function(install_fun)) {
        stop("plugin must provide an install(app) function", call. = FALSE)
      }
      name = field("name")
      if (!is.null(name)) {
        checkmate::assert_string(name, min.chars = 1L)
        if (name %in% private$attached_plugins) {
          warning(sprintf("plugin '%s' is already attached", name), call. = FALSE)
          return(invisible(self))
        }
      }
      worker_setup_fun = field("worker_setup")
      start_fun = field("on_worker_start")
      shutdown_fun = field("on_shutdown")
      message_fun = field("on_message")
      if (!is.null(worker_setup_fun)) {
        checkmate::assert_function(worker_setup_fun, nargs = 0L)
      }
      validate_hook = function(f, label) {
        if (is.null(f)) return(invisible(NULL))
        checkmate::assert_function(f)
        if (length(formals(f)) > 1L) {
          stop(sprintf("%s callback must take zero or one argument", label), call. = FALSE)
        }
        invisible(NULL)
      }
      validate_hook(start_fun, "on_worker_start")
      validate_hook(shutdown_fun, "on_shutdown")
      if (!is.null(message_fun)) {
        checkmate::assert_function(message_fun, nargs = 1L)
      }
      private$plugin_seq = private$plugin_seq + 1L
      label = if (!is.null(name)) name else sprintf("plugin%d", private$plugin_seq)
      install_fun(self)
      if (!is.null(name)) {
        private$attached_plugins = c(private$attached_plugins, name)
      }
      if (!is.null(worker_setup_fun)) {
        private$plugin_worker_setups[[label]] = worker_setup_fun
      }
      if (!is.null(start_fun)) {
        private$plugin_start_hooks[[length(private$plugin_start_hooks) + 1L]] =
          list(name = label, fun = start_fun)
      }
      if (!is.null(shutdown_fun)) {
        private$plugin_shutdown_hooks[[length(private$plugin_shutdown_hooks) + 1L]] =
          list(name = label, fun = shutdown_fun)
      }
      if (!is.null(message_fun)) {
        self$on_message(message_fun)
      }
      if (!is.null(worker_setup_fun) || !is.null(start_fun) || !is.null(shutdown_fun)) {
        private$refresh_worker_lifecycle()
      }
      return(invisible(self))
    },
    #' @description
    #' Mounts a [Router] group into the application. All routes (including
    #' nested routers) are flattened at mount time into plain `add_route()`
    #' calls with joined prefixes, concatenated guards and inherited defaults
    #' (`async`, `timeout`, `parse_body`, `batch`, `match`). Unknown guard
    #' names fail at mount time.
    #' @param router A [Router] object.
    #' @return `self` invisibly.
    mount = function(router) {
      checkmate::assert_r6(router, classes = "Router")
      specs = .router_flatten(router)
      for (spec in specs) {
        args = c(
          list(path = spec$path, method = spec$method, handler = spec$handler),
          spec$options
        )
        do.call(self$add_route, args)
      }
      return(invisible(self))
    },
    #' @description
    #' Registers a callback invoked in every [serve()] worker process when the
    #' parent calls `CiroServe$broadcast(message)`. Useful for cache
    #' invalidation or hot-reload side effects shared by all worker
    #' processes. Callbacks are serialized with the application, receive the
    #' broadcast message as their single argument and run on the worker's
    #' event loop.
    #' @param fun Function taking one argument (the broadcast message).
    #' @return `self` invisibly.
    on_message = function(fun) {
      checkmate::assert_function(fun, nargs = 1L)
      private$bus_callbacks = c(private$bus_callbacks, list(fun))
      return(invisible(self))
    },
    #' @description
    #' Registers the worker-local setup callback. It runs once per worker
    #' process (each `serve()` worker, each `mirai` daemon, each `mizu` worker
    #' process, and the process running the server event loop) before the
    #' first request or task is handled in that process. The returned object
    #' (typically an environment containing per-worker resources such as a DBI
    #' connection pool or a model cache) is kept by reference in a persistent
    #' worker context and exposed to handlers as `request$context$worker`.
    #' Use `Application$share()` for read-only objects shared across workers
    #' and `worker_setup()` for resources that must be separate per worker.
    #' @param fun Zero-argument function returning the worker-local state.
    #' @return `self` invisibly.
    worker_setup = function(fun) {
      checkmate::assert_function(fun, nargs = 0L)
      private$worker_setup_fun = fun
      private$refresh_worker_lifecycle()
      return(invisible(self))
    },
    #' @description
    #' Registers a callback run once per worker process after `worker_setup()`
    #' and before the first request or task in that process (for example to
    #' warm caches or validate connections). The function may take zero
    #' arguments or a single argument receiving the worker state returned by
    #' `worker_setup()`.
    #' @param fun Function taking zero or one argument (`state`).
    #' @return `self` invisibly.
    on_worker_start = function(fun) {
      checkmate::assert_function(fun)
      if (length(formals(fun)) > 1L) {
        stop("on_worker_start callback must take zero or one argument (worker state)")
      }
      private$worker_start_hooks = c(private$worker_start_hooks, list(fun))
      private$refresh_worker_lifecycle()
      return(invisible(self))
    },
    #' @description
    #' Registers a callback run when a worker process shuts down. In `serve()`
    #' workers and the server event-loop process it runs explicitly during
    #' graceful shutdown; in `mirai` daemons and `mizu` workers it runs as a
    #' best-effort `onexit` finalizer when the process exits. The function may
    #' take zero arguments or a single argument receiving the worker state
    #' returned by `worker_setup()`.
    #' @param fun Function taking zero or one argument (`state`).
    #' @return `self` invisibly.
    on_shutdown = function(fun) {
      checkmate::assert_function(fun)
      if (length(formals(fun)) > 1L) {
        stop("on_shutdown callback must take zero or one argument (worker state)")
      }
      private$worker_shutdown_hooks = c(private$worker_shutdown_hooks, list(fun))
      private$refresh_worker_lifecycle()
      return(invisible(self))
    },
    #' @description
    #' Process incoming request and generate [Response] object.
    #'
    #' When the matched handler is asynchronous (see `executor` / `async`
    #' arguments) the method returns a `CiroTask` object immediately,
    #' without blocking. Resolve it with `Application$process_task()` -
    #' the `BackendNanonext` server does this automatically while keeping
    #' the event loop running so that other requests are served concurrently.
    #' @param request [Request] object.\cr
    #'   Useful for tests your handlers before deploy application.
    #' @return [Response] object for synchronous handlers, a `CiroTask` object
    #'   for asynchronous handlers, or a `CiroDeferred` object for deferred
    #'   handlers (promises resolved on the event loop).
    process_request = function(request = NULL) {
      # when the input request is `private$pooled_request` the request id needs to
      # be regenerated manually
      if (is.null(request)) {
        request = private$pooled_request
        request$set_id()
        on.exit(private$pooled_request$reset())
      }
      rid_enabled = isTRUE(private$request_id_enabled)
      if (rid_enabled) {
        private$prepare_request_id(request)
      }

      if (isTRUE(private$has_lazy_body) &&
          !is.null(private$lazy_body_methods[[request$method]]) &&
          !isTRUE(request$context$.ciro_lazy_decode)) {
        router = private$routes[[request$method]]
        if (!is.null(router) && router$size() > 0L) {
          lazy_id = router$match_path(request$path)
          if (!is.null(lazy_id) && length(lazy_id) == 1L && !is.na(lazy_id)) {
            lazy_id_int = as.integer(lazy_id)
            if (identical(private$route_table$parse_body[[lazy_id_int]], FALSE)) {
              request$context$.ciro_lazy_decode = TRUE
            }
          }
        }
      }
      if (isTRUE(private$worker_lifecycle_enabled)) {
        need_worker = !exists("worker", envir = request$context, inherits = FALSE)
        need_plugins = !exists("plugins", envir = request$context, inherits = FALSE)
        if (need_worker || need_plugins) {
          worker_state = private$ensure_coordinator_worker_state()
          if (!is.null(worker_state) && need_worker) {
            request$context$worker = worker_state
          }
          plugin_states = private$coordinator_worker_plugin_states
          if (!is.null(plugin_states) && need_plugins) {
            request$context$plugins = plugin_states
          }
        }
      }

      response = private$response
      # ultra-fast synchronous dispatch: default EncodeDecode middleware,
      # quiet logging, no expanded traceback, sync-only application - all
      # common work happens in a single C++ call
      if (private$default_mw) {
        code = tryCatch(
          cpp_sync_dispatch(request, response, self, private, private$shared_list),
          error = function(e) {
            private$apply_error(e, request, response)
            -1L
          }
        )
        if (!is.null(code) && code == 4L) {
          private$rebuild_route_ptrs()
          code = tryCatch(
            cpp_sync_dispatch(request, response, self, private, private$shared_list),
            error = function(e) {
              private$apply_error(e, request, response)
              -1L
            }
          )
        }
        if (!is.null(code) && code != 4L && code != 6L && code != 7L) {
          if (code == 2L || code == 3L) {
            private$apply_error(private$miss_error(request), request, response)
          }
          if (code == -1L || code == 1L || code == 2L || code == 3L) {
            private$run_default_response_middleware(request, response)
          }
          if (rid_enabled) {
            response = private$apply_request_id(request, response)
          }
          return(private$maybe_detach_response(response))
        }
      }

      if (length(private$shared_list) > 0L && is.null(request$context$shared)) {
        request$context$shared = private$shared_list
      }

      server_header = getOption("Ciro.headers.server")
      if (is.null(server_header)) {
        server_header = ""
      }
      cpp_reset_response(response, self$content_type, server_header)

      logger = self$logger
      level = logger$level_value
      if (is.null(level)) {
        log_debug = logger$enabled("debug")
        log_trace = logger$enabled("trace")
      } else {
        all_levels = is.na(level)
        log_debug = all_levels || level >= 500
        log_trace = all_levels || level >= 600
      }
      expanded = isTRUE(getOption("Ciro.runtime.traceback", FALSE))

      # fast path for the default EncodeDecode middleware without logging:
      # avoids middleware loops, per-step guards and intermediate allocations
      if (private$default_mw && !expanded && !log_debug && !log_trace) {
        task = NULL
        need_handler = TRUE
        if (cpp_request_needs_middleware(request)) {
          ok = tryCatch({
            private$mw_request_funs[[1L]](request, response)
            TRUE
          }, error = function(e) {
            private$apply_error(e, request, response)
            FALSE
          })
          if (!ok) {
            need_handler = FALSE
          }
        }
        if (need_handler) {
          handler_id = cpp_route_request(private$route_ptrs, request)
          if (is.null(handler_id)) {
            # C++ router pointers do not survive serialization (app.rds in
            # serve()/background workers): rebuild and retry once
            private$rebuild_route_ptrs()
            handler_id = cpp_route_request(private$route_ptrs, request)
          }
          if (is.null(handler_id) || length(handler_id) == 0L || is.na(handler_id)) {
            private$apply_error(private$miss_error(request), request, response)
          } else if (isTRUE(private$route_table$async[[handler_id]])) {
            task = tryCatch({
              if (private$guards_pass(request, response, handler_id)) {
                private$dispatch_async(request, response, handler_id, 1L)
              } else {
                NULL
              }
            }, error = function(e) {
              private$apply_error(e, request, response)
              NULL
            })
          } else if (isTRUE(private$route_table$defer[[handler_id]])) {
            deferred = tryCatch({
              if (private$guards_pass(request, response, handler_id)) {
                private$dispatch_deferred(request, response, handler_id, 1L)
              } else {
                NULL
              }
            }, error = function(e) {
              private$apply_error(e, request, response)
              NULL
            })
            if (!is.null(deferred)) {
              if (inherits(deferred, "Response")) {
                return(private$maybe_detach_response(deferred))
              }
              return(deferred)
            }
          } else {
            ret_obj = tryCatch(
              private$route_table$handlers[[handler_id]](request, response),
              error = function(e) {
                private$apply_error(e, request, response)
                NULL
              }
            )
            if (inherits(ret_obj, "Response") && !identical(ret_obj, response)) {
              private$adopt_response(response, ret_obj)
            }
          }
        }
        if (!is.null(task)) {
          return(task)
        }
        private$run_default_response_middleware(request, response)
        if (rid_enabled) {
          response = private$apply_request_id(request, response)
        }
        return(private$maybe_detach_response(response))
      }

      mw_called = integer(0)
      task = NULL
      deferred = NULL
      mw_funs = private$mw_request_funs
      n_mw = length(mw_funs)
      mw_ids = private$mw_ids

      # one tryCatch guards the whole request phase (per-step wrappers are
      # only used when the expanded traceback option is enabled)
      tryCatch({
        # log request
        if (log_debug) {
          logger$debug(
            "",
            context = list(
              request_id = request$id,
              request = list(
                method = request$method,
                path = request$path,
                parameters_query = request$parameters_query,
                parameters_path = request$parameters_path,
                headers = request$headers
              )
            )
          )
        }

        # call middleware for the request
        need_call_handler = TRUE
        if (n_mw > 0L) {
          if (expanded) {
            for (id in seq_len(n_mw)) {
              if (log_trace) {
                logger$trace(
                  "",
                  context = list(
                    request_id = request$id,
                    middleware = mw_ids[[id]],
                    message = "call process_request middleware"
                  )
                )
              }
              mw_called = c(mw_called, id)
              mw_status = private$run_guarded(mw_funs[[id]](request, response), request, response)
              # break the chain only when the guard handled an error
              if (inherits(mw_status, "CiroGuardError")) {
                need_call_handler = FALSE
                break
              }
            }
          } else {
            for (id in seq_len(n_mw)) {
              if (log_trace) {
                logger$trace(
                  "",
                  context = list(
                    request_id = request$id,
                    middleware = mw_ids[[id]],
                    message = "call process_request middleware"
                  )
                )
              }
              mw_called = c(mw_called, id)
              mw_funs[[id]](request, response)
            }
          }
        }

        # call handler
        if (isTRUE(need_call_handler)) {
          if (expanded) {
            # as a side effect matching populates request$parameters_path (if any)
            handler_id = private$run_guarded(
              private$match_handler(request, response, log_trace),
              request, response
            )
            if (inherits(handler_id, "CiroGuardError")) {
              handler_id = NULL
            }
          } else {
            handler_id = private$match_handler(request, response, log_trace)
          }
          if (!is.null(handler_id)) {
            guards_ok = TRUE
            if (isTRUE(private$route_table$async[[handler_id]]) ||
                isTRUE(private$route_table$defer[[handler_id]])) {
              guards_ok = private$guards_pass(request, response, handler_id)
            }
            if (guards_ok) {
              if (isTRUE(private$route_table$async[[handler_id]])) {
                task = private$dispatch_async(request, response, handler_id, mw_called)
              } else if (isTRUE(private$route_table$defer[[handler_id]])) {
                deferred = private$dispatch_deferred(request, response, handler_id, mw_called)
              } else {
                FUN = private$route_table$handlers[[handler_id]]
                if (log_trace) {
                  logger$trace(
                    "",
                    context = list(
                      request_id = request$id,
                      message = sprintf("call handler '%s'", handler_id)
                    )
                  )
                }
                if (expanded) {
                  ret_obj = private$run_guarded(FUN(request, response), request, response)
                  if (inherits(ret_obj, "CiroGuardError")) {
                    ret_obj = NULL
                  }
                } else {
                  ret_obj = FUN(request, response)
                }
                if (inherits(ret_obj, "Response") && !identical(ret_obj, response)) {
                  private$adopt_response(response, ret_obj)
                }
              }
            }
          }
        }
      }, error = function(e) {
        private$apply_error(e, request, response)
      })

      if (!is.null(deferred)) {
        if (inherits(deferred, "Response")) {
          return(private$maybe_detach_response(deferred))
        }
        return(deferred)
      }
      if (!is.null(task)) {
        return(task)
      }

      # call middleware for the response
      tryCatch(
        private$run_response_phase(request, response, mw_called, log_debug, log_trace, expanded),
        error = function(e) {
          private$apply_error(e, request, response)
        }
      )
      if (rid_enabled) {
        response = private$apply_request_id(request, response)
      }
      return(private$maybe_detach_response(response))
    },
    #' @description
    #' Builds a [Request] and runs it through the in-memory request pipeline
    #' without opening sockets. Useful for fast unit tests of routes, guards,
    #' middleware and error responses.
    #' @param method HTTP method.
    #' @param path Request path (must start with `/`).
    #' @param query Named list of query parameters.
    #' @param headers Named list or vector of request headers.
    #' @param body Optional request body. Raw vectors and character strings are
    #'   passed as-is; lists/data.frames are JSON-encoded. If `body` is a list
    #'   or data frame and `content_type` is `NULL`, `content_type` defaults to
    #'   `"application/json"`; character bodies default to `"text/plain"` and
    #'   raw bodies to `"application/octet-stream"` when `content_type` is
    #'   `NULL`.
    #' @param content_type Optional request `Content-Type`.
    #' @return The result of [Application]`$process_request()`: normally a
    #'   [Response], or a task/deferred object for asynchronous routes.
    request = function(method = "GET", path = "/", query = list(),
                       headers = list(), body = NULL, content_type = NULL) {
      checkmate::assert_string(method)
      checkmate::assert_string(path, pattern = "^/")
      method = toupper(method)
      if (!method %in% c("GET", "HEAD", "POST", "PUT", "DELETE",
                         "CONNECT", "OPTIONS", "TRACE", "PATCH")) {
        stop("unsupported HTTP method: ", method, call. = FALSE)
      }
      if (is.null(query)) query = list()
      if (!is.list(query)) query = as.list(query)
      if (is.null(headers)) headers = list()
      if (!is.list(headers)) headers = as.list(headers)
      if (!is.null(content_type)) checkmate::assert_string(content_type)

      if (!is.null(body) && (is.list(body) || is.data.frame(body))) {
        if (is.null(content_type)) {
          content_type = "application/json"
        } else if (!identical(.normalize_media_type(content_type), "application/json")) {
          stop("list/data.frame request bodies require content_type = 'application/json'",
               call. = FALSE)
        }
        body = to_json_raw(body)
      } else if (!is.null(body) && is.null(content_type)) {
        content_type = if (is.raw(body)) "application/octet-stream" else "text/plain"
      }

      rq = Request$new(
        method = method,
        path = path,
        parameters_query = query,
        headers = headers,
        body = body,
        content_type = content_type
      )
      self$process_request(rq)
    },
    #' @description
    #' Resolves an asynchronous task returned by `Application$process_request()`
    #' and runs the response middlewares. Called automatically by the
    #' `BackendNanonext` server - it keeps the event loop running while
    #' waiting for the background worker, so other requests are processed
    #' concurrently.
    #' @param task `CiroTask` object returned by
    #'   `Application$process_request()`.
    #' @return [Response] object.
    process_task = function(task) {
      if (isTRUE(getOption("Ciro.runtime.asserts", TRUE))) {
        checkmate::assert_class(task, "CiroTask")
      }
      state = task$state
      if (!is.null(state) && isTRUE(state$completed)) {
        if (!is.null(state$final_response)) {
          return(state$final_response)
        }
        return(private$apply_request_id(task$request, self$HTTPError$gateway_timeout()))
      }
      value = tryCatch(
        private$resolve_task(task),
        error = function(e) e
      )
      return(private$complete_task(task, value, pooled_response = FALSE))
    },
    #' @description
    #' Converts a resolved asynchronous task into a [Response] and runs the
    #' response middlewares. Called by the `BackendNanonext` server from the
    #' promise callback once the worker finishes - non-blocking, so the
    #' server keeps serving other requests concurrently.
    #' @param task `CiroTask` object returned by `Application$process_request()`.
    #' @param value Result of the worker: plain response data, an error value
    #'   or an error condition.
    #' @return [Response] object.
    finalize_task = function(task, value) {
      if (isTRUE(getOption("Ciro.runtime.asserts", TRUE))) {
        checkmate::assert_class(task, "CiroTask")
      }
      return(private$complete_task(task, value, pooled_response = TRUE))
    },
    #' @description
    #' Converts a resolved deferred handler result into a [Response] and runs
    #' the response middlewares. Called by the `BackendNanonext` server from
    #' the promise callback for routes registered with `defer = TRUE`.
    #' `value` is the fulfilled promise value or an error condition/rejection
    #' reason; when it is a [Response] object that response is used, otherwise
    #' the per-request response supplied to the handler is used (including any
    #' updates made by the handler's promise callbacks).
    #' @param deferred `CiroDeferred` object returned by
    #'   `Application$process_request()`.
    #' @param value Fulfilled promise value or rejection reason.
    #' @return [Response] object.
    finalize_deferred = function(deferred, value) {
      if (isTRUE(getOption("Ciro.runtime.asserts", TRUE))) {
        checkmate::assert_class(deferred, "CiroDeferred")
      }
      state = deferred$state
      if (isTRUE(state$completed)) {
        if (!is.null(state$final_response)) {
          return(state$final_response)
        }
        return(private$apply_request_id(deferred$request, deferred$response))
      }
      if (.is_timeout_error(value)) {
        return(private$timeout_deferred(deferred))
      }
      state$completed = TRUE
      if (is.function(state$timer)) {
        try(state$timer(), silent = TRUE)
        state$timer = NULL
      }
      request = deferred$request
      response = deferred$response
      if (inherits(value, "try-error") || inherits(value, "error") ||
          inherits(value, "condition")) {
        private$apply_error(value, request, response)
      } else if (inherits(value, "Response")) {
        if (!identical(value, response)) {
          private$release_response(response)
          response = value
        }
      }
      private$finalize_async_response(request, response, deferred$mw_called, state)
    },
    #' @description
    #' Returns a snapshot of this application's runtime metrics counters:
    #' `in_flight` (async/deferred requests currently in flight),
    #' `queue_depth` (pending async/deferred tasks), `rejected_503`
    #' (backpressure rejections), `timeouts_504` (task/deferred timeouts),
    #' `status_4xx` and `status_5xx` (HTTP error responses sent by the
    #' backend). Counters are per process (each `serve()` worker keeps its own
    #' counters).
    #' @return Named list of integer counters.
    metrics = function() {
      m = private$metrics_env
      list(
        in_flight = m$in_flight,
        queue_depth = m$queue_depth,
        rejected_503 = m$rejected_503,
        timeouts_504 = m$timeouts_504,
        status_4xx = m$status_4xx,
        status_5xx = m$status_5xx
      )
    },
    #' @description
    #' Registers a synchronous metrics endpoint exposing `Application$metrics()`.
    #' The default format is Prometheus text exposition; `format = "json"`
    #' returns the counters as a JSON object. In multi-process deployments
    #' (`serve()`) each worker reports its own process counters.
    #' @param path Endpoint path.
    #' @param format Output format: `"prometheus"` (default) or `"json"`.
    #' @return `self` invisibly.
    add_metrics = function(path = "/metrics", format = c("prometheus", "json")) {
      checkmate::assert_string(path, min.chars = 1L, pattern = "^/")
      format = match.arg(format)
      if (identical(format, "json")) {
        handler = function(request, response) {
          response$set_content_type("application/json")
          response$set_body(self$metrics())
          invisible(NULL)
        }
      } else {
        handler = function(request, response) {
          m = self$metrics()
          body = paste(
            "# HELP ciro_in_flight In-flight asynchronous/deferred requests",
            "# TYPE ciro_in_flight gauge",
            sprintf("ciro_in_flight %d", m$in_flight),
            "# HELP ciro_queue_depth Pending asynchronous/deferred tasks",
            "# TYPE ciro_queue_depth gauge",
            sprintf("ciro_queue_depth %d", m$queue_depth),
            "# HELP ciro_rejected_503 Requests rejected with 503",
            "# TYPE ciro_rejected_503 counter",
            sprintf("ciro_rejected_503 %d", m$rejected_503),
            "# HELP ciro_timeouts_504 Requests finalized with 504 timeout",
            "# TYPE ciro_timeouts_504 counter",
            sprintf("ciro_timeouts_504 %d", m$timeouts_504),
            "# HELP ciro_status_4xx HTTP 4xx responses",
            "# TYPE ciro_status_4xx counter",
            sprintf("ciro_status_4xx %d", m$status_4xx),
            "# HELP ciro_status_5xx HTTP 5xx responses",
            "# TYPE ciro_status_5xx counter",
            sprintf("ciro_status_5xx %d", m$status_5xx),
            sep = "\n"
          )
          response$set_content_type("text/plain; version=0.0.4; charset=utf-8")
          response$set_body(paste0(body, "\n"))
          invisible(NULL)
        }
      }
      self$add_get(path, handler, async = FALSE, add_head = FALSE)
      return(invisible(self))
    },
    #' @description
    #' Runs the application in the current R process using the built-in
    #' nanonext HTTP backend. Convenience entry point for development and
    #' single-process deployments; for multiple worker processes behind nginx
    #' use [serve()].
    #' @param port HTTP port.
    #' @param host Host (interface) to bind to.
    #' @param tls TLS configuration: path to a PEM file, `c(cert, key)`,
    #'   `list(cert = , key = )`, or a `nanonext::tls_config()` object.
    #' @param n_workers Number of async workers (`mirai`/`mizu`), `NULL` keeps
    #'   the application configuration.
    #' @param shutdown_timeout Seconds to wait for in-flight async/deferred
    #'   requests on `SIGTERM`/`SIGINT`.
    #' @param ... Additional arguments passed to [BackendNanonext]`$start()`.
    #' @return Invisibly `self` when the server stops.
    run = function(port = 8080L, host = "127.0.0.1", tls = NULL,
                   n_workers = NULL, shutdown_timeout = 30, ...) {
      checkmate::assert_int(port, lower = 1L, upper = 65535L)
      backend = BackendNanonext$new()
      backend$start(
        self,
        port = port,
        host = host,
        tls = tls,
        n_workers = n_workers,
        background = FALSE,
        shutdown_timeout = shutdown_timeout,
        ...
      )
      invisible(self)
    },
    #' @description
    #' Stores an object in shared memory so that handlers running in
    #' background workers (`mirai` daemons / `mizu` pool) and in other
    #' `serve()` worker processes can consume it with zero-copy (the shared
    #' object is serialized as a ~30-byte identifier instead of its
    #' contents).
    #'
    #' Inside handlers the shared objects are available through
    #' `request$context$shared` (a list, keyed by `name`).
    #' @param name Name of the shared object.
    #' @param object R object to share. Note that only atomic vectors, lists
    #'   and data frames are backed by shared memory - other objects are
    #'   stored as regular R objects and still serialized per request.
    #' @return `self` invisibly.
    share = function(name, object) {
      checkmate::assert_string(name, min.chars = 1L)
      if (requireNamespace("mori", quietly = TRUE)) {
        self$shared[[name]] = mori::share(object)
      } else {
        self$logger$warn("", context = "package 'mori' is not installed - object stored without shared memory backing")
        self$shared[[name]] = object
      }
      private$shared_list = as.list(self$shared)
      return(invisible(self))
    },
    #' @description
    #' Starts background workers used by asynchronous handlers.
    #' @param n Number of workers (`mirai` daemons or `mizu` pool size).
    #'   `NULL` (default) uses the value configured in `Application$new()`.
    start_workers = function(n = NULL) {
      if (is.null(n)) {
        n = private$default_workers
      }
      checkmate::assert_int(n, lower = 1L)
      private$default_workers = n
      executor = private$worker_executor()
      if (!is.null(executor)) {
        adapter = .get_executor_adapter(executor)
        adapter$start_workers(private$exec_state, self, private, n)
      }
      return(invisible(self))
    },
    #' @description
    #' Stops background workers and releases resources (shared memory pool /
    #' mirai daemons).
    #' @param timeout Seconds to wait for `mizu` workers to exit. In-flight
    #'   tasks are not interrupted; after `timeout` the pool handle is released
    #'   and workers finish on their own. Default `5`.
    stop_workers = function(timeout = 5) {
      checkmate::assert_number(timeout, lower = 0)
      executor = private$worker_executor()
      if (!is.null(executor)) {
        adapter = .get_executor_adapter(executor)
        tryCatch(
          adapter$stop_workers(private$exec_state, timeout = timeout),
          error = function(e) {
            self$logger$warn("", context = list(
              message = paste("failed to stop workers:", conditionMessage(e))
            ))
          }
        )
      }
      return(invisible(self))
    },
    #' @description
    #' Prints application details.
    print = function() {
      cat("<Ciro Application>")
      cat("\n")
      cat("  executor:", self$executor)
      cat("\n")
      mw = private$middleware
      if (length(mw) > 0L) {
        cat("  <Middlewares>")
        cat("\n")
        for (m in mw) {
          if (!identical(m$process_request, TRUE)) {
            cat(" [request]")
          }
          if (!identical(m$process_response, TRUE)) {
            cat("[response]")
          }
          cat(":", m$id)
          cat("\n")
        }
      }
      ep = self$endpoints
      if (length(ep) > 0L) {
        cat("  <Endpoints>")
        cat("\n")
        for (m in names(ep)) {
          cat(sprintf("    %s [%s]: %s\n", m, names(ep[[m]]), ep[[m]]), sep = "")
        }
      }
      return(invisible(self))
    }
  ),
  active = list(
    #' @field endpoints  Prints all the registered routes with allowed methods.
    endpoints = function() {
      lapply(private$routes, function(r) r$paths)
    },
    #' @field n_workers Number of background workers configured for
    #'   asynchronous handlers (`mirai` daemons or `mizu` pool size).
    n_workers = function() {
      private$default_workers
    }
  ),
  private = list(
    routes = NULL,
    route_ptrs = NULL,
    route_table = NULL,
    batch_states = NULL,
    guards = NULL,
    attached_plugins = NULL,
    plugin_worker_setups = NULL,
    plugin_start_hooks = NULL,
    plugin_shutdown_hooks = NULL,
    plugin_seq = 0L,
    coordinator_worker_plugin_states = NULL,
    has_lazy_body = FALSE,
    lazy_body_methods = NULL,
    shared_list = NULL,
    metrics_env = NULL,
    max_in_flight = NULL,
    timeout = NULL,
    middleware = NULL,
    mw_ids = NULL,
    mw_request_funs = NULL,
    mw_response_funs = NULL,
    default_mw = FALSE,
    response = NULL,
    pooled_request = NULL,
    default_workers = NULL,
    exec_state = NULL,
    max_body = NULL,
    max_streams = NULL,
    max_headers = NULL,
    max_header_bytes = NULL,
    max_query_params = NULL,
    max_query_bytes = NULL,
    max_multipart_parts = NULL,
    max_multipart_header_bytes = NULL,
    request_id_enabled = FALSE,
    detach_responses = TRUE,
    worker_id = NULL,
    worker_ctx_version = 0L,
    worker_setup_fun = NULL,
    worker_start_hooks = list(),
    worker_shutdown_hooks = list(),
    worker_lifecycle_enabled = FALSE,
    worker_ctx_cache = NULL,
    coordinator_worker_state = NULL,
    coordinator_worker_ready = FALSE,
    async_request_pool = NULL,
    async_response_pool = NULL,
    stream_routes = NULL,
    bus_callbacks = NULL,
    bus_socket = NULL,
    #------------------------------------------------------------------------
    prepare_request_id = function(request) {
      if (!isTRUE(private$request_id_enabled)) {
        return(invisible(NULL))
      }
      rid = request$get_header("X-Request-Id")
      if (is.character(rid) && length(rid) == 1L && !is.na(rid) &&
          grepl("^[A-Za-z0-9][A-Za-z0-9._:/+=-]{0,127}$", rid)) {
        request$set_id(rid)
      }
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    apply_request_id = function(request, response) {
      if (!isTRUE(private$request_id_enabled) || is.null(request) ||
          !inherits(response, "Response")) {
        return(response)
      }
      headers = response$headers
      if (length(headers) > 0L && any(tolower(names(headers)) == "x-request-id")) {
        return(response)
      }
      if (is.null(headers)) {
        headers = list()
      }
      headers[["X-Request-Id"]] = request$id
      response$headers = headers
      response
    },
    #------------------------------------------------------------------------
    supported_methods = c("GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS", "PATCH"),
    #------------------------------------------------------------------------
    static_handler = function(url_path, file_path, content_type = NULL) {
      checkmate::assert_string(url_path, min.chars = 1L, pattern = "^/")
      checkmate::assert_string(file_path)
      checkmate::assert_string(content_type, null.ok = TRUE)
      checkmate::assert(
        checkmate::check_file_exists(file_path, access = "r"),
        checkmate::check_directory_exists(file_path, access = "r"),
        combine = "or"
      )
      file_path = normalizePath(file_path, winslash = "/", mustWork = TRUE)
      url_nchars = nchar(url_path) # prevent calc every time
      if (dir.exists(file_path)) {
        # file_path is a DIRECTORY
        root_prefix = if (identical(file_path, "/")) "/" else paste0(sub("/+$", "", file_path), "/")
        handler = function(request, response) {
          fl = substr(request$path, url_nchars + 1L, nchar(request$path))
          fl = file.path(file_path, fl)
          if (!file.exists(fl) || dir.exists(fl)) {
            raise(self$HTTPError$not_found())
          }
          real = normalizePath(fl, winslash = "/", mustWork = TRUE)
          if (!identical(real, file_path) && !startsWith(real, root_prefix)) {
            raise(self$HTTPError$not_found())
          }
          response$body = c(file = real)
          response$content_type = guess_mime(real, content_type)
          response$status_code = 200L
        }
        attr(handler, "match") = "partial"
      } else {
        # file_path is a FILE
        handler = function(request, response) {
          if (!file.exists(file_path)) {
            raise(self$HTTPError$not_found())
          } else {
            response$body = c(file = file_path)
            response$content_type = guess_mime(file_path, content_type)
            response$status_code = 200L
          }
        }
        attr(handler, "match") = "exact"
      }
      return(handler)
    },
    #------------------------------------------------------------------------
    rebuild_route_ptrs = function() {
      ptrs = private$route_ptrs
      keys = ls(ptrs, all.names = TRUE)
      if (length(keys) > 0L) {
        rm(list = keys, envir = ptrs)
      }
      routes = private$routes
      for (method in ls(routes, all.names = TRUE)) {
        router = routes[[method]]
        if (router$size() > 0L) {
          ptrs[[method]] = router$get_ptr()
        }
      }
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    match_handler = function(request, response, log_trace = FALSE) {
      router = private$routes[[request$method]]
      if (is.null(router) || router$size() == 0L) {
        if (log_trace) {
          self$logger$trace("",
            context = list(request_id = request$id,
                 message = sprintf("no handlers registered for the method '%s'", request$method))
          )
        }
        raise(private$miss_error(request))
      }
      if (log_trace) {
        self$logger$trace("",
          context = list(request_id = request$id,
               message = sprintf("try to match requested path '%s'", request$path))
        )
      }
      id = router$match_path(request$path)
      if (is.null(id)) {
        if (log_trace) {
          self$logger$trace("",
            context = list(
              request_id = request$id,
              message = "requested path not matched"
            )
          )
        }
        raise(private$miss_error(request))
      }
      if (log_trace) {
        self$logger$trace("",
          context = list(
            request_id = request$id,
            message = "requested path matched"
          )
        )
      }
      parameters_path = attr(id, 'parameters_path')
      if (is.list(parameters_path)) {
        request$parameters_path = parameters_path
      }
      id
    },
    #------------------------------------------------------------------------
    miss_error = function(request) {
      allowed = private$supported_methods
      matched = logical(length(allowed))
      for (i in seq_along(allowed)) {
        m = allowed[[i]]
        if (identical(m, request$method)) next
        router = private$routes[[m]]
        if (is.null(router) || router$size() == 0L) next
        if (!is.null(router$match_path(request$path, extract_vars = FALSE))) {
          matched[[i]] = TRUE
        }
      }
      if (!any(matched)) {
        return(self$HTTPError$not_found())
      }
      allow = paste(allowed[matched], collapse = ", ")
      self$HTTPError$method_not_allowed(headers = list("Allow" = allow))
    },
    #------------------------------------------------------------------------
    handler_is_async = function(handler_id) {
      return(isTRUE(private$route_table$async[[handler_id]]))
    },
    #------------------------------------------------------------------------
    resolve_guards = function(guards) {
      if (is.null(guards)) {
        return(list())
      }
      flatten = function(g) {
        if (is.null(g)) {
          return(list())
        }
        if (is.character(g)) {
          if (length(g) == 0L) {
            return(list())
          }
          lapply(g, function(nm) {
            if (!nzchar(nm)) {
              stop("guard name must be non-empty", call. = FALSE)
            }
            fun = private$guards[[nm]]
            if (is.null(fun)) {
              stop("unknown guard: ", nm, call. = FALSE)
            }
            fun
          })
        } else if (is.function(g)) {
          checkmate::assert_function(g)
          list(g)
        } else if (is.list(g)) {
          do.call(c, lapply(g, flatten))
        } else {
          stop("guards must be registered names or functions", call. = FALSE)
        }
      }
      resolved = flatten(guards)
      if (is.null(resolved)) list() else resolved
    },
    #------------------------------------------------------------------------
    guards_pass = function(request, response, handler_id) {
      guards = private$route_table$guards[[handler_id]]
      if (is.null(guards) || length(guards) == 0L) {
        return(TRUE)
      }
      for (g in guards) {
        if (!isTRUE(g(request, response))) {
          return(FALSE)
        }
      }
      TRUE
    },
    #------------------------------------------------------------------------
    wrap_guards = function(handler, guards) {
      force(handler)
      force(guards)
      function(request, response) {
        for (g in guards) {
          if (!isTRUE(g(request, response))) {
            return(invisible(NULL))
          }
        }
        handler(request, response)
      }
    },
    #------------------------------------------------------------------------
    refresh_worker_lifecycle = function() {
      private$worker_lifecycle_enabled = !is.null(private$worker_setup_fun) ||
        length(private$worker_start_hooks) > 0L ||
        length(private$worker_shutdown_hooks) > 0L ||
        length(private$plugin_worker_setups) > 0L ||
        length(private$plugin_start_hooks) > 0L ||
        length(private$plugin_shutdown_hooks) > 0L
      private$worker_ctx_version = private$worker_ctx_version + 1L
      private$worker_ctx_cache = NULL
      private$coordinator_worker_state = NULL
      private$coordinator_worker_plugin_states = NULL
      private$coordinator_worker_ready = FALSE
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    get_worker_ctx = function() {
      if (!isTRUE(private$worker_lifecycle_enabled)) {
        return(NULL)
      }
      ctx = private$worker_ctx_cache
      if (is.null(ctx) || !file.exists(ctx[[2L]])) {
        boot = list(
          setup = private$worker_setup_fun,
          start_hooks = private$worker_start_hooks,
          shutdown_hooks = private$worker_shutdown_hooks,
          plugin_setups = private$plugin_worker_setups,
          plugin_start_hooks = private$plugin_start_hooks,
          plugin_shutdown_hooks = private$plugin_shutdown_hooks
        )
        file = file.path(
          tempdir(),
          sprintf("ciro-worker-%s-%d.rds", private$worker_id, private$worker_ctx_version)
        )
        saveRDS(boot, file)
        key = paste0(private$worker_id, ":", private$worker_ctx_version)
        private$worker_ctx_cache = c(key, file)
        ctx = private$worker_ctx_cache
      }
      ctx
    },
    #------------------------------------------------------------------------
    ensure_coordinator_worker_state = function() {
      if (!isTRUE(private$worker_lifecycle_enabled)) {
        return(NULL)
      }
      if (isTRUE(private$coordinator_worker_ready)) {
        return(private$coordinator_worker_state)
      }
      ctx = private$get_worker_ctx()
      wctx = .worker_context_init(
        ctx[[1L]],
        setup = private$worker_setup_fun,
        start_hooks = private$worker_start_hooks,
        shutdown_hooks = private$worker_shutdown_hooks,
        plugin_setups = private$plugin_worker_setups,
        plugin_start_hooks = private$plugin_start_hooks,
        plugin_shutdown_hooks = private$plugin_shutdown_hooks
      )
      private$coordinator_worker_state = wctx$state
      private$coordinator_worker_plugin_states = if (isTRUE(wctx$has_plugin_states)) {
        wctx$plugin_states
      } else {
        NULL
      }
      private$coordinator_worker_ready = TRUE
      private$coordinator_worker_state
    },
    #------------------------------------------------------------------------
    shutdown_worker_context = function() {
      if (!isTRUE(private$worker_lifecycle_enabled)) {
        return(invisible(NULL))
      }
      ctx = private$worker_ctx_cache
      if (!is.null(ctx)) {
        .worker_context_shutdown(ctx[[1L]])
      }
      private$coordinator_worker_ready = FALSE
      private$coordinator_worker_plugin_states = NULL
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    worker_executor = function() {
      if (!identical(self$executor, "sync")) {
        return(self$executor)
      }
      if (length(private$route_table$async) > 0L &&
          any(private$route_table$async)) {
        return("mirai")
      }
      NULL
    },
    #------------------------------------------------------------------------
    route_timeout = function(handler_id) {
      t = private$route_table$timeout[[handler_id]]
      if (!is.null(t) && !is.na(t)) {
        return(t)
      }
      private$timeout
    },
    #------------------------------------------------------------------------
    metrics_enter = function() {
      m = private$metrics_env
      m$in_flight = m$in_flight + 1L
      m$queue_depth = m$queue_depth + 1L
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    metrics_exit = function() {
      m = private$metrics_env
      if (m$in_flight > 0L) {
        m$in_flight = m$in_flight - 1L
      }
      if (m$queue_depth > 0L) {
        m$queue_depth = m$queue_depth - 1L
      }
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    service_unavailable = function(request, response) {
      private$metrics_env$rejected_503 = private$metrics_env$rejected_503 + 1L
      private$apply_error(self$HTTPError$service_unavailable(), request, response)
      response$headers[["Retry-After"]] = "1"
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    worker_unavailable_response = function(request) {
      private$metrics_env$rejected_503 = private$metrics_env$rejected_503 + 1L
      response = private$task_error_to_response(self$HTTPError$service_unavailable(), request)
      response$headers[["Retry-After"]] = "1"
      response
    },
    #------------------------------------------------------------------------
    rehydrate_executor = function(executor, generation = NULL) {
      adapter = .get_executor_adapter(executor)
      if (is.function(adapter$rehydrate)) {
        tryCatch(
          adapter$rehydrate(private$exec_state, self, private, generation = generation),
          error = function(e) {
            self$logger$warn("", context = list(
              message = paste("worker rehydration failed:", conditionMessage(e))
            ))
          }
        )
      }
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    executor_has_workers = function(executor) {
      if (is.null(executor)) {
        return(TRUE)
      }
      adapter = tryCatch(.get_executor_adapter(executor), error = function(e) NULL)
      if (is.null(adapter) || !is.function(adapter$has_workers)) {
        return(TRUE)
      }
      isTRUE(tryCatch(adapter$has_workers(private$exec_state), error = function(e) TRUE))
    },
    #------------------------------------------------------------------------
    deliver_batch_item = function(item) {
      state = item$state
      if (isTRUE(state$completed) && !isTRUE(state$delivered) &&
          is.function(state$on_complete)) {
        state$delivered = TRUE
        state$on_complete(state$final_response)
      }
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    flush_batches = function() {
      .batch_flush_all(self, private)
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    timeout_task = function(task) {
      state = task$state
      if (!is.null(state) && isTRUE(state$completed)) {
        if (!is.null(state$final_response)) {
          return(state$final_response)
        }
        return(private$apply_request_id(task$request, self$HTTPError$gateway_timeout()))
      }
      if (!is.null(state)) {
        state$completed = TRUE
      }
      request = task$request
      response = tryCatch({
        if (!private$executor_has_workers(task$executor)) {
          private$rehydrate_executor(task$executor, task$worker_generation)
          self$logger$warn("", context = list(
            request_id = request$id,
            message = "worker unavailable: no live workers at timeout"
          ))
          private$worker_unavailable_response(request)
        } else {
          private$metrics_env$timeouts_504 = private$metrics_env$timeouts_504 + 1L
          private$task_error_to_response(self$HTTPError$gateway_timeout(), request)
        }
      }, error = function(e) private$task_error_to_response(e, request))
      private$finalize_async_response(request, response, task$mw_called, state)
    },
    #------------------------------------------------------------------------
    timeout_deferred = function(deferred) {
      state = deferred$state
      if (isTRUE(state$completed)) {
        if (!is.null(state$final_response)) {
          return(state$final_response)
        }
        return(private$apply_request_id(deferred$request, deferred$response))
      }
      state$completed = TRUE
      private$metrics_env$timeouts_504 = private$metrics_env$timeouts_504 + 1L
      request = deferred$request
      response = deferred$response
      private$apply_error(self$HTTPError$gateway_timeout(), request, response)
      private$finalize_async_response(request, response, deferred$mw_called, state)
    },
    #------------------------------------------------------------------------
    dispatch_async = function(request, response, handler_id, mw_called) {
      if (!is.null(private$route_table$batch[[handler_id]])) {
        return(.batch_dispatch(self, private, handler_id, request, response, mw_called))
      }
      FUN = private$route_table$handlers[[handler_id]]
      if (!is.null(private$max_in_flight) &&
          private$metrics_env$in_flight >= private$max_in_flight) {
        private$service_unavailable(request, response)
        return(NULL)
      }
      timeout = private$route_timeout(handler_id)
      deadline = NULL
      if (!is.null(timeout)) {
        request$context$timeout = timeout
        request$context$timeout_ms = as.integer(round(timeout * 1000))
        deadline = as.numeric(Sys.time()) + timeout
      }
      executor = self$executor
      if (identical(executor, "sync")) {
        # handler-level async = TRUE forces mirai when executor is "sync"
        executor = "mirai"
      }
      adapter = .get_executor_adapter(executor)
      if (length(self$shared) > 0L && is.null(request$context$shared)) {
        request$context$shared = private$shared_list
      }
      logger = self$logger
      level = logger$level_value
      if (is.null(level)) {
        do_trace = logger$enabled("trace")
      } else {
        do_trace = is.na(level) || level >= 600
      }
      if (do_trace) {
        logger$trace("",
          context = list(
            request_id = request$id,
            message = sprintf("dispatch handler '%s' to %s worker", handler_id, executor)
          )
        )
      }
      ensure_err = tryCatch({
        private$ensure_workers(executor)
        NULL
      }, error = function(e) e)
      if (!is.null(ensure_err)) {
        if (.executor_is_worker_unavailable(executor, ensure_err)) {
          private$rehydrate_executor(executor)
          private$service_unavailable(request, response)
          return(NULL)
        }
        stop(ensure_err)
      }
      worker_generation = if (is.function(adapter$generation)) {
        adapter$generation(private$exec_state)
      } else {
        NULL
      }

      req_data = .request_to_data(request)
      res_data = cpp_response_to_data(response)
      worker_ctx = private$get_worker_ctx()
      args = list(
        FUN = FUN,
        req_data = req_data,
        res_data = res_data,
        worker_ctx = worker_ctx
      )
      task = tryCatch(
        adapter$submit(private$exec_state, .worker_expr, args, timeout = timeout),
        error = function(e) e
      )
      if (inherits(task, "error")) {
        if (isTRUE(adapter$capacity_error(task))) {
          private$service_unavailable(request, response)
          return(NULL)
        }
        if (.executor_is_worker_unavailable(executor, task)) {
          private$rehydrate_executor(executor, worker_generation)
          private$service_unavailable(request, response)
          return(NULL)
        }
        stop(task)
      }
      task_request = private$acquire_task_request(req_data)
      private$metrics_enter()
      state = new.env(parent = emptyenv())
      state$completed = FALSE
      state$done = FALSE
      state$final_response = NULL
      state$timer = NULL
      structure(
        list(
          task = task,
          executor = executor,
          request = task_request,
          state = state,
          mw_called = mw_called,
          timeout = timeout,
          deadline = deadline,
          worker_generation = worker_generation
        ),
        class = "CiroTask"
      )
    },
    #------------------------------------------------------------------------
    ensure_workers = function(executor = self$executor) {
      if (identical(executor, "sync")) {
        return(invisible(TRUE))
      }
      adapter = .get_executor_adapter(executor)
      adapter$ensure_workers(private$exec_state, self, private)
      return(invisible(TRUE))
    },
    #------------------------------------------------------------------------
    resolve_task = function(task_obj) {
      adapter = .get_executor_adapter(task_obj$executor)
      adapter$resolve(private$exec_state, task_obj$task)
    },
    #------------------------------------------------------------------------
    acquire_task_request = function(req_data) {
      request = Request$new()
      cpp_fill_request_from_data(request, req_data)
      return(request)
    },
    #------------------------------------------------------------------------
    release_task_request = function(request, state = NULL) {
      if (!is.null(state)) {
        state$released = TRUE
      }
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    dispatch_deferred = function(request, response, handler_id, mw_called) {
      if (!is.null(private$max_in_flight) &&
          private$metrics_env$in_flight >= private$max_in_flight) {
        private$service_unavailable(request, response)
        private$run_response_phase(request, response, mw_called)
        return(private$apply_request_id(request, response))
      }
      timeout = private$route_timeout(handler_id)
      deadline = NULL
      FUN = private$route_table$handlers[[handler_id]]
      worker_state = NULL
      if (exists("worker", envir = request$context, inherits = FALSE)) {
        worker_state = get("worker", envir = request$context, inherits = FALSE)
      }
      plugin_states = NULL
      if (exists("plugins", envir = request$context, inherits = FALSE)) {
        plugin_states = get("plugins", envir = request$context, inherits = FALSE)
      }
      # Per-request objects: the handler may hold references to them from
      # promise callbacks after process_request() returns.
      def_request = private$acquire_task_request(.request_to_data(request))
      if (!is.null(worker_state)) {
        def_request$context$worker = worker_state
      }
      if (!is.null(plugin_states)) {
        def_request$context$plugins = plugin_states
      }
      if (!is.null(timeout)) {
        def_request$context$timeout = timeout
        def_request$context$timeout_ms = as.integer(round(timeout * 1000))
        deadline = as.numeric(Sys.time()) + timeout
      }
      def_response = private$acquire_pooled_response(cpp_response_to_data(response))
      ret = tryCatch(FUN(def_request, def_response), error = function(e) e)
      finalize_immediate = function(final) {
        private$finalize_async_response(
          def_request, final, mw_called,
          state = NULL, exit_metrics = FALSE
        )
      }
      if (inherits(ret, "error")) {
        private$apply_error(ret, def_request, def_response)
        return(finalize_immediate(def_response))
      }
      if (inherits(ret, "Response")) {
        if (identical(ret, def_response)) {
          return(finalize_immediate(def_response))
        }
        private$release_response(def_response)
        return(finalize_immediate(ret))
      }
      # a plain (non-promising) return value is not accepted
      promise = tryCatch(promises::as.promise(ret), error = function(e) NULL)
      if (is.null(promise)) {
        err = simpleError("deferred handler must return a promise (for example from nanonext::ncurl_aio() composed with promises::then()) or a Response")
        private$apply_error(err, def_request, def_response)
        return(finalize_immediate(def_response))
      }
      state = new.env(parent = emptyenv())
      state$completed = FALSE
      state$final_response = NULL
      state$timer = NULL
      private$metrics_enter()
      structure(
        list(
          promise = promise,
          response = def_response,
          request = def_request,
          mw_called = mw_called,
          state = state,
          timeout = timeout,
          deadline = deadline
        ),
        class = "CiroDeferred"
      )
    },
    #------------------------------------------------------------------------
    complete_task = function(task, value, pooled_response = FALSE) {
      state = task$state
      if (!is.null(state) && isTRUE(state$completed)) {
        if (!is.null(state$final_response)) {
          return(state$final_response)
        }
        return(private$apply_request_id(task$request, self$HTTPError$gateway_timeout()))
      }
      if (inherits(value, "errorValue") && length(value) == 1L &&
          !is.na(as.integer(value)) && as.integer(value) == 5L) {
        return(private$timeout_task(task))
      }
      if (!is.null(state)) {
        state$completed = TRUE
      }
      request = task$request
      response = tryCatch({
        worker_down = .executor_is_worker_unavailable(task$executor, value)
        if (worker_down) {
          private$rehydrate_executor(task$executor, task$worker_generation)
          self$logger$warn("", context = list(
            request_id = request$id,
            message = paste("worker unavailable:", .executor_error_message(value))
          ))
          private$worker_unavailable_response(request)
        } else {
          private$value_to_response(value, request, pooled_response)
        }
      }, error = function(e) private$task_error_to_response(e, request))
      private$finalize_async_response(request, response, task$mw_called, state)
    },
    #------------------------------------------------------------------------
    acquire_pooled_response = function(data) {
      .response_from_data(data)
    },
    #------------------------------------------------------------------------
    handle_bus_message = function(message) {
      if (inherits(message, "CiroSharedUpdate")) {
        self$shared[[message$name]] = message$value
        private$shared_list = as.list(self$shared)
        return(invisible(NULL))
      }
      for (cb in private$bus_callbacks) {
        tryCatch(
          cb(message),
          error = function(e) self$logger$error(
            "",
            context = list(message = conditionMessage(e))
          )
        )
      }
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    release_response = function(response) {
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    value_to_response = function(value, request, pooled_response = FALSE) {
      if (inherits(value, "try-error") || inherits(value, "condition") ||
          mirai::is_error_value(value)) {
        return(private$task_error_to_response(value, request))
      }
      if (inherits(value, "CiroDaemonError")) {
        self$logger$error("",
          context = list(
            request_id = request$id,
            message = paste(value$message, deparse(value$call), collapse = "\n")
          )
        )
        return(self$HTTPError$internal_server_error())
      }
      if (!is.list(value)) {
        self$logger$error("",
          context = list(
            request_id = request$id,
            message = sprintf("worker returned object of class '%s' instead of response data", paste(class(value), collapse = "/"))
          )
        )
        return(self$HTTPError$internal_server_error())
      }
      if (isTRUE(pooled_response)) {
        return(private$acquire_pooled_response(value))
      }
      return(.response_from_data(value))
    },
    #------------------------------------------------------------------------
    task_error_to_response = function(error, request) {
      x = error
      # mirai wraps R errors as 'miraiError' character strings carrying the
      # original condition fields as attributes
      if (inherits(x, "miraiError")) {
        response_attr = attr(x, "response", exact = TRUE)
        if (!is.null(response_attr)) {
          x = response_attr
        } else if (!is.null(attr(x, "class", exact = TRUE))) {
          x = structure(list(
            message = attr(x, "message", exact = TRUE),
            call = attr(x, "call", exact = TRUE)
          ), class = attr(x, "class", exact = TRUE))
        }
      }
      if (inherits(x, "HTTPErrorRaise")) {
        x = x$response
      }
      if (!inherits(x, "HTTPError")) {
        self$logger$error("",
          context = list(
            request_id = if (is.null(request)) NULL else request$id,
            message = paste(as.character(error), collapse = "\n")
          )
        )
        x = self$HTTPError$internal_server_error()
      }
      res = Response$new(
        body = x$body,
        content_type = x$content_type,
        headers = x$headers,
        status_code = x$status_code,
        encode = identity
      )
      res$body = self$HTTPError$encode(x$body)
      res
    },
    #------------------------------------------------------------------------
    run_response_phase = function(request, response, mw_called, log_debug = NULL,
                                  log_trace = NULL, expanded = NULL) {
      if (is.null(log_debug) || is.null(log_trace)) {
        logger = self$logger
        level = logger$level_value
        if (is.null(level)) {
          log_debug = logger$enabled("debug")
          log_trace = logger$enabled("trace")
        } else {
          all_levels = is.na(level)
          log_debug = all_levels || level >= 500
          log_trace = all_levels || level >= 600
        }
      }
      if (is.null(expanded)) {
        expanded = isTRUE(getOption("Ciro.runtime.traceback", FALSE))
      }
      resp_funs = private$mw_response_funs
      n_called = length(mw_called)
      if (n_called > 0L) {
        mw_ids = private$mw_ids
        default_fast = private$default_mw && length(resp_funs) == 1L &&
          isTRUE(cpp_response_fast(response))
        # call in reverse order
        for (k in seq_len(n_called)) {
          id = mw_called[[n_called - k + 1L]]
          if (log_trace) {
            self$logger$trace(
              "",
              context = list(
                request_id = request$id,
                middleware = mw_ids[[id]],
                message = "call process_response middleware"
              )
            )
          }
          if (default_fast) {
            next
          }
          FUN = resp_funs[[id]]
          if (expanded) {
            private$run_guarded(FUN(request, response), request, response)
          } else {
            tryCatch(
              FUN(request, response),
              error = function(e) private$apply_error(e, request, response)
            )
          }
        }
      }

      # log response
      if (log_debug) {
        self$logger$debug(
          "",
          context = list(
            request_id = request$id,
            response = list(
              status_code = response$status_code,
              headers = response$headers
            )
          )
        )
      }
      return(invisible(TRUE))
    },
    #------------------------------------------------------------------------
    copy_response = function(response) {
      res = Response$new()
      res$body = response$body
      res$content_type = response$content_type
      res$headers = response$headers
      res$status_code = response$status_code
      res$cookies = response$cookies
      res$encode = response$encode
      res$stream = response$stream
      ctx = new.env(parent = emptyenv())
      if (is.environment(response$context)) {
        for (nm in ls(response$context, all.names = TRUE)) {
          ctx[[nm]] = response$context[[nm]]
        }
      }
      res$context = ctx
      return(res)
    },
    #------------------------------------------------------------------------
    adopt_response = function(response, returned) {
      response$body = returned$body
      response$content_type = returned$content_type
      response$headers = returned$headers
      response$status_code = returned$status_code
      response$cookies = returned$cookies
      response$encode = returned$encode
      response$stream = returned$stream
      ctx = new.env(parent = emptyenv())
      if (is.environment(returned$context)) {
        for (nm in ls(returned$context, all.names = TRUE)) {
          ctx[[nm]] = returned$context[[nm]]
        }
      }
      response$context = ctx
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    maybe_detach_response = function(response) {
      if (isTRUE(private$detach_responses) && inherits(response, "Response")) {
        return(private$copy_response(response))
      }
      response
    },
    #------------------------------------------------------------------------
    process_request_internal = function(request) {
      old = private$detach_responses
      private$detach_responses = FALSE
      on.exit({
        private$detach_responses = old
      }, add = TRUE)
      self$process_request(request)
    },
    #------------------------------------------------------------------------
    run_default_response_middleware = function(request, response) {
      if (isTRUE(cpp_response_fast(response))) {
        return(invisible(NULL))
      }
      fun = private$mw_response_funs[[1L]]
      if (!is.function(fun)) {
        return(invisible(NULL))
      }
      tryCatch(
        fun(request, response),
        error = function(e) {
          private$apply_error(e, request, response)
          if (!isTRUE(cpp_response_fast(response))) {
            tryCatch(fun(request, response), error = function(e2) NULL)
          }
        }
      )
      invisible(NULL)
    },
    #------------------------------------------------------------------------
    finalize_async_response = function(request, response, mw_called, state = NULL,
                                       exit_metrics = TRUE) {
      if (!is.null(state) && is.function(state$timer)) {
        try(state$timer(), silent = TRUE)
        state$timer = NULL
      }
      on.exit({
        if (!is.null(state)) {
          private$release_task_request(request, state)
        }
        if (isTRUE(exit_metrics)) {
          private$metrics_exit()
        }
      }, add = TRUE)
      final = tryCatch({
        private$run_response_phase(request, response, mw_called)
        response
      }, error = function(e) {
        private$apply_error(e, request, response)
        tryCatch(
          private$run_response_phase(request, response, mw_called),
          error = function(e2) NULL
        )
        response
      })
      final = tryCatch(
        private$apply_request_id(request, final),
        error = function(e) {
          err_resp = Response$new()
          private$apply_error(e, request, err_resp)
          tryCatch(
            private$apply_request_id(request, err_resp),
            error = function(e2) err_resp
          )
        }
      )
      if (!is.null(state)) {
        state$final_response = final
      }
      final
    },
    #------------------------------------------------------------------------
    eval_with_error_handling = function(expr, request = private$pooled_request, response = private$response) {
      x = private$run_guarded(expr, request, response)
      return(!inherits(x, "CiroGuardError"))
    },
    #------------------------------------------------------------------------
    step_guard = function(expr) {
      if (isTRUE(getOption("Ciro.runtime.traceback", FALSE))) {
        return(private$run_guarded(expr))
      }
      return(force(expr))
    },
    #------------------------------------------------------------------------
    apply_error = function(x, request, response) {
      if (inherits(x, "HTTPErrorRaise")) {
        x = x$response
      } else if (inherits(x, "error") || inherits(x, "condition")) {
        msg = tryCatch(conditionMessage(x), error = function(e) "")
        if (is.character(msg) && length(msg) == 1L &&
            msg %in% c("too many form parameters", "too many multipart parts",
                       "multipart header too large")) {
          x = self$HTTPError$payload_too_large(body = msg)
        } else {
          self$logger$error(
            "",
            context = list(
              request_id = if (is.null(request)) NULL else request$id,
              message = get_traceback(x)
            )
          )
          x = self$HTTPError$internal_server_error()
        }
      }
      if (!inherits(x, "Response")) {
        x = self$HTTPError$internal_server_error()
      }
      # Replace the complete response state so stale cookies, streams or
      # context from a partially executed handler cannot leak into the error.
      response$body = x$body
      response$content_type = x$content_type
      response$headers = x$headers
      response$status_code = x$status_code
      response$cookies = if (is.null(x$cookies)) list() else x$cookies
      ctx = new.env(parent = emptyenv())
      if (is.environment(x$context)) {
        for (nm in ls(x$context, all.names = TRUE)) {
          ctx[[nm]] = x$context[[nm]]
        }
      }
      response$context = ctx
      response$encode = x$encode
      response$stream = NULL
      if (inherits(x, "HTTPError")) {
        response$body = self$HTTPError$encode(x$body)
        response$encode = identity
      }
      return(invisible(NULL))
    },
    #------------------------------------------------------------------------
    run_guarded = function(expr, request = private$pooled_request, response = private$response) {
      expanded_traceback = isTRUE(getOption("Ciro.runtime.traceback", FALSE))
      if (expanded_traceback) {
        # evaluates in the caller frame and captures the call stack on error
        x = try_capture_stack(expr)
      } else {
        x = try(expr, silent = TRUE)
        if (inherits(x, "try-error")) {
          x = attr(x, "condition")
        }
      }
      had_error = inherits(x, "HTTPErrorRaise") || inherits(x, "error")
      if (had_error) {
        private$apply_error(x, request, response)
        return(structure(list(), class = "CiroGuardError"))
      }
      return(x)
    }
  )
)
