#!/usr/bin/env bash
# take-out.sh <out.tar> <dir>: copies the VM's results into <dir>, trusting
# nothing about the tar. Only the four names the run-agent contract gives are
# taken, each only when the tar holds exactly one member by that name, it's a
# regular file (no symlink, hard link or device) and it's under its size cap.
# The JSON files must parse before anything prints or uploads them. A missing
# or bad result.json becomes an unfinished one.
set -euo pipefail

tar_file=$1
dir=$2
raw=$(mktemp -d)
mkdir -p "$dir"

declare -A cap=([result.json]=65536 [findings.json]=1048576 [summary.md]=1048576 [diff.patch]=10485760)

# tar -tv's first column starts with the member type: - for a regular file.
tar -tvf "$tar_file" > "$raw.list" 2> /dev/null || true
for f in result.json findings.json summary.md diff.patch; do
  lines=$(awk -v n="./$f" '$6 == n' "$raw.list")
  [ -n "$lines" ] || continue
  if [ "$(wc -l <<< "$lines")" != 1 ] || [ "${lines:0:1}" != - ]; then
    echo "::warning::Dropped ${f} from the VM's output: not a single regular file (${lines%% *})."
    continue
  fi
  tar -xf "$tar_file" -C "$raw" --no-same-owner --no-same-permissions "./$f"
  p=$raw/$f
  if [ -f "$p" ] && [ ! -L "$p" ] && [ "$(stat -c %h "$p")" = 1 ] && [ "$(stat -c %s "$p")" -le "${cap[$f]}" ]; then
    cp "$p" "$dir/$f"
  else
    echo "::warning::Dropped ${f} from the VM's output: not a plain file under ${cap[$f]} bytes."
  fi
done
rm -rf "$raw" "$raw.list"

if [ -f "$dir/findings.json" ] && ! jq -e '.findings | type == "array"' "$dir/findings.json" > /dev/null 2>&1; then
  echo "::warning::Dropped findings.json from the VM's output: not valid findings JSON."
  rm "$dir/findings.json"
fi
if ! jq -e 'type == "object"' "$dir/result.json" > /dev/null 2>&1; then
  echo '{"finished": false, "subtype": "no valid result.json from the VM"}' > "$dir/result.json"
fi
# A review that says it finished but left no findings didn't finish.
if jq -e '.role == "review" and .finished == true' "$dir/result.json" > /dev/null && [ ! -f "$dir/findings.json" ]; then
  jq '.finished = false | .subtype = "no valid findings.json from the VM"' "$dir/result.json" > "$dir/result.tmp"
  mv "$dir/result.tmp" "$dir/result.json"
fi
ls -l "$dir"
jq . "$dir/result.json"
