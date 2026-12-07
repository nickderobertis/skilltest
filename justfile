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
# module boundaries, workflow routing, the base derivation, Rust coverage. `just bootstrap` must work
# from a clean clone. Requires `cargo` (+ `cargo-nextest`, `cargo-llvm-cov`),
# `uv`, `bun`/`node`, `jq`, and `python3` 3.11+.

nx := "bunx nx"

# The affected tier's selection: `nx affected` against the commit
# scripts/nx-base.sh derives — NX_BASE when it is a plain ref or SHA that
# resolves (CI exports it with nx-set-shas), else the merge base with
# origin/main; anything else fails closed. Never Nx's implicit default base.
affected := 'base="$(bash scripts/nx-base.sh)" && ' + nx + ' affected --base="$base"'

# The one selection rule that keeps the live tier out of both gate tiers: every
# project tagged `type:live` (its suite makes real model/API calls and runs only
# from its own workflow). A live project added with that tag stays out with no
# edit here. See AGENTS.md "Project graph".
live := "tag:type:live"

# Renderer for the terminal screenshots (`just screenshots`). NOT part of the
# gate or `just bootstrap`: screenshots are informational. CI's Visual-docs
# workflow installs the same pinned version; `just screenshots-tools` installs it
# locally on demand. screencomp (the classify/gallery/PR-comment tool) is
# installed separately — see https://github.com/nickderobertis/screencomp.
freeze-version := "0.2.2"

# The released cargo-prune-superseded the `pool-maintenance` recipe runs; the one
# pin `just bootstrap` installs from.
prune-superseded-version := "0.1.1"

# List available recipes.
default:
    @just --list

# Set up the project from a clean clone: install nx + per-stack dependencies.
# The root `bun install` covers nx and the whole TS workspace (both packages);
# the root `uv sync` covers the uv workspace (both Python packages, one lock).
# Then the pinned pruner `pool-maintenance` runs (`pool-maintenance-tool`).
# Every lock installs as committed and a stale one fails the bootstrap rather
# than being re-resolved, so CI proves the locks; `just upgrade` refreshes them.
bootstrap:
    bun install --frozen-lockfile
    cargo fetch --locked
    uv sync --locked
    bash .github/setup-screencomp.sh
    @just pool-maintenance-tool

# Install the pinned cargo-prune-superseded `pool-maintenance` runs, only when the
# one on PATH is not already that release (pool-maintenance/declaration/
# pool-maintenance-test.sh runs it directly and through `bootstrap`).
pool-maintenance-tool:
    @[ "$(cargo-prune-superseded --version 2>/dev/null)" = "cargo-prune-superseded {{prune-superseded-version}}" ] || cargo install --locked cargo-prune-superseded --version {{prune-superseded-version}}

# Install nx and the TS workspace exactly as locked — the slice of `bootstrap` a
# CI job needs to run an nx recipe (the live suites) without the Python stack.
bootstrap-node:
    bun install --frozen-lockfile

# The quality gate; fails on any issue (no warnings-only mode). `tier` selects
# which projects run the per-project targets (format, lint, type check, unit,
# the CLI's binary e2e project, the SDK/plugin e2e):
#   affected (default) — the projects this change can reach; what a PR runs.
#   all                — every project; the broader-tier sweep CI runs at
#                        merge-to-main, ahead of the release.
# The `budgets` recipe runs first, at the same tier (every budgets.yaml).
# Live projects are excluded from both. Their code still lints here (compile-
# but-skip: the live tier must not rot), but no live suite runs from this
# recipe. Then the workspace-level gates (contract, release targets, module
# boundaries, workflow lint and routing, base derivation, the promised MSRV),
# which run on every tier because they span every stack, and the Rust coverage
# floor. just resolves
# the tier itself, so a mistyped one aborts before anything runs, and the
# affected tier derives its base first, so a bad NX_BASE fails closed before any
# gate spends time.
check tier="affected": (budgets tier)
    @{{ if tier == "affected" { "bash scripts/nx-base.sh >/dev/null" } else if tier == "all" { "true" } else { error("unknown tier '" + tier + "' — use 'affected' (the default) or 'all'") } }}
    @just contract-check
    @just release-targets-check
    @just boundaries-check
    @just workflows-lint
    @just workflows-check
    @just base-check
    @just msrv
    {{ if tier == "all" { nx + " run-many" } else { affected } }} -t format-check lint typecheck test --exclude={{live}}
    {{nx}} run-many -t lint format-check --projects={{live}}
    @just coverage
    @echo "check ({{tier}}): all gates passed"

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

