#!/usr/bin/env bash
# Test of scripts/gen-contract.sh's argument boundary, run as a subprocess with
# `cargo` doubled on PATH: an argument other than a lone --check is refused
# with the usage, before anything is built or written — a misspelled --check
# must never regenerate the artifacts it was asked to verify. The generation
# itself is held by the contract drift gate (`just contract-check`).
#
# Quiet on success, one line. On failure it names the case and what happened.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/gen-contract.sh" || {
  echo "gen-contract-test: cannot locate scripts/gen-contract.sh beside $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "gen-contract-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "gen-contract-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "gen-contract-test: $1 — fix the argument check at the top of scripts/gen-contract.sh (or this test, if the usage changed on purpose)" >&2
  exit 1
}

# The script must never build: its targets' `skilltest-cli:build` dependency
# does. A cargo that records its call (and fails) shows a refusal stayed clear
# of one too.
{ mkdir "$work/bin" && printf '#!/bin/sh\n: >"%s/built"\nexit 1\n' "$work" >"$work/bin/cargo" && chmod +x "$work/bin/cargo"; } || {
  echo "gen-contract-test: could not write the cargo double under $work; check that it is writable" >&2
  exit 1
}

refused() { # refused <case> [args…]
  local name="$1" out status=0
  shift
  out="$(PATH="$work/bin:$PATH" bash "$script" "$@" 2>&1)" || status=$?
  [ ! -e "$work/built" ] || fail "$name was not refused before the build started: $out"
  [ "$status" -eq 2 ] || fail "$name exited $status, not 2: $out"
  case "$out" in
    *"unexpected arguments: $*; usage: scripts/gen-contract.sh [--check]"*) ;;
    *) fail "$name was refused without naming the arguments and the usage: $out" ;;
  esac
}

refused "a misspelled --check" --chekc
refused "an argument after --check" --check extra
refused "an unknown mode" write

echo "gen-contract-test: gen-contract.sh refuses anything but a lone --check, with its usage, before building or writing"
