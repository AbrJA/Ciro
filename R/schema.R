# Lightweight JSON Schema (2020-12 / OpenAPI 3.1 subset) validator.
# Pure R implementation, used by route validation and OpenAPI metadata.

.schema_ptr_escape = function(x) {
  x = gsub("~", "~0", x, fixed = TRUE)
  gsub("/", "~1", x, fixed = TRUE)
}

.schema_ptr_unescape = function(x) {
  x = gsub("~1", "/", x, fixed = TRUE)
  gsub("~0", "~", x, fixed = TRUE)
}

.schema_resolve_ref = function(ref, root) {
  if (!is.character(ref) || length(ref) != 1L || !startsWith(ref, "#")) {
    return(NULL)
  }
  if (identical(ref, "#")) return(root)
  if (!startsWith(ref, "#/")) return(NULL)
  parts = strsplit(substring(ref, 3L), "/", fixed = TRUE)[[1L]]
  cur = root
  for (part in parts) {
    part = .schema_ptr_unescape(part)
    if (is.list(cur) && !is.null(names(cur)) && part %in% names(cur)) {
      cur = cur[[part]]
    } else if (is.list(cur) && grepl("^[0-9]+$", part)) {
      idx = as.integer(part) + 1L
      if (idx <= length(cur)) cur = cur[[idx]] else return(NULL)
    } else {
      return(NULL)
    }
  }
  cur
}

.schema_equal = function(a, b) {
  if (is.null(a) && is.null(b)) return(TRUE)
  if (is.numeric(a) && is.numeric(b)) {
    return(length(a) == length(b) && all(a == b))
  }
  identical(a, b)
}

.schema_types = function(schema) {
  types = schema$type
  if (is.null(types)) return(NULL)
  if (is.character(types)) types = as.character(types)
  if (isTRUE(schema$nullable) && !"null" %in% types) {
    types = c(types, "null")
  }
  types
}

.schema_type_ok = function(value, type) {
  switch(
    type,
    "null" = is.null(value),
    "boolean" = is.logical(value) && length(value) == 1L && !is.na(value),
    "integer" = (is.integer(value) && length(value) == 1L && !is.na(value)) ||
      (is.numeric(value) && length(value) == 1L && !is.na(value) &&
         is.finite(value) && value == floor(value)),
    "number" = is.numeric(value) && length(value) == 1L && !is.na(value) &&
      is.finite(value),
    "string" = is.character(value) && length(value) == 1L && !is.na(value),
    "array" = is.list(value) || (is.atomic(value) && !is.null(value) &&
                is.null(names(value)) && !is.object(value)),
    "object" = is.list(value) &&
      (length(value) == 0L || !is.null(names(value))),
    FALSE
  )
}

.schema_format_ok = function(value, format) {
  if (!is.character(format) || length(format) != 1L || !is.character(value) ||
      length(value) != 1L || is.na(value)) {
    return(TRUE)
  }
  switch(
    format,
    "email" = grepl("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", value, perl = TRUE),
    "date" = grepl("^[0-9]{4}-[0-9]{2}-[0-9]{2}$", value) &&
      !is.na(suppressWarnings(as.Date(value, format = "%Y-%m-%d"))),
    "date-time" = grepl(
      "^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$",
      value
    ),
    "uuid" = grepl(
      "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
      value
    ),
    "uri" = grepl("^[A-Za-z][A-Za-z0-9+.-]*:", value),
    TRUE
  )
}

.schema_format_error = function(value, format) {
  if (!is.character(format) || length(format) != 1L) return(NULL)
  if (.schema_format_ok(value, format)) return(NULL)
  sprintf("must match format '%s'", format)
}

