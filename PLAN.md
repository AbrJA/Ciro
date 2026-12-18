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
7. **Rserve eliminado**: el backend legado y su motor de fork se quitaron del
   proyecto; Ciro solo depende de nanonext.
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
- [x] Backend por defecto = `BackendNanonext`; se elimino el backend
      Rserve legado y su motor basado en fork.
- [x] Docs regeneradas con roxygen2; NAMESPACE limpio; README/NEWS/ejemplos
      actualizados; Dockerfiles al stack nuevo.
- [x] Validación: 972 tests tinytest OK (50 nuevos: backend nanonext + async
      mirai/mizu/mori), `R CMD check` sin ERROR ni WARNING nuevos
      (2 WARNING pre-existentes de vignettes), smoke test end-to-end con
      servidor real + concurrencia (4 workers en paralelo verificados).

### Fase 2 — Diferenciadores
- [x] Streaming nativo SSE/NDJSON (chunked responses, streaming de inferencia
      LLM) apoyándose en la infraestructura stream de nanonext/mizu.
      Implementado sobre `handler_stream` de nanonext: rutas `stream = TRUE`,
      `Response$set_stream(producer)`, clase `Stream` (`$send`, `$close`,
      `$on_close`, `$closed`, `$sent`, `$abort` para errores). Cabeceras
      diferidas al primer chunk (error antes del primer chunk = 500 normal),
      desconexión detectada en el siguiente `send` (errorValue -> cierre +
      callbacks, `send("")` en nanonext termina el stream y se ignora en
      `Stream$send`). Las rutas streaming corren siempre sync en el event
      loop (mirai/mizu no emiten chunks parciales; canales de mizu quedan
      como trabajo futuro para workers de inferencia). EncodeDecode y ETag
      saltan respuestas streaming; `serve()` adapta nginx (HTTP/1.0 +
      Connection close). 126 tests nuevos (unitarios con mock conn +
      integración real SSE/NDJSON/500/keep de rutas normales).
- [ ] `mizu` con workers de Python (`mizu_py_launcher`) documentado end-to-end.
- [ ] Escalado distribuido de mirai (`daemons(n, url = ...)` remoto) con
      ejemplo Kubernetes.
- [x] Benchmark propio (`inst/bench.R`) comparando sync vs mirai vs mizu.
      Mide pipeline in-process (sync) y HTTP con `oha` (rps + success rate).
      Resultados (16 cores, -z 5s -c 64, 100% ok): pipeline hello 124us,
      json 238us; sync 3.9K/s; mirai 4 workers 433/s hello y 352/s work
      10ms; mizu 4 workers 498/s hello y 373/s work 10ms. Tabla en README.

### Fase 3 — Ergonomía / DX
- [ ] Validación ligera de payloads + OpenAPI básico (/docs con Scalar/RapiDoc).
- [ ] Portar parsers C++ a R puro (eliminar Rcpp) si el benchmark lo justifica.
- [ ] Middlewares extra: rate-limit, logging de latencia con nanonext.
- [x] Apagado ordenado (graceful drain) con `SIGTERM`/`SIGINT`:
      `shutdown_timeout` (default 30s) en `serve()` y `BackendNanonext$start()`;
      los workers responden `503` a nuevas peticiones mientras drenan tareas
      async/deferred en vuelo, cierran streams activos y salen acotados por el
      timeout (parada forzada de `mizu` acotada). `CiroServe$stop()` espera el
      drenado; `build_nginx_config()` agrega `worker_shutdown_timeout`; el
      entrypoint de produccion atrapa `SIGTERM` y drena nginx + workers en
      paralelo. Tests: `inst/tinytest/test-drain.R` (unitarios + integracion
      mizu/worker/serve/handle/runner).
