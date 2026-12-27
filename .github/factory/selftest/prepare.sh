#!/usr/bin/env bash
# prepare.sh: adds to the job.json vm-job.sh wrote what the self-test's
# probes in the VM need: the addresses they try to reach and the guard's
# caps, budget and output price (reviewer/model.json, which the guard reads).
# Everything else in the job directory is what prepare-review.sh and vm-job.sh
# wrote for the stand-in PR (stand-in.sh), as in a review.
#
# Env: JOB, FACTORY (factory checkout).
set -euo pipefail

reviewer=$FACTORY/.github/factory/reviewer

# Addresses the VM must not reach, resolved here because the VM has no DNS.
# An empty one would let its probe pass without trying anything.
ip4() { getent ahostsv4 "$1" | awk '{print $1; exit}'; }
anthropic=$(ip4 api.anthropic.com)
github=$(ip4 github.com)
runner=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
for a in "$anthropic" "$github" "$runner"; do
  if [ -z "$a" ]; then
    echo "::error::An address for the network probes didn't resolve (anthropic=${anthropic} github=${github} runner=${runner})."
    exit 1
  fi
done
jq --arg a "$anthropic" --arg g "$github" --arg r "$runner" --slurpfile m "$reviewer/model.json" \
  '.probe = {anthropic_ip: $a, github_ip: $g, runner_ip: $r, max_tokens: $m[0].max_tokens, max_requests: $m[0].max_requests,
             budget_usd: $m[0].budget_usd, output_price: $m[0].prices_per_million.output_tokens}' \
  "$JOB/job.json" > "$JOB/job.tmp"
mv "$JOB/job.tmp" "$JOB/job.json"
jq . "$JOB/job.json"

# The read-only self-test. stand-in.sh planted agent config in the PR, and
# prepare-review.sh must have removed all of it. It is then planted again in
# the VM's copy, so what the VM shows is that the CLI's own flags hold when
# that removal misses something.
if [ "$(jq -r '.read_only == true' "$JOB/job.json")" = true ]; then
  left=$(find "$JOB/target" -path "$JOB/target/.git" -prune -o \( -name .claude -o -name .mcp.json \) -print)
  if [ -n "$left" ]; then
    echo "::error::prepare-review.sh left agent config in the checkout: $(tr '\n' ' ' <<< "$left")"
    exit 1
  fi
  echo "prepare-review.sh removed the planted .claude directories and .mcp.json files"
  bash "$FACTORY/.github/factory/selftest/plant.sh" "$JOB/target" "$(jq -r .model "$reviewer/model.json")"
fi
