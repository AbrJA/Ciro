#' @title Creates EncodeDecodeMiddleware middleware object
#'
#' @description
#' Controls how Ciro encodes and decodes different content types.
#' **This middleware is passed by default to the [Application] constructor**.
#'
#' @export
#'
#' @seealso
#' [Middleware] [Application] [ContentHandlers]
#'
EncodeDecodeMiddleware = R6::R6Class(
  classname = "EncodeDecodeMiddleware",
  inherit = Middleware,
  public = list(
    #' @field ContentHandlers Class which controls how Ciro encodes and
    #'   decodes different content types. See [ContentHandlers] for documentation.
    #'   User can add new encoding and decoding methods for new content types
    #'   using `set_encode` and `set_decode` methods.\cr
    #'   In theory user can replace it with his own class
    #'   (see `Ciro:::ContentHandlersFactory`). However we believe that in
    #'   the majority of the cases using [ContentHandlers] will be enough.
    ContentHandlers = NULL,
    #' @description
    #' Creates EncodeDecodeMiddleware middleware object.
    #' @param id Middleware id.
    initialize = function(id = "EncodeDecodeMiddleware") {
      self$ContentHandlers = ContentHandlersFactory$new()
      self$id = id

      self$process_request = function(request, response) {
        if (isTRUE(request$context$.ciro_lazy_decode)) {
          return(invisible(TRUE))
        }
        body = request$body
        empty_body = is.null(body) || (is.raw(body) && length(body) == 0L) ||
          (is_string(body) && !nzchar(body))
        # fast path: requests without content type and body need no decoding
        if (is.null(request$content_type) && empty_body) {
          return(invisible(TRUE))
        }
        # JSON decoders reject empty input; an empty body is left untouched
        if (is.null(request$decode) && empty_body &&
            identical(.normalize_media_type(request$content_type), "application/json")) {
          return(invisible(TRUE))
        }
        decode = request$decode
        if (!is.function(decode)) {
          decode = self$ContentHandlers$get_decode(content_type = request$content_type)
        }
        request$body = decode(body)
        invisible(TRUE)
      }

      self$process_response = function(request, response) {
        # streaming responses are sent chunk by chunk by the backend as-is
        if (!is.null(response$stream)) {
          return(invisible(TRUE))
        }
        # bodyless responses (204/304) and NULL bodies are not encoded
        status = response$status_code
        if (!is.null(status) && !is.na(status)) {
          status_int = as.integer(status)
          if ((status_int >= 100L && status_int < 200L) ||
              status_int %in% c(204L, 304L)) {
            return(invisible(TRUE))
          }
        }
        if (is.null(response$body)) {
          return(invisible(TRUE))
        }
        # this means that response wants Ciro to select how to encode
        # automatically
        encode = response$encode

        # fast path: single strings for plain content types are already
        # in their final representation
        if (is.null(encode) && is_string(response$body) &&
            is.null(names(response$body)) &&
            response$content_type %in% c("text/plain", "text/html", "text/css", "application/javascript")) {
          return(invisible(TRUE))
        }

        if (!is_string(response$body)) {
          if (!is.function(encode)) {
            encode = self$ContentHandlers$get_encode(response$content_type)
          }
          response$body = encode(response$body)
        } else {
          body_name = names(response$body)
          if (length(body_name) == 1L && !is.na(body_name) &&
              body_name %in% c("file", "tmpfile")) {
            # do nothing - body is considered as file path
          } else {
            if (!is.function(encode)) {
              encode = self$ContentHandlers$get_encode(response$content_type)
            }
            response$body = encode(response$body)
          }
        }
        invisible(TRUE)
      }
    }
  )
)
