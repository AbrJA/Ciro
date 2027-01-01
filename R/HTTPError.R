error_methods = c(
  'bad_request',
  'unauthorized',
  'forbidden',
  'not_found',
  'method_not_allowed',
  'not_acceptable',
  'conflict',
  'gone',
  'length_required',
  'precondition_failed',
  'payload_too_large',
  'uri_too_long',
  'unsupported_media_type',
  'range_not_satisfiable',
  'unprocessable_entity',
  'locked',
  'failed_dependency',
  'precondition_required',
  'too_many_requests',
  'request_header_fields_too_large',
  'unavailable_for_legal_reasons',
  'internal_server_error',
  'not_implemented',
  'bad_gateway',
  'service_unavailable',
  'gateway_timeout',
  'version_not_supported',
  'insufficient_storage',
  'loop_detected',
  'network_authentication_required'
)

#' @title Helps to generate HTTP error responses
#'
#' @description
#' **Global Object** which holds functions to raise common http error responses.
#' Most of the time this class is used jointly with [raise]. \cr
#' For example calling
#' `raise(HTTPError$bad_request(body = "request is invalid"))` from any place in the user code will
#' interrupt request processing and return response with status code = 400 and body = "request is invalid".
#'
#' @export
#'
#' @seealso [raise] [Application]
#'
#' @examples
#' check_list = function(x) {
#'   if (!is.list(x)) raise(HTTPError$bad_request())
#'   invisible(TRUE)
#' }
#' check_list(list())
#' try(check_list(1), silent = TRUE)
#'
HTTPError = NULL # see zzz.R on how Ciro initializes this object during .onLoad


