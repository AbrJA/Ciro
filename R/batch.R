# Micro-batching scheduler for async routes
#
# Each batch route owns a small state environment (pending items, one timer,
# window deadline). Requests enqueue a CiroBatchItem; when max_size is reached,
# max_wait_ms elapses, or graceful drain starts, the pending items are sent to
# a single background task via the executor adapter. Each item is finalized
# independently (response middleware, metrics, timeout/cancellation) and
# delivered back to its HTTP connection through state$on_complete.

.batch_parse_config = function(batch, default_content_type) {
  if (is.null(batch)) {
    return(NULL)
  }
  checkmate::assert_list(batch, names = "named")
  allowed = c("max_size", "max_wait_ms", "content_type")
  unknown = setdiff(names(batch), allowed)
  if (length(unknown) > 0L) {
    stop("unknown batch argument(s): ", paste(unknown, collapse = ", "), call. = FALSE)
  }
  if (is.null(batch$max_size)) {
    stop("batch$max_size is required", call. = FALSE)
  }
  if (is.null(batch$max_wait_ms)) {
    stop("batch$max_wait_ms is required", call. = FALSE)
  }
  max_size = checkmate::assert_int(batch$max_size, lower = 1L)
  max_wait_ms = checkmate::assert_number(batch$max_wait_ms, lower = 0, finite = TRUE)
  content_type = batch$content_type
  if (!is.null(content_type)) {
    checkmate::assert_string(content_type, pattern = ".*/.*")
  } else {
    content_type = default_content_type
  }
  list(
    max_size = max_size,
    max_wait_ms = max_wait_ms,
    content_type = content_type
  )
}

.batch_route_state = function(private, handler_id) {
  states = private$batch_states
  key = as.character(handler_id)
  state = states[[key]]
  if (is.null(state)) {
    cfg = private$route_table$batch[[handler_id]]
    state = new.env(parent = emptyenv())
    state$pending = list()
    state$timer = NULL
    state$window_deadline = Inf
    state$max_size = cfg$max_size
    state$max_wait_s = cfg$max_wait_ms / 1000
    states[[key]] = state
  }
  state
}

.batch_cancel_timer = function(state) {
  if (is.function(state$timer)) {
    try(state$timer(), silent = TRUE)
    state$timer = NULL
  }
  invisible(NULL)
}

.batch_dispatch = function(app, private, handler_id, request, response, mw_called) {
  if (!is.null(private$max_in_flight) &&
      private$metrics_env$in_flight >= private$max_in_flight) {
    private$service_unavailable(request, response)
    return(NULL)
  }
  cfg = private$route_table$batch[[handler_id]]
  timeout = private$route_timeout(handler_id)
  now = as.numeric(Sys.time())
  req_data = .request_to_data(request)
  res_data = cpp_response_to_data(response)
  if (!is.null(cfg$content_type)) {
    res_data$content_type = cfg$content_type
  }
  task_request = private$acquire_task_request(req_data)
  state = new.env(parent = emptyenv())
  state$completed = FALSE
  state$final_response = NULL
  state$timer = NULL
  state$released = FALSE
  state$delivered = FALSE
  state$on_complete = NULL
  item = structure(
    list(
      request = task_request,
      state = state,
      res_data = res_data,
      mw_called = mw_called,
      body_data = req_data$body,
      content_type = req_data$content_type,
      arrival = now,
      deadline = if (is.null(timeout)) Inf else now + timeout,
      handler_id = handler_id
    ),
    class = "CiroBatchItem"
  )
  private$metrics_enter()
  .batch_enqueue(app, private, handler_id, item)
  item
}

.batch_enqueue = function(app, private, handler_id, item) {
  state = .batch_route_state(private, handler_id)
  now = as.numeric(Sys.time())
  if (length(state$pending) == 0L) {
    state$window_deadline = now + state$max_wait_s
  }
  state$pending[[length(state$pending) + 1L]] = item
  if (length(state$pending) >= state$max_size || state$max_wait_s <= 0) {
    .batch_flush(app, private, handler_id, force = TRUE)
  } else if (is.null(state$timer)) {
    .batch_schedule_timer(app, private, handler_id, state)
  }
  invisible(NULL)
}

