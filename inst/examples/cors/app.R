library(Ciro)

app = Application$new(middleware = list(CORSMiddleware$new(routes = "/cors")))
app$add_post(path = "/cors", handler = function(.req, .res) {
  .res$set_body("Hello from Ciro!")
})

app$add_route("/cors", method = "OPTIONS", handler = function(.req, .res) {
 .res$set_header("Allow", "POST, OPTIONS")
  .res$set_body("OK")
})

app$add_post("/nocors", function(.req, .res) {
  .res$set_body("CORS not allowed")
})

app$add_route("/nocors", method = "OPTIONS", handler = function(.req, .res) {
  .res$set_header("Allow", "POST, OPTIONS")
  .res$set_body("OK")
})

## ---- start application ----
backend = BackendNanonext$new()
# backend$start(app, port = 8080)
