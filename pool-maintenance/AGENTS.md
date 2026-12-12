# Pool maintenance

The pruning onevcs runs in each idle warm-pool slot of this repository:
`onevcs.toml` declares `just pool-maintenance`, which runs the pinned
`cargo-prune-superseded --keep-within 2d` over the cargo target dir
`.cargo/config.toml` sets. Three projects prove it, split by cost so the
expensive proofs stay off the ordinary affected tier:

- `pool-maintenance` holds the host budget (`budgets-host`). Its measurement
  builds this workspace twice, so only `just budgets` reaches it.
- `pool-maintenance-declaration` is the offline proof, with recording stubs.
- `pool-maintenance-measure-test` drives real cargo and the real pruner, but
  over a one-crate fixture and never this workspace.

Rules:

- The window, the target dirs and the pruner's version are stated once — in
  the justfile's `pool-maintenance` and `pool-maintenance-tool` recipes and
  `.cargo/config.toml`. The declaration test holds `onevcs.toml` to them; change
  them there, never in a test.
- `measure.sh` fails rather than report a figure it cannot trust: the timed pass
  must remove at least one build and only builds its alternative-profile step
  created. So that a build already in `target/` can never count, the backlog
  pass is followed by dating every remaining build now (by its top-level
  `.fingerprint/`, `build/` and `incremental/` directories, whose mtimes cargo
  never reads). Without that, a restored CI cache's builds, older than the
  window, turn superseded as soon as this or a concurrent build writes a newer
  variant of their unit, and the check fails; `measure-test/` reproduces that
  case.
- Nothing may depend on these projects (`type:e2e`).
