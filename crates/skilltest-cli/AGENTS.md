# crates/skilltest-cli — the `skilltest` binary

Nx project `skilltest-cli` (`type:app`, `lang:rust`). The shipped artifact: the
clap CLI (`run`, `validate`, `init`, `schema`), plus `skilltest-fake-provider`,
the deterministic reference provider the e2e suites drive.

<!-- llmlint: ignore-block[agents_md_durable_and_terse] Every project's AGENTS.md states what it proves, what it depends on and how to run it (AGENTS.md "Conventions"); these bullets are that required record for this project — the entry point a reader of this subtree needs — not a copy of its tests or targets. -->

- **What it proves.** Its `test` target (`just test`) runs the unit suites
  in `src/` (`kind(lib) | kind(bin)`). Its `build` enables the `fake-provider`
  feature, and every suite that drives the binary waits on it. The binary is
  proven end to end by the separate `skilltest-cli-e2e` project
  (`crates/skilltest-cli-e2e/AGENTS.md`), and by the SDKs' e2e suites, which
  shell out to it.
- **Depends on.** `skilltest-core`. Depended on by the CLI and oneharness e2e projects, both
  SDKs, and the live projects.

<!-- llmlint: ignore-end[agents_md_durable_and_terse] -->

## Rules for this crate

- `run` ingests cases from positional YAML `PATH`s **or** `--case-json <FILE>` —
  a JSON case object/array, the delivery channel for a case built in an SDK
  (`skill` then resolves relative to the CWD, not to a file).
- Schema generation belongs to `skilltest-contract`; run configuration is
  derived from core types, with runtime provenance excluded.
- `run --set` and derived config environment leaves delegate to the core
  resolver; adapters must not become a second resolution authority.
- Library errors become exit codes **here**, never in the core: 0 success, 1 a
  case/skill failed, 2 bad input or usage (a bare `skilltest` included: only
  `--help`/`--version` are a success that runs nothing), 3 provider failure
  (`skilltest_core::ExitCode`).
  On failure, print the exact problem plus a suggested action on stderr; with
  `--format json`, emit the structured `ReportError` (classified
  `ProviderErrorKind`) so SDKs branch on a typed `kind`, not stderr text.
- `skilltest-fake-provider` is a second `[[bin]]` behind the non-default
  `fake-provider` feature, so a published `cargo install` ships only `skilltest`.
  The nx `build`/`lint` targets and the coverage run enable the feature; release
  builds do not. It implements the `CommandProvider` protocol deterministically —
  only the model is faked — which is why the whole pipeline is testable offline.
- Suites that spawn the binary live in their own crates: `skilltest-cli-e2e`
  (the gate) and `skilltest-oneharness-e2e` (against the real `oneharness`
  binary). Keep `tests/bin_targets.rs`, this package's one integration test:
  cargo builds a package's binaries only for its own integration tests, so it
  is what makes `cargo llvm-cov nextest --workspace` (`just coverage`) build
  the instrumented binaries those crates resolve.
