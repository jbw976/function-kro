#!/usr/bin/env python3
"""Post our reviewer's findings on a PR as one COMMENT review.

Runs in a job with no model. The findings come from a run that read and ran the
PR's code, so they're untrusted: this checks their shape and size, never
approves or requests changes, and escapes HTML comment openers. GitHub rejects a
whole review if one comment targets a line outside the diff, so comments on such
lines move into the summary instead. It posts nothing for a review
copilot-report.sh doesn't count, and nothing when the newest factory review of
the same head commit came from the same reviewer commit with the same number
of blocking findings. It writes what it did to --outcome, and copilot-report.sh
counts only a review that is on the PR. Adapted from Modelplane's
post_review.py, by way of the review bake-off.
"""

import argparse
import json
import pathlib
import re
import subprocess
import sys

MAX_COMMENTS = 25
MAX_COMMENT = 4_000
MAX_SUMMARY = 6_000
# GitHub refuses a review body over 65,536 characters.
MAX_BODY = 60_000
HEADER = "**Factory review**"
HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(?P<start>\d+)(?:,(?P<count>\d+))? @@")


def gh(*args, data=None):
    """Run gh and return its stdout, or raise with GitHub's error body."""
    proc = subprocess.run(
        ["gh", *args], input=data, capture_output=True, text=True, check=False
    )
    if proc.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])} failed: {proc.stdout}\n{proc.stderr}")
    return proc.stdout


def commentable(repo, pr):
    """The (path, line) pairs on the right side of the PR's diff."""
    out = gh("api", "--paginate", "--slurp", f"repos/{repo}/pulls/{pr}/files?per_page=100")
    files = [f for page in json.loads(out) for f in page]
    lines = set()
    for f in files:
        patch = f.get("patch") or ""
        line = None
        for row in patch.split("\n"):
            m = HUNK.match(row)
            if m:
                line = int(m.group("start"))
                continue
            if line is None or row.startswith("-") or row.startswith("\\"):
                continue
            lines.add((f["filename"], line))
            line += 1
    return lines


def unmark(text):
    return text.replace("<!--", "&lt;!--")


def unfinished(d):
    """Why copilot-report.sh calls this review unfinished, or None when the
    review counts. The two must agree, or the PR would show a review for a run
    its status says didn't count."""
    try:
        answer = json.loads((d / "findings.json").read_text())
    except FileNotFoundError:
        return "no findings.json"
    except (OSError, ValueError):
        return "findings.json isn't JSON"
    if not isinstance(answer, dict) or not isinstance(answer.get("findings"), list):
        return "findings.json has no findings list"
    if not all(isinstance(f, dict) for f in answer["findings"]):
        return "findings.json has a finding that isn't an object"
    try:
        cost = json.loads((d / "cost.json").read_text())
    except (OSError, ValueError):
        cost = {}
    if not isinstance(cost, dict):
        cost = {}
    # A request the model guard refused is work a reviewer didn't get.
    refused = cost.get("model_refused")
    if isinstance(refused, dict) and any(isinstance(v, (int, float)) and v > 0 for v in refused.values()):
        return "the model guard refused a request"
    # Reviewers whose Bash commands all failed, or who ran none, answered
    # from reading alone.
    commands = cost.get("commands")
    if not isinstance(commands, dict):
        return "couldn't count the reviewer's commands"
    ran, failed = commands.get("bash") or 0, commands.get("bash_failed") or 0
    if not (isinstance(ran, int) and isinstance(failed, int) and ran > failed):
        return "no Bash command worked in the VM"
    return None


def marker(reviewer, blocking):
    """What a review records about itself, at the end of its body. Findings
    and the summary have every `<!--` escaped, so only this script writes a
    comment into the body."""
    return f"<!-- factory-review reviewer={reviewer} blocking={blocking} -->"


MARKER = re.compile(r"<!-- factory-review reviewer=([0-9a-f]{40}) blocking=(\d+) -->")


def latest_review(repo, pr, head):
    """(reviewer commit, blocking count) of the newest factory review of this
    head commit on the PR, or None."""
    out = gh("api", "--paginate", "--slurp", f"repos/{repo}/pulls/{pr}/reviews?per_page=100")
    reviews = [r for page in json.loads(out) for r in page]
    latest = None
    for r in reviews:
        body = r.get("body") or ""
        m = MARKER.search(body)
        if (r.get("commit_id") == head and (r.get("user") or {}).get("login") == "github-actions[bot]"
                and body.startswith(HEADER) and m):
            latest = (m.group(1), int(m.group(2)))
    return latest


