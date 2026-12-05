#' @title Simple JSON encoder
#'
#' @description
#' Encode R objects as JSON. Uses \code{yyjsonr} by default which provides
#' high-performance JSON serialization written in C. Falls back to
#' \code{jsonlite} when 'yyjsonr' is not installed.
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
  if (requireNamespace("yyjsonr", quietly = TRUE)) {
    opts = yyjsonr::opts_write_json(
      auto_unbox = unbox,
      dataframe = "columns",
      num_specials = "null",
      str_specials = "null",
      null = "null"
    )
    return(yyjsonr::write_json_str(x, opts))
  }
  res = jsonlite::toJSON(x, dataframe = 'columns', auto_unbox = unbox, null = 'null', na = 'null')
  unclass(res)
}

from_json = function(x) {
  if (is.raw(x)) {
    if (requireNamespace("yyjsonr", quietly = TRUE)) {
      opts = yyjsonr::opts_read_json(
        promote_num_to_string = TRUE,
        obj_of_arrs_to_df = FALSE,
        arr_of_objs_to_df = FALSE,
        arr_of_arrs_to_matrix = FALSE,
        length1_array_asis = FALSE
      )
      return(yyjsonr::read_json_raw(x, opts))
    }
    x = rawToChar(x)
  }
  if (requireNamespace("yyjsonr", quietly = TRUE)) {
    opts = yyjsonr::opts_read_json(
      promote_num_to_string = TRUE,
      obj_of_arrs_to_df = FALSE,
      arr_of_objs_to_df = FALSE,
      arr_of_arrs_to_matrix = FALSE,
      length1_array_asis = FALSE
    )
    return(yyjsonr::read_json_str(x, opts))
  }
  jsonlite::parse_json(txt = x, simplifyVector = TRUE, simplifyDataFrame = FALSE, simplifyMatrix = FALSE)
}
