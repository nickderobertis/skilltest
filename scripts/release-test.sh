#!/usr/bin/env bash
# Test of scripts/release.sh, the one command each step of release.yml runs,
# from a scratch checkout tagged at its version. The registries, the forge, the
# compilers and the helper scripts it calls are doubled, so each phase is held
# to what it runs, in which order, and what it skips or refuses; `uv build` is
# real, so the publish job's Python packages are the ones a release would
# upload. The helpers themselves are tested beside their own scripts, and the
# real builders in `just release-product-test`.
#
# Quiet on success, one line. On failure it prints what the script said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "release-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}

work="$(mktemp -d)" || {
  echo "release-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "release-test: could not remove $work; delete it by hand" >&2' EXIT
repo="$work/repo" calls="$work/calls" served="$work/served"

fail() {
  echo "release-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the script said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  if [ -s "$calls" ]; then
    echo "  what it ran:" >&2
    cat "$calls" >&2 || echo "  (unreadable: $calls)" >&2
  fi
  echo "  fix scripts/release.sh (or this test, if the contract changed on purpose), then rerun just release-targets-check" >&2
  exit 1
}

# The checkout: release.sh and the identity check it calls, the manifests it
# reads, and the uv workspace `uv build` resolves.
members="$(python3 -c '
import tomllib
with open("pyproject.toml", "rb") as f:
    print("\n".join(tomllib.load(f)["tool"]["uv"]["workspace"]["members"]))
')" || fail "could not read the uv workspace members from pyproject.toml; restore it from git"
member_list=()
while read -r member; do member_list+=("$member"); done <<<"$members"
tracked="$(git ls-files --cached --others --exclude-standard -- Cargo.toml pyproject.toml uv.lock release-platforms.toml \
  scripts/release.sh scripts/check-release-identity.sh \
  sdks/typescript/package.json plugins/vitest/package.json "${member_list[@]}")" ||
  fail "git could not list the files this test stages; repair the checkout (git status)"
while read -r file; do
  { mkdir -p "$repo/$(dirname "$file")" && cp -p "$file" "$repo/$file"; } ||
    fail "could not stage $file into $repo; restore it from git or free space in \$TMPDIR"
done <<<"$tracked"
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' Cargo.toml | head -n 1)" ||
  fail "could not read the workspace version from Cargo.toml; restore it from git"
tag="v$version"

# The helper scripts, each recording its call; $FAILS names one to refuse.
cat >"$work/helper" <<'EOF' || fail "could not write the helper double; check that $work is writable"
#!/usr/bin/env bash
set -euo pipefail
name="$(basename "$0")"
echo "$name $*" >>"$CALLS" || exit 70
if [ "${FAILS:-}" = "$name" ]; then
  echo "$name: refused" >&2
  exit 1
fi
case "$name ${1:-}" in
  "verify-release-archive.sh --checksum-names") echo "skilltest-$2.sha256" ;;
  "verify-staged-archives.sh "*) for target in "${@:4}"; do echo "$1/$target/skilltest-$target.archive"; done ;;
esac
EOF
for name in stage-release-product.sh verify-release-archive.sh verify-staged-archives.sh \
  smoke-python-bundle.sh smoke-npm-bundle.sh await-registry-install.sh; do
  cp "$work/helper" "$repo/scripts/$name" || fail "could not write the $name double; check that $work is writable"
done
cat >"$repo/scripts/stage-and-verify-release-product.py" <<'EOF' || fail "could not write the staged-product checker double; check that $work is writable"
import os, sys
with open(os.environ["CALLS"], "a") as log:
    log.write("stage-and-verify-release-product.py " + " ".join(sys.argv[1:]) + "\n")
if os.environ.get("FAILS") == sys.argv[1]:
    sys.exit("stage-and-verify-release-product.py: refused")
EOF

