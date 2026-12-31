#include <Rcpp.h>
#include <string>
#include <vector>
#include <unordered_map>
#include <memory>
#include <algorithm>
#include "fast_env.h"

using namespace Rcpp;

namespace {

SEXP ciro_router_tag() {
  static SEXP tag = NULL;
  if (tag == NULL) {
    tag = Rf_install("CiroRouter");
    R_PreserveObject(tag);
  }
  return tag;
}

bool is_supported_method(const std::string &method) {
  return method == "GET" || method == "HEAD" || method == "POST" ||
         method == "PUT" || method == "DELETE" || method == "OPTIONS" ||
         method == "PATCH";
}


struct Template {
  std::vector<std::string> segments;
  std::vector<bool> is_param;
  std::vector<int> param_pos;
  std::vector<std::string> param_names;
  int id = 0;
};

struct PrefixGroup {
  std::string prefix;
  int id = 0;
  bool has_prefix = false;
  std::vector<Template> templates;
};

struct CiroRouter {
  std::unordered_map<std::string, int> exact;
  std::vector<PrefixGroup> groups;
  std::unordered_map<std::string, std::size_t> group_index;
};

std::vector<std::string> split_path(const std::string &path) {
  std::vector<std::string> out;
  std::string cur;
  for (char c : path) {
    if (c == '/') {
      out.push_back(cur);
      cur.clear();
    } else {
      cur.push_back(c);
    }
  }
  out.push_back(cur);
  // R semantics: drop the leading empty element produced by the initial '/'
  if (!out.empty() && out.front().empty()) {
    out.erase(out.begin());
  }
  // and drop trailing empty elements (strsplit behaviour)
  while (!out.empty() && out.back().empty()) {
    out.pop_back();
  }
  return out;
}

static std::string percent_decode_segment(const std::string &segment) {
  auto hex = [](unsigned char ch) -> int {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
  };
  std::string out;
  out.reserve(segment.size());
  for (std::size_t i = 0; i < segment.size(); ++i) {
    if (segment[i] == '%' && i + 2 < segment.size()) {
      int hi = hex(static_cast<unsigned char>(segment[i + 1]));
      int lo = hex(static_cast<unsigned char>(segment[i + 2]));
      if (hi >= 0 && lo >= 0) {
        unsigned char c = static_cast<unsigned char>((hi << 4) | lo);
        if (c != 0) {
          out.push_back(static_cast<char>(c));
        } else {
          out += segment.substr(i, 3);
        }
        i += 2;
        continue;
      }
    }
    out.push_back(segment[i]);
  }
  return out;
}

static std::vector<std::string> decode_segments(const std::vector<std::string> &segs) {
  std::vector<std::string> out;
  out.reserve(segs.size());
  for (const auto &seg : segs) {
    out.push_back(percent_decode_segment(seg));
  }
  return out;
}

Template parse_template(const std::string &path, int id) {
  Template t;
  t.id = id;
  std::vector<std::string> segs = split_path(path);
  for (std::size_t i = 0; i < segs.size(); ++i) {
    const std::string &seg = segs[i];
    if (seg.size() > 2 && seg.front() == '{' && seg.back() == '}') {
      std::string inner = seg.substr(1, seg.size() - 2);
      std::string::size_type colon = inner.find(':');
      if (colon != std::string::npos) {
        inner = inner.substr(0, colon);
      }
      t.segments.push_back(std::string());
      t.is_param.push_back(true);
      t.param_pos.push_back(static_cast<int>(i) + 1);
      t.param_names.push_back(inner);
    } else {
      t.segments.push_back(seg);
      t.is_param.push_back(false);
    }
  }
  return t;
}

bool starts_with(const std::string &path, const std::string &prefix) {
  return path.size() >= prefix.size() &&
    path.compare(0, prefix.size(), prefix) == 0;
}

} // namespace

