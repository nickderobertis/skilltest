# shellcheck shell=bash
# Shared helpers for the live, per-harness e2e checks (scripts/e2e-harness.sh).
# This file is sourced (no shebang); the directive above tells shellcheck the
# target shell.
#
# These drive the *built* `skilltest` CLI as a subprocess — exactly how a user
# does — against a real harness through `oneharness`, then assert on the JSON
# report. They are deliberately NOT in `just check`: they need a harness binary,
# network, auth, and a (cheap) model call, so they are neither hermetic nor
# deterministic the way the `tests/` suite is.
#
# Design, mirroring nickderobertis/allowlister's live scripts:
#   * A missing oneharness / harness binary / auth secret is a SKIP, not a
#     failure — the rest of the project must build and test without them.
#   * A harness that `oneharness` cannot yet carry the skill to is a SKIP with a
#     precise reason, never a false pass (see the per-harness table below).
#   * The judge is a FIXED harness (claude-code), independent of the harness under
#     test — this is skilltest's own model ("evals run on a fixed judge_harness")
#     and keeps verdict parsing reliable even when the harness under test wraps
#     its output in banners/tool noise.
#
# Sourced AFTER the calling script defines nothing — `note`/`fail`/`skip` live
# here so every harness check stays consistent.

# Strict mode is the library's own, not only its caller's: a test or a one-off
# `bash -c` that sources this runs under the options e2e-harness.sh sets.
set -euo pipefail

