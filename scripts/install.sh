#!/bin/sh
# Install the `skilltest` binary from GitHub Releases.
#
#   curl -fsSL https://raw.githubusercontent.com/nickderobertis/skilltest/main/scripts/install.sh | sh
#
# Environment:
#   SKILLTEST_VERSION      tag to install (default: the latest release)
#   SKILLTEST_INSTALL_DIR  install directory (default: $HOME/.local/bin)
#   SKILLTEST_DRY_RUN      if set, print the resolved target/URL and exit
#
# Detects your OS/arch, downloads the matching archive, verifies its sha256
# checksum, and installs the binary. Supports Linux on x86_64/aarch64 and
# Apple Silicon macOS; Intel macOS is no longer supported and is refused.

# llmlint: ignore-block[robust_shell] End users pipe this into whatever `sh` they have, and POSIX sh before the 2024 edition has no pipefail (dash before 0.5.12 exits on the option). It is enabled where the shell has it, and no step depends on it: nothing here parses a download through a pipeline.
set -eu
# shellcheck disable=SC3040 # probed in a subshell first, so a shell without the option skips it
if (set -o pipefail) 2>/dev/null; then set -o pipefail; fi
# llmlint: ignore-end[robust_shell]

REPO="nickderobertis/skilltest"
BIN="skilltest"
INSTALL_DIR="${SKILLTEST_INSTALL_DIR:-$HOME/.local/bin}"

err() {
  printf 'install.sh: %s\n' "$1" >&2
  exit 1
}

# $1 = a URL, printed to stdout: curl, else wget.
fetch() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- "$1"
  else
    err "need curl or wget to download files; install one and run the installer again"
  fi
}

# $1 = a URL, $2 = the file it is saved to.
download() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$2" "$1"
  else
    wget -qO "$2" "$1"
  fi
}

detect_target() {
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os" in
    Linux) os_part="unknown-linux-gnu" ;;
    Darwin) os_part="apple-darwin" ;;
    *) err "unsupported OS: $os (supported: Linux, macOS)" ;;
  esac
  # A shell under Rosetta reports x86_64 on an Apple Silicon Mac, which can
  # run the arm64 binary natively.
  if [ "$os" = Darwin ] && [ "$arch" = x86_64 ] &&
    [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || true)" = 1 ]; then
    arch=arm64
  fi
  case "$os/$arch" in
    Darwin/x86_64 | Darwin/amd64)
      err "Intel macOS (x86_64) is no longer supported: releases ship Apple Silicon (arm64) macOS binaries only; build from source with \`cargo install skilltest-cli\` instead"
      ;;
  esac
  case "$arch" in
    x86_64 | amd64) arch_part="x86_64" ;;
    arm64 | aarch64) arch_part="aarch64" ;;
    *) err "unsupported architecture: $arch (supported: x86_64, aarch64)" ;;
  esac
  printf '%s-%s' "$arch_part" "$os_part"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    digest="$(sha256sum "$1")" || err "sha256sum could not read $1; check free space in its directory and run the installer again"
  elif command -v shasum >/dev/null 2>&1; then
    digest="$(shasum -a 256 "$1")" || err "shasum could not read $1; check free space in its directory and run the installer again"
  else
    err "need sha256sum or shasum to verify the download; install one and run the installer again"
  fi
  printf '%s' "${digest%% *}"
}

# True when $1 is one or more digits.
is_number() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
  esac
}

# The version becomes a path component of every download URL, so only the tag
# grammar releases carry passes: `v`, three dot-separated numbers, then one
# optional `-pre` or `+build` suffix of letters, digits, dots and hyphens
# (.github/tests/release-workflows.test.mjs holds it to the release scripts').
# $1 = the value, $2 = where it came from.
require_release_tag() {
  tag_version="${1#v}"
  tag_core="${tag_version%%[-+]*}"
  tag_suffix="${tag_version#"$tag_core"}"
  tag_major="${tag_core%%.*}"
  tag_after_major="${tag_core#*.}"
  tag_minor="${tag_after_major%%.*}"
  tag_patch="${tag_after_major#*.}"
  if [ "$1" != "$tag_version" ] && [ "$tag_core" = "$tag_major.$tag_minor.$tag_patch" ] &&
    is_number "$tag_major" && is_number "$tag_minor" && is_number "$tag_patch"; then
    [ -n "$tag_suffix" ] || return 0
    case "${tag_suffix#[-+]}" in
      '' | *[!0-9A-Za-z.-]*) ;;
      *) return 0 ;;
    esac
  fi
  err "$2 is \`$1\`, which is not a release tag (vMAJOR.MINOR.PATCH, e.g. v1.2.3); set SKILLTEST_VERSION to a tag listed at https://github.com/$REPO/releases"
}

