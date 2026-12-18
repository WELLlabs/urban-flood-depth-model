#!/bin/bash
# Runs in CodeBuild. Registers a new revision of the GPU job definition that is identical
# to the latest ACTIVE revision except for the worker image, and prints its ARN.
# If the latest revision already has this image, nothing is registered (its ARN is printed).
# Terraform created revision 1 and ignores later changes to it (the pipeline owns the image).
# Usage: register-job-definition.sh <image-uri>    Env: JOB_DEFINITION_NAME
set -euo pipefail

IMAGE="$1"
: "${JOB_DEFINITION_NAME:?JOB_DEFINITION_NAME not set}"

CURRENT=$(aws batch describe-job-definitions \
  --job-definition-name "$JOB_DEFINITION_NAME" --status ACTIVE \
  --query 'reverse(sort_by(jobDefinitions, &revision))[0]' --output json)

if [ -z "$CURRENT" ] || [ "$CURRENT" = "null" ]; then
  echo "No ACTIVE job definition '$JOB_DEFINITION_NAME' (run Terraform first)." >&2
  exit 1
fi

# Same image as the latest revision (pipeline re-run on the same commit): register nothing,
# print the current revision. A new revision is created only when the image changes.
CURRENT_IMAGE=$(echo "$CURRENT" | jq -r '.containerProperties.image')
if [ "$CURRENT_IMAGE" = "$IMAGE" ]; then
  echo "Latest revision already uses $IMAGE: no new revision" >&2
  echo "$CURRENT" | jq -r '.jobDefinitionArn'
  exit 0
fi

# Keep only fields RegisterJobDefinition accepts; swap the image; drop nulls.
echo "$CURRENT" | jq --arg img "$IMAGE" '
  {
    jobDefinitionName,
    type,
    parameters,
    platformCapabilities,
    timeout,
    retryStrategy,
    propagateTags,
    tags,
    containerProperties: (.containerProperties | .image = $img)
  } | with_entries(select(.value != null))' > /tmp/job-definition.json

NEW_ARN=$(aws batch register-job-definition \
  --cli-input-json file:///tmp/job-definition.json \
  --query jobDefinitionArn --output text)

# Verify (as in refer_deployment): the new revision has the new image and every other setting unchanged.
NEW=$(aws batch describe-job-definitions --job-definitions "$NEW_ARN" --query 'jobDefinitions[0].containerProperties' --output json)
echo "$CURRENT" | jq -S '.containerProperties | del(.image)' > /tmp/old-props.json
echo "$NEW" | jq -S 'del(.image)' > /tmp/new-props.json
[ "$(echo "$NEW" | jq -r .image)" = "$IMAGE" ] || { echo "New revision does not have image $IMAGE" >&2; exit 1; }
diff -q /tmp/old-props.json /tmp/new-props.json >/dev/null || { echo "A setting other than the image changed in $NEW_ARN" >&2; exit 1; }
echo "$NEW_ARN"
