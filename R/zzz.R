#' @import methods
#' @importFrom R6 R6Class
#' @import parallel
#' @importFrom uuid UUIDgenerate
#' @importFrom mime guess_type
#' @importFrom utils packageName packageVersion
#' @importFrom stats runif setNames
#' @importFrom checkmate assert assert_string test_string check_string assert_flag
#'   assert_function check_raw assert_raw assert_int assert_class assert_list
#'   assert_file_exists check_file_exists check_directory_exists
#' @importFrom Rcpp sourceCpp
#' @importFrom digest digest
#' @importFrom nanonext http_server handler tls_config
#' @importFrom mirai mirai daemons status
#' @importFrom later run_now
#' @importFrom promises then as.promise
#' @importFrom base64enc base64decode base64encode
#' @importFrom mizu mizu_pool mizu_submit mizu_pool_stop
#' @importFrom mori share
#' @useDynLib Ciro, .registration=TRUE
.onUnload = function(libpath) { # nocov start
  library.dynam.unload("Ciro", libpath)
} # nocov end

Ciro.headers.split = c(
  "accept",
  "accept-charset",
  "access-control-request-headers",
  "accept-encoding",
  "accept-language",
  "accept-patch",
  "accept-ranges",
  "allow",
  "cache-control",
  "connection",
  "content-encoding",
  "content-language",
  "cookie",
  "expect",
  "forwarded",
  "if-match",
  "if-none-match",
  "pragma",
  "proxy-authenticate",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
  "vary",
  "via",
  "warning",
  "www-authenticate",
  "x-forwarded-for"
)
.onLoad = function(...) { # nocov start
  # make it TRUE because only this way comments inside functions can be printed during
  # non-interactive execution (Rscript for example). Whithout comments won't be possible to parse
  # docstrings inside fucntions
  # options("keep.source" = TRUE)

  default_options = options()

  runtime_asserts = Sys.getenv("CIRO_RUNTIME_ASSERTS", unset = FALSE)
  runtime_asserts = isTRUE(as.logical(runtime_asserts))
  runtime_traceback = Sys.getenv("CIRO_RUNTIME_TRACEBACK", unset = FALSE)
  runtime_traceback = isTRUE(as.logical(runtime_traceback))
  ciro_options = list(
    "Ciro.runtime.asserts" = runtime_asserts,
    "Ciro.runtime.traceback" = runtime_traceback,
    "Ciro.headers.server" = paste(
      paste("Ciro", packageVersion("Ciro"), sep = "/"),
      paste("nanonext", packageVersion("nanonext"), sep = "/"),
      sep='; '
    ),
    "Ciro.headers.split" = Ciro.headers.split
  )

  toset = !(names(ciro_options) %in% names(default_options))
  if (any(toset)) options(ciro_options[toset])

  assign('HTTPError', HTTPErrorFactory$new(), envir = parent.env(environment()))
  assign('.req', Request$new(), envir = parent.env(environment()))
  assign('.res', Response$new(), envir = parent.env(environment()))
} # nocov end

#' @name IDE-hints
#' @title request and reponse placeholders for IDE hints
#'
#' @seealso [Request] [Response]
#' @examples
#' library(Ciro)
#'
#' app = Application$new()
#'
#' app$add_get("/foo", FUN = function(.req, .res) {
#'   # since .res is a dummy instance of Response class
#'   # exported by Ciro
#'   # IDE facilitates with autocompletion!
#'   .res$set_body("bar")
#'   # in the same time all the modifications happen with local objects
#'   # so you get right results in the end
#' })
#'
#' response = app$process_request(Request$new(path = "/foo"))
#' response$body


#' @rdname IDE-hints
#' @export
.req = NULL # see zzz.R on how Ciro initializes this object during .onLoad

#' @rdname IDE-hints
#' @export
.res = NULL # see zzz.R on how Ciro initializes this object during .onLoad
