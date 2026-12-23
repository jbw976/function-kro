#!/usr/bin/env bash
# copilot-report.sh: posts the final commit statuses `factory / verify` and
# `factory / review` on the Copilot PR's head commit, which the factory
# branch's ruleset requires (statuses.jq has their words), and verify's
# checks, the review's findings and a ledger as the check run
# `factory / ledger`. Runs no PR code. post-review.py posts the findings on
# the PR itself.
#
# The required results are commit statuses because a check run made with the
# workflow token lands in whichever Actions check suite is on the commit
# (CI's, which waits for approval), and required checks only read the
# latest suite per workflow, so it can show as Expected even when it passed.
#
# Env: GH_TOKEN, REPO, PR, ISSUE, HEAD_SHA, HEAD_REF, VERDICT (verdict.json,
# missing when verify didn't finish), VERIFY_RESULT (the verify job's
# result), REVIEW (the review's output dir, missing when it didn't run;
# findings.json only when the reviewer gave its answer), REVIEW_RESULT (the
# review job's result), POSTED (what post-review.py did, missing when it
# didn't run or failed), RUN_CANCELLED (true when the run was cancelled),
# RUN_ID, RUN_URL, OUT.
set -euo pipefail

lib=$(cd "$(dirname "$0")" && pwd)
model=$(jq -r .model "$lib/reviewer/model.json")
mkdir -p "$OUT"
cd "$OUT"

