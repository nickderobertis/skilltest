#!/usr/bin/env bash
# Test of the gate's own budget entry point: the justfile's `budgets` recipe,
# which `just check` runs first, reaching every budgets file in the tree through
# the Nx `budgets`/`budgets-host` targets and failing the gate when one is over.
#
# It works in a scratch copy of the working tree (tracked and untracked files,
# never the ignored ones; every node_modules, .venv and the pinned screencomp
# `just bootstrap` provisions under .github/.tools linked in), so the checkout
# is never edited and a killed run leaves nothing to restore. Per budgets file:
#   * that file's thresholds are replaced with a fixture threshold of 0 against
#     `direction: max`, so its real measurement is over;
#   * `just budgets all` must exit non-zero and name that file's budget as over;
#   * the file is restored, and the next case starts from the committed budgets.
# Last, with every file restored, the same recipe must pass.
#
# pool-maintenance's measure.sh builds the whole workspace twice, so in the copy
# it is replaced by a stub reporting 1 second; its own command path is proved by
# pool-maintenance/measure-test. Every other measurement is the real one.
#
# Quiet on success, one line. On failure it names the case and the recipe's output.
# Needs git, just, bun, uv and node (`just bootstrap`).
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)" || {
  echo "budgets-gate-test: cannot locate the repository root above $0; run it from a complete checkout" >&2
  exit 1
}
work="$(mktemp -d)" || {
  echo "budgets-gate-test: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable" >&2
  exit 1
}
trap 'rm -rf "$work" || echo "budgets-gate-test: could not remove $work; delete it by hand" >&2' EXIT

fail() {
  echo "budgets-gate-test: $1 — fix the justfile's budgets recipe, the project's budgets target or the budgets file it names (or this test, if the rule changed on purpose)" >&2
  exit 1
}

for tool in git just bun uv node; do
  command -v "$tool" >/dev/null || fail "needs \`$tool\` on PATH; run \`just bootstrap\`"
done

tree="$(cd "$root" && git ls-files -co --exclude-standard)" || fail "git cannot list the files under $root"
files=()
manifests=()
while IFS= read -r path; do
  case "$path" in
    budgets.yaml | budgets.yml | */budgets.yaml | */budgets.yml) files+=("$path") ;;
    package.json | */package.json) manifests+=("$path") ;;
  esac
done <<<"$tree"
[ "${#files[@]}" -gt 0 ] || fail "found no budgets.yaml in the tree; the gate's budget entry point has nothing to prove"

repo="$work/repo"
mkdir -p "$repo" || fail "cannot create $repo"
(cd "$root" && git ls-files -co --exclude-standard -z | while IFS= read -r -d '' f; do if [ -e "$f" ]; then printf '%s\0' "$f"; fi; done |
  tar --null -T - -cf -) | tar -xf - -C "$repo" || fail "cannot copy the working tree into $repo"
# The .github tests drive real git against the tree, so the copy is a repository.
# `node_modules/`, `.venv/` and `.github/.tools/` ignore only directories, so the
# links below are excluded by name, or git would list them as files.
(cd "$repo" && git init -q && printf 'node_modules\n.venv\n.tools\n' >>.git/info/exclude && git add -A &&
  git -c user.name=budgets-gate-test -c user.email=budgets-gate-test@invalid commit -q --no-verify -m fixture) >/dev/null ||
  fail "cannot make $repo a git repository"
# bun's isolated install keeps a node_modules beside each workspace's
# package.json, linking into the root's. The .github tests resolve the capture
# matrix through the screencomp bootstrap installs into .github/.tools, which a
# CI runner has nowhere else on PATH.
links=(.venv node_modules .github/.tools)
for manifest in "${manifests[@]}"; do
  dir="$(dirname "$manifest")"
  if [ "$dir" != . ] && [ -d "$root/$dir/node_modules" ]; then links+=("$dir/node_modules"); fi
done
for dir in "${links[@]}"; do
  [ -e "$root/$dir" ] || fail "$root/$dir is missing; run \`just bootstrap\`"
  ln -s "$root/$dir" "$repo/$dir" || fail "cannot link $dir into $repo"
done
cat >"$repo/pool-maintenance/measure.sh" <<'STUB' || fail "cannot stub measure.sh in $repo"
#!/usr/bin/env bash
set -euo pipefail
printf '{"value": 1}\n' >"$ONEBUDGETSPEC_RESULT" || {
  echo "measure.sh stub: cannot write the result to $ONEBUDGETSPEC_RESULT; check that the path onebudgetspec passed is writable" >&2
  exit 1
}
STUB

# gate: runs the recipe in the copy; sets $out (stdout and stderr) and $code.
gate() {
  code=0
  (cd "$repo" && env -u NX_BASE NX_TUI=false NX_DAEMON=false NX_NO_CLOUD=true NX_SKIP_NX_CACHE=true \
    just budgets all) >"$work/out" 2>&1 || code=$?
  out="$(cat "$work/out")" || fail "cannot read the captured output in $work/out"
}

for file in "${files[@]}"; do
  cp "$repo/$file" "$work/saved.yaml" || fail "cannot save $file"
  ids="$(uv run --no-sync python -c 'import sys, yaml; print("\n".join(b["id"] for b in yaml.safe_load(open(sys.argv[1]))["budgets"]))' "$repo/$file")" ||
    fail "cannot read the budget ids from $file"
  sed -E 's/^([[:space:]]*)threshold:.*/\1threshold: 0/' "$work/saved.yaml" >"$repo/$file" ||
    fail "cannot write the fixture threshold into $file"
  grep -q 'threshold: 0' "$repo/$file" || fail "$file has no threshold line to replace"
  gate
  cp "$work/saved.yaml" "$repo/$file" || fail "cannot restore $file in the copy"
  [ "$code" -ne 0 ] || fail "$file over its fixture threshold: \`just budgets all\` exited 0: $out"
  [[ "$out" == *"$file"* ]] || fail "$file over its fixture threshold: the recipe's output does not name the file: $out"
  while IFS= read -r id; do
    [[ "$out" == *"budget $id: actual "*", budget 0 "*"— over"* ]] ||
      fail "$file over its fixture threshold: the output does not report $id as over: $out"
  done <<<"$ids"
done

gate
[ "$code" -eq 0 ] || fail "every budgets file restored: expected \`just budgets all\` to pass, got exit $code: $out"

echo "budgets-gate-test: ok (${#files[@]} budgets files)"
