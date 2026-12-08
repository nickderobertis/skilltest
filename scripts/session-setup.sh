#!/usr/bin/env bash
# Idempotent, non-blocking session provisioner, wired into Claude Code's
# SessionStart hook (.claude/settings.json), so a fresh web/cloud session can run
# the `just` command surface with no manual step.
#
#   1. Ensures `just`: a cloud image may ship the language toolchains but not
#      `just`. `rust-just` packages the prebuilt binary on PyPI, so `uv tool
#      install` needs no Rust build and no github.com reachability.
#   2. Names any other missing prerequisite instead of installing it — a startup
#      hook cannot install a toolchain reliably.
#   3. Hands off to `just setup-llmlint`, the recipe a contributor and CI run
#      on its own. Without `just` it is skipped: every llmlint entry point is a
#      `just` recipe.
#
# CI provisions its own toolchain, so this exits at once there. Every step
# tolerates failure and the script always exits 0: a flaky install must never
# abort session startup.
# llmlint: ignore-file[robust_shell, tool_output_is_signal, boundary_inputs_validated] deliberate for a session-startup installer (see header): `set -e` is omitted so a flaky install cannot abort the hook — the script owns its exit codes and always exits 0; each step logs one line so a session transcript shows what was provisioned, and a failure logs and continues rather than blocking startup; and `just` is installed from PyPI (`uv tool install rust-just`), whose wheels ship with Trusted Publishing and PEP 740 attestations, so no unvalidated external input is executed.
set -uo pipefail

# The `just` floor: the release .github/ci-tool-versions pins for CI
# (session-setup-test.sh fails while the two differ).
readonly JUST_MIN="1.59.0"
readonly BIN_DIR="$HOME/.local/bin"
# The PATH the session started with: BIN_DIR is prepended below for this
# script's own lookups, so whether the session needs it is judged against this.
readonly SESSION_PATH="$PATH"

log() { printf 'session-setup: %s\n' "$*" >&2; }

if [ -n "${CI:-}" ]; then
  log "CI detected; skipping (the workflow provisions the toolchain)"
  exit 0
fi

export PATH="${BIN_DIR}:${PATH}"

ensure_just() {
  if command -v just >/dev/null 2>&1; then
    log "just present ($(just --version 2>/dev/null || echo unknown))"
    return 0
  fi
  if ! command -v uv >/dev/null 2>&1; then
    log "uv not found; cannot install just (install uv: https://docs.astral.sh/uv/)"
    return 0
  fi
  log "installing rust-just >= $JUST_MIN via uv tool"
  uv tool install --upgrade "rust-just>=$JUST_MIN" >&2 ||
    log "rust-just install failed (continuing)"
}

# The tools `just bootstrap` drives, one per stack.
verify_prereqs() {
  local tool
  for tool in uv cargo bun; do
    command -v "$tool" >/dev/null 2>&1 ||
      log "$tool not on PATH; install it before running \`just bootstrap\` (docs/development.md)"
  done
}

# Persist PATH so a freshly installed `just` resolves in every later Bash call;
# written only when BIN_DIR was not already on the session's PATH.
persist_session_env() {
  [ -n "${CLAUDE_ENV_FILE:-}" ] || {
    log "no CLAUDE_ENV_FILE (not a session); skipping env"
    return 0
  }
  case ":${SESSION_PATH}:" in
    *":${BIN_DIR}:"*) ;;
    *)
      if printf 'export PATH=%q\n' "${BIN_DIR}:${SESSION_PATH}" >>"$CLAUDE_ENV_FILE"; then
        log "prepended ${BIN_DIR} to PATH for the session"
      else
        log "could not write $CLAUDE_ENV_FILE (continuing)"
      fi
      ;;
  esac
}

ensure_just
verify_prereqs
persist_session_env

if command -v just >/dev/null 2>&1; then
  just --justfile "$(dirname "$0")/../justfile" setup-llmlint >&2 ||
    log "just setup-llmlint reported an issue (continuing)"
else
  log "just unavailable; skipping llmlint (run \`just setup-llmlint\` once just is installed)"
fi

exit 0
