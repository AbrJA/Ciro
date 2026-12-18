# Production example: Docker (r-minimal) + nginx + Ciro workers

A self-contained deployment recipe for Ciro:

- `r-minimal` 4.6.0 base image (musl, small footprint)
- R dependencies installed with `installr -d` (the r-minimal idiom: temporary
  C/C++ toolchain, `-t` build deps, `-a` runtime deps)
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

curl localhost:8080/health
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
successful, container with `--network host`; `/health` returns JSON):

| Scenario | Requests/second |
|---|---|
| sync app, 4 workers + nginx (`/health`, JSON) | ~8,070 (0 nginx errors) |
| sync app, one worker direct (`/health`, JSON) | ~2,660 |
| async (mizu) app, 4 workers + nginx (`/health`, sync route, JSON) | ~3,960 |
| async (mizu) app, 4 workers + nginx (`/predict`, 5 ms handler) | ~653 |
| async (mizu) app, one worker direct (`/predict`, 5 ms) | ~183 |
| image size | ~225 MB |
| memory (4 workers + nginx, jemalloc) | ~0.9 GiB sync / ~1.4 GiB mizu |

Observations:

1. **`r-minimal` (musl) is ~2x slower than the host glibc R build**: the JSON
   `/health` route handles ~2.66K req/s per worker in the container vs ~5.8K
   on the host (the host plain-text benchmark reaches ~18.7K req/s per
   process without JSON encoding).
2. **Keep-alive only works for synchronous applications.** Async handlers use
   nanonext streaming responses, which hijack the connection: chunked
   encoding, no HTTP keep-alive. nginx therefore opens a new upstream
   connection per request in async mode; `serve()` generates the matching
   configuration automatically (HTTP/1.0 + `Connection: close` upstream, no
   keepalive pool). Ciro also sends `Connection: close` in streaming
   responses so HTTP/1.1 clients do not reuse the closed sockets. Native
   deferred responses in nanonext would remove this limitation.
3. **nginx is not the bottleneck for the sync mode**: ~8.1K req/s through
   nginx with 4 workers, where each worker alone handles ~2.66K req/s.
4. **`/predict` (5 ms)**: ~653 req/s through nginx with 4 processes x 1 mizu
   worker each (theoretical ceiling 4 / 5 ms = 800 req/s). Each worker
   process reaches ~183 req/s alone; raise `INPROC_WORKERS` to add compute
   workers per process.
5. Servers running with `serve(background = FALSE)` are supervised and
   restart crashed workers; `Ctrl+C` (SIGINT) stops nginx and all workers.

## How the proxy configuration is generated

`runner.R` calls `serve(app, port = PORT, workers = WORKERS, nginx = FALSE,
config_dir = CONFIG_DIR)`: the workers are started on `127.0.0.1:(PORT+1..N)`
and `serve()` writes `CONFIG_DIR/nginx.conf` adapted to the application:

```nginx
# synchronous application: pooled keep-alive upstream connections
http {
  proxy_http_version 1.1;
  proxy_set_header Connection "";
  upstream ciro_backend {
    least_conn;
    server 127.0.0.1:8081 max_fails=0;
    ...
    keepalive 128;
  }
  server {
    listen 0.0.0.0:8080;
    location / { proxy_pass http://ciro_backend; }
  }
}
```

```nginx
# asynchronous application: new upstream connection per request
http {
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
  process reaches ~18.7K req/s for a plain text route (~5.8K for JSON);
  keep `WORKERS` equal to the available CPU cores.
- `/dev/shm` is used by mori shared memory for `app$share()` state; with
  Docker's default 64 MB raise `--shm-size` when sharing large models (see
  `docker-compose.yml`).
- The shared-memory regions are owned by the `serve()` process: keep it alive
  while the workers run (the container entrypoint does this).
