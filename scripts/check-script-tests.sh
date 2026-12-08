#!/usr/bin/env bash
# Every shell script under scripts/ is named by a committed test — the bar shell
# carries in place of a line-coverage number (AGENTS.md, "Coverage"). A script
# counts as tested when a committed test file names it by file name on a line
# that is not a comment; a test is a `*-test.sh`/`test-*.sh` script, a
# `*-test.py`/`test_*.py`/`*.test.{ts,mjs}` file, or any file under a `tests/`
# directory. A production target that merely calls a script is no evidence. The
# scripts that are tests themselves need no test of their own.
#
#   scripts/check-script-tests.sh [repo]   # default: the repository holding it
#
# Quiet on success, one line. On failure it names each untested script and the fix.
set -euo pipefail

repo="${1:-}"
if [ -z "$repo" ]; then
  repo="$(cd "$(dirname "$0")/.." && pwd)" || {
    echo "check-script-tests: cannot resolve the repository holding $0; pass the repository root as the first argument" >&2
    exit 2
  }
fi
git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || {
  echo "check-script-tests: $repo is not a git checkout; pass the repository root" >&2
  exit 2
}

is_test() {
  case "${1##*/}" in
    *-test.sh | test-*.sh | *-test.py | test_*.py | *.test.ts | *.test.mjs) return 0 ;;
  esac
  case "/$1" in */tests/*) return 0 ;; esac
  return 1
}

tracked="$(git -C "$repo" ls-files)" || {
  echo "check-script-tests: git could not list the files tracked in $repo; repair the checkout (git status) and re-run" >&2
  exit 2
}
evidence=()
scripts=()
while IFS= read -r path; do
  if is_test "$path"; then
    evidence+=("$path")
  else
    case "$path" in scripts/*.sh) scripts+=("$path") ;; esac
  fi
done <<<"$tracked"
[ "${#scripts[@]}" -gt 0 ] || {
  echo "check-script-tests: no scripts under $repo/scripts; run it from a complete checkout" >&2
  exit 2
}

untested=()
for script in "${scripts[@]}"; do
  name="${script##*/}"
  found=""
  for file in "${evidence[@]}"; do
    status=0
    lines="$(grep -F -- "$name" "$repo/$file")" || status=$?
    [ "$status" -le 1 ] || {
      echo "check-script-tests: could not read $file; check its permissions and re-run" >&2
      exit 2
    }
    if [ "$status" -eq 0 ] && grep -qvE '^[[:space:]]*(#|//)' <<<"$lines"; then
      found=1
      break
    fi
  done
  [ -n "$found" ] || untested+=("$script")
done

if [ "${#untested[@]}" -gt 0 ]; then
  for script in "${untested[@]}"; do
    echo "check-script-tests: $script is named by no committed test outside a comment; add a \`${script%.sh}-test.sh\` that runs it (doubling any network or host tool) and call it from the project's \`test\` target" >&2
  done
  exit 1
fi
echo "check-script-tests: all ${#scripts[@]} scripts under scripts/ are named by a committed test"