.schema_validate = function(value, schema, root = schema, path = "#") {
  errors = list()
  add_error = function(p, msg) {
    errors[[length(errors) + 1L]] <<- list(path = p, message = msg)
  }
  validate = function(val, sch, p) {
    if (isTRUE(sch)) return(invisible(NULL))
    if (isFALSE(sch)) {
      add_error(p, "is not allowed")
      return(invisible(NULL))
    }
    if (!is.list(sch)) return(invisible(NULL))
    if (!is.null(sch[["$ref"]])) {
      target = .schema_resolve_ref(sch[["$ref"]], root)
      if (is.null(target)) {
        add_error(p, sprintf("unresolved schema reference '%s'", sch[["$ref"]]))
        return(invisible(NULL))
      }
      validate(val, target, p)
      return(invisible(NULL))
    }
    if (!is.null(sch$allOf)) {
      for (sub in sch$allOf) validate(val, sub, p)
    }
    if (!is.null(sch$anyOf)) {
      matched = any(vapply(sch$anyOf, function(sub) {
        length(.schema_validate(val, sub, root, p)$errors) == 0L
      }, logical(1)))
      if (!matched) add_error(p, "does not match any schema in anyOf")
    }
    if (!is.null(sch$oneOf)) {
      matched = sum(vapply(sch$oneOf, function(sub) {
        length(.schema_validate(val, sub, root, p)$errors) == 0L
      }, integer(1)))
      if (matched != 1L) add_error(p, "does not match exactly one schema in oneOf")
    }
    types = .schema_types(sch)
    if (!is.null(types)) {
      if (!any(vapply(types, function(t) .schema_type_ok(val, t), logical(1)))) {
        add_error(p, sprintf("must be of type %s", paste(types, collapse = " or ")))
        return(invisible(NULL))
      }
    }
    if (!is.null(sch$const)) {
      if (!.schema_equal(val, sch$const)) add_error(p, "must equal const value")
    }
    if (!is.null(sch$enum)) {
      if (!any(vapply(sch$enum, function(e) .schema_equal(val, e), logical(1)))) {
        add_error(p, "must be one of the allowed enum values")
      }
    }
    if (is.numeric(val) && length(val) == 1L && !is.na(val)) {
      if (!is.null(sch$minimum) && is.numeric(sch$minimum) &&
          val < sch$minimum) add_error(p, sprintf("must be >= %s", sch$minimum))
      if (!is.null(sch$maximum) && is.numeric(sch$maximum) &&
          val > sch$maximum) add_error(p, sprintf("must be <= %s", sch$maximum))
      if (!is.null(sch$exclusiveMinimum) && is.numeric(sch$exclusiveMinimum) &&
          val <= sch$exclusiveMinimum) {
        add_error(p, sprintf("must be > %s", sch$exclusiveMinimum))
      }
      if (!is.null(sch$exclusiveMaximum) && is.numeric(sch$exclusiveMaximum) &&
          val >= sch$exclusiveMaximum) {
        add_error(p, sprintf("must be < %s", sch$exclusiveMaximum))
      }
      if (!is.null(sch$multipleOf) && is.numeric(sch$multipleOf) &&
          sch$multipleOf > 0) {
        ratio = val / sch$multipleOf
        if (abs(ratio - round(ratio)) > 1e-8) {
          add_error(p, sprintf("must be a multiple of %s", sch$multipleOf))
        }
      }
    }
    if (is.character(val) && length(val) == 1L && !is.na(val)) {
      n = nchar(val, type = "chars")
      if (!is.null(sch$minLength) && n < sch$minLength) {
        add_error(p, sprintf("must have at least %d character(s)", sch$minLength))
      }
      if (!is.null(sch$maxLength) && n > sch$maxLength) {
        add_error(p, sprintf("must have at most %d character(s)", sch$maxLength))
      }
      if (!is.null(sch$pattern) && is.character(sch$pattern)) {
        ok = tryCatch(grepl(sch$pattern, val, perl = TRUE), error = function(e) TRUE)
        if (!ok) add_error(p, sprintf("must match pattern '%s'", sch$pattern))
      }
      if (!is.null(sch$format)) {
        msg = .schema_format_error(val, sch$format)
        if (!is.null(msg)) add_error(p, msg)
      }
    }
    if (is.list(val) || (is.atomic(val) && is.null(names(val)) && !is.null(val))) {
      if (.schema_type_ok(val, "object") && is.list(val)) {
        nms = names(val)
        if (is.null(nms) && length(val) > 0L) return(invisible(NULL))
        if (!is.null(sch$required)) {
          for (req in sch$required) {
            if (!req %in% nms) {
              add_error(p, sprintf("is missing required property '%s'", req))
            }
          }
        }
        if (!is.null(sch$minProperties) && length(val) < sch$minProperties) {
          add_error(p, sprintf("must have at least %d properties", sch$minProperties))
        }
        if (!is.null(sch$maxProperties) && length(val) > sch$maxProperties) {
          add_error(p, sprintf("must have at most %d properties", sch$maxProperties))
        }
        props = sch$properties
        if (is.list(props)) {
          for (nm in names(props)) {
            if (nm %in% nms) {
              validate(val[[nm]], props[[nm]],
                       paste0(p, "/", .schema_ptr_escape(nm)))
            }
          }
        }
        if (!is.null(sch$additionalProperties)) {
          extra_names = setdiff(nms, names(props))
          if (isFALSE(sch$additionalProperties)) {
            for (nm in extra_names) {
              add_error(paste0(p, "/", .schema_ptr_escape(nm)),
                        "additional property is not allowed")
            }
          } else if (is.list(sch$additionalProperties)) {
            for (nm in extra_names) {
              validate(val[[nm]], sch$additionalProperties,
                       paste0(p, "/", .schema_ptr_escape(nm)))
            }
          }
        }
      }
    }
    if (is.list(val) || (is.atomic(val) && is.null(names(val)) && !is.null(val))) {
      if (.schema_type_ok(val, "array")) {
        arr = if (is.list(val)) val else as.list(val)
        n = length(arr)
        if (!is.null(sch$minItems) && n < sch$minItems) {
          add_error(p, sprintf("must have at least %d item(s)", sch$minItems))
        }
        if (!is.null(sch$maxItems) && n > sch$maxItems) {
          add_error(p, sprintf("must have at most %d item(s)", sch$maxItems))
        }
        items = sch$items
        if (!is.null(items)) {
          # `items` is either a single schema (non-list or named list, since
          # schema objects are named lists) or a tuple of positional schemas
          # (unnamed list) per JSON Schema draft 2020-12.
          single_schema = !is.list(items) || !is.null(names(items))
          if (single_schema) {
            for (i in seq_len(n)) {
              validate(arr[[i]], items, paste0(p, "/", i - 1L))
            }
          } else {
            for (i in seq_len(min(n, length(items)))) {
              validate(arr[[i]], items[[i]], paste0(p, "/", i - 1L))
            }
          }
        }
      }
    }
    invisible(NULL)
  }
  validate(value, schema, path)
  list(valid = length(errors) == 0L, errors = errors)
}

