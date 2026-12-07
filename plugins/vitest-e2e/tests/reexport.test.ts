import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
// One dependency is enough for a vitest suite: the SDK's code-level API is
// re-exported straight from @skill-test/vitest.
import {
  assistantText,
  boolean,
  called,
  describeFailures,
  numeric,
  runSkill,
  SkilltestProviderError,
  SkilltestTimeoutError,
  streamSkill,
  stub,
  testCase,
  toolCalls,
  user,
} from "@skill-test/vitest";
import { assert, beforeAll, expect, it } from "vitest";
import { caseFile, requireBinaries, skillDir } from "./helpers.js";

beforeAll(() => {
  requireBinaries();
});

it("re-exports the SDK API and runs end-to-end", async () => {
  const report = await runSkill(caseFile("greet_pass.yaml"));
  expect(report.passed, describeFailures(report)).toBe(true);
  const run = report.runs[0];
  expect(run).toBeDefined();
  if (!run) return;
  expect(assistantText(run.transcript)).toContain("Dr. Smith");
});

it("re-exports the full code-defined case surface", async () => {
  // Every case builder rides the one-dependency re-export: a multi-turn case
  // with a named mock, judge evals, and a deterministic call eval, defined
  // entirely in code and run through the plugin's exports.
  const push = stub({
    pattern: /git push( --force)?\b/,
    output: "Everything up-to-date",
    name: "push",
  });
  const report = await runSkill(
    testCase({
      skill: skillDir("greeter"),
      input: "I'd like to confirm my appointment, please.",
      user: user("You are a terse patient.\nsay: Yes, please go ahead.", {
        doneWhen: "the conversation has reached turns>=2",
        maxTurns: 4,
      }),
      evals: [
        boolean("the assistant confirmed the appointment (`confirmed`)"),
        numeric("mentions `confirmed`", { min: 0, max: 10, threshold: 5, comparator: ">" }),
      ],
    }),
  );
  expect(report.passed, describeFailures(report)).toBe(true);
  expect(report.runs[0]?.turns).toBe(2);

  const deploy = await runSkill(
    testCase({
      skill: skillDir("deployer"),
      input: "Deploy the app",
      mocks: [push],
      evals: [called("push", { times: 1 })],
    }),
  );
  expect(deploy.passed, describeFailures(deploy)).toBe(true);
  expect(push.callCount).toBe(1);
});

it("re-exports the tool-event and streaming surfaces", async () => {
  const report = await runSkill(caseFile("tool_events.yaml"));
  const run = report.runs[0];
  expect(run).toBeDefined();
  if (!run) return;
  expect(toolCalls(run.transcript).map((c) => c.name)).toEqual(["edit_file", "bash"]);

  const names: (string | null | undefined)[] = [];
  for await (const ev of streamSkill(caseFile("tool_events.yaml"))) {
    names.push(ev.event.name);
  }
  expect(names).toEqual(["edit_file", "bash"]);
});

it("re-exports the kind-specific provider error and throws it", async () => {
  // A plugin user can `catch (e) { if (e instanceof SkilltestTimeoutError) }`
  // without importing the SDK: the error surface rides the one-dependency
  // re-export, and a provider failure through the plugin's runSkill throws it.
  const dir = mkdtempSync(join(tmpdir(), "skilltest-vitest-err-"));
  // llmlint: ignore-block[e2e_not_mocked] A wire-format stub of `oneharness`, a separately published CLI, not a reproduction of it: it tests the SDK's own handling of that output through the real built CLI. The real binary is proven by crates/skilltest-oneharness-e2e (`just test-oneharness`) and ci.yml's `live-*` jobs.
  const oh = join(dir, "oneharness");
  writeFileSync(
    oh,
    `#!/bin/sh\ncat >/dev/null\nprintf '%s' '{"results":[{"status":"timeout","stderr":"deadline"}]}'\n`,
  );
  chmodSync(oh, 0o755);
  // llmlint: ignore-end[e2e_not_mocked]
  const config = join(dir, "skilltest.yaml");
  writeFileSync(
    config,
    `provider:\n  kind: oneharness\n  bin: ${oh}\n  judge_harness: claude-code\n  timeout_secs: 5\nplatforms: [claude-code]\nmodels: [sonnet]\n`,
  );
  const savedProvider = process.env.SKILLTEST_PROVIDER;
  delete process.env.SKILLTEST_PROVIDER;
  try {
    let caught: unknown;
    await runSkill(caseFile("greet_pass.yaml"), { config }).catch((err) => {
      caught = err;
    });
    expect(caught).toBeInstanceOf(SkilltestProviderError);
    assert(
      caught instanceof SkilltestTimeoutError,
      `expected a SkilltestTimeoutError, got ${String(caught)}`,
    );
    expect(caught.kind).toBe("timeout");
  } finally {
    if (savedProvider !== undefined) process.env.SKILLTEST_PROVIDER = savedProvider;
    rmSync(dir, { recursive: true, force: true });
  }
});
