#!/usr/bin/env bash
# Test of scripts/open-release-pr.sh in a scratch clone with a real remote and
# `gh` doubled: for a release Nx selected it pushes the prepared tree as one
# `chore(release):` commit on release-plz-lockstep and opens the pull request
# with that version's changelog section, updates one already open, closes a
# stale one when the proposal is no longer its own, and names each failure.
#
# Quiet on success, one line. On failure it prints what the script said.
set -euo pipefail
cd "$(dirname "$0")/.." || {
  echo "open-release-pr-test: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}

work="$(mktemp -d)" || {
  echo "open-release-pr-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "open-release-pr-test: could not remove $work; delete it by hand" >&2' EXIT
repo="$work/repo" calls="$work/calls"

fail() {
  echo "open-release-pr-test: $1" >&2
  if [ -s "$work/out" ]; then
    echo "  what the script said:" >&2
    cat "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  echo "  fix scripts/open-release-pr.sh (or this test, if the contract changed on purpose), then rerun just release-targets-check" >&2
  exit 1
}

# gh: `pr list` prints $OPEN_PR (the open pull request's number, or nothing), or
# answers the JSON list $LISTED, cut to the script's own --json fields, through its
# --jq; every other call is recorded, and $GH_FAILS names a subcommand to refuse.
mkdir -p "$work/bin" || fail "could not create $work/bin; check that $work is writable"
cat >"$work/bin/gh" <<'DOUBLE' || fail "could not write the gh double; check that $work is writable"
#!/usr/bin/env bash
set -euo pipefail
if [ "$1 $2" = "pr list" ]; then
  [ "${GH_FAILS:-}" != list ] || { echo "gh: HTTP 401" >&2; exit 1; }
  [ -n "${LISTED:-}" ] || { echo "${OPEN_PR:-}"; exit 0; }
  fields="" filter=""
  while [ "$#" -gt 1 ]; do
    case "$1" in
      --json) fields="$2" ;;
      --jq) filter="$2" ;;
    esac
    shift
  done
  [ -n "$fields" ] && [ -n "$filter" ] || exit 64
  jq --arg fields "$fields" 'map(with_entries(select(.key as $k | $fields | split(",") | index($k))))' <<<"$LISTED" |
    jq -r "$filter"
  exit
fi
printf '%s\n' "$*" >>"$CALLS" || exit 70
[ "${GH_FAILS:-}" != "$2" ] || { echo "gh: HTTP 422" >&2; exit 1; }
DOUBLE
chmod +x "$work/bin/gh" || fail "could not make the gh double executable; check that $work is writable"

git_q() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
# A clone of a bare remote, one release behind the tree release-version prepared.
clone() { # <proposal>
  { rm -rf "$repo" "$work/remote.git" && git_q init --bare "$work/remote.git" && git_q init "$repo" &&
    mkdir -p "$repo/scripts" "$repo/target" && cp scripts/open-release-pr.sh "$repo/scripts/" &&
    printf 'target/\n' >"$repo/.gitignore" && printf 'version = "0.1.0"\n' >"$repo/Cargo.toml" &&
    printf '# Changelog\n\n## [0.1.0](x) - 2026-01-01\n\n- the first release\n' >"$repo/CHANGELOG.md" &&
    git_q -C "$repo" add . && git_q -C "$repo" commit -m "feat: the first release" &&
    git_q -C "$repo" remote add origin "$work/remote.git" && git_q -C "$repo" push origin main &&
    printf 'version = "0.1.1"\n' >"$repo/Cargo.toml" &&
    printf '# Changelog\n\n## [0.1.1](y) - 2026-02-02\n\n### Bug Fixes\n\n- *(sdk)* a fix\n\n## [0.1.0](x) - 2026-01-01\n\n- the first release\n' >"$repo/CHANGELOG.md" &&
    printf '%s\n' "$1" >"$repo/target/release-proposal"; } ||
    fail "could not build the scratch clone and its remote; check that git is on PATH and $work is writable"
}
# open [VAR=value...]: runs the script in the clone, output in $work/out.
open() {
  : >"$calls" || fail "could not reset $calls; check that $work is writable"
  env PATH="$work/bin:$PATH" CALLS="$calls" "$@" bash "$repo/scripts/open-release-pr.sh" >"$work/out" 2>&1
}
says() { [ "$(cat "$work/out")" = "$1" ] || fail "it did not print exactly '$1'"; }
refuses() { # <what> <exit status> <what it must say> [VAR=value...]
  local what="$1" want="$2" needle="$3" status=0
  shift 3
  open "$@" || status=$?
  [ "$status" -eq "$want" ] || fail "$what: expected exit $want, got $status"
  grep -Fq -- "$needle" "$work/out" || fail "$what: it did not say '$needle'"
}
pushed() { git -C "$work/remote.git" "$@" refs/heads/release-plz-lockstep 2>/dev/null; }
tip() { git -C "$work/remote.git" rev-parse --verify --quiet "$1" || true; }