#' @title Creates HTTPErrorFactory object
#'
#' @description
#' Class to generate HTTP error responses.
#'
#' @describeIn HTTPError Factory class to generate HTTP error responses.
#'
#' @keywords internal
#'
HTTPErrorFactory = R6::R6Class(
  classname = "HTTPError",
  public = list(
    #' @field content_type Type of the error response.
    content_type = NULL,
    #' @field encode Function to encode response body.
    encode = NULL,
    #' @description
    #' Creates HTTPError object.
    #' @param content_type Type of the error response.
    #' @param encode Function to encode response body.
    initialize = function(content_type = "text/plain", encode = as.character) {
      self$set_content_type(content_type)
      self$set_encode(encode)
    },
    #' @description
    #' Set content type of response.
    #'
    #' @details
    #' Modifying [HTTPError] will have global impact on Ciro functionality.
    #'
    #' By default `HTTPError` is used by [Application] in order to produce http
    #'   errors (404, 500, etc). Hence changing `HTTPError` with
    #' `HTTPErrorFactory$set_content_type()` will impact not only user code, but
    #'   also the errors format produced by Ciro. Same holds for
    #'   `HTTPErrorFactory$set_encode()` method below.
    #'
    #' @param content_type Type of the error response.
    set_content_type = function(content_type) {
      self$content_type = content_type
      return(invisible(self))
    },
    #' @description
    #' Set encode for the given content type.
    #' @param encode Function to encode response body.
    set_encode = function(encode) {
      self$encode = encode
      return(invisible(self))
    },
    #' @description
    #' Resets `HTTPError` to the default Ciro state.
    reset = function() {
      self$set_content_type("text/plain")
      self$set_encode(as.character)
      invisible(self)
    },
    #' @description
    #' Generate HTTP error response with a given status code and body.
    #' @param status_code HTTP status code.
    #' @param body Response body.
    #' @param ... Additional named arguments which will be passed to `Response$new()`.
    #'   `headers` may be particularly useful.
    #' @return [Response] object.
    error = function(status_code, body, ...) {
      if (missing(body)) {
        private$prepare_response(status_code, ...)
      } else {
        private$prepare_response(status_code, body = body, ...)
      }
    },
    #' @description Generate 400 Bad Request response.
    #' @param ... Passed to [Response]`$new()`.
    bad_request = function(...) private$prepare_response(400L, ...),
    #' @description Generate 401 Unauthorized response.
    #' @param ... Passed to [Response]`$new()`.
    unauthorized = function(...) private$prepare_response(401L, ...),
    #' @description Generate 403 Forbidden response.
    #' @param ... Passed to [Response]`$new()`.
    forbidden = function(...) private$prepare_response(403L, ...),
    #' @description Generate 404 Not Found response.
    #' @param ... Passed to [Response]`$new()`.
    not_found = function(...) private$prepare_response(404L, ...),
    #' @description Generate 405 Method Not Allowed response.
    #' @param ... Passed to [Response]`$new()`.
    method_not_allowed = function(...) private$prepare_response(405L, ...),
    #' @description Generate 406 Not Acceptable response.
    #' @param ... Passed to [Response]`$new()`.
    not_acceptable = function(...) private$prepare_response(406L, ...),
    #' @description Generate 409 Conflict response.
    #' @param ... Passed to [Response]`$new()`.
    conflict = function(...) private$prepare_response(409L, ...),
    #' @description Generate 410 Gone response.
    #' @param ... Passed to [Response]`$new()`.
    gone = function(...) private$prepare_response(410L, ...),
    #' @description Generate 411 Length Required response.
    #' @param ... Passed to [Response]`$new()`.
    length_required = function(...) private$prepare_response(411L, ...),
    #' @description Generate 412 Precondition Failed response.
    #' @param ... Passed to [Response]`$new()`.
    precondition_failed = function(...) private$prepare_response(412L, ...),
    #' @description Generate 413 Payload Too Large response.
    #' @param ... Passed to [Response]`$new()`.
    payload_too_large = function(...) private$prepare_response(413L, ...),
    #' @description Generate 414 URI Too Long response.
    #' @param ... Passed to [Response]`$new()`.
    uri_too_long = function(...) private$prepare_response(414L, ...),
    #' @description Generate 415 Unsupported Media Type response.
    #' @param ... Passed to [Response]`$new()`.
    unsupported_media_type = function(...) private$prepare_response(415L, ...),
    #' @description Generate 416 Range Not Satisfiable response.
    #' @param ... Passed to [Response]`$new()`.
    range_not_satisfiable = function(...) private$prepare_response(416L, ...),
    #' @description Generate 422 Unprocessable Entity response.
    #' @param ... Passed to [Response]`$new()`.
    unprocessable_entity = function(...) private$prepare_response(422L, ...),
    #' @description Generate 423 Locked response.
    #' @param ... Passed to [Response]`$new()`.
    locked = function(...) private$prepare_response(423L, ...),
    #' @description Generate 424 Failed Dependency response.
    #' @param ... Passed to [Response]`$new()`.
    failed_dependency = function(...) private$prepare_response(424L, ...),
    #' @description Generate 428 Precondition Required response.
    #' @param ... Passed to [Response]`$new()`.
    precondition_required = function(...) private$prepare_response(428L, ...),
    #' @description Generate 429 Too Many Requests response.
    #' @param ... Passed to [Response]`$new()`.
    too_many_requests = function(...) private$prepare_response(429L, ...),
    #' @description Generate 431 Request Header Fields Too Large response.
    #' @param ... Passed to [Response]`$new()`.
    request_header_fields_too_large = function(...) private$prepare_response(431L, ...),
    #' @description Generate 451 Unavailable For Legal Reasons response.
    #' @param ... Passed to [Response]`$new()`.
    unavailable_for_legal_reasons = function(...) private$prepare_response(451L, ...),
    #' @description Generate 500 Internal Server Error response.
    #' @param ... Passed to [Response]`$new()`.
    internal_server_error = function(...) private$prepare_response(500L, ...),
    #' @description Generate 501 Not Implemented response.
    #' @param ... Passed to [Response]`$new()`.
    not_implemented = function(...) private$prepare_response(501L, ...),
    #' @description Generate 502 Bad Gateway response.
    #' @param ... Passed to [Response]`$new()`.
    bad_gateway = function(...) private$prepare_response(502L, ...),
    #' @description Generate 503 Service Unavailable response.
    #' @param ... Passed to [Response]`$new()`.
    service_unavailable = function(...) private$prepare_response(503L, ...),
    #' @description Generate 504 Gateway Timeout response.
    #' @param ... Passed to [Response]`$new()`.
    gateway_timeout = function(...) private$prepare_response(504L, ...),
    #' @description Generate 505 HTTP Version Not Supported response.
    #' @param ... Passed to [Response]`$new()`.
    version_not_supported = function(...) private$prepare_response(505L, ...),
    #' @description Generate 507 Insufficient Storage response.
    #' @param ... Passed to [Response]`$new()`.
    insufficient_storage = function(...) private$prepare_response(507L, ...),
    #' @description Generate 508 Loop Detected response.
    #' @param ... Passed to [Response]`$new()`.
    loop_detected = function(...) private$prepare_response(508L, ...),
    #' @description Generate 511 Network Authentication Required response.
    #' @param ... Passed to [Response]`$new()`.
    network_authentication_required = function(...) private$prepare_response(511L, ...)
  ),
  private = list(
    prepare_response = function(status_code, ...) {
      # default standard message
      ARGS = list(...)
      body_missing = TRUE
      if ("body" %in% names(ARGS)) {
        body = ARGS[["body"]]
        ARGS[["body"]] = NULL
        body_missing = FALSE
      } else if (length(ARGS) > 0L && (is.null(names(ARGS)) || !nzchar(names(ARGS)[[1L]]))) {
        body = ARGS[[1L]]
        ARGS = ARGS[-1L]
        body_missing = FALSE
      }
      if (body_missing || is.null(body)) {
        body = list(error = paste(status_code, status_codes[[as.character(status_code)]]))
      }
      res = do.call(
        Response$new,
        c(
          list(
            body = body,
            content_type = self$content_type,
            status_code = as.integer(status_code),
            encode = self$encode
          ),
          ARGS
        )
      )
      class(res) = c('HTTPError', class(res))
      res
    }
  )
)

#' @title Interrupts request processing
#'
#' @description
#' Interrupts request processing and signals Ciro to return HTTPError
#'
#' @param x instance of [Response]. Can be created using [HTTPError].
#' see examples.
#'
#' @return None - stops execution of the current expression and executes an error action.
#'
#' @export
#'
#' @seealso [HTTPError] [Application]
#'
#' @examples
#' # catch exception
#' res = try(raise(HTTPError$bad_request()), silent = TRUE)
#' cond = attr(res, "condition")
#' # response is a valid Response instace
#' identical(cond$response$body$error, "400 Bad Request")
#'
raise = function(x) {
  exception = errorCondition("raise", response = x, class = "HTTPErrorRaise")
  stop(exception)
}
