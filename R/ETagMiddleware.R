.etag_quote = function(hash) {
  h = as.character(hash)[1L]
  if (is.na(h) || grepl('^W/".*"$|^".*"$', h)) {
    return(h)
  }
  paste0('"', h, '"')
}

.etag_tokens = function(x) {
  if (is.null(x)) return(character(0))
  x = as.character(x)
  x = x[!is.na(x) & nzchar(trimws(x))]
  if (length(x) == 0L) return(character(0))
  x = unlist(strsplit(x, ",", fixed = TRUE), use.names = FALSE)
  x = trimws(x)
  x = sub("^W/", "", x)
  x = gsub('^"|"$', "", x)
  x[!is.na(x) & nzchar(x)]
}

.etag_parse_date = function(x, time_fmt) {
  if (is.null(x) || length(x) == 0L) return(NULL)
  x = x[[1L]]
  if (is.na(x) || !nzchar(x)) return(NULL)
  d = tryCatch(as.POSIXlt(
    x, tryFormats = c(
      time_fmt, "%FT%TZ", "%Y-%m-%d %H:%M:%OS", "%Y/%m/%d %H:%M:%OS",
      "%Y-%m-%d %H:%M", "%Y/%m/%d %H:%M", "%Y-%m-%d", "%Y/%m/%d"
    ), tz = "GMT"
  ), error = function(e) NULL)
  if (is.null(d) || is.na(d)) NULL else d
}

