# Canonical command surface for skilltest (Rust core + per-language SDKs +
# per-framework test packages).
#
# `just` is a thin wrapper over **nx**: each recipe drives the per-project targets
# defined in the `project.json` files, and the dependency graph (core <- cli <-
# {python sdk, ts sdk} <- {pytest, vitest}) lets nx build prerequisites and skip
# unaffected work.
#
# `just check` is the one gate recipe, and its tier is a flag: `just check` runs
# the AFFECTED tier (the projects a change can reach, against an explicitly
# derived base) and `just check all` the BROADER tier (every project). Both add
# the workspace-level gates that always run — contract drift, release targets,
# module boundaries, workflow lint and routing, the base derivation. CI runs the
# same work as separate jobs: `lint` and `supply-chain` in its `lint` job,
# `ci-test` in each `test-<os>` job. `just bootstrap` must work from a clean clone. Requires `cargo` (+ `cargo-nextest`, `cargo-llvm-cov`),
# `uv`, `bun`/`node`, `jq`, and `python3` 3.11+.

nx := "bunx nx"

# The affected tier's selection: `nx affected` against the commit
# scripts/nx-base.sh derives — NX_BASE when it is a plain ref or SHA that
# resolves (ci.yml sets it to the pull request's base SHA), else the merge base with
# origin/main; anything else fails closed. Never Nx's implicit default base.
affected := 'base="$(bash scripts/nx-base.sh)" && ' + nx + ' affected --base="$base"'

# The one selection rule that keeps the live tier out of both gate tiers: every
# project tagged `type:live` (its suite makes real model/API calls and runs only
# from its own workflow). A live project added with that tag stays out with no
# edit here. See AGENTS.md "Project graph".
live := "tag:type:live"

# Renderer for the terminal screenshots (`just screenshots`). NOT part of the
# gate or `just bootstrap`: screenshots are informational. CI's `lint` job
# installs the same pinned version with `just screenshots-tools`, which also
# installs it locally on demand. screencomp (the classify/gallery/PR-comment tool) is
# installed separately — see https://github.com/nickderobertis/screencomp.
freeze-version := "0.2.2"

# The released cargo-prune-superseded the `pool-maintenance` recipe runs; the one
# pin `just bootstrap` installs from.
prune-superseded-version := "0.1.1"

# The root project's coverage floors, which `check` and `ci-test` add to `test`
# and `build` on Linux only (the Rust LCOV merge runs only where coverage is
# instrumented).
coverage-targets := if os() == "linux" { "coverage coverage-python coverage-typescript" } else { "" }

# What a Windows run leaves out: every project tagged `host:posix`. The shell-script
# projects and the workflow tests drive POSIX tools (real Git fixtures,
# shellcheck/shfmt), and the CLI's, SDKs' and pytest plugin's suites assume POSIX
# paths and an extensionless binary, so those are proven on Linux and macOS. Windows
# runs what is left: the core's tests, the vitest plugin's, the CLI's build and the
# install-path smoke.
windows-skip := if os_family() == "windows" { ",tag:host:posix" } else { "" }

# List available recipes.
default:
    @just --list

# Set up the project from a clean clone: install nx + per-stack dependencies.
# The root `bun install` covers nx and the whole TS workspace; the root
# `uv sync` covers the whole uv workspace. Each has one lock.
# Then the pinned pruner `pool-maintenance` runs (`pool-maintenance-tool`).
# Every lock installs as committed and a stale one fails the bootstrap rather
# than being re-resolved, so CI proves the locks; `just upgrade` refreshes them.
bootstrap:
    bun install --frozen-lockfile
    cargo fetch --locked
    uv sync --locked
    @just pool-maintenance-tool
    @just release-plz-tool

