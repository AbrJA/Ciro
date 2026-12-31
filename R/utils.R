# Null-coalescing infix. Base R only provides %||% since R 4.4.0, while Ciro
# supports R >= 4.3.0, so keep a package-local definition with identical
# semantics (shadowing the base version when present).
`%||%` = function(x, y) {
  if (is.null(x)) y else x
}

# Reject unexpected `...` arguments instead of silently ignoring them
# (protects the public API from typos such as `asnyc = TRUE`). Uses
# ...length()/...names() so argument values are never evaluated.
.check_no_dots = function(..., .fn = "function") {
  n = ...length()
  if (n > 0L) {
    nms = ...names()
    nms[is.na(nms) | !nzchar(nms)] = "<unnamed>"
    stop(
      sprintf("%s does not accept argument(s): %s",
              .fn, paste(unique(nms), collapse = ", ")),
      call. = FALSE
    )
  }
  invisible(TRUE)
}

# borrowed from
# https://github.com/r-lib/evaluate/blob/f0119259b3a1d335e399ac2235e91bb0e5b769b6/R/traceback.r#L29
try_capture_stack = function(expr, env = environment()) {
  quoted_code = quote(expr)
  capture_calls = function(e) {
    e$calls = utils::head(sys.calls()[-seq_len(frame + 7)], -2)
    signalCondition(e)
  }
  frame = sys.nframe()
  tryCatch(
    withCallingHandlers(eval(quoted_code, env), error = capture_calls),
    error = identity
  )
}

get_traceback = function(err) {
  # no expanded traceback
  if (inherits(err, "try-error")) {
    condition = attr(err, "condition", exact = TRUE)
    if (is.null(condition) || !is.list(condition)) {
      condition = err
    }
    err_msg = condition[["message"]]
    if (is.null(err_msg)) err_msg = as.character(err)
    err_call = condition[["call"]]
    call_msg = if (is.null(err_call)) {
      character(0)
    } else {
      utils::capture.output(print(err_call))
    }
    list(
      error = err_msg,
      call = call_msg,
      traceback = list()
    )
  } else {
    err_msg = err$message
    stack_msg = lapply(err$calls, function(x) utils::capture.output(print(x)))
    call_msg  = utils::capture.output(print(err$call))
    list(error = err_msg, call = call_msg, traceback = stack_msg)
  }
}

guess_mime = function(file_path, content_type = NULL) {
  if (is.null(content_type))
    content_type = mime::guess_type(file_path)
  content_type
}

compact_list = function(x) {
  x[lengths(x) > 0L]
}

is_string = function(x) {
  is.character(x) && length(x) == 1L
}

is_path = function(path) {
  is_string(path) && startsWith(path, "/")
}

to_string = function(x) {
  if (is.raw(x)) {
    x = rawToChar(x)
  }
  paste(as.character(x), collapse = "\n")
}

list_named = function(length = 0, names = NULL) {
  if (!(is.numeric(length) && (length(length) == 1) && is.finite(length)))
    stop("invalid 'length' argument - should be finite numeric")

  if (length < 0 || length != as.integer(length))
    stop("invalid 'length' argument - should be non-negative integer")

  if (is.null(names)) {
    names = if (length == 0) character(0) else paste0("V", seq_len(length))
  }
  if (!is.character(names) || (length(names) != length))
    stop("invalid 'names' argument - should be character of size 'length'")

  setNames(vector("list", length), names)
}

# url_encode = function(x) {
#   vapply(x, utils::URLencode, "", reserved = TRUE, USE.NAMES = FALSE)
# }

# url_decode = function(x) {
#   vapply(x, utils::URLdecode, "", USE.NAMES = FALSE)
# }


# Handlers dispatched to background workers are serialized with every task.
# When an app is built inside a factory function, handler closures capture
# the factory's environment, which usually includes the Application object
# itself - sending the whole app graph to the worker on every request.
# For asynchronous handlers we rebuild a minimal environment containing only
# bindings actually referenced by the handler (and helper functions defined
# in the same local environment), flattening local parent frames into it.
.is_local_env = function(env) {
  !nzchar(environmentName(env))
}