- [x] Backpressure + timeouts + metricas:
      `Application$new(max_in_flight, timeout)` y `add_route(timeout = ...)`;
      `max_in_flight` rechaza rapido con `503` + `Retry-After: 1` (y mizu
      submit no bloqueante `.timeout = 0`, mapeando ring/slots llenos a 503);
      timeout por tarea/deferred finaliza con `504`, ignora resoluciones
      tardias sin doble envio, cancela mizu cuando aplica y expone
      `request$context$timeout_ms` para `ncurl_aio`; contadores
      `app$metrics()` (`in_flight` compartido con drain, `queue_depth`,
      `rejected_503`, `timeouts_504`, `status_4xx`, `status_5xx`) y endpoint
      `app$add_metrics()` (Prometheus/JSON). Tests: `test-metrics.R` (unit) y
      `test-metrics-http.R` (integracion HTTP con timeouts, cap y metricas).
- [x] `worker_setup()` + hooks de ciclo de vida (`on_worker_start`,
      `on_shutdown`): estado worker-local por referencia en
      `request$context$worker` (DB pools, caches), separado de `app$share()`
      (mori compartido). En `mizu` el estado vive en un entorno persistente del
      namespace indexado por app/version e se inyecta en cada tarea (entorno
      fresco); en `mirai` se inicializa con `mirai::everywhere()`; en `serve()`
      cada worker inicializa su contexto y ejecuta hooks de cierre en el
      apagado ordenado. Tests: `test-worker-lifecycle.R`.
- [x] Limites de request/streams (`max_body` -> 413, `max_streams` -> 503) y
      metricas agregadas en `serve()` via IPC REQ/REP por worker
      (`CiroServe$metrics()`); soporte binario `application/octet-stream` raw.
- [x] Refactor de contrato de executor (`R/executor.R`): adaptadores
      `mirai`/`mizu` con capacidades (`submit`, `cancel`, `when_done`,
      `timeout_support`, `shared_memory`), errores de capacidad y hooks de
      finalizacion aislados; `Application`/`Backend` sin ramas por executor.
- [x] Revision de rendimiento de mizu: `.when_task_done` no tiene polling de
      1 ms (latencia de notificacion ~146 us media, ~155 us p95; directo
      145 us vs 246 us de mirai); el transporte mizu es ~10 us vs ~225 us
      bloqueante, pero en HTTP asincrono domina el overhead fijo de ~1 ms del
      streaming handler/event loop (~1.1-1.3K req/s ambos). Payload 1MB via
      `/batch` en bench.R (mizu ~320 vs mirai ~415 req/s, limitado por el
      coordinador); NNG rechaza cuerpos > 1 MiB con 400 antes de Ciro
      (documentado en Known limitations).
- [x] Usabilidad/arquitectura: `app$guard()` + `add_route(guards=)`
      (coordinador antes de encolar en async/defer/batch, sin overhead en rutas
      sin guards), `app$attach(plugin)` con install/hooks/worker_setup y estado
      `request$context$plugins` (`.ctx$plugins` en batch), y `Router` publico
      con prefijos, anidamiento y herencia de opciones via `app$mount()`
      (PathRouter interno renombrado). Tests: `test-guards-plugins.R`,
      `test-router.R`.
