#!/bin/sh
set -e

PORT="${PORT:-8080}"
WORKERS="${WORKERS:-4}"
CONFIG_DIR="${CONFIG_DIR:-/etc/ciro}"
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-35}"
mkdir -p "$CONFIG_DIR"

echo "starting ${WORKERS} Ciro workers (port ${PORT}, config ${CONFIG_DIR})"
Rscript /runner.R &
RUNNER_PID=$!

# wait for the workers and the generated nginx configuration
i=0
while [ ! -f "$CONFIG_DIR/nginx.conf" ]; do
  i=$((i + 1))
  if [ "$i" -gt 120 ]; then
    echo "ERROR: workers failed to start"
    cat "$CONFIG_DIR"/*.log 2>/dev/null || true
    kill -TERM "$RUNNER_PID" 2>/dev/null || true
    exit 1
  fi
  sleep 1
done

nginx -c "$CONFIG_DIR/nginx.conf" -g "daemon off;" &
NGINX_PID=$!

wait_drain() {
  i=0
  limit=$((DRAIN_TIMEOUT * 4))
  while [ "$i" -lt "$limit" ]; do
    nginx_alive=0
    runner_alive=0
    if [ -n "$NGINX_PID" ] && kill -0 "$NGINX_PID" 2>/dev/null; then
      nginx_alive=1
    fi
    if [ -n "$RUNNER_PID" ] && kill -0 "$RUNNER_PID" 2>/dev/null; then
      runner_alive=1
    fi
    if [ "$nginx_alive" -eq 0 ] && [ "$runner_alive" -eq 0 ]; then
      return 0
    fi
    sleep 0.25
    i=$((i + 1))
  done
  return 1
}

stop_all() {
  echo "shutdown requested: draining nginx and Ciro workers"
  if [ -n "$NGINX_PID" ] && kill -0 "$NGINX_PID" 2>/dev/null; then
    kill -QUIT "$NGINX_PID" 2>/dev/null || true
  fi
  if [ -n "$RUNNER_PID" ] && kill -0 "$RUNNER_PID" 2>/dev/null; then
    kill -TERM "$RUNNER_PID" 2>/dev/null || true
  fi
  if ! wait_drain; then
    kill -9 "$NGINX_PID" 2>/dev/null || true
    kill -9 "$RUNNER_PID" 2>/dev/null || true
  fi
}

trap 'stop_all; exit 0' TERM INT

# If nginx exits on its own, stop the workers too.
wait "$NGINX_PID" || true
if kill -0 "$RUNNER_PID" 2>/dev/null; then
  kill -TERM "$RUNNER_PID" 2>/dev/null || true
  if ! wait_drain; then
    kill -9 "$RUNNER_PID" 2>/dev/null || true
  fi
fi
