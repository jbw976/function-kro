#!/usr/bin/env bash
# gate.sh: decides whether an agent-ready issue may start a run, and writes the
# only text the agent will see about it.
#
# Env: GH_TOKEN (issues: read), REPO (owner/name), ISSUE (number), OUT (dir
# for task.md), GATE_AS (optional: check this login as if it had applied the
# label, then stop; for testing the refusal path), GITHUB_OUTPUT.
#
# Everything is read from the API at run time, never from the event payload:
# who wrote the issue, who applied agent-ready, who edited the body or title
# after that, and which comments come from people we trust. "Trusted" means
# write access or higher on this repo.
set -euo pipefail

owner=${REPO%/*}
name=${REPO#*/}
mkdir -p "$OUT"
out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }

stop() {
  echo "::error::Gate refused issue #${ISSUE}: $*"
  echo "Gate refused issue #${ISSUE}: $*" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  exit 1
}

# trusted <login> checks write access or higher, once per login. The legacy
# permission field folds maintain into write and triage into read, so triage
# (which can apply labels) doesn't pass. A non-collaborator gets a 404 or
# read, and both fail.
declare -A seen
trusted() {
  local u=$1 p
  [ -n "$u" ] && [ "$u" != null ] || return 1
  if [ -z "${seen[$u]:-}" ]; then
    p=$(gh api "repos/${REPO}/collaborators/${u}/permission" --jq .permission 2>/dev/null || echo none)
    seen[$u]=$p
    echo "permission of ${u}: ${p}" >&2
  fi
  case ${seen[$u]} in
    admin | write) return 0 ;;
    *) return 1 ;;
  esac
}

# shellcheck disable=SC2016 # GraphQL variables, not shell
query='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    issue(number: $number) {
      state title body createdAt author { login }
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
      comments(first: 100) {
        totalCount
        nodes { createdAt lastEditedAt body author { login } editor { login } }
      }
    }
  }
}'
issue_json=$OUT/issue.json
gh api graphql -f query="$query" -F owner="$owner" -F name="$name" -F number="$ISSUE" --jq .data.repository.issue > "$issue_json"

[ "$(jq -r .state "$issue_json")" = OPEN ] || stop "the issue isn't open"
jq -e '[.labels.nodes[].name] | index("agent-ready")' "$issue_json" > /dev/null || stop "agent-ready isn't on the issue"

# More history than one page means we can't see every edit, so we don't guess.
for c in timelineItems userContentEdits comments; do
  [ "$(jq ".${c}.totalCount" "$issue_json")" -le 100 ] || stop "more than 100 ${c}, too many to check"
done

# The most recent agent-ready label is the approval that counts.
label_at=$(jq -r '[.timelineItems.nodes[] | select(.__typename == "LabeledEvent" and .label.name == "agent-ready")] | last | .createdAt // empty' "$issue_json")
labeler=$(jq -r '[.timelineItems.nodes[] | select(.__typename == "LabeledEvent" and .label.name == "agent-ready")] | last | .actor.login // empty' "$issue_json")
[ -n "$label_at" ] || stop "no agent-ready label event in the timeline"
if [ -n "${GATE_AS:-}" ]; then
  echo "Test mode: checking ${GATE_AS} in place of ${labeler}, who applied the label."
  labeler=$GATE_AS
fi
echo "agent-ready applied by ${labeler} at ${label_at}"
trusted "$labeler" || stop "agent-ready was applied by ${labeler}, who doesn't have write access"
author=$(jq -r '.author.login // empty' "$issue_json")
trusted "$author" || stop "the issue was written by ${author:-a deleted account}, who doesn't have write access"

# A body or title change after the approval has to come from someone trusted,
# or a stranger could swap the task once a maintainer approved it.
while IFS=$'\t' read -r at who; do
  trusted "$who" || stop "changed at ${at} by ${who:-a deleted account}, after agent-ready, without write access"
