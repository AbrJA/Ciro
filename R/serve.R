#' @title Worker entry point for multi-process serving
#'
#' @description
#' Internal function executed by each worker process started by [serve()] or
#' [serve_background()]. Reads a serialized specification, registers its PID
#' and starts the backend. Not intended to
#' be called directly.
#' @param spec_file Path to the worker specification RDS file.
#' @keywords internal
serve_worker = function(spec_file) {
  if (!"package:Ciro" %in% search()) {
    suppressPackageStartupMessages(library(Ciro))
  }
  spec = readRDS(spec_file)
  if (!is.null(spec$pid_file)) {
    writeLines(as.character(Sys.getpid()), spec$pid_file)
  }
  app = if (!is.null(spec$app_file)) readRDS(spec$app_file) else spec$app
  on.exit({
    try(app$stop_workers(), silent = TRUE)
    try(app$.__enclos_env__$private$shutdown_worker_context(), silent = TRUE)
  }, add = TRUE)
  if (!is.null(spec$log_level)) {
    try(app$logger$set_log_level(spec$log_level), silent = TRUE)
  }
  if (!is.null(spec$bus_url)) {
    bus_sub = .start_worker_bus(app, spec$bus_url)
    on.exit(if (!is.null(bus_sub)) try(close(bus_sub), silent = TRUE), add = TRUE)
  }
  if (!is.null(spec$metrics_url)) {
    metrics_sock = .start_worker_metrics(app, spec$metrics_url, spec$port)
    on.exit(if (!is.null(metrics_sock)) try(close(metrics_sock), silent = TRUE), add = TRUE)
  }
  backend = spec$backend
  args = c(
    list(app = app, port = spec$port, host = spec$host),
    spec$extra
  )
  args$app = app
  args$port = spec$port
  args$host = spec$host
  if (!is.null(spec$n_workers)) {
    args$n_workers = spec$n_workers
  }
  if (!is.null(spec$shutdown_timeout)) {
    args$shutdown_timeout = spec$shutdown_timeout
  }
  if (!is.null(spec$ready_file)) {
    args$ready_file = spec$ready_file
  }
  do.call(backend$start, args)
}

# Subscribes a worker process to the serve() parent pub/sub bus. Messages
# with class CiroSharedUpdate update app$shared; other messages invoke the
# callbacks registered with Application$on_message(). Uses a recursive
# recv_aio promise resolved by the server's event loop (later).
.start_worker_bus = function(app, bus_url) {
  sub = tryCatch(nanonext::socket("sub", dial = bus_url), error = function(e) NULL)
  if (is.null(sub)) {
    return(NULL)
  }
  tryCatch(nanonext::subscribe(sub, ""), error = function(e) NULL)
  app_priv = app$.__enclos_env__$private
  app_priv$bus_socket = sub
  arm = function() {
    aio = tryCatch(nanonext::recv_aio(sub), error = function(e) NULL)
    if (is.null(aio)) {
      return(invisible(NULL))
    }
    promises::then(
      promises::as.promise(aio),
      onFulfilled = function(value) {
        try(app_priv$handle_bus_message(value), silent = TRUE)
        arm()
        invisible(NULL)
      },
      onRejected = function(error) {
        arm()
        invisible(NULL)
      }
    )
    invisible(NULL)
  }
  arm()
  return(sub)
}

# Exposes the worker's metrics over a dedicated REQ/REP IPC socket queried by
# CiroServe$metrics() in the parent process (no nginx involvement).
.start_worker_metrics = function(app, metrics_url, worker_port) {
  rep = tryCatch(nanonext::socket("rep", listen = metrics_url), error = function(e) NULL)
  if (is.null(rep)) {
    return(NULL)
  }
  arm = function() {
    aio = tryCatch(nanonext::recv_aio(rep), error = function(e) NULL)
    if (is.null(aio)) {
      return(invisible(NULL))
    }
    promises::then(
      promises::as.promise(aio),
      onFulfilled = function(value) {
        try(
          nanonext::send(
            rep,
            list(port = worker_port, pid = Sys.getpid(), metrics = app$metrics())
          ),
          silent = TRUE
        )
        arm()
        invisible(NULL)
      },
      onRejected = function(error) {
        arm()
        invisible(NULL)
      }
    )
    invisible(NULL)
  }
  arm()
  rep
}

.query_worker_metrics = function(url, timeout_ms) {
  sock = nanonext::socket("req", dial = url)
  on.exit(try(close(sock), silent = TRUE), add = TRUE)
  nanonext::send(sock, "metrics", block = timeout_ms)
  nanonext::recv(sock, block = timeout_ms)
}

# Quotes a value as an nginx string token.
.nginx_quote = function(x) {
  if (any(grepl("[\r\n]", x)) ||
      any(charToRaw(paste(x, collapse = "")) == as.raw(0))) {
    stop("invalid control character in nginx configuration value", call. = FALSE)
  }
  x = gsub("\\", "\\\\", x, fixed = TRUE)
  x = gsub('"', '\\"', x, fixed = TRUE)
  paste0('"', x, '"')
}

.nginx_location_token = function(path) {
  if (!is.character(path) || length(path) != 1L || !startsWith(path, "/")) {
    stop("invalid nginx location path", call. = FALSE)
  }
  if (grepl("[\r\n]", path) || any(charToRaw(path) == as.raw(0))) {
    stop("invalid control character in nginx location path", call. = FALSE)
  }
  if (grepl("^[A-Za-z0-9._~/%:@!$&'()*+,=-]+$", path, useBytes = TRUE)) {
    return(path)
  }
  .nginx_quote(path)
}