# The tools on PATH. $SERVED lists what the registries and the forge serve
# (crates, npm, pypi, release); a crate is also served once `cargo publish`
# ran for it, unless NEVER_INDEXED is set. With NPM_SERVED_AT, npm serves only
# once the script has asked `sleep` for that many seconds in all ("never": not
# at all); sleep adds each request to $WAITED and returns at once. Each fails
# loudly (exit 70) when it cannot record.
mkdir -p "$work/bin" || fail "could not create $work/bin; check that $work is writable"
cat >"$work/bin/tool" <<'EOF' || fail "could not write the tool double; check that $work is writable"
#!/usr/bin/env bash
set -euo pipefail
name="$(basename "$0")"
serves() { grep -Fxq -- "$1" "$SERVED"; }
record() { echo "$name $*" >>"$CALLS" || exit 70; }
case "$name ${1:-}" in
  "rustc -vV") echo "host: $HOST_TARGET" ;;
  "uv build") exec "$REAL_UV" "$@" ;;
  "uv venv")
    record "$@"
    venv="${*: -1}"
    interpreter="$venv/bin/python"
    [ -z "${WINDOWS_VENV:-}" ] || interpreter="$venv/Scripts/python.exe"
    mkdir -p "$(dirname "$interpreter")" && ln -s "$(dirname "$0")/python" "$interpreter" || exit 70
    ;;
  "uv pip")
    record "$@"
    serves pypi
    ;;
  "sleep "*)
    waited="$(cat "$WAITED")" && echo "$((waited + $1))" >"$WAITED" || exit 70
    ;;
  "npm view")
    if [ -n "${NPM_SERVED_AT:-}" ]; then
      waited="$(cat "$WAITED")" || exit 70
      [ "$NPM_SERVED_AT" != never ] && [ "$waited" -ge "$NPM_SERVED_AT" ] || exit 1
    else
      serves npm || exit 1
    fi
    echo "${2##*@}"
    ;;
  "npm init") ;;
  "curl "*)
    url="${*: -1}"
    case "$url" in
      https://crates.io/*) serves crates || serves "crate:$(basename "$(dirname "$url")")" ;;
      https://pypi.org/pypi/*)
        serves pypi || exit 22
        printf '{"urls": ['
        sep=""
        read -r -a served_wheels <<<"$WHEELS"
        for wheel in "${served_wheels[@]}"; do printf '%s{"filename": "%s"}' "$sep" "$wheel" && sep=", "; done
        printf ']}\n'
        ;;
      *)
        record "$@"
        serves release
        ;;
    esac
    ;;
  "cargo publish")
    record "$@"
    [ -n "${NEVER_INDEXED:-}" ] || echo "crate:${*: -1}" >>"$SERVED" || exit 70
    ;;
  "bun pm")
    record "$@"
    # What `bun pm pack` leaves: a tarball carrying the package's own manifest.
    staging="$(mktemp -d)" || exit 70
    mkdir "$staging/package" && cp package.json "$staging/package/" || exit 70
    [ -z "${PACKS_VERSION:-}" ] || sed -i.bak "s/\"version\": *\"[^\"]*\"/\"version\": \"$PACKS_VERSION\"/" "$staging/package/package.json" || exit 70
    tar -czf "${*: -1}/packed-0.0.0.tgz" -C "$staging" package/package.json || exit 70
    rm -rf "$staging" || exit 70
    ;;
  *)
    record "$@"
    [ "${FAILS:-}" != "$name" ] || { echo "$name: refused" >&2; exit 1; }
    ;;
esac
EOF
chmod +x "$work/bin/tool" || fail "could not make the tool double executable; check that $work is writable"
for name in rustc uv npm curl cargo bun bunx gh node python just sleep; do
  ln -s tool "$work/bin/$name" || fail "could not link the $name double; check that $work is writable"
done
real_uv="$(command -v uv)" || fail "uv is not on PATH; run just bootstrap"

git_in() { git -C "$repo" -c user.email=test@example.invalid -c user.name=release-test "$@"; }
{ git_in init --quiet && git_in add . && git_in commit --quiet -m "release $version" && git_in tag "$tag"; } >/dev/null ||
  fail "could not create the tagged scratch checkout in $repo; check that git is on PATH"

# The wheel release.sh expects PyPI to serve per declared platform, and a
# staged carrier and wheel for the Linux job, which its build phase leaves.
wheels="$(python3 -c '
import sys, tomllib
with open("release-platforms.toml", "rb") as f:
    tags = [p["wheel_tag"] for p in tomllib.load(f)["platform"]]
