# plugins/pytest — `skilltest-pytest`

Nx project `skilltest-pytest` (`type:plugin`, `lang:python`). pytest collection
of `*.skilltest.yaml` files as test items, built on — and re-exporting —
`skilltest-sdk`.

<!-- llmlint: ignore-block[agents_md_durable_and_terse] Every project's AGENTS.md states what it proves, what it depends on and how to run it (AGENTS.md "Conventions"); these bullets are that required record for this project — the entry point a reader of this subtree needs — not a copy of its tests or targets. -->

- **What it proves.** `bunx nx run skilltest-pytest:test` is the fast tier:
  the publish step, the uv workspace's single lock (including that
  `scripts/set-version.sh` moves both members and the lock). Collection, a
  failing case's report against the built CLI and the built wheel's typing
  marker are `skilltest-pytest-e2e` (`plugins/pytest-e2e`). `lint` (ruff),
  `format-check`, `typecheck` (ty), `build` (uv).
- **Depends on.** `skilltest-sdk` only; it reaches the CLI through the SDK.

<!-- llmlint: ignore-end[agents_md_durable_and_terse] -->

## Rules for this package

- `skilltest-pytest` consumes `skilltest-sdk` from the uv workspace in dev (the
  `[tool.uv.sources]` entry) and by an exact `skilltest-sdk==X.Y.Z` pin when
  published; `scripts/set-version.sh` keeps that pin in lockstep. PyPI builds
  from `[project]` metadata, so the workspace source never reaches the wheel.
- Settings come from `pytest.ini`/`pyproject.toml` (`skilltest_bin`,
  `skilltest_provider`, `skilltest_platforms`, `skilltest_models`,
  `skilltest_config`) or the `SKILLTEST_BIN`/`SKILLTEST_PROVIDER` env vars.
- Public API is re-exported from `skilltest_pytest/__init__.py`; no framework
  logic moves into the SDK.
