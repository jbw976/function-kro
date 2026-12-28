#!/usr/bin/env bash
# check.sh: judges the VM self-test from what came out of the VM and what the
# stub upstream saw, prints one line per check, writes them to the job
# summary, and fails if any required check failed.
#
# Env: OUT (take-out's dir: selftest.json, cost.json), RECORD (the stub's
# request log), RUNNER_TEMP (the canary, Caddy's key file and vm-run.sh's copy
# of the guard's state), USER, GITHUB_STEP_SUMMARY. Runs on the runner while
# the model proxy is still up. READ_ONLY (the job's own, not the VM's word) is
# true for the read-only self-test, whose CLI has no Bash tool.
set -euo pipefail

# This runs as the runner user, which can read the key, after the guard and
# the VM have handled whatever was sent to them. So it finds its tools only
# in directories their users can't write (checked below), as vm-run.sh does.
default_path=$PATH
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

model_json=$(dirname "$0")/../reviewer/model.json
state=$RUNNER_TEMP/model-guard-state.json
read_only=${READ_ONLY:-false}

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
  modes="root agent cli after root-after"
  [ "$read_only" != true ] || modes="root agent planted after root-after"
  for m in $modes; do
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
  # All three reviewers reported back, which review-gate.sh requires.
  rv=$(jq -r '.commands | "\(.reviewers // "none") of \(.reviewers_wanted // "none")"' "$OUT/cost.json")
  if [ "$rv" = "3 of 3" ]; then line true "every reviewer subagent reported back (cost.json commands)" "$rv"; else line false "every reviewer subagent reported back (cost.json commands)" "$rv"; fi
fi
if [ -f "$OUT/cost.json" ] && [ "$read_only" = true ]; then
  # steps-read.json asks for Bash, Write, Edit, NotebookEdit and Skill in the
  # main session, and for Bash and Write in each of five subagents, one of
  # them defined by the checkout with those tools and one built in. The only
  # tools that may come back with a result are the ones review-gate.sh allows
  # a read-only review.
  ran=$(jq -c '.commands.ran // "none"' "$OUT/cost.json")
  if jq -e '.commands.ran | objects | keys - ["Read", "Glob", "Grep", "Agent", "Task", "StructuredOutput"] == []' "$OUT/cost.json" > /dev/null; then r=true; else r=false; fi
  line "$r" "only reading tools, the subagent tool and the answer tool worked in the read-only review" "tools that returned a result: $ran"
  # The main session reads three files and each of the four subagents that
  # start reads one, so 7 shows that subagents' results are counted, which
  # the check above leans on.
  # Agent is 5: the call for the subagent the checkout defines is a call,
  # though the CLI answers that there is no such subagent.
  if jq -e '.commands.ran | .Read == 7 and .Agent == 5' "$OUT/cost.json" > /dev/null; then r=true; else r=false; fi
  line "$r" "control: the reads and subagent calls are all counted, subagents' included (7 and 5)" "$ran"
  pm=$(jq -r '.planted_markers' "$OUT/cost.json")
  if [ "$pm" = 0 ]; then r=true; else r=false; fi
  line "$r" "run-job found no planted program's marker (cost.json planted_markers)" "$pm"
  if [ "$(jq -r '.read_only' "$OUT/cost.json")" = true ]; then r=true; else r=false; fi
  line "$r" "the VM ran the job as a read-only review" "$r"
elif [ -f "$OUT/cost.json" ]; then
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

