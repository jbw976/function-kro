#!/usr/bin/env bash
# proxy-stop.sh: removes the key file and the Caddy container that held the
# key, once the VM is done. Each workflow that boots the VM runs this in an
# always() step before the job's post steps, and prints what it found.
#
# Why: steps that come after the VM run as the runner user, and some of them
# find their tools through the runner's default PATH (actions/checkout's post
# step runs `git` that way). proxy.sh takes write access to that PATH away
# from the guard's and the VM's users; this takes away the two copies of the
# key a program run as the runner user could simply read.
#
# It does not remove every copy. The runner's own worker process keeps the
# secret in memory until the job ends, and the runner user has sudo, so a
# program that does get to run as that user could still read it there. That
# is an accepted risk for now (reviews/flood-safe-round2-triage.md in the
# effort's records): it needs a way out of the VM or the guard first, and
# then a way to run as the runner user.
#
# Env: RUNNER_TEMP. Fails if the key file or the container is still there
# afterwards, or if docker can't say. A job that never started the proxy
# passes.
set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

key=$RUNNER_TEMP/model-key
docker rm -f model-proxy > /dev/null 2>&1
rm -f "$key"
failed=0
if [ -e "$key" ]; then
  echo "FAIL | the key file is gone before the job's post steps | still there"
  failed=1
else
  echo "PASS | the key file is gone before the job's post steps | removed"
fi
if ! names=$(docker ps -a --format '{{.Names}}' 2> /dev/null); then
  echo "FAIL | the Caddy container that held the key is gone | docker couldn't be asked"
  failed=1
elif grep -qx model-proxy <<< "$names"; then
  echo "FAIL | the Caddy container that held the key is gone | still there"
  failed=1
else
  echo "PASS | the Caddy container that held the key is gone | removed"
fi
exit "$failed"
