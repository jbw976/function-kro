#!/usr/bin/env python3
"""Turns `git diff --text` (stdin) into a diff.patch the reviewers can read
and search (stdout).

`--text` is there so a script with a NUL byte in it can't hide its change
behind "Binary files differ". But then the patch holds whatever bytes the
PR's files hold: one NUL makes the reviewers' Grep call the whole patch a
binary file and match nothing in it, and one image adds its size in bytes
and pushes the patch past what their Read tool opens. So, file by file:

- A file whose diff is mostly not text (an image, an archive) becomes its
  header and one line saying how much was left out.
- In every other file, a byte that isn't printable text is written as
  <0xNN>, so a NUL in a script still shows, as a mark the reviewer can see
  and search for.
- One file's diff is cut at MAX_FILE bytes, with a line saying so.

The output is plain UTF-8 with no control characters but tab and newline.
"""

import re
import sys

# A file's diff with more than this share of bytes that aren't text is
# treated as a binary file's.
BINARY_SHARE = 0.10
# What one file's diff may add to the patch. The reviewers' Read tool opens
# at most 256 KB at a time.
MAX_FILE = 150_000
# Bytes that aren't text: control characters but tab, newline and carriage
# return, and anything that isn't valid UTF-8 (decoded below as U+DC80..DCFF).
NOT_TEXT = re.compile("[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\udc80-\udcff]")


def mark(m):
    c = ord(m.group())
    return "<0x%02X>" % (c - 0xDC00 if c >= 0xDC80 else c)


def section(raw):
    """One file's part of the patch, as text."""
    text = raw.decode("utf-8", "surrogateescape")
    head, _, body = text.partition("\n")
    odd = len(NOT_TEXT.findall(body))
    if body and odd / len(body) > BINARY_SHARE:
        return "%s\n[factory: a binary file. Its diff, %d bytes, isn't shown.]\n" % (NOT_TEXT.sub(mark, head), len(raw))
    out = NOT_TEXT.sub(mark, text)
    if len(out) > MAX_FILE:
        cut = out.rfind("\n", 0, MAX_FILE) + 1
        out = out[:cut] + "[factory: this file's diff was cut here, after %d of its %d characters.]\n" % (cut, len(out))
    return out


# UTF-8 whatever the runner's locale says.
sys.stdout.reconfigure(encoding="utf-8")
data = sys.stdin.buffer.read()
# Each file's diff starts at a "diff --git " line. A NUL or a carriage return
# can't start a line, so content can't fake one except by a real line of that
# text, which git itself prefixes with +, - or a space.
parts = re.split(rb"(?m)^(?=diff --git )", data)
sys.stdout.write("".join(section(p) for p in parts if p))
