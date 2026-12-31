# Detects timeout rejections (for example nanonext::ncurl_aio() timing out
# with "5 | Timed out" or an errorValue with code 5) so deferred routes can
# answer 504 Gateway Timeout without matching unrelated user errors.
.is_timeout_error = function(x) {
  if (inherits(x, "errorValue")) {
    code = suppressWarnings(as.integer(x))
    return(length(code) == 1L && !is.na(code) && code == 5L)
  }
  if (!inherits(x, "condition")) {
    return(FALSE)
  }
  if (inherits(x, c("timeout", "miraiTimeout", "nanoTimeout"))) {
    return(TRUE)
  }
  msg = tryCatch(conditionMessage(x), error = function(e) "")
  is.character(msg) && length(msg) == 1L &&
    grepl("^5 \\| .*timed out", msg, ignore.case = TRUE)
}

# Async helpers - Request/Response objects never cross the IPC boundary:
# they are converted to plain data (fast serialization) and reconstructed
# inside the worker processes. Plain lists serialize in microseconds, while
# R6 objects take milliseconds (their environments pull in namespace
# references which trigger package loading on the receiving side).

.request_to_data = function(request) {
  data = cpp_request_to_data(request)
  data$id = request$id
  data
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
  empty_body = is.null(body) || (is.raw(body) && length(body) == 0L) ||
    (is_string(body) && !nzchar(body))
  if (is.null(content_type) && empty_body) {
    return(body)
  }
  if (is.null(decode) && empty_body &&
      identical(.normalize_media_type(content_type), "application/json")) {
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
      if (!is.null(route_schema)) {
        Ciro:::.validate_worker_body(request, route_schema)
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
      body_schema = NULL
      if (!is.null(route_schema)) {
        rs_norm = Ciro:::.normalize_route_schema(route_schema)
        body_schema = rs_norm$body
      }
      item_errors = vector("list", k)
      if (!is.null(body_schema)) {
        for (i in seq_len(k)) {
          vres = Ciro:::.schema_validate(reqs[[i]], body_schema, body_schema, path = "#")
          if (!vres$valid) item_errors[[i]] = vres$errors
        }
      }
      invalid = which(!vapply(item_errors, is.null, logical(1)))
      valid_idx = setdiff(seq_len(k), invalid)
      validation_items = lapply(invalid, function(i) {
        list(
          kind = "response",
          data = Ciro:::cpp_response_to_data(
            Ciro:::.validation_error_response(item_errors[[i]])
          )
        )
      })
      if (length(valid_idx) == 0L) {
        out_items = vector("list", k)
        out_items[invalid] = validation_items
        out_items
      } else {
        valid_reqs = if (length(invalid) == 0L) reqs else reqs[valid_idx]
        out = handler(valid_reqs, ctx)
        n_valid = length(valid_idx)
        valid = (is.list(out) || (is.atomic(out) && is.null(dim(out)))) &&
          length(out) == n_valid
        if (!valid) {
          structure(
            list(message = sprintf(
              "batch handler must return a list or vector of length %d (got %d)",
              n_valid, length(out)
            )),
            class = "CiroBatchSizeError"
          )
        } else {
          if (!is.list(out)) {
            out = as.list(out)
          }
          handler_items = lapply(out, function(el) {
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
          out_items = vector("list", k)
          out_items[valid_idx] = handler_items
          out_items[invalid] = validation_items
          out_items
        }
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
