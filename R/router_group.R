# Public Router class for grouping routes under a prefix with inherited
# defaults (guards, async, timeout, parse_body, batch, match). Routers are
# purely declarative: app$mount() flattens them into plain app$add_route()
# registrations, so the C++ router and runtime hot path see identical routes.

.router_join_path = function(prefix, path) {
  if (!startsWith(path, "/")) {
    path = paste0("/", path)
  }
  if (is.null(prefix) || !nzchar(prefix)) {
    return(path)
  }
  if (!startsWith(prefix, "/")) {
    prefix = paste0("/", prefix)
  }
  prefix = sub("/+$", "", prefix)
  if (!nzchar(prefix)) {
    return(path)
  }
  res = paste0(prefix, path)
  res = gsub("/{2,}", "/", res)
  if (!nzchar(res)) "/" else res
}

.router_validate_guards = function(guards) {
  if (is.null(guards)) {
    return(invisible(NULL))
  }
  if (is.character(guards)) {
    return(invisible(NULL))
  }
  if (is.function(guards)) {
    return(invisible(NULL))
  }
  if (is.list(guards)) {
    for (g in guards) {
      .router_validate_guards(g)
    }
    return(invisible(NULL))
  }
  stop("guards must be registered names, functions, or a list of them", call. = FALSE)
}

.router_merge_guards = function(parent, child) {
  if (is.null(parent) || length(parent) == 0L) {
    return(child)
  }
  if (is.null(child) || length(child) == 0L) {
    return(parent)
  }
  list(parent, child)
}

.router_flatten = function(router, prefix = "", guards = NULL, defaults = list()) {
  effective_prefix = .router_join_path(prefix, router$prefix)
  effective_guards = .router_merge_guards(guards, router$guards)
  effective_defaults = defaults
  for (nm in names(router$defaults)) {
    effective_defaults[[nm]] = router$defaults[[nm]]
  }
  out = list()
  for (r in router$routes) {
    path = .router_join_path(effective_prefix, r$path)
    opts = effective_defaults
    for (nm in names(r$options)) {
      opts[[nm]] = r$options[[nm]]
    }
    combined_guards = .router_merge_guards(effective_guards, r$guards)
    if (!is.null(combined_guards)) {
      opts$guards = combined_guards
    }
    out[[length(out) + 1L]] = list(
      path = path,
      method = r$method,
      handler = r$handler,
      options = opts
    )
  }
  for (child in router$children) {
    out = c(
      out,
      .router_flatten(child, effective_prefix, effective_guards, effective_defaults)
    )
  }
  out
}

