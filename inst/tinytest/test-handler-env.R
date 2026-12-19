# Tests for serialization footprint of R6 objects and async handler
# environments (handler closures created inside factory functions)

# --- R6 objects must not carry source-reference bloat (KeepSource) ---
expect_true(length(serialize(Request$new(), NULL)) < 100000)
expect_true(length(serialize(Response$new(), NULL)) < 100000)

# --- async handler built inside a factory: only referenced bindings kept ---
make_factory_app = function(executor = "mirai") {
  scale = 10L
  unused_big = raw(1e6)
  scale_helper = function(x) x * scale
  app = Application$new(content_type = "text/plain", executor = executor, n_workers = 1L)
  app$logger$set_log_level("off")
  app$add_get("/calc", function(request, response) {
    x = as.integer(request$parameters_query[["x"]])
    response$set_body(as.character(scale_helper(x)))
  })
  app
}

app_factory = make_factory_app("mirai")
handler_factory = app_factory$.__enclos_env__$private$route_table$handlers[[1L]]
expect_true(length(serialize(handler_factory, NULL)) < 10000)
rq = Request$new(path = "/calc", parameters_query = list(x = "7"))
task = app_factory$process_request(rq)
expect_true(inherits(task, "CiroTask"))
rs = app_factory$process_task(task)
expect_equal(rs$status_code, 200L)
expect_equal(rs$body, "70")
app_factory$stop_workers()
try(mirai::daemons(0), silent = TRUE)

# --- sync handlers keep their original environment (shared mutable state) ---
make_sync_counter_app = function() {
  count = 0L
  app = Application$new(content_type = "text/plain", executor = "sync")
  app$logger$set_log_level("off")
  app$add_get("/inc", function(request, response) {
    count <<- count + 1L
    response$set_body(as.character(count))
  })
  app
}
app_counter = make_sync_counter_app()
expect_equal(app_counter$process_request(Request$new(path = "/inc"))$body, "1")
expect_equal(app_counter$process_request(Request$new(path = "/inc"))$body, "2")

# --- nested factory frames are flattened into the pruned environment ---
make_nested_app = function() {
  outer_mult = 3L
  statement = "outer"
  app_factory = function() {
    app = Application$new(content_type = "text/plain", executor = "mirai", n_workers = 1L)
    app$logger$set_log_level("off")
    app$add_get("/nested", function(request, response) {
      response$set_body(as.character(as.integer(request$parameters_query[["x"]]) * outer_mult))
    })
    app
  }
  app_factory()
}
app_nested = make_nested_app()
handler_nested = app_nested$.__enclos_env__$private$route_table$handlers[[1L]]
expect_true(length(serialize(handler_nested, NULL)) < 10000)
rq = Request$new(path = "/nested", parameters_query = list(x = "5"))
rs = app_nested$process_task(app_nested$process_request(rq))
expect_equal(rs$body, "15")
app_nested$stop_workers()
try(mirai::daemons(0), silent = TRUE)

# --- helpers in lists and recursive helpers defined in the factory env ---
make_helpers_app = function() {
  offset = 2L
  helpers = list(add_offset = function(x) x + offset)
  fact = function(n) if (n <= 1L) 1L else n * fact(n - 1L)
  app = Application$new(content_type = "text/plain", executor = "mirai", n_workers = 1L)
  app$logger$set_log_level("off")
  app$add_get("/helpers", function(request, response) {
    n = as.integer(request$parameters_query[["n"]])
    response$set_body(as.character(helpers$add_offset(fact(n))))
  })
  app
}
app_helpers = make_helpers_app()
handler_helpers = app_helpers$.__enclos_env__$private$route_table$handlers[[1L]]
expect_true(length(serialize(handler_helpers, NULL)) < 10000)
rq = Request$new(path = "/helpers", parameters_query = list(n = "5"))
rs = app_helpers$process_task(app_helpers$process_request(rq))
expect_equal(rs$body, "122")
app_helpers$stop_workers()
try(mirai::daemons(0), silent = TRUE)

# --- top-level handlers keep the global environment ---
f_top = function(request, response) response$set_body("top")
environment(f_top) = globalenv()
f_top2 = Ciro:::.prune_handler_env(f_top)
expect_true(is.function(f_top2))
expect_identical(environment(f_top2), globalenv())
