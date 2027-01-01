# Test HTTP date helpers

# Objects
t = .POSIXct(1564760173, tz = "GMT")

# Format date
expect_equal(Ciro:::.http_date_format(t), "Fri, 02 Aug 2019 15:36:13 GMT")
expect_equal(Ciro:::.http_date_format(0), "Thu, 01 Jan 1970 00:00:00 GMT")
expect_true(is.na(Ciro:::.http_date_format(NULL)))
expect_true(is.na(Ciro:::.http_date_format(NA_real_)))

# Parse date
expect_equal(Ciro:::.http_parse_date("Fri, 02 Aug 2019 15:36:13 GMT"), t)
expect_null(Ciro:::.http_parse_date("test"))
expect_null(Ciro:::.http_parse_date(NULL))
expect_null(Ciro:::.http_parse_date(""))

# Response / Request integration
r = Response$new()
r$set_date(t)
expect_equal(r$get_header("Date"), "Fri, 02 Aug 2019 15:36:13 GMT")
r$set_cookie("c", "v", expires = t)
expect_equal(r$cookies[["c"]]$expires, "Fri, 02 Aug 2019 15:36:13 GMT")
rq = Request$new(headers = list(Date = "Fri, 02 Aug 2019 15:36:13 GMT"))
expect_equal(rq$date, t)
