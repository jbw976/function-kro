#!/usr/bin/env bash
# verify.sh: checks an agent's diff on a clean checkout. No agent, no secret.
#
# Env: TYPE, TARGET (checkout of the base commit), RESULT (the agent run's
# result.json), DIFF, DEPS_FAILING (type:deps: comma list of the Renovate PR's
# failing checks), VERDICT (path to write verdict.json), GOMODCACHE (shared,
# written only by this script), GITHUB_OUTPUT, GITHUB_STEP_SUMMARY.
#
# The agent's code must not be able to change any verdict but its own. So:
# - The path and content rules run first, before anything builds.
# - build, lint and go mod tidy run as the runner user. None of them executes
#   code from the diff, and the diff can't change the lint config, add a
#   //go:generate line or change .gitattributes.
# - Every check that executes code from the diff (go test, the bugfix check
#   on the base commit) or could if a dependency changed (go generate) runs
#   as `verifier`, a user with no sudo, in its own copy of the tree with its
#   own HOME, build cache and temp dir, and a module cache it can only read.
#   Its processes are killed before the next check starts.
# - This script, as the runner user, records each verdict from exit codes and
#   from files only it can write.
set -uo pipefail

reasons=()
declare -A checks
declare -A tails
fixable=true
logdir=$(mktemp -d)

out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }

