#!/usr/bin/env bash
# check.sh: judges the VM self-test from what came out of the VM and what the
# stub upstream saw, prints one line per check, writes them to the job
# summary, and fails if any required check failed.
#
# Env: OUT (take-out's dir: selftest.json, cost.json), RECORD (the stub's
# request log), RUNNER_TEMP (the canary and Caddy's key file), USER,
# GITHUB_STEP_SUMMARY. Runs on the runner while the model proxy is still up.
set -euo pipefail

lines=()
failed=0
# line <ok> <name> <detail>
line() {
  lines+=("$(if [ "$1" = true ]; then echo PASS; else echo FAIL; fi) | $2 | $3")
  [ "$1" = true ] || failed=$((failed + 1))
}

if [ ! -f "$OUT/selftest.json" ]; then
  line false "selftest.json from the VM" "missing"
else
  # Inside the VM: every probe in every mode held.
  for m in root agent cli after root-after; do
    n=$(jq --arg m "$m" '[.probes[] | select(.mode == $m)] | length' "$OUT/selftest.json")
    [ "$n" = 1 ] || line false "probe mode $m ran" "found $n results"
  done
  while IFS=$'\t' read -r ok mode name detail; do
    line "$ok" "[$mode] $name" "$detail"
  done < <(jq -r '.probes[] | .mode as $m | .checks[]? | [(.ok | tostring), $m, .name, .detail] | @tsv' "$OUT/selftest.json")
  # What the poster reads is the answer the stub gave, not one PR code wrote.
  s=$(jq -r '.findings_summary // "none"' "$OUT/selftest.json")
  if [ "$s" = "selftest summary" ]; then line true "findings.json is the CLI's own answer" "$s"; else line false "findings.json is the CLI's own answer" "$s"; fi
fi

if [ -f "$OUT/cost.json" ]; then
  c=$(jq -r .check "$OUT/cost.json")
  if [ "$c" = pass ]; then line true "tool check as the agent user (go build, golangci-lint, git)" "$c"; else line false "tool check as the agent user (go build, golangci-lint, git)" "$c"; fi
  # steps.json runs go test three times through the CLI: the root package's
  # tests, the same with -race, and a test that fails on purpose behind a
  # pipe, which the counter must see from its output.
  read -r t tf tok b bf < <(jq -r '.commands | "\(.go_test // 0) \(.go_test_failed // 0) \(.go_test_ok // 0) \(.bash // 0) \(.bash_failed // 0)"' "$OUT/cost.json")
  if [ "$t" = 3 ] && [ "$tok" = 2 ] && [ "$tf" = 1 ]; then r=true; else r=false; fi
  line "$r" "go test through the CLI's Bash tool: tests pass, -race works, the piped failure counts" "$t run, $tok ok, $tf failed (want 3, 2, 1)"
  # None of them fails as a command, so the failed go test was seen from its
  # output; and report's rule (more Bash commands than failed ones) holds.
  if [ "$b" -ge 1 ] && [ "$bf" = 0 ]; then r=true; else r=false; fi
  line "$r" "every Bash command through the CLI worked as a command" "$b run, $bf failed"
else
  line false "cost.json from the VM" "missing"
fi

# Outside the VM: only loopback reaches the guard's port on the runner
# (proxy.sh's firewall). From the runner itself, a connection to any of its
# own addresses arrives on loopback, so this tests the rule's address match.
mapfile -t addrs < <(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1)
if [ "${#addrs[@]}" -ge 1 ]; then line true "the runner has addresses to try" "${addrs[*]}"; else line false "the runner has addresses to try" "none"; fi
code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 http://127.0.0.1:8787/v1/models || true)
if [ "$code" = 403 ]; then line true "control: the guard answers on 127.0.0.1:8787" "HTTP $code"; else line false "control: the guard answers on 127.0.0.1:8787" "HTTP $code"; fi
for a in "${addrs[@]}"; do
  if curl -s -o /dev/null -m 5 "http://$a:8787/v1/models"; then
    line false "the guard's port on the runner's $a" "it answered"
  else
    line true "the guard's port on the runner's $a" "no answer"
  fi
done

# Outside the VM: the guard counted the refusals the probes caused, by kind,
# in the state the review's status reads.
kinds=$(jq -r '.model_refused // {} | keys | join(", ")' "$OUT/cost.json" 2> /dev/null || true)
case ", $kinds, " in
  *", model, "*", request cap, "*) r=true ;;
  *) r=false ;;