- [x] Ergonomia y API: `app$run(port = ...)` (Quick start sin
      `BackendNanonext`), `BackendNanonext$start(port = ...)` con alias
      `http_port`; helpers `Response$json()`/`Response$text()` y
      `ciro_fetch()` (promesa + herencia de `context$timeout_ms`);
      `parse_body = FALSE` en rutas async para decodificar JSON en el worker;
      adaptador mirai con `.timeout` nativo y `mirai::stop_mirai()`; README
      con ejemplos `.req/.res`, aclaraciones de serializacion JSON, streaming
      hibrido, WebSockets y Rserve. Micro-batching implementado en
      `R/batch.R` + `.worker_batch_expr`: `batch = list(max_size, max_wait_ms,
      content_type)` en rutas async, handler `function(.reqs, .ctx)`,
      fan-out por elemento (valor plano/Response/HTTPError/error),
      timeouts/expiración en cola 504, cancelación nativa, `parse_body`
      default `FALSE` en batch (decodificación en worker), flush en drain y
      contabilidad de max_in_flight por request. API de serving separada:
      `serve()` bloqueante/supervisado y `serve_background()` con handle
      `CiroServe` (sin flag `background`). Tests:
      Produccion: endpoints `/health` y `/ready` (si la app no los define),
      `CiroServe$reload()` explicito para rolling restart en handles
      `serve_background()`, `client_max_body_size 1m;` en nginx generado,
      receta TLS/ACME con Caddy y smoke test del contenedor.
      `inst/tinytest/test-batch.R`; bench `/predict_batch` (~1600 req/s con
      handler de 10 ms/batch vs ~400 req/s con 10 ms por request en 4
      workers). Limpieza pre-release: `handler` en lugar
      de `FUN` en `add_route/add_get/add_post`; `BackendNanonext$start(port)`
      sin alias `http_port`; eliminada la interfaz abstracta `Backend`.

## Cambios por archivo

| Archivo | Cambio |
|---|---|
| `DESCRIPTION` | Quitar `Rserve`; añadir `nanonext`, `mirai`, `mizu`, `mori`, `yyjsonr` |
| `NAMESPACE` | Quitar `importFrom(Rserve, Rserve)`; el resto se usa vía `pkg::fn` |
| `R/zzz.R` | Quitar `.onAttach` de Rserve; header `Server` ahora reporta nanonext |
| `R/json.R` | `to_json`/`from_json` con yyjsonr + fallback jsonlite |
| `R/Backend.R` | Nuevo `BackendNanonext` (motor principal) |
| `R/BackendRserve.R` | Eliminado (backend legado retirado en la limpieza) |
| `R/Application.R` | `executor`, `async`, `share()`, `process_task()`, dispatch |
| `R/utils.R` | Helpers: parseo de query string, `%||%` |
| `inst/examples/*` | Ejemplo `hello` con BackendNanonext; nuevo ejemplo async+mori |
| `uvr.toml` | Dependencias actualizadas (nanonext, mirai, mizu, mori, yyjsonr) |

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
- **PROBLEMA RESUELTO (async bajo concurrencia)**: el async se degradaba a
  ~18 req/s por dos causas encadenadas: (1) `.worker_expr` arrastraba
  atributos `srcref/srcfile` del parser (~3,1 MB por payload, ~40 ms por
  dispatch al serializar); (2) el callback síncrono de `handler()` obliga a
  esperar dentro del callback, y `call_aio_` bloqueado dentro del loop de
  `later` no recibe la finalización (timeouts de 16-100 ms). Solución:
  expresión construida con `parse(keep.source = FALSE)` (payload de 1,6 KB)
  + `handler_stream` con respuestas diferidas por promesa (`promises::then`:
  el callback retorna al instante y la respuesta se envía desde el event
  loop cuando el worker termina). Respuestas ahora usan chunked
  transfer-encoding (sin Content-Length).

- **Benchmark (oha -z 15s -c 256, mismo host, 16 cores)**:
  * nanonext crudo (handler normal): 24-36K req/s
  * nanonext crudo (handler_stream): ~14-16K req/s (chunked)
  * Ciro sync: ~4.0K req/s hello por proceso (5.2x plumber), pipeline 171us
    (+2% con LD_PRELOAD=libjemalloc)
  * Ciro async (mirai/mizu, 4 workers): ~680-750 req/s hello
  * Carga pesada (handler 10ms): plumber 84 req/s vs Ciro async ~700 req/s
    (8.5x) - el caso de uso real (inferencia ML, microservicios)
  * Referencia del benchmark publico: httpuv ~6K, RestRserve viejo ~2.4K,
    plumber ~800; los lideres (Julia/Go/Rust) 40-70K son compilados
  * (antes de los fixes: async ~18 req/s; sync ~1.3K)

