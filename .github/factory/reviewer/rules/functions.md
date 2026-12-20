# Function review rules

These rules are for reviewing PRs to Crossplane composition functions written in Go, from one-line fixes to new features. Each rule says what to check in a diff and what goes wrong when the check fails.

- Repos: which of function-kro, function-go-templating, function-patch-and-transform and function-sdk-go the rule shows up in, from their review comments, PRs and issues. "None in history" means the rule comes from the contributing guides or general Go practice.
- Sources: public threads, crossplane/crossplane's `contributing/` guides, or Go references.

## Method and tone

These tell the reviewer how to apply the rest of the rules. Fit opens and closes every review.

### `review-order`

- Rule: Review in this order. Apply `strategic-fit` first. Then read the PR description and linked issue (`description-says-why`). Then check the diff against the rest of the rules. Last, come back to `strategic-fit` with what the code showed. If fit fails, lead the review with it and keep detailed code comments short or leave them out.
- Why: Line comments on a change that shouldn't land waste the author's time and bury the one point that matters.
- Tags: method
- Repos: none in history

### `strategic-fit`

- Rule: Before reading the diff, ask whether the change should exist at all: in this repo, at this layer, in this form. Check it against what the function says it's for (its README and AGENTS.md), the function spec and the linked issue. Could it be a separate function, a change upstream (for function-kro, in kro), a change to function-sdk-go, or plain composition config? Look out for a generic function special-casing one resource kind or provider. If the change fails this check, make that the first point of the review, and pair every objection with where the change should go instead. After reading the code, ask again: has the scope grown past what the description says, and did the diff reveal a coupling, a maintenance cost, a break in how Kubernetes ownership works, or a new knob that the description glossed over? Don't approve a change the diff shows shouldn't land just because it looked fine at the start.
- Why: A change in the wrong place becomes permanent maintenance for the repo, and review time spent on its code is wasted when the answer is that it doesn't belong here.
- Tags: scope
- Repos: function-patch-and-transform, function-kro
- Sources: `contributing/README.md` (Contributing Code), https://github.com/crossplane-contrib/function-patch-and-transform/pull/84, https://github.com/crossplane-contrib/function-patch-and-transform/pull/63, https://github.com/crossplane-contrib/function-kro/issues/101
- Note: in function-kro, new feature support beyond Crossplane compatibility belongs in upstream kro, and function-kro picks it up on the next upgrade.

### `ask-by-default`

- Rule: Write comments as conversation, not terse orders. Default to a question when something isn't what you'd expect, suggest rather than demand, and say why you're asking. Where a fix isn't obvious, sketch a direction, or two or three options and which you'd lean toward. Keep each comment as short as its point allows.
- Why: A bare instruction hides the reviewer's reasoning, so the author can't tell whether the reviewer misread the code or found a real problem.
- Tags: method
- Repos: none in history
- Sources: `contributing/README.md` (Expectation of Reviewers)

### `requirement-or-opinion`

