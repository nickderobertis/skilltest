#!/usr/bin/env bash
# Install-path smoke: prove the packages a user installs run the CLI bundled
# inside them, on the host this runs on. It is the `test` target of the
# `install-smoke` project, so each `test-<os>` CI job runs it through
# `just ci-test` against the debug build `skilltest-cli:build` leaves behind.
#
#   scripts/install-smoke/install-smoke-test.sh
#
# POSIX hosts run both bundle smokes (scripts/smoke-python-bundle.sh and
# scripts/smoke-npm-bundle.sh) and the install command README.md documents
# (scripts/smoke-readme-install.sh). A Windows host builds the platform wheel,
# installs it into a fresh environment and runs the bundled `skilltest.exe`
# through the SDK's own resolution (sdks/python/scripts/verify_bundled.py).
set -euo pipefail
cd "$(dirname "$0")/../.." || {
  echo "install-smoke: cannot enter the repository root above $0; run it from a complete checkout" >&2
  exit 2
}

host="$(rustc -vV | sed -n 's/^host: //p')" || host=""
if [ -z "$host" ]; then
  echo "install-smoke: rustc did not report a host target; install the toolchain rust-toolchain.toml pins (just bootstrap)" >&2
  exit 2
fi

case "$host" in
  *-windows-*) exe=".exe" ;;
  *) exe="" ;;
esac
cli="target/debug/skilltest$exe"
provider="target/debug/skilltest-fake-provider$exe"
if [ ! -f "$cli" ] || [ ! -f "$provider" ]; then
  echo "install-smoke: $cli or $provider is missing; build both with \`bunx nx run-many -t build -p skilltest-cli skilltest-fake-provider\`" >&2
  exit 2
fi

if [ -z "$exe" ]; then
  for smoke in python npm; do
    out="$(bash "scripts/smoke-$smoke-bundle.sh" "$host" "$cli" "$provider" 2>&1)" || {
      printf '%s\n' "$out" >&2
      echo "install-smoke: the $smoke bundle smoke failed; its output is above — rerun scripts/smoke-$smoke-bundle.sh $host $cli $provider to reproduce" >&2
      exit 1
    }
  done
  out="$(bash scripts/smoke-readme-install.sh "$host" "$cli" 2>&1)" || {
    printf '%s\n' "$out" >&2
    echo "install-smoke: the README install command smoke failed; its output is above — rerun scripts/smoke-readme-install.sh $host $cli to reproduce" >&2
    exit 1
  }
  echo "install smoke ($host): the python and npm bundles each ran their bundled CLI, and the README's install command installed it"
  exit 0
fi

work="$(mktemp -d)" || {
  echo "install-smoke: cannot create a scratch directory; check that \$TMPDIR is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "install-smoke: could not remove $work; delete it by hand" >&2' EXIT
bash scripts/build-python-wheel.sh "$host" "$cli" "$work/dist" >/dev/null || {
  echo "install-smoke: the Windows wheel build failed; run scripts/build-python-wheel.sh $host $cli to reproduce" >&2
  exit 1
}
uv venv --python 3.12 "$work/consumer" >/dev/null || {
  echo "install-smoke: cannot create the consumer environment; install Python 3.12 with \`uv python install 3.12\`" >&2
  exit 1
}
uv pip install --python "$work/consumer/Scripts/python.exe" "$work"/dist/skilltest_sdk-*-win_*.whl >/dev/null || {
  echo "install-smoke: the platform wheel did not install; list $work/dist and check its platform tag against $host" >&2
  exit 1
}
version="$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -1)" || version=""
[ -n "$version" ] || {
  echo "install-smoke: no version in Cargo.toml's [workspace.package]; restore the manifest from git" >&2
  exit 1
}
"$work/consumer/Scripts/python.exe" sdks/python/scripts/verify_bundled.py "$version" tests/fixtures/smoke/greeter >/dev/null || {
  echo "install-smoke: the bundled skilltest.exe did not run through the SDK; re-run sdks/python/scripts/verify_bundled.py $version tests/fixtures/smoke/greeter with the consumer python to see why" >&2
  exit 1
}
echo "windows wheel smoke ($host): ok"
