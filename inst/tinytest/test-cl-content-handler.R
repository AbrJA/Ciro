# Test EncodeDecodeMiddleware content handlers

mw = EncodeDecodeMiddleware$new()

# Test defaults
expect_true(inherits(mw, "Middleware"))
expect_equal(mw$id, "EncodeDecodeMiddleware")
expect_equal(rawToChar(mw$get_encode("application/json")(list(param = "value"))),
             "{\"param\":\"value\"}")
expect_equal(rawToChar(mw$get_encode("application/json; charset=utf-8")(list(param = "value"))),
             "{\"param\":\"value\"}")
expect_equal(rawToChar(mw$get_encode("APPlication/JSON; charset=utf-8")(list(param = "value"))),
             "{\"param\":\"value\"}")
expect_equal(mw$get_encode("text/plain")(list(param = "value")), "value")
expect_equal(mw$get_encode("text/plain; charset=utf-8")(list(param = "value")), "value")

# Test default JSON decoder
decoder = mw$get_decode("application/json")
body = charToRaw("{\"param\":\"value\"}")
expect_equal(decoder(body), list("param" = "value"))
expect_error(decoder(rawToChar("1 = 1")))

decoder = mw$get_decode("application/json; charset=utf-8")
expect_equal(decoder(body), list("param" = "value"))
expect_error(decoder(rawToChar("1 = 1")))

# Test default text decoder
decoder = mw$get_decode("text/plain")
b = "Test!!!"
expect_equal(decoder(b), b)
expect_equal(decoder(charToRaw(b)), b)

# Test custom handlers
f = function() TRUE
ct = "custom/type1"
mw$set_decode(ct, f)
expect_equal(mw$get_decode(ct), f)
f = function() FALSE
ct = "custom/type2"
mw$set_encode(ct, f)
expect_equal(mw$get_encode(ct), f)
f = function() NULL
ct = "custom/type3"
mw$set_encode(ct, f)
mw$set_decode(ct, f)
expect_equal(mw$get_encode(ct), f)
expect_equal(mw$get_decode(ct), f)

# Test argument asserts
expect_error(mw$get_decode(c("application/json", "text/plain")))
expect_error(mw$get_decode(1))
expect_error(mw$get_decode(c(1, 2)))
expect_error(mw$set_decode("application/json", list()))
expect_error(mw$set_decode(1, identity))
expect_error(mw$get_encode(c("application/json", "text/plain")))
expect_error(mw$get_encode(1))
expect_error(mw$get_encode(c(1, 2)))
expect_error(mw$set_encode("application/json", list()))
expect_error(mw$set_encode(1, identity))

# Test unsupported content types
expect_error(mw$get_decode("application/json10"))
err = try(mw$get_decode("application/json10"), silent = TRUE)
expect_equal(attr(err, "condition")$response$status_code, 415L)
err = try(mw$get_encode(25), silent = TRUE)
expect_equal(attr(err, "condition")$response$status_code, 500L)

# Test reset removes custom handlers and restores defaults
mw$reset()
expect_error(mw$get_encode("custom/type2"))
expect_true(is.raw(mw$get_encode("application/json")(list(a = 1))))
