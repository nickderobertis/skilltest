#!/usr/bin/env bash
# llmlint: ignore-file[new_code_lands_in_a_project] repo-level setup glue that belongs to no Nx package; `just bootstrap` runs it (AGENTS.md: scripts/*.sh are orchestrator-independent glue).
# Prints the path of the release-plz .github/ci-tool-versions pins, installing
# it into this clone unless PATH already has that version (as in
# release-plz.yml), so `just release-version` and its test drive the pinned
# version whatever release-plz the host has.
#
# Usage: install-release-plz.sh
#   RELEASE_PLZ_DOWNLOAD_BASE replaces the release-download URL prefix
#   (default: release-plz's GitHub Releases).
#
# It installs the published binary for this host under target/tools/, once:
# a later run finding that version there only prints the path. Exit codes:
# 0 installed; 1 the download or the binary failed; 2 invalid invocation or an
# unsupported host.
set -euo pipefail

fail() { # <problem> <next action> [status]
  echo "install-release-plz: $1; $2" >&2
  exit "${3:-1}"
}

[ "$#" -eq 0 ] || fail "it takes no arguments and received $#" "run it bare" 2
root="$(cd "$(dirname "$0")/.." && pwd)" || fail "cannot resolve the repository root from $0" "run it from a complete checkout"
pins="$root/.github/ci-tool-versions"

version="$(sed -n 's/^release-plz=\(.*\)$/\1/p' "$pins")" || fail "could not read $pins" "restore it from git"
printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
  fail "$pins pins release-plz as '$version', not one X.Y.Z" "restore its release-plz=X.Y.Z line"

base="${RELEASE_PLZ_DOWNLOAD_BASE:-https://github.com/release-plz/release-plz/releases/download}"
case "$base" in
  https://* | file:///*) ;;
  *) fail "RELEASE_PLZ_DOWNLOAD_BASE is '$base', neither an https:// nor a file:/// URL" "unset it to download from release-plz's GitHub Releases" 2 ;;
esac

reports_pin() { [ "$("$1" --version 2>/dev/null)" = "release-plz $version" ]; }
if on_path="$(command -v release-plz)" && reports_pin "$on_path"; then
  printf '%s\n' "$on_path"
  exit 0
fi

host="$(uname -s)-$(uname -m)" || fail "uname could not name this host" "run it on Linux or macOS"
case "$host" in
  Linux-x86_64) triple=x86_64-unknown-linux-gnu ;;
  Linux-aarch64 | Linux-arm64) triple=aarch64-unknown-linux-gnu ;;
  Darwin-arm64) triple=aarch64-apple-darwin ;;
  *) fail "release-plz publishes no binary this script knows for $host" "run the release-version test on Linux or Apple Silicon macOS" 2 ;;
esac

dir="$root/target/tools/release-plz-$version"
bin="$dir/release-plz"
installed() { [ -x "$bin" ] && reports_pin "$bin"; }
if ! installed; then
  url="$base/release-plz-v$version/release-plz-$triple.tar.gz"
  mkdir -p "$dir" || fail "could not create $dir" "check the clone's permissions"
  archive="$dir/download.tar.gz"
  curl -fsSL --retry 3 -o "$archive" "$url" ||
    fail "could not download $url" "check the network and that release-plz $version publishes that asset, then rerun"
  tar -xzf "$archive" -C "$dir" release-plz ||
    fail "$url is not a tar.gz holding release-plz" "check the pinned version's release assets, then rerun"
  rm -f "$archive" || fail "could not remove $archive" "check the clone's permissions, then rerun"
  installed ||
    fail "the binary from $url does not report 'release-plz $version'" "check the pin in $pins against that release"
fi
printf '%s\n' "$bin"
