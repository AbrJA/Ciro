# https://github.com/loanzen/falcon-auth/blob/master/falcon_auth/backends.py
# https://github.com/loanzen/falcon-auth

#' @title Create AuthBackend
#'
#' @description
#' Creates AuthBackend class object.
#'
#' @references
#' [falcon-auth](https://github.com/vertexcover-io/falcon-auth)
#'
#' @family AuthBackend
#'
#' @keywords internal
#'
AuthBackend = R6::R6Class(
  classname = "AuthBackend",
  public = list(
    #' @field HTTPError Class which raises HTTP errors.
    HTTPError = NULL,
    #' @description
    #' Creates AuthBackend class object.
    #'
    #' @param FUN Authentication handler function.
    #' @param auth_header_prefix Authentication HTTP header prefix.
    #' @param realm Optional authentication realm shown in `WWW-Authenticate`.
    #'
    #' @note
    #' This object is typically constructed via a derived classes, e.g.
    #' [AuthBackendBasic] or [AuthBackendBearer].
    initialize = function(FUN, auth_header_prefix, realm = NULL) {
      private$auth_fun = FUN
      private$auth_header_prefix = tolower(auth_header_prefix)
      private$auth_header_scheme = auth_header_prefix
      private$auth_realm = realm
      self$HTTPError = HTTPError
    },
    #' @description
    #' This placeholder. It must be implemented in the subclass.
    authenticate = function() {
      stop("not implemented", call. = FALSE)
    }
  ),
  private = list(
    auth_fun = NULL,
    auth_header_prefix = NULL,
    auth_header_scheme = NULL,
    auth_realm = NULL,
    unauthorized = function(body, extra = NULL) {
      challenge = private$auth_header_scheme
      if (!is.null(private$auth_realm) && nzchar(private$auth_realm)) {
        realm = gsub('"', '\\"', private$auth_realm)
        challenge = sprintf('%s realm="%s"', challenge, realm)
      }
      if (!is.null(extra)) {
        challenge = if (grepl(" ", challenge, fixed = TRUE)) {
          paste0(challenge, ", ", extra)
        } else {
          paste0(challenge, " ", extra)
        }
      }
      self$HTTPError$unauthorized(
        body = body,
        headers = list("WWW-Authenticate" = challenge)
      )
    },
    parse_auth_token_from_request = function(request, response) {
      auth_header = request$headers[["authorization"]]
      #--------------------------------------------------------
      if (is.null(auth_header) || length(auth_header) == 0L ||
          is.na(auth_header[[1L]]) || !nzchar(trimws(paste(auth_header, collapse = " ")))) {
        raise(private$unauthorized("401 Missing Authorization Header"))
      }

      parts = strsplit(trimws(paste(auth_header, collapse = " ")), "[[:space:]]+")[[1L]]
      auth_prefix = tolower(parts[[1L]])
      #--------------------------------------------------------
      if (auth_prefix != private$auth_header_prefix) {
        raise(private$unauthorized(sprintf(
          "401 Invalid Authorization Header. Must start with \'%s\'",
          private$auth_header_prefix
        )))
      }
      #--------------------------------------------------------
      if (length(parts) == 1L) {
        raise(private$unauthorized("401 Invalid Authorization Header: Token Missing"))
      }
      if (length(parts) > 2L) {
        raise(private$unauthorized("401 Invalid Authorization Header: Contains extra content"))
      }
      parts[[2]]
    }
  )
)
