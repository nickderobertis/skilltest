#!/usr/bin/env bash
# Test of scripts/session-setup.sh, the SessionStart hook, run as a subprocess
# with `uv` and `llmlint` doubled on PATH and HOME in a scratch directory: a
# session without `just` asks uv for the pinned rust-just floor, persists PATH
# into CLAUDE_ENV_FILE and hands off to the real `just setup-llmlint`; a session
# that already has `just` installs nothing, and one with ~/.local/bin already on
# PATH persists nothing; under CI it does nothing at all; and — a hook must
# never fail a session — it exits 0 naming the cause when uv is absent, when the
# just install or the llmlint recipe fails, or when the env file cannot be written.
#
# Quiet on success, one line. On failure it names the case and what the hook did.
set -euo pipefail

scripts="$(cd "$(dirname "$0")" && pwd)" || {
  echo "session-setup-test: cannot locate scripts/ from $0; run it from a complete checkout" >&2
  exit 1
}
script="$scripts/session-setup.sh"
# The floor the hook installs is CI's pin, so the two cannot drift apart.
just_pin="$(sed -n 's/^just=//p' "$scripts/../.github/ci-tool-versions")" || just_pin=""
[ -n "$just_pin" ] || {
  echo "session-setup-test: .github/ci-tool-versions names no just= pin; restore it" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "session-setup-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "session-setup-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "session-setup-test: $1 — fix scripts/session-setup.sh (or this test, if the rule changed on purpose)" >&2
  exit 1
}

setup_failed() {
  echo "session-setup-test: could not build the test fixture ($1) under $work; check that it is writable and has free space" >&2
  exit 1
}

# The real just runs the recipe the hook hands off to; the uv double "installs" it.
host_just="$(command -v just)" || {
  echo "session-setup-test: just is not on PATH; install it (docs/development.md) and rerun" >&2
  exit 1
}

# The doubles: uv records its argv and, asked for rust-just, links the host's
# just into ~/.local/bin (or fails when UV_FAIL_JUST is set); just and llmlint
# answer what the hooks ask.
mkdir -p "$work/bin" "$work/with-just" "$work/bare" "$work/home" || setup_failed "the doubles and home directories"
cat >"$work/bin/uv" <<'DOUBLE' || setup_failed "the uv double"
#!/usr/bin/env bash
# An install that cannot be logged or linked fails, as a real one would.
set -euo pipefail
printf '%s\n' "$*" >>"$UV_LOG" || {
  echo "uv double: could not append to $UV_LOG" >&2
  exit 1
}
case "$*" in
  *rust-just*)
    [ -z "${UV_FAIL_JUST:-}" ] || exit 1
    { mkdir -p "$HOME/.local/bin" && ln -sf "$HOST_JUST" "$HOME/.local/bin/just"; } || {
      echo "uv double: could not link just into $HOME/.local/bin" >&2
      exit 1
    }
    ;;
esac
DOUBLE
cat >"$work/bin/llmlint" <<'DOUBLE' || setup_failed "the llmlint double"
#!/usr/bin/env bash
case "$1" in
  --version) echo "llmlint 9.9.9" ;;
  doctor) echo "doctor: ok" ;;
esac
DOUBLE
printf '#!/usr/bin/env bash\necho "just 9.9.9"\n' >"$work/with-just/just" || setup_failed "the just double"
chmod +x "$work/bin/uv" "$work/bin/llmlint" "$work/with-just/just" || setup_failed "the doubles"
ln -s "$work/bin/llmlint" "$work/bare/llmlint" || setup_failed "the PATH without uv"
# Only bash and the coreutils the hooks call: the host's own just, uv and cargo
# must not leak in, so the PATH is built from a directory holding just those.
mkdir -p "$work/tools" || setup_failed "the host tools directory"
for tool in bash sh env dirname cat mkdir ln; do
  ln -s "$(command -v "$tool")" "$work/tools/$tool" || setup_failed "the $tool link"
done

# $1 = the PATH directories before the host tools; the rest is extra environment.
run_hook() {
  local path="$1"
  shift
  env -i HOME="$work/home" PATH="$path:$work/tools" UV_LOG="$work/uv.log" HOST_JUST="$host_just" "$@" bash "$script" 2>&1
}

# A session without just: uv installs it, PATH is persisted once, llmlint follows.
env_file="$work/session.env"
: >"$env_file" || setup_failed "the session env file"
: >"$work/uv.log" || setup_failed "the uv log"
out="$(run_hook "$work/bin" CLAUDE_ENV_FILE="$env_file")" || fail "a session run exited non-zero: $out"
grep -qx "tool install --upgrade rust-just>=$just_pin" "$work/uv.log" ||
  fail "uv was not asked to install rust-just at the .github/ci-tool-versions pin ($just_pin); it got: $(cat "$work/uv.log")"
