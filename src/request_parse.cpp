#include <Rcpp.h>
#include <string>
#include <vector>
#include <cstdlib>
#include <random>
#include <cstdio>
#include <cstring>
#include <cmath>
#include <algorithm>
#include "fast_env.h"
#include "utils.h"

using namespace Rcpp;

// implemented in url_decode.cpp / parse_multipart.cpp / parse_cookies.cpp
std::string url_decode_one(const std::string &value);
std::string cpp_parse_multipart_boundary(const std::string &content_type);
Rcpp::List cpp_parse_multipart_body(Rcpp::RawVector body, const char *boundary,
                                    int max_parts, int max_header_bytes);
Rcpp::List cpp_parse_cookies(Rcpp::CharacterVector x);

namespace {

std::string ciro_request_id() {
  static std::mt19937_64 engine(std::random_device{}() ^
    static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(&engine)));
  static std::uint64_t counter = 0;
  std::uint64_t a = engine();
  std::uint64_t b = engine() ^ (++counter);
  char buf[37];
  std::snprintf(buf, sizeof(buf),
                "%08x-%04x-%04x-%04x-%012llx",
                static_cast<unsigned>(a & 0xFFFFFFFFu),
                static_cast<unsigned>((a >> 32) & 0xFFFFu),
                static_cast<unsigned>((b & 0x0FFFu) | 0x4000u),
                static_cast<unsigned>(((b >> 12) & 0x3FFFu) | 0x8000u),
                static_cast<unsigned long long>(b >> 26));
  return std::string(buf);
}

SEXP ciro_new_env() {
#if R_VERSION >= R_Version(4, 5, 0)
  return R_NewEnv(R_EmptyEnv, 0, 0);
#else
  static SEXP fun = NULL;
  if (fun == NULL) {
    fun = Rf_findFun(Rf_install("new.env"), R_BaseEnv);
    R_PreserveObject(fun);
  }
  SEXP false_sexp = PROTECT(Rf_ScalarLogical(FALSE));
  SEXP int_sexp = PROTECT(Rf_ScalarInteger(29));
  SEXP call = PROTECT(Rf_lang4(fun, false_sexp, R_EmptyEnv, int_sexp));
  SEXP env = Rf_eval(call, R_BaseEnv);
  UNPROTECT(3);
  return env;
#endif
}

SEXP nil_if_empty(const CharacterVector &x) {
  if (x.size() == 0) {
    return R_NilValue;
  }
  return x;
}

List parse_urlencoded(const std::string &s, int max_params = -1) {
  std::vector<std::string> keys;
  std::vector<std::string> values;
  std::size_t pos = 0;
  while (pos <= s.size()) {
    std::size_t amp = s.find('&', pos);
    std::string pair = (amp == std::string::npos)
      ? s.substr(pos) : s.substr(pos, amp - pos);
    if (!pair.empty()) {
      std::size_t eq = pair.find('=');
      std::string key = (eq == std::string::npos) ? pair : pair.substr(0, eq);
      std::string val = (eq == std::string::npos) ? "" : pair.substr(eq + 1);
      key = url_decode_one(key);
      val = url_decode_one(val);
      if (!key.empty()) {
        if (max_params >= 0 &&
            keys.size() >= static_cast<std::size_t>(max_params)) {
          Rcpp::stop("too many form parameters");
        }
        keys.push_back(key);
        values.push_back(val);
      }
    }
    if (amp == std::string::npos) break;
    pos = amp + 1;
    if ((pos & 255u) == 0u) {
      Rcpp::checkUserInterrupt();
    }
  }
  List out(keys.size());
  CharacterVector names(keys.size());
  for (std::size_t i = 0; i < keys.size(); ++i) {
    out[i] = values[i];
    names[i] = keys[i];
  }
  out.attr("names") = names;
  return out;
}

SEXP shared_empty_list() {
  static SEXP obj = NULL;
  if (obj == NULL) {
    obj = Rf_allocVector(VECSXP, 0);
    R_PreserveObject(obj);
  }
  return obj;
}

SEXP shared_empty_raw() {
  static SEXP obj = NULL;
  if (obj == NULL) {
    obj = Rf_allocVector(RAWSXP, 0);
    R_PreserveObject(obj);
  }
  return obj;
}

SEXP shared_empty_str() {
  static SEXP obj = NULL;
  if (obj == NULL) {
    obj = Rf_allocVector(STRSXP, 0);
    R_PreserveObject(obj);
  }
  return obj;
}

