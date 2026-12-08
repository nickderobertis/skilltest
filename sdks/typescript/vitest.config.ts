// The SDK's fast tier: unit tests that need no built CLI. Coverage is written
// as LCOV for the repo-level `coverage-typescript` merge (root project.json),
// which holds the 95% floor over the union with `@skill-test/sdk-e2e`. Rooted at
// the repo so every unit records repo-relative source paths that merge exactly.
import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

export default defineConfig({
  root: fileURLToPath(new URL("../..", import.meta.url)),
  test: {
    include: ["sdks/typescript/tests/**/*.test.ts"],
    coverage: {
      provider: "v8",
      reporter: ["lcovonly"],
      reportsDirectory: "sdks/typescript/coverage",
      include: ["sdks/typescript/src/**/*.ts"],
    },
  },
});