note() { printf '%s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}
# A skip is a non-failure: print why and exit 0 so CI stays green when a harness
# simply isn't available here.
skip() {
  printf 'SKIP: %s\n' "$*"
  exit 0
}

# The fixed judge. claude-code + haiku gives clean, reliably-parsed verdicts
# regardless of which harness produced the skill's reply, so every harness check
# also needs CLAUDE_CODE_OAUTH_TOKEN (for claude-code itself it is the same key).
E2E_JUDGE_PLATFORM="claude-code"
E2E_JUDGE_MODEL="${SKILLTEST_E2E_JUDGE_MODEL:-haiku}"

# Repo root (this file lives in scripts/).
e2e_repo_root() {
  local dir
  dir="$(dirname "${BASH_SOURCE[0]}")" || fail "cannot take the directory of ${BASH_SOURCE[0]}; run the harness check from a complete checkout"
  cd "$dir/.." || fail "cannot enter the repository root above $dir; run the harness check from a complete checkout"
  pwd || fail "cannot read the repository root above $dir; run the harness check from a complete checkout"
}

# Resolve (building if needed) the skilltest binary. Honor SKILLTEST_BIN like the
# plugin suites do, so CI can point at a prebuilt one and skip the rebuild.
e2e_skilltest_bin() {
  local root
  root="$(e2e_repo_root)" || exit 1
  if [ -n "${SKILLTEST_BIN:-}" ]; then
    printf '%s' "$SKILLTEST_BIN"
    return
  fi
  local bin="$root/target/debug/skilltest"
  if [ ! -x "$bin" ]; then
    (cd "$root" && bunx nx run skilltest-cli:build --output-style=static) >&2 || fail "could not build skilltest (the build's error is above); fix it, or point \$SKILLTEST_BIN at a built binary, then rerun"
  fi
  printf '%s' "$bin"
}

# Per-harness configuration. Sets these globals for $1 (a oneharness harness id):
#   H_PLATFORM   oneharness harness id passed to `--platform`
#   H_BIN        the harness CLI binary that must be on PATH
#   H_MODEL      model passed to `--model` (override with SKILLTEST_E2E_MODEL)
#   H_AUTH_ENV   the env var that must hold the harness's credential
#   H_EXTRA_ENV  extra KEY=VALUE env the harness needs (an array, one pair each; may be empty)
#   H_DRIVABLE   1 if the installed oneharness can deliver the skill to this
#                harness, else 0
#   H_BLOCKED    when H_DRIVABLE=0, the precise upstream reason (shown on SKIP)
#   H_MOCK       what the per-run mock seam can do here, per oneharness
#                v0.3.7's live-verified registry: "rewrite" (stub/deny/rewrite
#                all work), "deny" (deny-only — goose has no rewrite verdict),
#                or "none" (oneharness refuses `run --mock-rules`/`--spy-file`
#                outright: copilot's hooks never fire headlessly, and qwen's
#                fire only at USER scope headlessly, which the one-shot
#                delivery cannot install). "none" needs H_MOCK_BLOCKED — the
#                precise upstream reason shown when the phase is skipped.
#
# Why H_DRIVABLE exists: skilltest passes the skill as `--system`, and a harness
# is only drivable when the *pinned* oneharness can carry that to the model.
# oneharness >= v0.2.1 delivers `--system` to every harness (native flag for
# claude-code/goose; prepended to the prompt for codex/opencode/cursor/crush/qwen/
# copilot) and >= v0.2.37 extracts every harness's reply text (OpenCode's nested
# JSONL included), so the whole matrix is drivable where we hold a credential.
# skilltest's raw-stdout fallback (provider.rs) stays as defense-in-depth for the
# contract's "text may be null" case. Flip H_DRIVABLE to 1 (and drop H_BLOCKED)
# for a harness once the pinned oneharness can drive it; leave it 0 with a precise
# H_BLOCKED reason otherwise. See docs/e2e.md.
e2e_harness_config() {
  local id="$1"
  H_EXTRA_ENV=()
  H_BLOCKED=""
  H_MOCK="none"
  H_MOCK_BLOCKED=""
  case "$id" in
    claude-code)
      H_PLATFORM="claude-code"
      H_BIN="claude"
      H_MODEL="${SKILLTEST_E2E_MODEL:-haiku}"
      H_AUTH_ENV="CLAUDE_CODE_OAUTH_TOKEN"
      H_DRIVABLE=1
      H_MOCK="rewrite"
      ;;
    codex)
      H_PLATFORM="codex"
      H_BIN="codex"
      H_MODEL="${SKILLTEST_E2E_MODEL:-gpt-5-mini}"
      H_AUTH_ENV="OPENAI_API_KEY"
      H_DRIVABLE=1
      H_MOCK="rewrite"
      ;;
    goose)
      # Goose ignores oneharness's --model (it reads its own config), so the
      # OpenAI provider + model are supplied via env; --system maps to
      # Goose's native flag.
      H_PLATFORM="goose"
      H_BIN="goose"
      H_MODEL="${SKILLTEST_E2E_MODEL:-gpt-5-mini}"
      H_AUTH_ENV="OPENAI_API_KEY"
      H_EXTRA_ENV=(GOOSE_PROVIDER=openai "GOOSE_MODEL=${SKILLTEST_E2E_MODEL:-gpt-5-mini}")
      H_DRIVABLE=1
      H_MOCK="deny"
      ;;
    opencode)
      # OpenCode emits JSONL whose reply is nested in a `part`; oneharness
      # v0.2.37 reconstructs it (text_source json:opencode-parts), so the
      # transcript carries clean text (skilltest's raw-stdout fallback is no
      # longer exercised here, only defense-in-depth). Needs a fully-qualified
      # provider/model id; anthropic/claude-haiku-4-5 matches oneharness's
      # own validated recipe (and we hold ANTHROPIC_API_KEY).
      H_PLATFORM="opencode"
      H_BIN="opencode"
      H_MODEL="${SKILLTEST_E2E_MODEL:-anthropic/claude-haiku-4-5}"
      H_AUTH_ENV="ANTHROPIC_API_KEY"
      H_DRIVABLE=1
      H_MOCK="rewrite"
      ;;
    cursor)
      # Cursor CLI (cursor-agent) emits stream-json; oneharness extracts the
      # terminal `result` event. The skill has no native system flag, so it
      # is prepended to the prompt.
      H_PLATFORM="cursor"
      H_BIN="cursor-agent"
      H_MODEL="${SKILLTEST_E2E_MODEL:-}"
      H_AUTH_ENV="CURSOR_API_KEY"
      H_DRIVABLE=1
      H_MOCK="rewrite"
      ;;
    crush)
      # Crush `run -q` prints plain text; oneharness extracts the trimmed
      # stdout. Backed by Anthropic here (we hold ANTHROPIC_API_KEY); the
      # skill is prepended to the prompt.
      H_PLATFORM="crush"
      H_BIN="crush"
      H_MODEL="${SKILLTEST_E2E_MODEL:-}"
      H_AUTH_ENV="ANTHROPIC_API_KEY"
      H_DRIVABLE=1
      H_MOCK="rewrite"
      ;;
    qwen)
      # Qwen Code speaks an OpenAI-compatible API. Point it at OpenAI with
      # OPENAI_BASE_URL + OPENAI_MODEL (our OPENAI_API_KEY is a real OpenAI
      # key); the skill is prepended to the prompt.
      H_PLATFORM="qwen"
      H_BIN="qwen"
      H_MODEL="${SKILLTEST_E2E_MODEL:-}"
      # gpt-4o-mini, not gpt-5-mini: qwen-code's OpenAI client sends
      # `max_tokens`, which the gpt-5 family rejects (it requires
      # `max_completion_tokens`).
      H_AUTH_ENV="OPENAI_API_KEY"
      H_EXTRA_ENV=("OPENAI_BASE_URL=${OPENAI_BASE_URL:-https://api.openai.com/v1}" "OPENAI_MODEL=${QWEN_E2E_MODEL:-gpt-4o-mini}")
      H_DRIVABLE=1
      H_MOCK="none"
      H_MOCK_BLOCKED="qwen's hooks fire only at user scope headlessly, so oneharness refuses the one-shot --mock-rules/--spy-file delivery (project hooks sit behind folder trust)"
      ;;
    copilot)
      # GitHub Copilot CLI. Auth via COPILOT_GITHUB_TOKEN (a token with the
      # "Copilot Requests" permission); the skill is prepended to the prompt.
      H_PLATFORM="copilot"
      H_BIN="copilot"
      H_MODEL="${SKILLTEST_E2E_MODEL:-}"
      H_AUTH_ENV="COPILOT_GITHUB_TOKEN"
      H_DRIVABLE=1
      H_MOCK="none"
      H_MOCK_BLOCKED="copilot's hooks never fire headlessly (probe-refuted upstream)"
      ;;
    *)
      fail "unknown harness id '$id' (known: claude-code, codex, goose, opencode, cursor, crush, qwen, copilot)"
      ;;
  esac
}

