#!/bin/bash
# CodeDeploy ValidateService: the app answers through its router (the port the host nginx uses).
# Then the old color is drained and stopped. A failure here fails the deployment and CodeDeploy
# rolls back: the previous revision is deployed again as the other color (zero downtime too).
source "$(dirname "$0")/common.sh"
load_env

ACTIVE="$(active_color)"
[ -n "$ACTIVE" ] || { log "No active color recorded"; exit 1; }

router_ok() {
  local path
  for path in "${HEALTH_PATHS[@]}"; do
    curl -fsS --max-time 10 -o /dev/null "http://127.0.0.1:$APP_PORT$path" || return 1
  done
}
wait_until "app via router 127.0.0.1:$APP_PORT ($ACTIVE)" router_ok || { docker logs --tail=40 "$ROUTER_CONTAINER" || true; exit 1; }

OLD="$(other_color "$ACTIVE")"
if color_running "$OLD"; then
  log "Draining $OLD for ${DRAIN_SECONDS}s (requests already on it finish), then stopping it"
  sleep "$DRAIN_SECONDS"
  compose_color "$OLD" down --remove-orphans
fi

# Free disk: keep the live image + one backup of this app's images, build cache older than 7 days
# (a rollback further back rebuilds from its own bundled source if its image is gone).
prune_old_images
docker builder prune -af --filter "until=168h" >/dev/null || true
legacy_cleanup
log "Deployment validated: $ACTIVE live on 127.0.0.1:$APP_PORT"
