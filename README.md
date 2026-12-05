# Ciro

Named in honor of **Ciro Jaimes**.


<!-- badges: start -->
[![R build status](https://github.com/AbrJA/ciro/workflows/R-CMD-check/badge.svg)](https://github.com/AbrJA/ciro/actions)
[![License](https://eddelbuettel.github.io/badges/GPL2+.svg)](http://www.gnu.org/licenses/gpl-2.0.html)
<!-- badges: end -->

[Ciro](https://github.com/AbrJA/ciro) is an R web API framework for building **high-performance** AND **robust** microservices and app backends. It serves requests with the [nanonext](https://github.com/shikokuchuo/nanonext) HTTP server (C level, cross-platform, TLS and WebSockets). Handlers can run asynchronously in background workers - [mirai](https://github.com/shikokuchuo/mirai) daemons (no `fork()`, safe with OpenBLAS/data.table/torch, scales to remote machines) or a local [mizu](https://github.com/shikokuchuo/mizu) pool (shared memory, sub-microsecond dispatch) - with shared state in shared memory via [mori](https://github.com/shikokuchuo/mori) (zero-copy for workers) and fast JSON (de)serialization via [yyjsonr](https://github.com/coolbutuseless/yyjsonr).

## Quick start

Creating application is as simple as:
```r
library(Ciro)
app = Application$new()

app$add_get(
  path = "/health", 
  FUN = function(.req, .res) {
    .res$set_body("OK")
  })

app$add_post(
  path = "/addone", 
  FUN = function(.req, .res) {
    result = list(x = .req$body$x + 1L)
    .res$set_content_type("application/json")
    .res$set_body(result)
  })


backend = BackendNanonext$new()
backend$start(app, http_port = 8080)
```

### Asynchronous handlers

Heavy handlers run in background workers without blocking the server:

```r
app = Application$new(executor = "mirai", n_workers = 4)

# share a big object once - workers read it from shared memory (zero-copy)
app$share("model", trained_model)

app$add_post(
  path = "/predict",
  FUN = function(.req, .res) {
    model = .req$context$shared[["model"]]
    .res$set_body(list(score = predict(model, .req$body)))
  },
  async = TRUE)
```

Test it with `curl`:

```sh
curl localhost:8080/health
# OK
curl -H "Content-Type: application/json" -d '{"x":10}' localhost:8080/addone
# {"x":11}
```
### Autocomplete

Using convenient `.req`, `.res` names for handler arguments allows to leverage autocomplete.

<img src="https://s3.eu-west-1.amazonaws.com/cdn.rexy.ai/assets/req-res.gif" width="640" style="vertical-align:bottom">

## Learn Ciro

- follow [quick start guide on https://github.com/AbrJA/ciro) for more details.
- see "Articles" section on https://github.com/AbrJA/ciro
- check out [examples on https://github.com/AbrJA/ciro](https://github.com/AbrJA/ciro/tree/master/inst/examples)

## Features

- Stable, easy to install, few dependencies
- Concise and intuitive syntax
- Well documented, comes with **many examples** - see [inst/examples](https://github.com/AbrJA/ciro/tree/master/inst/examples)
- Fully featured http server with the **support for URL encoded and multipart forms**
- Build **safe and secure applications** - Ciro supports *https*, provides building blocks for basic/token authentication
- **Raise meaningful http errors** and allows to interrupt request handling from any place of the user code
- Saves you from boilerplate code:
  - automatically decodes request body from the common formats
  - automatically encodes response body to the common formats
  - automatically parses URI templates (such as `/get/{item_id}`)
  - helps to expose OpenAPI and Swagger/Redoc/Rapidoc UI
- It is [fast](https://github.com/AbrJA/ciro)!

![](https://github.com/AbrJA/ciro/blob/master/vignettes/img/bench-rps.png?raw=true)

## Installation

### From CRAN
```r
install.packages("Ciro", repos = "https://cloud.r-project.org")
```

## Contributing

Guidelines for filing issues / pull requests - [CONTRIBUTING.md](https://github.com/AbrJA/ciro/blob/master/CONTRIBUTING.md).

## Acknowledgements

- [Jeff Allen](https://github.com/trestletech) (@trestletech) for his work on Swagger UI in [plumber](https://github.com/rstudio/plumber) (from where we took inspiration for our implementation)
- [Brodie Gaslam](https://github.com/brodieG) (@brodieG) for help with understanding on how to get traceback from try-catch function calls. Also thanks [Hadley Wickham](https://github.com/hadley) (@hadley) for `evaluate::try_capture_stack` function which we use for this purpose.

## Known limitations

- For the `mirai`/`mizu` executors, handler closures are serialized to worker
  processes: they must not rely on variables of the server global environment.
  Use `Application$share()` (shared memory via mori) for large or shared state.
- The synchronous executor runs handlers on the server thread: use the
  asynchronous executors for CPU-heavy work.

## Related projects

- [Rook](https://github.com/jeffreyhorner/Rook)
- [FastRWeb](https://CRAN.R-project.org/package=FastRWeb)
- [opencpu](https://www.opencpu.org/)
- [plumber](https://www.rplumber.io/)
- [fiery](https://github.com/thomasp85/fiery)
- [jug](https://github.com/Bart6114/jug) (development discontinued)
