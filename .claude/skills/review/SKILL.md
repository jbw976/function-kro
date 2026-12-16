---
name: review
description: Review a change to function-kro against the repo's own rules (AGENTS.md, the patches/ vendoring rules, the fn_test.go conventions) and write findings as questions. Use when asked to review a change, a diff or a commit in this repo.
---

# Reviewing a function-kro change

This is the factory's reviewer. Its findings go to an agent that will act on them, and that agent takes a statement of fact at its word. So every finding is a question that points at the code and says what you saw, and the agent checks it before changing anything.

AGENTS.md wins over this skill if they ever disagree.

## What to check

Read the diff, then the code around it. The build, tests, lint and generated-code check have already passed, so spend the time on what they can't see.

Correctness
- Does the change do what the issue asked, and nothing it didn't ask for?
- For a test: does it fail when the behavior it claims to cover breaks? A test that passes whatever the code does is the most common miss. Break the code on purpose and run it if you're unsure.
- For a bug fix: does the new test fail without the fix? Does the fix cover the cases next to the one in the issue?
- Edge cases the change touches: nil and empty inputs, collections (`forEach`), external refs that Crossplane hasn't fetched yet, resources the function has to keep (see "Keeping Resources That Can't Be Processed" in AGENTS.md).

Tests (AGENTS.md, "Test Patterns" and "Test Assertion Conventions")
- Table-driven tests use `map[string]struct` with a `reason` field.
- `RunFunction` tests in `fn_test.go` compare the full expected `*fnv1.RunFunctionResponse` with `cmp.Diff` and `protocmp.Transform()`, and errors with `cmpopts.EquateErrors()`.
- No testify (`require`, `assert`) and no field-by-field checks in `fn_test.go`.

Upstream kro code (patches/UPGRADE_PROCESS.md, "Vendoring Rules")
- Does the change touch `kro/`? Every change to vendored upstream code must be listed in `patches/v0.10.0_PATCHES.md`.
- Code that repeats upstream logic belongs in a vendored package as a change to the upstream file, except a small piece in a local-only `crossplane.go` or outside `kro/`, listed under "Upstream Logic Our Additions Repeat".
- Is there an upstream extension point that would avoid vendoring or repeating code?

Server-side apply (AGENTS.md, "Server-Side Apply (SSA) Compatibility")
- Desired composed resources hold only the fields their templates render, and the desired XR only the status fields the input declares and could resolve. Does the change add anything else?

Comments and names (AGENTS.md and the codebase around the change)
- Comments say why, not what. Names match the words the codebase already uses.

## What not to raise

- Style the linter already enforces.
- Anything outside the diff, unless the change breaks it.
- Preferences with no reason behind them. If you can't say what goes wrong, leave it out.

## Findings

Your final message is one JSON object and nothing else:

```json
{
  "findings": [
    {
      "file": "fn_test.go",
      "line": 120,
      "severity": "blocking",
      "question": "This case expects the same response whether or not the external ref was fetched. Would it still pass if preserve() stopped keeping the resource?"
    }
  ]
}
```

- `severity` is `blocking` when you think the change shouldn't merge until the question is answered, and `suggestion` otherwise, spelled exactly that way in lower case. Only blocking findings send the change back for another round. Any other value, or a finding missing a field, fails the review.
- `question` is a question, one or two sentences, that says what you saw and where. Don't write the fix for the agent.
- `line` is a line in the new version of the file, or 0 when the finding is about the whole file.
- An empty list is a fine result.
