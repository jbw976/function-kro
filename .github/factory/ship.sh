#!/usr/bin/env bash
# ship.sh: commits the verified diff as the App's bot and opens a draft PR.
# Runs no agent-written code: it applies a diff, commits and pushes.
#
# Env: DRY_RUN (true: do everything but push and open the PR), REPO, ISSUE,
# TYPE, MODEL, TARGET (checkout of the base commit), RUNS (dir holding one
# subdir per agent run's artifact: agent-work, agent-review-1, ...), FINAL (the run
# whose diff passed the last verify), TASK (task.md), GH_TOKEN (App token),
# APP_SLUG, RUN_URL, OUT (where the PR body goes, for the artifact).
set -euo pipefail

branch=agent/issue-${ISSUE}
mkdir -p "$OUT"

# verify already refused an unfinished run, but a missing result here means
# the artifacts aren't what verify saw, so we don't ship either.
if ! jq -e '.finished == true' "$RUNS/$FINAL/result.json" > /dev/null 2>&1; then
  echo "::error::${FINAL} has no finished result.json."
  exit 1
fi

# Bot identity. No Signed-off-by: agents never sign off; the maintainer who
# takes the change upstream adds theirs.
user_id=$(gh api "/users/${APP_SLUG}%5Bbot%5D" --jq .id)
git -C "$TARGET" config user.name "${APP_SLUG}[bot]"
git -C "$TARGET" config user.email "${user_id}+${APP_SLUG}[bot]@users.noreply.github.com"
git -C "$TARGET" config commit.gpgsign false

title=$(head -n1 "$TASK" | sed 's/^# //' | cut -c1-72)
git -C "$TARGET" apply --index "$RUNS/$FINAL/diff.patch"
git -C "$TARGET" commit --quiet -F - <<EOF
${title}

Written by the factory agent for issue #${ISSUE}.
Run: ${RUN_URL}
EOF
git -C "$TARGET" log -1 --stat

# The ledger: per-run facts in a hidden block, read back later from the PR.
fix_rounds=$(find "$RUNS" -maxdepth 1 -name 'agent-fix-*' -type d | wc -l)
ledger=$(for d in "$RUNS"/agent-*/; do
  if [ -s "$d/result.json" ]; then
    run=$(basename "$d")
    jq -c --arg run "${run#agent-}" '{run: $run, finished, num_turns, total_cost_usd, agent_version}' "$d/result.json"
  fi
done | jq -s --arg issue "$ISSUE" --arg type "$TYPE" --arg model "$MODEL" --arg url "$RUN_URL" \
  --argjson fix_rounds "$fix_rounds" \
  '{issue: ($issue | tonumber), type: $type, model: $model, agent: "claude-code", run: $url,
    fix_rounds: $fix_rounds, turns: (map(.num_turns // 0) | add),
    cost_usd: (map(.total_cost_usd // 0) | add * 10000 | round / 10000), runs: .}')

# The agent's summary is untrusted text. It's capped, and HTML comment
# openers are escaped so it can't forge or hide the ledger block.
summary=$(head -c 20000 "$RUNS/$FINAL/summary.md" 2> /dev/null | sed 's/<!--/\&lt;!--/g' || true)
review=""
for f in "$RUNS"/agent-review-*/findings.json; do
  [ -s "$f" ] || continue
  review+=$(jq -r --arg r "$(basename "$(dirname "$f")")" \
    '"\n**\($r):** \(.findings | length) findings, \([.findings[] | select(.severity == "blocking")] | length) blocking"' "$f")
done
{
  echo "${summary:-The agent wrote no summary.}"
  echo
  echo "Issue: #${ISSUE}"
  echo "Run: ${RUN_URL}"
  printf '%s\n' "$review"
  echo
  echo "<!-- agent-ledger"
  echo "$ledger"
  echo "-->"
} > "$OUT/pr-body.md"
echo "::group::PR body"
cat "$OUT/pr-body.md"
echo "::endgroup::"

if [ "$DRY_RUN" = true ]; then
  echo "Dry run: would push ${branch} and open a draft PR into main labeled agent-authored."
  exit 0
fi

# GitHub's error body goes to the log, and the artifacts stay with the run, so
# re-running this job retries the push without paying for the agents again.
auth=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)
if ! git -C "$TARGET" -c http.extraheader="AUTHORIZATION: basic ${auth}" \
  push "https://github.com/${REPO}.git" "HEAD:refs/heads/${branch}" 2>&1; then
  echo "::error::Push to ${branch} failed; the output above is GitHub's answer."
  exit 1
fi
if ! gh pr create --repo "$REPO" --base main --head "$branch" --draft \
  --title "$title" --body-file "$OUT/pr-body.md" --label agent-authored 2>&1; then
  echo "::error::Opening the PR failed; the output above is GitHub's answer. ${branch} is pushed."
  exit 1
fi
