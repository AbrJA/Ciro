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
  request = Ciro:::.request_from_data(req_data)
  response = Ciro:::.response_from_data(res_data)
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
      Ciro:::.response_to_data(final)
    }
  }
}
'
  expr = parse(text = src, keep.source = FALSE)[[1L]]
  environment(expr) = new.env(parent = globalenv())
  expr
})