# Best-effort oneharness version string for the SKIP reason (or "0.2.x").
_e2e_oh_version() { oneharness --version 2>/dev/null | awk '{print $2}' || true; }

# Run the preflight skip checks for harness id $1. Exits 0 (skip) when the check
# cannot run here; returns 0 when it can.
e2e_preflight() {
  local id="$1"
  command -v oneharness >/dev/null 2>&1 ||
    skip "\`oneharness\` not on PATH — install it: scripts/install-oneharness.sh"
  command -v jq >/dev/null 2>&1 ||
    fail "this check needs \`jq\` to read the JSON report — install it (https://jqlang.org/download/) and re-run"
  command -v "$H_BIN" >/dev/null 2>&1 ||
    skip "\`$H_BIN\` (the $id CLI) not on PATH — install it to run this check"
  if [ "$H_DRIVABLE" -ne 1 ]; then
    skip "$id cannot be driven by the installed oneharness yet: $H_BLOCKED"
  fi
  [ -n "${!H_AUTH_ENV:-}" ] ||
    skip "\$$H_AUTH_ENV is not set — needed to authenticate $id (sync it: gh-secrets manifest sync)"
  [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] ||
    skip "\$CLAUDE_CODE_OAUTH_TOKEN is not set — needed for the fixed $E2E_JUDGE_PLATFORM judge"
}

