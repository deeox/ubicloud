#!/bin/bash
# Registers a single AWS region for PostgreSQL development in the Ubicloud
# database: creates a private location with credentials, fetches the latest
# AMI IDs from the CI pipeline, and updates the AMI rows in the DB.
#
# Usage: register-pg-region.sh REGION ASSUME_ROLE
#   REGION:      AWS region to register (e.g. us-west-2)
#   ASSUME_ROLE: ARN of the IAM role to assume for AWS access

set -e

REPO="ClickHouse/postgres-vm-images"

# Exit status used when the GitHub API itself is unreachable (bad credentials,
# exhausted quota, network). Callers can treat it as "AMIs not refreshed" and
# keep going, unlike a genuine failure such as an AMI missing from the logs.
GH_UNAVAILABLE=78

# Calls gh api and prints the response to stdout only when the request
# succeeded. On a non-2xx response gh writes the raw JSON error body to stdout
# (CRLF line endings) as well as a message to stderr, so the body must not be
# mistaken for a result: piping gh straight into head or grep discards its exit
# status and lets "{" become the value.
gh_api() {
  local path="$1"
  local body
  if ! body=$(gh api "$path" "${@:2}"); then
    echo "Error: gh api ${path} failed" >&2
    return "$GH_UNAVAILABLE"
  fi
  printf '%s\n' "$body"
}

find_build_job() {
  local family="$1" arch="$2" runs run_id jobs job_id
  runs=$(gh_api "repos/${REPO}/actions/workflows/postgres-vm-image.yml/runs?branch=main&status=success&per_page=20" \
    --jq '.workflow_runs[].id') || return $?
  for run_id in $runs; do
    jobs=$(gh_api "repos/${REPO}/actions/runs/${run_id}/jobs?per_page=50" \
      --jq ".jobs[] | select(.conclusion == \"success\" and (.name | test(\"Build postgres-${family}-${arch}-\"))) | .id") || return $?
    job_id=$(printf '%s\n' "$jobs" | head -1)
    if [[ "$job_id" =~ ^[0-9]+$ ]]; then
      echo "$run_id $job_id"
      return 0
    fi
  done
  echo "Error: No successful ${family} ${arch} build found" >&2
  return 1
}

# Fetch the latest AMI ID from the CI pipeline.
# Prints only the AMI ID to stdout; all informational messages go to stderr.
fetch_ami() {
  local region="$1"
  local family="$2"
  local arch="$3"

  local build run_id job_id
  build=$(find_build_job "$family" "$arch") || return $?
  read -r run_id job_id <<< "$build"

  # Fetch the AMI ID from the job logs
  local logs ami_id
  logs=$(gh_api "repos/${REPO}/actions/jobs/${job_id}/logs") || return $?
  ami_id=$(printf '%s\n' "$logs" \
    | grep -oP "Copied AMI to ${region}: \Kami-[0-9a-f]+" | head -1)

  if [ -z "$ami_id" ]; then
    echo "Error: No AMI found for region ${region} in logs of job ${job_id}" >&2
    return 1
  fi

  echo "AMI: ${ami_id} (region: ${region}, family: ${family}, arch: ${arch}, run: ${run_id})" >&2
  echo "$ami_id"
}

REGION="${1:?Usage: $0 REGION ASSUME_ROLE}"
ASSUME_ROLE="${2:?Usage: $0 REGION ASSUME_ROLE}"

echo "=== Registering region ${REGION} ==="

# Create private location in Ubicloud DB
echo ""
echo "--- Creating private location ---"

RACK_ENV=development bundle exec ruby -r ./loader -e '
  region = ARGV[0]
  assume_role = ARGV[1]
  project = Project.first(name: "default")

  display_name = "#{region}-cell-0"
  loc = Location.first(project_id: project.id, display_name: display_name)
  if loc
    puts "Location \"#{display_name}\" already exists (id: #{loc.id})"
  else
    loc = Location.create(
      name: region,
      display_name: display_name,
      ui_name: display_name,
      visible: true,
      provider: "aws",
      project_id: project.id
    )
    LocationCredentialAws.create(access_key: "dummy", secret_key: "dummy") { it.id = loc.id }
    puts "Created location \"#{display_name}\" (id: #{loc.id})"
  end

  loc.location_credential_aws.update(access_key: nil, secret_key: nil, assume_role: assume_role)
  puts "Updated credential with assume_role: #{assume_role}"
' -- "$REGION" "$ASSUME_ROLE"

# Fetch latest AMIs from CI pipeline
echo ""
echo "--- Fetching latest PostgreSQL AMIs ---"

AMIS=()
for family in ubuntu-2604 ubuntu-2204; do
  for arch in x64 arm64; do
    ami=$(fetch_ami "$REGION" "$family" "$arch")
    AMIS+=("${family}:${arch}:${ami}")
  done
done

echo ""
printf '%s\n' "${AMIS[@]}"

# Update AMI rows in the database
echo ""
echo "--- Updating AMIs in database ---"

RACK_ENV=development bundle exec ruby -r ./loader -e '
  region = ARGV.shift
  ARGV.each do |entry|
    family, arch, ami = entry.split(":")
    updated = PgAwsAmi.where(aws_location_name: region, family:, arch:).update(aws_ami_id: ami)
    puts "Updated #{family} #{arch}: #{updated} row(s) -> #{ami}"
  end
' -- "$REGION" "${AMIS[@]}"
