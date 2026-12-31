#include <vector>
#include <string>
#include <sstream>
#include <unordered_map>
#include <unordered_set>
#include <Rcpp.h>
#include "utils.h"

using namespace Rcpp;

// [[Rcpp::export(rng=false)]]
Rcpp::List cpp_parse_headers(const char* headers, Rcpp::Nullable<const Rcpp::CharacterVector> headers_to_split = R_NilValue) {
  std::unordered_set<std::string> h_to_split;
  if (headers_to_split.isNotNull()) {
    const Rcpp::CharacterVector hts = Rcpp::CharacterVector(headers_to_split);
    for (Rcpp::CharacterVector::const_iterator ptr = hts.begin(); ptr != hts.end(); ptr++) {
      std::string name = Rcpp::as<std::string>(*ptr);
      str_lower(name);
      h_to_split.insert(name);
    }
  }

  struct Entry {
    std::string name;
    bool split;
    bool cookie;
    std::vector<std::string> values;
  };
  std::vector<Entry> entries;
  std::unordered_map<std::string, std::size_t> index;

  std::istringstream stream(headers);
  std::string buffer;
  while (std::getline(stream, buffer)) {
    if (!buffer.empty() && *buffer.rbegin() == '\r') {
      buffer.pop_back();
    }
    if (buffer.empty()) {
      continue;
    }
    if (buffer[0] == ' ' || buffer[0] == '\t') {
      Rcpp::stop("header contains invalid character.");
    }
    std::string::size_type pos = buffer.find_first_of(':');
    if (pos == std::string::npos) {
      continue;
    }
    std::string key = buffer.substr(0, pos);
    str_lower(key);
    if (!is_valid_header_token(key)) {
      Rcpp::stop("header contains invalid character.");
    }
    std::string val_str = buffer.substr(pos + 1);
    if (has_invalid_header_value_char(val_str)) {
      Rcpp::stop("header value contains invalid character.");
    }
    str_trim(val_str);

    bool split = h_to_split.find(key) != h_to_split.end();
    bool cookie = key == "cookie";
    std::vector<std::string> vals;
    if (split) {
      vals = split_header_values(val_str, cookie ? ';' : ',');
      if (vals.empty()) vals.push_back("");
    } else {
      vals.push_back(val_str);
    }

    auto it = index.find(key);
    if (it == index.end()) {
      index.emplace(key, entries.size());
      entries.push_back(Entry{key, split, cookie, std::move(vals)});
    } else {
      Entry &entry = entries[it->second];
      if (entry.split) {
        entry.values.insert(entry.values.end(), vals.begin(), vals.end());
      } else if (!vals[0].empty()) {
        if (!entry.values[0].empty()) {
          entry.values[0] += entry.cookie ? "; " : ", ";
        }
        entry.values[0] += vals[0];
      }
    }
  }

  Rcpp::List out(entries.size());
  Rcpp::CharacterVector out_names(entries.size());
  for (std::size_t i = 0; i < entries.size(); ++i) {
    out_names[i] = entries[i].name;
    if (entries[i].split) {
      Rcpp::CharacterVector vals(entries[i].values.size());
      for (std::size_t k = 0; k < entries[i].values.size(); ++k) {
        vals[k] = entries[i].values[k];
      }
      out[i] = vals;
    } else {
      Rcpp::CharacterVector val = Rcpp::CharacterVector::create(
        entries[i].values.empty() ? std::string() : entries[i].values[0]
      );
      out[i] = val;
    }
  }
  out.attr("names") = out_names;
  return out;
}