# Builds the nginx configuration for serve(). Synchronous (and hybrid sync
# default) traffic uses an upstream keepalive pool; routes that need nanonext's
# streaming handler (globally or listed in stream_locations) get dedicated
# HTTP/1.0 + Connection: close locations without proxy buffering.
build_nginx_config = function(config_dir, host, port, worker_ports,
                              global_stream = FALSE, stream_locations = list(),
                              shutdown_timeout = 30, builtin_health = FALSE,
                              rate_limit = NULL) {
  rate_http = character(0)
  rate_server = character(0)
  if (!is.null(rate_limit)) {
    checkmate::assert_list(rate_limit, names = "named")
    unknown = setdiff(names(rate_limit), c("rate", "burst", "nodelay", "zone_size"))
    if (length(unknown) > 0L) {
      stop("unknown rate_limit argument(s): ", paste(unknown, collapse = ", "),
           call. = FALSE)
    }
    rate = rate_limit$rate %||% "10r/s"
    checkmate::assert_string(rate, pattern = "^[0-9]+r/[sm]$")
    burst = rate_limit$burst %||% 20L
    burst = checkmate::assert_int(burst, lower = 0L)
    nodelay = rate_limit$nodelay %||% TRUE
    checkmate::assert_flag(nodelay)
    zone_size = rate_limit$zone_size %||% "10m"
    checkmate::assert_string(zone_size, pattern = "^[0-9]+[kKmMgG]?$")
    zone_name = "ciro_limit"
    rate_http = c(
      sprintf("  limit_req_zone $binary_remote_addr zone=%s:%s rate=%s;",
              zone_name, zone_size, rate),
      "  limit_req_status 429;"
    )
    rate_server = paste0(
      "    limit_req zone=", zone_name, " burst=", burst,
      if (isTRUE(nodelay)) " nodelay" else "", ";"
    )
    rate_server = c(rate_server, paste0(
      "    limit_req_status 429;"
    ))
  }
  health_lines = if (isTRUE(builtin_health)) {
    c(
      "    location = /health {",
      "      access_log off;",
      "      default_type text/plain;",
      "      return 200 \"ok\\n\";",
      "    }"
    )
  } else {
    character(0)
  }
  if (isTRUE(global_stream)) {
    upstream = paste(
      c("upstream ciro_backend {", "  least_conn;",
        sprintf("  server 127.0.0.1:%d max_fails=0;", worker_ports),
        "}"),
      collapse = "\n"
    )
    http_opts = c(
      "  proxy_set_header Host $host;",
      "  proxy_buffering off;",
      "  proxy_request_buffering off;",
      "  proxy_read_timeout 3600s;",
      "  proxy_send_timeout 3600s;",
      "  proxy_connect_timeout 5s;"
    )
    location_lines = c(
      health_lines,
      "    location / {",
      "      proxy_pass http://ciro_backend;",
      "      proxy_http_version 1.0;",
      "      proxy_set_header Connection close;",
      "    }"
    )
  } else {
    upstream = paste(
      c("upstream ciro_backend {", "  least_conn;",
        sprintf("  server 127.0.0.1:%d max_fails=0;", worker_ports),
        "  keepalive 256;", "}"),
      collapse = "\n"
    )
    http_opts = c(
      "  proxy_http_version 1.1;",
      "  proxy_set_header Connection \"\";",
      "  proxy_set_header Host $host;",
      "  proxy_socket_keepalive on;"
    )
    location_lines = character(0)
    for (spec in stream_locations) {
      location_lines = c(
        location_lines,
        if (isTRUE(spec$prefix)) {
          paste0("    location ", .nginx_location_token(spec$path), " {")
        } else {
          paste0("    location = ", .nginx_location_token(spec$path), " {")
        },
        "      proxy_pass http://ciro_backend;",
        "      proxy_http_version 1.0;",
        "      proxy_set_header Host $host;",
        "      proxy_set_header Connection close;",
        "      proxy_buffering off;",
        "      proxy_request_buffering off;",
        "      proxy_read_timeout 3600s;",
        "      proxy_send_timeout 3600s;",
        "      proxy_connect_timeout 5s;",
        "    }"
      )
    }
    location_lines = c(
      health_lines,
      location_lines,
      "    location / {",
      "      proxy_pass http://ciro_backend;",
      "    }"
    )
  }
  listen_host = host
  if (grepl(":", host, fixed = TRUE) && !startsWith(host, "[")) {
    listen_host = paste0("[", host, "]")
  }
  c(
    "worker_processes auto;",
    sprintf("worker_shutdown_timeout %dms;", as.integer(round(shutdown_timeout * 1000))),
    sprintf("error_log %s;", .nginx_quote(file.path(config_dir, "nginx-error.log"))),
    sprintf("pid %s;", .nginx_quote(file.path(config_dir, "nginx.pid"))),
    "events { worker_connections 8192; multi_accept on; }",
    "http {",
    "  access_log off;",
    "  keepalive_timeout 65;",
    "  keepalive_requests 100000;",
    sprintf("  client_body_temp_path %s;",
            .nginx_quote(file.path(config_dir, "client_body"))),
    rate_http,
    http_opts,
    paste0("  ", gsub("\n", "\n  ", upstream)),
    "  server {",
    sprintf("    listen %s:%d;", listen_host, port),
    "    client_max_body_size 1m;",
    rate_server,
    location_lines,
    "  }",
    "}"
  )
}

