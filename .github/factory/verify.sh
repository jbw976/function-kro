#!/usr/bin/env bash
# verify.sh: checks an agent's diff on a clean checkout. No agent, no secret.
#
# Env: TYPE, TARGET (checkout of the base commit), RESULT (the agent run's
# result.json), DIFF, VERDICT (path to write verdict.json), GOMODCACHE (shared,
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
# - Text the agent controls (paths, file content, build and test output) is
#   printed only between hold and release, so the runner parses no workflow
#   command from it. Our own reasons hold only characters that can't form one.
set -uo pipefail

reasons=()
declare -A checks
declare -A tails
logdir=$(mktemp -d)

out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }
stop_token=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
hold() { echo "::stop-commands::${stop_token}"; }
release() { echo "::${stop_token}::"; }

finish() {
  local pass=true k c='{}' t='{}'
  [ "${#reasons[@]}" -eq 0 ] || pass=false
  {
    echo "### verify: $([ "$pass" = true ] && echo passed || echo failed)"
    echo
    for k in "${!checks[@]}"; do echo "- ${k}: ${checks[$k]}"; done
    for r in "${reasons[@]}"; do echo "- not done: ${r}"; done
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  for k in "${!checks[@]}"; do c=$(jq -c --arg k "$k" --arg v "${checks[$k]}" '. + {($k): $v}' <<< "$c"); done
  for k in "${!tails[@]}"; do t=$(jq -c --arg k "$k" --arg v "${tails[$k]}" '. + {($k): $v}' <<< "$t"); done
  # output holds the end of each failed check's log, for whoever opens the
  # verdict artifact. It's PR-controlled text, so nothing prints it.
  jq -n --argjson pass "$pass" --arg type "$TYPE" \
    --argjson checks "$c" --argjson output "$t" \
    --args '{pass: $pass, type: $type, checks: $checks, reasons: $ARGS.positional, output: $output}' \
    "${reasons[@]}" > "$VERDICT"
  jq 'del(.output)' "$VERDICT"
  out pass "$pass"
  [ "$pass" = true ]
  exit $?
}
not_done() { echo "::error::$*"; reasons+=("$*"); }
# Nothing to check: no finished result, no diff, or one that doesn't apply.
stop_now() { not_done "$*"; finish; }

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
  hold
  cat "$logdir/$name.log"
  release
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
  stop_now "the agent didn't finish ($(jq -r '"exit \(.exit_code), subtype \(.subtype), is_error \(.is_error)"' "$RESULT" 2> /dev/null || echo "no result.json"))"
fi
[ -s "$DIFF" ] || stop_now "empty diff"
# The base's lint config, found before the diff is applied. The diff can't add
# another (path rules below), and lint is pointed at this one explicitly.
lint_config=$(git -C "$TARGET" ls-files ':(glob).golangci.*' | head -n1)
git -C "$TARGET" update-index -q --refresh || true
hold
git -C "$TARGET" apply --index "$DIFF"
rc=$?
release
[ "$rc" = 0 ] || stop_now "the diff doesn't apply to the base commit"

# tdiff reads the staged change as plain text whatever attributes say, so no
# .gitattributes can render a Go file as binary or run a diff driver.
empty_tree=$(git -C "$TARGET" hash-object -t tree /dev/null)
tdiff() {
  git -C "$TARGET" -c core.attributesFile=/dev/null --attr-source="$empty_tree" \
    diff --cached --text --no-ext-diff --no-textconv "$@"
}

# Path rules: an allow list per type, read with -z so no path is quoted or
# split. --raw gives each path's old and new mode and its status, and
# --no-renames lists both sides of a rename. Any rejection here ends verify
# before anything builds.
#   everything: only [A-Za-z0-9._/-] in a path; no symlink, submodule or type
#     change; nothing under .github/ or .claude/, and no AGENTS.md, CLAUDE.md,
#     CLAUDE.local.md, GEMINI.md, REVIEW.md, .gitattributes, .gitignore or
#     .golangci.* at any depth, in any letter case
#   type:test:   *_test.go, testdata/**
#   type:bugfix and type:deps: *.go, testdata/**, patches/v*_PATCHES.md,
#     patches/UPSTREAM_DIFFERENCES.md, package/input/*.yaml, go.sum, and
#     go.mod with only lines of a require directive added or removed. No
#     .go file that has a //go:generate line, or (unless it's a generated
#     zz_generated.*.go) a //go:build constraint, in the base: those decide
#     what go generate runs. The generated check proves the generated files
#     match a regeneration. A replace could make the checks run code from the
#     diff, and an ignore drops directories from ./..., so neither (nor any
#     other directive) may change. The other patches docs hold rules the
#     reviewer reads.
# The rules read the change and base files from saved files with grep -a, and
# a read that fails counts as a match, so neither a large diff, a NUL byte nor
# an error lets a rule pass.
# gomod_outside_require <diff>: reads go.mod's diff, taken with the whole
# file as context, and prints each added (+N) or removed (-N) line that isn't
# part of a require directive, judged against the file it belongs to. Blank
# lines may change anywhere: go mod tidy adds one before a new block. An added
# line with anything but tab and printable ASCII counts too: Go's lexer skips
# a carriage return as space, so "\r)" would end a block for Go but not here.
gomod_outside_require() {
  awk '
    function part(st, l) { return st || l ~ /^[ \t]*require([ \t(]|$)/ }
    function after(st, l) {
      if (st) return l !~ /^[ \t]*\)/
      return l ~ /^[ \t]*require[ \t]*\([ \t\r]*(\/\/.*)?$/
    }
    /^@@/ { body = 1; next }
    !body { next }
    {
      c = substr($0, 1, 1); l = substr($0, 2)
      blank = l ~ /^[ \t\r]*$/
      if (c == " ") { o = after(o, l); n = after(n, l); on++; nn++ }
      else if (c == "-") { on++; if (!part(o, l) && !blank) bad = bad " -" on; o = after(o, l) }
      else if (c == "+") {
        nn++
        if ((!part(n, l) && !blank) || l ~ /[^\t -~]/) bad = bad " +" nn
        n = after(n, l)
      }
    }
    END { sub(/^ /, "", bad); print bad }
  ' "$1"
}
echo "changed paths:"
tdiff --raw -z --no-renames HEAD > "$logdir/paths.z" || not_done "reading the changed paths failed"
while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
  read -r old_mode new_mode _ _ status <<< "${meta#:}"
  if [[ ! $path =~ ^[A-Za-z0-9._/-]+$ ]]; then
    not_done "path with a character outside [A-Za-z0-9._/-]: $(printf '%s' "$path" | tr -c 'A-Za-z0-9._/-' '?')"
    continue
  fi
  echo "${status} ${path}"
  case "$status $old_mode $new_mode" in
    T* | *" 120000"* | *" 160000"*) not_done "symlink, submodule or type change: ${path}"; continue ;;
  esac
  # Agents read instruction files like AGENTS.md, CLAUDE.md, CLAUDE.local.md,
  # GEMINI.md and REVIEW.md from whatever checkout they run in, and our
  # reviewer runs in the PR's, so a PR must not touch any of them, at any
  # depth or in any letter case.
  lower=${path,,}
  if [[ /$lower =~ /(\.github|\.claude)/ || /$lower =~ /(agents\.md|claude\.md|claude\.local\.md|gemini\.md|review\.md|\.gitattributes|\.gitignore|\.golangci\.[^/]*)$ ]]; then
    not_done "path the agent may not touch: ${path}"
    continue
  fi
  case $TYPE in
    type:test) [[ $path =~ _test\.go$ || /$path =~ /testdata/ ]] ;;
    type:bugfix | type:deps)
      [[ $path =~ \.go$ || /$path =~ /testdata/ || $path =~ ^patches/(v[A-Za-z0-9._-]*_PATCHES|UPSTREAM_DIFFERENCES)\.md$ ||
        $path =~ ^package/input/[^/]+\.yaml$ || $path =~ ^go\.(mod|sum)$ ]]
      ;;
    *) false ;;
  esac || { not_done "${TYPE} may not change ${path}"; continue; }
  if [ "$path" = go.mod ]; then
    rc=0
    tdiff -U999999 HEAD -- go.mod > "$logdir/gomod.diff" || rc=2
    [ "$rc" != 0 ] || outside=$(gomod_outside_require "$logdir/gomod.diff") || rc=2
    if [ "$rc" != 0 ]; then
      not_done "reading the go.mod change failed"
    elif [ -n "$outside" ]; then
      not_done "${TYPE} may only change require lines in go.mod, and these changed lines are outside a require directive or hold a character other than tab and printable ASCII (-old +new line numbers): ${outside}"
    fi
  fi
  if [ "$TYPE" != type:test ] && [[ $path =~ \.go$ ]] && [ "$old_mode" != 000000 ]; then
    rule='^//go:(generate|build)'
    [[ $path =~ (^|/)zz_generated\.[^/]*\.go$ ]] && rule='^//go:generate'
    rc=0
    git -C "$TARGET" show "HEAD:${path}" > "$logdir/base-file" || rc=2
    [ "$rc" != 0 ] || { grep -aqE "$rule" "$logdir/base-file"; rc=$?; }
    [ "$rc" = 1 ] || not_done "${TYPE} may not change ${path}: it has a //go:generate line or a //go:build constraint"
  fi
