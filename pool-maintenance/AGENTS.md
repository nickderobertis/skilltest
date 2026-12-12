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
  created. It builds into and prunes its own snapshot of `target/debug`, never
  the checkout's `target/`, with every mtime set to now: the pruner keeps a
  unit's newest build by mtime, so a days-old restored cache's other builds of
  a unit (a check-only `.rmeta` build, say) would otherwise read as superseded
  ordinary builds, and the gate's concurrent cargo builds cannot feed the
  comparison (`measure-test/` holds both cases). Dating only `.fingerprint/`
  is not enough: the pruner groups entries by name, so a test or bin binary
  (`deps/<target>-<hash>`) is a build of its own, dated by `deps/` alone.
- Nothing may depend on these projects (`type:e2e`).
