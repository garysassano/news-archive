#!/usr/bin/env bash
# shellcheck disable=SC2016 # jq programs are single-quoted on purpose.
# Filters this archive through a consumer repository's <news-dir>/filters.yaml
# and merges matching posts into <news-dir>/<inbox>.md, newest first.
# Existing rows keep their text, status and notes; an empty Blog cell is filled
# when the archive later has a blog link. Posts whose URL is already cited under
# the inbox's docs_dir are added as ✅ with a note naming the citing files;
# the rest are added as 🆕. The filter format is described in inbox/README.md.
#
#   inbox/update.sh --news-dir <dir> [--archive <dir>] [--explain] [all|<inbox>]
#
# Run from the consumer repository's root. Prints one tab-separated line per
# newly added 🆕 row: <inbox>\t<date>\t<title>\t<url>
set -euo pipefail

archive="$(cd "$(dirname "$0")/.." && pwd)"
news_dir=""
explain=0
target=all
while [[ $# -gt 0 ]]; do
  case "$1" in
  --news-dir)
    news_dir="${2:?--news-dir requires a directory}"
    shift 2
    ;;
  --archive)
    archive="${2:?--archive requires a directory}"
    shift 2
    ;;
  --explain)
    explain=1
    shift
    ;;
  -*)
    echo "unknown option: $1" >&2
    exit 2
    ;;
  *)
    target="$1"
    shift
    ;;
  esac
done

if [[ -z "$news_dir" || ! -f "$news_dir/filters.yaml" ]]; then
  echo "usage: update.sh --news-dir <dir> [--archive <dir>] [--explain] [all|<inbox>] (no filters.yaml in '$news_dir')" >&2
  exit 2
fi
if [[ ! -d "$archive/data" ]]; then
  echo "raw archive not found at $archive/data" >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
yq -o json '.' "$news_dir/filters.yaml" >"$tmp/filters.json"

