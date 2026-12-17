#include <Rcpp.h>
#include <string>
#include <vector>
#include <cstdlib>
#include <random>
#include <cstdio>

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

List parse_headers(const CharacterVector &headers,
                   const CharacterVector &split_names) {
  const R_xlen_t n = headers.size();
  List out(n);
  CharacterVector names(n);
  SEXP hnames = headers.attr("names");
  const bool has_names = !Rf_isNull(hnames);
  for (R_xlen_t i = 0; i < n; ++i) {
    std::string name;
    if (has_names) {
      name = as<std::string>(STRING_ELT(hnames, i));
    }
    for (auto &c : name) c = static_cast<char>(std::tolower(c));
    SEXP value = STRING_ELT(headers, i);
    std::string val = as<std::string>(value);
    bool split = false;
    for (R_xlen_t j = 0; j < split_names.size(); ++j) {
      if (name == as<std::string>(split_names[j])) {
        split = true;
        break;
      }
    }
    if (split && val.find(',') != std::string::npos) {
      std::vector<std::string> parts;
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
      out[i] = vec;
    } else {
      out[i] = val;
    }
    names[i] = name;
  }
  out.attr("names") = names;
  return out;
}

std::string header_value(const List &headers, const std::string &name, bool *found) {
  SEXP hnames = headers.attr("names");
  if (Rf_isNull(hnames)) {
    *found = false;
    return std::string();
  }
  const R_xlen_t n = headers.size();
  for (R_xlen_t i = 0; i < n; ++i) {
    if (as<std::string>(STRING_ELT(hnames, i)) == name) {
      SEXP el = headers[i];
      if (TYPEOF(el) == STRSXP && XLENGTH(el) > 0) {
        *found = true;
        return as<std::string>(STRING_ELT(el, 0));
      }
    }
  }
  *found = false;
  return std::string();
}

} // namespace

