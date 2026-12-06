#include <Rcpp.h>
#include <string>
#include <vector>
#include <unordered_map>

using namespace Rcpp;

namespace {

struct Template {
  std::vector<std::string> segments;
  std::vector<bool> is_param;
  std::vector<int> param_pos;
  std::vector<std::string> param_names;
  std::string id;
};

struct PrefixGroup {
  std::string prefix;
  std::string id;
  bool has_prefix = false;
  std::vector<Template> templates;
};

struct CiroRouter {
  std::unordered_map<std::string, std::string> exact;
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

Template parse_template(const std::string &path, const std::string &id) {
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
SEXP cpp_router_build(CharacterVector exact_paths, CharacterVector exact_ids,
                      CharacterVector prefix_paths, CharacterVector prefix_ids,
                      LogicalVector prefix_is_prefix,
                      CharacterVector tmpl_prefixes, CharacterVector tmpl_templates,
                      CharacterVector tmpl_ids) {
  CiroRouter *router = new CiroRouter();

  for (R_xlen_t i = 0; i < exact_paths.size(); ++i) {
    router->exact[as<std::string>(exact_paths[i])] = as<std::string>(exact_ids[i]);
  }

  for (R_xlen_t i = 0; i < prefix_paths.size(); ++i) {
    PrefixGroup g;
    g.prefix = as<std::string>(prefix_paths[i]);
    if (!CharacterVector::is_na(prefix_ids[i])) {
      g.id = as<std::string>(prefix_ids[i]);
    }
    g.has_prefix = prefix_is_prefix[i] == TRUE;
    router->group_index[g.prefix] = router->groups.size();
    router->groups.push_back(g);
  }

  for (R_xlen_t i = 0; i < tmpl_prefixes.size(); ++i) {
    std::string prefix = as<std::string>(tmpl_prefixes[i]);
    auto it = router->group_index.find(prefix);
    if (it == router->group_index.end()) {
      continue;
    }
    router->groups[it->second].templates.push_back(
      parse_template(as<std::string>(tmpl_templates[i]), as<std::string>(tmpl_ids[i]))
    );
  }

  XPtr<CiroRouter> ptr(router, true);
  return ptr;
}

// [[Rcpp::export(rng = false)]]
List cpp_router_match(SEXP router_ptr, const std::string &path) {
  XPtr<CiroRouter> router(router_ptr);
  if (router.get() == NULL) {
    return List::create(_["id"] = R_NilValue, _["parameters"] = R_NilValue);
  }

  auto exact = router->exact.find(path);
  if (exact != router->exact.end()) {
    return List::create(_["id"] = exact->second, _["parameters"] = R_NilValue);
  }

  // longest matching prefix wins
  PrefixGroup *matched = NULL;
  for (auto &g : router->groups) {
    if (starts_with(path, g.prefix)) {
      if (matched == NULL || g.prefix.size() > matched->prefix.size()) {
        matched = &g;
      }
    }
  }
  if (matched == NULL) {
    return List::create(_["id"] = R_NilValue, _["parameters"] = R_NilValue);
  }

  std::vector<std::string> path_segs;
  bool have_segs = false;

  for (auto &t : matched->templates) {
    const std::size_t k = t.segments.size();
    if (!have_segs) {
      path_segs = split_path(path);
      have_segs = true;
    }
    const std::size_t n = path_segs.size();
    if (n < k) {
      continue;
    }
    const std::size_t offset = n - k;
    bool ok = true;
    for (std::size_t i = 0; i < k; ++i) {
      if (t.is_param[i]) {
        continue;
      }
      if (path_segs[offset + i] != t.segments[i]) {
        ok = false;
        break;
      }
    }
    if (!ok) {
      continue;
    }
    CharacterVector params(t.param_names.size());
    params.attr("names") = wrap(t.param_names);
    for (std::size_t i = 0; i < t.param_pos.size(); ++i) {
      int pos = t.param_pos[i];
      if (pos >= 1 && static_cast<std::size_t>(pos) <= n) {
        params[i] = path_segs[static_cast<std::size_t>(pos) - 1];
      } else {
        params[i] = NA_STRING;
      }
    }
    return List::create(_["id"] = t.id, _["parameters"] = params);
  }

  if (matched->has_prefix && !matched->id.empty()) {
    return List::create(_["id"] = matched->id, _["parameters"] = R_NilValue);
  }

  return List::create(_["id"] = R_NilValue, _["parameters"] = R_NilValue);
}
