#!/usr/bin/env bash
# Assemble the full `skilltest-sdk` PyPI dist: one platform wheel per target that
# has a prebuilt binary, plus a pure (py3-none-any) wheel and an sdist as the
# source/unsupported-platform fallback. pip/uv pick the most specific compatible
# artifact, so a supported host gets the bundled binary and everything else falls
# back to `skilltest` on PATH.
#
#   scripts/build-python-dist.sh <binaries-dir> [out-dir]
#
# <binaries-dir> holds one subdir per target named `skilltest-<rust-target>`,
# each containing the `skilltest` binary — `skilltest.exe` for a Windows target.
# A target with no binary gets no wheel, and the one
# line this prints on success names each.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "error: build-python-dist.sh could not enter the repository root above $0; run it from a complete checkout" >&2
  exit 1
}

bindir="${1:-}"
outdir="${2:-$PWD/sdks/python/dist}"

# Absolutize outdir: the sdist/pure wheel is built from a `cd sdks/python`
# subshell (as is each platform wheel), so a relative path would land nested.
case "$outdir" in /* | [A-Za-z]:[\\/]*) ;; *) outdir="$PWD/$outdir" ;; esac

if [ -z "$bindir" ] || [ ! -d "$bindir" ]; then
  echo "error: usage: build-python-dist.sh <binaries-dir> [out-dir]" >&2
  exit 2
fi

# release-platforms.toml's targets; scripts/check-release-targets.sh holds this
# list to it.
targets="x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu aarch64-apple-darwin x86_64-pc-windows-msvc aarch64-pc-windows-msvc"

{ rm -rf "$outdir" && mkdir -p "$outdir"; } || {
  echo "error: could not empty and recreate $outdir; check that its parent is writable, or pass another out-dir" >&2
  exit 1
}

read -r -a target_list <<<"$targets"
built=0
skipped=""
for target in "${target_list[@]}"; do
  case "$target" in
    *-windows-*) binary="$bindir/skilltest-$target/skilltest.exe" ;;
    *) binary="$bindir/skilltest-$target/skilltest" ;;
  esac
  if [ ! -f "$binary" ]; then
    skipped="$skipped $target"
    continue
  fi
  # The wheel script names its own failure and remedy on stderr.
  bash scripts/build-python-wheel.sh "$target" "$binary" "$outdir" >/dev/null || exit 1
  built=$((built + 1))
done

# Pure wheel + sdist fallback, built with an empty _bin so they stay py3-none-any.
rm -rf sdks/python/skilltest_sdk/_bin || {
  echo "error: could not remove sdks/python/skilltest_sdk/_bin, so the pure wheel would bundle a binary; remove it by hand, then rerun" >&2
  exit 1
}
(cd sdks/python && rm -rf build && uv build --out-dir "$outdir" >/dev/null) || {
  echo "error: building the pure wheel and sdist in sdks/python failed; run \`uv build\` there to reproduce" >&2
  exit 1
}

echo "python dist: $built platform wheel(s) + sdist + pure wheel in $outdir${skipped:+ (no binary, so no wheel, for:$skipped)}"
