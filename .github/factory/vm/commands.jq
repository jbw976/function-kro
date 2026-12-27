# commands.jq: counts of what the reviewers did, from the agent CLI's stream
# (an array of its events, subagents' included), so a run can show that its
# reviewers reported back and that its go test commands ran in the VM without
# keeping the transcript. $reviewers is the list of subagent names a review
# must hear back from (agents.json's keys).
#
# reviewers is how many of those names reported back: the main session called
# the subagent, the subagent said something, and its result came back without
# an error. A coordinator can write an answer with no findings after every
# reviewer failed, so report counts a review only when all of them returned.
#
# ran is, per tool name, the calls whose result wasn't an error, in any
# session. A read-only review must show none for the tools that run a program
# or write a file; the model can still ask for a tool it doesn't have, and
# gets an error.
#
# A command counts as go test when it runs `go test` anywhere in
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
# A call and its result are matched within their session (the main one, or
# the subagent call that started it), since only there are ids sure to differ.
def key($id): "\(.parent_tool_use_id // "")/\($id)";
. as $events
| [.[] | select(.type == "assistant") | . as $e | .message.content[]? | select(.type == "tool_use")
  | {key: ((.id | tostring) as $id | $e | key($id)), id: (.id | tostring), main: ($e.parent_tool_use_id == null),
     name: (.name | tostring), sub: (.input.subagent_type? // "" | tostring),
     go_test: ((.input.command? // "") | tostring | test("(^|[\\s;&|(])go test(\\s|$)"))}] as $calls
| [.[] | select(.type == "user") | . as $e | .message.content[]? | select(.type == "tool_result" and (.tool_use_id | type) == "string")
  | {key: (.tool_use_id as $id | $e | key($id)), value: {error: (.is_error == true), out: (.content | text)}}] | from_entries as $res
| [$calls[] | select(.name == "Bash")] as $bash
| [$bash[] | select(.go_test) | ($res[.key] // {error: false, out: ""}) as $r
  | {failed: ($r.error or ($r.out | test("(^|\n)(--- FAIL|FAIL(\\s|$))|\\[(build|setup) failed\\]"))),
     ok: ($r.out | split("\n") | any(test("^ok\\s+\\S") and (test("\\[no tests to run\\]") | not)))}
  | .ok = (.ok and (.failed | not))] as $tests
| {bash: ($bash | length),
   bash_failed: ([$bash[] | select($res[.key].error == true)] | length),
   go_test: ($tests | length),
   go_test_failed: ([$tests[] | select(.failed)] | length),
   go_test_ok: ([$tests[] | select(.ok)] | length),
   reviewers_wanted: ($reviewers | length),
   reviewers: ([$calls[] | select(.main and (.name == "Agent" or .name == "Task")) | select(.sub as $s | $reviewers | index($s))
     | select($res[.key] != null and ($res[.key].error | not))
     | select(.id as $id | any($events[]; .type == "assistant" and .parent_tool_use_id == $id))
     | .sub] | unique | length),
   ran: ([$calls[] | select($res[.key] != null and ($res[.key].error | not)) | .name] | group_by(.) | map({(.[0]): length}) | add // {})}
