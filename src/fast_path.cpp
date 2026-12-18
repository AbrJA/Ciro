#include <Rcpp.h>
#include <cstring>
#include "fast_env.h"

using namespace Rcpp;

// implemented in request_parse.cpp / router.cpp
void reset_response_impl(SEXP response, SEXP content_type,
                         const std::string &server_header);
void cpp_set_request(SEXP request, SEXP req_sexp, SEXP headers_to_split_sexp);
SEXP cpp_wire_response(SEXP response);
int route_request_handler(SEXP route_ptrs, SEXP request, SEXP handlers,
                          SEXP *fun_out);

// [[Rcpp::export(rng = false)]]
SEXP cpp_request_needs_middleware(SEXP request) {
  if (!Rf_isNull(ciro_env_get(request, "content_type"))) {
    return ciro_logical_scalar(true);
  }
  SEXP body = ciro_env_get(request, "body");
  if (Rf_isNull(body)) {
    return ciro_logical_scalar(false);
  }
  if (TYPEOF(body) == RAWSXP && XLENGTH(body) == 0) {
    return ciro_logical_scalar(false);
  }
  return ciro_logical_scalar(true);
}

// mirrors the fast paths in EncodeDecodeMiddleware
// [[Rcpp::export(rng = false)]]
SEXP cpp_response_fast(SEXP response) {
  // EncodeDecodeMiddleware skips streaming responses entirely
  if (!Rf_isNull(ciro_env_get(response, "stream"))) {
    return ciro_logical_scalar(true);
  }
  if (!Rf_isNull(ciro_env_get(response, "encode"))) {
    return ciro_logical_scalar(false);
  }
  SEXP body = ciro_env_get(response, "body");
  if (TYPEOF(body) != STRSXP || XLENGTH(body) != 1) {
    return ciro_logical_scalar(false);
  }
  if (!Rf_isNull(Rf_getAttrib(body, R_NamesSymbol))) {
    return ciro_logical_scalar(false);
  }
  SEXP ct = ciro_env_get(response, "content_type");
  if (TYPEOF(ct) != STRSXP || XLENGTH(ct) != 1) {
    return ciro_logical_scalar(false);
  }
  SEXP c0 = STRING_ELT(ct, 0);
  if (c0 == NA_STRING) {
    return ciro_logical_scalar(false);
  }
  const char *s = CHAR(c0);
  bool ok = (strcmp(s, "text/plain") == 0 ||
             strcmp(s, "text/html") == 0 ||
             strcmp(s, "text/css") == 0 ||
             strcmp(s, "application/javascript") == 0);
  return ciro_logical_scalar(ok);
}

static SEXP sym_option(const char *name) {
  static SEXP sym_tb = Rf_install("Ciro.runtime.traceback");
  static SEXP sym_sh = Rf_install("Ciro.headers.server");
  if (strcmp(name, "traceback") == 0) return sym_tb;
  return sym_sh;
}

// Fast path is only valid for synchronous apps using the default middleware,
// with log levels below debug and without expanded tracebacks.
static bool fast_conditions_ok(SEXP self, SEXP priv) {
  if (!ciro_is_true(ciro_env_get(priv, "default_mw"))) {
    return false;
  }
  if (ciro_is_true(ciro_env_get(self, "async_enabled"))) {
    return false;
  }
  SEXP logger = ciro_env_get(self, "logger");
  if (!Rf_isEnvironment(logger)) {
    return false;
  }
  SEXP level = ciro_env_get(logger, "level_value");
  double lv;
  if (TYPEOF(level) == REALSXP && XLENGTH(level) == 1) {
    lv = REAL(level)[0];
  } else if (TYPEOF(level) == INTSXP && XLENGTH(level) == 1) {
    int iv = INTEGER(level)[0];
    lv = (iv == NA_INTEGER) ? NA_REAL : static_cast<double>(iv);
  } else {
    return false;
  }
  if (ISNA(lv) || lv >= 500.0) {
    return false;
  }
  if (ciro_is_true(Rf_GetOption1(sym_option("traceback")))) {
    return false;
  }
  return true;
}

