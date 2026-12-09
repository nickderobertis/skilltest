# crates/skilltest-oneharness-e2e — the suite against the real oneharness

Nx project `skilltest-oneharness-e2e` (`type:e2e`, `lang:rust`), a
`publish = false` crate holding only `tests/`. It drives the **built**
`skilltest` binary against the **real** `oneharness` binary, with scripted
harness shims (`tests/fixtures/oneharness/`) standing in for the harness CLIs.
No credentials, no model, deterministic — but it needs a host binary, so it is
the project for that external system, apart from the gate's `skilltest-cli-e2e`.

<!-- llmlint: ignore-block[agents_md_durable_and_terse] Every project's AGENTS.md states what it proves, what it depends on and how to run it (AGENTS.md "Conventions"); these bullets are that required record for this project — the entry point a reader of this subtree needs — not a copy of its tests or targets. -->

- **What it proves.** The mock/spy pipeline through oneharness's real hook
  delivery and `oneharness mock` responder, streaming, history, role configs,
  the repo's `oneharness.toml` parsing on the targeted release,
  `supports_resume` against the real registry, and a selection case's
  `--cwd`/`--events`/no-`--system` argv and `skills_invoked` verdicts through
  oneharness's own `--mock-harness` (`mock-harness-run.sh`), and `skilltest run`
  sealed in a confidentiality domain reading replies, tool activity and
  verdicts back from its history (`sealed_domain.rs`, Linux) — the drift alarm between
  skilltest and the oneharness line it targets.
- **How to run.** `just install-oneharness`, then `just test-oneharness` (the
  nx `oneharness` target, which builds `skilltest-cli` first). CI's
  `e2e-claude` workflow runs it before the live phase. Point
  `SKILLTEST_ONEHARNESS_BIN` at another build to test it instead of the one on
  PATH.
- **Depends on.** `skilltest-cli` (the binary under test) and `skilltest-core`.
  Nothing may depend on it.

<!-- llmlint: ignore-end[agents_md_durable_and_terse] -->

## Rules for this crate

- Every test is `#[ignore]`d: the gate's `test` target only compiles the suite
  (so it cannot rot) and runs none of it; only the `oneharness` target runs it.
  A test that needs no host binary belongs in `skilltest-cli-e2e` instead.
- Resolve the CLI beside the test executable (`skilltest()` in the suite); this
  crate gets no `CARGO_BIN_EXE_*`.
