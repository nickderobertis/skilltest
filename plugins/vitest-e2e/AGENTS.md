# plugins/vitest-e2e — `@skill-test/vitest-e2e`

Nx project `@skill-test/vitest-e2e` (`type:e2e`, `lang:typescript`): the
vitest helpers' journeys through the **built** CLI and the fake provider —
discovery, code-defined cases, a failing case's report (a child vitest run over
`tests/failing`), mocks, stub sequences and the SDK re-export. A private bun
workspace package depending on `@skill-test/vitest` (`workspace:*`).

- Run: `just test-e2e` (the affected e2e projects; nx builds `skilltest-cli`,
  the SDK and the plugin first).
- Tests import the public `@skill-test/vitest` only; `vitest.config.ts`
  aliases both packages to source so its LCOV joins the plugin's own in the
  root project's `coverage-typescript` (95% over the union). The child run in
  `tests/failing` resolves the built package, as a consumer would.
  `packed-files.test.ts` packs the plugin as publish.yml does and reads what
  the tarball ships.