# Coerces string scalars from query/path/headers to schema scalar types.
.schema_coerce = function(value, schema, root = schema) {
  if (is.null(schema) || is.null(value)) return(value)
  if (is.list(schema) && !is.null(schema[["$ref"]])) {
    target = .schema_resolve_ref(schema[["$ref"]], root)
    if (is.null(target)) return(value)
    return(.schema_coerce(value, target, root))
  }
  if (!is.list(schema)) return(value)
  types = .schema_types(schema)
  if (is.character(value) && length(value) == 1L && !is.na(value)) {
    target_types = setdiff(types %||% character(0), "null")
    if (length(target_types) > 0L) {
      if ("integer" %in% target_types) {
        v = suppressWarnings(as.integer(value))
        if (!is.na(v) && identical(as.character(v), trimws(value))) return(v)
      }
      if ("number" %in% target_types) {
        v = suppressWarnings(as.numeric(value))
        if (!is.na(v) && is.finite(v)) return(v)
      }
      if ("boolean" %in% target_types) {
        v = tolower(trimws(value))
        if (v %in% c("true", "1")) return(TRUE)
        if (v %in% c("false", "0")) return(FALSE)
      }
    }
  }
  if (is.list(value) && is.list(schema$properties)) {
    nms = names(value)
    for (nm in intersect(names(schema$properties), nms)) {
      value[[nm]] = .schema_coerce(value[[nm]], schema$properties[[nm]], root)
    }
  }
  value
}

.normalize_route_schema = function(schema) {
  if (is.null(schema)) return(NULL)
  if (!is.list(schema)) {
    stop("route 'schema' must be a list", call. = FALSE)
  }
  targets = c("body", "query", "params", "headers", "response",
              "body_required")
  if (any(names(schema) %in% targets)) {
    unknown = setdiff(names(schema), targets)
    if (length(unknown) > 0L) {
      stop("unknown route schema target(s): ", paste(unknown, collapse = ", "),
           call. = FALSE)
    }
    if (!is.null(schema$body_required) && !is.logical(schema$body_required)) {
      stop("schema$body_required must be logical", call. = FALSE)
    }
    return(schema)
  }
  list(body = schema)
}

