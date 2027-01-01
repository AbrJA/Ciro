# Test app with Swagger UI

# source helpsers
source("setup.R")

# import application example
app = ex_app("openapi")

# Test OpenAPI endpoint
rq = Request$new(path = "/openapi.yaml")
rs = app$process_request(rq)
expect_equal(names(rs$body), "file")
expect_true(file.exists(rs$body))
expect_equal(readLines(rs$body, n = 1L), "openapi: 3.0.1")
expect_equal(rs$content_type, "text/plain")
expect_equal(rs$headers, list(Server = getOption("Ciro.headers.server")))
expect_equal(rs$status_code, 200L)

# Test Swagger UI endpoint (HTML from CDN)
rq = Request$new(path = "/swagger")
rs = app$process_request(rq)
expect_equal(rs$content_type, "text/html")
expect_equal(rs$status_code, 200L)
expect_true(grepl("/openapi.yaml", rs$body, fixed = TRUE))
expect_true(grepl("cdn.jsdelivr.net/npm/swagger-ui-dist", rs$body, fixed = TRUE))
expect_true(grepl("<!-- HTML for static distribution bundle build -->", rs$body, fixed = TRUE))

cleanup_app()
