# sdks/typescript/platforms/cli-linux-arm64 — `@skill-test/cli-linux-arm64`

Nx project `@skill-test/cli-linux-arm64` (`type:carrier`, `lang:typescript`):
the npm package that carries the prebuilt `skilltest` binary for linux-arm64,
`os`/`cpu`-scoped so a host installs only its own. It has no source, so its
`lint` and `format-check` targets hold only its manifests (biome); `release.yml`'s `build-linux-arm64` job proves the binary it
ships runs.

- **Depends on.** Nothing. `@skill-test/sdk` depends on it (an
  `optionalDependencies` entry pinned `workspace:*`).
- **Rules.** `bin/` is git-ignored and filled at publish time by
  `scripts/stage-npm-binary.sh` (`release.yml`); only `bin/` ships (`files`).
  The version moves in lockstep through `scripts/set-version.sh` — never by hand.
