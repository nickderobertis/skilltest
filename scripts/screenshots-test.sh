#!/usr/bin/env bash
# Test of scripts/screenshots.sh's precondition, run as a subprocess: without the
# pinned `freeze` renderer on PATH it refuses before building or writing
# anything, and names the recipe that installs it. The capture itself renders
# through Docker into the tracked baseline and is informational, never a gate
# (screenshots/AGENTS.md), so it is not driven here.
#
# Quiet on success, one line. On failure it names what the script did.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/screenshots.sh" || {
  echo "screenshots-test: cannot locate scripts/screenshots.sh beside $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "screenshots-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "screenshots-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "screenshots-test: $1 — fix scripts/screenshots.sh (or this test, if the rule changed on purpose)" >&2
  exit 1
}

setup_failed() {
  echo "screenshots-test: could not build the test fixture ($1) under $work; check that it is writable and has free space" >&2
  exit 1
}

# A PATH holding only the coreutils the script reaches before its check, and a
# `cargo` double that records being called: the refusal must come first.
mkdir -p "$work/bin" || setup_failed "the PATH directory"
for tool in dirname uname; do
  ln -s "$(command -v "$tool")" "$work/bin/$tool" || setup_failed "the coreutils links"
done
printf '#!/bin/sh\ntouch "%s/cargo-ran"\n' "$work" >"$work/bin/cargo" || setup_failed "the cargo double"
chmod +x "$work/bin/cargo" || setup_failed "the cargo double"

status=0
out="$(SHOTS_OUT="$work/out" PATH="$work/bin" "$(command -v bash)" "$script" 2>&1)" || status=$?
[ "$status" -eq 1 ] || fail "without freeze it exited $status, not 1: $out"
case "$out" in *"'freeze' not on PATH"*"just screenshots-tools"*) ;; *) fail "the refusal does not name freeze and its install recipe: $out" ;; esac
[ ! -e "$work/cargo-ran" ] || fail "it built the CLI before refusing"
[ ! -e "$work/out" ] || fail "it wrote $work/out before refusing"

echo "screenshots-test: refuses without freeze before building or writing, naming just screenshots-tools"
