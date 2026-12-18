#include <Rcpp.h>
#include <string>
#include <vector>
#include <cstdlib>
#include <random>
#include <cstdio>
#include <cstring>
#include "fast_env.h"

using namespace Rcpp;

// implemented in url_decode.cpp / parse_multipart.cpp / parse_cookies.cpp
std::string url_decode_one(const std::string &value);
std::string cpp_parse_multipart_boundary(const std::string &content_type);
Rcpp::List cpp_parse_multipart_body(Rcpp::RawVector body, const char *boundary);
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
  SEXP call = PROTECT(Rf_lang4(fun, Rf_ScalarLogical(FALSE), R_EmptyEnv, Rf_ScalarInteger(29)));
  SEXP env = Rf_eval(call, R_BaseEnv);
  UNPROTECT(1);
  return env;
#endif
}

SEXP nil_if_empty(const CharacterVector &x) {
  if (x.size() == 0) {
    return R_NilValue;
  }
  return x;
}

List parse_urlencoded(const std::string &s) {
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
      if (!key.empty() && !val.empty()) {
        keys.push_back(key);
        values.push_back(val);
      }
    }
    if (amp == std::string::npos) break;
    pos = amp + 1;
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

SEXP parse_headers_fast(SEXP headers_sexp, SEXP split_names_sexp) {
  SEXP empty = shared_empty_list();
  if (Rf_isNull(headers_sexp) || TYPEOF(headers_sexp) != STRSXP ||
      XLENGTH(headers_sexp) == 0) {
    return empty;
  }
  const R_xlen_t n = XLENGTH(headers_sexp);
  SEXP out = PROTECT(Rf_allocVector(VECSXP, n));
  SEXP names = PROTECT(Rf_allocVector(STRSXP, n));
  SEXP hnames = Rf_getAttrib(headers_sexp, R_NamesSymbol);
  const R_xlen_t n_split = (TYPEOF(split_names_sexp) == STRSXP)
    ? XLENGTH(split_names_sexp) : 0;
  for (R_xlen_t i = 0; i < n; ++i) {
    SEXP nm = (!Rf_isNull(hnames) && TYPEOF(hnames) == STRSXP)
      ? STRING_ELT(hnames, i) : R_NilValue;
    SEXP name_charsxp;
    if (nm == R_NilValue || nm == NA_STRING) {
      name_charsxp = Rf_mkChar("");
    } else {
      const char *name_s = CHAR(nm);
      bool has_upper = false;
      for (const char *p = name_s; *p; ++p) {
        if (*p >= 'A' && *p <= 'Z') {
          has_upper = true;
          break;
        }
      }
      if (!has_upper) {
        name_charsxp = nm;
      } else {
        std::string lower(name_s);
        for (auto &c : lower) {
          if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
        }
        name_charsxp = Rf_mkCharLenCE(lower.data(), lower.size(), CE_UTF8);
      }
    }
    SET_STRING_ELT(names, i, name_charsxp);
    SEXP value = STRING_ELT(headers_sexp, i);
    bool split = false;
    if (n_split > 0) {
      const char *nm_c = CHAR(name_charsxp);
      for (R_xlen_t j = 0; j < n_split; ++j) {
        SEXP sp = STRING_ELT(split_names_sexp, j);
        if (sp != NA_STRING && strcmp(nm_c, CHAR(sp)) == 0) {
          split = true;
          break;
        }
      }
    }
    if (split && value != NA_STRING) {
      const char *val_s = CHAR(value);
      if (strchr(val_s, ',') != NULL) {
        std::vector<std::string> parts;
        std::string val(val_s);
        std::size_t pos = 0;
        while (pos <= val.size()) {
          std::size_t comma = val.find(',', pos);
          std::string part = (comma == std::string::npos)
            ? val.substr(pos) : val.substr(pos, comma - pos);
          std::size_t b = part.find_first_not_of(" \t");
          std::size_t e = part.find_last_not_of(" \t");
          if (b != std::string::npos) {
            parts.push_back(part.substr(b, e - b + 1));
          }
          if (comma == std::string::npos) break;
          pos = comma + 1;
        }
        CharacterVector vec(parts.size());
        for (std::size_t k = 0; k < parts.size(); ++k) vec[k] = parts[k];
        SET_VECTOR_ELT(out, i, vec.get__());
        continue;
      }
    }
    SET_VECTOR_ELT(out, i, Rf_ScalarString(value));
  }
  Rf_setAttrib(out, R_NamesSymbol, names);
  UNPROTECT(2);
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

// [[Rcpp::export(rng = false)]]
std::string cpp_new_request_id() {
  return ciro_request_id();
}

static SEXP req_field(SEXP req_sexp, const char *name) {
  if (TYPEOF(req_sexp) == VECSXP) {
    SEXP names = Rf_getAttrib(req_sexp, R_NamesSymbol);
    if (!Rf_isNull(names)) {
      R_xlen_t n = XLENGTH(req_sexp);
      for (R_xlen_t i = 0; i < n; ++i) {
        SEXP nm = STRING_ELT(names, i);
        if (nm != NA_STRING && strcmp(CHAR(nm), name) == 0) {
          return VECTOR_ELT(req_sexp, i);
        }
      }
    }
    return R_NilValue;
  }
  if (TYPEOF(req_sexp) == ENVSXP) {
    Environment req_env(req_sexp);
    if (!req_env.exists(std::string(name))) {
      return R_NilValue;
    }
    return req_env.get(std::string(name));
  }
  return R_NilValue;
}

static bool header_names_match(SEXP list_sexp, SEXP raw_headers, SEXP raw_names) {
  if (TYPEOF(list_sexp) != VECSXP) return false;
  if (TYPEOF(raw_headers) != STRSXP) return false;
  R_xlen_t n = XLENGTH(raw_headers);
  if (XLENGTH(list_sexp) != n) return false;
  SEXP lnames = Rf_getAttrib(list_sexp, R_NamesSymbol);
  if (Rf_isNull(lnames) || TYPEOF(lnames) != STRSXP || XLENGTH(lnames) != n) {
    return false;
  }
  if (Rf_isNull(raw_names) || TYPEOF(raw_names) != STRSXP || XLENGTH(raw_names) != n) {
    return false;
  }
  for (R_xlen_t i = 0; i < n; ++i) {
    SEXP rn = STRING_ELT(raw_names, i);
    SEXP ln = STRING_ELT(lnames, i);
    if (ln == NA_STRING) return false;
    const char *rs = (rn == R_NilValue || rn == NA_STRING) ? "" : CHAR(rn);
    const char *ls = CHAR(ln);
    std::size_t pos = 0;
    for (;; ++pos) {
      char c = rs[pos];
      if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
      if (c != ls[pos]) return false;
      if (c == '\0') break;
    }
  }
  return true;
}

static bool is_split_header(const char *name, SEXP split_names_sexp) {
  if (TYPEOF(split_names_sexp) != STRSXP) return false;
  R_xlen_t n = XLENGTH(split_names_sexp);
  for (R_xlen_t j = 0; j < n; ++j) {
    SEXP sp = STRING_ELT(split_names_sexp, j);
    if (sp != NA_STRING && strcmp(name, CHAR(sp)) == 0) return true;
  }
  return false;
}

// returns a (possibly reused) CharacterVector; caller must PROTECT the result
// until stored. If reuse_old is true, old_el may be returned as is.
static SEXP split_header_value(SEXP old_el, const char *val, bool *reused) {
  *reused = false;
  R_xlen_t count = 0;
  {
    std::size_t pos = 0;
    std::size_t len = strlen(val);
    while (pos <= len) {
      std::size_t comma = pos;
      while (comma < len && val[comma] != ',') ++comma;
      std::size_t b = pos, e = comma;
      while (b < e && (val[b] == ' ' || val[b] == '\t')) ++b;
      while (e > b && (val[e - 1] == ' ' || val[e - 1] == '\t')) --e;
      if (e > b) ++count;
      if (comma >= len) break;
      pos = comma + 1;
    }
  }
  if (TYPEOF(old_el) == STRSXP && XLENGTH(old_el) == count) {
    std::size_t pos = 0;
    std::size_t len = strlen(val);
    R_xlen_t idx = 0;
    bool same = true;
    while (pos <= len && same) {
      std::size_t comma = pos;
      while (comma < len && val[comma] != ',') ++comma;
      std::size_t b = pos, e = comma;
      while (b < e && (val[b] == ' ' || val[b] == '\t')) ++b;
      while (e > b && (val[e - 1] == ' ' || val[e - 1] == '\t')) --e;
      if (e > b) {
        SEXP el = STRING_ELT(old_el, idx++);
        if (el == NA_STRING) {
          same = false;
        } else {
          const char *es = CHAR(el);
          std::size_t elen = strlen(es);
          if (elen != e - b || memcmp(es, val + b, elen) != 0) same = false;
        }
      }
      if (comma >= len) break;
      pos = comma + 1;
    }
    if (same) {
      *reused = true;
      return old_el;
    }
  }
  SEXP vec = PROTECT(Rf_allocVector(STRSXP, count));
  std::size_t pos = 0;
  std::size_t len = strlen(val);
  R_xlen_t idx = 0;
  while (pos <= len) {
    std::size_t comma = pos;
    while (comma < len && val[comma] != ',') ++comma;
    std::size_t b = pos, e = comma;
    while (b < e && (val[b] == ' ' || val[b] == '\t')) ++b;
    while (e > b && (val[e - 1] == ' ' || val[e - 1] == '\t')) --e;
    if (e > b) {
      SET_STRING_ELT(vec, idx++, Rf_mkCharLenCE(val + b, e - b, CE_UTF8));
    }
    if (comma >= len) break;
    pos = comma + 1;
  }
  UNPROTECT(1);
  return vec;
}

// Updates a pooled Request$headers list in place when the header names match,
// returning the (possibly new) headers SEXP. Caller must PROTECT the result.
static SEXP fill_headers(SEXP prev_headers, SEXP raw_headers, SEXP split_names_sexp,
                         bool *has_ct, std::string *content_type,
                         SEXP *cookie_el) {
  *has_ct = false;
  content_type->clear();
  *cookie_el = R_NilValue;
  if (Rf_isNull(raw_headers) || TYPEOF(raw_headers) != STRSXP ||
      XLENGTH(raw_headers) == 0) {
    return shared_empty_list();
  }
  SEXP raw_names = Rf_getAttrib(raw_headers, R_NamesSymbol);
  if (!Rf_isNull(raw_names) && header_names_match(prev_headers, raw_headers, raw_names)) {
    SEXP lnames = Rf_getAttrib(prev_headers, R_NamesSymbol);
    R_xlen_t n = XLENGTH(raw_headers);
    for (R_xlen_t i = 0; i < n; ++i) {
      const char *name_c = CHAR(STRING_ELT(lnames, i));
      SEXP rv = STRING_ELT(raw_headers, i);
      bool split = is_split_header(name_c, split_names_sexp);
      if (split && rv != NA_STRING && strchr(CHAR(rv), ',') != NULL) {
        bool reused = false;
        SEXP old_el = VECTOR_ELT(prev_headers, i);
        SEXP vec = PROTECT(split_header_value(old_el, CHAR(rv), &reused));
        if (!reused) {
          SET_VECTOR_ELT(prev_headers, i, vec);
        }
        UNPROTECT(1);
        if (strcmp(name_c, "cookie") == 0) {
          *cookie_el = VECTOR_ELT(prev_headers, i);
        }
      } else {
        SEXP old_el = VECTOR_ELT(prev_headers, i);
        SEXP new_el;
        if (TYPEOF(old_el) == STRSXP && XLENGTH(old_el) == 1 &&
            STRING_ELT(old_el, 0) == rv && rv != NA_STRING) {
          new_el = old_el;
        } else {
          new_el = PROTECT(Rf_ScalarString(rv));
          SET_VECTOR_ELT(prev_headers, i, new_el);
          UNPROTECT(1);
          new_el = VECTOR_ELT(prev_headers, i);
        }
        (void)new_el;
        if (strcmp(name_c, "cookie") == 0) {
          *cookie_el = VECTOR_ELT(prev_headers, i);
        }
      }
      if (strcmp(name_c, "content-type") == 0) {
        // mirrors header_value(): first element of the parsed (possibly
        // split) header value
        SEXP el = VECTOR_ELT(prev_headers, i);
        if (TYPEOF(el) == STRSXP && XLENGTH(el) > 0) {
          SEXP c0 = STRING_ELT(el, 0);
          if (c0 != NA_STRING) {
            *has_ct = true;
            *content_type = CHAR(c0);
          }
        }
      }
    }
    return prev_headers;
  }
  // fallback: parse fresh headers list
  SEXP parsed = PROTECT(parse_headers_fast(raw_headers, split_names_sexp));
  SEXP hnames = Rf_getAttrib(parsed, R_NamesSymbol);
  if (!Rf_isNull(hnames)) {
    R_xlen_t hn = XLENGTH(hnames);
    for (R_xlen_t i = 0; i < hn; ++i) {
      const char *nm = CHAR(STRING_ELT(hnames, i));
      if (strcmp(nm, "content-type") == 0) {
        SEXP el = VECTOR_ELT(parsed, i);
        if (TYPEOF(el) == STRSXP && XLENGTH(el) > 0) {
          SEXP c0 = STRING_ELT(el, 0);
          if (c0 != NA_STRING) {
            *has_ct = true;
            *content_type = CHAR(c0);
          }
        }
      } else if (strcmp(nm, "cookie") == 0) {
        *cookie_el = VECTOR_ELT(parsed, i);
      }
    }
  }
  UNPROTECT(1);
  return parsed;
}

// [[Rcpp::export(rng = false)]]
void cpp_set_request(SEXP request, SEXP req_sexp,
                     SEXP headers_to_split_sexp) {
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

  bool has_ct = false;
  std::string content_type;
  SEXP cookie_el = R_NilValue;
  SEXP prev_headers = ciro_env_get(request, "headers");
  SEXP parsed_headers = PROTECT(fill_headers(
    prev_headers, headers_sexp, headers_to_split_sexp,
    &has_ct, &content_type, &cookie_el
  ));

  SEXP empty = shared_empty_list();
  assign_string_if_changed(request, "path", path);
  assign_string_if_changed(request, "method", method);
  if (prev_headers != parsed_headers) {
    ciro_env_set(request, "headers", parsed_headers);
  }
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
    if (content_type == "application/x-www-form-urlencoded") {
      RawVector body(body_sexp);
      std::string form(reinterpret_cast<const char *>(body.begin()), body.size());
      List parameters_body = parse_urlencoded(form);
      if (parameters_body.size() > 0) {
        ciro_env_set(request, "parameters_body", parameters_body.get__());
        body_assigned = true;
      }
    } else if (content_type.rfind("multipart/form-data", 0) == 0) {
      RawVector body(body_sexp);
      std::string boundary = cpp_parse_multipart_boundary(content_type);
      List mp = cpp_parse_multipart_body(body, boundary.c_str());
      List parameters_body;
      List files;
      if (!Rf_isNull(mp) && !Rf_isNull(mp["values"]) && XLENGTH(mp["values"]) > 0) {
        List values = as<List>(mp["values"]);
        SEXP vnames = values.attr("names");
        CharacterVector kb, vb;
        for (R_xlen_t i = 0; i < values.size(); ++i) {
          SEXP el = values[i];
          if (Rf_isNull(el) || TYPEOF(el) != STRSXP || XLENGTH(el) < 1) continue;
          std::string key = as<std::string>(STRING_ELT(vnames, i));
          std::string val = as<std::string>(STRING_ELT(el, 0));
          if (!key.empty() && !val.empty()) {
            kb.push_back(url_decode_one(key));
            vb.push_back(url_decode_one(val));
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
        CharacterVector out_vals(nv + nf);
        CharacterVector out_names(nv + nf);
        for (R_xlen_t i = 0; i < nv; ++i) {
          SEXP el = parameters_body[i];
          if (TYPEOF(el) == STRSXP && XLENGTH(el) > 0) {
            out_vals[i] = as<std::string>(STRING_ELT(el, 0));
          }
          if (!Rf_isNull(pb_names)) {
            out_names[i] = as<std::string>(STRING_ELT(pb_names, i));
          }
        }
        for (R_xlen_t j = 0; j < nf; ++j) {
          List file = as<List>(files[j]);
          SEXP fn = file["filename"];
          out_vals[nv + j] = url_decode_one(as<std::string>(fn));
          out_names[nv + j] = url_decode_one(as<std::string>(STRING_ELT(fnames, j)));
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
static SEXP build_wire_headers(SEXP headers_sexp, SEXP content_type, bool empty_body) {
  std::vector<std::string> hnames;
  std::vector<std::string> hvalues;
  if (!Rf_isNull(headers_sexp) && TYPEOF(headers_sexp) == VECSXP) {
    R_xlen_t n = XLENGTH(headers_sexp);
    SEXP names_attr = Rf_getAttrib(headers_sexp, R_NamesSymbol);
    if (!Rf_isNull(names_attr)) {
      for (R_xlen_t i = 0; i < n; ++i) {
        SEXP nm = STRING_ELT(names_attr, i);
        if (nm == NA_STRING) continue;
        SEXP vsexp = VECTOR_ELT(headers_sexp, i);
        if (TYPEOF(vsexp) != STRSXP) {
          return R_NilValue;
        }
        std::string joined;
        R_xlen_t klen = XLENGTH(vsexp);
        for (R_xlen_t k = 0; k < klen; ++k) {
          if (k > 0) joined += ", ";
          SEXP v0 = STRING_ELT(vsexp, k);
          if (v0 != NA_STRING) joined += CHAR(v0);
        }
        hnames.push_back(CHAR(nm));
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
      hnames.insert(hnames.begin(), "Content-Type");
      hvalues.insert(hvalues.begin(), CHAR(c0));
    }
  }
  if (empty_body) {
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
      SEXP built = PROTECT(build_wire_headers(headers_sexp, content_type, false));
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
    out_headers = PROTECT(build_wire_headers(headers_sexp, content_type, empty_body));
    if (Rf_isNull(out_headers)) {
      UNPROTECT(1);
      return R_NilValue;
    }
    out_protected = true;
  }
  SEXP res = List::create(
    _["status"] = status_code,
    _["headers"] = out_headers,
    _["body"] = body
  );
  if (out_protected) UNPROTECT(1);
  return res;
}
