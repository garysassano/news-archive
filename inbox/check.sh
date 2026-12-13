#!/usr/bin/env bash
# shellcheck disable=SC2016 # jq programs are single-quoted on purpose.
# Validates a consumer repository's <news-dir>/filters.yaml and every inbox
# table it names: six columns, ISO dates, a known status, a link, no duplicates.
#
#   inbox/check.sh --news-dir <dir>
set -euo pipefail

news_dir=""
if [[ "${1:-}" == "--news-dir" ]]; then
  news_dir="${2:?--news-dir requires a directory}"
fi
if [[ -z "$news_dir" || ! -f "$news_dir/filters.yaml" ]]; then
  echo "usage: check.sh --news-dir <dir> (no filters.yaml in '$news_dir')" >&2
  exit 2
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
yq -o json '.' "$news_dir/filters.yaml" >"$tmp/filters.json"

known='["sources","min_date","require_tags","require_title","tags","title","body","title_exclude","docs_dir","link_label","blog_host_pattern"]'
if ! jq -r --argjson known "$known" '
  def compiles: . as $r | try ("" | test($r; "i") | true) catch false;
  to_entries[]
  | .key as $i | .value as $v
  | ([$v | keys[] | select(IN($known[]) | not) | "\($i): unknown key \(.)"]
    + (if ($v.sources | type) == "array" and ($v.sources | length) > 0 then [] else ["\($i): sources must be a non-empty list"] end)
    + (if ($v.min_date // "2000-01-01" | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) then [] else ["\($i): min_date must be YYYY-MM-DD"] end)
    + ([($v.require_title // []) + ($v.title // []) + ($v.body // []) + ($v.title_exclude // []) + [$v.blog_host_pattern // empty]
        | .[] | select(compiles | not) | "\($i): regex does not compile: \(.)"])
    + (if (($v.tags // []) + ($v.title // []) + ($v.body // []) | length) > 0 then [] else ["\($i): needs at least one of tags, title, body"] end))[]
' "$tmp/filters.json" >"$tmp/config-errors.txt"; then
  echo "$news_dir/filters.yaml: invalid YAML structure" >&2
  exit 1
fi
errors=$(wc -l <"$tmp/config-errors.txt")
sed "s#^#$news_dir/filters.yaml: #" "$tmp/config-errors.txt" >&2

while IFS= read -r inbox; do
  file="$news_dir/$inbox.md"
  if [[ ! -f "$file" ]]; then
    echo "missing inbox file: $file" >&2
    errors=$((errors + 1))
    continue
  fi
  header="$(awk '/^\| Date \|/{print NR; exit}' "$file")"
  if [[ -z "$header" ]]; then
    echo "$file: missing table header '| Date | ...'" >&2
    errors=$((errors + 1))
    continue
  fi
  if ! jq -Rs --arg file "$file" --arg hdr "$(sed -n "${header}p" "$file")" '
    def norm_url:
      gsub(" "; "%20")
      | sub("^http://"; "https://")
      | sub("^https://blog\\.github\\.com/changelog/"; "https://github.blog/changelog/")
      | sub("/+$"; "");
    def split_cols:
      gsub("\\\\\\|"; "\u0001")
      | sub("^\\|"; "") | sub("\\|$"; "")
      | split("|")
      | map(gsub("\u0001"; "\\|") | gsub("^ +| +$"; ""));
    def urls: [scan("\\]\\((https?://[^)\\s]+)\\)") | .[0]];

    ($hdr | split_cols) as $h
    | ($h[1] == "Source") as $by_source
    | (if $by_source then 3 else 2 end) as $status_col
    | (if $by_source then 4 else 3 end) as $link_col
    | if ($h | length) != 6 then
        "\($file): header has \($h | length) columns (expected 6)" | halt_error(1)
      else . end
    | split("\n") | map(select(. != "")) | to_entries
    | map(
        (.key + 1) as $n | .value as $line
        | if ($line | startswith("|") | not) then {err: "\($file): row \($n) does not start with |"}
          else
            ($line | split_cols) as $c
            | if ($c | length) != 6 then {err: "\($file): row \($n) has \($c | length) columns (expected 6)"}
              elif ($c[0] | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$") | not) then {err: "\($file): row \($n) has invalid date: \($c[0])"}
              elif ($c[$status_col] | IN("🆕", "👀", "⬜", "✅", "➖") | not) then {err: "\($file): row \($n) has invalid status: \($c[$status_col])"}
              elif ($c[$link_col] | urls | length) == 0 then {err: "\($file): row \($n) has no link"}
              else {url: ($c[$link_col] | urls | first | norm_url)}
              end
          end
      )
    | ([.[] | .err // empty]
       + ([.[] | .url // empty] | group_by(.) | map(select(length > 1) | "\($file): duplicate URL: \(.[0]) (\(length)x)")))
    | if length > 0 then (join("\n") | halt_error(1)) else empty end
  ' < <(tail -n "+$((header + 2))" "$file"); then
    echo >&2
    errors=$((errors + 1))
  fi
done < <(jq -r 'keys_unsorted[]' "$tmp/filters.json")

if [[ "$errors" -gt 0 ]]; then
  exit 1
fi
echo "inbox check passed: $news_dir"