- **Body vacío + keep-alive**: nanonext no emite Content-Length para bodies
  vacíos y el cliente se queda colgado. Solución: `Content-Length: 0`
  explícito en `convert_response` (bug de nanonext, reportado upstream).
- **Servir archivos**: `Response$body = c(file = ...)` lee el archivo a memoria
  (raw) en el coordinador. Para archivos muy grandes convendrá
  `handler_file`/streaming (Fase 2).
- **Serialización al daemon**: el payload async son datos planos (~2KB,
  24µs) - el wire format resuelto arriba. Queda como optimización futura
  precargar el app en los daemons con `mirai::everywhere()`.


## Comparacion multi-proceso vs FastAPI (4 workers, misma maquina)

| Escenario | RPS | CPU (de 400%) | RSS |
|---|---|---|---|
| FastAPI+uvicorn hello | 16.273 | 387% | 256 MB |
| Ciro 4 procesos hello | 7.797 | 439% | 581 MB |
| FastAPI /work (10ms, threadpool) | 3.500 | 146% | 263 MB |
| Ciro /work (10ms, sync) | 695 | 68% | 581 MB |
| Ciro hello (hot path C++) | ~7.0K agregado 4 proc (arnes limitado), 3.26K/proc | | |

Actualizacion: el hot path C++ (parseo + respuesta + router) bajo el pipeline
a 227 us/req. El limite del arnes de 4 oha concurrentes ronda 7K req/s, asi
que el agregado por procesos no refleja el 3.26K/proceso.

Notas: la ventaja de FastAPI en /work viene del threadpool (40 hilos por
worker) para esperas I/O; con trabajo CPU-bound ambos quedan limitados por
nucleos. Ciro pesa mas por proceso (~145 MB vs ~64 MB) por el stack completo
precargado. El hot path tiene margen: parseo de request y respuesta aun en R.

## Ecosistema R vs uvicorn

Lo que existe: nanonext (servidor HTTP C), httpuv (libuv, engine de plumber),
plumber2 (framework moderno sobre httpuv con async mirai), RestRserve (legacy).
Ninguno implementa workers en el mismo puerto (SO_REUSEPORT). NNG solo fija
SO_REUSEADDR; nanonext no lo expone. Para competir con uvicorn haria falta:
(1) respuestas diferidas nativas en el servidor HTTP (hecho con streaming),
(2) SO_REUSEPORT/lista de listeners compartida en nanonext (upstream),
(3) hot path compilado (router hecho; parseo/respuesta pendiente),
(4) launcher multi-proceso (hecho con serve()).


## Estrategia de rendimiento real (produccion)

El cuello en cargas reales esta en serializacion JSON, estado compartido y
ejecucion paralela, no en el orquestador. Decisiones:
- JSON nativo con yyjsonr, encode directo a raw (sin copia a string).
- Estado de primera clase con mori: `app$share()` visible en
  `request$context$shared` para handlers sync, async y workers de `serve()`.
- Hibrido explicito: rutas ligeras sync, rutas pesadas async (mirai/mizu).
- Mejoras de bajo nivel pendientes: lazy parsing (marginal ~10us) y
  contribuciones upstream a nanonext (SO_REUSEPORT, bulk send, respuestas
  diferidas nativas) - los unicos cambios que suben el techo del servidor.


## Refactor de diseno (revision)

- Interfaz `Backend` real (`start(app, http_port, ...)`); `serve(backend =)`
  agnostico del transporte; entry point empaquetado `serve_worker()` con
  spec RDS (sin codigo R generado como strings).
- Ownership de workers: `Application` configura (`n_workers`, accesible),
  `Backend$start(n_workers = NULL)` respeta la configuracion y solo
  sobreescribe si se pasa; `serve(workers, n_workers)` = procesos vs
  workers async por proceso.
