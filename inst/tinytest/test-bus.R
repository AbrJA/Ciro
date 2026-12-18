# Tests for Application bus message handling (worker side of serve() bus)

app = Application$new(content_type = "text/plain")
app$logger$set_log_level("off")
box = new.env(parent = emptyenv())
app$on_message(function(message) {
  box$message = message
})
priv = app$.__enclos_env__$private

# user broadcast message invokes callbacks
priv$handle_bus_message(list(type = "invalidate", key = "model"))
expect_equal(box$message$type, "invalidate")
expect_equal(box$message$key, "model")

# internal shared update replaces app$shared entry
priv$handle_bus_message(structure(
  list(name = "model", value = list(name = "v2")),
  class = "CiroSharedUpdate"
))
expect_equal(app$shared$model$name, "v2")
# shared update messages do not invoke user callbacks
expect_equal(box$message$type, "invalidate")

# callback errors do not propagate
app$on_message(function(message) stop("callback failure"))
expect_silent(priv$handle_bus_message(list(type = "again")))

expect_error(app$on_message(function(a, b) NULL))
