#!/usr/bin/env python3
"""Turns `git diff --text` (stdin) into a diff.patch the reviewers can read
and search (stdout). Usage: diff-text.py [dir for the uncut diffs]

`--text` is there so a script with a NUL byte in it can't hide its change
behind "Binary files differ". But then the patch holds whatever bytes the
PR's files hold: one NUL makes the reviewers' Grep call the whole patch a
binary file and match nothing in it, and one image adds its size in bytes
and pushes the patch past what their Read tool opens.

The PR picks those bytes, so nothing here may let it pick what the reviewer
sees. No line of any file's diff is dropped and no text in a line is
dropped. What changes:

- Anything that isn't text is written as a mark: <0xNN> for a byte (control
  characters, carriage return included, and bytes that aren't UTF-8),
  <U+NNNN> for a Unicode control or direction-changing character,
  <0xNN xN> for the same byte four or more times running, and
  <N bytes not text> for sixteen or more mixed ones running. The text
  around them stays where it is.
- One file's diff is cut at a size, with a line saying so. All of it, marked
  the same way, is then written to its own file in the given directory, and
  the line names that file. A file with a NUL byte, which is what makes git
  call a file binary, is cut much sooner.
- A file with a NUL byte and no line of plain text at all (an image, as a
  rule) becomes its header and one line. A single line of text anywhere in
  its diff, and it is treated like any other file.

The output is UTF-8 with no control characters but tab and newline. Every
line this script adds starts with "[factory:", which prompt.md explains to
the reviewers.
"""

import os
import re
import sys

# What one file's diff may add to the patch, and what a file with a NUL may.
# The reviewers' Read tool opens at most 256 KB at a time.
MAX_FILE = 150_000
MAX_NUL_FILE = 8_000
# Runs of what isn't text. Invalid UTF-8 decodes to U+DC80..DCFF below.
ODD = re.compile("[\x00-\x08\x0b-\x1f\x7f\udc80-\udcff]+")
# Unicode's own controls and format characters (the C1 block, U+0085, the
# direction overrides, zero-width marks) and its line and paragraph breaks.
UNI = re.compile("[\x80-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff\ufff9-\ufffb]")


def byte(c):
    c = ord(c)
    return c - 0xDC00 if c >= 0xDC80 else c


def mark(m):
    run = m.group()
    if len(run) >= 4 and len(set(run)) == 1:
        return "<0x%02X x%d>" % (byte(run[0]), len(run))
    if len(run) >= 16:
        return "<%d bytes not text>" % len(run)
    return "".join("<0x%02X>" % byte(c) for c in run)


def clean(text):
    text = ODD.sub(mark, text)
    return UNI.sub(lambda m: "<U+%04X>" % ord(m.group()), text)


def section(raw, n, full_dir):
    """One file's part of the patch, as text."""
    text = raw.decode("utf-8", "surrogateescape")
    head, _, body = text.partition("\n")
    has_nul = "\x00" in body
    out = clean(text)
    if has_nul:
        # A changed or context line that is all text. Those come after the
        # first hunk line; what is before it is git's own header.
        hunks = body.partition("\n@@")[2].split("\n")[1:]
        plain = any(len(line) > 1 and line[0] in " +-" and not ODD.search(line) and not UNI.search(line) for line in hunks)
        if not plain:
            return "%s\n[factory: a binary file with no line of text. Its diff, %d bytes, isn't shown.]\n" % (clean(head), len(raw))
    limit = MAX_NUL_FILE if has_nul else MAX_FILE
    if len(out) > limit:
        cut = out.rfind("\n", 0, limit) + 1
        where = "It isn't kept anywhere else: open the file itself."
        if full_dir:
            name = "diff-full-%04d.patch" % n
            with open(os.path.join(full_dir, name), "w", encoding="utf-8") as f:
                f.write(out)
            where = "All of it is in %s, in the directory this file is in." % name
        out = out[:cut] + "[factory: this file's diff was cut here, after %d of its %d characters. %s]\n" % (cut, len(out), where)
    return out


full_dir = sys.argv[1] if len(sys.argv) > 1 else None
# UTF-8 whatever the runner's locale says.
sys.stdout.reconfigure(encoding="utf-8")
data = sys.stdin.buffer.read()
# Each file's diff starts at a "diff --git " line. Inside a file's diff every
# line starts with +, -, a space, @ or a backslash, and a carriage return
# doesn't start a line, so content can't fake one.
parts = [p for p in re.split(rb"(?m)^(?=diff --git )", data) if p]
sys.stdout.write("".join(section(p, i + 1, full_dir) for i, p in enumerate(parts)))
