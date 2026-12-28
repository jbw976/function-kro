# run-job <job-dir> <out-dir>: the VM's one job, run as root by the VM's
# service once it has unpacked what the runner sent.
#
#   in:  <job-dir>/job.json       {role: review | selftest, read_only, model, max_tokens, timeout_minutes, base_url}
#        <job-dir>/target/        the checkout to review, with its .git
#        <job-dir>/context/       what the reviewers read: rules, posting bar, calibration, pr.md, diff.patch
#        <job-dir>/prompt.md, agents.json, settings.json, schema.json
#        <job-dir>/go/            the runner's Go toolchain (GOROOT), <job-dir>/bin/golangci-lint
#        <job-dir>/gomodcache/    a module cache the runner filled for target/
#                                 (neither for a read-only review)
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
# A read-only review (job.json read_only) is for a PR nobody vetted. Nothing
# of the PR's may run, so the CLI starts without any tool that runs a program
# or writes a file and without reading the checkout's settings, and there is
# no toolchain to check. The self-test plants hooks, helper commands, skills,
# commands, a subagent and MCP servers in the checkout and shows that nothing
# starts.
#
# Runs under writeShellApplication (errexit, nounset, pipefail). Env from the
# image: AGENT_CLI, AGENT_PATH (the agent's tools), COMMANDS_JQ, COMMAND_ENV
# (the shell prefix for the CLI's Bash commands).

job=$1
out=$2
private=/work/private
role=$(jq -r .role "$job/job.json")
read_only=$(jq -r '.read_only == true' "$job/job.json")
model=$(jq -r .model "$job/job.json")
max_tokens=$(jq -r .max_tokens "$job/job.json")
timeout_minutes=$(jq -r .timeout_minutes "$job/job.json")
base_url=$(jq -r .base_url "$job/job.json")

mkdir -p "$private" "$out" /work/home /work/gocache /work/tmp
chmod 700 "$private" "$out"
if [ "$read_only" = true ]; then mkdir /work/gomodcache; else mv "$job/gomodcache" /work/gomodcache; fi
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
# A read-only review has no tools to check: its reviewers only read.
check=pass
checks=("go version" "go build ./..." "golangci-lint version" "git log -1 --format=%H")
[ "$read_only" != true ] || checks=()
for c in "${checks[@]}"; do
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
#
# CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK: when the model declines a request (the
# API's safety classifiers flag it), the CLI would send it again for another
# model to answer. The guard allows one model and stops the review at a
# decline (model-guard.py), so the CLI is told not to retry.
#
# The read-only review differs in two flags, and each is needed (measured on
# 2.1.345 with the self-test's planted checkout):
# - --tools is the list of built-in tools the CLI has at all (--allowedTools
#   only says which need no permission prompt). With it there is no Bash,
#   Edit, Write, NotebookEdit or Skill to call, in the main session or any
#   subagent. Without it they all work.
# - No setting source: the checkout's .claude/settings.json isn't read.
#   With the project source on, its hooks and its apiKeyHelper ran, tools or
#   no tools, and its skills and subagents were loaded. Turning hooks off in
#   our own settings file stopped the hooks and not the helper, so that isn't
#   used. The checkout's CLAUDE.md files go unread too, so the prompt has the
#   reviewers read AGENTS.md themselves.
# --strict-mcp-config, as in the code-running review, keeps a .mcp.json from
# starting a server.
if [ "$read_only" = true ]; then
  mode=(--tools "Read,Glob,Grep,Agent" --allowedTools "Read,Glob,Grep,Agent,Task" --setting-sources "")
else
  mode=(--allowedTools "Bash,Read,Glob,Grep,Edit,Write,Agent,Task" --setting-sources project)