- `background = TRUE` usa proceso nuevo (sin fork de mcparallel).
- `serve()` en modo bloqueante supervisa y relanza workers caidos y hace
  cleanup con on.exit; config nginx adaptada a sync (keep-alive) vs
  async (streaming).
- Ejemplo Docker r-minimal + nginx en `examples/production/` (medido: sync
  4.3K via nginx, async 2.8K health / 556 predict 5ms, imagen 224MB).


## Correcciones de medicion y rendimiento

1. **KeepSource: true inflaba la serializacion**: cada metodo R6 serializaba
   ~1 MB por atributos `srcref` en cada nodo del cuerpo (`Request` 1.08 MB,
   `Application` 3.2 MB). Eliminado de DESCRIPTION: Request/Response ~26 KB,
   app ~246 KB.
2. **Handlers async creados en fabricas capturaban `app`**: el entorno del
   closure (frame de la funcion fabrica) incluia el Application completo;
   cada dispatch a mirai/mizu serializaba ~3.2 MB (~2.5 s de latencia por
   request bajo concurrencia). Ahora `add_route` poda el entorno de los
   handlers async con `codetools::findGlobals` (solo bindings referenciados,
   aplanando frames locales) y quita srcrefs: handler simple ~324 bytes. Los
   handlers sync no se tocan (conservan la semantica de estado mutable
   compartido).
3. **oha sobre chunked sin Connection: close**: nanonext cierra la conexion
   al terminar un stream; sin la cabecera, oha con keep-alive reportaba ~50%
   de requests fallidos ("connection closed before message completed") y su
   Requests/sec contaba intentos (~2x inflado). Ciro ahora envia
   `Connection: close` en respuestas streaming: success rate 100%. Numeros
   corregidos: async 4 workers ~430-500 hello (antes reportado ~800-900),
   10ms ~350-375 (techo 400 con 4 workers), handler_stream crudo ~8.8K
   (antes ~15-16K reportado). `inst/bench.R` reporta success rate.
4. **Produccion r-minimal (musl)**: sync 1.37K/proceso en contenedor vs 3.9K
   en host glibc (~2.8x); via nginx 4 workers 4.45K (100% ok, 0 errores),
   mizu /predict 5ms 544/s via nginx (161/s por proceso); imagen 225 MB,
   memoria ~0.9 GiB (sync) / ~1.4 GiB (mizu) con 4 workers + nginx.


## Optimizacion del hot path (rendimiento y mantenibilidad)

Objetivo: acercar el rendimiento HTTP de Ciro al techo del motor (nanonext)
sin perder los caminos lentos/correctos de la API.

### Sync
- Perfilado: `process_request` costaba ~120us de ~160us; `match_handler`
  hacia 3 llamadas `logger$trace` sin guardar (~25us), `run_response_phase`
  ~32us, `logger$enabled` x2 ~9us, `getOption` repetido, guardas por paso.
- Optimizaciones: nivel de logger numerico y chequeos hoisteados, logs de
  trace guardados, callbacks de middleware cacheados en listas planas,
  `handler_async` resuelto al registrar, request id perezoso, cabeceras de
  request reutilizadas in-place en el Request pool, plantillas cacheadas de
  headers/status de respuesta y vector wire de headers por combinacion.
- C++: `cpp_sync_dispatch` (Application) y `cpp_http_sync` (backend) usan un
  `dispatch_core` comun en `src/fast_path.cpp`: parseo de request, ruteo
  (`route_request_handler`), reset de respuesta, fast path de
  EncodeDecode, handler y respuesta wire en una llamada. Fallback automatico
  al pipeline R para middleware custom, apps async, logging debug/trace,
  traceback expandido, shared state, cookies/files y streaming.
- Resultado: sync /hello 3.9K -> **~18.7K req/s** (100% ok, oha -z 5s -c 64);
  pipeline in-process 124us -> 21us (plain), 238us -> 117us (JSON); JSON HTTP
  ~5.8K req/s. httpuv local ~1.4K; techo nanonext HTTP crudo ~43K; Rserve
  ~40K en tablas publicas no es HTTP (protocolo binario RPC).

