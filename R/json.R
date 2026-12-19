# yyjsonr option objects are immutable lists; building them costs ~50 us while
# encoding itself takes a few microseconds, so keep one cached per setting.
.json_opts_cache = new.env(parent = emptyenv())

.json_write_opts = function(unbox = TRUE) {
  key = if (isTRUE(unbox)) "unbox" else "box"
  opts = .json_opts_cache[[key]]
  if (is.null(opts)) {
    opts = yyjsonr::opts_write_json(
      auto_unbox = unbox,
      dataframe = "columns",
      num_specials = "null",
      str_specials = "null",
      null = "null"
    )
    .json_opts_cache[[key]] = opts
  }
  opts
}

.json_read_opts = function() {
  opts = .json_opts_cache[["read"]]
  if (is.null(opts)) {
    opts = yyjsonr::opts_read_json(
      promote_num_to_string = TRUE,
      obj_of_arrs_to_df = FALSE,
      arr_of_objs_to_df = FALSE,
      arr_of_arrs_to_matrix = FALSE,
      length1_array_asis = FALSE
    )
    .json_opts_cache[["read"]] = opts
  }
  opts
}

#' @title Simple JSON encoder
#'
#' @description
#' Encode R objects as JSON using \code{yyjsonr}, a high-performance JSON
#' serialization library written in C.
#'
#' @param x the object to be encoded
#' @param unbox `TRUE` by default. Whether to unbox (simplify) arrays consisting
#' of a single element
#' @return JSON string
#' @export
#'
#' @examples
#' to_json(NULL)
#' to_json(list(name = "value"))
#'
to_json = function(x, unbox = TRUE)  {
  yyjsonr::write_json_str(x, .json_write_opts(unbox))
}

# internal: JSON response encoding straight to a raw vector (avoids an
# extra string copy for large payloads)
to_json_raw = function(x, unbox = TRUE) {
  res = yyjsonr::write_json_raw(x, .json_write_opts(unbox))
  # write_json_raw terminates the buffer with a NUL byte
  n = length(res)
  if (n > 0L && res[[n]] == as.raw(0)) {
    length(res) = n - 1L
  }
  return(res)
}

#' @title Simple JSON decoder
#'
#' @description
#' Decode JSON strings or raw vectors into R objects using \code{yyjsonr}, a
#' high-performance JSON serialization library written in C.
#'
#' @param x JSON string or raw vector to be decoded.
#' @return Decoded R object.
#' @export
#'
#' @examples
#' from_json('{"name":"value"}')
#' from_json(charToRaw('{"x":1}'))
#'
from_json = function(x) {
  opts = .json_read_opts()
  if (is.raw(x)) {
    return(yyjsonr::read_json_raw(x, opts))
  }
  yyjsonr::read_json_str(x, opts)
}