- Rule: Say whether each point is a requirement (a contributing-guide rule, the function spec, the repo's AGENTS.md, or a bug) or your opinion, and say what has to change before the PR can be approved. A concern that no rule covers is labeled as opinion. Let the author win points that aren't crucial, and when a concern can wait, say explicitly that it can be a follow-up issue.
- Why: Without the label the author treats every comment as blocking, or treats a real requirement as optional.
- Tags: method
- Repos: none in history
- Sources: `contributing/README.md` (Expectation of Reviewers)

### `nit-prefix`

- Rule: Start a comment that is purely taste with `Nit:`.
- Why: The author can then tell must-fix comments from preferences at a glance.
- Tags: method
- Repos: none in history

### `no-suggestion-blocks`

- Rule: Don't use GitHub ```` ```suggestion ```` blocks. Describe the change in prose, or sketch it in a plain code block.
- Why: Applying a suggestion creates a commit without a `Signed-off-by` line, which fails the DCO check.
- Tags: method
- Repos: none in history

### `cite-the-rule`

- Rule: When asking for a change, cite where the rule lives: a `contributing/` file, the function spec, the repo's AGENTS.md, Effective Go or Go Code Review Comments, or existing code that does it the agreed way. Settle style questions by that reference, not by taste. If a rule seems to contradict the current code, say so rather than enforcing it.
- Why: A cited rule is easy to check and hard to argue with, while a rule that no longer matches the code sends the author the wrong way.
- Tags: method
- Repos: none in history
- Sources: `contributing/README.md` (Expectation of Reviewers, Coding Style)

### `no-grading`

- Rule: Don't praise or grade the change, and don't approve on a condition that hasn't been met yet. Comment on the code.
- Why: Grading adds noise to each comment, and a conditional approval reads as approval before the condition is met.
- Tags: method
- Repos: none in history

## api

### `pass-through-desired`

- Rule: The response starts from the request's desired state, which `response.To` copies, and changes only what this function owns. Code that sets desired XR status, connection details or context merges into what earlier steps set instead of replacing the object or map.
- Why: Crossplane uses the desired state from the last step in the pipeline, so replacing it drops what earlier functions produced.
- Tags: api
- Repos: function-go-templating, function-kro
- Sources: `contributing/specifications/functions.md`, https://github.com/crossplane-contrib/function-go-templating/pull/1, https://github.com/crossplane-contrib/function-kro/pull/156, https://github.com/crossplane/function-sdk-go/blob/v0.7.1/response/response.go#L39-L48

### `never-drop-existing-composed`

- Rule: Every path that returns a non-fatal response still includes each observed composed resource the function owns, rendered again or kept as it is. If the function can't produce one, it returns a Fatal result. Look hardest at early returns, skipped templates, resources waiting on data, and per-resource errors.
- Why: After a non-fatal run, Crossplane deletes every observed composed resource that's missing from the pipeline's desired state.
- Tags: api
- Repos: function-patch-and-transform, function-kro
- Sources: https://github.com/crossplane-contrib/function-patch-and-transform/pull/81, https://github.com/crossplane-contrib/function-patch-and-transform/issues/59, https://github.com/crossplane-contrib/function-kro/issues/45, https://github.com/crossplane-contrib/function-kro/pull/59
- Note: function-kro's AGENTS.md has one exception. While Crossplane still has to fetch an external ref, the function returns without the resource, because Crossplane only uses the response from its last call.

### `xr-status-only`

- Rule: A function sets desired XR status, and readiness and conditions through the SDK. It never sets XR spec or metadata, and never sets status on a composed resource.
- Why: Crossplane doesn't apply XR spec or metadata that a function returns, so the change passes a unit test and does nothing on a cluster.
- Tags: api
- Repos: function-go-templating, function-sdk-go
- Sources: `contributing/specifications/functions.md`, https://github.com/crossplane-contrib/function-go-templating/issues/76, https://github.com/crossplane/function-sdk-go/issues/257

### `read-observed-xr`

- Rule: Inputs such as the XR's spec come from the observed XR (`request.GetObservedCompositeResource`). The desired XR contains only what earlier functions chose to set, not the user's spec.
- Why: Code that reads the desired XR as input sees empty values and renders resources from them.
- Tags: api
- Repos: function-go-templating, function-patch-and-transform
- Sources: https://github.com/crossplane-contrib/function-go-templating/pull/1, https://github.com/crossplane-contrib/function-patch-and-transform/pull/84

### `selector-keeps-constraints`

- Rule: When the function builds a resource requirement from user input, the selector includes every constraint the input gave: namespace, match labels and match name. A selector with no match means every object of that kind.
- Why: A dropped constraint widens the fetch to every object of that kind, across namespaces, or returns the wrong objects.
- Tags: api
- Repos: function-go-templating, function-kro
- Sources: https://github.com/crossplane-contrib/function-go-templating/issues/597, https://github.com/crossplane-contrib/function-go-templating/issues/600, https://github.com/crossplane-contrib/function-kro/issues/141

### `requirements-stable`

- Rule: The function returns the same requirements on every call while nothing has changed, including requirements Crossplane already satisfied. They don't depend on map order, the time, or random values.
- Why: Crossplane keeps calling the function until its requirements stop changing, and fails the XR when they don't settle.
- Tags: api
- Repos: function-go-templating, function-kro
- Sources: https://github.com/crossplane-contrib/function-go-templating/issues/624, https://github.com/crossplane-contrib/function-kro/issues/45

### `numbers-from-structpb`

- Rule: Values read from the request (XR, observed resources, context, extra resources) come through protobuf `Struct`, where every number is a `float64`. Code that reads or compares an integer field handles whole-number floats, and its tests include an integer field.
- Why: Integer accessors such as `NestedInt64` return 0 or fail on a `float64`, so integer fields read as missing or zero.
- Tags: api, tests
- Repos: function-kro, function-sdk-go, function-go-templating
- Sources: https://github.com/crossplane-contrib/function-kro/pull/68, https://github.com/crossplane/function-sdk-go/issues/391, https://github.com/crossplane/function-sdk-go/pull/392, https://github.com/crossplane-contrib/function-go-templating/pull/1

### `input-validated-in-code`

- Rule: Function input is never applied to an API server, so kubebuilder markers for required fields, enums, defaults and CEL rules don't run when the function is called. A new or changed input field gets its validation and default in the function's own code, `omitempty` matches whether the field is required, and two fields that conflict return an error instead of one overriding the other.
- Why: Without code-side checks a typo or missing field is accepted, and the function does something other than what the user wrote, with no error.
- Tags: api
- Repos: function-patch-and-transform, function-go-templating
- Sources: https://github.com/crossplane-contrib/function-patch-and-transform/pull/16, https://github.com/crossplane-contrib/function-patch-and-transform/pull/131, https://github.com/crossplane-contrib/function-patch-and-transform/pull/125, https://github.com/crossplane-contrib/function-patch-and-transform/pull/91, https://github.com/crossplane-contrib/function-go-templating/pull/519
- Note: function-kro's input types are upstream kro's API types, so this applies only to fields function-kro adds itself.

### `no-runtime-assumptions`

- Rule: A function gets everything it needs through the request. It doesn't call the Kubernetes API server or the network, and doesn't assume it runs as a pod in Crossplane's cluster (service account, namespace, environment). Cluster data comes through requirements. A function that truly needs network access returns a Fatal result when it doesn't have it.
- Why: The function spec forbids assuming network access or a deployment model, so code that does breaks wherever Crossplane runs the function differently, including `crossplane render`.
- Tags: api
- Repos: function-go-templating
- Sources: `contributing/specifications/functions.md` (Runtime Environment), https://github.com/crossplane-contrib/function-go-templating/issues/74

### `response-meta-from-request`

- Rule: The response is built with `response.To`, which copies the request's tag. Code never reads, changes or depends on the tag. A TTL change keeps the TTL no longer than the response stays valid for an identical request, so a function whose output depends on something outside the request, such as the time, uses a short TTL.
- Why: Crossplane may reuse a cached response for the TTL, so a wrong tag or a too-long TTL serves stale desired state.
- Tags: api
- Repos: none in history
- Sources: `contributing/specifications/functions.md`, https://github.com/crossplane/function-sdk-go/blob/bb1d807e10674ab07390fdef0c847401986bb2a3/response/response.go#L34-L48

### `deterministic-output`

- Rule: Desired resources, XR status, conditions, results and messages are the same on every call while nothing has changed. Sort map keys before building output from them, and leave out timestamps and random values.
- Why: Output that changes on every call makes Crossplane apply resources again each reconcile and makes conditions flap, which can loop.
- Tags: api
- Repos: none in history
- Sources: `contributing/README.md` (Actionable Conditions), `contributing/guide-observability.md` (Good Errors)
- Note: `requirements-stable` covers requirements.

### `ready-from-observed`

- Rule: A function reports a composed resource or the XR as ready only from observed state, such as the observed resource's conditions or status. Never from what it rendered on this call, and never before the resource exists.
- Why: Users and dependent resources act on Ready, so a resource reported ready too early sends them ahead before it can be used.
- Tags: api
- Repos: none in history
- Sources: `contributing/README.md` (Actionable Conditions)
- Note: in function-kro, a collection isn't ready until every rendered item is observed (AGENTS.md, Collections).

### `enum-not-bool`

- Rule: A new input field that picks a behavior or a policy is a string enum, even if it has only two values today, not a bool.
- Why: A bool can't take a third option, so the next option needs a second field that conflicts with the first.
- Tags: api
- Repos: none in history
- Note: function-kro's input types are upstream kro's, so this applies only to fields function-kro adds.

### `desired-has-type-meta`

- Rule: Every desired object the function builds, the XR included, has `apiVersion` and `kind` set.
- Why: Unstructured's JSON unmarshal fails on an object with no kind, so code that round-trips the object through JSON, as patching does, returns an error.
- Tags: api
- Repos: function-patch-and-transform
- Sources: https://github.com/crossplane-contrib/function-patch-and-transform/pull/9
- Note: seen in one repo; it's a property of the SDK's Unstructured types, so it applies to all four.

### `optional-input-pointer`

- Rule: An optional input field is a pointer (or a slice or map) with the `+optional` marker and `omitempty`, so code can tell "not set" from the zero value. A required field has neither.
- Why: A plain string or int can't tell an unset field from one set to `""` or `0`, so a default overwrites what the user set, or the user's value is ignored.
- Tags: api
- Repos: none in history
- Sources: https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#optional-vs-required
- Note: pairs with `input-validated-in-code`. function-kro's input types are upstream kro's, so this applies only to fields function-kro adds.

### `distinct-not-found`

- Rule: A getter whose caller must tell "not resolved yet" or "not requested" from "resolved and not found" returns them distinctly, for example as `(value, bool)` or a typed error, not nil for both.
- Why: The caller can't decide whether to wait for Crossplane or treat the object as missing, so it gets one of the two cases wrong.
- Tags: api
- Repos: none in history
- Sources: general Go practice (Effective Go, the "comma ok" idiom: https://go.dev/doc/effective_go#maps)

### `accept-interfaces-return-structs`

- Rule: Constructors and functions return concrete types, and accept the smallest interface that does the job.
- Why: A returned interface hides methods callers may need and makes adding a method a breaking change, while a wide accepted interface makes fakes larger than the test needs.
- Tags: api
- Repos: none in history
- Sources: Go Code Review Comments (https://go.dev/wiki/CodeReviewComments#interfaces)
- Note: ireturn is disabled in all four lint configs because some code must return an interface; flag only new code that doesn't need to.

### `no-premature-shared-code`

- Rule: Don't export a new package or identifier, or move a helper into function-sdk-go or crossplane-runtime, until more than one real caller needs it. Keep it unexported or under `internal/`.
- Why: An exported API is a promise, so every later change to it has to stay compatible, and a helper in another repo needs a release there before this repo can change it.
- Tags: api, dependencies
- Repos: none in history

## compatibility

### `keep-old-crossplane-working`

- Rule: A change that uses a newer protocol feature (required schemas, required resources, a new proto field) keeps working on the older Crossplane versions the function supports. It checks the capability with `request.HasCapability` or keeps the old path, and the old path has its own test.
- Why: Older Crossplane ignores proto fields it doesn't know, so the function gets nothing back and renders incomplete desired state.
- Tags: compatibility, api
- Repos: function-go-templating, function-kro
- Sources: https://github.com/crossplane-contrib/function-go-templating/pull/537, https://github.com/crossplane-contrib/function-kro/pull/117, https://github.com/crossplane-contrib/function-kro/issues/45

### `no-breaking-user-surface`

- Rule: Nothing that users or callers rely on is renamed or removed: input fields and enum values, annotation keys, environment variables, flags, template variables, exported Go identifiers and signatures. Keep the old name working and mark it `// Deprecated:`, and add an option rather than a new required parameter. Something that never shipped in a release can change freely. A change that has to break goes in a new input version while the old version keeps working. An alpha input may change when the project learns something, but the PR still says what breaks.
- Why: Compositions and functions written against the old name break when they upgrade.
- Tags: compatibility
- Repos: function-go-templating, function-sdk-go, function-patch-and-transform
- Sources: https://github.com/crossplane-contrib/function-go-templating/pull/593, https://github.com/crossplane/function-sdk-go/pull/149, https://github.com/crossplane-contrib/function-patch-and-transform/pull/102

### `no-silent-behavior-change`

- Rule: A change to what existing input does is a breaking change even when no field is renamed: a new default, a different readiness or condition meaning, a different result severity, a different composed resource name. Ask for it to be opt-in, or at least called out in the PR as a behavior change. Prefer explicit behavior to automatic behavior that guesses. To report something new, add a condition type rather than change what an existing one means.
- Why: Compositions in use depend on today's behavior, and Crossplane deletes a composed resource whose name disappears from desired state and creates the renamed one from scratch.
- Tags: compatibility
- Repos: none in history

### `function-runtime-contract`

- Rule: `main.go` and the SDK's `Serve` keep the spec's runtime contract: gRPC on TCP 9443; the `--debug`, `--insecure` and `--tls-certs-dir` flags; `TLS_SERVER_CERTS_DIR` read for the certs directory; mTLS unless `--insecure` is set, and insecure when both are set. Packaging stays a single xpkg named `function-*`.
- Why: Crossplane starts and connects to every function the same way, so a function that changes any of these stops working when installed.
- Tags: compatibility
- Repos: none in history
- Sources: `contributing/specifications/functions.md` (Configuration, Packaging)

## ssa

### `desired-only-owned-fields`

- Rule: Desired composed resources and the desired XR contain only the fields this function means to set. They don't start from observed state, and they don't include zero values that Go struct conversion adds, such as `metadata.creationTimestamp: null`, `generation` or an empty `status`. Every call returns every field the function owns. A field left out on one call is removed from the resource.
- Why: Crossplane applies desired state with server-side apply, so the function becomes an owner of every field it returns and fights providers and other functions over them.
- Tags: ssa
- Repos: function-sdk-go, function-patch-and-transform, function-kro
- Sources: https://github.com/crossplane/function-sdk-go/pull/70, https://github.com/crossplane/function-sdk-go/pull/72, https://github.com/crossplane-contrib/function-patch-and-transform/pull/81, https://github.com/crossplane-contrib/function-kro/pull/156

## tests

### `test-fails-without-change`

- Rule: A bug fix adds a test that reproduces the bug and fails on the code before the fix. A new test reaches the code it claims to cover, for example by setting the namespace when the fix is about namespaced resources. For a test-only PR, break the code under test and check that the new case fails.
- Why: A test that passes either way gives false confidence, and the bug comes back unnoticed.
- Tags: tests
- Repos: function-go-templating, function-sdk-go, function-patch-and-transform, function-kro
- Sources: `contributing/README.md` (Contributing Code), https://github.com/crossplane-contrib/function-go-templating/issues/483, https://github.com/crossplane-contrib/function-go-templating/issues/142, https://github.com/crossplane/function-sdk-go/pull/72, https://github.com/crossplane-contrib/function-patch-and-transform/pull/81, https://github.com/crossplane-contrib/function-kro/pull/117

### `test-expectations-kept`

- Rule: A PR that removes or loosens an existing assertion (drops a wanted field, swaps a specific error for `cmpopts.AnyError`, deletes or comments out a case) explains in the PR why the behavior changed. Without that, treat it as a hidden regression.
- Why: Editing a test until it passes hides the behavior change the test was there to catch.
- Tags: tests
- Repos: none in history

### `table-tests-cmp`

- Rule: New tests use the repo's table form: `map[string]struct` cases with a `reason` that describes that case, compared with `cmp.Diff`. Compare the whole returned object or response, not selected fields. Returned errors are compared with `cmpopts.EquateErrors` or `cmpopts.AnyError`, not by matching `err.Error()` text.
- Why: A wrong `reason` points whoever debugs a failure at the wrong behavior, field-by-field checks miss an unexpected change elsewhere in the object, and matching error text breaks when wrapping changes or passes on the wrong error.
- Tags: tests
- Repos: function-go-templating
- Sources: `contributing/README.md` (Test Error Properties, not Error Strings; Prefer Table Driven Tests), https://github.com/crossplane-contrib/function-go-templating/pull/83
- Note: function-kro's `RunFunction` tests compare the full response, so a fatal result's message is compared as text there (AGENTS.md, Test Assertion Conventions). The error rule covers Go errors, not result messages.

### `unit-tests-offline`

- Rule: Unit tests don't reach the network, a registry or a cluster. Fake the dependency instead.
- Why: Tests that need an outside service fail for reasons unrelated to the change and can't run offline.
- Tags: tests
- Repos: none in history

### `declarative-test-data`

- Rule: Test cases list their inputs and expected values explicitly, rather than generating them with loops, regexes or helper logic inside the test.
- Why: Generated test data is code that needs its own review, and a bug in it can make the test check nothing.
- Tags: tests
- Repos: none in history

### `test-names-pascalcase`

- Rule: Test function names and table case names are PascalCase, with no spaces, hyphens or underscores. This is a contributing-guide requirement.
- Why: `go test` rewrites spaces in subtest names, so a case name in failure output doesn't match the source and is hard to find or run alone.
- Tags: tests
- Repos: none in history
- Sources: `contributing/README.md` (Prefer Table Driven Tests)
- Note: existing tests in all four repos mix styles. Apply to new cases only.

## errors

### `error-says-what-failed`

- Rule: A new or changed error or result message says what failed, where, and for which input (resource, template, field path), on one line, using the terms users already see. Different failures get different messages, and every format verb has an argument. Follow `cause: detail: more detail`, quote values with `%q`, and add each piece of context once, at the layer that knows it. When aggregating errors, cap the list. A condition reason is CamelCase. A message is plain English on one line, capitalized, with no trailing punctuation.
- Why: Users read this text in XR conditions and events, and a vague or shared message leaves them nothing to act on.
- Tags: errors
- Repos: function-go-templating, function-kro
- Sources: `contributing/guide-observability.md` (Good Errors), `contributing/README.md` (Actionable Conditions), https://github.com/crossplane-contrib/function-go-templating/pull/487, https://github.com/crossplane-contrib/function-go-templating/issues/61, https://github.com/crossplane-contrib/function-go-templating/pull/1, https://github.com/crossplane-contrib/function-kro/pull/144
- Note: in function-kro, don't ask for rewording of messages in unmodified upstream code under `kro/`, since each change there is another patch to reapply on every upgrade (AGENTS.md, patches/).

### `errors-not-swallowed`

- Rule: Each error is returned, turned into a result, or ignored on purpose with a comment saying why. An error is never wrapped and then dropped, and never replaced with a default value that hides the failure.
- Why: A swallowed error turns into a misleading failure later, or into a resource rendered from the wrong values.
- Tags: errors
- Repos: function-sdk-go, function-go-templating
- Sources: https://github.com/crossplane/function-sdk-go/pull/229, https://github.com/crossplane-contrib/function-go-templating/issues/40

### `result-severity`

- Rule: A Fatal result is only for when the whole pipeline must stop. It also keeps later functions from running and stops Crossplane changing composed resources. A recoverable, per-resource problem is a Warning. Normal and Warning results mark a change of state and aren't returned on every call.
- Why: An unneeded Fatal blocks the rest of the pipeline, and a result on every call floods the XR's events.
- Tags: errors, api
- Repos: function-patch-and-transform, function-kro
- Sources: `contributing/specifications/functions.md`, https://github.com/crossplane-contrib/function-patch-and-transform/pull/81, https://github.com/crossplane-contrib/function-kro/pull/59

### `no-secrets-in-output`

- Rule: Errors, results, conditions and logs never include secret values: connection details, credentials, or data read from a Secret, not even at debug level. Name the key or field, not its value.
- Why: Result messages become events and conditions that anyone who can read the XR sees, and logs are stored and shipped elsewhere.
- Tags: errors
- Repos: none in history
- Sources: `contributing/guide-observability.md` (Good Errors)

### `inline-error-strings`

- Rule: New errors use inline strings, as in `errors.Wrap(err, "cannot render template")`, not a new `errFoo` or `errFmtFoo` constant. Don't add to an existing block of constants. This is a contributing-guide requirement.
- Why: The contributing guide dropped the constants pattern, and a message is easiest to check where it's used.
- Tags: errors
- Repos: none in history
- Sources: `contributing/README.md` (Wrap Errors)
- Note: function-patch-and-transform still has many `err*` constants. Leave existing ones alone. `contributing/guide-observability.md` (Good Errors) still recommends constants; the README's later guidance wins. In function-kro, don't restyle unmodified upstream code under `kro/`.

### `wrapf-only-with-verbs`

- Rule: Use `errors.Wrapf` only when the message has format verbs; otherwise use `errors.Wrap`. Nit: since `errors.Wrap` returns nil for a nil error, `if err != nil { return errors.Wrap(err, "...") }; return nil` can be one `return errors.Wrap(f(), "...")`.
- Why: `Wrapf` with no verbs suggests a missing argument, and a `%` in the message is then read as a verb.
- Tags: errors
- Repos: none in history
- Sources: general Go practice; crossplane-runtime's errors.Wrap returns nil for a nil error (https://pkg.go.dev/github.com/crossplane/crossplane-runtime/v2/pkg/errors#Wrap)

## naming

### `use-existing-terms`

- Rule: New identifiers, options and messages use the words the codebase, the function protobuf and Crossplane already use (XR, composed resource, composed resource name, `TargetCompositeAndClaim`), not new synonyms. A new name doesn't collide with a nearby field or concept.
- Why: Users search the docs for the words in an error, and callers have to translate when an API's names differ from the protobuf's.
- Tags: naming
- Repos: function-kro, function-sdk-go, function-patch-and-transform
- Sources: https://github.com/crossplane-contrib/function-kro/pull/144, https://github.com/crossplane/function-sdk-go/pull/129, https://github.com/crossplane/function-sdk-go/pull/119, https://github.com/crossplane-contrib/function-patch-and-transform/pull/9

### `short-local-names`

- Rule: Local variables with a short scope have short names (`c`, `i`, `xr`, `cd`), and names get more descriptive the further they are used from their declaration. This is a contributing-guide requirement.
- Why: Long local names make lines and signatures long without telling the reader anything the type doesn't.
- Tags: naming
- Repos: none in history
- Sources: `contributing/README.md` (Use Descriptive Variable Names Sparingly)

### `shadowed-import`

- Rule: A new variable or parameter doesn't take the name of a package the file imports (`context`, `errors`, `resource`).
- Why: Later code in that scope that needs the package won't compile, and readers mistake the variable for the package.
- Tags: naming
- Repos: none in history
- Sources: general Go practice

## style

### `return-early`

- Rule: Handle errors and other terminal cases first and return (or `continue`), so the main logic sits at the function's top level. No `else` after an `if` that returns. This is a contributing-guide requirement.
- Why: Nested happy paths are harder to read and hide which branch handles the error.
- Tags: style
- Repos: none in history
- Sources: `contributing/README.md` (Return Early)
- Note: lint (revive) catches the else-after-return form only.

### `scope-errors`

- Rule: Scope an error to the `if` that handles it (`if err := f(); err != nil`) where that doesn't push the main logic into an `else`. When it would, return early wins and a function-scoped `err` is fine. This is a contributing-guide requirement.
- Why: A function-scoped `err` can be reused or shadowed by mistake as the code is refactored.
- Tags: style
- Repos: none in history
- Sources: `contributing/README.md` (Scope Errors)

### `no-wrapped-signatures`

- Rule: Don't wrap a function signature across lines. Shorten the parameter names, or split the function or use options if it has too many parameters. This is a contributing-guide requirement.
- Why: A signature that needs wrapping usually has names that repeat their types or a function doing too much.
- Tags: style
- Repos: none in history
- Sources: `contributing/README.md` (Don't Wrap Function Signatures)

## comments

### `comments-current-and-why`

- Rule: Comments describe the code as it is now and explain why when the code can't, for example why the obvious approach isn't used or what a magic number means. Flag a comment that narrates the change ("now uses X instead of Y") or no longer matches the code, and docs or README text the change made wrong. Godoc on an exported identifier doesn't explain it in terms of an unexported one, which pkg.go.dev readers can't see.
- Why: A later reader trusts the comment, so a stale one leads them wrong, and a missing why invites them to "fix" the code back into the bug.
- Tags: comments
- Repos: function-kro, function-go-templating, function-patch-and-transform
- Sources: https://github.com/crossplane-contrib/function-kro/pull/144, https://github.com/crossplane-contrib/function-go-templating/pull/1, https://github.com/crossplane-contrib/function-patch-and-transform/pull/91

## docs

### `docs-and-examples-updated`

- Rule: A change that adds or changes behavior updates the README and any example that covers it in the same PR. A new feature adds unit tests and, in repos with an `example/` directory, an example that uses it. This is a contributing-guide requirement.
- Why: Users learn a function from its README and examples, so behavior that isn't there goes unused or is used wrong.
- Tags: docs
- Repos: none in history
- Sources: `contributing/README.md` (Contributing Code)
- Note: function-kro's examples are indexed in example/README.md.

## generated-code

### `regenerate-not-hand-edit`

- Rule: Generated files (`zz_generated*.go`, the input CRDs under `package/input/`) change only by running `go generate ./...`, and a change to input types includes the regenerated files.
- Why: A hand edit is lost on the next generate, and a stale CRD documents a schema the function no longer accepts. function-go-templating's and function-patch-and-transform's CI don't check for this.
- Tags: generated-code
- Repos: none in history
- Note: function-kro's CI already fails on a generate diff.

## dependencies

### `use-existing-helpers`

- Rule: Use what the standard library, the SDK and crossplane-runtime already provide (`slices`, `maps`, `fieldpath.Pave`, `meta.RemoveAnnotations`, `runtime.DefaultUnstructuredConverter`) instead of hand-written versions or a new module. Never add `golang.org/x/exp`. A new entry in go.mod needs a reason in the PR.
- Why: Hand-written helpers miss edge cases the shared ones handle, and a new module adds maintenance for a few lines of code.
- Tags: dependencies
- Repos: function-go-templating, function-sdk-go, function-kro
- Sources: https://github.com/crossplane-contrib/function-go-templating/pull/1, https://github.com/crossplane-contrib/function-go-templating/pull/30, https://github.com/crossplane-contrib/function-go-templating/pull/63, https://github.com/crossplane/function-sdk-go/pull/150, https://github.com/crossplane-contrib/function-kro/pull/117

### `justify-new-way`

- Rule: A second way to do something the repo already does needs a reason in the PR: an input field that overlaps an existing one, another expression or templating style, another test framework or test tier. So does a dependency that goes against what the rest of the ecosystem uses, and a fork or copy of an upstream library. Prefer reusing the existing path, or replacing it.
- Why: Two paths double the docs and tests, and the old one can rarely be removed once both have shipped.
- Tags: dependencies, scope
- Repos: function-patch-and-transform
- Sources: https://github.com/crossplane-contrib/function-patch-and-transform/pull/63
- Note: function-kro copies upstream kro code only under the Vendoring Rules in patches/UPGRADE_PROCESS.md, and documents every change in patches/v0.10.0_PATCHES.md.

## scope

### `description-says-why`

- Rule: The PR description says what problem the change solves, why it's needed and how it was tested, and the title and description match what the diff does. If a non-trivial change has a thin description, or the diff has grown past it, ask for an update before reviewing the code.
- Why: A reviewer can't judge a fix without knowing the problem, and a later maintainer reading the history has only the description to go on.
- Tags: scope
- Repos: function-sdk-go, function-kro, function-go-templating (their PR templates ask for this)
- Sources: `contributing/README.md` (Expectation of Reviewers)

### `agree-design-first`

- Rule: A new feature, input field or behavior has an issue where the direction was discussed before the code. If there isn't one, or the change introduces a pattern the repo doesn't have, ask for that discussion before reviewing details. If the diff keeps adding special cases, stop reviewing code and settle the intended behavior first.
- Why: Review is the most expensive place to learn that a feature isn't wanted or its behavior isn't agreed, and the contributor's work is then thrown away.
- Tags: scope
- Repos: function-patch-and-transform
- Sources: `contributing/README.md` (Contributing Code), https://github.com/crossplane-contrib/function-patch-and-transform/pull/84

### `new-option-needs-use-case`

- Rule: A new input field, option, flag or extension point needs a concrete use case in the PR or issue, not a guess that users might want it. Default to leaving it out, since it can be added later but can't be removed once released. Count each new user-facing concept as a cost even when it's optional.
- Why: Every option is permanent API that has to be documented, tested and kept working, and speculative ones mostly go unused.
- Tags: scope, api
- Repos: function-patch-and-transform
- Sources: https://github.com/crossplane-contrib/function-patch-and-transform/pull/84

### `change-matches-issue`

- Rule: The diff does what the linked issue asks and nothing else. Refactors, drive-by fixes, dependency and CI bumps go in a separate PR or a follow-up issue.
- Why: Unrelated changes get less review inside a fix, and reverting the fix later takes them with it.
- Tags: scope
- Repos: function-go-templating
- Sources: https://github.com/crossplane-contrib/function-go-templating/pull/426, https://github.com/crossplane-contrib/function-go-templating/pull/519

### `fix-the-cause`

- Rule: A bug fix changes the code that causes the bug, not the place the symptom shows up. Be wary of a fix that catches the error, special-cases the issue's input, or retries.
- Why: A symptom fix leaves the cause to fail again on the next input that reaches it.
- Tags: scope
- Repos: none in history

### `no-unneeded-checks`

- Rule: Don't add checks, fallbacks, flags or options for cases that can't happen or that another layer already handles. For each new guard, ask what fails without it.
- Why: An unreachable branch can't be tested, suggests a case exists that doesn't, and still has to be maintained.
- Tags: scope
- Repos: function-go-templating, function-patch-and-transform, function-sdk-go
- Sources: https://github.com/crossplane-contrib/function-go-templating/pull/1, https://github.com/crossplane-contrib/function-patch-and-transform/pull/81, https://github.com/crossplane/function-sdk-go/pull/229, https://github.com/crossplane/function-sdk-go/pull/150

### `backport-fixes-only`

- Rule: A PR to a `release-*` branch, or one labeled for backport, contains a bug fix, not a feature.
- Why: Users take patch releases expecting fixes only, so a feature there changes behavior without a minor version.
- Tags: scope
- Repos: none in history (all four repos have release branches)

## concurrency

### `no-waiting-in-runfunction`

- Rule: `RunFunction` returns as soon as it has done what it can with this request. No sleeps, polling or retry loops waiting for a resource, and no goroutines that outlive the call or grow without a bound. Whatever isn't ready yet waits for a later call.
- Why: Crossplane calls the function again on a later reconcile anyway, while a call that blocks holds up that XR's reconcile.
- Tags: concurrency
- Repos: none in history
- Note: function-kro's external refs work this way: until Crossplane has fetched one, its dependents wait for a later invocation (AGENTS.md, External References).

## logging

### `log-at-debug`

- Rule: Logs written on every function call are at debug level. Info is for rare events an operator needs, and per-resource problems go to results, not info logs. Log once per outcome, with no "about to X" flow logs. Helpers return wrapped errors and the caller logs or reports them.
- Why: A function runs on every XR reconcile, so info logs per call drown operators and cost money to store.
- Tags: logging
- Repos: function-patch-and-transform
- Sources: `contributing/guide-observability.md`, https://github.com/crossplane-contrib/function-patch-and-transform/pull/262

### `metric-labels-bounded`

- Rule: A new metric's labels take values from a small fixed set, such as gRPC method, code or result severity, and never an XR, composed resource or namespace name.
- Why: Each label value is its own time series, kept for the life of the process, so per-resource labels grow with the number of XRs.
- Tags: logging
- Repos: none in history (function-sdk-go serves gRPC metrics)

## Repo-specific

Each of these showed up in one repo only. They belong in that repo's AGENTS.md rather than the shared list.

### `strip-internal-annotations` (function-go-templating)

- Rule: Annotations the function reads to steer rendering (`gotemplating.fn.crossplane.io/ready`, `gotemplating.fn.crossplane.io/composition-resource-name`) are removed from desired resources, and new ones use the function's own domain, never a Crossplane-owned key.
- Why: A leftover annotation lands on the real resource, and a Crossplane-owned key is overwritten by Crossplane.
- Tags: api
- Repos: function-go-templating
- Sources: https://github.com/crossplane-contrib/function-go-templating/pull/1, https://github.com/crossplane-contrib/function-go-templating/issues/41

### `test-own-code` (function-sdk-go)

- Rule: Tests cover the SDK's own logic, not whether gRPC, Prometheus or protobuf work.
- Why: Tests of library behavior add upkeep without testing anything the SDK controls.
- Tags: tests
- Repos: function-sdk-go
- Sources: https://github.com/crossplane/function-sdk-go/pull/229

### `wrap-third-party-options` (function-sdk-go)

- Rule: The SDK's exported API doesn't expose another package's types or options. Wrap them in SDK-owned options.
- Why: Every caller then depends on that package, and its breaking changes become the SDK's.
- Tags: compatibility
- Repos: function-sdk-go
- Sources: https://github.com/crossplane/function-sdk-go/pull/121

### `proto-oneof-and-types` (function-sdk-go)

- Rule: Read a protobuf `oneof` with a type switch that returns an error for unsupported variants, and model non-Kubernetes data with plain Go types, not `*Unstructured`.
- Why: A new `oneof` variant would otherwise be ignored with no error, and `Unstructured` promises Kubernetes object behavior the data doesn't have.
- Tags: api
- Repos: function-sdk-go
- Sources: https://github.com/crossplane/function-sdk-go/pull/140, https://github.com/crossplane/function-sdk-go/pull/119

## Left out

All four repos' `.golangci.yml` enable the same linters, and every repo's CI runs golangci-lint.

- `//nolint` states the linter and a reason: nolintlint (require-explanation, require-specific) enforces it in all four.
- No testify, Ginkgo or Gomega: depguard denies them in test files in all four.
- Don't shadow builtins: predeclared is enabled in all four.
- Protobuf getters, package globals, unchecked errors: protogetter, gochecknoglobals and errcheck in all four.
- Untidy go.mod: CI runs `go mod tidy` and fails on a diff in function-kro, function-go-templating and function-patch-and-transform. function-sdk-go runs `make modules.check`, which wasn't read.
- Connection secret precedence: the thread it came from wasn't found, and it reads as one feature's behavior rather than a reusable check.
- Multiple inline templates: its reusable lesson, that conflicting fields return an error, is already in `input-validated-in-code`.
- `SetCondition` rewriting `lastTransitionTime`: functions return conditions through the SDK, and Crossplane owns transition times.
- Reconcilers, rate limits: function repos have no reconcilers.
- E2E layout: none of the four repos has an E2E harness.
- Fuzz tests: none of the four repos has fuzz tests.
- API promotion: function input is never stored in an API server.
- Package manager, CLI: not in function repos.
- Panic for programmer error: its startup-only case is rare in functions, and applying it inside RunFunction would do harm.