### Async
- Cuellos medidos: constructores R6 (`Request$new`/`Response$new` ~114-136us
  cada uno en este entorno), `clone_response`, `.request_from_data` /
  `.response_from_data`, `promises::then` (~185us por request) y
  `promises::promise` con tryCatch/domain.
- Optimizaciones: pooling de `Request`/`Response` en coordinador y workers
  con fillers C++ (`cpp_fill_*_from_data`), conversion C++
  (`cpp_request_to_data`/`cpp_response_to_data`), eliminacion de
  `clone_response`, hook de finalizacion directo `.when_task_done`
  (mirai: `nanonext:::.keep` con contexto propio; mizu: hook en
  `onFulfilled`/`onRejected` del promise waiter; fallback `promises::then`),
  cache de workers de mirai, asserts R6 gateados por runtime asserts.
- Resultado: mirai 4 workers hello 472 -> **~1.55K req/s**; mizu 560 ->
  **~1.44K req/s**; /work 10ms ~380-395 req/s (techo 400 con 4 workers).
- Verificacion: 1140 tests (1211 con NOT_CRAN, incluyendo integracion HTTP
  real async mirai+mizu: JSON, POST body, shared state, errores y
  recuperacion) y `R CMD check` limpio (solo los 2 warnings de vignettes).

### Mantenibilidad
- Un solo `src/fast_path.cpp` con `dispatch_core`; helpers C++ documentados
  en `src/fast_env.h`; fallbacks explicitos a promises y al pipeline R.
- `inst/bench.R` mide pipeline y HTTP con success rate; docs y numeros
  actualizados en README, NEWS y este PLAN.


## Investigacion de contenedor (r-minimal + nginx) y JSON

- La comparacion inicial 18.7K (host, texto plano) vs 8.07K (contenedor,
  `/health` JSON) no era equivalente. Analisis:
  1. `r-minimal` define `CFLAGS/CXXFLAGS = -D__MUSL__ $(LTO)` con `LTO`
     vacio: todos los packages C/C++ (nanonext, Rcpp, yyjsonr, Ciro) se
     compilaban sin `-O2`. Corregido en `examples/production/Dockerfile` con
     `R_MAKEVARS_USER` y un `Makevars` con `-O2` para C/C++ antes de
     `installr`.
  2. `to_json_raw`/`to_json`/`from_json` recreaban `yyjsonr::opts_write_json`
     (~49us) en cada request. Cacheado por `auto_unbox` en `R/json.R`:
     pipeline JSON 117us -> 61us; HTTP JSON host 5.8K -> 10.6K req/s.
  3. `serve()` genera nginx con `worker_processes auto`, `multi_accept`,
     `keepalive_timeout 65`, `keepalive_requests 100000`,
     `proxy_socket_keepalive on` y `keepalive 256` upstream para apps sync.
     Las variantes de nginx dieron solo ~3% (no era el cuello).
- Resultado en contenedor (100% ok, 0 errores nginx, oha -z 5s -c 64):
  * sync `/ping` (texto): 20.1K via nginx, 8.19K por worker directo.
  * sync `/health` (JSON): 14.2K via nginx (antes 8.07K), 5.15K por worker.
  * mizu `/health` (ruta sync, JSON): 5.59K; `/ping` 7.15K.
  * mizu `/predict` (5 ms): 650 via nginx, 184 por worker directo.
  * imagen 225 MB; memoria ~1.0 GiB sync / ~1.5 GiB mizu.
- Regla de produccion confirmada: rutas ligeras sync (incluyendo JSON rapido
  con options cacheadas); rutas pesadas async; los workers IPC en R no
  compiten con un event loop in-process en rutas vacias (sin hilos en R).


## Transporte hibrido sync/async/streaming

