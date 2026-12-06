#' @title Simple JSON encoder
#'
#' @description
#' Encode R objects as JSON using \code{yyjsonr}, a high-performance JSON
#' serialization library written in C.
#'
#' @param x the object to be encoded
#' @param unbox `TRUE` by default. Whether to unbox (simplify) arrays consists
#' of a single element
#' @return JSON string
#' @export
#'
#' @examples
#' to_json(NULL)
#' to_json(list(name = "value"))
#'
to_json = function(x, unbox = TRUE)  {
  opts = yyjsonr::opts_write_json(
    auto_unbox = unbox,
    dataframe = "columns",
    num_specials = "null",
    str_specials = "null",
    null = "null"
  )
  yyjsonr::write_json_str(x, opts)
}

# internal: JSON response encoding straight to a raw vector (avoids an
# extra string copy for large payloads)
to_json_raw = function(x, unbox = TRUE) {
  opts = yyjsonr::opts_write_json(
    auto_unbox = unbox,
    dataframe = "columns",
    num_specials = "null",
    str_specials = "null",
    null = "null"
  )
  res = yyjsonr::write_json_raw(x, opts)
  # write_json_raw terminates the buffer with a NUL byte
  n = length(res)
  if (n > 0L && res[[n]] == as.raw(0)) {
    res = res[-n]
  }
  return(res)
}

from_json = function(x) {
  opts = yyjsonr::opts_read_json(
    promote_num_to_string = TRUE,
    obj_of_arrs_to_df = FALSE,
    arr_of_objs_to_df = FALSE,
    arr_of_arrs_to_matrix = FALSE,
    length1_array_asis = FALSE
  )
  if (is.raw(x)) {
    return(yyjsonr::read_json_raw(x, opts))
  }
  yyjsonr::read_json_str(x, opts)
}
