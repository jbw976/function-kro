# run-agent <job-dir> <out-dir>
#
# The one place the factory knows which agent CLI it runs. Every job that runs
# an agent gets the same contract, whatever the CLI:
#
#   in:  <job-dir>/repo         git repo, tag factory-baseline marks the start
#        <job-dir>/prompt.md
#        <job-dir>/config.json  {role, model, max_turns, max_tokens,
#                                timeout_minutes, api_format, base_url}
#   out: <out-dir>/result.json  always written; finished is true only when the
#                               agent ended on its own, inside its caps, and
#                               left the output its role needs
#        <out-dir>/diff.patch   work and fix: every change since the baseline
#        <out-dir>/summary.md   work and fix: the PR description it wrote
#        <out-dir>/findings.json review: {"findings": [...]}, from its final message
#
# Only what the contract names leaves the VM, because the repo is public and
# its logs and artifacts are readable by anyone signed in: the diff, which we
# take from the repo; summary.md, copied from $AGENT_OUT; and from the CLI's
# own output, which stays in a root-only directory, its counters (into
# result.json) and, for a review, its final message (the findings). Nothing
# else the agent writes, a transcript say, is copied out.
#
# Runs as root under writeShellApplication (errexit, nounset, pipefail).

job=$1
out=$2
cfg=$job/config.json
repo=$job/repo

role=$(jq -r .role "$cfg")
model=$(jq -r .model "$cfg")
max_turns=$(jq -r .max_turns "$cfg")
max_tokens=$(jq -r .max_tokens "$cfg")
timeout_minutes=$(jq -r .timeout_minutes "$cfg")
api_format=$(jq -r .api_format "$cfg")
base_url=$(jq -r .base_url "$cfg")

private=/work/private
agent_out=/work/agent-out
mkdir -p "$private" "$agent_out" /work/home /work/tmp /work/go /work/gocache "$out"
chmod 700 "$private" "$out"
# The agent owns the repo, .git included, so it can set any git config, hook
# or attribute there. We keep our own copy of the git dir, taken before the
# agent starts, and take the diff with it (pristine_git below).
cp -a "$repo/.git" "$private/git"
chown -R agent "$repo" "$agent_out" /work/home /work/tmp /work/go /work/gocache

agent_version=$("$AGENT_CLI" --version 2>/dev/null | head -n1 || true)
echo "factory: role=$role model=$model max_turns=$max_turns timeout=${timeout_minutes}m cli=$agent_version"

# Only the Anthropic Messages format has an adapter so far. Another format
# needs its own environment here and its own proxy rules on the runner.
rc=0
if [ "$api_format" != anthropic ]; then
  echo "factory: no adapter for api_format=$api_format"
  rc=2
else
  # WebFetch and WebSearch are denied. No task needs the web, WebSearch is a
  # billed server-side tool, and WebFetch's domain check goes straight to
  # api.anthropic.com instead of through the proxy. The VM holds no key, so
  # that call could only leak a hostname, but there's no reason to allow it.
  # ScheduleWakeup, CronCreate and background tasks are off because each keeps
  # the CLI waiting and calling the model again after the agent is done; a
  # foreground command past its timeout is killed instead. Skill is off
  # because no repo skill loads here, so it could only reach the CLI's own.
  # The key in the VM is a placeholder: the proxy replaces it. Every model
  # alias points at the one model the proxy accepts, and max_tokens stays
  # under its cap, so no request the CLI makes on its own gets refused.
  # No settings file is loaded (--setting-sources ""): every one the CLI
  # would read is writable by `agent`, and the CLI rereads them mid-session,
  # so code the agent runs could otherwise change its endpoint or add hooks.
  timeout --kill-after=30s "${timeout_minutes}m" \
    runuser -u agent -- env -i -C "$repo" \
    HOME=/work/home PATH="$PATH" TMPDIR=/work/tmp LANG=C.UTF-8 \
    GOPATH=/work/go GOCACHE=/work/gocache GOTOOLCHAIN=auto GOFLAGS=-buildvcs=false CGO_ENABLED=0 \
    ANTHROPIC_BASE_URL="$base_url" ANTHROPIC_API_KEY=placeholder-the-proxy-adds-the-key \
    ANTHROPIC_DEFAULT_HAIKU_MODEL="$model" ANTHROPIC_DEFAULT_SONNET_MODEL="$model" \
    ANTHROPIC_DEFAULT_OPUS_MODEL="$model" ANTHROPIC_SMALL_FAST_MODEL="$model" CLAUDE_CODE_SUBAGENT_MODEL="$model" \
    CLAUDE_CODE_MAX_OUTPUT_TOKENS="$max_tokens" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 \
    CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 \
    AGENT_OUT="$agent_out" \
    "$AGENT_CLI" -p --model "$model" --max-turns "$max_turns" --output-format json \
    --permission-mode bypassPermissions --setting-sources "" --no-session-persistence \
    --disallowedTools "WebFetch,WebSearch,ScheduleWakeup,CronCreate,Skill" \
    < "$job/prompt.md" > "$private/cli.json" 2> "$private/cli.err" || rc=$?
fi

# Anything the agent left running could still change the repo while we read it.
pkill -KILL -u agent || true

