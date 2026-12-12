# AGENTS.md <!-- llmlint: ignore[instruction_layer_localized] Review-ownership routing (CODEOWNERS) is repository policy, not content this instruction file can carry. -->

Durable instructions for humans and agents working in this repo. Write for a
future maintainer, not as a session log. Put deterministic steps in scripts and
keep this file for constraints, tradeoffs, and judgment.

> `CLAUDE.md` is a symlink to this file (`ln -s AGENTS.md CLAUDE.md`) so the two
> never drift. Edit `AGENTS.md` only.

## What this repo is

`skilltest` is a framework for testing AI **skills** (a `SKILL.md` plus its
assets). The artifact is a **Rust CLI** (`skilltest`), one thin **SDK per
language** that wraps the CLI and nothing else (`skilltest-sdk` for Python,
`@skill-test/sdk` for TypeScript), and one **package per test framework** built
on its language's SDK — `pytest` and `vitest` to start, with more frameworks
and languages to come. It runs a skill on one or more harness/model
**platforms** via [`oneharness`](https://github.com/nickderobertis/oneharness),
optionally driving a simulated user across multiple turns, then scores the
transcript with built-in **natural-language evals** (boolean and numeric). It
also validates skill definitions.

Consumers: skill authors who want a regression suite for a skill, and CI that
must prove a skill still behaves.

## Two standing goals on every task

The user's request is the priority, but carry two goals into *every* task. When
either is the lowest-error path to what the user asked, fold it in without
asking; surface the rest as follow-ups (see "After the main task").

1. **Engineer the context for next time.** Realistic e2e tests of what users
   see (especially for a bug existing tests missed), scripts that automate
   repetitive steps with output shrunk to signal, and terse `AGENTS.md` notes on
   what the code doesn't make obvious.
2. **Engineer the codebase and environment.** Be the engineer the user isn't:
   keep the codebase clean and maintainable and setup automated (`just
   bootstrap` from a clean clone). Strict gates plus local/CI parity (the same
   `just check`, the same pinned toolchains) make results repeatable, and that
   is usually how the user's feature ships with a low error rate.

<!-- llmlint: ignore-block[agents_md_durable_and_terse] The create-repo baseline requires this section and its coverage/e2e record: check_repo_baseline.py checks that AGENTS.md names the references the repo composes, why each excluded one is excluded, and the coverage and e2e decisions. It is the audit record the next baseline alignment diffs against, not session history. -->

## Stack and composition

Composed from the `create-repo` skill's references (dero-skills v1.61.3, first
composed at v1.47.3) — `compose_repo_plan.py --shape cli --language rust
--language python --language typescript --language bash --releasing` plus
`shapes/library.md` (the composer keeps only the last `--shape`), and
`--ci-cd . --shape cli --language rust --name skilltest --visual-docs`:

- **References composed:** base.md, project-graph.md, shapes/cli.md, shapes/library.md, languages/rust.md, languages/python.md, languages/typescript.md, languages/bash.md, intersections/rust-cli.md, intersections/python-cli.md, ci.md, llmlint.md, releasing.md, tools/onebudgetspec.md
- **Always: `base.md`, `project-graph.md`, `ci.md`, `llmlint.md`,
  `tools/onebudgetspec.md`.** The invariants below; an Nx graph split by tier
  and cost; clean checkout → `just bootstrap` → the composed `ci.yml`, live
  workflows gated on credentials, the install-path smoke, notignored; the judged
  lint (`llmlint.yml`, the fallback `oneharness.toml`, blocking in `lint`);
  measured budgets — the CLI pinned in `package.json`, each `budgets.yaml` owned
  by a `budgets`/`budgets-host` target (`just budgets`).
- **Product shape — `shapes/cli.md` + `shapes/library.md`.** A compiled CLI
  tested as the *built* binary; `skilltest-core` is a reusable library with a
  documented API and the source of truth for the JSON contract.
- **Languages.** `languages/rust.md` + `intersections/rust-cli.md`: the pinned
  toolchain, `rustfmt`, `clippy -D warnings`, `cargo nextest` per project, the
  binary e2e tier as its own crate, `cargo llvm-cov`, `cargo deny`, line-table
  debuginfo in dev/test builds. `languages/python.md` (uv/ruff/ty/pytest) and
  `languages/typescript.md` (bun/biome/tsc/vitest) for the SDKs and framework
  packages; `languages/bash.md` for `scripts/` and the live harness lane.
  `intersections/python-cli.md` has nothing to apply: the Python package wraps
  the Rust CLI and has no console entry point of its own.