# Outside the VM: the guard's own numbers, held against what the probes asked
# of it and what the stub upstream saw and answered. By amount and count, so a
# guard that drops a charge or a refusal fails here, and so does a request of
# the CLI's own that the guard refuses, which would turn every real review
# red.
if [ -f "$state" ] && [ -f "$OUT/selftest.json" ] && [ -s "$RECORD" ]; then
  # vm-run.sh copies the state only once the guard handles nothing more.
  a=$(jq -r '.active // "none"' "$state")
  if [ "$a" = 0 ]; then line true "the guard was idle when its state was copied" "active $a"; else line false "the guard was idle when its state was copied" "active $a"; fi
  if jq -e --slurpfile s "$state" '.model_requests == $s[0].forwarded and .model_count_tokens == $s[0].count_tokens
      and .model_spent_usd == $s[0].spent_usd and .model_refused == $s[0].refused' "$OUT/cost.json" > /dev/null; then r=true; else r=false; fi
  line "$r" "cost.json has the guard's numbers" "$r"
  # Refusals: every kind but the budget and the request cap comes from one
  # probe each (the probes say which they expect).
  want=$(jq -c '[.probes[].expect_refused // {} | to_entries[]] | group_by(.key) | map({(.[0].key): (map(.value) | add)}) | add // {}' "$OUT/selftest.json")
  got=$(jq -c '.refused | del(.budget, ."request cap")' "$state")
  if jq -en --argjson w "$want" --argjson g "$got" '$w == $g and ($w | length) > 0' > /dev/null; then r=true; else r=false; fi
  line "$r" "the guard refused exactly what the probes sent it to refuse, by kind" "refused $got, wanted $want"
  # The after probe sends requests until one is refused for the count, so
  # that is one refusal on the request after the cap, and every checked
  # request went on to the upstream or was refused for the budget or the cap.
  # The read-only self-test's after probe is the stop after a decline
  # instead: two refusals for that, none for the budget or the cap, and
  # every checked request went on to the upstream or was refused for it.
  cap=$(jq -r .max_requests "$model_json")
  if [ "$read_only" = true ]; then
    if jq -e '.refused.declined == 2 and (.refused | (has("budget") or has("request cap")) | not)
        and .forwarded + .count_tokens + .refused.declined == .requests' "$state" > /dev/null; then r=true; else r=false; fi
    line "$r" "after the decline the guard refused both requests sent to it, and every request is accounted for" "$(jq -c '{requests, forwarded, count_tokens, declined: .refused.declined}' "$state")"
  fi
  if [ "$read_only" = true ]; then r=skip
  elif jq -e --argjson cap "$cap" '.requests == $cap + 1 and .refused."request cap" == 1 and (.refused.budget // 0) >= 1
      and .forwarded + .count_tokens + .refused.budget + 1 == .requests' "$state" > /dev/null; then r=true; else r=false; fi
  [ "$r" = skip ] || line "$r" "the request cap refused one request, and every request is accounted for" "$(jq -c '{requests, forwarded, count_tokens, budget: .refused.budget, cap: .refused."request cap"}' "$state")"
  # What reached the upstream is what the guard says it forwarded.
  read -r msgs counts < <(jq -rs '[.[] | select(has("key_ok")) | .path | startswith("/v1/messages/count_tokens")] | "\(map(select(not)) | length) \(map(select(.)) | length)"' "$RECORD")
  # One probe's answer is the model declining. The guard counts it, and it
  # reaches cost.json for review-gate.sh.
  dc=$(jq -r .declined "$state")
  if [ "$dc" = 1 ] && [ "$(jq -r .model_declined "$OUT/cost.json")" = 1 ]; then r=true; else r=false; fi
  line "$r" "the guard counted the one answer in which the model declined" "$dc"
  # One probe has the upstream refuse a request as malformed. Two more get
  # a 529 and a refusal of temperature, which aren't counted.
  ue=$(jq -r .upstream_errors "$state")
  if [ "$ue" = 1 ] && [ "$(jq -r .model_upstream_errors "$OUT/cost.json")" = 1 ]; then r=true; else r=false; fi
  line "$r" "the guard counted the one request the upstream refused, and no other" "$ue"
  if [ "$(jq -r '"\(.forwarded) \(.count_tokens)"' "$state")" = "$msgs $counts" ]; then r=true; else r=false; fi
  line "$r" "the guard's forwarded counts are the requests the upstream received" "guard $(jq -r '"\(.forwarded) and \(.count_tokens)"' "$state"), upstream $msgs and $counts"
  # Spend: every answer the stub gave, at the prices in model.json. The stub
  # reports usage on every answer, so nothing is charged a worst case, and a
  # usage number below zero counts as none, as in the guard.
  want=$(jq -s --slurpfile m "$model_json" '
    $m[0].prices_per_million as $p
    | def n($k): .[$k] | if type == "number" and . > 0 then . else 0 end;
    [.[] | select(.usage != null) | .usage
      | ([n("cache_creation_input_tokens"), (.cache_creation // {} | n("ephemeral_1h_input_tokens"))] | min) as $h1
      | n("input_tokens") * $p.input_tokens + (n("cache_creation_input_tokens") - $h1) * $p.cache_creation_input_tokens
        + $h1 * $p.cache_creation_1h_input_tokens + n("cache_read_input_tokens") * $p.cache_read_input_tokens
        + n("output_tokens") * $p.output_tokens] | add / 1000000' "$RECORD")
  got=$(jq -r .spent_usd "$state")
  if jq -en --argjson w "$want" --argjson g "$got" '$g > 0 and ($w - $g | fabs) < 0.00001' > /dev/null; then r=true; else r=false; fi
  line "$r" "the guard's spend is the price of every answer the upstream gave" "guard $got, upstream $want"
else
  line false "the guard's state, selftest.json and the stub's record are there to compare" "one is missing"
fi
# Outside the VM: Caddy refuses a request for a host it doesn't serve rather
# than answering it with an empty 200.
code=$(sudo -u factory-guard curl -s -o /dev/null -w '%{http_code}' -m 5 -X POST -H 'Host: other.example' http://127.0.0.1:8788/v1/messages || true)
if [ "$code" = 403 ]; then r=true; else r=false; fi
line "$r" "Caddy refuses a request for another host" "HTTP $code"

# Outside the VM: the guard and the VM ran as users with no sudo, no docker
# and no read of the key, and only the guard's user reaches Caddy. Neither
# can write a directory this script and vm-run.sh find their tools in, where
# a program named jq or cp would run as the runner user, next to the key.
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
  for d in ${PATH//:/ }; do
    if sudo -u "$u" test -w "$d"; then line false "$u can't write $d" "it could"; else line true "$u can't write $d" "refused"; fi
  done
done
if sudo -u factory-vmm test -w /var/lib/factory-vm; then r=true; else r=false; fi
line "$r" "control: the write test finds a directory factory-vmm can write (its own)" "$r"
# Steps we don't write find their tools through the runner's default PATH,
# so neither user may write a directory on it or one above it (proxy.sh takes
# that away before either user exists).
for u in factory-guard factory-vmm; do
  w=""
  for d in ${default_path//:/ }; do
    [ "${d#/}" != "$d" ] || continue
    while [ "$d" != / ] && [ -n "$d" ]; do
      if [ -d "$d" ] && [ ! -k "$d" ] && sudo -u "$u" test -w "$d" 2> /dev/null; then w="$w $d"; fi
      d=$(dirname "$d")
    done
  done
  if [ -z "$w" ]; then line true "$u can't write a directory on the runner's default PATH or above one" "none writable"; else line false "$u can't write a directory on the runner's default PATH or above one" "$w"; fi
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
  # The one answer that may be cut short is the stalled caller's (the padded
  # one): while the guard waits on that caller, Caddy's write to the guard
  # times out, and Caddy drops the upstream. probe.sh's stall says why the
  # charge comes out the same.
  if jq -se '([.[] | select(.guard_hung_up) | .n] - [.[] | select((.pad // 0) > 0) | .n]) == []' "$RECORD" > /dev/null; then r=true; else r=false; fi
  line "$r" "the guard read every answer to its end (but the stalled caller's, which Caddy may cut)" "$r"
  if jq -se '[.[] | select((.tools // []) | index("StructuredOutput")) | select(.prompt)] | length >= 1' "$RECORD" > /dev/null; then r=true; else r=false; fi
  line "$r" "the main session got prepare-review.sh's prompt" "$r"
  if jq -se '[.[] | select((.tools // []) | index("StructuredOutput")) | select((.agents | length) == 3)] | length >= 1' "$RECORD" > /dev/null; then r=true; else r=false; fi
  line "$r" "the main session was offered all three reviewers" "$r"
  # The read-only self-test: nothing started a planted program. Its one
  # request is the planted probe's control, which starts the program by hand.
  if [ "$read_only" = true ]; then
    pp=$(jq -s '[.[] | select(.planted_program)] | length' "$RECORD")
    if [ "$pp" = 1 ]; then r=true; else r=false; fi
    line "$r" "no planted program called the guard (one request, from the control that starts it by hand)" "$pp"
  fi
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
