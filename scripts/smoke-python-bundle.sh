#!/usr/bin/env bash
# Bundle smoke (Python): prove a published-shape `skilltest-sdk` wheel runs the
# CLI **bundled inside it**. Build the platform wheel and the plugin's own wheel,
# install both into a fresh venv, and run a case through the plugin with
# SKILLTEST_BIN unset and no `skilltest` on PATH — so a pass can only come from
# the bundle. Each package is built and installed as its own distribution: the
# uv workspace they share is a development-time resolution, never a publish one.
#
#   scripts/smoke-python-bundle.sh <rust-target> <cli-binary> <fake-provider>
#
# Quiet on success (one line); on failure the pytest output is the diagnosis.
set -euo pipefail

# Absolutize the binary args against the caller's cwd before we chdir, so the
# paths stay valid no matter the working directory the plugin runs from.
abspath() { case "$1" in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "$PWD" "$1" ;; esac }

target="${1:-}"
cli_arg="${2:-}"
provider_arg="${3:-}"
if [ -z "$target" ] || [ -z "$cli_arg" ] || [ -z "$provider_arg" ]; then
  echo "error: usage: smoke-python-bundle.sh <rust-target> <cli-binary> <fake-provider>" >&2
  echo "hint: against a local debug build, pass this host's target (one release-platforms.toml declares), target/debug/skilltest and target/debug/skilltest-fake-provider" >&2
  exit 2
fi
cli="$(abspath "$cli_arg")"
provider="$(abspath "$provider_arg")"

cd "$(dirname "$0")/.." || {
  echo "error: smoke-python-bundle.sh could not enter the repository root above $0; run it from a complete checkout" >&2
  exit 1
}
repo="$PWD"

if [ ! -f "$cli" ] || [ ! -f "$provider" ]; then
  echo "error: cli or provider not found: $cli / $provider" >&2
  echo "hint: build them first with \`just build\` — the CLI target enables the" >&2
  echo "      fake-provider feature, so it produces both binaries." >&2
  exit 2
fi
if command -v skilltest >/dev/null 2>&1; then
  echo "error: a 'skilltest' is on PATH — the smoke could not prove the bundle is used" >&2
  echo "hint: uninstall it, or re-run with a PATH that excludes $(command -v skilltest)." >&2
  exit 1
fi

work="$(mktemp -d)" || {
  echo "error: could not create a scratch directory; check that ${TMPDIR:-/tmp} is writable and has free space" >&2
  exit 1
}
cleanup() {
  rm -rf "$work" || echo "warning: could not remove $work; remove it by hand" >&2
}
trap cleanup EXIT

if [ -n "${4:-}" ]; then
  { mkdir -p "$work/dist" && cp "$4"/*.whl "$work/dist/"; } || {
    echo 'python bundle smoke: cannot copy staged wheel; check that staging produced a readable wheel and scratch space is writable' >&2
    exit 1
  }
else
  bash scripts/build-python-wheel.sh "$target" "$cli" "$work/dist" >/dev/null || {
    echo "error: wheel build failed; run scripts/build-python-wheel.sh $target $cli to reproduce" >&2
    exit 1
  }
fi
wheels=("$work"/dist/skilltest_sdk-*.whl)
wheel="${wheels[0]}"
if [ ! -f "$wheel" ]; then
  echo "error: no wheel produced for $target" >&2
  echo "hint: run \`scripts/build-python-wheel.sh $target $cli\` to see the build failure." >&2
  exit 1
fi

# The plugin's own wheel must carry the exact `skilltest-sdk==<version>` pin: the
# workspace source in plugins/pytest/pyproject.toml resolves the SDK for
# development only, and a wheel that shipped that instead of the pin would
# install with no SDK at all.
[ -d "$repo/plugins/pytest" ] || {
  echo "error: $repo/plugins/pytest is missing; run the smoke from a complete checkout" >&2
  exit 1
}
if ! build_output="$(cd "$repo/plugins/pytest" && uv build --wheel --out-dir "$work/dist" 2>&1)"; then
  echo "error: building the skilltest-pytest wheel failed" >&2
  echo "$build_output" >&2
  echo "hint: run \`uv build --wheel\` in plugins/pytest to reproduce it." >&2
  exit 1
fi
plugin_wheels=("$work"/dist/skilltest_pytest-*.whl)
plugin_wheel="${plugin_wheels[0]}"
if [ ! -f "$plugin_wheel" ]; then
  echo "error: no skilltest-pytest wheel produced" >&2
  echo "hint: run \`uv build --wheel\` in plugins/pytest to see the build failure." >&2
  exit 1
fi

uv venv --python "${SMOKE_PYTHON:-3.12}" "$work/venv" >/dev/null || {
  echo "python bundle smoke: cannot create consumer environment; install ${SMOKE_PYTHON:-3.12} with uv python install and check scratch permissions" >&2
  exit 1
}
uv pip install --python "$work/venv" "$wheel" pytest >/dev/null || {
  echo "python bundle smoke: could not install $wheel and pytest into the consumer environment; check that the package index is reachable (pytest comes from it), then re-run" >&2
  exit 1
}

if ! pin="$(
  "$work/venv/bin/python" - "$plugin_wheel" <<'PYEOF'
import re, sys, zipfile

with zipfile.ZipFile(sys.argv[1]) as zf:
    (name,) = [n for n in zf.namelist() if n.endswith(".dist-info/METADATA")]
    metadata = zf.read(name).decode()
pins = re.findall(r"(?m)^Requires-Dist: (skilltest-sdk==.+)$", metadata)
if not pins:
    sys.exit(1)
print(pins[0])
PYEOF
)"; then
  echo "error: the skilltest-pytest wheel declares no exact skilltest-sdk pin" >&2
  echo "hint: [project].dependencies in plugins/pytest/pyproject.toml must keep" >&2
  echo "      \"skilltest-sdk==<version>\"; [tool.uv.sources] is development-only." >&2
  exit 1
fi

# --no-deps: the SDK in play can then only be the wheel installed above, never
# the workspace member on disk.
uv pip install --python "$work/venv" --no-deps "$plugin_wheel" >/dev/null || {
  echo "python bundle smoke: could not install $plugin_wheel into the consumer environment; check that $work is writable and has free space, then re-run" >&2
  exit 1
}

# The case is self-contained — its own skill, no conftest above it — and runs
# with SKILLTEST_BIN unset, so only the bundled binary can satisfy it.
cp -r tests/fixtures/smoke "$work/cases" || {
  echo "error: could not copy tests/fixtures/smoke into $work/cases; check that $work is writable and has free space" >&2
  exit 1
}
env -u SKILLTEST_BIN SKILLTEST_PROVIDER="$provider" \
  "$work/venv/bin/python" -m pytest "$work/cases" -p skilltest_pytest -o addopts="" -q

if env -u SKILLTEST_BIN SKILLTEST_PROVIDER="$work/missing-provider" \
  "$work/venv/bin/python" -m pytest "$work/cases" -p skilltest_pytest -o addopts="" -q >"$work/failure.log" 2>&1; then
  echo 'error: bundled Python plugin accepted a missing provider; inspect SDK error propagation' >&2
  exit 1
fi
grep -Ei 'provider|No such file|not found' "$work/failure.log" >/dev/null || {
  cat "$work/failure.log" >&2 || echo "(unreadable: $work/failure.log; rerun the plugin case by hand to see its output)" >&2
  echo 'python bundle smoke: missing-provider failure had an unexpected diagnostic; reproduce the plugin case and inspect SDK error propagation' >&2
  exit 1
}

echo "python bundle smoke ($target): ok (plugin pins $pin)"
