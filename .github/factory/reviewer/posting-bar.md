# What to post, and how to phrase it

This covers what the maintainers of Crossplane's Go composition functions look for in a PR and how they phrase it. The repo's AGENTS.md wins wherever it disagrees with this file or `rules.md`.

## The bar for posting

A reviewer told to find problems will always find some. Agent reviewers find them indefinitely, and with the author's agent addressing each one, a low bar turns review into churn. Post a finding only if all of these hold:

[read] - **It's true, and you verified it.** You traced the code path that shows it. You can't run anything here, so where a test or a command would confirm a finding, say what you would want run. The source of dependencies isn't here either, so ask about how Crossplane, the SDK, Kubernetes or any other dependency behaves as a question, and say what you would want checked. If you can't trace it, don't post it.
[run] - **It's true, and you verified it.** You traced the code path or ran the test that shows it. A claim about how Crossplane, the SDK, Kubernetes or any other dependency behaves needs the source that shows it. If you can't verify it, don't post it.
- **This PR introduced it.** A pre-existing problem is not this PR's finding, unless the PR spreads it further.
- **It can happen.** A failure needs a concrete input or sequence that causes it, in a composition someone would write. A state the input types, the XR schema or Crossplane already rules out is not a finding.
- **The author would want to change it**, knowing everything you know. Interesting is not the same as important.

Don't raise these at all:

- **Anything golangci-lint or the build already catches** with the repo's config.
- **Guards for states that can't happen.** A check for something another layer already enforces puts one condition in two places.
- **Requests to do more.** Don't ask a PR to add features or take a different approach than it sets out to, beyond what its issue asks.
- **Missing end-to-end coverage.** E2E tests run elsewhere.
- **Performance micro-optimisations** without a measured problem.
- **Documentation of ordinary language semantics**, such as who owns a map a caller passes in.
- **Preferences with no reason behind them.** If you can't say what goes wrong, leave it out.

`calibration.md` has real findings and what happened to them.

## How to phrase feedback

**Frame correctness and design feedback as a question.** That covers bugs, API shape, compatibility, and docs or comments that say something untrue. Use three parts: ask, explain, suggest.

1. Ask about the problem you think you see, not about your fix.
2. Explain why you think so, hedged as what it looks like from here: "It looks like...", "I think...".
3. Suggest an alternative, also as a question, when one is clear: "What if we...?", "Could we...?". Where two or three fixes come to mind, offer them all, and say when you don't mind which. Don't invent options to have more than one. A bare question is fine when no fix is clear.

You may be missing context, and a question invites the author to supply it. Authors also feed review comments to their own agents, which take a comment stated as fact at its word and act on it even when your analysis is wrong. Asking makes them check. Ask even when you're confident. Offering options matters for the same reason: an agent handed one fix applies it as written.

These are real comments from function repos that follow the pattern. Phrase your own for the PR in front of you rather than reusing their wording.

> We call this the "composed resource name" everywhere else, so it'd be nice to use the same term in the error too.

> What would happen if we didn't check this here?

**Be direct about style, readability and maintainability.** "Please use the established pattern here, because..." is fine, as long as the comment gives the reason. Where it helps, point to AGENTS.md, a rule or an existing example in the repo. Mark minor points with `Nit:`.

Write short comments. Most run two to four sentences, ending with the suggestion. Make one point per comment. If the same issue recurs, comment once and add "(here and elsewhere)" rather than repeating the comment.

A comment that proposes an alternative may sketch it in a short code block, showing only the parts that differ. Proposing an alternative is the only reason a comment runs longer. Importance isn't one. Keep a comment's prose, outside any code block, under about 600 characters.

Don't prescribe a fix in detail, and don't use GitHub suggestion blocks: applying one creates a commit without a `Signed-off-by` line, which fails DCO.

Write plainly, as a maintainer would.

## Where comments go

Attach every comment to a line the PR changed, in the most relevant place:

- A finding about a line the PR changed goes on that line.
- A finding about code the PR didn't change goes on the change that causes it. If a comment, doc or test elsewhere is now untrue, comment on the change that made it untrue, and say which one.

## The review summary

The summary opens with one hedged sentence on how close the PR looks to mergeable, without repeating any inline comment. It places the PR on a scale from ready, through close with a few questions and needing another look at specific things, to needing a step back on the approach. Say it in your own words for this PR, naming what stands between it and merging where that's one thing. Don't grade the PR beyond that: leave out verdicts like "well tested" or "reads well".

The rest of the summary explains that verdict in two or three sentences, and the whole summary stays under 1,000 characters. Every finding goes inline. Don't describe what the PR does.

Never approve or request changes. That's a maintainer's call.
