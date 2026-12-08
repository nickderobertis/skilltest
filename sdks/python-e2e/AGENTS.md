# sdks/python-e2e — `skilltest-sdk-e2e`

Nx project `skilltest-sdk-e2e` (`type:e2e`, `lang:python`): the Python SDK's
journeys through the **built** CLI and the fake provider — `run_skill`,
streaming, code-defined cases, mocks/spies, config overrides, the real
oneharness seam and the per-platform wheels — plus the host-tool journeys: the
built wheel's typing marker, and that contract regeneration keeps it. A uv workspace member that
publishes nothing (`package = false`) and depends on `skilltest-sdk`, so it
runs against the installed workspace package.

- Run: `just test-e2e` (the affected e2e projects; nx builds `skilltest-cli` first;
  `SKILLTEST_BIN`/`SKILLTEST_PROVIDER` point at `target/debug`).
- Its `pytest --cov=skilltest_sdk` data joins the SDK's own in the root
  project's `coverage-python`, which holds the 95% bar over the union; never add
  a per-project `--cov-fail-under`.
- A test that needs no CLI belongs in `sdks/python/tests`, the fast tier.
