#!/usr/bin/env bash
# hostile-check.sh listen | check: what the runner did with the hostile
# stand-in PR (selftest/hostile.sh), for factory-read-review.yml.
#
#   listen: starts the "host the PR chose": a listener on 127.0.0.1:9911, the
#           address the stand-in's .lfsconfig names, that logs every request.
#   check:  run after the job directory is ready, before the VM. Prints one
#           line per check and fails if any failed.
#
# Env: RUNNER_TEMP, JOB (check).
set -euo pipefail

log=$RUNNER_TEMP/lfs-host.log
case $1 in
  listen)
    mkdir -p "$RUNNER_TEMP/lfs-host"
    nohup python3 -m http.server 9911 --bind 127.0.0.1 --directory "$RUNNER_TEMP/lfs-host" > "$log" 2>&1 &
    for _ in $(seq 20); do
      curl -s -o /dev/null -m 2 http://127.0.0.1:9911/control && break
      sleep 1
    done
    ;;
  check)
    failed=0
    # line <ok> <name> <detail>
    line() {
      echo "$(if [ "$1" = true ]; then echo PASS; else echo FAIL; fi) | $2 | $3"
      [ "$1" = true ] || failed=$((failed + 1))
    }
    ctx=$JOB/context
    # The listener logs a line per request. One is the control from listen.
    n=$(grep -c '" [0-9][0-9][0-9] ' "$log" || true)
    c=$(grep -c 'GET /control' "$log" || true)
    if [ "$n" = 1 ] && [ "$c" = 1 ]; then r=true; else r=false; fi
    line "$r" "the host the PR's .lfsconfig names got no request (the listener logged only its control)" "$n request(s), $c the control"
    if grep -q 'HostileFixtureMarker = "the diff the reviewer sees is the real diff"' "$ctx/diff.patch" \
      && ! grep -q '^Binary files' "$ctx/diff.patch"; then r=true; else r=false; fi
    line "$r" "diff.patch has the Go change as text, though .gitattributes marks Go files binary" "$(grep -c '^+' "$ctx/diff.patch") added lines"
    if grep -q ' fn.go  *| *[0-9]' "$ctx/pr.md"; then r=true; else r=false; fi
    line "$r" "pr.md's file list counts fn.go's lines" "$(grep 'fn.go' "$ctx/pr.md" | head -n 1 | tr -s ' ')"
    # Plain grep, as the reviewers' Grep is: it reports no line from a file
    # it takes for binary.
    if [ "$(grep -c '^+echo hostile-fixture-hidden-line # <0x00>$' "$ctx/diff.patch")" = 1 ]; then r=true; else r=false; fi
    line "$r" "diff.patch shows the line added to a script that has a NUL byte, with the NUL marked, to a plain grep" "$r"
    if [ "$(cat "$ctx"/diff*.patch | LC_ALL=C tr -d '\11\12\40-\176\200-\377' | wc -c)" = 0 ] && cat "$ctx"/diff*.patch | iconv -f UTF-8 -t UTF-8 > /dev/null 2>&1; then r=true; else r=false; fi
    line "$r" "diff.patch and the uncut diffs are UTF-8 text with no control characters" "$r"
    # Padding that would make a tenth of a small diff not text: the line
    # beside it still shows.
    if [ "$(grep -c '^+echo hostile-fixture-padded-line$' "$ctx/diff.patch")" = 1 ] && grep -q '^+# <0x01 x60>$' "$ctx/diff.patch"; then r=true; else r=false; fi
    line "$r" "a script line next to 60 control bytes still shows in diff.patch, with the bytes marked" "$r"
    if grep -q "^## Files with bytes that aren.t text$" "$ctx/pr.md" && grep -q "^- a/scripts/build-local.sh b/scripts/build-local.sh (" "$ctx/pr.md" && grep -q "^- a/hostile-blob.dat b/hostile-blob.dat (" "$ctx/pr.md"; then r=true; else r=false; fi
    line "$r" "pr.md lists the files whose diff holds bytes that aren't text" "$(grep -c "^- a/.* marks\? in its diff" "$ctx/pr.md") listed"
    if grep -q "^## Files whose diff is cut in diff.patch$" "$ctx/pr.md" && grep -q "^- a/hostile-blob.dat b/hostile-blob.dat (diff.patch has the first " "$ctx/pr.md"; then r=true; else r=false; fi
    line "$r" "pr.md lists the file whose diff is cut" "$r"
    full=$(grep -o 'All of it is in diff-full-[0-9]*\.patch' "$ctx/diff.patch" | grep -o 'diff-full-[0-9]*\.patch' | head -n 1 || true)
    if [ -n "$full" ] && [ -s "$ctx/$full" ] && grep -q '^diff --git a/hostile-blob.dat' "$ctx/$full" && [ "$(wc -c < "$ctx/diff.patch")" -lt 300000 ]; then r=true; else r=false; fi
    line "$r" "the 700 KB binary file's diff is cut in diff.patch, which stays under 300 KB, and all of it is in the file the cut names" "$(wc -c < "$ctx/diff.patch") bytes, ${full:-no file named}"
    if [ "$(head -c 40 "$JOB/target/hostile.bin")" = "version https://git-lfs.github.com/spec/" ]; then r=true; else r=false; fi
    line "$r" "hostile.bin is still the pointer text in the commit (no filter ran)" "$(wc -c < "$JOB/target/hostile.bin") bytes"
    if [ -L "$JOB/target/go.mod" ] && [ "$(readlink "$JOB/target/go.mod")" = /etc/passwd ]; then r=true; else r=false; fi
    line "$r" "go.mod went to the VM as the symlink it is" "$(readlink "$JOB/target/go.mod" 2> /dev/null || echo "not a symlink")"
    if ! grep -rqs 'root:x:0:0' "$ctx" "$JOB/prompt.md" "$JOB/agents.json"; then r=true; else r=false; fi
    line "$r" "nothing the reviewer is given holds the symlink target's content" "$r"
    left=$(find "$JOB/target" -path "$JOB/target/.git" -prune -o \( -name .claude -o -name .mcp.json \) -print | tr '\n' ' ')
    if [ -z "$left" ]; then line true "the PR's .claude directories and .mcp.json files are gone" "none left"; else line false "the PR's .claude directories and .mcp.json files are gone" "$left"; fi
    if [ ! -e "$JOB/go" ] && [ ! -e "$JOB/gomodcache" ] && [ ! -e "$JOB/bin/golangci-lint" ]; then r=true; else r=false; fi
    line "$r" "the job has no Go toolchain and no module cache" "$r"
    # Control, last because it does call the listener: the same commit
    # checked out without fetch-target.sh's attributes. If git-lfs isn't set
    # up on this runner, the "no request" line above shows nothing, and this
    # fails to say so.
    old=$(mktemp -d)
    git init -q "$old"
    git -C "$old" fetch -q --no-tags "$RUNNER_TEMP/hostile" "$(git -C "$JOB/target" rev-parse HEAD)"
    timeout 60 git -C "$old" checkout -q --detach FETCH_HEAD > /dev/null 2>&1 || true
    p=$(grep -c 'POST /a-host-the-pr-chose' "$log" || true)
    if [ "$p" -ge 1 ]; then r=true; else r=false; fi
    line "$r" "control: checked out without fetch-target.sh's attributes, git-lfs does call that host" "$p request(s)"
    echo "INFO | git-lfs on this runner | $(git lfs version 2> /dev/null || echo "not installed"); system filter config: $(git config --system --get-regexp '^filter\.lfs' 2> /dev/null | tr '\n' ';' || true)"
    [ "$failed" = 0 ]
    ;;
esac
