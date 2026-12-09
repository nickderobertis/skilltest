/**
 * The mock/spy builders validate and compile at construction, before any run:
 * unbound access is loud, criteria must compile to the hook side, and binding
 * refuses a run that carries no observation channel. No CLI in the loop — the
 * builders running against the built CLI is `@skill-test/sdk-e2e`'s.
 */
import { describe, expect, it } from "vitest";
import type { CaseRun, MockCall } from "../src/generated/report.js";
import {
  anything,
  called,
  contains,
  deny,
  matching,
  SkilltestUsageError,
  spy,
  stub,
  testCase,
} from "../src/index.js";
import { bindMocks, compileDecls } from "../src/mock.js";

function run(mockCalls: CaseRun["mock_calls"]): CaseRun {
  // Only the fields binding reads; the rest of a run is the e2e tier's.
  return { case: "c", platform: "fake", model: "m", mock_calls: mockCalls } as CaseRun;
}

describe("matchers", () => {
  it("refuse criteria that would match everything", () => {
    expect(() => contains("")).toThrow("non-empty needle");
    expect(() => matching("")).toThrow(SkilltestUsageError);
    expect(() => matching(/(?:)/)).toThrow(SkilltestUsageError);
  });
});

describe("spy and mock construction", () => {
  it("needs at least one non-empty criterion", () => {
    expect(() => spy({})).toThrow("at least one criterion");
    expect(() => spy({ where: {} })).toThrow("at least one criterion");
    expect(() => spy({ tool: "" })).toThrow("would match everything");
    expect(() => spy({ contains: "" })).toThrow("would match everything");
    expect(() => spy({ pattern: "" })).toThrow("empty `pattern`");
  });

  it("is loud when read before a run binds it, never zero", () => {
    const lonely = spy({ tool: "bash" });
    expect(() => lonely.calls).toThrow("not bound to a run yet");
    expect(() => lonely.callCount).toThrow(SkilltestUsageError);
  });

  it("refuses to compile a criterion the hook side cannot run", () => {
    const predicate = stub({
      tool: "bash",
      where: { command: (v) => v.includes("x") },
      output: "y",
    });
    expect(() => compileDecls([predicate])).toThrow("cannot be compiled");
    const exists = deny({ tool: "bash", where: { command: anything() }, message: "no" });
    expect(() => compileDecls([exists])).toThrow("cannot be compiled");
  });

  it("refuses a case eval whose where needs a predicate", () => {
    const git = spy({ tool: "bash", name: "git" });
    expect(() =>
      testCase({
        skill: "skills/any",
        input: "go",
        mocks: [git],
        evals: [called(git, { where: { command: (v) => v.startsWith("git") } })],
      }),
    ).toThrow("arbitrary predicates cannot run hook-side");
  });
});

describe("binding", () => {
  it("filters bound calls by any scalar field value", () => {
    const jobs = spy({ tool: "bash" });
    bindMocks(
      [jobs],
      [
        run([
          { tool: "bash", action: "allow", input: { command: "jobctl run", retries: 3 } },
          { tool: "bash", action: "allow", input: { command: "jobctl run", retries: 0 } },
        ]),
      ],
    );
    expect(jobs.callCount).toBe(2);
    expect(jobs.where({ retries: 3 }).callCount).toBe(1);
    expect(jobs.where({ retries: true }).callCount).toBe(0);
  });

  it("gives a where() view none of its parent's name or declared criteria", () => {
    const jobs = spy({ tool: "bash", name: "jobs" });
    const call = {
      tool: "bash",
      action: "allow",
      input: { command: "jobctl run", retries: 3 },
    } satisfies MockCall;
    bindMocks([jobs], [run([call])]);
    const view = jobs.where({ retries: 3 });
    expect(jobs.mockName).toBe("jobs");
    expect(view.mockName).toBeUndefined();
    expect(view.matchSpec()).toEqual({});
    expect(view.caseDecl("view")).toEqual({ name: "view", match: {} });
    // A view rebinds to whatever calls it is handed, as it holds no criteria.
    view.bind([
      {
        ...call,
        tool: "read",
        mock: null,
        platform: "fake",
        model: "m",
        mocked: false,
        command: null,
      },
    ]);
    expect(view.callCount).toBe(1);
  });

  it("refuses a run that reported no mock channel", () => {
    expect(() => bindMocks([spy({ tool: "bash" })], [run(null)])).toThrow(
      "reported no mock/spy observations",
    );
  });
});
