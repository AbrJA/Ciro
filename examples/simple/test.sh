#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

server_group=""
server_log=""

kill_server() {
  if [ -n "$server_group" ]; then
    kill -TERM -- -"$server_group" 2>/dev/null || true
    wait "$server_group" 2>/dev/null || true
    server_group=""
  fi
  if [ -n "$server_log" ]; then
    rm -f "$server_log"
    server_log=""
  fi
}
trap kill_server EXIT

start_server() {
  local mode=$1 port=$2
  shift 2
  server_log=$(mktemp)
  setsid uvr run -q server.R -- "$mode" "$port" "$@" >"$server_log" 2>&1 &
  server_group=$!
}

wait_ready() {
  local base=$1
  for _ in $(seq 1 100); do
    if curl -sf --max-time 1 "$base/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
  done
  echo "Server at $base did not become ready" >&2
  cat "$server_log" >&2
  return 1
}

run_case() {
  local mode=$1 port=$2
  echo "== $mode (port $port) =="
  start_server "$mode" "$port"
  wait_ready "http://127.0.0.1:$port"
  hurl --test --no-output \
    --variable base="http://127.0.0.1:$port" \
    --variable expected_executor="$mode" \
    api.hurl
  kill_server
}

run_serve_case() {
  local port=8083 workers=3
  echo "== serve (port $port, worker ports $((port + 1))-$((port + workers))) =="
  start_server serve "$port" "$workers"
  local pids=()
  for i in $(seq 1 "$workers"); do
    local base="http://127.0.0.1:$((port + i))"
    wait_ready "$base"
    pids+=("$(curl -s "$base/pid" | sed -n 's/.*"server_process":\([0-9]*\).*/\1/p')")
    hurl --test --no-output \
      --variable base="$base" \
      --variable expected_executor=mirai \
      api.hurl
  done
  local unique
  unique=$(printf '%s\n' "${pids[@]}" | sort -u | wc -l)
  if [ "$unique" -ne "$workers" ]; then
    echo "Expected $workers distinct worker processes, got: ${pids[*]}" >&2
    return 1
  fi
  echo "worker pids: ${pids[*]}"
  kill_server
}

run_case sync 8080
run_case mirai 8081
run_case mizu 8082
run_serve_case

echo "All modes passed"