clone "nx 0.1.1"
open || fail "it did not open the pull request of a release Nx selected"
says "open-release-pr: opened the release pull request for 0.1.1"
[ "$(pushed log -1 --format='%s|%an')" = "chore(release): 0.1.1|github-actions[bot]" ] ||
  fail "the pushed branch does not end in the bot's 'chore(release): 0.1.1' commit"
[ "$(pushed show --name-only --format=)" = "$(printf 'CHANGELOG.md\nCargo.toml')" ] ||
  fail "the release commit does not carry exactly the prepared files"
[ "$(tip "refs/heads/release-plz-lockstep^")" = "$(tip refs/heads/main)" ] ||
  fail "the release commit is not one commit on top of main"
expected="pr create --head release-plz-lockstep --title chore(release): 0.1.1 --body 
### Bug Fixes

- *(sdk)* a fix
"
[ "$(cat "$calls")" = "${expected%$'\n'}" ] || fail "it did not open the pull request titled for the version, with that version's changelog section: $(cat "$calls")"

# One already open is pushed over and retitled, not opened twice.
clone "nx 0.1.1"
open OPEN_PR=12 || fail "it did not update the pull request already open"
says "open-release-pr: updated the release pull request #12 to 0.1.1"
[ "$(cat "$calls")" = "pr edit 12 --title chore(release): 0.1.1" ] || fail "it did not only retitle the open pull request"
[ -n "$(tip refs/heads/release-plz-lockstep)" ] || fail "it did not push the branch of the pull request it updated"

# A fork's pull request on the same branch name is neither retitled nor closed.
outside='{"number":3,"isCrossRepository":true}'
clone "nx 0.1.1"
open LISTED="[$outside,{\"number\":12,\"isCrossRepository\":false}]" || fail "it did not update its own pull request listed after a fork's"
[ "$(cat "$calls")" = "pr edit 12 --title chore(release): 0.1.1" ] || fail "it did not retitle only its own pull request: $(cat "$calls")"
for stranger in "$outside" '{"number":4}'; do
  clone "nx 0.1.1"
  open LISTED="[$stranger]" || fail "it did not open its own pull request beside one not known to be this repository's"
  says "open-release-pr: opened the release pull request for 0.1.1"
  grep -q '^pr create ' "$calls" || fail "it did not open a pull request of its own: $(cat "$calls")"
  clone none
  open LISTED="[$stranger]" || fail "it failed beside a pull request not known to be this repository's"
  says "open-release-pr: no release for this script to open"
  [ ! -s "$calls" ] || fail "it closed a pull request not known to be this repository's: $(cat "$calls")"
done

