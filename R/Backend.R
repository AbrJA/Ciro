#nocov start
#' @title Creates Backend object
#'
#' @description Creates Backend object.
#'
#' @keywords internal
#'
Backend = R6::R6Class(
  classname = "Backend",
  public = list(
    #' @description
    #' Creates Backend object.
    initialize = function() {},
    #' @description
    #' Starts backend.
    #' @param app [Application] object.
    #' @param port HTTP port.
    #' @param ... Passed to backend.
    start = function(app, port, ...) {
      stop("not implemented")
    }
  ),
  private = list()
)

#nocov end

#' @title Creates nanonext backend for processing HTTP requests
#'
#' @description
#' Creates BackendNanonext object which starts [Application] using the
#' `nanonext` HTTP server. The server runs at the C level (NNG), is
#' cross-platform (Linux, macOS, Windows) and supports TLS and WebSockets.
#'
#' @details
#' Requests are processed on the R main thread through the `later` event
#' loop. Handlers marked as asynchronous (see [Application] `async` /
#' `executor` arguments) are dispatched to background workers (`mirai`
#' daemons or a `mizu` pool) and the event loop keeps serving other
#' requests while the worker computes - the main thread never blocks on
#' a handler.
#' @export
#'
BackendNanonext = R6::R6Class(
  classname = "BackendNanonext",
  inherit = Backend,
  public = list(
    #' @description
    #' Creates BackendNanonext object.
    #' @param ... Not used at the moment.
    initialize = function(...) {
      private$headers_to_split = checkmate::assert_character(getOption("Ciro.headers.split", character()))
      invisible(self)
    },
    #' @description
    #' Starts Ciro application from current R session.
    #' @param app [Application] object.
    #' @param http_port HTTP port for application. Negative values (such as -1)
    #'   means not to expose plain http.
    #' @param host Host (interface) to bind to. `"127.0.0.1"` by default.
    #' @param tls Path to a PEM-encoded server certificate or a
    #'   `nanonext::tls_config()` object. When provided the server serves
    #'   HTTPS instead of HTTP.
    #' @param n_workers Number of background workers started for asynchronous
    #'   handlers (`mirai` daemons or `mizu` pool). Ignored when the
    #'   application executor is `"sync"`.
    #' @param background Whether to launch the server in a background process
    #'   on UNIX.
    #' @param ... Not used at the moment.
    #' @return [ApplicationProcess] object when `background = TRUE`.
    start = function(app, http_port = 8080, host = "127.0.0.1", tls = NULL,
                     n_workers = 1L, background = FALSE, ...) { # nocov start
      checkmate::assert_int(http_port)
      checkmate::assert_string(host, min.chars = 1L)
      checkmate::assert_int(n_workers, lower = 1L)
      checkmate::assert_flag(background)

      if (length(app$endpoints) == 0L) {
        app$logger$warn("", context = "'Application' doesn't have any endpoints")
      }
      app$logger$info("", context = list(http_port = http_port, endpoints = app$endpoints))

      if (!identical(app$executor, "sync")) {
        app$start_workers(n_workers)
      }

      url = sprintf("http://%s:%d", host, http_port)

      # streaming handler: the callback returns immediately; async handlers
      # register a promise that sends the response later from the event loop.
      # This is what allows true concurrency (the synchronous handler
      # contract of nanonext would force the callback to block until the
      # worker finishes).
      handler_fn = function(conn, req) {
        request = self$set_request(req)
        result = try(app$process_request(request), silent = TRUE)
        if (inherits(result, "try-error")) {
          app$logger$error("",
            context = list(request_id = request$id, message = as.character(result))
          )
          return(private$send_response(conn, app$HTTPError$internal_server_error()))
        }
        if (inherits(result, "CiroTask")) {
          promises::then(
            promises::as.promise(result$task),
            onFulfilled = function(value) {
              response = try(app$finalize_task(result, value), silent = TRUE)
              if (inherits(response, "try-error")) {
                response = app$HTTPError$internal_server_error()
              }
              private$send_response(conn, response)
            },
            onRejected = function(error) {
              response = try(app$finalize_task(result, error), silent = TRUE)
              if (inherits(response, "try-error")) {
                response = app$HTTPError$internal_server_error()
              }
              private$send_response(conn, response)
            }
          )
          return(invisible())
        }
        private$send_response(conn, result)
        invisible()
      }

      if (is.character(tls) && length(tls) == 1L) {
        tls = nanonext::tls_config(server = tls)
      }

      server = nanonext::http_server(
        url = url,
        handlers = nanonext::handler_stream("/", handler_fn, method = "*", prefix = TRUE),
        tls = tls
      )

      if (isTRUE(background) && .Platform$OS.type == "unix") {
        pid = parallel::mcparallel(server$serve(), detached = TRUE)[["pid"]]
        return(ApplicationProcess$new(pid))
      }
      server$serve()
      return(invisible(server))
    }, # nocov end
    #' @description
    #' Parse nanonext HTTP request and construct [Request] object.
    #' @param req List received from the nanonext HTTP handler: contains
    #'   `method`, `uri`, `headers` (named character vector) and `body`
    #'   (raw vector).
    #' @return [Request] object.
    set_request = function(req) {
      uri = req[["uri"]]
      query_string = NULL
      if (grepl("?", uri, fixed = TRUE)) {
        parts = strsplit(uri, "?", fixed = TRUE)[[1L]]
        uri = parts[[1L]]
        query_string = parts[[2L]]
      }
      headers = private$parse_headers(req[["headers"]])
      body = req[["body"]]
      if (is.null(body)) {
        body = raw()
      }
      method = req[["method"]]
      content_type = headers[["content-type"]]

      # pooled Request: reuse one instance and overwrite its fields.
      # The async executor keeps an independent snapshot of the request,
      # so reuse is safe once the task has been dispatched.
      request = private$request_pool
      if (is.null(request)) {
        request = Request$new(
          path = uri,
          method = method,
          headers = headers,
          body = body,
          content_type = content_type
        )
        private$request_pool = request
      } else {
        request$path = uri
        request$method = method
        request$headers = headers
        request$body = body
        request$content_type = content_type
        request$parameters_query = list()
        request$parameters_body = list()
        request$parameters_path = list()
        request$files = list()
        request$cookies = list()
        request$context = new.env(parent = emptyenv())
        request$decode = NULL
        request$set_id()
      }
      request$parameters_query = private$parse_query(query_string)
      private$parse_body_and_content_type(body, request)
      private$parse_cookies(request)
      return(request)
    },
    #' @description
    #' Convert [Response] object to the structure consumed by the nanonext
    #'   HTTP server.
    #' @param response [Response] object.
    #' @return List with `status` (integer), `headers` (named character
    #'   vector) and `body` (character or raw vector).
    convert_response = function(response) {
      body = response$body

      headers = character(0)
      if (length(response$headers) > 0L) {
        headers = vapply(response$headers, as.character, FUN.VALUE = character(1))
        names(headers) = names(response$headers)
      }
      if (length(response$cookies) > 0L) {
        cookies = cpp_format_cookies(as.list(response$cookies))
        cookies = strsplit(cookies, "\r\n", fixed = TRUE)[[1L]]
        cookies = sub("^Set-Cookie: ", "", cookies)
        headers = c(headers, c("Set-Cookie" = paste(cookies, collapse = ", ")))
      }

      # serve file bodies "as is" (no encoding applied)
      if (is_string(body)) {
        body_name = names(body)
        if (isTRUE(body_name %in% c("file", "tmpfile"))) {
          fl = unname(body)
          if (!file.exists(fl)) {
            return(list(
              status = 500L,
              headers = c("Content-Type" = "text/plain; charset=utf-8"),
              body = "500 Internal Server Error (file not found)"
            ))
          }
          body = readBin(fl, what = "raw", n = file.info(fl)$size)
          if (identical(body_name, "tmpfile")) {
            unlink(fl)
          }
        }
      }
      if (is.null(body)) {
        body = character()
      }

      if (is.raw(body) || is.character(body)) {
        if (!"Content-Type" %in% names(headers) &&
            !"content-type" %in% tolower(names(headers)) &&
            is_string(response$content_type)) {
          headers = c(c("Content-Type" = response$content_type), headers)
        }
        # nanonext does not set Content-Length for empty bodies, which makes
        # keep-alive clients wait forever (no termination signal on the wire)
        if (length(body) == 0L || (is_string(body) && !nzchar(body))) {
          headers = c(headers, c("Content-Length" = "0"))
        }
        return(list(status = response$status_code, headers = headers, body = body))
      }
      return(list(
        status = 500L,
        headers = c("Content-Type" = "text/plain; charset=utf-8"),
        body = "500 Internal Server Error (body is not character or raw)"
      ))
    }
  ),
  private = list(
    headers_to_split = NULL,
    request_pool = NULL,
    send_response = function(conn, response) {
      wire = self$convert_response(response)
      headers = wire$headers
      # chunked transfer encoding is managed by the server - these headers
      # must not be forwarded
      headers = headers[!tolower(names(headers)) %in% c("content-length", "transfer-encoding")]
      body = wire$body
      if (is.null(body)) {
        body = character()
      }
      if (length(body) == 0L) {
        body = ""
      }
      conn$set_status(wire$status)
      for (i in seq_along(headers)) {
        conn$set_header(names(headers)[[i]], headers[[i]])
      }
      conn$send(body)
      conn$close()
      invisible()
    },
    parse_headers = function(headers) {
      res = list()
      if (length(headers) > 0L) {
        nm = tolower(names(headers))
        for (i in seq_along(headers)) {
          value = headers[[i]]
          if (nm[[i]] %in% private$headers_to_split && grepl(",", value, fixed = TRUE)) {
            value = trimws(strsplit(value, ",", fixed = TRUE)[[1L]])
          }
          res[[nm[[i]]]] = value
        }
      }
      return(res)
    },
    parse_query = function(query_string) {
      res = structure(list(), names = character())
      if (is_string(query_string) && nzchar(query_string)) {
        parts = strsplit(query_string, "&", fixed = TRUE)[[1L]]
        pairs = strsplit(parts, "=", fixed = TRUE)
        keys = vapply(pairs, `[[`, FUN.VALUE = character(1), 1L)
        values = vapply(pairs, function(pair) {
          if (length(pair) > 1L) pair[[2L]] else ""
        }, FUN.VALUE = character(1))
        keys = cpp_url_decode(gsub("+", " ", keys, fixed = TRUE))
        values = cpp_url_decode(gsub("+", " ", values, fixed = TRUE))
        res = as.list(values)
        names(res) = keys
        # omit empty keys and empty values
        res = res[nzchar(names(res)) & nzchar(values)]
      }
      return(res)
    },
    parse_form_urlencoded = function(body, request) {
      if (length(body) > 0L) {
        body = rawToChar(body)
        parts = strsplit(body, "&", fixed = TRUE)[[1L]]
        pairs = strsplit(parts, "=", fixed = TRUE)
        keys = vapply(pairs, `[[`, FUN.VALUE = character(1), 1L)
        values = vapply(pairs, function(pair) {
          if (length(pair) > 1L) pair[[2L]] else ""
        }, FUN.VALUE = character(1))
        keys = cpp_url_decode(gsub("+", " ", keys, fixed = TRUE))
        values = cpp_url_decode(gsub("+", " ", values, fixed = TRUE))
        res = as.list(values)
        names(res) = keys
        res = res[nzchar(names(res)) & nzchar(values)]
        request$parameters_body = res
      }
      return(request)
    },
    parse_form_multipart = function(body, request) {
      boundary = cpp_parse_multipart_boundary(request$content_type)
      res = cpp_parse_multipart_body(body, boundary)
      if (length(res$values) > 0L) {
        values = unlist(res$values, use.names = TRUE)
        values = values[nzchar(names(values)) & nzchar(values)]
        keys = cpp_url_decode(names(values))
        values = cpp_url_decode(values)
        request$parameters_body[keys] = values
      }
      if (length(res$files) > 0L) {
        request$files = res$files
        keys = cpp_url_decode(names(res$files))
        values = cpp_url_decode(vapply(res$files, "[[", character(1), "filename"))
        request$parameters_body[keys] = values
      }
      return(request)
    },
    parse_body_and_content_type = function(body, request) {
      if (is.null(request$content_type)) {
        request$content_type = "text/plain"
      }
      if (length(body) == 0L) {
        return(request)
      }
      if (identical(request$content_type, "application/x-www-form-urlencoded")) {
        return(private$parse_form_urlencoded(body, request))
      }
      if (startsWith(request$content_type, "multipart/form-data")) {
        return(private$parse_form_multipart(body, request))
      }
      return(request)
    },
    parse_cookies = function(request) {
      cookie = request$headers[["cookie"]]
      if (!is.null(cookie)) {
        if (length(cookie) > 1L) {
          cookie = paste(cookie, collapse = "; ")
        }
        request$cookies = cpp_parse_cookies(trimws(strsplit(cookie, ";", fixed = TRUE)[[1L]]))
      }
      return(request)
    }
  )
)

#' @title Creates ApplicationProcess object
#'
#' @description
#' Creates ApplicationProcess to hold PID of a running application started
#' in background mode by `BackendNanonext$start(background = TRUE)`.
#' @export
#'
ApplicationProcess = R6::R6Class(
  classname = "ApplicationProcess",
  public = list(
    #' @field pid Process identificator.
    pid = NULL,
    #' @description
    #' Creates ApplicationProcess object
    #' @param pid Process identificator.
    initialize = function(pid) {
      self$pid = pid
    },
    #' @description
    #' Send signal to process.
    #' @param signal Signal code.
    kill = function(signal = 15L) {
      # get child processes
      child_pids = suppressWarnings(system(sprintf("pgrep -P %s", self$pid), intern = TRUE))
      # kill all
      tools::pskill(c(self$pid, child_pids), signal)
    }
  )
)
