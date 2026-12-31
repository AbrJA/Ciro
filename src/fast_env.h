#pragma once
#include <Rcpp.h>
#include <string>
#include <vector>

// Returns the interned symbol for a field name. Field names used on hot paths
// are cached in a small sorted vector to avoid repeated Rf_install lookups.
inline SEXP ciro_symbol(const char *name) {
  static std::vector<std::pair<std::string, SEXP>> cache;
  std::size_t lo = 0;
  std::size_t hi = cache.size();
  while (lo < hi) {
    std::size_t mid = lo + (hi - lo) / 2;
    int cmp = cache[mid].first.compare(name);
    if (cmp == 0) {
      return cache[mid].second;
    }
    if (cmp < 0) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  SEXP sym = Rf_install(name);
  if (cache.size() < 512) {
    cache.emplace(cache.begin() + static_cast<std::ptrdiff_t>(lo),
                  std::string(name), sym);
  }
  return sym;
}

// Raw environment access helpers (faster than Rcpp wrappers in hot paths).
// Non-environment inputs return NULL/NULL-result instead of invoking the R API
// on the wrong SEXP type.
inline SEXP ciro_env_get(SEXP env, const char *name) {
  if (!Rf_isEnvironment(env)) {
    return R_NilValue;
  }
  SEXP sym = ciro_symbol(name);
#if R_VERSION >= R_Version(4, 6, 0)
  return R_getVarEx(sym, env, FALSE, R_NilValue);
#else
  SEXP val = Rf_findVarInFrame(env, sym);
  return (val == R_UnboundValue) ? R_NilValue : val;
#endif
}

inline SEXP ciro_env_get_sym(SEXP env, SEXP sym) {
  if (!Rf_isEnvironment(env) || TYPEOF(sym) != SYMSXP) {
    return R_NilValue;
  }
#if R_VERSION >= R_Version(4, 6, 0)
  return R_getVarEx(sym, env, FALSE, R_NilValue);
#else
  SEXP val = Rf_findVarInFrame(env, sym);
  return (val == R_UnboundValue) ? R_NilValue : val;
#endif
}

inline void ciro_env_set(SEXP env, const char *name, SEXP value) {
  if (!Rf_isEnvironment(env)) {
    return;
  }
  Rf_defineVar(ciro_symbol(name), value, env);
}

inline void ciro_env_set_sym(SEXP env, SEXP sym, SEXP value) {
  if (!Rf_isEnvironment(env) || TYPEOF(sym) != SYMSXP) {
    return;
  }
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
