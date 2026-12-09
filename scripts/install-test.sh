#!/usr/bin/env bash
# Test of scripts/install.sh as a user runs it, with only the host identity
# (uname, sysctl) and the GitHub download transport (curl) doubled: it installs
# a stand-in release archive on Linux and Apple Silicon macOS, takes the arm64
# binary under Rosetta, and refuses Intel macOS before downloading anything. It
# installs from a release offering either checksum name scripts/release-checksums.txt
# declares on its own (v0.1.0-v0.13.0 carry only skilltest-<target>.sha256),
# refuses one offering neither, and refuses a wrong checksum under either name.
# It also stops, naming the fix, on an archive tar cannot unpack or that holds
# no binary, on an install directory it cannot create or write the binary
# into, and on a version (given, or the latest the API names) that is not a
# release tag, which it refuses before downloading; and on a host with no
# download tool, a checksum tool that fails or is absent, a latest release that
# names no tag, or a scratch directory it cannot create. Success is one line.
#
# Quiet on success, one line. On failure it prints what the installer said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "install-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}

work="$(mktemp -d)" || {
  echo "install-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "install-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "install-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the installer said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out; rerun sh scripts/install.sh by hand with the doubled PATH to see it)" >&2
  fi
  echo "  fix scripts/install.sh (or this test, if the release contract changed on purpose), then rerun just release-targets-check" >&2
  exit 1
}

# $1 = the target. Sets the names array to the checksum file names a release
# carries beside its archive, read from the declaration the release scripts
# share (a read loop, not mapfile, so macOS's bash 3.2 runs it too).
checksum_names() {
  local listed name
  listed="$(bash scripts/verify-release-archive.sh --checksum-names "$1" skilltest)" ||
    fail "could not read the declared checksum names; restore scripts/release-checksums.txt"
  names=()
  while read -r name; do names+=("$name"); done <<<"$listed"
}

# $1 = the release tag, $2 = the target, $3.. = the checksum file names to
# offer beside its archive (none: offer no checksum). Packs a stand-in archive
# under releases/download/<tag>/ for the doubled transport to serve.
publish() {
  local release="$work/release/$1" target="$2" name
  shift 2
  mkdir -p "$release" "$work/src" || fail "could not create $release; check that $work is writable"
  { printf '#!/bin/sh\necho "skilltest 1.2.3 %s"\n' "$target" >"$work/src/skilltest" && chmod +x "$work/src/skilltest" &&
    tar -czf "$release/skilltest-$target.tar.gz" -C "$work/src" skilltest; } ||
    fail "could not pack the stand-in archive for $target; check that tar is on PATH"
  for name in "$@"; do
    (cd "$release" && if command -v sha256sum >/dev/null 2>&1; then sha256sum "skilltest-$target.tar.gz"; else shasum -a 256 "skilltest-$target.tar.gz"; fi >"$name") ||
      fail "could not checksum the stand-in archive for $target; check that sha256sum or shasum is on PATH"
  done
}

# The release every host case installs: one stand-in archive per target, with
# every declared checksum, under releases/download/v1.2.3/.
for target in x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu aarch64-apple-darwin; do
  checksum_names "$target"
  publish v1.2.3 "$target" "${names[@]}"
done

# $1 = uname -s, $2 = uname -m, $3 = sysctl.proc_translated ("" = no sysctl).
# Sets $bin to a PATH directory whose uname/sysctl report that host and whose
# curl serves $release, logging every URL it is asked for. Called directly, not
# in a command substitution, so a failed write stops the test.
host() {
  bin="$work/host-$1-$2-${3:-none}"
  mkdir -p "$bin" || fail "could not create $bin; check that $work is writable"
  cat >"$bin/uname" <<EOF || fail "could not write the uname double into $bin; check that $work is writable"
#!/bin/sh
case "\$1" in -s) echo '$1' ;; -m) echo '$2' ;; esac
EOF
  if [ -n "$3" ]; then
    cat >"$bin/sysctl" <<EOF || fail "could not write the sysctl double into $bin; check that $work is writable"
#!/bin/sh
[ "\$2" = sysctl.proc_translated ] && echo '$3'
EOF
  else
    printf '#!/bin/sh\nexit 1\n' >"$bin/sysctl" || fail "could not write the sysctl double into $bin; check that $work is writable"
  fi
  # The transport double fails the download (as curl -f does) whenever it
  # cannot log the URL or serve the file, so no fetch goes unrecorded.
  cat >"$bin/curl" <<EOF || fail "could not write the curl double into $bin; check that $work is writable"
