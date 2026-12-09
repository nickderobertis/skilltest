/**
 * The code-defined case builders compile to the generated case model before
 * any run: object references resolve to the assigned declaration names, and a
 * reference outside the case's own `mocks` is a loud usage error.
 */
import { describe, expect, it } from "vitest";
import { compileCase } from "../src/case.js";
import { boolean, called, invoked, notCalled, runSkill, spy, stub } from "../src/index.js";
import { skillDir } from "./paths.js";

describe("code-defined case builders", () => {
  it("compiles invoked and workspace to the selection-case shape", () => {
    const compiled = compileCase({
      skill: "ws/.claude/skills/scheduler",
      workspace: "ws",
      input: "Book a visit",
      evals: [invoked(), invoked({ name: "picks the scheduler" })],
    });
    expect(compiled).toEqual({
      skill: "ws/.claude/skills/scheduler",
      workspace: "ws",
      input: "Book a visit",
      evals: [{ type: "invoked" }, { type: "invoked", name: "picks the scheduler" }],
    });
    // Absent, `workspace` is omitted: an in-force case's payload is unchanged.
    const plain = compileCase({ skill: "s", input: "hi", evals: [boolean("c")] });
    expect("workspace" in plain).toBe(false);
  });

  it("passes workspace_in_place through and omits it when unset", () => {
    const inPlace = compileCase({
      skill: "ws/.claude/skills/scheduler",
      workspace: "ws",
      workspace_in_place: true,
      input: "Book a visit",
      evals: [invoked()],
    });
    expect(inPlace).toEqual({
      skill: "ws/.claude/skills/scheduler",
      workspace: "ws",
      workspace_in_place: true,
      input: "Book a visit",
      evals: [{ type: "invoked" }],
    });
    // Unset, the key is omitted: an existing selection case's payload is unchanged.
    const copied = compileCase({
      skill: "ws/.claude/skills/scheduler",
      workspace: "ws",
      input: "Book a visit",
      evals: [invoked()],
    });
    expect("workspace_in_place" in copied).toBe(false);
  });

  it("compiles object refs to the assigned declaration names", () => {
    // The compile-level pin for object references: unnamed mocks/spies get
    // the positional auto-name, named ones keep their name, and every
    // referencing eval carries the resolved string.
    const push = stub({ pattern: /git push\b/, output: "ok" });
    const sudo = spy({ contains: "sudo" });
    const net = spy({ contains: "curl", name: "net" });
    const compiled = compileCase({
      skill: "skills/deployer",
      input: "Deploy the app",
      mocks: [push, sudo, net],
      evals: [called(push), notCalled(sudo), notCalled(net)],
    });
    expect(compiled.mocks?.map((m) => m.name)).toEqual(["__case_mock_0", "__case_mock_1", "net"]);
    expect(compiled.evals.map((e) => ("mock" in e ? e.mock : null))).toEqual([
      "__case_mock_0",
      "__case_mock_1",
      "net",
    ]);
  });

  it("throws when an eval references a mock outside the case", async () => {
    // An object reference only resolves against the case's own `mocks` — a
    // forgotten entry must be a loud usage error, never a vacuous pass. The
    // refusal happens while compiling the case, before any binary runs.
    const orphan = spy({ contains: "sudo" });
    await expect(
      runSkill({
        skill: skillDir("deployer"),
        input: "Deploy the app",
        evals: [notCalled(orphan)],
      }),
    ).rejects.toThrowError(/not in this case's `mocks`/);
  });
});