.find_local_binding = function(name, env) {
  e = env
  while (.is_local_env(e)) {
    if (exists(name, envir = e, inherits = FALSE)) {
      return(list(
        env = e,
        value = get(name, envir = e, inherits = FALSE)
      ))
    }
    e = parent.env(e)
  }
  NULL
}

# Parsed user code (source(), test files) carries srcref attributes on every
# node of the function body; serializing them sends the source file with the
# handler. Strip them from the copies sent to workers.
.strip_srcref = function(x) {
  if (!is.null(attr(x, "srcref", exact = TRUE)) ||
      !is.null(attr(x, "srcfile", exact = TRUE)) ||
      !is.null(attr(x, "wholeSrcref", exact = TRUE))) {
    for (nm in c("srcref", "srcfile", "wholeSrcref")) {
      if (!is.null(attr(x, nm, exact = TRUE))) {
        attr(x, nm) = NULL
      }
    }
  }
  if (is.call(x) || is.expression(x) || is.pairlist(x)) {
    for (i in seq_along(x)) {
      if (identical(x[[i]], quote(expr = ))) {
        next
      }
      el = x[[i]]
      if (is.language(el) || is.expression(el) || is.pairlist(el)) {
        x[[i]] = .strip_srcref(el)
      }
    }
  }
  x
}

.strip_function_srcref = function(fun) {
  if (!is.null(attr(fun, "srcref", exact = TRUE))) {
    attr(fun, "srcref") = NULL
  }
  body(fun) = .strip_srcref(body(fun))
  fm = formals(fun)
  if (!is.null(fm)) {
    formals(fun) = .strip_srcref(fm)
  }
  fun
}

.prune_local_value = function(value, state) {
  if (is.function(value) && .is_local_env(environment(value))) {
    origin = environment(value)
    copy = .strip_function_srcref(value)
    environment(copy) = state$new_env
    state$queue[[length(state$queue) + 1L]] = list(fun = copy, origin = origin)
    return(copy)
  }
  if (is.list(value) && !is.object(value)) {
    for (i in seq_along(value)) {
      el = value[[i]]
      if ((is.function(el) && .is_local_env(environment(el))) ||
          (is.list(el) && !is.object(el))) {
        value[[i]] = .prune_local_value(el, state)
      }
    }
  }
  value
}

.prune_scan = function(fun, origin, state) {
  new_env = state$new_env
  fg = codetools::findGlobals(fun, merge = FALSE)
  needed = unique(c(fg$variables, fg$functions))
  for (nm in needed) {
    if (exists(nm, envir = new_env, inherits = FALSE)) {
      next
    }
    binding = .find_local_binding(nm, origin)
    if (is.null(binding)) {
      next
    }
    value = binding$value
    if (isTRUE(state$busy[[nm]])) {
      assign(nm, value, envir = new_env)
      next
    }
    state$busy[[nm]] = TRUE
    if (is.function(value) && .is_local_env(environment(value))) {
      fun_origin = environment(value)
      copy = .strip_function_srcref(value)
      environment(copy) = new_env
      state$queue[[length(state$queue) + 1L]] = list(fun = copy, origin = fun_origin)
      value = copy
    } else {
      value = .prune_local_value(value, state)
    }
    assign(nm, value, envir = new_env)
    state$busy[[nm]] = NULL
  }
  invisible(NULL)
}

.prune_handler_env = function(fun) {
  env = environment(fun)
  if (!.is_local_env(env)) {
    return(.strip_function_srcref(fun))
  }
  root = env
  while (.is_local_env(root)) {
    root = parent.env(root)
  }
  state = new.env(parent = emptyenv())
  state$new_env = new.env(parent = root)
  state$queue = list()
  state$busy = new.env(parent = emptyenv())
  fun2 = .strip_function_srcref(fun)
  environment(fun2) = state$new_env
  .prune_scan(fun2, env, state)
  while (length(state$queue) > 0L) {
    item = state$queue[[1L]]
    state$queue[[1L]] = NULL
    .prune_scan(item$fun, item$origin, state)
  }
  fun2
}


.is_http_token = function(x) {
  is_string(x) && nzchar(x) && grepl("^[!#$%&'*+.^_`|~0-9A-Za-z-]+$", x, useBytes = TRUE)
}

