# release/ — `release-contract`

Nx project `release-contract` (`type:contract`, `lang:bash`) owning the
cross-repository release contracts `release-platforms.toml` and
`release-targets.toml`. They stay at the repository root, where other
repositories and `onevcs release declaration` read them; this directory holds
only the project.

- `check` is uncached: its drift gates read workflows and docs across the tree,
  so it must run when only one of those changed.
- It depends on nothing; a change to either TOML is a contract change
  (`docs/releasing.md`).
