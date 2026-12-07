# scripts/ — `skilltest-scripts`

Nx project `skilltest-scripts` (`type:lib`, `lang:bash`): the repository's bash
glue — release, install, gate and contract-generation scripts, and
`e2e-lib.sh`, the library the live harness projects and
`skilltest-oneharness-e2e` source (the latter names this project in
`implicitDependencies`; the live projects are linted by an explicit
`run-many`, never selected as affected). Bash, tested on Linux and macOS; each script
sets `set -euo pipefail` and names its fix on failure.

- `test` is uncached because most tests copy the whole tracked tree. A test
  that drives a real host tool (Git) joins `skilltest-scripts-git` instead.
- A new script gets a `<name>-test.sh` beside it, added to a `test` target;
  `check-script-tests.sh` fails while a script has none.
- Workflows call these scripts by path; moving one is a workflow change.
- The release journey that builds for real is `release-packaging`
  (`scripts/release-packaging`); `budgets-gate` is its own project.