# Install the pinned cargo-prune-superseded `pool-maintenance` runs, only when the
# one on PATH is not already that release (pool-maintenance/declaration/
# pool-maintenance-test.sh runs it directly and through `bootstrap`).
pool-maintenance-tool:
    @[ "$(cargo-prune-superseded --version 2>/dev/null)" = "cargo-prune-superseded {{prune-superseded-version}}" ] || cargo install --locked cargo-prune-superseded --version {{prune-superseded-version}}

# Install the release-plz .github/ci-tool-versions pins into this clone
# (scripts/install-release-plz.sh), for `release-version` and the
# `github-workflows` test that drives it. Not on Windows, where neither runs.
release-plz-tool:
    @{{ if os_family() == "windows" { "true" } else { "bash scripts/install-release-plz.sh >/dev/null" } }}

# Install nx and the TS workspace exactly as locked — the slice of `bootstrap` a
# CI job needs to run an nx recipe (the live suites) without the Python stack.
bootstrap-node:
    bun install --frozen-lockfile

# The quality gate; fails on any issue (no warnings-only mode). `tier` selects
# which projects run the per-project targets:
#   affected (default) — the projects this change can reach; what a PR runs.
#   all                — every project; the broader sweep, run by `just upgrade`
#                        and by hand (no CI job sweeps: AGENTS.md "Commits,
#                        releases, and merging").
# It is what CI runs as separate jobs, here one after the other at one tier: the
# `budgets` recipe first (every project's budgets and the root `budgets.yaml`),
# `lint` (the `lint` job: format, lint and type checks, the live projects' lint,
# and the workspace-level static gates), then the tests, builds and, on Linux, the
# coverage floors — the targets `ci-test` runs in each `test-<os>` job. just
# resolves the tier itself, so a mistyped one aborts before anything runs, and
# the affected tier derives its base first, so a bad NX_BASE fails closed before
# any gate spends time. The supply chain and the MSRV are `supply-chain`, which
# `gate` adds.
check tier="affected": (_tier tier) (budgets tier) (lint tier)
    {{ if tier == "all" { nx + " run-many" } else { affected } }} -t test build {{coverage-targets}} --exclude={{live}}{{windows-skip}}
    @echo "check ({{tier}}): all gates passed"

# Refuse a mistyped tier, and derive the affected tier's base, before any gate runs.
_tier tier:
    @{{ if tier == "affected" { "bash scripts/nx-base.sh >/dev/null" } else if tier == "all" { "true" } else { error("unknown tier '" + tier + "' — use 'affected' (the default) or 'all'") } }}

# The full local gate, timed: the everyday gate plus the supply chain, run inside
# scripts/gate-time.sh, which records its wall clock to .gate-time.json and then checks
# `skilltest-gate-time` (budgets.yaml, `host-variable`) against it — over its 30 minutes
# warns and still passes, a missing record or an invalid budgets file fails. No pre-push
# hook runs it: CI owns the gate, holding each job to its own `timeout-minutes`.
gate:
    @bash scripts/gate-time.sh just gate-body

gate-body: check supply-chain

# The supply-chain checks the CI `lint` job runs once, platform-independent:
# dependency licenses and advisories over the Rust tree (deny.toml), and the
# minimum supported Rust version Cargo.toml promises. Requires `cargo-deny`.
# llmlint: ignore[diagnostics_error_or_absent] `audit` and deny.toml predate this recipe and are the baseline's dependency policy: deny.toml leaves duplicate versions and unmatched license allowances at warn, and promoting them is a policy change for that file's owner, not part of grouping the two existing checks under the name CI's `lint` job calls.
supply-chain: audit msrv

# What each CI test job runs on its platform: the tests (every package's fast
# suite and every `type:e2e` project, which build the CLI first), the builds and
# the per-project budgets of the projects this change can reach. Formatting,
# linting and the supply chain run once, in the `lint` job, not again per
# platform. On Linux the root project's `coverage` target merges each crate's
# cached LCOV report and enforces the Rust floor, and `coverage-python` /
# `coverage-typescript` hold the 95% bars; other platforms measure no coverage.
ci-test:
    {{affected}} -t test build {{coverage-targets}} budgets budgets-host --exclude={{live}}{{windows-skip}} --output-style=static

