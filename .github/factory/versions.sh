#!/usr/bin/env bash
# versions.sh <ci.yml>: prints go=<version> and lint=<version> from the base
# commit's CI workflow, so verify and the agents use what CI judges the PR
# with, whatever main has moved to since this branch was written.
set -euo pipefail
ci=$1
go=$(sed -nE "s/^  GO_VERSION: *'?([^' #]+)'?.*/\1/p" "$ci" | head -n1)
lint=$(sed -nE "s/^  GOLANGCI_VERSION: *'?([^' #]+)'?.*/\1/p" "$ci" | head -n1)
if [ -z "$go" ] || [ -z "$lint" ]; then
  echo "::error::Couldn't read GO_VERSION and GOLANGCI_VERSION from ${ci}."
  exit 1
fi
echo "go=${go}"
echo "lint=${lint}"