.batch_schedule_timer = function(app, private, handler_id, state) {
  now = as.numeric(Sys.time())
  delay = state$window_deadline - now
  deadlines = vapply(state$pending, function(it) it$deadline, numeric(1))
  finite_deadlines = deadlines[is.finite(deadlines)]
  if (length(finite_deadlines) > 0L) {
    delay = min(delay, min(finite_deadlines) - now)
  }
  if (!is.finite(delay) || delay < 0) {
    delay = 0
  }
  state$timer = later::later(function() {
    state$timer = NULL
    .batch_flush(app, private, handler_id, force = FALSE)
  }, delay)
  invisible(NULL)
}

.batch_flush = function(app, private, handler_id, force = FALSE, drain = FALSE) {
  handler_id = as.integer(handler_id)
  state = private$batch_states[[as.character(handler_id)]]
  if (is.null(state)) {
    return(invisible(NULL))
  }
  .batch_cancel_timer(state)
  pending = state$pending
  if (length(pending) == 0L) {
    state$window_deadline = Inf
    return(invisible(NULL))
  }
  now = as.numeric(Sys.time())
  expired = vapply(pending, function(it) {
    is.finite(it$deadline) && it$deadline <= now
  }, logical(1))
  if (any(expired)) {
    exp_items = pending[which(expired)]
    pending = pending[!expired]
    for (it in exp_items) {
      if (!isTRUE(it$state$completed)) {
        try(private$timeout_task(it), silent = TRUE)
        private$deliver_batch_item(it)
      }
    }
    if (length(pending) == 0L) {
      state$pending = list()
      state$window_deadline = Inf
      return(invisible(NULL))
    }
  }
  if (!force && !drain && now < state$window_deadline &&
      length(pending) < state$max_size) {
    state$pending = pending
    .batch_schedule_timer(app, private, handler_id, state)
    return(invisible(NULL))
  }
  state$pending = list()
  state$window_deadline = Inf
  .batch_submit(app, private, handler_id, pending)
  invisible(NULL)
}

.batch_flush_all = function(app, private) {
  keys = ls(private$batch_states, all.names = TRUE)
  for (key in keys) {
    state = private$batch_states[[key]]
    if (!is.null(state)) {
      .batch_cancel_timer(state)
      .batch_flush(app, private, key, force = TRUE, drain = TRUE)
    }
  }
  invisible(NULL)
}

.batch_shared_list = function(app, private, items) {
  if (length(app$shared) > 0L) {
    return(private$shared_list)
  }
  if (length(items) > 0L) {
    ctx = items[[1L]]$request$context
    if (exists("shared", envir = ctx, inherits = FALSE)) {
      shared = get("shared", envir = ctx, inherits = FALSE)
      if (is.list(shared)) {
        return(shared)
      }
    }
  }
  list()
}

