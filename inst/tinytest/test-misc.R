# Test utils functions

# import functions
is_string = Ciro:::is_string
guess_mime = Ciro:::guess_mime
to_string = Ciro:::to_string
from_json = Ciro:::from_json

# Test is_string
expect_false(is_string(NULL))
expect_false(is_string(NA))
expect_false(is_string(character(0)))
expect_false(is_string(integer(0)))
expect_false(is_string(c("", "")))
expect_true(is_string(character(1)))
expect_true(is_string(""))

# Test to_string
expect_equal(to_string(list(a = "test")), "test")
expect_equal(to_string(charToRaw("test")), "test")

# Test from_json
expect_equal(from_json("{\"field\": 1}"), list(field = 1))
expect_equal(from_json(charToRaw("{\"field\": 1}")), list(field = 1))

# Test guess_mime
txt_file = system.file("DESCRIPTION", package = "Ciro")
r_file = system.file("examples", "hello", "app.R", package = "Ciro")
html_file = system.file("swagger", "index.html", package = "Ciro")
js_file = system.file("swagger", "swagger-ui-bundle.js", package = "Ciro")
css_file = system.file("swagger", "swagger-ui.css", package = "Ciro")

expect_error(guess_mime())
expect_equal(guess_mime("abrakadarba"), "text/plain")
expect_equal(guess_mime(txt_file), "text/plain")
expect_equal(guess_mime(r_file), "text/plain")
expect_equal(guess_mime(html_file), "text/html")
expect_true(guess_mime(js_file) %in% c("application/javascript", "text/javascript"))
expect_equal(guess_mime(css_file), "text/css")
expect_equal(guess_mime(txt_file, "mytype/text"), "mytype/text")

# Test http_request
app = Application$new()
app$add_get("/say", function(req, res) {
  res$body = req$parameters_query$hello
})
expect_equal(app$process_request(Request$new(path = "/say", parameters_query = list(hello = "hi")))$body, "hi")

