#include <Rcpp.h>
#include <cstring>
#include <unordered_map>
#include <string>
#include "nonstd/string_view.hpp"
#include "utils.h"

std::string strip_quotes(std::string s) {
  str_trim(s);
  if (s.size() > 1 &&
      ((s.front() == '"' && s.back() == '"') ||
       (s.front() == '\'' && s.back() == '\''))) {
    s.erase(0, 1);
    s.erase(s.size() - 1);
  }
  return s;
}

struct MultipartFile {
  std::string filename;
  std::string content_type;
  std::size_t offset = 0;
  std::size_t length = 0;
};

using sv = nonstd::string_view;
using sv_t = nonstd::string_view::size_type;
using MultipartItems = std::unordered_map<std::string, std::string>;
using MultipartFiles = std::unordered_map<std::string, MultipartFile>;

namespace Rcpp {
  template <>
  SEXP wrap(const MultipartFile& x) {
    Rcpp::List res = Rcpp::List::create(
      Rcpp::Named("filename") = x.filename,
      Rcpp::Named("content_type") = x.content_type,
      Rcpp::Named("offset") = x.offset,
      Rcpp::Named("length") = x.length
    );
    return res;
  }
}

static std::string to_lower_copy(const std::string& x) {
  std::string out = x;
  str_lower(out);
  return out;
}

static std::string mime_header_value(sv headers, const std::string& wanted) {
  sv_t pos = 0;
  while (pos <= headers.size()) {
    sv_t eol = headers.find("\r\n", pos);
    sv_t line_end = (eol == sv::npos) ? headers.size() : eol;
    sv line = headers.substr(pos, line_end - pos);
    sv_t colon = line.find(':');
    if (colon != sv::npos) {
      std::string name(line.substr(0, colon).data(), colon);
      str_trim(name);
      str_lower(name);
      if (name == wanted) {
        std::string value(line.substr(colon + 1).data(), line.size() - colon - 1);
        str_trim(value);
        return value;
      }
    }
    if (eol == sv::npos) break;
    pos = eol + 2;
  }
  return std::string();
}

static bool header_param(const std::string& header, const std::string& wanted,
                         std::string& out) {
  std::string lower_header = to_lower_copy(header);
  std::string lower_wanted = to_lower_copy(wanted);
  std::size_t search = 0;
  while ((search = lower_header.find(lower_wanted, search)) != std::string::npos) {
    bool boundary_before = (search == 0) ||
      lower_header[search - 1] == ';' || lower_header[search - 1] == ' ' ||
      lower_header[search - 1] == '\t';
    std::size_t after = search + lower_wanted.size();
    while (after < header.size() && (header[after] == ' ' || header[after] == '\t')) {
      ++after;
    }
    if (boundary_before && after < header.size() && header[after] == '=') {
      std::size_t i = after + 1;
      while (i < header.size() && (header[i] == ' ' || header[i] == '\t')) ++i;
      if (i < header.size() && (header[i] == '"' || header[i] == '\'')) {
        char quote = header[i++];
        std::string value;
        while (i < header.size() && header[i] != quote) {
          if (header[i] == '\\' && i + 1 < header.size()) {
            ++i;
          }
          value.push_back(header[i++]);
        }
        out = value;
        return true;
      }
      std::size_t end = header.find(';', i);
      std::string value = (end == std::string::npos)
        ? header.substr(i) : header.substr(i, end - i);
      str_trim(value);
      out = value;
      return true;
    }
    search = after;
  }
  return false;
}

static void parse_multipart_block(sv block, std::size_t block_offset,
                                  MultipartFiles& files,
                                  MultipartItems& values) {
  sv_t sep = block.find("\r\n\r\n");
  if (sep == sv::npos) {
    return;
  }
  sv headers = block.substr(0, sep);
  sv content = block.substr(sep + 4);

  std::string name;
  std::string filename;
  std::string cdisp = mime_header_value(headers, "content-disposition");
  if (cdisp.empty() || !header_param(cdisp, "name", name)) {
    return;
  }
  bool has_filename = header_param(cdisp, "filename", filename);
  std::string filename_star;
  if (header_param(cdisp, "filename*", filename_star)) {
    std::size_t q1 = filename_star.find('\'');
    if (q1 != std::string::npos) {
      std::size_t q2 = filename_star.find('\'', q1 + 1);
      if (q2 != std::string::npos) {
        filename_star = filename_star.substr(q2 + 1);
      }
    }
    if (!filename_star.empty()) {
      filename = filename_star;
      has_filename = true;
    }
  }
  if (has_filename && !filename.empty()) {
    MultipartFile form_file;
    form_file.filename = filename;
    std::string ctype = mime_header_value(headers, "content-type");
    form_file.content_type = ctype.empty() ? "text/plain" : ctype;
    form_file.offset = block_offset + sep + 4 + 1; // raw_slice expects 1-based
    form_file.length = content.size();
    files.emplace(name, form_file);
  } else {
    values.emplace(name, std::string(content.data(), content.size()));
  }
}

