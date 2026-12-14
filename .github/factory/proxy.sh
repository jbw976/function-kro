#!/usr/bin/env bash
# proxy.sh: starts the model proxy on the runner, outside the VM.
#
# Env: MODEL_API_FORMAT, MODEL_BASE_URL, MODEL_API_KEY, STUB_SCENARIO and
# STUB_ROLE (stub runs only), FACTORY (factory checkout), RUNNER_TEMP.
#
# The VM reaches only this proxy, at 192.168.100.1:8787. The proxy forwards
# POST /v1/messages and adds the key; everything else gets a 403. Token
# counting is optional for Claude Code, which estimates instead. With
# STUB_SCENARIO set the upstream is stub-model.py on the runner and no key is
# involved, so plumbing runs cost nothing.
set -euo pipefail

# Caddy pinned by digest, the image the sandbox bakeoff ran.
caddy_image=caddy@sha256:36c24ad91a7ff7bc4c87fe22bfa8df3c4b18da0773d73fc12ee2c52b98c0bb7e

if [ "$MODEL_API_FORMAT" != anthropic ]; then
  echo "::error::Only MODEL_API_FORMAT=anthropic has proxy rules so far, got ${MODEL_API_FORMAT}."
  exit 1
fi

if [ -n "${STUB_SCENARIO:-}" ]; then
  nohup python3 "$FACTORY/.github/factory/stub-model.py" > "$RUNNER_TEMP/stub-model.log" 2>&1 &
  upstream=http://127.0.0.1:9000
  MODEL_API_KEY=stub
else
  upstream=$MODEL_BASE_URL
  if [ -z "${MODEL_API_KEY:-}" ]; then
    echo "::error::MODEL_API_KEY is empty."
    exit 1
  fi
fi

# Caddy fills {$VAR} from its environment when it reads the file, so the key
# is never written to disk. Host is rewritten because an HTTPS upstream
# checks it.
cat > "$RUNNER_TEMP/Caddyfile" <<'EOF'
{
  admin off
}
:8787 {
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

MODEL_UPSTREAM=$upstream MODEL_API_KEY=$MODEL_API_KEY docker run -d --name model-proxy --network host \
  -e MODEL_UPSTREAM -e MODEL_API_KEY \
  -v "$RUNNER_TEMP/Caddyfile:/etc/caddy/Caddyfile:ro" "$caddy_image" > /dev/null

for _ in $(seq 30); do
  if [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8787/v1/models)" = 403 ]; then
    echo "proxy is up, upstream ${upstream}"
    exit 0
  fi
  sleep 1
done
docker logs model-proxy
echo "::error::The proxy didn't come up."
exit 1
