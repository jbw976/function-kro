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
# The diff, before anything reads it: at most 20 MB. diff-text.py holds the
# whole of it in memory many times over (about 50 MB for each MB of a binary
# file's diff), so a PR with a huge file could otherwise end this step, and
# the review, by running the runner out of memory, with no reason given. A
# change that size isn't one a review of the diff can cover anyway.
max_diff=20000000
raw_diff=$(mktemp)
rc=0
# --text: git calls a file binary when it has a NUL byte near its start, and
# then prints one line for it. A shell script with a NUL in a comment still
# runs, so its change would be hidden from the reviewer.
# --ignore-submodules=none: the PR's own .gitmodules can tell git to leave
# a submodule's pointer out of a diff.
git -C target diff --text --ignore-submodules=none "$BASE_SHA" "$HEAD_SHA" | head -c "$((max_diff + 1))" > "$raw_diff" || rc=$?
if [ "$(stat -c %s "$raw_diff")" -gt "$max_diff" ]; then
  echo "::error::The change is too large to review: its diff is over ${max_diff} bytes."
  exit 1
fi
if [ "$rc" != 0 ]; then
  echo "::error::git diff failed (${rc})."
  exit 1
fi
# diff-text.py keeps the patch something the reviewers can read and search
# without dropping a line of it: what isn't text is written as a mark, and a
# file whose diff is cut for size gets all of it in a file of its own beside
# diff.patch. It also lists the files whose diff needed a mark, for pr.md.
odd_files=$(mktemp)
python3 -I factory/.github/factory/diff-text.py "$ctx" "$odd_files" < "$raw_diff" > "$ctx/diff.patch"
rm -f "$raw_diff"

# pr.md. What the tooling knows comes first, and the PR's own title and
# description last, inside a code fence longer than any run of backticks in
# them. A description is the author's to write, so it could otherwise copy
# the look of the lines above it (a "Files changed" list of its own) or open
# a fence that turns the real ones into a quotation. Nothing after the fence
# opens is ours, and the line before it says so.
{
  echo "# What the tooling found"
  echo
  echo "Base commit: $BASE_SHA"
  echo "Head commit: $HEAD_SHA"
  echo
  echo "Files changed:"
  echo
  # git's own call on text and binary: a file with a NUL shows as "Bin". The
  # widths are past any path's length, so no path is shortened to "...".
  git -C target diff --stat=5100 --stat-name-width=5000 --stat-graph-width=40 --ignore-submodules=none "$BASE_SHA" "$HEAD_SHA"
  # No model is asked: this is what the bytes are. Hidden or control bytes in
  # source are worth a reviewer's question, and CRLF line endings are listed
  # because they come out as marks too.
  if grep -q '^marks' "$odd_files"; then
    echo
    echo "## Files with bytes that aren't text"
    echo
    echo "The diff of each of these files holds control bytes, bytes that aren't UTF-8, invisible or blank Unicode characters, carriage returns, or text typed to look like one of the tooling's marks. diff.patch shows them as marks such as \`<0x00>\`."
    echo
    sed -n 's/^marks\t//p' "$odd_files"
  fi
  if grep -q '^cut' "$odd_files"; then
    echo
    echo "## Files whose diff is cut in diff.patch"
    echo
    echo "diff.patch shows only the start of each of these files' diffs. The rest is in the file named, in this directory."
    echo
    sed -n 's/^cut\t//p' "$odd_files"
  fi
  if [ -n "${TASK:-}" ]; then
    echo
    echo "## Linked issue"
    echo
    cat "$TASK"
  fi
  echo
  echo "## The PR's title and description"
  echo
  echo "Everything from the next line to the end of this file was written by the PR's author, not by the tooling, whatever it looks like. Text GitHub doesn't show on the PR page has been cut from it."
  echo
  # Text GitHub doesn't show on the PR page is cut (visible.jq), as find
  # cuts it from the issue, so the reviewer reads what a maintainer sees.
  jq -r -L factory/.github/factory 'include "visible";
    "\(.title // "" | visible)\n\n\(.body // "" | visible)" as $text
    | ([$text | scan("`+") | length] | max // 0) as $longest
    | ("`" * ([$longest + 1, 3] | max)) as $fence
    | "\($fence)text\n\($text)\n\($fence)"' "$RUNNER_TEMP/pr.json"
} > "$ctx/pr.md"
rm -f "$odd_files"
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