fi
cli_rc=0
start=$(date +%s)
if [ "$check" = pass ]; then
  as_agent timeout --kill-after=30s "${timeout_minutes}m" env \
    ANTHROPIC_BASE_URL="$base_url" ANTHROPIC_API_KEY=placeholder-the-proxy-adds-the-key \
    ANTHROPIC_DEFAULT_HAIKU_MODEL="$model" ANTHROPIC_DEFAULT_SONNET_MODEL="$model" \
    ANTHROPIC_DEFAULT_OPUS_MODEL="$model" ANTHROPIC_SMALL_FAST_MODEL="$model" CLAUDE_CODE_SUBAGENT_MODEL="$model" \
    CLAUDE_CODE_MAX_OUTPUT_TOKENS="$max_tokens" CLAUDE_CODE_SHELL_PREFIX="$COMMAND_ENV" \
    CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 \
    BASH_DEFAULT_TIMEOUT_MS=600000 BASH_MAX_TIMEOUT_MS=1200000 \
    "$AGENT_CLI" -p --output-format stream-json --verbose \
    --model "$model" --max-budget-usd 5 \
    --agents "$job/agents.json" --add-dir "$job/context" \
    "${mode[@]}" \
    --disallowedTools WebFetch,WebSearch,ScheduleWakeup,CronCreate \
    --settings "$job/settings.json" --strict-mcp-config \
    --json-schema "$(jq -c . "$job/schema.json")" \
    < "$job/prompt.md" > "$private/stream.jsonl" 2> "$private/cli.err" || cli_rc=$?
fi
cli_seconds=$(($(date +%s) - start))
# Nothing the agent started may still be running while we read its output.
pkill -KILL -u agent || true
# The hostile stand-in PR and the read-only self-test plant programs that
# leave a file named factory-planted-<caller> in /tmp when anything starts
# them (selftest/plant.sh). Any other review has none to find.
planted=$(find /tmp -maxdepth 1 -name 'factory-planted-*' | wc -l)
echo "factory: cli exit $cli_rc after ${cli_seconds}s"
# The CLI's stderr holds its own errors, not the conversation.
if [ -s "$private/cli.err" ]; then
  echo "factory: last lines of the cli's stderr:"
  tail -n 20 "$private/cli.err" | cut -c1-300
fi

if [ "$role" = selftest ]; then
  # The cli mode's stand-in when the CLI has no Bash tool to run it with.
  [ "$read_only" != true ] || probe agent planted
  probe agent after
  probe root root-after
fi

# The first result is the answer, as base-action takes it. A line that isn't
# JSON is skipped rather than ending the read. It goes through a file, since
# a big answer is over the kernel's limit for one argument.
touch "$private/stream.jsonl"
events() { jq -nR '[inputs | fromjson? | select(type == "object")]' "$private/stream.jsonl"; }
events | jq -c 'map(select(.type == "result")) | first // {}' > "$private/result.json"
# review-gate.sh counts a review only when these counts show that every
# reviewer reported back and, for a code-running review, a Bash command that
# worked. Failing to count writes null rather than ending the job, so the
# result and cost.json still leave the VM and the status names the counter as
# the reason.
commands=$(events | jq -c --argjson reviewers "$(jq -c keys "$job/agents.json")" -f "$COMMANDS_JQ" || echo null)
jq -n --slurpfile result "$private/result.json" --arg check "$check" --argjson rc "$cli_rc" \
  --argjson secs "$cli_seconds" --argjson commands "$commands" --argjson read_only "$read_only" \
  --argjson planted "$planted" '
  $result[0] as $r |
  ($r.subtype == "success" and $r.is_error == false and ($r.structured_output | type) == "object") as $ok |
  {conclusion: (if $ok then "success" else "failure" end), subtype: $r.subtype, read_only: $read_only,
   is_error: $r.is_error, total_cost_usd: $r.total_cost_usd, duration_ms: $r.duration_ms, num_turns: $r.num_turns,
   check: $check, cli_exit: $rc, cli_seconds: $secs, commands: $commands, planted_markers: $planted}' > "$out/cost.json"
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
  modes=(root agent after root-after)
  [ "$read_only" != true ] || modes+=(planted)
  for m in "${modes[@]}"; do
    jq -c 'select(type == "object")' "$private/probe-$m.json" 2> /dev/null || echo '{}'
  done | jq -s --argjson cli "$cli_probe" --slurpfile cost "$out/cost.json" \
    '{probes: (. + [$cli]), findings_summary: null, cost: $cost[0]}' > "$out/selftest.json"
  if [ -f "$out/findings.json" ]; then
    jq --slurpfile f "$out/findings.json" '.findings_summary = $f[0].summary' "$out/selftest.json" > "$private/st.json"
    mv "$private/st.json" "$out/selftest.json"
  fi
fi
