# scripts/ — `skilltest-scripts`

Nx project `skilltest-scripts` (`type:lib`, `lang:bash`): the repository's bash
glue — release, install, gate and contract-generation scripts, and
`e2e-lib.sh`, the library the live harness projects and
`skilltest-oneharness-e2e` source (each names this project in
`implicitDependencies`; the edge cannot start a live suite, which the
`type:live` tag keeps out of both gate tiers). Bash, tested on Linux and macOS; each script
sets `set -euo pipefail` and names its fix on failure. The one exception is
`install.sh`: end users pipe it into `sh`, so it is POSIX sh, takes `pipefail`
only where the shell has it, and parses no download through a pipeline;
`shellcheck` lints it as sh and `install-test.sh` runs it under `sh`.

- `test` is uncached because most tests copy the whole tracked tree. A test
  that drives a real host tool (Git, `just`) joins `skilltest-scripts-git` instead, and
  a release script's journey `skilltest-scripts-release`.
- A new script gets a `<name>-test.sh` beside it, added to a `test` target;
  `check-script-tests.sh` fails while a script has none.
- Workflows call these scripts by path; moving one is a workflow change.
- The release journey that builds for real is `release-packaging`
  (`scripts/release-packaging`); `budgets-gate` and `install-smoke` are their
  own projects.
- `actions-budget-figures.sh`, `coverage-unit.sh`, `gate-time.sh` and the
  `.mjs` files beside them are the create-repo composer's bytes: never edit or
  reformat them (the `format` targets skip them); re-run the composer instead.
