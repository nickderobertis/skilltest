#!/usr/bin/env bash
# Test of scripts/verify-release-archive.sh on archives packed here the way
# the stager packs them (binary at the root, every checksum name
# scripts/release-checksums.txt declares beside it), from a stand-in binary:
# green on a good .tar.gz and a good Windows .zip, red with the reason on each
# way a release archive can be wrong.
#
# Quiet on success, one line. On failure it prints what the verifier said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "verify-release-archive-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}
repo="$PWD"

work="$(mktemp -d)" || {
  echo "verify-release-archive-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "verify-release-archive-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "verify-release-archive-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the verifier said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out; rerun scripts/verify-release-archive.sh by hand with the arguments above to see it)" >&2
  fi
  exit 1
}

# $1 = the asset (skilltest-<target>.<tar.gz|zip>), checksummed in the current
# directory under every name scripts/release-checksums.txt declares, the way
# the stager writes them. sha256sum where present, else macOS's shasum.
checksum() {
  local target="${1#skilltest-}" bin=skilltest names name
  case "$1" in *.zip) target="${target%.zip}" bin=skilltest.exe ;; *) target="${target%.tar.gz}" ;; esac
  names="$("$BASH" "$repo/scripts/verify-release-archive.sh" --checksum-names "$target" "$bin")" || return 1
  while read -r name; do
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi >"$name" || return 1
  done <<<"$names"
}

# $1 = target, $2 = bin, $3 = the version the stand-in reports. Packs
# $work/<target>/ the way release.yml publishes it.
pack() {
  local target="$1" bin="$2" dir="$work/$1" asset
  { rm -rf "$dir" "$work/src" && mkdir -p "$dir" "$work/src"; } || fail "could not create $dir; check that $work is writable"
  { printf '#!/bin/sh\necho "skilltest %s"\n' "$3" >"$work/src/$bin" && chmod +x "$work/src/$bin"; } ||
    fail "could not write the stand-in $bin into $work/src; check that $work is writable"
  case "$bin" in
    *.exe)
      asset="skilltest-$target.zip"
      python3 - "$work/src/$bin" "$dir/$asset" "$bin" <<'EOF' || fail "could not zip the stand-in; check that python3 is on PATH"
import sys, zipfile
src, dest, name = sys.argv[1:]
info = zipfile.ZipInfo(name)
info.external_attr = 0o100755 << 16
with open(src, "rb") as f, zipfile.ZipFile(dest, "w") as z:
    z.writestr(info, f.read())
EOF
      ;;
    *)
      asset="skilltest-$target.tar.gz"
      tar -czf "$dir/$asset" -C "$work/src" "$bin" || fail "could not tar the stand-in; check that tar and gzip are on PATH and $work is writable"
      ;;
  esac
  (cd "$dir" && checksum "$asset") || fail "could not checksum $asset; check that sha256sum or shasum is on PATH"
}

# Runs the verifier on $verify_path, a PATH of only the tools it may use.
verify() {
  : >"$work/out" || fail "could not write $work/out to capture the verifier's output; check that $work is writable and has space"
  PATH="$verify_path" "$BASH" scripts/verify-release-archive.sh "$@" >"$work/out" 2>&1
}