.validation_error_response = function(details,
                                       message = "validation_failed") {
  body = to_json_raw(list(error = message, details = details))
  Response$new(
    body = body,
    content_type = "application/json",
    status_code = 422L,
    encode = identity
  )
}

.validation_failed_500_response = function(details) {
  body = to_json_raw(list(error = "response_validation_failed",
                          details = details))
  Response$new(
    body = body,
    content_type = "application/json",
    status_code = 500L,
    encode = identity
  )
}

.validate_request_schema = function(request, schema, include_body = TRUE) {
  schema = .normalize_route_schema(schema)
  if (is.null(schema)) return(invisible(TRUE))
  errors = list()
  add_errors = function(res, prefix = NULL) {
    if (length(res$errors) == 0L) return(invisible(NULL))
    if (is.null(prefix)) {
      errors <<- c(errors, res$errors)
    } else {
      for (e in res$errors) {
        p = e$path
        if (startsWith(p, "#/")) {
          p = paste0("#/", prefix, substring(p, 2L))
        } else if (identical(p, "#")) {
          p = paste0("#/", prefix)
        } else {
          p = paste0("#/", prefix, "/", p)
        }
        errors[[length(errors) + 1L]] <<- list(path = p, message = e$message)
      }
    }
    invisible(NULL)
  }
  if (isTRUE(include_body) && !is.null(schema$body)) {
    body = request$body
    empty = is.null(body) || (is.raw(body) && length(body) == 0L) ||
      (is_string(body) && !nzchar(body))
    body_required = !identical(schema$body_required, FALSE)
    if (empty) {
      if (body_required) {
        errors[[length(errors) + 1L]] = list(
          path = "#", message = "request body is required"
        )
      }
    } else {
      add_errors(.schema_validate(body, schema$body, schema$body, path = "#"))
    }
  }
  if (!is.null(schema$query)) {
    value = request$parameters_query
    if (is.null(value)) value = list()
    coerced = .schema_coerce(value, schema$query, schema$query)
    res = .schema_validate(coerced, schema$query, schema$query, path = "#/query")
    if (res$valid) request$parameters_query = coerced
    add_errors(res)
  }
  if (!is.null(schema$params)) {
    value = request$parameters_path
    if (is.null(value)) value = list()
    coerced = .schema_coerce(value, schema$params, schema$params)
    res = .schema_validate(coerced, schema$params, schema$params, path = "#/params")
    if (res$valid) request$parameters_path = coerced
    add_errors(res)
  }
  if (!is.null(schema$headers)) {
    value = request$headers
    if (is.null(value)) value = list()
    res = .schema_validate(value, schema$headers, schema$headers,
                           path = "#/headers")
    add_errors(res)
  }
  if (length(errors) > 0L) {
    raise(.validation_error_response(errors))
  }
  invisible(TRUE)
}

.validate_worker_body = function(request, route_schema) {
  schema = .normalize_route_schema(route_schema)
  if (is.null(schema) || is.null(schema$body)) {
    return(invisible(TRUE))
  }
  res = .schema_validate(request$body, schema$body, schema$body, path = "#")
  if (!res$valid) {
    raise(.validation_error_response(res$errors))
  }
  invisible(TRUE)
}

.validate_response_schema = function(request, response, private) {
  rid = request$context$.ciro_route_id
  if (is.null(rid)) return(invisible(TRUE))
  schema = tryCatch(private$route_table$schema[[rid]], error = function(e) NULL)
  if (is.null(schema) || is.null(schema$response)) return(invisible(TRUE))
  if (!is.null(response$stream)) return(invisible(TRUE))
  status = response$status_code
  if (is.null(status) || is.na(status) || status < 200L || status >= 300L) {
    return(invisible(TRUE))
  }
  res = .schema_validate(response$body, schema$response, schema$response, path = "#")
  if (!res$valid) {
    bad = .validation_failed_500_response(res$errors)
    .pipeline_adopt_response(response, bad)
  }
  invisible(TRUE)
}

.with_validation = function(handler, schema) {
  force(handler)
  force(schema)
  function(request, response) {
    .validate_request_schema(request, schema)
    handler(request, response)
  }
}
