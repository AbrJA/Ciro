# Task coordination helpers for asynchronous, deferred and batch requests.
# All response finalization goes through .coord_finalize_async() so request
# release, metrics accounting and late-result guarding stay in one place.

# Creates a task/batch state environment whose final_response binding swaps to
# a detached reconstruction after the pooled Response has been released.
.coord_new_state = function() {
  state = new.env(parent = emptyenv())
  state$completed = FALSE
  state$done = FALSE
  state$.final_response = NULL
  state$.final_snapshot = NULL
  state$.final_released = FALSE
  state$timer = NULL
  state$released = FALSE
  state$delivered = FALSE
  state$pool_request = FALSE
  state$on_complete = NULL
  st = state
  makeActiveBinding("final_response", function(value) {
    if (!missing(value)) {
      st$.final_response = value
      st$.final_snapshot = NULL
      st$.final_released = FALSE
      return(invisible(NULL))
    }
    if (isTRUE(st$.final_released)) {
      return(.response_from_data(st$.final_snapshot))
    }
    st$.final_response
  }, state)
  state
}

.coord_new_record = function(fields, request, req_data, class_name) {
  rec = new.env(parent = emptyenv())
  for (nm in names(fields)) {
    assign(nm, fields[[nm]], envir = rec)
  }
  rec$.request = request
  rec$.request_data = req_data
  rec$.request_released = FALSE
  r = rec
  makeActiveBinding("request", function(value) {
    if (!missing(value)) {
      r$.request = value
      r$.request_released = FALSE
      return(invisible(NULL))
    }
    state = tryCatch(r$state, error = function(e) NULL)
    if (isTRUE(r$.request_released) ||
        (!is.null(state) && isTRUE(state$released))) {
      req = Request$new()
      cpp_fill_request_from_data(req, r$.request_data)
      return(req)
    }
    r$.request
  }, rec)
  class(rec) = class_name
  rec
}

.coord_request = function(record) {
  if (is.environment(record) && exists(".request", envir = record, inherits = FALSE)) {
    return(get(".request", envir = record, inherits = FALSE))
  }
  record$request
}

.coord_finalize_async = function(app, private, request, response, mw_called,
                                 state = NULL, exit_metrics = TRUE) {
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
    if (isTRUE(attr(final, ".ciro_pooled", exact = TRUE))) {
      attr(final, ".ciro_pool_state") = state
    }
    state$final_response = final
  }
  final
}

.coord_complete_task = function(app, private, task, value, pooled_response = FALSE) {
  state = task$state
  if (!is.null(state) && isTRUE(state$completed)) {
    if (!is.null(state$final_response)) {
      return(state$final_response)
    }
    return(private$apply_request_id(.coord_request(task), app$HTTPError$gateway_timeout()))
  }
  if (inherits(value, "errorValue") && length(value) == 1L &&
      !is.na(as.integer(value)) && as.integer(value) == 5L) {
    return(private$timeout_task(task))
  }
  if (!is.null(state)) {
    state$completed = TRUE
  }
  request = .coord_request(task)
  response = tryCatch({
    worker_down = .executor_is_worker_unavailable(task$executor, value)
    if (worker_down) {
      private$rehydrate_executor(task$executor, task$worker_generation)
      app$logger$warn("", context = list(
        request_id = request$id,
        message = paste("worker unavailable:", .executor_error_message(value))
      ))
      private$worker_unavailable_response(request)
    } else {
      private$value_to_response(value, request, pooled_response)
    }
  }, error = function(e) private$task_error_to_response(e, request))
  private$finalize_async_response(request, response, task$mw_called, state)
}

.coord_timeout_task = function(app, private, task) {
  state = task$state
  if (!is.null(state) && isTRUE(state$completed)) {
    if (!is.null(state$final_response)) {
      return(state$final_response)
    }
    return(private$apply_request_id(.coord_request(task), app$HTTPError$gateway_timeout()))
  }
  if (!is.null(state)) {
    state$completed = TRUE
  }
  request = .coord_request(task)
  response = tryCatch({
    if (!private$executor_has_workers(task$executor)) {
      private$rehydrate_executor(task$executor, task$worker_generation)
      app$logger$warn("", context = list(
        request_id = request$id,
        message = "worker unavailable: no live workers at timeout"
      ))
      private$worker_unavailable_response(request)
    } else {
      private$metrics_env$timeouts_504 = private$metrics_env$timeouts_504 + 1L
      private$task_error_to_response(app$HTTPError$gateway_timeout(), request)
    }
  }, error = function(e) private$task_error_to_response(e, request))
  private$finalize_async_response(request, response, task$mw_called, state)
}

