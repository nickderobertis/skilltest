// Run by the child vitest in selection.test.ts: four prompts over one
// selection workspace, the last of which makes the agent pick the other skill.
import { join } from "node:path";
import { invoked, skillTest, testCase } from "@skill-test/vitest";
import { requireBinaries, selectionWorkspace } from "../helpers.js";

requireBinaries();
const workspace = selectionWorkspace();

for (const prompt of [
  "Can you book Mr. Okafor in for a check-up?",
  "Mrs. Lindqvist needs to reschedule her 3pm.",
  "Is there an appointment free this week?",
  "Please remind Mr. Okafor about tomorrow's visit.",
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
