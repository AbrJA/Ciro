#!/usr/bin/env Rscript

## ---- load packages ----

library(Ciro)


## ---- create handler for the HTTP requests ----

# simple response
hello_handler = function(request, response) {
  response$body = "Hello, World!"
}


## ---- create application -----

app = Application$new(
  content_type = "text/plain"
)


## ---- register endpoints and corresponding R handlers ----

app$add_get(
  path = "/hello",
  handler = hello_handler
)


## ---- start application ----

# generate self-signed key and cert
ssl_files = file.path("cert", c("server.key", "server.cert"))
if (any(!file.exists(ssl_files))) {
  system("sh ./get-ssl-cert.sh", wait = TRUE)
}

# serve HTTPS with a server certificate (see ?Ciro::BackendNanonext)
backend = BackendNanonext$new()
backend$start(
  app,
  port = 8443,
  tls = nanonext::tls_config(
    server = c(normalizePath("cert/server.cert"), normalizePath("cert/server.key"))
  )
)
