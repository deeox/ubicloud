#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

fails=0
check() {
  local expected="$1"; shift
  local actual
  actual="$(env "$@" ./generate-version.sh)"
  if [ "$actual" = "$expected" ]; then
    echo "ok   $* -> $actual"
  else
    echo "FAIL $* -> $actual (expected $expected)"
    fails=$((fails + 1))
  fi
}

check 2.3050.1 MAJOR_VERSION=2 RUN_NUMBER=3050 PR_NUMBER= TARGET_BRANCH=clickhouse
check 2.3050.0 MAJOR_VERSION=2 RUN_NUMBER=3050 PR_NUMBER=812 TARGET_BRANCH=clickhouse
check 1.77.1 MAJOR_VERSION=1 RUN_NUMBER=77 PR_NUMBER= TARGET_BRANCH=clickhouse
check 2.2353.3050 MAJOR_VERSION=2 RUN_NUMBER=3050 PR_NUMBER= TARGET_BRANCH=release/clickgres-ubicloud-2.2353.1
check 2.2353.3051 MAJOR_VERSION=2 RUN_NUMBER=3051 PR_NUMBER=900 TARGET_BRANCH=release/clickgres-ubicloud-2.2353.1
check 2.2353.3052 MAJOR_VERSION=2 RUN_NUMBER=3052 PR_NUMBER= TARGET_BRANCH=release/clickgres-ubicloud-2.2353.3040
check 2.3060.1 MAJOR_VERSION=2 RUN_NUMBER=3060 PR_NUMBER= TARGET_BRANCH=release-clickgres-ubicloud-2.1976.1

expect_fail() {
  local out
  if out="$(env "$@" ./generate-version.sh 2>&1)"; then
    echo "FAIL $* -> $out (expected non-zero exit)"
    fails=$((fails + 1))
  else
    echo "ok   $* -> exit non-zero: $out"
  fi
}

expect_fail MAJOR_VERSION=2 RUN_NUMBER=3050 PR_NUMBER= TARGET_BRANCH=
expect_fail MAJOR_VERSION=2 RUN_NUMBER=3061 PR_NUMBER= TARGET_BRANCH=release/clickhouse-2.2353.1
expect_fail MAJOR_VERSION=2 RUN_NUMBER=3062 PR_NUMBER= TARGET_BRANCH=release/clickgres-ubicloud-2.2353
expect_fail MAJOR_VERSION=2 RUN_NUMBER=3063 PR_NUMBER=901 TARGET_BRANCH=release/clickgres-ubicloud-2.2353.1-pr-5

if [ "$fails" -ne 0 ]; then
  echo "$fails failure(s)"
  exit 1
fi
echo "generate-version: all tests passed"
