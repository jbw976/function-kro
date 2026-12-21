#!/usr/bin/env bash
# vm-job.sh: finishes the job directory the VM runs (vm/run-job.sh): a copy
# of the checkout at $SRC, the Go toolchain and golangci-lint this job set up,
# a module cache with every module in the head's and the base's module graphs,
# and job.json. The VM has no network, so all of it comes from here.
#
# Env: SRC (the checkout), BASE (the base commit, empty for none), JOB, ROLE
# (review or selftest), TIMEOUT_MINUTES (the CLI's limit in the VM). The
# model and its max_tokens come from reviewer/model.json, as the guard's do.
#
# What runs here on the PR's files, and why none of it executes PR code:
# `go mod download all` reads a copy of go.mod and go.sum (so the checkout's
# go.sum can't change), fetches modules checked against go.sum and the
# checksum database, and builds or runs nothing; verify fills its cache the
# same way. Fetching is from proxy.golang.org only, with no "direct"
# fallback, so a require line can't point git or hg at a host of the PR's
# choosing; a module the proxy doesn't have fails this step, and the review. The base's go.mod and go.sum come from git, as
# prepare-review.sh's diff does. The toolchain is the one verify passed the PR
# with (GOTOOLCHAIN=local, version from the base commit's CI), and the PR
# can't point Go elsewhere: verify rejects go.work and lets a go.mod change
# only require lines. PR code runs only in the VM.
set -euo pipefail

config=$(dirname "$0")/reviewer/model.json
mkdir -p "$JOB/bin"
export GOMODCACHE=$JOB/gomodcache GOTOOLCHAIN=local GOWORK=off GOFLAGS=-modcacherw \
  GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org GOPRIVATE='' GONOPROXY='' GONOSUMDB='' GOINSECURE=''
# The whole module graph, not only what the packages import, so go mod tidy
# and go list -m all work in the VM, and the base's too, so a reviewer can
# build and test the base of a PR that changes go.mod.
mods=$(mktemp -d)
cp "$SRC/go.mod" "$SRC/go.sum" "$mods/"
(cd "$mods" && go mod download all)
if [ -n "${BASE:-}" ]; then
  git -C "$SRC" show "$BASE:go.mod" > "$mods/go.mod"
  git -C "$SRC" show "$BASE:go.sum" > "$mods/go.sum"
  (cd "$mods" && go mod download all)
fi
rm -rf "$mods"
cp -a "$(go env GOROOT)" "$JOB/go"
cp "$(command -v golangci-lint)" "$JOB/bin/golangci-lint"
cp -a "$SRC" "$JOB/target"
jq --arg role "$ROLE" --argjson minutes "$TIMEOUT_MINUTES" \
  '{role: $role, model, max_tokens, timeout_minutes: $minutes, base_url: "http://192.168.100.1:8787"}' "$config" > "$JOB/job.json"
du -sh "$JOB/go" "$JOB/gomodcache" "$JOB/target"
