#!/usr/bin/env bash
# prepare-review.sh: writes the reviewer's part of the VM's job directory
# (vm/run-job.sh): the context directory, prompt, subagent definitions,
# settings and answer schema, plus meta.json for the poster. Runs before the
# model, from $GITHUB_WORKSPACE, with factory checked out at factory/ and the
# PR's head commit at target/. The reviewer's files come from factory, never
# from the PR. Ported from the review bake-off's prepare-review.sh.
#
# Env: GH_TOKEN (read-only), REPO, PR, BASE_SHA, HEAD_SHA, TASK (task.md from
# find), JOB, RUNNER_TEMP, GITHUB_RUN_ID, GITHUB_OUTPUT.
set -euo pipefail

reviewer=factory/.github/factory/reviewer
ctx="$JOB/context"
out="$RUNNER_TEMP/out"
mkdir -p "$ctx" "$out"

# The PR's own agent config and any Copilot instructions file are not ours to
# read: our rules come from factory. verify already fails a PR that changes
# either, and the review only runs after verify passed, so this is a second
# line.
rm -rf target/.claude target/.github/instructions

gh api "repos/${REPO}/pulls/${PR}" > "$RUNNER_TEMP/pr.json"
# Text GitHub doesn't show on the PR page is cut (visible.jq), as find cuts
# it from the issue, so the reviewer reads what a maintainer sees.
{
  jq -r -L factory/.github/factory 'include "visible"; "# \(.title // "" | visible)\n\n\(.body // "" | visible)"' \
    "$RUNNER_TEMP/pr.json"
  echo
  echo "## Linked issue"
  echo
  cat "$TASK"
  echo
  echo "---"
  echo
  echo "Base commit: $BASE_SHA"
  echo "Head commit: $HEAD_SHA"
  echo
  echo "Files changed:"
  echo
  git -C target diff --stat=200 "$BASE_SHA" "$HEAD_SHA"
} > "$ctx/pr.md"
git -C target diff "$BASE_SHA" "$HEAD_SHA" > "$ctx/diff.patch"
{
  cat "$reviewer/rules/functions.md"
  echo
  cat "$reviewer/rules/function-kro.md"
} > "$ctx/rules.md"
cp "$reviewer/posting-bar.md" "$reviewer/calibration.md" "$ctx/"

# In the VM the context dir is at /work/job/context, and it, the checkout and
# these files are root's while the reviewer runs as another user, so neither
# the reviewer nor the PR code it runs can change them. Scratch work goes in a
# copy of the tree under /tmp.
cp "$reviewer/settings.json" "$reviewer/schema.json" "$JOB/"
sed "s#CONTEXT_DIR#/work/job/context#g" "$reviewer/prompt.md" > "$JOB/prompt.md"
jq -n \
  --rawfile correctness "$reviewer/agents/review-correctness.md" \
  --rawfile contract "$reviewer/agents/review-contract.md" \
  --rawfile craft "$reviewer/agents/review-craft.md" \
  '{
    "review-correctness": {description: "Review a pull request for correctness bugs, verified by tracing code paths, running tests and reading dependency source.", prompt: $correctness},
    "review-contract": {description: "Review a pull request premise and whether it keeps the function contracts with Crossplane and with its users.", prompt: $contract},
    "review-craft": {description: "Review a pull request code for craft: whether each addition needs to exist, consistency with the repo, naming, tests and comments.", prompt: $craft}
  }' > "$JOB/agents.json"

jq -n --arg pr "$PR" --arg head "$HEAD_SHA" --arg base "$BASE_SHA" \
  --arg reviewer "$(git -C factory rev-parse HEAD)" --arg run "$GITHUB_RUN_ID" \
  '{pr: ($pr | tonumber), head: $head, base: $base, reviewer_commit: $reviewer, run_id: $run}' > "$out/meta.json"

# Go and golangci-lint versions from the base commit's CI, as verify uses.
git -C target show "${BASE_SHA}:.github/workflows/ci.yml" > "$RUNNER_TEMP/base-ci.yml"
bash factory/.github/factory/versions.sh "$RUNNER_TEMP/base-ci.yml" >> "$GITHUB_OUTPUT"
