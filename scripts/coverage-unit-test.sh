#!/usr/bin/env bash
# Test of scripts/coverage-unit.sh's command line, the part no Rust `test`
# target exercises (those run it for real on every gate, and the root `coverage`
# target refuses a unit whose report is missing): each `--tool-version` form an
# Nx cache key hashes prints the version of the tool the run would use, and an
# invocation the script cannot read — no arguments, a unit without `--`, a name
# a generated command cannot carry, an unknown tool, a match-everything ignore
# rule — exits 2 with its usage or the fix, before it builds or clears anything.
#
# Quiet on success, one line. On failure it prints what the script said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "coverage-unit-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}

work="$(mktemp -d)" || {
  echo "coverage-unit-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "coverage-unit-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "coverage-unit-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the script said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  echo "  fix this test if the coverage-unit contract changed on purpose (the script is copied from the create-repo skill, never edited here), then rerun just release-targets-check" >&2
  exit 1
}

unit() {
  status=0
  bash scripts/coverage-unit.sh "$@" >"$work/out" 2>&1 || status=$?
}

# The key inputs: a version line for each tool, on Linux the tool's own.
unit --tool-version rustc
[ "$status" -eq 0 ] || fail "--tool-version rustc exited $status, expected 0"
if [ "$(uname -s)" = Linux ]; then
  grep -Eq '^rustc [0-9]+\.[0-9]+\.[0-9]+' "$work/out" || fail "--tool-version rustc did not print the compiler's version"
else
  grep -Fq "unused off Linux" "$work/out" || fail "--tool-version rustc off Linux did not say coverage is unmeasured there"
fi
for tool in cargo-llvm-cov cargo-nextest llvm-profdata llvm-cov llvm-readobj; do
  unit --tool-version "$tool"
  [ "$status" -eq 0 ] && [ -s "$work/out" ] ||
    fail "--tool-version $tool exited $status or printed nothing; a cache key would hash no version for it"
done

# Unreadable invocations: exit 2, before any build.
refused() { # what, then the arguments
  local what="$1"
  shift
  unit "$@"
  [ "$status" -eq 2 ] || fail "$what exited $status, expected 2"
}
# The units directory's listing, empty while it does not exist yet.
units_listing() {
  [ -d target/coverage-units ] || return 0
  ls target/coverage-units || fail "cannot list target/coverage-units; check its permissions"
}
before="$(units_listing)" || exit 1
refused "no arguments"
grep -Fq "usage: coverage-unit.sh" "$work/out" || fail "an empty command line printed no usage"
refused "an unknown tool" --tool-version no-such-tool
refused "a unit without --" skilltest-core nextest
refused "a unit name a command cannot carry" 'bad name' -- nextest
grep -Fq "is not a unit name" "$work/out" || fail "a bad unit name does not say how to name one"
refused "an unknown option" --no-such-option
if [ "$(uname -s)" = Linux ]; then
  status=0
  COVERAGE_UNIT_IGNORE_REGEX='.*' bash scripts/coverage-unit.sh skilltest-core -- nextest >"$work/out" 2>&1 || status=$?
  [ "$status" -eq 2 ] || fail "an ignore rule matching every file exited $status, expected 2"
  grep -Fq "matches every file" "$work/out" || fail "a match-everything ignore rule does not say to narrow it"
fi
after="$(units_listing)" || exit 1
[ "$after" = "$before" ] || fail "a refused invocation changed target/coverage-units"

echo "coverage-unit-test: every --tool-version form reports a version and unreadable invocations exit 2 before building"
