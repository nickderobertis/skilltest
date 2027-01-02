# Changelog

## [0.17.4](https://github.com/nickderobertis/skilltest/compare/v0.17.3...v0.17.4) - 2027-01-02

### Bug Fixes

- *(deps)* move to oneharness 0.44, whose command-line contract skilltest drives is unchanged ([#159](https://github.com/nickderobertis/skilltest/pull/159))

## [0.17.3](https://github.com/nickderobertis/skilltest/compare/v0.17.2...v0.17.3) - 2026-12-26

### Bug Fixes

- *(deps)* move to oneharness 0.42, whose command-line contract skilltest drives is unchanged ([#157](https://github.com/nickderobertis/skilltest/pull/157))

## [0.17.2](https://github.com/nickderobertis/skilltest/compare/v0.17.1...v0.17.2) - 2026-12-24

### Bug Fixes

- *(deps)* move to oneharness 0.41, whose command-line contract skilltest drives is unchanged ([#151](https://github.com/nickderobertis/skilltest/pull/151))

## [0.17.1](https://github.com/nickderobertis/skilltest/compare/v0.17.0...v0.17.1) - 2026-12-13

### Bug Fixes

- *(deps)* accept oneharness-cli 0.40, whose command-line contract is unchanged ([#142](https://github.com/nickderobertis/skilltest/pull/142))

## [0.17.0](https://github.com/nickderobertis/skilltest/compare/v0.16.1...v0.17.0) - 2026-12-12

### Features

- *(oneharness)* accept the oneharness release that refuses a domain read from outside the domain ([#133](https://github.com/nickderobertis/skilltest/pull/133))

## [0.16.1](https://github.com/nickderobertis/skilltest/compare/v0.16.0...v0.16.1) - 2026-12-12

### Bug Fixes

- *(deps)* target oneharness 0.38.2 across the installer, recipe and both SDKs ([#135](https://github.com/nickderobertis/skilltest/pull/135))

## [0.16.0](https://github.com/nickderobertis/skilltest/compare/v0.15.0...v0.16.0) - 2026-12-09

### Features

- *(oneharness)* run cases as a sealed agent on the oneharness release that carries confidentiality domains ([#125](https://github.com/nickderobertis/skilltest/pull/125))

## [0.15.0](https://github.com/nickderobertis/skilltest/compare/v0.14.0...v0.15.0) - 2026-12-09

### Features

- [**breaking**] run a selection case in a caller-prepared workspace folder with `workspace_in_place` ([#121](https://github.com/nickderobertis/skilltest/pull/121))

## [0.14.0](https://github.com/nickderobertis/skilltest/compare/v0.13.1...v0.14.0) - 2026-12-09

### Features

- [**breaking**] test whether an agent selects a skill on its own from a workspace folder ([#115](https://github.com/nickderobertis/skilltest/pull/115))

## [0.13.1](https://github.com/nickderobertis/skilltest/compare/v0.13.0...v0.13.1) - 2026-12-09

### Bug Fixes

- clear skilltest's whole-repository judged lint findings without changing a public contract ([#114](https://github.com/nickderobertis/skilltest/pull/114))
- *(live)* resolve the codex mock phase's canned-output judging failure ([#90](https://github.com/nickderobertis/skilltest/pull/90))
- *(judge)* give both judge backends the recorded tool calls and outputs ([#100](https://github.com/nickderobertis/skilltest/pull/100))

### Build System

- align skilltest's tooling with the create-repo v1.61.3 baseline ([#108](https://github.com/nickderobertis/skilltest/pull/108))

## [0.13.0](https://github.com/nickderobertis/skilltest/compare/v0.12.2...v0.13.0) (2026-10-13)

### ⚠ BREAKING CHANGES

* unify configuration surfaces and constrain oneharness judging (#85)
* **core:** ** `skilltest_core::Error::Yaml` replaces `source:
serde_yaml::Error` with `message: String`, retaining `path` and the
`invalid YAML in <path>: …` display. Consumers matching or constructing
this variant must update; the parser error is no longer available
through the error source chain.

The minimum supported Rust version rises from 1.82 to 1.89; the pinned
toolchain is unchanged.

Co-authored-by: nick <nick@U-17UN402ICR95C.workspaces.hellopatient.internal>

### Features

* **core:** read YAML with serde-saphyr and carry YAML errors as skilltest's own message ([#82](https://github.com/nickderobertis/skilltest/issues/82)) ([d9e5a80](https://github.com/nickderobertis/skilltest/commit/d9e5a80acb7c95ebea60bfc06d521fa7956a15a8))
* unify configuration surfaces and constrain oneharness judging ([#85](https://github.com/nickderobertis/skilltest/issues/85)) ([b36acc0](https://github.com/nickderobertis/skilltest/commit/b36acc0c4df554787803d48832890734c48dd753)), closes [docs/schema.md#config-file-skilltestyaml](https://github.com/docs/schema.md/issues/config-file-skilltestyaml)

### Bug Fixes

* **hooks:** remove CI-duplicated pre-push checks ([#79](https://github.com/nickderobertis/skilltest/issues/79)) ([b692322](https://github.com/nickderobertis/skilltest/commit/b6923228896466bc4afcede4aaa1372382064df0))

### Performance

* **build:** drop dev and test debuginfo; ignore RUSTSEC-2024-0449 until the YAML crate is replaced ([#75](https://github.com/nickderobertis/skilltest/issues/75)) ([fb9258d](https://github.com/nickderobertis/skilltest/commit/fb9258de4b9a2424b68b5358012c2da8ba379fb1))

## [0.12.2](https://github.com/nickderobertis/skilltest/compare/v0.12.1...v0.12.2) (2026-10-07)

### Bug Fixes

* **e2e:** justify the deterministic tier's fake provider for the judged lint ([#68](https://github.com/nickderobertis/skilltest/issues/68)) ([23cf804](https://github.com/nickderobertis/skilltest/commit/23cf804d9a4c21e1ac3d8d1b0b922ef890212bb4))

## [0.12.1](https://github.com/nickderobertis/skilltest/compare/v0.12.0...v0.12.1) (2026-10-07)

### Bug Fixes

* **release:** publish Windows binaries, platform SDK wheels and npm packages ([#66](https://github.com/nickderobertis/skilltest/issues/66)) ([9487158](https://github.com/nickderobertis/skilltest/commit/9487158d173ccf1ce9d8e66de79975f69efa1d5c)), closes [#63](https://github.com/nickderobertis/skilltest/issues/63)

## [0.12.0](https://github.com/nickderobertis/skilltest/compare/v0.11.2...v0.12.0) (2026-10-03)

### Features

* **mocks:** answer successive matching calls with ordered stub responses ([#60](https://github.com/nickderobertis/skilltest/issues/60)) ([048f54a](https://github.com/nickderobertis/skilltest/commit/048f54a18089fc1dfe0f211d3101196851967fcd))

## [0.11.2](https://github.com/nickderobertis/skilltest/compare/v0.11.1...v0.11.2) (2026-09-29)

### Bug Fixes

* **provider:** ask oneharness for its NDJSON stream with an explicit --format json ([#54](https://github.com/nickderobertis/skilltest/issues/54)) ([ef48bef](https://github.com/nickderobertis/skilltest/commit/ef48bef537de8369fc768c6edc21d0127ae310cb))

## [0.11.1](https://github.com/nickderobertis/skilltest/compare/v0.11.0...v0.11.1) (2026-09-22)

### Build System

* **python:** put the SDK and the pytest plugin in one uv workspace ([#52](https://github.com/nickderobertis/skilltest/issues/52)) ([d953a33](https://github.com/nickderobertis/skilltest/commit/d953a33c40ac20a3d442ee70c0f98a76c519391e))

## [0.11.0](https://github.com/nickderobertis/skilltest/compare/v0.10.3...v0.11.0) (2026-09-21)

### Features

* **oneharness:** bring the SDKs and the provider onto the current oneharness release ([#48](https://github.com/nickderobertis/skilltest/issues/48)) ([096b2c4](https://github.com/nickderobertis/skilltest/commit/096b2c4f38878ebaecc07d347a9ce529c1983b4a))

## [0.10.3](https://github.com/nickderobertis/skilltest/compare/v0.10.2...v0.10.3) (2026-09-20)

### Build System

* **cargo:** line-table debuginfo for dev and one target dir per clone ([#46](https://github.com/nickderobertis/skilltest/issues/46)) ([e47f2e7](https://github.com/nickderobertis/skilltest/commit/e47f2e7f46169878b50eb09776e1b1c4abdffb1a))

## [0.10.2](https://github.com/nickderobertis/skilltest/compare/v0.10.1...v0.10.2) (2026-09-18)

### Bug Fixes

* **lint:** load the Bash rules and the renamed project-graph plugin in llmlint.yml ([#44](https://github.com/nickderobertis/skilltest/issues/44)) ([6ae0d41](https://github.com/nickderobertis/skilltest/commit/6ae0d4140b9ec51b12c094c30c8bbba4c4a9068f)), closes [#39](https://github.com/nickderobertis/skilltest/issues/39) [#38](https://github.com/nickderobertis/skilltest/issues/38)

## [0.10.1](https://github.com/nickderobertis/skilltest/compare/v0.10.0...v0.10.1) (2026-09-17)

### Bug Fixes

* **sdk:** ship py.typed in the skilltest-sdk and skilltest-pytest wheels ([#37](https://github.com/nickderobertis/skilltest/issues/37)) ([e313356](https://github.com/nickderobertis/skilltest/commit/e313356ccf893a3c5bd15678a7243f31d0cc2db2))

## [0.10.0](https://github.com/nickderobertis/skilltest/compare/v0.9.0...v0.10.0) (2026-07-07)

### Features

* bundle oneharness with the SDKs via the oneharness-cli dependency ([#30](https://github.com/nickderobertis/skilltest/issues/30)) ([5f8ef73](https://github.com/nickderobertis/skilltest/commit/5f8ef73dcb5d4290e3c133ec86c3b27cbfffe249))

## [0.9.0](https://github.com/nickderobertis/skilltest/compare/v0.8.0...v0.9.0) (2026-07-07)

### Features

* record oneharness run history and surface a per-run review command ([#29](https://github.com/nickderobertis/skilltest/issues/29)) ([49afc94](https://github.com/nickderobertis/skilltest/commit/49afc94dc0c253dcab46293ad73a91447443a1f0))

### Documentation

* **screenshots:** add terminal screenshot + diffing (screencomp) setup ([#28](https://github.com/nickderobertis/skilltest/issues/28)) ([8d1854d](https://github.com/nickderobertis/skilltest/commit/8d1854ddc42ca92027136340d321b100518da065))

## [0.8.0](https://github.com/nickderobertis/skilltest/compare/v0.7.0...v0.8.0) (2026-07-07)

### ⚠ BREAKING CHANGES

* skilltest-core's Error::Provider.kind is now Option<ProviderErrorKind> (was Option<String>) and Error::provider_classified takes a ProviderErrorKind. The JSON output contract is only extended, so SDK/plugin consumers are unaffected.

### Features

* structured provider errors with a classified kind across the CLI and SDKs ([#27](https://github.com/nickderobertis/skilltest/issues/27)) ([6ae7a1f](https://github.com/nickderobertis/skilltest/commit/6ae7a1f69cd92aabb070cc29de0940f48086a730))

## [0.7.0](https://github.com/nickderobertis/skilltest/compare/v0.6.0...v0.7.0) (2026-07-07)

### Features

* reference mocks/spies by object in called/not_called evals ([#26](https://github.com/nickderobertis/skilltest/issues/26)) ([8da0bc1](https://github.com/nickderobertis/skilltest/commit/8da0bc1a0f95ffd07447e342ae8187dac7ccac03))

## [0.6.0](https://github.com/nickderobertis/skilltest/compare/v0.5.0...v0.6.0) (2026-07-07)

### Features

* define full test cases in code via the SDKs and plugins ([#25](https://github.com/nickderobertis/skilltest/issues/25)) ([67208ca](https://github.com/nickderobertis/skilltest/commit/67208cad386a3ae87a1c8a194678514d40ba5fe7))

## [0.5.0](https://github.com/nickderobertis/skilltest/compare/v0.4.0...v0.5.0) (2026-07-06)

### Features

* tool mocking and spying — stub/deny/rewrite/spy across YAML, SDKs, and plugins ([#24](https://github.com/nickderobertis/skilltest/issues/24)) ([1902b42](https://github.com/nickderobertis/skilltest/commit/1902b42c3b9fefde3b232f1f206fb089ae1e1207))

### Documentation

* document tool events + streaming API in the READMEs ([#23](https://github.com/nickderobertis/skilltest/issues/23)) ([60733ab](https://github.com/nickderobertis/skilltest/commit/60733ab556459f6ec0c80750cdecca838eb755b3))

## [0.4.0](https://github.com/nickderobertis/skilltest/compare/v0.3.0...v0.4.0) (2026-07-06)

### ⚠ BREAKING CHANGES

* skilltest now targets oneharness v0.3.6 and passes no --mode, so oneharness's normalized default approval mode applies (v0.3.0+) instead of pre-0.3 allow-everything. Set ONEHARNESS_MODE=bypass via oneharness config to restore the prior behavior.

### Features

* normalized tool events + opt-in streaming API (oneharness v0.3.6) ([#22](https://github.com/nickderobertis/skilltest/issues/22)) ([1a2fb6b](https://github.com/nickderobertis/skilltest/commit/1a2fb6b2ce525885fed20306a8526a20be99861d))

## [0.3.0](https://github.com/nickderobertis/skilltest/compare/v0.2.2...v0.3.0) (2026-06-12)

### Features

* direct-API judge backend (Anthropic + OpenAI) with strict JSON ([#17](https://github.com/nickderobertis/skilltest/issues/17)) ([2a22269](https://github.com/nickderobertis/skilltest/commit/2a22269b5d50e81a904f27254f8143591af9740b))

## [0.2.2](https://github.com/nickderobertis/skilltest/compare/v0.2.1...v0.2.2) (2026-06-12)

### Bug Fixes

* commit the platform package version bumps on release ([#18](https://github.com/nickderobertis/skilltest/issues/18)) ([572744a](https://github.com/nickderobertis/skilltest/commit/572744a4c54d12bc32867767d107d3780a9e55dd))

## [0.2.1](https://github.com/nickderobertis/skilltest/compare/v0.2.0...v0.2.1) (2026-06-12)

### Bug Fixes

* absolutize out-dir in the python dist scripts ([#16](https://github.com/nickderobertis/skilltest/issues/16)) ([9ca8f47](https://github.com/nickderobertis/skilltest/commit/9ca8f47f1e64ca69af02aac4c6dc6738eb21d489))

## [0.2.0](https://github.com/nickderobertis/skilltest/compare/v0.1.1...v0.2.0) (2026-06-12)

### Features

* bundle the CLI in the SDKs so install needs no separate binary ([#13](https://github.com/nickderobertis/skilltest/issues/13)) ([2f6b0f8](https://github.com/nickderobertis/skilltest/commit/2f6b0f8fc6d19ecde5df74fd019f464e6c3d2d39))

## [0.1.1](https://github.com/nickderobertis/skilltest/compare/v0.1.0...v0.1.1) (2026-06-12)

### Bug Fixes

* publish npm packages under the [@skill-test](https://github.com/skill-test) scope ([#11](https://github.com/nickderobertis/skilltest/issues/11)) ([432e9f1](https://github.com/nickderobertis/skilltest/commit/432e9f1b8b2ee4329a4739559220553cabdd9d5a))

## [0.1.0](https://github.com/nickderobertis/skilltest/compare/v0.0.0...v0.1.0) (2026-06-12)

### Features

* lockstep versioning driven by semantic-release ([#10](https://github.com/nickderobertis/skilltest/issues/10)) ([6fc5253](https://github.com/nickderobertis/skilltest/commit/6fc5253e3c2296c6d6de8b780f8caaf1a5d9e1c2))
