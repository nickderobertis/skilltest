#!/usr/bin/env bash
# llmlint: ignore-file[new_code_lands_in_a_project] repo-level release glue that belongs to no Nx package; release.yml runs it through `just release` (AGENTS.md: scripts/*.sh are orchestrator-independent glue).
# One phase of one job of .github/workflows/release.yml, which is all a step of
# that workflow runs: `just release <job> <phase> --tag <tag>`.
#
# Usage: release.sh <job> <phase> --tag vX.Y.Z
#   <job>    a `job` release-platforms.toml gives a platform (build-linux, ...),
#            or `publish` for everything platform-independent
#   <phase>  build      a build job: compile each of its targets, stage the
#                       archive, wheel and npm carrier under products/<target>
#                       and run them where the host can; publish: build the
#                       crates', Python and npm packages
#            publish    send what `build` left to the GitHub Release and the
#                       registries, skipping whatever is already served
#            verify     install the published artifacts from the registries on
#                       this host and run them
#            available  publish only: every platform's artifacts are served
#
# Credentials are read from the environment and only by `publish`: GH_TOKEN (a
# build job's archive upload), NODE_AUTH_TOKEN, UV_PUBLISH_TOKEN and, in the
# publish job, CARGO_REGISTRY_TOKEN. GITHUB_REPOSITORY names the repository
# whose Release is read (default nickderobertis/skilltest).
#
# One line on success. Exit codes: 0 the phase passed; 1 a step failed, with
# its output above the reason; 2 invalid invocation or environment.
set -euo pipefail

fail() { # <problem> <next action> [status]
  echo "release: $1; $2" >&2
  exit "${3:-1}"
}
usage="usage: release.sh <job> <build|publish|verify|available> --tag vX.Y.Z"

[ "$#" -eq 4 ] && [ "$3" = --tag ] || fail "$usage" "pass a job, a phase and the release tag" 2
job="$1" phase="$2" tag="$4"
cd "$(dirname "$0")/.." || fail "cannot enter the repository root from $0" "run it from a complete checkout"

run() { # <what> <command...>
  local what="$1" out
  shift
  out="$("$@" 2>&1)" || {
    printf '%s\n' "$out" >&2
    fail "could not $what" "fix what the command above reports, then rerun this phase (it skips what is already published)"
  }
}

version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' Cargo.toml | head -n 1)" ||
  fail "could not read Cargo.toml" "restore it from git"
head="$(git rev-parse HEAD)" || fail "git could not name HEAD" "run it inside the repository's checkout"
tagged="$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}")" ||
  fail "this checkout has no tag '$tag'" "fetch it (git fetch origin refs/tags/$tag:refs/tags/$tag) or pass the tag the checkout is at" 2
bash scripts/check-release-identity.sh "$tag" "$version" "$head" "$tagged" ||
  fail "'$tag' is not this checkout at version $version" "check out the tag whose release this is"

