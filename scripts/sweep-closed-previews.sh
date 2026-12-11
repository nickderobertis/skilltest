#!/usr/bin/env bash
# Delete every pull-request preview the published gallery still carries for a pull
# request that is no longer open. visual-docs.yml runs it on each push to main and
# each scheduled run, so a close-event deletion GitHub cancelled while it queued in
# the gallery's concurrency group (a newer writer replaces a pending one) is made up
# later rather than left on gh-pages for good.
#
#   scripts/sweep-closed-previews.sh <cleanup-script>
#
# <cleanup-script> is screencomp's scripts/visual-docs-gh-pages.sh at the pinned
# ref: each deletion is its `cleanup-preview` with PR set, the code path the
# gh-pages-maintenance action runs. Environment: REPO (owner/name), GIT_TOKEN, or
# REMOTE_URL in place of both for git; BRANCH (default gh-pages); `gh` reads each
# pull request's state with its own GH_TOKEN.
#
# Quiet on success, one line. On failure it names the cause and the fix on stderr.
set -euo pipefail

die() {
  echo "sweep-closed-previews: $1" >&2
  exit 1
}

[ "$#" -eq 1 ] || {
  echo "sweep-closed-previews: usage: $0 <screencomp visual-docs-gh-pages.sh>" >&2
  exit 2
}
cleanup="$1"
[ -f "$cleanup" ] || {
  echo "sweep-closed-previews: no cleanup script at $cleanup; check out screencomp at the pinned ref and pass its scripts/visual-docs-gh-pages.sh" >&2
  exit 2
}
[[ "${REPO:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
  echo "sweep-closed-previews: REPO must be owner/name, got '${REPO:-}'" >&2
  exit 2
}
branch="${BRANCH:-gh-pages}"
# A plain branch name: a wildcard or `..` would match some other ref, or none, and
# the sweep would report success over the wrong gallery.
if [[ ! "$branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ || "$branch" == *..* ]]; then
  echo "sweep-closed-previews: BRANCH must be a plain branch name, got '$branch'" >&2
  exit 2
fi
if [ -n "${REMOTE_URL:-}" ]; then
  [[ "$REMOTE_URL" != -* ]] || {
    echo "sweep-closed-previews: REMOTE_URL must be a repository URL, got '$REMOTE_URL'" >&2
    exit 2
  }
  url="$REMOTE_URL"
else
  [ -n "${GIT_TOKEN:-}" ] || {
    echo "sweep-closed-previews: GIT_TOKEN (or REMOTE_URL) is required to read $branch" >&2
    exit 2
  }
  url="https://x-access-token:${GIT_TOKEN}@github.com/${REPO}.git"
fi

# An explicit template under $TMPDIR: BSD mktemp without one falls back past
# an unusable $TMPDIR, so the failure below would differ between platforms.
work="$(mktemp -d "${TMPDIR:-/tmp}/sweep-closed-previews.XXXXXX")" || die "cannot create a scratch directory; check that \$TMPDIR is writable"
trap 'rm -rf "$work" || echo "sweep-closed-previews: could not remove $work; delete it by hand" >&2' EXIT

status=0
git ls-remote --exit-code --heads "$url" "refs/heads/$branch" >/dev/null 2>"$work/ls-remote.err" || status=$?
if [ "$status" -eq 2 ]; then
  echo "sweep-closed-previews: no $branch branch yet; nothing to sweep"
  exit 0
fi
[ "$status" -eq 0 ] ||
  die "git ls-remote of $REPO failed (exit $status): $(cat "$work/ls-remote.err" 2>/dev/null); check GIT_TOKEN and that the token can read $REPO"
git clone --quiet --depth 1 --no-checkout --branch "$branch" --single-branch "$url" "$work/pages" ||
  die "cannot clone $branch of $REPO; check GIT_TOKEN and the runner's network"
listing="$(git -C "$work/pages" ls-tree --name-only HEAD)" ||
  die "cannot list the previews on $branch; re-run the sweep"
previews=()
while IFS= read -r name; do
  if [[ "$name" =~ ^pr-([1-9][0-9]*)$ ]]; then
    previews+=("${BASH_REMATCH[1]}")
  fi
done <<<"$listing"

swept=()
for pr in ${previews[@]+"${previews[@]}"}; do
  state="$(gh pr view "$pr" --repo "$REPO" --json state --jq .state)" ||
    die "gh could not read the state of #$pr in $REPO; check GH_TOKEN can read pull requests, then re-run"
  case "$state" in
    OPEN) continue ;;
    CLOSED | MERGED) ;;
    *) die "gh answered state '$state' for #$pr; expected OPEN, CLOSED or MERGED: run \`gh pr view $pr --repo $REPO --json state\` to see what gh returns, then re-run" ;;
  esac
  PR="$pr" BRANCH="$branch" bash "$cleanup" cleanup-preview >/dev/null ||
    die "deleting the preview of #$pr failed (output above); re-run the sweep"
  swept+=("#$pr")
done
if [ "${#swept[@]}" -eq 0 ]; then
  echo "sweep-closed-previews: no closed pull request's preview remains on $branch"
else
  echo "sweep-closed-previews: deleted the previews of ${swept[*]} from $branch"
fi