# raw is verify's own verdict, null when there is none or it isn't JSON, so
# a broken file still gets both statuses posted.
raw=null
if [ -f "${VERDICT:-}" ]; then raw=$(jq -c 'del(.output)' "$VERDICT" 2> /dev/null || echo null); fi
verdict='{"pass": false, "reasons": ["verify didn'"'"'t finish"], "checks": {}}'
[ "$raw" = null ] || verdict=$raw
review='null'
findings='[]'
if [ -f "${REVIEW:-}/meta.json" ]; then
  # The answer comes from a run that read PR code, so a findings.json that
  # isn't the shape we asked for counts as a review that didn't finish. So
  # does one whose reviewers ran no Bash command that worked (counted in the
  # VM from the CLI's stream): they answered from reading alone, which is
  # what a VM whose commands all fail looks like. Without counts (the VM's
  # counter failed, or no cost.json) we can't tell, so the review doesn't
  # count either, under its own reason. Nor does one where the model guard
  # refused a request: that's work a reviewer didn't get. post-review.py
  # applies the same rules.
  finished=false
  why=null
  cost='{}'
  [ -f "$REVIEW/cost.json" ] && cost=$(jq -c . "$REVIEW/cost.json" 2> /dev/null || echo '{}')
  refusals=$(jq -c '[(.model_refused // {}) | objects | to_entries[] | select((.value | numbers) > 0)]
    | if length > 0 then "the model guard refused \(map(.value) | add) request(s): \(map(.key) | join(", "))" else null end' <<< "$cost")
  # take-out.sh lists in dropped.json what it refused from the VM, so an
  # answer of the wrong shape reads as malformed, not as however the CLI ended.
  if { [ -f "$REVIEW/findings.json" ] && ! jq -e '.findings | arrays | all(type == "object")' "$REVIEW/findings.json" > /dev/null 2>&1; } \
    || { [ ! -f "$REVIEW/findings.json" ] && jq -e 'index("findings.json") != null' "$REVIEW/dropped.json" > /dev/null 2>&1; }; then
    why='"the review'"'"'s output was malformed"'
  elif [ -f "$REVIEW/findings.json" ]; then
    f=$(jq -c '.findings' "$REVIEW/findings.json")
    if [ "$refusals" != null ]; then
      why=$refusals
    elif jq -e '((.commands.bash // 0) | numbers) as $b | ((.commands.bash_failed // 0) | numbers) as $f | $b > $f' <<< "$cost" > /dev/null; then
      finished=true
      findings=$f
    elif jq -e '(.commands | type) != "object"' <<< "$cost" > /dev/null; then
      why='"couldn'"'"'t count the reviewer'"'"'s commands"'
    else
      why='"no Bash command worked in the VM"'
    fi
  elif [ "$(jq -r '.check // "pass"' <<< "$cost")" != pass ]; then
    why=$(jq -c .check <<< "$cost")
  elif [ "$cost" != '{}' ]; then
    why=$(jq -c '"the CLI ended with \(.subtype // "no result"), exit \(.cli_exit // "unknown")"' <<< "$cost")
  fi
  # on_pr: the review is on the PR, posted now or already there for this
  # head from an identical run.
  on_pr=false
  [ -f "${POSTED:-}" ] && on_pr=$(jq -r '.on_pr == true' "$POSTED" 2> /dev/null || echo false)
  review=$(jq -cn --argjson finished "$finished" --argjson why "$why" --argjson c "$cost" --argjson on_pr "$on_pr" \
    --arg model "$model" --arg job "${REVIEW_RESULT:-unknown}" \
    '{job: $job, finished: $finished, why: $why, on_pr: $on_pr, model: $model}
     + ($c | {conclusion, num_turns, total_cost_usd, duration_ms, model_requests, model_count_tokens, model_spent_usd, model_refused, check, commands})')
fi
jq -n --arg pr "$PR" --arg issue "$ISSUE" --arg sha "$HEAD_SHA" --arg run "$RUN_URL" \
  --argjson verify "$verdict" --argjson review "$review" --argjson findings "$findings" '
  {pr: ($pr | tonumber), issue: ($issue | tonumber), head_sha: $sha, run: $run,
   verify: {pass: $verify.pass, checks: $verify.checks, reasons: $verify.reasons},
   review: $review, blocking: ([$findings[] | objects | select(.severity == "blocking")] | length)}' > result.json

# The statuses go first and need nothing but our own results, so a GitHub
# API hiccup while reading Copilot's logs below can't leave the PR without
# them. review passes only when verify passed and the review job succeeded
# with a finished review that is on the PR and found nothing blocking. A VM
# whose tools don't work skips the review (run-job's tool check), so it never
# finishes. And a green review must never stand beside a PR with no review on
# it. verify's is posted again even though post-status.sh posted it, so a
# failed post there can't leave that row pending.
jq -nc -L "$lib" --argjson v "$raw" --arg job "${VERIFY_RESULT:-unknown}" \
  'include "statuses"; $v | verify_status($job)' > verify-status.json
jq -c -L "$lib" --slurpfile v verify-status.json --arg job "${REVIEW_RESULT:-unknown}" \
  --arg vjob "${VERIFY_RESULT:-unknown}" --argjson cancelled "${RUN_CANCELLED:-false}" \
  'include "statuses"; review_status({job: $job, verify_job: $vjob, verify_short: $v[0].short, cancelled: $cancelled})' \
  result.json > review-status.json
rows="verify review"
# verify's job succeeded but this job couldn't read its verdict (the download
# failed): the verified job already posted verify's row from the verdict, so
# we leave it, rather than turn a correct green red. The review's row gets its
# real result, with a note.
if [ "$raw" = null ] && [ "${VERIFY_RESULT:-}" = success ]; then
  rows=review
  # What verify's row says we read from the head instead of assuming it's
  # green: verified posts it red when it couldn't read the verdict either,
  # and a row its post never reached stays pending until settle turns it red.
  # Only a green row counts as green, for the ledger and for ready.sh; a row
  # we can't read counts as not green.
  unread="report couldn't read verify's verdict"
  vrow=null
  for i in 1 2 3; do
    vrow=$(timeout 15 gh api "repos/${REPO}/commits/${HEAD_SHA}/statuses?per_page=100" 2> /dev/null \
      | jq -c '[.[] | select(.context == "factory / verify")] | max_by(.id) // {state: "none"}' 2> /dev/null) && break
    vrow=null
    [ "$i" = 3 ] || sleep 5
  done
  jq -c --arg unread "$unread" '
    (if . == null then "reading its row failed too"
     elif .state == "none" then "it has no row"
     else "its row is \(.state): \(.description)" end) as $row
    | {state: (if .state? == "success" then "success" else "failure" end), short: "", link: "verify",
       description: (if .state? == "success" then .description else "\($unread); \($row)" end),
       unread: "\($unread); \($row)", target_url: .target_url?}' <<< "$vrow" > verify-status.json
  jq -c --slurpfile v verify-status.json \
    '.verify = {pass: ($v[0].state == "success"), checks: {}, reasons: [], unread: $v[0].unread}' \
    result.json > result.tmp && mv result.tmp result.json
  # The green row as it stands on the head, for ready.sh's comment.
  if jq -e '.state == "success"' verify-status.json > /dev/null; then
    jq -c '{state, context: "factory / verify", target_url, description}' verify-status.json > status-verify.json
  fi
  jq -c --arg unread "$unread" '(.description + " (\($unread))") as $d
    | if ($d | length) <= 140 then .description = $d else . end' review-status.json > review-status.tmp
  mv review-status.tmp review-status.json
fi
# Each post gets three tries, and a row that still fails doesn't stop the
# other or the ledger; the script fails at the end, and the workflow's settle
# job then turns a row this run left pending red.
# Each row links the page of the job that holds its reason (its own unless
# statuses.jq names another as `link`; job-urls.sh has the pages), or the run.
# status-<row>.json is there only once the row is on the head: ready.sh takes
# those files as the rows, and it runs even when this script fails.
post_failed=0
urls=$(bash "$lib/job-urls.sh") || urls='{}'
for row in $rows; do
  url=$(jq -r --arg r "$(jq -r --arg r "$row" '.link // $r' "${row}-status.json")" '.[$r] // empty' <<< "$urls" 2> /dev/null) || url=""
  [ -n "$url" ] || url=$RUN_URL
  jq -L "$lib" --arg c "factory / ${row}" --arg url "$url" 'include "statuses"; status_body($c; $url)' \
    "${row}-status.json" > "status-${row}.tmp"
  for i in 1 2 3; do
    if gh api -X POST "repos/${REPO}/statuses/${HEAD_SHA}" --input "status-${row}.tmp" \
      --jq '"status: \(.context) \(.state): \(.description)"'; then
      mv "status-${row}.tmp" "status-${row}.json"
      continue 2
    fi
    [ "$i" = 3 ] || sleep 5
  done
  echo "::warning::Couldn't post the factory / ${row} status."
  post_failed=1
done
conclusion=$(jq -rn --slurpfile v verify-status.json --slurpfile r review-status.json \
  'if $v[0].state == "success" and $r[0].state == "success" then "success" else "failure" end')
title=$(jq -rn --slurpfile v verify-status.json --slurpfile r review-status.json \
  '"verify: \($v[0].description) | review: \($r[0].description)"')

# copilot_usage: the Copilot sessions that worked on this branch, from their
# Actions runs. The per-call token counts are only in the run logs.
copilot_usage() {
  local id
  gh api "repos/${REPO}/actions/runs?branch=${HEAD_REF}&per_page=50" \
    --jq '[.workflow_runs[] | select((.path | startswith("dynamic/copilot-swe-agent/")) and .status == "completed")]' \
    > sessions.json || return 1
  : > usage.txt
  for id in $(jq -r '.[].id' sessions.json); do
    gh api "repos/${REPO}/actions/runs/${id}/logs" > "run-${id}.zip" || return 1
    # The zip has each job's whole log at the top and the same lines again
    # per step in subdirectories, so only the top level counts.
    unzip -p "run-${id}.zip" -x '*/*' | grep -oE 'assistant\.usage: model=[^ ]+ input=[0-9]+ output=[0-9]+' >> usage.txt || true
  done
  jq -R 'capture("model=(?<m>[^ ]+) input=(?<i>[0-9]+) output=(?<o>[0-9]+)") | {m, i: (.i | tonumber), o: (.o | tonumber)}' usage.txt \
    | jq -s --slurpfile s sessions.json '{
        sessions: ($s[0] | length),
        minutes: ([$s[0][] | ((.updated_at | fromdate) - (.run_started_at | fromdate))] | add // 0 | . / 60 | . * 10 | round / 10),
        model_calls: (group_by(.m) | map({(.[0].m): length}) | add // {}),
        input_tokens: (map(.i) | add // 0),
        output_tokens: (map(.o) | add // 0)}' > copilot.json || return 1
}
copilot_usage || echo '{"error": "reading the Copilot sessions or their logs failed"}' > copilot.json

# Credits are only in the agent tasks API, which takes a user token.
credits=$(gh api "agents/repos/${REPO}/tasks" 2>&1 \
  | jq -c --arg b "$HEAD_REF" '[.tasks[].sessions[] | select(.head_ref == $b) | .usage.amount] | add' 2>/dev/null) \
  || credits='"not readable with the workflow token"'
jq --argjson c "${credits:-null}" '.credits_amount = $c' copilot.json > copilot.tmp && mv copilot.tmp copilot.json
jq --slurpfile copilot copilot.json '.copilot = $copilot[0]' result.json > ledger.json

jq -n --arg sha "$HEAD_SHA" --arg c "$conclusion" --arg title "$title" --slurpfile l ledger.json --argjson f "$findings" '
  $l[0] as $l |
  {name: "factory / ledger", head_sha: $sha, status: "completed", conclusion: $c, details_url: $l.run,
   output: {
     title: $title,
     summary: ([
       "**verify:** " + (if $l.verify.unread then $l.verify.unread else ([$l.verify.checks | to_entries[] | "\(.key) \(.value)"] | join(", ")) end),
       ($l.verify.reasons[] | "- not done: \(.)"),
       "",
       "**review:** " + (if $l.review == null then "didn'"'"'t run" else "finished=\($l.review.finished), cost \(if $l.review.total_cost_usd == null then "unknown" else "$\($l.review.total_cost_usd)" end), model requests \($l.review.model_requests // "unknown") (guard counted \(if $l.review.model_spent_usd == null then "unknown" else "$\($l.review.model_spent_usd)" end)), tool check: \($l.review.check // "unknown")" end),
       ($f[] | "- \(.severity) `\(.path):\(.line)`: \(.body | tostring | .[0:200])")
     ] | join("\n")),
     text: ("Ledger:\n\n```json\n" + ($l | tostring) + "\n```")}}' > check-run.json
gh api -X POST "repos/${REPO}/check-runs" --input check-run.json --jq '"check run: \(.html_url)"'

# The ledger has model names from Copilot's log, so it prints with workflow
# commands off.
stop_token=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
echo "::stop-commands::${stop_token}"
jq . ledger.json
echo "::${stop_token}::"

# A status post that failed after its tries fails the job; settle then turns
# that row red if it is still pending, naming the failed report.
exit "$post_failed"