namespace {

struct SplitNamesCache {
  SEXP sexp = NULL;
  std::vector<std::string> sorted;
};

SplitNamesCache split_names_cache;

void refresh_split_names(SEXP split_names_sexp) {
  if (split_names_cache.sexp == split_names_sexp) {
    return;
  }
  std::vector<std::string> names;
  if (TYPEOF(split_names_sexp) == STRSXP) {
    R_xlen_t n = XLENGTH(split_names_sexp);
    for (R_xlen_t i = 0; i < n; ++i) {
      SEXP el = STRING_ELT(split_names_sexp, i);
      if (el != NA_STRING) {
        names.emplace_back(CHAR(el));
      }
    }
  }
  std::sort(names.begin(), names.end());
  if (split_names_cache.sexp != NULL &&
      split_names_cache.sexp != R_NilValue) {
    R_ReleaseObject(split_names_cache.sexp);
  }
  if (split_names_sexp != R_NilValue) {
    R_PreserveObject(split_names_sexp);
  }
  split_names_cache.sexp = split_names_sexp;
  split_names_cache.sorted = std::move(names);
}

bool split_name_matches(const char *name) {
  const std::vector<std::string> &sorted = split_names_cache.sorted;
  std::size_t lo = 0;
  std::size_t hi = sorted.size();
  while (lo < hi) {
    std::size_t mid = lo + (hi - lo) / 2;
    int cmp = std::strcmp(name, sorted[mid].c_str());
    if (cmp == 0) return true;
    if (cmp < 0) {
      hi = mid;
    } else {
      lo = mid + 1;
    }
  }
  return false;
}

} // namespace

SEXP parse_headers_fast(SEXP headers_sexp, SEXP split_names_sexp) {
  SEXP empty = shared_empty_list();
  if (Rf_isNull(headers_sexp) || TYPEOF(headers_sexp) != STRSXP ||
      XLENGTH(headers_sexp) == 0) {
    return empty;
  }
  const R_xlen_t n = XLENGTH(headers_sexp);
  SEXP hnames = Rf_getAttrib(headers_sexp, R_NamesSymbol);
  if (TYPEOF(hnames) != STRSXP || XLENGTH(hnames) != n) {
    return empty;
  }
  refresh_split_names(split_names_sexp);
  const bool has_split = !split_names_cache.sorted.empty();

  struct Entry {
    std::string name;
    bool split;
    bool cookie;
    std::vector<std::string> values;
  };
  std::vector<Entry> entries;
  entries.reserve(static_cast<std::size_t>(n));

  for (R_xlen_t i = 0; i < n; ++i) {
    SEXP nm = STRING_ELT(hnames, i);
    SEXP value = STRING_ELT(headers_sexp, i);
    if (nm == NA_STRING || value == NA_STRING) {
      continue;
    }
    std::string name(CHAR(nm));
    str_lower(name);
    if (!is_valid_header_token(name)) {
      continue;
    }
    std::string raw(CHAR(value));
    str_trim(raw);
    if (has_invalid_header_value_char(raw)) {
      continue;
    }
    bool split = has_split && split_name_matches(name.c_str());
    bool cookie = name == "cookie";
    std::vector<std::string> vals;
    if (split) {
      vals = split_header_values(raw, cookie ? ';' : ',');
      if (vals.empty()) vals.push_back("");
    } else {
      vals.push_back(raw);
    }
    bool found = false;
    for (auto &entry : entries) {
      if (entry.name != name) continue;
      found = true;
      if (entry.split) {
        entry.values.insert(entry.values.end(), vals.begin(), vals.end());
      } else if (!vals[0].empty()) {
        if (!entry.values[0].empty()) {
          entry.values[0] += entry.cookie ? "; " : ", ";
        }
        entry.values[0] += vals[0];
      }
      break;
    }
    if (!found) {
      entries.push_back(Entry{name, split, cookie, std::move(vals)});
    }
  }

  List out(entries.size());
  CharacterVector out_names(entries.size());
  for (std::size_t i = 0; i < entries.size(); ++i) {
    out_names[i] = entries[i].name;
    if (entries[i].split) {
      CharacterVector vals(entries[i].values.size());
      for (std::size_t k = 0; k < entries[i].values.size(); ++k) {
        vals[k] = entries[i].values[k];
      }
      out[i] = vals;
    } else {
      out[i] = CharacterVector::create(
        entries[i].values.empty() ? std::string() : entries[i].values[0]
      );
    }
  }
  out.attr("names") = out_names;
  return out;
}

