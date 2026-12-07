# Releasing

How a skilltest release is cut, versioned and published. `AGENTS.md`
("Commits, releases, and merging") keeps the rules every task needs: where each
gate tier runs and what releases on merge. This file holds the mechanics you need
only when you touch the release path.

## The release commit and the tag

semantic-release reads the commits since the last release, computes the next
version, writes it into every manifest + lockfile + `CHANGELOG.md` via
`scripts/set-version.sh`, commits `chore(release): X.Y.Z` and pushes tag
`vX.Y.Z`. It never publishes; a registry hiccup must not block the binary
release, or vice versa.

- The `chore(release): X.Y.Z` commit differs from the swept commit only in
  version strings, so every push job in `ci.yml`, `bundle-smoke.yml` and
  `visual-docs.yml` skips it (job-level guards, not `[skip ci]`, which would also
  muzzle the tag workflows).
- The `vX.Y.Z` tag fires `publish.yml` (native binaries → staged products →
  registries). Its completion triggers Linux-only `release.yml`, which uploads
  archives from that exact run and head, even when a registry fails, with both
  checksum names `scripts/release-checksums.txt` declares
  (`skilltest-<target>.tar.gz.sha256` and the `skilltest-<target>.sha256` older
  releases carry). It creates the GitHub Release from the tag's `CHANGELOG.md`
  section when semantic-release's GitHub step has not, so the binaries never
  depend on that step. The one Darwin target (Apple Silicon) and its bundle
  installation proofs run in one Mac build job. No sweep is repeated.
- **The manual release lever.** `semantic-release.yml` also takes
  `workflow_dispatch` on `main` (`gh workflow run semantic-release.yml --ref
  main`): it releases main's head without waiting for that commit's sweep. It is
  a person's decision for a commit that already passed PR CI and whose broader
  tier failed for a reason no commit can fix — never automation's.
- A manual `v*` tag remains a re-publish escape hatch: it fires `publish.yml` and
  its downstream archive upload, and `publish.yml` skips any version already
  live, so re-fired tags are idempotent.

## Version policy (pre-1.0)

`feat:` and any `BREAKING CHANGE` → **minor**; `fix:`/`perf:`/`build:`/
`refactor:`/`revert:` → **patch**; `chore`/`docs`/`ci`/`test` → no release. The
major is held at `0` by the `releaseRules` in `.releaserc.json` (a breaking change
bumps the minor, not to 1.0) until we consciously go 1.0 by removing that rule.
`pr-title.yml` enforces a conventional PR title, because the squash subject is
what semantic-release parses.

The lockstep version is never hand-edited. `scripts/set-version.sh X.Y.Z` exists
to set or realign the baseline by hand; it also keeps the cross-package pins in
lockstep — the internal `skilltest-core` pin in `[workspace.dependencies]`,
pytest's exact `skilltest-sdk==X.Y.Z` dependency, and each workspace's
`"version"` in `bun.lock`, which `bun pm pack` reads to rewrite `workspace:*`
(bun neither refreshes those entries on install nor checks them under
`--frozen-lockfile`, so the script writes them, and `github-workflows`' classifier
test fails while they disagree with package.json).

## What a release publishes

- **Declared** in `release-targets.toml`, which onevcs reads to hold another
  repository's plan until skilltest releases; its probe is
  `scripts/release-probe.sh`, and `scripts/check-release-targets.sh` fails `just
  check` when the declaration and `publish.yml` disagree. Target ids and short
  names are named by other repositories' plans, so a rename, addition or removal
  is a deliberate cross-repository change, never a side effect.
- **Platforms** are declared once, in `release-platforms.toml` (Linux and Windows
  on x86_64 and arm64; macOS on Apple Silicon only, Intel macOS having been
  discontinued). To add or drop one, edit that file and let `just
  release-targets-check` name every matrix, script and npm-side list that must
  follow. Its npm package names are ones `node-sdk` covers, so they are part of
  the cross-repository contract above.

## Credentials

- **Why a PAT.** `semantic-release.yml` pushes the bump commit + tag with
  `RELEASE_PAT` (sourced from the `GH_TOKEN` gh-secrets item). The default
  `GITHUB_TOKEN` can neither push to protected `main` nor trigger the downstream
  tag workflows; a real PAT does both.
- **Tokens** come from the `gh-secrets.json` manifest — `CARGO_REGISTRY_TOKEN`,
  `PYPI_API_TOKEN`, `NPM_TOKEN` (publishing) and `RELEASE_PAT` (versioning). Each
  publish job targets the `release` GitHub Environment, so adding required
  reviewers under Settings → Environments → release gives a manual approval gate
  before any publish (no rules = no-op).

## Per-registry specifics

- **crates.io** must publish `skilltest-core` before `skilltest-cli` and wait for
  it to be indexed (cargo ≥1.66 blocks for this; the job polls as a backstop).
  The published `skilltest` crate ships a single binary — `skilltest-fake-provider`
  is gated behind the non-default `fake-provider` feature
  (`crates/skilltest-cli/AGENTS.md`).
- **npm** packages are scoped to the **`skill-test` org**. Each is packed with
  `bun pm pack`, which rewrites `@skill-test/vitest`'s `workspace:*` dependency
  (and the SDK's platform pins) to the real version from `bun.lock`, then the
  tarball is published with `npm publish --access public` (`--access public` is
  required for scoped packages, and is also set via `publishConfig`). The release
  journey in `.github/tests/release-journey.mjs` asserts no packed manifest keeps
  a `workspace:` pin.
- **PyPI** builds from `[project]` metadata (`plugins/pytest/AGENTS.md`).
