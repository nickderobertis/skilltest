# Install smoke

`install-smoke-test.sh` proves the install path on the host it runs on: the
packages a user installs, built around this host's debug CLI, run a case through
the binary bundled inside them. It is this project's `test`, so `just ci-test`
runs it in every `test-<os>` CI job.

- POSIX hosts run `scripts/smoke-python-bundle.sh` and
  `scripts/smoke-npm-bundle.sh`; Windows builds the platform wheel and runs the
  bundled `skilltest.exe` through `sdks/python/scripts/verify_bundled.py`.
- It depends on `skilltest-cli:build`, never on a release build: the release
  profile is proved by `release-packaging` and the publish workflows.
- A pull request covers only the three hosts CI's `test-<os>` jobs run on; the
  arm64 Linux and Windows builds are first exercised by `publish.yml`.
- Run it with `bunx nx run install-smoke:test` (about half a minute).
