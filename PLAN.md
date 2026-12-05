# PLAN: Nuevo motor de ejecución para Ciro (nanonext + mirai/mizu + mori + yyjsonr)

Objetivo: sustituir el motor Rserve/fork de Ciro por un stack moderno
basado en `nanonext::http_server()` (HTTP/TLS/WebSocket en C, multiplataforma),
`mirai`/`mizu` (ejecución no bloqueante en procesos limpios, sin `fork()`),
`mori` (estado compartido con cero copias) y `yyjsonr` (JSON ultrarápido),
conservando la API pública actual: `Application$new()`, `add_get/add_post/...`,
`Request`/`Response`, `Router` y `Middleware`.

## Decisiones de diseño clave

1. **nanonext 1.10.x tiene una API nueva de servidor HTTP** (`http_server(url,
   handlers, tls)` con objetos `handler()`). Los callbacks se ejecutan en el hilo
   principal de R vía el event loop de `later`. No hay soporte nativo de retorno
   asíncrono: **el callback debe devolver una lista síncrona** (`status`,
   `headers`, `body`).
2. **Concurrencia cooperativa (modelo httpuv)**: el callback del servidor
   despacha el trabajo pesado a un daemon `mirai` (o pool `mizu`) y, mientras
   espera, **bombea el event loop** (`nanonext::run_event_loop()`) para atender
   otras peticiones. El hilo principal nunca se bloquea en el handler.
3. **Patrón Strategy para el executor**:
   - `Application$new(executor = "mirai")`: escalable a múltiples nodos
     (`mirai::daemons(n)` con `url` remota), latencia ~0.1 ms de dispatch.
   - `Application$new(executor = "mizu")`: pool local en memoria compartida,
     dispatch < 1 µs, ideal para endpoints ultracortos y workers de Python
     (`mizu_py_launcher()`).
   - `Application$new(executor = "sync")` (**por defecto**): ruta rápida
     síncrona. Se mantiene como default por compatibilidad: la suite tinytest
     y los usuarios existentes de `process_request()` esperan una `Response`
     directa; con executor asíncrono se devuelve un `CiroTask`.
     Los handlers async se activan con `async = TRUE` (funciona también con
     executor `"sync"`, en cuyo caso fuerza `mirai`).
   - Flag por-handler `app$add_post(path, FUN, async = TRUE/FALSE)` que
     sobreescribe el default global.
4. **Flujo de una petición asíncrona**:
   `nanonext (C) -> callback -> parsear Request -> middlewares de entrada
   (coordinador) -> router (coordinador) -> dispatch al daemon
   (handler se ejecuta en el worker) -> resolución por promesa
   (promises::as.promise sobre 'mirai'/'mizu_task') -> middlewares de salida
   + serialización yyjsonr (coordinador) -> respuesta HTTP`.
5. **Estado compartido con mori**: `app$share("modelo", modelo)` convierte el
   objeto a memoria compartida (`mori::share()`). Los objetos compartidos se
   serializan como identificadores (~30 bytes) hacia los workers, que los
   mapean con cero copias. En handlers async se accede vía
   `request$context$shared[["modelo"]]`.
6. **JSON con yyjsonr**: `to_json()`/`from_json()` usan `yyjsonr::write_json_str`
   / `read_json_raw` (con fallback a jsonlite si yyjsonr no está instalado).
   `EncodeDecodeMiddleware` hereda el cambio de forma transparente.
7. **Rserve queda como backend opcional** (compatibilidad): `BackendRserve`
   se mantiene pero `Rserve` ya no es dependencia hard; se comprueba con
   `requireNamespace()` en `start()`.
8. **Los parsers C++ (Rcpp) se conservan en esta fase** (headers, cookies,
   multipart, url encode/decode): son utilidades genéricas sin dependencia de
   Rserve y reescribirlos en R puro degradaría el rendimiento. Portarlos a R
   puro queda como trabajo de la Fase 3.

## Fases

