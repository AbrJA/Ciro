# Middleware and response-pipeline collaborator for Application.

.pipeline_append_middleware = function(app, private, mw) {
  checkmate::assert_r6(mw, classes = "Middleware")
  private$middleware = append(private$middleware, mw)
  private$mw_ids = c(private$mw_ids, mw$id)
  private$mw_request_funs = c(private$mw_request_funs, list(mw$process_request))
  private$mw_response_funs = c(private$mw_response_funs, list(mw$process_response))
  private$default_mw = FALSE
  n = length(private$middleware)
  stages = vapply(private$middleware, function(m) {
    st = tryCatch(m$stage, error = function(e) NULL)
    if (!is.character(st) || length(st) != 1L || is.na(st)) "default" else st
  }, character(1))
  ranks = match(stages, c("pre", "default", "post_encode"))
  ranks[is.na(ranks)] = 2L
  ids = seq_len(n)
  private$mw_request_order = order(ranks, ids, method = "radix")
  private$mw_response_order = order(ranks, -ids, method = "radix")
  invisible(app)
}

.pipeline_copy_response = function(response) {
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
  res
}

.pipeline_adopt_response = function(response, returned) {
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
}

.pipeline_maybe_detach_response = function(private, response) {
  if (isTRUE(private$detach_responses) && inherits(response, "Response")) {
    return(.pipeline_copy_response(response))
  }
  response
}

.pipeline_run_default_response_middleware = function(app, private, request, response) {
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
}

.pipeline_apply_error = function(app, private, x, request, response) {
  if (inherits(x, "HTTPErrorRaise")) {
    x = x$response
  } else if (inherits(x, "error") || inherits(x, "condition")) {
    msg = tryCatch(conditionMessage(x), error = function(e) "")
    if (is.character(msg) && length(msg) == 1L &&
        msg %in% c("too many form parameters", "too many multipart parts",
                   "multipart header too large")) {
      x = app$HTTPError$payload_too_large(body = msg)
    } else {
      app$logger$error(
        "",
        context = list(
          request_id = if (is.null(request)) NULL else request$id,
          message = get_traceback(x)
        )
      )
      x = app$HTTPError$internal_server_error()
    }
  }
  if (!inherits(x, "Response")) {
    x = app$HTTPError$internal_server_error()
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
    response$body = app$HTTPError$encode(x$body)
    response$encode = identity
  }
  invisible(NULL)
}

.pipeline_run_response_phase = function(app, private, request, response, mw_called,
                                        log_debug = NULL, log_trace = NULL,
                                        expanded = NULL) {
  .validate_response_schema(request, response, private)
  if (is.null(log_debug) || is.null(log_trace)) {
    logger = app$logger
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
    order_ids = private$mw_response_order
    if (is.null(order_ids) || length(order_ids) == 0L) {
      order_ids = rev(seq_along(resp_funs))
    }
    order_ids = order_ids[order_ids %in% mw_called]
    for (id in order_ids) {
      if (log_trace) {
        app$logger$trace(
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
    app$logger$debug(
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
  invisible(TRUE)
}