void assign_if_changed(SEXP request, const char *name, SEXP value) {
  if (ciro_env_get(request, name) != value) {
    ciro_env_set(request, name, value);
  }
}

void assign_string_if_changed(SEXP request, const char *name,
                              const std::string &value) {
  SEXP cur = ciro_env_get(request, name);
  if (TYPEOF(cur) == STRSXP && XLENGTH(cur) == 1) {
    SEXP c0 = STRING_ELT(cur, 0);
    if (c0 != NA_STRING) {
      const char *s = CHAR(c0);
      if (std::strlen(s) == value.size() &&
          std::memcmp(s, value.data(), value.size()) == 0) {
        return;
      }
    }
  }
  SEXP ch = PROTECT(Rf_mkCharLenCE(value.data(), value.size(), CE_UTF8));
  SEXP val = PROTECT(Rf_ScalarString(ch));
  ciro_env_set(request, name, val);
  UNPROTECT(2);
}

} // namespace

SEXP ciro_new_env_public() {
  return ciro_new_env();
}

static SEXP req_field(SEXP req_sexp, const char *name);

// [[Rcpp::export(rng = false)]]
int cpp_check_request_limits(SEXP req_sexp, int max_headers,
                             int max_header_bytes, int max_query_params,
                             int max_query_bytes) {
  if (max_headers < 0 && max_header_bytes < 0 &&
      max_query_params < 0 && max_query_bytes < 0) {
    return 0;
  }
  if (max_headers >= 0 || max_header_bytes >= 0) {
    SEXP headers = req_field(req_sexp, "headers");
    if (TYPEOF(headers) == STRSXP) {
      R_xlen_t n = XLENGTH(headers);
      if (max_headers >= 0 && n > static_cast<R_xlen_t>(max_headers)) {
        return 1;
      }
      if (max_header_bytes >= 0) {
        long long bytes = 0;
        SEXP names = Rf_getAttrib(headers, R_NamesSymbol);
        if (TYPEOF(names) == STRSXP && XLENGTH(names) == n) {
          for (R_xlen_t i = 0; i < n; ++i) {
            SEXP nm = STRING_ELT(names, i);
            if (nm != NA_STRING && nm != R_BlankString) {
              bytes += static_cast<long long>(std::strlen(CHAR(nm)));
              if (bytes > max_header_bytes) return 1;
            }
          }
        }
        for (R_xlen_t i = 0; i < n; ++i) {
          SEXP v = STRING_ELT(headers, i);
          if (v != NA_STRING) {
            bytes += static_cast<long long>(std::strlen(CHAR(v)));
            if (bytes > max_header_bytes) return 1;
          }
        }
      }
    }
  }
  if (max_query_params >= 0 || max_query_bytes >= 0) {
    SEXP uri_sexp = req_field(req_sexp, "uri");
    if (TYPEOF(uri_sexp) == STRSXP && XLENGTH(uri_sexp) > 0) {
      SEXP u0 = STRING_ELT(uri_sexp, 0);
      if (u0 != NA_STRING) {
        const char *uri = CHAR(u0);
        const char *q = std::strchr(uri, '?');
        if (q != NULL) {
          const char *qs = q + 1;
          std::size_t len = std::strlen(qs);
          if (max_query_bytes >= 0 &&
              len > static_cast<std::size_t>(max_query_bytes)) {
            return 2;
          }
          if (max_query_params >= 0 && len > 0) {
            std::size_t count = 1;
            for (std::size_t i = 0; i < len; ++i) {
              if (qs[i] == '&') {
                ++count;
                if (count > static_cast<std::size_t>(max_query_params)) {
                  return 2;
                }
              }
            }
          }
        }
      }
    }
  }
  return 0;
}

// [[Rcpp::export(rng = false)]]
std::string cpp_new_request_id() {
  return ciro_request_id();
}

static SEXP req_field(SEXP req_sexp, const char *name) {
  if (TYPEOF(req_sexp) == VECSXP) {
    SEXP names = Rf_getAttrib(req_sexp, R_NamesSymbol);
    if (TYPEOF(names) != STRSXP || XLENGTH(names) != XLENGTH(req_sexp)) {
      return R_NilValue;
    }
    R_xlen_t n = XLENGTH(req_sexp);
    for (R_xlen_t i = 0; i < n; ++i) {
      SEXP nm = STRING_ELT(names, i);
      if (nm != NA_STRING && strcmp(CHAR(nm), name) == 0) {
        return VECTOR_ELT(req_sexp, i);
      }
    }
    return R_NilValue;
  }
  if (TYPEOF(req_sexp) == ENVSXP) {
    return ciro_env_get(req_sexp, name);
  }
  return R_NilValue;
}

