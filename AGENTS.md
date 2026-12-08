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
`shapes/library.md` (the composer keeps only the last `--shape`):

- **References composed:** base.md, project-graph.md, shapes/cli.md, shapes/library.md, languages/rust.md, languages/python.md, languages/typescript.md, languages/bash.md, intersections/rust-cli.md, intersections/python-cli.md, ci.md, llmlint.md, releasing.md, tools/onebudgetspec.md
- **Always: `base.md`, `project-graph.md`, `ci.md`, `llmlint.md`,
  `tools/onebudgetspec.md`.** The invariants below; an Nx graph split by tier
  and cost; clean checkout → `just bootstrap` → `just check` on Linux/macOS with
  two staged tiers, credential-gated live workflows, install-path smokes and the
  notignored comment; the judged lint (`llmlint.yml`, the fallback
  `oneharness.toml`, the blocking `llmlint` PR job); and measured budgets — the
  CLI pinned exactly in `package.json`, each `budgets.yaml` owned by a project's
  `budgets` or `budgets-host` target, reached by `just budgets`.
- **Product shape — `shapes/cli.md` + `shapes/library.md`.** A compiled CLI
  tested as the *built* binary; `skilltest-core` is a reusable library with a
  documented API and the source of truth for the JSON contract.
- **Languages.** `languages/rust.md` + `intersections/rust-cli.md`: the pinned
  toolchain, `rustfmt`, `clippy -D warnings`, `cargo nextest` per project, the
  binary e2e tier as its own crate, `cargo llvm-cov`, `cargo deny` (`just
  audit`), line-table debuginfo in dev/test builds. `languages/python.md`
  (uv/ruff/ty/pytest) and `languages/typescript.md` (bun/biome/tsc/vitest) for
  the SDKs and framework packages; `languages/bash.md` for the `scripts/` glue
  and the live harness lane. `intersections/python-cli.md` is composed
  automatically but has nothing to apply: the Python package wraps the Rust CLI
  and has no console entry point of its own.
- **`releasing.md`** — Conventional Commits drive semantic-release; tags drive
  the decoupled publish workflows (`docs/releasing.md`).
- **One workspace root per ecosystem** — `Cargo.toml`, the root `package.json`'s
  `workspaces` (one `bun.lock`) and the root `pyproject.toml`'s
  `[tool.uv.workspace]` — never one lockfile per package.
- **Excluded, and why.** `shapes/nextjs.md`, `shapes/web-app.md`,
  `shapes/react.md` — no web UI. `shapes/skills-repo.md` — skilltest *tests*
  skills but is not a skills repo. `shapes/asdf-plugin.md` — the CLI installs
  through `scripts/install.sh`, cargo and the bundling SDKs, not asdf.
  `languages/terraform.md` — no infrastructure. `releasing.md`'s release-PR
  driver (release-plz) — skilltest releases on merge with semantic-release. The
  CI/CD shape (`--ci-cd`) is adopted on its own, not by this composition.

**Coverage — 95% lines, every tier** (`just coverage`): Rust core + CLI by
`cargo llvm-cov nextest --fail-under-lines 95`; Python/TypeScript by the root
project's `coverage-python`/`-typescript` over each package plus its `<pkg>-e2e`.
Shell has no line bar (`ci.md` allows dropping it): its tests run scripts from
scratch copies or behind doubles, which bashcov cannot attribute, and kcov is a
system package; `check-script-tests.sh` instead fails on any untested script.

**E2E — real, in the gate.** `crates/skilltest-cli-e2e` drives the **built** CLI
against `skilltest-fake-provider` (only the model is faked); each SDK and plugin's
`<pkg>-e2e` does the same through its public API (the package's `test` is the
fast tier). `live/` is linted by every gate but runs only from its own workflows
(`docs/e2e.md`).

<!-- llmlint: ignore-end[agents_md_durable_and_terse] -->

## Layout

