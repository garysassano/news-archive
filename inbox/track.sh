#!/usr/bin/env bash
# shellcheck disable=SC2016 # jq programs are single-quoted on purpose.
# Syncs a consumer repository's rolling triage issue from its inbox tables.
# Calculates untriaged counts split by provider publication date (recent 30 UTC
# calendar days including today vs older), updates the existing issue only when
# the generated body changes, and posts an additions comment only when newly
# matched untriaged rows are passed via --added.
#
#   inbox/track.sh --news-dir <dir> --title <title> [--added <tsv>]
#                  [--repo <owner/name>] [--ref <branch>]
#                  [--today <YYYY-MM-DD>] [--recent-days <N>]
set -euo pipefail

news_dir=""
title=""
added=""
repo="${GITHUB_REPOSITORY:-}"
ref="${GITHUB_REF_NAME:-main}"
today=""
recent_days="30"

while [[ $# -gt 0 ]]; do
  case "$1" in
  --news-dir)
    news_dir="${2:?--news-dir requires a directory}"
    shift 2
    ;;
  --title)
    title="${2-}"
    shift 2
    ;;
  --added)
    added="${2-}"
    shift 2
    ;;
  --repo)
    repo="${2:?--repo requires owner/name}"
    shift 2
    ;;
  --ref)
    ref="${2:?--ref requires a branch or ref name}"
    shift 2
    ;;
  --today)
    today="${2:?--today requires YYYY-MM-DD}"
    shift 2
    ;;
  --recent-days)
    recent_days="${2:?--recent-days requires a positive integer}"
    shift 2
    ;;
  -*)
    echo "unknown option: $1" >&2
    exit 2
    ;;
  *)
    echo "unexpected argument: $1" >&2
    exit 2
    ;;
  esac
done

# Disabled tracking makes no GitHub API calls.
if [[ -z "$title" ]]; then
  exit 0
fi

news_dir="${news_dir%/}"
if [[ -z "$news_dir" || ! -f "$news_dir/filters.yaml" ]]; then
  echo "usage: track.sh --news-dir <dir> --title <title> (no filters.yaml in '$news_dir')" >&2
  exit 2
fi
if [[ -z "$repo" ]]; then
  echo "track.sh: --repo or GITHUB_REPOSITORY is required" >&2
  exit 2
fi
if [[ -z "$today" ]]; then
  today="$(date -u +%Y-%m-%d)"
