#!/usr/bin/env bash
# Pin every package in the workspace to a single lockstep version and refresh all
# lockfiles. This is the one place the repo's version is written.
#
# Invoked by semantic-release on each release (.releaserc.json -> exec.prepareCmd)
# and runnable by hand to set/realign the baseline. Idempotent: every edit *sets*
# the value (never increments), so re-running with the same version changes nothing
# and the lock refreshes no-op. Quiet on success; on failure prints the exact error
# and a suggested next action (repo convention; see AGENTS.md "Scripts and output").
#
#   scripts/set-version.sh 0.4.1
#
# Needs cargo, uv, and bun on PATH (it refreshes Cargo.lock, the root uv.lock —
# one lock for the whole uv workspace — and bun.lock). Touches: Cargo.toml
# (+ the internal skilltest-core pin), both pyproject.toml (+ pytest's exact
# skilltest-sdk pin), both package.json, every @skill-test/cli-* platform
# package.json (one per release-platforms.toml platform, by the glob below), and
# the three lockfiles. The SDK's and vitest's `workspace:*` deps and pytest's
# `{ workspace = true }` [tool.uv.sources] are left alone.
set -euo pipefail

VERSION="${1:-}"
if [ -z "$VERSION" ]; then
  echo "error: set-version.sh requires a semver version, e.g. set-version.sh 0.4.1" >&2
  exit 2
fi
# Accept X.Y.Z plus one optional prerelease/build suffix (semantic-release may
# pass one): the release grammar github-workflows:test holds every release script to.
if ! printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$'; then
  echo "error: '$VERSION' is not a semver version (expected like 0.4.1)" >&2
  exit 2
fi

cd "$(dirname "$0")/.."

# Run a lockfile refresh, swallowing output on success and surfacing the full output
# plus a hint only when it fails.
run() { # <description> <command...>
  local desc="$1"
  shift
  local out
  if ! out="$("$@" 2>&1)"; then
    {
      echo "error: $desc failed"
      echo "$out"
      echo "hint: run \`$*\` by hand to see the underlying failure."
    } >&2
    exit 1
  fi
}

# --- Rust: [workspace.package].version + the internal skilltest-core pin, then lock --
perl -i -pe 's/^version = "[^"]*"/version = "'"$VERSION"'"/' Cargo.toml
perl -i -pe 's{(skilltest-core = \{ path = "crates/skilltest-core", version = ")[^"]*(")}{${1}'"$VERSION"'${2}}' Cargo.toml
run "refresh Cargo.lock" cargo update --quiet -p skilltest-core -p skilltest-cli

# --- Python: pytest's pin must move with the versions, or the published plugin
# resolves the previous SDK. One workspace, so a single lock refresh covers both.
perl -i -pe 's/^version = "[^"]*"/version = "'"$VERSION"'"/' sdks/python/pyproject.toml
perl -i -pe 's/^version = "[^"]*"/version = "'"$VERSION"'"/' plugins/pytest/pyproject.toml
perl -i -pe 's/"skilltest-sdk[^"]*"/"skilltest-sdk=='"$VERSION"'"/' plugins/pytest/pyproject.toml
run "refresh uv.lock" uv lock --quiet

# The TypeScript SDK, the framework package and every optional platform package
# take the version, then the lock refreshes. The platform packages
# (@skill-test/cli-<os>-<arch>) carry the binary; the SDK pins them via
# `workspace:*`, so they must stay on the same version. The SDK's `workspace:*`
# optional deps and vitest's `workspace:*` dep are left alone (`bun pm pack`
# rewrites them to the version on publish).
perl -i -pe 's/"version": "[^"]*"/"version": "'"$VERSION"'"/' sdks/typescript/package.json
perl -i -pe 's/"version": "[^"]*"/"version": "'"$VERSION"'"/' plugins/vitest/package.json
for pkg in sdks/typescript/platforms/*/package.json; do
  perl -i -pe 's/"version": "[^"]*"/"version": "'"$VERSION"'"/' "$pkg"
done
# bun.lock records each workspace package's version but neither refreshes nor
# checks it, so it is set here too; those lockstep workspace entries are the only
# `"version":` keys the lockfile has (resolved packages are arrays).
# perl -i only warns on a file it cannot rewrite, so the result is checked: every
# workspace version line read back must carry $VERSION.
perl -i -pe 's/^(\s*)"version": "[^"]*"/$1"version": "'"$VERSION"'"/' bun.lock || {
  echo "error: could not rewrite the workspace versions in bun.lock; check that bun.lock is writable, then rerun set-version.sh $VERSION" >&2
  exit 1
}
versions="$(grep -E '^[[:space:]]*"version": "' bun.lock)" || {
  echo "error: could not read a workspace version back from bun.lock; check that bun.lock exists and is readable, then rerun set-version.sh $VERSION" >&2
  exit 1
}
while IFS= read -r line; do
  case "$line" in
    *"\"$VERSION\""*) ;;
    *)
      echo "error: bun.lock still records a workspace version other than $VERSION ($line); check that bun.lock is writable, then rerun set-version.sh $VERSION" >&2
      exit 1
      ;;
  esac
done <<<"$versions"
run "refresh bun.lock" bun install --lockfile-only --silent

echo "set-version: all packages pinned to $VERSION"
