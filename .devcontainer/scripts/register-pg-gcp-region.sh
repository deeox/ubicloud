#!/bin/bash
# Registers a single GCP region for PostgreSQL development: creates a
# project-owned location with impersonation credentials, enables the GCP
# instance families, and points pg_gce_image at the images
# ClickHouse/postgres-vm-images builds. GCP twin of register-pg-region.sh.
# Image names come from the postgres-vm-images build logs if not provided
#
# Usage: register-pg-gcp-region.sh REGION [--image-x64 NAME] [--image-arm64 NAME]
#   REGION: bare GCP region, e.g. us-central1 (the location is named gcp-REGION)

set -e

REPO="ClickHouse/postgres-vm-images"
IMAGE_PROJECT="${POSTGRES_GCE_IMAGE_GCP_PROJECT_ID:-dataplane-deployment}"
PG_VERSIONS="16,17,18"

# Same convention as register-pg-region.sh: the AMI/image refresh needs GitHub,
# and an unreachable API is reported separately from a genuine failure so
# prepare-pg-ubicloud.sh can carry on with the location already created.
GH_UNAVAILABLE=78

REGION="${1:?Usage: $0 REGION [--image-x64 NAME] [--image-arm64 NAME]}"
shift

IMAGE_X64=""
IMAGE_ARM64=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --image-x64) IMAGE_X64="$2"; shift 2 ;;
    --image-arm64) IMAGE_ARM64="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

: "${GCP_PROJECT_ID:?GCP_PROJECT_ID is not set. Ensure it is defined in docker-compose.yml or exported in your shell.}"
: "${GCP_CELL_SERVICE_ACCOUNT:?GCP_CELL_SERVICE_ACCOUNT is not set. Ensure it is defined in docker-compose.yml or exported in your shell.}"

echo "=== Registering GCP region ${REGION} ==="

# Prints the newest GCE image name for an arch, from the build logs. The build
# emits "Creating GCE image: <name>" once per arch job.
fetch_gce_image() {
  local family="$1" arch="$2" runs run_id jobs job_id="" logs image

  runs=$(gh api "repos/${REPO}/actions/workflows/postgres-vm-image.yml/runs?branch=main&status=success&per_page=20" \
    --jq '.workflow_runs[].id') || return "$GH_UNAVAILABLE"
  for run_id in $runs; do
    jobs=$(gh api "repos/${REPO}/actions/runs/${run_id}/jobs?per_page=50" \
      --jq ".jobs[] | select(.conclusion == \"success\" and (.name | test(\"Build postgres-${family}-${arch}-\"))) | .id") || return "$GH_UNAVAILABLE"
    job_id=$(printf '%s\n' "$jobs" | head -1)
    [[ "$job_id" =~ ^[0-9]+$ ]] && break
  done
  if ! [[ "$job_id" =~ ^[0-9]+$ ]]; then
    echo "Error: no successful ${family} ${arch} build found" >&2
    return 1
  fi

  logs=$(gh api "repos/${REPO}/actions/jobs/${job_id}/logs") || return "$GH_UNAVAILABLE"
  image=$(printf '%s\n' "$logs" | grep -oP "Creating GCE image: \K[a-z0-9-]+" | head -1)
  if [ -z "$image" ]; then
    echo "Error: no GCE image logged for ${family} ${arch} in job ${job_id}" >&2
    return 1
  fi

  echo "Image: ${image} (family: ${family}, arch: ${arch}, run: ${run_id})" >&2
  echo "$image"
}

# --- 1. Resolve image names ------------------------------------------------

IMAGES=()
IMAGES_RC=0
echo ""
echo "--- Fetching latest PostgreSQL GCE images ---"
for family in ubuntu-2604 ubuntu-2204; do
  for arch in x64 arm64; do
    image=""
    if [ "$family" = ubuntu-2604 ] && [ "$arch" = x64 ]; then image="$IMAGE_X64"; fi
    if [ "$family" = ubuntu-2604 ] && [ "$arch" = arm64 ]; then image="$IMAGE_ARM64"; fi
    [ -n "$image" ] || image=$(fetch_gce_image "$family" "$arch") || IMAGES_RC=$?
    IMAGES+=("${family}:${arch}:${image}")
  done
done

if [ "$IMAGES_RC" -eq "$GH_UNAVAILABLE" ]; then
  echo "WARNING: GitHub unreachable — unresolved pg_gce_image rows left unchanged." >&2
  echo "Pass --image-x64/--image-arm64 to set the ubuntu-2604 images without GitHub." >&2
  resolved=()
  for entry in "${IMAGES[@]}"; do
    [ -n "${entry##*:}" ] && resolved+=("$entry")
  done
  IMAGES=("${resolved[@]}")
elif [ "$IMAGES_RC" -ne 0 ]; then
  exit "$IMAGES_RC"
fi

# --- 2. Verify each image is readable by the cell service account ----------

