#!/usr/bin/env Rscript

## ---- load packages ----

library(Ciro)


## ---- gzip helper (base R, no extra packages) ----

gzip_raw = function(x) {
  if (is.character(x)) {
    x = charToRaw(paste0(x, collapse = ""))
  }
  tmp = tempfile()
  on.exit(unlink(tmp), add = TRUE)
  con = gzfile(tmp, "wb")
  writeBin(x, con)
  close(con)
  readBin(tmp, raw(), n = file.info(tmp)$size)
}


## ---- gzip response middleware ----

CompressResponse = Middleware$new(
  process_response = function(request, response) {
    enc = request$get_header("Accept-Encoding")
    if (isTRUE("gzip" %in% enc)) {
      response$set_header("Content-Encoding", "gzip")
      response$set_header("Vary", "Accept-Encoding")
      response$set_body(gzip_raw(response$body))
      response$encode = identity
    }
  },
  id = "gzip"
)


EncodeDecode = EncodeDecodeMiddleware$new()

app = Application$new(middleware = list())
app$append_middleware(CompressResponse)
app$append_middleware(EncodeDecode)

app$add_get("/json", function(request, response) {
  response$content_type = "application/json"
  response$body = list(answer = "json")
})

app$add_get("/text", function(request, response) {
  response$content_type = "text/plain"
  response$body = 'text answer'
})

## ---- start application ----
backend = BackendNanonext$new()
# backend$start(app, port = 8080)
