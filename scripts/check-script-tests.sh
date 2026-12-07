#!/usr/bin/env bash
# Every shell script under scripts/ is run by a committed test — the bar shell
# carries in place of a line-coverage number (AGENTS.md, "Coverage"). A script
# counts as tested when a committed test file, or a project target's command,
# names it by file name; a test is a `*-test.sh`/`test-*.sh` script, a
# `*-test.py`/`test_*.py`/`*.test.{ts,mjs}` file, or any file under a `tests/`
# directory. The scripts that are tests themselves need no test of their own.
#
#   scripts/check-script-tests.sh [repo]   # default: the repository holding it
#
# Quiet on success, one line. On failure it names each untested script and the fix.
set -euo pipefail

repo="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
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

evidence=()
scripts=()
while IFS= read -r -d '' path; do
  if is_test "$path"; then
    evidence+=("$path")
  else
    case "$path" in
      */project.json) evidence+=("$path") ;;
      scripts/*.sh) scripts+=("$path") ;;
    esac
  fi
done < <(git -C "$repo" ls-files -z)
[ "${#scripts[@]}" -gt 0 ] || {
  echo "check-script-tests: no scripts under $repo/scripts; run it from a complete checkout" >&2
  exit 2
}

untested=()
for script in "${scripts[@]}"; do
  name="${script##*/}"
  found=""
  for file in "${evidence[@]}"; do
    if grep -qF -- "$name" "$repo/$file"; then
      found=1
      break
    fi
  done
  [ -n "$found" ] || untested+=("$script")
done

if [ "${#untested[@]}" -gt 0 ]; then
  for script in "${untested[@]}"; do
    echo "check-script-tests: $script is run by no committed test; add a \`${script%.sh}-test.sh\` that runs it (doubling any network or host tool) and call it from the project's \`test\` target" >&2
  done
  exit 1
fi
echo "check-script-tests: all ${#scripts[@]} scripts under scripts/ are run by a committed test"