#!/bin/sh
dest=""
while [ "\$#" -gt 1 ]; do
  case "\$1" in -o) dest="\$2"; shift ;; esac
  shift
done
echo "\$1" >>"$work/fetched" || exit 23
case "\$1" in
  https://api.github.com/repos/nickderobertis/skilltest/releases/latest) file="$work/latest.json" ;;
  *) file="$work/release/\${1#https://github.com/nickderobertis/skilltest/releases/download/}" ;;
esac
[ -f "\$file" ] || exit 22
if [ -n "\$dest" ]; then cp "\$file" "\$dest" || exit 23; else cat "\$file" || exit 23; fi
EOF
  chmod +x "$bin/uname" "$bin/sysctl" "$bin/curl" || fail "could not make the host doubles in $bin executable; check that $work is on a filesystem that honors chmod, or run this test from a POSIX checkout"
}

# Runs the installer on the host host() last set up, into a fresh directory
# (or into $into, as the caller prepared it), at $tag (unset: v1.2.3; empty:
# no SKILLTEST_VERSION, so the installer asks the API double for the latest).
install_on() {
  { : >"$work/out" && : >"$work/fetched" && rm -rf "$work/dest"; } || fail "could not reset $work; check that it is writable"
  PATH="$bin:$PATH" SKILLTEST_VERSION="${tag-v1.2.3}" SKILLTEST_INSTALL_DIR="${into:-$work/dest}" sh scripts/install.sh >"$work/out" 2>&1
}

# $1 = what the host is, $2 = the target it must install, $3.. = host().
expect_install() {
  local what="$1" target="$2"
  shift 2
  host "$@"
  install_on || fail "the installer failed on $what; fix detect_target in scripts/install.sh"
  [ "$("$work/dest/skilltest")" = "skilltest 1.2.3 $target" ] ||
    fail "the installer put something other than the $target release binary in place on $what; fix the target it resolves in scripts/install.sh"
}

expect_install "x86_64 Linux" x86_64-unknown-linux-gnu Linux x86_64 ""
expect_install "aarch64 Linux" aarch64-unknown-linux-gnu Linux aarch64 ""
expect_install "Apple Silicon macOS" aarch64-apple-darwin Darwin arm64 0
expect_install "a Rosetta shell on Apple Silicon macOS" aarch64-apple-darwin Darwin x86_64 1

host Darwin x86_64 0
if install_on; then
  fail "the installer succeeded on Intel macOS, which no release ships a binary for; restore its Intel macOS refusal in scripts/install.sh"
fi
grep -Fq "Intel macOS (x86_64) is no longer supported" "$work/out" ||
  fail "the installer refused Intel macOS without saying it is no longer supported; restore that message in scripts/install.sh"
[ ! -s "$work/fetched" ] || fail "the installer fetched $(head -1 "$work/fetched") on Intel macOS before refusing; refuse in detect_target, before any download"
[ ! -e "$work/dest/skilltest" ] || fail "the installer left a binary behind on Intel macOS; refuse before installing anything"

# Checksum names: each declared name alone is enough, and the installer asks
# for no checksum name the declaration does not state.
target=x86_64-unknown-linux-gnu
checksum_names "$target"
[ "${#names[@]}" -eq 2 ] && [ "${names[0]}" = "skilltest-$target.tar.gz.sha256" ] && [ "${names[1]}" = "skilltest-$target.sha256" ] ||
  fail "scripts/release-checksums.txt declares ${names[*]}, not the agreed skilltest-$target.tar.gz.sha256 and skilltest-$target.sha256 that install.sh fetches; restore the declaration, or change install.sh with it"
