# statuses.jq: what the factory's two commit statuses on a Copilot PR's head
# say. `factory / verify` is verify's result and `factory / review` the
# reviewer's; factory's ruleset requires both. post-status.sh posts them
# while the checks run and copilot-report.sh posts the final ones, so the
# words live here once. A description is all a person sees beside the row on
# the PR page, so it says what passed or what failed in plain words, and
# GitHub refuses one over 140 characters.

# fit_with($tail): the string cut to leave room for $tail, then $tail, in at
# most 140 characters, so a long reason never cuts off "see the run".
def fit_with($tail):
  (140 - ($tail | length)) as $room
  | (if length > $room then .[0:$room - 3] + "..." else . end) + $tail;

# A list as a sentence: "a", "a and b", "a, b and c".
def and_join:
  if length <= 1 then .[0] // "" else (.[0:-1] | join(", ")) + " and " + .[-1] end;

# A reason verify.sh gave, in a reader's words. Its "<check> failed" reasons
# name one of its checks; the rest (path rules, go.mod, the bugfix test
# checks) are sentences already.
def reason_words:
  {"build failed": "build fails", "test failed": "tests fail", "lint failed": "lint fails",
   "tidy failed": "go mod tidy changes go.mod or go.sum",
   "generated failed": "generated code is out of date"}[.] // .;

# verify_status($job): input is verify's verdict.json without its output, or
# null when there is none; $job is the verify job's result. short says why the
# review was skipped, when it was.
def verify_status($job):
  if type != "object" then
    {state: "failure", short: "verify didn't finish",
     description: (if $job == "success" then "verify's verdict couldn't be read; see the run"
       else "verify didn't finish: its job ended in \($job); see the run" end)}
  elif .pass == true then
    .checks as $c
    | [["build", "build"], ["test", "tests"], ["lint", "lint"], ["tidy", "go mod tidy"], ["generated", "generated code"]]
    | map(select($c[.[0]] == "pass") | .[1]) as $passed
    | {state: "success", short: "",
       description: ((if ($passed | length) > 0 then ($passed | and_join) + " pass; " else "" end)
         + (if $c["bugfix-fails-on-base"] == "pass" then "the new tests fail without the fix; " else "" end)
         + "files allowed")}
  else
    [(.reasons // [])[] | tostring | reason_words] as $r
    | {state: "failure", short: "verify failed",
       description: (if ($r | length) == 0 then "verify failed; see the run"
         elif (($r | join("; ")) + "; see the run" | length) <= 140 then ($r | join("; ")) + "; see the run"
         else $r[0] | fit_with(" (and \($r | length - 1) more); see the run") end)}
  end;

# review_status($job; $verify): input is copilot-report.sh's result.json;
# $job is the review job's result and $verify what verify_status said. Green
# only for a finished review that is on the PR with no blocking finding.
def review_status($job; $verify):
  def red($d): {state: "failure", description: $d};
  if $verify.state != "success" then red("skipped: \($verify.short)")
  elif $job != "success" then red("the review job ended in \($job); see the run")
  elif .review == null then red("the review's output couldn't be read; see the run")
  elif (.review.finished | not) then
    red("the review didn't finish" + (if .review.why then " (\(.review.why))" else "" end) | fit_with("; see the run"))
  elif (.review.on_pr | not) then red("the review wasn't posted on the PR; see the run")
  elif .blocking == 0 then {state: "success", description: "no blocking findings, see the review"}
  else red("\(.blocking) blocking finding\(if .blocking == 1 then "" else "s" end), see the review")
  end;

# The body of POST /repos/{repo}/statuses/{sha}, from {state, description}.
def status_body($context; $url):
  {state, context: $context, target_url: $url,
   description: (.description | if length > 140 then .[0:137] + "..." else . end)};
