#' @title Creates nanonext backend for processing HTTP requests
#'
#' @description
#' Creates BackendNanonext object which starts [Application] using the
#' `nanonext` HTTP server. The server runs at the C level (NNG), is
#' cross-platform (Linux, macOS, Windows) and supports TLS and streaming (WebSocket support from nanonext is not yet exposed as a Ciro route API).
#'
#' @details
#' Requests are processed on the R main thread through the `later` event
#' loop. Handlers marked as asynchronous (see [Application] `async` /
#' `executor` arguments) are dispatched to background workers (`mirai`
#' daemons or a `mizu` pool) and the event loop keeps serving other
#' requests while the worker computes - the main thread never blocks on
#' a handler.
#'
#' Routes that need nanonext's streaming handler - asynchronous handlers and
#' routes registered with `stream = TRUE` (Server-Sent Events, NDJSON, see
#' [Stream] and [Response]`$set_stream()`) - are registered as per-route
#' streaming handlers, while synchronous routes keep the regular HTTP/1.1
#' keep-alive handler (hybrid transport). Exact and `partial` routes have
#' exact/prefix handlers; `regex` templates are covered by the static path
#' prefix before the first template segment (a template whose first segment
#' is a parameter, or a `partial` route at `/`, switches the whole server to
#' the streaming handler). When a `regex`/prefix streaming route shares a
#' prefix with synchronous routes, those synchronous routes are still
#' routed correctly but use the streaming transport for that prefix.
#' @export
#'
BackendNanonext = R6::R6Class(
  classname = "BackendNanonext",
  public = list(
    #' @description
    #' Creates BackendNanonext object.
    #' @param ... Not used at the moment.
    initialize = function(...) {
      .check_no_dots(..., .fn = "BackendNanonext$new()")
      private$headers_to_split = checkmate::assert_character(getOption("Ciro.headers.split", character()))
      private$streams = new.env(parent = emptyenv())
      invisible(self)
    },
    #' @description
    #' Starts Ciro application from the current R session.
    #' @param app [Application] object.
    #' @param port HTTP port for application.
    #' @param host Host (interface) to bind to. `"127.0.0.1"` by default.
    #' @param tls TLS configuration: path to a PEM file containing the
    #'   certificate and key, a length-2 `c(cert, key)` character vector
    #'   (paths or PEM strings), a `list(cert = , key = , pass = , auth = )`,
    #'   or a `nanonext::tls_config()` object. When provided the server serves
    #'   HTTPS instead of HTTP.
    #' @param n_workers Number of background workers started for asynchronous
    #'   handlers (`mirai` daemons or `mizu` pool). `NULL` (default) keeps the
    #'   application configuration (`Application$new(n_workers = ...)`) and
    #'   starts the workers lazily on first use. When provided, it overrides
    #'   the application setting (calling `app$start_workers()`). Ignored
    #'   when the application executor is `"sync"`.
    #' @param background Whether to launch the server in a background process
    #'   on UNIX.
    #' @param shutdown_timeout Seconds to wait for in-flight asynchronous or
    #'   deferred requests to finish when the server receives `SIGTERM` or
    #'   `SIGINT` (graceful drain). New requests during the drain receive
    #'   `503 Service Unavailable`; active streaming responses are closed when
    #'   draining ends. Default `30`.
    #' @param ready_file Optional path to a file written after the HTTP server
    #'   has successfully bound and started. Used internally by [serve()] to
    #'   avoid PID/TCP readiness races.
    #' @param ... Not used at the moment.
    #' @return [ApplicationProcess] object when `background = TRUE`.
    start = function(app, port = 8080, host = "127.0.0.1", tls = NULL,
                     n_workers = NULL, background = FALSE,
                     shutdown_timeout = 30, ready_file = NULL, ...) { # nocov start
      .check_no_dots(..., .fn = "BackendNanonext$start()")
      checkmate::assert_int(port, lower = 1L, upper = 65535L)
      checkmate::assert_string(host, min.chars = 1L)
      checkmate::assert_int(n_workers, lower = 1L, null.ok = TRUE)
      checkmate::assert_flag(background)
      checkmate::assert_number(shutdown_timeout, lower = 0, finite = TRUE)
      checkmate::assert_string(ready_file, null.ok = TRUE)

      if (length(app$endpoints) == 0L) {
        app$logger$warn("", context = "'Application' doesn't have any endpoints")
      }
      app$logger$info("", context = list(port = port, endpoints = app$endpoints))

      tls_scheme = if (is.null(tls)) "http" else "https"
      url = sprintf("%s://%s:%d", tls_scheme, host, port)

      set_request_fn = self$set_request
      convert_response_fn = self$convert_response
      app_priv = app$.__enclos_env__$private
      assign_remote_fn = function(request, req) {
        request$remote_addr = if (!is.null(req$remote_addr)) {
          as.character(req$remote_addr)[1L]
        } else NULL
        request$remote_port = if (!is.null(req$remote_port)) {
          suppressWarnings(as.integer(req$remote_port)[1L])
        } else NULL
        invisible(NULL)
      }
      process_request_fn = app_priv$process_request_internal
      metrics = app_priv$metrics_env
      private$metrics = metrics
      internal_error_response = function(request = NULL) {
        app_priv$task_error_to_response(app$HTTPError$internal_server_error(), request)
      }
      if (!isTRUE(background)) {
        on.exit({
          try(app$stop_workers(), silent = TRUE)
          try(app_priv$shutdown_worker_context(), silent = TRUE)
        }, add = TRUE)
        if (!is.null(n_workers)) {
          app$start_workers(n_workers)
        }
      }
      worker_state = if (!isTRUE(background)) {
        app_priv$ensure_coordinator_worker_state()
      } else {
        NULL
      }
      worker_plugins = if (!isTRUE(background)) {
        app_priv$coordinator_worker_plugin_states
      } else {
        NULL
      }
      max_body = app_priv$max_body
      max_streams = app_priv$max_streams
      private$max_streams = max_streams
      limit_headers = if (is.null(app_priv$max_headers)) -1L else as.integer(app_priv$max_headers)
      limit_header_bytes = if (is.null(app_priv$max_header_bytes)) -1L else as.integer(app_priv$max_header_bytes)
      limit_query_params = if (is.null(app_priv$max_query_params)) -1L else as.integer(app_priv$max_query_params)
      limit_query_bytes = if (is.null(app_priv$max_query_bytes)) -1L else as.integer(app_priv$max_query_bytes)
      max_form_params = limit_query_params
      max_multipart_parts = if (is.null(app_priv$max_multipart_parts)) -1L else as.integer(app_priv$max_multipart_parts)
      max_multipart_header_bytes = if (is.null(app_priv$max_multipart_header_bytes)) -1L else as.integer(app_priv$max_multipart_header_bytes)
      private$max_form_params = max_form_params
      private$max_multipart_parts = max_multipart_parts
      private$max_multipart_header_bytes = max_multipart_header_bytes
      has_request_limits = limit_headers >= 0L || limit_header_bytes >= 0L ||
        limit_query_params >= 0L || limit_query_bytes >= 0L
      payload_too_large_response = function() {
        app_priv$task_error_to_response(app$HTTPError$payload_too_large(), NULL)
      }
      request_header_too_large_response = function() {
        app_priv$task_error_to_response(app$HTTPError$request_header_fields_too_large(), NULL)
      }
      uri_too_long_response = function() {
        app_priv$task_error_to_response(app$HTTPError$uri_too_long(), NULL)
      }
      limit_error_response = function(lim) {
        if (lim == 1L) {
          request_header_too_large_response()
        } else {
          uri_too_long_response()
        }
      }
      service_unavailable_response = function() {
        resp = app_priv$task_error_to_response(app$HTTPError$service_unavailable(), NULL)
        resp$headers[["Retry-After"]] = "1"
        resp
      }
      app_priv$rebuild_route_ptrs()
      release_response_fn = app_priv$release_response
      stream_not_declared = function(request) {
        app$logger$error("",
          context = list(
            request_id = request$id,
            message = "handler called response$set_stream() but the route was not registered with stream = TRUE"
          )
        )
        list(
          status = 500L,
          headers = c("Content-Type" = "text/plain; charset=utf-8"),
          body = "500 Internal Server Error (streaming route not declared: use stream = TRUE)"
        )
      }
      async_misrouted = function(request) {
        app$logger$error("",
          context = list(
            request_id = request$id,
            message = "asynchronous, deferred or streaming route reached the synchronous HTTP transport"
          )
        )
        list(
          status = 500L,
          headers = c("Content-Type" = "text/plain; charset=utf-8"),
          body = "500 Internal Server Error (async/deferred route on synchronous transport)"
        )
      }

      # Shared drain state: new-request rejection once a shutdown signal has
      # been observed. In-flight async/deferred requests are counted in the
      # application metrics environment (shared with Application$metrics()).
      state = new.env(parent = emptyenv())
      state$draining = FALSE
      draining_response = Response$new(
        body = "503 Service Unavailable",
        content_type = "text/plain; charset=utf-8",
        status_code = 503L
      )
      draining_response$headers[["Connection"]] = "close"
      draining_response$headers[["Retry-After"]] = "1"
      draining_error = function() {
        list(
          status = 503L,
          headers = c(
            "Content-Type" = "text/plain; charset=utf-8",
            "Connection" = "close",
            "Retry-After" = "1"
          ),
          body = "503 Service Unavailable"
        )
      }

      # Hybrid transport: routes that need nanonext's streaming handler
      # (async handlers and streaming routes) are registered as per-route
      # handler_stream()s; everything else uses the regular keep-alive
      # handler. Applications without such routes (and legacy serialized apps
      # without route metadata) keep the regular/global-stream layouts.
      transport_specs = .route_transport_specs(app_priv$stream_routes)
      if (is.null(transport_specs)) {
        use_global_stream = isTRUE(app$async_enabled) || isTRUE(app$stream_enabled)
        stream_specs = list()
      } else {
        use_global_stream = isTRUE(transport_specs$global)
        stream_specs = transport_specs$specs
      }
      use_specific_streams = !use_global_stream && length(stream_specs) > 0L
      need_stream = use_global_stream || use_specific_streams
      need_regular = !use_global_stream

      if (need_stream) {
      # streaming handler: the callback returns immediately; async handlers
      # register completion callbacks that send the response later from the
      # event loop (true concurrency - the synchronous handler contract of
      # nanonext would force the callback to block until the worker finishes),
      # and streaming handlers push chunks from a producer function. Note:
      # nanonext hijacks streaming connections, so these responses use
      # chunked encoding and no HTTP keep-alive.
      handle_stream_request = function(conn, req) {
        if (isTRUE(state$draining)) {
          metrics$rejected_503 = metrics$rejected_503 + 1L
          return(private$send_response(conn, draining_response))
        }
        if (has_request_limits) {
          lim = cpp_check_request_limits(
            req, limit_headers, limit_header_bytes,
            limit_query_params, limit_query_bytes
          )
          if (lim != 0L) {
            return(private$send_response(conn, limit_error_response(lim)))
          }
        }
        if (!is.null(max_body) && length(req$body) > max_body) {
          return(private$send_response(conn, payload_too_large_response()))
        }
        request = set_request_fn(req)
        shared_list = app_priv$shared_list
        if (length(shared_list) > 0L) {
          request$context$shared = shared_list
        }
        result = tryCatch(process_request_fn(request), error = function(e) e)
        if (inherits(result, "condition")) {
          app$logger$error("",
            context = list(request_id = request$id, message = conditionMessage(result))
          )
          return(private$dispatch_response(conn, internal_error_response(request), app, request))
        }
        if (inherits(result, "CiroBatchItem")) {
          batch_state = result$state
          batch_request = .coord_request(result)
          batch_state$on_complete = function(response) {
            if (is.null(response)) {
              response = internal_error_response(batch_request)
            }
            on.exit(release_response_fn(response), add = TRUE)
            private$dispatch_response(conn, response, app, batch_request)
            invisible(NULL)
          }
          app_priv$deliver_batch_item(result)
          return(invisible())
        }
        if (inherits(result, "CiroTask")) {
          task_state = result$state
          task_request_obj = .coord_request(result)
          finish_task = function(value) {
            if (isTRUE(task_state$done)) {
              return(invisible())
            }
            task_state$done = TRUE
            if (is.function(task_state$timer)) {
              try(task_state$timer(), silent = TRUE)
              task_state$timer = NULL
            }
            response = try(app$finalize_task(result, value), silent = TRUE)
            if (inherits(response, "try-error")) {
              response = internal_error_response(task_request_obj)
            }
            on.exit(release_response_fn(response), add = TRUE)
            private$dispatch_response(conn, response, app, task_request_obj)
            invisible()
          }
          timeout_task = function() {
            if (isTRUE(task_state$done)) {
              return(invisible())
            }
            task_state$done = TRUE
            task_state$timer = NULL
            if (isTRUE(.executor_capabilities(result$executor)$cancel)) {
              try(.executor_cancel(result$executor, result$task), silent = TRUE)
            }
            response = try(app_priv$timeout_task(result), silent = TRUE)
            if (inherits(response, "try-error")) {
              response = internal_error_response(task_request_obj)
            }
            on.exit(release_response_fn(response), add = TRUE)
            private$dispatch_response(conn, response, app, task_request_obj)
            invisible()
          }
          reg_error = NULL
          ok = tryCatch({
            .when_task_done(
              result$task,
              result$executor,
              on_fulfilled = finish_task,
              on_rejected = finish_task
            )
            TRUE
          }, error = function(e) {
            app$logger$error("",
              context = list(request_id = request$id, message = conditionMessage(e))
            )
            reg_error <<- e
            FALSE
          })
          if (!ok) {
            finish_task(reg_error)
          } else if (!is.null(result$timeout) && !isTRUE(task_state$done)) {
            delay = if (is.null(result$deadline)) {
              result$timeout
            } else {
              max(0, result$deadline - as.numeric(Sys.time()))
            }
            cancel = later::later(timeout_task, delay)
            if (isTRUE(task_state$done)) {
              try(cancel(), silent = TRUE)
            } else {
              task_state$timer = cancel
            }
          }
          return(invisible())
        }
        if (inherits(result, "CiroDeferred")) {
          def_state = result$state
          deferred_request_obj = result$request
          finish_deferred = function(value) {
            if (isTRUE(def_state$completed)) {
              return(invisible())
            }
            if (is.function(def_state$timer)) {
              try(def_state$timer(), silent = TRUE)
              def_state$timer = NULL
            }
            response = try(app$finalize_deferred(result, value), silent = TRUE)
            if (inherits(response, "try-error")) {
              response = internal_error_response(deferred_request_obj)
            }
            on.exit(release_response_fn(response), add = TRUE)
            private$dispatch_response(conn, response, app, deferred_request_obj)
            invisible()
          }
          timeout_deferred = function() {
            if (isTRUE(def_state$completed)) {
              return(invisible())
            }
            def_state$timer = NULL
            response = try(app_priv$timeout_deferred(result), silent = TRUE)
            if (inherits(response, "try-error")) {
              response = internal_error_response(deferred_request_obj)
            }
            on.exit(release_response_fn(response), add = TRUE)
            private$dispatch_response(conn, response, app, deferred_request_obj)
            invisible()
          }
          reg_error = NULL
          ok = tryCatch({
            promises::then(
              result$promise,
              onFulfilled = function(value) finish_deferred(value),
              onRejected = function(error) finish_deferred(error)
            )
            TRUE
          }, error = function(e) {
            app$logger$error("",
              context = list(request_id = request$id, message = conditionMessage(e))
            )
            reg_error <<- e
            FALSE
          })
          if (!ok) {
            finish_deferred(reg_error)
          } else if (!is.null(result$timeout) && !isTRUE(def_state$completed)) {
            delay = if (is.null(result$deadline)) {
              result$timeout
            } else {
              max(0, result$deadline - as.numeric(Sys.time()))
            }
            cancel = later::later(timeout_deferred, delay)
            if (isTRUE(def_state$completed)) {
              try(cancel(), silent = TRUE)
            } else {
              def_state$timer = cancel
            }
          }
          return(invisible())
        }
        on.exit(release_response_fn(result), add = TRUE)
        private$dispatch_response(conn, result, app, request)
        invisible()
      }
      stream_handler_fn = function(conn, req) {
        tryCatch(
          handle_stream_request(conn, req),
          error = function(e) {
            app$logger$error("",
              context = list(message = conditionMessage(e))
            )
            tryCatch(
              private$send_response(conn, internal_error_response(NULL)),
              error = function(e2) private$send_fallback_error(conn)
            )
            invisible(NULL)
          }
        )
      }
      on_close_fn = function(conn) private$close_stream(conn$id)
      }

      if (need_regular) {
      # synchronous routes use the regular handler. Responses keep the
      # HTTP/1.1 connection alive (no hijack), which is faster for light
      # endpoints.
      request_pool = NULL
      headers_to_split = private$headers_to_split
      apply_error_fn = app_priv$apply_error
      miss_error_fn = app_priv$miss_error
      record_wire = function(wire) {
        if (is.list(wire) && !is.null(wire$status)) {
          status = wire$status
          if (is.numeric(status) && length(status) == 1L && !is.na(status)) {
            if (status >= 500L) {
              metrics$status_5xx = metrics$status_5xx + 1L
            } else if (status >= 400L) {
              metrics$status_4xx = metrics$status_4xx + 1L
            }
          }
        }
        wire
      }
      sync_handler_impl = function(req) {
        if (isTRUE(state$draining)) {
          metrics$rejected_503 = metrics$rejected_503 + 1L
          metrics$status_5xx = metrics$status_5xx + 1L
          return(draining_error())
        }
        if (has_request_limits) {
          lim = cpp_check_request_limits(
            req, limit_headers, limit_header_bytes,
            limit_query_params, limit_query_bytes
          )
          if (lim != 0L) {
            resp = limit_error_response(lim)
            wire = cpp_wire_response(resp)
            if (is.null(wire)) {
              wire = convert_response_fn(resp)
            }
            return(record_wire(wire))
          }
        }
        if (!is.null(max_body) && length(req$body) > max_body) {
          resp = payload_too_large_response()
          wire = cpp_wire_response(resp)
          if (is.null(wire)) {
            wire = convert_response_fn(resp)
          }
          return(record_wire(wire))
        }
        if (is.null(request_pool)) {
          request_pool <<- Request$new()
        }
        request = request_pool
        if (!is.null(req$remote_addr) || !is.null(req$remote_port) ||
            !is.null(request$remote_addr) || !is.null(request$remote_port)) {
          assign_remote_fn(request, req)
        }
        response = app_priv$response
        res = tryCatch(
          cpp_http_sync(req, request, response, app, app_priv, headers_to_split,
                        worker_state, worker_plugins, app_priv$shared_list),
          error = function(e) {
            apply_error_fn(e, request, response)
            -1L
          }
        )
        if (is.list(res)) {
          return(record_wire(res))
        }
        if (is.null(res) || (is.integer(res) && res == 4L)) {
          cpp_set_request(
            request, req, headers_to_split,
            max_form_params, max_multipart_parts, max_multipart_header_bytes
          )
          result = process_request_fn(request)
          if (inherits(result, c("CiroTask", "CiroDeferred", "CiroBatchItem"))) {
            return(record_wire(async_misrouted(request)))
          }
          wire = cpp_wire_response(result)
          if (is.null(wire)) {
            if (!is.null(result$stream)) {
              return(record_wire(stream_not_declared(request)))
            }
            wire = convert_response_fn(result)
          }
          return(record_wire(wire))
        }
        if (res == 6L || res == 7L) {
          return(record_wire(async_misrouted(request)))
        }
        if (res == 2L || res == 3L) {
          apply_error_fn(miss_error_fn(request), request, response)
        } else if (res == 1L) {
          tryCatch(
            app_priv$mw_response_funs[[1L]](request, response),
            error = function(e) apply_error_fn(e, request, response)
          )
        }
        wire = if (res == 5L) NULL else cpp_wire_response(response)
        if (is.null(wire)) {
          if (!is.null(response$stream)) {
            return(record_wire(stream_not_declared(request)))
          }
          wire = convert_response_fn(response)
        }
        record_wire(wire)
      }
      sync_handler_fn = function(req) {
        tryCatch(
          sync_handler_impl(req),
          error = function(e) {
            app$logger$error("", context = list(message = conditionMessage(e)))
            record_wire(list(
              status = 500L,
              headers = c("Content-Type" = "text/plain; charset=utf-8"),
              body = "500 Internal Server Error"
            ))
          }
        )
      }
      }

      if (use_global_stream) {
        srv_handlers = list(
          nanonext::handler_stream("/", stream_handler_fn, on_close = on_close_fn,
                                   method = "*", prefix = TRUE)
        )
      } else {
        srv_handlers = list(
          nanonext::handler("/", sync_handler_fn, method = "*", prefix = TRUE)
        )
        if (use_specific_streams) {
          for (spec in stream_specs) {
            # nanonext's prefix matching is segment based and expects no
            # trailing slash ("/api" matches "/api" and "/api/x")
            nng_path = spec$path
            if (isTRUE(spec$prefix) && nchar(nng_path) > 1L) {
              nng_path = sub("/+$", "", nng_path)
            }
            srv_handlers[[length(srv_handlers) + 1L]] = nanonext::handler_stream(
              nng_path, stream_handler_fn, on_close = on_close_fn,
              method = spec$method, prefix = isTRUE(spec$prefix)
            )
          }
        }
      }
      if (isTRUE(background)) {
        # spawn a fresh R process (no fork) running a copy of the app through
        # the same packaged worker entry point used by serve()
        bg_dir = tempfile("ciro-bg-")
        dir.create(bg_dir, recursive = TRUE, showWarnings = FALSE)
        app_file = file.path(bg_dir, "app.rds")
        saveRDS(app, app_file)
        bg_pid_file = file.path(bg_dir, "worker.pid")
        bg_ready_file = file.path(bg_dir, "worker.ready")
        spec = list(
          app_file = app_file,
          port = port,
          host = host,
          n_workers = n_workers,
          log_level = NULL,
          backend = self,
          extra = c(list(tls = tls), list(...)),
          shutdown_timeout = shutdown_timeout,
          pid_file = bg_pid_file,
          ready_file = bg_ready_file
        )
        spec_file = file.path(bg_dir, "spec.rds")
        saveRDS(spec, spec_file)
        script = file.path(bg_dir, "worker.R")
        writeLines("Ciro:::serve_worker(commandArgs(trailingOnly = TRUE)[1L])", script)
        log_file = file.path(bg_dir, "worker.log")
        system2(
          file.path(R.home("bin"), "Rscript"),
          args = c(shQuote(script), shQuote(spec_file)),
          stdout = log_file, stderr = log_file, wait = FALSE
        )
        deadline = Sys.time() + 15
        ready = FALSE
        while (Sys.time() < deadline) {
          if (file.exists(bg_ready_file) && file.exists(bg_pid_file)) {
            pid_try = suppressWarnings(as.integer(
              tryCatch(readLines(bg_pid_file, warn = FALSE)[1L],
                       error = function(e) NA_character_)
            ))
            if (!is.na(pid_try) && isTRUE(suppressWarnings(tools::pskill(pid_try, 0L)))) {
              ready = TRUE
              break
            }
          }
          Sys.sleep(0.1)
        }
        if (!isTRUE(ready)) {
          if (file.exists(bg_pid_file)) {
            pid_try = suppressWarnings(as.integer(
              tryCatch(readLines(bg_pid_file, warn = FALSE)[1L],
                       error = function(e) NA_character_)
            ))
            if (!is.na(pid_try)) try(tools::pskill(pid_try, 15L), silent = TRUE)
          }
          stop("background server failed to start; see ", log_file, call. = FALSE)
        }
        pid = as.integer(readLines(bg_pid_file, warn = FALSE)[1L])
        return(ApplicationProcess$new(pid))
      }
      tls = .normalize_tls(tls)
      server = nanonext::http_server(
        url = url,
        handlers = srv_handlers,
        tls = tls
      )
      server$start()
      if (!is.null(ready_file)) {
        tryCatch(writeLines(as.character(Sys.getpid()), ready_file),
                 error = function(e) NULL)
      }
      cat(sprintf("Serving at %s - press Ctrl+C to stop\n", url))
      cpp_install_shutdown_handler()
      on.exit(try(cpp_uninstall_shutdown_handler(), silent = TRUE), add = TRUE)
      on.exit(try(private$close_all_streams(), silent = TRUE), add = TRUE)
      on.exit(try(server$close(), silent = TRUE), add = TRUE)
      drain_deadline = NA_real_
      repeat {
        later::run_now(0.05)
        if (!isTRUE(state$draining) && cpp_shutdown_requested()) {
          state$draining = TRUE
          drain_deadline = as.numeric(Sys.time()) + shutdown_timeout
          app$logger$info(
            "",
            context = sprintf(
              "shutdown requested - draining %d in-flight request(s) and %d active stream(s)",
              metrics$in_flight, private$stream_count
            )
          )
          try(app_priv$flush_batches(), silent = TRUE)
        }
        if (isTRUE(state$draining)) {
          active_streams = private$stream_count
          if (metrics$in_flight == 0L && active_streams == 0L) {
            later::run_now(0.02)
            break
          }
          if (as.numeric(Sys.time()) >= drain_deadline) {
            app$logger$warn(
              "",
              context = sprintf(
                "shutdown timeout reached with %d in-flight request(s) and %d active stream(s)",
                metrics$in_flight, active_streams
              )
            )
            try(app$stop_workers(timeout = 0.1), silent = TRUE)
            break
          }
        }
      }
      private$close_all_streams()
      return(invisible(server))
    }, # nocov end
    #' @description
    #' Parse nanonext HTTP request and construct [Request] object.
    #' @param req List received from the nanonext HTTP handler: contains
    #'   `method`, `uri`, `headers` (named character vector) and `body`
    #'   (raw vector).
    #' @return [Request] object.
    set_request = function(req) {
      request = private$request_pool
      if (is.null(request)) {
        request = Request$new()
        private$request_pool = request
      }
      cpp_set_request(
        request, req, private$headers_to_split,
        if (is.null(private$max_form_params)) -1L else as.integer(private$max_form_params),
        if (is.null(private$max_multipart_parts)) -1L else as.integer(private$max_multipart_parts),
        if (is.null(private$max_multipart_header_bytes)) -1L else as.integer(private$max_multipart_header_bytes)
      )
      if (!is.null(req$remote_addr) || !is.null(req$remote_port) ||
          !is.null(request$remote_addr) || !is.null(request$remote_port)) {
        request$remote_addr = if (!is.null(req$remote_addr)) {
          as.character(req$remote_addr)[1L]
        } else NULL
        request$remote_port = if (!is.null(req$remote_port)) {
          suppressWarnings(as.integer(req$remote_port)[1L])
        } else NULL
      }
      return(request)
    },
    #' @description
    #' Convert [Response] object to the structure consumed by the nanonext
    #'   HTTP server.
    #' @param response [Response] object.
    #' @return List with `status` (integer), `headers` (named character
    #'   vector) and `body` (character or raw vector).
    convert_response = function(response) {
      fast = cpp_wire_response(response)
      if (!is.null(fast)) {
        return(fast)
      }
      body = response$body
      status = response$status_code
      if (is.null(status) || is.na(status)) {
        status = 200L
      } else {
        status = as.integer(status)
      }

      headers = character(0)
      if (length(response$headers) > 0L) {
        for (hname in names(response$headers)) {
          assert_http_header_name(hname)
        }
        headers = vapply(
          response$headers,
          function(x) {
            vals = as.character(x)
            for (v in vals) assert_http_header_value(v)
            paste(vals, collapse = ", ")
          },
          FUN.VALUE = character(1)
        )
        names(headers) = names(response$headers)
      }
      if (length(response$cookies) > 0L) {
        cookies = cpp_format_cookies(as.list(response$cookies))
        cookies = strsplit(cookies, "\r\n", fixed = TRUE)[[1L]]
        cookies = sub("^Set-Cookie: ", "", cookies)
        # RFC 6265: multiple Set-Cookie headers must not be combined with ","
        # (expires dates contain commas). nanonext collapses duplicate header
        # names, so the validated cookie lines are emitted as one header value
        # containing CRLF separators (cookie fields are control-character free).
        headers = c(headers, c("Set-Cookie" = paste(cookies, collapse = "\r\n")))
      }

      body_forbidden = status < 200L || status == 204L || status == 304L
      if (body_forbidden) {
        body = character()
      }

      # serve file bodies "as is" (no encoding applied)
      if (!body_forbidden && is_string(body)) {
        body_name = names(body)
        if (isTRUE(body_name %in% c("file", "tmpfile"))) {
          fl = unname(body)
          if (!file.exists(fl)) {
            return(list(
              status = 500L,
              headers = c("Content-Type" = "text/plain; charset=utf-8"),
              body = "500 Internal Server Error (file not found)"
            ))
          }
          body = readBin(fl, what = "raw", n = file.info(fl)$size)
          if (identical(body_name, "tmpfile")) {
            unlink(fl)
          }
        }
      }
      if (is.null(body)) {
        body = character()
      }

      if (is.raw(body) || is.character(body)) {
        if (!"Content-Type" %in% names(headers) &&
            !"content-type" %in% tolower(names(headers)) &&
            is_string(response$content_type)) {
          assert_http_header_value(response$content_type, "content type")
          headers = c(c("Content-Type" = response$content_type), headers)
        }
        # nanonext does not set Content-Length for empty bodies, which makes
        # keep-alive clients wait forever (no termination signal on the wire)
        if (!body_forbidden &&
            (length(body) == 0L || (is_string(body) && !nzchar(body)))) {
          headers = c(headers, c("Content-Length" = "0"))
        }
        return(list(status = status, headers = headers, body = body))
      }
      return(list(
        status = 500L,
        headers = c("Content-Type" = "text/plain; charset=utf-8"),
        body = "500 Internal Server Error (body is not character or raw)"
      ))
    }
  ),
  private = list(
    headers_to_split = NULL,
    request_pool = NULL,
    streams = NULL,
    stream_count = 0L,
    max_streams = NULL,
    max_form_params = NULL,
    max_multipart_parts = NULL,
    max_multipart_header_bytes = NULL,
    metrics = NULL,
    record_status = function(status) {
      metrics = private$metrics
      if (is.null(metrics) || is.null(status) ||
          !is.numeric(status) || length(status) != 1L || is.na(status)) {
        return(invisible(NULL))
      }
      if (status >= 500L) {
        metrics$status_5xx = metrics$status_5xx + 1L
      } else if (status >= 400L) {
        metrics$status_4xx = metrics$status_4xx + 1L
      }
      invisible(NULL)
    },
    send_fallback_error = function(conn) {
      tryCatch({
        conn$set_status(500L)
        conn$set_header("Content-Type", "text/plain; charset=utf-8")
        conn$set_header("Connection", "close")
        conn$send("500 Internal Server Error")
      }, error = function(e) NULL)
      try(conn$close(), silent = TRUE)
      invisible(NULL)
    },
    send_response = function(conn, response) {
      if (inherits(response, "Response")) {
        private$record_status(response$status_code)
      } else {
        private$record_status(500L)
      }
      wire = tryCatch({
        if (!inherits(response, "Response")) {
          stop("not a Response object", call. = FALSE)
        }
        self$convert_response(response)
      }, error = function(e) NULL)
      if (is.null(wire) || !is.list(wire)) {
        wire = list(
          status = 500L,
          headers = c("Content-Type" = "text/plain; charset=utf-8",
                      "Connection" = "close"),
          body = "500 Internal Server Error"
        )
      }
      status = wire$status
      if (is.null(status) || !is.numeric(status) || length(status) != 1L || is.na(status)) {
        status = 500L
      }
      headers = wire$headers
      if (is.null(headers)) {
        headers = character(0)
      }
      # chunked transfer encoding is managed by the server - these headers
      # must not be forwarded
      headers = headers[!tolower(names(headers)) %in% c("content-length", "transfer-encoding")]
      # streaming handler connections are closed after each response: tell
      # HTTP/1.1 clients not to reuse them (avoids races on closed sockets)
      if (!"connection" %in% tolower(names(headers))) {
        headers = c(headers, c("Connection" = "close"))
      }
      body = wire$body
      if (is.null(body)) {
        body = ""
      }
      if (is.character(body)) {
        body = paste0(body, collapse = "")
      }
      tryCatch({
        conn$set_status(as.integer(status))
        for (i in seq_along(headers)) {
          conn$set_header(names(headers)[[i]], headers[[i]])
        }
        conn$send(body)
      }, error = function(e) NULL)
      try(conn$close(), silent = TRUE)
      invisible()
    },
    dispatch_response = function(conn, response, app, request = NULL) {
      if (is.null(response$stream)) {
        private$send_response(conn, response)
      } else {
        max_streams = private$max_streams
        if (!is.null(max_streams) && private$stream_count >= max_streams) {
          if (!is.null(private$metrics)) {
            private$metrics$rejected_503 = private$metrics$rejected_503 + 1L
          }
          resp = app$.__enclos_env__$private$task_error_to_response(
            app$HTTPError$service_unavailable(), NULL
          )
          resp$headers[["Retry-After"]] = "1"
          private$send_response(conn, resp)
          return(invisible())
        }
        private$start_stream(conn, response, app, request)
      }
      invisible()
    },
    stream_wire = function(response) {
      headers = character(0)
      if (length(response$headers) > 0L) {
        for (hname in names(response$headers)) {
          assert_http_header_name(hname)
        }
        headers = vapply(
          response$headers,
          function(x) {
            vals = as.character(x)
            for (v in vals) assert_http_header_value(v)
            paste(vals, collapse = ", ")
          },
          FUN.VALUE = character(1)
        )
        names(headers) = names(response$headers)
      }
      if (length(response$cookies) > 0L) {
        cookies = cpp_format_cookies(as.list(response$cookies))
        cookies = strsplit(cookies, "\r\n", fixed = TRUE)[[1L]]
        cookies = sub("^Set-Cookie: ", "", cookies)
        # see convert_response(): CRLF-separated validated Set-Cookie lines
        headers = c(headers, c("Set-Cookie" = paste(cookies, collapse = "\r\n")))
      }
      if (!"content-type" %in% tolower(names(headers)) &&
          is_string(response$content_type)) {
        assert_http_header_value(response$content_type, "content type")
        headers = c(c("Content-Type" = response$content_type), headers)
      }
      headers = headers[!tolower(names(headers)) %in% c("content-length", "transfer-encoding")]
      if (!"connection" %in% tolower(names(headers))) {
        headers = c(headers, c("Connection" = "close"))
      }
      status = response$status_code
      if (is.null(status) || is.na(status)) {
        status = 200L
      }
      list(status = as.integer(status), headers = headers)
    },
    start_stream = function(conn, response, app, request = NULL) {
      wire = private$stream_wire(response)
      stream = Stream$new(conn = conn, status = wire$status, headers = wire$headers)
      key = as.character(stream$id)
      private$streams[[key]] = stream
      private$stream_count = private$stream_count + 1L
      stream$on_close(function() {
        if (exists(key, envir = private$streams, inherits = FALSE)) {
          rm(list = key, envir = private$streams)
          if (private$stream_count > 0L) {
            private$stream_count = private$stream_count - 1L
          }
        }
        invisible(NULL)
      })
      failed_before_sent = FALSE
      tryCatch(
        response$stream(stream),
        error = function(e) {
          app$logger$error(
            "",
            context = list(
              request_id = if (is.null(request)) NULL else request$id,
              message = conditionMessage(e)
            )
          )
          if (!isTRUE(stream$closed)) {
            if (isTRUE(stream$sent)) {
              # headers already transmitted: just terminate the stream
              try(stream$close(), silent = TRUE)
            } else {
              # nothing was transmitted yet - replace the stream with a
              # regular 500 response
              try(stream$abort(), silent = TRUE)
              failed_before_sent <<- TRUE
              internal_error = app$.__enclos_env__$private$task_error_to_response(
                app$HTTPError$internal_server_error(), request
              )
              private$send_response(conn, internal_error)
            }
          }
          invisible(NULL)
        }
      )
      if (!isTRUE(failed_before_sent)) {
        private$record_status(wire$status)
      }
      invisible()
    },
    close_all_streams = function() {
      streams = private$streams
      if (is.null(streams)) {
        return(invisible(NULL))
      }
      keys = ls(streams, all.names = TRUE)
      if (length(keys) == 0L) {
        return(invisible(NULL))
      }
      for (key in keys) {
        stream = tryCatch(get(key, envir = streams, inherits = FALSE), error = function(e) NULL)
        if (!is.null(stream)) {
          try(stream$close(), silent = TRUE)
        }
      }
      invisible(NULL)
    },
    close_stream = function(conn_id) {
      key = as.character(conn_id)
      if (exists(key, envir = private$streams, inherits = FALSE)) {
        stream = get(key, envir = private$streams, inherits = FALSE)
        try(stream$close(), silent = TRUE)
      }
      invisible()
    }
  )
)

#' @title Creates ApplicationProcess object
#'
#' @description
#' Creates ApplicationProcess to hold PID of a running application started
#' in background mode by `BackendNanonext$start(background = TRUE)`.
#' @export
#'
ApplicationProcess = R6::R6Class(
  classname = "ApplicationProcess",
  public = list(
    #' @field pid Process identificator.
    pid = NULL,
    #' @description
    #' Creates ApplicationProcess object
    #' @param pid Process identificator.
    initialize = function(pid) {
      self$pid = pid
    },
    #' @description
    #' Send signal to process.
    #' @param signal Signal code.
    kill = function(signal = 15L) {
      child_pids = character(0)
      if (.Platform$OS.type != "windows") {
        child_pids = suppressWarnings(system(sprintf("pgrep -P %s", self$pid), intern = TRUE))
      }
      tools::pskill(c(self$pid, child_pids), signal)
      invisible(NULL)
    }
  )
)
