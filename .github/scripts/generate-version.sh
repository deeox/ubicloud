#!/usr/bin/env bash
# Prints the version tag for a build.
# Env: MAJOR_VERSION, RUN_NUMBER, PR_NUMBER (empty when not a PR), TARGET_BRANCH (the pushed
# branch, or the PR base branch).
set -euo pipefail

: "${MAJOR_VERSION:?}" "${RUN_NUMBER:?}" "${TARGET_BRANCH:?}"

if [[ "$TARGET_BRANCH" =~ ^release/clickgres-ubicloud-([0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
  echo "${BASH_REMATCH[1]}.${RUN_NUMBER}"
elif [[ "$TARGET_BRANCH" == release/* ]]; then
  echo "unrecognized release branch: $TARGET_BRANCH" >&2
  exit 1
elif [ -n "${PR_NUMBER:-}" ]; then
  echo "${MAJOR_VERSION}.${RUN_NUMBER}.0"
else
  echo "${MAJOR_VERSION}.${RUN_NUMBER}.1"
fi
