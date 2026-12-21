#!/usr/bin/env bash
# job-urls.sh: prints {"verify": <url>, "review": <url>}, the page of each of
# those jobs in this run, so a status's Details link opens the job it's about
# instead of the run overview. A job the API doesn't list yet (it hasn't been
# queued), or any lookup failure, gives RUN_URL instead, so a lookup never
# blocks a status.
#
# Env: GH_TOKEN, REPO, RUN_ID, RUN_URL.
set -uo pipefail

jobs='{}'
if [ -n "${RUN_ID:-}" ]; then
  jobs=$(gh api "repos/${REPO}/actions/runs/${RUN_ID}/jobs?filter=latest&per_page=100" 2> /dev/null) || jobs='{}'
fi
jq -c --arg run "$RUN_URL" '
  def url($n): [(.jobs // [])[] | objects | select(.name == $n) | .html_url | strings | select(startswith("https://"))] | first // $run;
  {verify: url("verify"), review: url("review")}' <<< "$jobs" 2> /dev/null \
  || jq -nc --arg run "$RUN_URL" '{verify: $run, review: $run}'
