#' @title HTTP Date class
#'
#' @description
#' Conversions between POSIXct to HTTP Date objects.
#'
#' @details
#' The coercion methods accept a `from` object (`numeric`, `POSIXct` or
#' `HTTPDate`).
#'
#' @name HTTPDate-class
#' @rdname HTTPDate-class
#'
#' @exportClass HTTPDate
#'
#' @references
#' [RFC7231](https://datatracker.ietf.org/doc/html/rfc7231#section-7.1.1.1)
#' [MDN](https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/Date)
#'
#' @examples
#' # convert POSIXct to HTTP date string
#' as(0, "HTTPDate") # Thu, 01 Jan 1970 00:00:00 GMT
#' as(Sys.time(), "HTTPDate")
#' # parse HTTP date string to POSIXct
#' dt = "Thu, 01 Jan 1970 00:00:00 GMT"
#' class(dt) = "HTTPDate"
#' as(dt, "POSIXct")
setClass("HTTPDate")

as_http_date = function(from) {
  if (is.null(from) || length(from) == 0L || anyNA(from)) {
    return(NULL)
  }
  res = .http_date_format(as.POSIXlt(from, tz = "GMT"))
  return(structure(res, class = "HTTPDate"))
}

setAs("NULL", "HTTPDate", function(from)  {
  as_http_date(from)
})

setAs("integer", "HTTPDate", function(from)  {
  from = as.POSIXct(from, origin = "1970-01-01", tz = "GMT")
  as_http_date(from)
})

setAs("numeric", "HTTPDate", function(from)  {
  from = as.POSIXct(from, origin = "1970-01-01", tz = "GMT")
  as_http_date(from)
})

setAs(c("POSIXct"), "HTTPDate", function(from)  {
  as_http_date(from)
})



from_http_date = function(from) {
  if (is.null(from)) {
    return(NULL)
  }
  if (length(from) > 1L) {
    out = lapply(as.character(from), .http_parse_date)
    return(as.POSIXct(unlist(out), origin = "1970-01-01", tz = "GMT"))
  }
  res = .http_parse_date(as.character(from))
  if (is.null(res)) {
    stop("cannot parse HTTP date", call. = FALSE)
  }
  res
}

setAs("HTTPDate", "POSIXct", function(from)  {
  from_http_date(from)
})

setAs("NULL", "POSIXct", function(from)  {
  from_http_date(from)
})