repository="${GITHUB_REPOSITORY:-nickderobertis/skilltest}"
[[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
  fail "GITHUB_REPOSITORY is '$repository', not OWNER/NAME" "unset it or name this repository" 2
attempts="${SKILLTEST_REGISTRY_ATTEMPTS:-10}" interval="${SKILLTEST_REGISTRY_INTERVAL:-30}"
[[ "$attempts" =~ ^[1-9][0-9]*$ && "$interval" =~ ^[0-9]+$ ]] ||
  fail "SKILLTEST_REGISTRY_ATTEMPTS must be a positive and SKILLTEST_REGISTRY_INTERVAL a non-negative whole number" "unset them to use the defaults (10 attempts, 30 s apart)" 2

# "<job>\t<target>\t<bin>\t<wheel_tag>\t<npm_package>" per declared platform.
platforms="$(python3 -c '
import re, sys, tomllib
grammar = {
    "job": r"build-[a-z0-9]+(?:-[a-z0-9]+)*",
    "target": r"[A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)+",
    "bin": r"skilltest(?:\.exe)?",
    "wheel_tag": r"[a-z0-9_]+",
    "npm_package": r"@skill-test/cli-[a-z0-9]+-[a-z0-9]+",
}
with open("release-platforms.toml", "rb") as f:
    rows = tomllib.load(f).get("platform")
if not isinstance(rows, list) or not rows:
    sys.exit("it declares no [[platform]]")
targets = set()
for row in rows:
    values = [row.get(key) if isinstance(row, dict) else None for key in grammar]
    for key, value in zip(grammar, values):
        if not isinstance(value, str) or not re.fullmatch(grammar[key], value):
            sys.exit(f"a [[platform]] has {key} = {value!r}")
    if row["target"] in targets:
        sys.exit("it declares the target " + row["target"] + " twice")
    targets.add(row["target"])
    print("\t".join(values))
')" || fail "release-platforms.toml is not a valid platform declaration (reason above)" "restore its [[platform]] entries"

mine="$(awk -F'\t' -v job="$job" '$1 == job' <<<"$platforms")"
case "$job:$phase" in
  publish:build | publish:publish | publish:verify | publish:available) ;;
  build-*:build | build-*:publish | build-*:verify)
    [ -n "$mine" ] || fail "release-platforms.toml gives no platform the job '$job'" "pass one of: $(cut -f1 <<<"$platforms" | sort -u | tr '\n' ' ')or publish" 2
    ;;
  *) fail "'$job $phase' is no phase of a release job; $usage" "a build job has build, publish and verify; publish has those and available" 2 ;;
esac

# Per-target products, and the publish job's packages (target/ is ignored by git).
products=products packages=target/release-packages
host="$(rustc -vV | sed -n 's/^host: //p')" || host=""
[ -n "$host" ] || fail "rustc did not report a host target" "install the toolchain rust-toolchain.toml pins (just bootstrap)"
asset_of() { case "$2" in *.exe) echo "skilltest-$1.zip" ;; *) echo "skilltest-$1.tar.gz" ;; esac }
download="https://github.com/$repository/releases/download/$tag"

need() { # <variable> <the secret release.yml reads it from>
  [ -n "${!1:-}" ] || fail "$1 is empty, so the $phase phase cannot authenticate" "set it from this repository's $2 secret, as release.yml does" 2
}

# Retry a registry read until it answers: an upload takes a moment to be served.
until_served() { # <what> <command...>
  local what="$1" i out
  shift
  for ((i = 1; ; i++)); do
    if out="$("$@" 2>&1)"; then return 0; fi
    [ "$i" -lt "$attempts" ] || {
      printf '%s\n' "$out" >&2
      fail "$what is not served after $attempts attempts ${interval}s apart" "check that its publish phase published it, then rerun this phase"
    }
    sleep "$interval" || fail "could not wait ${interval}s between attempts" "check that sleep is on PATH"
  done
}

