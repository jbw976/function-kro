#!/usr/bin/env bash
# gh stub for local tests: answers the reads our scripts make with fixtures
# and logs every write to $GH_LOG instead of sending it.
set -uo pipefail
args="$*"
log=${GH_LOG:-/tmp/gh.log}
input=""
prev=""
for a in "$@"; do
  [ "$prev" = "--input" ] && input=$a
  prev=$a
done
read_input() { if [ "$input" = "-" ]; then cat; else cat "$input"; fi; }
# Every call, so a test can show a kind of call was never made.
echo "$args" >> "${GH_CALLS:-/dev/null}"
case "$args" in
  *"-X POST repos/"*"/statuses/"*)
    body=$(read_input)
    # GitHub answering a status POST for this context with an error.
    if [ -n "${GH_FAIL_STATUS_CONTEXT:-}" ] && [ "$(jq -r .context <<< "$body")" = "$GH_FAIL_STATUS_CONTEXT" ]; then
      { echo "=== FAILED status"; jq -c . <<< "$body"; echo; } >> "$log"
      echo "gh: Server Error (HTTP 502) (stub)" >&2
      exit 1
    fi
    # One line per body, so a test can pick the nth status posted.
    { echo "=== POST status"; jq -c . <<< "$body"; echo; } >> "$log"
    echo "status: $(jq -r '"\(.context) \(.state)"' <<< "$body") (stub)" ;;
  *"/actions/runs/"*"/jobs"*)
    # The run's jobs, for the statuses' links; no fixture is a failed lookup.
    [ -z "${GH_JOBS_SLEEP:-}" ] || sleep "$GH_JOBS_SLEEP"
    if [ -f "$FIXTURES/jobs.json" ]; then cat "$FIXTURES/jobs.json"; else echo "gh: Not Found (HTTP 404) (stub)" >&2; exit 1; fi ;;
  *"/commits/"*"/statuses?per_page=100"*)
    [ -z "${GH_FAIL_STATUS_GET:-}" ] || { echo "gh: Server Error (HTTP 502) (stub)" >&2; exit 1; }
    # STATUS_LATE stands for statuses another run posts after the first read.
    n=$(( $(cat "$log.gets" 2> /dev/null || echo 0) + 1 )); echo "$n" > "$log.gets"
    { if [ -f "${STATUS_SEED:-}" ]; then cat "$STATUS_SEED"; fi; awk '/^=== POST status/{getline; print}' "$log"
      if [ "$n" -ge 2 ] && [ -f "${STATUS_LATE:-}" ]; then cat "$STATUS_LATE"; fi; } \
      | jq -s 'to_entries | map(.value + {id: (.key + 1)}) | reverse' ;;
  *"-X POST repos/"*"/issues/"*"/comments"*)
    [ -z "${GH_FAIL_COMMENT:-}" ] || { echo "gh: Server Error (HTTP 502) (stub)" >&2; exit 1; }
    body=$(read_input)
    { echo "=== POST comment"; jq -c . <<< "$body"; echo; } >> "$log"
    echo '{}' ;;
  *"/issues/"*"/comments?per_page=100"*)
    [ -z "${GH_FAIL_COMMENTS_GET:-}" ] || { echo "gh: Server Error (HTTP 502) (stub)" >&2; exit 1; }
    { if [ -f "${COMMENTS_SEED:-}" ]; then cat "$COMMENTS_SEED"; fi
      awk '/^=== POST comment/{getline; print}' "$log" | jq -c '{user: {login: "github-actions[bot]"}, body}'; } | jq -s '[.]' ;;
  *"-X POST repos/"*"/check-runs"*)
    [ -z "${GH_FAIL_CHECK_RUN:-}" ] || { echo "gh: Server Error (HTTP 502) (stub)" >&2; exit 1; }
    { echo "=== POST check-run"; read_input; echo; } >> "$log"
    echo "check run: (stub)" ;;
  *"-X POST repos/"*"/reviews"*)
    body=$(read_input)
    { echo "=== POST review"; echo "$body"; echo; } >> "$log"
    # GitHub made the review but answered with an error (S6).
    if [ -n "${GH_FAIL_BUT_CREATE:-}" ]; then
      jq -c '[[{user: {login: "github-actions[bot]"}, commit_id, body}]]' <<< "$body" > "$FIXTURES/reviews.json"
      echo '{"message":"Server Error (stub)"}'
      exit 1
    fi
    if [ -n "${GH_FAIL_INLINE:-}" ] && [ "$(jq '.comments | length' <<< "$body")" != 0 ]; then
      echo '{"message":"Unprocessable Entity (stub)"}'
      exit 1
    fi
    # GitHub refuses a review body over 65,536 characters.
    if [ "$(jq '.body | length' <<< "$body")" -gt 65536 ]; then
      echo '{"message":"Validation Failed","errors":["Body is too long (maximum is 65536 characters)"]}'
      exit 1
    fi
    echo '{}' ;;
  *"/reviews?per_page=100"*)
    if [ -f "$FIXTURES/reviews.json" ]; then cat "$FIXTURES/reviews.json"; else echo '[[]]'; fi ;;
  *"/files?per_page=100"*)
    cat "$FIXTURES/files.json" ;;
  *"repos/"*"/pulls/"*)
    [ -z "${GH_FAIL_PR_GET:-}" ] || { echo "gh: Server Error (HTTP 502) (stub)" >&2; exit 1; }
    cat "${PR_JSON:-$FIXTURES/pr.json}" ;;
  *)
    echo "gh stub: no answer for: $args" >&2
    exit 1 ;;
esac
