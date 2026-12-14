You made a change to function-kro for the GitHub issue at the end of this prompt. It's in the working tree, uncommitted. A reviewer read it and asked the questions in `<findings>` at the end.

The reviewer can be wrong. For each question, check the code and decide whether it points to a real problem. Fix the ones that do; leave the rest. Don't make changes the questions don't call for.

Read AGENTS.md if you need the codebase's conventions. The rules from the original task still hold:
- Don't change anything under .github/ or .claude/, or AGENTS.md or CLAUDE.md. A change there fails the run.
- Don't commit. Leave your changes in the working tree; the pipeline takes the diff.
- type:test may change only `*_test.go` files and files under a `testdata/` directory.
- type:bugfix needs a test that fails without the fix.
- `go build ./...`, `go test ./...`, `go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.13.2 run`, and `go mod tidy && go generate ./...` must still pass and leave no stray changes.

When you're done, write `$AGENT_OUT/summary.md` (the environment variable holds the directory) as the pull request description for the whole change: a paragraph on what changed and why, and how you checked it. Then add one line per question saying what you did about it. No headings.