assert_http_header_name = function(name, label = "header name") {
  if (!.is_http_token(name)) {
    stop(sprintf("invalid HTTP %s", label), call. = FALSE)
  }
  invisible(TRUE)
}

assert_http_header_value = function(value, label = "header value") {
  if (!is_string(value) || is.na(value)) {
    stop(sprintf("HTTP %s must be a character scalar", label), call. = FALSE)
  }
  bytes = charToRaw(value)
  if (length(bytes) > 0L) {
    ctl = bytes < as.raw(0x20) & bytes != as.raw(0x09)
    if (any(ctl) || any(bytes == as.raw(0x7f))) {
      stop(sprintf("invalid HTTP %s: control characters are not allowed", label), call. = FALSE)
    }
  }
  invisible(TRUE)
}

.is_managed_response_header = function(name) {
  tolower(name) %in% c("content-type", "content-length", "transfer-encoding",
                       "connection", "set-cookie")
}

.normalize_media_type = function(content_type) {
  trimws(tolower(sub(";.*$", "", content_type)))
}

.matches_route_path = function(path, routes, match) {
  if (length(routes) == 0L) return(FALSE)
  path_norm = if (nchar(path) > 1L) sub("/+$", "", path) else path
  for (i in seq_along(routes)) {
    route = routes[[i]]
    if (identical(match[[i]], "exact")) {
      route_norm = if (nchar(route) > 1L) sub("/+$", "", route) else route
      if (identical(path_norm, route_norm)) return(TRUE)
    } else {
      prefix = if (endsWith(route, "/")) route else paste0(route, "/")
      if (identical(prefix, "/") || identical(path_norm, sub("/+$", "", prefix)) ||
          startsWith(path, prefix)) {
        return(TRUE)
      }
    }
  }
  FALSE
}

# Normalizes a registered route path the same way PathRouter$prepare_path does.
.prepare_route_path = function(path, match) {
  if (match %in% c("exact", "regex") && nchar(path) > 1 && endsWith(path, "/")) {
    path = substr(path, 1, nchar(path) - 1)
  }
  if (match == "partial" && !endsWith(path, "/")) {
    path = paste0(path, "/")
  }
  path
}

# Turns Application route metadata (routes that need nanonext's streaming
# handler: async handlers and streaming routes) into transport matching specs:
#   list(global = FALSE, specs = list(list(path, prefix, method), ...))
# Regex templates are covered by the static path prefix before the first
# template segment; a template with a variable in the first segment (or a
# partial route at "/") requires the global streaming handler (global = TRUE).
# Returns NULL when the app has no route metadata (legacy serialized apps).
.route_transport_specs = function(stream_routes, ignore_method = FALSE) {
  if (is.null(stream_routes)) {
    return(NULL)
  }
  global = FALSE
  specs = list()
  keys = character(0)
  for (route in stream_routes) {
    route_path = .prepare_route_path(route$path, route$match)
    prefix = identical(route$match, "partial")
    if (identical(route$match, "regex")) {
      segs = strsplit(sub("^/", "", route_path), "/", fixed = TRUE)[[1L]]
      param_idx = which(grepl("^\\{[^}]+\\}$", segs))
      if (length(param_idx) == 0L) {
        prefix = FALSE
      } else if (param_idx[[1L]] == 1L) {
        global = TRUE
        break
      } else {
        route_path = paste0("/", paste(segs[seq_len(param_idx[[1L]] - 1L)], collapse = "/"), "/")
        prefix = TRUE
      }
    }
    if (prefix && identical(route_path, "/")) {
      global = TRUE
      break
    }
    method = if (isTRUE(ignore_method)) "*" else route$method
    key = paste(route_path, prefix, method, sep = "\x01")
    if (!key %in% keys) {
      keys = c(keys, key)
      specs[[length(specs) + 1L]] = list(
        path = route_path,
        prefix = prefix,
        method = method
      )
    }
  }
  if (global) {
    specs = list()
  }
  list(global = global, specs = specs)
}