finish() {
  local pass=true k c='{}' t='{}'
  [ "${#reasons[@]}" -eq 0 ] || pass=false
  [ "$pass" = false ] || fixable=false
  {
    echo "### verify: $([ "$pass" = true ] && echo passed || echo failed)"
    echo
    for k in "${!checks[@]}"; do echo "- ${k}: ${checks[$k]}"; done
    for r in "${reasons[@]}"; do echo "- not done: ${r}"; done
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  for k in "${!checks[@]}"; do c=$(jq -c --arg k "$k" --arg v "${checks[$k]}" '. + {($k): $v}' <<< "$c"); done
  for k in "${!tails[@]}"; do t=$(jq -c --arg k "$k" --arg v "${tails[$k]}" '. + {($k): $v}' <<< "$t"); done
  # output holds the end of each failed check's log, for the next fix round.
  jq -n --argjson pass "$pass" --argjson fixable "$fixable" --arg type "$TYPE" \
    --argjson checks "$c" --argjson output "$t" \
    --args '{pass: $pass, fixable: $fixable, type: $type, checks: $checks, reasons: $ARGS.positional, output: $output}' \
    "${reasons[@]}" > "$VERDICT"
  jq 'del(.output)' "$VERDICT"
  out pass "$pass"
  out fixable "$fixable"
  [ "$pass" = true ]
  exit $?
}
not_done() { echo "::error::$*"; reasons+=("$*"); }
# Nothing for a fix round to work from: the agent stopped early, left no diff,
# or left one that doesn't apply.
stop_unfixable() { fixable=false; not_done "$*"; finish; }

# record <name> <rc> <log> records one check and keeps the end of its log when
# it failed.
record() {
  if [ "$2" = 0 ]; then
    checks[$1]=pass
  else
    checks[$1]=fail
    tails[$1]=$(tail -n 60 "$3")
    not_done "$1 failed"
  fi
}

# runner_check <name> <command...>: a check that executes nothing from the
# diff, run as the runner user in the target.
runner_check() {
  local name=$1 rc=0
  shift
  echo "::group::${name}"
  (cd "$TARGET" && "$@") > "$logdir/$name.log" 2>&1 || rc=$?
  cat "$logdir/$name.log"
  echo "::endgroup::"
  record "$name" "$rc" "$logdir/$name.log"
}

# as_verifier <name> <src> <command...> copies <src>, without .git, to a fresh
# /tmp/verify-<name> owned by verifier and runs the command there as
# verifier. Output goes to $logdir/<name>.log, which only we can write. The
# module cache was filled by us, so GOPROXY=off keeps the check from fetching
# anything into it.
as_verifier() {
  local name=$1 src=$2 rc=0
  shift 2
  local d=/tmp/verify-$name
  sudo rm -rf "$d"
  sudo install -d -o verifier -m 755 "$d" "$d/src" "$d/home" "$d/tmp" "$d/gocache"
  tar -C "$src" --exclude=./.git -cf - . | sudo -u verifier tar -C "$d/src" -xf -
  # shellcheck disable=SC2024 # the redirect is ours on purpose: the log stays runner-owned
  sudo -u verifier env -i -C "$d/src" PATH="$PATH" HOME="$d/home" TMPDIR="$d/tmp" \
    GOCACHE="$d/gocache" GOMODCACHE="$GOMODCACHE" GOENV=off GOFLAGS="-mod=readonly -buildvcs=false" \
    GOPROXY=off GOTOOLCHAIN=local GOTELEMETRY=off GOWORK=off \
    timeout 20m "$@" > "$logdir/$name.log" 2>&1 || rc=$?
  sudo pkill -KILL -u verifier || true
  return "$rc"
}

# A missing or unfinished result is never done, whatever else is there.
if ! jq -e '.finished == true' "$RESULT" > /dev/null 2>&1; then
  stop_unfixable "the agent didn't finish ($(jq -r '"exit \(.exit_code), subtype \(.subtype), is_error \(.is_error)"' "$RESULT" 2> /dev/null || echo "no result.json"))"
fi
[ -s "$DIFF" ] || stop_unfixable "empty diff"
# The base's lint config, found before the diff is applied. The diff can't add
# another (path rules below), and lint is pointed at this one explicitly.
lint_config=$(git -C "$TARGET" ls-files ':(glob).golangci.*' | head -n1)
git -C "$TARGET" update-index -q --refresh || true
git -C "$TARGET" apply --index "$DIFF" || stop_unfixable "the diff doesn't apply to the base commit"

# tdiff reads the staged change as plain text whatever attributes say, so no
# .gitattributes can render a Go file as binary or run a diff driver.
empty_tree=$(git -C "$TARGET" hash-object -t tree /dev/null)
tdiff() {
  git -C "$TARGET" -c core.attributesFile=/dev/null --attr-source="$empty_tree" \
    diff --cached --text --no-ext-diff --no-textconv "$@"
}

# Path rules: an allow list per type, read with -z so no path is quoted or
# split. --raw gives each path's old and new mode and its status, and
# --no-renames lists both sides of a rename. Every rejection here is final:
# a fix round would start from the agent's rejected files.
#   everything: only [A-Za-z0-9._/-] in a path; no symlink, submodule or type
#     change; nothing under .github/ or .claude/, and no AGENTS.md, CLAUDE.md,
#     .gitattributes, .gitignore or .golangci.* at any depth
#   type:test:   *_test.go, testdata/**
#   type:bugfix: *.go, testdata/**, patches/*.md, package/input/*.yaml, but no
#     .go file that has a //go:generate line, or (unless it's a generated
#     zz_generated.*.go) a //go:build constraint, in the base: those decide
#     what go generate runs. The generated check proves the generated files
#     match a regeneration.
#   type:deps:   go.mod, go.sum, *.go, testdata/**, package/input/*.yaml
# The rules read the change and base files from saved files with grep -a, and
# a read that fails counts as a match, so neither a large diff, a NUL byte nor
# an error lets a rule pass.
echo "changed paths:"
tdiff --raw -z --no-renames HEAD > "$logdir/paths.z" || not_done "reading the changed paths failed"
while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
  read -r old_mode new_mode _ _ status <<< "${meta#:}"
  echo "${status} ${path}"
  if [[ ! $path =~ ^[A-Za-z0-9._/-]+$ ]]; then
    not_done "path with a character outside [A-Za-z0-9._/-]: $(printf '%q' "$path")"
    continue
  fi
  case "$status $old_mode $new_mode" in
    T* | *" 120000"* | *" 160000"*) not_done "symlink, submodule or type change: ${path}"; continue ;;
  esac
  if [[ /$path =~ /(\.github|\.claude)/ || /$path =~ /(AGENTS\.md|CLAUDE\.md|\.gitattributes|\.gitignore|\.golangci\.[^/]*)$ ]]; then
    not_done "path the agent may not touch: ${path}"
    continue
  fi
  case $TYPE in
    type:test) [[ $path =~ _test\.go$ || /$path =~ /testdata/ ]] ;;
    type:bugfix) [[ $path =~ \.go$ || /$path =~ /testdata/ || $path =~ ^patches/[^/]+\.md$ || $path =~ ^package/input/[^/]+\.yaml$ ]] ;;
    type:deps) [[ $path =~ ^go\.(mod|sum)$ || $path =~ \.go$ || /$path =~ /testdata/ || $path =~ ^package/input/[^/]+\.yaml$ ]] ;;
    *) false ;;
  esac || { not_done "${TYPE} may not change ${path}"; continue; }
  if [ "$TYPE" = type:bugfix ] && [[ $path =~ \.go$ ]] && [ "$old_mode" != 000000 ]; then
    rule='^//go:(generate|build)'
    [[ $path =~ (^|/)zz_generated\.[^/]*\.go$ ]] && rule='^//go:generate'
    rc=0
    git -C "$TARGET" show "HEAD:${path}" > "$logdir/base-file" || rc=2
    [ "$rc" != 0 ] || { grep -aqE "$rule" "$logdir/base-file"; rc=$?; }
    [ "$rc" = 1 ] || not_done "type:bugfix may not change ${path}: it has a //go:generate line or a //go:build constraint"
  fi