verify_image() {
  local image="$1"
  if gcloud compute images describe "$image" \
       --project="$IMAGE_PROJECT" \
       --impersonate-service-account="$GCP_CELL_SERVICE_ACCOUNT" \
       --format="value(name)" > /dev/null 2>&1; then
    echo "  ${image}: readable in ${IMAGE_PROJECT}"
  else
    echo "ERROR: ${GCP_CELL_SERVICE_ACCOUNT} cannot read image ${image} in ${IMAGE_PROJECT}." >&2
    echo "Access is granted per-image via the resource-manager tags the build binds," >&2
    echo "so a new image may need its tag binding, or the name may be wrong." >&2
    exit 1
  fi
}

if [ "${#IMAGES[@]}" -gt 0 ]; then
  echo ""
  echo "--- Verifying image access ---"
  for entry in "${IMAGES[@]}"; do
    verify_image "${entry##*:}"
  done
fi

# --- 3. Location, credential, feature flags, pg_gce_image ------------------

echo ""
echo "--- Creating location and credentials ---"

RACK_ENV=development bundle exec ruby -r ./loader -e '
  $stdout.sync = true
  region, gcp_project, service_account, pg_versions_csv, *images = ARGV
  location_name = "gcp-#{region}"
  display_name = "#{location_name}-cell-0"

  project = Project.first(name: "default") or abort "ERROR: no project named \"default\". Run register-pg-project.sh first."

  DB.transaction do
    location = Location.first(project_id: project.id, name: location_name)
    if location
      puts "Location #{display_name.inspect} already exists (id: #{location.id})"
    else
      location = Location.create(
        name: location_name,
        display_name:,
        ui_name: display_name,
        visible: true,
        provider: "gcp",
        project_id: project.id,
      )
      puts "Created location #{display_name.inspect} (id: #{location.id})"
    end

    # credentials_json nil selects the impersonation branch in
    # LocationCredentialGcp#auth_credentials: the developer ADC impersonates the
    # cell service account, so no key material is stored.
    if LocationCredentialGcp[location.id]
      LocationCredentialGcp.where(id: location.id)
        .update(project_id: gcp_project, service_account_email: service_account, credentials_json: nil)
      puts "Updated GCP credential (project: #{gcp_project}, sa: #{service_account})"
    else
      LocationCredentialGcp.create_with_id(location.id,
        project_id: gcp_project,
        service_account_email: service_account,
        credentials_json: nil)
      puts "Created GCP credential (project: #{gcp_project}, sa: #{service_account})"
    end

    # c4a-* are on unless a project explicitly opts out (see
    # PostgresResource::Gcp::DEFAULT_ENABLED_FAMILIES); the rest are off by
    # default. z3 is left alone: it needs a per-project allowlist from Google.
    families = %w[c4a-standard-lssd c4a-highmem-lssd c4-standard-lssd c4-highmem-lssd c4d-standard-lssd c4d-highmem-lssd]
    families.each { project.send(:"set_ff_enable_#{it.tr("-", "_")}", true) }
    puts "Enabled GCP families: #{families.join(", ")}"

    # A column, not a feature flag: each GCP resource gets its own VPC.
    project.update(gcp_dedicated_subnet_vpcs: true)
    puts "Enabled gcp_dedicated_subnet_vpcs"
  end

  if images.empty?
    puts "Skipping pg_gce_image (no image names resolved)"
  else
    pg_versions = Sequel.pg_array(pg_versions_csv.split(","), :text)
    DB.transaction do
      DB.run "SET LOCAL clickgres.bypass_dml_blocker__pg_gce_image = %s" % DB.literal("true")
      images.each do |entry|
        family, arch, name = entry.split(":")
        # Drop the other rows for this arch rather than leaving them alongside.
        # Location::Gcp#pg_gce_image picks .order(:gce_image_name).first, so a
        # stale upstream row -- whose image does not exist in our hosting
        # project -- could win on name ordering alone.
        stale = DB[:pg_gce_image].where(family:, arch:).exclude(gce_image_name: name)
        removed = stale.all.map { it[:gce_image_name] }
        stale.delete
        puts "Removed stale #{family} #{arch} image row(s): #{removed.join(", ")}" unless removed.empty?

        DB[:pg_gce_image].insert_conflict(
          target: [:arch, :gce_image_name],
          update: {pg_versions:, family:},
        ).insert(gce_image_name: name, arch:, family:, pg_versions:)
        puts "pg_gce_image #{family} #{arch}: #{name} (pg #{pg_versions_csv})"
      end
    end
  end

  # First call that actually exercises impersonation plus the compute API, and
  # it populates location_az, which the VM nexus needs to pick a zone.
  location = Location.first(project_id: project.id, name: location_name)
  zones = location.azs.map(&:az)
  puts "Zones discovered for #{location_name}: #{zones.sort.join(", ")}"
' -- "$REGION" "$GCP_PROJECT_ID" "$GCP_CELL_SERVICE_ACCOUNT" "$PG_VERSIONS" "${IMAGES[@]}"

echo ""
echo "=== Done: gcp-${REGION}-cell-0 ==="
