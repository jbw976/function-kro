#!/usr/bin/env bash
# ship.sh: commits the verified diff as the App's bot and opens a draft PR.
# Runs no agent-written code: it applies a diff, commits and pushes.
#
# Env: DRY_RUN (true: do everything but push and open the PR), REPO, ISSUE,
# TYPE, MODEL, TARGET (checkout of the base commit), RUNS (dir holding one
# subdir per agent run's artifact: agent-work, agent-review-1, ...), FINAL
# (the run whose diff passed the last verify), TASK (task.md), GH_TOKEN (the
# job's read-only token), APP_TOKEN (live only), APP_SLUG, RUN_URL, OUT
# (where the PR body goes, for the artifact).
#
# Re-running is safe. The same artifacts give the same commit (fixed dates,
# message from the artifacts), a branch that already holds the same tree is
# left alone, and an open PR from that branch is updated rather than opened
# again. Ship never changes a branch whose content it didn't produce: if
# agent/issue-<n> holds anything else (an earlier run's change, a
# maintainer's commits), it stops and says so.
set -euo pipefail

branch=agent/issue-${ISSUE}
mkdir -p "$OUT"

# verify already refused an unfinished run, but a missing result here means
# the artifacts aren't what verify saw, so we don't ship either.
if ! jq -e '.finished == true' "$RUNS/$FINAL/result.json" > /dev/null 2>&1; then
  echo "::error::${FINAL} has no finished result.json."
  exit 1
fi

# Bot identity, read without the App token. No Signed-off-by: agents never
# sign off; the maintainer who takes the change upstream adds theirs.
user_id=$(gh api "/users/${APP_SLUG}%5Bbot%5D" --jq .id)
export GIT_AUTHOR_NAME="${APP_SLUG}[bot]" GIT_COMMITTER_NAME="${APP_SLUG}[bot]"
export GIT_AUTHOR_EMAIL="${user_id}+${APP_SLUG}[bot]@users.noreply.github.com"
export GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
# The base commit's date, so a re-run makes the same commit.
GIT_AUTHOR_DATE=$(git -C "$TARGET" log -1 --format=%cI HEAD)
export GIT_AUTHOR_DATE
export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE

title=$(head -n1 "$TASK" | sed 's/^# //' | cut -c1-72)
# The issue as a full URL: a bare #N would point at another issue once the
# commit reaches upstream.
printf '%s\n\nWritten by the factory agent for https://github.com/%s/issues/%s\nRun: %s\n' "$title" "$REPO" "$ISSUE" "$RUN_URL" > "$OUT/commit-msg.txt"
git -C "$TARGET" config commit.gpgsign false
git -C "$TARGET" apply --index "$RUNS/$FINAL/diff.patch"
tree=$(git -C "$TARGET" write-tree)
commit=$(git -C "$TARGET" commit-tree "$tree" -p HEAD -F "$OUT/commit-msg.txt")
git -C "$TARGET" log -1 --stat "$commit"

# What's on the fork already.
# gh prints the 404 body on stdout, so only a SHA counts as an answer.
remote=$(gh api "repos/${REPO}/git/ref/heads/${branch}" --jq .object.sha 2> /dev/null || true)
[[ $remote =~ ^[0-9a-f]{40}$ ]] || remote=""
push=""
if [ -z "$remote" ]; then
  push=$commit
  echo "${branch} doesn't exist yet; pushing ${commit}."
elif [ "$(gh api "repos/${REPO}/git/commits/${remote}" --jq .tree.sha)" = "$tree" ]; then
  echo "${branch} is already at ${remote} with this change's tree; nothing to push."
else
  echo "::error::${branch} already exists at ${remote} with different content (an earlier run's change, or commits a maintainer pushed). Ship doesn't change a branch it didn't produce. To ship this run, save anything you need from ${branch}, delete it, and re-run this job."
  exit 1
fi
# Only a PR whose head is this repo's branch is ours: anyone can open one from
# a branch with the same name in their own fork.
pr=$(gh api "repos/${REPO}/pulls?state=open&head=${REPO%%/*}:${branch}" --jq '.[0].html_url // empty')

