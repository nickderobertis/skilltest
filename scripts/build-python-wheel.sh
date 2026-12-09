#!/usr/bin/env bash
# Build a platform-specific `skilltest-sdk` wheel that bundles the prebuilt CLI.
#
#   scripts/build-python-wheel.sh <rust-target> <skilltest-binary> [out-dir]
#
# Drops the binary at skilltest_sdk/_bin/skilltest — skilltest.exe for a Windows
# target, the name the SDK's runner resolves there — (packed via the `artifacts`
# glob in pyproject.toml), builds the wheel, then retags it from py3-none-any to
# the target's platform tag so pip/uv install the matching binary automatically.
# The pure (py3-none-any) wheel + sdist are built separately with an empty _bin
# and serve as the source/unsupported-platform fallback.
#
# Quiet on success (prints the final wheel path); on failure prints the error.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "error: build-python-wheel.sh could not enter the repository root above $0; run it from a complete checkout" >&2
  exit 1
}

target="${1:-}"
binary="${2:-}"
outdir="${3:-$PWD/sdks/python/dist}"

# Absolutize outdir: the wheel is built from a `cd sdks/python` subshell, so a
# relative path would resolve against the wrong directory. Git Bash on Windows
# can hand over a drive-letter path (D:\a\... or D:/a/...), absolute as given.
case "$outdir" in /* | [A-Za-z]:[\\/]*) ;; *) outdir="$PWD/$outdir" ;; esac

if [ -z "$target" ] || [ -z "$binary" ]; then
  echo "error: usage: build-python-wheel.sh <rust-target> <skilltest-binary> [out-dir]" >&2
  exit 2
fi
if [ ! -f "$binary" ]; then
  echo "error: binary not found: $binary; build it with \`cargo build --release -p skilltest-cli --target $target\`, or pass the path of an existing skilltest binary" >&2
  exit 2
fi

# Rust target triple -> Python wheel platform tag (release-platforms.toml's
# wheel_tag; scripts/check-release-targets.sh holds these arms to it).
case "$target" in
  x86_64-unknown-linux-gnu) plat="manylinux_2_17_x86_64" ;;
  aarch64-unknown-linux-gnu) plat="manylinux_2_17_aarch64" ;;
  aarch64-apple-darwin) plat="macosx_11_0_arm64" ;;
  x86_64-pc-windows-msvc) plat="win_amd64" ;;
  aarch64-pc-windows-msvc) plat="win_arm64" ;;
  *)
    echo "error: unsupported target: $target; pass a target release-platforms.toml declares (each [[platform]]'s target)" >&2
    exit 2
    ;;
esac

case "$target" in
  *-windows-*) exe="skilltest.exe" ;;
  *) exe="skilltest" ;;
esac

bindir="sdks/python/skilltest_sdk/_bin"
cleanup() {
  rm -rf "$bindir" || echo "warning: could not remove $bindir; remove it by hand before building the pure wheel" >&2
}
trap cleanup EXIT

mkdir -p "$bindir" || {
  echo "error: could not create $bindir; check that sdks/python is writable" >&2
  exit 1
}
install -m 0755 "$binary" "$bindir/$exe" || {
  echo "error: could not copy $binary into $bindir/$exe; check that sdks/python is writable" >&2
  exit 1
}

# Build the (nominally pure) wheel containing the binary, then relabel its tag.
(cd sdks/python && rm -rf build && uv build --wheel --out-dir "$outdir" >/dev/null) || {
  echo "error: building the wheel in sdks/python failed; run \`uv build --wheel\` there to reproduce" >&2
  exit 1
}

shopt -s nullglob
wheels=("$outdir"/skilltest_sdk-*-py3-none-any.whl)
pure="${wheels[0]:-}"
if [ -z "$pure" ]; then
  echo "error: uv build left no skilltest_sdk-*-py3-none-any.whl in $outdir to retag; run \`uv build --wheel --out-dir $outdir\` in sdks/python and read what it writes" >&2
  exit 1
fi
uvx --quiet wheel tags --platform-tag "$plat" --remove "$pure" >/dev/null || {
  echo "error: retagging $pure to $plat failed; run \`uvx wheel tags --platform-tag $plat --remove $pure\` to reproduce" >&2
  exit 1
}

wheels=("$outdir"/skilltest_sdk-*-py3-none-"$plat".whl)
final="${wheels[0]:-}"
if [ -z "$final" ]; then
  echo "error: the retag to $plat left no skilltest_sdk-*-py3-none-$plat.whl in $outdir; run \`uvx wheel tags --platform-tag $plat\` on a fresh py3-none-any wheel there and read what it names" >&2
  exit 1
fi
echo "built $final"