.batch_submit = function(app, private, handler_id, items) {
  executor = app$executor
  if (identical(executor, "sync")) {
    executor = "mirai"
  }
  adapter = .get_executor_adapter(executor)
  ensured = tryCatch({
    private$ensure_workers(executor)
    TRUE
  }, error = function(e) {
    if (.executor_is_worker_unavailable(executor, e)) {
      .batch_finish_worker_unavailable(app, private, items, e, executor)
    } else {
      .batch_finish_error(app, private, items, e)
    }
    FALSE
  })
  if (!isTRUE(ensured)) {
    return(invisible(NULL))
  }
  generation = if (is.function(adapter$generation)) {
    adapter$generation(private$exec_state)
  } else {
    NULL
  }
  now = as.numeric(Sys.time())
  deadlines = vapply(items, function(it) it$deadline, numeric(1))
  finite = deadlines[is.finite(deadlines)]
  remaining_timeout = if (length(finite) > 0L) {
    max(0, min(finite) - now)
  } else {
    NULL
  }
  cfg = private$route_table$batch[[handler_id]]
  args = list(
    handler = private$route_table$handlers[[handler_id]],
    batch_items = lapply(items, function(it) {
      list(body = it$body_data, content_type = it$content_type)
    }),
    batch_shared = .batch_shared_list(app, private, items),
    batch_content_type = cfg$content_type,
    batch_lazy_decode = !isTRUE(private$route_table$parse_body[[handler_id]]),
    worker_ctx = private$get_worker_ctx()
  )
  task = tryCatch(
    adapter$submit(
      private$exec_state,
      .worker_batch_expr,
      args,
      timeout = remaining_timeout
    ),
    error = function(e) e
  )
  if (inherits(task, "error")) {
    if (isTRUE(adapter$capacity_error(task))) {
      .batch_finish_unavailable(app, private, items)
    } else if (.executor_is_worker_unavailable(executor, task)) {
      .batch_finish_worker_unavailable(app, private, items, task, executor, generation)
    } else {
      .batch_finish_error(app, private, items, task)
    }
    return(invisible(NULL))
  }
  group = new.env(parent = emptyenv())
  group$done = FALSE
  group$timer = NULL
  cancel_group_timer = function() {
    if (is.function(group$timer)) {
      try(group$timer(), silent = TRUE)
      group$timer = NULL
    }
    invisible(NULL)
  }
  on_ok = function(value) {
    if (isTRUE(group$done)) {
      return(invisible(NULL))
    }
    group$done = TRUE
    cancel_group_timer()
    if (.executor_is_worker_unavailable(executor, value)) {
      .batch_finish_worker_unavailable(app, private, items, value, executor, generation)
    } else {
      .batch_handle_result(app, private, items, value)
    }
    invisible(NULL)
  }
  on_err = function(error) {
    if (isTRUE(group$done)) {
      return(invisible(NULL))
    }
    group$done = TRUE
    cancel_group_timer()
    if (.is_timeout_error(error)) {
      .batch_finish_timeout(app, private, items)
    } else if (.executor_is_worker_unavailable(executor, error)) {
      .batch_finish_worker_unavailable(app, private, items, error, executor, generation)
    } else {
      .batch_finish_error(app, private, items, error)
    }
    invisible(NULL)
  }
  reg_error = NULL
  ok = tryCatch({
    .when_task_done(
      task,
      executor,
      on_fulfilled = on_ok,
      on_rejected = on_err
    )
    TRUE
  }, error = function(e) {
    reg_error <<- e
    FALSE
  })
  if (!ok) {
    group$done = TRUE
    .batch_finish_error(app, private, items, reg_error)
    return(invisible(NULL))
  }
  if (!isTRUE(group$done) && !is.null(remaining_timeout)) {
    cancel = later::later(function() {
      if (isTRUE(group$done)) {
        return(invisible(NULL))
      }
      group$done = TRUE
      group$timer = NULL
      if (isTRUE(.executor_capabilities(executor)$cancel)) {
        try(.executor_cancel(executor, task), silent = TRUE)
      }
      .batch_finish_timeout(app, private, items)
      invisible(NULL)
    }, remaining_timeout)
    if (isTRUE(group$done)) {
      try(cancel(), silent = TRUE)
    } else {
      group$timer = cancel
    }
  }
  invisible(NULL)
}

.batch_handle_result = function(app, private, items, value) {
  k = length(items)
  if (inherits(value, "CiroBatchGlobalResponse")) {
    data = value$global_response
    for (it in items) {
      if (!isTRUE(it$state$completed)) {
        .batch_finish_item_data(app, private, it, data)
      }
    }
    return(invisible(NULL))
  }
  if (inherits(value, "CiroDaemonError") ||
      inherits(value, "CiroBatchSizeError")) {
    .batch_finish_error(app, private, items, value)
    return(invisible(NULL))
  }
  if (inherits(value, "errorValue") && length(value) == 1L &&
      !is.na(as.integer(value)) && as.integer(value) == 5L) {
    .batch_finish_timeout(app, private, items)
    return(invisible(NULL))
  }
  if (inherits(value, "error") || inherits(value, "condition")) {
    .batch_finish_error(app, private, items, value)
    return(invisible(NULL))
  }
  if (!is.list(value) || length(value) != k) {
    .batch_finish_error(
      app, private, items,
      simpleError(sprintf(
        "batch handler returned %d results for %d requests",
        length(value), k
      ))
    )
    return(invisible(NULL))
  }
  for (i in seq_len(k)) {
    it = items[[i]]
    if (isTRUE(it$state$completed)) {
      next
    }
    spec = value[[i]]
    if (!is.list(spec) || is.null(spec$kind)) {
      .batch_finish_item_error(app, private, it, list(
        message = "invalid batch result element"
      ))
    } else if (identical(spec$kind, "value")) {
      data = it$res_data
      data$body = spec$value
      .batch_finish_item_data(app, private, it, data)
    } else if (identical(spec$kind, "response")) {
      .batch_finish_item_data(app, private, it, spec$data)
    } else if (identical(spec$kind, "error")) {
      .batch_finish_item_error(app, private, it, spec)
    } else {
      .batch_finish_item_error(app, private, it, list(
        message = paste0("unknown batch result kind: ", spec$kind)
      ))
    }
  }
  invisible(NULL)
}

