#!/usr/bin/env bash
# Test of where scripts/build-python-wheel.sh and scripts/build-python-dist.sh
# write, from a scratch checkout with `uv` and `uvx` doubled: an absolute
# out-dir, POSIX or a Windows drive-letter one as Git Bash on Windows hands it
# over, is used as given, and only a relative one is joined onto the
# repository root. A Windows release once failed joining D:\a\... onto it.
#
# Quiet on success, one line. On failure it prints what the script said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "build-python-wheel-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}

work="$(mktemp -d)" || {
  echo "build-python-wheel-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "build-python-wheel-test: could not remove $work; delete it by hand" >&2' EXIT
repo="$work/repo" calls="$work/calls"

fail() {
  echo "build-python-wheel-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the script said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  if [ -s "$calls" ]; then
    echo "  the uv calls it made (cwd|args):" >&2
    cat "$calls" >&2 || echo "  (unreadable: $calls)" >&2
  fi
  echo "  fix the out-dir handling in scripts/build-python-wheel.sh or build-python-dist.sh (or this test, if the contract changed on purpose), then rerun just release-targets-check" >&2
  exit 1
}

{ mkdir -p "$repo/scripts" "$repo/sdks/python" "$work/bin" "$work/binaries/skilltest-x86_64-pc-windows-msvc" &&
  cp scripts/build-python-wheel.sh scripts/build-python-dist.sh "$repo/scripts/" &&
  printf 'binary\n' >"$work/skilltest.exe" &&
  cp "$work/skilltest.exe" "$work/binaries/skilltest-x86_64-pc-windows-msvc/"; } ||
  fail "could not stage the scratch checkout in $work; check that \$TMPDIR is writable"

# `uv build` records its working directory and arguments, and writes what it was
# asked for into --out-dir. On Linux a drive-letter path is a relative name, so
# the double resolves it from the repository root, where the script then looks.
cat >"$work/bin/uv" <<EOF || fail "could not write the uv double"
#!/usr/bin/env bash
set -euo pipefail
printf '%s|%s\n' "\$PWD" "\$*" >>"$calls"
out=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --out-dir) out="\$2"; shift ;; esac
  shift
done
case "\$out" in /*) ;; *) out="$repo/\$out" ;; esac
mkdir -p "\$out"
: >"\$out/skilltest_sdk-0.0.0-py3-none-any.whl"
EOF
# `uvx wheel tags --platform-tag <tag> --remove <wheel>` renames the wheel to its tag.
cat >"$work/bin/uvx" <<'EOF' || fail "could not write the uvx double"
#!/usr/bin/env bash
set -euo pipefail
wheel="${*: -1}" tag=""
while [ "$#" -gt 0 ]; do
  case "$1" in --platform-tag) tag="$2"; shift ;; esac
  shift
done
mv "$wheel" "${wheel%-any.whl}-$tag.whl"
EOF
chmod +x "$work/bin/uv" "$work/bin/uvx" || fail "could not make the doubles executable"
export PATH="$work/bin:$PATH"

out_dirs() { sed -n 's/.*--out-dir \(.*\)$/\1/p' "$calls" | sort -u; }

for given in 'D:\a\skilltest\skilltest\products\x86_64-pc-windows-msvc' \
  'D:/a/skilltest/skilltest/products/x86_64-pc-windows-msvc' \
  "$work/posix/products/x86_64-pc-windows-msvc"; do
  : >"$calls" || fail "could not empty $calls; check that $work is writable"
  bash "$repo/scripts/build-python-wheel.sh" x86_64-pc-windows-msvc "$work/skilltest.exe" "$given" >"$work/out" 2>&1 ||
    fail "build-python-wheel.sh failed for the absolute out-dir $given"
  [ "$(out_dirs)" = "$given" ] ||
    fail "build-python-wheel.sh handed uv the out-dir '$(out_dirs)' for the absolute '$given'; it must use it as given"
  [ "$(cat "$work/out")" = "built $given/skilltest_sdk-0.0.0-py3-none-win_amd64.whl" ] ||
    fail "build-python-wheel.sh did not name the wheel it built under $given"

  : >"$calls" || fail "could not empty $calls; check that $work is writable"
  bash "$repo/scripts/build-python-dist.sh" "$work/binaries" "$given" >"$work/out" 2>&1 ||
    fail "build-python-dist.sh failed for the absolute out-dir $given"
  [ "$(out_dirs)" = "$given" ] ||
    fail "build-python-dist.sh handed uv the out-dir '$(out_dirs)' for the absolute '$given'; it must use it as given"
  grep -qF "in $given (no binary" "$work/out" || fail "build-python-dist.sh did not name $given as where it built"
done

# A relative out-dir is joined onto the repository root, which the script runs from.
: >"$calls" || fail "could not empty $calls; check that $work is writable"
(cd "$work" && bash "$repo/scripts/build-python-wheel.sh" x86_64-pc-windows-msvc "$work/skilltest.exe" relative/dist) >"$work/out" 2>&1 ||
  fail "build-python-wheel.sh failed for a relative out-dir"
[ "$(out_dirs)" = "$repo/relative/dist" ] ||
  fail "build-python-wheel.sh handed uv the out-dir '$(out_dirs)' for 'relative/dist'; it must join it onto $repo"

echo "build-python-wheel-test: absolute out-dirs (POSIX and drive-letter) used as given"
