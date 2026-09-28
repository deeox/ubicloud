#!/usr/bin/env bash
# Tests for review-threads.sh. gh is faked at the network boundary: the fake
# records every invocation, serves GraphQL fixtures from
# review-threads-testdata/, and applies the --jq filter with local jq so the
# filters themselves are exercised.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/review-threads.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export GH_LOG="$tmp/gh.log"
export GH_FIXTURES="$here/review-threads-testdata"
: > "$GH_LOG"

cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\t' "$@" >> "$GH_LOG"
printf '\n' >> "$GH_LOG"
args=("$@")
filter=""
fixture=""
method="GET"
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    --jq) filter="${args[$((i + 1))]}" ;;
    -X) method="${args[$((i + 1))]}" ;;
    after=*) fixture="threads_page2.json" ;;
    threadId=*) fixture="node_${args[$i]#threadId=}.json" ;;
  esac
done
if [ "$method" = POST ]; then
  echo '{"id": 4242}'
  exit 0
fi
if [ "${args[1]:-}" = graphql ]; then
  if printf '%s' "${args[*]}" | grep -q resolveReviewThread; then
    echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
    exit 0
  fi
  [ -n "$fixture" ] || fixture="threads_page1.json"
  if [ -n "$filter" ]; then
    jq -r -c "$filter" "$GH_FIXTURES/$fixture"
  else
    cat "$GH_FIXTURES/$fixture"
  fi
  exit 0
fi
echo "fake gh: unhandled invocation: $*" >&2
exit 99
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3: expected [$2], got [$1]"; }
assert_grep() { grep -q -- "$1" "$2" || fail "$3: pattern not found in $2: $1"; }
assert_not_grep() { ! grep -q -- "$1" "$2" || fail "$3: unexpected pattern in $2: $1"; }
reset_log() { : > "$GH_LOG"; }
field() { jq -r ".$2" <<<"$1"; }

repo=ClickHouse/ubicloud
pr=819
tab=$(printf '\t')

# --- list: unresolved threads across pages, keys parsed, human replies flagged
reset_log
out=$("$script" list "$repo" "$pr")
assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 4 "list: unresolved thread count across two pages"
assert_not_grep '"id":"PRRT_T3"' <(printf '%s\n' "$out") "list: resolved thread excluded by default"
assert_eq "$(grep -c graphql "$GH_LOG")" 2 "list: one GraphQL call per page"
assert_grep 'after=CURSOR1' "$GH_LOG" "list: second page requested with the end cursor"

t1=$(printf '%s\n' "$out" | grep '"id":"PRRT_T1"')
assert_eq "$(field "$t1" key)" "s9:generate-version.sh:patch-digit" "list: marker key parsed"
assert_eq "$(field "$t1" comment_id)" 1001 "list: first comment databaseId exposed"
assert_eq "$(field "$t1" human_reply)" false "list: bot-only thread has no human reply"
assert_eq "$(field "$t1" author)" claude "list: first comment author"
assert_eq "$(field "$t1" line)" 13 "list: current line"

t2=$(printf '%s\n' "$out" | grep '"id":"PRRT_T2"')
assert_eq "$(field "$t2" key)" null "list: legacy comment without marker has null key"
assert_eq "$(field "$t2" human_reply)" true "list: User reply flagged as human"
assert_eq "$(field "$t2" replies)" 1 "list: reply count"
assert_eq "$(field "$t2" is_outdated)" true "list: outdated flag"
assert_eq "$(field "$t2" line)" null "list: outdated thread has null line"
assert_eq "$(field "$t2" original_line)" 58 "list: original line kept"
assert_grep 'Half of this is wrong' <(field "$t2" body) "list: body included"

t4=$(printf '%s\n' "$out" | grep '"id":"PRRT_T4"')
assert_eq "$(field "$t4" author)" copilot-pull-request-reviewer "list: page-two thread present"