.batch_finish_item_data = function(app, private, item, data) {
  if (isTRUE(item$state$completed)) {
    return(invisible(NULL))
  }
  response = tryCatch(
    private$acquire_pooled_response(data),
    error = function(e) e
  )
  if (inherits(response, "error")) {
    response = private$task_error_to_response(response, item$request)
  }
  .batch_finish_response(app, private, item, response)
  invisible(NULL)
}

.batch_finish_item_error = function(app, private, item, spec) {
  if (isTRUE(item$state$completed)) {
    return(invisible(NULL))
  }
  msg = if (!is.null(spec$message)) spec$message else "batch item error"
  response = private$task_error_to_response(simpleError(msg), item$request)
  .batch_finish_response(app, private, item, response)
  invisible(NULL)
}

.batch_finish_response = function(app, private, item, response) {
  state = item$state
  if (isTRUE(state$completed)) {
    return(invisible(NULL))
  }
  state$completed = TRUE
  tryCatch(
    private$run_response_phase(item$request, response, item$mw_called),
    error = function(e) {
      tryCatch(private$apply_error(e, item$request, response), silent = TRUE)
      tryCatch(
        private$run_response_phase(item$request, response, item$mw_called),
        silent = TRUE
      )
    }
  )
  response = private$apply_request_id(item$request, response)
  state$final_response = response
  private$deliver_batch_item(item)
  private$release_task_request(item$request, state)
  private$metrics_exit()
  invisible(NULL)
}

.batch_finish_timeout = function(app, private, items) {
  for (it in items) {
    if (isTRUE(it$state$completed)) {
      next
    }
    try(private$timeout_task(it), silent = TRUE)
    private$deliver_batch_item(it)
  }
  invisible(NULL)
}

.batch_finish_worker_unavailable = function(app, private, items, error,
                                             executor, generation = NULL) {
  msg = .executor_error_message(error)
  app$logger$warn("", context = list(
    request_id = if (length(items) > 0L) items[[1L]]$request$id else NULL,
    message = paste("batch worker unavailable:", msg)
  ))
  private$rehydrate_executor(executor, generation)
  for (it in items) {
    if (isTRUE(it$state$completed)) {
      next
    }
    response = private$worker_unavailable_response(it$request)
    .batch_finish_response(app, private, it, response)
  }
  invisible(NULL)
}

.batch_finish_error = function(app, private, items, error) {
  msg = if (inherits(error, "CiroDaemonError") ||
             inherits(error, "CiroBatchSizeError")) {
    error$message
  } else if (inherits(error, "condition")) {
    conditionMessage(error)
  } else {
    paste(as.character(error), collapse = " ")
  }
  try(app$logger$error("", context = list(
    request_id = if (length(items) > 0L) items[[1L]]$request$id else NULL,
    message = msg
  )), silent = TRUE)
  for (it in items) {
    if (isTRUE(it$state$completed)) {
      next
    }
    response = private$task_error_to_response(
      app$HTTPError$internal_server_error(), it$request
    )
    .batch_finish_response(app, private, it, response)
  }
  invisible(NULL)
}

.batch_finish_unavailable = function(app, private, items) {
  for (it in items) {
    if (isTRUE(it$state$completed)) {
      next
    }
    private$metrics_env$rejected_503 = private$metrics_env$rejected_503 + 1L
    response = private$task_error_to_response(
      app$HTTPError$service_unavailable(), it$request
    )
    response$headers[["Retry-After"]] = "1"
    .batch_finish_response(app, private, it, response)
  }
  invisible(NULL)
}
