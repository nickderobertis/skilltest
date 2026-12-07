# scripts/ — `skilltest-scripts`

Nx project `skilltest-scripts` (`type:lib`, `lang:bash`): the repository's bash
glue — release, install, gate and contract-generation scripts, and
`e2e-lib.sh`, the library the live harness projects source (they name this
project in `implicitDependencies`). Bash, tested on Linux and macOS; each script
sets `set -euo pipefail` and names its fix on failure.

- `format-check`/`lint`: shfmt (style from the root `.editorconfig`) and
  shellcheck over every `scripts/*.sh`, both pinned once in the root
  `pyproject.toml`. `test`: each `<script>-test.sh`, network and host tools
  doubled, then `check-script-tests.sh` — the gate that every script here is
  run by a committed test. Uncached: most tests copy the whole tracked tree.
- A new script gets a `<name>-test.sh` beside it, added to `test`'s commands.
- Workflows call these scripts by path; moving one is a workflow change.
- The release journey that builds for real is `release-packaging`
  (`scripts/release-packaging`); `budgets-gate` is its own project.