- **`releasing.md`** — Conventional Commits drive release-plz, whose release
  pull request merges itself; the GitHub Release it cuts drives `release.yml`
  through `just release <job> <phase>` (`docs/releasing.md`).
- **One workspace root per ecosystem** — `Cargo.toml`, the root `package.json`
  (one `bun.lock`) and the root `pyproject.toml` — never a lockfile per package.
- **Excluded, and why.** `shapes/nextjs.md`, `shapes/web-app.md`,
  `shapes/react.md` — no web UI. `shapes/skills-repo.md` — skilltest *tests*
  skills but is not a skills repo. `shapes/asdf-plugin.md` — the CLI installs
  through `scripts/install.sh`, cargo and the bundling SDKs, not asdf.
  `languages/terraform.md` — no infrastructure.

**Coverage — every tier** (`just coverage`, the root project's targets): Rust
at 96% lines, each crate's `test` writing LCOV through `scripts/coverage-unit.sh`
for `coverage` to merge; Python/TypeScript at 95% over each package plus its
`<pkg>-e2e`. Shell has no line bar (`ci.md` allows dropping it): its tests run
scripts from scratch copies or behind doubles, which bashcov cannot attribute,
and kcov is a system package; `check-script-tests.sh` fails on an untested script.

**E2E — real, in the gate.** `crates/skilltest-cli-e2e` drives the **built** CLI
against `skilltest-fake-provider` (only the model is faked); each SDK and plugin's
`<pkg>-e2e` does the same through its public API (the package's `test` is the
fast tier). `live/` is linted by every gate, run only by its own workflows (`docs/e2e.md`).

<!-- llmlint: ignore-end[agents_md_durable_and_terse] -->

## Layout

| Path | What |
| --- | --- |
| `crates/skilltest-core` | Library: config, skill + case models, the provider protocol and backends, evals, mocking, runner, report; the source of truth for the JSON contract. |
| `crates/skilltest-cli` | The `skilltest` binary. |
| `crates/skilltest-fake-provider` | The published `skilltest-fake-provider` binary: the deterministic reference provider every gate suite drives. |
| `crates/skilltest-cli-e2e`, `crates/skilltest-oneharness-e2e` | The CLI's binary e2e tier, and the CLI against the real `oneharness` binary (`just test-oneharness`); both `publish = false`. |
| `schemas/` | The generated CLI↔SDK contract (JSON Schemas) — project `skilltest-contract`. |
| `sdks/python`, `sdks/typescript` | `skilltest-sdk` / `@skill-test/sdk`: one thin CLI wrapper per language, bundling the CLI. |
| `sdks/typescript/platforms/cli-*` | The `@skill-test/cli-<os>-<arch>` npm packages carrying the prebuilt binary, one per `release-platforms.toml` platform. |
| `plugins/pytest`, `plugins/vitest` | `skilltest-pytest` / `@skill-test/vitest`: one package per test framework, on its language's SDK. Each SDK/plugin's journeys through the built CLI are its `sdks/*-e2e`/`plugins/*-e2e` project; the root `project.json` merges their coverage. |
| `live/{claude,judge-api}`, `live/harness/<id>` | The live suites: the deep claude-code suite, the direct-API judge, one smoke per harness. |
| `package.json`, `bun.lock`, `pyproject.toml`, `uv.lock` | The bun and uv workspace roots; publish nothing. |
| `tests/fixtures` | Sample skills and cases the e2e suites share (`tests/AGENTS.md`). |
| `docs/` | Provider protocol, config/case schema, development, live-e2e and release references. |
| `scripts/` | Repo-level glue (project `skilltest-scripts`: shfmt, shellcheck, each script's test and the untested-script gate): contract generation, the module-boundary and workflow-routing gates, the affected-tier base (`nx-base.sh`), the composed CI scripts (coverage units, gate time, Actions figures, the Nx remote cache), install/bundle/smoke/version scripts; `scripts/release-packaging` is the packaging journey, `scripts/release-journeys` the release scripts' own, `scripts/budgets-gate` the budgets-gate test, `scripts/install-smoke` the install-path smoke. |
| `.github/`, `budgets.yaml` | The workflows (`ci.yml` for pull requests, `rust-cache-warm.yml`, one `e2e-*.yml` per live suite; `release-plz.yml` on a push to `main` and `release.yml` on the Release it publishes), the pinned CI tools (`ci-tool-versions`), the required checks (`governance.json`), the budget report's own budgets (`reporting/`) and the `github-workflows` project; the root file holds the CI and CD budgets. |
| `release-platforms.toml`, `release-targets.toml`, `release/` | The platforms a release ships and what it publishes — cross-repository contracts (`docs/releasing.md`) — and their `release-contract` project. |
| `screenshots/`, `screencomp.toml`, `shots/baseline/` | Terminal screenshots, informational, never a gate (`screenshots/AGENTS.md`). |
| `pool-maintenance/` | The warm-pool pruning recipe's declaration, its host budget and their tests. |

## Project graph

Nx owns running targets; each ecosystem's workspace owns dependency resolution
(`just graph` shows the edges). Every project carries one `type:` and one
`lang:` tag (a `budgets` project only its type), and `just boundaries-check`
holds each edge to `ALLOWED` in `scripts/check-project-boundaries.py`: only the
root coverage `aggregate` may depend on an `e2e` project, nothing on a `live`
one, a `contract` only on contracts. `host:posix` projects skip Windows runs.

- **Live selection:** `--exclude=tag:type:live` keeps every live project out of
  both tiers of `just check` with no recipe edit; the gate still lints them.
- **Cache keys cover dependencies:** a target whose result depends on other
  projects' sources hashes them too (`^default` in `nx.json`), so a cached SDK
  result is never replayed after the Rust crates it drives changed.

## Command surface

Use the `just` recipes; do not hand-roll equivalent commands. They delegate to
nx, which builds prerequisites in graph order.

- `just bootstrap` — set up from a clean clone (each stack from its workspace root).
- `just check [tier]` — **the** gate. `just check` (the affected tier, against an
  explicitly derived base, never Nx's implicit default) must pass before any
  commit or PR; `just check all` is the broader tier. Both exclude the live
  projects and run `just budgets` first (`scripts/budgets-gate/` proves it),
  `just lint` (with the workspace-level gates, `docs/development.md`), then the
  tests, builds and coverage. `just gate` adds `just supply-chain` and times it;
  CI runs the same recipes split by job (`.github/AGENTS.md`).
- The **live** suites (`just test-live`, `just test-judge-api`, `just test-harness
  <id>`) and `just test-oneharness` stay out of `just check`: real calls, credentials.
  The exception is the sealed-domain journey: `skilltest-oneharness-e2e`'s `test`
  target installs `just install-oneharness`'s default (needs `gh` authenticated)
  and runs it on Linux, so `just check` and test-linux prove the sealed history read.

## The provider boundary

Every model, judge and simulated-user call goes through the `Provider` trait in
`skilltest-core` (`crates/skilltest-core/AGENTS.md`, [`docs/protocol.md`](docs/protocol.md)).
The gate always uses the bundled fake provider; only live projects reach a real
harness.

## Invariants (non-negotiable)

- The quality gate is strict: no warnings-only mode. `clippy`, `ruff`, `ty`,
  `biome`, and `tsc` all fail the build on findings. A diagnostic is either an
  error or suppressed with a documented, tracked rationale.
- Validate all external / IO inputs at trust boundaries: config files, case
  YAML, skill frontmatter and every provider response are parsed into typed
  models (`serde`, Pydantic) before use. Case input is strict everywhere — a
  typo'd key must never silently apply a default. The one exception is the
  CLI's own `--format json` inside the SDKs: the generated-model drift gate
  guarantees its shape, so SDKs may type-cast it after a JSON parse.
- The CLI's `--format json` output is a **stable contract** the SDKs depend on;
  the Rust report types are its single source of truth, and SDK models are
  **generated, never hand-written** (`just gen-contract`: types → `schemas/` →
  each SDK's models; `docs/schema.md`). `just contract-check` and a Rust e2e
  test on the goldens hold the sync. A shape change is breaking: change the
  types, run `just gen-contract`, commit the output, and land it as `feat!:`.
- Keep the artifact portable across `release-platforms.toml` (Linux and Windows
  on x86_64 and arm64, macOS on arm64): the shipped crates must type-check for
  both Windows targets, and unix-only code stays behind `cfg(unix)`.
- Do not commit secrets, credentials, PII, or customer data. Real provider runs
  need API keys; those live in the environment, never in fixtures or config.
- No non-determinism in the gate: the LLM is always faked in tests.

## Scripts and output are context

Every script — and the CLI — is quiet on success (one line or nothing) and on
failure prints the exact error and a concrete next action on stderr; the CLI
also uses distinct exit codes (`crates/skilltest-core/src/exit.rs`).

## Tests are context engineering

- Tests are how agents see this system behave. When you touch the conversation loop, evals, or the JSON contract, extend an
  e2e journey (`crates/skilltest-cli-e2e`, driving the built CLI and asserting
  on exit codes and JSON) rather than adding another narrow unit test.
- Every e2e suite covers at least one happy path **and** one meaningful
  failure/recovery path (a failing eval, a malformed config, a missing provider).

## Commits, releases, and merging

**One lockstep version; conventional commits are its source of truth, not the
manifests or the tag.** PRs are squash-merged, so the PR title (`ci.yml`'s `lint`
job enforces it) is the subject release-plz parses.

**Gate a given commit once.** A pull request runs `ci.yml` alone, over the
affected projects; its five jobs are the required checks `.github/governance.json`
states. A push to `main` re-runs no gate: `budgets`, the Rust cache warm and the
live suites, plus `release-plz.yml` (`.github/AGENTS.md`; `just workflows-check`
fails on drift).

**Releases cut themselves:** a releasable commit on `main` opens the release pull
request, which merges once its checks pass and publishes. Versions are never
hand-edited ([`docs/releasing.md`](docs/releasing.md)).

## Conventions

- Rust: the one toolchain pin `rust-toolchain.toml` (`just workflows-check` holds
  its targets to the build matrices), `rustfmt`, `clippy -D warnings`. Errors use
  `thiserror`; library errors become exit codes in the CLI, never in the core.
- Python packages: Python 3.12+, `uv`, `ruff`, `ty`, `pytest`. Public API is
  re-exported from each package's `__init__.py`; everything else is internal.
- TS packages: `strict` TypeScript, `biome` for lint+format, `vitest`, a bun
  workspace rooted at the repo. Public API is each package's `src/index.ts`.
- A new language gets one SDK under `sdks/<language>` (a CLI wrapper plus models
  generated from `schemas/`); a new test framework gets one package under
  `plugins/<framework>` on its language's SDK. Either gets a `project.json` with
  `type:`/`lang:` tags and a nested `AGENTS.md`: what it proves, needs, how to run.
- Keep the agent allowlist (`.claude/settings.json`, tool-enforced) current: when
  a routine command joins the build/test/release workflow, add it, narrowly.

## After the main task: refine and hand off

After completing a requested task, propose only materially-helpful follow-ups
(scripts to automate a manual step, a constraint worth recording here, a fixture
that improves visibility). Skip busywork; if nothing is materially helpful, say so.

## Budget reports

Approved budget thresholds alone decide failures: the required `budgets` check goes
red only on an ordinary budget verdict, and the budget stays the requirement. CI
artifacts retain the base branch's recent measurements for informational comparison,
and each report states their provenance, retention and coverage. A stored measurement
is never a line to hold.

A row shows the figure its project's `budgets` target saved in `test-linux`, or a figure
this job measured. A budget labelled `not-measured-on-pr` has no row and one line counts it:
a pull request cannot measure it or move its figure, and its check elsewhere is unchanged. A
base push takes the merged pull request's figures, so a pull request's value and its baseline
are one measurement.

1. When a performance problem appears that a failing budget check does not already identify (for example a CI timeout), read the PR report first through `onevcs change comments` or the host PR view. If the failing check already identifies it, skip the duplicate read. Read earlier PR comments and job results when several changes may contribute.
2. Never time base versus branch on a shared host. Profile to investigate, and use CI comparisons through the repository's existing publication path.
3. When reading a report or seeing a failing budget check, fix the regression as part of the work. For an adverse change of at least one standard deviation shown in a report being read (a `max` budget rising, a `min` budget falling), make the change cheaper or make room in existing code, profiling to find where. Improvements show numbers without flags, in a row's history too, and are no reason to optimize further, and other figures need no work. Informational flags do not fail a check or start other work.
4. Stay inside existing budgets. Make room for new tests and code by speeding up existing work; never raise limits or timeouts.
5. Suspect the current change first when something degrades, before intermittent slowness or the outside world.
