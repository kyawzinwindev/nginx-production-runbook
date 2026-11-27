#!/usr/bin/env bash
# Local Ubuntu practice container for Nginx experiments. Safe: nothing touches the host.
# Usage: ./scripts/docker-nginx-lab.sh [start|shell|stop|reset|status]
set -euo pipefail

NAME="nginx-lab"
IMAGE="ubuntu:24.04"
HOST_PORT="8080"
PACKAGES="nginx curl python3 iproute2 openssl"

die() { echo "error: $*" >&2; exit 1; }
command -v docker >/dev/null 2>&1 || die "docker not found"
docker info >/dev/null 2>&1 || die "docker daemon not running"

exists()  { docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; }
running() { docker ps    --format '{{.Names}}' | grep -qx "$NAME"; }

start() {
  if running; then echo "$NAME already running"; return; fi
  if exists; then docker start "$NAME" >/dev/null
  else
    echo "Creating $NAME from $IMAGE (port ${HOST_PORT}->80)..."
    docker run -d --name "$NAME" -p "${HOST_PORT}:80" "$IMAGE" sleep infinity >/dev/null
    docker exec "$NAME" bash -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${PACKAGES} >/dev/null"
  fi
  docker exec "$NAME" bash -c "nginx -t && (pgrep nginx >/dev/null || nginx)"
  echo "Verifying..."
  sleep 1
  curl -fsS -o /dev/null -w "http://localhost:${HOST_PORT} -> HTTP %{http_code}\n" "http://localhost:${HOST_PORT}" \
    || echo "warning: no response yet; check: docker logs $NAME"
  cat <<EOF

Lab ready. Next:
  $0 shell        # open a shell inside the container
  Configs:        /etc/nginx/sites-available, /etc/nginx/sites-enabled
  Test + reload:  nginx -t && nginx -s reload
  Logs:           tail -f /var/log/nginx/error.log
  Copy a config:  docker cp configs/reverse-proxy-node.conf $NAME:/etc/nginx/sites-available/project
  Fake backend:   python3 -m http.server 3000 --bind 127.0.0.1   (inside container)
EOF
}

case "${1:-start}" in
  start)  start ;;
  shell)  running || start; docker exec -it "$NAME" bash ;;
  stop)   exists && docker stop "$NAME" >/dev/null && echo "stopped" || echo "not running" ;;
  reset)  exists && docker rm -f "$NAME" >/dev/null; echo "removed $NAME"; start ;;
  status) docker ps -a --filter "name=^${NAME}$" ;;
  *)      die "usage: $0 [start|shell|stop|reset|status]" ;;
esac
