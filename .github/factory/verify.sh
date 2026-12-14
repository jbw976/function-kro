#!/usr/bin/env bash
# verify.sh: checks an agent's diff on a clean checkout. No agent, no secret.
#
# Env: TYPE, TARGET (checkout of the base commit), RESULT (the agent run's
# result.json), DIFF, DEPS_FAILING (type:deps: comma list of the Renovate PR's
# failing checks), VERDICT (path to write verdict.json), GITHUB_STEP_SUMMARY.
#
# The path rules run before any of the agent's code does. The checks that run
# its code (build, test, lint, generate) all run, so one report shows every
# failure.
set -uo pipefail

reasons=()
declare -A checks

finish() {
  local pass=true
  [ "${#reasons[@]}" -eq 0 ] || pass=false
  {
    echo "### verify: $([ "$pass" = true ] && echo passed || echo failed)"
    echo
    for k in "${!checks[@]}"; do echo "- ${k}: ${checks[$k]}"; done
    for r in "${reasons[@]}"; do echo "- not done: ${r}"; done
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  local c='{}' k
  for k in "${!checks[@]}"; do c=$(jq -c --arg k "$k" --arg v "${checks[$k]}" '. + {($k): $v}' <<< "$c"); done
  jq -n --argjson pass "$pass" --arg type "$TYPE" --argjson checks "$c" \
    --args '{pass: $pass, type: $type, checks: $checks, reasons: $ARGS.positional}' "${reasons[@]}" > "$VERDICT"
  cat "$VERDICT"
  [ "$pass" = true ]
  exit $?
}
not_done() { echo "::error::$*"; reasons+=("$*"); }

# run_check <name> <command...> runs one check in the target and records it.
run_check() {
  local name=$1
  shift
  echo "::group::${name}"
  if (cd "$TARGET" && "$@"); then
    checks[$name]=pass
  else
    checks[$name]=fail
    not_done "${name} failed"
  fi
  echo "::endgroup::"
}

# A missing or unfinished result is never done, whatever else is there.
if ! jq -e '.finished == true' "$RESULT" > /dev/null 2>&1; then
  not_done "the agent didn't finish ($(jq -r '"exit \(.exit_code), subtype \(.subtype), is_error \(.is_error)"' "$RESULT" 2> /dev/null || echo "no result.json"))"
  finish
fi
if [ ! -s "$DIFF" ]; then
  not_done "empty diff"
  finish
fi
if ! git -C "$TARGET" apply --index "$DIFF"; then
  not_done "the diff doesn't apply to the base commit"
  finish
fi

# Path rules. --no-renames lists both sides of a rename.
paths=$(git -C "$TARGET" diff --cached --name-only --no-renames HEAD)
echo "changed paths:"
echo "$paths"
bad=$(grep -E '^\.github/|(^|/)\.claude/|(^|/)(AGENTS|CLAUDE)\.md$' <<< "$paths" || true)
[ -z "$bad" ] || not_done "changes paths the agent may not touch: $(tr '\n' ' ' <<< "$bad")"
# Symlinks and submodules could point a later step somewhere the path rules
# never looked.
if git -C "$TARGET" diff --cached --summary HEAD | grep -Eq 'mode 120000|mode 160000'; then
  not_done "adds a symlink or submodule"
fi
if [ "$TYPE" = type:test ]; then
  bad=$(grep -Ev '_test\.go$|(^|/)testdata/' <<< "$paths" || true)
  [ -z "$bad" ] || not_done "type:test may change only *_test.go and testdata/, but changes: $(tr '\n' ' ' <<< "$bad")"
fi
if [ "$TYPE" = type:deps ]; then
  # Our three checks are the CI jobs a Renovate PR fails on. A failing check
  # we can't rerun here can't be shown fixed.
  IFS=, read -ra failing <<< "$DEPS_FAILING"
  for c in "${failing[@]}"; do
    case $c in
      lint | check-diff | unit-test) ;;
      *) not_done "the Renovate PR's failing check ${c} isn't one verify can rerun" ;;
    esac
  done
fi
[ "${#reasons[@]}" -eq 0 ] || finish

# type:bugfix: the new or changed tests must fail on the base commit with only
# the test files applied, and pass with the whole change.
if [ "$TYPE" = type:bugfix ]; then
  tdiff=$(git -C "$TARGET" diff --cached -U0 HEAD -- '*_test.go')
  tests=$( {
    grep -oE '^\+func (Test[A-Za-z0-9_]*)\(' <<< "$tdiff" | sed -E 's/^\+func (Test[A-Za-z0-9_]*)\(/\1/'
    grep -oE '^@@ .* @@ func (Test[A-Za-z0-9_]*)\(' <<< "$tdiff" | sed -E 's/.*func (Test[A-Za-z0-9_]*)\(/\1/'
  } | sort -u | paste -sd '|')
  pkgs=$(git -C "$TARGET" diff --cached --name-only HEAD -- '*_test.go' | xargs -r -n1 dirname | sort -u | sed 's|^|./|')
  if [ -z "$tests" ]; then
    not_done "type:bugfix needs a new or changed Test function"
  else
    echo "bugfix tests: ${tests} in ${pkgs//$'\n'/ }"
    base=$(mktemp -d)
    git -C "$TARGET" worktree add --quiet --detach "$base" HEAD
    git -C "$TARGET" diff --cached --binary HEAD -- '*_test.go' '*testdata/*' > "$base.patch"
    git -C "$base" apply "$base.patch"
    echo "::group::bugfix tests on the base commit (must fail)"
    # shellcheck disable=SC2086 # one package per word
    if (cd "$base" && go test -count=1 -run "^(${tests})\$" $pkgs); then
      checks[bugfix-fails-on-base]=fail
      not_done "the new tests pass without the fix"
    else
      checks[bugfix-fails-on-base]=pass
    fi
    echo "::endgroup::"
    # shellcheck disable=SC2086 # one package per word
    run_check bugfix-passes-with-fix go test -count=1 -run "^(${tests})\$" $pkgs
  fi
fi

run_check build go build ./...
run_check test go test -count=1 ./...
run_check lint golangci-lint run
# Mirrors CI's check-diff job: the worktree must match the applied change.
run_check generated sh -c 'go mod tidy && go generate ./... && git diff --exit-code'

finish
