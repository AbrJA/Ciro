# Route registration collaborator for Application.
#
# Keeps validation, handler preparation, router/table insertion and transport
# metadata in one place. Registration mutates application state only after all
# validation and router path insertion succeed, and marks the compiled router
# pointers dirty so rebuilding happens lazily (once, before the next request)
# instead of once per registered route.

.route_register = function(app, private, path, method, handler, match_mode,
                           async, stream, defer, timeout, parse_body,
                           parse_body_missing, batch, guards, schema = NULL,
                           openapi = NULL) {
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
    stop("batch is only supported for asynchronous routes (async = TRUE)", call. = FALSE)
  }
  if (isTRUE(stream) && isTRUE(async)) {
    stop("streaming handlers cannot run asynchronously: use stream = TRUE with async = FALSE or omit async", call. = FALSE)
  }
  if (isTRUE(defer) && (isTRUE(stream) || isTRUE(async))) {
    stop("deferred handlers cannot be combined with stream = TRUE or async = TRUE", call. = FALSE)
  }
  match = match.arg(match_mode, c("exact", "partial", "regex"))
  resolved_guards = private$resolve_guards(guards)
  is_async = if (is.null(async)) !identical(app$executor, "sync") else isTRUE(async)
  batch_spec = NULL
  if (!is.null(batch)) {
    if (!is_async || isTRUE(stream) || isTRUE(defer)) {
      stop("batch is only supported for asynchronous routes (async = TRUE)", call. = FALSE)
    }
    batch_spec = .batch_parse_config(batch, app$content_type)
  }

  # Validate route mode before mutating router or table state
  if ((isTRUE(stream) || isTRUE(defer)) && !isTRUE(parse_body)) {
    stop("parse_body = FALSE is only supported for asynchronous routes (async = TRUE)", call. = FALSE)
  }
  if (!isTRUE(parse_body) && !isTRUE(stream) && !isTRUE(defer) && !is_async) {
    stop("parse_body = FALSE is only supported for asynchronous routes (async = TRUE)", call. = FALSE)
  }

  schema_spec = .normalize_route_schema(schema)
  if (!is.null(openapi) && !is.list(openapi)) {
    stop("route 'openapi' metadata must be a list", call. = FALSE)
  }
  route_kind = NULL
  is_lazy_body = FALSE
  if (isTRUE(stream)) {
    handler = compiler::cmpfun(handler)
    if (!is.null(schema_spec)) {
      handler = .with_validation(handler, schema_spec)
    }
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
    } else {
      if (!is.null(schema_spec)) {
        handler = .with_validation(handler, schema_spec)
      }
      if (length(resolved_guards) > 0L) {
        handler = private$wrap_guards(handler, resolved_guards)
      }
    }
    if (is_async) {
      route_kind = "async"
    }
  }

  # Insert into router first (router$add_path validates duplicates/templates
  # before mutating); only then commit table and application metadata.
  router = private$routes[[method]]
  created_router = is.null(router)
  if (created_router) {
    router = PathRouter$new()
  }
  table = private$route_table
  id = table$n + 1L
  router$add_path(path, match, id)
  if (created_router) {
    private$routes[[method]] = router
  }
  is_async_route = if (isTRUE(stream) || isTRUE(defer)) FALSE else is_async
  .route_table_add(
    table,
    handler = handler,
    async = is_async_route,
    defer = isTRUE(defer),
    parse_body = isTRUE(parse_body),
    timeout = timeout,
    batch = batch_spec,
    guards = resolved_guards,
    schema = schema_spec,
    method = method,
    path = path,
    match = match,
    openapi = openapi
  )
  if (isTRUE(stream)) {
    app$stream_enabled = TRUE
  }
  if (isTRUE(async)) {
    app$async_enabled = TRUE
  }
  if (!is.null(schema_spec)) {
    private$has_schema = TRUE
  }
  if (is_lazy_body) {
    private$has_lazy_body = TRUE
    private$lazy_body_methods[[method]] = TRUE
  }
  if (!is.null(route_kind)) {
    private$stream_routes[[length(private$stream_routes) + 1L]] = list(
      path = path, method = method, match = match, kind = route_kind
    )
  }
  private$openapi_spec_cache = NULL
  private$routes_dirty = TRUE
  invisible(app)
}
