#include <cctype>
#include <string>
#include <sstream>
#include <algorithm>
#include "utils.h"

static bool is_ascii_space(unsigned char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' ||
         c == '\f' || c == '\v';
}

void str_ltrim(std::string& s) {
  s.erase(s.begin(), std::find_if_not(s.begin(), s.end(),
    [](unsigned char c) { return is_ascii_space(c); }));
}

void str_rtrim(std::string& s) {
  s.erase(std::find_if_not(s.rbegin(), s.rend(),
    [](unsigned char c) { return is_ascii_space(c); }).base(), s.end());
}

// trim string (in place)
void str_trim(std::string& s) {
  str_ltrim(s);
  str_rtrim(s);
}

// tolower sting (in place)
void str_lower(std::string& s) {
  std::transform(s.begin(), s.end(), s.begin(),
    [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
}

// toupper sting (in place)
void str_upper(std::string& s) {
  std::transform(s.begin(), s.end(), s.begin(),
    [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
}

// split string into vecvtor
void str_split(const std::string& s, std::vector<std::string>& out,
               const char sep, bool trim = false) {
  std::stringstream ss(s);
  std::string tmp;
  while(std::getline(ss, tmp, sep)) {
    if (trim) {
      str_trim(tmp);
    }
    out.push_back(tmp);
  };
}

// split string into vector
void str_split(const std::string& s, std::vector<std::string>& out,
               const std::string& sep, bool trim = false) {
  if (sep.empty()) {
    if (!s.empty()) {
      std::string tmp = s;
      if (trim) str_trim(tmp);
      out.push_back(tmp);
    }
    return;
  }
  std::string::size_type pos = 0;
  std::string::size_type prev = 0;
  while ((pos = s.find(sep, prev)) != std::string::npos) {
    std::string tmp = s.substr(prev, pos - prev);
    if (trim) {
      str_trim(tmp);
    }
    out.push_back(tmp);
    prev = pos + sep.size();
  }
  if (prev < s.size()) {
    std::string tmp = s.substr(prev);
    if (trim) str_trim(tmp);
    out.push_back(tmp);
  }
}

// join vector to string
template <typename T>
std::string str_join(const std::vector<T>& x, const char* sep) {
  std::size_t n = x.size();
  switch(n) {
  case 0:
    return "";
  case 1:
    return std::string(x[0]);
  default:
    std::stringstream s;
  std::copy(x.begin(), x.end() - 1, std::ostream_iterator<T>(s, sep));
  s << *(x.begin() + n - 1); // last element
  return s.str();
  }
}

std::string str_join(Rcpp::CharacterVector x, const char* sep) {
  std::size_t n = x.size();
  switch(n) {
  case 0:
    return "";
  case 1:
    return std::string(x[0]);
  default:
    std::stringstream s;
  std::copy(x.begin(), x.end() - 1, std::ostream_iterator<const char *>(s, sep));
  s << *(x.begin() + n - 1); // last element
  return s.str();
  }
}

// check prefix
bool str_starts_with(const std::string& s, const std::string& prefix) {
  std::size_t str_n = s.size();
  std::size_t cmp_n = prefix.size();
  return str_n >= cmp_n && 0 == s.compare(0, cmp_n, prefix);
}

// check suffix
bool str_ends_with(const std::string& s, const std::string& suffix) {
  std::size_t str_n = s.size();
  std::size_t cmp_n = suffix.size();
  return str_n >= cmp_n && 0 == s.compare(str_n - cmp_n, cmp_n, suffix);
}

bool is_valid_header_token(const std::string& x) {
  if (x.empty()) return false;
  static const char* valid =
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~";
  return x.find_first_not_of(valid) == std::string::npos;
}

bool has_invalid_header_value_char(const std::string& x) {
  for (unsigned char c : x) {
    if (c == '\r' || c == '\n' || c == '\0') return true;
    if (c < 0x20 && c != '\t') return true;
    if (c == 0x7f) return true;
  }
  return false;
}

// Quote-aware splitting of a header value on a delimiter (comma or semicolon).
// Values outside quotes are trimmed of optional whitespace; empty pieces are
// dropped.
std::vector<std::string> split_header_values(const std::string& value, char sep) {
  std::vector<std::string> out;
  std::string cur;
  bool in_quotes = false;
  bool escaped = false;
  for (char c : value) {
    if (escaped) {
      cur.push_back(c);
      escaped = false;
      continue;
    }
    if (in_quotes) {
      if (c == '\\') {
        cur.push_back(c);
        escaped = true;
      } else if (c == '"') {
        cur.push_back(c);
        in_quotes = false;
      } else {
        cur.push_back(c);
      }
      continue;
    }
    if (c == '"') {
      in_quotes = true;
      cur.push_back(c);
      continue;
    }
    if (c == sep) {
      str_trim(cur);
      if (!cur.empty()) out.push_back(cur);
      cur.clear();
    } else {
      cur.push_back(c);
    }
  }
  str_trim(cur);
  if (!cur.empty()) out.push_back(cur);
  return out;
}

// Normalizes a Content-Type to its lowercase media type without parameters.
std::string normalize_media_type(const std::string& content_type) {
  std::string ct = content_type;
  std::size_t semi = ct.find(';');
  if (semi != std::string::npos) {
    ct = ct.substr(0, semi);
  }
  str_trim(ct);
  str_lower(ct);
  return ct;
}
