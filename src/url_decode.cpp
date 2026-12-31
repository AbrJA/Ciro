#include <cctype>
#include <string>
#include <Rcpp.h>

static inline bool is_hex_digit(unsigned char ch) {
  return (ch >= '0' && ch <= '9') ||
         (ch >= 'a' && ch <= 'f') ||
         (ch >= 'A' && ch <= 'F');
}

static inline unsigned char from_hex(unsigned char ch) {
  if (ch >= '0' && ch <= '9') return static_cast<unsigned char>(ch - '0');
  if (ch >= 'a' && ch <= 'f') return static_cast<unsigned char>(ch - 'a' + 10);
  return static_cast<unsigned char>(ch - 'A' + 10);
}

std::string url_decode_one(const std::string& value) {
  std::string out;
  out.reserve(value.size());
  for (std::size_t i = 0; i < value.size(); ++i) {
    unsigned char c = static_cast<unsigned char>(value[i]);
    if (c == '%') {
      if (i + 2 < value.size() &&
          is_hex_digit(static_cast<unsigned char>(value[i + 1])) &&
          is_hex_digit(static_cast<unsigned char>(value[i + 2]))) {
        unsigned char hi = from_hex(static_cast<unsigned char>(value[i + 1]));
        unsigned char lo = from_hex(static_cast<unsigned char>(value[i + 2]));
        unsigned char decoded = static_cast<unsigned char>((hi << 4) | lo);
        if (decoded == 0) {
          out.push_back('%');
          out.push_back(value[i + 1]);
          out.push_back(value[i + 2]);
        } else {
          out.push_back(static_cast<char>(decoded));
        }
        i += 2;
      } else {
        out.push_back('%');
      }
    } else if (c == '+') {
      out.push_back(' ');
    } else {
      out.push_back(static_cast<char>(c));
    }
  }
  return out;
}

// [[Rcpp::export(rng = false)]]
Rcpp::CharacterVector cpp_url_decode(Rcpp::CharacterVector x) {
  std::size_t n = x.size();
  Rcpp::CharacterVector out = Rcpp::no_init(n);
  for (std::size_t i = 0; i < n; ++i) {
    if (STRING_ELT(x, i) == NA_STRING) {
      out[i] = NA_STRING;
      continue;
    }
    std::string cur = Rcpp::as<std::string>(x[i]);
    out[i] = url_decode_one(cur);
  }
  return out;
}
