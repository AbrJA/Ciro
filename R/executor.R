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

.executor_generation_mirai = function(state) {
  g = state$mirai_generation
  if (is.null(g) || length(g) != 1L || is.na(g)) 0L else as.integer(g)
}

.executor_generation_mizu = function(state) {
  g = state$mizu_generation
  if (is.null(g) || length(g) != 1L || is.na(g)) 0L else as.integer(g)
}

.executor_start_workers_mirai = function(state, app, private, n) {
  mirai::daemons(n)
  state$mirai_generation = .executor_generation_mirai(state) + 1L
  state$mirai_last_check = as.numeric(Sys.time())
  state$daemons_prepared = FALSE
  state$mirai_ready = FALSE
  app$logger$info("", context = sprintf("started %d mirai daemon(s)", n))
  invisible(NULL)
}

.executor_stop_workers_mirai = function(state, timeout = 5) {
  try(mirai::daemons(0L), silent = TRUE)
  state$daemons_prepared = FALSE
  state$mirai_ready = FALSE
  state$mirai_last_check = NA_real_
  invisible(NULL)
}

.executor_rehydrate_mirai = function(state, app, private, generation = NULL) {
  current = .executor_generation_mirai(state)
  if (!is.null(generation) && !identical(as.integer(generation), current)) {
    return(invisible(FALSE))
  }
  if (!isTRUE(state$mirai_ready) && !isTRUE(state$daemons_prepared)) {
    return(invisible(FALSE))
  }
  try(mirai::daemons(0L), silent = TRUE)
  state$mirai_ready = FALSE
  state$daemons_prepared = FALSE
  state$mirai_last_check = NA_real_
  app$logger$warn("", context = "mirai daemons unavailable - resetting for automatic restart")
  invisible(TRUE)
}

.executor_worker_unavailable_mirai = function(error) {
  if (mirai::is_mirai_error(error)) {
    return(FALSE)
  }
  if (mirai::is_mirai_interrupt(error)) {
    return(TRUE)
  }
  if (mirai::is_error_value(error)) {
    code = suppressWarnings(as.integer(error))
    if (length(code) == 1L && !is.na(code) && code == 5L) {
      return(FALSE)
    }
    return(TRUE)
  }
  FALSE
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
  expected = private$default_workers
  if (!isTRUE(state$mirai_ready)) {
    st = try(mirai::status(), silent = TRUE)
    st_ok = !inherits(st, "try-error") && !is.null(st$daemons) &&
      !identical(st$daemons, 0L)
    conns = if (st_ok && !is.null(st$connections)) as.integer(st$connections) else 0L
    if (!st_ok || is.na(conns) || conns <= 0L) {
      if (st_ok) {
        try(mirai::daemons(0L), silent = TRUE)
      }
      mirai::daemons(expected)
      state$mirai_generation = .executor_generation_mirai(state) + 1L
      state$daemons_prepared = FALSE
      state$mirai_last_check = as.numeric(Sys.time())
      app$logger$info("", context = sprintf("started %d mirai daemon(s)", expected))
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
    state$mirai_last_check = as.numeric(Sys.time())
    return(invisible(NULL))
  }
  now = as.numeric(Sys.time())
  last = state$mirai_last_check
  if (is.null(last) || length(last) != 1L || is.na(last) || now - last >= 1) {
    state$mirai_last_check = now
    st = try(mirai::status(), silent = TRUE)
    if (!inherits(st, "try-error") && !is.null(st$connections)) {
      conns = as.integer(st$connections)
      if (!is.na(conns) && conns < expected) {
        .executor_rehydrate_mirai(state, app, private,
                                  generation = .executor_generation_mirai(state))
        .executor_ensure_workers_mirai(state, app, private)
      }
    }
  }
  invisible(NULL)
}

.executor_start_workers_mizu = function(state, app, private, n) {
  if (!is.null(state$mizu_pool)) {
    tryCatch(mizu::mizu_pool_stop(state$mizu_pool), error = function(e) NULL)
  }
  state$mizu_pool = mizu::mizu_pool(n_workers = n)
  state$mizu_generation = .executor_generation_mizu(state) + 1L
  state$mizu_last_check = as.numeric(Sys.time())
  app$logger$info("", context = sprintf("started mizu pool with %d worker(s)", n))
  invisible(NULL)
}

.executor_stop_workers_mizu = function(state, timeout = 5) {
  if (!is.null(state$mizu_pool)) {
    mizu::mizu_pool_stop(state$mizu_pool, timeout = timeout)
    state$mizu_pool = NULL
  }
  state$mizu_last_check = NA_real_
  invisible(NULL)
}

.executor_worker_unavailable_mizu = function(error) {
  inherits(error, c("mizu_error_worker_died", "mizu_error_task_lost",
                    "mizu_error_stopped", "mizu_error_cancelled",
                    "mizu_error_startup"))
}

.executor_rehydrate_mizu = function(state, app, private, generation = NULL) {
  pool = state$mizu_pool
  if (is.null(pool)) {
    return(invisible(FALSE))
  }
  info = tryCatch(mizu::mizu_pool_info(pool), error = function(e) NULL)
  if (is.null(info) || is.null(info$workers)) {
    return(invisible(FALSE))
  }
  active = sum(info$workers %in% c("live", "claiming"))
  missing = private$default_workers - active
  if (missing <= 0L) {
    return(invisible(FALSE))
  }
  spawned = tryCatch(
    mizu::mizu_spawn_workers(pool, n = as.integer(missing)),
    error = function(e) e
  )
  if (inherits(spawned, "error")) {
    app$logger$warn("", context = list(
      message = paste("failed to respawn mizu worker(s):", conditionMessage(spawned))
    ))
    return(invisible(FALSE))
  }
  app$logger$warn("", context = sprintf(
    "respawned %d mizu worker(s) after worker failure", length(spawned)
  ))
  invisible(TRUE)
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
    value = tryCatch(
      mizu::mizu_collect(task, timeout = 0),
      error = function(e) e
    )
    if (inherits(value, "mizu_timeout")) {
      later::run_now(0)
      next
    }
    if (inherits(value, "error") || inherits(value, "condition")) {
      stop(value)
    }
    return(value)
  }
}

