# Shared HTTP header parsing helpers (q-values, encodings).

# Parses a comma-separated header with optional q-values and returns a
# data.frame with lowercased tokens and numeric weights in preference order
# (highest q first, preserving header order for ties).
.parse_q_list = function(header, default_q = 1) {
  if (is.null(header) || length(header) == 0L) {
    return(data.frame(token = character(0), q = numeric(0),
                      stringsAsFactors = FALSE))
  }
  raw = paste(as.character(header), collapse = ",")
  if (!nzchar(trimws(raw))) {
    return(data.frame(token = character(0), q = numeric(0),
                      stringsAsFactors = FALSE))
  }
  pieces = strsplit(raw, ",", fixed = TRUE)[[1L]]
  tokens = character(0)
  weights = numeric(0)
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
    tokens = c(tokens, token)
    weights = c(weights, q)
  }
  if (length(tokens) == 0L) {
    return(data.frame(token = character(0), q = numeric(0),
                      stringsAsFactors = FALSE))
  }
  ord = order(-weights, seq_along(tokens), method = "radix")
  data.frame(token = tokens[ord], q = weights[ord], stringsAsFactors = FALSE)
}

.parse_accept_encoding = function(header) {
  .parse_q_list(header, default_q = 1)
}

# Returns the effective q-value for an encoding name. Returns 0 when the
# encoding is explicitly rejected or rejected by a wildcard.
.encoding_q = function(header, encoding = "gzip") {
  parsed = .parse_accept_encoding(header)
  if (nrow(parsed) == 0L) {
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
