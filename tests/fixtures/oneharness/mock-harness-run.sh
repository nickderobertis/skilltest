#!/usr/bin/env bash
# llmlint: ignore-file[new_code_lands_in_a_project] A test double shared like fake-claude.sh: nx.json sharedGlobals hashes tests/fixtures for the projects whose tests run it, and it has no runtime or target of its own.
# llmlint: ignore-file[contracts_have_one_source_or_a_drift_gate] The claude stream-json records below belong to Claude Code and oneharness, which publish no schema to derive them from. Their drift alarms are the real oneharness binary, which parses every record here into `skills_invoked` in `just test-oneharness`, and the live claude suite, which runs a selection case against real Claude Code.
#
# mock-harness-run.sh — stands where `--oneharness-bin` points, for the
# selection tests of the hermetic oneharness suite
# (crates/skilltest-oneharness-e2e/tests/oneharness_integration.rs).
#
# It records the argv skilltest gave oneharness, then hands that argv unchanged
# to the real oneharness with `--mock-harness claude-code` added, so the run,
# its `--cwd`, its event stream and its `skills_invoked` are oneharness's own;
# only the model's transcript is scripted, in claude's stream-json.
#
#   MOCK_HARNESS_ONEHARNESS  the real oneharness binary (required)
#   MOCK_HARNESS_ARGV_LOG    append each call's argv here, one argument per
#                            line, each call closed by a `--end--` line (required)
#   MOCK_HARNESS_SELECTS     what the scripted agent does (required):
#                              <name>  invokes the skill in the run directory's
#                                      .claude/skills/<name>, and fails when
#                                      the run directory holds no such skill
#                              -       answers without invoking a skill
#                              ?       prints a bare result with no transcript,
#                                      so oneharness reports `skills_invoked: null`
set -euo pipefail

: "${MOCK_HARNESS_ONEHARNESS:?mock-harness-run: set MOCK_HARNESS_ONEHARNESS to the real oneharness binary}"
: "${MOCK_HARNESS_ARGV_LOG:?mock-harness-run: set MOCK_HARNESS_ARGV_LOG to the file that records the argv of each call}"
: "${MOCK_HARNESS_SELECTS:?mock-harness-run: set MOCK_HARNESS_SELECTS to a skill name, - or ?}"

{
  printf '%s\n' "$@"
  printf '%s\n' '--end--'
} >>"$MOCK_HARNESS_ARGV_LOG" || {
  echo "mock-harness-run: could not append this call's argv to $MOCK_HARNESS_ARGV_LOG; check that its directory exists and is writable" >&2
  exit 2
}

if [ "${1:-}" != run ]; then
  exec "$MOCK_HARNESS_ONEHARNESS" "$@"
fi

cwd=
prev=
for arg in "$@"; do
  if [ "$prev" = --cwd ]; then cwd="$arg"; fi
  prev="$arg"
done

init='{"type":"system","subtype":"init","session_id":"mock-selection"}'
case "$MOCK_HARNESS_SELECTS" in
  '?')
    transcript='{"result":"BOOKED"}'
    ;;
  -)
    transcript="$init
{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"We open at nine.\"}]}}
{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"We open at nine.\",\"session_id\":\"mock-selection\"}"
    ;;
  *)
    case "$MOCK_HARNESS_SELECTS" in
      *[!a-z0-9-]*)
        echo "mock-harness-run: MOCK_HARNESS_SELECTS must be a skill name (lowercase letters, digits, -), - or ?; got: $MOCK_HARNESS_SELECTS" >&2
        exit 2
        ;;
    esac
    [ -n "$cwd" ] || {
      echo "mock-harness-run: the run names no --cwd, so there is no workspace to load skill $MOCK_HARNESS_SELECTS from; run a case that sets \`workspace\`" >&2
      exit 2
    }
    # The path goes into a JSON string below, so it may hold nothing JSON would
    # read as more than itself.
    case "$cwd" in
      *[!A-Za-z0-9/._+-]*)
        echo "mock-harness-run: --cwd $cwd holds a character outside letters, digits and /._+-, which this script cannot write into its transcript; run with TMPDIR set to a plain path" >&2
        exit 2
        ;;
    esac
    [ -f "$cwd/.claude/skills/$MOCK_HARNESS_SELECTS/SKILL.md" ] || {
      echo "mock-harness-run: $cwd holds no .claude/skills/$MOCK_HARNESS_SELECTS/SKILL.md, so the agent has no such skill to invoke; name a skill the case's workspace installs" >&2
      exit 2
    }
    transcript="$init
{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Skill\",\"input\":{\"skill\":\"$MOCK_HARNESS_SELECTS\"}}]}}
{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"Launching skill: $MOCK_HARNESS_SELECTS\"}]}}
{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Base directory for this skill: $cwd/.claude/skills/$MOCK_HARNESS_SELECTS\"}]}}
{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"BOOKED\"}]}}
{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"BOOKED\",\"session_id\":\"mock-selection\"}"
    ;;
esac
exec env MOCK_STDOUT="$transcript" "$MOCK_HARNESS_ONEHARNESS" "$@" --mock-harness claude-code
