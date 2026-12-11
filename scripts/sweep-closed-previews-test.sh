#!/usr/bin/env bash
# Test of scripts/sweep-closed-previews.sh against a real bare Git repository
# standing in for gh-pages, with only `gh` (each pull request's state) and
# screencomp's cleanup script doubled: the double records which preview it was
# asked to delete. A closed or merged pull request's preview is deleted and an
# open one's kept; a missing gallery branch is a quiet no-op; a `gh` failure, an
# unknown state, a failed deletion, an unreadable remote, a failed clone or
# listing and an unwritable scratch directory each exit 1 naming the cause; bad
# invocations exit 2 before touching anything.
#
# Quiet on success, one line. On failure it prints what the script said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "sweep-closed-previews-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}
script="$PWD/scripts/sweep-closed-previews.sh"

work="$(mktemp -d)" || {
  echo "sweep-closed-previews-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "sweep-closed-previews-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "sweep-closed-previews-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the script said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  echo "  fix scripts/sweep-closed-previews.sh (or this test, if the contract changed on purpose)" >&2
  exit 1
}

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
seed="$work/seed"
git init --quiet --bare "$work/remote.git" || fail "could not create the bare repository"
git init --quiet "$seed" || fail "could not create the seed repository"
git -C "$seed" checkout --quiet -b gh-pages || fail "could not create the seed's gh-pages branch"
for dir in x64 pr-1 pr-2 pr-3 pr-abc; do
  mkdir "$seed/$dir" || fail "could not create $seed/$dir"
  echo "$dir" >"$seed/$dir/index.html" || fail "could not write $seed/$dir/index.html"
done
git -C "$seed" add -A || fail "could not stage the seed gallery"
git -C "$seed" commit --quiet -m gallery || fail "could not commit the seed gallery"
git -C "$seed" push --quiet "$work/remote.git" gh-pages gh-pages:pages-alt ||
  fail "could not push the seed gallery"
# A gallery holding the main shots and no preview at all.
git -C "$seed" checkout --quiet --orphan shots-only || fail "could not create the shots-only branch"
git -C "$seed" rm -rq --cached . || fail "could not clear the shots-only index"
git -C "$seed" add x64 || fail "could not stage the shots-only gallery"
git -C "$seed" commit --quiet -m shots || fail "could not commit the shots-only gallery"
git -C "$seed" push --quiet "$work/remote.git" shots-only || fail "could not push the shots-only gallery"

# `gh pr view <n>` answers STATE_<n> (default OPEN); GH_FAILS makes it exit 1.
# The `git` double passes through to the real git unless GIT_FAILS names the
# subcommand (clone, ls-tree) to fail, or GIT_RECORD names a file: then it records
# its arguments there and answers 2 (no such branch) without reaching any remote.
# It is on PATH only in the cases that use it.
mkdir "$work/bin" "$work/gitbin" || fail "could not create the doubles' directories under $work"
cat >"$work/bin/gh" <<'EOF' || fail "could not write the gh double under $work/bin"
#!/usr/bin/env bash
set -euo pipefail
[ "$1 $2" = "pr view" ] || { echo "gh double: unexpected call: $*" >&2; exit 1; }
[ -z "${GH_FAILS:-}" ] || { echo "HTTP 401: Bad credentials" >&2; exit 1; }
var="STATE_$3"
echo "${!var:-OPEN}"
EOF
real_git="$(command -v git)" || fail "git is not on PATH"
cat >"$work/gitbin/git" <<EOF || fail "could not write the git double under $work/gitbin"
#!/usr/bin/env bash
set -euo pipefail
for arg in "\$@"; do
  [ "\$arg" != "\${GIT_FAILS:-}" ] || { echo "fatal: \$arg failed" >&2; exit 128; }
done
if [ -n "\${GIT_RECORD:-}" ]; then
  echo "\$*" >>"\$GIT_RECORD" || { echo "git double: cannot record to \$GIT_RECORD" >&2; exit 70; }
  exit 2
fi
exec "$real_git" "\$@"
EOF
# The cleanup double records PR, BRANCH and REMOTE_URL; CLEANUP_FAILS makes it exit 1.
cat >"$work/cleanup.sh" <<'EOF' || fail "could not write the cleanup double under $work"
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = cleanup-preview ] || { echo "cleanup double: unexpected subcommand $1" >&2; exit 1; }
[ -z "${CLEANUP_FAILS:-}" ] || { echo "push rejected" >&2; exit 1; }
echo "$PR $BRANCH $REMOTE_URL" >>"$CALLS" || { echo "cleanup double: cannot record to $CALLS" >&2; exit 70; }
echo "removed pr-$PR"
EOF
chmod +x "$work/bin/gh" "$work/gitbin/git" "$work/cleanup.sh" || fail "could not make the doubles executable"

