#' @title Creates response compression middleware
#'
#' @description
#' Compresses response bodies with `gzip` (using base R `memCompress()`) when
#' the client advertises support via `Accept-Encoding` and the response content
#' type/size qualify. Runs in the `"post_encode"` middleware stage, after body
#' encoding.
#'
#' @export
#' @seealso [Middleware] [Application] [EncodeDecodeMiddleware]
#'
#' @examples
#' app = Application$new(middleware = list(
#'   EncodeDecodeMiddleware$new(),
#'   CompressionMiddleware$new(min_size = 16)
#' ))
#' app$add_get("/hello", function(.req, .res) {
#'   .res$text(strrep("hello ", 20))
#' })
#' req = Request$new(path = "/hello", headers = list("Accept-Encoding" = "gzip"))
#' res = app$process_request(req)
#' res$get_header("Content-Encoding")
#'
CompressionMiddleware = R6::R6Class(
  classname = "CompressionMiddleware",
  inherit = Middleware,
  public = list(
    #' @field min_size Minimum uncompressed body size in bytes to compress.
    min_size = NULL,
    #' @field algorithms Supported encodings in preference order (only
    #'   `"gzip"` is built in).
    algorithms = NULL,
    #' @field types Compressible media types patterns (`"text/*"`,
    #'   `"application/json"`, `"application/*+json"`, `*/*`, or exact types).
    types = NULL,
    #' @description
    #' Creates compression middleware.
    #' @param min_size Minimum body size in bytes to compress (default `1024`).
    #' @param algorithms Character vector of supported encodings (`"gzip"`).
    #' @param types Compressible media type patterns.
    #' @param id Middleware id.
    initialize = function(min_size = 1024L,
                          algorithms = "gzip",
                          types = c("text/*", "application/json",
                                    "application/javascript", "application/xml",
                                    "application/*+json", "application/*+xml"),
                          id = "CompressionMiddleware") {
      checkmate::assert_number(min_size, lower = 0, finite = TRUE)
      checkmate::assert_character(algorithms, min.chars = 1L)
      checkmate::assert_subset(algorithms, "gzip")
      checkmate::assert_character(types, min.chars = 1L)
      checkmate::assert_string(id, min.chars = 1L)
      self$id = id
      self$stage = "post_encode"
      self$min_size = min_size
      self$algorithms = algorithms
      self$types = types

      type_matches = function(content_type) {
        ct = .normalize_media_type(content_type)
        for (pattern in types) {
          pattern = tolower(pattern)
          if (identical(pattern, "*/*") || identical(ct, pattern)) return(TRUE)
          if (endsWith(pattern, "/*")) {
            prefix = substr(pattern, 1L, nchar(pattern) - 1L)
            if (startsWith(ct, prefix)) return(TRUE)
          }
          if (grepl("\\*\\+", pattern)) {
            suffix = paste0("+", sub("^.*\\*\\+", "", pattern))
            if (endsWith(ct, suffix)) return(TRUE)
          }
        }
        FALSE
      }

      self$process_request = function(request, response) {
        invisible(TRUE)
      }

      self$process_response = function(request, response) {
        if (!is.null(response$stream)) return(invisible(TRUE))
        status = response$status_code
        if (!is.null(status) && !is.na(status) &&
            (status < 200L || status %in% c(204L, 206L, 304L))) {
          return(invisible(TRUE))
        }
        if (!is.null(response$get_header("Content-Encoding"))) {
          return(invisible(TRUE))
        }
        cache_control = response$get_header("Cache-Control")
        if (!is.null(cache_control) &&
            any(grepl("no-transform", tolower(as.character(cache_control))))) {
          return(invisible(TRUE))
        }
        ct = response$content_type
        if (!is_string(ct) || !type_matches(ct)) return(invisible(TRUE))
        body = response$body
        if (is.null(body)) return(invisible(TRUE))
        if (is_string(body) && isTRUE(names(body) %in% c("file", "tmpfile"))) {
          return(invisible(TRUE))
        }
        if (is.raw(body)) {
          raw_body = body
        } else if (is.character(body)) {
          raw_body = charToRaw(paste0(body, collapse = ""))
        } else {
          return(invisible(TRUE))
        }
        if (length(raw_body) < self$min_size) {
          response$append_header("Vary", "Accept-Encoding")
          return(invisible(TRUE))
        }
        accept = request$get_header("accept-encoding")
        # Choose the supported algorithm with the highest q-value
        best_enc = NULL
        best_q = 0
        if (!is.null(accept)) {
          for (enc in self$algorithms) {
            q = .encoding_q(accept, enc)
            if (q > best_q) {
              best_q = q
              best_enc = enc
            }
          }
        }
        response$append_header("Vary", "Accept-Encoding")
        if (is.null(best_enc) || best_q <= 0) {
          return(invisible(TRUE))
        }
        compressed = tryCatch(memCompress(raw_body, type = "gzip"),
                              error = function(e) NULL)
        if (is.null(compressed)) return(invisible(TRUE))
        if (length(compressed) >= length(raw_body)) {
          return(invisible(TRUE))
        }
        response$set_body(compressed)
        response$set_header("Content-Encoding", best_enc)
        invisible(TRUE)
      }
    }
  )
)