# What each leg of .github/workflows/rust-cache-warm.yml runs on a push to main:
# compile everything `ci-test` compiles on that platform and run nothing, so a
# pull request restores it. Each Rust project owns how, declaring `test-compile`
# as its `test` command compiling without running, under coverage instrumentation
# on Linux. A replayed task compiles nothing, so this never reads an Nx cache,
# and with no project declaring the target it refuses rather than warm nothing.
ci-warm:
    @{{nx}} show projects --with-target test-compile | grep -q . || { echo "ci-warm: no project declares a test-compile target; add one beside each Rust project's test target" >&2; exit 1; }
    {{nx}} run-many --skip-nx-cache -t build test-compile coverage-build --exclude={{live}}

# One phase of one release job (docs/releasing.md): `just release <job> <phase>
# --tag <tag>`, where <job> is a build job of .github/workflows/release.yml (build-linux,
# build-linux-arm64, build-macos, build-windows) or `publish`, and <phase> is `build`,
# `publish`, `verify` or `available`. Each build job builds its platform's artifacts once,
# installs and runs those files, publishes them and verifies them from the registries.
release job phase *args:
    @bash scripts/release.sh {{job}} {{phase}} {{args}}

# What release-plz.yml runs before it opens the release pull request: release-plz
# decides the next version and scripts/set-version.sh moves every manifest and
# lockfile to it (scripts/prepare-release-version.sh), with the pinned release-plz.
release-version:
    @release_plz="$(bash scripts/install-release-plz.sh)" && RELEASE_PLZ="$release_plz" bash scripts/prepare-release-version.sh

# What release-plz.yml runs after `release-plz release-pr`: opens the release pull
# request of a release Nx selected and release-plz did not, or closes a stale one
# (scripts/open-release-pr.sh). Needs GH_TOKEN and a checkout that can push.
release-pr:
    @bash scripts/open-release-pr.sh

# The pool maintenance onevcs runs in each idle warm-pool slot of this repository
# (onevcs.toml): prune each unit's superseded cargo builds older than 2 days from
# every target dir this repository's builds write to — `target`, the one
# `.cargo/config.toml` sets — keeping its newest build and every build modified
# within 2 days. `just bootstrap` installs the pinned pruner; the
# `pool-maintenance` project's host budget holds how long one pass takes, and
# `pool-maintenance-declaration`'s `test` runs this recipe the way onevcs.toml
# declares it.
pool-maintenance:
    @command -v cargo-prune-superseded >/dev/null || { echo "pool-maintenance: cargo-prune-superseded not found; run \`just bootstrap\` to install the pinned release" >&2; exit 1; }
    @cargo-prune-superseded --keep-within 2d target

# The onebudgetspec budgets `check` runs at its tier: every project's `budgets`
# and `budgets-host` targets (the host-labelled ones read this host's clock, and
# the pool-maintenance measurement builds the workspace twice), then the root
# `budgets.yaml` where one exists, leaving out the `release-tail` budgets a
# release reports and the `host-variable` one a gate run warns on. Static output
# inlines each task's log, so an over budget prints its own verdict and the file
# it checked rather than a pointer into Nx's cache (scripts/budgets-gate/).
budgets tier="affected":
    {{ if tier == "all" { nx + " run-many" } else if tier == "affected" { affected } else { error("unknown tier '" + tier + "' — use 'affected' (the default) or 'all'") } }} -t budgets budgets-host --exclude={{live}} --output-style=static
    @[ ! -f budgets.yaml ] || bunx onebudgetspec check budgets.yaml --exclude-label release-tail --exclude-label host-variable

# Build the artifacts for affected projects (Rust CLI + fake provider, TS dist).
build:
    {{affected}} -t build --exclude={{live}}

