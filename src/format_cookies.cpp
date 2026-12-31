#include <string>
#include <sstream>
#include <cmath>
#include <Rcpp.h>
#include "utils.h"

static std::string cookie_string(const Rcpp::List& cookie, const char* field) {
  SEXP x = cookie[field];
  if (Rf_isNull(x) || TYPEOF(x) != STRSXP || XLENGTH(x) < 1) {
    Rcpp::stop(std::string("cookie field '") + field + "' must be a character string.");
  }
  SEXP c0 = STRING_ELT(x, 0);
  if (c0 == NA_STRING) {
    Rcpp::stop(std::string("cookie field '") + field + "' must not be NA.");
  }
  std::string value = CHAR(c0);
  if (has_invalid_header_value_char(value)) {
    Rcpp::stop(std::string("cookie field '") + field + "' contains invalid character.");
  }
  return value;
}

static bool flag_is_true(const Rcpp::List& cookie, const char* field) {
  SEXP x = cookie[field];
  if (Rf_isNull(x)) return false;
  if (TYPEOF(x) != LGLSXP || XLENGTH(x) != 1) {
    Rcpp::stop(std::string("cookie field '") + field + "' must be a logical scalar.");
  }
  int v = LOGICAL(x)[0];
  if (v == NA_LOGICAL) {
    Rcpp::stop(std::string("cookie field '") + field + "' must not be NA.");
  }
  return v == TRUE;
}

// [[Rcpp::export(rng=false)]]
Rcpp::CharacterVector cpp_format_cookies(Rcpp::ListOf<Rcpp::List> cookies) {
  std::size_t n = cookies.size();
  if (n == 0) {
    return "";
  }
  std::string out;
  bool first = true;
  for (std::size_t i = 0; i < n; ++i) {
    Rcpp::List cookie = Rcpp::as<Rcpp::List>(cookies[i]);
    if (!cookie.containsElementNamed("name") || !cookie.containsElementNamed("value")) {
      Rcpp::stop("cookie object must contain 'name' and 'value' elements.");
    }
    std::string key = cookie_string(cookie, "name");
    std::string val = cookie_string(cookie, "value");
    if (!is_valid_header_token(key)) {
      Rcpp::stop("cookie name contains invalid character.");
    }
    if (val.find(';') != std::string::npos) {
      Rcpp::stop("cookie value contains invalid character.");
    }
    if (!first) {
      out += "\r\n";
    }
    first = false;
    out += "Set-Cookie: ";
    out += key;
    out += '=';
    out += val;
    if (cookie.containsElementNamed("expires") && !Rf_isNull(cookie["expires"])) {
      std::string expires = cookie_string(cookie, "expires");
      if (expires.find(';') != std::string::npos) {
        Rcpp::stop("cookie field 'expires' contains invalid character.");
      }
      out += "; Expires=";
      out += expires;
    }
    if (cookie.containsElementNamed("max_age") && !Rf_isNull(cookie["max_age"])) {
      SEXP ma = cookie["max_age"];
      if ((TYPEOF(ma) != INTSXP && TYPEOF(ma) != REALSXP) || XLENGTH(ma) != 1) {
        Rcpp::stop("cookie field 'max_age' must be a numeric scalar.");
      }
      double v = Rf_asReal(ma);
      if (!std::isfinite(v) || v < 0 || v > 2147483647.0 ||
          v != std::floor(v)) {
        Rcpp::stop("cookie field 'max_age' must be a non-negative integer.");
      }
      out += "; Max-Age=";
      out += std::to_string(static_cast<long long>(v));
    }
    if (cookie.containsElementNamed("path") && !Rf_isNull(cookie["path"])) {
      std::string path = cookie_string(cookie, "path");
      if (path.find(';') != std::string::npos) {
        Rcpp::stop("cookie field 'path' contains invalid character.");
      }
      out += "; Path=";
      out += path;
    }
    if (cookie.containsElementNamed("domain") && !Rf_isNull(cookie["domain"])) {
      std::string domain = cookie_string(cookie, "domain");
      if (domain.find(';') != std::string::npos) {
        Rcpp::stop("cookie field 'domain' contains invalid character.");
      }
      out += "; Domain=";
      out += domain;
    }
    if (cookie.containsElementNamed("secure") && flag_is_true(cookie, "secure")) {
      out += "; Secure";
    }
    if (cookie.containsElementNamed("http_only") && flag_is_true(cookie, "http_only")) {
      out += "; HttpOnly";
    }
  }

  return out;
}
