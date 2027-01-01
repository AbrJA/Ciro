#' @title Simple logging utility
#'
#' @description
#' Creates Logger object which can be used for logging with different level of
#' verbosity. Log messages are in JSON format.
#'
#' @export
#'
#' @examples
#' # init logger
#' logger = Logger$new("info")
#' # write info message
#' logger$info("hello world")
#' # write extended log entry
#' logger$info("", context = list(message = "hello world", code = 0L))
#'
Logger = R6::R6Class(
  classname = "Logger",
  public = list(
    #' @field level_value Numeric log level threshold of the logger (0 = off,
    #'   400 = info, 500 = debug, 600 = trace; `NA` for all). Useful in hot
    #'   paths to avoid calling `enabled()`.
    level_value = NULL,
    #' @description
    #' Creates Logger object.
    #' @param level Log level. Allowed values: info, fatal, error, warn, debug,
    #'   trace, off, all.
    #' @param name Logger name.
    #' @param printer Optional printer function with signature
    #'   `function(timestamp, level, logger_name, pid, message, ...)`.
    #'   When `NULL` messages are written as JSON lines to stdout.
    initialize = function(
      level = c("info", "fatal", "error", "warn", "debug", "trace", "off", "all"),
      name = "ROOT", printer = NULL) {
      self$set_log_level(level)
      self$set_name(name)
      self$set_printer(printer)
    },
    #' @description
    #' Sets logger name.
    #' @param name Logger name.
    set_name = function(name = "ROOT") {
      private$name = as.character(name)
      invisible(self)
    },
    #' @description
    #' Check whether messages of a given level would be logged. Useful to
    #' avoid building expensive log contexts in hot paths.
    #' @param level Log level to test.
    #' @return Logical value.
    enabled = function(level = "info") {
      if (identical(level, "off")) return(FALSE)
      if (identical(level, "all")) return(is.na(private$level))
      if (!level %in% names(logging_constants)) {
        stop("unknown log level: ", level, call. = FALSE)
      }
      if (is.na(private$level)) return(TRUE)
      isTRUE(private$level >= logging_constants[[level]])
    },
    #' @description
    #' Sets log level.
    #' @param level Log level. Allowed values: info, fatal, error, warn, debug,
    #'   trace, off, all.
    set_log_level = function(level = c("info", "fatal", "error", "warn", "debug", "trace", "off", "all")) {
      level = match.arg(level)
      private$level = logging_constants[[level]]
      self$level_value = private$level
      invisible(self)
    },
    #' @description
    #' Sets function which defines how to print logs.
    #' @param FUN Printer function with 6 formal arguments:
    #'   timestamp, level, logger_name, pid, message and `...`.
    set_printer = function(FUN = NULL) {
      if (is.null(FUN)) {
        FUN = function(timestamp, level, logger_name, pid, message, ...) {
          log_msg = list(
            timestamp = format(timestamp, "%Y-%m-%d %H:%M:%OS6"),
            level = as.character(level),
            name = as.character(logger_name),
            pid = as.integer(pid),
            msg = message
          )
          extra = list(...)
          if (length(extra) > 0L) log_msg = c(log_msg, extra)
          writeLines(to_json(log_msg))
          flush(stdout())
        }
      }
      if (!is.function(FUN)) stop("'FUN' must be a function or NULL", call. = FALSE)
      if (length(formals(FUN)) != 6L) {
        stop("FUN must be a function with 6 formal arguments (timestamp, level, logger_name, pid, message, ...)",
             call. = FALSE)
      }
      private$printer = FUN
      return(invisible(self))
    },
    #' @description Write trace message.
    #' @param msg Log message.
    #' @param ... Additional params.
    trace = function(msg, ...) {
      private$log_base(msg, ..., log_level = logging_constants[["trace"]], log_level_tag = "TRACE")
    },
    #' @description Write debug message.
    #' @param msg Log message.
    #' @param ... Additional params.
    debug = function(msg, ...) {
      private$log_base(msg, ..., log_level = logging_constants[["debug"]], log_level_tag = "DEBUG")
    },
    #' @description Write information message.
    #' @param msg Log message.
    #' @param ... Additional params.
    info = function(msg, ...) {
      private$log_base(msg, ..., log_level = logging_constants[["info"]], log_level_tag = "INFO")
    },
    #' @description Write warning message.
    #' @param msg Log message.
    #' @param ... Additional params.
    warn = function(msg, ...) {
      private$log_base(msg, ..., log_level = logging_constants[["warn"]], log_level_tag = "WARN")
    },
    #' @description Write error message.
    #' @param msg Log message.
    #' @param ... Additional params.
    error = function(msg, ...) {
      private$log_base(msg, ..., log_level = logging_constants[["error"]], log_level_tag = "ERROR")
    },
    #' @description Write fatal error message.
    #' @param msg Log message.
    #' @param ... Additional params.
    fatal = function(msg, ...) {
      private$log_base(msg, ..., log_level = logging_constants[["fatal"]], log_level_tag = "FATAL")
    }
  ),
  private = list(
    printer = NULL,
    level = NULL,
    name = NULL,
    log_base = function(msg, ..., log_level, log_level_tag) {
      if (is.na(private$level) || private$level >= log_level) {
        private$printer(Sys.time(), log_level_tag, private$name, Sys.getpid(), msg, ...)
      }
      invisible(msg)
    }
  )
)

logging_constants = c(
  fatal = 100, error = 200, warn = 300, info = 400,
  debug = 500, trace = 600, off = 0, all = NA_real_
)