# Release-target gate (part of `just check`; workspace-level, not per-project,
# so it runs even when only release-targets.toml or a workflow changed): the
# declaration against what publish.yml publishes, that gate's own drift tests,
# the release probe's offline outcome tests (curl doubled; no network), the
# release-archive verifier's tests on stand-in archives, install.sh's
# install/refusal journeys (host identity and download transport doubled),
# release.yml's release-ensuring script in a real Git repository (gh doubled),
# publish.yml's registry-install retries (npm and uv doubled), and the docs that
# state the release checksum names against scripts/release-checksums.txt.
release-targets-check:
    @bash scripts/check-release-targets.sh >/dev/null
    @bash scripts/check-release-targets-test.sh >/dev/null
    @bash scripts/check-release-checksum-docs.sh
    @bash scripts/check-release-checksum-docs-test.sh >/dev/null
    @bash scripts/check-release-probe.sh >/dev/null
    @bash scripts/verify-release-archive-test.sh >/dev/null
    @bash scripts/install-test.sh >/dev/null
    @bash scripts/ensure-github-release-test.sh >/dev/null
    @bash scripts/await-registry-install-test.sh >/dev/null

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
# jobs each event runs across .github/workflows — the PR tier, the merge-to-main
# sweep + live suites gating the release, the `chore(release):` commit running
# nothing, the tag workflows — that rust-toolchain.toml provisions exactly the
# targets the build matrices name, and that every step running an Nx-invoking
# recipe installs bun and the locked workspace first; then its own test.
# Needs `uv`.
workflows-check:
    @uv run --quiet --script scripts/check-workflow-routing.py >/dev/null
    @uv run --quiet --script scripts/check-workflow-routing-test.py >/dev/null

# The affected tier's base derivation (part of every `just check` tier;
# workspace-level): scripts/nx-base.sh against throwaway git repositories, every
# way NX_BASE resolves and every way it must fail closed.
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
    {{affected}} -t test --projects=tag:type:e2e --exclude={{live}}

# Coverage gate on the artifact's Rust core (skilltest-core + the skilltest CLI,
# including the binary e2e suite and the bundled fake provider). Measured with
# `cargo llvm-cov` over `cargo nextest` and FAILS below 95% line coverage — the
# create-repo default bar (see AGENTS.md "Stack and composition"). Always runs
# the whole Rust workspace (not nx-affected): the binary is the published
# artifact, so its coverage floor is proven on every gate run, not only when a
# Rust file changed. The non-default `fake-provider` feature is enabled so the
# e2e suite (which drives the bundled provider) is included in the measurement.
# Requires `cargo-llvm-cov` and `cargo-nextest`.
#
# Then the Python and TypeScript bars: each package and `<pkg>-e2e` project's
# `test` writes its coverage (pytest-cov data / vitest LCOV) and the root
# project's `coverage-python` / `coverage-typescript` combine them and fail below
# 95% over the union (`coverage report --fail-under=95`,
# `scripts/coverage-merge.mjs --fail-under-lines 95`).
coverage:
    cargo llvm-cov nextest --workspace --features fake-provider --no-tests=pass --fail-under-lines 95
    {{nx}} run-many -t coverage-python coverage-typescript -p skilltest-coverage --output-style=static

