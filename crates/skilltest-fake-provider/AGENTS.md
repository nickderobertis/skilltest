# crates/skilltest-fake-provider — the reference provider

Nx project `skilltest-fake-provider` (`type:app`, `lang:rust`). The published
`skilltest-fake-provider` binary: a deterministic implementation of the
command provider protocol (`docs/protocol.md`) that calls out to nothing, so
skilltest runs end to end with no model. A user installs it with `cargo install
skilltest-fake-provider`; every deterministic suite in this repository drives it.

<!-- llmlint: ignore-block[agents_md_durable_and_terse] Every project's AGENTS.md states what it proves, what it depends on and how to run it (AGENTS.md "Conventions"); these bullets are that required record for this project — the entry point a reader of this subtree needs — not a copy of its tests or targets. -->

- **What it proves.** Its `test` target (`just test`) runs the unit suites in
  `src/`. The binary's own journeys — each op, malformed requests, the mock and
  selection scripts — are `tests/fake_provider.rs` in `skilltest-cli-e2e`, and
  every e2e suite runs the CLI against it.
- **Depends on.** `skilltest-core` (the protocol types and `mock::decide`).
  Depended on by the e2e projects and the install smoke, whose targets wait on
  its `build`.
- **Run.** `just build` builds it beside the CLI in `target/debug/`.

<!-- llmlint: ignore-end[agents_md_durable_and_terse] -->

## Rules for this crate

- Only the model is faked. Its replies, tool events and skill selections come
  from markers in the files a case already names (the module docs in
  `src/main.rs` list them); never add behavior a real provider could not have.
- Request and response shapes come from `skilltest-core`'s protocol types, and
  mock verdicts from `skilltest_core::mock::decide`, so it cannot drift from
  what the runner sends and what a harness enforces.
- It is published, so its markers and environment variables are a surface
  users script against: change one deliberately, with the docs.
- Keep `tests/bin_target.rs`, this package's one integration test: cargo builds
  a package's binaries only for its own integration tests, so it is what makes
  `cargo llvm-cov nextest --workspace` (`just coverage`) build the instrumented
  binary the e2e crates resolve.
