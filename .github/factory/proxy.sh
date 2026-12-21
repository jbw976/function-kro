#!/usr/bin/env bash
# proxy.sh: starts the model proxy on the runner, outside the VM.
#
# Env: MODEL_UPSTREAM (the model API's base URL), MODEL_API_KEY, FACTORY
# (factory checkout), RUNNER_TEMP.
#
# Two pieces. The VM reaches only model-guard.py, on port 8787, which checks
# each request against reviewer/model.json (path, model, max_tokens, betas,
# body size, a per-job count and budget) and holds no key. It hands requests
# to Caddy on 127.0.0.1:8788, which adds the key and forwards POST
# /v1/messages only.
set -euo pipefail

# Caddy pinned by digest, the image the sandbox bakeoff ran.
caddy_image=caddy@sha256:36c24ad91a7ff7bc4c87fe22bfa8df3c4b18da0773d73fc12ee2c52b98c0bb7e

if [ -z "${MODEL_API_KEY:-}" ]; then
  echo "::error::MODEL_API_KEY is empty."
  exit 1
fi

# Caddy fills {$VAR} from its environment when it reads the file, so the key
# is never written to disk. Host is rewritten because an HTTPS upstream
# checks it. The site address only matches the Host header; bind is what keeps
# Caddy, which holds the key, listening on loopback alone.
cat > "$RUNNER_TEMP/Caddyfile" <<'EOF'
{
  admin off
  auto_https off
}
http://127.0.0.1:8788 {
  bind 127.0.0.1
  @model {
    method POST
    path /v1/messages
  }
  route @model {
    reverse_proxy {$MODEL_UPSTREAM} {
      header_up Host {upstream_hostport}
      header_up -Authorization
      header_up X-Api-Key {$MODEL_API_KEY}
      flush_interval -1
    }
  }
  respond 403
}
EOF

docker run -d --name model-proxy --network host -e MODEL_UPSTREAM -e MODEL_API_KEY \
  -v "$RUNNER_TEMP/Caddyfile:/etc/caddy/Caddyfile:ro" "$caddy_image" > /dev/null
unset MODEL_API_KEY

# The guard listens on every address (the VM's tap doesn't exist yet), so
# port 8787 is dropped on every interface but loopback before it starts;
# vm-run.sh lets the VM's tap in. Anything else that can reach the runner
# would otherwise get model calls on our key.
sudo iptables -I INPUT 1 -p tcp --dport 8787 -j DROP
sudo iptables -I INPUT 1 -i lo -d 127.0.0.1 -p tcp --dport 8787 -j ACCEPT

# The guard runs as the runner user with no key in its environment.
config=$FACTORY/.github/factory/reviewer/model.json
MODEL_CONFIG=$config STATE=$RUNNER_TEMP/model-guard-state.json \
  nohup python3 "$FACTORY/.github/factory/model-guard.py" > "$RUNNER_TEMP/model-guard.log" 2>&1 &

up() { [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/v1/models")" = 403 ]; }
for _ in $(seq 30); do
  if up 8788 && up 8787; then
    echo "proxy is up: guard on 8787 ($(jq -c 'del(.prices_per_million)' "$config")), Caddy on 127.0.0.1:8788, upstream ${MODEL_UPSTREAM}"
    ss -ltn "sport = :8788"
    exit 0
  fi
  sleep 1
done
docker logs model-proxy
cat "$RUNNER_TEMP/model-guard.log"
echo "::error::The proxy didn't come up."
exit 1