host Linux x86_64 ""
for i in "${!names[@]}"; do
  tag="v0.0.$((i + 1))"
  publish "$tag" "$target" "${names[$i]}"
  install_on || fail "the installer failed on a release offering only ${names[$i]}; fetch that name in scripts/install.sh"
  [ "$("$work/dest/skilltest")" = "skilltest 1.2.3 $target" ] ||
    fail "the installer put something other than the release binary in place from a release offering only ${names[$i]}"
  while read -r url; do
    case "${url##*/}" in "skilltest-$target.tar.gz" | "${names[0]}" | "${names[1]}") ;;
    *) fail "the installer fetched $url, which is not the archive or a declared checksum name; fix scripts/install.sh's checksum names" ;;
    esac
  done <"$work/fetched"

  tag="v0.1.$((i + 1))"
  publish "$tag" "$target"
  printf '%064d  skilltest-%s.tar.gz\n' 0 "$target" >"$work/release/$tag/${names[$i]}" ||
    fail "could not write a wrong ${names[$i]}; check that $work is writable"
  if install_on; then fail "the installer accepted an archive its ${names[$i]} does not match; restore the checksum comparison in scripts/install.sh"; fi
  grep -Fq "checksum mismatch for skilltest-$target.tar.gz (its ${names[$i]} says" "$work/out" ||
    fail "the installer refused a wrong ${names[$i]} without naming it; restore the mismatch message in scripts/install.sh"
  [ ! -e "$work/dest/skilltest" ] || fail "the installer placed a binary whose ${names[$i]} does not match"
done

tag=v0.1.9
publish "$tag" "$target"
: >"$work/release/$tag/${names[0]}" || fail "could not write an empty ${names[0]}; check that $work is writable"
if install_on; then fail "the installer accepted an empty ${names[0]}; it must refuse a checksum it cannot read a digest from"; fi
grep -Fq "${names[0]} from release $tag is empty" "$work/out" ||
  fail "the installer refused an empty ${names[0]} without naming it; restore that message in scripts/install.sh"

tag=v0.2.0
publish "$tag" "$target"
if install_on; then fail "the installer installed from a release offering no checksum; it must refuse an archive it cannot verify"; fi
grep -Fq "neither checksum ${names[0]} nor ${names[1]}" "$work/out" ||
  fail "the installer refused a release with no checksum without naming the checksum it looked for; restore that message in scripts/install.sh"
[ ! -e "$work/dest/skilltest" ] || fail "the installer placed an unverified binary from a release offering no checksum"

# An archive its checksum matches but tar cannot unpack: a truncated upload
# the release checksummed as it was.
tag=v0.3.0
mkdir -p "$work/release/$tag" || fail "could not create $work/release/$tag; check that $work is writable"
(cd "$work/release/$tag" && printf 'not a gzip stream\n' >"skilltest-$target.tar.gz" &&
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "skilltest-$target.tar.gz"; else shasum -a 256 "skilltest-$target.tar.gz"; fi >"${names[0]}") ||
  fail "could not publish an unextractable archive with its checksum; check that $work is writable"
if install_on; then fail "the installer succeeded on an archive tar cannot unpack; stop on a failed extraction in scripts/install.sh"; fi
grep -Fq "could not unpack skilltest-$target.tar.gz from release $tag" "$work/out" ||
  fail "the installer failed on an unextractable archive without naming it; restore the unpack message in scripts/install.sh"
[ ! -e "$work/dest/skilltest" ] || fail "the installer placed a binary from an archive it could not unpack"

# An archive that unpacks but holds no skilltest binary.
tag=v0.3.1
mkdir -p "$work/release/$tag" "$work/empty-src" || fail "could not create $work/release/$tag; check that $work is writable"
(: >"$work/empty-src/README" && cd "$work/release/$tag" && tar -czf "skilltest-$target.tar.gz" -C "$work/empty-src" README &&
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "skilltest-$target.tar.gz"; else shasum -a 256 "skilltest-$target.tar.gz"; fi >"${names[0]}") ||
  fail "could not publish an archive without a binary; check that $work is writable"
if install_on; then fail "the installer succeeded on an archive holding no skilltest binary; stop when the binary is missing in scripts/install.sh"; fi
grep -Fq "did not contain a 'skilltest' binary; report the release" "$work/out" ||
  fail "the installer refused an archive without a binary but named no next action; restore that message in scripts/install.sh"

# A release that does not exist: the download fails, and the message says what to check.
tag=v9.9.9
if install_on; then fail "the installer succeeded on a release that serves no archive"; fi
grep -Fq "failed to download https://github.com/nickderobertis/skilltest/releases/download/v9.9.9/skilltest-$target.tar.gz; check your network connection" "$work/out" ||
  fail "the installer failed a download without saying what to check; restore that message in scripts/install.sh"

