#!/usr/bin/env bash
# Test of the `pool-maintenance` project's `budgets-host` target, run the way nx
# runs it — its own command, `onebudgetspec check` over budgets.yaml, which runs
# measure.sh, which runs the justfile's `pool-maintenance` recipe and the pinned
# pruner — against a small fixture instead of this workspace, so nothing here
# builds the workspace or prunes this checkout's target dir.
#
# The fixture is a one-crate cargo workspace carrying the committed justfile,
# `.cargo/config.toml`, rust-toolchain.toml, measure.sh and budgets.yaml. Six cases: the real pruner
# passes the budget and reports builds removed; a days-old target dir (a restored
# CI cache) holding another build of a unit the gate rebuilds (a library's, and a
# test binary's that lives only in `deps/`) neither fails it nor loses that
# build; a concurrent build writing to
# the checkout's target/ during the measurement neither fails it nor loses a
# build to it; a failing pruner, a pruner that removes nothing, and a build
# directory measure.sh cannot read each fail the check with measure.sh's own
# message.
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
mkdir -p "$repo/pool-maintenance" "$repo/.cargo" "$repo/src" "$repo/tests" || fail "cannot create the fixture under $work"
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
# An integration test: its binary is `deps/journey-<hash>`, a build the pruner
# dates by its `deps/` entries alone (its fingerprint is the package's).
cat >"$repo/tests/journey.rs" <<'EOF' || fail "cannot write the fixture's tests/journey.rs"
#[test]
fn journey() {
    assert_eq!(pool_fixture::one(), 1);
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

# A days-old cache: the checkout's target/ holds an old check-only (`.rmeta`)
# build of the fixture's own crate and an old build of its integration test
# binary, which lives only in `deps/`, as a restored CI cache does. It is dated
# 2020: past the 2-day window, yet newer than the 2000 measure.sh backdates its
# alternative build to (`touch -t` is the same on GNU and BSD userlands).
# The measurement's builds make a newer build of that unit, but the build it
# inherited from the cache is no superseded ordinary build of this run: the
# check passes and the checkout keeps it.
aged="$repo/target/debug"
mkdir -p "$aged/.fingerprint/pool-fixture-3333333333333333" "$aged/deps" ||
  fail "cannot create the aged check-only build under $aged"
: >"$aged/.fingerprint/pool-fixture-3333333333333333/lib-pool_fixture" ||
  fail "cannot write the aged check-only build's fingerprint under $aged"
: >"$aged/deps/libpool_fixture-3333333333333333.rmeta" ||
  fail "cannot write the aged check-only build's .rmeta under $aged"
touch "$aged/deps/journey-4444444444444444" "$aged/deps/journey-4444444444444444.d" ||
  fail "cannot write the aged test binary's build under $aged"
find "$aged" -exec touch -h -t 202001010000 {} + || fail "cannot age $aged"
check
[ "$code" -eq 0 ] || fail "a days-old target dir: expected exit 0, got exit $code: $out"
[ -f "$aged/deps/libpool_fixture-3333333333333333.rmeta" ] && [ -f "$aged/deps/journey-4444444444444444" ] ||
  fail "a days-old target dir: the measurement pruned the checkout's own build"
rm -rf "$repo/target" || fail "cannot remove the days-old case's $repo/target"

# A concurrent build: the checkout's target/ holds an old build of a unit, and a
# cargo build running beside the measurement (as the gate runs it) writes a newer
# build of that unit there once the measurement starts building. The measurement
# owns its own target dir, so that write neither shows up as a build the timed
# pass removed nor costs the checkout its old build.
concurrent="$repo/target/debug"
mkdir -p "$concurrent/.fingerprint/concurrent-unit-1111111111111111" "$concurrent/deps" ||
  fail "cannot create the concurrent unit's old build under $concurrent"
: >"$concurrent/deps/libconcurrent_unit-1111111111111111.rlib" ||
  fail "cannot write the concurrent unit's old build under $concurrent"
find "$concurrent/.fingerprint/concurrent-unit-1111111111111111" "$concurrent/deps/libconcurrent_unit-1111111111111111.rlib" \
  -exec touch -h -t 200001010000 {} + || fail "cannot backdate the concurrent unit's old build"
real_cargo="$(command -v cargo)" || fail "cannot find cargo on PATH"
mkdir -p "$work/concurrent" || fail "cannot create $work/concurrent"
cat >"$work/concurrent/cargo" <<EOF || fail "cannot write the concurrent-build cargo wrapper"
#!/bin/sh
case " \$* " in
*" test "*)
  mkdir -p "$concurrent/.fingerprint/concurrent-unit-2222222222222222" &&
    : >"$concurrent/deps/libconcurrent_unit-2222222222222222.rlib" || exit 1
  ;;
esac
exec "$real_cargo" "\$@"
EOF
chmod +x "$work/concurrent/cargo" || fail "cannot make the concurrent-build cargo wrapper executable"
check "$work/concurrent"
[ "$code" -eq 0 ] || fail "a concurrent build into the checkout's target/: expected exit 0, got exit $code: $out"
[ -d "$concurrent/.fingerprint/concurrent-unit-2222222222222222" ] ||
  fail "a concurrent build into the checkout's target/: the wrapper never ran, so this case proved nothing: $out"
[ -d "$concurrent/.fingerprint/concurrent-unit-1111111111111111" ] &&
  [ -f "$concurrent/deps/libconcurrent_unit-1111111111111111.rlib" ] ||
  fail "a concurrent build into the checkout's target/: the measurement pruned the checkout's own build"
rm -rf "$repo/target" || fail "cannot remove the concurrent case's $repo/target"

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

# A build directory measure.sh cannot read stops it before it compares anything,
# rather than reading as an empty one.
unreadable="$repo/target/debug/incremental"
mkdir -p "$unreadable" || fail "cannot create $unreadable"
chmod 000 "$unreadable" || fail "cannot make $unreadable unreadable"
if ls "$unreadable" >/dev/null 2>&1; then
  fail "$unreadable stays readable after chmod 000 (running as root?); run this test as an unprivileged user"
fi
check "$work/idle"
chmod 755 "$unreadable" || fail "cannot restore the permissions of $unreadable"
rm -rf "$repo/target" || fail "cannot remove $repo/target"
[ "$code" -ne 0 ] && [[ "$out" == *"measure.sh: cannot copy target/debug"* ]] ||
  fail "an unreadable build directory: expected a non-zero exit naming it, got exit $code: $out"

echo "budget-test: ok"
