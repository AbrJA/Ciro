#' @title Basic authorization backend
#'
#' @description
#' Creates AuthBackendBasic class object.
#'
#' @references
#' [RFC7617](https://datatracker.ietf.org/doc/html/rfc7617)
#' [Wikipedia](https://en.wikipedia.org/wiki/Basic_access_authentication)
#'
#' @export
#'
#' @seealso [AuthMiddleware] [Request] [Response]
#'
#' @family AuthBackend
#'
#' @examples
#' # init users database
#' user_db = list(
#'   "user-1" = "password-1",
#'   "user-2" = "password-2"
#' )
#' # define authentication handler
#' auth_fun = function(user, password) {
#'   if (is.null(user_db[[user]])) return(FALSE) # not found
#'   if (!identical(user_db[[user]], password)) return(FALSE) # incorrect
#'   return(TRUE)
#' }
#' # init backend
#' auth_backend = AuthBackendBasic$new(FUN = auth_fun)
#'
#' # test backend
#' # define credentials (see RFC)
#' creds = base64enc::base64encode(charToRaw("user-1:password-1"))
#' # generate request headers
#' h = list("Authorization" = sprintf("Basic %s", creds))
#' # simulate request
#' rq = Request$new(path = "/", headers = h)
#' # init response object
#' rs = Response$new()
#' # perform authentication
#' auth_backend$authenticate(rq, rs) # TRUE
#'
AuthBackendBasic = R6::R6Class(
  "AuthBackendBasic",
  inherit = AuthBackend,
  public = list(
    #' @description
    #' Creates AuthBackendBasic class object.
    #' @param FUN Function to perform authentication which takes two arguments -
    #'  `user` and `password`.  Returns boolean - whether access is allowed for
    #'  a requested `user` or not.
    #' @param realm Realm shown in the `WWW-Authenticate` challenge.
    initialize = function(FUN, realm = "Restricted") {
      super$initialize(FUN, "Basic", realm = realm)
    },
    #' @description
    #' Provide authentication for the given request.
    #' @param request [Request] object.
    #' @param response [Response] object.
    #' @return Boolean - whether access is allowed for a requested `user` or not.
    authenticate = function(request, response) {
      user_password = private$extract_credentials(request, response)
      res = private$auth_fun(user_password[[1]], user_password[[2]])
      if (isTRUE(res)) {
        return(TRUE)
      } else {
        raise(private$unauthorized("401 Invalid Username/Password"))
      }
    }
  ),
  private = list(
    extract_credentials = function(request, response) {
      token = super$parse_auth_token_from_request(request, response)
      #-------------------------------------------------------
      if (!grepl("^[A-Za-z0-9+/]*={0,2}$", token, useBytes = TRUE) ||
          (nchar(token, type = "bytes") %% 4L) != 0L) {
        raise(private$unauthorized("401 Invalid Authorization Header: Unable to decode credentials"))
      }
      decoded = tryCatch(base64enc::base64decode(token), error = function(e) NULL)
      if (is.null(decoded) || any(decoded == as.raw(0))) {
        raise(private$unauthorized("401 Invalid Authorization Header: Unable to decode credentials"))
      }
      token = tryCatch(rawToChar(decoded), error = function(e) NULL)
      if (is.null(token)) {
        raise(private$unauthorized("401 Invalid Authorization Header: Unable to decode credentials"))
      }
      #-------------------------------------------------------
      colon = regexpr(":", token, fixed = TRUE, useBytes = TRUE)[[1L]]
      if (colon < 1L) {
        raise(private$unauthorized(
          "401 Invalid Authorization Header: user-password should be vector of 2"
        ))
      }
      list(
        user = substr(token, 1L, colon - 1L),
        password = substr(token, colon + 1L, nchar(token))
      )
    }
  )
)
