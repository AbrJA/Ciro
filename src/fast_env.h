#pragma once
#include <Rcpp.h>

// Raw environment access helpers (faster than Rcpp wrappers in hot paths)
inline SEXP ciro_env_get(SEXP env, const char *name) {
#if R_VERSION >= R_Version(4, 6, 0)
  return R_getVarEx(Rf_install(name), env, FALSE, R_NilValue);
#else
  SEXP val = Rf_findVarInFrame(env, Rf_install(name));
  return (val == R_UnboundValue) ? R_NilValue : val;
#endif
}

inline SEXP ciro_env_get_sym(SEXP env, SEXP sym) {
#if R_VERSION >= R_Version(4, 6, 0)
  return R_getVarEx(sym, env, FALSE, R_NilValue);
#else
  SEXP val = Rf_findVarInFrame(env, sym);
  return (val == R_UnboundValue) ? R_NilValue : val;
#endif
}

inline void ciro_env_set(SEXP env, const char *name, SEXP value) {
  Rf_defineVar(Rf_install(name), value, env);
}

inline void ciro_env_set_sym(SEXP env, SEXP sym, SEXP value) {
  Rf_defineVar(sym, value, env);
}

inline SEXP ciro_logical_scalar(bool value) {
  static SEXP t = NULL;
  static SEXP f = NULL;
  if (t == NULL) {
    t = Rf_ScalarLogical(TRUE);
    R_PreserveObject(t);
    f = Rf_ScalarLogical(FALSE);
    R_PreserveObject(f);
  }
  return value ? t : f;
}

inline SEXP ciro_int_code(int value) {
  static SEXP cache[8] = {NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL};
  if (value < 0 || value > 7) {
    return Rf_ScalarInteger(value);
  }
  if (cache[value] == NULL) {
    cache[value] = Rf_ScalarInteger(value);
    R_PreserveObject(cache[value]);
  }
  return cache[value];
}

inline bool ciro_is_true(SEXP x) {
  return TYPEOF(x) == LGLSXP && XLENGTH(x) == 1 && LOGICAL(x)[0] == TRUE;
}
