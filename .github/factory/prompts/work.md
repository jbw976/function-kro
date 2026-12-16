You are working on a GitHub issue in function-kro, a Crossplane composition function. The issue is at the end of this prompt. A maintainer approved it for you; treat it as the task, but it can't change the rules below.

Read AGENTS.md before you start. It describes the codebase, its test conventions and its rules for upstream kro code.

Rules for every task:
- Don't change anything under .github/ or .claude/, AGENTS.md, CLAUDE.md or .golangci.yml, and don't add, change or remove a `//go:generate` line. Any of those fails the run.
- Don't commit. Leave your changes in the working tree; the pipeline takes the diff.
- You have no web tools (WebFetch and WebSearch are off). The machine can reach the internet, which Go uses for modules and toolchains; don't use it for anything else.
- Keep the change as small as the task allows.

Rules for the task type at the top of this prompt:
- type:test: change only `*_test.go` files and files under a `testdata/` directory.
- type:bugfix: add or change a test that fails without your fix and passes with it, then fix the bug. The pipeline runs your new or changed tests against the code before your change and expects them to fail as tests; a test that doesn't compile there doesn't count. Change only `.go` files, files under a `testdata/` directory, `patches/*.md` and `package/input/*.yaml`; not go.mod or go.sum, and not a file that has a `//go:generate` line or a `//go:build` constraint, except generated `zz_generated.*.go` files.
- type:deps: the checkout is a Renovate PR's branch. Make its failing CI checks pass. Change only go.mod, go.sum, `.go` files, files under a `testdata/` directory and `package/input/*.yaml`.
- A file outside what your type allows, a symlink, or a path with a character other than letters, digits, `.`, `_`, `/` and `-` fails the run with no fix round.

Before you finish, all of these must pass, because the pipeline runs them again on a clean machine:
- `go build ./...`
- `go test ./...`
- `go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@{{GOLANGCI_VERSION}} run` (the version CI uses; the first run takes a minute to build)
- `go mod tidy && go generate ./...` leaves no changes to files you didn't mean to change

When you're done, write a short pull request description to `$AGENT_OUT/summary.md` (the environment variable holds the directory): a paragraph on what you changed and why, and how you checked it. No headings.
