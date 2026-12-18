#!/bin/bash
# CodeDeploy AfterInstall: batch.env from this revision's deploy.env, secrets from Secrets Manager,
# model weights from S3, then BUILD the image from the bundled source
# (the active color keeps serving while it builds).
source "$(dirname "$0")/common.sh"

[ -f "$APP_DIR/deploy.env" ] || { log "deploy.env missing from the bundle (build stage)"; exit 1; }
install -m 600 "$APP_DIR/deploy.env" "$SHARED_DIR/batch.env"
load_env
log "Deploying commit $IMAGE_TAG"

# Secrets: Secrets Manager <app>-backend-env (JSON {"KEY":"value"}, set by hand, e.g.
# GOOGLE_API_KEY for the optional Gemini review) -> $SHARED_DIR/backend.env (KEY=value, mode 600),
# read by docker-compose.yml. Outside app/, so it is never copied into the image.
# "{}" (no secrets yet) gives an empty file.
: "${BACKEND_ENV_SECRET:?missing in deploy.env}"
log "Secrets from Secrets Manager: $BACKEND_ENV_SECRET"
(
  umask 077
  secret_to_env "$BACKEND_ENV_SECRET" > "$SHARED_DIR/backend.env.tmp"
  mv "$SHARED_DIR/backend.env.tmp" "$SHARED_DIR/backend.env"
)
log "backend.env: $(wc -l < "$SHARED_DIR/backend.env") key(s)"

# Batch values: Secrets Manager <app>-batch-env (filled by Terraform) is appended to batch.env;
# a key in both wins from the secret. IMAGE_TAG stays from this deploy.
if [ -n "${BATCH_ENV_SECRET:-}" ]; then
  log "Batch values from Secrets Manager: $BATCH_ENV_SECRET"
  secret_to_env "$BATCH_ENV_SECRET" >> "$SHARED_DIR/batch.env"
  load_env
else
  log "WARNING: BATCH_ENV_SECRET not in deploy.env (pipeline not updated yet): batch.env comes from deploy.env only"
fi
log "batch.env: $(wc -l < "$SHARED_DIR/batch.env") line(s)"

# Model weights are not in git (models/README.md). Upload them once, same layout:
#   aws s3 sync ./models s3://$DATA_BUCKET/models/
log "Sync models from s3://$DATA_BUCKET/models/"
aws s3 sync "s3://$DATA_BUCKET/models/" "$APP_DIR/backend/models/" --delete --only-show-errors --region "$AWS_REGION"
if [ ! -f "$APP_DIR/backend/models/candidate/best_flood_model_water_aware_hardneg.pth" ]; then
  log "WARNING: s3://$DATA_BUCKET/models/candidate/best_flood_model_water_aware_hardneg.pth missing:"
  log "         the site starts, but /predict fails until the V6 weights are uploaded"
fi

log "Building the web image (tag $IMAGE_TAG)"
compose_color "$(next_color)" build --pull # same image for either color
log "Build done"

# gunicorn runs as the image's non-root user: let it write logs/backend (a host folder).
APP_IDS="$(docker run --rm --entrypoint sh "urban-flood-depth-web:$IMAGE_TAG" -c 'echo "$(id -u):$(id -g)"')"
chown "$APP_IDS" "$LOG_DIR/backend"
