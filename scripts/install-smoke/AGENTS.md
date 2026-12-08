# Install smoke

The one place the gate runs the CLI bundled inside the packages a user installs
(`SKILLTEST_BIN` unset), on the host it runs on, and — on POSIX hosts — the
README's `curl … install.sh | sh` command verbatim, with only its downloads
served from this checkout and build.

- It depends on `skilltest-cli:build`, never on a release build: the release
  profile is proved by `release-packaging` and the publish workflows.
- A pull request covers only the three hosts CI's `test-<os>` jobs run on; the
  arm64 Linux and Windows builds are first exercised by `release.yml`.
