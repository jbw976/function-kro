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
# could start a workflow command anywhere in the line (#, [) is replaced.
stop() {
  echo "::notice::Not checking: $(printf '%s' "$*" | tr -c "A-Za-z0-9 ._/,:()'-" '?')"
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

# The issue the PR closes decides the task type, and so verify's allow list.
# Copilot writes the PR body that names it, so it counts only when it's an
# issue in this repo that was assigned to Copilot.
# shellcheck disable=SC2016 # GraphQL variables, not shell
gh api graphql -F n="$PR" -f o="${REPO%%/*}" -f r="${REPO##*/}" -f query='
  query($o: String!, $r: String!, $n: Int!) {
    repository(owner: $o, name: $r) { pullRequest(number: $n) {
      closingIssuesReferences(first: 2) { nodes {
        number repository { nameWithOwner } assignees(first: 20) { nodes { login } }
      } }
    } }
  }' --jq '.data.repository.pullRequest.closingIssuesReferences.nodes' > "$OUT/closing.json"
[ "$(jq length "$OUT/closing.json")" = 1 ] || stop "PR ${PR} must close exactly one issue"
issue=$(jq -r '.[0].number' "$OUT/closing.json")
jq -e --arg r "$REPO" '.[0].repository.nameWithOwner | ascii_downcase == ($r | ascii_downcase)' "$OUT/closing.json" > /dev/null \
  || stop "the issue PR ${PR} closes isn't in ${REPO}"
jq -e '[.[0].assignees.nodes[].login] | index("Copilot")' "$OUT/closing.json" > /dev/null \
  || stop "issue ${issue} isn't assigned to Copilot"

# shellcheck disable=SC2016 # GraphQL variables, not shell
gh api graphql -F n="$issue" -f o="${REPO%%/*}" -f r="${REPO##*/}" -f query='
  query($o: String!, $r: String!, $n: Int!) {
    repository(owner: $o, name: $r) { issue(number: $n) {
      title body author { login }
      labels(first: 100) { nodes { name } }
      timelineItems(last: 100, itemTypes: [LABELED_EVENT, RENAMED_TITLE_EVENT]) {
        totalCount
        nodes {
          __typename
          ... on LabeledEvent { createdAt actor { login } label { name } }
          ... on RenamedTitleEvent { createdAt actor { login } }
        }
      }
      userContentEdits(last: 100) { totalCount nodes { editedAt editor { login } } }
    } }
  }' --jq '.data.repository.issue' > "$OUT/issue.json"
# More history than one page means we can't see every edit, so we don't guess.
for c in timelineItems userContentEdits; do
  [ "$(jq ".${c}.totalCount" "$OUT/issue.json")" -le 100 ] || stop "issue ${issue} has more than 100 ${c}, too many to check"
done
type=$(jq -r '[.labels.nodes[].name | select(startswith("type:"))] | join(",")' "$OUT/issue.json")
case $type in
  type:test | type:bugfix | type:deps) ;;
  *) stop "issue ${issue} needs exactly one of type:test, type:bugfix, type:deps (has '${type}')" ;;
esac

# need_write <login> <what>: stops unless <login> has admin or write access
# (maintain reads as write). A 404 means a bot, a deleted account or someone
# who isn't a user; any other failure means we couldn't tell.
declare -A access
need_write() {
  local u=$1 p
  if [ -z "$u" ]; then
    p=none
  elif [ -n "${access[$u]:-}" ]; then
    p=${access[$u]}
  elif p=$(gh api "repos/${REPO}/collaborators/${u}/permission" --jq .permission 2> "$OUT/access.err"); then
    :
  elif grep -q 'HTTP 404' "$OUT/access.err"; then
    p=none
  else
    p=unknown
  fi
  [ -z "$u" ] || access[$u]=$p
  case $p in
    admin | write) ;;
    unknown) stop "${2} by ${u}, and reading ${u}'s access to ${REPO} failed" ;;
    none) stop "${2} by ${u:-a deleted account}, who has no access to ${REPO}" ;;
    *) stop "${2} by ${u}, who has ${p} access, not write" ;;
  esac
}

# The type is the approval: whoever set it last, whoever wrote the issue, and
# whoever changed its title or body after that all need write access, or a
# stranger could pick the allow list or swap the task the reviewer reads.
label_at=$(jq -r --arg l "$type" '[.timelineItems.nodes[] | select(.__typename == "LabeledEvent" and .label.name == $l)] | last | .createdAt // empty' "$OUT/issue.json")
setter=$(jq -r --arg l "$type" '[.timelineItems.nodes[] | select(.__typename == "LabeledEvent" and .label.name == $l)] | last | .actor.login // empty' "$OUT/issue.json")
[ -n "$label_at" ] || stop "no labeled event for ${type} on issue ${issue}"
need_write "$setter" "${type} on issue ${issue} was last applied"
need_write "$(jq -r '.author.login // empty' "$OUT/issue.json")" "issue ${issue} was written"
while IFS=$'\t' read -r at who; do
  need_write "$who" "issue ${issue} was changed at ${at}, after ${type} was applied,"
done < <(jq -r --arg t "$label_at" '
  ([.userContentEdits.nodes[] | {at: .editedAt, who: (.editor.login // "")}]
   + [.timelineItems.nodes[] | select(.__typename == "RenamedTitleEvent") | {at: .createdAt, who: (.actor.login // "")}])
  | .[] | select(.at > $t) | [.at, .who] | @tsv' "$OUT/issue.json")

# HTML comments are cut, so the reviewer reads what a maintainer sees.
jq -r '"# \(.title)\n\n\(.body // "" | gsub("<!--[\\s\\S]*?-->"; "") | gsub("<!--[\\s\\S]*$"; ""))"' \
  "$OUT/issue.json" > "$OUT/task.md"

echo "PR ${PR} (issue ${issue}, ${type} applied by ${setter}): ${base}..${head}"
out go true
out pr "$PR"
out issue "$issue"
out type "$type"
out head-sha "$head"
out head-ref "$ref"
out base-sha "$base"
