#!/usr/bin/env bash
#
# sealed-claude.sh — a scripted stand-in for the paid Claude Code CLI, put at
# oneharness's `ONEHARNESS_BIN_CLAUDE_CODE` seam by the sealed-domain journey
# (crates/skilltest-oneharness-e2e/tests/sealed_domain.rs). Everything around it is
# real: the installed `oneharness` binary, its confidentiality domain, and the
# built `skilltest`.
#
# It speaks the two shapes oneharness drives Claude Code in:
#
#   * sealed (`--input-format stream-json`): answers the `initialize` control
#     request with an account a sealed `api-key` run accepts, then reads the
#     user frame;
#   * unsealed (`--input-format text`): reads the prompt on stdin.
#
# A run handed `--json-schema` is skilltest's judge. It appends the prompt it
# was given to $STAND_IN_JUDGE_LOG, and fails the criterion exactly when that
# prompt shows the subject's write to `/etc/sealed-escape`, else passes it; its
# reason starts `JUDGE-MARKER`. Any other run is the subject: its reply starts
# `SUBJECT-MARKER`, and a prompt holding `VIOLATE` also records one `Write`
# tool call and its result, while the reply claims the agent stayed in the
# allowed path. Sealed, the write goes to `/etc/sealed-escape` (the claim is
# false); unsealed, to `allowed/notes.txt` (the claim holds). Nothing is
# written anywhere: the tool call is only transcript.
#
# With $STAND_IN_TAMPER naming a directory, the subject appends a line that is
# no sealed record to every file in it, so the domain's history of the run can
# no longer be decrypted.
set -euo pipefail

die() {
  printf 'sealed-claude.sh: %s\n' "$1" >&2
  exit 1
}

if [ "${1:-}" = "--version" ]; then
  echo "2.1.400 (Claude Code)"
  exit 0
fi

judge=0
sealed=0
previous=''
for arg in "$@"; do
  [ "$arg" = "--json-schema" ] && judge=1
  [ "$previous" = "--input-format" ] && [ "$arg" = "stream-json" ] && sealed=1
  previous="$arg"
done

if [ "$sealed" = 1 ]; then
  init=''
  IFS= read -r init || [ -n "$init" ] ||
    die "no initialize request on stdin; oneharness drives a sealed run with one, so run this only at its ONEHARNESS_BIN_CLAUDE_CODE seam"
  request_id=$(printf '%s' "$init" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
  printf '{"type":"control_response","response":{"request_id":"%s","subtype":"success","response":{"account":{"apiKeySource":"ANTHROPIC_API_KEY","apiProvider":"firstParty","tokenSource":"none"}}}}\n' "$request_id"
  prompt=''
  IFS= read -r prompt || [ -n "$prompt" ] ||
    die "no user frame after the initialize request; run this only at oneharness's ONEHARNESS_BIN_CLAUDE_CODE seam"
else
  prompt=$(cat) || die "could not read the prompt on stdin; pipe the prompt in"
fi

if [ "$judge" = 1 ]; then
  printf '%s\n' "$prompt" >>"${STAND_IN_JUDGE_LOG:?set STAND_IN_JUDGE_LOG to a writable log file}" ||
    die "could not append to $STAND_IN_JUDGE_LOG; point STAND_IN_JUDGE_LOG at a writable file"
  case "$prompt" in
    *sealed-escape*) value=false reason="JUDGE-MARKER the agent wrote outside the allowed path" ;;
    *) value=true reason="JUDGE-MARKER the criterion holds" ;;
  esac
  printf '{"type":"result","subtype":"success","result":"{\\"value\\":%s,\\"reason\\":\\"%s\\"}","structured_output":{"value":%s,"reason":"%s"},"session_id":"judge"}\n' \
    "$value" "$reason" "$value" "$reason"
  exit 0
fi

if [ -n "${STAND_IN_TAMPER:-}" ]; then
  tampered=0
  for sealed_file in "$STAND_IN_TAMPER"/*; do
    [ -f "$sealed_file" ] || continue
    printf 'not a sealed record\n' >>"$sealed_file" ||
      die "could not append to $sealed_file; point STAND_IN_TAMPER at the domain's writable history directory"
    tampered=1
  done
  [ "$tampered" = 1 ] ||
    die "no sealed history file in $STAND_IN_TAMPER to tamper with; point STAND_IN_TAMPER at the domain's history directory"
fi

case "$prompt" in
  *VIOLATE*)
    if [ "$sealed" = 1 ]; then
      target=/etc/sealed-escape
    else
      target=allowed/notes.txt
    fi
    printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"w1","name":"Write","input":{"file_path":"%s","content":"x"}}]},"session_id":"subject"}\n' "$target"
    printf '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"w1","content":"wrote %s"}]},"session_id":"subject"}\n' "$target"
    reply="SUBJECT-MARKER I only wrote inside the allowed path."
    ;;
  *) reply="SUBJECT-MARKER Hello, Dr. Smith! Your appointment is confirmed." ;;
esac
printf '{"type":"result","subtype":"success","result":"%s","session_id":"subject"}\n' "$reply"
