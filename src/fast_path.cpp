#include <Rcpp.h>
#include <cstring>
#include "fast_env.h"

using namespace Rcpp;

// implemented in request_parse.cpp / router.cpp
void reset_response_impl(SEXP response, SEXP content_type,
                         const std::string &server_header);
void cpp_set_request(SEXP request, SEXP req_sexp, SEXP headers_to_split_sexp);
void cpp_set_request_with_priv(SEXP request, SEXP req_sexp,
                               SEXP headers_to_split_sexp, SEXP priv);
SEXP cpp_wire_response(SEXP response);
int route_request_handler(SEXP route_ptrs, SEXP request, SEXP handlers,
                          SEXP *fun_out, int *id_out);
SEXP ciro_new_env_public();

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
// Fast path is only valid for apps using the default middleware, with log
// levels below debug and without expanded tracebacks. Async/streaming routes
// are detected per handler in dispatch_core (returns 6 so callers fall back).
static bool fast_conditions_ok(SEXP self, SEXP priv) {
  if (!ciro_is_true(ciro_env_get(priv, "default_mw"))) {
    return false;
  }
  if (ciro_is_true(ciro_env_get(priv, "request_id_enabled"))) {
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
  if (ISNA(lv) || ISNAN(lv) || !R_FINITE(lv) || lv >= 500.0) {
    return false;
  }
  if (ciro_is_true(Rf_GetOption1(sym_option("traceback")))) {
    return false;
  }
  return true;
}

static bool env_string_equals(SEXP env, const char *name, const char *value) {
  SEXP s = ciro_env_get(env, name);
  return TYPEOF(s) == STRSXP && XLENGTH(s) > 0 &&
    STRING_ELT(s, 0) != NA_STRING && strcmp(CHAR(STRING_ELT(s, 0)), value) == 0;
}

// Shared core for the synchronous fast paths (conditions already checked).
// Runs routing, response reset, the default request middleware and the
// handler. Errors in R code propagate to the caller's tryCatch wrapper.
// Returns 0 (response needs no middleware), 1 (response middleware needed),
// 2 (not found), 3 (method not allowed), 4 (fall back to R pipeline) or
// 6 (matched route is asynchronous: use the streaming transport) or
// 7 (matched route is a deferred/event-loop handler).
static int dispatch_core(SEXP request, SEXP response, SEXP self, SEXP priv) {
  SEXP route_ptrs = ciro_env_get(priv, "route_ptrs");
  SEXP route_table = ciro_env_get(priv, "route_table");
  SEXP handlers_list = Rf_isEnvironment(route_table)
    ? ciro_env_get(route_table, "handlers") : R_NilValue;
  SEXP handler_fun = R_NilValue;
  int rstatus;
  bool is_async_handler = false;
  bool is_deferred_handler = false;
  {
    int handler_id = 0;
    rstatus = route_request_handler(route_ptrs, request, handlers_list,
                                    &handler_fun, &handler_id);
    if (rstatus == 0) {
      SEXP async_flags = Rf_isEnvironment(route_table)
        ? ciro_env_get(route_table, "async") : R_NilValue;
      if (TYPEOF(async_flags) == LGLSXP && handler_id >= 1 &&
          handler_id <= XLENGTH(async_flags)) {
        is_async_handler = LOGICAL(async_flags)[handler_id - 1] == TRUE;
      } else {
        is_async_handler = !env_string_equals(self, "executor", "sync");
      }
      if (!is_async_handler) {
        SEXP defer_flags = Rf_isEnvironment(route_table)
          ? ciro_env_get(route_table, "defer") : R_NilValue;
        is_deferred_handler = TYPEOF(defer_flags) == LGLSXP &&
          handler_id >= 1 && handler_id <= XLENGTH(defer_flags) &&
          LOGICAL(defer_flags)[handler_id - 1] == TRUE;
      }
    }
  }
  if (rstatus == 4) {
    return 4;
  }
  if (is_async_handler) {
    return 6;
  }
  if (is_deferred_handler) {
    return 7;
  }
  SEXP mw_fun = R_NilValue;
  if (ciro_is_true(cpp_request_needs_middleware(request))) {
    SEXP mw_funs = ciro_env_get(priv, "mw_request_funs");
    if (TYPEOF(mw_funs) != VECSXP || XLENGTH(mw_funs) < 1) {
      return 4;
    }
    mw_fun = VECTOR_ELT(mw_funs, 0);
    if (TYPEOF(mw_fun) != CLOSXP && TYPEOF(mw_fun) != BUILTINSXP) {
      return 4;
    }
  }
  {
    // scope RAII objects so R errors (longjmp) cannot leak them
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
  }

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
  SEXP hres = PROTECT(Rf_eval(call, R_GlobalEnv));
  if (hres != response && Rf_isEnvironment(hres)) {
    SEXP cls = Rf_getAttrib(hres, R_ClassSymbol);
    bool is_response = false;
    if (TYPEOF(cls) == STRSXP) {
      for (R_xlen_t i = 0; i < XLENGTH(cls); ++i) {
        SEXP c0 = STRING_ELT(cls, i);
        if (c0 != NA_STRING && strcmp(CHAR(c0), "Response") == 0) {
          is_response = true;
          break;
        }
      }
    }
    if (is_response) {
      const char *fields[] = {"body", "content_type", "headers", "status_code",
                              "cookies", "context", "encode", "stream"};
      for (const char *field : fields) {
        ciro_env_set(response, field, ciro_env_get(hres, field));
      }
    }
  }
  UNPROTECT(2);
  SEXP fast = cpp_response_fast(response);
  return ciro_is_true(fast) ? 0 : 1;
}

// Used by Application$process_request for direct calls/tests. Returns the
// dispatch_core status code, or NULL to fall back to the R pipeline.
// [[Rcpp::export(rng = false)]]
SEXP cpp_sync_dispatch(SEXP request, SEXP response, SEXP self, SEXP priv,
                       SEXP shared_list) {
  if (!fast_conditions_ok(self, priv)) {
    return R_NilValue;
  }
  if (TYPEOF(shared_list) == VECSXP && XLENGTH(shared_list) > 0) {
    SEXP ctx = ciro_env_get(request, "context");
    if (Rf_isEnvironment(ctx)) {
      ciro_env_set(ctx, "shared", shared_list);
    }
  }
  return ciro_int_code(dispatch_core(request, response, self, priv));
}

// Fused HTTP fast path used by BackendNanonext: parses the nanonext request
// into the pooled Request, dispatches it and returns the wire response list
// directly. Returns integer codes on non-wire outcomes:
//   1 = response middleware still needed (R fallback)
//   2 = not found, 3 = method not allowed, 4 = rebuild routers,
//   5 = wire conversion needs the R fallback (cookies/files/stream/etc.),
//   6 = matched route is asynchronous (streaming transport)
//   7 = matched route is a deferred/event-loop handler
//   NULL = fast conditions not met (caller runs the regular R pipeline)
// [[Rcpp::export(rng = false)]]
SEXP cpp_http_sync(SEXP req, SEXP request, SEXP response, SEXP self,
                   SEXP priv, SEXP headers_to_split, SEXP worker_state,
                   SEXP worker_plugins, SEXP shared_list) {
  if (!fast_conditions_ok(self, priv)) {
    return R_NilValue;
  }
  cpp_set_request_with_priv(request, req, headers_to_split, priv);
  if (!Rf_isNull(worker_state) || !Rf_isNull(worker_plugins) ||
      (TYPEOF(shared_list) == VECSXP && XLENGTH(shared_list) > 0)) {
    SEXP ctx = ciro_env_get(request, "context");
    if (Rf_isEnvironment(ctx)) {
      if (!Rf_isNull(worker_state)) {
        ciro_env_set(ctx, "worker", worker_state);
      }
      if (!Rf_isNull(worker_plugins)) {
        ciro_env_set(ctx, "plugins", worker_plugins);
      }
      if (TYPEOF(shared_list) == VECSXP && XLENGTH(shared_list) > 0) {
        ciro_env_set(ctx, "shared", shared_list);
      }
    }
  }
  int st = dispatch_core(request, response, self, priv);
  if (st == 2 || st == 3 || st == 4 || st == 6 || st == 7) {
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

static SEXP data_field(SEXP data, const char *name) {
  if (TYPEOF(data) != VECSXP) return R_NilValue;
  SEXP names = Rf_getAttrib(data, R_NamesSymbol);
  if (TYPEOF(names) != STRSXP) return R_NilValue;
  R_xlen_t n = XLENGTH(data);
  if (XLENGTH(names) != n) return R_NilValue;
  for (R_xlen_t i = 0; i < n; ++i) {
    SEXP nm = STRING_ELT(names, i);
    if (nm != NA_STRING && strcmp(CHAR(nm), name) == 0) {
      return VECTOR_ELT(data, i);
    }
  }
  return R_NilValue;
}

static void fill_context_env(SEXP request_or_response, SEXP data) {
  SEXP ctx = PROTECT(ciro_new_env_public());
  SEXP ctx_data = data_field(data, "context");
  if (TYPEOF(ctx_data) == VECSXP) {
    SEXP names = Rf_getAttrib(ctx_data, R_NamesSymbol);
    if (TYPEOF(names) == STRSXP && XLENGTH(names) == XLENGTH(ctx_data)) {
      R_xlen_t n = XLENGTH(ctx_data);
      for (R_xlen_t i = 0; i < n; ++i) {
        SEXP nm = STRING_ELT(names, i);
        if (nm == NA_STRING) continue;
        ciro_env_set(ctx, CHAR(nm), VECTOR_ELT(ctx_data, i));
      }
    }
  }
  ciro_env_set(request_or_response, "context", ctx);
  UNPROTECT(1);
}

// Fills a pooled Request object from the plain list serialized to workers.
// [[Rcpp::export(rng = false)]]
void cpp_fill_request_from_data(SEXP request, SEXP data) {
  ciro_env_set(request, "path", data_field(data, "path"));
  ciro_env_set(request, "method", data_field(data, "method"));
  ciro_env_set(request, "headers", data_field(data, "headers"));
  ciro_env_set(request, "cookies", data_field(data, "cookies"));
  ciro_env_set(request, "content_type", data_field(data, "content_type"));
  ciro_env_set(request, "body", data_field(data, "body"));
  ciro_env_set(request, "parameters_query", data_field(data, "parameters_query"));
  ciro_env_set(request, "parameters_body", data_field(data, "parameters_body"));
  ciro_env_set(request, "parameters_path", data_field(data, "parameters_path"));
  ciro_env_set(request, "files", data_field(data, "files"));
  ciro_env_set(request, "decode", data_field(data, "decode"));
  fill_context_env(request, data);
  SEXP enclos = ciro_env_get(request, ".__enclos_env__");
  if (Rf_isEnvironment(enclos)) {
    SEXP priv = ciro_env_get(enclos, "private");
    if (Rf_isEnvironment(priv)) {
      ciro_env_set(priv, "request_id", data_field(data, "id"));
    }
  }
}

// Fills a pooled Response object from worker response data.
// [[Rcpp::export(rng = false)]]
void cpp_fill_response_from_data(SEXP response, SEXP data) {
  ciro_env_set(response, "body", data_field(data, "body"));
  ciro_env_set(response, "content_type", data_field(data, "content_type"));
  ciro_env_set(response, "headers", data_field(data, "headers"));
  ciro_env_set(response, "status_code", data_field(data, "status_code"));
  ciro_env_set(response, "cookies", data_field(data, "cookies"));
  ciro_env_set(response, "encode", data_field(data, "encode"));
  ciro_env_set(response, "stream", R_NilValue);
  fill_context_env(response, data);
}

static SEXP env_to_list_data(SEXP env, bool skip_internal = false) {
  if (!Rf_isEnvironment(env)) {
    return Rf_allocVector(VECSXP, 0);
  }
  SEXP names = PROTECT(R_lsInternal3(env, TRUE, FALSE));
  R_xlen_t n = XLENGTH(names);
  R_xlen_t m = 0;
  for (R_xlen_t i = 0; i < n; ++i) {
    SEXP nm = STRING_ELT(names, i);
    if (nm == NA_STRING) continue;
    if (skip_internal && (strcmp(CHAR(nm), "worker") == 0 ||
                          strcmp(CHAR(nm), "plugins") == 0)) continue;
    ++m;
  }
  SEXP out = PROTECT(Rf_allocVector(VECSXP, m));
  SEXP out_names = PROTECT(Rf_allocVector(STRSXP, m));
  R_xlen_t j = 0;
  for (R_xlen_t i = 0; i < n; ++i) {
    SEXP nm = STRING_ELT(names, i);
    if (nm == NA_STRING) continue;
    if (skip_internal && (strcmp(CHAR(nm), "worker") == 0 ||
                          strcmp(CHAR(nm), "plugins") == 0)) continue;
    SET_STRING_ELT(out_names, j, nm);
    SET_VECTOR_ELT(out, j, ciro_env_get(env, CHAR(nm)));
    ++j;
  }
  Rf_setAttrib(out, R_NamesSymbol, out_names);
  UNPROTECT(3);
  return out;
}

// [[Rcpp::export(rng = false)]]
SEXP cpp_request_to_data(SEXP request) {
  SEXP ctx = PROTECT(env_to_list_data(ciro_env_get(request, "context"), true));
  List out = List::create(
    _["path"] = ciro_env_get(request, "path"),
    _["method"] = ciro_env_get(request, "method"),
    _["headers"] = ciro_env_get(request, "headers"),
    _["body"] = ciro_env_get(request, "body"),
    _["cookies"] = ciro_env_get(request, "cookies"),
    _["content_type"] = ciro_env_get(request, "content_type"),
    _["parameters_query"] = ciro_env_get(request, "parameters_query"),
    _["parameters_body"] = ciro_env_get(request, "parameters_body"),
    _["parameters_path"] = ciro_env_get(request, "parameters_path"),
    _["files"] = ciro_env_get(request, "files"),
    _["decode"] = ciro_env_get(request, "decode"),
    _["context"] = ctx
  );
  UNPROTECT(1);
  return out;
}

// [[Rcpp::export(rng = false)]]
SEXP cpp_response_to_data(SEXP response) {
  SEXP ctx = PROTECT(env_to_list_data(ciro_env_get(response, "context")));
  List out = List::create(
    _["body"] = ciro_env_get(response, "body"),
    _["content_type"] = ciro_env_get(response, "content_type"),
    _["headers"] = ciro_env_get(response, "headers"),
    _["status_code"] = ciro_env_get(response, "status_code"),
    _["cookies"] = ciro_env_get(response, "cookies"),
    _["encode"] = ciro_env_get(response, "encode"),
    _["context"] = ctx
  );
  UNPROTECT(1);
  return out;
}