# Adds a built-in GET route only when the application does not already match
# that path (so users can override /health or /ready with their own handlers).
.serve_add_builtin_route = function(app, path, body) {
  app_priv = app$.__enclos_env__$private
  router = app_priv$routes[["GET"]]
  exists = !is.null(router) && router$size() > 0L && !is.null(router$match_path(path))
  if (exists) {
    return(FALSE)
  }
  app$add_get(path, function(.req, .res) {
    .res$text(body)
  }, async = FALSE, add_head = TRUE)
  TRUE
}

# Internal startup shared by serve() and serve_background().
.serve_start = function(app, port = 8080L, workers = 2L, n_workers = NULL,
                        host = "0.0.0.0",
                        config_dir = file.path(tempdir(), "ciro-serve"),
                        nginx = NULL, startup_timeout = 30,
                        shutdown_timeout = 30, log_level = "info",
                        tls = NULL, backend = BackendNanonext$new(),
                        rate_limit = NULL, ...) {
  checkmate::assert_r6(app, classes = "Application")
  port = checkmate::assert_int(port, lower = 1L, upper = 65535L)
  workers = checkmate::assert_int(workers, lower = 1L)
  n_workers = checkmate::assert_int(n_workers, lower = 1L, null.ok = TRUE)
  checkmate::assert_string(host, min.chars = 1L,
                           pattern = "^[A-Za-z0-9._:%-]+$")
  checkmate::assert_string(config_dir, min.chars = 1L)
  if (grepl("[\r\n;{}]", config_dir) ||
      any(charToRaw(config_dir) == as.raw(0))) {
    stop("invalid characters in 'config_dir'", call. = FALSE)
  }
  if (port + workers > 65535L) {
    stop("port + workers exceeds the maximum TCP port 65535", call. = FALSE)
  }
  checkmate::assert_flag(nginx, null.ok = TRUE)
  checkmate::assert_number(startup_timeout, lower = 1)
  checkmate::assert_number(shutdown_timeout, lower = 0, finite = TRUE)
  checkmate::assert_string(log_level)
  checkmate::assert_r6(backend, classes = "BackendNanonext")

  if (!is.null(tls)) {
    if (isTRUE(nginx)) {
      stop("'tls' is applied directly to worker listeners; use nginx = FALSE (workers serve HTTPS on their own ports) or terminate TLS in nginx", call. = FALSE)
    }
    nginx = FALSE
  }
  if (is.null(nginx)) {
    nginx = nzchar(Sys.which("nginx"))
  }
  if (isTRUE(nginx) && !nzchar(Sys.which("nginx"))) {
    warning("nginx executable not found - only the configuration file will be generated")
    nginx = FALSE
  }

  health_added = .serve_add_builtin_route(app, "/health", "ok")
  .serve_add_builtin_route(app, "/ready", "ready")

  dir.create(config_dir, recursive = TRUE, showWarnings = FALSE)
  config_dir = normalizePath(config_dir, winslash = "/", mustWork = FALSE)
  if (.Platform$OS.type != "windows") {
    try(Sys.chmod(config_dir, mode = "0700"), silent = TRUE)
  }
  app_file = file.path(config_dir, "app.rds")
  saveRDS(app, app_file)
  if (.Platform$OS.type != "windows") {
    try(Sys.chmod(app_file, mode = "0600"), silent = TRUE)
  }

  worker_ports = port + seq_len(workers)
  worker_script = file.path(config_dir, "worker.R")
  writeLines("Ciro:::serve_worker(commandArgs(trailingOnly = TRUE)[1L])", worker_script)

  # Parent -> workers pub/sub bus (IPC) for hot shared-state updates and
  # custom messages (Application$on_message / CiroServe$broadcast).
  bus_url = paste0("ipc://", .ipc_tempfile("ciro-bus-"))
  bus_sock = tryCatch(nanonext::socket("pub", listen = bus_url), error = function(e) NULL)
  if (is.null(bus_sock)) {
    bus_url = NULL
  }
  metrics_urls = vapply(
    seq_len(workers),
    function(i) paste0("ipc://", .ipc_tempfile(sprintf("ciro-metrics-%d-", i))),
    character(1)
  )
  cleanup_bus = function() {
    if (!is.null(bus_sock)) {
      try(close(bus_sock), silent = TRUE)
    }
    if (!is.null(bus_url)) {
      unlink(sub("^ipc://", "", bus_url))
    }
    for (u in metrics_urls) {
      unlink(sub("^ipc://", "", u))
    }
    invisible(NULL)
  }

  extra = list(...)
  if (!is.null(tls)) extra$tls = tls
  spec_files = file.path(config_dir, sprintf("worker-%d.rds", seq_len(workers)))
  pid_files = file.path(config_dir, sprintf("worker-%d.pid", worker_ports))
  ready_files = file.path(config_dir, sprintf("worker-%d.ready", worker_ports))
  log_files = file.path(config_dir, sprintf("worker-%d.log", seq_len(workers)))
  unlink(pid_files)
  unlink(ready_files)

  spawn_worker = function(i) {
    unlink(pid_files[i])
    unlink(ready_files[i])
    spec = list(
      app_file = app_file,
      port = worker_ports[i],
      host = "127.0.0.1",
      n_workers = n_workers,
      log_level = log_level,
      backend = backend,
      extra = extra,
      bus_url = bus_url,
      metrics_url = metrics_urls[[i]],
      shutdown_timeout = shutdown_timeout,
      pid_file = pid_files[i],
      ready_file = ready_files[i]
    )
    saveRDS(spec, spec_files[i])
    system2(
      file.path(R.home("bin"), "Rscript"),
      args = c(shQuote(worker_script), shQuote(spec_files[i])),
      stdout = log_files[i],
      stderr = paste0(log_files[i], ".err"),
      wait = FALSE
    )
  }

  for (i in seq_len(workers)) {
    spawn_worker(i)
  }

  read_pid = function(i) {
    suppressWarnings(as.integer(tryCatch({
      readLines(pid_files[i], warn = FALSE)[1L]
    }, error = function(e) NA_character_)))
  }
  worker_alive = function(pid) {
    !is.na(pid) && isTRUE(suppressWarnings(tools::pskill(pid, 0L)))
  }
  wait_worker_ready = function(i, timeout = startup_timeout) {
    deadline = Sys.time() + timeout
    repeat {
      pid = read_pid(i)
      if (file.exists(ready_files[i]) && worker_alive(pid)) {
        return(pid)
      }
      if (Sys.time() >= deadline) {
        return(NA_integer_)
      }
      Sys.sleep(0.05)
    }
  }
  pids = vapply(seq_len(workers),
                function(i) wait_worker_ready(i, startup_timeout),
                integer(1))
  if (anyNA(pids)) {
    for (i in seq_len(workers)) {
      pid = read_pid(i)
      if (worker_alive(pid)) try(tools::pskill(pid, 15L), silent = TRUE)
    }
    cleanup_bus()
    stop("Workers failed to start. Check the logs in ", config_dir, call. = FALSE)
  }

  # Hybrid transport: routes that need nanonext's streaming handler
  # (asynchronous handlers / streaming routes) get dedicated nginx locations
  # using HTTP/1.0 + Connection: close; synchronous traffic keeps the
  # HTTP/1.1 keepalive upstream pool. Applications with a catch-all streaming
  # route (or legacy serialized apps) keep the whole-streaming configuration.
  route_specs = .route_transport_specs(
    app$.__enclos_env__$private$stream_routes,
    ignore_method = TRUE
  )
  if (is.null(route_specs)) {
    global_stream = isTRUE(app$async_enabled) || isTRUE(app$stream_enabled)
    stream_locations = list()
  } else {
    global_stream = isTRUE(route_specs$global)
    stream_locations = route_specs$specs
  }
  nginx_conf = file.path(config_dir, "nginx.conf")
  writeLines(
    build_nginx_config(
      config_dir = config_dir,
      host = host,
      port = port,
      worker_ports = worker_ports,
      global_stream = global_stream,
      stream_locations = stream_locations,
      shutdown_timeout = shutdown_timeout,
      builtin_health = health_added,
      rate_limit = rate_limit
    ),
    nginx_conf
  )

  nginx_pid = NULL
  nginx_started = FALSE
  nginx_log = file.path(config_dir, "nginx-start.log")
  replay_shared = function(shared_env) {
    if (is.null(bus_sock) || is.null(shared_env)) {
      return(invisible(NULL))
    }
    keys = ls(shared_env, all.names = TRUE)
    for (key in keys) {
      value = get(key, envir = shared_env, inherits = FALSE)
      try(nanonext::send(
        bus_sock,
        structure(list(name = key, value = value), class = "CiroSharedUpdate")
      ), silent = TRUE)
    }
    invisible(NULL)
  }
  rollback_startup = function() {
    if (isTRUE(nginx_started) && !is.null(nginx_pid) && !is.na(nginx_pid)) {
      try(tools::pskill(nginx_pid, 15L), silent = TRUE)
    }
    for (i in seq_len(workers)) {
      pid = read_pid(i)
      if (worker_alive(pid)) try(tools::pskill(pid, 15L), silent = TRUE)
    }
    cleanup_bus()
    invisible(NULL)
  }
  started_ok = tryCatch({
    nginx_pid = NULL
    if (isTRUE(nginx)) {
      test_args = c("-t", "-c", shQuote(nginx_conf), "-p", shQuote(config_dir))
      test_status = tryCatch(
        system2("nginx", test_args, stdout = nginx_log, stderr = nginx_log),
        error = function(e) 1L
      )
      if (!identical(as.integer(test_status), 0L)) {
        stop("generated nginx configuration is invalid; see ", nginx_log, call. = FALSE)
      }
      start_status = tryCatch(
        system2("nginx", c("-c", shQuote(nginx_conf), "-p", shQuote(config_dir)),
                stdout = nginx_log, stderr = nginx_log),
        error = function(e) 1L
      )
      if (!identical(as.integer(start_status), 0L)) {
        stop("nginx failed to start; see ", nginx_log, call. = FALSE)
      }
      nginx_started = TRUE
      pid_file = file.path(config_dir, "nginx.pid")
      deadline = Sys.time() + min(startup_timeout, 10)
      repeat {
        if (file.exists(pid_file)) {
          nginx_pid = suppressWarnings(as.integer(
            tryCatch(readLines(pid_file, warn = FALSE)[1L],
                     error = function(e) NA_character_)
          ))
        } else {
          nginx_pid = NA_integer_
        }
        if (worker_alive(nginx_pid) || Sys.time() >= deadline) break
        Sys.sleep(0.05)
      }
      if (!worker_alive(nginx_pid)) {
        stop("nginx failed to start; see ", nginx_log, call. = FALSE)
      }
    } else {
      message(
        "nginx not available. Workers are listening on: ",
        paste(worker_ports, collapse = ", "), "\n",
        "Generated proxy configuration: ", nginx_conf, "\n",
        "Start it with: nginx -c ", shQuote(nginx_conf), " -p ", shQuote(config_dir)
      )
    }
    handle = CiroServe$new(pids = pids, ports = worker_ports, nginx_pid = nginx_pid,
                           config = nginx_conf, dir = config_dir,
                           public_port = port, bus = bus_sock, bus_url = bus_url,
                           metrics_urls = metrics_urls,
                           control = list(
                             spawn_worker = spawn_worker,
                             read_pid = read_pid,
                             wait_worker_ready = wait_worker_ready,
                             replay_shared = replay_shared,
                             pid_files = pid_files,
                             ready_files = ready_files,
                             startup_timeout = startup_timeout,
                             shutdown_timeout = shutdown_timeout
                           ))
    list(
      handle = handle,
      spawn_worker = spawn_worker,
      read_pid = read_pid,
      pid_files = pid_files,
      worker_ports = worker_ports,
      startup_timeout = startup_timeout
    )
  }, error = function(e) {
    rollback_startup()
    stop(e)
  })
  started_ok
}

