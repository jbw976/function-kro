You made a change to function-kro for the GitHub issue at the end of this prompt. It's in the working tree, uncommitted. Then one of two things happened, and the end of this prompt says which:
- `<findings>`: a reviewer read the change and asked questions. The reviewer can be wrong. For each question, check the code and decide whether it points to a real problem. Fix the ones that do; leave the rest.
- `<failed-checks>`: the pipeline's checks failed on the change. It lists which checks failed, why, and the end of each failed check's output. Make them pass. Run them yourself to confirm.

Don't make changes nothing there calls for. Read AGENTS.md if you need the codebase's conventions. The rules from the original task still hold:
- Don't change anything under .github/ or .claude/, AGENTS.md, CLAUDE.md or .golangci.yml, and don't add, change or remove a `//go:generate` line.
- Don't commit. Leave your changes in the working tree; the pipeline takes the diff.
- type:test may change only `*_test.go` files and files under a `testdata/` directory.
- type:bugfix needs a test that fails as a test without the fix, and may change only `.go` files, files under a `testdata/` directory, `patches/*.md` and `package/input/*.yaml`; not go.mod or go.sum, and not a file that has a `//go:generate` line or a `//go:build` constraint, except generated `zz_generated.*.go` files.
- type:deps may change only go.mod, go.sum, `.go` files, files under a `testdata/` directory and `package/input/*.yaml`.
- `go build ./...`, `go test ./...`, `go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@{{GOLANGCI_VERSION}} run`, and `go mod tidy && go generate ./...` must pass and leave no stray changes.

When you're done, write `$AGENT_OUT/summary.md` (the environment variable holds the directory) as the pull request description for the whole change: a paragraph on what changed and why, and how you checked it. Then add one line per question or failed check saying what you did about it. No headings.
