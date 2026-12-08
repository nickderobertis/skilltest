# plugins/pytest-e2e — `skilltest-pytest-e2e`

Nx project `skilltest-pytest-e2e` (`type:e2e`, `lang:python`): the pytest
plugin's journeys through the **built** CLI and the fake provider — collecting
`*.skilltest.yaml` files as items and a failing case's report — plus the built
wheel's typing marker (a real `uv build`). A uv workspace
member that publishes nothing (`package = false`) and depends on
`skilltest-pytest`.

- Run: `just test-e2e` (the affected e2e projects; nx builds `skilltest-cli`
  first).
- Its `pytest --cov=skilltest_pytest` data (child pytest runs included, via
  `[tool.coverage.run] patch`) joins the plugin's own in the root project's
  `coverage-python`, which holds the 95% bar over the union.
- A test that needs no CLI belongs in `plugins/pytest/tests`, the fast tier.
