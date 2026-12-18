#!/usr/bin/env bash
# copilot-pr.sh: finds the Copilot PR to check and the issue it fixes, and
# writes that issue as task.md for the reviewer. It stops with a notice, and
# so with no "Copilot checks" status at all, unless someone with write access
# picked the issue's type.
#
# Env: GH_TOKEN, REPO, PR (a number, or empty to look it up from BRANCH, the
# branch CI ran for), HEAD_SHA (the commit CI ran for, empty for a manual
# run), OUT, GITHUB_OUTPUT.
set -euo pipefail

mkdir -p "$OUT"
out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }
# A reason can hold a branch, label or login name, so anything in it that
# could start a workflow command (a colon, #, [) is replaced.
stop() {
  echo "::notice::Not checking: $(printf '%s' "$*" | tr -c "A-Za-z0-9 ._/,()'-" '?')"
  out go false
  exit 0
}

if [ -z "${PR:-}" ]; then
  PR=$(gh api "repos/${REPO}/pulls?state=open&head=${REPO%%/*}:${BRANCH}" --jq '.[0].number // empty')
  [ -n "$PR" ] || stop "no open PR for ${BRANCH}"
fi
gh api "repos/${REPO}/pulls/${PR}" > "$OUT/pr.json"
jq -e --arg r "$REPO" '.state == "open" and .head.repo.full_name == $r and (.head.ref | startswith("copilot/"))' \
  "$OUT/pr.json" > /dev/null || stop "PR ${PR} isn't an open copilot/ PR in ${REPO}"
ref=$(jq -r .head.ref "$OUT/pr.json")

# Copilot pushes before its session ends, and more than once. So we wait for
# every session on the branch to end, then check only the commit it left;
# the runs for its earlier pushes stop here.
for _ in $(seq 40); do
  active=$(gh api "repos/${REPO}/actions/runs?branch=${ref}&per_page=50" \
    --jq '[.workflow_runs[] | select((.path | startswith("dynamic/copilot-swe-agent/")) and .status != "completed")] | length')
  [ "$active" = 0 ] && break
  sleep 15
done
[ "$active" = 0 ] || stop "a Copilot session on ${ref} was still running after 10 minutes"
gh api "repos/${REPO}/pulls/${PR}" > "$OUT/pr.json"
head=$(jq -r .head.sha "$OUT/pr.json")
[ -z "${HEAD_SHA:-}" ] || [ "$head" = "$HEAD_SHA" ] || stop "PR ${PR} moved on from ${HEAD_SHA} to ${head}"
# The diff is Copilot's alone: from where its branch left the base.
base=$(gh api "repos/${REPO}/compare/$(jq -r .base.sha "$OUT/pr.json")...${head}" --jq .merge_base_commit.sha)

# The issue the PR closes decides the task type, so the same allow list as
# the factory's applies.
# shellcheck disable=SC2016 # GraphQL variables, not shell
gh api graphql -F n="$PR" -f o="${REPO%%/*}" -f r="${REPO##*/}" -f query='
  query($o: String!, $r: String!, $n: Int!) {
    repository(owner: $o, name: $r) { pullRequest(number: $n) {
      closingIssuesReferences(first: 2) { nodes { number title body labels(first: 20) { nodes { name } } } }
    } }
  }' --jq '.data.repository.pullRequest.closingIssuesReferences.nodes' > "$OUT/issues.json"
[ "$(jq length "$OUT/issues.json")" = 1 ] || stop "PR ${PR} must close exactly one issue"
issue=$(jq -r '.[0].number' "$OUT/issues.json")
type=$(jq -r '[.[0].labels.nodes[].name | select(startswith("type:"))] | join(",")' "$OUT/issues.json")
case $type in
  type:test | type:bugfix | type:deps) ;;
  *) stop "issue ${issue} needs exactly one of type:test, type:bugfix, type:deps (has '${type}')" ;;
esac
# The type picks verify's allow list, so it counts only when the label was
# last applied by someone who could push the change themselves.
setter=$(gh api --paginate "repos/${REPO}/issues/${issue}/timeline?per_page=100" \
  --jq ".[] | select(.event == \"labeled\" and .label.name == \"${type}\") | .actor.login" | tail -n1)
[ -n "$setter" ] || stop "no labeled event for ${type} on issue ${issue}"
# Bots and non-collaborators get a 404 here. maintain reads as write.
perm=$(gh api "repos/${REPO}/collaborators/${setter}/permission" --jq .permission 2> /dev/null) || perm=none
case $perm in
  admin | write) ;;
  *) stop "${type} on issue ${issue} was last applied by ${setter}, who has ${perm} access, not write" ;;
esac

# HTML comments are cut, as the factory's gate does, so the reviewer reads
# what a maintainer sees.
jq -r '.[0] | "# \(.title)\n\n\(.body // "" | gsub("<!--[\\s\\S]*?-->"; "") | gsub("<!--[\\s\\S]*$"; ""))"' \
  "$OUT/issues.json" > "$OUT/task.md"

echo "PR ${PR} (issue ${issue}, ${type} applied by ${setter}): ${base}..${head}"
out go true
out pr "$PR"
out issue "$issue"
out type "$type"
out head-sha "$head"
out head-ref "$ref"
out base-sha "$base"
