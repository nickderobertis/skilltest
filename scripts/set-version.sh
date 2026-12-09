#!/usr/bin/env bash
# Pin every package in the workspace to a single lockstep version and refresh all
# lockfiles. This is the one place the repo's version is written.
#
# Invoked on each release by `just release-version`, with the version release-plz
# proposes, and runnable by hand to set/realign the baseline. Idempotent: every edit *sets*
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
# Accept X.Y.Z plus one optional prerelease/build suffix: the release grammar github-workflows:test holds every release script to.
if ! printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$'; then
  echo "error: '$VERSION' is not a semver version (expected like 0.4.1)" >&2
  exit 2
fi

cd "$(dirname "$0")/.." || {
  echo "error: set-version.sh could not enter the repository root above $0; run it from a complete checkout" >&2
  exit 1
}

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

# Set a manifest's version in place. perl -i only warns on a file it cannot
# rewrite, so the file is checked before and the version read back after.
rewrite() { # <file> <perl-substitution> <the line it must leave, as a grep -E pattern>
  local file="$1" expr="$2" left="$3"
  [ -w "$file" ] || {
    echo "error: $file is missing or not writable, so its version cannot be set; restore it with \`git checkout -- $file\`, then rerun set-version.sh $VERSION" >&2
    exit 1
  }
  perl -i -pe "$expr" "$file" || {
    echo "error: could not rewrite the version in $file; check that its directory is writable, then rerun set-version.sh $VERSION" >&2
    exit 1
  }
  grep -Eq -- "$left" "$file" || {
    echo "error: $file does not carry a line matching '$left' after the rewrite; check that it still has the line set-version.sh edits, then rerun set-version.sh $VERSION" >&2
    exit 1
  }
}
# $VERSION as a grep -E literal: its dots, and a build suffix's plus, match only themselves.
literal="${VERSION//./\\.}"
literal="${literal//+/\\+}"
toml_version="^version = \"$literal\""
json_version="\"version\": \"$literal\""
set_version='s/^version = "[^"]*"/version = "'"$VERSION"'"/'
set_json_version='s/"version": "[^"]*"/"version": "'"$VERSION"'"/'

# The internal skilltest-core pin moves with [workspace.package].version.
rewrite Cargo.toml "$set_version" "$toml_version"
rewrite Cargo.toml 's{skilltest-core = \{ path = "crates/skilltest-core", version = "\K[^"]*}{'"$VERSION"'}' "skilltest-core = \{ path = \"crates/skilltest-core\", version = \"$literal\""
run "refresh Cargo.lock" cargo update --quiet -p skilltest-core -p skilltest-cli -p skilltest-fake-provider

# pytest's pin must move with the versions, or the published plugin resolves the
# previous SDK. One workspace, so a single lock refresh covers both.
rewrite sdks/python/pyproject.toml "$set_version" "$toml_version"
rewrite plugins/pytest/pyproject.toml "$set_version" "$toml_version"
rewrite plugins/pytest/pyproject.toml 's/"skilltest-sdk[^"]*"/"skilltest-sdk=='"$VERSION"'"/' "\"skilltest-sdk==$literal\""
run "refresh uv.lock" uv lock --quiet

# The platform packages (@skill-test/cli-<os>-<arch>) carry the binary; the SDK
# pins them via `workspace:*`, so they must stay on the same version. The SDK's
# `workspace:*` optional deps and vitest's `workspace:*` dep are left alone
# (`bun pm pack` rewrites them to the version on publish).
rewrite sdks/typescript/package.json "$set_json_version" "$json_version"
rewrite plugins/vitest/package.json "$set_json_version" "$json_version"
for pkg in sdks/typescript/platforms/*/package.json; do
  rewrite "$pkg" "$set_json_version" "$json_version"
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
