#include <string>
#include <sstream>
#include <Rcpp.h>
#include "utils.h"

// [[Rcpp::export(rng=false)]]
Rcpp::CharacterVector cpp_format_headers(Rcpp::ListOf<Rcpp::CharacterVector> x) {
  std::size_t n = x.size();
  if (n == 0) {
    return "";
  }
  if (!x.hasAttribute("names")) {
    Rcpp::stop("'x' must be named.");
  }
  Rcpp::CharacterVector nm = x.names();
  if (TYPEOF(nm) != STRSXP || static_cast<std::size_t>(nm.size()) != n) {
    Rcpp::stop("'x' must have valid names.");
  }
  std::string out;
  bool first = true;
  for (std::size_t i = 0; i < n; ++i) {
    if (nm[i] == NA_STRING) {
      Rcpp::stop("header name must not be NA.");
    }
    std::string name = Rcpp::as<std::string>(nm[i]);
    if (!is_valid_header_token(name)) {
      Rcpp::stop("header contains invalid character.");
    }
    Rcpp::CharacterVector vec = x[i];
    std::size_t n_vec = vec.size();
    if (n_vec == 0) {
      continue;
    }
    if (n_vec == 1 && vec[0].empty()) {
      continue;
    }
    for (std::size_t k = 0; k < n_vec; ++k) {
      if (vec[k] == NA_STRING) {
        Rcpp::stop("header value must not be NA.");
      }
      std::string value = Rcpp::as<std::string>(vec[k]);
      if (has_invalid_header_value_char(value)) {
        Rcpp::stop("header value contains invalid character.");
      }
    }
    if (!first) {
      out += "\r\n";
    }
    first = false;
    out += name;
    out += ": ";
    out += str_join(vec, ", ");
  }

  return out;
}
