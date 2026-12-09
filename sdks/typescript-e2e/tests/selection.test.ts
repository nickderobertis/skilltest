/**
 * Selection cases through the TypeScript SDK, driven through the built binary
 * + fake provider: a case with a `workspace` and an `invoked()` eval reports
 * whether the agent picked the skill under test on its own.
 */
import { join } from "node:path";
import {
  describeFailures,
  invoked,
  runSkill,
  SkilltestProviderError,
  SkilltestUsageError,
  type TestCaseInput,
  testCase,
} from "@skill-test/sdk";
import { beforeAll, describe, expect, it } from "vitest";
import { FIXTURES, requireBinaries, selectionWorkspace } from "./helpers.js";

beforeAll(() => {
  requireBinaries();
});

function schedulerCase(prompt: string, options: { workspace?: boolean } = {}): TestCaseInput {
  const workspace = selectionWorkspace();
  return testCase({
    skill: join(workspace, ".claude", "skills", "scheduler"),
    ...(options.workspace !== false && { workspace }),
    input: prompt,
    evals: [invoked()],
  });
}

describe("selection cases", () => {
  it("passes when the skill under test is invoked", async () => {
    const report = await runSkill(schedulerCase("Please book a visit for Mr. Okafor."));
    expect(report.passed, describeFailures(report)).toBe(true);
    expect(report.runs[0]?.evals[0]?.detail).toEqual({
      kind: "invoked",
      skill: "scheduler",
      invoked: true,
      skills_invoked: ["scheduler"],
    });
  });

  it("fails and lists what was invoked when another skill is", async () => {
    const report = await runSkill(schedulerCase("Please remind Mr. Okafor about his visit."));
    expect(report.passed).toBe(false);
    expect(report.runs[0]?.evals[0]?.detail).toEqual({
      kind: "invoked",
      skill: "scheduler",
      invoked: false,
      skills_invoked: ["reminders"],
    });
    expect(describeFailures(report)).toContain(
      "invoked: `scheduler` not invoked; the agent invoked `reminders` instead",
    );
  });

  it("raises a provider error when the platform reports no invocations", async () => {
    const run = runSkill(schedulerCase("This prompt is unreported by the platform."));
    await expect(run).rejects.toBeInstanceOf(SkilltestProviderError);
    await expect(run).rejects.toThrow(/did not report which skills/);
  });

  it("refuses invoked on a case without a workspace as a usage error", async () => {
    const run = runSkill(schedulerCase("Please book a visit.", { workspace: false }));
    await expect(run).rejects.toBeInstanceOf(SkilltestUsageError);
    await expect(run).rejects.toThrow(/`invoked` eval but no `workspace`/);
  });

  it("runs a YAML selection case", async () => {
    const report = await runSkill(join(FIXTURES, "selection", "cases", "books_visit.yaml"));
    expect(report.passed, describeFailures(report)).toBe(true);
  });
});
