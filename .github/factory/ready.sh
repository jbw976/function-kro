#!/usr/bin/env bash
# ready.sh: once both factory statuses on a Copilot PR's head are green, tells
# the maintainer who approved the task that the PR is theirs now, in one short
# comment that mentions them, names the commit, and links the factory review
# and both results. The comment is the whole signal: the workflow token can't
# take a Copilot PR out of draft, and GitHub won't request a review from a
# PR's author, which is the maintainer who assigned Copilot. So the PR stays
# a draft until they mark it ready themselves.
#
# It comments once per head commit: the comment ends in a hidden factory-ready
# marker naming the head, and a run that finds one for this head does nothing.
# Runs no PR code or model, never touches the status rows, and always exits 0.
#
# Env: GH_TOKEN, REPO, PR, HEAD_SHA, REVIEWER (who last applied the issue's
# type label, from copilot-pr.sh), STATUSES (copilot-report.sh's output dir;
# status-verify.json and status-review.json are there for the rows that are
# on the head).
set -uo pipefail

note() { echo "ready: $*"; }

# Only when both rows are green on this head, as report left them.
for row in verify review; do
  if [ "$(jq -r .state "$STATUSES/status-${row}.json" 2> /dev/null)" != success ]; then
    note "factory / ${row} isn't green, so nothing to do"
    exit 0
  fi
done

marker="<!-- factory-ready head=${HEAD_SHA} -->"
if ! comments=$(gh api --paginate --slurp "repos/${REPO}/issues/${PR}/comments?per_page=100"); then
  # Without the comments we can't tell whether this head was announced already.
  note "couldn't read the PR's comments, so not announcing it"
  exit 0
fi
if jq -e --arg m "$marker" 'add // [] | any(.user.login == "github-actions[bot]" and (.body // "" | contains($m)))' <<< "$comments" > /dev/null; then
  note "already announced for ${HEAD_SHA}"
  exit 0
fi

# A login GitHub could have given out; anything else isn't mentioned.
reviewer=""
if [[ ${REVIEWER:-} =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]]; then reviewer=$REVIEWER; fi

# The factory review of this head, for the comment's link.
review_url=""
if reviews=$(gh api --paginate --slurp "repos/${REPO}/pulls/${PR}/reviews?per_page=100"); then
  review_url=$(jq -r --arg h "$HEAD_SHA" '[add // [] | .[] | select(.user.login == "github-actions[bot]"
    and .commit_id == $h and (.body // "" | contains("<!-- factory-review ")))] | last | .html_url // empty' <<< "$reviews")
fi

# The rows are on a commit but the comment goes on the PR, and the checks ran
# long enough for the PR to have been closed or given a new head since find
# looked. That head gets its own run and its own comment, so this one says
# nothing. Read last, so the answer is as fresh as it can be; if the PR can't
# be read we can't tell, and that also means no comment.
if ! pr=$(gh api "repos/${REPO}/pulls/${PR}"); then
  note "couldn't read PR ${PR}, so not announcing it"
  exit 0
fi
if ! jq -e --arg h "$HEAD_SHA" '.state == "open" and .head.sha == $h' <<< "$pr" > /dev/null; then
  note "PR ${PR} isn't open with ${HEAD_SHA} as its head any more, so not announcing it"
  exit 0
fi

body=$(jq -rn --arg who "$reviewer" --arg m "$marker" --arg review "$review_url" --arg commit "${HEAD_SHA:0:7}" \
  --slurpfile v "$STATUSES/status-verify.json" --slurpfile r "$STATUSES/status-review.json" '
  ($v[0]) as $v | ($r[0]) as $r |
  [(if $who != "" then "@\($who) this" else "This" end) + " PR is ready for a human to review at commit \($commit).",
   "",
   "- `factory / verify`: \($v.description) ([job](\($v.target_url)))",
   "- `factory / review`: \($r.description | sub(", see the review"; "")) (" + (if $review != "" then "[review](\($review)), " else "" end) + "[job](\($r.target_url)))",
   "",
   $m] | join("\n")')
if jq -n --arg b "$body" '{body: $b}' | gh api -X POST "repos/${REPO}/issues/${PR}/comments" --input - > /dev/null; then
  note "posted the ready comment"
else
  echo "::warning::Couldn't post the ready comment on PR ${PR}."
fi
exit 0
