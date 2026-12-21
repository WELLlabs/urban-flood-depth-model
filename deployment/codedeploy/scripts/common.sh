#!/bin/bash
# Shared by the CodeDeploy hooks. Source it; do not run it.
# The host nginx (80/443), its sites, domains and certificates are managed BY HAND on the EC2;
# these hooks only touch this app's own Compose projects.
#
# Folder layout on the EC2, per app (/opt/<app>):
#   app/      code from the pipeline (CodeDeploy destination; overwritten by every deploy)
#   shared/   batch.env (from deploy.env), backend.env (from Secrets Manager), active_color
#   logs/     one folder per component; see prepare_layout
#
# Zero-downtime (blue/green) layout on the EC2, per app:
#   127.0.0.1:$APP_PORT          router nginx (project <app>-router, always running)
#   127.0.0.1:$APP_PORT+1000     blue  color (project <app>-blue)
#   127.0.0.1:$APP_PORT+2000     green color (project <app>-green)
#   $SHARED_DIR/active_color     which color the router sends traffic to
# A deploy starts the idle color, health-checks it directly, reloads the router to it
# (in-flight requests finish on the old color), checks through the router, then stops the
# old color after a drain period.
set -euo pipefail

APP=urban-flood-depth
BASE_DIR=/opt/$APP
APP_DIR=$BASE_DIR/app           # code from the pipeline (CodeDeploy destination)
SHARED_DIR=$BASE_DIR/shared     # batch.env, backend.env, active_color: written by the hooks, survive deploys
export LOG_DIR=$BASE_DIR/logs   # Compose mounts $LOG_DIR/<component>; backend/ frontend/ nginx/ deploy/ system/
LOG_SUBDIRS=(backend nginx deploy system)
HEALTH_SERVICE=web              # container with a Docker healthcheck
HEALTH_PATHS=(/health /)        # must answer 2xx on the color's port and through the router
DRAIN_SECONDS=60                # old color keeps running this long after the switch
VOLUMES=(urban-flood-depth_flood_data urban-flood-depth_flood_reports) # external in docker-compose.yml, shared by both colors

ROUTER_CONTAINER=$APP-router
ROUTER=(docker compose -p "$APP-router" --project-directory "$APP_DIR/router"
        -f "$APP_DIR/router/docker-compose.yml" --env-file "$SHARED_DIR/batch.env")

mkdir -p "$LOG_DIR/deploy"
# Everything a hook prints is also kept in logs/deploy/deploy.log (CodeDeploy keeps its own copy).
exec > >(tee -a "$LOG_DIR/deploy/deploy.log") 2>&1

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

load_env() {
  [ -f "$SHARED_DIR/batch.env" ] || { log "Missing $SHARED_DIR/batch.env"; exit 1; }
  set -a
  # shellcheck disable=SC1091
  . "$SHARED_DIR/batch.env"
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

active_color() { [ -s "$SHARED_DIR/active_color" ] && tr -d '[:space:]' < "$SHARED_DIR/active_color" || true; }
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
    --project-directory "$APP_DIR" --env-file "$SHARED_DIR/batch.env" -f "$APP_DIR/docker-compose.yml" "$@"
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

# Secrets Manager JSON object {"KEY":"value"} -> KEY=value lines on stdout (single-line values only).
secret_to_env() { # secret id or name
  aws secretsmanager get-secret-value --secret-id "$1" --region "$AWS_REGION" \
      --query SecretString --output text \
    | jq -r 'if type != "object" then error("the secret value must be a JSON object") else . end
             | to_entries[]
             | if (.value | tostring | test("\n")) then error("multi-line value for \(.key)") else . end
             | "\(.key)=\(.value | tostring)"'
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
    echo "$color" > "$SHARED_DIR/active_color"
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

# Folders, host-log links and log rotation. Called by BeforeInstall (safe to repeat).
prepare_layout() {
  local d
  # Old flat layout (everything directly in /opt/<app>): keep the live color, and set an old
  # app/ source folder aside. The old files are removed by legacy_cleanup after the switch.
  if [ -f "$BASE_DIR/docker-compose.yml" ]; then
    if [ -d "$APP_DIR" ] && [ ! -f "$APP_DIR/docker-compose.yml" ]; then
      rm -rf "$BASE_DIR/app.legacy"; mv "$APP_DIR" "$BASE_DIR/app.legacy"
    fi
    if [ -s "$BASE_DIR/active_color" ] && [ ! -s "$SHARED_DIR/active_color" ]; then
      mkdir -p "$SHARED_DIR"; cp -p "$BASE_DIR/active_color" "$SHARED_DIR/active_color"
      log "Kept active color $(tr -d '[:space:]' < "$SHARED_DIR/active_color") from the old layout"
    fi
  fi
  mkdir -p "$APP_DIR" "$SHARED_DIR"
  for d in "${LOG_SUBDIRS[@]}"; do mkdir -p "$LOG_DIR/$d"; done
  chmod 750 "$BASE_DIR"
  chmod 700 "$SHARED_DIR" # backend.env

  # Host-wide logs, as read-only links (they belong to the whole host, not to one app)
  ln -sfn /var/log/syslog                               "$LOG_DIR/system/syslog"
  ln -sfn /var/log/cloud-init-output.log                "$LOG_DIR/system/user-data.log"
  ln -sfn /var/log/aws/codedeploy-agent/codedeploy-agent.log "$LOG_DIR/system/codedeploy-agent.log"
  ln -sfn /var/log/nginx/access.log                     "$LOG_DIR/system/host-nginx-access.log"
  ln -sfn /var/log/nginx/error.log                      "$LOG_DIR/system/host-nginx-error.log"

  # Keep two weeks of daily logs. copytruncate: the writers (tee, nginx) keep their file open.
  {
    for d in "${LOG_SUBDIRS[@]}"; do [ "$d" = system ] || echo "$LOG_DIR/$d/*.log"; done
    echo "{"
    echo "  daily"; echo "  rotate 14"; echo "  compress"; echo "  delaycompress"
    echo "  missingok"; echo "  notifempty"; echo "  copytruncate"
    echo "}"
  } > "/etc/logrotate.d/$APP"
}

# After the first deploy in the new layout: remove what the old flat layout left in /opt/<app>.
# Skipped while the router still mounts the old folder (it moves on its first switch).
legacy_cleanup() {
  [ -f "$BASE_DIR/docker-compose.yml" ] || return 0
  if docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$ROUTER_CONTAINER" 2>/dev/null \
       | grep -qF "$BASE_DIR/router/"; then
    log "Old layout still in use by $ROUTER_CONTAINER: not cleaning up yet"; return 0
  fi
  log "Removing the old flat layout from $BASE_DIR"
  find "$BASE_DIR" -mindepth 1 -maxdepth 1 ! -name app ! -name logs ! -name shared -exec rm -rf {} +
}

# Disk: keep only the live image (KEEP_IMAGES=1) of each image of this
# app; remove every older one. A running container's image is never removed (docker refuses).
# A rollback rebuilds the previous revision from its bundled source (a few minutes).
KEEP_IMAGES=1   # images kept per repo: 1 = live only (no backup), 2 = live + one backup
prune_old_images() {
  local repo
  for repo in $(docker image ls --format '{{.Repository}}' | grep -E "^${APP}-" | sort -u); do
    docker image ls "$repo" --format '{{.CreatedAt}} {{.ID}}' | sort -r | awk -v keep="$KEEP_IMAGES" 'NR>keep {print $NF}' \
      | sort -u | xargs -r docker rmi 2>/dev/null || true
  done
  docker image prune -f >/dev/null || true     # untagged leftovers
}