def compose(head, summary, groups, footer):
    """The review body: the summary, then each (heading, items) group, then
    the footer. Items are dropped from the end until the body fits GitHub's
    limit, and the body says how many were left out."""
    kept = [list(items) for _, items in groups]
    left_out = 0
    while True:
        lines = [f"{HEADER} of {head[:12]}.", "", summary]
        for (heading, _), items in zip(groups, kept):
            if items:
                lines += ["", heading, ""] + [f"- {i}" for i in items]
        if left_out:
            lines += ["", f"{left_out} more finding(s) didn't fit here. They're in findings.json in the run's `review` artifact."]
        lines += ["", footer]
        body = "\n".join(lines)
        if len(body) <= MAX_BODY:
            return body
        for items in reversed(kept):
            if items:
                items.pop()
                left_out += 1
                break
        else:
            # The summary and footer are capped well under the limit, so
            # this only guards against a future change to those caps.
            return body[:MAX_BODY]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--pr", required=True, type=int)
    ap.add_argument("--dir", required=True)
    ap.add_argument("--outcome", required=True, help="where to write what this run did, for copilot-report.sh")
    args = ap.parse_args()
    d = pathlib.Path(args.dir)

    def outcome(on_pr, action, why=""):
        pathlib.Path(args.outcome).write_text(json.dumps({"on_pr": on_pr, "action": action, "why": why}))
        print(f"{action}{': ' + why if why else ''}", file=sys.stderr)
        return 0

    meta = json.loads((d / "meta.json").read_text())
    why = unfinished(d)
    if why:
        return outcome(False, "not posted", f"the review doesn't count ({why})")
    try:
        cost = json.loads((d / "cost.json").read_text())
    except (OSError, ValueError):
        cost = {}
    answer = json.loads((d / "findings.json").read_text())
    blocking = sum(1 for f in answer["findings"] if isinstance(f, dict) and f.get("severity") == "blocking")
    # A rerun of the same head from the same reviewer commit that reaches the
    # same verdict adds nothing. Anything else gets a new review, so the
    # newest review on the PR always agrees with the status.
    key = (meta["reviewer_commit"], blocking)
    if latest_review(args.repo, args.pr, meta["head"]) == key:
        return outcome(True, "skipped", f"a factory review of {meta['head']} with the same reviewer commit and verdict is already on PR {args.pr}")

    summary = unmark(str(answer.get("summary", "")))[:MAX_SUMMARY]
    valid = commentable(args.repo, args.pr)

    comments, moved, dropped = [], [], 0
    for f in answer["findings"]:
        try:
            path, line, body = str(f["path"]), int(f["line"]), unmark(str(f["body"]))[:MAX_COMMENT]
        except (KeyError, TypeError, ValueError):
            dropped += 1
            continue
        if len(comments) >= MAX_COMMENTS:
            dropped += 1
            continue
        if (path, line) in valid:
            comments.append({"path": path, "line": line, "side": "RIGHT", "body": body})
        else:
            moved.append(f"**`{unmark(path)}` line {line}:** {body}")

    footer = (
        f"<sub>Cost ${cost.get('total_cost_usd') or 0:.2f}, {cost.get('num_turns') or 0} turns, "
        f"{(cost.get('duration_ms') or 0) / 60000:.1f} min. {blocking} blocking finding(s). "
        f"Reviewer commit {meta['reviewer_commit'][:12]}, run {meta['run_id']}."
    )
    if dropped:
        footer += f" {dropped} malformed or over-cap findings dropped."
    footer += "</sub>\n" + marker(*key)
    outside = ("Findings on lines outside the diff:", moved)
    review = {"commit_id": meta["head"], "event": "COMMENT",
              "body": compose(meta["head"], summary, [outside], footer), "comments": comments}

    try:
        gh("api", "-X", "POST", f"repos/{args.repo}/pulls/{args.pr}/reviews", "--input", "-", data=json.dumps(review))
    except RuntimeError as e:
        # GitHub may have made the review and still answered with an error,
        # so look again before posting a second one.
        if latest_review(args.repo, args.pr, meta["head"]) == key:
            return outcome(True, "posted", f"the first post answered with an error, but the review is on the PR: {e}")
        # One bad line rejects the whole review. Retry with every comment in
        # the summary rather than lose the review.
        print(f"first post failed, retrying without inline comments: {e}", file=sys.stderr)
        refused = [f"**`{unmark(c['path'])}` line {c['line']}:** {c['body']}" for c in comments]
        review["body"] = compose(meta["head"], summary, [outside, ("Inline comments that GitHub refused:", refused)], footer)
        review["comments"] = []
        gh("api", "-X", "POST", f"repos/{args.repo}/pulls/{args.pr}/reviews", "--input", "-", data=json.dumps(review))
        comments = []
    return outcome(True, "posted", f"{len(comments)} inline comments, {len(moved)} moved to the summary, {dropped} dropped")


if __name__ == "__main__":
    sys.exit(main())
