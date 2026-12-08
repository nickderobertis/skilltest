# sdks/typescript-e2e — `@skill-test/sdk-e2e`

Nx project `@skill-test/sdk-e2e` (`type:e2e`, `lang:typescript`): the
TypeScript SDK's journeys through the **built** CLI and the fake provider —
`runSkill`, streaming, code-defined cases, mocks/spies, config overrides, the
real oneharness seam and `scripts/verify-bundled.mjs`. A private bun workspace
package depending on `@skill-test/sdk` (`workspace:*`).

- Run: `just test-e2e` (the affected e2e projects; nx builds `skilltest-cli`
  and the SDK first).
- Tests import the public `@skill-test/sdk` only; `vitest.config.ts` aliases it
  to the SDK's source so its LCOV joins the SDK's own in the root project's
  `coverage-typescript` (95% over the union). The packed `dist` is proven by
  `verify-bundled.test.ts`, `packed-files.test.ts` (what the tarball ships) and
  the release packaging journey.
- A test that needs no CLI belongs in `sdks/typescript/tests`, the fast tier.
