#include <string>
#include <unordered_set>
#include <vector>
#include <Rcpp.h>
#include "utils.h"

// Cookie parsing preserves header order and the first value for duplicate
// names (RFC 6265 order semantics), and trims optional whitespace around the
// separating '='.
// [[Rcpp::export(rng=false)]]
Rcpp::List cpp_parse_cookies(Rcpp::CharacterVector x) {
  std::size_t n = x.size();
  std::vector<std::pair<std::string, std::string>> items;
  std::unordered_set<std::string> seen;
  for (std::size_t i = 0; i < n; ++i) {
    if (Rcpp::CharacterVector::is_na(x[i]) || STRING_ELT(x, i) == NA_STRING) {
      continue;
    }
    std::string s = Rcpp::as<std::string>(x[i]);
    std::string::size_type pos = s.find_first_of('=');
    if (pos == std::string::npos) {
      continue;
    }
    std::string key = s.substr(0, pos);
    std::string val = s.substr(pos + 1);
    str_trim(key);
    str_trim(val);
    if (key.empty() || !seen.insert(key).second) {
      continue;
    }
    items.emplace_back(std::move(key), std::move(val));
  }
  Rcpp::List out(items.size());
  Rcpp::CharacterVector names(items.size());
  for (std::size_t i = 0; i < items.size(); ++i) {
    out[i] = Rcpp::CharacterVector::create(items[i].second);
    names[i] = items[i].first;
  }
  out.attr("names") = names;
  return out;
}