struct CiroRequestLimits {
  int max_form_params = -1;
  int max_multipart_parts = -1;
  int max_multipart_header_bytes = -1;
};

static int limit_or_neg1(SEXP v) {
  if (TYPEOF(v) == INTSXP && XLENGTH(v) == 1) {
    int iv = INTEGER(v)[0];
    return iv == NA_INTEGER ? -1 : iv;
  }
  if (TYPEOF(v) == REALSXP && XLENGTH(v) == 1) {
    double dv = REAL(v)[0];
    if (R_FINITE(dv) && dv >= 0 && dv <= 2147483647.0) {
      return static_cast<int>(dv);
    }
  }
  return -1;
}

static CiroRequestLimits limits_from_priv(SEXP priv) {
  CiroRequestLimits limits;
  if (!Rf_isEnvironment(priv)) {
    return limits;
  }
  limits.max_form_params = limit_or_neg1(ciro_env_get(priv, "max_query_params"));
  limits.max_multipart_parts =
    limit_or_neg1(ciro_env_get(priv, "max_multipart_parts"));
  limits.max_multipart_header_bytes =
    limit_or_neg1(ciro_env_get(priv, "max_multipart_header_bytes"));
  return limits;
}

static void cpp_set_request_impl(SEXP request, SEXP req_sexp,
                                 SEXP headers_to_split_sexp,
                                 const CiroRequestLimits &limits) {
  SEXP uri_sexp = req_field(req_sexp, "uri");
  SEXP method_sexp = req_field(req_sexp, "method");
  SEXP headers_sexp = req_field(req_sexp, "headers");
  SEXP body_sexp = req_field(req_sexp, "body");

  std::string uri;
  if (TYPEOF(uri_sexp) == STRSXP && XLENGTH(uri_sexp) > 0) {
    SEXP u0 = STRING_ELT(uri_sexp, 0);
    if (u0 != NA_STRING) uri = CHAR(u0);
  }
  std::string method;
  if (TYPEOF(method_sexp) == STRSXP && XLENGTH(method_sexp) > 0) {
    SEXP m0 = STRING_ELT(method_sexp, 0);
    if (m0 != NA_STRING) method = CHAR(m0);
  }

  std::size_t qpos = uri.find('?');
  std::string path = (qpos == std::string::npos) ? uri : uri.substr(0, qpos);
  std::string qs = (qpos == std::string::npos) ? std::string() : uri.substr(qpos + 1);

  SEXP parsed_headers = PROTECT(parse_headers_fast(headers_sexp, headers_to_split_sexp));
  bool has_ct = false;
  std::string content_type;
  std::string media_type;
  SEXP cookie_el = R_NilValue;
  {
    SEXP hnames = Rf_getAttrib(parsed_headers, R_NamesSymbol);
    if (!Rf_isNull(hnames)) {
      R_xlen_t hn = XLENGTH(hnames);
      for (R_xlen_t i = 0; i < hn; ++i) {
        const char *nm = CHAR(STRING_ELT(hnames, i));
        if (strcmp(nm, "content-type") == 0) {
          SEXP el = VECTOR_ELT(parsed_headers, i);
          if (TYPEOF(el) == STRSXP && XLENGTH(el) > 0) {
            SEXP c0 = STRING_ELT(el, 0);
            if (c0 != NA_STRING) {
              has_ct = true;
              content_type = CHAR(c0);
              media_type = normalize_media_type(content_type);
            }
          }
        } else if (strcmp(nm, "cookie") == 0) {
          cookie_el = VECTOR_ELT(parsed_headers, i);
        }
      }
    }
  }

  SEXP empty = shared_empty_list();
  assign_string_if_changed(request, "path", path);
  assign_string_if_changed(request, "method", method);
  assign_if_changed(request, "headers", parsed_headers);
  UNPROTECT(1);
  if (has_ct) {
    assign_string_if_changed(request, "content_type", content_type);
  } else if (!Rf_isNull(ciro_env_get(request, "content_type"))) {
    ciro_env_set(request, "content_type", R_NilValue);
  }
  if (Rf_isNull(body_sexp)) {
    assign_if_changed(request, "body", shared_empty_raw());
  } else {
    assign_if_changed(request, "body", body_sexp);
  }
  if (qs.empty()) {
    assign_if_changed(request, "parameters_query", empty);
  } else {
    List parameters_query = parse_urlencoded(qs);
    ciro_env_set(request, "parameters_query", parameters_query.get__());
  }

  bool body_assigned = false;
  bool files_assigned = false;
  bool body_is_raw = !Rf_isNull(body_sexp) && TYPEOF(body_sexp) == RAWSXP;
  R_xlen_t body_len = body_is_raw ? XLENGTH(body_sexp) : 0;
  if (body_len > 0 && has_ct) {
    if (media_type == "application/x-www-form-urlencoded") {
      RawVector body(body_sexp);
      std::string form(reinterpret_cast<const char *>(body.begin()), body.size());
      List parameters_body = parse_urlencoded(form, limits.max_form_params);
      if (parameters_body.size() > 0) {
        ciro_env_set(request, "parameters_body", parameters_body.get__());
        body_assigned = true;
      }
    } else if (media_type == "multipart/form-data") {
      RawVector body(body_sexp);
      std::string boundary = cpp_parse_multipart_boundary(content_type);
      List mp = cpp_parse_multipart_body(
        body, boundary.c_str(),
        limits.max_multipart_parts, limits.max_multipart_header_bytes
      );
      List parameters_body;
      List files;
      if (!Rf_isNull(mp) && !Rf_isNull(mp["values"]) && XLENGTH(mp["values"]) > 0) {
        List values = as<List>(mp["values"]);
        SEXP vnames = values.attr("names");
        bool vnames_ok = TYPEOF(vnames) == STRSXP && XLENGTH(vnames) == values.size();
        CharacterVector kb, vb;
        for (R_xlen_t i = 0; i < values.size(); ++i) {
          SEXP el = values[i];
          if (Rf_isNull(el) || TYPEOF(el) != STRSXP || XLENGTH(el) < 1) continue;
          SEXP kn = vnames_ok ? STRING_ELT(vnames, i) : NA_STRING;
          SEXP vn = STRING_ELT(el, 0);
          if (kn == NA_STRING || vn == NA_STRING) continue;
          std::string key = as<std::string>(kn);
          std::string val = as<std::string>(vn);
          if (!key.empty()) {
            kb.push_back(key);
            vb.push_back(val);
          }
        }
        List decoded(vb.size());
        CharacterVector decoded_names(vb.size());
        for (R_xlen_t i = 0; i < vb.size(); ++i) {
          decoded[i] = CharacterVector::create(vb[i]);
          decoded_names[i] = kb[i];
        }
        decoded.attr("names") = decoded_names;
        parameters_body = decoded;
      }
      SEXP files_sexp = Rf_isNull(mp) ? R_NilValue : mp["files"];
      if (!Rf_isNull(files_sexp) && XLENGTH(files_sexp) > 0) {
        files = as<List>(files_sexp);
        SEXP fnames = files.attr("names");
        SEXP pb_names = parameters_body.attr("names");
        R_xlen_t nv = parameters_body.size();
        R_xlen_t nf = files.size();
        bool fnames_ok = TYPEOF(fnames) == STRSXP && XLENGTH(fnames) == nf;
        bool pb_names_ok = TYPEOF(pb_names) == STRSXP && XLENGTH(pb_names) == nv;
        CharacterVector out_vals(nv + nf);
        CharacterVector out_names(nv + nf);
        for (R_xlen_t i = 0; i < nv; ++i) {
          SEXP el = parameters_body[i];
          if (TYPEOF(el) == STRSXP && XLENGTH(el) > 0) {
            SEXP v0 = STRING_ELT(el, 0);
            if (v0 != NA_STRING) out_vals[i] = as<std::string>(v0);
          }
          if (pb_names_ok) {
            SEXP n0 = STRING_ELT(pb_names, i);
            if (n0 != NA_STRING) out_names[i] = as<std::string>(n0);
          }
        }
        for (R_xlen_t j = 0; j < nf; ++j) {
          List file = as<List>(files[j]);
          SEXP fn = file["filename"];
          if (TYPEOF(fn) == STRSXP && XLENGTH(fn) > 0) {
            SEXP f0 = STRING_ELT(fn, 0);
            if (f0 != NA_STRING) out_vals[nv + j] = as<std::string>(f0);
          }
          if (fnames_ok) {
            SEXP n0 = STRING_ELT(fnames, j);
            if (n0 != NA_STRING) out_names[nv + j] = as<std::string>(n0);
          }
        }
        List combined(nv + nf);
        for (R_xlen_t i = 0; i < nv + nf; ++i) {
          combined[i] = CharacterVector::create(out_vals[i]);
        }
        combined.attr("names") = out_names;
        parameters_body = combined;
      }
      if (parameters_body.size() > 0) {
        ciro_env_set(request, "parameters_body", parameters_body.get__());
        body_assigned = true;
      }
      if (files.size() > 0) {
        ciro_env_set(request, "files", files.get__());
        files_assigned = true;
      }
    }
  }
  if (!body_assigned) {
    assign_if_changed(request, "parameters_body", empty);
  }
  if (!files_assigned) {
    assign_if_changed(request, "files", empty);
  }
  assign_if_changed(request, "parameters_path", empty);

  bool cookies_assigned = false;
  if (!Rf_isNull(cookie_el) && TYPEOF(cookie_el) == STRSXP && XLENGTH(cookie_el) > 0) {
    std::string cookie;
    R_xlen_t cn = XLENGTH(cookie_el);
    for (R_xlen_t i = 0; i < cn; ++i) {
      SEXP c0 = STRING_ELT(cookie_el, i);
      if (c0 == NA_STRING) continue;
      if (i > 0) cookie += "; ";
      cookie += CHAR(c0);
    }
    std::vector<std::string> parts;
    std::size_t pos = 0;
    while (pos <= cookie.size()) {
      std::size_t semi = cookie.find(';', pos);
      std::string part = (semi == std::string::npos)
        ? cookie.substr(pos) : cookie.substr(pos, semi - pos);
      std::size_t b = part.find_first_not_of(" \t");
      std::size_t e = part.find_last_not_of(" \t");
      if (b != std::string::npos) {
        parts.push_back(part.substr(b, e - b + 1));
      }
      if (semi == std::string::npos) break;
      pos = semi + 1;
    }
    CharacterVector input(parts.size());
    for (std::size_t i = 0; i < parts.size(); ++i) input[i] = parts[i];
    List cookies = cpp_parse_cookies(input);
    if (cookies.size() > 0) {
      ciro_env_set(request, "cookies", cookies.get__());
      cookies_assigned = true;
    }
  }
  if (!cookies_assigned) {
    assign_if_changed(request, "cookies", empty);
  }
  if (!Rf_isNull(ciro_env_get(request, "decode"))) {
    ciro_env_set(request, "decode", R_NilValue);
  }
  SEXP ctx = PROTECT(ciro_new_env());
  ciro_env_set(request, "context", ctx);
  UNPROTECT(1);
  SEXP enclos = ciro_env_get(request, ".__enclos_env__");
  if (Rf_isEnvironment(enclos)) {
    SEXP priv = ciro_env_get(enclos, "private");
    if (Rf_isEnvironment(priv) && !Rf_isNull(ciro_env_get(priv, "request_id"))) {
      ciro_env_set(priv, "request_id", R_NilValue);
    }
  }
  return;
}

