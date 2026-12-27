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
# And it leaves diff unspecified, so git decides from a file's content whether
# to show its changes: a PR can't mark its Go files binary to hide them.
set -euo pipefail

git init -q target
printf '* -filter -ident -text -working-tree-encoding !diff\n' > target/.git/info/attributes
if [ -n "${TOKEN:-}" ] && [[ $URL == https://github.com/* ]]; then
  auth=$(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" \
    GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${auth}"
fi
git -C target fetch -q --no-tags "$URL" "$HEAD_SHA"
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
git -C target checkout -q --detach "$HEAD_SHA"