fi
if [[ ! "$today" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  echo "track.sh: --today must be YYYY-MM-DD (got '$today')" >&2
  exit 2
fi
if [[ ! "$recent_days" =~ ^[1-9][0-9]*$ ]]; then
  echo "track.sh: --recent-days must be a positive integer (got '$recent_days')" >&2
  exit 2
fi

cutoff="$(jq -rn --arg today "$today" --argjson days "$recent_days" '
  ($today | strptime("%Y-%m-%d") | mktime) as $t
  | if ($t | gmtime | strftime("%Y-%m-%d")) != $today then
      "invalid calendar date: \($today)" | halt_error(2)
    else
      $t - (($days - 1) * 86400) | gmtime | strftime("%Y-%m-%d")
    end
')"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
yq -o json '.' "$news_dir/filters.yaml" >"$tmp/filters.json"

count_inbox() {
  local file="$1"
  jq -Rrs --arg cutoff "$cutoff" '
    def split_cols:
      gsub("\\\\\\|"; "\u0001")
      | sub("^\\|"; "") | sub("\\|$"; "")
      | split("|")
      | map(gsub("\u0001"; "\\|") | gsub("^ +| +$"; ""));

    gsub("\r\n"; "\n")
    | split("\n")
    | (to_entries | map(select(.value | startswith("| Date |"))) | first) as $hdr_entry
    | if $hdr_entry == null then
        [0, 0, 0, 0, 0]
      else
        ($hdr_entry.value | split_cols) as $hdr
        | (if $hdr[1] == "Source" then 3 else 2 end) as $status_col
        | .[$hdr_entry.key + 2:]
        | map(
            select(startswith("|"))
            | split_cols
            | select(length >= ($status_col + 1) and (.[0] | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")))
          )
        | [
            (map(select(.[$status_col] == "🆕" and .[0] >= $cutoff)) | length),
            (map(select(.[$status_col] == "🆕" and .[0] < $cutoff)) | length),
            (map(select(.[$status_col] == "🆕")) | length),
            (map(select(.[$status_col] == "👀")) | length),
            (map(select(.[$status_col] == "⬜")) | length)
          ]
      end
    | @tsv
  ' "$file"
}

total_recent=0
total_older=0
total_untriaged=0
total_watching=0
total_todo=0
inbox_count=0

{
  echo "Rolling triage tracker for announcements synced daily from \`garysassano/news-archive\` into \`$news_dir/\`."
  echo ""
  echo "| Inbox | 🆕 Recent (${recent_days}d) | 🆕 Older | 🆕 Total | 👀 Watching | ⬜ To document |"
  echo "| --- | ---: | ---: | ---: | ---: | ---: |"
  while IFS= read -r inbox; do
    f="$news_dir/$inbox.md"
    if [[ ! -f "$f" ]]; then
      echo "track.sh: missing inbox file: $f" >&2
      exit 1
    fi
    IFS=$'\t' read -r recent older untriaged watching todo < <(count_inbox "$f")
    total_recent=$((total_recent + recent))
    total_older=$((total_older + older))
    total_untriaged=$((total_untriaged + untriaged))
    total_watching=$((total_watching + watching))
    total_todo=$((total_todo + todo))
    inbox_count=$((inbox_count + 1))
    echo "| [$inbox](https://github.com/$repo/blob/$ref/$f) | $recent | $older | $untriaged | $watching | $todo |"
  done < <(jq -r 'keys_unsorted[]' "$tmp/filters.json")
  if [[ "$inbox_count" -gt 1 ]]; then
    echo "| **Total** | **$total_recent** | **$total_older** | **$total_untriaged** | **$total_watching** | **$total_todo** |"
  fi
  echo ""
  echo "Recent untriaged rows are posts published in the most recent $recent_days UTC calendar days (including today). New announcements add a comment below. Triage rows directly in \`$news_dir/*.md\`."
} >"$tmp/issue-body.md"

gh issue list --label tracking --state open --search "\"$title\" in:title" --json number,title,body |
  jq -c --arg title "$title" '[.[] | select(.title == $title)] | first // empty' >"$tmp/existing.json"

if [[ ! -s "$tmp/existing.json" ]]; then
  if [[ "$(gh label list --limit 200 --json name --jq '[.[].name | select(. == "tracking")] | length')" -eq 0 ]]; then
    gh label create tracking --color 0E8A16 --description "Rolling tracker issue"
  fi
  issue_url="$(gh issue create --title "$title" --label tracking --body-file "$tmp/issue-body.md")"
  issue_num="${issue_url##*/}"
else
  issue_num="$(jq -r '.number' "$tmp/existing.json")"
  if ! jq -en --slurpfile existing "$tmp/existing.json" --rawfile desired "$tmp/issue-body.md" '
    def norm: gsub("\r\n"; "\n") | sub("\n+$"; "");
    (($existing[0].body // "") | norm) == ($desired | norm)
  ' >/dev/null; then
    gh issue edit "$issue_num" --body-file "$tmp/issue-body.md"
  fi
fi

if [[ -n "$added" && -s "$added" ]]; then
  {
    echo "### New announcements ($today)"
    echo ""
    awk -F'\t' '{printf "- **%s** (%s): [%s](%s)\n", $1, $2, $3, $4}' "$added"
  } >"$tmp/comment.md"
  gh issue comment "$issue_num" --body-file "$tmp/comment.md"
fi
