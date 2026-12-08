# Development

## Prerequisites

`skilltest` is a Rust workspace plus, per language, an SDK package and a
test-framework package (Python: `sdks/python` + `plugins/pytest`; TypeScript:
`sdks/typescript` + `plugins/vitest` in a bun workspace rooted at the repo), so
`just` needs three toolchains on `PATH`:

- **Rust** via `rustup`, which installs the toolchain `rust-toolchain.toml` pins
  (run `rustup toolchain install` once), plus [`cargo-nextest`](https://nexte.st).
- [**uv**](https://docs.astral.sh/uv/) for the Python packages. `.python-version`
  pins the interpreter uv builds `.venv` on, so a runner's newer system Python (one
  the pinned `datamodel-code-generator` cannot import on) never becomes the gate's.
- **Node** 22+ and [**bun**](https://bun.sh) (the version `package.json`'s
  `packageManager` pins) for the TypeScript packages.

The release-target gate in `just check` also reads manifests with
[`jq`](https://jqlang.org) and Python 3.11+'s `tomllib`, both of which GitHub's
Linux and macOS runners carry.

[`just`](https://github.com/casey/just) drives everything, as a thin wrapper
over [nx](https://nx.dev): each package has a `project.json` with its targets,
and the default recipes run only the projects **affected** by your change
(`just check all` runs every project). nx itself is installed by `just bootstrap`.

## The loop

```bash
just bootstrap   # bun install (nx + TS workspace) + cargo fetch + uv sync, each as locked — works from a clean clone
just check       # the affected tier: format, lint, types, unit + e2e over the projects your change reaches, plus the workspace gates
just check all   # the broader tier: the same over every project (what `just upgrade` re-runs)
just gate        # `just check` plus the supply chain (`cargo deny`, the MSRV), timed against its budget
just format      # auto-format all three stacks
just test        # fast Rust unit tests only
just test-e2e    # only the type:e2e projects (nx builds prerequisites first)
just release-targets-check # release-targets.toml vs publish.yml + the release probe's offline tests
just gen-contract # regenerate schemas/ + the generated SDK models from the Rust types
just graph       # open the interactive nx project graph
just upgrade     # bump deps across all stacks, then re-run `just check all`
```

`just check` is the single source of truth. After a clean `just bootstrap`, CI
runs the same work as separate jobs of `ci.yml`: `just lint` and `just
supply-chain` once in `lint`, and `just ci-test` (the tests, builds, per-project
budgets and, on Linux, the coverage floors) in each of `test-linux`,
`test-windows` and `test-macos`. The Windows job leaves out every project tagged
`host:posix`: the shell-script projects, and the CLI's, SDKs' and pytest plugin's
suites, which assume POSIX paths and an extensionless binary. It runs the core's
tests, the vitest plugin's, the CLI's build and the install-path smoke.

**The affected tier's base.** `scripts/nx-base.sh` derives it: `NX_BASE` when it
is a plain ref name or SHA that resolves (`ci.yml` sets it to the pull request's base SHA),
else the merge base of `HEAD` with `origin/main`; any other `NX_BASE` (a
revision expression like `HEAD~1` included) fails the recipe before any gate
runs, naming `NX_BASE`. Set `NX_BASE=<ref>` to diff against something else.

**The workspace-level gates** run on both tiers because they span every stack:
contract drift (`just contract-check`), the release-target declaration and the
script-test gate (the `lint` halves of `just release-targets-check`; its script
tests run when a script changes), module boundaries (`just boundaries-check`),
workflow lint (`just workflows-lint`) and workflow routing and toolchain targets
(`just workflows-check`). The
coverage floors are the root project's `coverage*` targets (`just coverage`),
and the supply chain — `cargo deny` and the promised minimum Rust version (`just
msrv`, `cargo check` on Cargo.toml's `rust-version`) — is `just supply-chain`,
which `just gate` and CI's `lint` job add.
Each is also a recipe of its own for iterating.
It is strict: `clippy`, `ruff`, `ty`, `biome`, and `tsc` all fail the build on
findings.

## How the e2e suites stay deterministic

The SDKs shell out to the built `skilltest` binary; all suites point the
provider at `skilltest-fake-provider`, a deterministic reference implementation
of the [provider protocol](protocol.md). That exercises the entire pipeline —
arg parsing, YAML loading, the conversation loop, evals, the JSON contract, exit
codes — without a live model. A real model is never in the gate.

Running a real provider locally:

```bash
skilltest run cases/greet.yaml --provider oneharness -p claude-code -m claude-opus-4-8
```

## Live tests against real oneharness

The gate is deterministic (fake provider), so real model calls are never in it.
The live suite (`live/claude/tests/live.rs`, nx project `skilltest-live-claude`) drives the skilltest CLI
through **real** oneharness + a real harness, and is `#[ignore]`d so it only runs
when you ask. Build [oneharness](https://github.com/nickderobertis/oneharness),
then:

```bash
SKILLTEST_ONEHARNESS_BIN=/path/to/oneharness/target/debug/oneharness \
  just test-live   # nx run skilltest-live-claude:live (builds the CLI first)
```

It uses near-deterministic fixtures (`tests/fixtures/live/`) — a skill that always
replies "pong", and a two-turn echo skill — so a real judge has an unambiguous
verdict. It covers `respond` (via oneharness's `--system` for the skill and
`--resume` for multi-turn against the real harness session), boolean + numeric
`judge`, the simulated-user multi-turn loop, and asserts that the normalized
`usage` totals flow into each `CaseRun` and the report `summary`. Optional
`SKILLTEST_LIVE_PLATFORM` (default `claude-code`) and `SKILLTEST_LIVE_MODEL`
(default `haiku`) override the harness/model.

## Releasing

Releases are **lockstep** — you do not bump versions or push tags by hand. Merge
Conventional-Commits PRs to `main`, then start
[`semantic-release.yml`](../.github/workflows/semantic-release.yml) on `main`
(`docs/releasing.md`): it computes the next
0.x version from the commit history, writes it into every manifest + lockfile +
`CHANGELOG.md` via [`scripts/set-version.sh`](../scripts/set-version.sh), commits
`chore(release): X.Y.Z`, and pushes tag `vX.Y.Z`. That tag fires
[`publish.yml`](../.github/workflows/publish.yml) (binaries → registries), whose
completion triggers [`release.yml`](../.github/workflows/release.yml) (archives).

- Since PRs are squash-merged, the **PR title** is the commit subject semantic-release
  parses; `ci.yml`'s `lint` job enforces a conventional title.
- `just audit` (`cargo deny`, advisories + licenses) and the live suite above are
  worth running on a release-bearing PR before merge.
- A manual `vX.Y.Z` tag remains a re-publish escape hatch (fires `publish.yml` and
  its downstream `release.yml`; `publish.yml` skips anything already live).
- One-time rollout: sync `RELEASE_PAT`, push a `v0.0.0` seed tag (guarded so it never
  publishes) to anchor the first release at `0.1.0`, and add `pr-title` to the branch's
  required checks.

### Bundled binaries (the SDKs ship the CLI)

`pip install skilltest-sdk` and `npm install @skill-test/sdk` need no separate binary
install: each SDK bundles the CLI and the package manager picks the right build for
the host automatically.

- **npm.** The CLI ships in six `os`/`cpu`-scoped packages,
  `@skill-test/cli-{linux,darwin,win32}-{x64,arm64}` (the win32 ones carry
  `bin/skilltest.exe`), declared as the SDK's
  `optionalDependencies`; npm, pnpm and bun install only the one matching the host. Each lives
  under [`sdks/typescript/platforms`](../sdks/typescript/platforms) as a workspace
  package whose `bin/` is git-ignored and filled at publish time.
- **PyPI.** `skilltest-sdk` publishes a platform wheel per target with the binary at
  `skilltest_sdk/_bin/skilltest` (`skilltest.exe` in the `win_amd64`/`win_arm64`
  wheels), plus a pure (`py3-none-any`) wheel and an sdist;
  `pip` prefers the matching platform wheel and falls back to the pure one on an
  unsupported platform.
- **Resolution.** Both runners resolve the binary most-explicit-first: an explicit
  `bin` arg, then `$SKILLTEST_BIN`, then the bundled binary, then `skilltest` on
  `PATH`. A source checkout bundles nothing, so it falls through to `$SKILLTEST_BIN`
  (how the e2e suites reach `target/debug/skilltest`).

`publish.yml` drives this: a `binaries` matrix builds the CLI per target, then the npm
job stages each into its platform package (`scripts/stage-npm-binary.sh`) and the PyPI
job assembles the wheels (`scripts/build-python-dist.sh`). The platform packages
publish **before** the SDK, because its `optionalDependencies` pin their exact
versions; `set-version.sh` keeps every version in lockstep. The platform packages
publish via `npm` (which preserves the binary's executable bit) while the SDK + vitest
pack with `bun pm pack` (which rewrites their `workspace:*` deps) and publish that
tarball with `npm`.

This path has its own gate. The normal `just check` points the SDKs at
`$SKILLTEST_BIN`, so it never runs the bundled binary;
the `install-smoke` project (`scripts/install-smoke/`) closes that gap. Its `test`
runs in every `test-<os>` job of `ci.yml`: on that job's native runner it installs the
publish-shape package, built around the job's debug CLI, into a fresh consumer project
and runs a case through the **plugin** with `SKILLTEST_BIN` unset — so a pass can only
come from the bundle (`scripts/smoke-{python,npm}-bundle.sh`; Windows installs the
platform wheel and runs `verify_bundled.py`). It drives the fake provider, so it stays
deterministic. A pull request covers x86_64 Linux, Apple Silicon macOS and x86_64
Windows; the release build repeats the smokes for every shipped target before publishing. macOS ships Apple Silicon only: Intel macOS
(`x86_64-apple-darwin`) artifacts are no longer built or published.

The `--format json` output of `run` and `validate` is a stable contract the
SDKs parse; the SDK models are generated from the Rust types, so changing the
shape means changing the types, running `just gen-contract`, and committing the
regenerated artifacts behind a `feat!:`/`BREAKING CHANGE` commit so the lockstep
version moves (see "Output contract" in [schema.md](schema.md)).
