#!/usr/bin/env bash
# Test of scripts/install-oneharness.sh, run as a subprocess with `gh` and
# `uname` doubled on PATH: it installs the release asset whose checksum matches
# (with either checksum tool, and a checksum file with no final newline), and
# refuses a checksum that mismatches, is empty or cannot be computed, an archive
# it cannot unpack or that holds no binary, a scratch or install directory it
# cannot use, a host the release ships no prebuilt for, a version that is not
# tag-shaped and a missing `gh` — each before installing, and each naming the fix.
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

# The release assets gh "downloads", each beside its checksum: `asset` holds a
# stand-in binary, `garbage` is not an archive, `nobinary` holds another file.
mkdir -p "$work/asset" "$work/other" "$work/bin" || setup_failed "the asset and doubles directories"
printf '#!/bin/sh\necho stand-in oneharness\n' >"$work/asset/oneharness" || setup_failed "the stand-in binary"
chmod +x "$work/asset/oneharness" || setup_failed "the stand-in binary"
: >"$work/other/README" || setup_failed "the archive without a binary"
tar -czf "$work/asset.tar.gz" -C "$work/asset" oneharness || setup_failed "the release tarball"
tar -czf "$work/nobinary.tar.gz" -C "$work/other" README || setup_failed "the archive without a binary"
echo "not an archive" >"$work/garbage.tar.gz" || setup_failed "the unreadable archive"
for name in asset nobinary garbage; do
  sum="$(sha256sum "$work/$name.tar.gz" 2>/dev/null || shasum -a 256 "$work/$name.tar.gz")" || setup_failed "the checksum of $name.tar.gz"
  echo "$sum" >"$work/$name.sha256" || setup_failed "the checksum of $name.tar.gz"
done
cat >"$work/bin/gh" <<DOUBLE || setup_failed "the gh double"
#!/usr/bin/env bash
# Serves \$ARCHIVE (default: asset) and its checksum, altered on request. Any
# copy or write that fails here fails the download, as gh would.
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
served="$work/\${ARCHIVE:-asset}"
for pattern in "\${patterns[@]}"; do
  case "\$pattern" in
    *.tar.gz) cp "\$served.tar.gz" "\$dir/\$pattern" || refuse "copy the archive to \$dir/\$pattern" ;;
    *.sha256)
      sum="\$(cat "\$served.sha256")" || refuse "read \$served.sha256"
      case "\${CHECKSUM:-}" in
        corrupt) echo "0000\${sum#????}" ;;
        empty) : ;;
        unterminated) printf '%s' "\$sum" ;;
        *) echo "\$sum" ;;
      esac >"\$dir/\$pattern" || refuse "write \$dir/\$pattern" ;;
  esac
done
DOUBLE
cat >"$work/bin/uname" <<'DOUBLE' || setup_failed "the uname double"
#!/bin/sh
case "$1" in -s) echo "${HOST_OS:-Linux}" ;; -m) echo "${HOST_ARCH:-x86_64}" ;; esac
DOUBLE
chmod +x "$work/bin/gh" "$work/bin/uname" || setup_failed "the doubles"

