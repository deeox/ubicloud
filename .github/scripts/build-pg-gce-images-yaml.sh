#!/usr/bin/env bash
set -eo pipefail

# Transforms the raw gce_image artifacts (fetched by fetch-vm-images-from-workflow.sh)
# into the pg_gce_images shape consumed by the API setup, and echoes it to stdout.
# GCE images are global (no region dimension), so this is a flat list with one entry
# per Ubuntu release that has a raw file; releases without one are omitted so the
# workflow leaves their current entries in place. pg_versions come from the
# PG_VERSIONS env (single source of truth in the workflow); the project/id fields
# in the artifact are unused by the API schema and dropped.
#
# Input  (raw-gce-image-ubuntu-${RELEASE}-${ARCH}.yaml, per release):
#   gce_image:
#     name: postgres-ubuntu-2204-x64-...
#     project: <gcp-project>
#     id: <image-id>
#     arch: x64
# Output (stdout):
#   pg_gce_images:
#     - gce_image_name: postgres-ubuntu-2204-x64-...
#       arch: x64
#       family: ubuntu-2204
#       pg_versions: ["16", "17", "18"]

ARCH=$1

function log() {
  echo "$(date)" "$@" >&2
}

# Build pg_versions as a YAML flow sequence from PG_VERSIONS (e.g. ["16", "17", "18"]).
pg_versions_yaml=$(printf '"%s", ' ${PG_VERSIONS})
pg_versions_yaml="[${pg_versions_yaml%, }]"

echo "pg_gce_images:"

emitted=0
for release in ${UBUNTU_RELEASES}; do
  raw_yaml="raw-gce-image-ubuntu-${release}-${ARCH}.yaml"
  if [ ! -f "$raw_yaml" ]; then
    log "No ${raw_yaml}; omitting ubuntu-${release} from pg_gce_images"
    continue
  fi

  # Verify the YAML has the expected gce_image root key
  if ! yq eval 'has("gce_image")' "$raw_yaml" | grep -q "true"; then
    log "ERROR: ${raw_yaml} does not have 'gce_image' as root key"
    log "File contents:"
    cat "$raw_yaml" >&2
    exit 1
  fi

  gce_image_name=$(yq eval '.gce_image.name' "$raw_yaml")
  gce_image_arch=$(yq eval '.gce_image.arch' "$raw_yaml")
  cat <<EOT
  - gce_image_name: ${gce_image_name}
    arch: ${gce_image_arch}
    family: ubuntu-${release}
    pg_versions: ${pg_versions_yaml}
EOT
  emitted=$((emitted + 1))
done

if [ "$emitted" -eq 0 ]; then
  log "ERROR: no raw-gce-image-ubuntu-*-${ARCH}.yaml found; run fetch-vm-images-from-workflow.sh ${ARCH} first"
  exit 1
fi

log "Generated pg_gce_images YAML for ${ARCH} (${emitted} family(ies))"