# A proposal that is not Nx's own leaves nothing of an earlier one open.
for proposal in none "release-plz 0.1.1"; do
  clone "$proposal"
  open OPEN_PR=12 || fail "it did not close the stale pull request for the proposal '$proposal'"
  says "open-release-pr: closed the stale release pull request #12"
  grep -Fq "pr close 12 --delete-branch" "$calls" || fail "it did not close and delete the stale pull request's branch"
  open || fail "it failed with nothing to do for the proposal '$proposal'"
  says "open-release-pr: no release for this script to open"
  [ ! -s "$calls" ] || fail "it called gh with nothing to open or close"
  [ -z "$(tip refs/heads/release-plz-lockstep)" ] || fail "it pushed a branch for the proposal '$proposal'"
done

clone "nx 0.1.1"
refuses "a refused pull request" 1 "gh could not open the release pull request" GH_FAILS=create
clone "nx 0.1.1"
refuses "an unreadable pull-request list" 1 "gh could not list the open pull requests" GH_FAILS=list
clone "nx 0.1.1"
git_q -C "$repo" remote set-url origin "$work/no-such-remote.git" || fail "could not repoint the scratch remote"
refuses "a push the remote refuses" 1 "could not commit and push release-plz-lockstep"
[ ! -s "$calls" ] || fail "it opened a pull request for a branch it could not push"
clone "nx latest"
refuses "a proposal that is not a version" 2 "proposes 'latest', not X.Y.Z"
clone "something else"
refuses "a proposal it does not know" 2 "holds 'something else', not a proposal"
# What it acts on is held to its shape first: release-plz's version, the pull
# request gh names, and the changelog section the new pull request is described by.
clone "release-plz latest"
refuses "a release-plz proposal that is not a version" 2 "proposes 'latest', not X.Y.Z" OPEN_PR=12
[ ! -s "$calls" ] || fail "it closed a pull request for a proposal it refused"
clone "nx 0.1.1"
refuses "a pull request gh does not number" 1 "gh named 'twelve' as release-plz-lockstep's open pull request, not a number" OPEN_PR=twelve
[ -z "$(tip refs/heads/release-plz-lockstep)" ] || fail "it pushed a branch after gh named no pull-request number"
# One good line does not make a value: each is held whole.
clone "nx 0.1.1"
refuses "a pull request gh numbers on one line of two" 1 "as release-plz-lockstep's open pull request, not a number" OPEN_PR=$'12\ninvalid'
[ -z "$(tip refs/heads/release-plz-lockstep)" ] || fail "it pushed a branch after gh answered with two lines"
clone $'nx 0.1.1\nlatest'
refuses "a proposal with a version on one line of two" 2 "not X.Y.Z"
[ -z "$(tip refs/heads/release-plz-lockstep)" ] || fail "it pushed a branch for a two-line proposal"
clone $'release-plz 0.1.1\nlatest'
refuses "a release-plz proposal with a version on one line of two" 2 "not X.Y.Z" OPEN_PR=12
[ ! -s "$calls" ] || fail "it closed a pull request for a two-line proposal"
clone "nx 0.1.2"
refuses "a version CHANGELOG.md has no section for" 1 "CHANGELOG.md has no section for 0.1.2"
[ ! -s "$calls" ] || fail "it opened a pull request with nothing to describe it"
[ -z "$(tip refs/heads/release-plz-lockstep)" ] || fail "it pushed a branch for a release CHANGELOG.md does not describe"
rm "$repo/target/release-proposal" || fail "could not remove the scratch proposal"
refuses "no proposal" 2 "target/release-proposal is missing; run just release-version first"
env PATH="$work/bin:$PATH" CALLS="$calls" bash "$repo/scripts/open-release-pr.sh" extra >"$work/out" 2>&1 && fail "it accepted an argument"
grep -Fq "it takes no arguments and received 1" "$work/out" || fail "it did not name the argument it refused"

echo "open-release-pr-test: opens, updates and closes the Nx-selected release pull request, and names each refused step and invalid proposal"