# The version is a URL path component: anything that is not a release tag is
# refused before a single fetch, whether the caller set it or the API returned it.
for tag in ../../../evil/v1.2.3 1.2.3 'v1.2.3/../x' latest v1abc.2def.3ghi v1.2 v1.2.3.4 v1..3 v1.2.3- v1.2.3++ v1.2.3-rc+b 'v1.2.3+a b'; do
  if install_on; then fail "the installer accepted SKILLTEST_VERSION=$tag, which is not a release tag; validate it in resolve_version"; fi
  grep -Fq "SKILLTEST_VERSION is \`$tag\`, which is not a release tag" "$work/out" ||
    fail "the installer refused SKILLTEST_VERSION=$tag without naming it as not a release tag; restore that message in scripts/install.sh"
  [ ! -s "$work/fetched" ] || fail "the installer fetched $(head -1 "$work/fetched") for SKILLTEST_VERSION=$tag before refusing it; validate the version before any download"
done
tag=""
printf '{\n  "tag_name": "v1.2.3/../../evil",\n  "name": "x"\n}\n' >"$work/latest.json" || fail "could not write $work/latest.json; check that $work is writable"
if install_on; then fail "the installer accepted a latest-release tag that is not a release tag; validate the fetched tag in resolve_version"; fi
grep -Fq "the latest release's tag_name is \`v1.2.3/../../evil\`, which is not a release tag" "$work/out" ||
  fail "the installer refused a malformed latest-release tag without naming it; restore that message in scripts/install.sh"
[ "$(wc -l <"$work/fetched")" -eq 1 ] || fail "the installer fetched more than the latest-release lookup before refusing its malformed tag"
rm -f "$work/latest.json" || fail "could not remove $work/latest.json; check that $work is writable"
if install_on; then fail "the installer succeeded although the latest release could not be fetched"; fi
grep -Fq "could not fetch the latest release from https://api.github.com/repos/nickderobertis/skilltest/releases/latest; check your network connection, or set SKILLTEST_VERSION" "$work/out" ||
  fail "the installer could not fetch the latest release without naming SKILLTEST_VERSION; restore that message in scripts/install.sh"

# With no SKILLTEST_VERSION the latest release's tag is installed, a prerelease
# tag included, and success is exactly one line whether or not the install
# directory is on PATH.
printf '{\n  "tag_name": "v1.2.4-rc.1",\n  "name": "x"\n}\n' >"$work/latest.json" || fail "could not write $work/latest.json; check that $work is writable"
checksum_names "$target"
publish v1.2.4-rc.1 "$target" "${names[@]}"
install_on || fail "the installer failed to install the latest release the API named; fix resolve_version in scripts/install.sh"
[ "$(cat "$work/out")" = "installed skilltest v1.2.4-rc.1 to $work/dest/skilltest; $work/dest is not on your PATH, so add it to use \`skilltest\` directly" ] ||
  fail "installing off PATH did not print the one installed line carrying the PATH note"
unset tag
saved_path="$PATH"
PATH="$work/dest:$PATH"
install_on || fail "the installer failed with its install directory on PATH"
PATH="$saved_path"
[ "$(cat "$work/out")" = "installed skilltest v1.2.3 to $work/dest/skilltest" ] ||
  fail "installing into a directory on PATH did not print exactly the one installed line"

# An install directory that cannot be created: a regular file is in its way.
: >"$work/blocker" || fail "could not write $work/blocker; check that $work is writable"
into="$work/blocker/bin"
if install_on; then fail "the installer succeeded into $into, under a regular file; stop when the install directory cannot be created"; fi
grep -Fq "could not create $into; set SKILLTEST_INSTALL_DIR to a writable directory" "$work/out" ||
  fail "the installer could not create its install directory without naming SKILLTEST_INSTALL_DIR; restore that message in scripts/install.sh"

# An install directory the binary cannot be written into: read-only, or, for
# a user modes do not bind (root), a directory standing where the binary goes.
into="$work/readonly"
{ mkdir -p "$into" && chmod 0555 "$into"; } || fail "could not prepare a read-only $into; check that $work honors chmod"
if (: >"$into/probe") 2>/dev/null; then
  { rm -f "$into/probe" && mkdir -p "$into/skilltest/skilltest"; } || fail "could not block $into/skilltest with a directory; check that $work is writable"
fi
if install_on; then fail "the installer succeeded into $into, which it cannot write the binary into; stop when both install and its cp fallback fail"; fi
grep -Fq "could not write $into/skilltest; set SKILLTEST_INSTALL_DIR to a writable directory" "$work/out" ||
  fail "the installer could not write its binary without naming SKILLTEST_INSTALL_DIR; restore that message in scripts/install.sh"
