# Task coordination helpers for asynchronous, deferred and batch requests.
# All response finalization goes through .coord_finalize_async() so request
# release, metrics accounting and late-result guarding stay in one place.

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
    return(private$apply_request_id(task$request, app$HTTPError$gateway_timeout()))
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
    return(private$apply_request_id(task$request, app$HTTPError$gateway_timeout()))
  }
  if (!is.null(state)) {
    state$completed = TRUE
  }
  request = task$request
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

.coord_acquire_task_request = function(req_data) {
  request = Request$new()
  cpp_fill_request_from_data(request, req_data)
  request
}

.coord_release_task_request = function(request, state = NULL) {
  if (!is.null(state)) {
    state$released = TRUE
  }
  invisible(NULL)
}

.coord_acquire_pooled_response = function(data) {
  .response_from_data(data)
}

.coord_release_response = function(response) {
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
    return(private$acquire_pooled_response(value))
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