print(" ".join(f"skilltest_sdk-{sys.argv[1]}-py3-none-{tag}.whl" for tag in tags))
' "$version")" || fail "could not read the wheel tags from release-platforms.toml; restore it from git"
linux=x86_64-unknown-linux-gnu
{ mkdir -p "$repo/products/$linux" && : >"$repo/products/$linux/skill-test-cli-linux-x64-$version.tgz" &&
  : >"$repo/products/$linux/skilltest_sdk-$version-py3-none-manylinux_2_17_x86_64.whl"; } ||
  fail "could not stage $linux's products; check that $work is writable"

# release <host target> <served...> -- <release.sh args...>, with extra
# environment from $extra_env. Captures output in $work/out and calls in $calls.
# $bound sets the registry settings, or unsets them for the cases that hold their
# defaults.
bound=(SKILLTEST_REGISTRY_ATTEMPTS=2 SKILLTEST_REGISTRY_INTERVAL=0)
extra_env=()
release() {
  local host="$1"
  shift
  { : >"$calls" && : >"$served" && echo 0 >"$work/waited"; } || fail "could not reset the call log; check that $work is writable"
  while [ "$1" != -- ]; do
    echo "$1" >>"$served" || fail "could not write $served; check that $work is writable"
    shift
  done
  shift
  (cd "$repo" && env "${bound[@]}" PATH="$work/bin:$PATH" CALLS="$calls" SERVED="$served" WAITED="$work/waited" HOST_TARGET="$host" \
    REAL_UV="$real_uv" WHEELS="$wheels" \
    GH_TOKEN=forge-credential NODE_AUTH_TOKEN=npm-credential UV_PUBLISH_TOKEN=pypi-credential \
    CARGO_REGISTRY_TOKEN=crates-credential ${extra_env[@]+"${extra_env[@]}"} \
    bash scripts/release.sh "$@") >"$work/out" 2>&1
}
passes() { # <what> <the one line it prints>
  [ "$(cat "$work/out")" = "$2" ] || fail "$1 did not end with exactly '$2'"
}
ran() { grep -Fxq -- "$1" "$calls" || fail "$2: it did not run '$1'"; }
never_ran() { ! grep -Fq -- "$1" "$calls" || fail "$2: it ran '$1'"; }
# $1 = what, $2 = exit status, $3 = what it must say; the release call follows.
refuses() {
  local what="$1" want="$2" needle="$3" status=0
  shift 3
  release "$@" || status=$?
  [ "$status" -eq "$want" ] || fail "$what: expected exit $want, got $status"
  grep -Fq -- "$needle" "$work/out" || fail "$what: it did not say '$needle'"
}

# release.sh reads release-platforms.toml under the stager's own field grammars,
# so the two readers of one declaration accept the same values.
stager_grammar="$(python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("stager", sys.argv[1])
stager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stager)
for key in ("job", "target", "bin", "wheel_tag", "npm_package"):
    print(key, stager.PLATFORM_GRAMMAR[key].pattern)
' scripts/stage-and-verify-release-product.py)" || fail "could not read PLATFORM_GRAMMAR from scripts/stage-and-verify-release-product.py; check that python3 (3.11+) is on PATH"
while read -r key pattern; do
  grep -Fq "\"$key\": r\"$pattern\"," scripts/release.sh ||
    fail "scripts/release.sh does not hold $key to the stager's grammar $pattern; make the two agree"
done <<<"$stager_grammar"

