#!/usr/bin/env bash
# prepare.sh <work|review|fix>: builds the job directory the VM runs
# (run-agent's contract: repo/, prompt.md, config.json).
#
# Env: FACTORY (factory checkout), TARGET (checkout of the base commit), JOB
# (dir to create), TASK (task.md from the gate), TYPE, MODEL, MODEL_API_FORMAT,
# MAX_TURNS, AGENT_TIMEOUT_MINUTES, DIFF (review and fix: the change so far),
# FINDINGS (fix: the review's findings.json).
set -euo pipefail

role=$1
prompts=$FACTORY/.github/factory/prompts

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

case $role in
  work)
    {
      echo "Task type: ${TYPE}"
      echo
      cat "$prompts/work.md"
      echo
      echo '<issue>'
      cat "$TASK"
      echo '</issue>'
    } > "$JOB/prompt.md"
    ;;
  review)
    # The change becomes a commit of its own, so the reviewer reads it as
    # git diff HEAD~1.
    git apply --index "$DIFF"
    git commit --quiet -m "the change under review"
    {
      echo "Task type: ${TYPE}"
      echo
      cat "$prompts/review.md"
      echo
      echo '<issue>'
      cat "$TASK"
      echo '</issue>'
    } > "$JOB/prompt.md"
    ;;
  fix)
    # Left uncommitted on top of the baseline, so the fix's diff is the whole
    # change, old and new.
    git apply "$DIFF"
    {
      echo "Task type: ${TYPE}"
      echo
      cat "$prompts/fix.md"
      echo
      echo '<issue>'
      cat "$TASK"
      echo '</issue>'
      echo
      echo '<findings>'
      cat "$FINDINGS"
      echo '</findings>'
    } > "$JOB/prompt.md"
    ;;
  *)
    echo "::error::unknown role ${role}"
    exit 1
    ;;
esac

jq -n --arg role "$role" --arg model "$MODEL" --arg format "$MODEL_API_FORMAT" \
  --argjson turns "$MAX_TURNS" --argjson minutes "$AGENT_TIMEOUT_MINUTES" \
  '{role: $role, model: $model, max_turns: $turns, timeout_minutes: $minutes,
    api_format: $format, base_url: "http://192.168.100.1:8787"}' > "$JOB/config.json"
cat "$JOB/config.json"