done < "$logdir/paths.z"
# go generate runs only the base's directives, so the generated-code check
# compares against the tools the repo already uses. Only .go files hold
# directives. Diff headers can't match: paths can't hold a colon.
rc=0
tdiff HEAD -- '*.go' > "$logdir/change.diff" || rc=2
[ "$rc" != 0 ] || { grep -aqE '^[-+].*//go:generate' "$logdir/change.diff"; rc=$?; }
[ "$rc" = 1 ] || not_done "adds, changes or removes a //go:generate line (or the change couldn't be read)"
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
hold
rc=0
(cd "$TARGET" && go mod download && go list -e -deps -test -tags generate ./... > /dev/null) || rc=$?
release
[ "$rc" = 0 ] || not_done "downloading modules failed"
echo "::endgroup::"
[ "${#reasons[@]}" -eq 0 ] || finish

# Checks that execute code: each as verifier, in its own copy.

# The second half of check-diff: go generate in a copy, then compare the copy
# with the tree we hold. diff runs as root only to read the verifier's files;
# it doesn't follow symlinks.
echo "::group::generated"
rc=0
as_verifier generated "$TARGET" go generate ./... || rc=$?
if [ "$rc" = 0 ]; then
  # shellcheck disable=SC2024 # as above, the output file stays runner-owned
  sudo timeout 300 diff -rq --no-dereference -x .git "$TARGET" /tmp/verify-generated/src > "$logdir/generated.diff" 2>&1 || rc=$?
  cat "$logdir/generated.diff" >> "$logdir/generated.log"
fi
hold
cat "$logdir/generated.log"
release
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
    # The base's go.mod can name other versions than the change's, and the
    # verifier can't download, so the base's modules go into the cache too.
    # The base's go.mod is trusted, and listing packages runs no code.
    hold
    rc=0
    (cd "$base" && go mod download && go list -e -deps -test "${pkgs[@]}" > /dev/null) || rc=$?
    release
    [ "$rc" = 0 ] || not_done "downloading the base commit's modules failed"
    as_verifier bugfix-base "$base" go test -json -count=1 -run "^(${tests})\$" "${pkgs[@]}" || true
    hold
    text_of "$logdir/bugfix-base.log" | tee "$logdir/bugfix-base.txt"
    release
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
hold
text_of "$logdir/test.log" | tee "$logdir/test.txt"
release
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
