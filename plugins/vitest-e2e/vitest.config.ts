// The plugin's e2e tier: every suite here drives the built CLI through
// `@skill-test/vitest`. Both workspace packages resolve to their source rather
// than `dist` so coverage lands on the lines the repo-level `coverage-typescript`
// merge counts (root project.json). Rooted at the repo so source paths merge
// exactly.
import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const repo = (path: string): string => fileURLToPath(new URL(`../../${path}`, import.meta.url));

export default defineConfig({
  root: repo(""),
  resolve: {
    alias: {
      "@skill-test/sdk": repo("sdks/typescript/src/index.ts"),
      "@skill-test/vitest": repo("plugins/vitest/src/index.ts"),
    },
  },
  test: {
    include: ["plugins/vitest-e2e/tests/**/*.test.ts"],
    coverage: {
      provider: "v8",
      reporter: ["lcovonly"],
      reportsDirectory: "plugins/vitest-e2e/coverage",
      include: ["plugins/vitest/src/**/*.ts"],
    },
  },
});