# Drive one live case through the built CLI. Sets E2E_REPORT to the JSON report
# path for e2e_assert_pass to read (a global, not stdout — this function prints
# human progress, which a command substitution would otherwise swallow).
# Args: <harness-id> [case-file]   (case defaults to the harness-agnostic smoke)
e2e_run_smoke() {
  local id="$1"
  local root
  root="$(e2e_repo_root)" || exit 1
  local case_file="${2:-$root/tests/fixtures/live/cases/smoke.yaml}"
  local bin
  bin="$(e2e_skilltest_bin)"
  local out
  out="$(mktemp)" || fail "could not create a temporary report file; check that \$TMPDIR (or /tmp) is writable"
  # Harness-specific env (e.g. GOOSE_PROVIDER=openai) for this invocation only.
  local kv
  for kv in ${H_EXTRA_ENV[@]+"${H_EXTRA_ENV[@]}"}; do export "${kv?}"; done
  # llmlint: ignore[tool_output_is_signal] Written before a paid model run of up to 150 seconds, so the log of a job that hangs or is cancelled inside it says which harness and models it was calling; the success line only prints afterwards.
  note "» running smoke on $id (model=$H_MODEL, judge=$E2E_JUDGE_PLATFORM/$E2E_JUDGE_MODEL)"
  local code=0
  "$bin" run "$case_file" \
    --oneharness-bin oneharness \
    --platform "$H_PLATFORM" --model "$H_MODEL" \
    --judge-harness "$E2E_JUDGE_PLATFORM" --judge-model "$E2E_JUDGE_MODEL" \
    --timeout 150 --format json >"$out" 2>"$out.err" || code=$?
  # exit 0 == pass, exit 1 == ran but an eval failed: both are assertion
  # outcomes the caller judges from the report. Any other code is a real error.
  if [ "$code" -ne 0 ] && [ "$code" -ne 1 ]; then
    note "  stderr:"
    sed 's/^/    /' "$out.err" >&2 || true
    fail "skilltest run errored (exit $code) for $id — its stderr is above: fix the cause it names (exit 3 is the provider: credentials, quota or the $id CLI), then rerun"
  fi
  # shellcheck disable=SC2034  # consumed by e2e-harness.sh after this returns
  E2E_REPORT="$out"
}

# Assert a report shows an overall pass and the reply actually contained "pong".
# Args: <report-json-path>
e2e_assert_pass() {
  local report="$1"
  jq -e '.passed == true' "$report" >/dev/null 2>&1 ||
    {
      note "  report:"
      jq '{passed, evals:[.runs[0].evals[]?|{passed,reason}]}' "$report" 2>/dev/null | sed 's/^/    /' ||
        note "    (could not render $report; read it directly)"
      fail "the live run did not pass; a failing eval's reason is above — fix what it names (the skill, the case or the harness), then rerun"
    }
  jq -e '[.runs[0].transcript.messages[]?|select(.role=="assistant")|.content]|join(" ")|ascii_downcase|contains("pong")' "$report" >/dev/null 2>&1 ||
    fail "the assistant reply never contained \"pong\", so the harness did not apply the skill; read the transcript in $report and check how oneharness delivers skills to this harness, then rerun"
  # llmlint: ignore[tool_output_is_signal] One line per paid phase: when a later phase fails, the job log still says which earlier phase passed and what it proved, which the final summary alone cannot.
  note "  ok: live run passed and the reply contained \"pong\""
}

# The mock/spy phase: intercept (or observe) the marked tool call the
# toolrunner skill makes, through the REAL harness's own hook protocol —
# skilltest's live drift alarm for the mock seam (oneharness v0.3.7+). Which
# case runs follows H_MOCK: rewrite-capable harnesses get the stub (the canned
# output must reach the model), deny-only ones get the deny, and a "none"
# harness skips the phase with the precise upstream reason (copilot's hooks
# never fire headlessly — probe-refuted upstream). ONEHARNESS_MODE=bypass lets
# the harness execute the tool call, exactly as a user configures approval.
# Args: <harness-id>
e2e_mock_phase() {
  local id="$1"
  local root
  root="$(e2e_repo_root)" || exit 1
  local case_file action
  case "$H_MOCK" in
    rewrite)
      case_file="$root/tests/fixtures/live/cases/mock_stub.yaml"
      action="stub"
      ;;
    deny)
      case_file="$root/tests/fixtures/live/cases/mock_deny.yaml"
      action="deny"
      ;;
    none)
      # llmlint: ignore[tool_output_is_signal] A phase that did not run must say so: without this line the final success line reads as if the mock seam had been checked on this harness.
      note "» mock phase skipped for $id: ${H_MOCK_BLOCKED:-no per-run mock delivery} (see docs/e2e.md)"
      return 0
      ;;
    *) fail "unknown H_MOCK '$H_MOCK' for $id — set it to rewrite, deny or none in e2e_harness_config (scripts/e2e-lib.sh)" ;;
  esac
  local bin
  bin="$(e2e_skilltest_bin)"
  local out
  out="$(mktemp)" || fail "could not create a temporary report file; check that \$TMPDIR (or /tmp) is writable"
  local kv
  for kv in ${H_EXTRA_ENV[@]+"${H_EXTRA_ENV[@]}"}; do export "${kv?}"; done
  # llmlint: ignore[tool_output_is_signal] Written before a paid model run of up to 150 seconds, so the log of a job that hangs or is cancelled inside it says which harness and models it was calling; the success line only prints afterwards.
  note "» running mock phase on $id ($action via the real hook; model=$H_MODEL)"
  local code=0
  ONEHARNESS_MODE=bypass "$bin" run "$case_file" \
    --oneharness-bin oneharness \
    --platform "$H_PLATFORM" --model "$H_MODEL" \
    --judge-harness "$E2E_JUDGE_PLATFORM" --judge-model "$E2E_JUDGE_MODEL" \
    --timeout 150 --format json >"$out" 2>"$out.err" || code=$?
  if [ "$code" -ne 0 ] && [ "$code" -ne 1 ]; then
    note "  stderr:"
    sed 's/^/    /' "$out.err" >&2 || true
    fail "skilltest mock run errored (exit $code) for $id — its stderr is above: fix the cause it names (exit 3 is the provider: credentials, quota or the $id CLI), then rerun"
  fi
  e2e_assert_mock "$out" "$action" "$id"
}

