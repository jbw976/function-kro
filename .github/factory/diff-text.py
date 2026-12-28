#!/usr/bin/env python3
"""Turns `git diff --text` (stdin) into a diff.patch the reviewers can read
and search (stdout). Usage: diff-text.py [dir for the uncut diffs [list file]]

`--text` is there so a script with a NUL byte in it can't hide its change
behind "Binary files differ". But then the patch holds whatever bytes the
PR's files hold: one NUL makes the reviewers' Grep call the whole patch a
binary file and match nothing in it.

The PR picks those bytes, so nothing here may let it pick what the reviewer
sees. There is one path for every file, text or not, and it drops no line of
a file's diff and no text in a line. Earlier versions had a shorter path for
"binary" files, and each time a PR could dress a script up as one. What
changes in a file's diff:

- Anything that isn't text is written as a mark where it stood:
  <0xNN> for a byte (control characters, carriage return included, and bytes
  that aren't UTF-8);
  <0xNN xN> for the same byte four or more times running;
  <N bytes not text: HH HH ...> for sixteen or more mixed ones running, with
  the bytes in hex, the first HEX_SHOWN of them when there are more (the
  mark then says so). Only past that length are bytes not shown, and the
  count says how many there were;
  <U+NNNN> for a character that isn't a byte fault but that a reader can't
  see or can't tell from a space: Unicode's control, format, private-use
  and unassigned characters, line and paragraph separators, spaces other
  than the plain one, variation selectors and other characters meant to be
  ignored in display, and the letters that render blank (the Hangul fillers,
  the blank Braille pattern). A blank letter is still a letter, so a second
  variable can hide behind one.
  The text around a mark stays.
- Text in the file that itself reads like one of those marks gets its
  opening bracket written as <U+003C> (or <U+FF1C> for the wide bracket), so
  a mark in the patch is always one this script made. It counts as a mark
  for the list below.
- A line longer than MAX_LINE (a file's `diff --git` line aside) is wrapped: each further piece is a line that
  starts with "[factory: continued]". A reading tool can't open a file that
  is one enormous line.
- A file's diff longer than MAX_FILE is cut there, after whole lines and
  never before the end of its `diff --git` line, with a line saying so. All
  of it, marked and wrapped the same way, is written to its own file in the
  given directory, and the line names that file. Run without a directory (by
  hand, on a diff), nothing is cut: there would be nowhere to keep the rest.

The output is UTF-8 with no control characters but tab and newline. Every
line this script adds starts with "[factory:", which the reviewers' prompts
explain, and no line of a file's content can start that way: each starts
with +, -, a space, @ or a backslash. The list file gets a line for each
file whose diff has a mark and one for each file that was cut, for
prepare-review.sh to put in pr.md.
"""

import os
import re
import sys
import unicodedata

# What one file's diff may add to the patch. The reviewers' Read tool opens
# at most 256 KB at a time.
MAX_FILE = 150_000
# The longest line written. Reading tools take a file line by line.
MAX_LINE = 2_000
# How many bytes of a long mixed run are shown in hex.
HEX_SHOWN = 64
# Runs of what isn't text. Invalid UTF-8 decodes to U+DC80..DCFF below.
ODD = re.compile("[\x00-\x08\x0b-\x1f\x7f\udc80-\udcff]+")
# Every character outside ASCII is looked at once (unseen() below).
WIDE = re.compile("[^\x00-\x7f\udc80-\udcff]")
# Letters and symbols that render as nothing, which no category gives away.
BLANK = {0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x2800, 0x3164, 0xFFA0}
# Text that reads like a mark of ours, in either bracket and however spaced
# or cased.
LOOKS_LIKE_MARK = re.compile(
    "([<\uff1c])(?=\\s*(?:0[xX][0-9A-Fa-f]{1,2}(?:\\s*[xX]\\s*\\d+)?|[uU]\\+[0-9A-Fa-f]{1,6}|\\d+\\s+bytes?\\s+not\\s+text[^<>\uff1c\uff1e\\n]*)\\s*[>\uff1e])")


