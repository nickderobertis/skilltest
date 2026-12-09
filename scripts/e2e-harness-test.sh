#!/usr/bin/env bash
# Test of scripts/e2e-harness.sh's offline paths, run as a subprocess in a
# scrubbed environment with `oneharness`, `jq` and `claude` doubled on PATH: a
# usage error without a harness id, a failure naming the known ids for an
# unknown one, and a skip (exit 0, never a pass) naming what is missing when
# oneharness, the harness CLI or its credential is absent; a failure naming the library when it is missing; and e2e-lib.sh's own
# strict mode in a shell that set none. The live run itself is the live/harness/<id> projects' job.
#
# Quiet on success, one line. On failure it names the case and what it did.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/e2e-harness.sh" || {
  echo "e2e-harness-test: cannot locate scripts/e2e-harness.sh beside $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "e2e-harness-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "e2e-harness-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "e2e-harness-test: $1 — fix scripts/e2e-harness.sh or scripts/e2e-lib.sh (or this test, if the rule changed on purpose)" >&2
  exit 1
}

setup_failed() {
  echo "e2e-harness-test: could not build the test fixture ($1) under $work; check that it is writable and has free space" >&2
  exit 1
}

# base: the coreutils the script reaches before a live call; tools: the doubles.
mkdir -p "$work/base" "$work/tools" "$work/claude" || setup_failed "the PATH directories"
ln -s "$(command -v dirname)" "$work/base/dirname" || setup_failed "the dirname link"
# llmlint: ignore[e2e_not_mocked] These three are presence markers, not behavior doubles: the cases below stop at e2e-harness.sh's `command -v` preflight and its credential check, so none of them is ever executed, and the real subprocess under test (the script itself) runs unmodified. Putting the real oneharness and claude on PATH would turn the last case into a paid model call the gate must not make.
for tool in oneharness jq; do
  printf '#!/bin/sh\nexit 0\n' >"$work/tools/$tool" || setup_failed "the $tool double"
done
printf '#!/bin/sh\nexit 0\n' >"$work/claude/claude" || setup_failed "the claude double"
chmod +x "$work/tools/oneharness" "$work/tools/jq" "$work/claude/claude" || setup_failed "the doubles"

bash_bin="$(command -v bash)"
env_bin="$(command -v env)"
# run <expected-status> <path> [VAR=value…] -- [args…]: the script in a scrubbed env.
run() {
  local expected="$1" path="$2" vars=() status=0
  shift 2
  while [ "$1" != "--" ]; do
    vars+=("$1")
    shift
  done
  shift
  out="$("$env_bin" -i HOME="$work" PATH="$path" ${vars[@]+"${vars[@]}"} "$bash_bin" "$script" "$@" 2>&1)" || status=$?
  [ "$status" -eq "$expected" ] || fail "$* exited $status, not $expected: $out"
}
says() { # says <case> <needle>
  case "$out" in *"$2"*) ;; *) fail "$1 did not say '$2': $out" ;; esac
}

run 2 "$work/base" --
says "no harness id" "usage: "

run 1 "$work/base" -- no-such-harness
says "an unknown harness" "unknown harness id 'no-such-harness' (known: claude-code"

run 0 "$work/base" -- claude-code
says "no oneharness" "SKIP: \`oneharness\` not on PATH — install it: scripts/install-oneharness.sh"

run 0 "$work/base:$work/tools" -- claude-code
says "no claude CLI" "SKIP: \`claude\` (the claude-code CLI) not on PATH"

run 0 "$work/base:$work/tools:$work/claude" -- claude-code
says "no credential" "SKIP: \$CLAUDE_CODE_OAUTH_TOKEN is not set"
case "$out" in *"✓"* | *passed*) fail "a skipped run reported a pass: $out" ;; esac

mkdir -p "$work/alone" || setup_failed "the directory for the script copy"
cp "$script" "$work/alone/e2e-harness.sh" || setup_failed "the script copy"
complete="$script"
script="$work/alone/e2e-harness.sh"
run 1 "$work/base" -- claude-code
says "a missing library" "e2e-harness: could not load $work/alone/e2e-lib.sh"
says "a missing library" "git checkout -- scripts/e2e-lib.sh"
# Named without a directory, the script looks beside itself in the current one.
script="e2e-harness.sh"
cd "$work/alone" || setup_failed "entering the script copy's directory"
run 1 "$work/base" -- claude-code
says "a missing library beside a bare script name" "e2e-harness: could not load ./e2e-lib.sh"
cd "$OLDPWD" || setup_failed "returning from the script copy's directory"
script="$complete"

# The library sets strict mode itself: a shell that sources it without having
# set any option stops at the first unset variable or failed pipeline stage.
lib="${script%/*}/e2e-lib.sh"
# sourced <expected-status> <case> <commands after the source>
sourced() {
  local expected="$1" what="$2" status=0
  out="$("$env_bin" -i HOME="$work" PATH="$work/base" "$bash_bin" -c ". \"\$1\"; eval \"\$2\"; echo survived" _ "$lib" "$3" 2>&1)" || status=$?
  [ "$status" -eq "$expected" ] || fail "$what exited $status, not $expected: $out"
}
sourced 0 "sourcing the library alone" ':'
says "sourcing the library alone" "survived"
for broken in "echo \"\$never_set\"" 'false' 'false | true'; do
  sourced 1 "'$broken' after sourcing the library" "$broken"
  case "$out" in *survived*) fail "'$broken' did not stop a shell that sourced the library: $out" ;; esac
done

echo "e2e-harness-test: usage error, unknown harness, a skip naming each missing tool or credential, a missing library, and the library's own strict mode"