refuses "no arguments" 2 "usage: release.sh <job>" "$linux" --
[ ! -s "$calls" ] || fail "an invalid invocation still ran a command"
refuses "a phase without its tag" 2 "usage: release.sh <job>" "$linux" -- build-linux build
refuses "a tag this checkout lacks" 2 "this checkout has no tag 'v999.0.0'" "$linux" -- build-linux build --tag v999.0.0
refuses "a job no platform names" 2 "gives no platform the job 'build-plan9'" "$linux" -- build-plan9 build --tag "$tag"
# A target declared twice would have two jobs write one output path.
{ cp "$repo/release-platforms.toml" "$work/platforms.keep" && python3 -I - "$repo/release-platforms.toml" <<'PY'; } || fail "could not declare a platform twice in the scratch checkout; check that $work is writable"
import sys
text = open(sys.argv[1]).read()
block = text[text.index("[[platform]]"):]
block = block[: block.index("[[platform]]", 1)] if "[[platform]]" in block[1:] else block
open(sys.argv[1], "a").write("\n" + block)
PY
refuses "a target declared twice" 1 "it declares the target" "$linux" -- build-linux build --tag "$tag"
[ ! -s "$calls" ] || fail "a declaration naming one target twice still ran a command"
cp "$work/platforms.keep" "$repo/release-platforms.toml" || fail "could not restore the scratch platform declaration"
refuses "a phase a build job lacks" 2 "'build-linux available' is no phase of a release job" "$linux" -- build-linux available --tag "$tag"
refuses "a phase nothing has" 2 "'publish deploy' is no phase of a release job" "$linux" -- publish deploy --tag "$tag"
extra_env=(SKILLTEST_REGISTRY_ATTEMPTS=0)
refuses "a zero attempt bound" 2 "SKILLTEST_REGISTRY_ATTEMPTS must be a positive" "$linux" -- publish available --tag "$tag"
for token in GH_TOKEN NODE_AUTH_TOKEN UV_PUBLISH_TOKEN; do
  extra_env=("$token=")
  refuses "a build job publishing without $token" 2 "$token is empty" "$linux" -- build-linux publish --tag "$tag"
  [ ! -s "$calls" ] || fail "a publish phase without $token still ran a command"
done
extra_env=(CARGO_REGISTRY_TOKEN=)
refuses "the publish job publishing without CARGO_REGISTRY_TOKEN" 2 "CARGO_REGISTRY_TOKEN is empty" "$linux" -- publish publish --tag "$tag"
extra_env=()

# A build job compiles, stages and runs its native target, in that order.
release "$linux" -- build-linux build --tag "$tag" || fail "build-linux build failed on its own runner"
passes "build-linux build" "release: build-linux build passed for $tag ($linux)"
binary="target/$linux/release/skilltest" provider="target/$linux/release/skilltest-fake-provider"
expected="just bootstrap-node
cargo build --release --locked -p skilltest-cli --bin skilltest --target $linux
stage-release-product.sh $linux $binary products/$linux
verify-release-archive.sh products/$linux $linux skilltest $version
cargo build --release --locked -p skilltest-fake-provider --target $linux
smoke-python-bundle.sh $linux $binary $provider products/$linux
smoke-npm-bundle.sh $linux $binary $provider products/$linux"
[ "$(cat "$calls")" = "$expected" ] || fail "build-linux build did not run exactly its build, stage, verify and smoke steps in order"

# Windows runs its native archive without the POSIX smokes, and holds the
# cross-compiled arm64 archive to its contents alone.
windows=x86_64-pc-windows-msvc arm=aarch64-pc-windows-msvc
release "$windows" -- build-windows build --tag "$tag" || fail "build-windows build failed on its own runner"
passes "build-windows build" "release: build-windows build passed for $tag ($windows $arm)"
ran "verify-release-archive.sh products/$windows $windows skilltest.exe $version" "build-windows build"
ran "verify-release-archive.sh products/$arm $arm skilltest.exe $version --contents-only" "build-windows build"
ran "cargo build --release --locked -p skilltest-cli --bin skilltest --target $arm" "build-windows build"
never_ran "smoke-" "build-windows build"

extra_env=(FAILS=stage-release-product.sh)
refuses "a target that fails to stage" 1 "could not stage $linux's archive, wheel and npm carrier" "$linux" -- build-linux build --tag "$tag"
grep -Fq "stage-release-product.sh: refused" "$work/out" || fail "a failed step's own output was not shown"
never_ran "verify-release-archive.sh" "a build whose staging failed"
extra_env=()

