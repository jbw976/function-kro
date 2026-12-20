#!/usr/bin/env python3
"""Post our reviewer's findings on a PR as one COMMENT review.

Runs in a job with no model. The findings come from a run that read and ran the
PR's code, so they're untrusted: this checks their shape and size, never
approves or requests changes, and escapes HTML comment openers. GitHub rejects a
whole review if one comment targets a line outside the diff, so comments on such
lines move into the summary instead. Adapted from Modelplane's post_review.py,
by way of the review bake-off.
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--pr", required=True, type=int)
    ap.add_argument("--dir", required=True)
    args = ap.parse_args()
    d = pathlib.Path(args.dir)

    meta = json.loads((d / "meta.json").read_text())
    cost = {}
    if (d / "cost.json").exists():
        try:
            cost = json.loads((d / "cost.json").read_text())
        except json.JSONDecodeError:
            cost = {}
    if not (d / "findings.json").exists():
        # A run without findings output (budget hit, error) posts nothing. Its
        # artifact holds the log.
        print("no findings.json; not posting", file=sys.stderr)
        print(json.dumps(cost))
        return 0
    answer = json.loads((d / "findings.json").read_text())

    summary = unmark(str(answer.get("summary", "")))[:MAX_SUMMARY]
    findings = answer.get("findings", [])
    if not isinstance(findings, list):
        findings = []
    valid = commentable(args.repo, args.pr)

    comments, moved, dropped = [], [], 0
    for f in findings:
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
            moved.append(f"**`{path}` line {line}:** {body}")

    parts = [f"**Factory review** of {meta['head'][:12]}.", "", summary]
    if moved:
        parts += ["", "Findings on lines outside the diff:", ""] + [f"- {m}" for m in moved]
    footer = (
        f"<sub>Cost ${cost.get('total_cost_usd') or 0:.2f}, {cost.get('num_turns') or 0} turns, "
        f"{(cost.get('duration_ms') or 0) / 60000:.1f} min. Reviewer commit {meta['reviewer_commit'][:12]}, "
        f"run {meta['run_id']}."
    )
    if dropped:
        footer += f" {dropped} malformed or over-cap findings dropped."
    parts += ["", footer + "</sub>"]
    review = {"commit_id": meta["head"], "event": "COMMENT", "body": "\n".join(parts), "comments": comments}

    try:
        gh("api", "-X", "POST", f"repos/{args.repo}/pulls/{args.pr}/reviews", "--input", "-", data=json.dumps(review))
    except RuntimeError as e:
        # One bad line rejects the whole review. Retry with every comment in
        # the summary rather than lose the review.
        print(f"first post failed, retrying without inline comments: {e}", file=sys.stderr)
        extra = [f"- **`{c['path']}` line {c['line']}:** {c['body']}" for c in comments]
        review["body"] = "\n".join(parts[:-2] + ["", "Inline comments that GitHub refused:", ""] + extra + parts[-2:])
        review["comments"] = []
        gh("api", "-X", "POST", f"repos/{args.repo}/pulls/{args.pr}/reviews", "--input", "-", data=json.dumps(review))
    print(f"posted {len(comments)} inline comments, {len(moved)} moved to the summary, {dropped} dropped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
