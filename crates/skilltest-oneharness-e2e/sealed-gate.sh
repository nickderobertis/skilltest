#!/usr/bin/env bash
#
# The gate's run of the sealed-domain journey (tests/sealed_domain.rs): install
# the oneharness release `just install-oneharness`'s default names into a
# scratch directory under target/, then run the journey against it and the CLI
# `skilltest-cli:build` produced. The project's `test` target runs this after
# compiling the rest of the suite, so `just check` and CI's test-linux run it.
#
# Linux only, like the journey itself (oneharness states its macOS sealed runs
# were not measured); elsewhere it does nothing. Needs `gh` authenticated for the
# download (GH_TOKEN in CI). Quiet apart from the installer's one line and
# cargo's test summary; a failure names the failing assertion.
set -euo pipefail

[ "$(uname -s)" = Linux ] || exit 0

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
bin_dir="$root/target/oneharness-e2e/bin"

ONEHARNESS_INSTALL_DIR="$bin_dir" just --justfile "$root/justfile" install-oneharness ||
  {
    echo "sealed-gate: could not install oneharness through \`just install-oneharness\`; its error is above — authenticate gh (gh auth login, or GH_TOKEN) and re-run" >&2
    exit 1
  }

SKILLTEST_ONEHARNESS_BIN="$bin_dir/oneharness" \
  cargo test --locked -p skilltest-oneharness-e2e --test sealed_domain
