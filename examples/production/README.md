# Production example: Docker (r-minimal) + nginx + Ciro workers

A self-contained deployment recipe for Ciro:

- `r-minimal` 4.6.0 base image (musl, small footprint)
- R dependencies installed with `installr -d` (the r-minimal idiom: temporary
  C/C++ toolchain, `-t` build deps, `-a` runtime deps)
- `-O2` Makevars for packaged C/C++ code (r-minimal's Makeconf otherwise
  compiles packages without optimization - see Notes)
- Ciro installed from the local source tree
- `nginx` in front of N Ciro worker processes (`Ciro::serve()` generates the
  matching configuration at startup)
- `jemalloc` preloaded (`LD_PRELOAD`)

Files:

| File | Purpose |
|---|---|
| `Dockerfile` | Image definition (build context = repository root) |
| `runner.R` | Runs inside the container: builds the demo app, calls `serve()` |
| `entrypoint.sh` | Starts the workers and nginx, traps `SIGTERM`/`SIGINT` and drains both |
| `docker-compose.yml` | One-command local deployment (HTTP on port 8080) |
| `Caddyfile` | Automatic HTTPS/ACME reverse proxy in front of Ciro |
| `docker-compose.tls.yml` | Ciro + Caddy deployment for automatic TLS (ports 80/443) |
| `smoke-test.sh` | Container smoke test: health/ready, sync/async, 413 limit, SIGTERM drain |

## Build and run

```sh
# from the repository root
docker build -f examples/production/Dockerfile -t ciro-prod .

# sync application (light routes, HTTP keep-alive)
docker run --rm --network host -e WORKERS=4 -e CIRO_EXECUTOR=sync ciro-prod

# async application (mizu executor inside every worker process)
docker run --rm --network host -e WORKERS=4 -e CIRO_EXECUTOR=mizu ciro-prod

# or with compose
docker compose -f examples/production/docker-compose.yml up --build

curl localhost:8080/health    # liveness (custom JSON route in runner.R)
curl localhost:8080/ready     # readiness (built-in; 503 while draining)
curl localhost:8080/ping      # plain text, synchronous
curl -X POST localhost:8080/predict
```

Environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `PORT` | `8080` | public port (nginx) |
| `WORKERS` | `4` | number of worker **processes** (each with its own HTTP server) |
| `INPROC_WORKERS` | `1` | async workers (mirai daemons / mizu pool) **per process** |
| `CIRO_EXECUTOR` | `mirai` | `sync`, `mirai` or `mizu` |
| `CIRO_LOG_LEVEL` | `off` | application log level |
| `CIRO_PREDICT_DELAY_MS` | `5` | simulated async work per `/predict` call (used by the smoke test to exercise drain) |
| `CONFIG_DIR` | `/etc/ciro` | app RDS, worker specs/logs, generated `nginx.conf` |

## What the experiment shows

Measured on a 16-core Linux host with `oha -z 5s -c 64` (all runs 100%
successful, container with `--network host`):

| Scenario | Requests/second |
|---|---|
| sync app, 4 workers + nginx (`/ping`, plain text) | ~20,300 (0 nginx errors) |
| sync app, one worker direct (`/ping`, plain text) | ~8,120 |
| sync app, 4 workers + nginx (`/health`, JSON) | ~14,400 |
| sync app, one worker direct (`/health`, JSON) | ~5,170 |
| async (mizu) app, 4 workers + nginx (`/ping`, sync route, plain text) | ~21,200 |
| async (mizu) app, 4 workers + nginx (`/health`, sync route, JSON) | ~13,750 |
| async (mizu) app, 4 workers + nginx (`/predict`, 5 ms async handler) | ~642 |
| async (mizu) app, one worker direct (`/predict`, 5 ms) | ~185 |
| image size | ~225 MB |
| memory (4 workers + nginx, jemalloc) | ~1.0 GiB sync / ~1.5 GiB mizu |

Observations:

1. **`r-minimal` compiles packages at `-O0` by default**: its `Makeconf` sets
   `CFLAGS/CXXFLAGS = -D__MUSL__ $(LTO)` with an empty `LTO`. The Dockerfile
   now writes a `Makevars` with `-O2` *before* `installr`, so nanonext, Rcpp,
   yyjsonr and Ciro's C++ fast path are optimized. Even so, musl is ~2x
   slower than the host glibc R build for equivalent routes (plain text
   `/ping`: ~8.1K req/s per worker here vs ~19K on the host; JSON `/health`:
   ~5.2K vs ~10.6K on the host).