# The ledger: per-run facts in a hidden block, read back later from the PR.
fix_rounds=$(find "$RUNS" -maxdepth 1 -name 'agent-fix-*' -type d | wc -l)
ledger=$(for d in "$RUNS"/agent-*/; do
  if [ -s "$d/result.json" ]; then
    run=$(basename "$d")
    # Every field is coerced to its type, and agent_version keeps only plain
    # characters, so nothing from the VM can close the hidden comment.
    jq -c --arg run "${run#agent-}" '{run: $run, finished: (.finished == true),
      num_turns: (.num_turns | numbers // 0), total_cost_usd: (.total_cost_usd | numbers // 0),
      agent_version: (.agent_version | strings // "" | gsub("[^A-Za-z0-9 ._()-]"; ""))}' "$d/result.json"
  fi
done | jq -s --arg issue "$ISSUE" --arg type "$TYPE" --arg model "$MODEL" --arg url "$RUN_URL" \
  --argjson fix_rounds "$fix_rounds" \
  '{issue: ($issue | tonumber), type: $type, model: $model, agent: "claude-code", run: $url,
    fix_rounds: $fix_rounds, turns: (map(.num_turns // 0) | add),
    cost_usd: (map(.total_cost_usd // 0) | add * 10000 | round / 10000), runs: .}')

# What review saw, round by round. review-1 read the work change and review-2
# fix-1's; a fix round answered either a review's blocking findings or the
# checks that failed before it.
reviews=""
prev=work
for k in 1 2; do
  f=$RUNS/agent-review-$k/findings.json
  if [ -s "$f" ]; then
    reviews+=$(jq -r --arg k "$k" --arg of "$prev" \
      '"- review-\($k), of \($of)'"'"'s change: \(.findings | length) findings, \([.findings[] | select(.severity == "blocking")] | length) blocking"' "$f")$'\n'
  fi
  if [ -d "$RUNS/agent-fix-$k" ]; then
    if [ -s "$f" ]; then
      reviews+="- fix-${k}: answered review-${k}'s blocking findings"$'\n'
    else
      reviews+="- fix-${k}: fixed the checks that failed after ${prev}"$'\n'
    fi
    prev=fix-$k
  fi
done
if [ "$FINAL" = agent-fix-2 ]; then
  reviews+=$'\n'"**Not reviewed again:** fix-2 changed the code after the last review, and the pipeline stops at two fix rounds, so no review has read this final version."$'\n'
fi

# The agent's summary is untrusted text, so it goes below the lines the
# factory writes. It's capped, and @mentions get a zero-width space so a PR
# can't ping anyone. Outside fenced code, a < that could start HTML (a tag,
# comment, declaration or instruction) is escaped, so the summary can't open
# a block that hides what follows or forge the ledger. Inside fences, and
# before anything else (like `i < n` or `<-ch`), < stays as written, because
# GitHub shows an escape there literally.
# shellcheck disable=SC2016 # a Python program, not shell
escape_html='
import re, sys
fence = ""
for line in sys.stdin.read().split("\n"):
    m = re.match(r"(`{3,}|~{3,})", line)
    if fence:
        if m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) and not line[m.end():].strip():
            fence = ""
    elif m and not (m.group(1)[0] == "`" and "`" in line[m.end():]):
        fence = m.group(1)
    else:
        line = re.sub(r"<(?=[A-Za-z/!?])", "&lt;", line)
    print(line)
'
summary=$(head -c 20000 "$RUNS/$FINAL/summary.md" 2> /dev/null | python3 -c "$escape_html" | sed -e 's/@\([A-Za-z0-9_-]\)/@\xe2\x80\x8b\1/g' || true)
{
  echo "Issue: https://github.com/${REPO}/issues/${ISSUE}"
  echo "Run: ${RUN_URL}"
  echo
  printf '%s' "$reviews"
  echo
  echo "${summary:-The agent wrote no summary.}"
  echo
  echo "<!-- agent-ledger"
  echo "$ledger"
  echo "-->"
} > "$OUT/pr-body.md"
echo "::group::PR body"
cat "$OUT/pr-body.md"
echo "::endgroup::"

if [ "$DRY_RUN" = true ]; then
  echo "Dry run: would push ${push:-nothing} to ${branch}, then $([ -n "$pr" ] && echo "update ${pr}" || echo "open a draft PR into main labeled agent-authored")."
  exit 0
fi

# GitHub's error body goes to the log, and the artifacts stay with the run, so
# re-running this job retries without paying for the agents again.
if [ -n "$push" ]; then
  auth=$(printf 'x-access-token:%s' "$APP_TOKEN" | base64 -w0)
  if ! git -C "$TARGET" -c http.extraheader="AUTHORIZATION: basic ${auth}" \
    push "https://github.com/${REPO}.git" "${push}:refs/heads/${branch}" 2>&1; then
    echo "::error::Push to ${branch} failed; the output above is GitHub's answer."
    exit 1
  fi
fi
if [ -n "$pr" ]; then
  GH_TOKEN=$APP_TOKEN gh pr edit "$pr" --body-file "$OUT/pr-body.md" 2>&1 \
    || { echo "::error::Updating ${pr} failed; the output above is GitHub's answer."; exit 1; }
  echo "Updated ${pr}."
elif ! GH_TOKEN=$APP_TOKEN gh pr create --repo "$REPO" --base main --head "$branch" --draft \
  --title "$title" --body-file "$OUT/pr-body.md" --label agent-authored 2>&1; then
  echo "::error::Opening the PR failed; the output above is GitHub's answer. ${branch} is pushed; re-run this job to retry."
  exit 1
fi
