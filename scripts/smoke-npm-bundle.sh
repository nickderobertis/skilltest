#!/usr/bin/env bash
# Bundle smoke (npm): prove a published-shape `@skill-test/sdk` runs the CLI
# **bundled in its platform package**. Pack the SDK, the matching
# `@skill-test/cli-*` package (binary staged), and the vitest plugin; install the
# tarballs into a fresh project; run a case through the plugin with SKILLTEST_BIN
# unset and no `skilltest` on PATH — so a pass can only come from the bundle.
#
#   scripts/smoke-npm-bundle.sh <rust-target> <cli-binary> <fake-provider>
#
# Assumes `bun install` has run at the repo root (workspace deps available).
# Quiet on success; on failure the vitest output is the diagnosis.
set -euo pipefail

# Absolutize the binary args against the caller's cwd *before* we chdir, because
# the smoke runs the plugin from a temp consumer project — a relative provider
# path would not resolve from there.
abspath() { case "$1" in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "$PWD" "$1" ;; esac }

target="${1:-}"
cli_arg="${2:-}"
provider_arg="${3:-}"
if [ -z "$target" ] || [ -z "$cli_arg" ] || [ -z "$provider_arg" ]; then
  echo "error: usage: smoke-npm-bundle.sh <rust-target> <cli-binary> <fake-provider>" >&2
  exit 2
fi
cli="$(abspath "$cli_arg")"
provider="$(abspath "$provider_arg")"

cd "$(dirname "$0")/.." || {
  echo "error: smoke-npm-bundle.sh could not enter the repository root above $0; run it from a complete checkout" >&2
  exit 1
}

if [ ! -f "$cli" ] || [ ! -f "$provider" ]; then
  echo "error: cli or provider not found: $cli / $provider; build both with \`cargo build -p skilltest-cli -p skilltest-fake-provider\`, or pass the paths of existing binaries" >&2
  exit 2
fi
if command -v skilltest >/dev/null 2>&1; then
  echo "error: a 'skilltest' is on PATH ($(command -v skilltest)) — the smoke could not prove the bundle is used; drop its directory from PATH and rerun" >&2
  exit 1
fi

work="$(mktemp -d)" || {
  echo "error: could not create a scratch directory; check that ${TMPDIR:-/tmp} is writable and has free space" >&2
  exit 1
}
cleanup() {
  rm -rf "$work" || echo "warning: could not remove $work; remove it by hand" >&2
}
trap cleanup EXIT

# 1. Stage the binary into the matching platform package and pack all three
#    publishable packages. The platform package packs with `npm` so the binary
#    keeps its executable bit; the SDK + plugin pack with `bun pm pack`, the
#    command the release publishes them through, so their workspace:* deps
#    rewrite to versions (npm would not).
pkgdir="$(bash scripts/stage-npm-binary.sh "$target" "$cli")"
# Their nx build targets, without the task dependencies: the CLI is the one given.
for project in @skill-test/sdk @skill-test/vitest; do
  built="$(bunx nx run "$project:build" --exclude-task-dependencies 2>&1)" || {
    printf '%s\n' "$built" >&2
    echo "error: building $project failed (nx's output is above); run \`bunx nx run $project:build --exclude-task-dependencies\` to reproduce (a missing node_modules fails it: run \`just bootstrap\`)" >&2
    exit 1
  }
done
if [ -n "${4:-}" ]; then
  cp "$4"/skill-test-cli-*.tgz "$work/" || {
    echo 'npm bundle smoke: cannot copy staged carrier; check that staging produced a readable tarball and scratch space is writable' >&2
    exit 1
  }
else
  (
    cd "$pkgdir" || {
      echo "error: cannot enter the staged carrier $pkgdir; rerun scripts/stage-npm-binary.sh" >&2
      exit 1
    }
    npm pack --pack-destination "$work" >/dev/null
  ) || {
    echo "error: carrier packing failed; run npm pack in $pkgdir to reproduce" >&2
    exit 1
  }
fi
for pkg in sdks/typescript plugins/vitest; do
  (
    cd "$pkg" || {
      echo "error: cannot enter $pkg; run the smoke from a complete checkout" >&2
      exit 1
    }
    packed="$(bun pm pack --quiet --destination "$work" 2>&1)" || {
      printf '%s\n' "$packed" >&2
      exit 1
    }
  ) || {
    echo "error: packing $pkg failed (bun's output is above); run \`bun pm pack\` in $pkg to reproduce (a stale bun.lock workspace version fails it: run scripts/set-version.sh)" >&2
    exit 1
  }
done

# 2. Fresh consumer project: install the three tarballs + vitest. The non-host
#    platform packages are unpublished, but they are optionalDependencies so npm
#    skips the ones it cannot fetch; the host's is satisfied by its tarball.
proj="$work/proj"
fixture_failed() {
  echo "error: could not build the consumer project under $proj ($1); check that $work is writable and has free space" >&2
  exit 1
}
mkdir -p "$proj" || fixture_failed "its directory"
cp -r tests/fixtures/smoke "$proj/smoke" || fixture_failed "the smoke case"
cat >"$proj/package.json" <<'JSON' || fixture_failed "package.json"
{ "name": "bundle-smoke", "private": true, "type": "module" }
JSON
cat >"$proj/smoke.test.ts" <<'TS' || fixture_failed "smoke.test.ts"
import { skillTest } from "@skill-test/vitest";

skillTest("bundled binary runs the greeter", "smoke/greet.skilltest.yaml");
TS
if ! install_output="$(cd "$proj" && npm install --no-audit --no-fund --no-save \
  "$work"/skill-test-sdk-*.tgz \
  "$work"/skill-test-cli-*.tgz \
  "$work"/skill-test-vitest-*.tgz \
  vitest 2>&1)"; then
  echo "error: installing the packed tarballs into a fresh consumer project failed:" >&2
  echo "$install_output" >&2
  echo "hint: a missing @skill-test/* version usually means a stale bun.lock workspace version; run scripts/set-version.sh, then rerun the smoke" >&2
  exit 1
fi

# 3. Run the case through the plugin. SKILLTEST_BIN unset + the deterministic fake.
(cd "$proj" && env -u SKILLTEST_BIN SKILLTEST_PROVIDER="$provider" \
  ./node_modules/.bin/vitest run smoke.test.ts)

if (cd "$proj" && env -u SKILLTEST_BIN SKILLTEST_PROVIDER="$work/missing-provider" \
  ./node_modules/.bin/vitest run smoke.test.ts) >"$work/failure.log" 2>&1; then
  echo 'error: bundled npm plugin accepted a missing provider; inspect SDK error propagation' >&2
  exit 1
fi
grep -Ei 'provider|ENOENT|not found' "$work/failure.log" >/dev/null || {
  cat "$work/failure.log" >&2 || echo "(unreadable: $work/failure.log; rerun the plugin case by hand to see its output)" >&2
  echo 'npm bundle smoke: missing-provider failure had an unexpected diagnostic; reproduce the plugin case and inspect SDK error propagation' >&2
  exit 1
}

echo "npm bundle smoke ($target): ok"
