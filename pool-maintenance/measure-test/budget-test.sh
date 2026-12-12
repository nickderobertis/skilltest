#!/usr/bin/env bash
# Test of the `pool-maintenance` project's `budgets-host` target, run the way nx
# runs it — its own command, `onebudgetspec check` over budgets.yaml, which runs
# measure.sh, which runs the justfile's `pool-maintenance` recipe and the pinned
# pruner — against a small fixture instead of this workspace, so nothing here
# builds the workspace or prunes this checkout's target dir.
#
# The fixture is a one-crate cargo workspace carrying the committed justfile,
# `.cargo/config.toml`, rust-toolchain.toml, measure.sh and budgets.yaml. Six cases: the real pruner
# passes the budget and reports builds removed; over a target dir restored from
# a cache older than the window, whose build the measurement's own build
# supersedes, it still passes and that restored build survives; a `touch` that
# cannot refresh those builds, a failing pruner, a pruner that removes nothing,
# and a build directory measure.sh cannot list each fail the check with
# measure.sh's own message.
#
# Quiet on success, one line. On failure it names the case and what happened.
# Needs cargo, jq, just, bun (`just bootstrap`) and the pinned pruner.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)" || {
  echo "budget-test: cannot locate the repository root above $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "budget-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "budget-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "budget-test: $1 — fix pool-maintenance/measure.sh, budgets.yaml, project.json or the justfile's pool-maintenance recipe (or this test, if the rule changed on purpose)" >&2
  exit 1
}

for tool in cargo jq just bun cargo-prune-superseded; do
  command -v "$tool" >/dev/null || fail "needs \`$tool\` on PATH; run \`just bootstrap\`"
done

# The target's command exactly as nx resolves it from project.json.
command_line="$(cd "$root" && bunx nx show project pool-maintenance --json)" ||
  fail "nx cannot show the pool-maintenance project"
command_line="$(jq -r '.targets["budgets-host"].options.command // empty' <<<"$command_line")" ||
  fail "cannot read the budgets-host command from nx's project JSON"
[ -n "$command_line" ] || fail "the pool-maintenance project has no budgets-host command"

# The fixture: the committed files the command path reads, over a one-crate
# workspace.
repo="$work/repo"
mkdir -p "$repo/pool-maintenance" "$repo/.cargo" "$repo/src" || fail "cannot create the fixture under $work"
cp "$root/justfile" "$root/package.json" "$repo/" || fail "cannot copy the justfile and package.json into $repo"
# The toolchain pin comes too: without it cargo builds the fixture with rustup's
# default toolchain, whose target layout the pinned pruner may not read.
cp "$root/.cargo/config.toml" "$repo/.cargo/" || fail "cannot copy .cargo/config.toml into $repo"
cp "$root/rust-toolchain.toml" "$repo/" || fail "cannot copy rust-toolchain.toml into $repo"
cp "$root/pool-maintenance/measure.sh" "$root/pool-maintenance/budgets.yaml" "$repo/pool-maintenance/" ||
  fail "cannot copy measure.sh and budgets.yaml into $repo/pool-maintenance"
ln -s "$root/node_modules" "$repo/node_modules" || fail "cannot link node_modules into the fixture $repo"
cat >"$repo/Cargo.toml" <<'EOF' || fail "cannot write the fixture's Cargo.toml"
[package]
name = "pool-fixture"
version = "0.0.0"
edition = "2021"
publish = false

[features]
extra = []

[workspace]
EOF
cat >"$repo/src/lib.rs" <<'EOF' || fail "cannot write the fixture's src/lib.rs"
pub fn one() -> u8 {
    1
}

#[test]
fn one_is_one() {
    assert_eq!(one(), 1);
}
EOF
(cd "$repo" && cargo generate-lockfile --offline --quiet) || fail "cannot generate the fixture's Cargo.lock"

# check [stub dir]: runs the target's command in the fixture, with the stub dir
# (if any) ahead of PATH; sets $out (stdout and stderr) and $code.
check() {
  local path="$PATH"
  [ -z "${1:-}" ] || path="$1:$PATH"
  code=0
  (cd "$repo" && env -u CARGO_TARGET_DIR -u CARGO_BUILD_TARGET_DIR -u ONEBUDGETSPEC_RESULT \
    PATH="$path" bash -c "$command_line") >"$work/out" 2>&1 || code=$?
  out="$(cat "$work/out")" || fail "cannot read the captured output in $work/out"
}
# stub_pruner <dir> <script body>: a cargo-prune-superseded shadowing the real one.
stub_pruner() {
  mkdir -p "$1" || fail "cannot create the stub directory $1"
  printf '#!/bin/sh\n%s\n' "$2" >"$1/cargo-prune-superseded" || fail "cannot write the pruner stub into $1"
  chmod +x "$1/cargo-prune-superseded" || fail "cannot make the pruner stub in $1 executable"
}

# The real pruner: the budget passes, and its detail counts the builds the timed
# pass removed apart from the untimed backlog pass.
check
[ "$code" -eq 0 ] || fail "the budget over the fixture: expected exit 0, got exit $code: $out"
[[ "$out" == *"budget skilltest-pool-maintenance-seconds: actual "*" seconds, budget 20 seconds"*"— within"* ]] ||
  fail "the budget over the fixture: expected its within-budget line, got: $out"
