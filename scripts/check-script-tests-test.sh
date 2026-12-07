#!/usr/bin/env bash
# Test of scripts/check-script-tests.sh against throwaway git repositories: green
# when every script is named by a test or a project target, red naming the one
# script nothing tests, and a usage error outside a checkout.
#
# Quiet on success, one line. On failure it names the case and what the gate did.
set -euo pipefail

gate="$(cd "$(dirname "$0")" && pwd)/check-script-tests.sh" || {
  echo "check-script-tests-test: cannot locate scripts/check-script-tests.sh beside $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "check-script-tests-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "check-script-tests-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "check-script-tests-test: $1 — fix scripts/check-script-tests.sh (or this test, if the rule changed on purpose)" >&2
  exit 1
}

repo="$work/repo"
mkdir -p "$repo/scripts" "$repo/tool/tests"
git -C "$repo" init -q
echo 'echo build' >"$repo/scripts/build.sh"
echo 'echo gate' >"$repo/scripts/gate.sh"
echo 'echo hook' >"$repo/scripts/hook.sh"
echo 'bash scripts/build.sh' >"$repo/scripts/build-test.sh"
echo '{"targets":{"check":{"command":"bash scripts/gate.sh"}}}' >"$repo/tool/project.json"
echo 'run("scripts/hook.sh")' >"$repo/tool/tests/hook.test.mjs"
git -C "$repo" add -A

out="$(bash "$gate" "$repo" 2>&1)" || fail "a fully tested tree was refused: $out"
case "$out" in *"all 3 scripts"*) ;; *) fail "the green line does not count 3 scripts: $out" ;; esac

echo 'echo orphan' >"$repo/scripts/orphan.sh"
git -C "$repo" add -A
status=0
out="$(bash "$gate" "$repo" 2>&1)" || status=$?
[ "$status" -eq 1 ] || fail "an untested script exited $status, not 1: $out"
case "$out" in *"scripts/orphan.sh is run by no committed test"*) ;; *) fail "the untested script is not named: $out" ;; esac
case "$out" in *build.sh* | *gate.sh* | *hook.sh*) fail "a tested script was named: $out" ;; esac

status=0
out="$(bash "$gate" "$work" 2>&1)" || status=$?
[ "$status" -eq 2 ] || fail "a directory outside git exited $status, not 2: $out"

echo "check-script-tests-test: green when every script is tested, red naming an untested one, usage error outside a checkout"