done < <(jq -r --arg t "$label_at" '
  ([.userContentEdits.nodes[] | {at: .editedAt, who: (.editor.login // "")}]
   + [.timelineItems.nodes[] | select(.__typename == "RenamedTitleEvent") | {at: .createdAt, who: (.actor.login // "")}])
  | .[] | select(.at > $t) | [.at, .who] | @tsv' "$issue_json")

types=$(jq -r '[.labels.nodes[].name | select(startswith("type:"))] | join(",")' "$issue_json")
case $types in
  type:test | type:bugfix | type:deps) ;;
  "") stop "no type label (type:test, type:bugfix or type:deps)" ;;
  *) stop "type labels ${types}: need exactly one of type:test, type:bugfix, type:deps" ;;
esac
# The type decides which checks apply, so whoever set it has to pass the same
# check as the approver. Triage can apply labels without having write access.
typer=$(jq -r --arg l "$types" '[.timelineItems.nodes[] | select(.__typename == "LabeledEvent" and .label.name == $l)] | last | .actor.login // empty' "$issue_json")
trusted "$typer" || stop "${types} was applied by ${typer:-nobody we can see}, who doesn't have write access"

if [ -n "${GATE_AS:-}" ]; then
  echo "Test mode: ${GATE_AS} passes the gate. Stopping here."
  exit 0
fi

# The task: the body, which the maintainer approved with the label, and only
# the comments whose author and last editor are trusted. HTML comments are
# cut, an unclosed one to the end, because GitHub doesn't show them: the
# agent reads only what the approving maintainer could see.
visible='def visible: gsub("<!--[\\s\\S]*?-->"; "") | gsub("<!--[\\s\\S]*$"; "");'
task=$OUT/task.md
{
  printf '# %s\n\n%s\n' "$(jq -r .title "$issue_json")" "$(jq -r "$visible"' .body // "" | visible' "$issue_json")"
  while IFS= read -r c; do
    author=$(jq -r '.author.login // ""' <<< "$c")
    editor=$(jq -r '.editor.login // ""' <<< "$c")
    if trusted "$author" && { [ -z "$editor" ] || trusted "$editor"; }; then
      printf '\n## Comment from %s\n\n%s\n' "$author" "$(jq -r "$visible"' .body | visible' <<< "$c")"
    else
      echo "left out a comment by ${author:-a deleted account}" >&2
    fi
  done < <(jq -c '.comments.nodes[]' "$issue_json")
} > "$task"

# Where the work starts: main, or for type:deps the Renovate PR's head.
base_repo=$REPO
base_sha=$(gh api "repos/${REPO}/git/ref/heads/main" --jq .object.sha)
deps_failing=""
if [ "$types" = type:deps ]; then
  parent=$(gh api "repos/${REPO}" --jq '.parent.full_name // .full_name')
  pr=$(grep -oE "https://github.com/${parent}/pull/[0-9]+" "$task" | head -n1 || true)
  [ -n "$pr" ] || stop "type:deps needs a link to a ${parent} Renovate PR in the issue"
  gh api "repos/${parent}/pulls/${pr##*/}" > "$OUT/pr.json"
  [ "$(jq -r .user.login "$OUT/pr.json")" = "renovate[bot]" ] || stop "${pr} isn't a Renovate PR"
  [ "$(jq -r .state "$OUT/pr.json")" = open ] || stop "${pr} isn't open"
  base_repo=$(jq -r .head.repo.full_name "$OUT/pr.json")
  base_sha=$(jq -r .head.sha "$OUT/pr.json")
  deps_failing=$(gh api "repos/${parent}/commits/${base_sha}/check-runs?per_page=100" \
    --jq '[.check_runs[] | select(.conclusion == "failure") | .name] | unique | join(",")')
  [ -n "$deps_failing" ] || stop "${pr} has no failing check to fix"
fi

echo "type=${types} base=${base_repo}@${base_sha} deps_failing=${deps_failing}"
out type "$types"
out base-repo "$base_repo"
out base-sha "$base_sha"
out deps-failing "$deps_failing"
out go true