// [[Rcpp::export(rng = false)]]
void cpp_set_request(SEXP request, SEXP req_sexp,
                     SEXP headers_to_split_sexp,
                     int max_form_params = -1,
                     int max_multipart_parts = -1,
                     int max_multipart_header_bytes = -1) {
  CiroRequestLimits limits;
  limits.max_form_params = max_form_params;
  limits.max_multipart_parts = max_multipart_parts;
  limits.max_multipart_header_bytes = max_multipart_header_bytes;
  cpp_set_request_impl(request, req_sexp, headers_to_split_sexp, limits);
}

void cpp_set_request_with_priv(SEXP request, SEXP req_sexp,
                               SEXP headers_to_split_sexp, SEXP priv) {
  cpp_set_request_impl(request, req_sexp, headers_to_split_sexp,
                       limits_from_priv(priv));
}

namespace {
std::string reset_cached_server;
SEXP reset_cached_headers = NULL;
SEXP status_200_sexp = NULL;
SEXP wire_cached_headers = NULL;
SEXP wire_cached_ct = NULL;
SEXP wire_cached_src = NULL;
} // namespace

void reset_response_impl(SEXP response, SEXP content_type,
                         const std::string &server_header) {
  SEXP empty = shared_empty_list();
  if (!Rf_isNull(ciro_env_get(response, "body"))) {
    ciro_env_set(response, "body", R_NilValue);
  }
  if (ciro_env_get(response, "content_type") != content_type) {
    ciro_env_set(response, "content_type", content_type);
  }
  if (reset_cached_headers == NULL || server_header != reset_cached_server) {
    reset_cached_server = server_header;
    List h = List::create(_["Server"] = server_header);
    SEXP hs = h.get__();
    R_PreserveObject(hs);
    R_ReleaseObject(reset_cached_headers);
    reset_cached_headers = hs;
  }
  if (ciro_env_get(response, "headers") != reset_cached_headers) {
    ciro_env_set(response, "headers", reset_cached_headers);
  }
  if (status_200_sexp == NULL) {
    status_200_sexp = Rf_ScalarInteger(200);
    R_PreserveObject(status_200_sexp);
  }
  SEXP cur_status = ciro_env_get(response, "status_code");
  bool status_ok = (TYPEOF(cur_status) == INTSXP && XLENGTH(cur_status) == 1 &&
                    INTEGER(cur_status)[0] == 200);
  if (!status_ok) {
    ciro_env_set(response, "status_code", status_200_sexp);
  }
  if (ciro_env_get(response, "cookies") != empty) {
    ciro_env_set(response, "cookies", empty);
  }
  SEXP ctx = PROTECT(ciro_new_env());
  ciro_env_set(response, "context", ctx);
  UNPROTECT(1);
  if (!Rf_isNull(ciro_env_get(response, "encode"))) {
    ciro_env_set(response, "encode", R_NilValue);
  }
  if (!Rf_isNull(ciro_env_get(response, "stream"))) {
    ciro_env_set(response, "stream", R_NilValue);
  }
  return;
}

