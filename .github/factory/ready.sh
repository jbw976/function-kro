#!/usr/bin/env bash
# ready.sh: once both factory statuses on a Copilot PR's head are green, tells
# the maintainer who approved the task that the PR is theirs now: marks it
# ready for review (out of draft), requests their review, and posts one short
# comment that mentions them and links the factory review and both results.
# It does this once per head commit: the comment ends in a hidden
# factory-ready marker naming the head, and a run that finds one for this
# head does nothing. Runs no PR code or model, and never touches the status
# rows: each step that fails says so and the rest go on.
#
# Env: GH_TOKEN, REPO, PR, HEAD_SHA, REVIEWER (who last applied the issue's
# type label, from copilot-pr.sh), STATUSES (copilot-report.sh's output dir,
# with status-verify.json and status-review.json, the bodies it posted).
set -uo pipefail

note() { echo "ready: $*"; }

# Only when report posted both rows green this run.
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

# A login GitHub could have given out; anything else is neither mentioned nor
# asked for a review.
reviewer=""
if [[ ${REVIEWER:-} =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]]; then reviewer=$REVIEWER; fi

# Out of draft. REST can't do this; GraphQL can.
if pr=$(gh api "repos/${REPO}/pulls/${PR}"); then
  if [ "$(jq -r .draft <<< "$pr")" = true ]; then
    # shellcheck disable=SC2016 # GraphQL variables, not shell
    if gh api graphql -f id="$(jq -r .node_id <<< "$pr")" -f query='
      mutation($id: ID!) { markPullRequestReadyForReview(input: {pullRequestId: $id}) { pullRequest { isDraft } } }' > /dev/null; then
      note "marked ready for review"
    else
      echo "::warning::Couldn't mark PR ${PR} ready for review."
    fi
  else
    note "already ready for review"
  fi
else
  echo "::warning::Couldn't read PR ${PR}, so it may still be a draft."
fi

if [ -n "$reviewer" ]; then
  if gh api -X POST "repos/${REPO}/pulls/${PR}/requested_reviewers" -f "reviewers[]=${reviewer}" > /dev/null; then
    note "requested a review from ${reviewer}"
  else
    echo "::warning::Couldn't request a review from ${reviewer}."
  fi
fi

# The factory review of this head, for the comment's link.
review_url=""
if reviews=$(gh api --paginate --slurp "repos/${REPO}/pulls/${PR}/reviews?per_page=100"); then
  review_url=$(jq -r --arg h "$HEAD_SHA" '[add // [] | .[] | select(.user.login == "github-actions[bot]"
    and .commit_id == $h and (.body // "" | contains("<!-- factory-review ")))] | last | .html_url // empty' <<< "$reviews")
fi

body=$(jq -rn --arg who "$reviewer" --arg m "$marker" --arg review "$review_url" \
  --slurpfile v "$STATUSES/status-verify.json" --slurpfile r "$STATUSES/status-review.json" '
  ($v[0]) as $v | ($r[0]) as $r |
  [(if $who != "" then "@\($who) this" else "This" end) + " PR is ready for a human to review.",
   "",
   "- `factory / verify`: \($v.description) ([job](\($v.target_url)))",
   "- `factory / review`: \($r.description | sub(", see the review$"; "")) (" + (if $review != "" then "[review](\($review)), " else "" end) + "[job](\($r.target_url)))",
   "",
   $m] | join("\n")')
if jq -n --arg b "$body" '{body: $b}' | gh api -X POST "repos/${REPO}/issues/${PR}/comments" --input - > /dev/null; then
  note "posted the ready comment"
else
  echo "::warning::Couldn't post the ready comment on PR ${PR}."
fi
exit 0
