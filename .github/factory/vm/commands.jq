# commands.jq: counts of the Bash commands the reviewers ran, from the agent
# CLI's stream (an array of its events, subagents' included), so a run can
# show that its go test commands ran in the VM without keeping the
# transcript. A command counts as go test when it runs `go test` anywhere in
# its line. It failed when the CLI marked its result an error, or, for go
# test, when its output shows a failed test or build: reviewers pipe go test
# through tail or chain it with `;`, which hides go test's exit status from
# the CLI. A go test passed (go_test_ok) when it didn't fail and its output has
# an `ok` line for a package that ran tests: `ok ... [no tests to run]` (a -run
# that matched nothing) doesn't count, and a package without test files
# prints `?`, not ok. A
# failed go test isn't a fault in itself: reviewers break code on purpose to
# see a test fail.
def text: if type == "string" then . elif type == "array" then map(.text? // "" | tostring) | join("\n") else "" end;
[.[] | select(.type == "assistant") | .message.content[]? | select(.type == "tool_use" and .name == "Bash")
  | {id: (.id | tostring), go_test: ((.input.command? // "") | tostring | test("(^|[\\s;&|(])go test(\\s|$)"))}] as $bash
| [.[] | select(.type == "user") | .message.content[]? | select(.type == "tool_result" and (.tool_use_id | type) == "string")
  | {key: .tool_use_id, value: {error: (.is_error == true), out: (.content | text)}}] | from_entries as $res
| [$bash[] | select(.go_test) | ($res[.id] // {error: false, out: ""}) as $r
  | {failed: ($r.error or ($r.out | test("(^|\n)(--- FAIL|FAIL(\\s|$))|\\[(build|setup) failed\\]"))),
     ok: ($r.out | split("\n") | any(test("^ok\\s+\\S") and (test("\\[no tests to run\\]") | not)))}
  | .ok = (.ok and (.failed | not))] as $tests
| {bash: ($bash | length),
   bash_failed: ([$bash[] | select($res[.id].error == true)] | length),
   go_test: ($tests | length),
   go_test_failed: ([$tests[] | select(.failed)] | length),
   go_test_ok: ([$tests[] | select(.ok)] | length)}
