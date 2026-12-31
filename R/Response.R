#' @title Creates Response object
#'
#' @description
#' Creates response object.
#'
#' @export
#'
#' @seealso [Request] [Application] [Stream]
#'
#' @examples
#' # init response
#' rs = Response$new()
#' # set body media type
#' rs$set_content_type("text/plain")
#' # set body content
#' rs$set_body("OK")
#' # set response status code
#' rs$set_status_code(200L)
#' # print response
#' rs
#'
#' # init response
#' rs = Response$new()
#' # static file path
#' file_path = system.file("DESCRIPTION", package = "Ciro")
#' # get last file modification timestamp
#' file_mtime = file.mtime(file_path)
#' # set body
#' rs$set_body(c("file" = file_path))
#' # set content type
#' rs$set_content_type("text/plain")
#' # set current timestamp
#' rs$set_date()
#' # set 'last-modified' header
#' rs$set_header("Last-Modified", as(file_mtime, "HTTPDate"))
#' # print response
#' rs
#'
Response = R6::R6Class(
  classname = "Response",
  public = list(
    #' @field body Response body.\cr
    #'   If it is a named character with a name `file` or `tmpfile`
    #'   then the value is considered as a path to a file and content oh this file
    #'   is served as body. The latter will be deleted once served.
    body = NULL,
    #' @field content_type Response body content (media) type. Will be translated
    #'   to `Content-type` header.
    content_type = NULL,
    #' @field headers Response headers.
    headers = NULL,
    #' @field status_code Response HTTP status code.
    status_code = NULL,
    #' @field cookies Response cookies. Will be translated to `Set-Cookie` headers.
    cookies = NULL,
    #' @field context Environment to store any data. Can be used in middlewares.
    context = NULL,
    #' @field encode Function to encode body for specific content.
    encode = NULL,
    #' @field stream Streaming producer function set with `Response$set_stream()`.
    #'   When not `NULL` the response is sent as a chunked stream (see [Stream])
    #'   and `body` is ignored.
    stream = NULL,
    #' @description
    #' Creates Response object
    #' @param body Response body.
    #' @param content_type Response body content (media) type.
    #' @param headers Response headers.
    #' @param status_code Response status code.
    #' @param encode Function to encode body for specific content.
    #' @param ... Not used at this moment.
    initialize = function(body = NULL,
                          content_type = "text/plain",
                          headers = list("Server" = getOption("Ciro.headers.server")),
                          status_code = 200L,
                          encode = NULL,
                          ...) {

      .check_no_dots(..., .fn = "Response$new()")
      if (!is.numeric(status_code) || length(status_code) != 1L ||
          is.na(status_code) || status_code != as.integer(status_code) ||
          status_code < 100L || status_code > 599L) {
        stop("status_code must be an integer in 100..599", call. = FALSE)
      }
      if (!is_string(content_type) || is.na(content_type) ||
          !grepl("/", content_type, fixed = TRUE)) {
        stop("content_type must be a valid media type", call. = FALSE)
      }
      if (!is.list(headers) ||
          (length(headers) > 0L &&
           (is.null(names(headers)) || any(!nzchar(names(headers)))))) {
        stop("headers must be a named list", call. = FALSE)
      }
      if (!is.null(encode) && !is.function(encode)) {
        stop("encode must be a function or NULL", call. = FALSE)
      }
      assert_http_header_value(content_type, "content type")
      if (length(headers) > 0L) {
        for (nm in names(headers)) {
          assert_http_header_name(nm)
          if (.is_managed_response_header(nm)) {
            stop(sprintf("HTTP header '%s' is managed by Ciro", nm), call. = FALSE)
          }
        }
        for (val in headers) {
          if (is.character(val)) {
            for (v in val) assert_http_header_value(v)
          }
        }
      }

      self$content_type = content_type
      self$body = body
      self$headers = headers
      self$status_code = as.integer(status_code)
      self$cookies = list()
      self$context = new.env(parent = emptyenv())
      self$encode = encode
    },
    #' @description
    #' Resets response object. This is not useful for end user, but useful for
    #'   Ciro internals - resetting R6 class is much faster then initialize it.
    reset = function() {
      self$body = NULL
      self$set_content_type("text/plain")
      self$headers = list("Server" = getOption("Ciro.headers.server"))
      self$status_code = 200L
      self$cookies = list()
      self$context = new.env(parent = emptyenv())
      self$encode = NULL
      self$stream = NULL
    },
    #' @description
    #' Set content type for response body.
    #' @param content_type Response body content (media) type.
    set_content_type = function(content_type = 'text/plain') {
      if (!is_string(content_type) || is.na(content_type) ||
          !grepl("/", content_type, fixed = TRUE)) {
        stop("content_type must be a valid media type", call. = FALSE)
      }
      assert_http_header_value(content_type, "content type")
      self$content_type = content_type
      return(invisible(self))
    },
    #' @description
    #' Set HTTP status code for response. See [docs on MDN](https://developer.mozilla.org/en-US/docs/Web/HTTP/Status).
    #' @param code Status code as integer number.
    set_status_code = function(code) {
      if (!is.numeric(code) || length(code) != 1L || is.na(code) ||
          code != as.integer(code) || code < 100L || code > 599L) {
        stop("status code must be an integer in 100..599", call. = FALSE)
      }
      self$status_code = as.integer(code)
      return(invisible(self))
    },
    #' @description
    #' Convenience helper: sets `content_type` to `"application/json"`, the
    #' body and optionally the status code.
    #' @param body Body to encode as JSON (list, atomic vector, data.frame...).
    #' @param status Optional HTTP status code.
    #' @return `self` invisibly.
    json = function(body, status = NULL) {
      if (!is.null(status)) {
        self$set_status_code(as.integer(status))
      }
      self$set_content_type("application/json")
      self$set_body(body)
      invisible(self)
    },
    #' @description
    #' Convenience helper: sets a text body and optionally the status code.
    #' @param body Character body.
    #' @param status Optional HTTP status code.
    #' @param content_type Text media type (`"text/plain"` by default).
    #' @return `self` invisibly.
    text = function(body, status = NULL, content_type = "text/plain") {
      if (!is.null(status)) {
        self$set_status_code(as.integer(status))
      }
      self$set_content_type(content_type)
      self$set_body(body)
      invisible(self)
    },
    #' @description
    #' Determine whether or not the response header exists.
    #' @param name Header field name.
    #' @return Logical value.
    has_header = function(name) {
      if (!is_string(name) || is.na(name)) stop("name must be a character scalar", call. = FALSE)
      if (length(self$headers) == 0L) return(FALSE)
      any(tolower(names(self$headers)) == tolower(name))
    },
    #' @description
    #' Get HTTP response header value (case-insensitive). If requested header is
    #'   empty returns `default`.
    #' @param name Header field name.
    #' @param default Default value if header does not exists.
    #' @return Header field values (character string).
    get_header = function(name, default = NULL) {
      if (!is_string(name) || is.na(name)) stop("name must be a character scalar", call. = FALSE)
      if (!is.null(default) && !is_string(default)) stop("default must be a character scalar", call. = FALSE)
      if (length(self$headers) == 0L) return(default)
      idx = match(tolower(name), tolower(names(self$headers)))
      if (is.na(idx)) return(default)
      self$headers[[idx]]
    },
    #' @description
    #' Set HTTP response header (case-insensitive). Managed headers
    #'   (`Content-Type`, `Content-Length`, `Transfer-Encoding`, `Connection`,
    #'   `Set-Cookie`) are not allowed.
    #' @param name Header field name.
    #' @param value  Header field value.
    set_header = function(name, value) {
      if (!is_string(name) || is.na(name)) stop("name must be a character scalar", call. = FALSE)
      if (!is_string(value) || is.na(value)) stop("value must be a character scalar", call. = FALSE)
      assert_http_header_name(name)
      assert_http_header_value(value)
      lname = tolower(name)
      if (lname %in% c("content-type", "content-length")) {
        warning("'Content-Length' and 'Content-Type' are managed by Ciro - ",
                "use `set_content_type()` to change the response content type.")
        return(invisible(self))
      }
      if (lname == "set-cookie") {
        warning("Use 'set_cookie' method instead")
        return(invisible(self))
      }
      if (lname %in% c("transfer-encoding", "connection")) {
        warning(sprintf("'%s' is managed by Ciro", name))
        return(invisible(self))
      }
      idx = if (length(self$headers) > 0L) {
        match(lname, tolower(names(self$headers)))
      } else {
        NA_integer_
      }
      if (!is.na(idx)) {
        self$headers[[idx]] = value
      } else {
        self$headers[[name]] = value
      }
      return(invisible(self))
    },
    #' @description
    #' Unset HTTP response header (case-insensitive).
    #' @param name Header field name.
    #' @return Logical value.
    delete_header = function(name) {
      if (!is_string(name) || is.na(name)) stop("name must be a character scalar", call. = FALSE)
      if (length(self$headers) > 0L) {
        idx = which(tolower(names(self$headers)) == tolower(name))
        if (length(idx) > 0L) {
          self$headers[idx] = NULL
        }
      }
      return(invisible(TRUE))
    },
    #' @description
    #' Append HTTP response header (case-insensitive). If header exists `,`
    #'   separator will be used. Don't use this method to set cookie (use
    #' `set_cookie` method instead).
    #' @param name Header field name.
    #' @param value  Header field value.
    append_header = function(name, value) {
      if (!is_string(name) || is.na(name)) stop("name must be a character scalar", call. = FALSE)
      if (!is_string(value) || is.na(value)) stop("value must be a character scalar", call. = FALSE)
      assert_http_header_name(name)
      assert_http_header_value(value)
      lname = tolower(name)
      if (lname %in% c("content-type", "content-length")) {
        warning("'Content-Length' and 'Content-Type' are managed by Ciro - ",
                "use `set_content_type()` to change the response content type.")
        return(invisible(self))
      }
      if (lname == "set-cookie") {
        warning("Use 'set_cookie' method instead")
        return(invisible(self))
      }
      if (lname %in% c("transfer-encoding", "connection")) {
        warning(sprintf("'%s' is managed by Ciro", name))
        return(invisible(self))
      }
      idx = if (length(self$headers) > 0L) {
        match(lname, tolower(names(self$headers)))
      } else {
        NA_integer_
      }
      if (!is.na(idx)) {
        self$headers[[idx]] = append(self$headers[[idx]], value)
      } else {
        self$headers[[name]] = value
      }
      return(invisible(self))
    },
    #' @description
    #' Set `Date` HTTP header. See [docs on MDN](https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/Date).
    #' @param dtm POSIXct value.
    set_date = function(dtm = Sys.time()) {
      checkmate::assert_posixct(dtm, null.ok = TRUE)
      res = as(dtm, "HTTPDate")
      self$set_header("Date", res)
      return(invisible(self))
    },
    #' @description
    #' Unset `Date` HTTP header.
    #' @return Logical value.
    unset_date = function() {
      self$delete_header("Date")
      return(invisible(TRUE))
    },
    #' @description
    #' Set cookie. See [docs on MDN](https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/Set-Cookie).
    #' @param name Cookie name.
    #' @param value Cookie value.
    #' @param expires Cookie expires date and time (POSIXct).
    #' @param max_age Max cookie age (integer).
    #' @param domain Cookie domain.
    #' @param path Cookie path.
    #' @param secure Cookie secure flag.
    #' @param http_only Cookie HTTP only flag.
    set_cookie = function(name, value, expires = NULL, max_age = NULL, domain = NULL,
                          path = NULL, secure = NULL, http_only = NULL) {
      if (isTRUE(getOption('Ciro.runtime.asserts', TRUE))) {
        checkmate::assert_string(name)
        checkmate::assert_string(value)
        checkmate::assert_posixct(expires, null.ok = TRUE)
        checkmate::assert_int(max_age, lower = 0L, null.ok = TRUE)
        checkmate::assert_string(domain, null.ok = TRUE)
        checkmate::assert_string(path, null.ok = TRUE)
        checkmate::assert_flag(secure, null.ok = TRUE)
        checkmate::assert_flag(http_only, null.ok = TRUE)
      }

      assert_http_header_name(name, "cookie name")
      assert_http_header_value(value, "cookie value")
      if (grepl("[;]", value, useBytes = TRUE)) {
        stop("invalid HTTP cookie value: ';' is not allowed", call. = FALSE)
      }
      if (!is.null(domain)) {
        assert_http_header_value(domain, "cookie domain")
        if (grepl(";", domain, useBytes = TRUE)) stop("invalid cookie domain", call. = FALSE)
      }
      if (!is.null(path)) {
        assert_http_header_value(path, "cookie path")
        if (grepl(";", path, useBytes = TRUE)) stop("invalid cookie path", call. = FALSE)
      }
      if (!is.null(expires)) expires = as(expires, "HTTPDate")
      cookie = list(
        name = name,
        value = value,
        expires = expires,
        max_age = max_age,
        domain = domain,
        path = path,
        secure = secure,
        http_only = http_only
      )
      cookie = compact_list(cookie)
      self$cookies[[name]] = cookie
      return(invisible(self))
    },
    #' @description
    #' Unset cookie with given name.
    #' @param name Cookie name.
    #' @return Logical value.
    unset_cookie = function(name) {
      if (isTRUE(getOption('Ciro.runtime.asserts', TRUE))) {
        checkmate::assert_string(name)
      }
      self$cookies[[name]] = NULL
      return(invisible(TRUE))
    },
    #' @description
    #' Set response body.
    #' @param body Response body.
    set_body = function(body) {
      self$body = body
      return(invisible(self))
    },
    #' @description
    #' Marks the response as a chunked stream (Server-Sent Events, NDJSON,
    #' etc.) and registers a producer function. The producer is called by the
    #' server (on the main event loop) with a [Stream] object once the
    #' response pipeline finishes; it must call `stream$close()` when done.
    #' Use `content_type` and response headers for the streaming format
    #' (e.g. `"text/event-stream"` for SSE, `"application/x-ndjson"` for
    #' NDJSON).
    #'
    #' Streaming handlers always run synchronously in the server process; the
    #' route must be registered with `stream = TRUE` (see
    #' [Application]`$add_route()`). Background workers (`mirai`/`mizu`)
    #' cannot stream partial results, so a `set_stream()` call inside an
    #' asynchronous handler results in a 500 error.
    #'
    #' Do not reference pooled `request` and `response` objects inside the
    #' producer or callbacks scheduled for later - copy the values you need
    #' into local variables first.
    #' @param producer Function of one argument (`stream`), called when the
    #'   response should be streamed.
    #' @return `self` invisibly.
    set_stream = function(producer) {
      checkmate::assert_function(producer, nargs = 1L)
      self$stream = producer
      return(invisible(self))
    },
    #' @description
    #' Set response fields.
    #' @param status_code Response HTTP status code.
    #' @param body Response body.
    #' @param content_type content_type Response body content (media) type.
    set_response = function(status_code, body = NULL, content_type = self$content_type) {
      if (!is.numeric(status_code) || length(status_code) != 1L ||
          is.na(status_code) || status_code != as.integer(status_code) ||
          status_code < 100L || status_code > 599L) {
        stop("status code must be an integer in 100..599", call. = FALSE)
      }
      if (!is_string(content_type) || is.na(content_type) ||
          !grepl("/", content_type, fixed = TRUE)) {
        stop("content_type must be a valid media type", call. = FALSE)
      }
      assert_http_header_value(content_type, "content type")

      status_code_int = as.integer(status_code)
      status_code_char = as.character(status_code)

      # default standard body message
      if (is.null(body)) {
        body = status_codes[[status_code_char]]
      }
      self$body = body
      self$status_code = status_code_int
      self$content_type = content_type
      return(invisible(self))
    },
    #' @description
    #' Print method.
    print = function() {
      cat("<Ciro Response>")
      cat("\n")
      cat("  status code:", self$status)
      cat("\n")
      cat("  content-type:", self$content_type)
      cat("\n")
      if (length(self$headers) > 0L) {
        cat("  <Headers>")
        cat("\n")
        cat(sprintf("    %s: %s\n", names(self$headers), as.character(self$headers)), sep = "")
      }
      if (length(self$cookies) > 0L) {
        cat("  <Cookies>")
        cat("\n")
        cookie_values = vapply(
          self$cookies,
          function(x) paste0(x[["name"]], "=", x[["value"]]),
          character(1)
        )
        cat(sprintf("    %s\n", cookie_values), sep = "")
      }
    }
  ),
  active = list(
    #' @field status Paste together status code and description.
    status = function() {
      code = as.character(self$status_code)
      res = paste(code, status_codes[[code]])
      return(res)
    }
  )
)