.read_tls_pem = function(x, label) {
  if (!is_string(x)) {
    stop(sprintf("TLS %s must be a file path or PEM string", label), call. = FALSE)
  }
  if (grepl("-----BEGIN ", x, fixed = TRUE)) {
    return(x)
  }
  if (!file.exists(x)) {
    stop(sprintf("TLS %s file does not exist: %s", label, x), call. = FALSE)
  }
  paste(readLines(x, warn = FALSE), collapse = "\n")
}

.normalize_tls = function(tls) {
  if (is.null(tls)) {
    return(NULL)
  }
  if (inherits(tls, "tlsConfig")) {
    return(tls)
  }
  if (is.list(tls)) {
    if (!is.null(tls$config)) {
      return(.normalize_tls(tls$config))
    }
    cert = tls$cert
    if (is.null(cert)) cert = tls$certificate
    key = tls$key
    if (is.null(key)) key = tls$private_key
    if (is.null(cert) || is.null(key)) {
      stop("'tls' list must contain 'cert' and 'key'", call. = FALSE)
    }
    cert_pem = .read_tls_pem(cert, "certificate")
    key_pem = .read_tls_pem(key, "key")
    pass = tls$pass
    auth = if (is.null(tls$auth)) FALSE else tls$auth
    return(nanonext::tls_config(server = c(cert_pem, key_pem),
                                pass = pass, auth = auth))
  }
  if (is.character(tls)) {
    if (length(tls) == 1L) {
      if (grepl("-----BEGIN ", tls, fixed = TRUE)) {
        stop("a combined TLS PEM must be passed as a file path or as c(cert, key)", call. = FALSE)
      }
      if (!file.exists(tls)) {
        stop(sprintf("TLS file does not exist: %s", tls), call. = FALSE)
      }
      return(nanonext::tls_config(server = tls))
    }
    if (length(tls) == 2L) {
      cert_pem = .read_tls_pem(tls[[1L]], "certificate")
      key_pem = .read_tls_pem(tls[[2L]], "key")
      return(nanonext::tls_config(server = c(cert_pem, key_pem)))
    }
    stop("'tls' character vector must have length 1 or 2", call. = FALSE)
  }
  stop("'tls' must be a PEM path, c(cert, key), list(cert=, key=), or a nanonext::tls_config() object", call. = FALSE)
}

.http_date_format = function(dt) {
  if (is.null(dt) || length(dt) == 0L) return(NA_character_)
  lt = if (inherits(dt, "POSIXlt")) dt else as.POSIXlt(dt, tz = "GMT")
  if (anyNA(lt)) {
    out = rep(NA_character_, length(lt))
    ok = !is.na(lt)
    if (any(ok)) out[ok] = .http_date_format(lt[ok])
    return(out)
  }
  wd = c("Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat")[lt$wday + 1L]
  mon = c("Jan", "Feb", "Mar", "Apr", "May", "Jun",
          "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")[lt$mon + 1L]
  sprintf("%s, %02d %s %04d %02d:%02d:%02d GMT",
          wd, lt$mday, mon, lt$year + 1900L, lt$hour, lt$min,
          as.integer(floor(lt$sec)))
}

.http_parse_date = function(x) {
  if (is.null(x) || length(x) == 0L) return(NULL)
  if (length(x) > 1L) {
    return(lapply(x, .http_parse_date))
  }
  if (is.na(x) || !nzchar(x)) return(NULL)
  months = c(jan = 1L, feb = 2L, mar = 3L, apr = 4L, may = 5L, jun = 6L,
             jul = 7L, aug = 8L, sep = 9L, oct = 10L, nov = 11L, dec = 12L)
  m = regmatches(as.character(x), regexec(
    "^[A-Za-z]{3}, ([0-9]{2}) ([A-Za-z]{3}) ([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2}) GMT$",
    as.character(x)
  ))[[1L]]
  if (length(m) == 7L) {
    mon = months[[tolower(m[[3L]])]]
    if (!is.null(mon)) {
      return(as.POSIXct(ISOdate(
        as.integer(m[[4L]]), mon, as.integer(m[[2L]]),
        as.integer(m[[5L]]), as.integer(m[[6L]]), as.integer(m[[7L]]),
        tz = "GMT"
      )))
    }
  }
  NULL
}
