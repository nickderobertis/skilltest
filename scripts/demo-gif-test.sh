#!/usr/bin/env bash
# Test of scripts/demo-gif.py's failure paths, run as a subprocess with the two
# binaries it drives doubled (SKILLTEST_BIN / SKILLTEST_FAKE_BIN) and Pillow
# stubbed, since none of these paths reaches rendering: a missing binary, a CLI
# run that prints no report, and a report that is not the JSON contract each
# stop with exit 1, the cause and the next action — never a traceback, and
# never a GIF. The two report fields the script reads are held to the generated
# schemas/report.schema.json, so the contract cannot move without this failing.
# Rendering itself needs the real Pillow and is proved by `just screenshots-gif`.
#
# Quiet on success, one line. On failure it names the case and what it printed.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/demo-gif.py" || {
  echo "demo-gif-test: cannot locate scripts/demo-gif.py beside $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "demo-gif-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "demo-gif-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "demo-gif-test: $1 — fix scripts/demo-gif.py (or this test, if the message changed on purpose)" >&2
  exit 1
}
setup_failed() {
  echo "demo-gif-test: could not build the test fixture ($1) under $work; check that it is writable and has free space" >&2
  exit 1
}

mkdir -p "$work/PIL" "$work/bin" || setup_failed "the stub and doubles directories"
printf 'Image = ImageDraw = ImageFont = None\n' >"$work/PIL/__init__.py" || setup_failed "the Pillow stub"
printf '#!/bin/sh\nexit 0\n' >"$work/bin/fake-provider" || setup_failed "the provider double"
chmod +x "$work/bin/fake-provider" || setup_failed "the provider double"

# cli <shell body>: the skilltest double the next run drives.
cli() {
  printf '#!/bin/sh\n%s\n' "$1" >"$work/bin/skilltest" || setup_failed "the skilltest double"
  chmod +x "$work/bin/skilltest" || setup_failed "the skilltest double"
}

refused() { # refused <case> <needle>…
  local name="$1" out status=0 needle
  shift
  out="$(PYTHONPATH="$work" SKILLTEST_BIN="${bin:-$work/bin/skilltest}" SKILLTEST_FAKE_BIN="$work/bin/fake-provider" \
    DEMO_GIF_OUT="$work/demo.gif" python3 "$script" 2>&1)" || status=$?
  [ "$status" -eq 1 ] || fail "$name exited $status, not 1: $out"
  case "$out" in *Traceback*) fail "$name ended in a traceback: $out" ;; esac
  for needle in "$@"; do
    case "$out" in *"$needle"*) ;; *) fail "$name did not say '$needle': $out" ;; esac
  done
  [ ! -e "$work/demo.gif" ] || fail "$name wrote a GIF anyway"
}

bin="$work/bin/absent" refused "a missing skilltest binary" "demo-gif: missing $work/bin/absent; run \`just screenshots-gif\`, which builds both"

cli 'echo "provider exploded" >&2; exit 3'
refused "a CLI run that prints no report" "\`skilltest run\` printed no report (exit 3): provider exploded" "reproduce it with \`cd " "$work/bin/skilltest run cases --provider"

cli 'echo "not json"'
refused "a report that is not JSON" "did not print JSON" "rebuild the binaries"

cli 'echo "{\"runs\": [{\"case\": \"greet\"}]}"'
refused "a report run without a verdict" "lacks a string \`case\` or a boolean \`passed\`" "rebuild the binaries"

cli 'echo "{\"runs\": []}"'
refused "a report with no runs" "carries no non-empty \`runs\` list"

# What parse_case_results reads — a non-empty `runs` list whose entries carry a
# string `case` and a boolean `passed` — is what the generated report schema
# requires.
schema="$(dirname "$script")/../schemas/report.schema.json"
python3 - "$schema" <<'CHECK' || fail "schemas/report.schema.json no longer requires \`runs[].case\` (string) and \`runs[].passed\` (boolean) as parse_case_results reads them; update parse_case_results to the new report shape"
import json
import sys

schema = json.load(open(sys.argv[1], encoding="utf-8"))
runs = schema["properties"]["runs"]
run = schema["definitions"][runs["items"]["$ref"].rsplit("/", 1)[-1]]
ok = (
    "runs" in schema["required"]
    and runs["type"] == "array"
    and {"case", "passed"} <= set(run["required"])
    and run["properties"]["case"]["type"] == "string"
    and run["properties"]["passed"]["type"] == "boolean"
)
sys.exit(0 if ok else 1)
CHECK

echo "demo-gif-test: demo-gif.py stops, naming the fix, on a missing binary, a CLI run that prints no report and a report it cannot read, and reads the report as its schema declares it"
