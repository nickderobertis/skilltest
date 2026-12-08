#!/usr/bin/env bash
# Stage a prebuilt `skilltest` binary into its per-platform npm package so the
# package can be packed/published with the binary inside.
#
#   scripts/stage-npm-binary.sh <rust-target> <skilltest-binary>
#
# Copies the binary to sdks/typescript/platforms/<pkg>/bin/skilltest — or
# bin/skilltest.exe for a Windows target — (the path the SDK's bundledBin()
# resolves) and prints the package directory. The bin/
# dir is git-ignored; it exists only for a pack/publish. Quiet on success.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "error: stage-npm-binary.sh could not enter the repository root above $0; run it from a complete checkout" >&2
  exit 1
}

target="${1:-}"
binary="${2:-}"

if [ -z "$target" ] || [ -z "$binary" ]; then
  echo "error: usage: stage-npm-binary.sh <rust-target> <skilltest-binary>" >&2
  exit 2
fi
if [ ! -f "$binary" ]; then
  echo "error: binary not found: $binary; build it with \`cargo build --release -p skilltest-cli --target $target\`, or pass the path of an existing skilltest binary" >&2
  exit 2
fi

# Rust target triple -> npm platform package directory (@skill-test/cli-<os>-<arch>),
# release-platforms.toml's npm_dir; scripts/check-release-targets.sh holds these
# arms to it.
case "$target" in
  x86_64-unknown-linux-gnu) pkg="cli-linux-x64" ;;
  aarch64-unknown-linux-gnu) pkg="cli-linux-arm64" ;;
  aarch64-apple-darwin) pkg="cli-darwin-arm64" ;;
  x86_64-pc-windows-msvc) pkg="cli-win32-x64" ;;
  aarch64-pc-windows-msvc) pkg="cli-win32-arm64" ;;
  *)
    echo "error: unsupported target: $target; pass a target release-platforms.toml declares (each [[platform]]'s target)" >&2
    exit 2
    ;;
esac

dir="sdks/typescript/platforms/$pkg"
if [ ! -f "$dir/package.json" ]; then
  echo "error: missing platform package: $dir has no package.json; restore it with \`git checkout -- $dir\`, or add the package release-platforms.toml declares for $target" >&2
  exit 2
fi

case "$target" in
  *-windows-*) exe="skilltest.exe" ;;
  *) exe="skilltest" ;;
esac

mkdir -p "$dir/bin" || {
  echo "error: could not create $dir/bin; check that $dir is writable" >&2
  exit 1
}
install -m 0755 "$binary" "$dir/bin/$exe" || {
  echo "error: could not copy $binary into $dir/bin/$exe; check that $dir is writable" >&2
  exit 1
}
echo "$dir"
