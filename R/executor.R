# Executor adapters isolate all mirai/mizu specifics: worker startup and
# teardown, task submission, cancellation, synchronous resolution, completion
# notification hooks and backpressure capacity errors.

.executor_promise_fallback = function(task, on_fulfilled, on_rejected) {
  promises::then(
    promises::as.promise(task),
    onFulfilled = function(value) on_fulfilled(value),
    onRejected = function(reason) on_rejected(reason)
  )
  invisible(NULL)
}

.when_task_done_mirai = function(task, on_fulfilled, on_rejected) {
  keep = tryCatch(get(".keep", envir = asNamespace("nanonext")), error = function(e) NULL)
  if (is.function(keep) && is.function(tryCatch(mirai::unresolved, error = function(e) NULL))) {
    done = FALSE
    if (mirai::unresolved(task)) {
      ctx = new.env(parent = emptyenv())
      ctx$resolve = function(value) {
        if (!done) {
          done <<- TRUE
          on_fulfilled(value)
        }
        invisible(NULL)
      }
      ctx$reject = function(reason) {
        if (!done) {
          done <<- TRUE
          on_rejected(reason)
        }
        invisible(NULL)
      }
      keep(task, ctx)
    } else {
      value = task$value
      later::later(function() on_fulfilled(value), 0)
    }
    return(invisible(NULL))
  }
  .executor_promise_fallback(task, on_fulfilled, on_rejected)
}

.when_task_done_mizu = function(task, on_fulfilled, on_rejected) {
  raw_p = tryCatch(mizu::mizu_collect_async(task), error = function(e) NULL)
  impl = if (!is.null(raw_p)) attr(raw_p, "promise_impl", exact = TRUE) else NULL
  priv = if (!is.null(impl)) {
    tryCatch(impl$.__enclos_env__$private, error = function(e) NULL)
  } else NULL
  if (is.environment(priv) && exists("state", envir = priv, inherits = FALSE) &&
      exists("onFulfilled", envir = priv, inherits = FALSE) &&
      exists("onRejected", envir = priv, inherits = FALSE)) {
    state = priv$state
    if (identical(state, "pending")) {
      priv$onFulfilled = c(priv$onFulfilled, list(function(value, visible) on_fulfilled(value)))
      priv$onRejected = c(priv$onRejected, list(function(reason) on_rejected(reason)))
    } else if (identical(state, "fulfilled")) {
      value = priv$value
      later::later(function() on_fulfilled(value), 0)
    } else if (identical(state, "rejected")) {
      priv$rejectionHandled = TRUE
      reason = priv$value
      later::later(function() on_rejected(reason), 0)
    } else {
      stop("Unexpected promise state: ", state)
    }
    return(invisible(NULL))
  }
  .executor_promise_fallback(task, on_fulfilled, on_rejected)
}

.when_task_done = function(task, executor, on_fulfilled, on_rejected) {
  adapter = .get_executor_adapter(executor)
  adapter$when_done(task, on_fulfilled, on_rejected)
}

.executor_start_workers_mirai = function(state, app, private, n) {
  mirai::daemons(n)
  state$daemons_prepared = FALSE
  state$mirai_ready = FALSE
  app$logger$info("", context = sprintf("started %d mirai daemon(s)", n))
  invisible(NULL)
}

.executor_stop_workers_mirai = function(state, timeout = 5) {
  try(mirai::daemons(0L), silent = TRUE)
  state$daemons_prepared = FALSE
  state$mirai_ready = FALSE
  invisible(NULL)
}

.executor_submit_mirai = function(state, expr, args, timeout = NULL) {
  timeout_ms = if (is.null(timeout)) NULL else as.integer(round(timeout * 1000))
  mirai::mirai(expr, .args = args, .timeout = timeout_ms)
}

.executor_cancel_mirai = function(task) {
  tryCatch(isTRUE(mirai::stop_mirai(task)), error = function(e) FALSE)
}

.executor_resolve_mirai = function(state, task) {
  nanonext::call_aio(task$data)
  while (nanonext::.unresolved(task$data)) {
    later::run_now(0)
  }
  value = task$data
  if (inherits(value, "unresolvedValue")) {
    nanonext::call_aio_(task)
    value = task$data
  }
  value
}

