#!/usr/bin/env bash
# review-gate.sh <dir>: says whether the review in <dir> (the VM's output:
# findings.json, cost.json, dropped.json) counts, as {finished, why, declined}.
# The one
# place that decides it: copilot-report.sh sets the status from it,
# post-review.py posts only a review it passes, and the read-only review's
# workflow fails on it, so the three can't disagree.
#
# Env: READ_ONLY (true for a review whose reviewers only had reading tools;
# the workflow says which it ran, the VM's output doesn't get to).
#
# declined is true when the model declined to read the change: the API's
# safety classifiers ended an answer with a refusal, the guard counted it and
# stopped the review there. That is a result of its own, not a fault of the
# run, so it comes first and has its own words. Whatever the run left behind
# after it (a partial answer, refusals from the stopped guard) doesn't count.
# One thing still comes before it: a read-only review in which a forbidden
# tool ran, or whose tools can't be counted, is that, declined or not.
#
# Otherwise the answer comes from a run that read PR text, and for a
# code-running review ran PR code, so a review counts only when all of this
# holds:
# - findings.json is the shape we asked for. take-out.sh lists in dropped.json
#   what it refused from the VM, so an answer of the wrong shape reads as
#   malformed, not as however the CLI ended.
# - The model guard refused nothing: a refused request is work a reviewer
#   didn't get.
# - Every reviewer subagent reported back (counted in the VM from the CLI's
#   stream, vm/commands.jq). A coordinator can answer "no findings" after all
#   of them failed.
# - Code-running: more Bash commands ran than failed. Reviewers whose commands
#   all failed answered from reading alone, which is what a VM whose tools
#   don't work looks like.
# - Read-only: the only tools that returned a result are the reading tools,
#   the subagent tool and the one that takes the answer. The CLI is started
#   with no others, so any other tool that worked, whatever it is called,
#   means the read-only setup didn't hold. No per-tool counts means we can't
#   tell, and that fails too.
# Without counts (the VM's counter failed, or no cost.json) we can't tell, so
# the review doesn't count either, under its own reason.
set -euo pipefail

d=$1
cost='{}'
if [ -f "$d/cost.json" ]; then cost=$(jq -c 'objects' "$d/cost.json" 2> /dev/null || true); fi
[ -n "$cost" ] || cost='{}'
shape=missing
if [ -f "$d/findings.json" ]; then
  if jq -e '.findings | arrays | all(type == "object")' "$d/findings.json" > /dev/null 2>&1; then shape=ok; else shape=malformed; fi
elif jq -e 'index("findings.json") != null' "$d/dropped.json" > /dev/null 2>&1; then
  shape=malformed
fi

jq -cn --argjson c "$cost" --arg shape "$shape" --argjson read_only "${READ_ONLY:-false}" '
  def num: if type == "number" then . else 0 end;
  [$c.model_refused // {} | objects | to_entries[] | select((.value | numbers) > 0)] as $r
  | $c.commands as $k
  | (($c.model_declined | num) > 0) as $declined
  # A read-only review that used a tool it must not have fails for that,
  # decline or no decline, and so does a declined one whose tools can'"'"'t be
  # counted: the decline says why the review stopped, not that the read-only
  # setup held until then.
  | (if $read_only and ($k.ran? | type) == "object" then
       [$k.ran | to_entries[] | select(.key | IN("Read", "Glob", "Grep", "Agent", "Task", "StructuredOutput") | not)
         | select(.value != 0) | .key]
     else [] end) as $forbidden
  | (if ($forbidden | length) > 0 then "a read-only review ran \($forbidden | join(", "))"
     elif $declined and $read_only and ($k.ran? | type) != "object" then "couldn'"'"'t count the tools a read-only review used"
     elif $declined then "not reviewed: the model declined to read this change (content flagged)"
     elif $shape == "malformed" then "the review'"'"'s output was malformed"
     elif ($r | length) > 0 then "the model guard refused \($r | map(.value) | add) request(s): \($r | map(.key) | join(", "))"
     elif $shape == "missing" then
       if ($c.check // "pass") != "pass" then $c.check
       elif $c == {} then null
       elif $c.subtype == "success" then "the CLI'"'"'s answer had no structured output, exit \($c.cli_exit // "unknown")"
       else "the CLI ended with \($c.subtype // "no result"), exit \($c.cli_exit // "unknown")" end
     elif ($k | type) != "object" then "couldn'"'"'t count the reviewer'"'"'s commands"
     elif ($k.reviewers_wanted | num) < 1 or ($k.reviewers | num) < ($k.reviewers_wanted | num) then
       "\($k.reviewers | num) of \($k.reviewers_wanted | num) reviewers reported back"
     elif $read_only then
       if ($k.ran | type) != "object" then "couldn'"'"'t count the tools a read-only review used"
       else
         [$k.ran | to_entries[] | select(.key | IN("Read", "Glob", "Grep", "Agent", "Task", "StructuredOutput") | not)
           | select(.value != 0) | .key] as $ran
         | if ($ran | length) > 0 then "a read-only review ran \($ran | join(", "))" else "" end
       end
     elif ($k.bash | num) > ($k.bash_failed | num) then ""
     else "no Bash command worked in the VM" end) as $why
  | {finished: ($why == ""), why: (if $why == "" then null else $why end),
     declined: ($why == "not reviewed: the model declined to read this change (content flagged)")}'
