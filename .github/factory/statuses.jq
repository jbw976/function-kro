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
# null when there is none; $job is the verify job's result. Green only when
# the job succeeded and the verdict passed. short says why the review was
# skipped, when it was.
def verify_status($job):
  def red($short; $d): {state: "failure", short: $short, description: $d};
  if $job == "cancelled" then red("verify was cancelled"; "verify was cancelled; see the run")
  elif type != "object" then
    if $job == "success" then red("verify's verdict couldn't be read"; "verify's verdict couldn't be read; see the run")
    else red("verify didn't finish"; "verify didn't finish: its job ended in \($job); see the run") end
  elif .pass == true and $job == "success" then
    .checks as $c
    | [["build", "build"], ["test", "tests"], ["lint", "lint"], ["tidy", "go mod tidy"], ["generated", "generated code"]]
    | map(select($c[.[0]] == "pass") | .[1]) as $passed
    | {state: "success", short: "",
       description: ((if ($passed | length) > 0 then ($passed | and_join) + " pass; " else "" end)
         + (if $c["bugfix-fails-on-base"] == "pass" then "the new tests fail without the fix; " else "" end)
         + "only allowed files changed")}
  elif .pass == true then red("verify failed"; "verify's checks passed but its job ended in \($job); see the run")
  else
    [(.reasons // [])[] | tostring | reason_words] as $r
    | red("verify failed";
        if ($r | length) == 0 then "verify failed; see the run"
        elif (($r | join("; ")) + "; see the run" | length) <= 140 then ($r | join("; ")) + "; see the run"
        elif ($r | length) == 1 then $r[0] | fit_with("; see the run")
        else $r[0] | fit_with(" (and \($r | length - 1) more); see the run") end)
  end;

# review_status($c): input is copilot-report.sh's result.json. Its link
# names the job whose page holds the reason: verify's for a skipped review,
# report's when report couldn't read the review's output or the review wasn't
# posted, the review's otherwise. $c has job
# (the review job's result), verify_job (the verify job's result; the review
# runs only after verify's job succeeded), verify_short (verify_status's
# short) and cancelled (the run was cancelled). Green only for a finished
# review that is on the PR with no blocking finding. A review the model
# declined (review-gate.sh) says so in the gate's own words, not as a review
# that "didn't finish".
def review_status($c):
  def red($d): {state: "failure", link: "review", description: $d};
  if $c.verify_job != "success" then red("skipped: \($c.verify_short)") + {link: "verify"}
  # Before the job's own result: a VM killed after a decline leaves the job
  # failed, and the decline is still why there is no review.
  elif .review.declined == true then red("\(.review.why); see the run")
  elif $c.job == "cancelled" or ($c.job == "skipped" and $c.cancelled) then red("the review was cancelled; see the run")
  elif $c.job != "success" then red("the review job ended in \($c.job); see the run")
  elif .review == null then red("the review's output couldn't be read; see the run") + {link: "report"}
  elif (.review.finished | not) then
    red("the review didn't finish" + (if .review.why then " (\(.review.why))" else "" end) | fit_with("; see the run"))
  elif (.review.on_pr | not) then
    red(if $c.cancelled then "the run was cancelled before the review was posted; see the run"
      else "the review wasn't posted on the PR; see the run" end) + {link: "report"}
  elif .blocking == 0 then {state: "success", link: "review", description: "no blocking findings, see the review"}
  else red("\(.blocking) blocking finding\(if .blocking == 1 then "" else "s" end), see the review")
  end;

# The body of POST /repos/{repo}/statuses/{sha}, from {state, description}.
def status_body($context; $url):
  {state, context: $context, target_url: $url,
   description: (.description | if length > 140 then .[0:137] + "..." else . end)};
