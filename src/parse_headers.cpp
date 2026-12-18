#include <vector>
#include <string>
#include <sstream>
#include <unordered_map>
#include <Rcpp.h>
#include "utils.h"

using Headers = std::unordered_map<std::string, std::vector<std::string>>;

bool validate_header_name(const std::string& x) {
  return is_valid_header_token(x);
}

// [[Rcpp::export(rng=false)]]
Rcpp::List cpp_parse_headers(const char* headers, Rcpp::Nullable<const Rcpp::CharacterVector> headers_to_split = R_NilValue) {
  std::unordered_set<std::string> h_to_split;
  if (headers_to_split.isNotNull()) {
    const Rcpp::CharacterVector hts = Rcpp::CharacterVector(headers_to_split);
    for(Rcpp::CharacterVector::const_iterator ptr = hts.begin(); ptr != hts.end(); ptr++) {
      h_to_split.insert(Rcpp::as<std::string>(*ptr));
    }
  }

  Headers res;
  std::istringstream stream(headers);
  std::string buffer;
  while (std::getline(stream, buffer)) {
    if (buffer.size() > 0 && *buffer.rbegin() == '\r') {
      buffer.pop_back();
    }
    if (buffer.empty()) {
      continue;
    }
    std::string::size_type pos = buffer.find_first_of(':');
    if (pos != std::string::npos) {
      std::string key = buffer.substr(0, pos);
      std::string val_str = buffer.substr(pos + 1);
      if (key.find_first_of(" \t") != std::string::npos) {
        Rcpp::stop("header contains invalid character.");
      }
      str_lower(key);
      if (!validate_header_name(key)) {
        Rcpp::stop("header contains invalid character.");
      }
      if (has_invalid_header_value_char(val_str)) {
        Rcpp::stop("header value contains invalid character.");
      }
      char sep = key == "cookie" ? ';' : ',';
      std::vector<std::string> val_vec;
      if (h_to_split.find(key) != h_to_split.end()) {
        str_split(val_str, val_vec, sep, true);
      } else {
        str_trim(val_str);
        val_vec.push_back(val_str);
      }

      auto it = res.find(key);
      if (it != res.end()) {
        it->second.insert(it->second.end(), val_vec.begin(), val_vec.end());
      } else {
        res.emplace(key, val_vec);
      }
    }
  }
  return Rcpp::wrap(res);
}
