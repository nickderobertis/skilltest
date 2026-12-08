#!/usr/bin/env bash
# llmlint: ignore-file[new_code_lands_in_a_project] repo-level release glue that belongs to no Nx package; release-plz.yml runs it through `just release-version` (AGENTS.md: scripts/*.sh are orchestrator-independent glue).
# Moves every manifest to the version release-plz proposes, before
# release-plz.yml opens the release pull request.
#
# release-plz writes the Cargo manifests and CHANGELOG.md and has no hook for
# anything else, so a pull request it opened alone would carry the Python and
# npm packages at the previous version. This runs its `update` in the checkout,
# reads the version it chose and hands it to scripts/set-version.sh; the
# `release-plz release-pr` that follows then commits the whole tree
# (release-plz.toml's `allow_dirty`).
#
# Usage: prepare-release-version.sh
#   RELEASE_PLZ names the release-plz binary; default `release-plz` on PATH.
#
# One line on success. Exit codes: 0 every manifest is at the proposed version,
# or release-plz proposed none; 1 a step failed; 2 invalid invocation.
set -euo pipefail

fail() { # <problem> <next action> [status]
  echo "prepare-release-version: $1; $2" >&2
  exit "${3:-1}"
}

[ "$#" -eq 0 ] || fail "it takes no arguments and received $#" "run it bare, from any directory of the checkout" 2
release_plz="${RELEASE_PLZ:-release-plz}"
command -v "$release_plz" >/dev/null 2>&1 ||
  fail "release-plz ('$release_plz') is not runnable" "install the version .github/ci-tool-versions pins (just release-plz-tool), or point RELEASE_PLZ at it" 2

cd "$(dirname "$0")/.." || fail "cannot enter the repository root from $0" "run it from a complete checkout"

# The lockstep version, as [workspace.package] states it.
workspace_version() {
  local version
  version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' Cargo.toml | head -n 1)" ||
    fail "could not read Cargo.toml" "restore it from git"
  printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
    fail "Cargo.toml's [workspace.package] version is '$version', not X.Y.Z" "restore the released version there"
  printf '%s' "$version"
}

# release-plz proposes from what differs from HEAD, so an earlier bump left in
# the tree would be read as the baseline.
dirty="$(git status --porcelain --untracked-files=no)" ||
  fail "git could not read the checkout's status" "run it inside the repository's git checkout"
[ -z "$dirty" ] ||
  fail "the checkout has uncommitted changes to tracked files" "commit or restore them (git checkout -- .), then rerun"

before="$(workspace_version)"
if ! output="$("$release_plz" update 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "release-plz could not decide the next version" "fix what it reports above (release-plz.toml, or a v$before tag missing from this clone)"
fi
after="$(workspace_version)"

if [ "$after" = "$before" ]; then
  echo "prepare-release-version: release-plz proposes no release; every manifest stays at $before"
  exit 0
fi
bash scripts/set-version.sh "$after" >/dev/null ||
  fail "scripts/set-version.sh could not move every manifest to $after" "fix what it reports above, restore the checkout (git checkout -- .) and rerun"
echo "prepare-release-version: every manifest moved from $before to $after"