# The CLI's stderr has errors, not the conversation. Its tail is what tells a
# failed run apart, so it goes to the console.
echo "factory: cli exit $rc, last lines of stderr:"
tail -n 20 "$private/cli.err" 2>/dev/null || true

# Counters only. A missing or unparseable file reads as "missing", which is
# never finished.
cli() { jq -r "$1" "$private/cli.json" 2>/dev/null || echo null; }
subtype=$(cli '.subtype // "missing"')
# Not `// true`: jq's // also replaces false.
is_error=$(cli 'if .is_error == false then false else true end')
num_turns=$(cli '.num_turns // 0')
cost=$(cli '.total_cost_usd // 0')
duration_ms=$(cli '.duration_ms // 0')
denials=$(cli '(.permission_denials // []) | length')
[ "$subtype" = null ] && subtype=missing
# On an error the CLI's final text is its error message, which is what says
# why. It's capped so a model reply can't spill into the log.
if [ "$is_error" != false ] || [ "$subtype" != success ]; then
  echo "factory: cli reported an error: $(cli '.result // ""' | head -c 300)"
fi

# copy_out <name> copies one file the agent wrote, capped at 1 MiB. A symlink
# or anything else odd is left behind.
copy_out() {
  local f=$agent_out/$1
  if [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %s "$f")" -le 1048576 ]; then
    cp "$f" "$out/$1"
    return 0
  fi
  return 1
}

# pristine_git runs git as root on the agent's files with nothing the agent
# wrote as config: our own git dir (so the agent's .git/config, hooks and
# fsmonitor are never read), no system or global config, attributes from the
# baseline tree rather than the agent's .gitattributes, and hooks and
# fsmonitor off besides. Filters, diff drivers and textconv all need config,
# so none of them can run. git never follows a symlink in the work tree; it
# records it, and verify rejects symlinks.
pristine_git() {
  env -i PATH="$PATH" HOME=/nonexistent GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    timeout 300 git --git-dir="$private/git" --work-tree="$repo" --attr-source=factory-baseline \
    -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.untrackedCache=false "$@"
}

# The findings format the review skill gives, checked strictly: a finding
# that doesn't match fails the run rather than being counted as non-blocking.
findings_ok() {
  jq -e '(.findings | type == "array") and (.findings | length <= 50)
    and all(.findings[]; type == "object"
      and (.severity == "blocking" or .severity == "suggestion")
      and (.question | type == "string" and length > 0)
      and (.file | type == "string") and (.line | type == "number"))' "$1" > /dev/null 2>&1
}

output_ok=false
case $role in
  work | fix)
    if ! { pristine_git add -A && pristine_git diff --cached --binary factory-baseline > "$out/diff.patch"; }; then
      echo "factory: taking the diff failed"
      rm -f "$out/diff.patch"
    fi
    copy_out summary.md || echo "factory: no summary.md"
    if [ -s "$out/diff.patch" ]; then
      output_ok=true
    else
      echo "factory: the agent changed nothing"
    fi
    ;;
  review)
    # The findings are the reviewer's final message, read from the CLI's
    # output, which root captured. A file in $AGENT_OUT could be rewritten by
    # the code under review, which the reviewer runs as the agent user.
    # A ```json fence around it is allowed.
    # shellcheck disable=SC2016 # backticks in a jq program, not a command
    cli '.result // "" | sub("^\\s*```(json)?\\s*\\n"; "") | sub("\\n?```\\s*$"; "")' > "$out/findings.json"
    if findings_ok "$out/findings.json"; then
      output_ok=true
    else
      echo "factory: the final message isn't findings JSON in the format: each finding needs file, line, a question and a severity of exactly blocking or suggestion"
      # Its shape only, never its text: the size, a jq parse error, or the
      # fields and their types, with any character outside [a-z_] masked.
      echo "factory: final message is $(wc -c < "$out/findings.json") bytes, shape:" \
        "$(jq -c '{type: type, findings: (.findings? | if type == "array" then [.[] | if type == "object"
          then (to_entries | map({(.key | gsub("[^a-z_]"; "?")): (.value | type)}) | add) else type end] else type end)}' \
          "$out/findings.json" 2>&1 | head -c 600)"
      rm "$out/findings.json"
    fi
    ;;
  *)
    echo "factory: unknown role $role"
    ;;
esac

finished=false
if [ "$rc" = 0 ] && [ "$subtype" = success ] && [ "$is_error" = false ] && [ "$output_ok" = true ]; then
  finished=true
fi

jq -n --arg role "$role" --arg model "$model" --arg cli "$agent_version" \
  --argjson finished "$finished" --argjson exit_code "$rc" --arg subtype "$subtype" \
  --argjson is_error "$is_error" --argjson num_turns "$num_turns" --argjson cost "$cost" \
  --argjson duration_ms "$duration_ms" --argjson max_turns "$max_turns" --argjson denials "$denials" \
  '{role: $role, agent: "claude-code", agent_version: $cli, model: $model, finished: $finished,
    exit_code: $exit_code, subtype: $subtype, is_error: $is_error, num_turns: $num_turns,
    max_turns: $max_turns, total_cost_usd: $cost, duration_ms: $duration_ms,
    permission_denials: $denials}' > "$out/result.json"
cat "$out/result.json"
