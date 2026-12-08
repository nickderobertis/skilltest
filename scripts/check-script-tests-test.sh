#!/usr/bin/env bash
# Test of scripts/check-script-tests.sh against throwaway git repositories: green
# when every script is named by a test, red naming each script only a comment or
# a production target names, and a usage error outside a checkout.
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

setup_failed() {
  echo "check-script-tests-test: could not build the fixture repository ($1) under $work; check that it is writable and that git is installed" >&2
  exit 1
}

repo="$work/repo"
mkdir -p "$repo/scripts" "$repo/tool/tests" || setup_failed "its directories"
git -C "$repo" init -q || setup_failed "git init"
echo 'echo build' >"$repo/scripts/build.sh" || setup_failed "scripts/build.sh"
echo 'echo hook' >"$repo/scripts/hook.sh" || setup_failed "scripts/hook.sh"
echo 'bash scripts/build.sh' >"$repo/scripts/build-test.sh" || setup_failed "scripts/build-test.sh"
echo 'run("scripts/hook.sh")' >"$repo/tool/tests/hook.test.mjs" || setup_failed "tool/tests/hook.test.mjs"
git -C "$repo" add -A || setup_failed "git add"

out="$(bash "$gate" "$repo" 2>&1)" || fail "a fully tested tree was refused: $out"
case "$out" in *"all 2 scripts"*) ;; *) fail "the green line does not count 2 scripts: $out" ;; esac

# gate.sh is only called by a production target, and commented on in a test.
echo 'echo gate' >"$repo/scripts/gate.sh" || setup_failed "scripts/gate.sh"
echo '{"targets":{"check":{"command":"bash scripts/gate.sh"}}}' >"$repo/tool/project.json" || setup_failed "tool/project.json"
echo '  # scripts/gate.sh is tested elsewhere' >>"$repo/scripts/build-test.sh" || setup_failed "scripts/build-test.sh"
echo 'echo orphan' >"$repo/scripts/orphan.sh" || setup_failed "scripts/orphan.sh"
git -C "$repo" add -A || setup_failed "git add"
status=0
out="$(bash "$gate" "$repo" 2>&1)" || status=$?
[ "$status" -eq 1 ] || fail "an untested script exited $status, not 1: $out"
for script in orphan gate; do
  case "$out" in *"scripts/$script.sh is named by no committed test"*) ;; *) fail "the untested scripts/$script.sh is not named: $out" ;; esac
done
case "$out" in *build.sh* | *hook.sh*) fail "a tested script was named: $out" ;; esac

status=0
out="$(bash "$gate" "$work" 2>&1)" || status=$?
[ "$status" -eq 2 ] || fail "a directory outside git exited $status, not 2: $out"

echo "check-script-tests-test: green when every script is tested, red naming an untested one, usage error outside a checkout"
