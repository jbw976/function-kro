# commands.jq: counts of the Bash commands the reviewers ran, from the agent
# CLI's stream (an array of its events, subagents' included), so a run can
# show that its go test commands ran in the VM without keeping the
# transcript. A command counts as go test when it runs `go test` anywhere in
# its line, and as failed when the CLI marked its result an error. A failed
# go test isn't a fault in itself: reviewers break code on purpose to see a
# test fail.
[.[] | select(.type == "assistant") | .message.content[]? | select(.type == "tool_use" and .name == "Bash")
  | {id: (.id | tostring), go_test: ((.input.command? // "") | tostring | test("(^|[\\s;&|(])go test(\\s|$)"))}] as $bash
| [.[] | select(.type == "user") | .message.content[]? | select(.type == "tool_result" and (.tool_use_id | type) == "string")
  | {key: .tool_use_id, value: (.is_error == true)}] | from_entries as $failed
| {bash: ($bash | length),
   bash_failed: ([$bash[] | select($failed[.id] == true)] | length),
   go_test: ([$bash[] | select(.go_test)] | length),
   go_test_failed: ([$bash[] | select(.go_test and $failed[.id] == true)] | length)}