// [[Rcpp::export(rng = false)]]
void cpp_reset_response(SEXP response, SEXP content_type,
                        std::string server_header) {
  reset_response_impl(response, content_type, server_header);
  return;
}

// Builds a named character vector of wire headers. Returns NULL if a header
// value is not a character vector (the R fallback in convert_response()),
// otherwise the caller must PROTECT the result until used.
static SEXP build_wire_headers(SEXP headers_sexp, SEXP content_type, bool empty_body,
                               int status_code) {
  std::vector<std::string> hnames;
  std::vector<std::string> hvalues;
  if (!Rf_isNull(headers_sexp) && TYPEOF(headers_sexp) == VECSXP) {
    R_xlen_t n = XLENGTH(headers_sexp);
    SEXP names_attr = Rf_getAttrib(headers_sexp, R_NamesSymbol);
    if (TYPEOF(names_attr) == STRSXP && XLENGTH(names_attr) == n) {
      for (R_xlen_t i = 0; i < n; ++i) {
        SEXP nm = STRING_ELT(names_attr, i);
        if (nm == NA_STRING) continue;
        std::string hname = CHAR(nm);
        if (!is_valid_header_token(hname)) {
          return R_NilValue;
        }
        SEXP vsexp = VECTOR_ELT(headers_sexp, i);
        if (TYPEOF(vsexp) != STRSXP) {
          return R_NilValue;
        }
        std::string joined;
        R_xlen_t klen = XLENGTH(vsexp);
        for (R_xlen_t k = 0; k < klen; ++k) {
          if (k > 0) joined += ", ";
          SEXP v0 = STRING_ELT(vsexp, k);
          if (v0 != NA_STRING) {
            std::string gv = CHAR(v0);
            if (has_invalid_header_value_char(gv)) {
              return R_NilValue;
            }
            joined += gv;
          }
        }
        hnames.push_back(hname);
        hvalues.push_back(joined);
      }
    }
  }
  bool has_ct_header = false;
  for (auto &name : hnames) {
    std::string lower = name;
    for (auto &c : lower) c = static_cast<char>(std::tolower(c));
    if (lower == "content-type") {
      has_ct_header = true;
      break;
    }
  }
  if (!has_ct_header && TYPEOF(content_type) == STRSXP && XLENGTH(content_type) > 0) {
    SEXP c0 = STRING_ELT(content_type, 0);
    if (c0 != NA_STRING) {
      std::string ct = CHAR(c0);
      if (has_invalid_header_value_char(ct)) {
        return R_NilValue;
      }
      hnames.insert(hnames.begin(), "Content-Type");
      hvalues.insert(hvalues.begin(), ct);
    }
  }
  bool body_forbidden = status_code < 200 || status_code == 204 || status_code == 304;
  if (empty_body && !body_forbidden) {
    hnames.push_back("Content-Length");
    hvalues.push_back("0");
  }
  SEXP out = PROTECT(Rf_allocVector(STRSXP, hnames.size()));
  SEXP out_names = PROTECT(Rf_allocVector(STRSXP, hnames.size()));
  for (std::size_t i = 0; i < hnames.size(); ++i) {
    SET_STRING_ELT(out, i, Rf_mkCharLenCE(hvalues[i].data(), hvalues[i].size(), CE_UTF8));
    SET_STRING_ELT(out_names, i, Rf_mkCharLenCE(hnames[i].data(), hnames[i].size(), CE_UTF8));
  }
  Rf_setAttrib(out, R_NamesSymbol, out_names);
  UNPROTECT(2);
  return out;
}

