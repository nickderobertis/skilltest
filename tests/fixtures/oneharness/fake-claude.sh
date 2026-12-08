#!/usr/bin/env bash
#
# fake-claude.sh — a scripted stand-in for the `claude` CLI, used by the
# hermetic oneharness integration suite
# (crates/skilltest-oneharness-e2e/tests/oneharness_integration.rs and the SDK
# integration tests) via `ONEHARNESS_BIN_CLAUDE_CODE=<this script>`.
#
# It speaks just enough of Claude Code's headless surface for the REAL
# oneharness binary to drive it exactly like the real thing — including the
# part no unit test can fake: it reads the per-run `--settings <file>`
# oneharness delivers for `run --mock-rules`/`--spy-file`, and **executes the
# installed PreToolUse hook** (`oneharness mock claude-code --rules … --spy-file …`)
# once per scripted tool call, applying the verdict the way claude-code does:
#
#   * no verdict          -> the call is "allowed"; nothing real runs — the
#                            result is the deterministic `SIM:<command>`.
#   * permissionDecision deny  -> the call never runs; the result is the
#                            model-visible denial reason.
#   * permissionDecision allow + updatedInput -> the input is substituted and
#                            the substituted command IS executed (it is
#                            oneharness's own safely-quoted printf stub), so
#                            the canned output round-trips for real. A
#                            non-command rewrite reports `REWRITTEN:<json>`.
#
# Scripted behavior comes from the skill instructions oneharness passes via
# `--append-system-prompt-file`, using the same markers the fake provider uses
# (tests/AGENTS.md): `fake-reply: <text>` is the reply; each
# `fake-tool: <name> <command>` is one tool call. A prompt asking for a JSON
# verdict (skilltest's judge prompt) gets `{"value": true, …}` (or the
# boolean FAKE_CLAUDE_VERDICT) so judge-backed
# evals can coexist with the deterministic ones — but note judge runs arrive
# WITHOUT `--settings` (skilltest never mocks the judge), which
# `JUDGE_SAW_SETTINGS` in the reply would expose if that ever regressed.
#
# A run carrying `--resume <id>` (skilltest threading a prior turn's
# `session_id`) appends ` RESUMED:<id>` to the reply, so the integration suite
# can see which turns continued a session rather than starting one.
#
# Output is Claude Code's `-p --output-format stream-json --verbose` shape
# (what oneharness requests under `--events`): an assistant line of `thinking`
# and `text` before each tool_use (the reasoning and prose a real turn
# interleaves, which oneharness v0.19+ reports as `reasoning`/`message`
# events), one assistant line per tool_use (post-rewrite input, like the real
# transcript), one user line per tool_result, the reply as a closing assistant
# `text` block, then the terminal `{"type":"result",…}` carrying the reply text
# (with every tool result appended, standing in for "the model relayed what
# the tool returned"), a session id, and usage.

set -euo pipefail

command -v jq >/dev/null 2>&1 || {
  echo "fake-claude: jq is not on PATH, and every transcript record is written with it; install jq and rerun the oneharness integration tests" >&2
  exit 2
}

emit() { # emit <jq args…> — one transcript record, or stop the run loudly
  # llmlint: ignore[tool_output_is_signal] This stdout record is the Claude stream-json protocol consumed by real oneharness; each transcript event requires its own JSON record.
  jq -cn "$@" || {
    echo "fake-claude: jq could not write a transcript record (see its error above); fix the record's arguments and rerun" >&2
    exit 1
  }
}

prompt=""
settings=""
system=""
resume=""
schema=""
model=""
mode=""
input_format=""
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in
    --input-format | --settings | --append-system-prompt-file | --json-schema | --model | --permission-mode | --output-format)
      if [ "$((i + 1))" -ge "${#args[@]}" ]; then
        echo "fake-claude: ${args[$i]} requires a value; pass ${args[$i]} <value> and rerun the integration test" >&2
        exit 2
      fi
      ;;
  esac
  case "${args[$i]}" in
    --input-format)
      input_format="${args[$((i + 1))]}"
      i=$((i + 2))
      ;;
    --settings)
      settings="${args[$((i + 1))]}"
      i=$((i + 2))
      ;;
    --append-system-prompt-file)
      if ! system="$(cat -- "${args[$((i + 1))]}")"; then
        echo "fake-claude: could not read the system prompt file ${args[$((i + 1))]}; oneharness writes it per run, so rerun the integration test" >&2
        exit 2
      fi
      i=$((i + 2))
      ;;
    --resume)
      resume="${args[$((i + 1))]:-}"
      if [ -z "$resume" ]; then
        echo "fake-claude: --resume needs a session id; pass --resume <session-id> as echoed by the previous turn" >&2
        exit 2
      fi
      i=$((i + 2))
      ;;
    # Value-carrying flags: the schema shapes the structured reply, the model
    # and mode go to the boundary log, and the output format is accepted as is.
    --json-schema)
      schema="${args[$((i + 1))]}"
      i=$((i + 2))
      ;;
    --model)
      model="${args[$((i + 1))]}"
      i=$((i + 2))
      ;;
    --permission-mode)
      mode="${args[$((i + 1))]}"
      i=$((i + 2))
      ;;
    --output-format)
      i=$((i + 2))
      ;;
    *) i=$((i + 1)) ;;
  esac
