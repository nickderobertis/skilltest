#!/usr/bin/env bash
# Run the install command README.md documents, exactly as written, and prove the
# binary it installs runs. Only the download transport is doubled: `curl` serves
# this checkout's scripts/install.sh for the raw.githubusercontent.com URL the
# command names, and a release packed from the given binary for the GitHub
# release URLs, because no published release holds the commit under test.
#
#   scripts/smoke-readme-install.sh <target-triple> <skilltest-binary>
#
# Quiet on success, one line.
set -euo pipefail

target="${1:-}"
cli="${2:-}"
if [ "$#" -ne 2 ] || [ -z "$target" ] || [ ! -f "$cli" ]; then
  echo "usage: scripts/smoke-readme-install.sh <target-triple> <skilltest-binary> (the binary must exist; build it with \`bunx nx run skilltest-cli:build\`)" >&2
  exit 2
fi
case "$target" in
  *[!0-9A-Za-z_.-]*)
    echo "smoke-readme-install: \`$target\` is not a target triple; pass the host \`rustc -vV\` reports" >&2
    exit 2
    ;;
esac
cli_dir="$(cd "$(dirname "$cli")" && pwd)" || {
  echo "smoke-readme-install: cannot resolve $cli; pass the path of the built skilltest binary" >&2
  exit 2
}
cli="$cli_dir/${cli##*/}"
cd "$(dirname "$0")/.." || {
  echo "smoke-readme-install: cannot enter the repository root above $0; run it from a complete checkout" >&2
  exit 2
}

fail() {
  echo "smoke-readme-install: $1" >&2
  exit 1
}

repo="nickderobertis/skilltest"
command="$(grep -m1 -E "^curl .*raw\.githubusercontent\.com/$repo/.*/scripts/install\.sh \| sh\$" README.md)" ||
  fail "README.md no longer documents a \`curl … scripts/install.sh | sh\` install command; restore it, or update this smoke to the command it documents now"
version="$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -1)" || version=""
[ -n "$version" ] || fail "no version in Cargo.toml's [workspace.package]; restore the manifest from git"

work="$(mktemp -d)" || fail "cannot create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space"
trap 'rm -rf "$work" || echo "smoke-readme-install: could not remove $work; delete it by hand" >&2' EXIT

release="$work/release/v$version"
asset="skilltest-$target.tar.gz"
mkdir -p "$release" "$work/pack" "$work/bin" || fail "cannot create the stand-in release under $work; check that it is writable"
cp "$cli" "$work/pack/skilltest" || fail "cannot copy $cli into $work/pack; check free space"
tar -czf "$release/$asset" -C "$work/pack" skilltest || fail "cannot pack $asset; check that tar is on PATH"
(cd "$release" && if command -v sha256sum >/dev/null 2>&1; then sha256sum "$asset"; else shasum -a 256 "$asset"; fi >"$asset.sha256") ||
  fail "cannot checksum $asset; check that sha256sum or shasum is on PATH"
printf '{"tag_name": "v%s"}\n' "$version" >"$work/latest.json" || fail "cannot write $work/latest.json; check that $work is writable"

# llmlint: ignore-block[e2e_not_mocked] Doubles only the download transport: the documented command, the installer it pipes into `sh`, the archive, its checksum and the installed binary are all real. A pull request's commit has no published release to fetch, so the URLs are served from this checkout and build instead.
cat >"$work/bin/curl" <<EOF || fail "cannot write the curl double into $work/bin; check that $work is writable"
#!/bin/sh
dest=""
while [ "\$#" -gt 1 ]; do
  case "\$1" in -o) dest="\$2"; shift ;; esac
  shift
done
case "\$1" in
  https://raw.githubusercontent.com/$repo/*/scripts/install.sh) file="$PWD/scripts/install.sh" ;;
  https://api.github.com/repos/$repo/releases/latest) file="$work/latest.json" ;;
  https://github.com/$repo/releases/download/*) file="$work/release/\${1#https://github.com/$repo/releases/download/}" ;;
  *) echo "curl double: unexpected URL \$1" >&2; exit 22 ;;
esac
[ -f "\$file" ] || exit 22
if [ -n "\$dest" ]; then cp "\$file" "\$dest" || exit 23; else cat "\$file" || exit 23; fi
EOF
# llmlint: ignore-end[e2e_not_mocked]
chmod +x "$work/bin/curl" || fail "cannot make the curl double executable; check that $work honors chmod"

out="$(PATH="$work/bin:$PATH" SKILLTEST_INSTALL_DIR="$work/installed" sh -c "$command" 2>&1)" || {
  printf '%s\n' "$out" >&2
  fail "the README's install command failed (its output is above); fix scripts/install.sh or the command README.md documents"
}
reported="$("$work/installed/skilltest" --version 2>&1)" ||
  fail "the installed binary did not run: $reported; rebuild it with \`bunx nx run skilltest-cli:build\`"
case "$reported" in
  *"$version"*) ;;
  *) fail "the installed binary reports \`$reported\`, not version $version; check that install.sh installs the archive it downloaded" ;;
esac

echo "readme install smoke ($target): \`$command\` installed skilltest $version"
