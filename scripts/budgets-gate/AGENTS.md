# Budgets gate

`budgets-gate-test.sh` proves the gate's own budget entry point: `just budgets
all`, which `just check` runs first, reaches every `budgets.yaml` in the tree
through the Nx `budgets`/`budgets-host` targets and fails, naming the file, when
one is over. It runs the recipe in a scratch copy of the tree once per budgets
file, that file's thresholds set to a fixture 0, then once with every file
restored; the checkout is never edited.

- A new `budgets.yaml` is picked up with no edit here; its owning project needs
  a `budgets` (or host-labelled `budgets-host`) target, or the case fails.
- Only `pool-maintenance/measure.sh` is stubbed (it builds the workspace twice;
  `pool-maintenance-measure-test` proves it). Stub any other measurement only
  for the same reason, and name the test that proves it instead.
- Run it with `bunx nx run budgets-gate:test` (about a minute); it needs a
  bootstrapped checkout, whose `node_modules` and `.venv` the copy links.