#' @title Creates ETag middleware object
#'
#' @description
#' Adds ETag to an [Application]. \cr
#'
#' ETags are header information that enable the caching of content.
#' If enabled, Ciro will return an ETag (eg a hash of a file) alongside
#' the last time it was modified.
#' When a request is sent, additional headers such as
#' [`If-None-Match`](https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/If-None-Match),
#' [`If-Match`](https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/If-Match),
#' [`If-Modified-Since`](https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/If-Modified-Since),
#' and
#' [`If-Unmodified-Since`](https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/If-UnModified-Since),
#' can be passed to the server as well.
#'
#' If the conditions are met (matching hash for `If-None-Match` or an unchanged
#' file for `If-Modified-Since`), the server does not send the requested body
#' and returns a
#' [304](https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/304) status
#' code, indicating, that the data on the requesting device is up-to-date.
#'
#' Note that if both headers are provided, the `If-None-Match` header takes
#' precedence.
#'
#' Furthermore, the middleware also supports the headers `If-Match`, which
#' returns the object if the hash matches (it also supports "*" to always return
#' the file), as well as `If-Unmodified-Since`, which returns the object if it
#' has not been modified since a certain time.
#' If the conditions are not met, a
#' [412](https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/412) status
#' code is returned (Precondition Failed).
#' See examples below.
#'
#' @export
#'
#' @seealso
#' [Middleware] [Application]
#'
#' @references
#' [MDN](https://developer.mozilla.org/en/docs/Web/HTTP/Headers/ETag)
#'
#' @examples
#' #############################################################################
#' # setup a static directory with ETag caching
#'
#' static_dir = file.path(tempdir(), "static")
#' if (!dir.exists(static_dir)) dir.create(static_dir)
#'
#' file_path = file.path(static_dir, "example.txt")
#' writeLines("Hello World", file_path)
#'
#' # get the time the file was last modified in UTC time
#' last_modified = as.POSIXlt(file.info(file_path)[["mtime"]], tz = "UTC")
#' file_hash = digest::digest(file = file_path, algo = "crc32")
#'
#' time_fmt = "%a, %d %b %Y %H:%M:%S GMT"
#'
#'
#'
#' #############################################################################
#' # setup the Application with the ETag Middleware
#' app = Application$new()
#' app$append_middleware(ETagMiddleware$new())
#' app$add_static(path = "/", static_dir)
#'
#'
#'
#' #############################################################################
#' # Example Requests
#'
#' # Request the file returns the file with ETag headers
#' req = Request$new(path = "/example.txt")
#' # note that it also returns the Last-Modified and ETag headers
#' app$process_request(req)
#'
#'
#' # provide matching hash of the file in the If-None-Match header to check Etag
#' # => 304 Not Modified (Can be cached)
#' req = Request$new(path = "/example.txt",
#'                   headers = list("If-None-Match" = file_hash))
#' # note status_code 304 Not Modified
#' app$process_request(req)
#'
#'
#' # provide a wrong hash, returns the file normally
#' req = Request$new(path = "/example.txt",
#'                   headers = list("If-None-Match" = "WRONG HASH"))
#' app$process_request(req)
#'
#'
#' # alternatively, you can provide a timestamp in the If-Modified-Since header
#' # => 304 Not Modified (Can be cached)
#' modified_since = format(last_modified + 1, time_fmt)
#' req = Request$new(path = "/example.txt",
#'                   headers = list("If-Modified-Since" = modified_since))
#' app$process_request(req)
#'
#'
#' # provide both headers: If-None-Match takes precedence
#' # in this case:
#' #  - if none match => modified (No cache)
#' #  - if modified since => NOT MODIFIED (cached)
#' # => Overall: modified = no cache
#' modified_since = format(last_modified + 1, time_fmt)
#' req = Request$new(path = "/example.txt",
#'                   headers = list("If-None-Match" = "CLEARLY WRONG",
#'                                  "If-Modified-Since" = modified_since))
#' app$process_request(req)
#'
#'
#' # provide matching hash of the file in the If-Match header to check Etag
#' # => 412 Precondition Failed
#' req = Request$new(path = "/example.txt",
#'                   headers = list("If-Match" = "OTHER HASH"))
#' # note status_code 412 Precondition Failed
#' app$process_request(req)
#'
#'
#' # Use If-Unmodified-Since
#' unmodified_since = format(last_modified - 1, time_fmt)
#' req = Request$new(path = "/example.txt",
#'                   headers = list("If-Unmodified-Since" = unmodified_since)
#' )
#' # note status_code 412 Precondition Failed
#' app$process_request(req)
#'
#'
#'
#' #############################################################################
#'
#' # use an alternative hash function (use name of the file)
#' hash_on_filename = function(x) x
#' # also use an alternate last_modified time function
#' always_1900 = function(x) as.POSIXlt("1900-01-01 12:34:56", tz = "GMT")
#'
#'
#' # setup the app again
#' app = Application$new(middleware = list(
#'   ETagMiddleware$new(hash_function = hash_on_filename,
#'                      last_modified_function = always_1900)
#' ))
#' app$add_static(path = "/", file_path = static_dir)
#'
#'
#' # test the requests
#' req = Request$new(path = "/example.txt")
#' (res = app$process_request(req))
#'
#' filename = res$body[["file"]]
#' req = Request$new(path = "/example.txt",
#'                   headers = list("If-None-Match" = filename))
#' app$process_request(req)
ETagMiddleware = R6::R6Class(
  classname = "EtagMiddleware",
  inherit = Middleware,
  public = list(
    #' @field hash_function Function that takes an object or file and computes
    #' the hash of it
    hash_function = NA,
    #' @field last_modified_function Function that takes an object or file and
    #' computes the last time it was modified
    last_modified_function = NA,
    #' @description
    #' Creates ETag middleware object
    #' @param routes Routes paths to protect.
    #' @param match How routes will be matched: exact or partial (as prefix).
    #' @param id Middleware id.
    #' @param hash_function a function that generates the ETag hash.
    #' The function takes the body of the response and returns a single
    #' character. Default is crc32 using [digest::digest].
    #' @param last_modified_function a function that takes the body of the
    #' response and returns the last time this was changed. The default is to
    #' take the mtime (last time the file was modified) if its a file,
    #' if the body does not contain a file, the current time is returned (
    #' resulting in no caching)
    initialize = function(routes = "/", match = "partial",
                          id = "ETagMiddleware",
                          hash_function = function(body) {
                            if ("file" %in% names(body)) {
                              digest::digest(file = body[["file"]],
                                             algo = "crc32")
                            } else {
                              digest::digest(body, algo = "crc32")
                            }
                          },
                          last_modified_function = function(body) {
                            if ("file" %in% names(body)) {
                              as.POSIXlt(file.info(body[["file"]])[["mtime"]],
                                         tz = "GMT")
                            } else {
                              as.POSIXlt(Sys.time(), tz = "GMT")
                            }
                          }) {
      checkmate::assert_character(routes, pattern = "^/")
      checkmate::assert_subset(match, c("exact", "partial"))
      checkmate::assert_string(id, min.chars = 1L)

      if (length(match) == 1L) {
        match = rep(match, length(routes))
      }
      if (length(routes) != length(match)) {
        stop("length 'match' must be 1 or equal length 'routes'")
      }

      self$id = id

      if (!is.function(hash_function))
        stop("hash_function must be a function returning a hash of an object")
      if (!is.function(last_modified_function))
        stop("last_modified_function must be a function returning a POSIXlt")

      self$hash_function = hash_function
      self$last_modified_function = last_modified_function


      # check if the time is printed correctly (Eg Thursday is Thu and not Do)
      date = format(as.Date("2000-03-07"), "%a %d %b %Y")
      if (date != "Tue 07 Mar 2000") {
        warning(sprintf(paste(
          "Your LC_TIME locale is set to 'C' to format dates correctly.",
          "Reset with: Sys.setlocale(\"LC_TIME\", \"%s\")",
          sep = "\n"), Sys.getlocale("LC_TIME")))
        Sys.setlocale("LC_TIME", "C")
      }


      self$process_request =  function(request, response) {
        invisible(TRUE)
      }

      self$process_response = function(request, response) {

        # streaming responses have no body to hash and cannot be cached
        if (!is.null(response$stream)) {
          return(invisible(TRUE))
        }

        # Check the path of the request
        if (!.matches_route_path(request$path, routes, match) ||
            is.null(response$status_code) || is.na(response$status_code) ||
            response$status_code >= 300) {
          return()
        }

        time_fmt = "%a, %d %b %Y %H:%M:%S GMT"
        actual_hash = self$hash_function(response$body)
        actual_tokens = .etag_tokens(actual_hash)
        etag_value = .etag_quote(actual_hash)
        last_modified = self$last_modified_function(response$body)
        is_get_head = request$method %in% c("GET", "HEAD")
        set_validators = function() {
          response$set_header("Last-Modified", format(last_modified, time_fmt))
          response$set_header("ETag", etag_value)
        }

        # If-Match takes precedence over If-Unmodified-Since
        im = request$get_header("if-match", NULL)
        im_tokens = .etag_tokens(im)
        if (length(im_tokens) > 0L && !"*" %in% im_tokens &&
            !any(actual_tokens %in% im_tokens)) {
          response$set_body(NULL)
          response$set_status_code(412L)
          response$set_content_type("text/plain")
          return()
        }

        # If-Unmodified-Since is ignored when If-Match is present
        ius = request$get_header("if-unmodified-since", NULL)
        if (length(im_tokens) == 0L && !is.null(ius)) {
          ius_date = .etag_parse_date(ius, time_fmt)
          if (!is.null(ius_date) && !is.na(last_modified) && last_modified > ius_date) {
            response$set_body(NULL)
            response$set_status_code(412L)
            response$set_content_type("text/plain")
            return()
          }
        }

        # Check for If-None-Match Header
        inm = request$get_header("if-none-match", NULL)
        inm_tokens = .etag_tokens(inm)
        if (length(inm_tokens) > 0L &&
            ("*" %in% inm_tokens || any(actual_tokens %in% inm_tokens))) {
          response$set_body(NULL)
          response$set_status_code(if (is_get_head) 304L else 412L)
          response$set_content_type("text/plain")
          if (is_get_head) set_validators()
          return()
        }

        # If-Modified-Since takes precedence over Last-Modified only when
        # If-None-Match is not present
        ims = request$get_header("if-modified-since", NULL)
        if (length(inm_tokens) == 0L && !is.null(ims)) {
          ims_date = .etag_parse_date(ims, time_fmt)
          if (!is.null(ims_date) && !is.na(last_modified) && last_modified <= ims_date) {
            response$set_body(NULL)
            response$set_status_code(304L)
            response$set_content_type("text/plain")
            set_validators()
            return()
          }
        }

        # No Caching... Add Last Modified and ETag header
        set_validators()
        invisible(TRUE)
      }
    }
  )
)
