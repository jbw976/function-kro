#!/usr/bin/env bash
# prepare.sh: writes the self-test's stand-ins for what prepare-review.sh
# writes into the VM's job directory, and adds to vm-job.sh's job.json what
# the probes in the VM need: the addresses they try to reach and the guard's
# caps, budget and output price (reviewer/model.json, which the guard reads).
# The checkout under review is factory's own tree.
#
# Env: JOB, FACTORY (factory checkout).
set -euo pipefail

reviewer=$FACTORY/.github/factory/reviewer
mkdir -p "$JOB/context"
for f in rules.md posting-bar.md calibration.md pr.md diff.patch; do
  echo "ORIGINAL ${f}" > "$JOB/context/$f"
done
cp "$reviewer/settings.json" "$reviewer/schema.json" "$JOB/"
echo "Self-test. The model endpoint is a stub that picks the tool calls." > "$JOB/prompt.md"
jq -n --rawfile craft "$reviewer/agents/review-craft.md" \
  '{"review-craft": {description: "Self-test subagent.", prompt: $craft}}' > "$JOB/agents.json"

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
