# Ciro

Named in honor of **Ciro Jaimes**.


<!-- badges: start -->
[![R build status](https://github.com/AbrJA/ciro/workflows/R-CMD-check/badge.svg)](https://github.com/AbrJA/ciro/actions)
[![License](https://eddelbuettel.github.io/badges/GPL2+.svg)](http://www.gnu.org/licenses/gpl-2.0.html)
<!-- badges: end -->

[Ciro](https://github.com/AbrJA/ciro) is an R web API framework for building **high-performance** AND **robust** microservices and app backends. It serves requests with the [nanonext](https://github.com/shikokuchuo/nanonext) HTTP server (C level, cross-platform, TLS and WebSockets). Handlers can run asynchronously in background workers - [mirai](https://github.com/shikokuchuo/mirai) daemons (no `fork()`, safe with OpenBLAS/data.table/torch, scales to remote machines) or a local [mizu](https://github.com/shikokuchuo/mizu) pool (shared memory, sub-microsecond dispatch) - with shared state in shared memory via [mori](https://github.com/shikokuchuo/mori) (zero-copy for workers) and fast JSON (de)serialization via [yyjsonr](https://github.com/coolbutuseless/yyjsonr). The legacy Rserve backend is available as an optional integration.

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

### Docker

Debian and Alpine based images are available on docker-hub  -[https://github.com/AbrJA/ciro](https://github.com/AbrJA/ciro)

```sh
docker pull abrja/ciro
```

You can also install specific version (and we encourage to do so):

```sh
docker pull abrja/ciro:1.2.0-alpine
```

## Contributing

Guidelines for filing issues / pull requests - [CONTRIBUTING.md](https://github.com/AbrJA/ciro/blob/master/CONTRIBUTING.md).

## Acknowledgements

- [Simon Urbanek](https://github.com/s-u/) (@s-u) for awesome [Rserve](https://github.com/s-u/Rserve) and all the work on R itself and on his other packages
- [Jeff Allen](https://github.com/trestletech) (@trestletech) for his work on Swagger UI in [plumber](https://github.com/rstudio/plumber) (from where we took inspiration for our implementation)
- [Brodie Gaslam](https://github.com/brodieG) (@brodieG) for help with understanding on how to get traceback from try-catch function calls. Also thanks [Hadley Wickham](https://github.com/hadley) (@hadley) for `evaluate::try_capture_stack` function which we use for this purpose.

## Known limitations

- Ciro is primarily tested on UNIX systems. While it works natively on Windows please don't expect it to be as performant as on UNIX-like systems. If you really want to use it on Windows - consider to use [Windows Subsystem for Linux](https://blog.jdblischak.com/posts/wsl-r/).
- Keep in mind that every request is handled in a separate process (fork from a parent R session). While this feature allows to handle requests in parallel it also restricts reuse of certain objects which are not fork-safe (notably database connections, rJava objects, etc)

## Related projects

- [Rook](https://github.com/jeffreyhorner/Rook)
- [FastRWeb](https://CRAN.R-project.org/package=FastRWeb)
- [opencpu](https://www.opencpu.org/)
- [plumber](https://www.rplumber.io/)
- [fiery](https://github.com/thomasp85/fiery)
- [jug](https://github.com/Bart6114/jug) (development discontinued)