#' @title Serve an Application from multiple worker processes
#'
#' @description
#' Starts `workers` independent R processes, each running a copy of the
#' application, and (when `nginx` is available) an nginx reverse proxy in
#' front of them on a single public port. This is the R equivalent of
#' `gunicorn -w N` / `uvicorn --workers N`: unlike the in-process
#' `mirai`/`mizu` executors (which parallelise handler execution only), each
#' worker process owns its own HTTP server, so request parsing, routing and
#' response writing run in parallel across CPU cores.
#'
#' `serve()` blocks until the server stops, supervises the workers (restarting
#' crashed ones when `supervise = TRUE`) and handles `SIGTERM`/`SIGINT` with a
#' graceful drain. Use [serve_background()] to start the same server and get a
#' `CiroServe` handle immediately (for tests, orchestration, metrics and hot
#' reload).
#'
#' If the application does not already define them, `serve()` and
#' `serve_background()` register lightweight `GET /health` (liveness, `"ok"`)
#' and `GET /ready` (readiness, `"ready"`; returns `503` while draining) routes.
#' When nginx is used and `/health` was added automatically, nginx answers
#' `/health` directly so liveness stays independent from worker drain.
#'
#' The application is serialized to disk and loaded by each worker, so any
#' objects referenced by the handlers must be serializable. Objects
#' registered with `Application$share()` (mori shared memory) stay attached
#' to the `serve()` process: keep it alive while the workers run.
#'
#' The generated nginx configuration is adapted to the application: pure
#' synchronous applications keep HTTP/1.1 connections alive and nginx pools
#' them; routes that need nanonext's streaming handler (asynchronous, deferred
#' and streaming routes, chunked responses that hijack the connection) get
#' dedicated locations using HTTP/1.0 with `Connection: close` and without
#' proxy buffering, while the rest of a hybrid application keeps the
#' keepalive upstream pool. Only a catch-all streaming route (for example a
#' template whose static prefix is `/`) switches nginx to streaming mode for
#' the whole application.
#'
#' @param app [Application] object.
#' @param port Public port. With nginx, the proxy listens here and workers
#'   are bound to `port + 1`, `port + 2`, ...
#' @param workers Number of worker processes (typically one per CPU core).
#' @param n_workers Number of async executors (`mirai` daemons or `mizu`
#'   pool) started inside each worker process. `NULL` (default) keeps the
#'   application configuration (`Application$new(n_workers = ...)`). Ignored
#'   when the application has no asynchronous routes.
#' @param host Host the nginx proxy binds to (workers always bind to
#'   `127.0.0.1`).
#' @param config_dir Directory where the application RDS, worker specs,
#'   logs and the generated `nginx.conf` are written. Defaults to a
#'   subdirectory of the session temporary directory.
#' @param nginx Logical: use nginx in front of the workers. `NULL` (default)
#'   enables it when an `nginx` executable is found on the PATH; when
#'   disabled (or unavailable) each worker listens on its own port and the
#'   proxy configuration is only generated for manual use.
#' @param startup_timeout Seconds to wait for the workers to become ready.
#' @param shutdown_timeout Seconds workers wait for in-flight asynchronous or
#'   deferred requests to finish when the server receives `SIGTERM`/`SIGINT`
#'   (graceful drain). New requests during the drain receive `503 Service
#'   Unavailable`; nginx is asked to quit gracefully first when used. Default
#'   `30`.
#' @param log_level Log level passed to each worker application.
#' @param tls Optional TLS configuration forwarded to each worker (path to a
#'   combined PEM file, `c(cert, key)`, `list(cert = , key = )`, or a
#'   `nanonext::tls_config()` object). Direct TLS requires `nginx = FALSE`;
#'   workers then serve HTTPS on their assigned ports (`port + seq_len(workers)`).
#'   When using nginx, terminate TLS at nginx (for single-process HTTPS use
#'   `Application$run(tls = ...)`).
#' @param backend [BackendNanonext] object used to run each worker (its class and
#'   configuration are serialized to the workers). Defaults to
#'   [BackendNanonext].
#' @param supervise Periodically check that the workers are alive and restart
#'   the ones that died.
#' @param rate_limit Optional nginx rate limiting configuration:
#'   `list(rate = "10r/s", burst = 20L, nodelay = TRUE, zone_size = "10m")`.
#'   Generates `limit_req_zone`/`limit_req` rules keyed by client address with
#'   `429` responses, providing a shared limit across all workers.
#' @param ... Additional arguments passed to the backend `start()` method
#'   inside each worker.
#' @return Invisibly returns the stopped `CiroServe` handle when the server
#'   exits. Use [serve_background()] to obtain a live handle.
#' @export
#' @seealso [serve_background()], [Application]`$run()`
#'
serve = function(app, port = 8080L, workers = 2L, n_workers = NULL,
                 host = "0.0.0.0", config_dir = file.path(tempdir(), "ciro-serve"),
                 nginx = NULL, startup_timeout = 30,
                 shutdown_timeout = 30, log_level = "info",
                 tls = NULL, backend = BackendNanonext$new(), supervise = TRUE,
                 rate_limit = NULL, ...) {
  checkmate::assert_flag(supervise)
  started = .serve_start(
    app = app, port = port, workers = workers, n_workers = n_workers,
    host = host, config_dir = config_dir, nginx = nginx,
    startup_timeout = startup_timeout, shutdown_timeout = shutdown_timeout,
    log_level = log_level, tls = tls, backend = backend,
    rate_limit = rate_limit, ...
  )
  handle = started$handle
  spawn_worker = started$spawn_worker
  read_pid = started$read_pid
  pid_files = started$pid_files
  worker_ports = started$worker_ports
  startup_timeout = started$startup_timeout

  on.exit(handle$stop(), add = TRUE)
  cpp_install_shutdown_handler()
  on.exit(try(cpp_uninstall_shutdown_handler(), silent = TRUE), add = TRUE)
  next_supervise = Sys.time()
  repeat {
    Sys.sleep(0.2)
    if (cpp_shutdown_requested()) {
      # graceful shutdown: nginx stops accepting new clients first (SIGQUIT),
      # workers drain in-flight async/deferred requests on SIGTERM.
      handle$stop(timeout = shutdown_timeout + 2)
      return(invisible(handle))
    }
    if (isTRUE(supervise) && Sys.time() >= next_supervise) {
      next_supervise = Sys.time() + 2
      for (i in seq_len(workers)) {
        pid = read_pid(i)
        alive = !is.na(pid) && isTRUE(suppressWarnings(tools::pskill(pid, 0L)))
        if (!alive) {
          message(sprintf("worker %d (port %d) is not running - restarting",
                          i, worker_ports[i]))
          spawn_worker(i)
          new_pid = handle$control$wait_worker_ready(
            i, min(startup_timeout, 15)
          )
          if (!is.na(new_pid)) {
            handle$pids[i] = new_pid
            try(handle$control$replay_shared(handle$shared), silent = TRUE)
          } else {
            handle$pids[i] = NA_integer_
            message(sprintf("worker %d failed to become ready", i))
          }
        }
      }
    }
  }
}

