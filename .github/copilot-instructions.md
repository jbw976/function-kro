Read AGENTS.md first; it has the codebase's conventions and test patterns.

Before you finish, run each of these and fix whatever they report, because CI and our checks run them again on your PR and fail it otherwise. The setup steps already installed the Go and golangci-lint versions CI uses.

- `go build ./...`
- `go test ./...`
- `go vet ./...`
- `golangci-lint run`
- `go mod tidy && go generate ./... && git status --porcelain` must show only the files you meant to change

Don't change anything under `.github/` or `.claude/`, AGENTS.md, CLAUDE.md or `.golangci.yml`, and don't add, change or remove a `//go:generate` line.
