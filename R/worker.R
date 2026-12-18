# Worker-local lifecycle context
#
# A worker context is initialized once per worker process (serve() worker,
# mirai daemon, mizu worker, or the process running the server event loop) and
# stored in a package-namespace environment keyed by an application/version
# key. The object returned by Application$worker_setup() is kept by reference
# in that context and exposed to handlers as request$context$worker.
#
# For mizu every task runs in a fresh environment, so the handler cannot rely
# on worker globals; instead the worker looks up the persistent context by key
# and injects the state into the per-request Request object.

.worker_contexts = new.env(parent = emptyenv())

.worker_call_hook = function(fun, state) {
  if (length(formals(fun)) == 0L) {
    fun()
  } else {
    fun(state)
  }
}

.worker_context_init = function(key, setup, start_hooks, shutdown_hooks,
                                plugin_setups = NULL, plugin_start_hooks = NULL,
                                plugin_shutdown_hooks = NULL) {
  existing = .worker_contexts[[key]]
  if (!is.null(existing)) {
    return(existing)
  }
  plugin_setups = if (is.null(plugin_setups)) list() else plugin_setups
  plugin_start_hooks = if (is.null(plugin_start_hooks)) list() else plugin_start_hooks
  plugin_shutdown_hooks = if (is.null(plugin_shutdown_hooks)) list() else plugin_shutdown_hooks
  ctx = new.env(parent = emptyenv())
  ctx$key = key
  ctx$pid = Sys.getpid()
  ctx$state = NULL
  ctx$plugin_states = new.env(parent = emptyenv())
  ctx$has_plugin_states = length(plugin_setups) > 0L
  ctx$shutdown_done = FALSE
  ctx$start_hooks = if (is.null(start_hooks)) list() else start_hooks
  ctx$shutdown_hooks = if (is.null(shutdown_hooks)) list() else shutdown_hooks
  ctx$plugin_start_hooks = plugin_start_hooks
  ctx$plugin_shutdown_hooks = plugin_shutdown_hooks
  .worker_contexts[[key]] = ctx
  tryCatch({
    if (!is.null(setup)) {
      ctx$state = setup()
    }
    for (fun in ctx$start_hooks) {
      .worker_call_hook(fun, ctx$state)
    }
    for (nm in names(plugin_setups)) {
      assign(nm, plugin_setups[[nm]](), envir = ctx$plugin_states)
    }
    for (item in plugin_start_hooks) {
      st = if (exists(item$name, envir = ctx$plugin_states, inherits = FALSE)) {
        get(item$name, envir = ctx$plugin_states, inherits = FALSE)
      } else {
        ctx$state
      }
      .worker_call_hook(item$fun, st)
    }
  }, error = function(e) {
    rm(list = key, envir = .worker_contexts)
    stop(e)
  })
  if (length(ctx$shutdown_hooks) > 0L || length(plugin_shutdown_hooks) > 0L) {
    reg.finalizer(ctx, function(e) .worker_context_shutdown(key), onexit = TRUE)
  }
  ctx
}

.worker_context_ensure = function(key, boot_file = NULL) {
  existing = .worker_contexts[[key]]
  if (!is.null(existing)) {
    return(existing)
  }
  if (is.null(boot_file) || !nzchar(boot_file) || !file.exists(boot_file)) {
    stop("worker lifecycle context is not available for this worker (worker_setup was not initialized)", call. = FALSE)
  }
  boot = tryCatch(
    readRDS(boot_file),
    error = function(e) stop("failed to read worker bootstrap data: ", conditionMessage(e), call. = FALSE)
  )
  .worker_context_init(
    key,
    setup = boot$setup,
    start_hooks = boot$start_hooks,
    shutdown_hooks = boot$shutdown_hooks,
    plugin_setups = boot$plugin_setups,
    plugin_start_hooks = boot$plugin_start_hooks,
    plugin_shutdown_hooks = boot$plugin_shutdown_hooks
  )
}

.worker_context_shutdown = function(key) {
  ctx = .worker_contexts[[key]]
  if (is.null(ctx) || isTRUE(ctx$shutdown_done)) {
    return(invisible(NULL))
  }
  ctx$shutdown_done = TRUE
  for (fun in ctx$shutdown_hooks) {
    try(.worker_call_hook(fun, ctx$state), silent = TRUE)
  }
  for (item in ctx$plugin_shutdown_hooks) {
    st = if (exists(item$name, envir = ctx$plugin_states, inherits = FALSE)) {
      get(item$name, envir = ctx$plugin_states, inherits = FALSE)
    } else {
      ctx$state
    }
    try(.worker_call_hook(item$fun, st), silent = TRUE)
  }
  invisible(NULL)
}

.worker_context_shutdown_all = function() {
  keys = ls(.worker_contexts, all.names = TRUE)
  for (key in keys) {
    .worker_context_shutdown(key)
  }
  invisible(NULL)
}
