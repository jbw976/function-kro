#!/usr/bin/env bash
# fetch-target.sh: checks the commit to review out at target/, for the VM.
# Runs from $GITHUB_WORKSPACE.
#
# Env: URL (the repository to fetch from), HEAD_SHA, TOKEN (a read-only token,
# sent only to github.com).
#
# Plain git rather than actions/checkout, so the token goes in the environment
# for this one fetch and never into target/.git/config, which goes to the VM.
#
# Neither the checkout nor a later git diff in it (prepare-review.sh) obeys
# the PR's .gitattributes. info/attributes outranks every .gitattributes in
# the tree. For every path it turns off the attributes that make git run a
# program or rewrite a file as it checks it out: filter (the hosted image sets
# git-lfs up for every repo, and its filter would download from whatever host
# the PR's .lfsconfig names), ident, text (line ending conversion) and
# working-tree-encoding. So the files in target/ are the bytes in the commit.
# And it leaves diff unspecified, so a PR can't mark its Go files binary to
# hide them from the file list; the patch itself is made with --text.
set -euo pipefail

git init -q target
printf '* -filter -ident -text -working-tree-encoding !diff\n' > target/.git/info/attributes
if [ -n "${TOKEN:-}" ] && [[ $URL == https://github.com/* ]]; then
  auth=$(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" \
    GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${auth}"
fi
# Bounds, so a commit built to be huge when unpacked (a small pack whose
# trees reuse one blob many times over) fails here with a reason, not at the
# job's time limit or with the runner's disk full: ten minutes for the fetch,
# then at most 200,000 files and 1 GB in the commit's tree, counted from the
# tree before any file is written, and ten minutes for the checkout.
fail() {
  echo "::error::$1"
  exit 1
}
timeout 600 git -C target fetch -q --no-tags "$URL" "$HEAD_SHA" || fail "Fetching the change failed or took over ten minutes."
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
max_files=200000
max_bytes=1000000000
# awk stops reading at the first limit it passes, which ends git's listing.
size=$(timeout 120 git -C target ls-tree -r -l "$HEAD_SHA" \
  | awk -v f="$max_files" -v b="$max_bytes" '{ n++; if ($4 != "-") s += $4; if (n > f || s > b) { print "over"; exit } } END { if (n <= f && s <= b) print n " files, " s " bytes" }' || true)
case $size in
  *" files, "*) echo "the change's tree: ${size}" ;;
  *) fail "The change is too large to check out: its tree has over ${max_files} files or ${max_bytes} bytes, or couldn't be listed in two minutes." ;;
esac
timeout 600 git -C target checkout -q --detach "$HEAD_SHA" || fail "Checking the change out failed or took over ten minutes."
