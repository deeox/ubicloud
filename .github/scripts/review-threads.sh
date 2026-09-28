#!/usr/bin/env bash
# shellcheck disable=SC2016
# Reconcile jeremy-lens review threads on a GitHub pull request through gh.
#
#   review-threads.sh list [--all] OWNER/REPO PR
#       One JSON object per line for every unresolved review thread (--all
#       includes resolved ones): id, path, line, original_line, is_resolved,
#       is_outdated, comment_id, author, created_at, key, replies,
#       human_reply, body. key is the jeremy-lens marker of the first comment
#       or null for comments posted without one.
#
#   review-threads.sh comment OWNER/REPO PR HEAD_SHA PATH LINE KEY [BODY]
#       Post a new inline thread on PATH:LINE of HEAD_SHA with BODY (or stdin
#       when BODY is omitted) plus a "<!-- jeremy-lens key=KEY -->" marker.
#       KEY has the shape s<section>:<path>:<slug>. Exits 3 without posting
#       when an unresolved thread already carries KEY.
#
#   review-threads.sh reply OWNER/REPO PR THREAD_ID [BODY]
#       Reply inside an existing thread with BODY (or stdin).
#
#   review-threads.sh resolve [--force] OWNER/REPO PR THREAD_ID [NOTE]
#       Reply with NOTE (when given), then resolve the thread. Exits 4 without
#       touching the thread when a human has replied in it, or when the thread
#       has more comments than the 100 inspected, unless --force.
#
# REVIEW_THREADS_DRY_RUN=1 makes comment, reply and resolve print what they
# would send instead of sending it. Exit 2 is a usage error or malformed KEY.
set -euo pipefail

key_re='^s[0-9]+(-[0-9]+)*:[A-Za-z0-9._/-]+:[a-z0-9][a-z0-9-]*$'

usage() {
  grep '^#   ' "$0" | cut -c5- >&2
  exit 2
}

dry() { [ "${REVIEW_THREADS_DRY_RUN:-}" = 1 ]; }

marker() { printf '<!-- jeremy-lens key=%s -->' "$1"; }

thread_query='query($owner: String!, $name: String!, $pr: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $pr) {
      reviewThreads(first: 100, after: $after) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved isOutdated path line originalLine
          comments(first: 100) {
            totalCount
            nodes { databaseId author { __typename login } createdAt body }
          }
        }
      }
    }
  }
}'

# First output line is the cursor for the next page (empty when done), then
# one transformed thread per line. A thread with more comments than the 100
# fetched is reported as having a human reply, since the rest was not seen.
thread_filter_head='.data.repository.pullRequest.reviewThreads
  | (.pageInfo | if .hasNextPage then .endCursor else "" end),
    (.nodes[] '
thread_filter_tail=' | {
      id, path, line,
      original_line: .originalLine,
      is_resolved: .isResolved,
      is_outdated: .isOutdated,
      comment_id: .comments.nodes[0].databaseId,
      author: .comments.nodes[0].author.login,
      created_at: .comments.nodes[0].createdAt,
      key: ((.comments.nodes[0].body | capture("<!-- jeremy-lens key=(?<k>[^ >]+) -->") | .k) // null),
      replies: (.comments.totalCount - 1),
      human_reply: (.comments.totalCount > 100 or ([.comments.nodes[1:][] | select(.author.__typename == "User")] | length > 0)),
      body: .comments.nodes[0].body
    })'

# fetch_threads OWNER/REPO PR JQ_SELECT
fetch_threads() {
  local repo=$1 pr=$2 select=$3
  local owner=${repo%/*} name=${repo#*/} after="" page
  local filter="$thread_filter_head $select $thread_filter_tail"
  while :; do
    if [ -n "$after" ]; then
      page=$(gh api graphql -f query="$thread_query" -f owner="$owner" -f name="$name" -F pr="$pr" -f after="$after" --jq "$filter")
    else
      page=$(gh api graphql -f query="$thread_query" -f owner="$owner" -f name="$name" -F pr="$pr" --jq "$filter")
    fi
    after=${page%%$'\n'*}
    if [[ $page == *$'\n'* ]]; then
      printf '%s\n' "${page#*$'\n'}"
    fi
    [ -n "$after" ] || break
  done
}

node_query='query($threadId: ID!) {
  node(id: $threadId) {
    ... on PullRequestReviewThread {
      id isResolved
      comments(first: 100) { totalCount nodes { databaseId author { __typename login } } }
    }
  }
}'