# A build job publishes only verified products, and skips what npm serves.
release "$linux" -- build-linux publish --tag "$tag" || fail "build-linux publish failed"
passes "build-linux publish" "release: build-linux publish passed for $tag ($linux)"
expected="verify-staged-archives.sh products $version --list-assets $linux
stage-and-verify-release-product.py --check-carriers products $linux
stage-and-verify-release-product.py --check-wheels products $linux
gh release upload $tag --repo nickderobertis/skilltest --clobber products/$linux/skilltest-$linux.archive
npm publish products/$linux/skill-test-cli-linux-x64-$version.tgz --access public --userconfig"
[ "$(sed 's| --userconfig .*| --userconfig|' "$calls" | head -n 5)" = "$expected" ] ||
  fail "build-linux publish did not verify the archives, carriers and wheels, then upload and publish, in order"
ran "uv publish --check-url https://pypi.org/simple/ products/$linux/skilltest_sdk-$version-py3-none-manylinux_2_17_x86_64.whl" "build-linux publish"
! grep -Eq 'forge-credential|npm-credential|pypi-credential' "$calls" || fail "a credential reached a command line"
release "$linux" npm -- build-linux publish --tag "$tag" || fail "build-linux publish failed when npm already served its carrier"
never_ran "npm publish" "a publish over a carrier npm already serves"
for refusal in verify-staged-archives.sh --check-carriers --check-wheels; do
  extra_env=("FAILS=$refusal")
  refuses "products that fail $refusal" 1 "rerun" "$linux" -- build-linux publish --tag "$tag"
  never_ran "gh release upload" "a publish whose products failed $refusal"
  never_ran "npm publish" "a publish whose products failed $refusal"
  never_ran "uv publish" "a publish whose products failed $refusal"
done
extra_env=(FAILS=gh)
refuses "an upload the forge refuses" 1 "could not upload the archives to the $tag GitHub Release" "$linux" -- build-linux publish --tag "$tag"
never_ran "npm publish" "a publish whose upload failed"
extra_env=()

# A build job then installs what it published, from the Release and both registries.
release "$linux" release npm pypi -- build-linux verify --tag "$tag" || fail "build-linux verify failed with everything served"
passes "build-linux verify" "release: build-linux verify passed for $tag ($linux)"
download="https://github.com/nickderobertis/skilltest/releases/download/$tag"
[ "$(grep -c "^curl .* $download/" "$calls")" -eq 2 ] || fail "build-linux verify did not download the archive and its checksum from the Release"
grep -Eq "^verify-release-archive.sh [^ ]+/archive $linux skilltest $version\$" "$calls" || fail "build-linux verify did not run the downloaded archive"
grep -Eq "^await-registry-install.sh pypi $linux $version " "$calls" || fail "build-linux verify did not install the wheel from PyPI"
grep -Eq "^python sdks/python/scripts/verify_bundled.py $version " "$calls" || fail "build-linux verify did not run the CLI the published wheel bundles"
# Windows puts a virtual environment's interpreter under Scripts/.
extra_env=(WINDOWS_VENV=1)
release "$linux" release npm pypi -- build-linux verify --tag "$tag" || fail "build-linux verify failed in a consumer environment laid out as on Windows"
grep -Eq "^python.exe sdks/python/scripts/verify_bundled.py $version " "$calls" || fail "build-linux verify did not run the wheel's CLI with the interpreter a Windows environment has"
extra_env=()
refuses "a Release that never serves the archive" 1 "is not served after 2 attempts 0s apart" "$linux" npm pypi -- build-linux verify --tag "$tag"
refuses "verifying on a host the job does not build for" 2 "builds no target this host (aarch64-apple-darwin) can run" aarch64-apple-darwin release npm pypi -- build-linux verify --tag "$tag"

# With the registry settings unset, a package npm first serves 14 minutes into
# the wait passes, and one it never serves fails naming it before release.yml's
# 30-minute job limit would cut it off unnamed.
bound=(-u SKILLTEST_REGISTRY_ATTEMPTS -u SKILLTEST_REGISTRY_INTERVAL)
extra_env=(NPM_SERVED_AT=840)
release "$linux" release pypi -- build-linux verify --tag "$tag" || fail "build-linux verify gave up after $(cat "$work/waited")s on a package npm first served at 840s"
[ "$(cat "$work/waited")" -ge 840 ] || fail "build-linux verify passed after waiting only $(cat "$work/waited")s, so the double did not hold the package back until 840s"
extra_env=(NPM_SERVED_AT=never)
refuses "a package npm never serves" 1 "@skill-test/cli-linux-x64@$version on npm is not served" "$linux" release pypi -- build-linux verify --tag "$tag"
waited="$(cat "$work/waited")"
{ [ "$waited" -ge 840 ] && [ "$waited" -lt 1800 ]; } || fail "the default wait for a package never served was ${waited}s, not between 840 and release.yml's 1800"
bound=(SKILLTEST_REGISTRY_ATTEMPTS=2 SKILLTEST_REGISTRY_INTERVAL=0)
extra_env=()

