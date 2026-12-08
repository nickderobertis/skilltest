# Budgets gate

`budgets-gate-test.sh` proves that `just budgets all` reaches every
`budgets.yaml` and fails, naming the file, when one is over.

- A new `budgets.yaml` is picked up with no edit here; its owning project needs
  a `budgets` (or host-labelled `budgets-host`) target, or the case fails.
- A budget labelled `release-tail`, `host-variable` or `ci-report` is checked
  by another run (a release, a timed `just gate`, the `budgets` CI job), so the
  case skips it; a file holding only those is counted, not induced.
- Only `pool-maintenance/measure.sh` is stubbed (it builds the workspace twice;
  `pool-maintenance-measure-test` proves it). Stub any other measurement only
  for the same reason, and name the test that proves it instead.
- Run it with `just test-e2e` (its `test` target, about a minute); it needs a
  bootstrapped checkout, whose `node_modules` and `.venv` the copy links.
