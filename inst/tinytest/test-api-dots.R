source("setup.R")

# --- unexpected `...` arguments are rejected instead of silently ignored ---
expect_error(Application$new(asnyc = TRUE),
             "Application\\$new\\(\\) does not accept")

app = Application$new()
expect_error(
  app$add_route("/x", "GET", function(.req, .res) NULL, asnyc = TRUE),
  "Application\\$add_route\\(\\) does not accept argument\\(s\\): asnyc"
)
expect_error(
  app$add_get("/x", function(.req, .res) NULL, typo = 1),
  "does not accept argument\\(s\\): typo"
)
expect_error(
  app$add_post("/x", function(.req, .res) NULL, typo = 1),
  "does not accept argument\\(s\\): typo"
)
expect_error(
  Router$new()$add_get("/x", function(.req, .res) NULL, typo = 1),
  "Router\\$add_route\\(\\) does not accept argument\\(s\\): typo"
)
expect_error(Request$new(typo = 1),
             "Request\\$new\\(\\) does not accept")
expect_error(Response$new(typo = 1),
             "Response\\$new\\(\\) does not accept")
expect_error(BackendNanonext$new(typo = 1),
             "BackendNanonext\\$new\\(\\) does not accept")
expect_error(BackendNanonext$new()$start(app, typo = 1),
             "BackendNanonext\\$start\\(\\) does not accept")

# valid arguments keep working
expect_true(inherits(
  app$add_get("/ok", function(.req, .res) .res$text("ok"), match = "exact"),
  "Application"
))
r = app$request("GET", "/ok")
expect_equal(r$status_code, 200L)
expect_equal(r$body, "ok")

cleanup_app()
