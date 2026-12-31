#include <Rcpp.h>
#include <cstring>
#include <string_view>
#include <string>
#include <unordered_map>
#include <vector>
#include "utils.h"

using sv = std::string_view;
using sv_t = sv::size_type;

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

struct ValueEntry {
  std::string name;
  std::string value;
};

struct FileEntry {
  std::string name;
  MultipartFile file;
};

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

static bool valid_boundary(const std::string& b) {
  if (b.empty() || b.size() > 70) {
    return false;
  }
  if (b.back() == ' ') {
    return false;
  }
  for (unsigned char c : b) {
    bool ok = (c >= '0' && c <= '9') ||
              (c >= 'A' && c <= 'Z') ||
              (c >= 'a' && c <= 'z') ||
              c == '\'' || c == '(' || c == ')' || c == '+' ||
              c == '_' || c == ',' || c == '-' || c == '.' ||
              c == '/' || c == ':' || c == '=' || c == '?' ||
              c == ' ';
    if (!ok) {
      return false;
    }
  }
  return true;
}

static std::string percent_decode_no_plus(const std::string& value) {
  auto hex = [](unsigned char ch) -> int {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
  };
  std::string out;
  out.reserve(value.size());
  for (std::size_t i = 0; i < value.size(); ++i) {
    if (value[i] == '%' && i + 2 < value.size()) {
      int hi = hex(static_cast<unsigned char>(value[i + 1]));
      int lo = hex(static_cast<unsigned char>(value[i + 2]));
      if (hi >= 0 && lo >= 0) {
        unsigned char decoded = static_cast<unsigned char>((hi << 4) | lo);
        if (decoded != 0) {
          out.push_back(static_cast<char>(decoded));
        } else {
          out += value.substr(i, 3);
        }
        i += 2;
        continue;
      }
    }
    out.push_back(value[i]);
  }
  return out;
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

// Parses Content-Disposition style parameters with a quote-aware state
// machine. Parameter names are matched exactly (never as substrings of
// another quoted value).
static bool parse_header_params(const std::string& header,
                                std::unordered_map<std::string, std::string>& params) {
  std::size_t i = 0;
  std::size_t first_semi = header.find(';');
  if (first_semi == std::string::npos) {
    return true;
  }
  i = first_semi + 1;
  while (i < header.size()) {
    while (i < header.size() && (header[i] == ' ' || header[i] == '\t')) ++i;
    if (i >= header.size()) break;
    std::size_t name_start = i;
    while (i < header.size() && header[i] != '=' && header[i] != ';') ++i;
    if (i >= header.size() || header[i] != '=') {
      while (i < header.size() && header[i] != ';') ++i;
      if (i < header.size()) ++i;
      continue;
    }
    std::string name = header.substr(name_start, i - name_start);
    str_trim(name);
    str_lower(name);
    ++i;
    while (i < header.size() && (header[i] == ' ' || header[i] == '\t')) ++i;
    std::string value;
    if (i < header.size() && (header[i] == '"' || header[i] == '\'')) {
      char quote = header[i++];
      bool closed = false;
      while (i < header.size()) {
        char c = header[i++];
        if (c == '\\' && i < header.size()) {
          value.push_back(header[i++]);
          continue;
        }
        if (c == quote) {
          closed = true;
          break;
        }
        value.push_back(c);
      }
      if (!closed) {
        return false;
      }
      while (i < header.size() && header[i] != ';') ++i;
    } else {
      std::size_t value_start = i;
      while (i < header.size() && header[i] != ';') ++i;
      value = header.substr(value_start, i - value_start);
      str_trim(value);
    }
    if (!name.empty() && params.find(name) == params.end()) {
      params.emplace(std::move(name), std::move(value));
    }
    if (i < header.size() && header[i] == ';') ++i;
  }
  return true;
}

static void parse_multipart_block(sv block, std::size_t block_offset,
                                  int max_header_bytes,
                                  std::vector<FileEntry>& files,
                                  std::vector<ValueEntry>& values) {
  sv_t sep = block.find("\r\n\r\n");
  if (sep == sv::npos) {
    return;
  }
  if (max_header_bytes >= 0 &&
      sep > static_cast<sv_t>(max_header_bytes)) {
    Rcpp::stop("multipart header too large");
  }
  sv headers = block.substr(0, sep);
  sv content = block.substr(sep + 4);

  std::string cdisp = mime_header_value(headers, "content-disposition");
  if (cdisp.empty()) {
    return;
  }
  std::unordered_map<std::string, std::string> params;
  if (!parse_header_params(cdisp, params)) {
    return;
  }
  auto name_it = params.find("name");
  if (name_it == params.end() || name_it->second.empty()) {
    return;
  }
  std::string name = name_it->second;
  std::string filename;
  bool has_filename = false;
  auto fn_it = params.find("filename");
  if (fn_it != params.end()) {
    filename = fn_it->second;
    has_filename = true;
  }
  auto fn_star = params.find("filename*");
  if (fn_star != params.end()) {
    std::string ext = fn_star->second;
    std::size_t q1 = ext.find('\'');
    if (q1 != std::string::npos) {
      std::size_t q2 = ext.find('\'', q1 + 1);
      if (q2 != std::string::npos) {
        ext = ext.substr(q2 + 1);
      }
    }
    ext = percent_decode_no_plus(ext);
    if (!ext.empty()) {
      filename = ext;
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
    files.push_back(FileEntry{std::move(name), std::move(form_file)});
  } else {
    values.push_back(ValueEntry{
      std::move(name), std::string(content.data(), content.size())
    });
  }
}

// [[Rcpp::export(rng=false)]]
std::string cpp_parse_multipart_boundary(const std::string& content_type) {
  if (content_type.empty()) {
    Rcpp::stop("Boundary string not found.");
  }
  std::size_t i = 0;
  std::size_t first_semi = content_type.find(';');
  if (first_semi == std::string::npos) {
    Rcpp::stop("Boundary string not found.");
  }
  i = first_semi + 1;
  while (i < content_type.size()) {
    while (i < content_type.size() &&
           (content_type[i] == ' ' || content_type[i] == '\t')) ++i;
    std::size_t name_start = i;
    while (i < content_type.size() && content_type[i] != '=' &&
           content_type[i] != ';') ++i;
    if (i >= content_type.size() || content_type[i] != '=') {
      while (i < content_type.size() && content_type[i] != ';') ++i;
      if (i < content_type.size()) ++i;
      continue;
    }
    std::string key = content_type.substr(name_start, i - name_start);
    str_trim(key);
    str_lower(key);
    ++i;
    while (i < content_type.size() &&
           (content_type[i] == ' ' || content_type[i] == '\t')) ++i;
    std::string value;
    if (i < content_type.size() &&
        (content_type[i] == '"' || content_type[i] == '\'')) {
      char quote = content_type[i++];
      bool closed = false;
      while (i < content_type.size()) {
        char c = content_type[i++];
        if (c == '\\' && i < content_type.size()) {
          value.push_back(content_type[i++]);
          continue;
        }
        if (c == quote) {
          closed = true;
          break;
        }
        value.push_back(c);
      }
      if (!closed) {
        Rcpp::stop("Boundary string not found.");
      }
      while (i < content_type.size() && content_type[i] != ';') ++i;
    } else {
      std::size_t value_start = i;
      while (i < content_type.size() && content_type[i] != ';') ++i;
      value = content_type.substr(value_start, i - value_start);
      str_trim(value);
    }
    if (key == "boundary") {
      if (value.empty()) {
        Rcpp::stop("Boundary string not found.");
      }
      if (!valid_boundary(value)) {
        Rcpp::stop("Invalid boundary string.");
      }
      return value;
    }
    if (i < content_type.size() && content_type[i] == ';') ++i;
  }
  Rcpp::stop("Boundary string not found.");
}

static bool boundary_suffix(sv body, sv_t pos, sv boundary, bool &is_close) {
  if (pos + boundary.size() > body.size()) {
    return false;
  }
  if (body.substr(pos, boundary.size()) != boundary) {
    return false;
  }
  sv_t after = pos + boundary.size();
  if (after + 1 < body.size() &&
      body[after] == '-' && body[after + 1] == '-') {
    is_close = true;
    return true;
  }
  if (after + 1 < body.size() &&
      body[after] == '\r' && body[after + 1] == '\n') {
    is_close = false;
    return true;
  }
  return false;
}

// Finds the next valid boundary occurrence starting at `from`. A boundary is
// valid only when preceded by CRLF (or the start of the body) and followed by
// CRLF or "--"; prefixes such as "--boundaryX" are not boundaries.
static sv_t find_boundary(sv body, sv boundary, sv_t from, bool &is_close) {
  sv_t pos = from;
  while ((pos = body.find(boundary, pos)) != sv::npos) {
    bool prefix_ok = (pos == 0) ||
      (pos >= 2 && body[pos - 2] == '\r' && body[pos - 1] == '\n');
    if (prefix_ok) {
      bool close = false;
      if (boundary_suffix(body, pos, boundary, close)) {
        is_close = close;
        return pos;
      }
    }
    pos += 1;
  }
  return sv::npos;
}

// [[Rcpp::export(rng=false)]]
Rcpp::List cpp_parse_multipart_body(Rcpp::RawVector body, const char* boundary,
                                    int max_parts = -1,
                                    int max_header_bytes = -1) {
  std::size_t body_n = body.size();
  if (body_n == 0) {
    return R_NilValue;
  }
  if (boundary == NULL || boundary[0] == '\0') {
    Rcpp::stop("Boundary string not found.");
  }
  std::string boundary_s(boundary);
  if (!valid_boundary(boundary_s)) {
    Rcpp::stop("Invalid boundary string.");
  }
  std::vector<FileEntry> form_files;
  std::vector<ValueEntry> form_values;
  sv body_sv(reinterpret_cast<const char*>(body.begin()), body_n);
  std::string boundary_ = "--";
  boundary_.append(boundary_s);
  sv boundary_sv(boundary_.data(), boundary_.size());
  std::size_t boundary_n = boundary_sv.size();

  bool is_close = false;
  sv_t block_start = find_boundary(body_sv, boundary_sv, 0, is_close);
  if (block_start == sv::npos) {
    Rcpp::stop("Boundary string not found.");
  }
  if (is_close) {
    return Rcpp::List::create(
      Rcpp::Named("files") = Rcpp::List::create(),
      Rcpp::Named("values") = Rcpp::List::create()
    );
  }

  sv_t cur = block_start;
  int parts = 0;
  while (cur != sv::npos) {
    if (max_parts >= 0 && parts >= max_parts) {
      Rcpp::stop("too many multipart parts");
    }
    sv_t after = cur + boundary_n;
    if (after + 1 >= body_n || body_sv[after] != '\r' || body_sv[after + 1] != '\n') {
      Rcpp::stop("malformed multipart boundary.");
    }
    sv_t content_start = after + 2;
    bool next_close = false;
    sv_t next = find_boundary(body_sv, boundary_sv, content_start, next_close);
    if (next == sv::npos) {
      Rcpp::stop("Boundary string at the end block not found.");
    }
    if (next < content_start + 2) {
      Rcpp::stop("malformed multipart body.");
    }
    sv_t content_end = next - 2;
    if (content_end < content_start) {
      Rcpp::stop("malformed multipart body.");
    }
    sv block = body_sv.substr(content_start, content_end - content_start);
    ++parts;
    parse_multipart_block(block, content_start, max_header_bytes,
                          form_files, form_values);
    Rcpp::checkUserInterrupt();
    if (next_close) {
      break;
    }
    cur = next;
  }

  Rcpp::List files_out(form_files.size());
  Rcpp::CharacterVector file_names(form_files.size());
  for (std::size_t i = 0; i < form_files.size(); ++i) {
    files_out[i] = Rcpp::wrap(form_files[i].file);
    file_names[i] = form_files[i].name;
  }
  files_out.attr("names") = file_names;

  Rcpp::List values_out(form_values.size());
  Rcpp::CharacterVector value_names(form_values.size());
  for (std::size_t i = 0; i < form_values.size(); ++i) {
    values_out[i] = Rcpp::CharacterVector::create(form_values[i].value);
    value_names[i] = form_values[i].name;
  }
  values_out.attr("names") = value_names;

  return Rcpp::List::create(
    Rcpp::Named("files") = files_out,
    Rcpp::Named("values") = values_out
  );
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
