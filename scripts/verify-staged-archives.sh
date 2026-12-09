#!/usr/bin/env bash
# Proves a staged products directory holds a good archive for each platform it
# is asked about, and no other release asset, without executing any binary:
# each products/<target>/ archive is checked by verify-release-archive.sh
# --contents-only, and any other .tar.gz, .zip or .sha256 under the directory is
# refused. Targets are held to release-platforms.toml, so an upload cannot
# drift from the declaration.
#
# Usage: verify-staged-archives.sh <products-dir> <version> [--list-assets] [<target>...]
#   <target>...   the declared targets staged there (one release job's); none
#                 means every declared platform.
#   --list-assets prints the verified archive and checksum paths, one per line,
#   instead of the summary, for scripts/release.sh to upload exactly that set:
#   each archive and every checksum name scripts/release-checksums.txt declares.
#
# Quiet on success, one line (or the asset list). Exit codes: 0 verified;
# 1 a declared archive is missing or bad, or an undeclared asset is staged;
# 2 invalid invocation.
set -euo pipefail

err() {
  echo "verify-staged-archives: $1" >&2
  exit 1
}

usage="usage: verify-staged-archives.sh <products-dir> <version> [--list-assets] [<target>...]; pass the staged products directory, the release version X.Y.Z and, to check one release job's products, its targets"
[ "$#" -ge 2 ] && [ -d "$1" ] || {
  echo "verify-staged-archives: $usage" >&2
  exit 2
}
products="${1%/}" version="$2" list=""
shift 2
if [ "${1:-}" = --list-assets ]; then
  list=1
  shift
fi
here="$(dirname "$0")" || err "could not resolve this script's directory from $0; run it as bash scripts/verify-staged-archives.sh from the repository root"

# Each target names a products/ directory, so only a well-formed, unique target
# triple and a known binary name are accepted before any path is built. Python
# on Windows ends each printed line with CRLF, which `read` would leave on the
# last field (the binary name), so its lines are written with a bare LF.
platforms="$(python3 -c '
import re, sys, tomllib
sys.stdout.reconfigure(newline="\n")
with open(sys.argv[1], "rb") as f:
    records = tomllib.load(f)["platform"]
seen = set()
for p in records:
    target, bin = p.get("target"), p.get("bin")
    if not isinstance(target, str) or not re.fullmatch(r"[A-Za-z0-9_]+(-[A-Za-z0-9_]+)+", target) or target in seen:
        sys.exit(f"invalid or duplicate target {target!r}")
    if bin not in ("skilltest", "skilltest.exe"):
        sys.exit(f"invalid bin {bin!r} for {target}")
    seen.add(target)
unknown = [t for t in sys.argv[2:] if t not in seen]
if unknown:
    sys.exit(f"undeclared target {unknown[0]!r}")
for p in records:
    if not sys.argv[2:] or p["target"] in sys.argv[2:]:
        print(p["target"], p["bin"])
' "$here/../release-platforms.toml" "$@")" || err "could not read the asked-for platforms from release-platforms.toml (reason above); pass declared targets, fix its [[platform]] target/bin fields, and check that python3 (3.11+) is on PATH"
[ -n "$platforms" ] || err "release-platforms.toml declares no platform; restore its [[platform]] entries"

assets="" count=0
while read -r target bin; do
  [ -d "$products/$target" ] || err "$products has no $target directory; its release job did not stage it, so rerun that job's build phase (just release <job> build)"
  bash "$here/verify-release-archive.sh" "$products/$target" "$target" "$bin" "$version" --contents-only >/dev/null ||
    err "the staged $target archive failed verification (reason above); restage it by rerunning its release job's build phase"
  case "$bin" in *.exe) asset="skilltest-$target.zip" ;; *) asset="skilltest-$target.tar.gz" ;; esac
  checksums="$(bash "$here/verify-release-archive.sh" --checksum-names "$target" "$bin")" ||
    err "could not read the declared checksum names for $target (reason above); restore scripts/release-checksums.txt"
  assets="$assets$products/$target/$asset
"
  while read -r name; do
    assets="$assets$products/$target/$name
"
  done <<<"$checksums"
  count=$((count + 1))
done <<<"$platforms"

found="$(find "$products" -type f \( -name '*.tar.gz' -o -name '*.zip' -o -name '*.sha256' \) | sort)" ||
  err "could not list $products; check its permissions"
while read -r file; do
  [ -n "$file" ] || continue
  grep -Fxq -- "$file" <<<"$assets" ||
    err "$file is not a declared release asset; only release-platforms.toml's archives and checksums may be uploaded, so remove it or declare its platform"
done <<<"$found"

if [ -n "$list" ]; then
  printf '%s' "$assets"
else
  echo "verify-staged-archives: $count declared archives verified; binaries not executed"
fi
