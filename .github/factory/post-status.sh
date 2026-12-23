#!/usr/bin/env bash
# post-status.sh <phase>: posts the factory's commit statuses on a Copilot
# PR's head commit while its checks run, so the PR page shows each row as
# pending from the start instead of waiting for a status that isn't there
# yet. statuses.jq has the words; copilot-report.sh posts the final ones.
#   started   both rows pending, as soon as find knows the PR and its head
#   verified  verify's result, and review pending (its job starts now, since
#             verify's job succeeded) or failed (it won't run)
# Runs no PR code or model. verified reads verify's verdict.json and drops
# its output, which holds PR-controlled text. The reasons it keeps are
# verify.sh's, but some name changed paths or test names from the diff;
# verify.sh limits those to characters that can't form a workflow command,
# and they only ever go into a status description as a jq string.
#
# Each row links the page of the job that holds its reason: its own, except
# that a review skipped because of verify links verify's (job-urls.sh has the
# pages). A job that isn't listed yet gives the run instead.
#
# Env: GH_TOKEN, REPO, HEAD_SHA, RUN_ID, RUN_URL; for started also TYPE (the
# issue's type label); for verified also VERDICT (missing when verify didn't
# finish) and VERIFY_RESULT (the verify job's result).
set -euo pipefail

lib=$(dirname "$0")
body=$(mktemp)
failed=0

# urls: each row's Details link.
urls=$(bash "$lib/job-urls.sh") || urls='{}'

# post <row> <state> <description> [job]: posts `factory / <row>`, linking
# the page of <job> (the row's own by default), three tries, so a passing
# GitHub error doesn't leave a row as it was. A row that still fails doesn't
# stop the next one; the script fails at the end instead.
post() {
  local i url
  url=$(jq -r --arg r "${4:-$1}" '.[$r] // empty' <<< "$urls" 2> /dev/null) || url=""
  [ -n "$url" ] || url=$RUN_URL
  jq -n -L "$lib" --arg c "factory / $1" --arg s "$2" --arg d "$3" --arg url "$url" \
    'include "statuses"; {state: $s, description: $d} | status_body($c; $url)' > "$body"
  for i in 1 2 3; do
    gh api -X POST "repos/${REPO}/statuses/${HEAD_SHA}" --input "$body" \
      --jq '"status: \(.context) \(.state): \(.description)"' && return 0
    [ "$i" = 3 ] || sleep 5
  done
  echo "::warning::Couldn't post the factory / $1 status."
  failed=1
}

case ${1:-} in
  started)
    checks="changed files, build, lint, go mod tidy, generated code and tests"
    [ "${TYPE:-}" != type:bugfix ] || checks="changed files, build, lint, go mod tidy, generated code, tests, and the new tests failing without the fix and passing with it"
    post verify pending "running: ${checks}"
    post review pending "waiting for verify"
    ;;
  verified)
    verdict=null
    if [ -f "${VERDICT:-}" ]; then verdict=$(jq -c 'del(.output)' "$VERDICT" 2> /dev/null || echo null); fi
    v=$(jq -nc -L "$lib" --argjson v "$verdict" --arg job "${VERIFY_RESULT:-unknown}" 'include "statuses"; $v | verify_status($job)')
    post verify "$(jq -r .state <<< "$v")" "$(jq -r .description <<< "$v")"
    if [ "${VERIFY_RESULT:-}" = success ]; then
      post review pending "running in a VM; findings will go on the PR as a review"
    else
      post review failure "skipped: $(jq -r .short <<< "$v")" verify
    fi
    ;;
  *)
    echo "usage: post-status.sh started|verified" >&2
    exit 2
    ;;
esac
rm -f "$body"
exit "$failed"
