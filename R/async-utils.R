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
  ctx = as.list(request$context, all.names = TRUE)
  ctx[["worker"]] = NULL
  ctx[["plugins"]] = NULL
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
    context = ctx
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

# Decodes a raw body inside the worker using the default content handlers
# cached per worker process (or an explicit decoder function).
.worker_decode_body = function(body, content_type, decode = NULL) {
  if (is.null(content_type) &&
      (is.null(body) || (is.raw(body) && length(body) == 0L))) {
    return(body)
  }
  if (!is.function(decode)) {
    factory = .worker_state$content_handlers
    if (is.null(factory)) {
      factory = ContentHandlersFactory$new()
      assign("content_handlers", factory, envir = .worker_state)
    }
    decode = factory$get_decode(content_type)
  }
  decode(body)
}

# Decodes the request body inside the worker for routes registered with
# parse_body = FALSE (using request$decode when supplied, otherwise the
# default content handlers cached per worker process).
.worker_decode_request = function(request) {
  request$body = .worker_decode_body(request$body, request$content_type, request$decode)
  request$decode = NULL
  invisible(NULL)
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
    {
      if (isTRUE(request$context$.ciro_lazy_decode)) {
        Ciro:::.worker_decode_request(request)
        if (exists(".ciro_lazy_decode", envir = request$context, inherits = FALSE)) {
          rm(".ciro_lazy_decode", envir = request$context)
        }
      }
      if (!is.null(worker_ctx)) {
        wctx = Ciro:::.worker_context_ensure(worker_ctx[[1L]], worker_ctx[[2L]])
        if (!is.null(wctx) && !is.null(wctx$state)) {
          request$context$worker = wctx$state
        }
        if (!is.null(wctx) && isTRUE(wctx$has_plugin_states)) {
          request$context$plugins = wctx$plugin_states
        }
      }
      FUN(request, response)
    },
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

# Batch worker expression: receives a list of k request bodies, decodes them
# in the worker when parse_body = FALSE, calls the vectorized batch handler
# with (.reqs, .ctx) and normalizes each returned element for the coordinator
# fan-out.
.worker_batch_expr = local({
  src = '
{
  if (!"package:Ciro" %in% search()) {
    library(Ciro)
  }
  res = tryCatch(
    {
      wctx_state = NULL
      wctx_plugins = NULL
      if (!is.null(worker_ctx)) {
        wctx = Ciro:::.worker_context_ensure(worker_ctx[[1L]], worker_ctx[[2L]])
        if (!is.null(wctx)) {
          wctx_state = wctx$state
          if (isTRUE(wctx$has_plugin_states)) {
            wctx_plugins = wctx$plugin_states
          }
        }
      }
      reqs = if (isTRUE(batch_lazy_decode)) {
        lapply(batch_items, function(it) {
          body = it$body
          if (is.null(it$content_type) &&
              (is.null(body) || (is.raw(body) && length(body) == 0L))) {
            body
          } else {
            Ciro:::.worker_decode_body(body, it$content_type)
          }
        })
      } else {
        lapply(batch_items, function(it) it$body)
      }
      ctx = list(
        shared = if (is.null(batch_shared)) list() else batch_shared,
        worker = wctx_state,
        plugins = if (is.null(wctx_plugins)) list() else wctx_plugins,
        content_type = batch_content_type
      )
      k = length(reqs)
      out = handler(reqs, ctx)
      valid = (is.list(out) || (is.atomic(out) && is.null(dim(out)))) &&
        length(out) == k
      if (!valid) {
        structure(
          list(message = sprintf(
            "batch handler must return a list or vector of length %d (got %d)",
            k, length(out)
          )),
          class = "CiroBatchSizeError"
        )
      } else {
        if (!is.list(out)) {
          out = as.list(out)
        }
        lapply(out, function(el) {
          if (inherits(el, "Response")) {
            if (!is.null(el$stream)) {
              list(kind = "error", message = "streaming responses are not supported in batch handlers")
            } else {
              list(kind = "response", data = Ciro:::cpp_response_to_data(el))
            }
          } else if (inherits(el, "error")) {
            list(kind = "error", message = conditionMessage(el), call = conditionCall(el))
          } else {
            list(kind = "value", value = el)
          }
        })
      }
    },
    HTTPErrorRaise = function(e) {
      structure(
        list(global_response = Ciro:::cpp_response_to_data(e$response)),
        class = "CiroBatchGlobalResponse"
      )
    },
    error = function(e) {
      structure(
        list(message = conditionMessage(e), call = conditionCall(e)),
        class = "CiroDaemonError"
      )
    }
  )
  res
}
'
  expr = parse(text = src, keep.source = FALSE)[[1L]]
  environment(expr) = new.env(parent = globalenv())
  expr
})
