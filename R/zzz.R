#' @import methods
#' @importFrom Rcpp sourceCpp
#' @importFrom utils packageName packageVersion
#' @importFrom stats setNames
# `pkg::fun` calls made only inside R6 class methods are not visible to
# R CMD check's "All declared Imports should be used" scan, so keep one
# importFrom() entry per namespace used that way (R6, uuid, digest, base64enc,
# mori). Everything else is referenced from plain functions and needs no import.
#' @importFrom R6 R6Class
#' @importFrom uuid UUIDgenerate
#' @importFrom digest digest
#' @importFrom base64enc base64decode base64encode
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
# Strip source references from R6 methods at load time. Installed packages built
# with keep.source would otherwise serialize Request/Response/Application
# instances with megabytes of srcref data (they are sent to workers/app.rds).
.scrub_r6_srcref = function(ns) {
  scrub_fun = function(f) {
    if (is.function(f)) utils::removeSource(f) else f
  }
  scrub_list = function(x) lapply(x, scrub_fun)
  assign_field = function(obj, field, value) {
    tryCatch({
      assign(field, value, envir = obj)
      TRUE
    }, error = function(e) FALSE)
  }
  nms = ls(ns, all.names = TRUE)
  for (nm in nms) {
    obj = tryCatch(get(nm, envir = ns, inherits = FALSE), error = function(e) NULL)
    if (!inherits(obj, "R6ClassGenerator")) {
      next
    }
    for (field in c("public_methods", "private_methods", "active",
                    "public_fields", "private_fields")) {
      vals = tryCatch(get(field, envir = obj, inherits = FALSE),
                      error = function(e) NULL)
      if (!is.null(vals)) {
        assign_field(obj, field, scrub_list(vals))
      }
    }
    cm = tryCatch(get("clone_method", envir = obj, inherits = FALSE),
                  error = function(e) NULL)
    if (is.function(cm)) {
      assign_field(obj, "clone_method", utils::removeSource(cm))
    }
  }
  invisible(NULL)
}

.onLoad = function(...) { # nocov start
  # make it TRUE because only this way comments inside functions can be printed during
  # non-interactive execution (Rscript for example). Whithout comments won't be possible to parse
  # docstrings inside fucntions
  # options("keep.source" = TRUE)

  default_options = options()

  runtime_asserts = Sys.getenv("CIRO_RUNTIME_ASSERTS", unset = "TRUE")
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
  if (!any(c("roxygen2", "pkgload") %in% loadedNamespaces())) {
    .scrub_r6_srcref(environment(.onLoad))
  }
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
#' app$add_get("/foo", function(.req, .res) {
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
