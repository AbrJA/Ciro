# Detects timeout rejections (for example nanonext::ncurl_aio() timing out
# with "5 | Timed out") so deferred routes can answer 504 Gateway Timeout.
.is_timeout_error = function(x) {
  if (!inherits(x, "condition")) {
    return(FALSE)
  }
  msg = tryCatch(conditionMessage(x), error = function(e) "")
  is.character(msg) && length(msg) == 1L &&
    grepl("timed out|timeout", msg, ignore.case = TRUE)
}

# Async helpers - Request/Response objects never cross the IPC boundary:
# they are converted to plain data (fast serialization) and reconstructed
# inside the worker processes. Plain lists serialize in microseconds, while
# R6 objects take milliseconds (their environments pull in namespace
# references which trigger package loading on the receiving side).

.request_to_data = function(request) {
  list(
    path = request$path,
    method = request$method,
    headers = request$headers,
    body = request$body,
    cookies = request$cookies,
    content_type = request$content_type,
    parameters_query = request$parameters_query,
    parameters_body = request$parameters_body,
    parameters_path = request$parameters_path,
    files = request$files,
    decode = request$decode,
    context = as.list(request$context, all.names = TRUE)
  )
}

.request_from_data = function(data) {
  request = Request$new(
    path = data$path,
    method = data$method,
    headers = data$headers,
    body = data$body,
    cookies = data$cookies,
    content_type = data$content_type,
    decode = data$decode
  )
  request$parameters_query = data$parameters_query
  request$parameters_body = data$parameters_body
  request$parameters_path = data$parameters_path
  request$files = data$files
  ctx = request$context
  for (nm in names(data$context)) {
    ctx[[nm]] = data$context[[nm]]
  }
  request
}

.response_to_data = function(response) {
  list(
    body = response$body,
    content_type = response$content_type,
    headers = response$headers,
    status_code = response$status_code,
    cookies = response$cookies,
    encode = response$encode,
    context = as.list(response$context, all.names = TRUE)
  )
}

.response_from_data = function(data) {
  res = Response$new(
    body = data$body,
    content_type = data$content_type,
    headers = data$headers,
    status_code = data$status_code,
    encode = data$encode
  )
  res$cookies = data$cookies
  ctx = res$context
  for (nm in names(data$context)) {
    ctx[[nm]] = data$context[[nm]]
  }
  res
}

# Per-worker cached Request/Response objects: R6 $new() is expensive and a
# worker processes one task at a time, so both objects are reused across tasks
# and refilled from the plain data lists.
.worker_state = new.env(parent = emptyenv())

.worker_request = function() {
  request = .worker_state$request
  if (is.null(request)) {
    request = Request$new()
    assign("request", request, envir = .worker_state)
  }
  request
}

.worker_response = function() {
  response = .worker_state$response
  if (is.null(response)) {
    response = Response$new()
    assign("response", response, envir = .worker_state)
  }
  response
}

# Expression evaluated inside worker processes. Parsed without source
# references (keep.source = FALSE): the srcref/srcfile attributes otherwise
# captured by the parser add ~3 MB to the serialized task payload, stalling
# every dispatch. The environment is a minimal child of the global
# environment so that serialization writes a marker and base lookups work
# inside the worker.
.worker_expr = local({
  src = '
{
  if (!"package:Ciro" %in% search()) {
    library(Ciro)
  }
  request = Ciro:::.worker_request()
  Ciro:::cpp_fill_request_from_data(request, req_data)
  response = Ciro:::.worker_response()
  Ciro:::cpp_fill_response_from_data(response, res_data)
  res = tryCatch(
    FUN(request, response),
    HTTPErrorRaise = function(e) e$response,
    error = function(e) structure(
      list(message = conditionMessage(e), call = conditionCall(e)),
      class = "CiroDaemonError"
    )
  )
  if (inherits(res, "CiroDaemonError")) {
    res
  } else {
    final = if (inherits(res, "Response")) res else response
    if (!is.null(final$stream)) {
      structure(
        list(
          message = "streaming responses are not supported in asynchronous handlers - register the route with stream = TRUE (streaming handlers always run synchronously)",
          call = NULL
        ),
        class = "CiroDaemonError"
      )
    } else {
      Ciro:::cpp_response_to_data(final)
    }
  }
}
'
  expr = parse(text = src, keep.source = FALSE)[[1L]]
  environment(expr) = new.env(parent = globalenv())
  expr
})


# Registers completion callbacks for an async task without going through
# promises::then() (~180 us per request in configurations where the callback
# chain is built on every request). Uses the native completion hooks of
# mirai (nanonext promise context) and mizu (its promises waiter); falls back
# to promises::then() if the expected internals are not available.
.when_task_done = function(task, executor, on_fulfilled, on_rejected) {
  if (identical(executor, "mirai")) {
    keep = tryCatch(get(".keep", envir = asNamespace("nanonext")), error = function(e) NULL)
    if (is.function(keep) && is.function(tryCatch(mirai::unresolved, error = function(e) NULL))) {
      done = FALSE
      if (mirai::unresolved(task)) {
        ctx = new.env(parent = emptyenv())
        ctx$resolve = function(value) {
          if (!done) {
            done <<- TRUE
            on_fulfilled(value)
          }
          invisible(NULL)
        }
        ctx$reject = function(reason) {
          if (!done) {
            done <<- TRUE
            on_rejected(reason)
          }
          invisible(NULL)
        }
        keep(task, ctx)
      } else {
        value = task$value
        later::later(function() on_fulfilled(value), 0)
      }
      return(invisible(NULL))
    }
  } else if (identical(executor, "mizu")) {
    raw_p = tryCatch(mizu::mizu_collect_async(task), error = function(e) NULL)
    impl = if (!is.null(raw_p)) attr(raw_p, "promise_impl", exact = TRUE) else NULL
    priv = if (!is.null(impl)) {
      tryCatch(impl$.__enclos_env__$private, error = function(e) NULL)
    } else NULL
    if (is.environment(priv) && exists("state", envir = priv, inherits = FALSE) &&
        exists("onFulfilled", envir = priv, inherits = FALSE) &&
        exists("onRejected", envir = priv, inherits = FALSE)) {
      state = priv$state
      if (identical(state, "pending")) {
        priv$onFulfilled = c(priv$onFulfilled, list(function(value, visible) on_fulfilled(value)))
        priv$onRejected = c(priv$onRejected, list(function(reason) on_rejected(reason)))
      } else if (identical(state, "fulfilled")) {
        value = priv$value
        later::later(function() on_fulfilled(value), 0)
      } else if (identical(state, "rejected")) {
        priv$rejectionHandled = TRUE
        reason = priv$value
        later::later(function() on_rejected(reason), 0)
      } else {
        stop("Unexpected promise state: ", state)
      }
      return(invisible(NULL))
    }
  }
  # fallback: regular promises chain
  promises::then(
    promises::as.promise(task),
    onFulfilled = function(value) on_fulfilled(value),
    onRejected = function(reason) on_rejected(reason)
  )
  invisible(NULL)
}
