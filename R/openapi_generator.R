# OpenAPI 3.1 generator (with 3.0.3 compatibility conversion).

.openapi_plain = function(x) {
  if (is.null(x) || is.atomic(x)) return(x)
  if (is.list(x)) {
    cls = attr(x, "class", exact = TRUE)
    if (!is.null(cls)) attr(x, "class") = NULL
    out = lapply(x, .openapi_plain)
    if (!is.null(cls)) {
      # legacy openapi_* helper objects are plain named lists for JSON output
    }
    return(out)
  }
  x
}

.openapi_new_state = function() {
  list(
    info = list(title = "Ciro API", version = "1.0.0"),
    servers = list(list(url = "/")),
    tags = list(),
    security = NULL,
    security_schemes = list(),
    schemas = list(),
    exclude_paths = c("/health", "/ready", "/metrics")
  )
}

.openapi_schema_compat = function(schema, version = "3.1.0") {
  if (is.null(schema) || is.logical(schema) && length(schema) == 1L) {
    return(schema)
  }
  if (!is.list(schema)) return(schema)
  if (inherits(schema, "data.frame")) return(schema)
  out = lapply(schema, function(el) {
    if (is.list(el)) .openapi_schema_compat(el, version) else el
  })
  if (identical(version, "3.0.3")) {
    types = out$type
    if (is.character(types) && length(types) > 1L) {
      has_null = "null" %in% types
      rest = setdiff(types, "null")
      if (has_null) out$nullable = TRUE
      if (length(rest) == 1L) {
        out$type = rest
      } else if (length(rest) > 1L) {
        out$type = NULL
        out$anyOf = lapply(rest, function(t) list(type = t))
      } else {
        out$type = NULL
      }
    }
    if (!is.null(out$const)) {
      if (is.null(out$enum)) out$enum = list(out$const)
      out$const = NULL
    }
    if (is.numeric(out$exclusiveMinimum)) {
      out$minimum = out$exclusiveMinimum
      out$exclusiveMinimum = TRUE
    }
    if (is.numeric(out$exclusiveMaximum)) {
      out$maximum = out$exclusiveMaximum
      out$exclusiveMaximum = TRUE
    }
    if (!is.null(out[["$defs"]])) {
      out$definitions = out[["$defs"]]
      out[["$defs"]] = NULL
    }
    if (!is.null(out[["$ref"]]) && is.character(out[["$ref"]])) {
      out[["$ref"]] = sub("^#/\\$defs/", "#/definitions/", out[["$ref"]])
    }
  }
  out
}

.openapi_error_schema = function(version = "3.1.0") {
  sch = list(
    type = "object",
    required = c("error", "details"),
    properties = list(
      error = list(type = "string"),
      details = list(
        type = "array",
        items = list(
          type = "object",
          required = c("path", "message"),
          properties = list(
            path = list(type = "string"),
            message = list(type = "string")
          )
        )
      )
    )
  )
  .openapi_schema_compat(sch, version)
}

.openapi_extract_params = function(path) {
  m = regmatches(path, gregexpr("\\{[^}/]+\\}", path))[[1L]]
  if (length(m) == 1L && identical(m, character(0))) return(character(0))
  gsub("^\\{|\\}$", "", m)
}

