# Content encode/decode handlers used by EncodeDecodeMiddleware and the
# worker-side body decoder. Plain functions over an environment keep the
# default and customization paths small.

.new_content_handlers = function() {
  ch = new.env(parent = emptyenv())
  .ch_reset(ch)
  ch
}

.ch_set_encode = function(ch, content_type, FUN) {
  checkmate::assert_string(content_type, pattern = ".*/.*")
  checkmate::assert_function(FUN)
  content_type = .normalize_media_type(content_type)
  entry = ch[[content_type]]
  if (is.null(entry)) entry = list()
  entry[["encode"]] = FUN
  ch[[content_type]] = entry
  invisible(ch)
}

.ch_get_encode = function(ch, content_type) {
  if (!is_string(content_type)) {
    raise(HTTPError$internal_server_error(
      body = list(error = "500 Internal Server Error: can't encode the body - invalid 'content_type'")))
  }
  content_type = tolower(content_type)
  entry = ch[[content_type]]
  encode = if (is.null(entry)) NULL else entry[["encode"]]
  if (!is.function(encode)) {
    base_type = .normalize_media_type(content_type)
    entry = ch[[base_type]]
    encode = if (is.null(entry)) NULL else entry[["encode"]]
    if (!is.function(encode)) {
      err = sprintf("500 Internal Server Error: can't encode body with content_type = '%s'", base_type)
      raise(HTTPError$internal_server_error(body = list(error = err)))
    }
  }
  encode
}

.ch_set_decode = function(ch, content_type, FUN) {
  checkmate::assert_string(content_type, pattern = ".*/.*")
  checkmate::assert_function(FUN)
  content_type = .normalize_media_type(content_type)
  entry = ch[[content_type]]
  if (is.null(entry)) entry = list()
  entry[["decode"]] = FUN
  ch[[content_type]] = entry
  invisible(ch)
}

.ch_get_decode = function(ch, content_type) {
  if (!is_string(content_type)) {
    err = "'content-type' header is not set/invalid - don't know how to decode the body"
    raise(HTTPError$unsupported_media_type(body = list(error = err)))
  }
  content_type = tolower(content_type)
  entry = ch[[content_type]]
  decode = if (is.null(entry)) NULL else entry[["decode"]]
  if (!is.function(decode)) {
    base_type = .normalize_media_type(content_type)
    if (base_type == "application/x-www-form-urlencoded") return(identity)
    if (base_type == "multipart/form-data") return(identity)
    entry = ch[[base_type]]
    decode = if (is.null(entry)) NULL else entry[["decode"]]
    if (!is.function(decode)) {
      err = sprintf("unsupported media type \"%s\"", base_type)
      raise(HTTPError$unsupported_media_type(body = list(error = err)))
    }
  }
  decode
}

.ch_reset = function(ch) {
  for (nm in ls(ch, all.names = TRUE)) {
    rm(list = nm, envir = ch)
  }
  .ch_set_encode(ch, "application/json", to_json_raw)
  .ch_set_encode(ch, "text/plain", to_string)
  .ch_set_encode(ch, "text/html", to_string)
  .ch_set_encode(ch, "text/css", to_string)
  .ch_set_encode(ch, "application/javascript", to_string)
  .ch_set_encode(ch, "image/png", identity)
  .ch_set_encode(ch, "application/octet-stream", identity)
  .ch_set_decode(ch, "application/json", function(x) {
    res = try(from_json(x), silent = TRUE)
    if (inherits(res, "try-error")) {
      raise(HTTPError$bad_request(body = attributes(res)$condition$message))
    }
    res
  })
  .ch_set_decode(ch, "text/plain", function(x) {
    if (is.raw(x)) {
      x = try(rawToChar(x), silent = TRUE)
      if (inherits(x, "try-error")) {
        raise(HTTPError$bad_request(body = attributes(x)$condition$message))
      }
    }
    x
  })
  .ch_set_decode(ch, "application/octet-stream", identity)
  invisible(ch)
}