#' @title Creates Router object for route groups
#'
#' @description
#' A declarative collection of routes (and optionally nested routers) that can
#' be mounted into an [Application] with `Application$mount()`. Routers never
#' participate in request processing: mounting flattens every route into plain
#' `Application$add_route()` registrations, so the C++ fast path and transport
#' selection see identical flat routes.
#'
#' Prefixes are joined and normalized; `guards` are concatenated
#' (parent -> child -> route); scalar defaults `async`, `timeout`,
#' `parse_body`, `batch` and `match` are inherited with route overriding
#' router, and router overriding parent router.
#'
#' @export
#' @examples
#' api = Router$new(prefix = "/api/v1", async = FALSE)
#' api$add_get("/status", function(.req, .res) .res$json(list(ok = TRUE)))
#' app = Application$new()
#' app$mount(api)
#'
Router = R6::R6Class(
  classname = "Router",
  public = list(
    #' @field prefix Path prefix for all routes in this router.
    prefix = "",
    #' @field guards Guards inherited by every route in this router.
    guards = NULL,
    #' @field defaults Inherited scalar defaults.
    defaults = NULL,
    #' @field routes Recorded route definitions.
    routes = NULL,
    #' @field children Nested child routers.
    children = NULL,
    #' @description
    #' Creates a Router.
    #' @param prefix Path prefix (for example `"/api/v1"`). Empty by default.
    #' @param guards Guards inherited by every route (`guards` format of
    #'   `Application$add_route()`): registered names, functions or lists.
    #' @param async Default `async` flag for routes in this router.
    #' @param timeout Default timeout in seconds for routes in this router.
    #' @param parse_body Default `parse_body` flag for routes in this router.
    #' @param batch Default `batch` configuration for routes in this router.
    #' @param match Default route matching mode (`"exact"`, `"partial"`,
    #'   `"regex"`).
    #' @param schema Default route validation schema (see
    #'   `Application$add_route()`).
    initialize = function(prefix = "", guards = NULL, async = NULL,
                          timeout = NULL, parse_body = NULL, batch = NULL,
                          match = NULL, schema = NULL) {
      checkmate::assert_string(prefix)
      .router_validate_guards(guards)
      if (!is.null(async)) checkmate::assert_flag(async)
      if (!is.null(timeout)) checkmate::assert_number(timeout, lower = 0, finite = TRUE)
      if (!is.null(parse_body)) checkmate::assert_flag(parse_body)
      if (!is.null(batch)) checkmate::assert_list(batch, names = "named")
      if (!is.null(schema)) checkmate::assert_list(schema)
      if (!is.null(match)) match = match.arg(match, c("exact", "partial", "regex"))
      self$prefix = prefix
      self$guards = guards
      self$defaults = list()
      if (!is.null(async)) self$defaults$async = async
      if (!is.null(timeout)) self$defaults$timeout = timeout
      if (!is.null(parse_body)) self$defaults$parse_body = parse_body
      if (!is.null(batch)) self$defaults$batch = batch
      if (!is.null(schema)) self$defaults$schema = schema
      if (!is.null(match)) self$defaults$match = match
      self$routes = list()
      self$children = list()
      invisible(self)
    },
    #' @description
    #' Records a route definition (does not register it until mounted).
    #' @param path Route path (joined with the router prefix when mounted).
    #' @param method HTTP method.
    #' @param handler Handler function `function(.req, .res)`.
    #' @param match Override route matching mode.
    #' @param async Override async flag for this route.
    #' @param stream Override streaming flag for this route.
    #' @param defer Override deferred flag for this route.
    #' @param timeout Override timeout (seconds) for this route.
    #' @param parse_body Override `parse_body` flag for this route.
    #' @param batch Override `batch` configuration for this route.
    #' @param guards Additional guards concatenated after inherited guards.
    #' @param schema Optional validation schema for this route.
    #' @param openapi Optional OpenAPI metadata for this route.
    #' @param ... Not used.
    #' @return `self` invisibly.
    add_route = function(path, method, handler, match = NULL, async = NULL,
                         stream = NULL, defer = NULL, timeout = NULL,
                         parse_body = NULL, batch = NULL, guards = NULL,
                         schema = NULL, openapi = NULL, ...) {
      .check_no_dots(..., .fn = "Router$add_route()")
      checkmate::assert_string(path, min.chars = 1L)
      checkmate::assert_choice(method, c("GET", "HEAD", "POST", "PUT",
                                         "DELETE", "OPTIONS", "PATCH"))
      checkmate::assert_function(handler, nargs = 2L)
      .router_validate_guards(guards)
      options = list()
      if (!missing(match) && !is.null(match)) {
        options$match = match.arg(match, c("exact", "partial", "regex"))
      }
      if (!missing(async) && !is.null(async)) {
        options$async = checkmate::assert_flag(async)
      }
      if (!missing(stream) && !is.null(stream)) {
        options$stream = checkmate::assert_flag(stream)
      }
      if (!missing(defer) && !is.null(defer)) {
        options$defer = checkmate::assert_flag(defer)
      }
      if (!missing(timeout) && !is.null(timeout)) {
        options$timeout = checkmate::assert_number(timeout, lower = 0, finite = TRUE)
      }
      if (!missing(parse_body) && !is.null(parse_body)) {
        options$parse_body = checkmate::assert_flag(parse_body)
      }
      if (!missing(batch) && !is.null(batch)) {
        checkmate::assert_list(batch, names = "named")
        options$batch = batch
      }
      if (!missing(schema) && !is.null(schema)) {
        checkmate::assert_list(schema)
        options$schema = schema
      }
      if (!missing(openapi) && !is.null(openapi)) {
        checkmate::assert_list(openapi)
        options$openapi = openapi
      }
      self$routes[[length(self$routes) + 1L]] = list(
        path = path,
        method = method,
        handler = handler,
        options = options,
        guards = guards
      )
      return(invisible(self))
    },
    #' @description
    #' Records a `GET` (and optionally `HEAD`) route.
    #' @param path Route path.
    #' @param handler Handler function.
    #' @param match Optional route matching mode.
    #' @param add_head Also register a `HEAD` route (default `TRUE`).
    #' @param ... Passed to `Router$add_route()`.
    #' @return `self` invisibly.
    add_get = function(path, handler, match = NULL, add_head = TRUE, ...) {
      self$add_route(path, "GET", handler, match = match, ...)
      if (isTRUE(add_head)) {
        self$add_route(path, "HEAD", handler, match = match, ...)
      }
      return(invisible(self))
    },
    #' @description Records a `POST` route.
    #' @param path Route path.
    #' @param handler Handler function.
    #' @param match Optional route matching mode.
    #' @param ... Passed to `Router$add_route()`.
    #' @return `self` invisibly.
    add_post = function(path, handler, match = NULL, ...) {
      self$add_route(path, "POST", handler, match = match, ...)
      return(invisible(self))
    },
    #' @description Records a `PUT` route.
    #' @param path Route path.
    #' @param handler Handler function.
    #' @param match Optional route matching mode.
    #' @param ... Passed to `Router$add_route()`.
    #' @return `self` invisibly.
    add_put = function(path, handler, match = NULL, ...) {
      self$add_route(path, "PUT", handler, match = match, ...)
      return(invisible(self))
    },
    #' @description Records a `DELETE` route.
    #' @param path Route path.
    #' @param handler Handler function.
    #' @param match Optional route matching mode.
    #' @param ... Passed to `Router$add_route()`.
    #' @return `self` invisibly.
    add_delete = function(path, handler, match = NULL, ...) {
      self$add_route(path, "DELETE", handler, match = match, ...)
      return(invisible(self))
    },
    #' @description Records a `PATCH` route.
    #' @param path Route path.
    #' @param handler Handler function.
    #' @param match Optional route matching mode.
    #' @param ... Passed to `Router$add_route()`.
    #' @return `self` invisibly.
    add_patch = function(path, handler, match = NULL, ...) {
      self$add_route(path, "PATCH", handler, match = match, ...)
      return(invisible(self))
    },
    #' @description Records an `OPTIONS` route.
    #' @param path Route path.
    #' @param handler Handler function.
    #' @param match Optional route matching mode.
    #' @param ... Passed to `Router$add_route()`.
    #' @return `self` invisibly.
    add_options = function(path, handler, match = NULL, ...) {
      self$add_route(path, "OPTIONS", handler, match = match, ...)
      return(invisible(self))
    },
    #' @description Records a `HEAD` route.
    #' @param path Route path.
    #' @param handler Handler function.
    #' @param match Optional route matching mode.
    #' @param ... Passed to `Router$add_route()`.
    #' @return `self` invisibly.
    add_head = function(path, handler, match = NULL, ...) {
      self$add_route(path, "HEAD", handler, match = match, ...)
      return(invisible(self))
    },
    #' @description
    #' Mounts a child router under this router. Child prefixes and guards are
    #' appended to the parent's when the root router is mounted into an
    #' application.
    #' @param router A `Router` object.
    #' @return `self` invisibly.
    mount = function(router) {
      checkmate::assert_r6(router, classes = "Router")
      contains_router = function(node, target) {
        if (identical(node, target)) return(TRUE)
        for (child in node$children) {
          if (contains_router(child, target)) return(TRUE)
        }
        FALSE
      }
      if (identical(router, self) || contains_router(router, self)) {
        stop("cannot mount a router into itself or create a mount cycle", call. = FALSE)
      }
      self$children[[length(self$children) + 1L]] = router
      return(invisible(self))
    }
  )
)