// [[Rcpp::export(rng = false)]]
SEXP cpp_wire_response(SEXP response) {
  if (!Rf_isNull(ciro_env_get(response, "stream"))) {
    return R_NilValue;
  }
  SEXP cookies_sexp = ciro_env_get(response, "cookies");
  if (!Rf_isNull(cookies_sexp) && XLENGTH(cookies_sexp) > 0) {
    return R_NilValue;
  }
  SEXP body = ciro_env_get(response, "body");
  if (Rf_isNull(body)) {
    body = shared_empty_str();
  } else if (TYPEOF(body) == STRSXP) {
    if (!Rf_isNull(Rf_getAttrib(body, R_NamesSymbol))) {
      return R_NilValue;
    }
  } else if (TYPEOF(body) != RAWSXP) {
    return R_NilValue;
  }
  SEXP headers_sexp = ciro_env_get(response, "headers");
  if (!(Rf_isNull(headers_sexp) || TYPEOF(headers_sexp) == VECSXP)) {
    return R_NilValue;
  }
  SEXP content_type = ciro_env_get(response, "content_type");
  SEXP status_sexp = ciro_env_get(response, "status_code");
  int status_code = 200;
  if (TYPEOF(status_sexp) == INTSXP && XLENGTH(status_sexp) > 0) {
    int sv = INTEGER(status_sexp)[0];
    if (sv != NA_INTEGER) status_code = sv;
  } else if (TYPEOF(status_sexp) == REALSXP && XLENGTH(status_sexp) > 0) {
    double sv = REAL(status_sexp)[0];
    if (R_FINITE(sv) && sv == std::floor(sv) && sv >= 100 && sv <= 599) {
      status_code = static_cast<int>(sv);
    }
  }
  if (status_code < 200 || status_code == 204 || status_code == 304) {
    body = shared_empty_str();
  }
  bool empty_body =
    (TYPEOF(body) == RAWSXP && XLENGTH(body) == 0) ||
    (TYPEOF(body) == STRSXP && XLENGTH(body) == 0) ||
    (TYPEOF(body) == STRSXP && XLENGTH(body) == 1 &&
     STRING_ELT(body, 0) != NA_STRING && CHAR(STRING_ELT(body, 0))[0] == '\0');
  // sanity: reject non-string scalar headers by falling into generic path? The
  // R convert_response handles unusual header values; keep cached path only
  // for the standard template headers.
  SEXP out_headers = R_NilValue;
  bool out_protected = false;
  if (!empty_body && headers_sexp == reset_cached_headers &&
      TYPEOF(content_type) == STRSXP && XLENGTH(content_type) > 0) {
    if (wire_cached_headers != NULL && wire_cached_ct == content_type &&
        wire_cached_src == headers_sexp) {
      out_headers = wire_cached_headers;
    } else {
      SEXP built = PROTECT(build_wire_headers(headers_sexp, content_type, false, status_code));
      if (Rf_isNull(built)) {
        UNPROTECT(1);
        return R_NilValue;
      }
      R_PreserveObject(built);
      if (wire_cached_headers != NULL) R_ReleaseObject(wire_cached_headers);
      if (wire_cached_ct != NULL) R_ReleaseObject(wire_cached_ct);
      wire_cached_headers = built;
      wire_cached_ct = content_type;
      R_PreserveObject(content_type);
      wire_cached_src = headers_sexp;
      UNPROTECT(1);
      out_headers = wire_cached_headers;
    }
  } else {
    out_headers = PROTECT(build_wire_headers(headers_sexp, content_type, empty_body, status_code));
    if (Rf_isNull(out_headers)) {
      UNPROTECT(1);
      return R_NilValue;
    }
    out_protected = true;
  }
  List res = List::create(
    _["status"] = status_code,
    _["headers"] = out_headers,
    _["body"] = body
  );
  if (out_protected) UNPROTECT(1);
  return res;
}
