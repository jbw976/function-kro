# visible: the parts of an issue or PR's markdown that GitHub shows on the
# page. The reviewer reads what a maintainer sees, so text the page hides
# can't steer it unseen: HTML comments, closed or running to the end, and
# link reference definitions (`[x]: <dest> "title"`, which includes the
# `[//]: # (...)` comment idiom), with a destination or title on the next
# line and a title spanning lines. A line in a code block shaped exactly like
# a definition can go too; the reviewer still has the code in the diff.
#
# Accepted risk for the trial (D21): GitHub hides more shapes than these
# patterns catch (definitions inside blockquotes or list items, escaped
# titles, split labels, footnotes). Inputs come from maintainer-approved
# issues, so the Flood phase revisits this, likely by reading GitHub's
# rendered HTML instead.
def visible:
  gsub("\r\n"; "\n")
  | gsub("<!--[\\s\\S]*?-->"; "")
  | gsub("<!--[\\s\\S]*$"; "")
  | gsub("(?<start>^|\\n) {0,3}\\[(?:[^\\]\\\\\\n]|\\\\.)+\\]:[ \\t]*\\n?[ \\t]*(?:<[^>\\n]*>|[^ \\t\\n]+)(?:[ \\t]*\\n?[ \\t]*(?:\"[^\"]*\"|'[^']*'|\\([^)]*\\)))?[ \\t]*(?=\\n|$)"; "\(.start)");