# The publish job first waits for every platform's artifacts.
release "$linux" release npm pypi -- publish available --tag "$tag" || fail "publish available failed with everything served"
passes "publish available" "release: publish available passed for $tag"
refuses "a platform package npm does not serve" 1 "@skill-test/cli-linux-x64@$version on npm is not served after 2 attempts" "$linux" release pypi -- publish available --tag "$tag"
refuses "a platform wheel PyPI does not serve" 1 "on PyPI is not served after 2 attempts" "$linux" release npm -- publish available --tag "$tag"

# It builds each package into its own directory: a bare `uv build` inside the
# workspace writes to the workspace root's dist/, which published nothing (#59).
release "$linux" -- publish build --tag "$tag" || fail "publish build failed"
passes "publish build" "release: publish build passed for $tag"
packages="$repo/target/release-packages"
for built in "python/python/skilltest_sdk-$version-py3-none-any.whl" "python/python/skilltest_sdk-$version.tar.gz" \
  "python/pytest/skilltest_pytest-$version-py3-none-any.whl" "python/pytest/skilltest_pytest-$version.tar.gz" \
  npm/typescript/packed-0.0.0.tgz npm/vitest/packed-0.0.0.tgz; do
  [ -f "$packages/$built" ] || fail "publish build left no $built under target/release-packages"
done
# uv also writes a .gitignore beside what it builds.
dists="$(find "$packages/python" -type f ! -name .gitignore | wc -l)" || fail "could not count the built Python distributions"
[ "$dists" -eq 4 ] || fail "publish build left $dists Python distributions, not one wheel and one sdist per package"
[ ! -e "$repo/dist" ] || fail "publish build wrote to the workspace root's dist/, which no publish step reads"
ran "bunx nx run @skill-test/sdk:build --exclude-task-dependencies" "publish build"
ran "bunx nx run @skill-test/vitest:build --exclude-task-dependencies" "publish build"

# Then publishes in dependency order, skipping what a registry already serves.
release "$linux" -- publish publish --tag "$tag" || fail "publish publish failed"
passes "publish publish" "release: publish publish passed for $tag"
expected="cargo publish --locked -p skilltest-core
cargo publish --locked -p skilltest-cli
cargo publish --locked -p skilltest-fake-provider
uv publish --check-url https://pypi.org/simple/ target/release-packages/python/python/skilltest_sdk-$version-py3-none-any.whl target/release-packages/python/python/skilltest_sdk-$version.tar.gz
uv publish --check-url https://pypi.org/simple/ target/release-packages/python/pytest/skilltest_pytest-$version-py3-none-any.whl target/release-packages/python/pytest/skilltest_pytest-$version.tar.gz
npm publish target/release-packages/npm/typescript/packed-0.0.0.tgz --access public --userconfig
npm publish target/release-packages/npm/vitest/packed-0.0.0.tgz --access public --userconfig"
[ "$(sed 's| --userconfig .*| --userconfig|' "$calls")" = "$expected" ] ||
  fail "publish publish did not publish the crates, the Python packages and the npm packages exactly once each, in that order"
