# Releasing

How a skilltest release is cut, versioned and published: the mechanics you need
only when you touch the release path.

## From a merged commit to a published release

Nothing is started by hand. Every push to `main` runs `release-plz.yml`:

1. **The release pull request.** release-plz (`release-plz.toml`) reads the
   Conventional Commits since the last `v*` tag and writes the next version into
   the Cargo manifests and `CHANGELOG.md`; `just release-version` then moves
   every other manifest, pin and lockfile to it through `scripts/set-version.sh`,
   and release-plz opens or updates the pull request `chore(release): X.Y.Z`
   carrying all of it. The workflow arms auto-merge on that pull request and no
   other, so it merges once the required checks pass.
2. **The tag and the Release.** On the push of that merge, release-plz tags
   `vX.Y.Z` and publishes the GitHub Release with the changelog section.
3. **Publishing.** The published Release starts `release.yml`. One job per
   platform builds its targets, runs what it built, publishes its archive, npm
   carrier and wheel, then installs them back from the Release and the
   registries; `publish` waits for all of them and publishes the crates, the
   Python packages and the npm packages. Each step is one phase of `just release
   <job> <phase> --tag vX.Y.Z` (`scripts/release.sh`), and every phase skips what
   a registry already serves, so a failed job is re-run as it is.

- The `chore(release): X.Y.Z` commit differs from the commit it releases only in
  version strings, so every live suite skips it (job-level guards).
- Publishing a GitHub Release for an existing tag by hand re-runs `release.yml`;
  that is the re-publish fallback.
- Each archive is uploaded with both checksum names
  `scripts/release-checksums.txt` declares (`skilltest-<target>.tar.gz.sha256`
  and the `skilltest-<target>.sha256` older releases carry).
- **Windows arm64 is cross-compiled** by `build-windows` on the x64 runner, so
  its archive is held to its contents and nothing runs it before it ships.
- **A crate new since the last tag is released like any other.** release-plz's
  `git_only` mode reads each crate at the last `v*` tag and fails on one that tag
  lacks, so `just release-version` writes `target/release-plz.toml`, which both
  release-plz steps read: `release-plz.toml` with that crate given a tag name of
  its own, which no tag carries yet, so release-plz releases it as new.
- **A change to the SDKs or plugins releases too, at its own level.** release-plz
  decides from the commits that touch the crates, so `just release-version` also
  asks Nx: a releasing commit since the last tag that affects a project
  `release-targets.toml` publishes (`nx show projects --affected`, one commit at
  a time) raises the same lockstep release by the policy below. Nx's graph
  decides what a commit affects, so a change to a root file every project reads
  counts. The release takes the greater of the two levels, and one pull request
  proposes it:
  - release-plz proposed nothing: `just release-pr` opens the pull request from
    the branch `release-plz-lockstep` (`target/release-proposal` reads `nx X.Y.Z`);
  - release-plz proposed a version at least Nx's level: release-plz's version
    and pull request stand (`release-plz X.Y.Z`);
  - release-plz proposed a patch and Nx a minor (a crate fix beside an SDK
    feature): the changelog section and every manifest are written at the minor,
    and `release-plz release-pr`, which reads the crates' next version from the
    workspace when it is already past the last tag, opens its own pull request at
    that version. The proposal reads `release-plz X.Y.Z` at the minor, so `just
    release-pr` opens nothing beside it.

## Version policy (pre-1.0)

`feat:` and any breaking change → **minor**; `fix:`/`perf:`/`build:`/
`refactor:`/`revert:` → **patch**; `chore`/`docs`/`ci`/`test` → no release. The
major is held at `0` because release-plz bumps the minor for a breaking change
below 1.0 (`features_always_increment_minor`, with the API-diff check off so
only commit types decide); `release_commits` is the list of releasing types.
`ci.yml`'s `lint` job enforces a conventional PR title, because the squash
subject is what release-plz parses.

The lockstep version is never hand-edited. `scripts/set-version.sh X.Y.Z` exists
to set or realign the baseline by hand; it also keeps the cross-package pins in
lockstep — the internal `skilltest-core` pin in `[workspace.dependencies]`,
pytest's exact `skilltest-sdk==X.Y.Z` dependency, and each workspace's
`"version"` in `bun.lock`, which `bun pm pack` reads to rewrite `workspace:*`
(bun neither refreshes those entries on install nor checks them under
`--frozen-lockfile`, so the script writes them, and `github-workflows`' test
fails while they disagree with package.json).

## What a release publishes

- **Declared** in `release-targets.toml`, which onevcs reads to hold another
  repository's plan until skilltest releases; its probe is
  `scripts/release-probe.sh`, and `scripts/check-release-targets.sh` fails `just
  check` when the declaration and `scripts/release.sh` disagree. Target ids and
  short names are named by other repositories' plans, so a rename, addition or
  removal is a deliberate cross-repository change, never a side effect.
- **Platforms** are declared once, in `release-platforms.toml` (Linux and Windows
  on x86_64 and arm64; macOS on Apple Silicon only, Intel macOS having been
  discontinued), each with the `release.yml` job that builds it. To add or drop
  one, edit that file and let `just release-targets-check` name every job, script
  and npm-side list that must follow. Its npm package names are ones `node-sdk`
  covers, so they are part of the cross-repository contract above.
- **Budgets.** `release.yml`'s last step reports the `release-tail` budgets of
  `budgets.yaml` for the release it just published. It never blocks a release.

## Credentials

- **Why a PAT.** `release-plz.yml` opens the release pull request, tags and
  publishes the Release with `RELEASE_PLZ_TOKEN`: what the default `GITHUB_TOKEN`
  creates starts no workflow, so neither `ci.yml` on the pull request nor
  `release.yml` on the Release would run. Without the secret the workflow's
  release steps are skipped. Auto-merge also needs "Allow auto-merge" on in the
  repository's settings.
- **Tokens** come from the `gh-secrets.json` manifest — `CARGO_REGISTRY_TOKEN`,
  `PYPI_API_TOKEN`, `NPM_TOKEN` (publishing) and `RELEASE_PLZ_TOKEN` (versioning).

## Per-registry specifics

- **crates.io** must publish `skilltest-core` before `skilltest-cli` and
  `skilltest-fake-provider`, which both resolve it from the index, and wait for
  it to be indexed (cargo blocks for this; the phase polls as a backstop).
  Each of the two binary crates ships one binary: `cargo install skilltest-cli`
  installs `skilltest`, and `cargo install skilltest-fake-provider` the
  deterministic reference provider (`crates/skilltest-fake-provider/AGENTS.md`).
  The first release that carries `skilltest-fake-provider` creates the crate, so
  `CARGO_REGISTRY_TOKEN` must be allowed to publish a new crate, not only to
  update the two existing ones.
- **npm** packages are scoped to the **`skill-test` org**. The platform carriers
  publish from their build jobs, before the SDK whose `optionalDependencies` pin
  them. The SDK and the vitest plugin are packed with `bun pm pack`, which
  rewrites `@skill-test/vitest`'s `workspace:*` dependency (and the SDK's
  platform pins) to the real version from `bun.lock`, then the tarball is
  published with `npm publish --access public` (`--access public` is required
  for scoped packages, and is also set via `publishConfig`). The release journey
  in `.github/tests/release-journey.mjs` asserts no packed manifest keeps a
  `workspace:` pin.
- **PyPI** builds from `[project]` metadata (`plugins/pytest/AGENTS.md`). Each
  build job uploads its platform wheel; `publish` uploads the pure wheel and
  sdist every other platform falls back to, then the pytest plugin.
