#!/usr/bin/env bash
# Test of scripts/setup-llmlint.sh, the session hook that installs llmlint, run
# as a subprocess with `uv` and `llmlint` doubled on PATH and HOME in a scratch
# directory: it asks uv for the pinned llmlint-cli floor, persists PATH into a
# session's CLAUDE_ENV_FILE, and — a hook must never fail a session — exits 0
# naming the missing tool when uv is absent.
#
# Quiet on success, one line. On failure it names the case and what the hook did.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/setup-llmlint.sh" || {
  echo "setup-llmlint-test: cannot locate scripts/setup-llmlint.sh beside $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "setup-llmlint-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "setup-llmlint-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "setup-llmlint-test: $1 — fix scripts/setup-llmlint.sh (or this test, if the rule changed on purpose)" >&2
  exit 1
}

setup_failed() {
  echo "setup-llmlint-test: could not build the test fixture ($1) under $work; check that it is writable and has free space" >&2
  exit 1
}

# The doubles: uv records its argv; llmlint answers --version and doctor.
mkdir -p "$work/bin" "$work/home" || setup_failed "the doubles and home directories"
cat >"$work/bin/uv" <<'DOUBLE' || setup_failed "the uv double"
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$UV_LOG"
DOUBLE
cat >"$work/bin/llmlint" <<'DOUBLE' || setup_failed "the llmlint double"
#!/usr/bin/env bash
case "$1" in
  --version) echo "llmlint 9.9.9" ;;
  doctor) echo "doctor: ok" ;;
esac
DOUBLE
chmod +x "$work/bin/uv" "$work/bin/llmlint" || setup_failed "the doubles"
tools="$(command -v bash)"
tools="${tools%/*}"

# A session: uv installs, PATH is persisted, llmlint reports ready.
env_file="$work/session.env"
: >"$env_file" || setup_failed "the session env file"
out="$(HOME="$work/home" PATH="$work/bin:$tools:/usr/bin:/bin" UV_LOG="$work/uv.log" CLAUDE_ENV_FILE="$env_file" \
  bash "$script" 2>&1)" || fail "a session run exited non-zero: $out"
grep -qx 'tool install --upgrade llmlint-cli>=0.3.23' "$work/uv.log" ||
  fail "uv was not asked to install the pinned llmlint-cli floor; it got: $(cat "$work/uv.log")"
grep -q "^export PATH=.*$work/home/.local/bin" "$env_file" ||
  fail "the session env file does not put ~/.local/bin on PATH: $(cat "$env_file")"
case "$out" in *"ready (llmlint: llmlint 9.9.9)"*) ;; *) fail "the hook did not report llmlint ready: $out" ;; esac

# No uv: the hook names the missing tool and still exits 0.
mkdir -p "$work/bare" || setup_failed "the PATH without uv"
ln -s "$work/bin/llmlint" "$work/bare/llmlint" || setup_failed "the PATH without uv"
out="$(HOME="$work/home" PATH="$work/bare:$tools:/usr/bin:/bin" bash "$script" 2>&1)" ||
  fail "a run without uv failed the session: $out"
case "$out" in *"uv not found; cannot install llmlint"*) ;; *) fail "a run without uv did not name uv: $out" ;; esac
case "$out" in *"no CLAUDE_ENV_FILE (not a session); skipping env"*) ;; *) fail "a run outside a session wrote env: $out" ;; esac

echo "setup-llmlint-test: installs the pinned llmlint, persists PATH for a session, and names a missing uv without failing it"
