# scripts/release-journeys — `skilltest-scripts-release`

The release scripts' journeys (`type:e2e`): `release-test.sh` drives every phase
of `scripts/release.sh` from a tagged scratch checkout with the registries and
the forge doubled and `uv build` real, `install-release-plz-test.sh` installs the
pinned release-plz from a local release directory with real curl and tar, and
`open-release-pr-test.sh` drives the release pull request script against a
scratch Git remote. All three live in
`scripts/`, which lints and formats them. Run them with
`just release-targets-check`; they need git, uv and a bootstrapped checkout.
