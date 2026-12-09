// Config for the *child* vitest run used by selection.test.ts. The case file
// is named `*.selection.mts` so neither the outer suite nor the other child run
// (`failing/`, which takes every `*.case.mts`) collects it.
import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    include: ["**/*.selection.mts"],
  },
});
