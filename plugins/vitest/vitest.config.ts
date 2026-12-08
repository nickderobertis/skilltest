// The plugin's fast tier: unit tests that need no built CLI. Coverage is written
// as LCOV for the repo-level `coverage-typescript` merge (root project.json),
// which holds the 95% floor over the union with `@skill-test/vitest-e2e`. Rooted
// at the repo so every unit records repo-relative source paths that merge exactly.
import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

export default defineConfig({
  root: fileURLToPath(new URL("../..", import.meta.url)),
  test: {
    include: ["plugins/vitest/tests/**/*.test.ts"],
    coverage: {
      provider: "v8",
      reporter: ["lcovonly"],
      reportsDirectory: "plugins/vitest/coverage",
      include: ["plugins/vitest/src/**/*.ts"],
    },
  },
});