// Shared core for the synchronous fast paths (conditions already checked).
// Runs routing, response reset, the default request middleware and the
// handler. Errors in R code propagate to the caller's tryCatch wrapper.
// Returns 0 (response needs no middleware), 1 (response middleware needed),
// 2 (not found), 3 (method not allowed) or 4 (fall back to R pipeline).
static int dispatch_core(SEXP request, SEXP response, SEXP self, SEXP priv) {
  SEXP route_ptrs = ciro_env_get(priv, "route_ptrs");
  SEXP handlers_env = ciro_env_get(priv, "handlers");
  SEXP handler_fun = R_NilValue;
  int rstatus = route_request_handler(route_ptrs, request, handlers_env, &handler_fun);
  if (rstatus == 4) {
    return 4;
  }
  SEXP mw_fun = R_NilValue;
  if (cpp_request_needs_middleware(request)) {
    SEXP mw_funs = ciro_env_get(priv, "mw_request_funs");
    if (TYPEOF(mw_funs) != VECSXP || XLENGTH(mw_funs) < 1) {
      return 4;
    }
    mw_fun = VECTOR_ELT(mw_funs, 0);
    if (TYPEOF(mw_fun) != CLOSXP && TYPEOF(mw_fun) != BUILTINSXP) {
      return 4;
    }
  }
  SEXP server_header_opt = Rf_GetOption1(sym_option("server_header"));
  std::string server_header;
  if (TYPEOF(server_header_opt) == STRSXP && XLENGTH(server_header_opt) > 0) {
    SEXP s0 = STRING_ELT(server_header_opt, 0);
    if (s0 != NA_STRING) {
      server_header = CHAR(s0);
    }
  }
  SEXP content_type = ciro_env_get(self, "content_type");
  reset_response_impl(response, content_type, server_header);

  if (!Rf_isNull(mw_fun)) {
    SEXP mw_call = PROTECT(Rf_lang3(mw_fun, request, response));
    SEXP mw_res = Rf_eval(mw_call, R_GlobalEnv);
    UNPROTECT(1);
    (void)mw_res;
  }
  if (rstatus == 2) {
    return 2;
  }
  if (rstatus == 3) {
    return 3;
  }
  if (Rf_isNull(handler_fun)) {
    return 2;
  }
  SEXP call = PROTECT(Rf_lang3(handler_fun, request, response));
  SEXP hres = Rf_eval(call, R_GlobalEnv);
  UNPROTECT(1);
  (void)hres;
  SEXP fast = cpp_response_fast(response);
  return ciro_is_true(fast) ? 0 : 1;
}

// Used by Application$process_request for direct calls/tests. Returns the
// dispatch_core status code, or NULL to fall back to the R pipeline.
// [[Rcpp::export(rng = false)]]
SEXP cpp_sync_dispatch(SEXP request, SEXP response, SEXP self, SEXP priv) {
  if (!fast_conditions_ok(self, priv)) {
    return R_NilValue;
  }
  return ciro_int_code(dispatch_core(request, response, self, priv));
}

// Fused HTTP fast path used by BackendNanonext: parses the nanonext request
// into the pooled Request, dispatches it and returns the wire response list
// directly. Returns integer codes on non-wire outcomes:
//   1 = response middleware still needed (R fallback)
//   2 = not found, 3 = method not allowed, 4 = rebuild routers,
//   5 = wire conversion needs the R fallback (cookies/files/stream/etc.)
//   NULL = fast conditions not met (caller runs the regular R pipeline)
// [[Rcpp::export(rng = false)]]
SEXP cpp_http_sync(SEXP req, SEXP request, SEXP response, SEXP self,
                   SEXP priv, SEXP headers_to_split) {
  if (!fast_conditions_ok(self, priv)) {
    return R_NilValue;
  }
  cpp_set_request(request, req, headers_to_split);
  int st = dispatch_core(request, response, self, priv);
  if (st == 2 || st == 3 || st == 4) {
    return ciro_int_code(st);
  }
  if (st == 1) {
    SEXP mw_funs = ciro_env_get(priv, "mw_response_funs");
    if (TYPEOF(mw_funs) != VECSXP || XLENGTH(mw_funs) < 1) {
      return ciro_int_code(1);
    }
    SEXP mw_resp_fun = VECTOR_ELT(mw_funs, 0);
    if (TYPEOF(mw_resp_fun) != CLOSXP && TYPEOF(mw_resp_fun) != BUILTINSXP) {
      return ciro_int_code(1);
    }
    SEXP mw_call = PROTECT(Rf_lang3(mw_resp_fun, request, response));
    SEXP mw_res = Rf_eval(mw_call, R_GlobalEnv);
    UNPROTECT(1);
    (void)mw_res;
  }
  SEXP wire = cpp_wire_response(response);
  if (Rf_isNull(wire)) {
    return ciro_int_code(5);
  }
  return wire;
}