# sweep <expected exit> [VAR=value ...] -- [args]: runs the script, output in $work/out.
sweep() {
  local expected="$1" status=0
  shift
  local -a vars=(PATH="$work/bin:$PATH")
  while [ "$1" != -- ]; do
    vars+=("$1")
    shift
  done
  shift
  : >"$work/calls" || fail "could not reset $work/calls"
  env -u GIT_TOKEN REPO=owner/repo REMOTE_URL="file://$work/remote.git" CALLS="$work/calls" \
    "${vars[@]}" bash "$script" "$@" >"$work/out" 2>&1 || status=$?
  [ "$status" -eq "$expected" ] || fail "expected exit $expected with ${vars[*]} $*, got $status"
}
says() { grep -Fq -- "$1" "$work/out" || fail "the output does not say '$1'"; }
failing_git="PATH=$work/gitbin:$work/bin:$PATH"

sweep 0 STATE_1=MERGED STATE_3=CLOSED -- "$work/cleanup.sh"
says "deleted the previews of #1 #3 from gh-pages"
[ "$(cat "$work/calls")" = "1 gh-pages file://$work/remote.git
3 gh-pages file://$work/remote.git" ] || fail "expected deletions of #1 and #3 only, got: $(cat "$work/calls")"
[ "$(wc -l <"$work/out")" -eq 1 ] || fail "a successful sweep printed more than one line"

sweep 0 -- "$work/cleanup.sh"
says "no closed pull request's preview remains on gh-pages"
[ ! -s "$work/calls" ] || fail "an open pull request's preview was deleted"

sweep 0 BRANCH=no-such-branch -- "$work/cleanup.sh"
says "no no-such-branch branch yet; nothing to sweep"

sweep 0 BRANCH=pages-alt STATE_2=CLOSED -- "$work/cleanup.sh"
says "deleted the previews of #2 from pages-alt"
[ "$(cat "$work/calls")" = "2 pages-alt file://$work/remote.git" ] ||
  fail "expected #2 deleted from pages-alt, got: $(cat "$work/calls")"

sweep 0 BRANCH=shots-only STATE_1=CLOSED -- "$work/cleanup.sh"
says "no closed pull request's preview remains on shots-only"
[ ! -s "$work/calls" ] || fail "a gallery with no preview asked for a deletion"

# With no REMOTE_URL the remote is the token-authenticated GitHub URL.
sweep 0 "$failing_git" GIT_RECORD="$work/git-calls" REMOTE_URL= GIT_TOKEN=tok -- "$work/cleanup.sh"
says "no gh-pages branch yet; nothing to sweep"
grep -Fq "ls-remote --exit-code --heads https://x-access-token:tok@github.com/owner/repo.git refs/heads/gh-pages" \
  "$work/git-calls" || fail "the remote was not the token-authenticated URL: $(cat "$work/git-calls")"

sweep 1 STATE_1=CLOSED GH_FAILS=1 -- "$work/cleanup.sh"
says "gh could not read the state of #1 in owner/repo"

sweep 1 STATE_1=DRAFT -- "$work/cleanup.sh"
says "gh answered state 'DRAFT' for #1"

sweep 1 STATE_1=CLOSED CLEANUP_FAILS=1 -- "$work/cleanup.sh"
says "deleting the preview of #1 failed"

sweep 1 REMOTE_URL="file://$work/absent.git" -- "$work/cleanup.sh"
says "git ls-remote of owner/repo failed (exit 128): fatal:"

sweep 1 "$failing_git" GIT_FAILS=clone -- "$work/cleanup.sh"
says "cannot clone gh-pages of owner/repo"

sweep 1 "$failing_git" GIT_FAILS=ls-tree -- "$work/cleanup.sh"
says "cannot list the previews on gh-pages"

sweep 1 TMPDIR="$work/absent-tmp" -- "$work/cleanup.sh"
says "cannot create a scratch directory"

sweep 2 REMOTE_URL= -- "$work/cleanup.sh"
says "GIT_TOKEN (or REMOTE_URL) is required"

sweep 2 BRANCH='gh-*' -- "$work/cleanup.sh"
says "BRANCH must be a plain branch name, got 'gh-*'"

sweep 2 REMOTE_URL=--upload-pack=evil -- "$work/cleanup.sh"
says "REMOTE_URL must be a repository URL"

sweep 2 REPO=not-a-repo -- "$work/cleanup.sh"
says "REPO must be owner/name"

sweep 2 -- "$work/absent.sh"
says "no cleanup script at $work/absent.sh"

sweep 2 --
says "usage:"

echo "sweep-closed-previews-test: 19 cases (sweep, other branch, no-op, token remote, missing branch, gh/state/cleanup/git/scratch failures, bad invocations) behave"
