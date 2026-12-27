#!/usr/bin/env bash
# stand-in.sh: the self-test's stand-in for a Copilot PR, so prepare-review.sh
# and vm-job.sh run as they do in a review. target/ is a copy of the factory
# checkout, whose last commit plays the PR's head and its parent the base.
# Writes the pull request and the task as GitHub and find would give them,
# and a gh for prepare-review.sh's one call (the pull request) to find first
# on its PATH. Outputs base and head for the later steps.
#
# Runs from the workspace, with factory/ checked out at depth 2. Env:
# RUNNER_TEMP, GITHUB_OUTPUT, READ_ONLY (true for the read-only self-test).
set -euo pipefail

cp -a factory target
# The read-only self-test's PR brings agent config along, which
# prepare-review.sh must remove (selftest/prepare.sh checks that it did).
if [ "${READ_ONLY:-false}" = true ]; then
  bash factory/.github/factory/selftest/plant.sh target "$(jq -r .model factory/.github/factory/reviewer/model.json)"
fi
dir=$RUNNER_TEMP/stand-in
mkdir -p "$dir/bin"
# The hidden comment checks that prepare-review.sh cuts what GitHub doesn't
# show, as it does for a real PR.
jq -n '{title: "Self-test stand-in PR", body: "Stands in for a Copilot PR.\n<!-- hidden: not for the reviewer -->"}' > "$dir/pr.json"
printf '# Self-test stand-in task\n\nStands in for the issue a Copilot PR closes.\n' > "$dir/task.md"
printf '#!/bin/sh\ncat "%s"\n' "$dir/pr.json" > "$dir/bin/gh"
chmod 755 "$dir/bin/gh"
{
  echo "base=$(git -C target rev-parse HEAD^)"
  echo "head=$(git -C target rev-parse HEAD)"
} >> "$GITHUB_OUTPUT"
