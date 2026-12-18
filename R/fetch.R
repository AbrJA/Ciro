#' @title Non-blocking HTTP fetch helper for deferred handlers
#'
#' @description
#' Thin convenience wrapper around `nanonext::ncurl_aio()` that returns a
#' promise directly and can inherit the route timeout from a [Request]
#' object (`request$context$timeout_ms`). Intended for handlers registered
#' with `defer = TRUE`, where the returned promise resolves on the server's
#' event loop without occupying a background worker.
#'
#' @param url URL to fetch.
#' @param timeout Timeout in milliseconds (same unit as
#'   `nanonext::ncurl_aio()`). When `NULL` and `.req` is supplied, uses
#'   `.req$context$timeout_ms` (set by route/application `timeout`). `NULL`
#'   otherwise means no explicit timeout.
#' @param ... Additional arguments passed to `nanonext::ncurl_aio()` (for
#'   example `response = TRUE`, `method`, `headers`, `data`, `tls`).
#' @param .req Optional [Request] object used to inherit the route timeout.
#' @return A promise resolving to the `ncurl_aio` result (or rejecting on
#'   network error/timeout; NNG timeouts are reported as `504` by deferred
#'   routes).
#' @export
#' @examples
#' \dontrun{
#' app$add_get("/proxy", function(.req, .res) {
#'   promises::then(
#'     ciro_fetch("https://api.example.com/data", .req = .req, response = TRUE),
#'     function(value) .res$json(list(status = value$status, data = value$data))
#'   )
#' }, defer = TRUE, timeout = 5)
#' }
ciro_fetch = function(url, timeout = NULL, ..., .req = NULL) {
  checkmate::assert_string(url, min.chars = 1L)
  if (is.null(timeout) && !is.null(.req)) {
    timeout = .req$context$timeout_ms
  }
  checkmate::assert_number(timeout, lower = 0, finite = TRUE, null.ok = TRUE)
  timeout_ms = if (is.null(timeout)) NULL else as.integer(round(timeout))
  aio = nanonext::ncurl_aio(url, ..., timeout = timeout_ms)
  promises::as.promise(aio)
}