t5=$(printf '%s\n' "$out" | grep '"id":"PRRT_T5"')
assert_eq "$(field "$t5" human_reply)" true "list: thread with more comments than fetched is treated as having a human reply"
assert_eq "$(field "$t5" replies)" 149 "list: reply count comes from totalCount"

# --- list --all includes resolved threads
reset_log
out_all=$("$script" list --all "$repo" "$pr")
assert_eq "$(printf '%s\n' "$out_all" | wc -l | tr -d ' ')" 5 "list --all: every thread"
assert_grep '"id":"PRRT_T3"' <(printf '%s\n' "$out_all") "list --all: resolved thread included"

# --- list survives a page larger than the pipe buffer
big="$tmp/bigfixtures"
mkdir -p "$big"
jq --arg body "$(head -c 300000 /dev/zero | tr '\0' x)" \
  '.data.repository.pullRequest.reviewThreads.nodes[0].comments.nodes[0].body = $body' \
  "$here/review-threads-testdata/threads_page1.json" > "$big/threads_page1.json"
cp "$here/review-threads-testdata/threads_page2.json" "$big/"
reset_log
out_big=$(GH_FIXTURES="$big" "$script" list "$repo" "$pr")
assert_eq "$(printf '%s\n' "$out_big" | wc -l | tr -d ' ')" 4 "list: a page larger than the pipe buffer does not abort the run"

# --- comment: refuses to duplicate an open thread with the same key
reset_log
set +e
echo "dup body" | "$script" comment "$repo" "$pr" bebf10af .github/scripts/generate-version.sh 13 \
  s9:generate-version.sh:patch-digit > "$tmp/out" 2>&1
rc=$?
set -e
assert_eq "$rc" 3 "comment: duplicate key exits 3"
assert_grep PRRT_T1 "$tmp/out" "comment: duplicate names the existing thread"
assert_not_grep "pulls/$pr/comments" "$GH_LOG" "comment: no POST on duplicate"

# --- comment: posts a new thread with the marker appended
reset_log
printf 'jeremy-lens s.1: stub at the wire.\n\nUse the SDK constructor.\n' | \
  "$script" comment "$repo" "$pr" bebf10af spec/x_spec.rb 42 s1:spec/x_spec.rb:sdk-constructor > "$tmp/out"
assert_grep "-X${tab}POST${tab}repos/$repo/pulls/$pr/comments${tab}" "$GH_LOG" "comment: POSTs to the review comments endpoint"
assert_grep 'commit_id=bebf10af' "$GH_LOG" "comment: commit_id"
assert_grep 'path=spec/x_spec.rb' "$GH_LOG" "comment: path"
assert_grep 'line=42' "$GH_LOG" "comment: line"
assert_grep 'side=RIGHT' "$GH_LOG" "comment: side"
assert_grep 'jeremy-lens key=s1:spec/x_spec.rb:sdk-constructor -->' "$GH_LOG" "comment: marker appended to body"
assert_grep 'Use the SDK constructor' "$GH_LOG" "comment: body preserved"

# --- comment: accepts the body as a trailing argument instead of stdin
reset_log
"$script" comment "$repo" "$pr" bebf10af spec/z_spec.rb 9 s2:spec/z_spec.rb:let-bang \
  $'jeremy-lens s.2: avoid let!.\n\nUse let plus a sibling before.' > "$tmp/out"
assert_grep 'Use let plus a sibling before.' "$GH_LOG" "comment: body argument used"
assert_grep 'jeremy-lens key=s2:spec/z_spec.rb:let-bang -->' "$GH_LOG" "comment: marker appended to body argument"

# --- comment: rejects a malformed key
reset_log
set +e
echo x | "$script" comment "$repo" "$pr" sha p 1 'bad key with spaces' > "$tmp/out" 2>&1
rc=$?
set -e
assert_eq "$rc" 2 "comment: malformed key exits 2"
assert_not_grep POST "$GH_LOG" "comment: no call on malformed key"