// [[Rcpp::export(rng = false)]]
List cpp_parse_request(SEXP uri_sexp, SEXP method_sexp, SEXP headers_sexp,
                       SEXP body_sexp, SEXP headers_to_split_sexp) {
  std::string uri = as<std::string>(uri_sexp);
  std::string method = as<std::string>(method_sexp);

  CharacterVector headers;
  if (!Rf_isNull(headers_sexp)) {
    headers = as<CharacterVector>(headers_sexp);
  }
  RawVector body;
  if (!Rf_isNull(body_sexp)) {
    if (TYPEOF(body_sexp) == RAWSXP) {
      body = as<RawVector>(body_sexp);
    }
  }
  CharacterVector headers_to_split;
  if (!Rf_isNull(headers_to_split_sexp)) {
    headers_to_split = as<CharacterVector>(headers_to_split_sexp);
  }

  std::size_t qpos = uri.find('?');
  std::string path = (qpos == std::string::npos) ? uri : uri.substr(0, qpos);
  std::string qs = (qpos == std::string::npos) ? std::string() : uri.substr(qpos + 1);

  List parsed_headers = parse_headers(headers, headers_to_split);

  bool has_ct = false;
  std::string content_type = header_value(parsed_headers, "content-type", &has_ct);

  List parameters_query;
  if (!qs.empty()) {
    parameters_query = parse_urlencoded(qs);
  }

  List parameters_body;
  List files;
  if (body.size() > 0 && has_ct) {
    if (content_type == "application/x-www-form-urlencoded") {
      std::string form(reinterpret_cast<const char *>(body.begin()), body.size());
      parameters_body = parse_urlencoded(form);
    } else if (content_type.rfind("multipart/form-data", 0) == 0) {
      std::string boundary = cpp_parse_multipart_boundary(content_type);
      List mp = cpp_parse_multipart_body(body, boundary.c_str());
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
    }
  }

  List cookies;
  SEXP cookie_el = R_NilValue;
  {
    SEXP hnames = parsed_headers.attr("names");
    if (!Rf_isNull(hnames)) {
      for (R_xlen_t i = 0; i < parsed_headers.size(); ++i) {
        if (as<std::string>(STRING_ELT(hnames, i)) == "cookie") {
          cookie_el = parsed_headers[i];
          break;
        }
      }
    }
  }
  if (!Rf_isNull(cookie_el)) {
    CharacterVector cookie_vec = as<CharacterVector>(cookie_el);
    std::string cookie;
    for (R_xlen_t i = 0; i < cookie_vec.size(); ++i) {
      if (i > 0) cookie += "; ";
      cookie += as<std::string>(STRING_ELT(cookie_vec, i));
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
    cookies = cpp_parse_cookies(input);
  }

  SEXP body_out = Rf_isNull(body_sexp) ? (SEXP) RawVector(0) : body_sexp;

  return List::create(
    _["path"] = path,
    _["method"] = method,
    _["headers"] = parsed_headers,
    _["content_type"] = has_ct ? Rf_mkString(content_type.c_str()) : R_NilValue,
    _["body"] = body_out,
    _["parameters_query"] = parameters_query,
    _["parameters_body"] = parameters_body,
    _["files"] = files,
    _["cookies"] = cookies
  );
}

// [[Rcpp::export(rng = false)]]
void cpp_fill_request(Environment request, List parsed) {
  request.assign("path", parsed["path"]);
  request.assign("method", parsed["method"]);
  request.assign("headers", parsed["headers"]);
  request.assign("content_type", parsed["content_type"]);
  request.assign("body", parsed["body"]);
  request.assign("parameters_query", parsed["parameters_query"]);
  request.assign("parameters_body", parsed["parameters_body"]);
  request.assign("parameters_path", List::create());
  request.assign("files", parsed["files"]);
  request.assign("cookies", parsed["cookies"]);
  request.assign("decode", R_NilValue);
  request.assign("context", ciro_new_env());
  Environment enclos = request[".__enclos_env__"];
  if (!Rf_isNull(enclos.get("private"))) {
    Environment priv = enclos["private"];
    priv.assign("request_id", ciro_request_id());
  }
  return;
}

// [[Rcpp::export(rng = false)]]
void cpp_reset_response(Environment response, std::string content_type,
                        std::string server_header) {
  List headers = List::create(_["Server"] = server_header);
  response.assign("body", R_NilValue);
  response.assign("content_type", content_type);
  response.assign("headers", headers);
  response.assign("status_code", 200L);
  response.assign("cookies", List::create());
  response.assign("context", ciro_new_env());
  response.assign("encode", R_NilValue);
  response.assign("stream", R_NilValue);
  return;
}

// [[Rcpp::export(rng = false)]]
SEXP cpp_wire_response(Environment response) {
  SEXP cookies_sexp = response.get("cookies");
  if (!Rf_isNull(cookies_sexp) && XLENGTH(cookies_sexp) > 0) {
    return R_NilValue;
  }

  SEXP body = response.get("body");
  if (Rf_isNull(body)) {
    body = CharacterVector(0);
  } else if (TYPEOF(body) == STRSXP) {
    SEXP body_names = Rf_getAttrib(body, R_NamesSymbol);
    if (!Rf_isNull(body_names)) {
      return R_NilValue;
    }
  } else if (TYPEOF(body) != RAWSXP) {
    return R_NilValue;
  }

  CharacterVector content_type = as<CharacterVector>(response.get("content_type"));
  List headers_list = as<List>(response.get("headers"));
  IntegerVector status = as<IntegerVector>(response.get("status_code"));

  std::vector<std::string> hnames;
  std::vector<std::string> hvalues;
  SEXP names_attr = headers_list.attr("names");
  for (R_xlen_t i = 0; i < headers_list.size(); ++i) {
    if (Rf_isNull(names_attr)) break;
    std::string name = as<std::string>(STRING_ELT(names_attr, i));
    SEXP vsexp = headers_list[i];
    if (TYPEOF(vsexp) != STRSXP) {
      return R_NilValue;
    }
    CharacterVector value = as<CharacterVector>(vsexp);
    std::string joined;
    for (R_xlen_t k = 0; k < value.size(); ++k) {
      if (k > 0) joined += ", ";
      joined += as<std::string>(value[k]);
    }
    hnames.push_back(name);
    hvalues.push_back(joined);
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
  if (!has_ct_header && content_type.size() > 0 && !CharacterVector::is_na(content_type[0])) {
    hnames.insert(hnames.begin(), "Content-Type");
    hvalues.insert(hvalues.begin(), as<std::string>(content_type[0]));
  }

  const bool empty_body =
    (TYPEOF(body) == RAWSXP && XLENGTH(body) == 0) ||
    (TYPEOF(body) == STRSXP && XLENGTH(body) == 0) ||
    (TYPEOF(body) == STRSXP && XLENGTH(body) == 1 && as<std::string>(STRING_ELT(body, 0)).empty());
  if (empty_body) {
    hnames.push_back("Content-Length");
    hvalues.push_back("0");
  }

  CharacterVector out_headers(hnames.size());
  CharacterVector out_names(hnames.size());
  for (std::size_t i = 0; i < hnames.size(); ++i) {
    out_headers[i] = hvalues[i];
    out_names[i] = hnames[i];
  }
  out_headers.attr("names") = out_names;

  int status_code = 200L;
  if (status.size() > 0 && !IntegerVector::is_na(status[0])) {
    status_code = status[0];
  }

  return List::create(
    _["status"] = status_code,
    _["headers"] = out_headers,
    _["body"] = body
  );
}