.coord_timeout_deferred = function(app, private, deferred) {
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
  private$apply_error(app$HTTPError$gateway_timeout(), request, response)
  private$finalize_async_response(request, response, deferred$mw_called, state)
}

.coord_acquire_task_request = function(req_data, private, pooled = FALSE) {
  request = NULL
  if (isTRUE(pooled)) {
    pool = private$async_request_pool
    n = length(pool)
    if (n > 0L) {
      request = pool[[n]]
      pool[[n]] = NULL
      private$async_request_pool = pool
    }
  }
  if (is.null(request)) request = Request$new()
  cpp_fill_request_from_data(request, req_data)
  request
}

.coord_release_task_request = function(private, request, state = NULL) {
  if (!is.null(state)) {
    if (isTRUE(state$released)) return(invisible(NULL))
    state$released = TRUE
    if (isTRUE(state$pool_request)) {
      pool = private$async_request_pool
      if (length(pool) < 256L) {
        pool[[length(pool) + 1L]] = request
        private$async_request_pool = pool
      }
    }
  }
  invisible(NULL)
}

.coord_acquire_pooled_response = function(data) {
  .response_from_data(data)
}

.coord_acquire_task_response = function(data, private) {
  response = NULL
  pool = private$async_response_pool
  n = length(pool)
  if (n > 0L) {
    response = pool[[n]]
    pool[[n]] = NULL
    private$async_response_pool = pool
  }
  if (is.null(response)) response = Response$new()
  cpp_fill_response_from_data(response, data)
  attr(response, ".ciro_pooled") = TRUE
  response
}

.coord_release_response = function(private, response) {
  if (!isTRUE(attr(response, ".ciro_pooled", exact = TRUE))) {
    return(invisible(NULL))
  }
  state = attr(response, ".ciro_pool_state", exact = TRUE)
  if (!is.null(state) && is.environment(state)) {
    tryCatch({
      state$.final_snapshot = cpp_response_to_data(response)
      state$.final_released = TRUE
    }, error = function(e) NULL)
  }
  attr(response, ".ciro_pooled") = NULL
  attr(response, ".ciro_pool_state") = NULL
  pool = private$async_response_pool
  if (length(pool) < 256L) {
    pool[[length(pool) + 1L]] = response
    private$async_response_pool = pool
  }
  invisible(NULL)
}

.coord_value_to_response = function(app, private, value, request,
                                    pooled_response = FALSE) {
  if (inherits(value, "try-error") || inherits(value, "condition") ||
      mirai::is_error_value(value)) {
    return(private$task_error_to_response(value, request))
  }
  if (inherits(value, "CiroDaemonError")) {
    app$logger$error("",
      context = list(
        request_id = request$id,
        message = paste(value$message, deparse(value$call), collapse = "\n")
      )
    )
    return(app$HTTPError$internal_server_error())
  }
  if (!is.list(value)) {
    app$logger$error("",
      context = list(
        request_id = request$id,
        message = sprintf(
          "worker returned object of class '%s' instead of response data",
          paste(class(value), collapse = "/")
        )
      )
    )
    return(app$HTTPError$internal_server_error())
  }
  if (isTRUE(pooled_response)) {
    return(private$acquire_task_response(value))
  }
  .response_from_data(value)
}

.coord_task_error_to_response = function(app, private, error, request) {
  x = error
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
    app$logger$error("",
      context = list(
        request_id = if (is.null(request)) NULL else request$id,
        message = paste(as.character(error), collapse = "\n")
      )
    )
    x = app$HTTPError$internal_server_error()
  }
  res = Response$new(
    body = x$body,
    content_type = x$content_type,
    headers = x$headers,
    status_code = x$status_code,
    encode = identity
  )
  res$body = app$HTTPError$encode(x$body)
  res
}