# Lint affected projects; fail on findings.
lint:
    {{affected}} -t lint --exclude={{live}}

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

# Security + license audit of the Rust dependency tree (not in the default gate;
# run before publishing binaries). Requires `cargo-deny`.
audit:
    cargo deny check

# Check the workspace on its minimum supported Rust version — the
# `rust-version` Cargo.toml's [workspace.package] promises crates.io users —
# installing that toolchain first if it is missing. Every tier of `check` runs
# it, so CI holds the promise without a workflow of its own.
msrv:
    @v="$(sed -n 's/^rust-version = "\(.*\)"$/\1/p' Cargo.toml)" && [ -n "$v" ] || { echo "msrv: no rust-version in Cargo.toml's [workspace.package]; declare the minimum there" >&2; exit 1; }; rustup toolchain install "$v" --profile minimal --no-self-update >/dev/null 2>&1 || { echo "msrv: cannot install Rust $v; run \`rustup toolchain install $v\` to see why" >&2; exit 1; }; cargo +"$v" check --locked --workspace --all-targets --all-features --quiet

# Upgrade dependencies across all stacks (nx + the three toolchains), then re-run
# the full gate as the broader tier: an upgrade can reach every project. `bun
# update` reaches only the package.json it runs beside, so it runs in the root and
# in every workspace. It also moves two pins that are set back by hand before
# committing: `@types/node` stays on the Node major CI runs, and `oneharness-cli`
# on the oneharness the provider targets (crates/skilltest-cli-e2e/tests/pins.rs
# fails while its copies disagree).
upgrade:
    bun update --latest
    @jq -r '.workspaces[]' package.json | while IFS= read -r pattern; do for dir in $pattern; do (cd "$dir" && bun update --latest) || exit 1; done; done
    cargo update
    uv lock --upgrade && uv sync
    @just check all

# --- Terminal screenshots (informational; never part of `check` or CI's gate) -
# Deterministic SVGs of the real CLI output, rendered by `freeze` from a vendored
# pinned font, gated/galleried/PR-commented by screencomp (see
# screenshots/AGENTS.md). Regenerating is out of the gate; CI's Visual-docs
# workflow owns the comparison; use screenshots-bless to refresh the baseline
# locally after an intended change.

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
    @command -v python3 >/dev/null || { echo "python3 not found: needed to render the demo GIF" >&2; exit 1; }
    @python3 -c "import PIL" 2>/dev/null || { echo "Pillow not installed: pip install Pillow" >&2; exit 1; }
    cargo build --release --locked --features fake-provider -p skilltest-cli --bin skilltest --bin skilltest-fake-provider
    python3 scripts/demo-gif.py

# Refresh the committed baseline manifest from a fresh capture (after an intended
# output change). Commit shots/baseline/*.json + docs/screenshots/ alongside.
screenshots-bless: screenshots
    @command -v screencomp >/dev/null || { echo "screencomp not installed: https://github.com/nickderobertis/screencomp#install" >&2; exit 1; }
    screencomp manifest --input shots/current --output shots/baseline/$(uname -m | sed 's/amd64/x86_64/;s/aarch64/arm64/').json
    @echo "baseline refreshed; commit shots/baseline/ + docs/screenshots/"

# --- Live e2e against real harnesses (opt-in; never part of `just check`) ------
# These make real model calls (money, network, non-determinism), so they are
# kept out of the deterministic gate: each is an nx project tagged `type:live`
# (the selection rule `check` excludes) and runs from its own workflow, which CI
# calls at merge-to-main ahead of the release. They drive a real harness through
# `oneharness`; install it first with `just install-oneharness`. See docs/e2e.md.

# Install the prebuilt oneharness the live e2e drives (verifies the checksum).
# The version is authored in scripts/install-oneharness.sh; this default and
# both SDKs' bounds restate it, and the gate's
# `oneharness_pin_is_lockstep_across_installer_recipe_and_both_sdks` reconciles
# all four.
install-oneharness version="v0.33.1":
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
