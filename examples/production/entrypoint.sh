#!/bin/sh
set -e

PORT="${PORT:-8080}"
WORKERS="${WORKERS:-4}"
CONFIG_DIR="${CONFIG_DIR:-/etc/ciro}"
mkdir -p "$CONFIG_DIR"

echo "starting ${WORKERS} Ciro workers (port ${PORT}, config ${CONFIG_DIR})"
Rscript /runner.R &

# wait for the workers and the generated nginx configuration
i=0
while [ ! -f "$CONFIG_DIR/nginx.conf" ]; do
  i=$((i + 1))
  if [ "$i" -gt 120 ]; then
    echo "ERROR: workers failed to start"
    cat "$CONFIG_DIR"/*.log 2>/dev/null || true
    exit 1
  fi
  sleep 1
done

exec nginx -c "$CONFIG_DIR/nginx.conf" -g "daemon off;"
