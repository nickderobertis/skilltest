#!/usr/bin/env bash
# Test of scripts/install-oneharness.sh, run as a subprocess with `gh` and
# `uname` doubled on PATH: it installs the release asset whose checksum matches,
# and refuses a checksum mismatch, an install directory it cannot create, a
# host the release ships no prebuilt for, a version that is not tag-shaped and
# a missing `gh` — each before installing, and each naming the fix.
#
# Quiet on success, one line. On failure it names the case and what it did.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/install-oneharness.sh" || {
  echo "install-oneharness-test: cannot locate scripts/install-oneharness.sh beside $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "install-oneharness-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "install-oneharness-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "install-oneharness-test: $1 — fix scripts/install-oneharness.sh (or this test, if the rule changed on purpose)" >&2
  exit 1
}

setup_failed() {
  echo "install-oneharness-test: could not build the test fixture ($1) under $work; check that it is writable and has free space" >&2
  exit 1
}

# The release asset gh "downloads": a tarball holding a stand-in binary, and
# its checksum file (corrupted on request).
mkdir -p "$work/asset" "$work/bin" || setup_failed "the asset and doubles directories"
printf '#!/bin/sh\necho stand-in oneharness\n' >"$work/asset/oneharness" || setup_failed "the stand-in binary"
chmod +x "$work/asset/oneharness" || setup_failed "the stand-in binary"
tar -czf "$work/asset.tar.gz" -C "$work/asset" oneharness || setup_failed "the release tarball"
cat >"$work/bin/gh" <<DOUBLE || setup_failed "the gh double"
#!/usr/bin/env bash
# Any copy, checksum or write that fails here fails the download, as gh would.
set -euo pipefail
refuse() { echo "gh double: could not \$1; check that $work and the download directory are writable" >&2; exit 1; }
dir=""; patterns=()
while [ \$# -gt 0 ]; do
  case "\$1" in
    --dir) dir="\$2"; shift 2 ;;
    --pattern) patterns+=("\$2"); shift 2 ;;
    *) shift ;;
  esac
done
for pattern in "\${patterns[@]}"; do
  case "\$pattern" in
    *.tar.gz) cp "$work/asset.tar.gz" "\$dir/\$pattern" || refuse "copy the archive to \$dir/\$pattern" ;;
    *.sha256)
      sum="\$(sha256sum "$work/asset.tar.gz" 2>/dev/null || shasum -a 256 "$work/asset.tar.gz")" || refuse "checksum $work/asset.tar.gz"
      [ -z "\${CORRUPT:-}" ] || sum="0000\${sum#????}"
      echo "\$sum" >"\$dir/\$pattern" || refuse "write \$dir/\$pattern" ;;
  esac
done
DOUBLE
cat >"$work/bin/uname" <<'DOUBLE' || setup_failed "the uname double"
#!/bin/sh
case "$1" in -s) echo "${HOST_OS:-Linux}" ;; -m) echo "${HOST_ARCH:-x86_64}" ;; esac
DOUBLE
chmod +x "$work/bin/gh" "$work/bin/uname" || setup_failed "the doubles"

run() { # run <dest> [args…] — the installer with the doubles first on PATH
  local dest="$1"
  shift
  PATH="$work/bin:$PATH" ONEHARNESS_INSTALL_DIR="$dest" bash "$script" "$@" 2>&1
}
refused() { # refused <case> <needle> <dest> [args…]
  local name="$1" needle="$2" dest="$3" out status=0
  shift 3
  out="$(run "$dest" "$@")" || status=$?
  [ "$status" -eq 1 ] || fail "$name exited $status, not 1: $out"
  case "$out" in *"$needle"*) ;; *) fail "$name did not say '$needle': $out" ;; esac
  [ ! -e "$dest/oneharness" ] || fail "$name installed a binary anyway"
}

out="$(run "$work/ok" v1.2.3)" || fail "a matching checksum was not installed: $out"
[ "$("$work/ok/oneharness")" = "stand-in oneharness" ] || fail "the installed binary is not the release asset"
case "$out" in *"oneharness v1.2.3 installed to $work/ok/oneharness"*) ;; *) fail "the install line is missing: $out" ;; esac

CORRUPT=1 refused "a checksum mismatch" "checksum mismatch" "$work/bad-sum" v1.2.3
CORRUPT=1 refused "a checksum mismatch's next action" "refusing to install; re-run to download it again, or check the release at https://github.com/nickderobertis/oneharness/releases/tag/v1.2.3" "$work/bad-sum" v1.2.3
: >"$work/blocker" || setup_failed "a file blocking the install directory"
refused "an install directory that cannot be created" "could not create $work/blocker/bin; set ONEHARNESS_INSTALL_DIR to a writable directory" "$work/blocker/bin" v1.2.3
HOST_OS=Darwin HOST_ARCH=x86_64 refused "Intel macOS" "unsupported host Darwin/x86_64" "$work/intel" v1.2.3
refused "a non-tag version" "must be tag-shaped" "$work/bad-version" 1.2.3
nogh="$(mktemp -d "$work/nogh.XXXX")" || setup_failed "the PATH without gh"
for tool in bash awk; do ln -s "$(command -v "$tool")" "$nogh/$tool" || setup_failed "the PATH without gh"; done
status=0
out="$(PATH="$nogh" ONEHARNESS_INSTALL_DIR="$work/no-gh" "$nogh/bash" "$script" v1.2.3 2>&1)" || status=$?
[ "$status" -eq 1 ] || fail "a host without gh exited $status, not 1: $out"
case "$out" in *"needs the GitHub CLI (\`gh\`)"*"cargo install --git"*) ;; *) fail "a host without gh was not told to install gh or build from source: $out" ;; esac

echo "install-oneharness-test: installs a checksum-matched asset, and refuses a mismatch, an uncreatable install directory, Intel macOS, a non-tag version and a missing gh"
