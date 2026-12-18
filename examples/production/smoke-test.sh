#!/bin/sh
# End-to-end smoke test for the production container:
#   - /health (liveness) and /ready (readiness)
#   - synchronous route (/ping) and asynchronous route (/predict)
#   - request body > 1 MiB rejected at the nginx edge with 413
#   - SIGTERM drains an in-flight async request and exits cleanly
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
IMAGE="${CIRO_SMOKE_IMAGE:-ciro-prod-smoke}"
PORT="${CIRO_SMOKE_PORT:-18080}"
NAME="ciro-smoke-$$"
TMP=$(mktemp -d)
SLOW_PID=""

cleanup() {
  if [ -n "$SLOW_PID" ]; then
    kill "$SLOW_PID" 2>/dev/null || true
  fi
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

if [ "${CIRO_SMOKE_SKIP_BUILD:-0}" != "1" ]; then
  echo "==> building $IMAGE"
  docker build -f "$ROOT/examples/production/Dockerfile" -t "$IMAGE" "$ROOT" >/dev/null
fi

echo "==> starting container on port $PORT"
docker run -d --name "$NAME" --network host \
  -e PORT="$PORT" \
  -e WORKERS=2 \
  -e INPROC_WORKERS=2 \
  -e CIRO_EXECUTOR=mizu \
  -e CIRO_PREDICT_DELAY_MS=1500 \
  "$IMAGE" >/dev/null

BASE="http://127.0.0.1:$PORT"

check_status() {
  label=$1 expected=$2
  shift 2
  code=$(curl -sS --max-time 10 -o "$TMP/body" -w '%{http_code}' "$@" 2>"$TMP/curl_err" || true)
  if [ "$code" != "$expected" ]; then
    echo "FAIL: $label returned HTTP $code (expected $expected)" >&2
    cat "$TMP/body" >&2 || true
    cat "$TMP/curl_err" >&2 || true
    echo "--- container logs ---" >&2
    docker logs "$NAME" >&2 || true
    exit 1
  fi
  echo "ok: $label -> $code"
}

# wait for nginx + workers readiness
i=0
code="000"
while [ "$i" -lt 120 ]; do
  code=$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' "$BASE/ready" 2>/dev/null || true)
  [ "$code" = "200" ] && break
  sleep 0.25
  i=$((i + 1))
done
if [ "$code" != "200" ]; then
  echo "FAIL: /ready never returned 200" >&2
  docker logs "$NAME" >&2 || true
  exit 1
fi
echo "ok: /ready -> 200"

check_status "/health" 200 "$BASE/health"
if ! grep -q '"status"' "$TMP/body"; then
  echo "FAIL: /health body was not JSON ok" >&2
  cat "$TMP/body" >&2
  exit 1
fi
check_status "/ping (sync)" 200 "$BASE/ping"
if [ "$(cat "$TMP/body")" != "pong" ]; then
  echo "FAIL: /ping body was not pong" >&2
  cat "$TMP/body" >&2
  exit 1
fi
check_status "/predict (async)" 200 -X POST -H "Content-Type: application/json" -d '{}' "$BASE/predict"
if ! grep -q '"model"' "$TMP/body"; then
  echo "FAIL: /predict body missing model" >&2
  cat "$TMP/body" >&2
  exit 1
fi

# > 1 MiB request body should be rejected by nginx with 413 before NNG
dd if=/dev/zero of="$TMP/big.bin" bs=1024 count=1500 2>/dev/null
check_status "payload > 1 MiB" 413 -X POST -H "Content-Type: application/octet-stream" --data-binary "@$TMP/big.bin" "$BASE/predict"

# in-flight async request should finish during graceful drain
echo "==> checking graceful drain with in-flight /predict"
curl -sS --max-time 10 -o "$TMP/slow_body" -w '%{http_code}' \
  -X POST -H "Content-Type: application/json" -d '{}' "$BASE/predict" \
  > "$TMP/slow_code" 2>"$TMP/slow_err" &
SLOW_PID=$!
sleep 0.4
docker kill -s TERM "$NAME" >/dev/null
wait "$SLOW_PID" || true
SLOW_PID=""
SLOW_CODE=$(cat "$TMP/slow_code" 2>/dev/null || echo "000")
if [ "$SLOW_CODE" != "200" ]; then
  echo "FAIL: in-flight /predict returned HTTP $SLOW_CODE" >&2
  cat "$TMP/slow_err" >&2 || true
  echo "--- container logs ---" >&2
  docker logs "$NAME" >&2 || true
  exit 1
fi
if ! grep -q '"model"' "$TMP/slow_body"; then
  echo "FAIL: in-flight /predict body incomplete" >&2
  cat "$TMP/slow_body" >&2
  exit 1
fi
echo "ok: in-flight /predict completed during drain -> 200"

i=0
running="true"
while [ "$i" -lt 80 ]; do
  running=$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || echo "false")
  [ "$running" = "false" ] && break
  sleep 0.25
  i=$((i + 1))
done
if [ "$running" != "false" ]; then
  echo "FAIL: container did not stop after SIGTERM" >&2
  docker logs "$NAME" >&2 || true
  exit 1
fi
EXIT_CODE=$(docker inspect -f '{{.State.ExitCode}}' "$NAME")
if [ "$EXIT_CODE" != "0" ]; then
  echo "FAIL: container exit code $EXIT_CODE (expected 0)" >&2
  docker logs "$NAME" >&2 || true
  exit 1
fi
if ! docker logs "$NAME" 2>&1 | grep -q "shutdown requested"; then
  echo "FAIL: entrypoint did not log shutdown" >&2
  docker logs "$NAME" >&2 || true
  exit 1
fi
echo "ok: graceful drain exit code 0"
echo "SMOKE TEST PASSED"
