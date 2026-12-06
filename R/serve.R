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
#' The application is serialized to disk and loaded by each worker, so any
#' objects referenced by the handlers must be serializable.
#'
#' @param app [Application] object.
#' @param port Public port. With nginx, the proxy listens here and workers
#'   are bound to `port + 1`, `port + 2`, ...
#' @param workers Number of worker processes (typically one per CPU core).
#' @param n_workers Number of async executors (`mirai` daemons or `mizu`
#'   pool) started inside each worker process.
#' @param host Host the nginx proxy binds to (workers always bind to
#'   `127.0.0.1`).
#' @param config_dir Directory where the application RDS, worker scripts and
#'   the generated `nginx.conf` are written.
#' @param background Return immediately (TRUE) or block while the workers
#'   run (FALSE).
#' @param nginx Logical: use nginx in front of the workers. `NULL` (default)
#'   enables it when an `nginx` executable is found on the PATH; when
#'   disabled (or unavailable) each worker listens on its own port and the
#'   proxy configuration is only generated for manual use.
#' @param startup_timeout Seconds to wait for the workers to become ready.
#' @param log_level Log level passed to each worker application.
#' @param ... Passed to [BackendNanonext] `$start()` (e.g. `tls`).
#' @return A `CiroServe` object (invisibly when `background = TRUE`) with
#'   `$stop()` to terminate the workers (and nginx).
#' @export
#'
serve = function(app, port = 8080L, workers = 2L, n_workers = 1L,
                 host = "0.0.0.0", config_dir = file.path(tempdir(), "ciro-serve"),
                 background = TRUE, nginx = NULL, startup_timeout = 30,
                 log_level = "info", ...) {
  checkmate::assert_r6(app, classes = "Application")
  port = checkmate::assert_int(port, lower = 1L, upper = 65535L)
  workers = checkmate::assert_int(workers, lower = 1L)
  n_workers = checkmate::assert_int(n_workers, lower = 1L)
  checkmate::assert_string(host)
  checkmate::assert_string(config_dir)
  checkmate::assert_flag(background)
  checkmate::assert_flag(nginx, null.ok = TRUE)
  checkmate::assert_number(startup_timeout, lower = 1)
  checkmate::assert_string(log_level)

  if (is.null(nginx)) {
    nginx = nzchar(Sys.which("nginx"))
  }
  if (isTRUE(nginx) && !nzchar(Sys.which("nginx"))) {
    warning("nginx executable not found - only the configuration file will be generated")
    nginx = FALSE
  }

  dir.create(config_dir, recursive = TRUE, showWarnings = FALSE)
  app_file = file.path(config_dir, "app.rds")
  saveRDS(app, app_file)

  worker_ports = port + seq_len(workers)
  worker_script = file.path(config_dir, "worker.R")
  writeLines(c(
    "args = commandArgs(trailingOnly = TRUE)",
    "library(Ciro)",
    "app = readRDS(args[1])",
    "app$logger$set_log_level(args[4])",
    sprintf("backend = BackendNanonext$new()"),
    "writeLines(as.character(Sys.getpid()), file.path(args[5], sprintf('worker-%d.pid', as.integer(args[2]))))",
    "backend$start(app, http_port = as.integer(args[2]), host = '127.0.0.1', n_workers = as.integer(args[3]))"
  ), worker_script)

  pid_files = file.path(config_dir, sprintf("worker-%d.pid", worker_ports))
  unlink(pid_files)
  for (i in seq_len(workers)) {
    cmd = file.path(R.home("bin"), "Rscript")
    system2(
      cmd,
      args = c(
        shQuote(worker_script),
        shQuote(app_file),
        shQuote(worker_ports[i]),
        shQuote(n_workers),
        shQuote(log_level),
        shQuote(config_dir)
      ),
      stdout = file.path(config_dir, sprintf("worker-%d.log", i)),
      stderr = file.path(config_dir, sprintf("worker-%d.log", i)),
      wait = FALSE
    )
  }

  # wait for the workers to accept connections
  ready = rep(FALSE, workers)
  deadline = Sys.time() + startup_timeout
  while (any(!ready) && Sys.time() < deadline) {
    for (i in which(!ready)) {
      ready[i] = tryCatch({
        con = suppressWarnings(socketConnection("127.0.0.1", worker_ports[i], open = "r", timeout = 1L))
        close(con)
        TRUE
      }, error = function(e) FALSE)
    }
    if (any(!ready)) Sys.sleep(0.2)
  }
  pids = suppressWarnings(as.integer(vapply(pid_files, function(f) {
    if (file.exists(f)) readLines(f, warn = FALSE)[1L] else NA_character_
  }, character(1))))
  if (any(!ready) || anyNA(pids)) {
    for (pid in pids[!is.na(pids)]) tools::pskill(pid, 15L)
    stop("Workers failed to start. Check the logs in ", config_dir, call. = FALSE)
  }

  upstream = paste(
    c("upstream ciro_backend {", "  least_conn;",
      sprintf("  server 127.0.0.1:%d;", worker_ports),
      "  keepalive 128;", "}"),
    collapse = "\n"
  )
  proxy_pass = if (nginx) {
    sprintf("      proxy_pass http://ciro_backend;")
  } else {
    sprintf("      proxy_pass http://127.0.0.1:%d;", worker_ports[1])
  }
  nginx_conf = file.path(config_dir, "nginx.conf")
  writeLines(c(
    "worker_processes 1;",
    sprintf("error_log %s;", file.path(config_dir, "nginx-error.log")),
    sprintf("pid %s;", file.path(config_dir, "nginx.pid")),
    "events { worker_connections 8192; }",
    "http {",
    "  access_log off;",
    sprintf("  client_body_temp_path %s;", file.path(config_dir, "client_body")),
    "  proxy_http_version 1.1;",
    "  proxy_set_header Connection \"\";",
    "  proxy_set_header Host $host;",
    "  proxy_buffering off;",
    "  proxy_request_buffering off;",
    paste0("  ", gsub("\n", "\n  ", upstream)),
    "  server {",
    sprintf("    listen %s:%d;", host, port),
    "    location / {",
    proxy_pass,
    "    }",
    "  }",
    "}"
  ), nginx_conf)

  nginx_pid = NULL
  nginx_cmd = NULL
  if (nginx) {
    nginx_cmd = sprintf("nginx -c %s -p %s", shQuote(nginx_conf), shQuote(config_dir))
    system2("nginx", c("-c", shQuote(nginx_conf), "-p", shQuote(config_dir)))
    pid_file = file.path(config_dir, "nginx.pid")
    if (file.exists(pid_file)) {
      nginx_pid = as.integer(readLines(pid_file, warn = FALSE)[1L])
    }
  } else {
    message(
      "nginx not found. Workers are listening on: ",
      paste(worker_ports, collapse = ", "), "\n",
      "Generated proxy configuration: ", nginx_conf, "\n",
      "Start it with: nginx -c ", shQuote(nginx_conf), " -p ", shQuote(config_dir)
    )
  }

  handle = CiroServe$new(pids = pids, ports = worker_ports, nginx_pid = nginx_pid,
                         config = nginx_conf, dir = config_dir,
                         public_port = port)
  if (isTRUE(background)) {
    return(invisible(handle))
  }
  repeat Sys.sleep(3600)
}

#' @title Handle for a multi-process Ciro server
#'
#' @description
#' Created by `serve()`. Holds the process ids of the workers and the nginx
#' proxy, and provides `$stop()`.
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
    #' @description
    #' Creates a CiroServe handle.
    #' @param pids Worker process ids.
    #' @param ports Worker ports.
    #' @param nginx_pid nginx process id.
    #' @param config nginx configuration path.
    #' @param dir Working directory.
    #' @param public_port Public port.
    initialize = function(pids, ports, nginx_pid = NULL, config = NULL, dir = NULL, public_port = NULL) {
      self$pids = pids
      self$ports = ports
      self$nginx_pid = nginx_pid
      self$config = config
      self$dir = dir
      self$public_port = public_port
    },
    #' @description
    #' Stops nginx and all worker processes.
    #' @param signal Signal code.
    stop = function(signal = 15L) {
      if (!is.null(self$nginx_pid)) {
        tools::pskill(self$nginx_pid, signal)
      }
      for (pid in self$pids) {
        tools::pskill(pid, signal)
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