- `Application$add_route` registra metadata de transporte por ruta
  (`private$stream_routes`): solo las rutas async (`async=TRUE` o executor
  async por defecto) y las `stream=TRUE` necesitan el handler de streaming.
- `.route_transport_specs()` deriva specs de matching: exact -> handler
  exacto, partial -> prefijo (sin slash final para NNG, con slash para
  nginx), regex -> prefijo estatico antes del primer parametro; un template
  con variable en el primer segmento o partial en `/` fuerza streaming
  global.
- `BackendNanonext` registra `handler_stream` por ruta para las rutas que lo
  necesitan y un `handler()` regular catch-all para las demas (probado que
  NNG elige el handler mas especifico independientemente del orden). El
  handler regular usa `cpp_http_sync`; `dispatch_core` detecta si el handler
  matcheado es async (`handler_async` env) y devuelve codigo 6 para que
  `Application$process_request` caiga al pipeline R; las rutas sync dentro de
  apps async siguen usando el fast path C++ (medido ~18.2K req/s en app
  hibrida mizu).
- `serve()` genera nginx hibrido: `location = /ruta` / `location /prefijo/`
  con HTTP/1.0 + Connection close + sin buffering solo para rutas streaming,
  y `location /` con upstream keepalive 256 para el resto
  (`build_nginx_config()` extraido y testeado).
- Resultado en contenedor (mizu, 4 workers, nginx): `/ping` 21.2K req/s y
  `/health` JSON 13.8K (antes 7.15K/5.59K con streaming global); `/predict`
  5ms 642 req/s. Host bench final: sync 19.0K / JSON 10.6K; mirai 1.54K /
  mizu 1.39K; /work 380/393.
- Limpieza: se elimino el reuso in-place de headers del Request (se usa
  `parse_headers_fast` directo; menos riesgo COW por ~3% de throughput) y se
  acotaron objetos C++ antes de `Rf_eval` para evitar leaks con errores R.
- Tests: 1212 unitarios + integracion real `test-hybrid-http.R` (serve
  background con mizu: rutas sync keep-alive, async POST, regex, stream,
  shared, 404, errores) y specs/nginx config; 1317 con NOT_CRAN.


## Handlers diferidos (ncurl_aio) y bus de workers

- `defer = TRUE` en `add_route`: el handler corre en el event loop del
  servidor y devuelve una promesa (p. ej. `nanonext::ncurl_aio()` con
  `promises::then()`), sin ocupar workers mirai/mizu. Recibe Request/Response
  propios por request (desde pools), se registra en `stream_routes` (transporte
  streaming + location nginx hibrida automatica), y `finalize_deferred()` corre
  middlewares de respuesta, errores/rechazos y libera pools. `dispatch_core`
  devuelve codigo 7 para que las rutas defer no pasen por el fast path C++;
  reglas: no combinar con `async=TRUE` ni `stream=TRUE`. Tests unitarios
  (`test-deferred.R`: exito, JSON middleware, errores, rechazo, Response
  directo, middleware custom, solicitudes intercaladas aisladas, nginx) e
  integracion real (`/defer` con `ncurl_aio` llamando a `/ping` del mismo
  worker a traves del event loop).
- Bus pub/sub de `serve()` sobre IPC de nanonext: `Application$on_message()`
  (callbacks en workers), `CiroServe$broadcast()` y
  `CiroServe$update_shared()` (recarga en caliente con `mori::share()` y
  referencias retenidas por el handle). Workers se suscriben en
  `serve_worker` antes de arrancar el backend y consumen mensajes con
  `recv_aio` + promesas recursivas en el event loop; `stop()` cierra el socket
  y limpia el IPC. Tests unitarios (`test-bus.R`) e integracion real en
  `test-hybrid-http.R` (broadcast -> callback en worker, update_shared ->
  /shared ve el modelo nuevo).
- Documentado en README (secciones de handlers diferidos, hot reload y
  patrones de ecosistema: crew, redux/rrq, duckdb, pool, curl pool).
