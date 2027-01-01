source("setup.R")

app = Application$new(content_type = "application/json")
app$logger$set_log_level("off")
app$openapi_config(
  info = list(title = "Test API", version = "2.0.0",
              description = "Generated spec"),
  tags = list(list(name = "users", description = "User operations")),
  security_schemes = list(bearerAuth = list(type = "http", scheme = "bearer"))
)
app$openapi_schema("User", list(
  type = "object",
  required = c("id", "name"),
  properties = list(
    id = list(type = "integer"),
    name = list(type = "string"),
    nickname = list(type = c("string", "null")),
    kind = list(const = "user")
  )
))

app$add_get("/users/{id}", function(request, response) {
  response$json(list(id = request$parameters_path$id))
}, match = "regex",
schema = list(
  params = list(type = "object", required = "id",
                properties = list(id = list(type = "integer", minimum = 1L))),
  query = list(type = "object", properties = list(
    verbose = list(type = "boolean"),
    limit = list(type = "integer", maximum = 50L)
  )),
  response = list(type = "object", properties = list(id = list(type = "integer")))
),
openapi = list(
  summary = "Get user",
  description = "Return one user",
  tags = list("users"),
  operation_id = "getUser",
  security = list(list(bearerAuth = list()))
))

app$add_post("/users", function(request, response) {
  response$json(list(ok = TRUE))
}, schema = list(
  body = list(type = "object", required = "name",
              properties = list(name = list(type = "string"))),
  body_required = TRUE
), openapi = list(summary = "Create user"))

app$add_get("/hidden", function(request, response) response$json(list()),
            openapi = list(hidden = TRUE))
Ciro:::.serve_add_builtin_route(app, "/health", "ok")

spec = app$openapi_spec()
expect_equal(spec$openapi, "3.1.0")
expect_equal(spec$info$title, "Test API")
expect_true("/users/{id}" %in% names(spec$paths))
expect_true("/users" %in% names(spec$paths))
expect_false("/hidden" %in% names(spec$paths))
expect_false("/health" %in% names(spec$paths))
expect_false("head" %in% names(spec$paths[["/users/{id}"]]))
expect_equal(spec$paths[["/users/{id}"]]$get$operationId, "getUser")
expect_equal(spec$paths[["/users/{id}"]]$get$summary, "Get user")
params = spec$paths[["/users/{id}"]]$get$parameters
param_names = vapply(params, function(p) paste0(p[["in"]], ":", p$name), character(1))
expect_true("path:id" %in% param_names)
expect_true("query:verbose" %in% param_names)
expect_true("query:limit" %in% param_names)
id_param = params[[which(param_names == "path:id")]]
expect_true(id_param$required)
expect_equal(id_param$schema$type, "integer")
post_op = spec$paths[["/users"]]$post
expect_true(post_op$requestBody$required)
expect_equal(post_op$requestBody$content[["application/json"]]$schema$type, "object")
expect_true("422" %in% names(post_op$responses))
expect_true("422" %in% names(spec$paths[["/users/{id}"]]$get$responses))
expect_true("200" %in% names(spec$paths[["/users/{id}"]]$get$responses))
expect_equal(spec$components$schemas$User$properties$name$type, "string")
expect_equal(spec$components$schemas$User$properties$nickname$type,
             c("string", "null"))
expect_equal(spec$components$securitySchemes$bearerAuth$scheme, "bearer")

# spec cache invalidates when routes or schemas are added
spec_cached = app$openapi_spec()
expect_identical(spec_cached, spec)
app$add_get("/after-cache", function(request, response) response$json(list()))
spec_after = app$openapi_spec()
expect_true("/after-cache" %in% names(spec_after$paths))
app$openapi_schema("Extra", list(type = "string"))
expect_true("Extra" %in% names(app$openapi_spec()$components$schemas))
spec_json = Ciro:::.openapi_encode(spec, "json")$body
expect_true(jsonlite::validate(spec_json))
expect_silent(parsed_spec_json <- from_json(spec_json))
expect_equal(parsed_spec_json$openapi, "3.1.0")
expect_true(all(c("openapi", "info", "paths") %in% names(parsed_spec_json)))
meta = list(
  type = "object",
  required = c("openapi", "info", "paths"),
  properties = list(
    openapi = list(const = "3.1.0"),
    info = list(type = "object", required = "title", properties = list(
      title = list(type = "string"), version = list(type = "string")
    )),
    paths = list(type = "object")
  )
)
expect_true(Ciro:::.schema_validate(parsed_spec_json, meta)$valid)

