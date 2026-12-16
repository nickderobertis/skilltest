#!/usr/bin/env bash
# Exercise the public recipe with real just, Nx and Git in a small workspace.
# Test targets reject extra arguments so a forwarded selector fails the journey.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "test-e2e-selection: $1; fix the test-e2e recipe or its fixture" >&2
  [ ! -f "$work/output" ] || cat "$work/output" >&2
  exit 1
}

for tool in just bunx node git jq; do
  command -v "$tool" >/dev/null || fail "install $tool and rerun"
done
[ -d "$root/node_modules/nx" ] || fail "run just bootstrap-node first"

repo="$work/workspace with spaces"
mkdir -p "$repo/scripts"
cp "$root/justfile" "$repo/justfile"
cp "$root/scripts/nx-base.sh" "$repo/scripts/nx-base.sh"
ln -s "$root/node_modules" "$repo/node_modules"
node - "$repo" <<'JS'
const { mkdirSync, writeFileSync } = require('node:fs');
const { join } = require('node:path');
const root = process.argv[2];
const json = (path, value) => writeFileSync(join(root, path), JSON.stringify(value));
json('package.json', { name: 'selection-fixture', private: true });
json('nx.json', { affected: { defaultBase: 'main', legacy: true } });
writeFileSync(join(root, '.gitignore'), 'node_modules/\n.nx/\n');
writeFileSync(join(root, 'record.cjs'), `
const { appendFileSync } = require('node:fs');
if (process.argv.length !== 3) throw new Error('unexpected task arguments: ' + process.argv.slice(3));
appendFileSync(process.env.E2E_SELECTION_LOG, process.argv[2] + '\\n');
if (process.env.E2E_SELECTION_FAIL === process.argv[2]) process.exit(1);
`);
for (const [name, tags] of [
  ['library', ['type:lib']],
  ['consumer-e2e', ['type:e2e']],
  ['direct-e2e', ['type:e2e']],
  ['unaffected-e2e', ['type:e2e']],
  ['live', ['type:e2e', 'type:live']],
]) {
  const dir = `packages/${name}`;
  mkdirSync(join(root, dir), { recursive: true });
  writeFileSync(join(root, dir, 'input.txt'), 'base\n');
  const target = (task) => ({
    executor: 'nx:run-commands', cache: false,
    options: { command: `node record.cjs ${name}:${task}` },
  });
  const project = { name, tags, targets: { test: target('test') } };
  if (name === 'library') project.targets.build = target('build');
  if (name === 'consumer-e2e') {
    project.implicitDependencies = ['library'];
    project.targets.test.dependsOn = [{ projects: ['library'], target: 'build' }];
  }
  json(`${dir}/project.json`, project);
}
JS

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
git -C "$repo" init -q -b main
git -C "$repo" add .
git -C "$repo" -c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false commit -qm base
git -C "$repo" update-ref refs/remotes/origin/main HEAD
unset NX_BASE NX_HEAD
export NX_DAEMON=false NX_INTERACTIVE=false NX_TUI=false NX_SKIP_NX_CACHE=true
export E2E_SELECTION_LOG="$work/tasks"

run() {
  : >"$E2E_SELECTION_LOG"
  code=0
  (cd "$repo" && just test-e2e) >"$work/output" 2>&1 || code=$?
}

expect_tasks() {
  local actual
  actual="$(LC_ALL=C sort "$E2E_SELECTION_LOG")"
  [ "$actual" = "$1" ] || fail "expected tasks '$1', got '$actual'"
}

run
[ "$code" -eq 0 ] || fail "an empty selection failed"
expect_tasks ""

for project in library direct-e2e live; do
  printf 'changed\n' >>"$repo/packages/$project/input.txt"
done
run
[ "$code" -eq 0 ] || fail "affected e2e tests failed (exit $code)"
expect_tasks $'consumer-e2e:test\ndirect-e2e:test\nlibrary:build'

export E2E_SELECTION_FAIL=direct-e2e:test
run
[ "$code" -ne 0 ] || fail "a failing test target was reported as successful"
unset E2E_SELECTION_FAIL

export NX_BASE=missing-selection-base
run
[ "$code" -ne 0 ] || fail "an invalid base was reported as successful"
expect_tasks ""
grep -q 'does not resolve' "$work/output" || fail "the invalid-base diagnostic was lost"

echo "test-e2e-selection: empty, affected, failing and invalid-base journeys pass"
