#!/usr/bin/env bash
# copilot-report.sh: posts the verdict as the commit status "Copilot checks"
# on the Copilot PR's head commit, which the factory branch's ruleset
# requires, and verify's checks, the review's findings and a ledger as the
# check run "Copilot ledger". Runs no PR code.
#
# The required result is a commit status because a check run made with the
# workflow token lands in whichever Actions check suite is on the commit
# (CI's, which waits for approval), and required checks only read the
# latest suite per workflow, so it can show as Expected even when it passed.
#
# Env: GH_TOKEN, REPO, PR, ISSUE, HEAD_SHA, HEAD_REF, VERDICT (verdict.json,
# missing when verify didn't finish), REVIEW (the review's output dir, missing
# when it didn't run), RUN_URL, OUT.
set -euo pipefail

mkdir -p "$OUT"
cd "$OUT"

# The Copilot sessions that worked on this branch, from their Actions runs.
# The per-call token counts are only in the run logs.
gh api "repos/${REPO}/actions/runs?branch=${HEAD_REF}&per_page=50" \
  --jq '[.workflow_runs[] | select((.path | startswith("dynamic/copilot-swe-agent/")) and .status == "completed")]' > sessions.json
: > usage.txt
for id in $(jq -r '.[].id' sessions.json); do
  gh api "repos/${REPO}/actions/runs/${id}/logs" > "run-${id}.zip"
  # The zip has each job's whole log at the top and the same lines again per
  # step in subdirectories, so only the top level counts.
  unzip -p "run-${id}.zip" -x '*/*' | grep -oE 'assistant\.usage: model=[^ ]+ input=[0-9]+ output=[0-9]+' >> usage.txt || true
done
jq -R 'capture("model=(?<m>[^ ]+) input=(?<i>[0-9]+) output=(?<o>[0-9]+)") | {m, i: (.i | tonumber), o: (.o | tonumber)}' usage.txt \
  | jq -s --slurpfile s sessions.json '{
      sessions: ($s[0] | length),
      minutes: ([$s[0][] | ((.updated_at | fromdate) - (.run_started_at | fromdate))] | add // 0 | . / 60 | . * 10 | round / 10),
      model_calls: (group_by(.m) | map({(.[0].m): length}) | add // {}),
      input_tokens: (map(.i) | add // 0),
      output_tokens: (map(.o) | add // 0)}' > copilot.json

# Credits are only in the agent tasks API, which takes a user token.
credits=$(gh api "agents/repos/${REPO}/tasks" 2>&1 \
  | jq -c --arg b "$HEAD_REF" '[.tasks[].sessions[] | select(.head_ref == $b) | .usage.amount] | add' 2>/dev/null) \
  || credits='"not readable with the workflow token"'
jq --argjson c "${credits:-null}" '.credits_amount = $c' copilot.json > copilot.tmp && mv copilot.tmp copilot.json

verdict='{"pass": false, "reasons": ["verify didn'"'"'t finish"], "checks": {}}'
[ -f "${VERDICT:-}" ] && verdict=$(jq -c 'del(.output)' "$VERDICT")
review='null'
findings='[]'
if [ -f "${REVIEW:-}/result.json" ]; then
  review=$(jq -c '{finished, model, num_turns, total_cost_usd, duration_ms}' "$REVIEW/result.json")
  [ -f "$REVIEW/findings.json" ] && findings=$(jq -c .findings "$REVIEW/findings.json")
fi

jq -n --arg pr "$PR" --arg issue "$ISSUE" --arg sha "$HEAD_SHA" --arg run "$RUN_URL" \
  --slurpfile copilot copilot.json --argjson verify "$verdict" --argjson review "$review" --argjson findings "$findings" '
  {pr: ($pr | tonumber), issue: ($issue | tonumber), head_sha: $sha, run: $run, copilot: $copilot[0],
   verify: {pass: $verify.pass, checks: $verify.checks, reasons: $verify.reasons},
   review: $review, blocking: ([$findings[] | select(.severity == "blocking")] | length)}' > ledger.json

# Passes only when verify passed and a finished review found nothing blocking.
conclusion=$(jq -r 'if .verify.pass and (.review.finished // false) and .blocking == 0 then "success" else "failure" end' ledger.json)
jq -n --arg sha "$HEAD_SHA" --arg c "$conclusion" --slurpfile l ledger.json --argjson f "$findings" '
  $l[0] as $l |
  {name: "Copilot ledger", head_sha: $sha, status: "completed", conclusion: $c, details_url: $l.run,
   output: {
     title: ("verify \(if $l.verify.pass then "passed" else "failed" end), " + (if $l.review == null then "no review"
       elif $l.review.finished then "\($l.blocking) blocking finding(s)" else "the review didn'"'"'t finish" end)),
     summary: ([
       "**verify:** " + ([$l.verify.checks | to_entries[] | "\(.key) \(.value)"] | join(", ")),
       ($l.verify.reasons[] | "- not done: \(.)"),
       "",
       "**review:** " + (if $l.review == null then "didn'"'"'t run" else "finished=\($l.review.finished)" end),
       ($f[] | "- \(.severity) `\(.file):\(.line)`: \(.question)")
     ] | join("\n")),
     text: ("Ledger:\n\n```json\n" + ($l | tostring) + "\n```")}}' > check-run.json
jq --arg c "$conclusion" --arg url "$RUN_URL" '{state: $c, context: "Copilot checks", target_url: $url,
  description: .output.title[0:140]}' check-run.json > status.json
gh api -X POST "repos/${REPO}/statuses/${HEAD_SHA}" --input status.json --jq '"status: \(.context) \(.state)"'
gh api -X POST "repos/${REPO}/check-runs" --input check-run.json --jq '"check run: \(.html_url)"'

# The ledger has model names from Copilot's log, so it prints with workflow
# commands off.
stop_token=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
echo "::stop-commands::${stop_token}"
jq . ledger.json
echo "::${stop_token}::"
