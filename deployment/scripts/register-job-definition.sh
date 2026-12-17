#!/bin/bash
# Runs in CodeBuild. Registers a new revision of the GPU job definition that is identical
# to the latest ACTIVE revision except for the worker image, and prints its ARN.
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

aws batch register-job-definition \
  --cli-input-json file:///tmp/job-definition.json \
  --query jobDefinitionArn --output text