run() { # run <dest> [args…] — the installer with the doubles first on PATH, $FAILING_TOOLS before them
  local dest="$1"
  shift
  PATH="${FAILING_TOOLS:+$FAILING_TOOLS:}$work/bin:$PATH" ONEHARNESS_INSTALL_DIR="$dest" bash "$script" "$@" 2>&1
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

out="$(CHECKSUM=unterminated run "$work/unterminated" v1.2.3)" || fail "a checksum file with no final newline was not installed: $out"
[ -x "$work/unterminated/oneharness" ] || fail "a checksum file with no final newline installed nothing"

CHECKSUM=corrupt refused "a checksum mismatch" "checksum mismatch" "$work/bad-sum" v1.2.3
CHECKSUM=empty refused "an empty checksum file" "oneharness-v1.2.3-x86_64-unknown-linux-gnu.sha256 from nickderobertis/oneharness@v1.2.3 is empty or unreadable; re-run to download it again" "$work/empty-sum" v1.2.3
ARCHIVE=garbage refused "an archive that cannot be unpacked" "could not unpack oneharness-v1.2.3-x86_64-unknown-linux-gnu.tar.gz; check free space in" "$work/garbage-dest" v1.2.3
ARCHIVE=nobinary refused "an archive holding no binary" "oneharness-v1.2.3-x86_64-unknown-linux-gnu.tar.gz holds no oneharness binary; report the release at https://github.com/nickderobertis/oneharness/issues" "$work/nobinary-dest" v1.2.3
# A failing mktemp, because macOS's falls back to its per-user directory when
# $TMPDIR names a missing one.
mkdir -p "$work/mktemp-fails" || setup_failed "the failing mktemp directory"
printf '#!/bin/sh\nexit 1\n' >"$work/mktemp-fails/mktemp" || setup_failed "the failing mktemp double"
chmod +x "$work/mktemp-fails/mktemp" || setup_failed "the failing mktemp double"
FAILING_TOOLS="$work/mktemp-fails" refused "a scratch directory that cannot be created" "could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" "$work/no-scratch" v1.2.3
# A directory already sitting where the binary goes cannot be replaced by it.
mkdir -p "$work/occupied/oneharness/oneharness" || setup_failed "the occupied install path"
status=0
out="$(run "$work/occupied" v1.2.3)" || status=$?
[ "$status" -eq 1 ] || fail "an install path that cannot be written exited $status, not 1: $out"
case "$out" in *"could not write $work/occupied/oneharness; set ONEHARNESS_INSTALL_DIR to a writable directory"*) ;; *) fail "an install path that cannot be written was not named: $out" ;; esac

# The checksum tools, doubled on a PATH holding only what the installer calls:
# `shasum` is used when `sha256sum` is absent, a tool that fails is named, and
# a host with neither is told to install one.
mkdir -p "$work/tools" "$work/shasum-only" "$work/sha256sum-fails" "$work/shasum-fails" || setup_failed "the checksum tool directories"
for tool in bash env mktemp rm tar gzip mkdir install cp cat; do
  ln -s "$(command -v "$tool")" "$work/tools/$tool" || setup_failed "the $tool link"
done
digest="$(cat "$work/asset.sha256")" || setup_failed "reading the asset checksum"
printf "#!/bin/sh\necho \"%s  \$3\"\n" "${digest%% *}" >"$work/shasum-only/shasum" || setup_failed "the shasum double"
printf '#!/bin/sh\nexit 1\n' >"$work/sha256sum-fails/sha256sum" || setup_failed "the failing sha256sum double"
printf '#!/bin/sh\nexit 1\n' >"$work/shasum-fails/shasum" || setup_failed "the failing shasum double"
chmod +x "$work/shasum-only/shasum" "$work/sha256sum-fails/sha256sum" "$work/shasum-fails/shasum" || setup_failed "the checksum tool doubles"
with_tools() { # with_tools <dir of checksum doubles, or ""> <dest> — exit status and output of the installer
  PATH="${1:+$1:}$work/bin:$work/tools" ONEHARNESS_INSTALL_DIR="$2" "$work/tools/bash" "$script" v1.2.3 2>&1
}
out="$(with_tools "$work/shasum-only" "$work/via-shasum")" || fail "a host with only shasum was not installed: $out"
[ -x "$work/via-shasum/oneharness" ] || fail "a host with only shasum installed nothing"
for case in "sha256sum-fails|sha256sum could not read" "shasum-fails|shasum could not read" "|needs sha256sum or shasum to verify the download; install one and re-run"; do
  tools="${case%%|*}"
  needle="${case#*|}"
  status=0
  out="$(with_tools "${tools:+$work/$tools}" "$work/unverified")" || status=$?
  [ "$status" -eq 1 ] || fail "a host whose checksum tools are '${tools:-absent}' exited $status, not 1: $out"
  case "$out" in *"$needle"*) ;; *) fail "a host whose checksum tools are '${tools:-absent}' did not say '$needle': $out" ;; esac
  [ ! -e "$work/unverified/oneharness" ] || fail "a host whose checksum tools are '${tools:-absent}' installed an unverified binary"
done

CHECKSUM=corrupt refused "a checksum mismatch's next action" "refusing to install; re-run to download it again, or check the release at https://github.com/nickderobertis/oneharness/releases/tag/v1.2.3" "$work/bad-sum" v1.2.3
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

echo "install-oneharness-test: installs a checksum-matched asset with either checksum tool, and refuses a mismatched, empty or uncomputable checksum, an unusable archive, scratch or install directory, Intel macOS, a non-tag version and a missing gh"
