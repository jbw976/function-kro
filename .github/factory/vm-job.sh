#!/usr/bin/env bash
# vm-job.sh: finishes the job directory the VM runs (vm/run-job.sh): a copy
# of the checkout at $SRC, the Go toolchain and golangci-lint this job set up,
# a module cache with everything $SRC's build and tests need, and job.json.
# The VM has no network, so all of it comes from here.
#
# Env: SRC (the checkout), JOB, ROLE (review or selftest), MODEL,
# TIMEOUT_MINUTES (the CLI's limit in the VM).
#
# What runs here on the PR's files, and why none of it executes PR code:
# `go mod download` and `go list -deps -test` read go.mod, go.sum and the
# package sources, fetch modules from the Go proxy checked against go.sum and
# the checksum database, and build or run nothing; this is how verify fills
# its cache too. The toolchain is the one verify passed the PR with
# (GOTOOLCHAIN=local, version from the base commit's CI), and the PR can't
# point Go elsewhere: verify rejects go.work and lets a go.mod change only
# require lines. PR code runs only in the VM.
set -euo pipefail

mkdir -p "$JOB/bin"
export GOMODCACHE=$JOB/gomodcache GOTOOLCHAIN=local GOWORK=off GOFLAGS="-mod=readonly -modcacherw"
# -e because the generate tag pulls in the tools' main packages, which go list
# reports as errors once their modules are downloaded.
(cd "$SRC" && go mod download && go list -e -deps -test -tags generate ./... > /dev/null)
cp -a "$(go env GOROOT)" "$JOB/go"
cp "$(command -v golangci-lint)" "$JOB/bin/golangci-lint"
cp -a "$SRC" "$JOB/target"
jq -n --arg role "$ROLE" --arg model "$MODEL" --argjson minutes "$TIMEOUT_MINUTES" \
  '{role: $role, model: $model, timeout_minutes: $minutes, base_url: "http://192.168.100.1:8787"}' > "$JOB/job.json"
du -sh "$JOB/go" "$JOB/gomodcache" "$JOB/target"