def byte(c):
    c = ord(c)
    return c - 0xDC00 if c >= 0xDC80 else c


def mark(m):
    run = m.group()
    if len(run) >= 4 and len(set(run)) == 1:
        return "<0x%02X x%d>" % (byte(run[0]), len(run))
    if len(run) >= 16:
        shown = " ".join("%02X" % byte(c) for c in run[:HEX_SHOWN])
        if len(run) > HEX_SHOWN:
            return "<%d bytes not text, the first %d: %s>" % (len(run), HEX_SHOWN, shown)
        return "<%d bytes not text: %s>" % (len(run), shown)
    return "".join("<0x%02X>" % byte(c) for c in run)


def unseen(m):
    """A character outside ASCII, marked if a reader can't see it."""
    c = m.group()
    n = ord(c)
    cat = unicodedata.category(c)
    if (cat in ("Cc", "Cf", "Co", "Cn", "Zl", "Zp") or (cat == "Zs") or n in BLANK
            or 0xFE00 <= n <= 0xFE0F or 0xE0100 <= n <= 0xE01EF or 0x180B <= n <= 0x180F):
        return "<U+%04X>" % n
    return c


def clean(text):
    """The text with everything that isn't text marked. Returns it and how
    many marks it took."""
    text, a = LOOKS_LIKE_MARK.subn(lambda m: "<U+%04X>" % ord(m.group(1)), text)
    text, b = ODD.subn(mark, text)
    out = WIDE.sub(unseen, text)
    # unseen() leaves a character as it is or writes a mark, which is longer.
    c = sum(1 for m in WIDE.finditer(text) if unseen(m) != m.group()) if out != text else 0
    return out, a + b + c


def wrap(text):
    """Lines no longer than MAX_LINE: the rest of a longer one follows on
    lines that say they continue it."""
    if len(text) <= MAX_LINE:
        return text
    out = []
    for line in text.split("\n"):
        while len(line) > MAX_LINE:
            out.append(line[:MAX_LINE])
            line = "[factory: continued]" + line[MAX_LINE:]
        out.append(line)
    return "\n".join(out)


def section(raw, n, full_dir, notes):
    """One file's part of the patch, as text."""
    text = raw.decode("utf-8", "surrogateescape")
    crlf = "\r\n" in text
    out, marks = clean(text)
    # The `diff --git` line is never wrapped, however long a path makes it:
    # it is what says whose diff this is.
    head, nl, body = out.partition("\n")
    name = head[len("diff --git "):]
    out = head + nl + wrap(body)
    if marks:
        notes.append("marks\t- %s (%d mark%s in its diff%s)" % (name, marks, "" if marks == 1 else "s",
                                                               ", CRLF line endings" if crlf else ""))
    if full_dir and len(out) > MAX_FILE:
        # After whole lines, and never before the end of the first line:
        # without the header the note would read as the end of the file
        # before.
        cut = max(out.rfind("\n", 0, MAX_FILE) + 1, len(head) + 1)
        full = "diff-full-%04d.patch" % n
        with open(os.path.join(full_dir, full), "w", encoding="utf-8") as f:
            f.write(out)
        notes.append("cut\t- %s (diff.patch has the first %d of its diff's %d characters; all of it is in %s)" % (name, cut, len(out), full))
        out = out[:cut] + ("[factory: this file's diff was cut here, after %d of its %d characters. "
                           "All of it is in %s, in the directory this file is in.]\n" % (cut, len(out), full))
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
notes = []
sys.stdout.write("".join(section(p, i + 1, full_dir, notes) for i, p in enumerate(parts)))
if list_file:
    with open(list_file, "w", encoding="utf-8") as f:
        f.write("".join(line + "\n" for line in notes))
