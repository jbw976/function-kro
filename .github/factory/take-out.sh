#!/usr/bin/env bash
# take-out.sh <out.tar> <dir>: copies the VM's results into <dir>, trusting
# nothing about the tar. Only the names run-job writes are taken, each only
# when the tar holds exactly one member by that name, it's a regular file (no
# symlink, hard link or device) and it's under its size cap, and each must be
# JSON of the right shape before anything prints or uploads it. What it
# refuses is listed in dropped.json, so report can tell a malformed answer
# from none.
set -euo pipefail

tar_file=$1
dir=$2
raw=$(mktemp -d)
mkdir -p "$dir"

dropped=()
declare -A cap=([cost.json]=65536 [findings.json]=1048576 [selftest.json]=1048576)
# A finding needs schema.json's fields with their types; what reads findings
# after this (copilot-report.sh, post-review.py) can then index them.
finding='type == "object" and (.path | type) == "string" and (.line | type) == "number"
  and (.severity | IN("blocking", "issue", "nit"))
  and (.confidence | type) == "string" and (.rule | type) == "string" and (.body | type) == "string"'
declare -A shape=([cost.json]='type == "object"' [findings.json]=".findings | type == \"array\" and all(${finding})" [selftest.json]='.probes | type == "array"')

# tar -tv's first column starts with the member type: - for a regular file.
tar -tvf "$tar_file" > "$raw.list" 2> /dev/null || true
for f in cost.json findings.json selftest.json; do
  lines=$(awk -v n="./$f" '$6 == n' "$raw.list")
  [ -n "$lines" ] || continue
  if [ "$(wc -l <<< "$lines")" != 1 ] || [ "${lines:0:1}" != - ]; then
    echo "::warning::Dropped ${f} from the VM's output: not a single regular file."
    dropped+=("$f")
    continue
  fi
  tar -xf "$tar_file" -C "$raw" --no-same-owner --no-same-permissions "./$f"
  p=$raw/$f
  if [ -f "$p" ] && [ ! -L "$p" ] && [ "$(stat -c %h "$p")" = 1 ] && [ "$(stat -c %s "$p")" -le "${cap[$f]}" ] \
    && jq -e "${shape[$f]}" "$p" > /dev/null 2>&1; then
    cp "$p" "$dir/$f"
  else
    echo "::warning::Dropped ${f} from the VM's output: not a plain JSON file of the right shape under ${cap[$f]} bytes."
    dropped+=("$f")
  fi
done
[ "${#dropped[@]}" -eq 0 ] || jq -nc '$ARGS.positional' --args "${dropped[@]}" > "$dir/dropped.json"
rm -rf "$raw" "$raw.list"
ls -l "$dir"
