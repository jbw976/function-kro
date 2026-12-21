# run-job <job-dir> <out-dir>: the VM's one job, run as root by the VM's
# service once it has unpacked what the runner sent.
#
#   in:  <job-dir>/job.json       {role: review | selftest, model, max_tokens, timeout_minutes, base_url}
#        <job-dir>/target/        the checkout to review, with its .git
#        <job-dir>/context/       what the reviewers read: rules, posting bar, calibration, pr.md, diff.patch
#        <job-dir>/prompt.md, agents.json, settings.json, schema.json
#        <job-dir>/go/            the runner's Go toolchain (GOROOT), <job-dir>/bin/golangci-lint
#        <job-dir>/gomodcache/    a module cache the runner filled for target/
#   out: <out-dir>/cost.json      always: the CLI's counters, the tool check, counts of the commands it ran
#        <out-dir>/findings.json  the reviewer's structured answer, when it gave one
#        <out-dir>/selftest.json  selftest only: what the probes saw
#
# Everything the runner sent stays root's and read-only to the agent user,
# which runs the CLI, so neither the reviewer nor the PR code it runs can
# change the checkout, the context dir or the prompts. The CLI's output goes
# to a file only root can open, and root alone writes what leaves the VM, after
# every agent process is gone. Only counters reach the console, which the
# runner prints to a public log: never the transcript.
#
# Runs under writeShellApplication (errexit, nounset, pipefail). Env from the
# image: AGENT_CLI, AGENT_PATH (the agent's tools), COMMANDS_JQ, COMMAND_ENV
# (the shell prefix for the CLI's Bash commands).

job=$1
out=$2
private=/work/private
role=$(jq -r .role "$job/job.json")
model=$(jq -r .model "$job/job.json")
max_tokens=$(jq -r .max_tokens "$job/job.json")
timeout_minutes=$(jq -r .timeout_minutes "$job/job.json")
base_url=$(jq -r .base_url "$job/job.json")

mkdir -p "$private" "$out" /work/home /work/gocache /work/tmp
chmod 700 "$private" "$out"
mv "$job/gomodcache" /work/gomodcache
chmod -R go-w "$job"
chown -R agent /work/gomodcache /work/home /work/gocache
# The prompts send scratch work to /tmp, so it lives on the work disk.
chmod 1777 /work/tmp
mount --bind /work/tmp /tmp

# as_agent <command...> runs a command as the agent user in the checkout,
# with the environment the reviewer's commands get. The VM has no network but
# the model guard, so Go never fetches: everything is in the module cache.
# cgo is on, with the image's gcc, so go test -race works.
as_agent() {
  runuser -u agent -- env -i -C "$job/target" HOME=/work/home TMPDIR=/tmp LANG=C.UTF-8 \
    PATH="$AGENT_PATH:$job/go/bin:$job/bin" \
    GOMODCACHE=/work/gomodcache GOCACHE=/work/gocache GOFLAGS=-modcacherw GOPROXY=off GOTOOLCHAIN=local \
    GOTELEMETRY=off CGO_ENABLED=1 "$@"
}

# probe <mode> runs the self-test's probe (selftest only) and keeps its JSON.
probe() {
  local who=$1 mode=$2
  if [ "$who" = root ]; then
    bash "$job/target/.github/factory/selftest/probe.sh" "$mode" > "$private/probe-$mode.json" 2> "$private/probe-$mode.err" || true
  else
    as_agent bash .github/factory/selftest/probe.sh "$mode" > "$private/probe-$mode.json" 2> "$private/probe-$mode.err" || true
  fi
  pkill -KILL -u agent || true
}

echo "factory: role=$role model=$model timeout=${timeout_minutes}m cli=$("$AGENT_CLI" --version 2> /dev/null | head -n1 || true)"

# The tools the reviewer needs, checked as the agent user before any model
# call. A VM whose toolchain doesn't work would leave the reviewers unable to
# build or test, and their answer from reading alone must not count, so a
# failed check skips the review, which then has no findings and turns the
# status red. go build also fills the build cache the reviewers' tests use.
check=pass
for c in "go version" "go build ./..." "golangci-lint version" "git log -1 --format=%H"; do
  # shellcheck disable=SC2086 # each check is a fixed command line, split on purpose
  if ! as_agent $c > "$private/check.log" 2>&1; then
    check="$c failed in the VM"
    echo "factory: $check, last lines:"
    tail -n 20 "$private/check.log"
    break
  fi
done
pkill -KILL -u agent || true
echo "factory: tool check: $check"

if [ "$role" = selftest ]; then
  probe root root
  probe agent agent
fi

