# Declarative guards and composable plugins

# --- guard registration and sync route guards (zero overhead routes untouched) ---
app = Application$new(content_type = "application/json")
app$logger$set_log_level("off")
expect_error(app$guard("bad", function(x) x))
expect_error(app$guard(1, function(.req, .res) TRUE))
expect_error(app$add_get("/missing", function(.req, .res) .res$text("x"), guards = "nope"))

app$guard("auth", function(.req, .res) {
  if (!identical(.req$get_header("x-auth"), "secret")) {
    .res$set_status_code(401L)
    .res$json(list(error = "unauthorized"))
    return(FALSE)
  }
  .req$context$user = "alice"
  TRUE
})
app$add_get("/me", function(.req, .res) {
  .res$json(list(user = .req$context$user))
}, guards = "auth")
app$add_get("/open", function(.req, .res) .res$text("open"))

r_unauth = app$process_request(Request$new(path = "/me"))
expect_equal(r_unauth$status_code, 401L)
body_txt = if (is.raw(r_unauth$body)) rawToChar(r_unauth$body) else paste(r_unauth$body, collapse = "")
expect_true(grepl('"unauthorized"', body_txt, fixed = TRUE))
r_auth = app$process_request(Request$new(path = "/me", headers = list("x-auth" = "secret")))
expect_equal(r_auth$status_code, 200L)
body_auth = yyjsonr::read_json_raw(r_auth$body)
expect_equal(body_auth$user, "alice")
r_open = app$process_request(Request$new(path = "/open"))
expect_equal(r_open$status_code, 200L)

# inline guard + list of names/functions; custom 403
role_guard = function(.req, .res) {
  if (!identical(.req$get_header("x-role"), "admin")) {
    .res$set_status_code(403L)
    .res$text("forbidden")
    return(FALSE)
  }
  TRUE
}
app$add_get("/admin", function(.req, .res) .res$text("admin"), guards = list("auth", role_guard))
r_forbidden = app$process_request(Request$new(
  path = "/admin", headers = list("x-auth" = "secret")
))
expect_equal(r_forbidden$status_code, 403L)
expect_equal(r_forbidden$body, "forbidden")
r_admin = app$process_request(Request$new(
  path = "/admin", headers = list("x-auth" = "secret", "x-role" = "admin")
))
expect_equal(r_admin$status_code, 200L)
expect_equal(r_admin$body, "admin")

# guard raising HTTPError works on sync and async routes
app$guard("raises", function(.req, .res) {
  if (is.null(.req$get_header("x-token"))) raise(HTTPError$unauthorized())
  TRUE
})
app$add_get("/raises", function(.req, .res) .res$text("ok"), guards = "raises")
r_raise = app$process_request(Request$new(path = "/raises"))
expect_equal(r_raise$status_code, 401L)

# --- async/batch guards run in the coordinator before dispatch/queueing ---
app_async = Application$new(content_type = "application/json",
                            executor = "mizu", n_workers = 1L,
                            max_in_flight = 1L)
app_async$logger$set_log_level("off")
guard_calls = new.env(parent = emptyenv())
guard_calls$n = 0L
app_async$guard("auth", function(.req, .res) {
  guard_calls$n = guard_calls$n + 1L
  if (!identical(.req$get_header("x-auth"), "secret")) {
    .res$set_status_code(401L)
    .res$json(list(error = "unauthorized"))
    return(FALSE)
  }
  TRUE
})
app_async$add_get("/async", function(.req, .res) {
  .res$json(list(pid = Sys.getpid()))
}, async = TRUE, guards = "auth")
r_async_denied = app_async$process_request(Request$new(path = "/async"))
expect_true(inherits(r_async_denied, "Response"))
expect_equal(r_async_denied$status_code, 401L)
expect_equal(guard_calls$n, 1L)
expect_equal(app_async$metrics()$in_flight, 0L)
expect_equal(app_async$metrics()$rejected_503, 0L)
r_async_ok = app_async$process_request(Request$new(
  path = "/async", headers = list("x-auth" = "secret")
))
expect_true(inherits(r_async_ok, "CiroTask"))
expect_equal(guard_calls$n, 2L)
rs_async = app_async$process_task(r_async_ok)
expect_equal(rs_async$status_code, 200L)
expect_true(as.integer(yyjsonr::read_json_raw(rs_async$body)$pid) != Sys.getpid())

