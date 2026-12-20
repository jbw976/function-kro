# Calibrating findings

These are real review findings on Crossplane's Go function repos, and what happened to them. Use them to judge a finding before posting it. Reviewers there are wrong about as often as they're declined, and for consistent reasons.

## Posted and accepted

A maintainer on a function-kro PR that made two collection items with the same name an error:

<!-- vale off -->
> we call this the "composed resource name" everywhere else, so it'd be nice to use the same term in the error too
<!-- vale on -->

The author changed the message and the test that expected it. Short, names the existing term, and says where it's used.

On the same PR, about a comment explaining the new error:

<!-- vale off -->
> i think the part a future reader really needs is why we don't just add the namespace to the name
<!-- vale on -->

The comment was rewritten to say why the obvious fix (adding the namespace) would rename and recreate existing resources. A comment that says what the code does is less use than one that says why it doesn't do the obvious thing.

A maintainer on a function-sdk-go PR that added standard CLI options:

<!-- vale off -->
> I think we should include "TTL" as one of the standard CLI options. With realtime compositions being enabled by default, the TTL setting impacts the reconcile requeue time.
<!-- vale on -->

Accepted at once. It gives the reason in terms of what users see.

## Wrong

A reviewer on a function-kro PR that made an empty schema response fatal:

<!-- vale off -->
> I think this would lead to errors on compositions which only consist of kubernetes native resources.
<!-- vale on -->

It wouldn't: the function always fetches the XR's own CRD, so the response is never empty. The maintainers ran the core-types example to show it. Check the whole path the input takes, including what Crossplane always sends, before claiming a case breaks.

A maintainer on a function-go-templating PR that renamed an environment variable:

<!-- vale off -->
> This will be a breaking change for anyone using the current environment variable name. We should probably support both environment variable names for some period of time and then deprecate/remove the current one.
<!-- vale on -->

The author pointed out the variable had never shipped in a release, and the reviewer agreed. Something that never shipped can change freely. Check the release history before claiming a break.

## Declined

A maintainer approving a function-go-templating PR that added template options:

<!-- vale off -->
> I wonder if the default behavior should be `missingkey=error` since it's highly likely that it's a bug.
<!-- vale on -->

Declined: a pipeline can render a template before a later function fills in the missing value, so erroring would break valid compositions. A finding that changes a default needs the compositions it would break worked out first.

## What to take from this

- Report the evidence, not just the concern. "This could be nil" gives the author less than "this is nil when the XR omits `spec.parameters`, which its schema allows".
- Say when a finding rests on precedent alone, since nobody may have reviewed the precedent.
- A finding that adds guards, options or defensive code needs an observed failure behind it.