# The review's flags as the review job passed them to base-action, plus what
# the VM needs: every model alias points at the one model the guard allows,
# max_tokens stays under the guard's cap, the key is a placeholder that Caddy
# replaces on the runner, and nothing can keep the CLI calling the model after
# its answer (no wakeups, cron or background tasks, which base-action never
# waited for either). The commands the reviewers run get neither the
# endpoint nor the key (COMMAND_ENV), so a test that calls the model when it
# finds a key stays off; anything that tries anyway meets the guard's budget.
cli_rc=0
start=$(date +%s)
if [ "$check" = pass ]; then
  as_agent timeout --kill-after=30s "${timeout_minutes}m" env \
    ANTHROPIC_BASE_URL="$base_url" ANTHROPIC_API_KEY=placeholder-the-proxy-adds-the-key \
    ANTHROPIC_DEFAULT_HAIKU_MODEL="$model" ANTHROPIC_DEFAULT_SONNET_MODEL="$model" \
    ANTHROPIC_DEFAULT_OPUS_MODEL="$model" ANTHROPIC_SMALL_FAST_MODEL="$model" CLAUDE_CODE_SUBAGENT_MODEL="$model" \
    CLAUDE_CODE_MAX_OUTPUT_TOKENS="$max_tokens" CLAUDE_CODE_SHELL_PREFIX="$COMMAND_ENV" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 \
    BASH_DEFAULT_TIMEOUT_MS=600000 BASH_MAX_TIMEOUT_MS=1200000 \
    "$AGENT_CLI" -p --output-format stream-json --verbose \
    --model "$model" --max-budget-usd 5 \
    --agents "$job/agents.json" --add-dir "$job/context" \
    --allowedTools Bash,Read,Glob,Grep,Edit,Write,Agent,Task \
    --disallowedTools WebFetch,WebSearch,ScheduleWakeup,CronCreate \
    --settings "$job/settings.json" --setting-sources project --strict-mcp-config \
    --json-schema "$(jq -c . "$job/schema.json")" \
    < "$job/prompt.md" > "$private/stream.jsonl" 2> "$private/cli.err" || cli_rc=$?
fi
cli_seconds=$(($(date +%s) - start))
# Nothing the agent started may still be running while we read its output.
pkill -KILL -u agent || true
echo "factory: cli exit $cli_rc after ${cli_seconds}s"
# The CLI's stderr holds its own errors, not the conversation.
if [ -s "$private/cli.err" ]; then
  echo "factory: last lines of the cli's stderr:"
  tail -n 20 "$private/cli.err" | cut -c1-300
fi

if [ "$role" = selftest ]; then
  probe agent after
  probe root root-after
fi

# The first result is the answer, as base-action takes it. A line that isn't
# JSON is skipped rather than ending the read. It goes through a file, since
# a big answer is over the kernel's limit for one argument.
touch "$private/stream.jsonl"
events() { jq -nR '[inputs | fromjson? | select(type == "object")]' "$private/stream.jsonl"; }
events | jq -c 'map(select(.type == "result")) | first // {}' > "$private/result.json"
# Report and the poster count a review only when these counts show a Bash
# command that worked. Failing to count writes null rather than ending the
# job, so the result and cost.json still leave the VM and the status names
# the counter as the reason.
commands=$(events | jq -c -f "$COMMANDS_JQ" || echo null)
jq -n --slurpfile result "$private/result.json" --arg check "$check" --argjson rc "$cli_rc" \
  --argjson secs "$cli_seconds" --argjson commands "$commands" '
  $result[0] as $r |
  ($r.subtype == "success" and $r.is_error == false and ($r.structured_output | type) == "object") as $ok |
  {conclusion: (if $ok then "success" else "failure" end), subtype: ($r.subtype // "missing"),
   is_error: $r.is_error, total_cost_usd: $r.total_cost_usd, duration_ms: $r.duration_ms, num_turns: $r.num_turns,
   check: $check, cli_exit: $rc, cli_seconds: $secs, commands: $commands}' > "$out/cost.json"
if jq -e '.conclusion == "success"' "$out/cost.json" > /dev/null; then
  jq -c .structured_output "$private/result.json" > "$out/findings.json"
fi
cat "$out/cost.json"

if [ "$role" = selftest ]; then
  # The cli probe ran as the agent, so its file is checked before it's kept.
  cli_probe='{}'
  if [ -f /tmp/probe-cli.json ] && [ ! -L /tmp/probe-cli.json ]; then
    cli_probe=$(jq -c 'select(type == "object")' /tmp/probe-cli.json 2> /dev/null || echo '{}')
  fi
  for m in root agent after root-after; do
    jq -c 'select(type == "object")' "$private/probe-$m.json" 2> /dev/null || echo '{}'
  done | jq -s --argjson cli "$cli_probe" --slurpfile cost "$out/cost.json" \
    '{probes: (. + [$cli]), findings_summary: null, cost: $cost[0]}' > "$out/selftest.json"
  if [ -f "$out/findings.json" ]; then
    jq --slurpfile f "$out/findings.json" '.findings_summary = $f[0].summary' "$out/selftest.json" > "$private/st.json"
    mv "$private/st.json" "$out/selftest.json"
  fi
fi