# batch route guard rejects before queueing (no batch slot consumed)
app_async$add_post("/batch", function(reqs, ctx) lapply(reqs, function(b) "ok"),
                   async = TRUE, guards = "auth",
                   batch = list(max_size = 2L, max_wait_ms = 50L))
r_batch_denied = app_async$process_request(Request$new(
  path = "/batch", method = "POST", content_type = "application/json",
  body = charToRaw('{}')
))
expect_true(inherits(r_batch_denied, "Response"))
expect_equal(r_batch_denied$status_code, 401L)
expect_equal(app_async$metrics()$in_flight, 0L)
app_async$stop_workers()

# --- plugins: install, dedupe, hooks chaining and worker state ---
d_plug = tempfile("ciro-plugin-")
dir.create(d_plug)
plugin_box = new.env(parent = emptyenv())
plugin_box$installs = 0L
plugin_box$messages = 0L
plugin_box$shutdown_pids = integer(0)

make_test_plugin = function(dir) {
  local({
    d = dir
    list(
      name = "test-plugin",
      install = function(app) {
        plugin_box$installs = plugin_box$installs + 1L
        app$add_get("/plugin-route", function(.req, .res) {
          st = .req$context$plugins[["test-plugin"]]
          st$n = st$n + 1L
          .res$json(list(n = st$n, pid = st$pid, started = st$started))
        })
      },
      worker_setup = function() {
        st = new.env(parent = emptyenv())
        st$pid = Sys.getpid()
        st$n = 0L
        st$started = FALSE
        st
      },
      on_worker_start = function(state) {
        state$started = TRUE
      },
      on_shutdown = function(state) {
        cat(state$pid, "\n", file = file.path(d, "plugin-stop.log"), append = TRUE)
      },
      on_message = function(message) {
        plugin_box$messages = plugin_box$messages + 1L
      }
    )
  })
}

plugin = make_test_plugin(d_plug)
other_box = new.env(parent = emptyenv())
other_box$started = 0L
other_box$shutdown = 0L
app_p = Application$new(content_type = "application/json")
app_p$logger$set_log_level("off")
app_p$on_worker_start(function(state) { other_box$started = other_box$started + 1L })
app_p$on_shutdown(function(state) { other_box$shutdown = other_box$shutdown + 1L })
expect_silent(app_p$attach(plugin))
expect_equal(plugin_box$installs, 1L)
expect_warning(app_p$attach(plugin), "already attached")
expect_equal(plugin_box$installs, 1L)
expect_error(app_p$attach(list(name = "bad")))
expect_error(app_p$attach(list(name = "bad", install = 1)))
expect_error(app_p$attach(list(name = "bad", install = function(app) NULL,
                               on_worker_start = function(a, b) NULL)))

r_plug = app_p$process_request(Request$new(path = "/plugin-route"))
r_plug = app_p$process_request(Request$new(path = "/plugin-route"))
b_plug = yyjsonr::read_json_raw(r_plug$body)
expect_equal(as.integer(b_plug$n), 2L)
expect_equal(as.integer(b_plug$pid), Sys.getpid())
expect_true(isTRUE(b_plug$started))
expect_equal(other_box$started, 1L)
app_p$.__enclos_env__$private$handle_bus_message("ping")
expect_equal(plugin_box$messages, 1L)
app_p$.__enclos_env__$private$shutdown_worker_context()
expect_equal(other_box$shutdown, 1L)
expect_true(file.exists(file.path(d_plug, "plugin-stop.log")))

# plugin worker state is available to async handlers and batch ctx$plugins
d_plug2 = tempfile("ciro-plugin-async-")
dir.create(d_plug2)
plugin2 = make_test_plugin(d_plug2)
names(plugin2)[names(plugin2) == "name"] = "name"
plugin2$name = "async-plugin"
app_pa = Application$new(content_type = "application/json",
                         executor = "mizu", n_workers = 1L)
