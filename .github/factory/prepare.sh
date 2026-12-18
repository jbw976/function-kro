#!/usr/bin/env bash
# prepare.sh review: builds the job directory the VM runs (run-agent's
# contract: repo/, prompt.md, config.json). The reviewer is the only role
# left; run-agent.sh in the VM image still knows work and fix.
#
# Env: FACTORY (factory checkout), TARGET (checkout of the base commit), JOB
# (dir to create), TASK (task.md from find), TYPE, MODEL, MODEL_API_FORMAT,
# MAX_TURNS, MAX_TOKENS, AGENT_TIMEOUT_MINUTES, DIFF (the change to review);
# for a re-review also PREV_DIFF (the change before the fix), PREV_FINDINGS
# (the earlier review's findings) and FIX_NOTES (the fix's summary).
set -euo pipefail

role=$1
prompts=$FACTORY/.github/factory/prompts
if [ "$role" != review ]; then
  echo "::error::unknown role ${role}"
  exit 1
fi

rm -rf "$JOB"
mkdir -p "$JOB"
cp -a "$TARGET" "$JOB/repo"
cd "$JOB/repo"
git config user.name factory
git config user.email factory@localhost
git config commit.gpgsign false

# The agent's instructions come from factory, never from the commit it works
# on. The agent's diff is taken against this commit, and verify rejects any
# change to these paths, so the swap never reaches a PR.
rm -rf .claude AGENTS.md CLAUDE.md
cp -a "$FACTORY/.claude" "$FACTORY/AGENTS.md" "$FACTORY/CLAUDE.md" .
git add -A
git commit --quiet --allow-empty -m "factory: agent instructions from factory"
git tag factory-baseline

if [ -n "${PREV_FINDINGS:-}" ]; then
  # A re-review: two commits, so the fix's own change is git diff HEAD~1 and
  # the whole change git diff HEAD~2.
  git apply --index "$PREV_DIFF"
  git commit --quiet -m "the change before the fix round"
  git read-tree -u --reset factory-baseline
  git apply --index "$DIFF"
  git commit --quiet --allow-empty -m "the fix round"
else
  # The change is a commit of its own, read as git diff HEAD~1.
  git apply --index "$DIFF"
  git commit --quiet -m "the change under review"
fi

# The prompt: the instructions, then the inputs, each inside a tag.
section() { printf '\n<%s>\n%s\n</%s>\n' "$1" "$(cat "$2")" "$1"; }
{
  echo "Task type: ${TYPE}"
  echo
  if [ -n "${PREV_FINDINGS:-}" ]; then cat "$prompts/review-again.md"; else cat "$prompts/review.md"; fi
  # run-agent loads no settings or skills, so the reviewer gets the repo's
  # rules and its skill in the prompt, both from factory.
  section agents-md "$FACTORY/AGENTS.md"
  section review-skill "$FACTORY/.claude/skills/review/SKILL.md"
  section issue "$TASK"
  if [ -n "${PREV_FINDINGS:-}" ]; then
    section previous-findings "$PREV_FINDINGS"
    if [ -s "${FIX_NOTES:-}" ]; then section fix-notes "$FIX_NOTES"; fi
  fi
} > "$JOB/prompt.md"

jq -n --arg role "$role" --arg model "$MODEL" --arg format "$MODEL_API_FORMAT" \
  --argjson turns "$MAX_TURNS" --argjson tokens "$MAX_TOKENS" --argjson minutes "$AGENT_TIMEOUT_MINUTES" \
  '{role: $role, model: $model, max_turns: $turns, max_tokens: $tokens, timeout_minutes: $minutes,
    api_format: $format, base_url: "http://192.168.100.1:8787"}' > "$JOB/config.json"
cat "$JOB/config.json"
