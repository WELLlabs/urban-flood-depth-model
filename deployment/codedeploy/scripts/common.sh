#!/bin/bash
# Shared by the CodeDeploy hooks. Source it; do not run it.
# The host nginx (80/443), its sites, domains and certificates are managed BY HAND on the EC2;
# these hooks only touch this app's own Compose projects.
#
# Zero-downtime (blue/green) layout on the EC2, per app:
#   127.0.0.1:$APP_PORT          router nginx (project <app>-router, always running)
#   127.0.0.1:$APP_PORT+1000     blue  color (project <app>-blue)
#   127.0.0.1:$APP_PORT+2000     green color (project <app>-green)
#   $APP_DIR/active_color        which color the router sends traffic to
# A deploy starts the idle color, health-checks it directly, reloads the router to it
# (in-flight requests finish on the old color), checks through the router, then stops the
# old color after a drain period.
set -euo pipefail

APP=urban-flood-depth
APP_DIR=/opt/$APP
HEALTH_SERVICE=web              # container with a Docker healthcheck
HEALTH_PATHS=(/health /)        # must answer 2xx on the color's port and through the router
DRAIN_SECONDS=60                # old color keeps running this long after the switch
VOLUMES=(urban-flood-depth_flood_data urban-flood-depth_flood_reports) # external in docker-compose.yml, shared by both colors

ROUTER_CONTAINER=$APP-router
ROUTER=(docker compose -p "$APP-router" --project-directory "$APP_DIR/router"
        -f "$APP_DIR/router/docker-compose.yml" --env-file "$APP_DIR/.env")

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

load_env() {
  [ -f "$APP_DIR/.env" ] || { log "Missing $APP_DIR/.env"; exit 1; }
  set -a
  # shellcheck disable=SC1091
  . "$APP_DIR/.env"
  set +a
  : "${APP_PORT:?missing in deploy.env}"
}

color_port() { # blue|green -> its 127.0.0.1 port
  case "$1" in
    blue)  echo $((APP_PORT + 1000)) ;;
    green) echo $((APP_PORT + 2000)) ;;
    *) log "unknown color: $1"; return 1 ;;
  esac
}

active_color() { [ -s "$APP_DIR/active_color" ] && tr -d '[:space:]' < "$APP_DIR/active_color" || true; }
other_color() { [ "$1" = blue ] && echo green || echo blue; }
next_color() { other_color "$(active_color || true)"; } # first deploy: blue

# Data volumes are created once (or reused from the pre-blue/green layout: same names) and
# are external to both color projects, so no "docker compose down" can ever remove them.
ensure_volumes() {
  local v
  for v in "${VOLUMES[@]}"; do
    docker volume inspect "$v" >/dev/null 2>&1 || { docker volume create "$v" >/dev/null; log "Created volume $v"; }
  done
}

compose_color() { # color, compose args...
  local color="$1"; shift
  COLOR_PORT="$(color_port "$color")" docker compose -p "$APP-$color" \
    --project-directory "$APP_DIR" -f "$APP_DIR/docker-compose.yml" "$@"
}

color_running() { [ -n "$(compose_color "$1" ps -q 2>/dev/null)" ]; }

# Health of one color, checked directly on its port (never through the router).
color_healthy() { # color
  local color="$1" port id status path
  port="$(color_port "$color")"
  id="$(compose_color "$color" ps -q "$HEALTH_SERVICE")"
  [ -n "$id" ] || return 1
  status="$(docker inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null || true)"
  [ "$status" = healthy ] || return 1
  for path in "${HEALTH_PATHS[@]}"; do
    curl -fsS --max-time 10 -o /dev/null "http://127.0.0.1:$port$path" || return 1
  done
}

wait_until() { # description, command... (5 min)
  local what="$1"; shift
  for _ in $(seq 1 60); do
    if "$@" >/dev/null 2>&1; then log "OK   $what"; return 0; fi
    sleep 5
  done
  log "FAIL $what"
  return 1
}

# Point the router at a color: render, nginx -t, graceful reload. Starts the router if needed.
# On a failed config test the previous config is restored and the router keeps serving.
switch_router() { # color
  local color="$1" port conf="$APP_DIR/router/conf.d/default.conf"
  port="$(color_port "$color")"
  mkdir -p "$APP_DIR/router/conf.d"
  [ -f "$conf" ] && cp -p "$conf" "$conf.bak"
  sed -e "s/__APP_PORT__/$APP_PORT/g" -e "s/__ACTIVE_PORT__/$port/g" \
    "$APP_DIR/router/default.conf.tpl" > "$conf.tmp"
  mv "$conf.tmp" "$conf"
  "${ROUTER[@]}" up -d # no-op when already running with the same definition
  if docker exec "$ROUTER_CONTAINER" nginx -t; then
    docker exec "$ROUTER_CONTAINER" nginx -s reload
    rm -f "$conf.bak"
    echo "$color" > "$APP_DIR/active_color"
    log "router: 127.0.0.1:$APP_PORT -> $color (127.0.0.1:$port)"
  else
    log "router: config test failed, keeping the previous target"
    if [ -f "$conf.bak" ]; then mv "$conf.bak" "$conf"; docker exec "$ROUTER_CONTAINER" nginx -s reload || true; fi
    return 1
  fi
}

# Stack from before blue/green (single Compose project named $APP, publishing $APP_PORT).
remove_legacy_stack() {
  local ids
  ids="$(docker ps -aq --filter "label=com.docker.compose.project=$APP")"
  if [ -n "$ids" ]; then
    log "Removing the pre-blue/green stack (project $APP) to free 127.0.0.1:$APP_PORT"
    # shellcheck disable=SC2086
    docker rm -f $ids >/dev/null
  fi
}
