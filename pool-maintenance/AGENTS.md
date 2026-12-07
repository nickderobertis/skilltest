# Pool maintenance

The pruning onevcs runs in each idle warm-pool slot of this repository:
`onevcs.toml` declares `just pool-maintenance`, which runs the pinned
`cargo-prune-superseded --keep-within 2d` over the cargo target dir
`.cargo/config.toml` sets. Three projects prove it, split by cost:

| Project | Proves | Runs |
| --- | --- | --- |
| `pool-maintenance` | `budgets-host`: one steady-state pass after a run's worth of superseded builds stays within `budgets.yaml` (`measure.sh` builds the workspace twice and prunes this checkout's `target/`). | Only from `just budgets`, i.e. `just check`, when affected. |
| `pool-maintenance-declaration` | The declared command reaches the pruner with the window and the target dirs the committed cargo config resolves to; bootstrap installs the pin; the budgets recipe selects the host budget. Offline, with recording stubs. | `test`, from `just check` when affected. |
| `pool-maintenance-measure-test` | `measure.sh` and the `budgets-host` command over a one-crate fixture: real cargo and pruner, never this workspace. | `just check all`, or when its own files change. |

Rules:

- The window, the target dirs and the pruner's version are stated once — in
  the justfile's `pool-maintenance` and `pool-maintenance-tool` recipes and
  `.cargo/config.toml`. The declaration test holds `onevcs.toml` to them; change
  them there, never in a test.
- `measure.sh` fails rather than report a figure it cannot trust: the timed pass
  must remove at least one build and only builds its alternative-profile step
  created. Another cargo build writing to `target/` during a measurement (a
  concurrent gate run, say) trips that check; rerun it alone.
- Nothing may depend on these projects (`type:e2e`).