done

# oneharness delivers the prompt off argv: `-p --input-format text`, the
# prompt on stdin.
if [ "$input_format" != "text" ]; then
  echo "fake-claude: expected the prompt on stdin (\`-p --input-format text\`, how oneharness v0.33 delivers it); got argv: $*" >&2
  exit 2
fi
prompt="$(cat)" || {
  echo "fake-claude: could not read the prompt from stdin; check that oneharness still pipes it (-p --input-format text) and rerun the integration test" >&2
  exit 2
}

if [ -n "${SKILLTEST_BOUNDARY_LOG:-}" ]; then
  if ! jq -cn --arg schema "$schema" --arg model "$model" --arg mode "$mode" \
    --arg role "${ROLE_MARKER:-responder}" --arg system "$system" --arg prompt "$prompt" \
    --args '{schema:$schema,model:$model,mode:$mode,role:$role,system:$system,prompt:$prompt,argv:$ARGS.positional}' -- "${args[@]}" >>"$SKILLTEST_BOUNDARY_LOG"; then
    echo "fake-claude: could not append boundary observations; fix SKILLTEST_BOUNDARY_LOG path/permissions and rerun the integration test" >&2
    exit 2
  fi
fi

if [ -n "${ROLE_SLEEP:-}" ] && ! sleep "$ROLE_SLEEP"; then
  echo "fake-claude: invalid ROLE_SLEEP '$ROLE_SLEEP'; set a valid sleep duration and rerun the integration test" >&2
  exit 2
fi

# A boolean judge answers FAKE_CLAUDE_VERDICT (default true), so a test can
# show a failing eval decides a run.
verdict="${FAKE_CLAUDE_VERDICT:-true}"
case "$verdict" in
  true | false) ;;
  *)
    echo "fake-claude: FAKE_CLAUDE_VERDICT must be true or false, got '$verdict'; fix it and rerun the integration test" >&2
    exit 2
    ;;
esac

# A judge/user-simulation run (no skill => no --append-system-prompt-file): reply
# with a passing verdict so judge-backed evals resolve deterministically.
if [ -z "$system" ]; then
  marker=""
  case "$prompt" in *"single-line JSON object"*) marker="verdict" ;; esac
  if [ -n "$settings" ]; then
    # skilltest must never deliver mocks to the judge; make it loud.
    text="JUDGE_SAW_SETTINGS"
  elif [ "$marker" = "verdict" ]; then
    if [[ "$prompt" == *"Score how well"* ]]; then
      text='{"value": 9, "reason": "fake-claude numeric judge"}'
    else
      text="{\"value\": $verdict, \"reason\": \"fake-claude judge\"}"
    fi
  else
    text="continue"
  fi
  if [ -n "$schema" ]; then
    structured="$text"
    if [ -n "${SCHEMA_RETRY_MARKER:-}" ] && [ ! -f "$SCHEMA_RETRY_MARKER" ]; then
      if ! touch "$SCHEMA_RETRY_MARKER"; then
        echo "fake-claude: could not create retry marker; fix SCHEMA_RETRY_MARKER path/permissions and rerun the integration test" >&2
        exit 2
      fi
      structured='{"value":"wrong type","reason":"retry me"}'
    fi
    # shellcheck disable=SC2016 # Single-quoted programs use jq variables, not shell expansions.
    emit --arg t "$text" --argjson s "$structured" \
      '{type:"result", result:$t, structured_output:$s, session_id:"fake-claude-judge", usage:{input_tokens:3, output_tokens:1}}'
  else
    # shellcheck disable=SC2016 # Single-quoted programs use jq variables, not shell expansions.
    emit --arg t "$text" \
      '{type:"result", result:$t, session_id:"fake-claude-judge", usage:{input_tokens:3, output_tokens:1}}'
  fi
  exit 0
fi

# The PreToolUse hook oneharness installed for this run, if any.
hook=""
if [ -n "$settings" ] && [ -f "$settings" ]; then
  hook="$(jq -r '.hooks.PreToolUse[0].hooks[0].command // empty' "$settings")" || {
    echo "fake-claude: could not read the PreToolUse hook from $settings (jq's error is above); check that oneharness wrote valid JSON settings and rerun the integration test" >&2
    exit 2
  }
fi

