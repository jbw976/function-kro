#!/usr/bin/env bash
# proxy.sh: starts the model proxy on the runner, outside the VM.
#
# Env: MODEL_UPSTREAM (the model API's base URL), MODEL_API_KEY, FACTORY
# (factory checkout), RUNNER_TEMP.
#
# Two pieces. The VM reaches only model-guard.py, on port 8787, which checks
# each request against reviewer/model.json (path, model, fields, max_tokens,
# betas, body size, a per-job count and budget) and holds no key. It hands
# requests to Caddy on 127.0.0.1:8788, which adds the key and forwards POST
# /v1/messages and /v1/messages/count_tokens only.
#
# The guard runs as factory-guard, a user with no sudo, no docker and no way
# to read the key, and only that user may connect to Caddy. The VM runs as
# factory-vmm, another such user that can't reach Caddy (vm-run.sh). So a bug
# in the guard, which parses what the VM sends, can spend on our key up to the
# workspace's spend limit but never read the key, and a way out of the VM
# lands as factory-vmm, with the runner's network but neither the key nor
# Caddy. The runner user, which can read the key, runs only our own steps.
set -euo pipefail

# Tools come only from directories the guard's and the VM's users can't write,
# as in vm-run.sh, which says why.
default_path=$PATH
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

# Steps we don't write, such as actions/checkout's post step, find their
# tools through the runner's default PATH, and the hosted image leaves some
# of its directories (and /opt above them) writable by every user. Before
# the guard or the VM exists, take that away: from each directory on the
# default PATH, from every directory above it (whoever can write a parent can
# swap the directory), and from the files directly in it. The self-test fails
# if the guard's or the VM's user can still write one.
for d in ${default_path//:/ }; do
  # Only absolute entries: a relative one has no parents to walk.
  [ "${d#/}" != "$d" ] || continue
  [ ! -d "$d" ] || sudo find "$d" -maxdepth 1 ! -type l -perm -o+w -exec chmod o-w {} +
  # The parents of an entry that doesn't exist yet too: whoever can write one
  # can make the entry.
  while [ "$d" != / ] && [ -n "$d" ]; do
    d=$(dirname "$d")
    # The sticky bit already keeps one user from replacing another's entry.
    [ "$d" = / ] || [ ! -d "$d" ] || [ -k "$d" ] || sudo chmod o-w "$d"
  done
done

# Caddy pinned by digest, the image the sandbox bakeoff ran.
caddy_image=caddy@sha256:36c24ad91a7ff7bc4c87fe22bfa8df3c4b18da0773d73fc12ee2c52b98c0bb7e

if [ -z "${MODEL_API_KEY:-}" ]; then
  echo "::error::MODEL_API_KEY is empty."
  exit 1
fi

# The key goes to Caddy as a file only the runner user can read, mounted
# into the container, so it isn't in the container's config (docker inspect)
# or any environment. Caddy reads {file.*} on each request.
key=$RUNNER_TEMP/model-key
(umask 077 && printf '%s' "$MODEL_API_KEY" > "$key")
unset MODEL_API_KEY

# Host is rewritten because an HTTPS upstream checks it. The site address
# only matches the Host header; bind is what keeps Caddy, which holds the
# key, listening on loopback alone. The second site takes every other Host:
# without it Caddy answers a request for a host it doesn't serve with an
# empty 200, which the guard would take for an answer.
cat > "$RUNNER_TEMP/Caddyfile" <<'EOF'
{
  admin off
  auto_https off
}
http://127.0.0.1:8788 {
  bind 127.0.0.1
  @model {
    method POST
    path /v1/messages /v1/messages/count_tokens
  }
  route @model {
    reverse_proxy {$MODEL_UPSTREAM} {
      header_up Host {upstream_hostport}
      header_up -Authorization
      header_up X-Api-Key {file./run/model-key}
      flush_interval -1
    }
  }
  respond 403
}
http://:8788 {
  bind 127.0.0.1
  respond 403
}
EOF

docker run -d --name model-proxy --network host -e MODEL_UPSTREAM \
  -v "$RUNNER_TEMP/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$key:/run/model-key:ro" "$caddy_image" > /dev/null

up() { [ "$(curl -s -o /dev/null -w '%{http_code}' -m 5 "http://127.0.0.1:$1/v1/models")" = 403 ]; }
fail() {
  docker logs model-proxy
  cat "$RUNNER_TEMP/model-guard.log" 2> /dev/null || true
  echo "::error::$1"
  exit 1
}
for _ in $(seq 30); do up 8788 && break; sleep 1; done
up 8788 || fail "Caddy didn't come up."

# From here on only factory-guard reaches Caddy.
sudo useradd --system --no-create-home --shell /usr/sbin/nologin factory-guard
sudo iptables -I OUTPUT 1 -o lo -p tcp --dport 8788 -j DROP
sudo iptables -I OUTPUT 1 -o lo -p tcp --dport 8788 -m owner --uid-owner factory-guard -j ACCEPT

# The guard listens on every address (the VM's tap doesn't exist yet), so
# port 8787 is dropped on every interface but loopback before it starts;
# vm-run.sh lets the VM's tap in. Anything else that can reach the runner
# would otherwise get model calls on our key.
sudo iptables -I INPUT 1 -p tcp --dport 8787 -j DROP
sudo iptables -I INPUT 1 -i lo -d 127.0.0.1 -p tcp --dport 8787 -j ACCEPT

# The guard's code and config go where factory-guard can read them and not
# change them, and its state where it alone writes and the runner reads
# (vm-run.sh). Its log is a file the runner opens for it.
sudo install -d -m 755 /opt/factory-guard
sudo install -m 644 "$FACTORY/.github/factory/model-guard.py" "$FACTORY/.github/factory/reviewer/model.json" /opt/factory-guard/
sudo install -d -m 755 -o factory-guard /var/lib/factory-guard
nohup sudo -u factory-guard env MODEL_CONFIG=/opt/factory-guard/model.json STATE=/var/lib/factory-guard/state.json \
  python3 /opt/factory-guard/model-guard.py > "$RUNNER_TEMP/model-guard.log" 2>&1 &

# Only a TCP connect, no request: the guard counts every refusal, and a
# refusal fails the review (copilot-report.sh).
listening() { timeout 2 bash -c 'exec 3<> /dev/tcp/127.0.0.1/8787' 2> /dev/null; }
for _ in $(seq 30); do listening && break; sleep 1; done
listening || fail "The model guard didn't come up."
echo "proxy is up: guard on 8787 as factory-guard ($(jq -c 'del(.prices_per_million)' /opt/factory-guard/model.json)), Caddy on 127.0.0.1:8788 for factory-guard only, upstream ${MODEL_UPSTREAM}"
ss -ltn "sport = :8788"
