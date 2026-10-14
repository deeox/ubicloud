#!/usr/bin/env bash
set -eo pipefail

# Transforms the raw ami_ids artifacts (fetched by fetch-vm-images-from-workflow.sh)
# into the pg_amis shape consumed by the API setup, and echoes it to stdout.
# One family subtree per Ubuntu release that has a raw file; releases without one
# are omitted so the workflow leaves their current values in place. pg_versions
# come from the PG_VERSIONS env (single source of truth in the workflow).
#
# Input  (raw-ami-ids-ubuntu-${RELEASE}-${ARCH}.yaml, per release):
#   ami_ids:
#     us-west-2: ami-xxx
#     us-east-1: ami-yyy
# Output (stdout):
#   pg_amis:
#     ubuntu-2204:
#       us-west-2:
#         pg16:
#           arch_x64: ami-xxx
#         pg17:
#           arch_x64: ami-xxx
#     ubuntu-2604:
#       ...

ARCH=$1

function log() {
  echo "$(date)" "$@" >&2
}

echo "pg_amis:"

emitted=0
for release in ${UBUNTU_RELEASES}; do
  raw_yaml="raw-ami-ids-ubuntu-${release}-${ARCH}.yaml"
  if [ ! -f "$raw_yaml" ]; then
    log "No ${raw_yaml}; omitting ubuntu-${release} from pg_amis"
    continue
  fi

  # Verify the YAML has the expected ami_ids root key
  if ! yq eval 'has("ami_ids")' "$raw_yaml" | grep -q "true"; then
    log "ERROR: ${raw_yaml} does not have 'ami_ids' as root key"
    log "File contents:"
    cat "$raw_yaml" >&2
    exit 1
  fi

  echo "  ubuntu-${release}:"
  regions=$(yq eval '.ami_ids | keys | .[]' "$raw_yaml")
  for region in $regions; do
    ami_id=$(yq eval ".ami_ids.\"${region}\"" "$raw_yaml")
    echo "    ${region}:"
    for pg_version in ${PG_VERSIONS}; do
      echo "      pg${pg_version}:"
      echo "        arch_${ARCH}: ${ami_id}"
    done
  done
  emitted=$((emitted + 1))
done

if [ "$emitted" -eq 0 ]; then
  log "ERROR: no raw-ami-ids-ubuntu-*-${ARCH}.yaml found; run fetch-vm-images-from-workflow.sh ${ARCH} first"
  exit 1
fi

log "Generated pg_amis YAML for ${ARCH} (${emitted} family(ies))"
