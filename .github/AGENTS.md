# Workflows

## Routing

`just workflows-check` (`scripts/check-workflow-routing.py`) simulates these
events over the committed workflows and fails on drift.

- **Pull request — `ci.yml` alone, over the affected projects.** `lint` (the PR
  title, notignored, `just lint`, `just supply-chain`, the judged lint, the
  visual docs), `test-linux`, `test-windows` and `test-macos` (`just ci-test`,
  the install-path smoke included) and `budgets`, each under 30 minutes, from
  the pull request's own base (`NX_BASE`). Those five are the required checks
  `governance.json` states; a person applies them to branch protection.
- **Push to `main`.** `ci.yml` runs only `budgets` (the base history's
  figures); `rust-cache-warm.yml` saves the Rust caches pull requests restore;
  every `e2e-*.yml` live suite runs from its own push trigger, skipping the
  `chore(release):` commit. No workflow re-runs the gate or starts the release.
- **Release.** `semantic-release.yml` runs from `workflow_dispatch` on `main`;
  its `v*` tag fires `publish.yml`, whose completion triggers `release.yml`.

## Composed files

`ci.yml`, `rust-cache-warm.yml`, `ci-tool-versions`, `governance.json` and
`reporting/` are what create-repo's `compose_repo_plan.py --ci-cd` writes. Do
not restructure them by hand: re-run the composer and keep only the local
edits — the `setup-uv` step in each Nx job, the screenshot-renderer step in
`lint`, and the `llmlint: ignore` markers. `actionlint.yaml` ignores the two
findings actionlint reports on `ci.yml`'s background steps, nothing else.

## The `github-workflows` project

Its `test` holds the release workflows, which no pull request exercises:
`workflow-graph.mjs` resolves which jobs `publish.yml`, `release.yml` and
`semantic-release.yml` run for an event, and the tests drive the release
scripts those jobs call. Unknown workflow fields, calls, runners and
expressions are errors, never dropped. The tag build spends one Apple Silicon
job on the only Darwin target; publishing and archive transport use Linux, and
the manual diagnostic input defaults off and never publishes.

The native packaging journey (`tests/release-journey.mjs`) belongs to
release-packaging's explicit packaging edge.