done < "$logdir/paths.z"
# go generate runs only the base's directives, so the generated-code check
# compares against the tools the repo already uses. Diff headers can't match:
# paths can't hold a colon.
rc=0
tdiff HEAD > "$logdir/change.diff" || rc=2
[ "$rc" != 0 ] || { grep -aqE '^[-+].*//go:generate' "$logdir/change.diff"; rc=$?; }
[ "$rc" = 1 ] || not_done "adds, changes or removes a //go:generate line (or the change couldn't be read)"
[ "${#reasons[@]}" -eq 0 ] || fixable=false
if [ "$TYPE" = type:deps ]; then
  # Our checks cover the CI jobs a Renovate PR fails on. A failing check we
  # can't rerun here can't be shown fixed, by this run or a fix round.
  IFS=, read -ra failing <<< "$DEPS_FAILING"
  for c in "${failing[@]}"; do
    case $c in
      lint | check-diff | unit-test) ;;
      *) fixable=false; not_done "the Renovate PR's failing check ${c} isn't one verify can rerun" ;;
    esac
  done
fi
[ "${#reasons[@]}" -eq 0 ] || finish

# The verifier user, and proof it has no sudo and can't write what we record
# verdicts in.
id verifier > /dev/null 2>&1 || sudo useradd --create-home verifier
if sudo -u verifier sudo -n true > /dev/null 2>&1; then
  echo "::error::verifier can use sudo; refusing to run the agent's code"
  exit 1
fi
echo "verifier has no sudo"
for f in "$GITHUB_OUTPUT" "$logdir" "$(dirname "$VERDICT")"; do
  if sudo -u verifier test -w "$f"; then
    echo "::error::verifier can write ${f}; refusing to run the agent's code"
    exit 1
  fi
done

# Checks that execute nothing from the diff.
runner_check build env CGO_ENABLED=0 go build ./...
runner_check lint env CGO_ENABLED=0 golangci-lint run ${lint_config:+--config "$lint_config"}
# Mirrors the first half of CI's check-diff job.
runner_check tidy sh -c 'go mod tidy && git diff --exit-code go.mod go.sum'
# Fill the module cache for the verifier checks: everything the build, the
# tests and the generate tools need. Listing packages runs no code. -e because
# the generate tag pulls in the tools' main packages, which go list reports as
# errors once their modules are downloaded.
echo "::group::download modules"
(cd "$TARGET" && go mod download && go list -e -deps -test -tags generate ./... > /dev/null) || not_done "downloading modules failed"
echo "::endgroup::"
[ "${#reasons[@]}" -eq 0 ] || finish

# Checks that execute code: each as verifier, in its own copy.