# --- resolve: refuses when a human has replied in the thread
reset_log
set +e
"$script" resolve "$repo" "$pr" PRRT_T2 "Fixed in abc123." > "$tmp/out" 2>&1
rc=$?
set -e
assert_eq "$rc" 4 "resolve: human reply exits 4"
assert_grep 'tsolodov' "$tmp/out" "resolve: names the human who replied"
assert_not_grep resolveReviewThread "$GH_LOG" "resolve: no mutation when blocked"
assert_not_grep replies "$GH_LOG" "resolve: no reply when blocked"

# --- resolve: refuses when the thread has more comments than it inspected
reset_log
set +e
"$script" resolve "$repo" "$pr" PRRT_T5 "Fixed in abc123." > "$tmp/out" 2>&1
rc=$?
set -e
assert_eq "$rc" 4 "resolve: uninspected comments exit 4"
assert_grep '150' "$tmp/out" "resolve: reports the comment count"
assert_not_grep resolveReviewThread "$GH_LOG" "resolve: no mutation when comments were not all inspected"

# --- resolve --force overrides the human-reply guard
reset_log
"$script" resolve --force "$repo" "$pr" PRRT_T2 "Fixed in abc123." > "$tmp/out"
assert_grep resolveReviewThread "$GH_LOG" "resolve --force: mutation sent"

# --- resolve with a note replies first, then resolves
reset_log
"$script" resolve "$repo" "$pr" PRRT_T1 "Fixed in abc123." > "$tmp/out"
assert_grep "pulls/$pr/comments/1001/replies" "$GH_LOG" "resolve: reply goes to the first comment"
assert_grep 'body=Fixed in abc123.' "$GH_LOG" "resolve: note is the reply body"
assert_grep resolveReviewThread "$GH_LOG" "resolve: mutation sent"
assert_grep 'threadId=PRRT_T1' "$GH_LOG" "resolve: mutation targets the thread"
reply_ln=$(grep -n replies "$GH_LOG" | cut -d: -f1)
mut_ln=$(grep -n resolveReviewThread "$GH_LOG" | cut -d: -f1)
[ "$reply_ln" -lt "$mut_ln" ] || fail "resolve: reply must precede the mutation"

# --- resolve without a note only resolves
reset_log
"$script" resolve "$repo" "$pr" PRRT_T1 > "$tmp/out"
assert_not_grep replies "$GH_LOG" "resolve: no reply without a note"
assert_grep resolveReviewThread "$GH_LOG" "resolve: mutation sent without a note"

# --- reply posts stdin into the thread
reset_log
echo "Still applies at abc123." | "$script" reply "$repo" "$pr" PRRT_T2 > "$tmp/out"
assert_grep "pulls/$pr/comments/1002/replies" "$GH_LOG" "reply: targets the first comment"
assert_grep 'Still applies at abc123.' "$GH_LOG" "reply: body from stdin"

# --- reply accepts the body as a trailing argument
reset_log
"$script" reply "$repo" "$pr" PRRT_T2 "Moved to line 70 at abc123." > "$tmp/out"
assert_grep "pulls/$pr/comments/1002/replies" "$GH_LOG" "reply arg: targets the first comment"
assert_grep 'body=Moved to line 70 at abc123.' "$GH_LOG" "reply arg: body argument used"

# --- dry run performs reads only
reset_log
printf 'body\n' | REVIEW_THREADS_DRY_RUN=1 "$script" comment "$repo" "$pr" sha spec/y_spec.rb 7 s2:spec/y_spec.rb:let-bang > "$tmp/out"
assert_not_grep POST "$GH_LOG" "dry run comment: no POST"
assert_grep 'DRY RUN' "$tmp/out" "dry run comment: announces itself"
reset_log
REVIEW_THREADS_DRY_RUN=1 "$script" resolve "$repo" "$pr" PRRT_T1 "Fixed." > "$tmp/out"
assert_not_grep replies "$GH_LOG" "dry run resolve: no reply"
assert_not_grep resolveReviewThread "$GH_LOG" "dry run resolve: no mutation"
assert_grep 'DRY RUN' "$tmp/out" "dry run resolve: announces itself"

echo "all review-threads tests passed"