2. **Apples-to-apples comparison**: the plain-text route reaches ~20.3K
   req/s through nginx with 4 workers (exceeding the host single-process
   figure), while the JSON route reaches ~14.4K req/s. An earlier 8.1K
   reading was the JSON route before caching `yyjsonr` option objects (which
   were rebuilt per response at ~50 us each); JSON encoding is now ~53 us in
   the in-process pipeline.
3. **Hybrid transport keeps keep-alive on sync routes even with an async
   executor**: the mizu app has `/ping` and `/health` with `async = FALSE` and
   `/predict` async. In the container these sync routes reach ~21.2K (plain)
   and ~13.75K (JSON) through nginx - the same as the pure sync app - while
   `/predict` still runs in mizu workers (~642 req/s for a 5 ms handler).
   `serve()` generates per-route nginx locations: `location = /predict` uses
   HTTP/1.0 + `Connection: close` without buffering, the default location
   keeps the upstream keepalive pool (`keepalive 256`).
4. **Keep-alive only works for the regular (synchronous) transport.** Async
   and streaming routes use nanonext streaming responses, which hijack the
   connection: chunked encoding, no HTTP keep-alive. For those routes nginx
   opens a new upstream connection per request; Ciro also sends
   `Connection: close` in streaming responses so HTTP/1.1 clients do not
   reuse the closed sockets. Only a catch-all streaming route pattern forces
   streaming mode for the whole application.
5. **nginx is not the bottleneck**: tuning `worker_processes`, `multi_accept`,
   client keepalive and upstream `keepalive`/`proxy_socket_keepalive` changed
   throughput by only ~3% in isolation. The generated config uses the tuned
   settings; sync mode serves ~20.3K req/s through nginx vs ~8.1K per
   standalone worker.
6. **`/predict` (5 ms)**: ~642 req/s through nginx with 4 processes x 1 mizu
   worker each (theoretical ceiling 4 / 5 ms = 800 req/s). Each worker
   process reaches ~185 req/s alone; raise `INPROC_WORKERS` to add compute
   workers per process.
7. Servers running with blocking `serve()` are supervised and
   restart crashed workers; `Ctrl+C` (SIGINT) stops nginx and all workers.

## How the proxy configuration is generated

`runner.R` calls blocking `serve(app, port = PORT, workers = WORKERS, nginx = FALSE,
config_dir = CONFIG_DIR)`: the workers are started on `127.0.0.1:(PORT+1..N)`
and `serve()` writes `CONFIG_DIR/nginx.conf` adapted to the application. With
the default `mirai`/`mizu` executor this is a hybrid application (`/ping` and
`/health` use `async = FALSE`, `/predict` is async), so nginx gets a
streaming location for `/predict` and a keepalive default location for the
sync routes:

```nginx
# synchronous application: pooled keep-alive upstream connections
worker_processes auto;
events { worker_connections 8192; multi_accept on; }
http {
  access_log off;
  keepalive_timeout 65;
  keepalive_requests 100000;
  proxy_http_version 1.1;
  proxy_set_header Connection "";
  proxy_set_header Host $host;
  proxy_socket_keepalive on;
  upstream ciro_backend {
    least_conn;
    server 127.0.0.1:8081 max_fails=0;
    ...
    keepalive 256;
  }
  server {
    listen 0.0.0.0:8080;
    client_max_body_size 1m;
    location / { proxy_pass http://ciro_backend; }
  }
}
```

```nginx
# hybrid application: streaming only for async/stream routes
http {
  keepalive_timeout 65;
  keepalive_requests 100000;
  proxy_http_version 1.1;
  proxy_set_header Connection "";
  proxy_set_header Host $host;
  proxy_socket_keepalive on;
  upstream ciro_backend {
    least_conn;
    server 127.0.0.1:8081 max_fails=0;
    ...
    keepalive 256;
  }
  server {
    listen 0.0.0.0:8080;
    client_max_body_size 1m;
    location = /predict {
      proxy_pass http://ciro_backend;
      proxy_http_version 1.0;
      proxy_set_header Host $host;
      proxy_set_header Connection close;
      proxy_buffering off;
      proxy_request_buffering off;
    }
    location / { proxy_pass http://ciro_backend; }
  }
}
```