# Regenerate the contract artifacts: the golden JSON Schemas in schemas/ from
# the Rust report types, then every SDK's generated models from the schemas.
# Run this whenever the report types change; `check` fails while it is stale.
gen-contract:
    @{{nx}} run skilltest-contract:gen-contract --output-style=stream-without-prefixes

# Drift gate: verify the checked-in contract artifacts match what the Rust
# types generate — the `skilltest-contract` project's target, which every tier
# of `just check` runs (uncached) because the contract spans every stack.
contract-check:
    @{{nx}} run skilltest-contract:contract-check --output-style=stream-without-prefixes

# Release-target gate (its `lint` halves are part of `just lint` on every tier,
# uncached, so they run even when only release-targets.toml or a workflow
# changed; this recipe adds the tests): the
# `release-contract` project's `lint` — the declaration against what
# scripts/release.sh publishes, and the docs that state the release checksum names
# against scripts/release-checksums.txt — then `skilltest-scripts`' `lint` and `test`, every
# script's offline test (drift-gate mutations, the release probe with curl
# doubled, the archive verifier, install.sh's journeys, every phase of
# `just release`, the registry-install retries, …) and the gate that every script under scripts/ has
# one, `skilltest-scripts-git`'s, the tests that drive real Git (the
# affected tier's base derivation, that gate), and `skilltest-scripts-release`'s,
# the release scripts' journeys.
release-targets-check:
    @{{nx}} run-many -t lint test -p release-contract skilltest-scripts skilltest-scripts-git skilltest-scripts-release --output-style=static

# Workflow lint (part of `just check`; workspace-level, since no nx project owns
# .github/workflows/): actionlint over every workflow, handing each `run:` script
# to the shellcheck pinned beside it in the root pyproject.toml's dev group, so
# local and CI runs judge the same versions. Silent on success.
workflows-lint:
    @uv run --frozen actionlint

# Live drift alarm for the release probe: drives it against the real crates.io,
# PyPI and npm for every declared target. Network, so never part of `check`.
release-probe-live:
    @bash scripts/release-probe-live.sh

# Module-boundary gate (part of every `just check` tier; workspace-level): every
# project's `type:*`/`lang:*` tags and every graph edge against the allowed
# edges, read from the graph nx computes — plus the checker's own red/green test.
boundaries-check:
    @tmp="$(mktemp -d)" || { echo "boundaries-check: cannot create a scratch dir; check that \$TMPDIR is writable" >&2; exit 1; }; trap 'rm -rf "$tmp" || echo "boundaries-check: could not remove $tmp; delete it by hand" >&2' EXIT; {{nx}} graph --file="$tmp/graph.json" >/dev/null || { echo "boundaries-check: nx could not write the project graph; run \`bunx nx graph --file=graph.json\` to see why" >&2; exit 1; }; python3 scripts/check-project-boundaries.py "$tmp/graph.json" >/dev/null
    @python3 scripts/check-project-boundaries-test.py >/dev/null

# Workflow-routing gate (part of every `just check` tier; workspace-level): which
# jobs each event runs across .github/workflows — a pull request starting ci.yml
# alone and reporting every check .github/governance.json requires, a push to
# main running `budgets`, the cache warm and every live suite, the
# `chore(release):` commit running no live suite, release.yml starting from the
# published Release alone and running each job's `just release` phases — that
# rust-toolchain.toml provisions exactly the
# targets release-platforms.toml ships, and that every step running an Nx-invoking
# recipe installs bun and the locked workspace first; then its own test.
# Needs `uv`.
workflows-check:
    @uv run --quiet --script scripts/check-workflow-routing.py >/dev/null
    @uv run --quiet --script scripts/check-workflow-routing-test.py >/dev/null

