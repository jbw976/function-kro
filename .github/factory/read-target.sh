#!/usr/bin/env bash
# read-target.sh: finds what a read-only review reviews, for
# factory-read-review.yml: a PR on this repo, a branch on this repo that has
# no PR, or the self-test's hostile stand-in PR, built here on top of factory.
# Outputs url (where to fetch from), head, base (where the change left the
# default branch) and pr (empty for a branch or the stand-in).
#
# Env: GH_TOKEN (read-only), REPO, PR, BRANCH, FIXTURE (true for the hostile
# stand-in), RUNNER_TEMP, GITHUB_OUTPUT. Runs from $GITHUB_WORKSPACE with
# factory checked out at factory/.
#
# PR and BRANCH are typed by whoever starts the workflow, and they reach only
# the API paths below after the checks here.
set -euo pipefail

out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }
url=https://github.com/${REPO}
pr=""
if [ "${FIXTURE:-false}" = true ]; then
  bash factory/.github/factory/selftest/hostile.sh factory "$RUNNER_TEMP/hostile" > "$RUNNER_TEMP/hostile.out"
  url=$RUNNER_TEMP/hostile
  base=$(sed -n 's/^base=//p' "$RUNNER_TEMP/hostile.out")
  head=$(sed -n 's/^head=//p' "$RUNNER_TEMP/hostile.out")
elif [ -n "${PR:-}" ]; then
  [[ $PR =~ ^[0-9]+$ ]] || { echo "::error::pr must be a number."; exit 1; }
  pr=$PR
  gh api "repos/${REPO}/pulls/${PR}" > "$RUNNER_TEMP/target-pr.json"
  head=$(jq -r .head.sha "$RUNNER_TEMP/target-pr.json")
  base=$(gh api "repos/${REPO}/compare/$(jq -r .base.sha "$RUNNER_TEMP/target-pr.json")...${head}" --jq .merge_base_commit.sha)
elif [ -n "${BRANCH:-}" ]; then
  [[ $BRANCH =~ ^[A-Za-z0-9._/-]+$ ]] || { echo "::error::branch has a character outside A-Z a-z 0-9 . _ / -"; exit 1; }
  head=$(gh api "repos/${REPO}/commits/heads/${BRANCH}" --jq .sha)
  default=$(gh api "repos/${REPO}" --jq .default_branch)
  base=$(gh api "repos/${REPO}/compare/${default}...${head}" --jq .merge_base_commit.sha)
else
  echo "::error::Give a pr, a branch, or the hostile fixture."
  exit 1
fi
for sha in "$head" "$base"; do
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo "::error::Couldn't find the commits to review."; exit 1; }
done
[ "$head" != "$base" ] || { echo "::error::Nothing to review: the head is on the default branch."; exit 1; }
echo "reviewing ${base}..${head} from ${url}"
out url "$url"
out head "$head"
out base "$base"
out pr "$pr"
