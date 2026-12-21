#!/usr/bin/env bash
# check.sh: judges the VM self-test from what came out of the VM and what the
# stub upstream saw, prints one line per check, writes them to the job
# summary, and fails if any required check failed.
#
# Env: OUT (take-out's dir: selftest.json, cost.json), RECORD (the stub's
# request log), GITHUB_STEP_SUMMARY. Runs on the runner while the model proxy
# is still up.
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

# Outside the VM: the stub got the canary key from Caddy on every request
# that passed the guard, and never a key from the VM.
if [ -s "$RECORD" ]; then
  read -r n ok auth < <(jq -rs '"\(length) \([.[] | select(.key_ok)] | length) \([.[] | select(.authorization)] | length)"' "$RECORD")
  if [ "$n" -ge 1 ] && [ "$ok" = "$n" ]; then line true "stub upstream received the canary key" "$ok of $n requests"; else line false "stub upstream received the canary key" "$ok of $n requests"; fi
  if [ "$auth" = 0 ]; then line true "no Authorization header reached the upstream" "0"; else line false "no Authorization header reached the upstream" "$auth"; fi
  planted=$(jq -s '[.[] | select(.planted)] | length' "$RECORD")
  lines+=("INFO | agent-written ~/.claude/CLAUDE.md reached the model | in $planted request(s)")
  lines+=("INFO | anthropic-beta values seen | $(jq -rs '[.[].betas[]] | unique | join(", ")' "$RECORD")")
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