# The affected tier's base derivation on its own (also part of
# `skilltest-scripts-git`'s `test`, which every `just check` tier runs):
# scripts/nx-base.sh against throwaway git repositories, every way NX_BASE
# resolves and every way it must fail closed.
base-check:
    @bash scripts/nx-base-test.sh >/dev/null

# The `test` target of affected projects: every package's fast suite and every
# `type:e2e` project (the CLI's binary e2e and each SDK/framework `<pkg>-e2e`,
# which build the CLI first).
test:
    {{affected}} -t test --exclude={{live}}

# Only the e2e projects of the affected set, driving the built CLI as users do.
# nx builds prerequisites first via the project graph.
test-e2e:
    @base="$(bash scripts/nx-base.sh)" && \
      projects="$({{nx}} show projects --affected --base="$base" --projects=tag:type:e2e --with-target=test --exclude={{live}} --json)" && \
      projects="$(printf '%s' "$projects" | jq -r 'join(",")')" && \
      if [ -n "$projects" ]; then {{nx}} run-many -t test --projects="$projects" --exclude={{live}}; fi

# The coverage floors on their own (Linux; `ci-test` and `check` run the same
# targets). Rust: each crate's `test` is a cached coverage unit
# (scripts/coverage-unit.sh: `cargo llvm-cov` over `cargo nextest`, one LCOV
# report per crate, with the CLI's binaries built instrumented by its
# `coverage-build` so the binary e2e suites count toward the CLI), and the root
# project's `coverage` merges every unit and fails below the floor
# (scripts/coverage-merge.mjs). Python and TypeScript: each package and
# `<pkg>-e2e` project's `test` writes its coverage and `coverage-python` /
# `coverage-typescript` fail below 95% over the union. Always every unit, not
# the affected set: the floor is a property of the whole artifact, and an
# unchanged unit replays from cache. Requires `cargo-llvm-cov` and
# `cargo-nextest`.
coverage:
    {{nx}} run-many -t coverage coverage-python coverage-typescript -p skilltest-coverage --output-style=static

# Everything platform-independent, once — what CI's `lint` job runs: format, lint
# and type checks over the projects this change can reach (or every project,
# `just lint all`); the live projects' lint and format check, so the live tier
# compiles and cannot rot though no live suite runs here; and the workspace-level
# static gates, which span every stack and so run on every tier, uncached: the
# contract drift gate, the release-target declaration and the script-test gate
# (the `lint` halves of `release-targets-check`), module boundaries, and the
# workflow lint and routing. Fails on any finding.
lint tier="affected": (_tier tier)
    {{ if tier == "all" { nx + " run-many" } else { affected } }} -t format-check lint typecheck --exclude={{live}}
    {{nx}} run-many -t lint format-check --projects={{live}}
    @just contract-check
    @{{nx}} run-many -t lint -p release-contract skilltest-scripts skilltest-scripts-git --output-style=static
    @just boundaries-check
    @just workflows-lint
    @just workflows-check

# Verify formatting of affected projects without writing changes.
format-check:
    {{affected}} -t format-check --exclude={{live}}

# Type check affected projects (Rust types are enforced by clippy/build).
typecheck:
    {{affected}} -t typecheck --exclude={{live}}

# Format every project in place.
format:
    {{nx}} run-many -t format

# Show the project graph (opens the interactive nx graph).
graph:
    {{nx}} graph

# Security + license audit of the Rust dependency tree (deny.toml); half of
# `supply-chain`, which CI's `lint` job and `just gate` run. Requires `cargo-deny`.
audit:
    cargo deny check -D warnings

