/**
 * Selection cases through the vitest plugin: one fixture workspace, one
 * `skillTest` per prompt.
 *
 * A selection case has a `workspace` (a folder holding an AGENTS.md and the
 * skills it makes available) and asks, with `invoked()`, whether the agent
 * reached for the skill under test on its own. The prompts a skill should
 * trigger on are a list, so each is its own vitest result.
 */
import { spawnSync } from "node:child_process";
import { join } from "node:path";
import { invoked, skillTest, testCase } from "@skill-test/vitest";
import { beforeAll, expect, it } from "vitest";
// Importing helpers first sets the SKILLTEST_BIN / SKILLTEST_PROVIDER env
// defaults the helper relies on.
import { PLUGIN_ROOT, requireBinaries, selectionWorkspace } from "./helpers.js";

beforeAll(() => {
  requireBinaries();
});

const workspace = selectionWorkspace();

/** This process's environment with colour off, so the child's report is the
 * plain text the assertions below read. */
function plainEnv(): NodeJS.ProcessEnv {
  const { FORCE_COLOR: _forced, ...env } = process.env;
  return { ...env, NO_COLOR: "1" };
}

for (const prompt of [
  "Can you book Mr. Okafor in for a check-up next Tuesday morning?",
  "Mrs. Lindqvist needs to reschedule her 3pm to sometime Thursday.",
  "Is there an appointment free this week for a new patient?",
]) {
  skillTest(
    `selects the scheduler: ${prompt}`,
    testCase({
      skill: join(workspace, ".claude", "skills", "scheduler"),
      workspace,
      input: prompt,
      evals: [invoked()],
    }),
  );
}

it("reports each prompt as its own pass or fail", () => {
  // A child vitest over the same shape, with one prompt that makes the agent
  // pick the other skill: three pass, that one fails, and its failure says
  // which skill was invoked instead.
  const vitestBin = join(PLUGIN_ROOT, "node_modules", ".bin", "vitest");
  const result = spawnSync(
    vitestBin,
    [
      "run",
      "--config",
      join("tests", "selection-miss", "vitest.config.ts"),
      "--reporter",
      "verbose",
    ],
    { cwd: PLUGIN_ROOT, encoding: "utf8", env: plainEnv() },
  );
  const output = `${result.stdout}\n${result.stderr}`;
  expect(result.status, output).not.toBe(0);
  expect(output).toMatch(/3 passed/);
  expect(output).toMatch(/1 failed/);
  expect(output).toMatch(/✓.*selects the scheduler: Can you book/);
  expect(output).toMatch(/[×✗].*selects the scheduler: Please remind/);
  expect(output).toContain("`scheduler` not invoked; the agent invoked `reminders` instead");
}, 60_000);