.executor_ensure_workers_mirai = function(state, app, private) {
  if (!isTRUE(state$mirai_ready)) {
    st = try(mirai::status(), silent = TRUE)
    if (inherits(st, "try-error") || is.null(st$daemons) || identical(st$daemons, 0L)) {
      mirai::daemons(private$default_workers)
      state$daemons_prepared = FALSE
      app$logger$info("", context = sprintf("started %d mirai daemon(s)", private$default_workers))
    }
    if (!isTRUE(state$daemons_prepared)) {
      mirai::everywhere(library(Ciro))
      worker_ctx = private$get_worker_ctx()
      if (!is.null(worker_ctx)) {
        init_expr = parse(
          text = paste(
            "Ciro:::.worker_context_init(",
            "key = worker_key,",
            "setup = worker_setup,",
            "start_hooks = worker_start_hooks,",
            "shutdown_hooks = worker_shutdown_hooks,",
            "plugin_setups = plugin_setups,",
            "plugin_start_hooks = plugin_start_hooks,",
            "plugin_shutdown_hooks = plugin_shutdown_hooks",
            ")"
          ),
          keep.source = FALSE
        )[[1L]]
        mirai::everywhere(
          init_expr,
          .args = list(
            worker_key = worker_ctx[[1L]],
            worker_setup = private$worker_setup_fun,
            worker_start_hooks = private$worker_start_hooks,
            worker_shutdown_hooks = private$worker_shutdown_hooks,
            plugin_setups = private$plugin_worker_setups,
            plugin_start_hooks = private$plugin_start_hooks,
            plugin_shutdown_hooks = private$plugin_shutdown_hooks
          )
        )
      }
      state$daemons_prepared = TRUE
    }
    state$mirai_ready = TRUE
  }
  invisible(NULL)
}

.executor_start_workers_mizu = function(state, app, private, n) {
  if (!is.null(state$mizu_pool)) {
    tryCatch(mizu::mizu_pool_stop(state$mizu_pool), error = function(e) NULL)
  }
  state$mizu_pool = mizu::mizu_pool(n_workers = n)
  app$logger$info("", context = sprintf("started mizu pool with %d worker(s)", n))
  invisible(NULL)
}

.executor_stop_workers_mizu = function(state, timeout = 5) {
  if (!is.null(state$mizu_pool)) {
    mizu::mizu_pool_stop(state$mizu_pool, timeout = timeout)
    state$mizu_pool = NULL
  }
  invisible(NULL)
}

.executor_submit_mizu = function(state, expr, args, timeout = NULL) {
  do.call(
    mizu::mizu_submit,
    c(list(state$mizu_pool, expr), args, list(.timeout = 0L))
  )
}

.executor_capacity_error_mizu = function(error) {
  inherits(error, c("mizu_error_submit_timeout", "mizu_error_slots_exhausted"))
}

.executor_resolve_mizu = function(state, task) {
  repeat {
    value = try(mizu::mizu_collect(task, timeout = 0), silent = TRUE)
    if (!inherits(value, "mizu_timeout")) {
      return(value)
    }
    later::run_now(0)
  }
}

.executor_ensure_workers_mizu = function(state, app, private) {
  if (is.null(state$mizu_pool)) {
    state$mizu_pool = mizu::mizu_pool(n_workers = private$default_workers)
    app$logger$info("", context = sprintf("started mizu pool with %d worker(s)", private$default_workers))
  }
  invisible(NULL)
}

.executor_cancel_mizu = function(task) {
  tryCatch({
    mizu::mizu_cancel(task)
    TRUE
  }, error = function(e) FALSE)
}

.executor_adapters = new.env(parent = emptyenv())

.executor_adapters$mirai = list(
  name = "mirai",
  capabilities = list(cancel = TRUE, timeout = TRUE, shared_memory = FALSE),
  start_workers = .executor_start_workers_mirai,
  stop_workers = .executor_stop_workers_mirai,
  ensure_workers = .executor_ensure_workers_mirai,
  submit = .executor_submit_mirai,
  capacity_error = function(error) FALSE,
  resolve = .executor_resolve_mirai,
  cancel = .executor_cancel_mirai,
  when_done = .when_task_done_mirai
)

.executor_adapters$mizu = list(
  name = "mizu",
  capabilities = list(cancel = TRUE, timeout = TRUE, shared_memory = TRUE),
  start_workers = .executor_start_workers_mizu,
  stop_workers = .executor_stop_workers_mizu,
  ensure_workers = .executor_ensure_workers_mizu,
  submit = .executor_submit_mizu,
  capacity_error = .executor_capacity_error_mizu,
  resolve = .executor_resolve_mizu,
  cancel = .executor_cancel_mizu,
  when_done = .when_task_done_mizu
)

.get_executor_adapter = function(executor) {
  adapter = .executor_adapters[[executor]]
  if (is.null(adapter)) {
    stop("unsupported executor: ", executor, call. = FALSE)
  }
  adapter
}

.executor_capabilities = function(executor) {
  .get_executor_adapter(executor)$capabilities
}

.executor_cancel = function(executor, task) {
  .get_executor_adapter(executor)$cancel(task)
}
