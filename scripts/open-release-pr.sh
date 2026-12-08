#!/usr/bin/env bash
# llmlint: ignore-file[new_code_lands_in_a_project] repo-level release glue that belongs to no Nx package; release-plz.yml runs it through `just release-pr` (AGENTS.md: scripts/*.sh are orchestrator-independent glue).
# Opens the release pull request of a release Nx selected, which
# `release-plz release-pr` does not: release-plz opens one only for a version
# it proposed itself.
#
# It reads target/release-proposal, which scripts/prepare-release-version.sh
# wrote. For `nx X.Y.Z` it commits the prepared tree as `chore(release): X.Y.Z`
# on the branch release-plz-lockstep, pushes it over any earlier one and opens
# the pull request unless one is open; release-plz.yml then arms auto-merge on
# it as on release-plz's own. For any other proposal that pull request would be
# stale, so it is closed.
#
# Usage: open-release-pr.sh
#   GH_TOKEN authenticates gh; the checkout's own credentials push the branch.
#
# One line on success. Exit codes: 0 done; 1 a step failed; 2 invalid invocation.
set -euo pipefail

fail() { # <problem> <next action> [status]
  echo "open-release-pr: $1; $2" >&2
  exit "${3:-1}"
}

[ "$#" -eq 0 ] || fail "it takes no arguments and received $#" "run it bare" 2
cd "$(dirname "$0")/.." || fail "cannot enter the repository root from $0" "run it from a complete checkout"
proposal="$(cat target/release-proposal 2>/dev/null)" ||
  fail "target/release-proposal is missing" "run just release-version first" 2
branch=release-plz-lockstep

# A fork's pull request can carry the same branch name, and is never this script's to edit or close.
open="$(gh pr list --state open --head "$branch" --json number,isCrossRepository \
  --jq 'map(select(.isCrossRepository == false)) | .[0].number // empty')" ||
  fail "gh could not list the open pull requests of $branch (reason above)" "check GH_TOKEN and rerun"
# `[[ =~ ]]` anchors the whole value, where grep would pass a value with one good line.
[ -z "$open" ] || [[ "$open" =~ ^[1-9][0-9]*$ ]] ||
  fail "gh named '$open' as $branch's open pull request, not a number" "run \`gh pr list --head $branch\` and rerun once it answers"
is_version() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

case "$proposal" in
  "nx "*) version="${proposal#nx }" ;;
  none | "release-plz "*)
    [ "$proposal" = none ] || is_version "${proposal#release-plz }" ||
      fail "target/release-proposal proposes '${proposal#release-plz }', not X.Y.Z" "run just release-version again" 2
    if [ -n "$open" ]; then
      gh pr close "$open" --delete-branch --comment "Superseded: the release is no longer one only the SDKs or plugins start." >/dev/null ||
        fail "gh could not close the stale release pull request #$open (reason above)" "close it by hand"
      echo "open-release-pr: closed the stale release pull request #$open"
    else
      echo "open-release-pr: no release for this script to open"
    fi
    exit 0
    ;;
  *) fail "target/release-proposal holds '$proposal', not a proposal" "run just release-version again" 2 ;;
esac
is_version "$version" ||
  fail "target/release-proposal proposes '$version', not X.Y.Z" "run just release-version again" 2

notes="$(awk -v version="$version" '
  /^## \[/ { inside = index($0, "## [" version "]") == 1; next }
  inside { print }
' CHANGELOG.md)" || fail "could not read $version's section of CHANGELOG.md" "restore it from git"
[ -n "${notes//[[:space:]]/}" ] ||
  fail "CHANGELOG.md has no section for $version to describe the pull request with" "run just release-version again, which writes it"
title="chore(release): $version"
git_as_bot() { git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" "$@"; }
output="$({ git checkout --quiet -B "$branch" && git_as_bot commit --quiet --all -m "$title" &&
  git push --quiet --force origin "HEAD:refs/heads/$branch"; } 2>&1)" || {
  printf '%s\n' "$output" >&2
  fail "could not commit and push $branch" "fix what git reports above, then rerun"
}

if [ -n "$open" ]; then
  gh pr edit "$open" --title "$title" >/dev/null ||
    fail "gh could not retitle the release pull request #$open (reason above)" "retitle it '$title' by hand"
  echo "open-release-pr: updated the release pull request #$open to $version"
  exit 0
fi
gh pr create --head "$branch" --title "$title" --body "$notes" >/dev/null ||
  fail "gh could not open the release pull request (reason above)" "open it from $branch by hand, titled '$title'"
echo "open-release-pr: opened the release pull request for $version"