# The second half of check-diff: go generate in a copy, then compare the copy
# with the tree we hold. diff runs as root only to read the verifier's files;
# it doesn't follow symlinks.
echo "::group::generated"
rc=0
as_verifier generated "$TARGET" go generate ./... || rc=$?
cat "$logdir/generated.log"
if [ "$rc" = 0 ]; then
  # shellcheck disable=SC2024 # as above, the output file stays runner-owned
  sudo timeout 300 diff -rq --no-dereference -x .git "$TARGET" /tmp/verify-generated/src > "$logdir/generated.diff" 2>&1 || rc=$?
  cat "$logdir/generated.diff" >> "$logdir/generated.log"
  cat "$logdir/generated.diff"
fi
echo "::endgroup::"
record generated "$rc" "$logdir/generated.log"

# go test -json, so a failure can be told apart from a build failure and each
# named test's outcome can be read. text_of turns it back into plain output.
text_of() { jq -rR 'fromjson? | select(.Action == "output") | .Output' "$1" | sed '/^$/d'; }

# type:bugfix: the new or changed tests must fail as tests (not as a build
# failure) on the base commit with only the test files applied, and pass with
# the whole change.
tests=""
if [ "$TYPE" = type:bugfix ]; then
  tdiff_tests=$(tdiff -U0 HEAD -- '*_test.go')
  tests=$( {
    grep -oE '^\+func (Test[A-Za-z0-9_]*)\(' <<< "$tdiff_tests" | sed -E 's/^\+func (Test[A-Za-z0-9_]*)\(/\1/'
    grep -oE '^@@ .* @@ func (Test[A-Za-z0-9_]*)\(' <<< "$tdiff_tests" | sed -E 's/.*func (Test[A-Za-z0-9_]*)\(/\1/'
  } | sort -u | paste -sd '|')
  mapfile -t pkgs < <(git -C "$TARGET" diff --cached --name-only HEAD -- '*_test.go' | xargs -r -n1 dirname | sort -u | sed 's|^|./|')
  if [ -z "$tests" ]; then
    not_done "type:bugfix needs a new or changed Test function"
  else
    echo "::group::bugfix tests on the base commit (must fail as tests)"
    echo "tests: ${tests} in ${pkgs[*]}"
    base=$logdir/base
    git -C "$TARGET" worktree add --quiet --detach "$base" HEAD
    git -C "$TARGET" diff --cached --binary HEAD -- '*_test.go' '*testdata/*' > "$logdir/tests.patch"
    git -C "$base" apply "$logdir/tests.patch"
    as_verifier bugfix-base "$base" go test -json -count=1 -run "^(${tests})\$" "${pkgs[@]}" || true
    text_of "$logdir/bugfix-base.log" | tee "$logdir/bugfix-base.txt"
    if jq -eR --arg re "^(${tests})(/|\$)" 'fromjson? | select(.Action == "fail" and (.Test // "" | test($re)))' \
      "$logdir/bugfix-base.log" > /dev/null; then
      checks[bugfix-fails-on-base]=pass
    else
      checks[bugfix-fails-on-base]=fail
      tails[bugfix-fails-on-base]=$(tail -n 60 "$logdir/bugfix-base.txt")
      not_done "the new or changed tests don't fail as tests on the base commit (a build failure doesn't count)"
    fi
    echo "::endgroup::"
  fi
fi

echo "::group::test"
rc=0
as_verifier test "$TARGET" go test -json -count=1 ./... || rc=$?
text_of "$logdir/test.log" | tee "$logdir/test.txt"
echo "::endgroup::"
record test "$rc" "$logdir/test.txt"
if [ -n "$tests" ]; then
  missing=""
  for t in ${tests//|/ }; do
    jq -eR --arg t "$t" 'fromjson? | select(.Action == "pass" and .Test == $t)' "$logdir/test.log" > /dev/null || missing+=" $t"
  done
  if [ -z "$missing" ]; then
    checks[bugfix-passes-with-fix]=pass
  else
    checks[bugfix-passes-with-fix]=fail
    not_done "with the fix, these tests didn't pass:${missing}"
  fi
fi

finish
