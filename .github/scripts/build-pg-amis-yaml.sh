#!/usr/bin/env bash
set -eo pipefail

# Transforms the raw ami_ids artifact (fetched by fetch-vm-images-from-workflow.sh)
# into the pg_amis shape consumed by the API setup, and echoes it to stdout.
# pg_versions come from the PG_VERSIONS env (single source of truth in the workflow).
#
# Input  (raw-ami-ids-${ARCH}.yaml):
#   ami_ids:
#     us-west-2: ami-xxx
#     us-east-1: ami-yyy
# Output (stdout):
#   pg_amis:
#     us-west-2:
#       pg16:
#         arch_x64: ami-xxx
#       pg17:
#         arch_x64: ami-xxx
#       pg18:
#         arch_x64: ami-xxx

ARCH=$1
RAW_YAML="raw-ami-ids-${ARCH}.yaml"

function log() {
  echo "$(date)" "$@" >&2
}

if [ ! -f "$RAW_YAML" ]; then
  log "ERROR: ${RAW_YAML} not found; run fetch-vm-images-from-workflow.sh ${ARCH} first"
  exit 1
fi

# Verify the YAML has the expected ami_ids root key
if ! yq eval 'has("ami_ids")' "$RAW_YAML" | grep -q "true"; then
  log "ERROR: ${RAW_YAML} does not have 'ami_ids' as root key"
  log "File contents:"
  cat "$RAW_YAML" >&2
  exit 1
fi

echo "pg_amis:"

# Get all regions from ami_ids using yq
regions=$(yq eval '.ami_ids | keys | .[]' "$RAW_YAML")

for region in $regions; do
  ami_id=$(yq eval ".ami_ids.\"${region}\"" "$RAW_YAML")
  echo "  ${region}:"
  for pg_version in ${PG_VERSIONS}; do
    echo "    pg${pg_version}:"
    echo "      arch_${ARCH}: ${ami_id}"
  done
done

log "Generated pg_amis YAML for ${ARCH}"