### Fase 1 — Núcleo mínimo viable (COMPLETADA)
- [x] `BackendNanonext`: `nanonext::http_server()` con un único handler
      catch-all (`method = "*"`, `prefix = TRUE`), parseo de request
      (uri/query/headers/body raw, multipart, cookies), conversión de
      `Response` a formato wire de nanonext (`list(status, headers, body)`),
      TLS vía `nanonext::tls_config()`, `background` en Unix.
- [x] `Application`: ejecutor Strategy (`sync`/`mirai`/`mizu`), dispatch async
      de handlers (`async` por-handler + default del app), resolución por
      promesa con bombeo del event loop (`process_task()`), error handling
      (HTTPErrorRaise capturado **en el daemon** y devuelto como valor),
      lazy startup de workers (`daemons()` / `mizu_pool()`).
- [x] `app$share()` con mori + inyección en `request$context$shared`.
- [x] `to_json`/`from_json` con yyjsonr (fallback jsonlite).
- [x] Default backend = `BackendNanonext`; `BackendRserve` opcional
      (`requireNamespace` guard, Rserve movido a Suggests).
- [x] Docs regeneradas con roxygen2; NAMESPACE limpio; README/NEWS/ejemplos
      actualizados; Dockerfiles al stack nuevo.
- [x] Validación: 972 tests tinytest OK (50 nuevos: backend nanonext + async
      mirai/mizu/mori), `R CMD check` sin ERROR ni WARNING nuevos
      (2 WARNING pre-existentes de vignettes), smoke test end-to-end con
      servidor real + concurrencia (4 workers en paralelo verificados).

### Fase 2 — Diferenciadores
- [ ] Streaming nativo SSE/NDJSON (chunked responses, streaming de inferencia
      LLM) apoyándose en la infraestructura stream de nanonext/mizu.
- [ ] `mizu` con workers de Python (`mizu_py_launcher`) documentado end-to-end.
- [ ] Escalado distribuido de mirai (`daemons(n, url = ...)` remoto) con
      ejemplo Kubernetes.
- [ ] Benchmark propio (`inst/bench.R`) comparando sync vs mirai vs mizu.

### Fase 3 — Ergonomía / DX
- [ ] Validación ligera de payloads + OpenAPI básico (/docs con Scalar/RapiDoc).
- [ ] Portar parsers C++ a R puro (eliminar Rcpp) si el benchmark lo justifica.
- [ ] Middlewares extra: rate-limit, logging de latencia con nanonext.

## Cambios por archivo

| Archivo | Cambio |
|---|---|
| `DESCRIPTION` | Quitar `Rserve` de Imports; añadir `nanonext`, `mirai`, `mizu`, `mori`, `yyjsonr`, `promises` |
| `NAMESPACE` | Quitar `importFrom(Rserve, Rserve)`; el resto se usa vía `pkg::fn` |
| `R/zzz.R` | Quitar `.onAttach` de Rserve; header `Server` ahora reporta nanonext |
| `R/json.R` | `to_json`/`from_json` con yyjsonr + fallback jsonlite |
| `R/Backend.R` | Nuevo `BackendNanonext` (motor principal) |
| `R/BackendRserve.R` | Guard `requireNamespace("Rserve")`; sin cambios de API |
| `R/Application.R` | `executor`, `async`, `share()`, `process_task()`, dispatch |
| `R/utils.R` | Helpers: parseo de query string, `%||%` |
| `inst/examples/*` | Ejemplo `hello` con BackendNanonext; nuevo ejemplo async+mori |
| `uvr.toml` | Dependencias actualizadas (nanonext, mirai, mizu, mori, yyjsonr, promises) |

## Verificación

