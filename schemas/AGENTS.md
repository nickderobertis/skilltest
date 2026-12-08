# schemas/ — the CLI ↔ SDK contract

Nx project `skilltest-contract` (`type:contract`, `lang:json`). The golden JSON
Schemas (draft-07) generated from the Rust types in `skilltest-core`, and the
source every SDK's models are generated from:

- the **output contract** — `report`/`validation` (the `--format json` shapes)
  and `error` (the structured `ReportError` a failure exit emits, carrying a
  classified `ProviderErrorKind`);
- the **configuration contract** — full Rust `Config`, plus mechanically derived
  recursive partial SDK types (array elements remain full replacements), generated
  by `scripts/gen-contract.sh` and `schemas/config_overrides_schema.py`. Runtime
  provenance is excluded; schema defaults must not embed host-specific paths.
- the **input contract** — `case`, the test-case shape (`--case-json`/YAML),
  additionally pinned by the kitchen-sink golden
  `tests/fixtures/contract/case_kitchen_sink.json`, which the Rust construction
  and both SDKs' case builders must each serialize to exactly.
- the **streaming contract** — `stream`, one `--format json-stream` line (the
  `type`-tagged event/result/error envelope); both SDKs' stream types are
  generated from it, and `schemas/share_python_models.py` makes the Python
  module reuse the `_report`/`_error` classes rather than copy them;
- the **provider protocol** — `provider_request`/`provider_response`, the
  JSON-lines command-provider protocol (`docs/protocol.md` §2). Goldens only:
  no SDK consumes them; a provider author implements against them.
  `crates/skilltest-cli-e2e/tests/contract_schemas.rs` validates the built
  CLI's real stream lines and provider traffic against these three.

<!-- llmlint: ignore-block[agents_md_durable_and_terse] Every project's AGENTS.md states what it proves, what it depends on and how to run it (AGENTS.md "Conventions"); these bullets are that required record for this project — the entry point a reader of this subtree needs — not a copy of its tests or targets. -->

- **What it proves.** That every SDK sees exactly the contract the Rust types
  define (`just contract-check`, uncached, on every `just check` tier).
- **Depends on.** Nothing (a `type:contract` project may depend only on other
  contracts). Its inputs are this directory, `scripts/gen-contract.sh` and
  `tests/fixtures/contract/`, so a change to any of them selects it and its
  dependents — both SDKs and `skilltest-cli-e2e` — and not every project.

<!-- llmlint: ignore-end[agents_md_durable_and_terse] -->

## Rules

- Never hand-edit a file here or a generated SDK model
  (`sdks/python/skilltest_sdk/_*.py`, `sdks/typescript/src/generated/*`). Change
  the Rust types, run `just gen-contract`, commit everything it rewrites.
- The shape is a **stable contract** the SDKs and their users depend on. A
  breaking change lands behind a `feat!:`/`BREAKING CHANGE` commit so the
  lockstep version moves (never hand-bumped); prefer additive optional fields,
  omitted when empty, so old consumers are unaffected.
- A new SDK language adds its generator invocation and output paths to
  `scripts/gen-contract.sh` (the language's standard JSON-Schema-to-types
  generator, quicktype as the fallback).
