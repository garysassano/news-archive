# Inboxes

Repositories that track announcements from this archive keep their filters and inbox tables, and this directory holds the code that fills them: `update.sh` adds matching posts, `check.sh` validates the tables, `track.sh` syncs the optional rolling triage issue, and the reusable workflow [`.github/workflows/inbox.yml`](../.github/workflows/inbox.yml) runs them daily and commits any table changes.

## Using it

A consumer keeps `<news-dir>/filters.yaml` and one `<news-dir>/<inbox>.md` per filter, then calls the workflow:

```yaml
name: News

on:
  schedule:
    - cron: "33 5 * * *"
  workflow_dispatch:

concurrency:
  group: news

permissions:
  contents: read

jobs:
  inbox:
    name: Inbox
    uses: garysassano/news-archive/.github/workflows/inbox.yml@<commit SHA> # main
    permissions:
      contents: write
      issues: write
    with:
      news-dir: news
      tracking-issue: "AWS announcements triage" # optional rolling triage issue, labelled tracking
```

Pin the call to a full commit SHA: `gh actions-lock` does not lock reusable workflow calls, and `mise run lint:workflows` rejects an unpinned one. The job needs `issues: write` even without a tracking issue, because GitHub checks a reusable workflow's permissions before it skips any step. The workflow runs the scripts from that commit and always reads the data from `main`, so move the pin only to pick up script changes. Schedule it after the daily collection at 04:23 UTC.

Locally, from the consumer's root with this repository checked out next to it:

```sh
../news-archive/inbox/update.sh --news-dir news              # all inboxes
../news-archive/inbox/update.sh --news-dir news --explain otel-adot  # list matches, change nothing
../news-archive/inbox/check.sh --news-dir news
```

## Filters

Each top-level key of `filters.yaml` is an inbox, written to `<inbox>.md` next to it.

| Key                 | Required | Meaning                                                                                                   |
| ------------------- | -------- | --------------------------------------------------------------------------------------------------------- |
| `sources`           | yes      | Directories under `data/` to read.                                                                        |
| `min_date`          | no       | Ignore posts before this `YYYY-MM-DD` date.                                                               |
| `require_tags`      | no       | Gate: when this or `require_title` is set, a post must have one of these tags or match `require_title`.   |
| `require_title`     | no       | Gate: title patterns, as above. Use the pair to restrict a broad topic to one service.                    |
| `tags`              | one of   | A post matches when it has one of these tags,                                                             |
| `title`             | these    | or its title matches one of these patterns,                                                               |
| `body`              | three    | or its text matches one of these patterns.                                                                |
| `title_exclude`     | no       | Drop posts whose title matches one of these patterns.                                                     |
| `docs_dir`          | no       | Markdown under this path (from the repository root) that cites a post's URL marks the post ✅ when added. |
| `link_label`        | no       | Text of the post link: defaults to `News`, or `Source` in the source layout.                              |
| `blog_host_pattern` | no       | Fills the Blog column with the post's first link that matches, in the item layout.                        |

Patterns are case-insensitive Oniguruma regexes, as jq compiles them.

## Tables

The header row picks the layout, and every table has six columns, newest row first:

- Item layout: `| Date | Item | Status | <link> | <blog> | Notes |`, for one source with blog links (AWS, Cloudflare, GitHub).
- Source layout: `| Date | Source | Title | Status | <link> | Notes |`, for inboxes that mix sources.

Statuses: `🆕` untriaged, `👀` watching, `⬜` relevant and still to document, `✅` documented, `➖` not relevant. New posts arrive as `🆕`, or as `✅` with a note naming the citing files when `docs_dir` already cites them. Existing rows are never rewritten, except that an empty Blog cell is filled when the archive later has a blog link.

When `tracking-issue` is set, `track.sh` recalculates table counts on every successful run, splits untriaged (`🆕`) rows by publication date into the most recent 30 UTC calendar days (including today) versus older backlog alongside total, watching (`👀`) and to-document (`⬜`) counts, edits the existing issue only when its body changes, and posts a comment only when new `🆕` rows were added.

`test.sh` runs `update.sh`, `check.sh` and `track.sh` against the fixture and a fake `gh` CLI and is part of CI.