marker_text() { # marker_text <marker>: text after the marker, sans a trailing -->
  printf '%s\n' "$system" |
    sed -n "s/.*$1[[:space:]]*//p" |
    sed 's/[[:space:]]*-->.*$//' | sed 's/[[:space:]]*$//' | head -1
}
reply="$(marker_text 'fake-reply:')"
[ -n "$reply" ] || reply="ok"
[ -z "$resume" ] || reply="$reply RESUMED:$resume"

surfaced=""
index=0

# llmlint: ignore-block[tool_output_is_signal] These emit the records of Claude Code's `stream-json` transcript, which the real oneharness binary parses; its stdout is that protocol, one JSON record per transcript event, not human-facing output.

# shellcheck disable=SC2016 # the single-quoted programs are jq's; their $ names are jq variables, not shell expansions
emit_text() { # emit_text <text> — an assistant line of prose, as a real turn writes
  emit --arg t "$1" '{type:"assistant", message:{content:[{type:"text", text:$t}]}}'
}

# shellcheck disable=SC2016 # the single-quoted programs are jq's; their $ names are jq variables, not shell expansions
emit_call() { # emit_call <index> <name> <input-json> <output-text>
  emit --arg n "$2" \
    '{type:"assistant", message:{content:[{type:"thinking", thinking:("deciding to call " + $n)}]}}'
  emit_text "calling $2"
  emit --arg n "$2" --argjson i "$3" --argjson idx "$1" \
    '{type:"assistant", message:{content:[{type:"tool_use", id:("toolu_" + ($idx|tostring)), name:$n, input:$i}]}}'
  emit --arg o "$4" --argjson idx "$1" \
    '{type:"user", message:{content:[{type:"tool_result", tool_use_id:("toolu_" + ($idx|tostring)), content:$o}]}}'
}
# llmlint: ignore-end[tool_output_is_signal]

# Iterate the scripted calls in a non-subshell loop so `surfaced` accumulates.
while IFS= read -r line; do
  rest="${line#*fake-tool:}"
  rest="$(printf '%s' "$rest" | sed 's/[[:space:]]*-->.*$//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  name="${rest%% *}"
  command=""
  [ "$rest" != "$name" ] && command="${rest#* }"

  event="$(jq -cn --arg t "$name" --arg c "$command" \
    '{tool_name:$t, tool_input:{command:$c}, cwd:"/tmp", session_id:"fake-claude"}')"
  verdict=""
  if [ -n "$hook" ]; then
    # Exactly how claude-code invokes a command hook: the event JSON on
    # stdin, the command through the shell. The hook (oneharness mock)
    # appends to the spy log and prints a verdict or nothing.
    verdict="$(printf '%s' "$event" | sh -c "$hook")" || {
      echo "fake-claude: the PreToolUse hook failed on the $name call (its error is above); run it by hand with a hook event on stdin: $hook" >&2
      exit 1
    }
  fi

  # No verdict (the hook printed nothing) lets the call through.
  decision=""
  if [ -n "$verdict" ]; then
    decision="$(jq -r '.hookSpecificOutput.permissionDecision // empty' <<<"$verdict")" || {
      echo "fake-claude: the PreToolUse hook's verdict on the $name call is not JSON: $verdict; run the hook by hand to see what it prints: $hook" >&2
      exit 1
    }
  fi
  final_input="$(jq -cn --arg c "$command" '{command:$c}')"
  if [ "$decision" = "deny" ]; then
    reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason // "denied"' <<<"$verdict")"
    output="$reason"
    surfaced="$surfaced"$'\n'"[$name] denied: $reason"
  elif [ "$decision" = "allow" ]; then
    final_input="$(jq -c '.hookSpecificOutput.updatedInput' <<<"$verdict")"
    substituted="$(jq -r '.command // empty' <<<"$final_input")"
    if [ -n "$substituted" ]; then
      # Execute the substituted command for real — it is oneharness's own
      # safely-quoted printf stub, so this is the canned output.
      output="$(sh -c "$substituted" 2>&1 || true)"
    else
      output="REWRITTEN:$final_input"
    fi
    surfaced="$surfaced"$'\n'"[$name] $output"
  else
    # Allowed through: nothing real executes in this shim.
    output="SIM:$command"
  fi

  emit_call "$index" "$name" "$final_input" "$output"
  index=$((index + 1))
done < <(printf '%s\n' "$system" | grep 'fake-tool:' || true)

# llmlint: ignore-block[tool_output_is_signal] The closing records of Claude Code's `stream-json` transcript, which the real oneharness binary parses; its stdout is that protocol, one JSON record per transcript event, not human-facing output.
emit_text "$reply"
jq -cn --arg t "$reply$surfaced" \
  '{type:"result", result:$t, session_id:"fake-claude-1", usage:{input_tokens:11, output_tokens:5}}'
# llmlint: ignore-end[tool_output_is_signal]
