#' @title Creates rate limiting middleware
#'
#' @description
#' Limits requests per client key using a sliding-window log kept in memory per
#' process by default. Rejected requests receive `429 Too Many Requests` with a
#' structured JSON body and `Retry-After`, `RateLimit-Limit`,
#' `RateLimit-Remaining` and `RateLimit-Reset` headers.
#'
#' The in-memory store is intentionally per process: for multi-process
#' deployments behind nginx use `serve(rate_limit = ...)` (which generates
#' nginx `limit_req` rules) or wait for shared stores to be plugged via the
#' `store` extension point.
#'
#' **Client IP note**: the nanonext HTTP request object does not expose the
#' socket peer address, so `by = "ip"` uses `request$remote_addr` when a
#' backend/proxy provides it, and otherwise falls back to `"unknown"` (which
#' makes the limit effectively global for that process). When running behind a
#' trusted reverse proxy set `trust_proxy = TRUE` so the first
#' `X-Forwarded-For` address is used, or enforce the aggregated limit at the
#' nginx edge with `serve(rate_limit = ...)`.
#'
#' @export
#' @seealso [Middleware] [Application] [serve]
#'
#' @examples
#' mw = RateLimitMiddleware$new(limit = 10, window = 60)
#' app = Application$new(middleware = list(mw))
#' app$add_get("/ping", function(.req, .res) .res$text("pong"))
#' app$request("GET", "/ping")$status_code
#'
RateLimitMiddleware = R6::R6Class(
  classname = "RateLimitMiddleware",
  inherit = Middleware,
  public = list(
    #' @field limit Maximum number of requests allowed per key/window.
    limit = NULL,
    #' @field window Window duration in seconds.
    window = NULL,
    #' @description
    #' Creates rate limiting middleware.
    #' @param limit Maximum number of requests allowed in `window` seconds.
    #' @param window Window size in seconds.
    #' @param by Key source: `"ip"`, `"header"` or `"global"`.
    #' @param header Header name used when `by = "header"`.
    #' @param key Optional custom key function `function(request)` returning a
    #'   non-empty character scalar. Overrides `by`.
    #' @param trust_proxy When `TRUE`, client IP is taken from the first
    #'   (left-most) `X-Forwarded-For` value when present.
    #' @param routes Routes matched by this middleware.
    #' @param match How routes are matched (`"exact"` or `"partial"`).
    #' @param skip_paths Optional character vector of paths bypassing the limit.
    #' @param now Optional clock function returning epoch seconds (useful for
    #'   deterministic tests); defaults to `as.numeric(Sys.time())`.
    #' @param store Optional environment used as a key/value store instead of the
    #'   internal one. Values are numeric vectors of request timestamps.
    #' @param id Middleware id.
    initialize = function(limit = 100L, window = 60, by = c("ip", "header", "global"),
                          header = "X-API-Key", key = NULL, trust_proxy = FALSE,
                          routes = "/", match = "partial", skip_paths = NULL,
                          now = NULL, store = NULL, id = "RateLimitMiddleware") {
      checkmate::assert_number(limit, lower = 1, finite = TRUE)
      checkmate::assert_number(window, lower = 0.001, finite = TRUE)
      by = match.arg(by)
      if (!is.null(key)) checkmate::assert_function(key, nargs = 1L)
      checkmate::assert_string(header, min.chars = 1L)
      checkmate::assert_flag(trust_proxy)
      checkmate::assert_character(routes, pattern = "^/")
      checkmate::assert_subset(match, c("exact", "partial"))
      if (!is.null(skip_paths)) checkmate::assert_character(skip_paths, pattern = "^/")
      if (!is.null(now)) checkmate::assert_function(now, nargs = 0L)
      if (!is.null(store)) checkmate::assert_environment(store)
      checkmate::assert_string(id, min.chars = 1L)

      if (length(match) == 1L) match = rep(match, length(routes))
      if (length(routes) != length(match)) {
        stop("length 'match' must be 1 or equal length 'routes'", call. = FALSE)
      }
      self$id = id
      self$stage = "pre"
      self$limit = as.integer(ceiling(limit))
      self$window = as.numeric(window)

      store_env = if (is.null(store)) new.env(parent = emptyenv()) else store
      clock = if (is.null(now)) function() as.numeric(Sys.time()) else now
      last_sweep = -Inf

      extract_key = function(request) {
        if (!is.null(key)) {
          value = key(request)
          checkmate::assert_string(value, min.chars = 1L)
          return(value)
        }
        if (identical(by, "global")) return("global")
        if (identical(by, "header")) {
          value = request$get_header(header)
          if (is.null(value) || length(value) == 0L) return("unknown")
          value = as.character(value)[1L]
          if (is.na(value) || !nzchar(value)) return("unknown")
          return(value)
        }
        # ip
        if (isTRUE(trust_proxy)) {
          xff = request$get_header("x-forwarded-for")
          if (!is.null(xff) && length(xff) > 0L) {
            xff = as.character(xff)[1L]
            if (!is.na(xff) && nzchar(xff)) {
              first = trimws(strsplit(xff, ",", fixed = TRUE)[[1L]][1L])
              if (nzchar(first)) return(first)
            }
          }
        }
        if (!is.null(request$remote_addr) && !is.na(request$remote_addr) &&
            nzchar(request$remote_addr)) {
          return(request$remote_addr)
        }
        "unknown"
      }

      # IETF RateLimit header fields: `RateLimit-Reset` is the number of
      # seconds until the quota resets (delta-seconds), same units as
      # `Retry-After` (RFC 9110).
      reject = function(response, reset_in) {
        retry_seconds = max(1L, as.integer(ceiling(reset_in)))
        headers = list(
          "RateLimit-Limit" = as.character(self$limit),
          "RateLimit-Remaining" = "0",
          "RateLimit-Reset" = as.character(retry_seconds),
          "Retry-After" = as.character(retry_seconds)
        )
        body = to_json_raw(list(
          error = "rate_limit_exceeded",
          retry_after = retry_seconds
        ))
        resp = Response$new(
          body = body,
          content_type = "application/json",
          status_code = 429L,
          encode = identity
        )
        for (nm in names(headers)) {
          resp$set_header(nm, headers[[nm]])
        }
        raise(resp)
      }

      self$process_request = function(request, response) {
        if (!.matches_route_path(request$path, routes, match)) {
          return(invisible(TRUE))
        }
        if (!is.null(skip_paths) && length(skip_paths) > 0L &&
            .matches_route_path(request$path, skip_paths,
                                rep("partial", length(skip_paths)))) {
          return(invisible(TRUE))
        }
        now_t = clock()
        k = extract_key(request)
        ts = store_env[[k]]
        if (is.null(ts) || !is.numeric(ts)) ts = numeric(0)
        cutoff = now_t - self$window
        ts = ts[ts > cutoff]
        if (length(ts) >= self$limit) {
          reset_in = (min(ts) + self$window) - now_t
          assign(k, ts, envir = store_env)
          reject(response, max(reset_in, 0.001))
        }
        ts = c(ts, now_t)
        assign(k, ts, envir = store_env)
        if (now_t - last_sweep >= self$window) {
          last_sweep <<- now_t
          keys = ls(store_env, all.names = TRUE)
          for (key_name in keys) {
            vals = store_env[[key_name]]
            if (is.numeric(vals) && (length(vals) == 0L || max(vals) <= cutoff)) {
              rm(list = key_name, envir = store_env)
            }
          }
        }
        remaining = max(0L, self$limit - length(ts))
        reset_in = max(1L, as.integer(ceiling((min(ts) + self$window) - now_t)))
        rate_headers = list(
          RateLimit_Limit = as.character(self$limit),
          RateLimit_Remaining = as.character(remaining),
          RateLimit_Reset = as.character(reset_in)
        )
        request$context$.ciro_rate_headers = rate_headers
        response$set_header("RateLimit-Limit", rate_headers$RateLimit_Limit)
        response$set_header("RateLimit-Remaining", rate_headers$RateLimit_Remaining)
        response$set_header("RateLimit-Reset", rate_headers$RateLimit_Reset)
        invisible(TRUE)
      }

      self$process_response = function(request, response) {
        rate_headers = request$context$.ciro_rate_headers
        if (is.list(rate_headers)) {
          response$set_header("RateLimit-Limit", rate_headers$RateLimit_Limit)
          response$set_header("RateLimit-Remaining", rate_headers$RateLimit_Remaining)
          response$set_header("RateLimit-Reset", rate_headers$RateLimit_Reset)
        }
        invisible(TRUE)
      }
    }
  )
)