```nginx
# catch-all streaming route (fallback): new upstream connection per request
worker_processes auto;
events { worker_connections 8192; multi_accept on; }
http {
  access_log off;
  keepalive_timeout 65;
  keepalive_requests 100000;
  proxy_set_header Host $host;
  proxy_buffering off;
  proxy_request_buffering off;
  upstream ciro_backend {
    least_conn;
    server 127.0.0.1:8081 max_fails=0;
    ...
  }
  server {
    listen 0.0.0.0:8080;
    client_max_body_size 1m;
    location / {
      proxy_pass http://ciro_backend;
      proxy_http_version 1.0;
      proxy_set_header Connection close;
    }
  }
}
```

`entrypoint.sh` waits for the generated file and runs `nginx -c
$CONFIG_DIR/nginx.conf -g 'daemon off;'`. On `SIGTERM`/`SIGINT` it quits nginx
gracefully (`SIGQUIT`) and sends `SIGTERM` to the Ciro workers in parallel, so
workers finish in-flight async/deferred requests and reject new ones with
`503` while nginx stops accepting clients. It waits up to `DRAIN_TIMEOUT`
seconds (default `35`, above the default `shutdown_timeout = 30`) before
forcing termination.

## Health, readiness and request limits

If your application does not define them, `Ciro::serve()` registers
lightweight `GET /health` (liveness, plain `"ok"`) and `GET /ready`
(readiness, plain `"ready"`; returns `503` during graceful drain) routes.
With nginx in front, an automatically added `/health` is answered directly by
nginx so liveness stays healthy while workers drain; custom `/health`
handlers in the app are preserved (as in `runner.R`, which returns JSON).

The generated nginx configuration includes `client_max_body_size 1m;`
explicitly, matching nanonext/NNG's HTTP server limit. Payloads larger than
1 MiB get a clean `413 Payload Too Large` from nginx at the edge instead of an
opaque `400 Bad Request` from NNG. For larger uploads use a dedicated upload
service or presigned object-storage URLs (S3/GCS) rather than sending huge
bodies through Ciro; streaming request bodies are not supported yet.

## TLS / ACME with Caddy

TLS is terminated at the proxy, not inside Ciro. The minimal recipe uses
[Caddy](https://caddyserver.com/) for automatic HTTPS/ACME:

```sh
CIRO_DOMAIN=api.example.com \
  docker compose -f examples/production/docker-compose.tls.yml up --build -d
```

Caddy listens on ports 80/443, obtains/renews certificates, compresses
responses and proxies to `ciro:8080` (the generated Ciro nginx sits behind
it); certificates and Caddy state persist in the `caddy_data` / `caddy_config`
volumes. For a classic nginx + certbot setup, terminate TLS in a frontend
nginx server/proxy block that forwards to Ciro's port 8080 and reload nginx
with the renewed certificates.

## Smoke test

`smoke-test.sh` builds the image (unless `CIRO_SMOKE_SKIP_BUILD=1`) and runs a
container on `CIRO_SMOKE_PORT` (default `18080`, host network), then checks:

- `/health` and `/ready` return `200`;
- `GET /ping` (synchronous) returns `pong`;
- `POST /predict` (async `mizu` route) returns JSON;
- a request body larger than 1 MiB receives `413` from nginx;
- `SIGTERM` during an in-flight slow `/predict` lets the response finish
  (`200`) and the container exits with code `0` after logging the graceful
  shutdown.

```sh
./examples/production/smoke-test.sh
```

## Notes

- On a normal host installation (glibc R), a single synchronous worker
  process reaches ~19K req/s for a plain text route (~10.6K for a JSON
  route); keep `WORKERS` equal to the available CPU cores.
- Keep light routes synchronous (`async = FALSE`, the default) and reserve
  `async = TRUE` for handlers taking more than a few milliseconds; R worker
  processes cannot beat the in-process event loop on empty async routes.
- The `Makevars` created in the Dockerfile enables `-O2` for C/C++ packages:
  r-minimal's `Makeconf` sets `CFLAGS = -D__MUSL__ $(LTO)` with an empty
  `LTO`. Keep this if you install additional packages in the image.
- `/dev/shm` is used by mori shared memory for `app$share()` state; with
  Docker's default 64 MB raise `--shm-size` when sharing large models (see
  `docker-compose.yml`).
- The shared-memory regions are owned by the `serve()` process: keep it alive
  while the workers run (the container entrypoint does this).
