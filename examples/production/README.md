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
| `entrypoint.sh` | Starts the workers and then `exec`s nginx in foreground |
| `docker-compose.yml` | One-command local deployment |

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

curl localhost:8080/ping      # plain text
curl localhost:8080/health    # JSON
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
| `CONFIG_DIR` | `/etc/ciro` | app RDS, worker specs/logs, generated `nginx.conf` |

## What the experiment shows

Measured on a 16-core Linux host with `oha -z 5s -c 64` (all runs 100%
successful, container with `--network host`):

| Scenario | Requests/second |
|---|---|
| sync app, 4 workers + nginx (`/ping`, plain text) | ~20,100 (0 nginx errors) |
| sync app, one worker direct (`/ping`, plain text) | ~8,190 |
| sync app, 4 workers + nginx (`/health`, JSON) | ~14,200 |
| sync app, one worker direct (`/health`, JSON) | ~5,150 |
| async (mizu) app, 4 workers + nginx (`/health`, sync route, JSON) | ~5,590 |
| async (mizu) app, 4 workers + nginx (`/ping`, sync route, plain text) | ~7,150 |
| async (mizu) app, 4 workers + nginx (`/predict`, 5 ms handler) | ~650 |
| async (mizu) app, one worker direct (`/predict`, 5 ms) | ~184 |
| image size | ~225 MB |
| memory (4 workers + nginx, jemalloc) | ~1.0 GiB sync / ~1.5 GiB mizu |

Observations:

1. **`r-minimal` compiles packages at `-O0` by default**: its `Makeconf` sets
   `CFLAGS/CXXFLAGS = -D__MUSL__ $(LTO)` with an empty `LTO`. The Dockerfile
   now writes a `Makevars` with `-O2` *before* `installr`, so nanonext, Rcpp,
   yyjsonr and Ciro's C++ fast path are optimized. Even so, musl is ~2x
   slower than the host glibc R build for equivalent routes (plain text
   `/ping`: ~8.2K req/s per worker here vs ~19-20K on the host; JSON
   `/health`: ~5.1K vs ~10.6K on the host).
2. **Apples-to-apples comparison**: the plain-text route reaches ~20.1K
   req/s through nginx with 4 workers (exceeding the host single-process
   figure), while the JSON route reaches ~14.2K req/s. An earlier 8.1K
   reading was the JSON route before caching `yyjsonr` option objects (which
   were rebuilt per response at ~50 us each); JSON encoding is now ~61 us in
   the in-process pipeline.
3. **Keep-alive only works for synchronous applications.** Async handlers use
   nanonext streaming responses, which hijack the connection: chunked
   encoding, no HTTP keep-alive. nginx therefore opens a new upstream
   connection per request in async mode; `serve()` generates the matching
   configuration automatically (HTTP/1.0 + `Connection: close` upstream, no
   keepalive pool). Ciro also sends `Connection: close` in streaming
   responses so HTTP/1.1 clients do not reuse the closed sockets. Native
   deferred responses in nanonext would remove this limitation.
4. **nginx is not the bottleneck for the sync mode**: tuning
   `worker_processes`, `multi_accept`, client keepalive and upstream
   `keepalive`/`proxy_socket_keepalive` changed throughput by only ~3%
   (20.5K -> 21.0K in isolation). The generated config now uses the tuned
   settings; sync mode serves ~20.1K req/s through nginx vs ~8.2K per
   standalone worker.
5. **`/predict` (5 ms)**: ~650 req/s through nginx with 4 processes x 1 mizu
   worker each (theoretical ceiling 4 / 5 ms = 800 req/s). Each worker
   process reaches ~184 req/s alone; raise `INPROC_WORKERS` to add compute
   workers per process.
6. Servers running with `serve(background = FALSE)` are supervised and
   restart crashed workers; `Ctrl+C` (SIGINT) stops nginx and all workers.

## How the proxy configuration is generated

`runner.R` calls `serve(app, port = PORT, workers = WORKERS, nginx = FALSE,
config_dir = CONFIG_DIR)`: the workers are started on `127.0.0.1:(PORT+1..N)`
and `serve()` writes `CONFIG_DIR/nginx.conf` adapted to the application:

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
    location / { proxy_pass http://ciro_backend; }
  }
}
```

```nginx
# asynchronous application: new upstream connection per request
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
    location / {
      proxy_pass http://ciro_backend;
      proxy_http_version 1.0;
      proxy_set_header Connection close;
    }
  }
}
```

`entrypoint.sh` waits for the generated file and runs `nginx -c
$CONFIG_DIR/nginx.conf -g 'daemon off;'`.

## Notes

- On a normal host installation (glibc R), a single synchronous worker
  process reaches ~19.2K req/s for a plain text route (~10.6K for a JSON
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