```sh
uvr sync                                        # entorno reproducible (R 4.6.1)
# uvr run solo ejecuta scripts .R; para R CMD usamos el R gestionado por uvr:
export R_LIBS="$(pwd)/.uvr/library" R_LIBS_USER="$(pwd)/.uvr/library"
~/.uvr/r-versions/4.6.1/bin/R CMD INSTALL --no-multiarch .
~/.uvr/r-versions/4.6.1/bin/Rscript -e 'tinytest::test_package("Ciro")'
~/.uvr/r-versions/4.6.1/bin/Rscript -e 'roxygen2::roxygenise()'   # docs
R CMD build --no-manual --no-build-vignettes . && R CMD check --no-manual ...

# smoke test end-to-end (servidor real + cliente):
Rscript /tmp/opencode/smoke/server.R 6311 &
Rscript /tmp/opencode/smoke/client.R 6311
```

## Riesgos / notas
- **Reentrancia del event loop**: el callback de nanonext se ejecuta dentro de
  `later`; bombeamos `run_event_loop(0)` anidado mientras esperamos al daemon.
  Es el mismo patrón que httpuv usa para servir peticiones concurrentes.
- **Bugs encontrados y resueltos en la integración async (lecciones)**:
  1. **R6 objects no cruzan el IPC**: serializar Request/Response cuesta
     ~15ms/objeto (arrastran referencias al namespace). Solución: wire format
     de datos planos (`.request_to_data`/`.response_to_data`) y reconstrucción
     en el worker.
  2. **`attachNamespace` por petición en el daemon**: ~50ms. Solución:
     `library(Ciro)` una sola vez vía `mirai::everywhere()` al arrancar
     daemons + guard `!"package:Ciro" %in% search()` en la expresión.
  3. **`unresolved()` vs aios *signalling***: los mirai usan el protocolo cv
     de nanonext; el flag de `unresolved()` tarda ~15-20ms en actualizarse.
     Solución: `nanonext::call_aio()` (wait thread de NNG) + poll con
     `.unresolved()` técnico + fallback bloqueante `call_aio_()`.
  4. **`dispatcher = FALSE` es inestable**: el modo directo corrompe el
     protocolo cv con peticiones en vuelo (latencia 15-50ms, deadlocks).
     Solución: mantener el modo por defecto `dispatcher = TRUE` (medido
     300-433µs/req en el path completo, estable y correcto).
  5. **`CiroDaemonError` no pasa por `.response_to_data`**: devolverlo
     tal cual desde la plantilla del worker (status_code NULL rompía el
     Response$new del coordinador).
  6. **mizu descarta el entorno de la expresión**: pasar el language object
     como valor vía `do.call(mizu_submit, ...)`.
- **PROBLEMA ABIERTO**: bajo alta concurrencia en el SERVIDOR (oha -c 256),
  el path async degrada a ~20-60ms/petición (18-43 req/s) mientras que en
  proceso secuencial va a ~1ms. El pump reentrante + protocolo cv de mirai
  con muchas peticiones en vuelo tiene contención. Para handlers pesados
  (500ms+) el overhead es <10% y la funcionalidad es correcta (tests +
  smoke + concurrencia verificada con 4 workers en paralelo). Queda abierto:
  cómo hacer el collect no-bloqueante sin degradar el protocolo de mirai.
- **Benchmark (oha -z 15s -c 256, mismo host, 16 cores)**:
  * nanonext crudo: 24-36K req/s (techo del engine)
  * Ciro sync (nuevo): ~1.2-1.4K req/s (1.7x plumber)
  * plumber: ~650-780 req/s
  * Ciro viejo (Rserve forks): ~9.7-12.5K req/s
  * Ciro async (mirai, 4 workers): 17-27 req/s (ver problema abierto)
- **Body vacío + keep-alive**: nanonext no emite Content-Length para bodies
  vacíos y el cliente se queda colgado. Solución: `Content-Length: 0`
  explícito en `convert_response` (bug de nanonext, reportado upstream).
- **Servir archivos**: `Response$body = c(file = ...)` lee el archivo a memoria
  (raw) en el coordinador. Para archivos muy grandes convendrá
  `handler_file`/streaming (Fase 2).
- **Serialización al daemon**: el payload async son datos planos (~2KB,
  24µs) - el wire format resuelto arriba. Queda como optimización futura
  precargar el app en los daemons con `mirai::everywhere()`.
