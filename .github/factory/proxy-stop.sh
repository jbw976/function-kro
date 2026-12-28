#!/usr/bin/env bash
# proxy-stop.sh: takes the model key off the runner once the VM is done:
# removes the Caddy container, which holds it, and deletes the key file. Each
# workflow that boots the VM runs this in an always() step before the job's
# post steps, and prints what it found so the log shows the key was gone by
# then.
#
# Why: steps that come after the VM run as the runner user, which can read
# the key, and some of them find their tools through the runner's default
# PATH, where the guard's and the VM's users can write (actions/checkout's
# post step runs `git` that way). Our own scripts set a PATH of their own;
# for steps we don't write, the answer is that there is no key left to reach.
#
# Env: RUNNER_TEMP. Fails only if the key file or the container is still
# there afterwards. A job that never started the proxy passes.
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
if docker ps -a --format '{{.Names}}' 2> /dev/null | grep -qx model-proxy; then
  echo "FAIL | the Caddy container that held the key is gone | still there"
  failed=1
else
  echo "PASS | the Caddy container that held the key is gone | removed"
fi
exit "$failed"