# Prints a directory of links to the verifier's tools minus those named. None is
# unzip, which the hosted Windows runner lacks.
tools_without() {
  local dir tool found
  dir="$(mktemp -d "$work/path.XXXXXX")" || fail "could not create a tool directory under $work; check that it is writable"
  for tool in tr rm mkdir cat sed python3 tar gzip sha256sum shasum; do
    case " $* " in *" $tool "*) continue ;; esac
    found="$(type -P "$tool")" || continue
    case "$found" in /*) ;; *) found="$PWD/$found" ;; esac # a PATH entry may be relative
    ln -s "$found" "$dir/$tool" || fail "could not link $tool into $dir; check that $work is writable"
  done
  printf '%s\n' "$dir"
}

all_tools="$(tools_without)"
verify_path="$all_tools"

# $1 = what is wrong, $2 = what the verifier must say, rest = its arguments.
expect_red() {
  local what="$1" says="$2"
  shift 2
  if verify "$@"; then fail "the verifier passed an archive where $what; restore the check in scripts/verify-release-archive.sh that refuses it"; fi
  grep -Fq -- "$says" "$work/out" ||
    fail "the verifier refused an archive where $what, but not for that reason (expected it to say '$says'); fix the branch of scripts/verify-release-archive.sh that now reports it, or this case if it no longer produces that fault"
}

# $1 = what is wrong, $2 = what the verifier must say of the x86_64 Windows .zip
# in $work, whether or not it would go on to run the binary.
expect_zip_red() {
  local mode
  for mode in "" --contents-only; do
    expect_red "$1${mode:+ ($mode)}" "$2" "$work/x86_64-pc-windows-msvc" x86_64-pc-windows-msvc skilltest.exe 1.2.3 ${mode:+"$mode"}
  done
}

# Repacks that .zip with the members given as <name>=<octal unix mode>, each
# holding a stand-in that reports 1.2.3, so only the listing or the mode is wrong.
repack_zip() {
  python3 - "$work/x86_64-pc-windows-msvc/skilltest-x86_64-pc-windows-msvc.zip" "$@" <<'PY' || fail "could not repack the stand-in zip with $*; check that python3 is on PATH and $work is writable"
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for member in sys.argv[2:]:
        name, mode = member.split("=")
        info = zipfile.ZipInfo(name)
        info.create_system = 3
        info.external_attr = int(mode, 8) << 16
        z.writestr(info, "#!/bin/sh\necho skilltest 1.2.3\n")
PY
  (cd "$work/x86_64-pc-windows-msvc" && checksum skilltest-x86_64-pc-windows-msvc.zip) ||
    fail "could not re-checksum the stand-in zip; check that sha256sum or shasum is on PATH"
}

pack x86_64-unknown-linux-gnu skilltest 1.2.3
verify "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3 ||
  fail "the verifier refused a good .tar.gz; fix the check in scripts/verify-release-archive.sh named below, or this test's pack() if release.yml's archive shape changed"

for target in x86_64-pc-windows-msvc aarch64-pc-windows-msvc; do
  pack "$target" skilltest.exe 1.2.3
  for mode in "" --contents-only; do
    verify "$work/$target" "$target" skilltest.exe 1.2.3 ${mode:+"$mode"} ||
      fail "the verifier refused a good $target .zip${mode:+ with $mode}; fix the check in scripts/verify-release-archive.sh named below, or this test's pack() if release.yml's archive shape changed"
  done
done

expect_red "the binary is from another release" "reports 'skilltest 1.2.3', not 'skilltest 1.2.2'" \
  "$work/x86_64-pc-windows-msvc" x86_64-pc-windows-msvc skilltest.exe 1.2.2

pack x86_64-pc-windows-msvc skilltest.exe 1.2.3
printf 'tampered' >>"$work/x86_64-pc-windows-msvc/skilltest-x86_64-pc-windows-msvc.zip" ||
  fail "could not tamper with the stand-in zip; check that $work is writable"
expect_zip_red "the archive does not match its checksum" "checksum mismatch for skilltest-x86_64-pc-windows-msvc.zip"

pack aarch64-pc-windows-msvc skilltest 1.2.3
{
  mv "$work/aarch64-pc-windows-msvc/skilltest-aarch64-pc-windows-msvc.tar.gz" "$work/aarch64-pc-windows-msvc/skilltest-aarch64-pc-windows-msvc.zip" &&
    (cd "$work/aarch64-pc-windows-msvc" && checksum skilltest-aarch64-pc-windows-msvc.zip)
} || fail "could not rename the stand-in tarball as a zip; check that $work is writable"
expect_red "the Windows archive is not a zip" "could not list skilltest-aarch64-pc-windows-msvc.zip" \
  "$work/aarch64-pc-windows-msvc" aarch64-pc-windows-msvc skilltest.exe 1.2.3

# The Windows .zip holds its binary and nothing else, at its root.
repack_zip skilltest=100755
expect_zip_red "the Windows archive holds its binary without .exe" "holds skilltest rather than only skilltest.exe at its root"
repack_zip skilltest.exe=100755 README.md=100644
expect_zip_red "the Windows archive holds a second file" "holds skilltest.exe README.md rather than only skilltest.exe"
repack_zip bin/skilltest.exe=100755
expect_zip_red "the Windows archive holds its binary in a directory" "holds bin/skilltest.exe rather than only skilltest.exe"
repack_zip skilltest.exe=100755 ../escaped=100644
expect_zip_red "the archive carries an entry that escapes its root" "holds skilltest.exe ../escaped rather than only skilltest.exe"
[ ! -e "$work/x86_64-pc-windows-msvc/escaped" ] || fail "the verifier extracted an escaping entry before refusing it; list the archive before extracting it"
repack_zip $'skilltest.exe\n=100755'
expect_zip_red "the binary's name ends in a line break" "holds skilltest.exe\\n rather than only skilltest.exe"

# A root skilltest.exe that is a symlink, a directory by its mode, or a named pipe.
for mode in 120777 040755 010644; do
  repack_zip "skilltest.exe=$mode"
  expect_zip_red "skilltest.exe has the unix mode $mode" "skilltest-x86_64-pc-windows-msvc.zip's skilltest.exe is not a regular file"
done

rm "$work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz.sha256" ||
  fail "could not remove the stand-in checksum; check that $work is writable"
expect_red "the checksum was not uploaded" "has no skilltest-x86_64-unknown-linux-gnu.tar.gz.sha256" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

# Both checksum names ship, each checked against the archive on its own: the
# archive-suffixed one and the skilltest-<target>.sha256 every release before
# #80 published, which install.sh falls back to.
for name in skilltest-x86_64-unknown-linux-gnu.tar.gz.sha256 skilltest-x86_64-unknown-linux-gnu.sha256; do
  pack x86_64-unknown-linux-gnu skilltest 1.2.3
  [ -f "$work/x86_64-unknown-linux-gnu/$name" ] ||
    fail "scripts/release-checksums.txt no longer declares $name, which every release must carry; restore its line"
  rm "$work/x86_64-unknown-linux-gnu/$name" || fail "could not remove the stand-in $name; check that $work is writable"
  expect_red "$name was not staged" "has no $name" \
    "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

  pack x86_64-unknown-linux-gnu skilltest 1.2.3
  printf '%064d  skilltest-x86_64-unknown-linux-gnu.tar.gz\n' 0 >"$work/x86_64-unknown-linux-gnu/$name" ||
    fail "could not write a wrong $name; check that $work is writable"
  expect_red "$name disagrees with the archive" "its $name says $(printf '%064d' 0)" \
    "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

  pack x86_64-unknown-linux-gnu skilltest 1.2.3
  { sed -i.bak 's/  skilltest-x86_64-unknown-linux-gnu.tar.gz$/  skilltest-aarch64-unknown-linux-gnu.tar.gz/' "$work/x86_64-unknown-linux-gnu/$name" &&
    rm "$work/x86_64-unknown-linux-gnu/$name.bak"; } || fail "could not rename the file $name records; check that sed is on PATH and $work is writable"
  expect_red "$name records another archive's name" "$name does not hold the one line" \
    "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3
done

pack x86_64-unknown-linux-gnu skilltest 1.2.3
{ printf '#!/bin/sh\nexit 3\n' >"$work/src/skilltest" && tar -czf "$work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz" -C "$work/src" skilltest &&
  (cd "$work/x86_64-unknown-linux-gnu" && checksum skilltest-x86_64-unknown-linux-gnu.tar.gz); } ||
  fail "could not repack the stand-in as a failing binary; check that tar is on PATH and $work is writable"
expect_red "the binary does not run" "skilltest from skilltest-x86_64-unknown-linux-gnu.tar.gz did not run" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

verify "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3 --contents-only ||
  fail "contents-only verification executed the deliberately failing foreign binary; restore the contents-only early return in verify-release-archive.sh"
grep -Fq 'binary not executed' "$work/out" || fail "contents-only verification claimed execution; restore the verifier's binary-not-executed diagnostic"

expect_red "the binary name escapes the archive" "bin '../skilltest' is neither skilltest nor skilltest.exe" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu ../skilltest 1.2.3

pack x86_64-unknown-linux-gnu skilltest 1.2.3
{ printf 'not a gzip stream' >"$work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz" &&
  (cd "$work/x86_64-unknown-linux-gnu" && checksum skilltest-x86_64-unknown-linux-gnu.tar.gz); } ||
  fail "could not corrupt the stand-in tarball; check that $work is writable"
expect_red "the tarball is corrupt" "could not list skilltest-x86_64-unknown-linux-gnu.tar.gz" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

pack x86_64-unknown-linux-gnu skilltest 1.2.3
{ rm -f "$work/src/skilltest" && ln -s /bin/true "$work/src/skilltest" &&
  tar -czf "$work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz" -C "$work/src" skilltest &&
  (cd "$work/x86_64-unknown-linux-gnu" && checksum skilltest-x86_64-unknown-linux-gnu.tar.gz); } ||
  fail "could not repack the stand-in as a symlink; check that tar is on PATH and $work is writable"
expect_red "the binary is a link to a file outside the archive" "skilltest-x86_64-unknown-linux-gnu.tar.gz's skilltest is not a regular file" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

pack x86_64-unknown-linux-gnu skilltest 1.2.3
expect_red "the archive was never uploaded" "has no skilltest-aarch64-unknown-linux-gnu.tar.gz" \
  "$work/x86_64-unknown-linux-gnu" aarch64-unknown-linux-gnu skilltest 1.2.3

expect_red "the target is not a triple" "target 'x86_64 linux' is not a target triple" \
  "$work/x86_64-unknown-linux-gnu" "x86_64 linux" skilltest 1.2.3

expect_red "the version is not X.Y.Z" "version 'v1.2.3' is not X.Y.Z" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest v1.2.3

pack x86_64-unknown-linux-gnu skilltest 1.2.3
verify_path="$(tools_without sha256sum)"
verify "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3 ||
  fail "the verifier refused a good .tar.gz where only shasum can hash it; fix the shasum fallback in scripts/verify-release-archive.sh"
verify_path="$(tools_without sha256sum shasum)"
expect_red "no checksum tool is on PATH" "shasum could not hash $work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz, and sha256sum is not on PATH" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

pack x86_64-pc-windows-msvc skilltest.exe 1.2.3
verify_path="$(tools_without python3)"
expect_red "python3 is not on PATH" "python3 is not on PATH, so skilltest-x86_64-pc-windows-msvc.zip cannot be opened" \
  "$work/x86_64-pc-windows-msvc" x86_64-pc-windows-msvc skilltest.exe 1.2.3
verify_path="$all_tools"

python3 - "$work/x86_64-pc-windows-msvc/skilltest-x86_64-pc-windows-msvc.zip" <<'PY' || fail "could not corrupt the stand-in zip; check that python3 is on PATH and $work is writable"
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("skilltest.exe", "#!/bin/sh\necho skilltest 1.2.3\n")
data = bytearray(open(sys.argv[1], "rb").read())
at = data.index(b"echo skilltest")
data[at] ^= 0xFF
open(sys.argv[1], "wb").write(bytes(data))
PY
(cd "$work/x86_64-pc-windows-msvc" && checksum skilltest-x86_64-pc-windows-msvc.zip) ||
  fail "could not re-checksum the stand-in zip; check that sha256sum or shasum is on PATH"
expect_zip_red "the zip lists cleanly but its member is corrupt" "could not extract skilltest-x86_64-pc-windows-msvc.zip"
grep -Fq "Bad CRC-32" "$work/out" || fail "the verifier did not say what is wrong with the corrupt member; let zip_archive's reason through"

pack x86_64-unknown-linux-gnu skilltest 1.2.3
python3 - "$work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz" <<'PY' || fail "could not write the stand-in hard-link tarball; check that python3 is on PATH and $work is writable"
import sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    link = tarfile.TarInfo("skilltest")
    link.type = tarfile.LNKTYPE
    link.linkname = "absent"
    t.addfile(link)
PY
(cd "$work/x86_64-unknown-linux-gnu" && checksum skilltest-x86_64-unknown-linux-gnu.tar.gz) ||
  fail "could not re-checksum the stand-in tarball; check that sha256sum or shasum is on PATH"
expect_red "the tarball lists cleanly but cannot be extracted" "could not extract skilltest-x86_64-unknown-linux-gnu.tar.gz" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

# Unreadable and unwritable files stop nothing for root, so these cases need
# an ordinary user, as every CI runner and a developer's shell are.
uid="$(id -u)" || fail "could not read this user's id, so the unreadable-file cases cannot be chosen; check that id is on PATH"
if [ "$uid" != 0 ]; then
  pack x86_64-unknown-linux-gnu skilltest 1.2.3
  chmod 000 "$work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz" || fail "could not make the stand-in tarball unreadable; check that $work is on a filesystem that honors chmod, or run this test from a POSIX checkout"
  expect_red "the archive cannot be read" "could not hash $work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz" \
    "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

  pack x86_64-unknown-linux-gnu skilltest 1.2.3
  chmod 000 "$work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz.sha256" || fail "could not make the stand-in checksum unreadable; check that $work is on a filesystem that honors chmod, or run this test from a POSIX checkout"
  expect_red "the checksum cannot be read" "could not read $work/x86_64-unknown-linux-gnu/skilltest-x86_64-unknown-linux-gnu.tar.gz.sha256" \
    "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3

  pack x86_64-unknown-linux-gnu skilltest 1.2.3
  chmod 555 "$work/x86_64-unknown-linux-gnu" || fail "could not make the stand-in download directory read-only; check that $work is on a filesystem that honors chmod, or run this test from a POSIX checkout"
  expect_red "the download directory is read-only" "could not prepare $work/x86_64-unknown-linux-gnu/extracted" \
    "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest 1.2.3
  chmod 755 "$work/x86_64-unknown-linux-gnu" || fail "could not make $work/x86_64-unknown-linux-gnu writable again; delete it by hand"
fi

pack x86_64-unknown-linux-gnu skilltest 1.2.3
expect_red "it was called without a version" "usage: verify-release-archive.sh" \
  "$work/x86_64-unknown-linux-gnu" x86_64-unknown-linux-gnu skilltest

# The products aggregation each release job's publish phase runs: a staged
# release-products directory, one archive per declared platform.
declared="$(python3 -c '
import tomllib
for p in tomllib.load(open("release-platforms.toml", "rb"))["platform"]:
    print(p["target"], p["bin"])
')" || fail "could not read release-platforms.toml; check that python3 (3.11+) is on PATH"
stage_products() {
  local target bin
  rm -rf "$work/products" || fail "could not clear $work/products; check its permissions"
  while read -r target bin; do
    pack "$target" "$bin" 1.2.3
    { mkdir -p "$work/products" && mv "$work/$target" "$work/products/$target"; } ||
      fail "could not stage $target into $work/products; check that $work is writable"
  done <<<"$declared"
}
aggregate() {
  : >"$work/out" || fail "could not write $work/out; check that $work is writable"
  "$BASH" scripts/verify-staged-archives.sh "$@" >"$work/out" 2>&1
}
expect_aggregate_red() {
  local what="$1" says="$2"
  shift 2
  if aggregate "$@"; then fail "the aggregation passed products where $what; restore the check in scripts/verify-staged-archives.sh that refuses it"; fi
  grep -Fq -- "$says" "$work/out" ||
    fail "the aggregation refused products where $what, but not for that reason (expected it to say '$says'); fix the branch of scripts/verify-staged-archives.sh that now reports it, or this case if it no longer produces that fault"
}

stage_products
aggregate "$work/products" 1.2.3 ||
  fail "the aggregation refused a complete staged products directory; fix scripts/verify-staged-archives.sh"
grep -Fq "$(wc -l <<<"$declared" | tr -d ' ') declared archives verified" "$work/out" ||
  fail "the aggregation did not verify every declared platform's archive; it must read every [[platform]] in release-platforms.toml"

# The build-windows job's aggregation runs Windows' python3, whose printed lines
# end in CRLF; a sitecustomize gives this host's python3 that line ending, and
# the Windows targets, whose binary name is the last field read, still verify.
{ mkdir -p "$work/crlf" && printf 'import sys\nsys.stdout.reconfigure(newline="\\r\\n")\n' >"$work/crlf/sitecustomize.py"; } ||
  fail "could not write the CRLF sitecustomize into $work/crlf; check that $work is writable"
[ "$(PYTHONPATH="$work/crlf" python3 -c 'print("x")' | od -An -c | tr -d ' \n')" = 'x\r\n' ] ||
  fail "the sitecustomize in $work/crlf did not make python3 print CRLF lines, so this case would not stand in for Windows; check that python3 imports sitecustomize from PYTHONPATH"
windows="$(awk '$2 == "skilltest.exe" { print $1 }' <<<"$declared")"
[ -n "$windows" ] || fail "release-platforms.toml declares no skilltest.exe platform, so the Windows aggregation case has nothing to check"
mkdir -p "$work/windows-products" || fail "could not create $work/windows-products; check that $work is writable"
for target in $windows; do
  cp -R "$work/products/$target" "$work/windows-products/" || fail "could not stage $target into $work/windows-products; check that $work is writable"
done
# shellcheck disable=SC2086 # one argument per declared Windows target
PYTHONPATH="$work/crlf" aggregate "$work/windows-products" 1.2.3 $windows ||
  fail "the aggregation refused the Windows archives when python3 prints CRLF lines (it said: $(cat "$work/out")); write scripts/verify-staged-archives.sh's platform list with bare LF line endings"

rm -rf "$work/products/aarch64-apple-darwin" || fail "could not remove a staged target; check $work's permissions"
expect_aggregate_red "a declared platform was never staged" "has no aarch64-apple-darwin directory" "$work/products" 1.2.3

stage_products
printf 'tampered' >>"$work/products/aarch64-pc-windows-msvc/skilltest-aarch64-pc-windows-msvc.zip" ||
  fail "could not tamper with the staged zip; check that $work is writable"
expect_aggregate_red "a staged archive is corrupt" "checksum mismatch for skilltest-aarch64-pc-windows-msvc.zip" "$work/products" 1.2.3
grep -Fq "staged aarch64-pc-windows-msvc archive failed verification" "$work/out" ||
  fail "the aggregation did not name the target whose archive failed; restore the target in scripts/verify-staged-archives.sh's verification-failure message"

stage_products
expect_aggregate_red "it was called without a version" "usage: verify-staged-archives.sh" "$work/products"

# --list-assets names exactly each declared archive and its checksum, which
# release.yml uploads; an undeclared asset staged beside them is refused.
"$BASH" scripts/verify-staged-archives.sh "$work/products" 1.2.3 --list-assets >"$work/out" 2>"$work/err" ||
  fail "the aggregation refused complete products when listing assets ($(cat "$work/err")); fix the --list-assets branch of scripts/verify-staged-archives.sh"
# The agreed asset set, written out here rather than read from
# scripts/release-checksums.txt, so a declaration that drifts from it fails.
expected_assets="$(while read -r target bin; do
  case "$bin" in *.exe) asset="skilltest-$target.zip" ;; *) asset="skilltest-$target.tar.gz" ;; esac
  printf '%s\n%s\n%s\n' "$work/products/$target/$asset" "$work/products/$target/$asset.sha256" "$work/products/$target/skilltest-$target.sha256"
done <<<"$declared")"
[ "$(sort "$work/out")" = "$(sort <<<"$expected_assets")" ] ||
  fail "--list-assets did not print exactly the declared archives and checksums, so release.yml would upload the wrong set; compare $work/out with release-platforms.toml and fix the asset list built in scripts/verify-staged-archives.sh"

# A declaration whose target could escape products/ is refused before any path
# is built: the scripts run from a scratch tree holding that declaration.
{ mkdir -p "$work/tree/scripts" && cp scripts/verify-staged-archives.sh scripts/verify-release-archive.sh scripts/release-checksums.txt "$work/tree/scripts/" &&
  printf '[[platform]]\ntarget = "../escape"\nbin = "skilltest"\n' >"$work/tree/release-platforms.toml"; } ||
  fail "could not build the scratch declaration tree; check that $work is writable"
: >"$work/out" || fail "could not write $work/out; check that $work is writable"
if "$BASH" "$work/tree/scripts/verify-staged-archives.sh" "$work/products" 1.2.3 >"$work/out" 2>&1; then
  fail "the aggregation accepted a declared target that is not a target triple; restore the platform validation in scripts/verify-staged-archives.sh"
fi
grep -Fq "invalid or duplicate target '../escape'" "$work/out" ||
  fail "the aggregation refused a malformed declaration without naming it; restore the target check's message in scripts/verify-staged-archives.sh"

# A missing checksum declaration is named rather than read as no checksums.
{ rm "$work/tree/scripts/release-checksums.txt" && : >"$work/out"; } || fail "could not remove the scratch checksum declaration; check that $work is writable"
if "$BASH" "$work/tree/scripts/verify-release-archive.sh" --checksum-names x86_64-unknown-linux-gnu skilltest >"$work/out" 2>&1; then
  fail "the verifier accepted a tree with no scripts/release-checksums.txt"
fi
grep -Fq "could not read $work/tree/scripts/release-checksums.txt" "$work/out" ||
  fail "the verifier did not name the checksum declaration it could not read; restore that message in scripts/verify-release-archive.sh"

# A checksum declaration that could escape the archive's directory, names one
# file twice, or names none is refused by both of its readers (the verifier
# and the stager) before any path is built from it.
cp scripts/stage-and-verify-release-product.py "$work/tree/scripts/" || fail "could not copy the stager into the scratch tree; check that $work is writable"
for bad in '../{asset}.sha256' '{asset}.sha256
{asset}.sha256' '{asset}.{version}.sha256' '# no names'; do
  printf '%s\n' "$bad" >"$work/tree/scripts/release-checksums.txt" || fail "could not write the scratch checksum declaration; check that $work is writable"
  : >"$work/out" || fail "could not write $work/out; check that $work is writable"
  if "$BASH" "$work/tree/scripts/verify-release-archive.sh" --checksum-names x86_64-unknown-linux-gnu skilltest >"$work/out" 2>&1; then
    fail "the verifier accepted the checksum declaration '$bad'; restore the name validation in scripts/verify-release-archive.sh"
  fi
  grep -Eq "not a skilltest-\*\.sha256 file name|twice for x86_64-unknown-linux-gnu|names no checksum file" "$work/out" ||
    fail "the verifier refused the checksum declaration '$bad' without naming why"
  python3 -I - "$work/tree" >"$work/out" 2>&1 <<'STAGER' || fail "the stager accepted the checksum declaration '$bad'; restore the name validation in scripts/stage-and-verify-release-product.py"
import importlib.util, os, sys
os.chdir(sys.argv[1])
spec = importlib.util.spec_from_file_location("stager", "scripts/stage-and-verify-release-product.py")
stager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stager)
platform = stager.Platform.parse({"target": "x86_64-unknown-linux-gnu", "runner": "ubuntu-latest", "job": "build-linux", "bin": "skilltest",
    "wheel_tag": "manylinux_2_17_x86_64", "npm_package": "@skill-test/cli-linux-x64", "npm_dir": "cli-linux-x64"})
try:
    stager.checksum_names(platform)
except ValueError as error:
    print(error)
    sys.exit(0 if "checksum" in str(error) else 1)
sys.exit(1)
STAGER
done

rm "$work/products/aarch64-pc-windows-msvc/skilltest-aarch64-pc-windows-msvc.sha256" ||
  fail "could not remove a staged checksum; check that $work is writable"
expect_aggregate_red "a declared platform's legacy checksum was not staged" "has no skilltest-aarch64-pc-windows-msvc.sha256" "$work/products" 1.2.3 --list-assets

stage_products
cp "$work/products/aarch64-apple-darwin/skilltest-aarch64-apple-darwin.sha256" "$work/products/aarch64-apple-darwin/skilltest-x86_64-apple-darwin.sha256" ||
  fail "could not stage an undeclared checksum; check that $work is writable"
expect_aggregate_red "an undeclared checksum was staged" "skilltest-x86_64-apple-darwin.sha256 is not a declared release asset" "$work/products" 1.2.3 --list-assets
rm "$work/products/aarch64-apple-darwin/skilltest-x86_64-apple-darwin.sha256" ||
  fail "could not remove the undeclared checksum; check that $work is writable"

cp "$work/products/aarch64-apple-darwin/skilltest-aarch64-apple-darwin.tar.gz" "$work/products/aarch64-apple-darwin/skilltest-x86_64-apple-darwin.tar.gz" ||
  fail "could not stage an undeclared archive; check that $work is writable"
expect_aggregate_red "an undeclared archive was staged" "skilltest-x86_64-apple-darwin.tar.gz is not a declared release asset" "$work/products" 1.2.3 --list-assets

echo "verify-release-archive-test: the verifier passes good .tar.gz and Windows .zip archives with both checksum names and refuses each way one can be wrong; the products aggregation verifies and lists every declared platform's three assets"
