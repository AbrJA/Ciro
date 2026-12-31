# Ergonomics: Response$json/text, Application$run

rs = Response$new()
expect_true(identical(rs$json(list(x = 1L)), rs))
expect_equal(rs$content_type, "application/json")
expect_equal(rs$status_code, 200L)
expect_equal(rs$body, list(x = 1L))

rs2 = Response$new()
rs2$json(list(ok = TRUE), status = 201L)
expect_equal(rs2$status_code, 201L)
expect_equal(rs2$content_type, "application/json")

rs3 = Response$new()
rs3$text("hello", status = 202L)
expect_equal(rs3$status_code, 202L)
expect_equal(rs3$content_type, "text/plain")
expect_equal(rs3$body, "hello")

# status codes are validated (no silent truncation of non-integers)
rs_bad = Response$new()
expect_error(rs_bad$json(list(x = 1L), status = 200.5), "integer")
expect_error(rs_bad$json(list(x = 1L), status = 99), "integer")
expect_error(rs_bad$text("x", status = 600), "integer")
expect_error(rs_bad$json(list(x = 1L), status = "abc"), "integer")
expect_equal(rs_bad$status_code, 200L)

app_erg = Application$new(content_type = "text/plain")
app_erg$logger$set_log_level("off")
app_erg$add_get("/j", function(.req, .res) {
  .res$json(list(ok = TRUE), status = 201L)
})
resp_j = app_erg$process_request(Request$new(path = "/j"))
expect_equal(resp_j$status_code, 201L)
expect_true(grepl("application/json", resp_j$content_type, fixed = TRUE))
expect_true(grepl('"ok":true', rawToChar(resp_j$body), fixed = TRUE))

app_erg$add_get("/t", function(.req, .res) .res$text("hi"))
resp_t = app_erg$process_request(Request$new(path = "/t"))
expect_equal(resp_t$body, "hi")

expect_true(is.function(app_erg$run))
expect_true(all(c("port", "host", "tls", "n_workers", "shutdown_timeout") %in%
                  names(formals(app_erg$run))))
app_named = Application$new(content_type = "text/plain")
app_named$logger$set_log_level("off")
app_named$add_get(path = "/named", handler = function(.req, .res) .res$text("named"))
expect_equal(app_named$process_request(Request$new(path = "/named"))$body, "named")

expect_true(is.function(serve))
expect_true(is.function(serve_background))
expect_false("background" %in% names(formals(serve)))
expect_false("background" %in% names(formals(serve_background)))
expect_true("supervise" %in% names(formals(serve)))
