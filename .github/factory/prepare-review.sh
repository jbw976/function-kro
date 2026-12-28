#!/usr/bin/env bash
# prepare-review.sh: writes the reviewer's part of the VM's job directory
# (vm/run-job.sh): the context directory, prompt, subagent definitions,
# settings and answer schema, plus meta.json for the poster. Runs before the
# model, from $GITHUB_WORKSPACE, with factory checked out at factory/ and the
# PR's head commit at target/. The reviewer's files come from factory, never
# from the PR. Ported from the review bake-off's prepare-review.sh.
#
# Env: GH_TOKEN (read-only), REPO, PR (empty to review a branch that has no
# PR), BASE_SHA, HEAD_SHA, TASK (task.md from find, empty for none), READ_ONLY
# (true for the read-only review, whose reviewers get reading tools only),
# JOB, RUNNER_TEMP, GITHUB_RUN_ID, GITHUB_OUTPUT.
#
# The read-only review is for PRs nobody vetted, so nothing here may obey a
# file in target/: git takes no diff or filter setting from the PR's
# .gitattributes (fetch-target.sh's info/attributes, written before the
# commit is checked out), and no file in target/ is opened by path, which a
# symlink could point elsewhere.
set -euo pipefail

reviewer=factory/.github/factory/reviewer
ctx="$JOB/context"
out="$RUNNER_TEMP/out"
mkdir -p "$ctx" "$out"
read_only=${READ_ONLY:-false}

# The PR's own agent config, MCP servers and any Copilot instructions file are
# not ours to read: our rules come from factory. They go at any depth: the CLI
# loads a nested .claude directory when it reads a file beside it, and a
# .mcp.json names programs to start. For a Copilot PR verify already fails a
# change to any of them, so this is a second line there; for a read-only
# review it is the first, and the CLI's flags (vm/run-job.sh) the second.
# find doesn't follow a symlink, so nothing outside target/ is removed.
find target -path target/.git -prune -o \
  \( -name .claude -o -name .mcp.json -o -path target/.github/instructions \) -prune -exec rm -rf {} +

if [ -n "${PR:-}" ]; then
  gh api "repos/${REPO}/pulls/${PR}" > "$RUNNER_TEMP/pr.json"
else
  jq -n --arg h "$HEAD_SHA" '{title: "Commit \($h)", body: "A branch with no pull request."}' > "$RUNNER_TEMP/pr.json"
fi
# Text GitHub doesn't show on the PR page is cut (visible.jq), as find cuts
# it from the issue, so the reviewer reads what a maintainer sees.
{
  jq -r -L factory/.github/factory 'include "visible"; "# \(.title // "" | visible)\n\n\(.body // "" | visible)"' \
    "$RUNNER_TEMP/pr.json"
  echo
  if [ -n "${TASK:-}" ]; then
    echo "## Linked issue"
    echo
    cat "$TASK"
    echo
  fi
  echo "---"
  echo
  echo "Base commit: $BASE_SHA"
  echo "Head commit: $HEAD_SHA"
  echo
  echo "Files changed:"
  echo
  # --ignore-submodules=none: the PR's own .gitmodules can tell git to leave
  # a submodule's pointer out of a diff.
  git -C target diff --stat=200 --ignore-submodules=none "$BASE_SHA" "$HEAD_SHA"
} > "$ctx/pr.md"
# --text: git calls a file binary when it has a NUL byte near its start, and
# then prints one line for it. A shell script with a NUL in a comment still
# runs, so its change would be hidden from the reviewer. diff-text.py then
# keeps the patch something the reviewers can read and search without
# dropping a line of it: what isn't text is written as a mark, and a file
# whose diff is cut for size gets all of it in a file of its own beside
# diff.patch. The file list above keeps git's own call, so a file with a NUL
# shows there as "Bin".
git -C target diff --text --ignore-submodules=none "$BASE_SHA" "$HEAD_SHA" \
  | python3 -I factory/.github/factory/diff-text.py "$ctx" > "$ctx/diff.patch"
{
  cat "$reviewer/rules/functions.md"
  echo
  cat "$reviewer/rules/function-kro.md"
} > "$ctx/rules.md"

# variant <file>: the file as this kind of review reads it. Where the two
# kinds need different words (what the reviewers can run, where dependency
# source is), a line starts with [run] for the code-running review or [read]
# for the read-only one, and only the matching ones are kept.
if [ "$read_only" = true ]; then mine=read other=run; else mine=run other=read; fi
variant() { sed -e "/^\[${other}\] /d" -e "s/^\[${mine}\] //" "$1"; }
variant "$reviewer/posting-bar.md" > "$ctx/posting-bar.md"
cp "$reviewer/calibration.md" "$ctx/"

# In the VM the context dir is at /work/job/context, and it, the checkout and
# these files are root's while the reviewer runs as another user, so neither
# the reviewer nor the PR code it runs can change them. Scratch work goes in a
# copy of the tree under /tmp.
cp "$reviewer/schema.json" "$JOB/"
variant "$reviewer/prompt.md" | sed "s#CONTEXT_DIR#/work/job/context#g" > "$JOB/prompt.md"
cp "$reviewer/settings.json" "$JOB/"
# A read-only review's subagents are given the reading tools by name, as in
# the bake-off that measured it, so they can't start subagents of their own.
# What keeps them from running anything is the CLI's --tools (vm/run-job.sh),
# which holds for every subagent with or without this list.
if [ "$read_only" = true ]; then tools='["Read", "Glob", "Grep"]'; else tools=null; fi
agents=$(mktemp -d)
for a in review-correctness review-contract review-craft; do variant "$reviewer/agents/$a.md" > "$agents/$a.md"; done
jq -n --argjson tools "$tools" \
  --rawfile correctness "$agents/review-correctness.md" \
  --rawfile contract "$agents/review-contract.md" \
  --rawfile craft "$agents/review-craft.md" \
  '{
    "review-correctness": {description: (if $tools then "Review a pull request for correctness bugs, verified by tracing code paths." else "Review a pull request for correctness bugs, verified by tracing code paths, running tests and reading dependency source." end), prompt: $correctness},
    "review-contract": {description: "Review a pull request premise and whether it keeps the function contracts with Crossplane and with its users.", prompt: $contract},
    "review-craft": {description: "Review a pull request code for craft: whether each addition needs to exist, consistency with the repo, naming, tests and comments.", prompt: $craft}
  } | if $tools then map_values(.tools = $tools) else . end' > "$JOB/agents.json"

jq -n --arg pr "${PR:-}" --arg head "$HEAD_SHA" --arg base "$BASE_SHA" --argjson read_only "$read_only" \
  --arg reviewer "$(git -C factory rev-parse HEAD)" --arg run "$GITHUB_RUN_ID" \
  '{pr: (if $pr == "" then null else ($pr | tonumber) end), head: $head, base: $base, read_only: $read_only,
    reviewer_commit: $reviewer, run_id: $run}' > "$out/meta.json"

# Go and golangci-lint versions from the base commit's CI, as verify uses. A
# read-only review has no toolchain.
if [ "$read_only" != true ]; then
  git -C target show "${BASE_SHA}:.github/workflows/ci.yml" > "$RUNNER_TEMP/base-ci.yml"
  bash factory/.github/factory/versions.sh "$RUNNER_TEMP/base-ci.yml" >> "$GITHUB_OUTPUT"
fi