grep -q "^export PATH=.*$work/home/.local/bin" "$env_file" ||
  fail "the session env file does not put ~/.local/bin on PATH: $(cat "$env_file")"
grep -qx 'tool install --upgrade llmlint-cli>=0.3.23' "$work/uv.log" ||
  fail "the hook did not hand off to \`just setup-llmlint\`; uv got: $(cat "$work/uv.log"); the hook said: $out"
case "$out" in *"cargo not on PATH"*) ;; *) fail "a missing cargo was not named: $out" ;; esac

# ~/.local/bin already on the session's PATH (just is there from the run above):
# nothing is installed and nothing is appended to the env file.
: >"$env_file" || setup_failed "the session env file"
: >"$work/uv.log" || setup_failed "the uv log"
out="$(run_hook "$work/home/.local/bin:$work/bin" CLAUDE_ENV_FILE="$env_file")" || fail "a run with ~/.local/bin on PATH exited non-zero: $out"
[ ! -s "$env_file" ] || fail "PATH was persisted although ~/.local/bin was already on it: $(cat "$env_file")"
if grep -q 'rust-just' "$work/uv.log"; then fail "just was reinstalled although ~/.local/bin held it: $(cat "$work/uv.log")"; fi

# An env file that cannot be written: the hook says so, still sets up llmlint, exits 0.
mkdir -p "$work/env-is-a-directory" || setup_failed "the unwritable env file"
: >"$work/uv.log" || setup_failed "the uv log"
out="$(run_hook "$work/bin" CLAUDE_ENV_FILE="$work/env-is-a-directory")" || fail "an unwritable env file failed the session: $out"
case "$out" in *"could not write $work/env-is-a-directory (continuing)"*) ;; *) fail "an unwritable env file was not named: $out" ;; esac
case "$out" in *"prepended"*) fail "the hook claimed it persisted PATH into an env file it could not write: $out" ;; esac
grep -qx 'tool install --upgrade llmlint-cli>=0.3.23' "$work/uv.log" ||
  fail "llmlint setup did not run after the env file could not be written; uv got: $(cat "$work/uv.log")"

# A failing just install: the hook says so, still checks the prerequisites,
# names the recipe to run later, and exits 0.
rm -f "$work/home/.local/bin/just" || setup_failed "removing the installed just"
out="$(run_hook "$work/bin" UV_FAIL_JUST=1)" || fail "a failed just install failed the session: $out"
case "$out" in *"rust-just install failed (continuing)"*) ;; *) fail "a failed just install was not reported: $out" ;; esac
case "$out" in *"cargo not on PATH"*) ;; *) fail "the prerequisites were not checked after a failed just install: $out" ;; esac
case "$out" in *"run \`just setup-llmlint\` once just is installed"*) ;; *) fail "a session left without just was not told how to set up llmlint: $out" ;; esac

# just already present: nothing is installed for it.
: >"$work/uv.log" || setup_failed "the uv log"
out="$(run_hook "$work/with-just:$work/bin")" || fail "a run with just present exited non-zero: $out"
case "$out" in *"just present (just 9.9.9)"*) ;; *) fail "a present just was not reported: $out" ;; esac
if grep -q 'rust-just' "$work/uv.log"; then fail "just was reinstalled although present: $(cat "$work/uv.log")"; fi

# A failing `just setup-llmlint`: the hook says so and still exits 0.
mkdir -p "$work/failing-just" || setup_failed "the failing just double"
printf '#!/usr/bin/env bash\ncase "$*" in *setup-llmlint*) exit 1 ;; *) echo "just 9.9.9" ;; esac\n' >"$work/failing-just/just" || setup_failed "the failing just double"
chmod +x "$work/failing-just/just" || setup_failed "the failing just double"
out="$(run_hook "$work/failing-just:$work/bin")" || fail "a failing llmlint recipe failed the session: $out"
case "$out" in *"just setup-llmlint reported an issue (continuing)"*) ;; *) fail "a failing llmlint recipe was not reported: $out" ;; esac

# Under CI the hook provisions nothing, llmlint included.
: >"$work/uv.log" || setup_failed "the uv log"
out="$(run_hook "$work/bin" CI=true)" || fail "a CI run exited non-zero: $out"
case "$out" in *"CI detected; skipping"*) ;; *) fail "a CI run did not say it skipped: $out" ;; esac
[ ! -s "$work/uv.log" ] || fail "a CI run installed something: $(cat "$work/uv.log")"

# No uv: the hook names it and still exits 0.
out="$(run_hook "$work/bare")" || fail "a run without uv failed the session: $out"
case "$out" in *"uv not found; cannot install just"*) ;; *) fail "a run without uv did not name uv: $out" ;; esac

echo "session-setup-test: installs the pinned just, persists PATH once, hands off to just setup-llmlint, skips under CI, and survives a missing uv, a failed just install, a failing llmlint recipe and an unwritable env file"