resolve_version() {
  if [ -n "${SKILLTEST_VERSION:-}" ]; then
    require_release_tag "$SKILLTEST_VERSION" "SKILLTEST_VERSION"
    printf '%s' "$SKILLTEST_VERSION"
    return
  fi
  latest="https://api.github.com/repos/$REPO/releases/latest"
  body="$(fetch "$latest")" ||
    err "could not fetch the latest release from $latest; check your network connection, or set SKILLTEST_VERSION to a tag listed at https://github.com/$REPO/releases"
  # Parse the first tag_name from the GitHub API without requiring jq.
  tag="$(
    sed -n -E '/"tag_name"/{s/.*"tag_name": *"([^"]+)".*/\1/p;q;}' <<EOF
$body
EOF
  )" || tag=""
  [ -n "$tag" ] || err "could not determine the latest release from $latest; set SKILLTEST_VERSION to a tag listed at https://github.com/$REPO/releases"
  require_release_tag "$tag" "the latest release's tag_name"
  printf '%s' "$tag"
}

main() {
  target="$(detect_target)"
  version="$(resolve_version)"
  asset="$BIN-$target.tar.gz"
  base="https://github.com/$REPO/releases/download/$version"
  url="$base/$asset"

  # llmlint: ignore-block[tool_output_is_signal] The three lines are what a dry run is asked for — the target, version and URL an install would use — not a success note; an install itself prints one line.
  if [ -n "${SKILLTEST_DRY_RUN:-}" ]; then
    printf 'target:  %s\nversion: %s\nurl:     %s\n' "$target" "$version" "$url"
    exit 0
  fi
  # llmlint: ignore-end[tool_output_is_signal]

  tmp="$(mktemp -d)" || err "could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space, then run the installer again"
  trap 'rm -rf "$tmp" || printf "install.sh: could not remove %s; delete it by hand\n" "$tmp" >&2' EXIT

  download "$url" "$tmp/$asset" ||
    err "failed to download $url; check your network connection and that release $version ships $asset (https://github.com/$REPO/releases), or set SKILLTEST_VERSION to another release"
  # Releases from the next one on carry both checksum names; v0.1.0-v0.13.0
  # carry only $BIN-<target>.sha256 (scripts/release-checksums.txt).
  checksum="$asset.sha256"
  if ! download "$base/$checksum" "$tmp/checksum" 2>/dev/null; then
    checksum="$BIN-$target.sha256"
    download "$base/$checksum" "$tmp/checksum" ||
      err "release $version has neither checksum $asset.sha256 nor $checksum beside $asset, so it cannot be verified; check $base, or pick another SKILLTEST_VERSION"
  fi

  expected="$(awk '{print $1}' "$tmp/checksum" 2>/dev/null)" || expected=""
  [ -n "$expected" ] || err "$checksum from release $version is empty or unreadable; re-download, or report the release"
  actual="$(sha256_of "$tmp/$asset")"
  [ "$expected" = "$actual" ] ||
    err "checksum mismatch for $asset (its $checksum says $expected, the download hashes to $actual); re-download, or report the release"

  tar -xzf "$tmp/$asset" -C "$tmp" || err "could not unpack $asset from release $version; check free space in $tmp, or re-download"
  [ -f "$tmp/$BIN" ] || err "$asset from release $version did not contain a '$BIN' binary; report the release at https://github.com/$REPO/issues, or set SKILLTEST_VERSION to another release"

  mkdir -p "$INSTALL_DIR" || err "could not create $INSTALL_DIR; set SKILLTEST_INSTALL_DIR to a writable directory"
  install -m 0755 "$tmp/$BIN" "$INSTALL_DIR/$BIN" 2>/dev/null ||
    { cp "$tmp/$BIN" "$INSTALL_DIR/$BIN" && chmod 0755 "$INSTALL_DIR/$BIN"; } ||
    err "could not write $INSTALL_DIR/$BIN; set SKILLTEST_INSTALL_DIR to a writable directory"

  case ":$PATH:" in
    *":$INSTALL_DIR:"*) note="" ;;
    *) note="; $INSTALL_DIR is not on your PATH, so add it to use \`$BIN\` directly" ;;
  esac
  printf 'installed %s %s to %s/%s%s\n' "$BIN" "$version" "$INSTALL_DIR" "$BIN" "$note"
}

main "$@"