chmod 0755 "$into" || fail "could not make $into writable again; delete $work by hand"
unset into

# The tools the installer needs beyond the host doubles, on a PATH of their own,
# so a case can leave one out or put a failing double in front of it.
unset into tag
host Linux x86_64 ""
mkdir -p "$work/tools" "$work/no-transport" "$work/sha256sum-fails" "$work/shasum-fails" || fail "could not create the tool directories; check that $work is writable"
for tool in sh sed awk mktemp rm tar gzip mkdir install cp chmod cat; do
  ln -s "$(command -v "$tool")" "$work/tools/$tool" || fail "could not link $tool into $work/tools; check that it is on PATH"
done
cp "$bin/uname" "$bin/sysctl" "$work/no-transport/" || fail "could not copy the host doubles; check that $work is writable"
printf '#!/bin/sh\nexit 1\n' >"$work/sha256sum-fails/sha256sum" || fail "could not write the failing sha256sum double; check that $work is writable"
printf '#!/bin/sh\nexit 1\n' >"$work/shasum-fails/shasum" || fail "could not write the failing shasum double; check that $work is writable"
chmod +x "$work/sha256sum-fails/sha256sum" "$work/shasum-fails/shasum" || fail "could not make the checksum doubles executable; check that $work honors chmod"

# $1 = the PATH the installer runs with; the rest is extra environment.
install_with_path() {
  local path="$1"
  shift
  { : >"$work/out" && : >"$work/fetched" && rm -rf "$work/dest"; } || fail "could not reset $work; check that it is writable"
  env PATH="$path" SKILLTEST_VERSION="${tag-v1.2.3}" SKILLTEST_INSTALL_DIR="$work/dest" "$@" "$work/tools/sh" scripts/install.sh >"$work/out" 2>&1
}
# $1 = the case, $2 = what the installer must say, $3.. = install_with_path.
expect_refusal() {
  local what="$1" needle="$2"
  shift 2
  if install_with_path "$@"; then fail "the installer succeeded on $what; refuse it in scripts/install.sh"; fi
  grep -Fq "$needle" "$work/out" || fail "the installer refused $what without saying '$needle' (it said: $(cat "$work/out")); restore that message in scripts/install.sh"
  [ ! -e "$work/dest/skilltest" ] || fail "the installer installed a binary on $what"
}

# A checksum that cannot be computed: the tool that failed is named, and a host
# with neither tool is told to install one. Nothing unverified is installed.
expect_refusal "a host whose sha256sum fails" "sha256sum could not read" "$work/sha256sum-fails:$bin:$work/tools"
expect_refusal "a host whose shasum fails" "shasum could not read" "$work/shasum-fails:$bin:$work/tools"
expect_refusal "a host with neither sha256sum nor shasum" "need sha256sum or shasum to verify the download; install one and run the installer again" "$bin:$work/tools"

# No curl and no wget: asking for the latest release names the missing tools.
tag=""
expect_refusal "a host with neither curl nor wget" "need curl or wget to download files; install one and run the installer again" "$work/no-transport:$work/tools"

# A latest-release answer that names no tag.
printf '{\n  "name": "x"\n}\n' >"$work/latest.json" || fail "could not write $work/latest.json; check that $work is writable"
expect_refusal "a latest release without a tag_name" "could not determine the latest release from https://api.github.com/repos/nickderobertis/skilltest/releases/latest; set SKILLTEST_VERSION" "$bin:$PATH"
unset tag

# A scratch directory that cannot be created: a failing mktemp, because macOS's
# falls back to its per-user directory when $TMPDIR names a missing one.
mkdir -p "$work/mktemp-fails" || fail "could not create $work/mktemp-fails; check that $work is writable"
printf '#!/bin/sh\nexit 1\n' >"$work/mktemp-fails/mktemp" || fail "could not write the failing mktemp double; check that $work is writable"
chmod +x "$work/mktemp-fails/mktemp" || fail "could not make the mktemp double executable; check that $work honors chmod"
expect_refusal "a host whose mktemp fails" "could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" "$work/mktemp-fails:$bin:$PATH"

echo "install-test: install.sh installs on Linux and Apple Silicon macOS from either checksum name or the latest release, in one line; refuses a version or fetched tag that is not a release tag before downloading, a missing, wrong or uncomputable checksum, a host without a download tool, an archive, scratch or install directory it cannot use, and Intel macOS"