# Four lines: first comment databaseId, comma-joined human repliers,
# isResolved, total comment count.
node_filter='.data.node
  | .comments.nodes[0].databaseId,
    ([.comments.nodes[1:][] | select(.author.__typename == "User") | .author.login] | join(",")),
    (.isResolved | tostring),
    .comments.totalCount'

thread_info() {
  gh api graphql -f query="$node_query" -f threadId="$1" --jq "$node_filter"
}

# post_reply OWNER/REPO PR COMMENT_ID BODY
post_reply() {
  if dry; then
    echo "DRY RUN: would reply to comment $3 on $1#$2:"
    printf '%s\n' "$4"
    return
  fi
  gh api -X POST "repos/$1/pulls/$2/comments/$3/replies" -f body="$4" --jq '"replied id=\(.id) url=\(.html_url)"'
}

cmd_list() {
  local select='| select(.isResolved == false)'
  if [ "${1:-}" = --all ]; then
    select=""
    shift
  fi
  [ $# -eq 2 ] || usage
  fetch_threads "$1" "$2" "$select"
}

cmd_comment() {
  [ $# -eq 6 ] || [ $# -eq 7 ] || usage
  local repo=$1 pr=$2 sha=$3 path=$4 line=$5 key=$6 existing body
  if ! [[ $key =~ $key_re ]]; then
    echo "malformed key '$key': want s<section>:<path>:<slug>, e.g. s1:spec/prog/foo_spec.rb:sdk-constructor" >&2
    exit 2
  fi
  existing=$(fetch_threads "$repo" "$pr" "| select(.isResolved == false and (.comments.nodes[0].body | contains(\"$(marker "$key")\")))")
  if [ -n "$existing" ]; then
    echo "an unresolved thread already carries key $key; reply in it or resolve it instead of posting again:" >&2
    printf '%s\n' "$existing" >&2
    exit 3
  fi
  if [ $# -eq 7 ]; then
    body=$7
  else
    body=$(cat)
  fi
  body=$(printf '%s\n\n%s\n' "$body" "$(marker "$key")")
  if dry; then
    echo "DRY RUN: would post review comment on $repo#$pr $path:$line at $sha:"
    printf '%s\n' "$body"
    return
  fi
  gh api -X POST "repos/$repo/pulls/$pr/comments" \
    -f body="$body" -f commit_id="$sha" -f path="$path" -F line="$line" -f side=RIGHT \
    --jq '"posted id=\(.id) url=\(.html_url)"'
}

cmd_reply() {
  [ $# -eq 3 ] || [ $# -eq 4 ] || usage
  local repo=$1 pr=$2 tid=$3 body comment_id
  if [ $# -eq 4 ]; then
    body=$4
  else
    body=$(cat)
  fi
  read -r comment_id <<<"$(thread_info "$tid")"
  post_reply "$repo" "$pr" "$comment_id" "$body"
}

cmd_resolve() {
  local force=0
  if [ "${1:-}" = --force ]; then
    force=1
    shift
  fi
  [ $# -eq 3 ] || [ $# -eq 4 ] || usage
  local repo=$1 pr=$2 tid=$3 note=${4:-} comment_id humans resolved total
  {
    read -r comment_id
    read -r humans
    read -r resolved
    read -r total
  } <<<"$(thread_info "$tid")"
  if [ "$resolved" = true ]; then
    echo "thread $tid is already resolved" >&2
    return
  fi
  if [ "$force" = 0 ]; then
    if [ -n "$humans" ]; then
      echo "thread $tid has replies from $humans; leave the verdict to them (or pass --force)" >&2
      exit 4
    fi
    if [ "$total" -gt 100 ]; then
      echo "thread $tid has $total comments and only 100 were inspected; leave the verdict to a human (or pass --force)" >&2
      exit 4
    fi
  fi
  if [ -n "$note" ]; then
    post_reply "$repo" "$pr" "$comment_id" "$note"
  fi
  if dry; then
    echo "DRY RUN: would resolve thread $tid"
    return
  fi
  gh api graphql \
    -f query='mutation($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { id isResolved } } }' \
    -f threadId="$tid" --jq '"resolved \(.data.resolveReviewThread.thread.id)"'
}

case "${1:-}" in
  list) shift; cmd_list "$@" ;;
  comment) shift; cmd_comment "$@" ;;
  reply) shift; cmd_reply "$@" ;;
  resolve) shift; cmd_resolve "$@" ;;
  *) usage ;;
esac
