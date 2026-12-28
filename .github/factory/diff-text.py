#!/usr/bin/env python3
"""Turns `git diff --text` (stdin) into a diff.patch the reviewers can read
and search (stdout). Usage: diff-text.py [dir for the uncut diffs [list file]]

`--text` is there so a script with a NUL byte in it can't hide its change
behind "Binary files differ". But then the patch holds whatever bytes the
PR's files hold: one NUL makes the reviewers' Grep call the whole patch a
binary file and match nothing in it.

The PR picks those bytes, so nothing here may let it pick what the reviewer
sees. There is one path for every file, text or not, and it drops nothing:
no line of a file's diff, and no text in a line. Earlier versions had a
shorter path for "binary" files, and each time a PR could dress a script up
as one. What changes in a file's diff:

- Anything that isn't text is written as a mark where it stood: <0xNN> for
  a byte (control characters, carriage return included, and bytes that
  aren't UTF-8), <U+NNNN> for a Unicode control, format or tag character,
  <0xNN xN> for the same byte four or more times running, and
  <N bytes not text> for sixteen or more mixed ones running. The text
  around a mark stays. A real binary file comes out as its few stretches of
  text between marks.
- Text in the file that itself reads like one of those marks gets its
  opening bracket written as <U+003C>, so a mark in the patch is always one
  this script made.
- A file's diff longer than MAX_FILE is cut there, after whole lines and
  never before the end of its `diff --git` line, with a line saying so. All
  of it, marked the same way, is written to its own file in the given
  directory, and the line names that file. Run without a directory (by
  hand, on a diff), nothing is cut: there would be nowhere to keep the rest.

The output is UTF-8 with no control characters but tab and newline. Every
line this script adds starts with "[factory:", which the reviewers' prompts
explain. The list file gets one line for each file whose diff has a mark or
a carriage return, for prepare-review.sh to put in pr.md.
"""

import os
import re
import sys

# What one file's diff may add to the patch. The reviewers' Read tool opens
# at most 256 KB at a time.
MAX_FILE = 150_000
# Runs of what isn't text. Invalid UTF-8 decodes to U+DC80..DCFF below.
ODD = re.compile("[\x00-\x08\x0b-\x1f\x7f\udc80-\udcff]+")
# Unicode's own controls and format characters (the C1 block, U+0085, the
# direction overrides, zero-width marks), its line and paragraph breaks, and
# the tag block, which spells text no reader sees.
UNI = re.compile("[\x80-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff\ufff9-\ufffb\U000e0000-\U000e007f]")
# Text that reads like a mark of ours.
LOOKS_LIKE_MARK = re.compile(r"<(?=(?:0x[0-9A-Fa-f]{2}(?: x\d+)?|U\+[0-9A-Fa-f]{4,6}|\d+ bytes not text)>)")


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
    """The text with everything that isn't text marked. Returns it and how
    many marks it took."""
    text = LOOKS_LIKE_MARK.sub("<U+003C>", text)
    text, a = ODD.subn(mark, text)
    text, b = UNI.subn(lambda m: "<U+%04X>" % ord(m.group()), text)
    return text, a + b


def section(raw, n, full_dir, odd):
    """One file's part of the patch, as text."""
    text = raw.decode("utf-8", "surrogateescape")
    crlf = "\r\n" in text
    out, marks = clean(text)
    head = out.partition("\n")[0]
    if marks:
        odd.append("%s (%d mark%s in its diff%s)" % (head[len("diff --git "):], marks, "" if marks == 1 else "s",
                                                    ", CRLF line endings" if crlf else ""))
    if full_dir and len(out) > MAX_FILE:
        # After whole lines, and never inside the header line, however long
        # a path makes it: without it the note would read as the end of the
        # file before.
        cut = max(out.rfind("\n", 0, MAX_FILE) + 1, len(head) + 1)
        name = "diff-full-%04d.patch" % n
        with open(os.path.join(full_dir, name), "w", encoding="utf-8") as f:
            f.write(out)
        out = out[:cut] + ("[factory: this file's diff was cut here, after %d of its %d characters. "
                           "All of it is in %s, in the directory this file is in.]\n" % (cut, len(out), name))
    return out


full_dir = sys.argv[1] if len(sys.argv) > 1 else None
list_file = sys.argv[2] if len(sys.argv) > 2 else None
# UTF-8 whatever the runner's locale says.
sys.stdout.reconfigure(encoding="utf-8")
data = sys.stdin.buffer.read()
# Each file's diff starts at a "diff --git " line. Inside a file's diff every
# line starts with +, -, a space, @ or a backslash, and a carriage return
# doesn't start a line, so content can't fake one.
parts = [p for p in re.split(rb"(?m)^(?=diff --git )", data) if p]
odd = []
sys.stdout.write("".join(section(p, i + 1, full_dir, odd) for i, p in enumerate(parts)))
if list_file:
    with open(list_file, "w", encoding="utf-8") as f:
        f.write("".join("- %s\n" % line for line in odd))
