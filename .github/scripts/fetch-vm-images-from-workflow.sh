#!/usr/bin/env bash
set -eo pipefail

# Fetches the Postgres VM image artifacts (AWS AMIs + GCE image) produced by the
# latest successful postgres-vm-image.yml run in the upstream repo, for one arch.
# Downloads and extracts the raw artifacts to stable paths in the working dir:
#   raw-ami-ids-${ARCH}.yaml   (ami_ids:  region -> ami)
#   raw-gce-image-${ARCH}.yaml (gce_image: name/project/id/arch)
# Transformation into the pg_amis / pg_gce_images shapes is done by the
# build-pg-amis-yaml.sh / build-pg-gce-images-yaml.sh scripts.

ARCH=$1
POSTGRES_AMI_REPO="${POSTGRES_AMI_REPO:-ClickHouse/postgres-vm-images}"
POSTGRES_AMI_REPO_WORKFLOW_BRANCH="${POSTGRES_AMI_REPO_WORKFLOW_BRANCH:-main}"

function log() {
  echo "$(date)" "$@" >&2
}

log "Fetching VM image artifacts from ${POSTGRES_AMI_REPO} (branch: ${POSTGRES_AMI_REPO_WORKFLOW_BRANCH}) workflow artifacts..."

# Find the latest successful workflow run on the specified branch with full details
run_data=$(gh run list \
  --repo "${POSTGRES_AMI_REPO}" \
  --workflow postgres-vm-image.yml \
  --branch "${POSTGRES_AMI_REPO_WORKFLOW_BRANCH}" \
  --status success \
  --limit 1 \
  --json databaseId,number,url,createdAt,headBranch,displayTitle,conclusion)

run_id=$(echo "$run_data" | jq -r '.[0].databaseId')

if [ -z "$run_id" ] || [ "$run_id" = "null" ]; then
  log "ERROR: No successful workflow runs found on ${POSTGRES_AMI_REPO_WORKFLOW_BRANCH} branch"
  log "Please check: https://github.com/${POSTGRES_AMI_REPO}/actions/workflows/postgres-vm-image.yml"
  exit 1
fi

log "Found successful workflow run: $run_id"

# Save workflow run metadata to a file for later use
# Only save for the first architecture to avoid duplicates
if [ "${ARCH}" == "x64" ]; then
  run_url=$(echo "$run_data" | jq -r '.[0].url')
  run_number=$(echo "$run_data" | jq -r '.[0].number')
  run_created_at=$(echo "$run_data" | jq -r '.[0].createdAt')
  run_branch=$(echo "$run_data" | jq -r '.[0].headBranch')
  run_title=$(echo "$run_data" | jq -r '.[0].displayTitle')
  run_conclusion=$(echo "$run_data" | jq -r '.[0].conclusion')

  # Create metadata file with safely escaped values to prevent command injection
  # Using printf %q to properly escape values for shell sourcing
  cat > workflow-run-metadata.txt <<EOF
WORKFLOW_RUN_URL=$(printf %q "$run_url")
WORKFLOW_RUN_ID=$(printf %q "$run_id")
WORKFLOW_RUN_NUMBER=$(printf %q "$run_number")
WORKFLOW_RUN_CREATED_AT=$(printf %q "$run_created_at")
WORKFLOW_RUN_BRANCH=$(printf %q "$run_branch")
WORKFLOW_RUN_TITLE=$(printf %q "$run_title")
WORKFLOW_RUN_CONCLUSION=$(printf %q "$run_conclusion")
EOF

  log "Saved workflow run metadata to workflow-run-metadata.txt"
fi

# List artifacts for this run once; both downloads select from the same list so
# the AMIs and GCE image always come from a single upstream run.
artifacts=$(gh api "repos/${POSTGRES_AMI_REPO}/actions/runs/${run_id}/artifacts")

# Download an artifact by name and extract its single YAML file to a stable path.
function download_artifact_yaml() {
  local artifact_name=$1
  local out_yaml=$2
  local artifact_id zip dir found

  artifact_id=$(echo "$artifacts" | jq -r ".artifacts[] | select(.name == \"${artifact_name}\") | .id" | head -1)
  if [ -z "$artifact_id" ] || [ "$artifact_id" = "null" ]; then
    log "ERROR: Could not find artifact '${artifact_name}' in workflow run ${run_id}"
    log "Available artifacts:"
    echo "$artifacts" | jq -r '.artifacts[].name' | sed 's/^/  - /' >&2
    exit 1
  fi
  log "Found artifact: ${artifact_name} (ID: ${artifact_id})"

  zip="/tmp/${artifact_name}.zip"
  dir="/tmp/${artifact_name}"
  rm -rf "$zip" "$dir"
  mkdir -p "$dir"

  gh api "repos/${POSTGRES_AMI_REPO}/actions/artifacts/${artifact_id}/zip" > "$zip"
  unzip -q -o "$zip" -d "$dir"

  found=$(find "$dir" -name "*.yaml" -o -name "*.yml" | head -1)
  if [ ! -f "$found" ]; then
    log "ERROR: No YAML file found in artifact '${artifact_name}'"
    exit 1
  fi

  cp "$found" "$out_yaml"
  rm -rf "$zip" "$dir"
  log "Extracted ${artifact_name} -> ${out_yaml}"
}

download_artifact_yaml "ami-ids-${ARCH}" "raw-ami-ids-${ARCH}.yaml"
download_artifact_yaml "gce-image-${ARCH}" "raw-gce-image-${ARCH}.yaml"

log "Successfully fetched VM image artifacts for ${ARCH}"
