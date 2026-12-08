#!/usr/bin/env bash
# Test of scripts/gate-time.sh, `just gate`'s timing wrapper, with
# scripts/gate-time-budget.mjs and the real onebudgetspec, in a scratch copy of
# the three files it reads (itself, the budget command, the root budgets.yaml):
# a gate body that passes leaves a .gate-time.json the skilltest-gate-time budget
# reads back within its line; `--check` reads that record again and runs nothing;
# a body that fails fails the gate with the body's own status and checks no
# budget; a record over the line warns and still passes; and with no record the
# budget's measurement fails rather than reporting a figure.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "gate-time-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}
repo="$PWD"
[ -d "$repo/node_modules/@onebudgetspec/sdk" ] || {
  echo "gate-time-test: node_modules/@onebudgetspec/sdk is missing; run \`just bootstrap\` first" >&2
  exit 1
}

work="$(mktemp -d)" || {
  echo "gate-time-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "gate-time-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "gate-time-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the wrapper said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  echo "  fix this test if the gate-time contract changed on purpose (both scripts are written by the create-repo composer, never edited here), then rerun just release-targets-check" >&2
  exit 1
}

# The scratch repository: the wrapper resolves its root from its own path, and
# `bunx onebudgetspec` and the budget command's SDK import resolve through the
# real workspace's node_modules.
{ mkdir -p "$work/repo/scripts" &&
  cp scripts/gate-time.sh scripts/gate-time-budget.mjs "$work/repo/scripts/" &&
  cp budgets.yaml package.json "$work/repo/" &&
  ln -s "$repo/node_modules" "$work/repo/node_modules"; } ||
  fail "could not build the scratch repository under $work"
record="$work/repo/.gate-time.json"

gate() {
  status=0
  bash "$work/repo/scripts/gate-time.sh" "$@" >"$work/out" 2>&1 || status=$?
}

# Whether the wrapper's last output holds $1; an output that cannot be read fails.
said() {
  local found=0
  grep -Fq -- "$1" "$work/out" || found=$?
  [ "$found" -le 1 ] || fail "could not read the wrapper's output at $work/out"
  return "$found"
}

# A passing body: recorded, and within the budget.
gate bash -c 'echo body-ran'
[ "$status" -eq 0 ] || fail "a passing gate body exited $status, expected 0"
grep -Fq body-ran "$work/out" || fail "the wrapper did not run the gate body it was given"
[ "$(jq -r '.schema_version, .exit' "$record" | tr '\n' ' ')" = "1 0 " ] ||
  fail "a passing gate left no schema_version 1, exit 0 record at .gate-time.json"
grep -Fq "skilltest-gate-time" "$work/out" || fail "the wrapper did not check skilltest-gate-time against the record"
if said "warning"; then fail "a gate of under a second was reported over its 1800 s budget"; fi

# --check reads the same record again and runs nothing.
before="$(cat "$record")" || fail "could not read the gate record $record the passing gate just wrote"
gate --check
[ "$status" -eq 0 ] || fail "--check exited $status on a passing record, expected 0"
[ "$(cat "$record")" = "$before" ] || fail "--check rewrote the gate record it only reads"

# A failing body fails the gate with its own status; no budget is checked.
gate bash -c 'exit 7'
[ "$status" -eq 7 ] || fail "a gate body exiting 7 made the wrapper exit $status, expected 7"
[ "$(jq -r .exit "$record")" = 7 ] || fail "a failing gate was not recorded with its exit status"
if said "skilltest-gate-time" && ! said "gate failed"; then
  fail "a failing gate still had its wall clock checked"
fi
grep -Fq "gate failed (exit 7)" "$work/out" || fail "a failing gate does not say it failed or what to do next"

# A record over the line warns and passes: a machine's timing never refuses.
printf '{"schema_version":1,"invocation":"t","started_at":"2026-12-07T10:00:00Z","ended_at":"2026-12-07T10:40:00Z","exit":0}\n' >"$record" ||
  fail "could not write an over-budget record to $record"
gate --check
[ "$status" -eq 0 ] || fail "a 2400 s gate record made the wrapper exit $status, expected a warning and 0"
grep -Fq "warning: skilltest-gate-time is over its budget" "$work/out" ||
  fail "a 2400 s gate record was not reported over the 1800 s budget"

# No record: the measurement fails, never a figure.
rm -f "$record" || fail "could not remove $record"
gate --check
[ "$status" -ne 0 ] || fail "--check passed with no gate record to read"
grep -Fq "run \`just gate\`" "$work/out" || fail "a missing gate record does not say to run just gate"

echo "gate-time-test: a passing gate is recorded and within budget, a failing one keeps its status, an over one warns, a missing record fails"
