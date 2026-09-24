#!/bin/bash
# Wrapper for the local Ubicloud API. Handles token acquisition automatically.
# Use "default" as the project ID and it will be resolved automatically.
#
# Usage:
#   invoke_ubicloud_api_curl.sh <method> <path> [extra curl args...]
#   invoke_ubicloud_api_curl.sh GET /project
#   invoke_ubicloud_api_curl.sh GET /project/default/location/us-west-2-cell-0/postgres
#   invoke_ubicloud_api_curl.sh POST /project/default/location/us-west-2-cell-0/postgres/mydb -d '{"size":"m8gd.large","storage_size":118}'
#   invoke_ubicloud_api_curl.sh DELETE /project/default/location/us-west-2-cell-0/postgres/mydb

set -e

METHOD="${1:?Usage: invoke_ubicloud_api_curl.sh <METHOD> <path> [curl args...]}"
PATH_ARG="${2:?Usage: invoke_ubicloud_api_curl.sh <METHOD> <path> [curl args...]}"
shift 2

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

TOKEN=$(cd "$PROJECT_ROOT" && .devcontainer/scripts/get-pat-token.sh)
API="http://api.localhost:3100"

# Resolve "default" project ID placeholder.
#
# 7d825eb38 ("Disallow project list/create from the API") made GET /project
# web-only, so it now 404s on the api. subdomain. The old lookup grepped that
# response for an id, got nothing, and substituted an empty string -- every call
# then went to /project//... and came back 404, which reads like "the resource is
# gone" rather than "the wrapper is broken". Read the PAT's own project from the
# database instead, and fail loudly if it cannot be resolved.
if [[ "$PATH_ARG" == */project/default/* || "$PATH_ARG" == /project/default ]]; then
  DEFAULT_PROJECT_ID=$(cd "$PROJECT_ROOT" && bundle exec ruby -e '
    require_relative "loader"
    key = ApiKey.where(used_for: "api").first
    account = key && Account[key.owner_id]
    project = account&.projects&.first
    print(project ? project.ubid : "")
  ' 2>/dev/null)
  if [[ -z "$DEFAULT_PROJECT_ID" ]]; then
    echo "invoke_ubicloud_api_curl.sh: could not resolve the default project" >&2
    exit 1
  fi
  PATH_ARG="${PATH_ARG/\/project\/default/\/project\/$DEFAULT_PROJECT_ID}"
fi

exec curl -s -X "$METHOD" \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  "$API$PATH_ARG" \
  "$@"
