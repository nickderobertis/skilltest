#!/usr/bin/env bash
# Test of scripts/screenshots.sh's refusals, run as a subprocess: without the
# pinned `freeze` renderer on PATH it refuses before building or writing
# anything, and names the recipe that installs it; and a scene whose command
# exits with a status other than the one it captures is a failure showing that
# command's error, never a screenshot. The real capture needs the release CLI
# and the renderer; ci.yml's `lint` job runs it, so it is not driven here.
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

# A scratch checkout whose CLI double fails every command with status 7, behind a
# `freeze` double that would render anything it is handed.
repo="$work/repo"
mkdir -p "$repo/scripts" "$repo/target/release" "$repo/screenshots/fixture" "$work/tools" || setup_failed "the scratch checkout"
cp "$script" "$repo/scripts/screenshots.sh" || setup_failed "the script copy"
printf '#!/bin/sh\necho "boom: the CLI broke" >&2\nexit 7\n' >"$repo/target/release/skilltest" || setup_failed "the CLI double"
printf '#!/bin/sh\nexit 0\n' >"$repo/target/release/skilltest-fake-provider" || setup_failed "the provider double"
printf '#!/bin/sh\ntouch "%s/freeze-ran"\n' "$work" >"$work/tools/freeze" || setup_failed "the freeze double"
chmod +x "$repo/target/release/skilltest" "$repo/target/release/skilltest-fake-provider" "$work/tools/freeze" || setup_failed "the doubles"

status=0
out="$(SCREENSHOTS_NO_BUILD=1 SHOTS_OUT="$work/shots" PATH="$work/tools:$PATH" bash "$repo/scripts/screenshots.sh" 2>&1)" || status=$?
[ "$status" -eq 1 ] || fail "with a CLI that exits 7 it exited $status, not 1: $out"
case "$out" in *"scene 'run-human' exited 7, not the 1 it captures"*"boom: the CLI broke"*) ;; *) fail "the failure does not name the scene, its status and the command's error: $out" ;; esac
[ ! -e "$work/freeze-ran" ] || fail "it rendered a screenshot of a broken capture"

echo "screenshots-test: refuses without freeze before building or writing, and refuses a scene whose command exits unexpectedly"