release "$linux" crates npm -- publish publish --tag "$tag" || fail "publish publish failed when the registries already served this version"
never_ran "cargo publish" "a publish over crates crates.io already serves"
never_ran "npm publish" "a publish over packages npm already serves"
# What it publishes is exactly what the build phase staged for this release.
stale="$packages/python/python/skilltest_sdk-0.0.1-py3-none-any.whl"
: >"$stale" || fail "could not stage a stale wheel; check that $packages is writable"
refuses "a staging directory holding another version's wheel" 1 "not exactly skilltest_sdk's $version wheel and sdist" "$linux" crates -- publish publish --tag "$tag"
never_ran "uv publish" "a publish over a stale wheel"
rm -f "$stale" || fail "could not remove $stale"
extra_env=(PACKS_VERSION=0.0.1)
release "$linux" -- publish build --tag "$tag" || fail "publish build failed with a pack of another version"
extra_env=()
refuses "a tarball packing another version" 1 "packs @skill-test/sdk@0.0.1, not @skill-test/sdk@$version" "$linux" crates -- publish publish --tag "$tag"
never_ran "npm publish" "a publish of a tarball packing another version"
sdk_tarball="$packages/npm/typescript/packed-0.0.0.tgz"
pack_manifest() { # <package.json text>: the SDK's tarball, carrying that manifest
  { rm -rf "$work/pack" && mkdir -p "$work/pack/package" && printf '%s\n' "$1" >"$work/pack/package/package.json" &&
    tar -czf "$sdk_tarball" -C "$work/pack" package/package.json; } || fail "could not pack a manifest into $sdk_tarball"
}
pack_manifest "{\"name\": \"@skill-test/other\", \"version\": \"$version\"}"
refuses "a tarball packing another package" 1 "packs @skill-test/other@$version, not @skill-test/sdk@$version" "$linux" crates -- publish publish --tag "$tag"
pack_manifest '{"name": "@skill-test/sdk"}'
refuses "a tarball whose manifest names no version" 1 "manifest has no string name and version" "$linux" crates -- publish publish --tag "$tag"
: >"$sdk_tarball" || fail "could not truncate $sdk_tarball"
refuses "a tarball that is no archive" 1 "holds no package/package.json" "$linux" crates -- publish publish --tag "$tag"
never_ran "npm publish" "a publish of a tarball that is no archive"
manifest="$repo/sdks/python/pyproject.toml"
{ cp "$manifest" "$work/pyproject.kept" && sed -i.bak '/^name = /d' "$manifest"; } || fail "could not drop the project name from $manifest"
refuses "a Python package that declares no name" 1 "sdks/python/pyproject.toml declares no [project] name" "$linux" crates -- publish publish --tag "$tag"
never_ran "uv publish" "a publish of a Python package that declares no name"
{ cp "$work/pyproject.kept" "$manifest" && rm -f "$manifest.bak"; } || fail "could not restore $manifest"
release "$linux" -- publish build --tag "$tag" || fail "publish build failed"
extra_env=(NEVER_INDEXED=1)
refuses "a crate the index never serves" 1 "skilltest-core@$version on crates.io is not served after 2 attempts" "$linux" -- publish publish --tag "$tag"
never_ran "-p skilltest-cli" "a publish whose first crate never reached the index"
extra_env=()

# Last, it resolves everything platform-independent from the registries.
release "$linux" crates npm pypi -- publish verify --tag "$tag" || fail "publish verify failed with everything served"
passes "publish verify" "release: publish verify passed for $tag"
grep -Eq "^await-registry-install.sh pypi $linux $version " "$calls" || fail "publish verify did not install the SDK from PyPI"
grep -Eq "^await-registry-install.sh npm $linux $version " "$calls" || fail "publish verify did not install the SDK from npm"
grep -Eq "^node .*/sdks/typescript/scripts/verify-bundled.mjs $version " "$calls" || fail "publish verify did not run the CLI the published npm package bundles"
grep -Eq "^uv pip install .* skilltest-pytest==$version\$" "$calls" || fail "publish verify did not install the pytest plugin from PyPI"
refuses "crates crates.io does not serve" 1 "skilltest-core@$version on crates.io is not served after 2 attempts" "$linux" npm pypi -- publish verify --tag "$tag"

# Only the tagged commit releases.
git_in commit --quiet --allow-empty -m "after the release" || fail "could not move the scratch checkout past its tag"
refuses "a checkout past the tag" 1 "'$tag' is not this checkout at version $version" "$linux" -- publish available --tag "$tag"

echo "release-test: every phase of both job kinds runs its steps in order, skips what is served, and refuses invalid invocations, unverified products and unserved artifacts"