#' @title Start a multi-process Ciro server in the background
#'
#' @description
#' Starts the same worker processes and optional nginx proxy as [serve()], but
#' returns immediately with a live `CiroServe` handle (`$pids`, `$stop()`,
#' `$metrics()`, `$broadcast()`, `$update_shared()`). Intended for tests,
#' programmatic orchestration, metrics collection and hot reload from the same
#' R process.
#'
#' The parent R process must stay alive while the server runs: it holds the
#' worker message bus and shared memory references. Background handles do not
#' automatically supervise or rolling-restart workers; use blocking [serve()]
#' in production or an external process supervisor. For explicit worker
#' replacement use `handle$reload()` (restarts workers one by one).
#'
#' Like [serve()], this adds `/health` and `/ready` routes if the application
#' does not define them (see [serve()]).
#'
#' @inheritParams serve
#' @return A `CiroServe` handle.
#' @export
#' @seealso [serve()], [CiroServe]
#'
serve_background = function(app, port = 8080L, workers = 2L, n_workers = NULL,
                            host = "0.0.0.0",
                            config_dir = file.path(tempdir(), "ciro-serve"),
                            nginx = NULL, startup_timeout = 30,
                            shutdown_timeout = 30, log_level = "info",
                            tls = NULL, backend = BackendNanonext$new(),
                            rate_limit = NULL, ...) {
  started = .serve_start(
    app = app, port = port, workers = workers, n_workers = n_workers,
    host = host, config_dir = config_dir, nginx = nginx,
    startup_timeout = startup_timeout, shutdown_timeout = shutdown_timeout,
    log_level = log_level, tls = tls, backend = backend,
    rate_limit = rate_limit, ...
  )
  started$handle
}

