// The SDK's e2e tier: every suite here drives the built CLI. `@skill-test/sdk`
// resolves to the SDK's source rather than its `dist` so coverage lands on the
// lines the repo-level `coverage-typescript` merge counts (root project.json);
// the packed `dist` itself is proven by verify-bundled.test.ts and the release
// packaging tests. Rooted at the repo so source paths merge exactly.
import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const repo = (path: string): string => fileURLToPath(new URL(`../../${path}`, import.meta.url));

export default defineConfig({
  root: repo(""),
  resolve: {
    alias: { "@skill-test/sdk": repo("sdks/typescript/src/index.ts") },
  },
  test: {
    include: ["sdks/typescript-e2e/tests/**/*.test.ts"],
    coverage: {
      provider: "v8",
      reporter: ["lcovonly"],
      reportsDirectory: "sdks/typescript-e2e/coverage",
      include: ["sdks/typescript/src/**/*.ts"],
    },
  },
});
