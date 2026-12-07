/**
 * The report conveniences over the generated contract types: the assistant
 * text, the tool calls, and the one-line-per-failed-eval summary an assertion
 * message prints.
 */
import { describe, expect, it } from "vitest";
import type { Report, Transcript } from "../src/generated/report.js";
import { assistantText, describeFailures, toolCalls } from "../src/index.js";

const transcript: Transcript = {
  messages: [
    { role: "user", content: "deploy" },
    {
      role: "assistant",
      content: "Deploying.",
      events: [
        { kind: "tool_call", name: "bash", index: 0 },
        { kind: "tool_result", name: "bash", index: 1 },
      ],
    },
    { role: "assistant", content: "Done." },
  ],
};

function caseRun(name: string, passed: boolean, evals: { passed: boolean; label: string }[]) {
  return {
    case: name,
    platform: "claude-code",
    model: "haiku",
    passed,
    evals: evals.map((e) => ({ ...e, reason: `${e.label} reason` })),
  };
}

describe("report helpers", () => {
  it("joins assistant turns and lists tool calls in order", () => {
    expect(assistantText(transcript)).toBe("Deploying.\nDone.");
    expect(toolCalls(transcript).map((e) => e.kind)).toEqual(["tool_call"]);
  });

  it("describes only the failed evals of failed runs", () => {
    // A partial fixture: describeFailures reads only `runs` and each run's
    // case/platform/model/passed/evals, so the Report's other fields are omitted.
    const report = {
      runs: [
        caseRun("ok", true, [{ passed: true, label: "greets" }]),
        caseRun("bad", false, [
          { passed: true, label: "greets" },
          { passed: false, label: "confirms" },
        ]),
      ],
    } as unknown as Report;
    expect(describeFailures(report)).toBe("bad [claude-code/haiku] confirms: confirms reason");
  });
});