#' @title Handle for a multi-process Ciro server
#'
#' @description
#' Created by [serve_background()]. Holds the process ids of the workers and
#' the nginx proxy, and provides `$stop()`, `$metrics()`, `$broadcast()` and
#' `$update_shared()`.
#' @export
#'
CiroServe = R6::R6Class(
  classname = "CiroServe",
  public = list(
    #' @field pids Worker process ids.
    pids = NULL,
    #' @field ports Worker ports.
    ports = NULL,
    #' @field nginx_pid nginx process id (NULL when unused).
    nginx_pid = NULL,
    #' @field config Path to the generated nginx configuration.
    config = NULL,
    #' @field dir Directory with the generated files.
    dir = NULL,
    #' @field public_port Public port.
    public_port = NULL,
    #' @field bus Publisher socket for the worker message bus (internal).
    bus = NULL,
    #' @field bus_url Parent-to-workers message bus URL (if available).
    bus_url = NULL,
    #' @field metrics_urls Per-worker metrics IPC endpoints (internal).
    metrics_urls = NULL,
    #' @field control Internal worker control closures used by `$reload()`.
    control = NULL,
    #' @field shared Environment retaining shared objects sent to workers.
    shared = NULL,
    #' @field stopped Whether `$stop()` was already called.
    stopped = FALSE,
    #' @description
    #' Creates a CiroServe handle.
    #' @param pids Worker process ids.
    #' @param ports Worker ports.
    #' @param nginx_pid nginx process id.
    #' @param config nginx configuration path.
    #' @param dir Working directory.
    #' @param public_port Public port.
    #' @param bus Publisher socket for the worker message bus.
    #' @param bus_url Message bus URL.
    #' @param metrics_urls Per-worker metrics IPC endpoints.
    #' @param control Internal worker control closures.
    initialize = function(pids, ports, nginx_pid = NULL, config = NULL, dir = NULL,
                          public_port = NULL, bus = NULL, bus_url = NULL,
                          metrics_urls = NULL, control = NULL) {
      self$pids = pids
      self$ports = ports
      self$nginx_pid = nginx_pid
      self$config = config
      self$dir = dir
      self$public_port = public_port
      self$bus = bus
      self$bus_url = bus_url
      self$metrics_urls = metrics_urls
      self$control = control
      self$shared = new.env(parent = emptyenv())
      self$stopped = FALSE
    },
    #' @description
    #' Broadcasts an R object to every worker process. Workers invoke the
    #' callbacks registered with `Application$on_message()`. Only available
    #' when the handle was returned by `serve_background()`.
    #' @param message Object to broadcast.
    #' @return `self` invisibly.
    broadcast = function(message) {
      if (is.null(self$bus)) {
        stop("serve_background() message bus is not available", call. = FALSE)
      }
      nanonext::send(self$bus, message)
      return(invisible(self))
    },
    #' @description
    #' Publishes a new shared object to every worker process (hot reload).
    #' The object is converted to shared memory (`mori`) and sent over the
    #' bus; workers replace `app$shared[[name]]` so subsequent requests see
    #' the new object without restarting. Shared-memory references are kept
    #' alive by the handle for the lifetime of the server.
    #' @param name Shared object name.
    #' @param object New object.
    #' @return `self` invisibly.
    update_shared = function(name, object) {
      checkmate::assert_string(name, min.chars = 1L)
      if (is.null(self$bus)) {
        stop("serve_background() message bus is not available", call. = FALSE)
      }
      if (requireNamespace("mori", quietly = TRUE)) {
        object = mori::share(object)
      }
      # keep only the latest version per name so old shared objects can be
      # garbage-collected when a model is hot-reloaded repeatedly
      assign(name, object, envir = self$shared)
      nanonext::send(
        self$bus,
        structure(list(name = name, value = object), class = "CiroSharedUpdate")
      )
      return(invisible(self))
    },
    #' @description
    #' Explicitly performs a rolling restart of the worker processes, one at a
    #' time: the old worker is asked to exit gracefully (SIGTERM), a fresh
    #' worker is spawned on the same port and the method waits until it is
    #' ready before moving to the next worker. With nginx and more than one
    #' worker traffic continues on the remaining workers during each restart.
    #' Only available on handles returned by [serve_background()].
    #' @param timeout Seconds to wait for each old worker to exit and each new
    #'   worker to become ready. Defaults to the `startup_timeout` used when
    #'   the server was started.
    #' @return `self` invisibly.
    reload = function(timeout = NULL) {
      ctrl = self$control
      if (is.null(ctrl)) {
        stop("reload() is not available for this handle", call. = FALSE)
      }
      if (isTRUE(self$stopped)) {
        stop("reload() is not available after stop()", call. = FALSE)
      }
      checkmate::assert_number(timeout, lower = 0, null.ok = TRUE)
      if (is.null(timeout)) {
        timeout = ctrl$startup_timeout
      }
      for (i in seq_along(self$pids)) {
        old_pid = self$pids[[i]]
        if (!is.na(old_pid) &&
            isTRUE(suppressWarnings(tools::pskill(old_pid, 0L)))) {
          try(tools::pskill(old_pid, 15L), silent = TRUE)
          deadline = Sys.time() + timeout
          while (isTRUE(suppressWarnings(tools::pskill(old_pid, 0L))) &&
                 Sys.time() < deadline) {
            Sys.sleep(0.05)
          }
          if (isTRUE(suppressWarnings(tools::pskill(old_pid, 0L)))) {
            try(tools::pskill(old_pid, 9L), silent = TRUE)
            Sys.sleep(0.1)
          }
        }
        unlink(ctrl$pid_files[[i]])
        if (!is.null(ctrl$ready_files)) unlink(ctrl$ready_files[[i]])
        ctrl$spawn_worker(i)
        new_pid = if (is.function(ctrl$wait_worker_ready)) {
          ctrl$wait_worker_ready(i, timeout)
        } else {
          deadline = Sys.time() + timeout
          repeat {
            if (file.exists(ctrl$pid_files[[i]])) {
              pid = suppressWarnings(as.integer(tryCatch(
                readLines(ctrl$pid_files[[i]], warn = FALSE)[1L],
                error = function(e) NA_character_)
              ))
              if (!is.na(pid) && isTRUE(suppressWarnings(tools::pskill(pid, 0L)))) {
                break
              }
            }
            if (Sys.time() >= deadline) {
              pid = NA_integer_
              break
            }
            Sys.sleep(0.05)
          }
          pid
        }
        if (is.na(new_pid)) {
          self$pids[[i]] = NA_integer_
          stop(sprintf("worker %d did not become ready after reload", i),
               call. = FALSE)
        }
        self$pids[[i]] = new_pid
      }
      if (is.function(ctrl$replay_shared)) {
        try(ctrl$replay_shared(self$shared), silent = TRUE)
      }
      return(invisible(self))
    },
    #' @description
    #' Queries the current metrics counters from every worker process over
    #' the internal IPC channel and returns the aggregate plus per-worker
    #' snapshots. Each worker is queried with a timeout; unavailable workers
    #' are reported in their `error` field.
    #' @param timeout Seconds to wait for each worker. Default `1`.
    #' @return List with `total` (sum of counters) and `workers` (per-worker
    #'   entries with `port`, `pid`, `metrics` and `error`).
    metrics = function(timeout = 1) {
      checkmate::assert_number(timeout, lower = 0)
      timeout_ms = as.integer(round(timeout * 1000))
      keys = c("in_flight", "queue_depth", "rejected_503",
               "timeouts_504", "status_4xx", "status_5xx")
      total = setNames(as.list(rep(0L, length(keys))), keys)
      workers_out = vector("list", length(self$ports))
      for (i in seq_along(self$ports)) {
        entry = list(port = self$ports[[i]], pid = NA_integer_,
                     metrics = NULL, error = NULL)
        url = if (!is.null(self$metrics_urls)) self$metrics_urls[[i]] else NA_character_
        if (!is.na(url)) {
          res = tryCatch(
            .query_worker_metrics(url, timeout_ms),
            error = function(e) e
          )
          if (inherits(res, "error") || inherits(res, "errorValue")) {
            entry$error = if (inherits(res, "error")) {
              conditionMessage(res)
            } else {
              "worker metrics query failed"
            }
          } else if (is.list(res) && is.list(res$metrics)) {
            entry$pid = res$pid
            entry$metrics = res$metrics
            for (k in keys) {
              v = res$metrics[[k]]
              if (!is.null(v) && !is.na(v)) {
                total[[k]] = total[[k]] + as.integer(v)
              }
            }
          } else {
            entry$error = "invalid metrics response"
          }
        } else {
          entry$error = "metrics endpoint unavailable"
        }
        workers_out[[i]] = entry
      }
      list(total = total, workers = workers_out)
    },
    #' @description
    #' Stops nginx and all worker processes. nginx receives `SIGQUIT` (graceful
    #' shutdown on Unix; `signal` is used on Windows), workers receive `signal`
    #' (15 = `SIGTERM`) to drain in-flight requests. When `wait = TRUE` the
    #' method waits up to `timeout` seconds for workers to exit and releases
    #' the IPC sockets; when `wait = FALSE` it only signals the processes and
    #' keeps the IPC sockets open. Safe to call more than once.
    #' @param signal Signal code sent to workers.
    #' @param wait Whether to wait for the worker processes to exit.
    #' @param timeout Seconds to wait for workers when `wait = TRUE`; `NULL`
    #'   (default) uses the configured `shutdown_timeout + 2` seconds.
    stop = function(signal = 15L, wait = TRUE, timeout = NULL) {
      checkmate::assert_flag(wait)
      checkmate::assert_number(timeout, lower = 0, null.ok = TRUE)
      if (isTRUE(self$stopped)) {
        return(invisible(self))
      }
      if (is.null(timeout)) {
        timeout = if (!is.null(self$control$shutdown_timeout)) {
          self$control$shutdown_timeout + 2
        } else {
          10
        }
      }
      self$stopped = TRUE
      nginx_signal = if (.Platform$OS.type == "windows") signal else 3L
      if (!is.null(self$nginx_pid) && !is.na(self$nginx_pid)) {
        try(tools::pskill(self$nginx_pid, nginx_signal), silent = TRUE)
      }
      for (pid in self$pids) {
        if (!is.na(pid)) {
          try(tools::pskill(pid, signal), silent = TRUE)
        }
      }
      if (isTRUE(wait)) {
        deadline = Sys.time() + timeout
        repeat {
          alive = vapply(self$pids, function(pid) {
            !is.na(pid) && isTRUE(suppressWarnings(tools::pskill(pid, 0L)))
          }, logical(1))
          if (!any(alive) || Sys.time() >= deadline) break
          Sys.sleep(0.05)
        }
        if (!is.null(self$bus)) {
          try(close(self$bus), silent = TRUE)
          self$bus = NULL
        }
        if (!is.null(self$bus_url) && startsWith(self$bus_url, "ipc://")) {
          unlink(sub("^ipc://", "", self$bus_url))
        }
        if (!is.null(self$metrics_urls)) {
          for (u in self$metrics_urls) {
            if (startsWith(u, "ipc://")) {
              unlink(sub("^ipc://", "", u))
            }
          }
        }
      }
      return(invisible(self))
    },
    #' @description
    #' Prints the server details.
    print = function() {
      cat("<CiroServe>")
      cat("\n")
      cat("  public port:", self$public_port)
      cat("\n")
      cat("  workers:", length(self$pids), "->", paste(self$ports, collapse = ", "))
      cat("\n")
      if (!is.null(self$nginx_pid)) {
        cat("  nginx pid:", self$nginx_pid)
        cat("\n")
      }
      cat("  config:", self$config)
      cat("\n")
      return(invisible(self))
    }
  )
)