removed="$(sed -n 's/.*builds removed: \([0-9][0-9]*\).*/\1/p' <<<"$out")" ||
  fail "cannot read the builds removed from the report: $out"
[ -n "$removed" ] && [ "$removed" -gt 0 ] || fail "the timed pass's detail reports no builds removed: $out"
[[ "$out" == *"untimed backlog pass seconds (not in the figure): "* ]] ||
  fail "the detail does not report the untimed backlog pass apart from the figure: $out"

# A target dir restored from a cache older than the window (a CI cache keeps its
# entries' original mtimes) holds a build of the crate that the measurement's own
# build supersedes: here the crate under a feature the ordinary build leaves off,
# as a restored dependency built for another feature set would be. That build is
# not the measured backlog, so the budget still passes and the build survives.
rm -rf "$repo/target" || fail "cannot clear the fixture's target dir $repo/target"
(cd "$repo" && env -u CARGO_TARGET_DIR -u CARGO_BUILD_TARGET_DIR cargo test --no-run --locked --quiet --features extra) \
  >"$work/out" 2>&1 || fail "cannot build the fixture under its extra feature: $(cat "$work/out")"
find "$repo/target" -exec touch -h -t 202001010000 {} + || fail "cannot backdate the restored target dir $repo/target"
# The declared pass a pool slot already ran over it leaves each unit one build;
# measure.sh's own backlog pass is then a no-op, so every entry listed below is
# one the measurement must leave alone.
(cd "$repo" && just pool-maintenance) >"$work/out" 2>&1 ||
  fail "the declared pass over the restored target dir failed (run \`just pool-maintenance\` in $repo to reproduce): $(cat "$work/out")"
restored="$(cd "$repo" && find target/debug/.fingerprint target/debug/deps -mindepth 1 -maxdepth 1 \
  \( -name 'pool-fixture-*' -o -name 'pool_fixture-*' -o -name 'libpool_fixture-*' \) | LC_ALL=C sort)" ||
  fail "cannot list the fixture's restored build"
[ -n "$restored" ] || fail "the extra-feature build left no entries under $repo/target/debug"
check
[ "$code" -eq 0 ] || fail "a restored build the measurement supersedes: expected exit 0, got exit $code: $out"
[[ "$out" == *"budget skilltest-pool-maintenance-seconds: actual "*"— within"* ]] ||
  fail "a restored build the measurement supersedes: expected its within-budget line, got: $out"
while IFS= read -r entry; do
  [ -e "$repo/$entry" ] || fail "the measurement pruned the restored build's $entry, which it did not create"
done <<<"$restored"

# Builds already there whose dates measure.sh cannot refresh stop it before it
# builds or times anything, rather than leaving them to be pruned as backlog: a
# `touch` that refuses the refresh (`-h` without `-t`) but still backdates.
# The real touch reaches the stub through the environment, never spliced into
# its code, so any path to it works.
BUDGET_TEST_REAL_TOUCH="$(command -v touch)" || fail "cannot find touch on PATH"
export BUDGET_TEST_REAL_TOUCH
mkdir -p "$work/stuck" || fail "cannot create the stub directory $work/stuck"
cat >"$work/stuck/touch" <<'EOF' || fail "cannot write the touch stub into $work/stuck"
#!/bin/sh
case " $* " in *" -t "*) exec "$BUDGET_TEST_REAL_TOUCH" "$@" ;; esac
echo "stub touch: refused" >&2
exit 1
EOF
chmod +x "$work/stuck/touch" || fail "cannot make the touch stub in $work/stuck executable"
check "$work/stuck"
[ "$code" -ne 0 ] && [[ "$out" == *"measure.sh: cannot refresh the dates of the builds already under target/"* ]] ||
  fail "a refresh touch cannot make: expected a non-zero exit naming the refresh, got exit $code: $out"

# A failing pruner fails the backlog pass, and the check with it.
stub_pruner "$work/failing" 'echo "stub pruner failed" >&2; exit 3'
check "$work/failing"
[ "$code" -ne 0 ] && [[ "$out" == *"measure.sh: the untimed backlog pass failed"* ]] ||
  fail "a failing pruner: expected a non-zero exit naming the backlog pass, got exit $code: $out"

# A pruner that removes nothing measured no superseded builds, so it is refused.
stub_pruner "$work/idle" 'exit 0'
check "$work/idle"
[ "$code" -ne 0 ] && [[ "$out" == *"measure.sh: the timed pass removed nothing"* ]] ||
  fail "a pruner removing nothing: expected a non-zero exit naming the timed pass, got exit $code: $out"

# A build directory measure.sh cannot list stops it before it compares anything,
# rather than reading as an empty one. Release is a profile no case builds.
unreadable="$repo/target/release/incremental"
mkdir -p "$unreadable" || fail "cannot create $unreadable"
chmod 000 "$unreadable" || fail "cannot make $unreadable unreadable"
if ls "$unreadable" >/dev/null 2>&1; then
  fail "$unreadable stays readable after chmod 000 (running as root?); run this test as an unprivileged user"
fi
check "$work/idle"
chmod 755 "$unreadable" || fail "cannot restore the permissions of $unreadable"
rmdir "$unreadable" || fail "cannot remove $unreadable"
[ "$code" -ne 0 ] && [[ "$out" == *"measure.sh: cannot list target/release/incremental"* ]] ||
  fail "an unreadable build directory: expected a non-zero exit naming it, got exit $code: $out"

echo "budget-test: ok"
