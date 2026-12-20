#!/usr/bin/env bash
# Smoke and unit tests for inbox/update.sh, inbox/check.sh and inbox/track.sh.
# Runs update.sh + check.sh against the fixture in a scratch copy, then tests
# track.sh with a fixed date and a fake gh CLI across both table layouts.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/inbox"
cp -R "$here/fixture" "$work/inbox/"
cd "$work"

# --- Part 1: update.sh and check.sh fixture smoke test ---

first="$("$here/update.sh" --news-dir inbox/fixture/news --archive "$here/..")"
"$here/check.sh" --news-dir inbox/fixture/news
rows=$(grep -c '^| 20' inbox/fixture/news/*.md | awk -F: '{n += $2} END {print n + 0}')
if [[ "$rows" -eq 0 ]]; then
  echo "fixture inboxes stayed empty" >&2
  exit 1
fi
second="$("$here/update.sh" --news-dir inbox/fixture/news --archive "$here/..")"
if [[ -n "$second" ]]; then
  echo "second run added rows again:" >&2
  echo "$second" >&2
  exit 1
fi
echo "inbox smoke test passed: $(wc -l <<<"$first") new rows, $rows in total"

# --- Part 2: track.sh tests with a fixed date and fake gh CLI ---

fake_bin="$work/fake-bin"
gh_state="$work/gh-state"
track_news="$work/track-news"
mkdir -p "$fake_bin" "$gh_state" "$track_news"

cat >"$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

state="${FAKE_GH_DIR:?}"
sub="${1:?}"
action="${2:?}"
shift 2

echo "$sub $action" >>"$state/calls.log"

case "$sub $action" in
"label list")
  jq_expr=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --jq)
      jq_expr="$2"
      shift 2
      ;;
    --limit | --json)
      shift 2
      ;;
    *)
      shift
      ;;
    esac
  done
  if [[ -n "$jq_expr" ]]; then
    jq -r "$jq_expr" "$state/labels.json"
  else
    cat "$state/labels.json"
  fi
  ;;
"label create")
  name="$1"
  echo "label create $name" >>"$state/writes.log"
  jq --arg name "$name" '. + [{name: $name}]' "$state/labels.json" >"$state/labels.tmp"
  mv "$state/labels.tmp" "$state/labels.json"
  ;;
"issue list")
  label=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --label)
      label="$2"
      shift 2
      ;;
    --state | --search | --json | --limit)
      shift 2
      ;;
    *)
      shift
      ;;
    esac
  done
  jq --arg label "$label" '
    [.[] | select(.state == "open" and ((.labels // []) | index($label) != null)) | {number, title, body}]
  ' "$state/issues.json"
  ;;
"issue create")
  title=""
  label=""
  body_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --title)
      title="$2"
      shift 2
      ;;
    --label)
      label="$2"
      shift 2
      ;;
    --body-file)
      body_file="$2"
      shift 2
      ;;
    *)
      shift
      ;;
    esac
  done
  echo "issue create" >>"$state/writes.log"
  num="$(jq '([.[].number] | max // 0) + 1' "$state/issues.json")"
  jq --argjson num "$num" --arg title "$title" --arg label "$label" --rawfile body "$body_file" '
    . + [{number: $num, title: $title, body: $body, labels: [$label], state: "open"}]
  ' "$state/issues.json" >"$state/issues.tmp"
  mv "$state/issues.tmp" "$state/issues.json"
  echo "https://github.com/example/consumer/issues/$num"
  ;;
"issue edit")
  num="$1"
  shift
  body_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --body-file)
      body_file="$2"
      shift 2
      ;;
    *)
      shift
      ;;
    esac
  done
  echo "issue edit $num" >>"$state/writes.log"
  jq --argjson num "$num" --rawfile body "$body_file" '
    map(if .number == $num then .body = $body else . end)
  ' "$state/issues.json" >"$state/issues.tmp"
  mv "$state/issues.tmp" "$state/issues.json"
  ;;
"issue comment")
  num="$1"
  shift
  body_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --body-file)
      body_file="$2"
      shift 2
      ;;
    *)
      shift
      ;;
    esac
  done
  echo "issue comment $num" >>"$state/writes.log"
  jq --argjson num "$num" --rawfile body "$body_file" '
    . + [{number: $num, body: $body}]
  ' "$state/comments.json" >"$state/comments.tmp"
  mv "$state/comments.tmp" "$state/comments.json"
  ;;
*)
  echo "unexpected fake gh invocation: $sub $action $*" >&2
  exit 99
  ;;
esac
EOF
chmod +x "$fake_bin/gh"

assert_eq() {
  local label="$1" actual="$2" expected="$3"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL ($label): expected '$expected', got '$actual'" >&2
    exit 1
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    echo "FAIL ($label): expected output to contain '$needle'" >&2
    echo "--- actual ---" >&2
    echo "$haystack" >&2
    exit 1
  fi
}

reset_logs() {
  : >"$gh_state/calls.log"
  : >"$gh_state/writes.log"
}

printf '[]\n' >"$gh_state/labels.json"
printf '[{"number":99,"title":"Provider announcements triage extra","body":"unrelated","labels":["tracking"],"state":"open"}]\n' >"$gh_state/issues.json"
printf '[]\n' >"$gh_state/comments.json"

cat >"$track_news/filters.yaml" <<'EOF'
aws:
  sources:
    - aws-whats-new
  title:
    - "."
rust:
  sources:
    - rust-releases
  title:
    - "."
EOF

# Item layout (status in column 3) with escaped pipe in title, boundary dates, and all statuses.
cat >"$track_news/aws.md" <<'EOF'
# AWS

| Date | Item | Status | AWS News | AWS Blog | Notes |
| ---- | ---- | ------ | -------- | -------- | ----- |
| 2026-12-20 | Fresh item with \| pipe | 🆕 | [News](https://example.com/aws/1) | | |
| 2026-11-21 | Exact 30th-day boundary | 🆕 | [News](https://example.com/aws/2) | | |
| 2026-11-20 | Just outside 30 days | 🆕 | [News](https://example.com/aws/3) | | |
| 2026-10-01 | Watching item | 👀 | [News](https://example.com/aws/4) | | |
| 2026-09-01 | Wanted item | ⬜ | [News](https://example.com/aws/5) | | |
| 2026-08-01 | Done item | ✅ | [News](https://example.com/aws/6) | | |
| 2026-07-01 | Irrelevant item | ➖ | [News](https://example.com/aws/7) | | |
EOF

# Source layout (status in column 4).
cat >"$track_news/rust.md" <<'EOF'
# Rust

| Date | Source | Title | Status | Link | Notes |
| ---- | ------ | ----- | ------ | ---- | ----- |
| 2026-12-19 | rust-releases | Fresh rust release | 🆕 | [Source](https://example.com/rust/1) | |
| 2026-06-01 | rust-releases | Older rust release | 🆕 | [Source](https://example.com/rust/2) | |
| 2026-05-01 | rust-releases | Wanted rust release | ⬜ | [Source](https://example.com/rust/3) | |
EOF

"$here/check.sh" --news-dir "$track_news"

export FAKE_GH_DIR="$gh_state"
export PATH="$fake_bin:$PATH"
title="Provider announcements triage"

# 1. Disabled tracking makes zero gh calls.
reset_logs
printf 'aws\t2026-12-20\tFresh item\thttps://example.com/aws/1\n' >"$work/added.tsv"
"$here/track.sh" --news-dir "$track_news" --title "" --added "$work/added.tsv" \
  --repo example/consumer --ref main --today 2026-12-20
assert_eq "disabled tracking calls" "$(wc -l <"$gh_state/calls.log" | tr -d ' ')" "0"
assert_eq "disabled tracking writes" "$(wc -l <"$gh_state/writes.log" | tr -d ' ')" "0"

# 2. Initial creation with fresh addition: creates tracking label, creates issue #100, comments once.
reset_logs
"$here/track.sh" --news-dir "$track_news" --title "$title" --added "$work/added.tsv" \
  --repo example/consumer --ref main --today 2026-12-20
assert_eq "initial writes" "$(tr '\n' ',' <"$gh_state/writes.log")" "label create tracking,issue create,issue comment 100,"
body="$(jq -r '.[] | select(.number == 100) | .body' "$gh_state/issues.json")"
assert_contains "initial aws row" "$body" "| [aws](https://github.com/example/consumer/blob/main/$track_news/aws.md) | 2 | 1 | 3 | 1 | 1 |"
assert_contains "initial rust row" "$body" "| [rust](https://github.com/example/consumer/blob/main/$track_news/rust.md) | 1 | 1 | 2 | 0 | 1 |"
assert_contains "initial total row" "$body" "| **Total** | **3** | **2** | **5** | **1** | **2** |"
comment="$(jq -r '.[0].body' "$gh_state/comments.json")"
assert_contains "initial comment date" "$comment" "### New announcements (2026-12-20)"
assert_contains "initial comment item" "$comment" "- **aws** (2026-12-20): [Fresh item](https://example.com/aws/1)"

# 3. Quiet rerun (even with CRLF stored on GitHub) makes zero writes.
jq 'map(if .number == 100 then .body = (.body | gsub("\n"; "\r\n")) else . end)' \
  "$gh_state/issues.json" >"$gh_state/issues.tmp"
mv "$gh_state/issues.tmp" "$gh_state/issues.json"
reset_logs
: >"$work/empty.tsv"
"$here/track.sh" --news-dir "$track_news" --title "$title" --added "$work/empty.tsv" \
  --repo example/consumer --ref main --today 2026-12-20
assert_eq "quiet rerun writes" "$(wc -l <"$gh_state/writes.log" | tr -d ' ')" "0"
assert_eq "quiet rerun calls" "$(tr '\n' ',' <"$gh_state/calls.log")" "issue list,"

# 4. Status-only edit updates body without posting an additions comment.
sed -i 's/| 2026-12-20 | Fresh item with \\| pipe | 🆕 |/| 2026-12-20 | Fresh item with \\| pipe | 👀 |/' "$track_news/aws.md"
sed -i 's/| 2026-06-01 | rust-releases | Older rust release | 🆕 |/| 2026-06-01 | rust-releases | Older rust release | ➖ |/' "$track_news/rust.md"
reset_logs
"$here/track.sh" --news-dir "$track_news" --title "$title" --added "$work/empty.tsv" \
  --repo example/consumer --ref main --today 2026-12-20
assert_eq "status-only edit writes" "$(tr '\n' ',' <"$gh_state/writes.log")" "issue edit 100,"
body="$(jq -r '.[] | select(.number == 100) | .body' "$gh_state/issues.json")"
assert_contains "status-only aws row" "$body" "| [aws](https://github.com/example/consumer/blob/main/$track_news/aws.md) | 1 | 1 | 2 | 2 | 1 |"
assert_contains "status-only rust row" "$body" "| [rust](https://github.com/example/consumer/blob/main/$track_news/rust.md) | 1 | 0 | 1 | 0 | 1 |"
assert_contains "status-only total row" "$body" "| **Total** | **2** | **1** | **3** | **2** | **2** |"
assert_eq "status-only comment count" "$(jq 'length' "$gh_state/comments.json")" "1"

# 5. Date crossing the 30-day boundary moves 2026-11-21 from Recent to Older without commenting.
reset_logs
"$here/track.sh" --news-dir "$track_news" --title "$title" --added "$work/empty.tsv" \
  --repo example/consumer --ref main --today 2026-12-21
assert_eq "boundary crossing writes" "$(tr '\n' ',' <"$gh_state/writes.log")" "issue edit 100,"
body="$(jq -r '.[] | select(.number == 100) | .body' "$gh_state/issues.json")"
assert_contains "boundary aws row" "$body" "| [aws](https://github.com/example/consumer/blob/main/$track_news/aws.md) | 0 | 2 | 2 | 2 | 1 |"
assert_contains "boundary total row" "$body" "| **Total** | **1** | **2** | **3** | **2** | **2** |"
assert_eq "boundary comment count" "$(jq 'length' "$gh_state/comments.json")" "1"

# 6. Historical backfill counts as Older even on its first day in the archive, and posts comment.
echo '| 2025-05-01 | rust-releases | Backfilled old release | 🆕 | [Source](https://example.com/rust/4) | |' >>"$track_news/rust.md"
printf 'rust\t2025-05-01\tBackfilled old release\thttps://example.com/rust/4\n' >"$work/backfill.tsv"
reset_logs
"$here/track.sh" --news-dir "$track_news" --title "$title" --added "$work/backfill.tsv" \
  --repo example/consumer --ref main --today 2026-12-21
assert_eq "backfill writes" "$(tr '\n' ',' <"$gh_state/writes.log")" "issue edit 100,issue comment 100,"
body="$(jq -r '.[] | select(.number == 100) | .body' "$gh_state/issues.json")"
assert_contains "backfill rust row" "$body" "| [rust](https://github.com/example/consumer/blob/main/$track_news/rust.md) | 1 | 1 | 2 | 0 | 1 |"
assert_contains "backfill total row" "$body" "| **Total** | **1** | **3** | **4** | **2** | **2** |"
comment="$(jq -r '.[1].body' "$gh_state/comments.json")"
assert_contains "backfill comment" "$comment" "- **rust** (2025-05-01): [Backfilled old release](https://example.com/rust/4)"

# 7. Fresh addition on an existing issue increments Recent + Total and posts comment.
echo '| 2026-12-21 | Another fresh item | 🆕 | [News](https://example.com/aws/8) | | |' >>"$track_news/aws.md"
printf 'aws\t2026-12-21\tAnother fresh item\thttps://example.com/aws/8\n' >"$work/fresh.tsv"
reset_logs
"$here/track.sh" --news-dir "$track_news" --title "$title" --added "$work/fresh.tsv" \
  --repo example/consumer --ref main --today 2026-12-21
assert_eq "fresh addition writes" "$(tr '\n' ',' <"$gh_state/writes.log")" "issue edit 100,issue comment 100,"
body="$(jq -r '.[] | select(.number == 100) | .body' "$gh_state/issues.json")"
assert_contains "fresh aws row" "$body" "| [aws](https://github.com/example/consumer/blob/main/$track_news/aws.md) | 1 | 2 | 3 | 2 | 1 |"
assert_contains "fresh total row" "$body" "| **Total** | **2** | **3** | **5** | **2** | **2** |"
assert_eq "fresh comment count" "$(jq 'length' "$gh_state/comments.json")" "3"

# Verify unrelated issue #99 was never touched.
assert_eq "unrelated issue untouched" "$(jq -r '.[] | select(.number == 99) | .body' "$gh_state/issues.json")" "unrelated"

echo "track.sh tests passed"