# 3.0.3 compatibility: null type arrays, const and exclusive bounds
app30 = Application$new(content_type = "application/json")
app30$logger$set_log_level("off")
app30$add_post("/x", function(request, response) response$json(list(ok = TRUE)),
               schema = list(body = list(
                 type = "object",
                 properties = list(
                   nickname = list(type = c("string", "null")),
                   kind = list(const = "user"),
                   n = list(type = "integer", exclusiveMinimum = 0L)
                 )
               )))
spec30 = app30$openapi_spec(version = "3.0.3")
expect_equal(spec30$openapi, "3.0.3")
props30 = spec30$paths[["/x"]]$post$requestBody$content[["application/json"]]$schema$properties
expect_equal(props30$nickname$type, "string")
expect_true(isTRUE(props30$nickname$nullable))
expect_equal(props30$kind$enum, list("user"))
expect_null(props30$kind$const)
expect_true(isTRUE(props30$n$exclusiveMinimum))
expect_equal(props30$n$minimum, 0L)

# OpenAPI endpoints: generated JSON, static file compatibility and docs UI
app_ep = Application$new(content_type = "application/json")
app_ep$logger$set_log_level("off")
app_ep$add_get("/ping", function(request, response) response$json(list(ok = TRUE)))
expect_true(inherits(app_ep$add_openapi("/spec.json"), "Application"))
rs_spec = app_ep$request("GET", "/spec.json")
expect_equal(rs_spec$status_code, 200L)
expect_equal(rs_spec$content_type, "application/json")
parsed_spec = yyjsonr::read_json_str(rs_spec$body)
expect_equal(parsed_spec$openapi, "3.1.0")
expect_true("/ping" %in% names(parsed_spec$paths))
expect_false("/spec.json" %in% names(parsed_spec$paths))

tmp_yaml = tempfile(fileext = ".yaml")
writeLines("openapi: 3.1.0\ninfo:\n  title: static\n  version: '1'", tmp_yaml)
app_ep$add_openapi("/static.yaml", file_path = tmp_yaml)
rs_static = app_ep$request("GET", "/static.yaml")
expect_equal(rs_static$status_code, 200L)
expect_equal(rs_static$content_type, "text/plain")
expect_true(grepl("openapi: 3.1.0", paste(readLines(rs_static$body), collapse = "\n"),
                  fixed = TRUE))

expect_true(inherits(app_ep$add_docs("/docs", ui = "redoc",
                                     path_openapi = "/spec.json"), "Application"))
rs_docs = app_ep$request("GET", "/docs")
expect_equal(rs_docs$status_code, 200L)
expect_equal(rs_docs$content_type, "text/html")
expect_true(grepl("/spec.json", paste(as.character(rs_docs$body), collapse = "\n"),
                  fixed = TRUE))
expect_true(inherits(app_ep$add_docs("/docs-rapidoc", ui = "rapidoc",
                                     path_openapi = "/spec.json"), "Application"))
expect_equal(app_ep$request("GET", "/docs-rapidoc")$status_code, 200L)

if (requireNamespace("yaml", quietly = TRUE)) {
  app_ep$add_openapi("/spec.yaml", format = "yaml")
  rs_yaml = app_ep$request("GET", "/spec.yaml")
  expect_equal(rs_yaml$status_code, 200L)
  expect_equal(rs_yaml$content_type, "application/yaml")
}

cleanup_app()