// [[Rcpp::export(rng = false)]]
SEXP cpp_router_build(CharacterVector exact_paths, IntegerVector exact_ids,
                      CharacterVector prefix_paths, IntegerVector prefix_ids,
                      LogicalVector prefix_is_prefix,
                      CharacterVector tmpl_prefixes, CharacterVector tmpl_templates,
                      IntegerVector tmpl_ids) {
  if (exact_paths.size() != exact_ids.size() ||
      prefix_paths.size() != prefix_ids.size() ||
      prefix_paths.size() != prefix_is_prefix.size() ||
      tmpl_prefixes.size() != tmpl_templates.size() ||
      tmpl_prefixes.size() != tmpl_ids.size()) {
    Rcpp::stop("router build inputs have inconsistent lengths.");
  }
  std::unique_ptr<CiroRouter> router(new CiroRouter());

  for (R_xlen_t i = 0; i < exact_paths.size(); ++i) {
    if (exact_paths[i] == NA_STRING || IntegerVector::is_na(exact_ids[i])) {
      Rcpp::stop("router build input contains NA.");
    }
    router->exact[as<std::string>(exact_paths[i])] = exact_ids[i];
  }

  for (R_xlen_t i = 0; i < prefix_paths.size(); ++i) {
    PrefixGroup g;
    g.prefix = as<std::string>(prefix_paths[i]);
    if (!IntegerVector::is_na(prefix_ids[i])) {
      g.id = prefix_ids[i];
    }
    g.has_prefix = prefix_is_prefix[i] == TRUE;
    router->group_index[g.prefix] = router->groups.size();
    router->groups.push_back(g);
  }

  for (R_xlen_t i = 0; i < tmpl_prefixes.size(); ++i) {
    if (tmpl_prefixes[i] == NA_STRING || tmpl_templates[i] == NA_STRING ||
        IntegerVector::is_na(tmpl_ids[i])) {
      Rcpp::stop("router build input contains NA.");
    }
    std::string prefix = as<std::string>(tmpl_prefixes[i]);
    auto it = router->group_index.find(prefix);
    if (it == router->group_index.end()) {
      continue;
    }
    router->groups[it->second].templates.push_back(
      parse_template(as<std::string>(tmpl_templates[i]), tmpl_ids[i])
    );
  }

  SEXP raw = PROTECT(XPtr<CiroRouter>(router.release(), true));
  R_SetExternalPtrTag(raw, ciro_router_tag());
  UNPROTECT(1);
  return raw;
}

static bool template_match(const Template &t,
                           const std::vector<std::string> &raw_segs,
                           const std::vector<std::string> &decoded_segs,
                           List &params_out, bool &has_params) {
  const std::size_t k = t.segments.size();
  const std::size_t n = raw_segs.size();
  if (n != k) {
    return false;
  }
  for (std::size_t i = 0; i < k; ++i) {
    if (t.is_param[i]) {
      if (raw_segs[i].empty()) {
        return false;
      }
      continue;
    }
    if (decoded_segs[i] != t.segments[i]) {
      return false;
    }
  }
  List p(t.param_names.size());
  CharacterVector pnames(t.param_names.size());
  for (std::size_t i = 0; i < t.param_names.size(); ++i) {
    pnames[i] = t.param_names[i];
  }
  p.attr("names") = pnames;
  for (std::size_t i = 0; i < t.param_pos.size(); ++i) {
    int pos = t.param_pos[i];
    if (pos >= 1 && static_cast<std::size_t>(pos) <= n) {
      p[i] = decoded_segs[static_cast<std::size_t>(pos) - 1];
    } else {
      p[i] = NA_STRING;
    }
  }
  params_out = p;
  has_params = true;
  return true;
}

static bool router_match_impl(CiroRouter *router, const std::string &path,
                              int &id, List &params, bool &has_params) {
  has_params = false;
  if (router == NULL) {
    return false;
  }

  auto exact = router->exact.find(path);
  if (exact != router->exact.end()) {
    id = exact->second;
    return true;
  }
  if (path.size() > 1 && path.back() == '/') {
    std::string stripped = path.substr(0, path.size() - 1);
    auto exact_stripped = router->exact.find(stripped);
    if (exact_stripped != router->exact.end()) {
      id = exact_stripped->second;
      return true;
    }
  }

  // Try prefix groups from longest to shortest so an unmatched template in a
  // more specific group does not shadow a valid route under a shorter prefix.
  std::vector<PrefixGroup *> candidates;
  for (auto &g : router->groups) {
    if (starts_with(path, g.prefix)) {
      candidates.push_back(&g);
    }
  }
  if (candidates.empty()) {
    return false;
  }
  std::sort(candidates.begin(), candidates.end(),
            [](const PrefixGroup *a, const PrefixGroup *b) {
              return a->prefix.size() > b->prefix.size();
            });

  std::vector<std::string> raw_segs;
  std::vector<std::string> decoded_segs;
  bool have_segs = false;

  for (PrefixGroup *matched : candidates) {
    for (auto &t : matched->templates) {
      if (!have_segs) {
        raw_segs = split_path(path);
        decoded_segs = decode_segments(raw_segs);
        have_segs = true;
      }
      List p = List::create();
      bool t_has_params = false;
      if (template_match(t, raw_segs, decoded_segs, p, t_has_params)) {
        id = t.id;
        if (t_has_params) {
          params = p;
          has_params = true;
        }
        return true;
      }
    }
    if (matched->has_prefix && matched->id > 0) {
      id = matched->id;
      return true;
    }
  }
  return false;
}

