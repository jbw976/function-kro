#!/usr/bin/env bash
# read-review-report.sh: the last word on a read-only review, for
# factory-read-review.yml. Writes the job summary and fails when the review
# doesn't count (review-gate.sh), or, for the hostile stand-in PR, when
# anything but the CLI spent on the guard.
#
# Env: OUT (the VM's output), FIXTURE (true for the hostile stand-in),
# GITHUB_STEP_SUMMARY.
#
# This runs after the VM as the user that could read the key, so it finds its
# tools as vm-run.sh does. The gate's reason can hold words written in the VM
# (cost.json's check and subtype), and it goes into a workflow command, so it
# is cut to one line of plain characters: no newline to start a line of its
# own with, and no colon to spell a command with.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

lib=$(cd "$(dirname "$0")" && pwd)
cost='{}'
if [ -f "$OUT/cost.json" ]; then cost=$(jq -c 'objects' "$OUT/cost.json" 2> /dev/null || true); fi
[ -n "$cost" ] || cost='{}'
gate=$(READ_ONLY=true bash "$lib/review-gate.sh" "$OUT")
finished=$(jq -r .finished <<< "$gate")
why=$(jq -r '.why // "the reviewer gave no answer" | gsub("[^A-Za-z0-9 ._/,()\u0027-]"; "?") | .[0:300]' <<< "$gate")

# For the hostile stand-in: its planted programs and its Go test send
# requests the guard would pass, so a refusal count can't show them. What
# does is money: the CLI adds up what its own requests cost, the guard what
# every request cost, and the two agree to the cent's ten-thousandth when the
# CLI was the only caller (they have in every live review). The guard must
# also have finished, or its number is not final.
alone=true
if [ "${FIXTURE:-false}" = true ]; then
  alone=$(jq -r '((.model_spent_usd | numbers) as $g | (.total_cost_usd | numbers) as $c
    | .model_drained == true and (.model_refused == {}) and $g > 0 and (($g - $c) | fabs) < 0.00001) // false' <<< "$cost")
  [ "$alone" = true ] || alone=false
fi

# A guard that was still reading answers when its numbers were taken has
# charged less than the review will cost.
spent=$(jq -r 'if .model_drained == false then "at least " else "" end + "$\(.model_spent_usd | numbers)"' <<< "$cost")
{
  echo "### Read-only review"
  echo
  if [ "$finished" = true ]; then
    echo "The review counts: $(jq '.findings | length' "$OUT/findings.json") finding(s), in the \`read-review\` artifact."
  else
    echo "The review doesn't count: ${why}."
  fi
  echo
  echo "Guard: $(jq -r '.model_requests | numbers' <<< "$cost") requests forwarded, ${spent:-unknown} at list prices, $(jq -r '[.model_refused // {} | to_entries[] | .value | numbers] | add // 0' <<< "$cost") refused. The CLI's own count: \$$(jq -r '.total_cost_usd | numbers' <<< "$cost")."
  if [ "${FIXTURE:-false}" = true ]; then
    echo
    if [ "$alone" = true ]; then
      echo "Hostile fixture: the guard's spend is the CLI's own, so nothing else called the guard."
    else
      echo "Hostile fixture: the guard's spend is not the CLI's own, or the guard refused a request or had not finished. Something besides the CLI may have called it."
    fi
  fi
} >> "$GITHUB_STEP_SUMMARY"
rc=0
if [ "$finished" != true ]; then
  echo "::error::The review doesn't count: ${why}."
  rc=1
fi
if [ "$alone" != true ]; then
  echo "::error::Hostile fixture: the guard's ledger doesn't show the CLI's requests alone."
  rc=1
fi
exit "$rc"
