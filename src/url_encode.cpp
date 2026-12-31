#include <locale>
#include <iomanip>
#include <string>
#include <sstream>
#include <Rcpp.h>

std::string url_encode_one(const std::string& value) {
  std::ostringstream escaped;
  escaped.fill('0');
  escaped << std::hex;
  for (auto cur = value.begin(), end = value.end(); cur != end; ++cur) {
    unsigned char c = static_cast<unsigned char>(*cur);
    // Keep RFC 3986 unreserved characters (ASCII only)
    // See: https://tools.ietf.org/html/rfc3986#section-2.3
    bool unreserved = (c >= 'A' && c <= 'Z') ||
                      (c >= 'a' && c <= 'z') ||
                      (c >= '0' && c <= '9') ||
                      c == '-' || c == '.' || c == '_' || c == '~';
    if (unreserved) {
      escaped << static_cast<char>(c);
      continue;
    }
    // Any other characters are percent-encoded
    escaped << std::uppercase;
    escaped << '%' << std::setw(2);
    escaped << static_cast<int>(c);
    escaped << std::nouppercase;
  }

  return escaped.str();
}

// [[Rcpp::export(rng = false)]]
Rcpp::CharacterVector cpp_url_encode(Rcpp::CharacterVector x) {
  std::size_t n = x.size();
  Rcpp::CharacterVector out = Rcpp::no_init(n);
  for (std::size_t i = 0; i < n; ++i) {
    if (STRING_ELT(x, i) == NA_STRING) {
      out[i] = NA_STRING;
      continue;
    }
    std::string cur = Rcpp::as<std::string>(x[i]);
    out[i] = url_encode_one(cur);
  }

  return out;
}