| Path | What |
| --- | --- |
| `crates/skilltest-core` | Library: config, skill + case models, the provider protocol and backends, evals, mocking, runner, report; the source of truth for the JSON contract. |
| `crates/skilltest-cli` | The `skilltest` binary, plus the feature-gated `skilltest-fake-provider` reference provider. |
| `crates/skilltest-cli-e2e`, `crates/skilltest-oneharness-e2e` | The CLI's binary e2e tier, and the CLI against the real `oneharness` binary (`just test-oneharness`); both `publish = false`. |
| `schemas/` | The generated CLI↔SDK contract (JSON Schemas) — project `skilltest-contract`. |
| `sdks/python`, `sdks/typescript` | `skilltest-sdk` / `@skill-test/sdk`: one thin CLI wrapper per language, bundling the CLI. |
| `sdks/typescript/platforms/cli-*` | The `@skill-test/cli-<os>-<arch>` npm packages carrying the prebuilt binary, one per `release-platforms.toml` platform. |
| `plugins/pytest`, `plugins/vitest` | `skilltest-pytest` / `@skill-test/vitest`: one package per test framework, on its language's SDK. Each SDK/plugin's journeys through the built CLI are its `sdks/*-e2e`/`plugins/*-e2e` project; the root `project.json` merges their coverage. |
| `live/{claude,judge-api}`, `live/harness/<id>` | The live suites: the deep claude-code suite, the direct-API judge, one smoke per harness. |
| `package.json`, `bun.lock`, `pyproject.toml`, `uv.lock` | The bun and uv workspace roots; publish nothing. |
| `tests/fixtures` | Sample skills and cases the e2e suites share (`tests/AGENTS.md`). |
| `docs/` | Provider protocol, config/case schema, development, live-e2e and release references. |
| `scripts/` | Repo-level glue (project `skilltest-scripts`: shfmt, shellcheck, each script's test and the untested-script gate): contract generation, the module-boundary and workflow-routing gates, the affected-tier base (`nx-base.sh`), install/bundle/smoke/version scripts; `scripts/release-packaging` is the packaging journey, `scripts/budgets-gate` the budgets-gate test. |
| `.github/` | The workflows (`ci.yml` runs both tiers, the live calls and the release; tag-triggered `publish.yml` and its downstream `release.yml`) and the `github-workflows` project that tests their routing. |
| `release-platforms.toml`, `release-targets.toml`, `release/` | The platforms a release ships and what it publishes — cross-repository contracts (`docs/releasing.md`) — and their `release-contract` project. |
| `screenshots/`, `screencomp.toml`, `shots/baseline/` | Terminal screenshots, informational, never a gate (`screenshots/AGENTS.md`). |
| `pool-maintenance/` | The warm-pool pruning recipe's declaration, its host budget and their tests. |

## Project graph

Nx owns running targets; each ecosystem's workspace owns dependency resolution
(`just graph` shows the edges). Every project carries one `type:` and one
`lang:` tag, and `just boundaries-check` holds each edge to the `ALLOWED` table
in `scripts/check-project-boundaries.py`: nothing may depend on an `e2e` or
`live` project, and a `contract` depends only on contracts.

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
  projects, run `just budgets` first (each project's `budgets`/`budgets-host`
  target; `scripts/budgets-gate/` proves it), and always run the
  workspace-level gates (`docs/development.md`).
- The **live** suites (`just test-live`, `just test-judge-api`, `just test-harness
  <id>`) and `just test-oneharness` (needs the `oneharness` binary) stay out of
  `just check`: real model or API calls, credentials, network.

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
manifests or the tag.** skilltest **releases on merge**: PRs are squash-merged,
so the PR title (`pr-title.yml` enforces it) is the subject semantic-release
parses, and every ordinary push to `main` can cut a release from that commit.

**Where each gate tier runs (gate a given commit once).**

- **Pull request — the affected tier.** `ci.yml`'s `check` job runs `just check`
  against the merge base `nx-set-shas` exports, on Linux and (ordinary PRs) one
  macOS lane; the PR's contexts are `check (ubuntu-latest)`, `check
  (macos-latest)`, `pr-title` and `llmlint`. No live suite runs on a PR.
- **Merge to `main` — the broader tier, ahead of the release.** The merged
  commit *is* the released commit, so the sweep runs here only: `just check all`,
  plus every live e2e workflow (external contact promotes them out of the PR
  tier). `ci.yml`'s `release` job calls `semantic-release.yml` only when the
  sweep (both OSes) and every gating live suite succeeded. The Copilot suite is
  **advisory** — its plan's usage limit fails it for reasons no commit can fix
  (`ADVISORY_LIVE` in `scripts/check-workflow-routing.py`).
- `scripts/check-workflow-routing.py` (`just workflows-check`, in every gate)
  simulates these events over the committed workflows and fails on drift.

**To cut a release:** merge a conventional-commit PR. semantic-release computes
the version (pre-1.0: `feat:`/breaking → minor; `fix:`/`perf:`/`build:`/
`refactor:`/`revert:` → patch), writes it everywhere via `scripts/set-version.sh`,
commits `chore(release): X.Y.Z` and tags; the tag fires `publish.yml`. Versions
are never hand-edited. The manual release lever, re-publish tags, tokens and
per-registry details are in [`docs/releasing.md`](docs/releasing.md).

## Conventions

- Rust: the one toolchain pin `rust-toolchain.toml` (every workflow installs from
  it; `just workflows-check` holds its targets to the build matrices), `rustfmt`,
  `clippy -D warnings`. Errors use `thiserror`; library errors become process
  exit codes in the CLI, never in the core.
- Python packages: Python 3.12+, `uv`, `ruff`, `ty`, `pytest`. Public API is
  re-exported from each package's `__init__.py`; everything else is internal.
- TS packages: `strict` TypeScript, `biome` for lint+format, `vitest`, a bun
  workspace rooted at the repo. Public API is each package's `src/index.ts`.
- A new language gets one SDK under `sdks/<language>` (a CLI wrapper plus models
  generated from `schemas/`); a new test framework gets one package under
  `plugins/<framework>` on its language's SDK. Either gets a `project.json` with
  `type:`/`lang:` tags and a nested `AGENTS.md` stating what it proves, what it
  depends on and how to run it.
- See `tests/AGENTS.md` for test-fixture conventions.
- Keep the agent allowlist (`.claude/settings.json`, tool-enforced) current: when
  a routine command joins the build/test/release workflow, add it, narrowly.

## After the main task: refine and hand off

After completing a requested task, propose only materially-helpful follow-ups
(scripts to automate a manual step, a constraint worth recording here, a fixture
that improves visibility). Skip busywork. If nothing is materially helpful, say
so and stop.