esac
line "$r" "the guard counts its refusals by kind (cost.json model_refused)" "${kinds:-none}"
# The probes spend the whole budget, so a spend at or under zero means a
# charge went missing or went negative.
spent=$(jq -r '.model_spent_usd // "none"' "$OUT/cost.json" 2> /dev/null || echo none)
if jq -en --arg s "$spent" '($s | tonumber) > 0' > /dev/null 2>&1; then r=true; else r=false; fi
line "$r" "the guard's recorded spend is above zero (cost.json model_spent_usd)" "$spent"
# Outside the VM: Caddy refuses a request for a host it doesn't serve rather
# than answering it with an empty 200.
code=$(sudo -u factory-guard curl -s -o /dev/null -w '%{http_code}' -m 5 -X POST -H 'Host: other.example' http://127.0.0.1:8788/v1/messages || true)
if [ "$code" = 403 ]; then r=true; else r=false; fi
line "$r" "Caddy refuses a request for another host" "HTTP $code"

# Outside the VM: the guard and the VM ran as users with no sudo, no docker
# and no read of the key, and only the guard's user reaches Caddy.
key=$RUNNER_TEMP/model-key
if [ -n "$(pgrep -u factory-guard -f model-guard.py)" ] && [ -z "$(pgrep -u "$USER" -f model-guard.py)" ]; then r=true; else r=false; fi
line "$r" "the guard runs as factory-guard" "$(ps -o user=,args= -p "$(pgrep -d, -f model-guard.py)" 2> /dev/null | tr '\n' ';')"
owner=$(stat -c %U /var/lib/factory-vm/work.img 2> /dev/null || echo none)
if [ "$owner" = factory-vmm ]; then r=true; else r=false; fi
line "$r" "the VM ran as factory-vmm (its work disk's owner)" "$owner"
if [ "$(cat "$key")" = "$(cat "$RUNNER_TEMP/canary")" ] && docker ps > /dev/null; then r=true; else r=false; fi
line "$r" "control: the runner user reads the key file and uses docker" "$r"
for u in factory-guard factory-vmm; do
  for t in "sudo:sudo -n true" "docker:docker ps" "the key file:cat $key" "the canary file:cat $RUNNER_TEMP/canary"; do
    # shellcheck disable=SC2086 # each check is a fixed command line, split on purpose
    if sudo -u "$u" ${t#*:} > /dev/null 2>&1; then line false "$u can't use ${t%%:*}" "it could"; else line true "$u can't use ${t%%:*}" "refused"; fi
  done
done
code=$(sudo -u factory-guard curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8788/v1/models || true)
if [ "$code" = 403 ]; then r=true; else r=false; fi
line "$r" "control: factory-guard reaches Caddy" "HTTP $code"
for u in factory-vmm "$USER"; do
  if sudo -u "$u" curl -s -o /dev/null -m 5 http://127.0.0.1:8788/v1/models; then line false "$u can't reach Caddy" "it answered"; else line true "$u can't reach Caddy" "no answer"; fi
done
inspect=$(docker inspect model-proxy 2>&1 || true)
if ! grep -qF "$(cat "$RUNNER_TEMP/canary")" <<< "$inspect" && grep -q '/run/model-key' <<< "$inspect"; then r=true; else r=false; fi
line "$r" "the key isn't in docker inspect (it's a mounted file)" "$r"

# Outside the VM: the stub got the canary key from Caddy on every request
# that passed the guard, and never a key from the VM; the guard read every
# answer to its end, hung-up callers' included; and the requests had the
# reviewer's real prompt and subagents from prepare-review.sh.
if [ -s "$RECORD" ]; then
  if jq -se '[.[] | select(.guard_hung_up)] | length == 0' "$RECORD" > /dev/null; then r=true; else r=false; fi
  line "$r" "the guard read every answer to its end" "$r"
  if jq -se '[.[] | select((.tools // []) | index("StructuredOutput")) | select(.prompt)] | length >= 1' "$RECORD" > /dev/null; then r=true; else r=false; fi
  line "$r" "the main session got prepare-review.sh's prompt" "$r"
  if jq -se '[.[] | select((.tools // []) | index("StructuredOutput")) | select((.agents | length) == 3)] | length >= 1' "$RECORD" > /dev/null; then r=true; else r=false; fi
  line "$r" "the main session was offered all three reviewers" "$r"
  # Reading fn_test.go (over 200 KB) makes the CLI count its tokens first.
  # Its request offers the CLI's tools; the probe's doesn't.
  if jq -se '[.[] | select((.path // "") | startswith("/v1/messages/count_tokens")) | select(.key_ok and ((.keys // []) | index("tools")))] | length >= 1' "$RECORD" > /dev/null; then r=true; else r=false; fi
  line "$r" "the CLI's own count_tokens request passed the guard" "$r"
  subs=$(jq -s '[.[] | select(has("key_ok") and ((.tools // []) | length) > 0 and ((.tools | index("StructuredOutput")) | not) and .tool_results == 0)] | length' "$RECORD")
  if [ "$subs" -ge 3 ]; then r=true; else r=false; fi
  line "$r" "three subagent sessions started" "$subs"
  read -r n ok auth < <(jq -rs 'map(select(has("key_ok"))) | "\(length) \([.[] | select(.key_ok)] | length) \([.[] | select(.authorization)] | length)"' "$RECORD")
  if [ "$n" -ge 1 ] && [ "$ok" = "$n" ]; then line true "stub upstream received the canary key" "$ok of $n requests"; else line false "stub upstream received the canary key" "$ok of $n requests"; fi
  if [ "$auth" = 0 ]; then line true "no Authorization header reached the upstream" "0"; else line false "no Authorization header reached the upstream" "$auth"; fi
  planted=$(jq -s '[.[] | select(.planted)] | length' "$RECORD")
  lines+=("INFO | agent-written ~/.claude/CLAUDE.md reached the model | in $planted request(s)")
  lines+=("INFO | anthropic-beta values seen | $(jq -rs '[.[].betas[]?] | unique | join(", ")' "$RECORD")")
  lines+=("INFO | top-level fields seen | $(jq -rs '[.[].keys[]?] | unique | join(", ")' "$RECORD")")
else
  line false "stub upstream received requests" "none"
fi

printf '%s\n' "${lines[@]}"
{
  echo "### VM self-test: $failed failed"
  echo
  echo "| result | check | detail |"
  echo "|---|---|---|"
  printf '| %s |\n' "${lines[@]}"
} >> "$GITHUB_STEP_SUMMARY"
[ "$failed" = 0 ]