// [[Rcpp::export(rng=false)]]
std::string cpp_parse_multipart_boundary(const std::string& content_type) {
  if (content_type.empty()) {
    Rcpp::stop("Boundary string not found.");
  }
  std::size_t pos = 0;
  while (pos <= content_type.size()) {
    std::size_t semi = content_type.find(';', pos);
    std::string part = (semi == std::string::npos)
      ? content_type.substr(pos) : content_type.substr(pos, semi - pos);
    str_trim(part);
    std::size_t eq = part.find('=');
    if (eq != std::string::npos) {
      std::string key = part.substr(0, eq);
      str_trim(key);
      str_lower(key);
      if (key == "boundary") {
        std::string res = strip_quotes(part.substr(eq + 1));
        if (res.empty()) {
          Rcpp::stop("Boundary string not found.");
        }
        return res;
      }
    }
    if (semi == std::string::npos) break;
    pos = semi + 1;
  }
  Rcpp::stop("Boundary string not found.");
}

static sv_t find_boundary(sv body, sv boundary, sv_t from,
                          bool require_crlf_prefix) {
  sv_t pos = from;
  while ((pos = body.find(boundary, pos)) != sv::npos) {
    if (!require_crlf_prefix) {
      if (pos == 0 || (pos >= 2 && body.substr(pos - 2, 2) == "\r\n")) {
        return pos;
      }
    } else {
      if (pos >= 2 && body.substr(pos - 2, 2) == "\r\n") {
        return pos;
      }
    }
    pos += 1;
  }
  return sv::npos;
}

// [[Rcpp::export(rng=false)]]
Rcpp::List cpp_parse_multipart_body(Rcpp::RawVector body, const char* boundary) {
  std::size_t body_n = body.size();
  if (body_n == 0) {
    return R_NilValue;
  }
  if (boundary == NULL || boundary[0] == '\0') {
    Rcpp::stop("Boundary string not found.");
  }
  MultipartFiles form_files;
  MultipartItems form_values;
  sv body_sv(reinterpret_cast<const char*>(body.begin()), body_n);
  std::string boundary_ = "--";
  boundary_.append(boundary);
  sv boundary_sv(boundary_.data(), boundary_.size());
  std::size_t boundary_n = boundary_sv.size();

  sv_t block_start = find_boundary(body_sv, boundary_sv, 0, false);
  if (block_start == sv::npos) {
    Rcpp::stop("Boundary string not found.");
  }

  sv_t cur = block_start;
  while (cur != sv::npos) {
    sv_t after = cur + boundary_n;
    if (after + 1 < body_n && body_sv[after] == '-' && body_sv[after + 1] == '-') {
      break;
    }
    if (after + 1 >= body_n || body_sv[after] != '\r' || body_sv[after + 1] != '\n') {
      break;
    }
    sv_t content_start = after + 2;
    sv_t next = find_boundary(body_sv, boundary_sv, content_start, true);
    if (next == sv::npos) {
      Rcpp::stop("Boundary string at the end block not found.");
    }
    sv_t content_end = next - 2;
    if (content_end < content_start) {
      break;
    }
    sv block = body_sv.substr(content_start, content_end - content_start);
    parse_multipart_block(block, content_start, form_files, form_values);
    cur = next;
    Rcpp::checkUserInterrupt();
  }

  Rcpp::List res = Rcpp::List::create(
    Rcpp::Named("files") = Rcpp::wrap(form_files),
    Rcpp::Named("values") = Rcpp::as<Rcpp::List>(Rcpp::wrap(form_values))
  );
  return res;
}

// [[Rcpp::export(rng=false)]]
Rcpp::RawVector raw_slice(const Rcpp::RawVector &x, const R_xlen_t offset, const R_xlen_t size) {
  if (offset < 1) {
    Rcpp::stop("'offset' must be >= 1.");
  }
  if (size < 0) {
    Rcpp::stop("'size' must be >= 0.");
  }
  R_xlen_t x_n = XLENGTH(x);
  R_xlen_t start = offset - 1;
  if (start > x_n || size > x_n - start) {
    Rcpp::stop("raw_slice: offset/size out of bounds.");
  }
  if (size == 0) {
    return Rcpp::RawVector(0);
  }
  Rcpp::RawVector result = Rcpp::no_init(size);
  std::memcpy(RAW(result), RAW(x) + start, static_cast<std::size_t>(size));
  return result;
}
