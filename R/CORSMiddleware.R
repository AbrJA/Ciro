#' @title Creates CORS middleware object
#'
#' @description
#' Adds CORS to [Application]. CORS Middleware out of the box in Ciro to turn
#' on/off the CORS headers on preflight validation from the browser. \cr
#'
#' Cross Origin Resource Sharing is an additional security check done by
#' modern browsers to avoid request between different domains. With this
#' middleware you can configure an origin allowlist, credentials, exposed
#' headers and preflight responses. By default any origin is allowed
#' (`allow_origin = "*"`), which is convenient for local development but
#' must usually be restricted in production.
#'
#' @export
#'
#' @seealso
#' [Middleware] [Application]
#'
#' @references
#' [MDN](https://developer.mozilla.org/en/docs/Web/HTTP/CORS)
#'
#' @examples
#' app = Application$new(middleware = list(CORSMiddleware$new()))
#' app$add_post(path = "/hello", function(.req, .res) {
#'   .res$set_body("Hello from Ciro!")
#' })
#' app$add_route("/hello", method = "OPTIONS", function(.req, .res) {
#'  .res$set_header("Allow", "POST, OPTIONS")
#' })
#' req = Request$new(
#'   path = "/hello",
#'   headers = list("Access-Control-Request-Method" = "POST"),
#'   method = "OPTIONS"
#' )
#' app$process_request(req)
#'
CORSMiddleware = R6::R6Class(
  classname = "CORSMiddleware",
  inherit = Middleware,
  public = list(
    #' @description
    #' Creates CORS middleware object.
    #' @param routes Routes paths to protect.
    #' @param match How routes will be matched: exact or partial (as prefix).
    #' @param id Middleware id.
    #' @param allow_origin Allowed origin(s): `"*"`, a character vector of
    #'   exact origins, or a function taking the request `Origin` and returning
    #'   `TRUE`/`FALSE`. `"*"` cannot be combined with
    #'   `allow_credentials = TRUE`.
    #' @param allow_methods Optional character vector of allowed methods for
    #'   preflight responses. When `NULL` (default) the `Allow` header set by
    #'   the OPTIONS handler is used.
    #' @param allow_headers Optional character vector of allowed request
    #'   headers. When `NULL` (default) the preflight request headers are
    #'   echoed (or `"*"` when none are requested).
    #' @param expose_headers Optional character vector of response headers
    #'   exposed to browsers.
    #' @param allow_credentials Whether credentials (cookies, TLS client
    #'   certificates) are allowed.
    #' @param max_age Preflight cache duration in seconds (`NULL` omits the
    #'   `Access-Control-Max-Age` header).
    initialize = function(routes = "/", match = "partial", id = "CORSMiddleware",
                          allow_origin = "*", allow_methods = NULL,
                          allow_headers = NULL, expose_headers = NULL,
                          allow_credentials = FALSE, max_age = 86400) {
      checkmate::assert_character(routes, pattern = "^/")
      checkmate::assert_subset(match, c("exact", "partial"))
      checkmate::assert_string(id, min.chars = 1L)
      allowed_origin_fun = is.function(allow_origin)
      if (!allowed_origin_fun) {
        checkmate::assert_character(allow_origin, min.chars = 1L)
        for (o in allow_origin) assert_http_header_value(o, "CORS origin")
      }
      checkmate::assert_flag(allow_credentials)
      if (isTRUE(allow_credentials) && !allowed_origin_fun &&
          "*" %in% allow_origin) {
        stop("allow_origin = '*' cannot be combined with allow_credentials = TRUE",
             call. = FALSE)
      }
      if (!is.null(allow_methods)) checkmate::assert_character(allow_methods, min.chars = 1L)
      if (!is.null(allow_headers)) checkmate::assert_character(allow_headers, min.chars = 1L)
      if (!is.null(expose_headers)) checkmate::assert_character(expose_headers, min.chars = 1L)
      if (!is.null(max_age)) {
        checkmate::assert_number(max_age, lower = 0, finite = TRUE)
      }
      for (h in c(allow_headers, expose_headers)) {
        if (!is.null(h)) {
          for (v in h) assert_http_header_value(v, "CORS header")
        }
      }

      if (length(match) == 1L) {
        match = rep(match, length(routes))
      }
      if (length(routes) != length(match)) {
        stop("length 'match' must be 1 or equal length 'routes'", call. = FALSE)
      }

      self$id = id

      origin_allowed = function(origin) {
        if (allowed_origin_fun) {
          return(isTRUE(allow_origin(origin)))
        }
        if ("*" %in% allow_origin) return(TRUE)
        origin %in% allow_origin
      }

      self$process_response = function(request, response) {
        if (!.matches_route_path(request$path, routes, match)) {
          return(invisible(TRUE))
        }
        origin = request$get_header("origin")
        if (!is.null(origin)) {
          origin = as.character(origin)[[1L]]
          if (is.na(origin) || !origin_allowed(origin)) {
            return(invisible(TRUE))
          }
          value = if (!allowed_origin_fun && "*" %in% allow_origin &&
                      !isTRUE(allow_credentials)) {
            "*"
          } else {
            origin
          }
          response$set_header("Access-Control-Allow-Origin", value)
          if (!identical(value, "*")) {
            response$append_header("Vary", "Origin")
          }
        } else if (!allowed_origin_fun && "*" %in% allow_origin) {
          response$set_header("Access-Control-Allow-Origin", "*")
        }
        if (isTRUE(allow_credentials)) {
          response$set_header("Access-Control-Allow-Credentials", "true")
        }
        if (!is.null(expose_headers)) {
          response$set_header("Access-Control-Expose-Headers",
                              paste(expose_headers, collapse = ", "))
        }

        requested_method = request$get_header("Access-Control-Request-Method")
        if (identical(request$method, "OPTIONS") && !is.null(requested_method)) {
          allow = response$get_header("Allow")
          response$delete_header("Allow")
          methods = if (!is.null(allow_methods)) {
            paste(allow_methods, collapse = ", ")
          } else {
            allow
          }
          if (!is.null(methods) && is.character(methods) && length(methods) > 0L) {
            response$set_header("Access-Control-Allow-Methods",
                                paste(methods, collapse = ", "))
          }
          requested_headers = request$get_header("Access-Control-Request-Headers")
          if (!is.null(allow_headers)) {
            allow_hdr = paste(allow_headers, collapse = ", ")
          } else if (is.null(requested_headers)) {
            allow_hdr = "*"
          } else {
            requested_headers = as.character(requested_headers)
            requested_headers = requested_headers[!is.na(requested_headers)]
            allow_hdr = if (length(requested_headers) > 0L) {
              paste(requested_headers, collapse = ", ")
            } else {
              "*"
            }
          }
          response$set_header("Access-Control-Allow-Headers", allow_hdr)
          if (!is.null(max_age)) {
            response$set_header("Access-Control-Max-Age",
                                as.character(as.integer(round(max_age))))
          }
        }
        invisible(TRUE)
      }

      self$process_request = function(request, response) {
        invisible(TRUE)
      }
    }
  )
)