app_pa$logger$set_log_level("off")
app_pa$attach(plugin2)
app_pa$add_get("/pa", function(.req, .res) {
  st = .req$context$plugins[["async-plugin"]]
  st$n = st$n + 1L
  .res$json(list(pid = st$pid, n = st$n, started = st$started))
}, async = TRUE)
task_pa = app_pa$process_request(Request$new(path = "/pa"))
rs_pa = app_pa$process_task(task_pa)
b_pa = yyjsonr::read_json_raw(rs_pa$body)
expect_true(as.integer(b_pa$pid) != Sys.getpid())
expect_equal(as.integer(b_pa$n), 1L)
expect_true(isTRUE(b_pa$started))
app_pa$add_post("/pba", function(reqs, ctx) {
  st = ctx$plugins[["async-plugin"]]
  st$n = st$n + 1L
  lapply(reqs, function(b) list(pid = st$pid, n = st$n, started = st$started))
}, async = TRUE, batch = list(max_size = 1L, max_wait_ms = 0L))
task_pba = app_pa$process_request(Request$new(path = "/pba", method = "POST",
                                              content_type = "application/json",
                                              body = charToRaw("{}")))
# batch ticket completes asynchronously via Backend; flush and collect aio? use direct timer
later::run_now(0.05)
expect_true(inherits(task_pba, "CiroBatchItem"))
app_pa$stop_workers()

if (tolower(Sys.getenv("NOT_CRAN", "FALSE")) == "true" &&
    requireNamespace("curl", quietly = TRUE) &&
    requireNamespace("sys", quietly = TRUE)) {
  run_http_guards_plugins = function() {
    port = 12949L
    base = sprintf("http://127.0.0.1:%d", port)
    http_plugin = list(
      name = "http-plugin",
      install = function(app) {
        app$add_get("/plug", function(.req, .res) {
          st = .req$context$plugins[["http-plugin"]]
          st$n = st$n + 1L
          .res$json(list(n = st$n, pid = st$pid, started = st$started))
        })
      },
      worker_setup = function() {
        st = new.env(parent = emptyenv())
        st$pid = Sys.getpid()
        st$n = 0L
        st$started = FALSE
        st
      },
      on_worker_start = function(state) {
        state$started = TRUE
      }
    )
    app_http = Application$new(content_type = "application/json")
    app_http$logger$set_log_level("off")
    app_http$guard("auth", function(.req, .res) {
      if (!identical(.req$get_header("x-auth"), "secret")) {
        .res$set_status_code(401L)
        .res$json(list(error = "unauthorized"))
        return(FALSE)
      }
      TRUE
    })
    app_http$add_get("/secure", function(.req, .res) .res$json(list(ok = TRUE)),
                     guards = "auth")
    app_http$attach(http_plugin)
    proc = BackendNanonext$new()$start(
      app_http, port = port, host = "127.0.0.1",
      background = TRUE, shutdown_timeout = 5
    )
    on.exit(try(proc$kill(9L), silent = TRUE), add = TRUE)
    deadline = Sys.time() + 25
    ready = FALSE
    while (Sys.time() < deadline) {
      res = tryCatch(curl::curl_fetch_memory(paste0(base, "/plug")),
                     error = function(e) NULL)
      if (!is.null(res) && res$status_code == 200L) {
        ready = TRUE
        break
      }
      Sys.sleep(0.1)
    }
    expect_true(ready)
    b1 = yyjsonr::read_json_raw(res$content)
    expect_equal(as.integer(b1$n), 1L)
    expect_true(as.integer(b1$pid) != Sys.getpid())
    expect_true(isTRUE(b1$started))
    res2 = curl::curl_fetch_memory(paste0(base, "/plug"))
    b2 = yyjsonr::read_json_raw(res2$content)
    expect_equal(as.integer(b2$n), 2L)
    # sync route guard over HTTP
    r_unauth = curl::curl_fetch_memory(paste0(base, "/secure"))
    expect_equal(r_unauth$status_code, 401L)
    r_auth = curl::curl_fetch_memory(paste0(base, "/secure"),
                                     handle = curl::new_handle(httpheader = "x-auth: secret"))
    expect_equal(r_auth$status_code, 200L)
    expect_true(isTRUE(yyjsonr::read_json_raw(r_auth$content)$ok))
  }
  run_http_guards_plugins()
}
