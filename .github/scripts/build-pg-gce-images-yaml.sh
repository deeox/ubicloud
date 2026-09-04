#!/usr/bin/env bash
set -eo pipefail

# Transforms the raw gce_image artifact (fetched by fetch-vm-images-from-workflow.sh)
# into the pg_gce_images shape consumed by the API setup, and echoes it to stdout.
# GCE images are global (no region dimension), so this is a flat list. pg_versions
# come from the PG_VERSIONS env (single source of truth in the workflow); the
# project/id fields in the artifact are unused by the API schema and dropped.
#
# Input  (raw-gce-image-${ARCH}.yaml):
#   gce_image:
#     name: postgres-ubuntu-2404-x64-...
#     project: <gcp-project>
#     id: <image-id>
#     arch: x64
# Output (stdout):
#   pg_gce_images:
#     - gce_image_name: postgres-ubuntu-2404-x64-...
#       arch: x64
#       pg_versions: ["16", "17", "18"]

ARCH=$1
RAW_YAML="raw-gce-image-${ARCH}.yaml"

function log() {
  echo "$(date)" "$@" >&2
}

if [ ! -f "$RAW_YAML" ]; then
  log "ERROR: ${RAW_YAML} not found; run fetch-vm-images-from-workflow.sh ${ARCH} first"
  exit 1
fi

# Verify the YAML has the expected gce_image root key
if ! yq eval 'has("gce_image")' "$RAW_YAML" | grep -q "true"; then
  log "ERROR: ${RAW_YAML} does not have 'gce_image' as root key"
  log "File contents:"
  cat "$RAW_YAML" >&2
  exit 1
fi

# A single global image per arch. Read its fields with yq, then build pg_versions
# as a YAML flow sequence from PG_VERSIONS (e.g. ["16", "17", "18"]).
gce_image_name=$(yq eval '.gce_image.name' "$RAW_YAML")
gce_image_arch=$(yq eval '.gce_image.arch' "$RAW_YAML")
pg_versions_yaml=$(printf '"%s", ' ${PG_VERSIONS})
pg_versions_yaml="[${pg_versions_yaml%, }]"

cat <<EOT
pg_gce_images:
  - gce_image_name: ${gce_image_name}
    arch: ${gce_image_arch}
    pg_versions: ${pg_versions_yaml}
EOT

log "Generated pg_gce_images YAML for ${ARCH}"