// [[Rcpp::export(rng = false)]]
List cpp_router_match(SEXP router_ptr, const std::string &path) {
  if (Rf_isNull(router_ptr) || TYPEOF(router_ptr) != EXTPTRSXP ||
      R_ExternalPtrTag(router_ptr) != ciro_router_tag() ||
      R_ExternalPtrAddr(router_ptr) == NULL) {
    return List::create(_["id"] = R_NilValue, _["parameters"] = R_NilValue);
  }
  XPtr<CiroRouter> router(router_ptr);
  int id = 0;
  List params = List::create();
  bool has_params = false;
  if (!router_match_impl(router.get(), path, id, params, has_params)) {
    return List::create(_["id"] = R_NilValue, _["parameters"] = R_NilValue);
  }
  if (has_params) {
    return List::create(_["id"] = id, _["parameters"] = params);
  }
  return List::create(_["id"] = id, _["parameters"] = R_NilValue);
}

// Fast path: reads method and path directly from a pooled Request and
// matches against an environment of built routers (method -> external ptr).
// Returns: handler id (character scalar), character(0) when the path was
// not matched (404), or NA_character_ when no routes exist for the method
// (405). Template parameters are stored directly into request$parameters_path.
// [[Rcpp::export(rng = false)]]
bool cpp_router_is_valid(SEXP ptr) {
  if (Rf_isNull(ptr) || TYPEOF(ptr) != EXTPTRSXP) {
    return false;
  }
  if (R_ExternalPtrTag(ptr) != ciro_router_tag()) {
    return false;
  }
  return R_ExternalPtrAddr(ptr) != NULL;
}

int route_request_handler(SEXP route_ptrs, SEXP request, SEXP handlers,
                          SEXP *fun_out, int *id_out) {
  *fun_out = R_NilValue;
  if (id_out != NULL) {
    *id_out = 0;
  }
  SEXP method_sexp = ciro_env_get(request, "method");
  if (TYPEOF(method_sexp) != STRSXP || XLENGTH(method_sexp) < 1) {
    return 3;
  }
  SEXP m0 = STRING_ELT(method_sexp, 0);
  if (m0 == NA_STRING) {
    return 3;
  }
  std::string method = CHAR(m0);
  if (!is_supported_method(method)) {
    return 3;
  }
  SEXP ptr_sexp = ciro_env_get(route_ptrs, method.c_str());
  if (Rf_isNull(ptr_sexp)) {
    return 3;
  }
  if (!cpp_router_is_valid(ptr_sexp)) {
    return 4;
  }
  XPtr<CiroRouter> router(ptr_sexp);
  SEXP path_sexp = ciro_env_get(request, "path");
  std::string path;
  if (TYPEOF(path_sexp) == STRSXP && XLENGTH(path_sexp) > 0) {
    SEXP p0 = STRING_ELT(path_sexp, 0);
    if (p0 != NA_STRING) {
      path = CHAR(p0);
    }
  }
  int id = 0;
  List params = List::create();
  bool has_params = false;
  if (!router_match_impl(router.get(), path, id, params, has_params) || id <= 0) {
    return 2;
  }
  if (has_params) {
    ciro_env_set(request, "parameters_path", params.get__());
  }
  if (TYPEOF(handlers) != VECSXP || id > XLENGTH(handlers)) {
    return 4;
  }
  SEXP fun = VECTOR_ELT(handlers, id - 1);
  if (Rf_isNull(fun) || !(TYPEOF(fun) == CLOSXP || TYPEOF(fun) == BUILTINSXP)) {
    return 4;
  }
  *fun_out = fun;
  if (id_out != NULL) {
    *id_out = id;
  }
  return 0;
}

// [[Rcpp::export(rng = false)]]
SEXP cpp_route_request(SEXP route_ptrs, SEXP request) {
  SEXP method_sexp = ciro_env_get(request, "method");
  if (TYPEOF(method_sexp) != STRSXP || XLENGTH(method_sexp) < 1) {
    return IntegerVector::create(NA_INTEGER);
  }
  SEXP m0 = STRING_ELT(method_sexp, 0);
  if (m0 == NA_STRING) {
    return IntegerVector::create(NA_INTEGER);
  }
  std::string method = CHAR(m0);
  SEXP ptr_sexp = ciro_env_get(route_ptrs, method.c_str());
  if (Rf_isNull(ptr_sexp)) {
    // no routes registered for this method (405)
    return IntegerVector::create(NA_INTEGER);
  }
  if (!cpp_router_is_valid(ptr_sexp)) {
    // pointer lost after serialization: ask R to rebuild
    return R_NilValue;
  }
  XPtr<CiroRouter> router(ptr_sexp);
  SEXP path_sexp = ciro_env_get(request, "path");
  std::string path;
  if (TYPEOF(path_sexp) == STRSXP && XLENGTH(path_sexp) > 0) {
    SEXP p0 = STRING_ELT(path_sexp, 0);
    if (p0 != NA_STRING) {
      path = CHAR(p0);
    }
  }
  int id = 0;
  List params = List::create();
  bool has_params = false;
  if (!router_match_impl(router.get(), path, id, params, has_params) || id <= 0) {
    return IntegerVector(0);
  }
  if (has_params) {
    ciro_env_set(request, "parameters_path", params.get__());
  }
  return IntegerVector::create(id);
}