# Check the workspace on its minimum supported Rust version — the
# `rust-version` Cargo.toml's [workspace.package] promises crates.io users —
# installing that toolchain first if it is missing. The other half of
# `supply-chain`, so CI's `lint` job holds the promise once per pull request.
msrv:
    @v="$(sed -n 's/^rust-version = "\(.*\)"$/\1/p' Cargo.toml)" && [ -n "$v" ] || { echo "msrv: no rust-version in Cargo.toml's [workspace.package]; declare the minimum there" >&2; exit 1; }; out="$(rustup toolchain install "$v" --profile minimal --no-self-update 2>&1)" || { printf '%s\n' "$out" >&2; echo "msrv: cannot install Rust $v (rustup's error is above); fix it and run \`just msrv\` again" >&2; exit 1; }; RUSTFLAGS="-D warnings" cargo +"$v" check --locked --workspace --all-targets --all-features --quiet

# Upgrade dependencies across all stacks (nx + the three toolchains), then re-run
# the full gate as the broader tier: an upgrade can reach every project. `bun
# update` reaches only the package.json it runs beside (`--recursive` leaves a
# workspace's own ranges where they were), so it runs in the root and then as
# each bun project's `upgrade` target, one at a time because they share bun.lock.
# It also moves two pins that are set back by hand before committing:
# `@types/node` stays on the Node major CI runs, and `oneharness-cli` on the
# oneharness the provider targets (crates/skilltest-cli-e2e/tests/pins.rs fails
# while its copies disagree).
upgrade:
    bun update --latest
    @{{nx}} run-many -t upgrade --parallel=1
    cargo update
    uv lock --upgrade && uv sync
    @just check all

# --- Terminal screenshots (informational; never part of `check`; screenshots/AGENTS.md)

# Install the pinned screenshot renderer (`freeze`) on demand. Needs Go.
screenshots-tools:
    @command -v go >/dev/null || { echo "go not found: needed to install freeze; see https://go.dev/dl" >&2; exit 1; }
    go install github.com/charmbracelet/freeze@v{{freeze-version}}
    @echo "installed freeze to $(go env GOPATH)/bin (ensure it is on PATH)"

# Capture the screenshots: drive the real binary against the bundled fake
# provider + the screenshots/fixture/ cases, render each scene to
# shots/current/<arch>/ + docs/screenshots/. Needs `freeze` on PATH.
screenshots:
    @bash scripts/screenshots.sh

# Regenerate the animated demo GIF (docs/screenshots/demo.gif — the README hero
# showing a typical `run` resolving case by case, then the report). Like the
# screenshots it drives the REAL release binary against the fake provider, then
# renders faithful frames with the vendored JetBrains Mono font (Pillow only — no
# ttyd/ffmpeg). It is informational, NOT hash-gated (a GIF isn't byte-reproducible),
# so regenerate on demand and commit the result. Needs Python 3 + Pillow.
screenshots-gif:
    @command -v python3 >/dev/null || { echo "python3 not found: needed to render the demo GIF; install Python 3 (https://www.python.org/downloads/) and run \`just screenshots-gif\` again" >&2; exit 1; }
    @python3 -c "import PIL" 2>/dev/null || { echo "Pillow not installed: pip install Pillow" >&2; exit 1; }
    cargo build --release --locked -p skilltest-cli -p skilltest-fake-provider
    python3 scripts/demo-gif.py

# Refresh the committed baseline manifest from a fresh capture (after an intended
# output change). Commit shots/baseline/*.json + docs/screenshots/ alongside.
screenshots-bless: screenshots
    @command -v screencomp >/dev/null || { echo "screencomp not installed: https://github.com/nickderobertis/screencomp#install" >&2; exit 1; }
    screencomp manifest --input shots/current --output shots/baseline/$(uname -m | sed 's/x86_64/x64/;s/amd64/x64/;s/aarch64/arm64/').json
    @echo "baseline refreshed; commit shots/baseline/ + docs/screenshots/"

# --- Live e2e against real harnesses (opt-in; never part of `just check`) ------
# These make real model calls (money, network, non-determinism), so they are
# kept out of the deterministic gate: each is an nx project tagged `type:live`
# (the selection rule `check` excludes) and runs from its own workflow, on every
# ordinary push to main and by hand. They drive a real harness through
# `oneharness`; install it first with `just install-oneharness`. See docs/e2e.md.

