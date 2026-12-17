#!/bin/bash
# CodeDeploy ApplicationStart (zero downtime): start this revision as the IDLE color next to the
# running one, health-check it directly, then reload the router to it. If the new color is not
# healthy it is removed and the deploy fails: the router was never switched, users only ever
# saw the old version. The old color is stopped later, in ValidateService, after a drain period.
source "$(dirname "$0")/common.sh"
load_env

ACTIVE="$(active_color)"
NEW="$(next_color)"
log "Active: ${ACTIVE:-none}; starting $NEW on 127.0.0.1:$(color_port "$NEW") (commit $IMAGE_TAG)"

ensure_volumes
compose_color "$NEW" up -d --remove-orphans
if ! wait_until "$NEW healthy on 127.0.0.1:$(color_port "$NEW")" color_healthy "$NEW"; then
  compose_color "$NEW" ps || true
  compose_color "$NEW" logs --tail=80 || true
  compose_color "$NEW" down --remove-orphans || true
  log "New version not healthy: traffic stays on ${ACTIVE:-nothing}"
  exit 1
fi

remove_legacy_stack # only on the first blue/green deploy of a host that ran the old layout
switch_router "$NEW"
"${ROUTER[@]}" ps
