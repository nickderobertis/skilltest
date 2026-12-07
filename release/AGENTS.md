# release/ — `release-contract`

Nx project `release-contract` (`type:contract`, `lang:bash`) owning the
cross-repository release contracts `release-platforms.toml` and
`release-targets.toml`. They stay at the repository root, where other
repositories and `onevcs release declaration` read them; this directory holds
only the project.

- `check` (every `just check` tier, through `just release-targets-check`,
  uncached): `scripts/check-release-targets.sh` holds the declaration against
  what `publish.yml` publishes and every platform list against
  `release-platforms.toml`; `scripts/check-release-checksum-docs.sh` holds the
  docs' checksum names to `scripts/release-checksums.txt`.
- It depends on nothing; a change to either TOML is a contract change
  (`docs/releasing.md`).
