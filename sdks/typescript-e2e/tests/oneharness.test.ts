// llmlint: ignore-file[shell_test_tiers_stay_split] Hermetic, so it stays in this project's tier: the oneharness it drives is this SDK's own lockfile-pinned oneharness-cli dependency, not a host tool, and the harness behind it is the fake-claude shim, so nothing reaches the network or a model. The skip is a capability check for a checkout whose dependencies are not installed.
/**
 * SDK mock/spy objects through the REAL oneharness binary (the hermetic middle
 * tier, see docs/e2e.md): the fake-claude shim stands in for the harness and
 * executes the ephemerally installed mock hook, so `runSkill({ mocks })` is
 * proven against the real seam — rules compile, `--mocks` delivery, the real
 * `oneharness mock` responder, the spy JSONL, and binding.
 *
 * oneharness ships as the SDK's `oneharness-cli` dependency, so under an
 * installed workspace these run against its native binary for this host
 * (resolved by {@link bundledOneharness}). Still skipped (not failed) when it
 * is not resolvable, e.g. a checkout without `bun install`.
 */
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { contains, matching, runSkill, spy, stub } from "@skill-test/sdk";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import { bundledOneharness, FIXTURES } from "./helpers.js";

const ONEHARNESS_BIN = bundledOneharness();

const OH_FIXTURES = join(FIXTURES, "oneharness");
const CASE = join(OH_FIXTURES, "cases", "spy_plain.yaml");

describe.skipIf(!ONEHARNESS_BIN)("mocks through real oneharness", () => {
  let config: string;
  let savedProvider: string | undefined;

  beforeAll(() => {
    // Drop the fake-provider env default (the config's oneharness provider
    // applies) and route the claude-code harness to the scripted shim.
    savedProvider = process.env.SKILLTEST_PROVIDER;
    delete process.env.SKILLTEST_PROVIDER;
    // llmlint: ignore-block[e2e_not_mocked] The shim doubles only the paid claude-code CLI and the model behind it; the SDK, the built skilltest and the real oneharness (its mock responder and spy file, the seam under test) run as real subprocesses. live/ runs the real harness.
    process.env.ONEHARNESS_BIN_CLAUDE_CODE = join(OH_FIXTURES, "fake-claude.sh");
    // llmlint: ignore-end[e2e_not_mocked]
    const dir = mkdtempSync(join(tmpdir(), "skilltest-oh-ts-"));
    config = join(dir, "skilltest.yaml");
    writeFileSync(
      config,
      [
        "provider:",
        "  kind: oneharness",
        `  bin: ${JSON.stringify(ONEHARNESS_BIN)}`,
        "  judge_harness: claude-code",
        "  timeout_secs: 60",
        "platforms: [claude-code]",
        "models: [fake-model]",
        "judge_model: fake-model",
        "",
      ].join("\n"),
    );
  });

  afterAll(() => {
    if (savedProvider !== undefined) process.env.SKILLTEST_PROVIDER = savedProvider;
    delete process.env.ONEHARNESS_BIN_CLAUDE_CODE;
  });

  test("sdk mocks bind through the real seam", async () => {
    const push = stub({ pattern: /git push( --force)?\b/, output: "Everything up-to-date" });
    const git = spy({ tool: "bash", pattern: /\bgit\b/ });

    const report = await runSkill(CASE, { config, mocks: [push, git] });

    expect(report.passed).toBe(true);
    // The real spy JSONL round-tripped: the stub keeps the ORIGINAL input.
    expect(push.callCount).toBe(1);
    expect(push.calls[0]?.command).toBe("git push origin main");
    expect(push.calls[0]?.mocked).toBe(true);
    expect(git.callCount).toBe(2);
    expect(git.where({ command: matching(/status/) }).called).toBe(true);
    // The canned output reached the (shimmed) model via the real responder's
    // printf rewrite, which the shim executed.
    expect(report.runs[0]?.transcript.messages[1]?.content).toContain("Everything up-to-date");
    expect(report.runs[0]?.usage?.input_tokens ?? 0).toBeGreaterThan(0);
  });

  test("sdk spy-only observes through the real seam", async () => {
    const shell = spy({ tool: "bash" });
    const report = await runSkill(CASE, { config, mocks: [shell] });
    expect(report.passed).toBe(true);
    expect(shell.callCount).toBe(3);
    expect(shell.calls.every((c) => !c.mocked)).toBe(true);
    expect(shell.where({ command: contains("rm -rf") }).callCount).toBe(1);
  });
  test("typed overrides control history and judge models", async () => {
    const dir = mkdtempSync(join(tmpdir(), "skilltest-config-history-"));
    const history = join(dir, "history");
    const log = join(dir, "calls.jsonl");
    process.env.SKILLTEST_BOUNDARY_LOG = log;
    try {
      const report = await runSkill(join(OH_FIXTURES, "../cases/greet_pass.yaml"), {
        config,
        configOverrides: {
          provider: {
            history: true,
            history_dir: history,
            judge: {
              args: [
                "--harness",
                "claude-code",
                "--model",
                "ts-override-judge",
                "--schema-max-retries",
                "0",
              ],
            },
          },
        },
      });
      expect(report.passed).toBe(true);
      expect(report.runs[0]?.history_command).toContain(history);
      const models = readFileSync(log, "utf8")
        .trim()
        .split("\n")
        .map((line) => {
          const call: unknown = JSON.parse(line);
          if (
            typeof call !== "object" ||
            call === null ||
            !("model" in call) ||
            typeof call.model !== "string"
          ) {
            throw new Error(`the fake harness logged a call without a string model: ${line}`);
          }
          return call.model;
        });
      expect(models).toEqual(["fake-model", "ts-override-judge", "ts-override-judge"]);
      const unrecorded = await runSkill(CASE, {
        config,
        configOverrides: { provider: { history: false, history_dir: history } },
      });
      expect(unrecorded.passed).toBe(true);
      expect(unrecorded.runs[0]?.history_command).toBeUndefined();
    } finally {
      Reflect.deleteProperty(process.env, "SKILLTEST_BOUNDARY_LOG");
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
