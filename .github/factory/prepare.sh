#!/usr/bin/env bash
# prepare.sh <work|review|fix>: builds the job directory the VM runs
# (run-agent's contract: repo/, prompt.md, config.json).
#
# Env: FACTORY (factory checkout), TARGET (checkout of the base commit), JOB
# (dir to create), TASK (task.md from the gate), TYPE, MODEL, MODEL_API_FORMAT,
# MAX_TURNS, MAX_TOKENS, AGENT_TIMEOUT_MINUTES, and by role:
#   review: DIFF (the change to review); for a re-review after a fix round
#           also PREV_DIFF (the change before it), PREV_FINDINGS (the earlier
#           review's findings) and FIX_NOTES (the fix round's summary)
#   fix:    DIFF (the change so far) and either FINDINGS (a review's
#           findings.json) or CHECKS (a failed verify's verdict.json)
set -euo pipefail

role=$1
prompts=$FACTORY/.github/factory/prompts
lint_version=$(bash "$FACTORY/.github/factory/versions.sh" "$TARGET/.github/workflows/ci.yml" | sed -n 's/^lint=//p')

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

# The repo the role works on.
case $role in
  work) ;;
  review)
    if [ -n "${PREV_FINDINGS:-}" ]; then
      # A re-review: two commits, so the fix round's own change is
      # git diff HEAD~1 and the whole change git diff HEAD~2.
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
    ;;
  fix)
    # Left uncommitted on top of the baseline, so the fix's diff is the whole
    # change, old and new.
    git apply "$DIFF"
    ;;
  *)
    echo "::error::unknown role ${role}"
    exit 1
    ;;
esac

# The prompt: the role's instructions, then its inputs, each inside a tag.
section() { printf '\n<%s>\n%s\n</%s>\n' "$1" "$(cat "$2")" "$1"; }
if [ "$role" = fix ] && [ -z "${FINDINGS:-}" ]; then
  # The verdict without its pass and fixable flags: the checks, why it
  # failed, and the end of each failed check's output.
  jq '{checks, reasons, output}' "$CHECKS" > "$JOB/checks.json"
fi
{
  echo "Task type: ${TYPE}"
  echo
  case $role in
    work) sed "s/{{GOLANGCI_VERSION}}/${lint_version}/g" "$prompts/work.md" ;;
    review)
      if [ -n "${PREV_FINDINGS:-}" ]; then cat "$prompts/review-again.md"; else cat "$prompts/review.md"; fi
      ;;
    fix) sed "s/{{GOLANGCI_VERSION}}/${lint_version}/g" "$prompts/fix.md" ;;
  esac
  # run-agent loads no settings or skills, so the reviewer gets the repo's
  # rules and its skill in the prompt, both from factory.
  if [ "$role" = review ]; then
    section agents-md "$FACTORY/AGENTS.md"
    section review-skill "$FACTORY/.claude/skills/review/SKILL.md"
  fi
  section issue "$TASK"
  if [ "$role" = review ] && [ -n "${PREV_FINDINGS:-}" ]; then
    section previous-findings "$PREV_FINDINGS"
    if [ -s "${FIX_NOTES:-}" ]; then section fix-notes "$FIX_NOTES"; fi
  fi
  if [ "$role" = fix ]; then
    if [ -n "${FINDINGS:-}" ]; then
      section findings "$FINDINGS"
    else
      section failed-checks "$JOB/checks.json"
    fi
  fi
} > "$JOB/prompt.md"
rm -f "$JOB/checks.json"

jq -n --arg role "$role" --arg model "$MODEL" --arg format "$MODEL_API_FORMAT" \
  --argjson turns "$MAX_TURNS" --argjson tokens "$MAX_TOKENS" --argjson minutes "$AGENT_TIMEOUT_MINUTES" \
  '{role: $role, model: $model, max_turns: $turns, max_tokens: $tokens, timeout_minutes: $minutes,
    api_format: $format, base_url: "http://192.168.100.1:8787"}' > "$JOB/config.json"
cat "$JOB/config.json"