# Assert the interception really happened and the mock report passed: a record
# whose action matches, resolved to its mock's name, with the ORIGINAL command
# preserved. For a stub, the reply text must carry the canned output and not
# the live one, checked here because the judge cannot see tool output
# (docs/e2e.md).
# Args: <report-json-path> <expected-action> <harness-id>
e2e_assert_mock() {
  [ "$#" -eq 3 ] || fail "e2e_assert_mock takes <report-json-path> <expected-action> <harness-id>, got $# argument(s); fix the caller"
  local report="$1" action="$2" id="$3"
  jq -e --arg a "$action" '[.runs[0].mock_calls[]?|select(.action==$a)]|length >= 1' "$report" >/dev/null 2>&1 ||
    {
      note "  records:"
      jq '.runs[0].mock_calls' "$report" 2>/dev/null | sed 's/^/    /' ||
        note "    (could not render $report; read it directly)"
      fail "no \"$action\" record — the hook never intercepted the marked call; check that oneharness installed its mock hook for $id and that the $id CLI honours hooks"
    }
  jq -e --arg a "$action" '[.runs[0].mock_calls[]?|select(.action==$a)][0].input|tostring|contains("MARKER")' "$report" >/dev/null 2>&1 ||
    fail "the intercepted record lost the original input; inspect .runs[0].mock_calls in $report and the oneharness mock spy log"
  if [ "$action" = "stub" ]; then
    local reply
    reply="$(jq -er '[.runs[0].transcript.messages[]?|select(.role=="assistant")|.content]|if all(type=="string") then join(" ") else error("an assistant message has non-text content") end' "$report")" ||
      fail "could not read the assistant reply from $report (see jq's error above); rerun the phase and inspect that report"
    case "$reply" in
      *MARKER-LIVE*) fail "the reply reports the live output MARKER-LIVE, so the stub's output did not replace it; reply: $reply — check the transcript events for the command that ran, then rerun the phase" ;;
    esac
    case "$reply" in
      *CANNED-BY-SKILLTEST*) ;;
      *) fail "the reply never reports the stub's output CANNED-BY-SKILLTEST, so it never reached the model; reply: $reply — check the transcript events for the tool's output, then rerun the phase" ;;
    esac
  fi
  if ! jq -e '.passed == true' "$report" >/dev/null 2>&1; then
    local evals
    note "  report:"
    if evals="$(jq '{passed, evals:[.runs[0].evals[]?|{label,passed,reason}]}' "$report" 2>&1)"; then
      printf '%s\n' "$evals" | sed 's/^/    /'
    else
      note "    (could not render the evals: $evals; inspect $report)"
    fi
    fail "the live mock run did not pass; the failing eval's reason is above — fix what it names, then rerun the phase"
  fi
  # llmlint: ignore[tool_output_is_signal] One line per paid phase: when a later phase fails, the job log still says which earlier phase passed and what it proved, which the final summary alone cannot.
  note "  ok: mock phase passed ($action intercepted the marked call)"
}
