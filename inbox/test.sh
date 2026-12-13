#!/usr/bin/env bash
# Smoke test: fills the fixture inboxes from this archive in a scratch copy,
# checks them, and checks that a second run adds nothing.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/inbox"
cp -r "$here/fixture" "$work/inbox/"
cd "$work"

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
