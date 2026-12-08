# Workflows

## Routing

`just workflows-check` (`scripts/check-workflow-routing.py`) simulates each
event over the committed workflows and fails on drift; `--report` prints what
runs. What it holds, and why:

- **A pull request starts `ci.yml` alone.** Its five jobs are the required
  checks `governance.json` states, which a person applies to branch
  protection; a second pull-request workflow would be a check nothing requires.
- **A push to `main` re-runs no gate.** The merged commit was proven as a pull
  request, so the push records `budgets`, warms the Rust cache and runs the
  live suites, each from its own trigger and never on the `chore(release):`
  commit.
- **Nothing starts a release but a person.** `semantic-release.yml` has only
  its manual trigger; its tag fires the publish workflows.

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
