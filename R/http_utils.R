# Shared HTTP header parsing helpers (q-values, encodings).

# Parses a comma-separated header with optional q-values and returns a list
# with lowercased tokens and numeric weights in preference order (highest q
# first, preserving header order for ties). Returns plain vectors instead of
# a data.frame to keep this per-response header path allocation-light.
.parse_q_list = function(header, default_q = 1) {
  empty = list(token = character(0), q = numeric(0))
  if (is.null(header) || length(header) == 0L) {
    return(empty)
  }
  raw = paste(as.character(header), collapse = ",")
  if (!nzchar(trimws(raw))) {
    return(empty)
  }
  pieces = strsplit(raw, ",", fixed = TRUE)[[1L]]
  n = length(pieces)
  tokens = character(n)
  weights = numeric(n)
  k = 0L
  for (piece in pieces) {
    piece = trimws(piece)
    if (!nzchar(piece)) next
    parts = strsplit(piece, ";", fixed = TRUE)[[1L]]
    token = tolower(trimws(parts[[1L]]))
    if (!nzchar(token)) next
    q = default_q
    if (length(parts) > 1L) {
      for (p in parts[-1L]) {
        p = trimws(p)
        if (startsWith(tolower(p), "q=")) {
          qv = suppressWarnings(as.numeric(trimws(substr(p, 3L, nchar(p)))))
          if (!is.na(qv) && is.finite(qv) && qv >= 0 && qv <= 1) {
            q = qv
          } else {
            q = 0
          }
        }
      }
    }
    k = k + 1L
    tokens[k] = token
    weights[k] = q
  }
  if (k == 0L) {
    return(empty)
  }
  if (k < n) {
    tokens = tokens[seq_len(k)]
    weights = weights[seq_len(k)]
  }
  ord = order(-weights, seq_along(tokens), method = "radix")
  list(token = tokens[ord], q = weights[ord])
}

.parse_accept_encoding = function(header) {
  .parse_q_list(header, default_q = 1)
}

# Returns the effective q-value for an encoding name. Returns 0 when the
# encoding is explicitly rejected or rejected by a wildcard.
.encoding_q = function(header, encoding = "gzip") {
  parsed = .parse_accept_encoding(header)
  if (length(parsed$token) == 0L) {
    return(0)
  }
  enc = tolower(encoding)
  exact = which(parsed$token == enc)
  if (length(exact) > 0L) {
    return(parsed$q[[exact[[length(exact)]]]])
  }
  wildcard = which(parsed$token == "*")
  wild = if (length(wildcard) > 0L) parsed$q[[wildcard[[length(wildcard)]]]] else 0
  if (identical(enc, "identity")) {
    return(if (wild == 0) 1 else 1)
  }
  wild
}

.accepts_encoding = function(header, encoding = "gzip") {
  .encoding_q(header, encoding) > 0
}
