# sandbox-failures.jq: how many of the reviewer's Bash commands the sandbox
# itself failed, from Claude Code's execution log. A sandbox that can't set
# up fails every command with "apply-seccomp: ..." (or bwrap's own error) as
# a line of the tool result. Only failed Bash results count, so a file the
# reviewer reads or a command's output that merely mentions the sandbox
# doesn't. A PR's code can still print such a line and fail its own check,
# which only turns its own status red.
[.[] | select(.type == "assistant") | .message.content[]? | select(.type == "tool_use" and .name == "Bash") | .id] as $bash
| [.[] | select(.type == "user") | .message.content[]?
    | select(.type == "tool_result" and .is_error == true)
    | select(.tool_use_id as $id | any($bash[]; . == $id))
    | (.content | if type == "array" then map(.text? // "") | join("\n") else tostring end)
    | select(test("(^|\\n)(apply-seccomp|bwrap): "))]
| length