.executor_has_workers_mirai = function(state) {
  st = try(mirai::status(), silent = TRUE)
  if (inherits(st, "try-error") || is.null(st$connections)) {
    return(FALSE)
  }
  conns = as.integer(st$connections)
  !is.na(conns) && conns > 0L
}

.executor_has_workers_mizu = function(state) {
  pool = state$mizu_pool
  if (is.null(pool)) {
    return(FALSE)
  }
  info = tryCatch(mizu::mizu_pool_info(pool), error = function(e) NULL)
  if (is.null(info) || is.null(info$workers)) {
    return(FALSE)
  }
  any(info$workers %in% c("live", "claiming"))
}

.executor_ensure_workers_mizu = function(state, app, private) {
  if (is.null(state$mizu_pool)) {
    state$mizu_pool = mizu::mizu_pool(n_workers = private$default_workers)
    state$mizu_generation = .executor_generation_mizu(state) + 1L
    state$mizu_last_check = as.numeric(Sys.time())
    app$logger$info("", context = sprintf("started mizu pool with %d worker(s)", private$default_workers))
    return(invisible(NULL))
  }
  now = as.numeric(Sys.time())
  last = state$mizu_last_check
  if (is.null(last) || length(last) != 1L || is.na(last) || now - last >= 1) {
    state$mizu_last_check = now
    .executor_rehydrate_mizu(state, app, private)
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
  when_done = .when_task_done_mirai,
  worker_unavailable = .executor_worker_unavailable_mirai,
  rehydrate = .executor_rehydrate_mirai,
  generation = .executor_generation_mirai,
  has_workers = .executor_has_workers_mirai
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
  when_done = .when_task_done_mizu,
  worker_unavailable = .executor_worker_unavailable_mizu,
  rehydrate = .executor_rehydrate_mizu,
  generation = .executor_generation_mizu,
  has_workers = .executor_has_workers_mizu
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

.executor_is_worker_unavailable = function(executor, error) {
  adapter = .get_executor_adapter(executor)
  if (!is.function(adapter$worker_unavailable)) {
    return(FALSE)
  }
  isTRUE(tryCatch(adapter$worker_unavailable(error), error = function(e) FALSE))
}

.executor_error_message = function(error) {
  if (inherits(error, "condition")) {
    return(conditionMessage(error))
  }
  paste(as.character(error), collapse = " ")
}

.executor_cancel = function(executor, task) {
  .get_executor_adapter(executor)$cancel(task)
}
