#!/usr/bin/env bash
# Test of scripts/install-release-plz.sh from a scratch clone, against a local
# release directory (file://) in place of release-plz's GitHub Releases and a
# doubled `uname`: it installs the pinned version once and prints its path,
# reuses a PATH release-plz that already is that version, and names a failed
# download, a binary of another version, a malformed pin, an unsupported host
# and an invalid invocation.
#
# Quiet on success, one line. On failure it prints what the script said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "install-release-plz-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}

work="$(mktemp -d)" || {
  echo "install-release-plz-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "install-release-plz-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "install-release-plz-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the script said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  echo "  fix scripts/install-release-plz.sh (or this test, if the contract changed on purpose), then rerun just release-targets-check" >&2
  exit 1
}

pin=9.8.7
triple=x86_64-unknown-linux-gnu
releases="$work/releases"

# A release asset whose binary reports $1 as its version, under release $pin.
publish() {
  local stage="$work/stage"
  { rm -rf "$stage" && mkdir -p "$stage" "$releases/release-plz-v$pin" &&
    printf '#!/bin/sh\necho "release-plz %s"\n' "$1" >"$stage/release-plz" && chmod +x "$stage/release-plz" &&
    tar -czf "$releases/release-plz-v$pin/release-plz-$triple.tar.gz" -C "$stage" release-plz; } ||
    fail "could not build the release asset double; check that $work is writable and tar is on PATH"
}

# A fresh clone holding the script and a pin file whose release-plz line is $1.
clone() {
  { rm -rf "$work/repo" && mkdir -p "$work/repo/scripts" "$work/repo/.github" &&
    cp scripts/install-release-plz.sh "$work/repo/scripts/" &&
    printf 'just=1.0.0\n%s\n' "$1" >"$work/repo/.github/ci-tool-versions"; } ||
    fail "could not stage the scratch clone; check that $work is writable"
}

mkdir -p "$work/bin" "$work/pinned" || fail "could not create the doubles' directories; check that $work is writable"
cat >"$work/bin/uname" <<'EOF' || fail "could not write the uname double; check that $work is writable"
#!/bin/sh
case "$1" in
  -s) echo "${UNAME_S:-Linux}" ;;
  -m) echo "${UNAME_M:-x86_64}" ;;
esac
EOF
{ printf '#!/bin/sh\necho "release-plz %s"\n' "$pin" >"$work/pinned/release-plz" &&
  chmod +x "$work/bin/uname" "$work/pinned/release-plz"; } ||
  fail "could not write the release-plz double; check that $work is writable"

# install [VAR=value...] [-- args...]: runs the staged script, output in $work/out.
install() {
  local env=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    env+=("$1")
    shift
  done
  [ "$#" -eq 0 ] || shift
  env PATH="$work/bin:$PATH" RELEASE_PLZ_DOWNLOAD_BASE="file://$releases" ${env[@]+"${env[@]}"} \
    bash "$work/repo/scripts/install-release-plz.sh" "$@" >"$work/out" 2>&1
}
# $1 = what, $2 = exit status, $3 = what it must say; `install` arguments follow.
refuses() {
  local what="$1" want="$2" needle="$3" status=0
  shift 3
  install "$@" || status=$?
  [ "$status" -eq "$want" ] || fail "$what: expected exit $want, got $status"
  grep -Fq -- "$needle" "$work/out" || fail "$what: it did not say '$needle'"
}

installed="$work/repo/target/tools/release-plz-$pin/release-plz"
publish "$pin"
clone "release-plz=$pin"
install || fail "it did not install the pinned release"
[ "$(cat "$work/out")" = "$installed" ] || fail "it did not print exactly the installed binary's path, $installed"
[ "$("$installed" --version)" = "release-plz $pin" ] || fail "the binary it installed does not run as release-plz $pin"

# Installed once: a later run downloads nothing.
install "RELEASE_PLZ_DOWNLOAD_BASE=file://$work/nowhere" || fail "a second run did not reuse the installed binary"
[ "$(cat "$work/out")" = "$installed" ] || fail "a second run did not print the installed binary's path"

# The pinned version already on PATH is used as it is.
clone "release-plz=$pin"
install "PATH=$work/pinned:$work/bin:$PATH" "RELEASE_PLZ_DOWNLOAD_BASE=file://$work/nowhere" ||
  fail "it did not accept the pinned release-plz already on PATH"
[ "$(cat "$work/out")" = "$work/pinned/release-plz" ] || fail "it did not print the PATH release-plz it reused"
[ ! -e "$work/repo/target" ] || fail "it installed a second copy although PATH had the pinned version"

clone "release-plz=$pin"
refuses "a release with no asset for this host" 1 "could not download file://$work/nowhere/release-plz-v$pin/release-plz-$triple.tar.gz" \
  "RELEASE_PLZ_DOWNLOAD_BASE=file://$work/nowhere"
publish 0.0.1
refuses "an asset holding another version" 1 "does not report 'release-plz $pin'"
refuses "an argument" 2 "it takes no arguments and received 1" -- extra
refuses "a download base that is neither https nor file" 2 "neither an https:// nor a file:/// URL" "RELEASE_PLZ_DOWNLOAD_BASE=http://example.invalid"
refuses "a host release-plz publishes no binary for" 2 "publishes no binary this script knows for Plan9-mips" UNAME_S=Plan9 UNAME_M=mips
clone "release-plz=latest"
refuses "a pin that is not one version" 1 "pins release-plz as 'latest', not one X.Y.Z"
clone "bun=1.0.0"
refuses "a pin file with no release-plz line" 1 "pins release-plz as '', not one X.Y.Z"
clone "release-plz=$pin"$'\n'"release-plz=$pin"
refuses "a pin written twice" 1 "not one X.Y.Z"

echo "install-release-plz-test: installs the pinned release once, reuses one on PATH, and names each failed download, wrong binary, bad pin, unsupported host and invalid invocation"