.openapi_build_spec = function(app, private, version = "3.1.0") {
  version = match.arg(version, c("3.1.0", "3.0.3"))
  state = private$openapi_state
  table = private$route_table
  paths = structure(list(), names = character(0))
  used_ops = character(0)
  exclude = state$exclude_paths %||% character(0)
  for (id in seq_len(table$n)) {
    meta = table$openapi[[id]] %||% list()
    if (is.null(meta) || !is.list(meta)) meta = list()
    if (isTRUE(meta$hidden)) next
    method = table$method[[id]]
    if (!nzchar(method) || identical(method, "HEAD")) next
    path = table$path[[id]]
    match_mode = table$match[[id]]
    if (match_mode %in% c("exact", "regex")) {
      path = .prepare_route_path(path, match_mode)
    }
    if (path %in% exclude) next
    schema = table$schema[[id]]
    schema = .normalize_route_schema(schema)
    if (is.null(schema)) schema = list()

    path_item = paths[[path]]
    if (is.null(path_item)) path_item = list()
    parameters = list()
    path_names = .openapi_extract_params(path)
    params_schema = schema$params
    for (nm in path_names) {
      prop_schema = NULL
      if (is.list(params_schema) && is.list(params_schema$properties)) {
        prop_schema = params_schema$properties[[nm]]
      }
      if (is.null(prop_schema)) prop_schema = list(type = "string")
      parameters[[length(parameters) + 1L]] = list(
        name = nm, "in" = "path", required = TRUE,
        schema = .openapi_schema_compat(prop_schema, version)
      )
    }
    add_named_params = function(sch, location) {
      if (!is.list(sch) || !is.list(sch$properties)) return(invisible(NULL))
      req = sch$required %||% character(0)
      for (nm in names(sch$properties)) {
        parameters[[length(parameters) + 1L]] <<- list(
          name = nm, "in" = location, required = nm %in% req,
          schema = .openapi_schema_compat(sch$properties[[nm]], version)
        )
      }
      invisible(NULL)
    }
    add_named_params(schema$query, "query")
    add_named_params(schema$headers, "header")

    operation = list()
    if (!is.null(meta$summary)) operation$summary = meta$summary
    if (!is.null(meta$description)) operation$description = meta$description
    if (!is.null(meta$tags)) operation$tags = as.list(meta$tags)
    op_id = meta$operation_id
    if (is.null(op_id)) {
      op_id = tolower(paste(method, path, sep = "_"))
      op_id = gsub("[^A-Za-z0-9_]+", "_", op_id)
      op_id = gsub("_+", "_", op_id)
      op_id = gsub("^_|_$", "", op_id)
      if (!nzchar(op_id)) op_id = tolower(method)
    }
    base_id = op_id
    counter = 1L
    while (op_id %in% used_ops) {
      counter = counter + 1L
      op_id = paste0(base_id, "_", counter)
    }
    used_ops = c(used_ops, op_id)
    operation$operationId = op_id
    if (isTRUE(meta$deprecated)) operation$deprecated = TRUE
    if (!is.null(meta$security)) operation$security = meta$security

    if (length(parameters) > 0L) {
      operation$parameters = parameters
    }
    if (!is.null(schema$body)) {
      ct = meta$request_content_type %||% "application/json"
      operation$requestBody = list(
        required = !identical(schema$body_required, FALSE),
        content = setNames(list(list(
          schema = .openapi_schema_compat(schema$body, version)
        )), ct)
      )
    }
    responses = list("200" = list(description = "OK"))
    if (!is.null(schema$response)) {
      ct = meta$response_content_type %||% "application/json"
      responses[["200"]]$content = setNames(list(list(
        schema = .openapi_schema_compat(schema$response, version)
      )), ct)
    }
    has_validation = !is.null(schema$body) || !is.null(schema$query) ||
      !is.null(schema$params) || !is.null(schema$headers)
    if (has_validation) {
      responses[["422"]] = list(
        description = "Validation error",
        content = list("application/json" = list(
          schema = .openapi_error_schema(version)
        ))
      )
    }
    if (is.list(meta$responses)) {
      for (code in names(meta$responses)) {
        responses[[as.character(code)]] = meta$responses[[code]]
      }
    }
    operation$responses = responses
    path_item[[tolower(method)]] = operation
    paths[[path]] = path_item
  }

  spec = list(
    openapi = version,
    info = state$info
  )
  if (length(state$servers) > 0L) spec$servers = state$servers
  spec$paths = paths
  components = list()
  if (length(state$schemas) > 0L) {
    components$schemas = lapply(state$schemas, .openapi_schema_compat,
                               version = version)
  }
  if (length(state$security_schemes) > 0L) {
    components$securitySchemes = state$security_schemes
  }
  if (length(components) > 0L) spec$components = components
  if (length(state$tags) > 0L) spec$tags = state$tags
  if (!is.null(state$security)) spec$security = state$security
  spec
}

.openapi_encode = function(spec, format = c("json", "yaml")) {
  format = match.arg(format)
  if (identical(format, "json")) {
    opts = yyjsonr::opts_write_json(auto_unbox = TRUE, null = "null")
    return(list(
      content_type = "application/json",
      body = yyjsonr::write_json_str(spec, opts)
    ))
  }
  if (!requireNamespace("yaml", quietly = TRUE)) {
    stop("package 'yaml' is required to generate YAML OpenAPI specs",
         call. = FALSE)
  }
  list(
    content_type = "application/yaml",
    body = yaml::as.yaml(spec)
  )
}

.openapi_handler = function(app, private, version, format) {
  function(request, response) {
    spec = .openapi_build_spec(app, private, version)
    encoded = .openapi_encode(spec, format)
    response$set_content_type(encoded$content_type)
    response$set_body(encoded$body)
    response$encode = identity
    invisible(NULL)
  }
}

.openapi_docs_html = function(ui, path_openapi, use_cdn = TRUE) {
  if (identical(ui, "redoc")) {
    return(paste0(
      "<!doctype html><html><head><meta charset=\"utf-8\">",
      "<title>Ciro API Docs</title></head><body><redoc spec-url=\"",
      path_openapi, "\"></redoc><script src=\"https://cdn.jsdelivr.net/npm/redoc@2/bundles/redoc.standalone.js\"></script></body></html>"
    ))
  }
  if (identical(ui, "rapidoc")) {
    return(paste0(
      "<!doctype html><html><head><meta charset=\"utf-8\">",
      "<title>Ciro API Docs</title><script type=\"module\" src=\"https://cdn.jsdelivr.net/npm/rapidoc@9/dist/rapidoc-min.js\"></script>",
      "</head><body><rapi-doc spec-url=\"", path_openapi,
      "\"></rapi-doc></body></html>"
    ))
  }
  # swagger
  html = readLines(system.file("swagger", "index.html", package = "Ciro"),
                   warn = FALSE)
  html = gsub("{path_openapi}", path_openapi, html, fixed = TRUE)
  if (isTRUE(use_cdn)) {
    cdn_url = "https://cdn.jsdelivr.net/npm/swagger-ui-dist@5.17.14"
    html = gsub("{path_swagger_assets}", cdn_url, html, fixed = TRUE)
  }
  paste(html, collapse = "\n")
}
