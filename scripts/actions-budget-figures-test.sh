#!/usr/bin/env bash
# Test of scripts/actions-budget-figures.sh as ci.yml's `budgets` job runs it for
# skilltest-ci-check-time and skilltest-ci-job-count: on a pull request's own
# run, with only `gh` doubled on PATH. A listing of the composed CI's jobs
# counts every job a runner took (the one still in progress included) and times
# the longest finished one; a listing GitHub refuses ends red naming the read and
# the token to check, with no figure written; and an invocation the script
# cannot read exits 2 before any read. The script is a verbatim copy of the
# create-repo skill's, whose own suite covers its release figures.
#
# Quiet on success, one line. On failure it prints what the script said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "actions-budget-figures-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}
script="$PWD/scripts/actions-budget-figures.sh"

work="$(mktemp -d)" || {
  echo "actions-budget-figures-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "actions-budget-figures-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "actions-budget-figures-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the script said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  echo "  fix this test if the figures contract changed on purpose (the script is copied from the create-repo skill, never edited here), then rerun just release-targets-check" >&2
  exit 1
}

# The `gh` double: answers the one read the own-run figures make, the run's job
# listing, from $LISTING, logging each call to $CALLS; GH_FAILS has GitHub refuse.
mkdir -p "$work/bin" || fail "could not create $work/bin; check that $work is writable"
cat >"$work/bin/gh" <<'DOUBLE' || fail "could not write the gh double; check that $work is writable"
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$CALLS" || { echo "gh double: could not log the call to $CALLS" >&2; exit 70; }
[ "$1" = api ] || { echo "gh double: unexpected call: $*" >&2; exit 70; }
if [ -n "${GH_FAILS:-}" ]; then
  echo "HTTP 403: Resource not accessible by integration" >&2
  exit 1
fi
cat "$LISTING" || { echo "gh double: could not read the listing fixture $LISTING" >&2; exit 70; }
DOUBLE
chmod +x "$work/bin/gh" || fail "could not make the gh double executable"

job() { # name status conclusion started completed label
  printf '{"name":"%s","workflow_name":"ci","status":"%s","conclusion":%s,"runner_name":%s,"labels":["%s"],"started_at":%s,"completed_at":%s}' \
    "$1" "$2" "$3" "$7" "$6" "$4" "$5"
}
{
  printf '{"total_count":6,"jobs":['
  job lint completed '"success"' '"2026-12-07T10:00:00Z"' '"2026-12-07T10:04:10Z"' ubuntu-latest '"runner-1"'
  printf ','
  job test-linux completed '"success"' '"2026-12-07T10:00:00Z"' '"2026-12-07T10:05:16Z"' ubuntu-latest '"runner-2"'
  printf ','
  job test-windows completed '"failure"' '"2026-12-07T10:00:00Z"' '"2026-12-07T10:03:00Z"' windows-latest '"runner-3"'
  printf ','
  job test-macos completed '"success"' '"2026-12-07T10:00:00Z"' '"2026-12-07T10:02:00Z"' macos-latest '"runner-4"'
  printf ','
  job budgets in_progress null '"2026-12-07T10:05:20Z"' null ubuntu-latest '"runner-5"'
  printf ','
  job never-ran completed '"skipped"' null null ubuntu-latest null
  printf ']}\n'
} >"$work/listing.json" || fail "could not write the job listing; check that $work is writable"

figure() { # extra env assignments..., then -- and the script's arguments
  local env=()
  while [ "$1" != -- ]; do
    env+=("$1")
    shift
  done
  shift
  : >"$work/calls" || fail "could not reset the gh call log in $work; check that \$TMPDIR is writable"
  rm -f "$work/result" || fail "could not remove the previous result in $work; check that \$TMPDIR is writable"
  status=0
  env PATH="$work/bin:$PATH" CALLS="$work/calls" LISTING="$work/listing.json" \
    GITHUB_EVENT_NAME=pull_request GITHUB_RUN_ID=4242 GITHUB_REPOSITORY=nickderobertis/skilltest \
    ONEBUDGETSPEC_RESULT="$work/result" "${env[@]}" bash "$script" "$@" >"$work/out" 2>&1 || status=$?
}

# The job count: every job a runner took, the reporting job still in progress
# included, and never the skipped one.
figure -- job-count --stage pr
[ "$status" -eq 0 ] || fail "job-count --stage pr exited $status on a readable listing, expected 0"
[ "$(jq -r .value "$work/result")" = 5 ] ||
  fail "job-count counted $(jq -r .value "$work/result") jobs, expected 5 (lint, three test jobs and the running budgets job)"
grep -Fq "repos/nickderobertis/skilltest/actions/runs/4242/jobs" "$work/calls" ||
  fail "job-count did not read this run's own job listing; it called: $(tr '\n' ';' <"$work/calls")"
[ "$(wc -l <"$work/calls")" -eq 1 ] || fail "job-count made $(wc -l <"$work/calls") reads, expected one for a listing under 100 jobs"

# The longest job: the slowest finished one, in seconds, whatever its conclusion.
figure -- longest-job --stage pr
[ "$status" -eq 0 ] || fail "longest-job --stage pr exited $status on a readable listing, expected 0"
[ "$(jq -r .value "$work/result")" = 316 ] ||
  fail "longest-job reported $(jq -r .value "$work/result") s, expected 316 (test-linux)"
jq -r .detail "$work/result" | grep -Fq "ci / test-linux: 316s" ||
  fail "longest-job's detail does not name the job the figure came from"

# A refused read is a failed measurement, never a figure.
figure GH_FAILS=1 -- job-count --stage pr
[ "$status" -eq 1 ] || fail "a refused job listing exited $status, expected 1"
[ ! -e "$work/result" ] || fail "a refused job listing still wrote a figure"
grep -Fq "actions: read" "$work/out" || fail "a refused job listing does not say which token permission to check"

# Invalid invocations exit 2 before any read.
figure -- no-such-figure
[ "$status" -eq 2 ] || fail "an unknown figure exited $status, expected 2"
[ ! -s "$work/calls" ] || fail "an unknown figure still read GitHub"
figure -- longest-job
[ "$status" -eq 2 ] || fail "longest-job without --stage exited $status, expected 2"
figure -- job-count --stage pr --exclude-workflow ci
[ "$status" -eq 2 ] || fail "--exclude-workflow on a pull-request figure exited $status, expected 2"

echo "actions-budget-figures-test: the own-run figures count and time the listed jobs, a refused read writes none, invalid invocations exit 2"
