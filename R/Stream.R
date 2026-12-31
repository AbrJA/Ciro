#' @title Creates Stream object
#'
#' @description
#' `Stream` represents a chunked HTTP response used for Server-Sent Events
#' (SSE), newline-delimited JSON (NDJSON) and other streaming formats.
#' Ciro creates a `Stream` for every request to a route registered with
#' `stream = TRUE` (see [Application]`$add_route()`) and passes it to the
#' producer function of a response marked with [Response]`$set_stream()`.
#'
#' @details
#' The connection stays open until `Stream$close()` is called (or the
#' producer function fails). Chunks sent with `Stream$send()` are delivered
#' immediately; HTTP headers are transmitted with the first non-empty chunk.
#' If the client disconnects, the next `Stream$send()` call detects it, marks
#' the stream as closed and returns `FALSE` (use `Stream$on_close()` to run
#' cleanup code such as unregistering the stream from a broadcast list).
#'
#' There is no implicit close when the producer function returns: a producer
#' may schedule chunks later (for example with `later::later()`) and **must**
#' call `Stream$close()` when the stream is finished.
#'
#' @export
#'
#' @seealso [Response] [Application]
#'
#' @examples
#' # Producer for a Server-Sent Events (SSE) endpoint.
#' # `stream` is created by Ciro when a request arrives and passed to the
#' # producer - here we only define and register the producer.
#' sse_producer = function(stream) {
#'   stream$send(nanonext::format_sse(data = "hello", id = "1"))
#'   stream$send(nanonext::format_sse(data = "world", id = "2"))
#'   stream$close()
#' }
#' rs = Response$new()
#' rs$set_content_type("text/event-stream")
#' rs$set_stream(sse_producer)
#'
Stream = R6::R6Class(
  classname = "Stream",
  public = list(
    #' @field id Connection identifier (integer).
    id = NULL,
    #' @description
    #' Creates Stream object. Normally called internally by Ciro.
    #' @param conn Connection object created by the `nanonext` HTTP server.
    #' @param status HTTP status code.
    #' @param headers Named character vector of HTTP response headers.
    initialize = function(conn, status = 200L, headers = character(0)) {
      checkmate::assert_int(status, lower = 100L, upper = 600L)
      private$conn = conn
      private$status = as.integer(status)
      private$headers = headers
      private$closed_ = FALSE
      private$sent_ = FALSE
      private$callbacks = list()
      self$id = conn$id
      invisible(self)
    },
    #' @description
    #' Sends a data chunk to the client. HTTP headers (status, response
    #' headers) are transmitted with the first non-empty chunk.
    #' @param data Character or raw vector; character vectors are collapsed
    #'   into a single string. Empty data is ignored (important: an empty
    #'   send would terminate a chunked response).
    #' @return Invisibly `TRUE` when the chunk was accepted (or was empty),
    #'   `FALSE` when the stream is already closed or the client
    #'   disconnected. In the latter case the stream is marked as closed and
    #'   `on_close` handlers are run.
    send = function(data) {
      if (private$closed_) {
        return(invisible(FALSE))
      }
      if (is.raw(data)) {
        if (length(data) == 0L) {
          return(invisible(TRUE))
        }
      } else if (is.character(data)) {
        # nanonext's connection send only transmits the first element of a
        # character vector - always collapse to a single string
        data = paste0(data, collapse = "")
        if (!nzchar(data)) {
          return(invisible(TRUE))
        }
      } else {
        stop("stream data must be a character or raw vector", call. = FALSE)
      }
      if (!private$sent_) {
        header_error = tryCatch({
          private$apply_headers()
          NULL
        }, error = function(e) e)
        if (inherits(header_error, "error")) {
          private$finish(send_close = FALSE)
          return(invisible(FALSE))
        }
      }
      res = tryCatch(
        private$conn$send(data),
        error = function(e) structure(list(), class = "CiroStreamSendError")
      )
      # nanonext reports a closed/broken connection through the returned
      # errorValue (class "errorValue", "try-error") instead of a condition
      if (inherits(res, "errorValue") || inherits(res, "CiroStreamSendError")) {
        private$finish(send_close = FALSE)
        return(invisible(FALSE))
      }
      private$sent_ = TRUE
      invisible(TRUE)
    },
    #' @description
    #' Finishes the stream: closes the connection (sends the terminal chunk
    #' of the chunked encoding) and runs all `on_close` handlers registered
    #' with `Stream$on_close()`. Calling `close()` on an already closed
    #' stream does nothing.
    #' @return Invisibly `TRUE` when this call closed the stream, `FALSE`
    #'   when it was already closed.
    close = function() {
      if (private$closed_) {
        return(invisible(FALSE))
      }
      private$finish(send_close = TRUE)
      invisible(TRUE)
    },
    #' @description
    #' Discards the stream without writing anything to the connection: marks
    #' it as closed and runs `on_close` handlers, but leaves the underlying
    #' connection open. Used internally by Ciro to replace a stream with an
    #' error response when the producer fails before sending the first chunk.
    #' @return Invisibly `TRUE` when this call closed the stream, `FALSE`
    #'   when it was already closed.
    abort = function() {
      if (private$closed_) {
        return(invisible(FALSE))
      }
      private$finish(send_close = FALSE)
      invisible(TRUE)
    },
    #' @description
    #' Registers a function to call when the stream closes (finished with
    #' `Stream$close()`, connection failure/disconnect detected by
    #' `Stream$send()`, or an error in the producer function). Useful to
    #' unregister the stream from broadcast lists. If the stream is already
    #' closed the function is called immediately.
    #' @param fun Function without arguments.
    #' @return `self` invisibly.
    on_close = function(fun) {
      checkmate::assert_function(fun)
      if (private$closed_) {
        try(fun(), silent = TRUE)
      } else {
        private$callbacks[[length(private$callbacks) + 1L]] = fun
      }
      invisible(self)
    }
  ),
  active = list(
    #' @field closed Read-only. `TRUE` when the stream was finished or the
    #'   connection was lost.
    closed = function(value) {
      if (!missing(value)) {
        stop("'closed' is read-only", call. = FALSE)
      }
      private$closed_
    },
    #' @field sent Read-only. `TRUE` once at least one chunk was transmitted
    #'   (HTTP headers have been sent and cannot be changed anymore).
    sent = function(value) {
      if (!missing(value)) {
        stop("'sent' is read-only", call. = FALSE)
      }
      private$sent_
    }
  ),
  private = list(
    conn = NULL,
    status = NULL,
    headers = NULL,
    closed_ = FALSE,
    sent_ = FALSE,
    callbacks = list(),
    apply_headers = function() {
      private$conn$set_status(private$status)
      headers = private$headers
      for (i in seq_along(headers)) {
        private$conn$set_header(names(headers)[[i]], headers[[i]])
      }
      invisible(NULL)
    },
    finish = function(send_close) {
      private$closed_ = TRUE
      if (send_close) {
        if (!private$sent_) {
          # nothing was sent yet: emit an empty chunked response so the
          # client receives a valid (empty) HTTP response instead of a
          # closed connection
          try({
            private$apply_headers()
            private$sent_ = TRUE
            private$conn$send("")
          }, silent = TRUE)
        }
        try(private$conn$close(), silent = TRUE)
      }
      callbacks = private$callbacks
      private$callbacks = list()
      for (cb in callbacks) {
        try(cb(), silent = TRUE)
      }
      invisible(NULL)
    }
  )
)