# Shared jq definitions: URL normalization for deduplication and table parsing.
jq_lib='
  def norm_url:
    gsub(" "; "%20")
    | sub("^http://"; "https://")
    | sub("^https://blog\\.github\\.com/changelog/"; "https://github.blog/changelog/")
    | sub("/+$"; "");
  def cell: gsub("\\s+"; " ") | gsub("^ | $"; "") | gsub("\\|"; "\\|");
  def split_cols:
    gsub("\\\\\\|"; "\u0001")
    | sub("^\\|"; "") | sub("\\|$"; "")
    | split("|")
    | map(gsub("\u0001"; "\\|") | gsub("^ +| +$"; ""));
  def first_url: [scan("\\]\\((https?://[^)\\s]+)\\)") | .[0]] | first // "";
  def any_re($list): if ($list // [] | length) > 0 then "(" + ($list | join("|")) + ")" else null end;
'

update_inbox() {
  local inbox="$1"
  local file="$news_dir/$inbox.md"
  local docs_dir src files=()
  docs_dir="$(jq -r --arg i "$inbox" '.[$i].docs_dir // empty' "$tmp/filters.json")"

  mapfile -t sources < <(jq -r --arg i "$inbox" '.[$i].sources[]? // empty' "$tmp/filters.json")
  if [[ "${#sources[@]}" -eq 0 ]]; then
    echo "unknown inbox or no sources in filters.yaml: $inbox" >&2
    exit 2
  fi
  for src in "${sources[@]}"; do
    if [[ ! -d "$archive/data/$src" ]]; then
      echo "archive source directory missing: $archive/data/$src" >&2
      exit 1
    fi
    for f in "$archive/data/$src"/*.jsonl; do
      [[ -f "$f" ]] && files+=("$f")
    done
  done

  jq -c --slurpfile cfg "$tmp/filters.json" --arg i "$inbox" "$jq_lib"'
    ($cfg[0][$i]) as $c
    | any_re($c.require_title) as $rt
    | any_re($c.title) as $tt
    | any_re($c.body) as $tb
    | any_re($c.title_exclude) as $te
    | (($c.require_tags // []) + ($c.require_title // []) | length > 0) as $gated
    | ([.tags[]? | select(IN(($c.require_tags // [])[]))] | length > 0) as $g_tag
    | ($rt != null and (.title | test($rt; "i"))) as $g_title
    | ([.tags[]? | select(IN(($c.tags // [])[]))] | length > 0) as $m_tag
    | ($tt != null and (.title | test($tt; "i"))) as $m_title
    | ($tb != null and ((.text // "") | test($tb; "i"))) as $m_body
    | ($te != null and (.title | test($te; "i"))) as $excluded
    | select(
        (($c.min_date // "") == "" or .date >= $c.min_date)
        and (($gated | not) or $g_tag or $g_title)
        and ($m_tag or $m_title or $m_body)
        and ($excluded | not)
      )
    | {
        date,
        source,
        title,
        url: (.url | gsub(" "; "%20")),
        norm_url: (.url | norm_url),
        blog: (if $c.blog_host_pattern then [.links[]? | select(test($c.blog_host_pattern; "i"))] | first // "" | gsub(" "; "%20") else "" end),
        reasons: (
          (if $m_tag then ["tag"] else [] end)
          + (if $m_title then ["title"] else [] end)
          + (if $m_body then ["body"] else [] end)
        )
      }
  ' "${files[@]}" >"$tmp/matched-$inbox.jsonl"

  if [[ "$explain" -eq 1 ]]; then
    jq -rs 'sort_by(.date) | reverse[] | "\(.date) | \(.source) | [\(.reasons | join(","))] | \(.title) | \(.url)"' "$tmp/matched-$inbox.jsonl"
    return 0
  fi

  if [[ ! -f "$file" ]]; then
    echo "inbox file not found: $file" >&2
    exit 1
  fi

  # URLs already cited under docs_dir mark new posts as documented.
  : >"$tmp/doc-urls-$inbox.tsv"
  if [[ -n "$docs_dir" && -d "$docs_dir" ]]; then
    while IFS= read -r md; do
      { grep -oE '\]\(https?://[^) ]+\)' "$md" || true; } | while IFS= read -r m; do
        m="${m#](}"
        printf '%s\t%s\n' "${m%)}" "${md#./}"
      done
    done < <(find "$docs_dir" -type f -name '*.md' | sort) >>"$tmp/doc-urls-$inbox.tsv"
  fi
  jq -Rs "$jq_lib"'
    split("\n") | map(select(. != "") | split("\t") | {key: (.[0] | norm_url), value: .[1]})
    | group_by(.key)
    | map({key: .[0].key, value: (map(.value) | unique | join(", "))})
    | from_entries
  ' "$tmp/doc-urls-$inbox.tsv" >"$tmp/doc-map-$inbox.json"

  local header
  header="$(awk '/^\| Date \|/{print NR; exit}' "$file")"
  if [[ -z "$header" ]]; then
    echo "no table header in $file" >&2
    exit 1
  fi
  head -n "$((header + 1))" "$file" >"$tmp/head-$inbox.md"
  tail -n "+$((header + 2))" "$file" | { grep '^|' || true; } >"$tmp/rows-$inbox.md"

  # Two table layouts, told apart by the header:
  #   | Date | Item | Status | <link> | <blog> | Notes |      (item)
  #   | Date | Source | Title | Status | <link> | Notes |    (source)
  jq -rs --rawfile head "$tmp/head-$inbox.md" --rawfile rows "$tmp/rows-$inbox.md" \
    --slurpfile docs "$tmp/doc-map-$inbox.json" --slurpfile cfg "$tmp/filters.json" --arg i "$inbox" "$jq_lib"'
    ($cfg[0][$i]) as $c
    | ($head | split("\n") | map(select(startswith("| Date |"))) | first | split_cols) as $hdr
    | ($hdr[1] == "Source") as $by_source
    | (if $by_source then 4 else 3 end) as $link_col
    | ($c.link_label // (if $by_source then "Source" else "News" end)) as $label
    | ($docs[0]) as $doc_map
    | (unique_by(.norm_url)) as $posts
    | ($posts | map({key: .norm_url, value: .}) | from_entries) as $post_map
    | ($rows | split("\n") | map(select(startswith("|")))) as $existing
    | ($existing | map(
        split_cols as $cols
        | ($cols[$link_col] | first_url | norm_url) as $u
        | ($post_map[$u]) as $p
        | {
            norm_url: $u,
            line: (
              if ($by_source | not) and $p != null and $p.blog != "" and $cols[4] == "" then
                "| \($cols[0]) | \($cols[1]) | \($cols[2]) | \($cols[3]) | [Blog](\($p.blog)) | \($cols[5]) |"
              else . end
            )
          }
      )) as $kept
    | ($kept | map({key: .norm_url, value: true}) | from_entries) as $known
    | ($posts | map(select($known[.norm_url] | not)) | sort_by([.date, .url]) | reverse) as $added
    | {
        kept: ($kept | map(.line)),
        new: ($added | map(
          ($doc_map[.norm_url] // "") as $doc
          | (if $doc != "" then "✅" else "🆕" end) as $status
          | (if $doc != "" then "Documented in \($doc)" else "" end) as $note
          | if $by_source then
              "| \(.date) | \(.source) | \(.title | cell) | \($status) | [\($label)](\(.url)) | \($note) |"
            else
              "| \(.date) | \(.title | cell) | \($status) | [\($label)](\(.url)) | \(if .blog == "" then "" else "[Blog](\(.blog))" end) | \($note) |"
            end
        )),
        untriaged: ($added | map(select(($doc_map[.norm_url] // "") == "") | "\($i)\t\(.date)\t\(.title | gsub("[\t\r\n]+"; " "))\t\(.url)"))
      }
  ' "$tmp/matched-$inbox.jsonl" >"$tmp/result-$inbox.json"

  # Newest first; rows of the same day keep their order, new ones above.
  { jq -r '.new[]' "$tmp/result-$inbox.json"; jq -r '.kept[]' "$tmp/result-$inbox.json"; } |
    LC_ALL=C sort -s -r -t '|' -k2,2 >"$tmp/table-$inbox.md"
  cat "$tmp/head-$inbox.md" "$tmp/table-$inbox.md" >"$file"
  jq -r '.untriaged[]' "$tmp/result-$inbox.json"
}

if [[ "$target" == "all" ]]; then
  while IFS= read -r i; do
    update_inbox "$i"
  done < <(jq -r 'keys_unsorted[]' "$tmp/filters.json")
else
  update_inbox "$target"
fi
