#!/usr/bin/env bash
# post-status.sh <phase>: posts the factory's commit statuses on a Copilot
# PR's head commit while its checks run, so the PR page shows each row as
# pending from the start instead of waiting for a status that isn't there
# yet. statuses.jq has the words; copilot-report.sh posts the final ones.
#   started   both rows pending, as soon as find knows the PR and its head
#   verified  verify's result, and review pending (its job starts now) or
#             failed (it won't run, because verify didn't pass)
# Runs no PR code or model. verified reads verify's verdict.json, whose pass,
# checks and reasons only verify.sh writes, and drops its output, which holds
# PR-controlled text.
#
# Env: GH_TOKEN, REPO, HEAD_SHA, RUN_URL; for verified also VERDICT (missing
# when verify didn't finish) and VERIFY_RESULT (the verify job's result).
set -euo pipefail

lib=$(dirname "$0")

# post <context> <state> <description>
post() {
  jq -n -L "$lib" --arg c "$1" --arg s "$2" --arg d "$3" --arg url "$RUN_URL" \
    'include "statuses"; {state: $s, description: $d} | status_body($c; $url)' \
    | gh api -X POST "repos/${REPO}/statuses/${HEAD_SHA}" --input - --jq '"status: \(.context) \(.state): \(.description)"'
}

case ${1:-} in
  started)
    post "factory / verify" pending "running: changed files, build, tests, lint and generated code"
    post "factory / review" pending "waiting for verify"
    ;;
  verified)
    verdict=null
    if [ -f "${VERDICT:-}" ]; then verdict=$(jq -c 'del(.output)' "$VERDICT" 2> /dev/null || echo null); fi
    v=$(jq -nc -L "$lib" --argjson v "$verdict" --arg job "${VERIFY_RESULT:-unknown}" 'include "statuses"; $v | verify_status($job)')
    post "factory / verify" "$(jq -r .state <<< "$v")" "$(jq -r .description <<< "$v")"
    if [ "$(jq -r .state <<< "$v")" = success ]; then
      post "factory / review" pending "running in a VM; findings will go on the PR as a review"
    else
      post "factory / review" failure "skipped: $(jq -r .short <<< "$v")"
    fi
    ;;
  *)
    echo "usage: post-status.sh started|verified" >&2
    exit 2
    ;;
esac