# Install the prebuilt oneharness the live e2e drives (verifies the checksum).
# The version is authored in scripts/install-oneharness.sh; this default and
# both SDKs' bounds restate it, and the gate's
# `oneharness_pin_is_lockstep_across_installer_recipe_and_both_sdks` reconciles
# all four.
install-oneharness version="v0.40.0":
    @bash scripts/install-oneharness.sh {{version}}

# Deep live suite against real oneharness + claude-code (needs CLAUDE_CODE_OAUTH_TOKEN
# + network). This is the suite CI's e2e-claude workflow runs; nx builds the CLI
# first.
test-live:
    {{nx}} run skilltest-live-claude:live --output-style=stream-without-prefixes

# Hermetic mock/spy suite against the REAL oneharness binary (no harness, no
# credentials, no model — a scripted claude shim executes the installed hook).
# Needs only `oneharness` on PATH (`just install-oneharness`); deterministic. The
# suite is its own nx project (crates/skilltest-oneharness-e2e); nx builds the
# CLI first.
test-oneharness:
    {{nx}} run skilltest-oneharness-e2e:oneharness --output-style=stream-without-prefixes

# Generic per-harness live smoke against a real harness (claude-code | opencode |
# goose | codex). Skips loudly when the harness / oneharness / secret is missing,
# or when the installed oneharness cannot yet carry the skill to that harness.
test-harness id:
    @{{ if id =~ '^[a-z][a-z-]*$' { "true" } else { error("test-harness: harness id must be lowercase letters and - only; got: " + id) } }}
    @test -f live/harness/{{id}}/project.json || { echo "test-harness: no live project for '{{id}}'; known: $(ls live/harness | grep -v AGENTS.md | tr '\n' ' ')" >&2; exit 2; }
    @{{nx}} run skilltest-live-harness-{{id}}:live --output-style=stream-without-prefixes

# Convenience: the claude-code live smoke via the generic per-harness path.
test-claude:
    @just test-harness claude-code

# Live check of the direct-API judge against the real Anthropic + OpenAI APIs
# (needs ANTHROPIC_API_KEY and/or OPENAI_API_KEY + network). Each vendor's test
# self-skips when its key is absent. This is the suite CI's e2e-judge-api runs.
test-judge-api:
    {{nx}} run skilltest-live-judge-api:live --output-style=stream-without-prefixes

# Install/refresh the optional llmlint toolchain. Idempotent.
setup-llmlint:
    ./scripts/setup-llmlint.sh

# Optional LLM-as-judge lint; non-deterministic and out of `check`.
# Harness/model routing — `run_mode` included — comes from the repo-root
# `oneharness.toml`, which the oneharness line the SDKs bundle parses in full.
lint-llm *paths:
    llmlint {{paths}}

# Deterministic llmlint config/ignore/version-bump validation.
lint-llm-validate *args:
    PATH="$HOME/.local/bin:$PATH" llmlint validate {{args}}

# Whole-config llmlint validation, independent of any diff: every plugin URL
# fetched fresh (never from cache), every ignore directive's rule known. CI's
# llmlint job runs this before judging anything. Extra args go to `llmlint validate`.
lint-llm-config *args:
    @PATH="$HOME/.local/bin:$PATH" bash scripts/lint-llm-config.sh {{args}}

# Journey test for `lint-llm-config` (needs llmlint + network; not in `check`).
test-lint-llm-config:
    @PATH="$HOME/.local/bin:$PATH" bash scripts/test-lint-llm-config.sh

# llmlint scoped to changed files since the merge-base with main.
lint-llm-diff base="origin/main" *args:
    llmlint --diff --diff-base "{{base}}" {{args}}

# Slow, focused production packaging proof; run through the existing release edge.
release-product-test:
    @{{nx}} run release-packaging:packaging --output-style=stream-without-prefixes
