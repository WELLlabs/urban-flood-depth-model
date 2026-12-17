#!/bin/bash
# CodeDeploy AfterInstall: .env from this revision's deploy.env, secrets from Secrets Manager,
# model weights from S3, then BUILD the image from the bundled source
# (the active color keeps serving while it builds).
source "$(dirname "$0")/common.sh"

[ -f "$APP_DIR/deploy.env" ] || { log "deploy.env missing from the bundle (build stage)"; exit 1; }
install -m 600 "$APP_DIR/deploy.env" "$APP_DIR/.env"
load_env
log "Deploying commit $IMAGE_TAG"

# Secrets: Secrets Manager <app>-backend-env (JSON {"KEY":"value"}, set by hand, e.g.
# GOOGLE_API_KEY for the optional Gemini review) -> $APP_DIR/secrets.env (KEY=value, mode 600),
# read by docker-compose.yml. Outside app/, so it is never copied into the image.
# "{}" (no secrets yet) gives an empty file.
: "${BACKEND_ENV_SECRET:?missing in deploy.env}"
log "Secrets from Secrets Manager: $BACKEND_ENV_SECRET"
(
  umask 077
  aws secretsmanager get-secret-value --secret-id "$BACKEND_ENV_SECRET" --region "$AWS_REGION" \
      --query SecretString --output text \
    | jq -r 'if type != "object" then error("the secret value must be a JSON object") else . end
             | to_entries[]
             | if (.value | tostring | test("\n")) then error("multi-line value for \(.key)") else . end
             | "\(.key)=\(.value | tostring)"' \
    > "$APP_DIR/secrets.env.tmp"
  mv "$APP_DIR/secrets.env.tmp" "$APP_DIR/secrets.env"
)
log "secrets.env: $(wc -l < "$APP_DIR/secrets.env") key(s)"

# Model weights are not in git (models/README.md). Upload them once, same layout:
#   aws s3 sync ./models s3://$DATA_BUCKET/models/
log "Sync models from s3://$DATA_BUCKET/models/"
aws s3 sync "s3://$DATA_BUCKET/models/" "$APP_DIR/models/" --delete --only-show-errors --region "$AWS_REGION"
if [ ! -f "$APP_DIR/models/candidate/best_flood_model_water_aware_hardneg.pth" ]; then
  log "WARNING: s3://$DATA_BUCKET/models/candidate/best_flood_model_water_aware_hardneg.pth missing:"
  log "         the site starts, but /predict fails until the V6 weights are uploaded"
fi

log "Building the web image (tag $IMAGE_TAG)"
compose_color "$(next_color)" build --pull # same image for either color
log "Build done"
