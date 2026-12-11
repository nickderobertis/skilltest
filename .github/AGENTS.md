# Workflows

## Routing

What `just workflows-check` holds, and why:

- **A pull request starts `ci.yml` alone.** Its five jobs are the required
  checks `governance.json` states, which a person applies to branch
  protection; a second pull-request workflow would be a check nothing requires.
- **A push to `main` re-runs no gate.** The merged commit was proven as a pull
  request, so the push records `budgets`, warms the Rust cache and runs the
  live suites, each from its own trigger and never on the `chore(release):`
  commit.
- **A push to `main` versions; only a published Release publishes.**
  `release-plz.yml` runs on every push to `main`, the release commit included,
  which is when it tags. `release.yml` starts from the Release that tag's
  release-plz run publishes, never from a push or the tag, and each of its jobs
  runs its own `just release <job> <phase>` phases in order.
- **The published gallery has one writer at a time.** `visual-docs.yml` holds
  every gh-pages writer in the `visual-docs-gallery` concurrency group, never
  cancelled in flight: the main gallery on a push to `main` (not the
  `chore(release):` commit) and on the schedule, a pull request's preview once
  `ci.yml` completes (`workflow_run`), a closed pull request's preview deletion
  (`pull_request: closed`, its only pull-request trigger, which starts after the
  gate), the sweep of closed pull requests' previews, and the scheduled prune.
  `lint` captures, compares and comments but hands its preview off as an
  artifact, so it waits on no lock and a pull request still starts five jobs.
  GitHub drops a writer that is *pending* when a newer one queues, so every push
  to `main` and every schedule republishes the main gallery and sweeps closed
  previews: a dropped writer is made up rather than lost.

## Composed files

`ci.yml`, `rust-cache-warm.yml`, `release-plz.yml`, `release.yml`,
`ci-tool-versions`, `governance.json`, `release-published-paths` and
`reporting/` are what create-repo's `compose_repo_plan.py --ci-cd` writes. Do
not restructure them by hand: re-run the composer and keep only the local
edits — the `setup-uv` step in each Nx and release job, the screenshot-renderer
step in `lint`, `lint`'s visual-docs step handing its preview off
(`pages-artifact`) in place of the composed `visual-docs-pages` deploy and its
`contents: write`/`pages: read` grants, the `llmlint: ignore` markers, `release-plz.yml`'s `just
release-version` and `just release-pr` steps with the tools and workspace
install they need, and `release.yml`'s `UV_PUBLISH_TOKEN`. `actionlint.yaml` ignores the two
findings actionlint reports on the composed workflows' background steps,
nothing else.

## The `github-workflows` project

Its `test` holds the release workflows, which no pull request exercises:
`workflow-graph.mjs` resolves which jobs `release-plz.yml` and `release.yml`
run for an event, and the tests drive the release scripts those jobs call.
Unknown workflow fields, calls, runners and expressions are errors, never
dropped. `tests/release-version.test.mjs` runs `just release-version` with the
pinned release-plz and the real Nx graph in a copy of the tree, and holds every
manifest, pin and lockfile to the version proposed; it needs `just bootstrap`.

The native packaging journey (`tests/release-journey.mjs`) belongs to
release-packaging's explicit packaging edge.