# Both registry reads keep what the tool said: until_served prints it once the attempts run out.
published_npm() {
  local served
  served="$(npm view "$1@$version" version)" || return 1
  [ "$served" = "$version" ] || {
    echo "npm serves $1 at '${served}', not $version" >&2
    return 1
  }
}
publish_tarball() { # <package name> <tarball>
  # Not served yet is the ordinary case here, so the registry's refusal is not shown.
  if published_npm "$1" 2>/dev/null; then return 0; fi
  # npm reads the token from the environment through this file, never from an argument.
  # shellcheck disable=SC2016 # npm expands ${NODE_AUTH_TOKEN} itself
  printf '%s\n' '//registry.npmjs.org/:_authToken=${NODE_AUTH_TOKEN}' >"$scratch/npmrc" ||
    fail "could not write $scratch/npmrc" "check the scratch directory's permissions"
  run "publish $1@$version to npm" npm publish "$2" --access public --userconfig "$scratch/npmrc"
}
# `--check-url` makes uv skip a file PyPI already serves, so a rerun is safe.
publish_dists() { run "publish $1 to PyPI" uv publish --check-url https://pypi.org/simple/ "${@:2}"; }
on_crates_io() { curl -fsS -A "skilltest-release (https://github.com/$repository)" "https://crates.io/api/v1/crates/$1/$version" >/dev/null; }
wheel_on_pypi() { # <file name>
  local files
  files="$(curl -fsS "https://pypi.org/pypi/skilltest-sdk/$version/json")" || return 1
  jq -e --arg f "$1" 'any(.urls[]?; .filename == $f)' <<<"$files" >/dev/null
}
# In dependency order: skilltest-cli resolves skilltest-core from the index.
publish_crate() {
  if on_crates_io "$1" 2>/dev/null; then return 0; fi
  run "publish $1@$version to crates.io" cargo publish --locked -p "$1"
  until_served "$1@$version on crates.io" on_crates_io "$1"
}
publish_python() { # <package dir>: exactly this release's wheel and sdist of the project it declares
  local out staged expected dist
  dist="$(python3 -c 'import re, sys, tomllib; print(re.sub(r"[-_.]+", "_", tomllib.load(open(sys.argv[1], "rb"))["project"]["name"]))' "$1/pyproject.toml")" ||
    fail "$1/pyproject.toml declares no [project] name" "restore it from git"
  out="$packages/python/$(basename "$1")"
  expected=("$out/$dist-$version-py3-none-any.whl" "$out/$dist-$version.tar.gz")
  staged=("$out"/*)
  [ "${staged[*]}" = "${expected[*]}" ] ||
    fail "$out holds ${staged[*]##*/}, not exactly $dist's $version wheel and sdist" "run this job's build phase first"
  publish_dists "$1" "${expected[@]}"
}
publish_npm() { # <package dir>
  local name packed manifest identity
  name="$(jq -er '.name | strings' "$1/package.json")" || fail "$1/package.json has no string name" "restore it from git"
  packed=("$packages/npm/$(basename "$1")"/*.tgz)
  [ "${#packed[@]}" -eq 1 ] && [ -f "${packed[0]}" ] || fail "$packages/npm/$(basename "$1") holds no single packed tarball" "run this job's build phase first"
  # The tarball is what npm publishes, so its own manifest is what must name this release.
  manifest="$(tar -xzOf "${packed[0]}" package/package.json)" || fail "${packed[0]} holds no package/package.json" "run this job's build phase again"
  identity="$(jq -er '"\(.name | strings)@\(.version | strings)"' <<<"$manifest")" || fail "${packed[0]}'s manifest has no string name and version" "run this job's build phase again"
  [ "$identity" = "$name@$version" ] || fail "${packed[0]} packs $identity, not $name@$version" "run this job's build phase again from the $tag checkout"
  publish_tarball "$name" "${packed[0]}"
}

scratch="$(mktemp -d)" || fail "could not create a scratch directory" "check that \$TMPDIR is writable and has space"
cleanup() {
  rm -rf "$scratch" || echo "release: could not remove $scratch; remove it by hand" >&2
}
trap cleanup EXIT
consumer_python() { # <venv>: its interpreter, wherever the platform puts it
  if [ -e "$1/Scripts/python.exe" ]; then echo "$1/Scripts/python.exe"; else echo "$1/bin/python"; fi
}
# The Python SDK installed from PyPI on this host, running the CLI it bundles.
verify_python_sdk() { # <target>
  run "create a consumer environment" uv venv --python 3.12 "$scratch/venv"
  run "install skilltest-sdk==$version from PyPI" bash scripts/await-registry-install.sh pypi "$1" "$version" "$scratch/venv"
  run "run the CLI the published wheel bundles" "$(consumer_python "$scratch/venv")" sdks/python/scripts/verify_bundled.py "$version" tests/fixtures/smoke/greeter
}
# The npm SDK likewise; only `publish` can, since it is the job that publishes @skill-test/sdk.
verify_npm_sdk() { # <target>
  { mkdir -p "$scratch/npm" && (cd "$scratch/npm" && npm init -y >/dev/null); } || fail "could not create an npm consumer in $scratch/npm" "check that npm is on PATH"
  run "install @skill-test/sdk@$version from npm" bash scripts/await-registry-install.sh npm "$1" "$version" "$scratch/npm"
  (
    cd "$scratch/npm" || fail "cannot enter the npm consumer $scratch/npm" "check that \$TMPDIR is writable"
    run "run the CLI the published npm package bundles" node "$OLDPWD/sdks/typescript/scripts/verify-bundled.mjs" "$version" "$OLDPWD/tests/fixtures/smoke/greeter"
  )
}

if [ "$job" != publish ]; then
  targets=()
  while IFS=$'\t' read -r _ target _; do targets+=("$target"); done <<<"$mine"
  case "$phase" in
    build)
      run "install the workspace's npm dependencies" just bootstrap-node
      while IFS=$'\t' read -r _ target bin _; do
        binary="target/$target/release/$bin"
        run "build the CLI for $target" cargo build --release --locked -p skilltest-cli --bin skilltest --target "$target"
        run "stage $target's archive, wheel and npm carrier" bash scripts/stage-release-product.sh "$target" "$binary" "$products/$target"
        if [ "$target" != "$host" ]; then
          # A cross-compiled target cannot run here: its archive is held to its contents alone.
          run "verify $target's archive" bash scripts/verify-release-archive.sh "$products/$target" "$target" "$bin" "$version" --contents-only
          continue
        fi
        run "run $target's archive" bash scripts/verify-release-archive.sh "$products/$target" "$target" "$bin" "$version"
        # The bundle smokes are POSIX scripts; Windows proves its wheel in `verify`.
        [ "$bin" = skilltest ] || continue
        provider="target/$target/release/skilltest-fake-provider"
        run "build the fake provider the bundle smokes run against" cargo build --release --locked -p skilltest-cli --bin skilltest-fake-provider --features fake-provider --target "$target"
        run "install and run $target's staged wheel" bash scripts/smoke-python-bundle.sh "$target" "$binary" "$provider" "$products/$target"
        run "install and run $target's staged npm carrier" bash scripts/smoke-npm-bundle.sh "$target" "$binary" "$provider" "$products/$target"
      done <<<"$mine"
      ;;
    publish)
      need GH_TOKEN GITHUB_TOKEN
      need NODE_AUTH_TOKEN NPM_TOKEN
      need UV_PUBLISH_TOKEN PYPI_API_TOKEN
      # Each check reads only this job's targets and refuses anything else staged beside them.
      assets="$(bash scripts/verify-staged-archives.sh "$products" "$version" --list-assets "${targets[@]}")" ||
        fail "the staged archives failed verification (reason above)" "rerun this job's build phase"
      uploads=()
      while read -r asset; do uploads+=("$asset"); done <<<"$assets"
      run "verify the staged npm carriers" python3 scripts/stage-and-verify-release-product.py --check-carriers "$products" "${targets[@]}"
      run "verify the staged wheels" python3 scripts/stage-and-verify-release-product.py --check-wheels "$products" "${targets[@]}"
      run "upload the archives to the $tag GitHub Release" gh release upload "$tag" --repo "$repository" --clobber "${uploads[@]}"
      while IFS=$'\t' read -r _ target _ _ npm_package; do
        publish_tarball "$npm_package" "$products/$target"/skill-test-cli-*.tgz
        publish_dists "$target's skilltest-sdk wheel" "$products/$target"/*.whl
      done <<<"$mine"
      ;;
    verify)
      row="$(awk -F'\t' -v host="$host" '$2 == host' <<<"$mine")"
      [ -n "$row" ] || fail "'$job' builds no target this host ($host) can run" "run it on the runner release-platforms.toml names for that job" 2
      IFS=$'\t' read -r _ target bin _ npm_package <<<"$row"
      mkdir -p "$scratch/archive" || fail "could not create $scratch/archive" "check the scratch directory's permissions"
      names="$(bash scripts/verify-release-archive.sh --checksum-names "$target" "$bin")" ||
        fail "could not read $target's checksum names (reason above)" "restore scripts/release-checksums.txt"
      while read -r name; do
        until_served "$download/$name" curl -fsSL --retry 3 -o "$scratch/archive/$name" "$download/$name"
      done <<<"$(asset_of "$target" "$bin")"$'\n'"$names"
      run "run the archive the $tag Release serves" bash scripts/verify-release-archive.sh "$scratch/archive" "$target" "$bin" "$version"
      until_served "$npm_package@$version on npm" published_npm "$npm_package"
      verify_python_sdk "$target"
      ;;
  esac
  echo "release: $job $phase passed for $tag (${targets[*]})"
  exit 0
fi

case "$phase" in
  available)
    while IFS=$'\t' read -r _ target bin wheel_tag npm_package; do
      names="$(bash scripts/verify-release-archive.sh --checksum-names "$target" "$bin")" ||
        fail "could not read $target's checksum names (reason above)" "restore scripts/release-checksums.txt"
      while read -r name; do
        until_served "$download/$name" curl -fsSIL -o /dev/null "$download/$name"
      done <<<"$(asset_of "$target" "$bin")"$'\n'"$names"
      until_served "$npm_package@$version on npm" published_npm "$npm_package"
      wheel="skilltest_sdk-$version-py3-none-$wheel_tag.whl"
      until_served "$wheel on PyPI" wheel_on_pypi "$wheel"
    done <<<"$platforms"
    ;;
  build)
    run "install the workspace's npm dependencies" just bootstrap-node
    for dir in sdks/typescript plugins/vitest; do
      name="$(jq -er '.name | strings' "$dir/package.json")" || fail "$dir/package.json has no string name" "restore it from git"
      out="$PWD/$packages/npm/$(basename "$dir")"
      { rm -rf "$out" && mkdir -p "$out"; } || fail "could not reset $out" "check its permissions"
      run "build $name" bunx nx run "$name:build" --exclude-task-dependencies
      # `bun pm pack` rewrites each workspace:* dependency to this release's version.
      (
        cd "$dir" || fail "cannot enter $dir" "run it from a complete checkout"
        run "pack $name" bun pm pack --quiet --destination "$out"
      )
    done
    # No bundled CLI: this is the pure wheel and sdist every unsupported platform falls back to.
    rm -rf sdks/python/skilltest_sdk/_bin || fail "could not clear sdks/python/skilltest_sdk/_bin" "check its permissions"
    for dir in sdks/python plugins/pytest; do
      out="$PWD/$packages/python/$(basename "$dir")"
      rm -rf "$out" || fail "could not reset $out" "check its permissions"
      (
        cd "$dir" || fail "cannot enter $dir" "run it from a complete checkout"
        run "build $dir's wheel and sdist" uv build --out-dir "$out"
      )
    done
    ;;
  publish)
    need NODE_AUTH_TOKEN NPM_TOKEN
    need UV_PUBLISH_TOKEN PYPI_API_TOKEN
    need CARGO_REGISTRY_TOKEN CARGO_REGISTRY_TOKEN
    publish_crate skilltest-core
    publish_crate skilltest-cli
    publish_python sdks/python
    publish_python plugins/pytest
    publish_npm sdks/typescript
    publish_npm plugins/vitest
    ;;
  verify)
    until_served "skilltest-core@$version on crates.io" on_crates_io skilltest-core
    until_served "skilltest-cli@$version on crates.io" on_crates_io skilltest-cli
    verify_python_sdk "$host"
    verify_npm_sdk "$host"
    until_served "skilltest-pytest==$version on PyPI" uv pip install --python "$(consumer_python "$scratch/venv")" --refresh "skilltest-pytest==$version"
    until_served "@skill-test/vitest@$version on npm" published_npm @skill-test/vitest
    ;;
esac
echo "release: publish $phase passed for $tag"
