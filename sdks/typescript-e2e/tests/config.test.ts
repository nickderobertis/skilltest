import { execFileSync, spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { type ConfigOverrides, runSkill, SkilltestUsageError, streamSkill } from "@skill-test/sdk";
import { expect, it } from "vitest";
import { caseFile, FAKE_PROVIDER, FIXTURES, REPO_ROOT, SKILLTEST_BIN } from "./helpers.js";

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** One schema leaf: its dotted path, a specimen value, and the context each prefix needs. */
type SurfaceRow = [string, unknown, Record<string, Record<string, unknown>>];

function surfaceRows(json: string): SurfaceRow[] {
  const rows: unknown = JSON.parse(json);
  if (!Array.isArray(rows)) throw new Error("config_surfaces.py did not print a JSON array");
  return rows.map((row: unknown): SurfaceRow => {
    if (!Array.isArray(row) || typeof row[0] !== "string" || !isRecord(row[2])) {
      throw new Error(`config_surfaces.py printed a malformed row: ${JSON.stringify(row)}`);
    }
    const contexts: Record<string, Record<string, unknown>> = {};
    for (const [prefix, context] of Object.entries(row[2])) {
      if (!isRecord(context)) {
        throw new Error(`config_surfaces.py printed a non-object context for ${row[0]}`);
      }
      contexts[prefix] = context;
    }
    return [row[0], row[1], contexts];
  });
}

function stringArray(json: string, what: string): string[] {
  const value: unknown = JSON.parse(json);
  if (!Array.isArray(value) || !value.every((item) => typeof item === "string")) {
    throw new Error(`${what} is not a JSON array of strings: ${json}`);
  }
  return value;
}

it("reaches every schema leaf through generated partial types and the public SDK", async () => {
  const scratch = mkdtempSync(join(tmpdir(), "skilltest-config-ts-"));
  const oldProvider = process.env.SKILLTEST_PROVIDER;
  const oldOneharness = process.env.SKILLTEST_ONEHARNESS_BIN;
  Reflect.deleteProperty(process.env, "SKILLTEST_PROVIDER");
  try {
    // llmlint: ignore-block[e2e_not_mocked] A wire-format stub of `oneharness`, a separately published CLI, not a reproduction of it: it tests the SDK's own handling of that output through the real built CLI. The real binary is proven by crates/skilltest-oneharness-e2e (`just test-oneharness`) and ci.yml's `live-*` jobs.
    const boundary = join(scratch, "oneharness");
    writeFileSync(
      boundary,
      `#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' '{"results":[{"status":"ok","text":"hello"}]}'\n`,
    );
    chmodSync(boundary, 0o755);
    // llmlint: ignore-end[e2e_not_mocked]
    // One wrapper per leaf, each recording the argv it was given into its own
    // file, so the leaves run side by side instead of one process at a time.
    const captureWrapper = (index: number): { wrapper: string; capture: string } => {
      const capture = join(scratch, `argv-${index}.json`);
      const wrapper = join(scratch, `capture-cli-${index}`);
      writeFileSync(
        wrapper,
        `#!/usr/bin/env node
const fs = require("node:fs");
const child = require("node:child_process");
fs.writeFileSync(${JSON.stringify(capture)}, JSON.stringify(process.argv.slice(2)));
const result = child.spawnSync(process.env.SDK_REAL_CLI, process.argv.slice(2), {stdio:"inherit"});
process.exit(result.status ?? 3);
`,
      );
      chmodSync(wrapper, 0o755);
      return { wrapper, capture };
    };
    process.env.SDK_REAL_CLI = SKILLTEST_BIN;
    process.env.SKILLTEST_ONEHARNESS_BIN = boundary;

    const casePath = join(scratch, "case.json");
    writeFileSync(
      casePath,
      JSON.stringify({
        skill: join(FIXTURES, "skills/greeter"),
        input: "hello",
        mocks: [{ name: "probe", match: { tool: "never" } }],
        evals: [{ type: "not_called", mock: "probe" }],
      }),
    );
    const rows = surfaceRows(
      execFileSync(
        "python3",
        [
          join(FIXTURES, "contract/config_surfaces.py"),
          join(REPO_ROOT, "schemas/config.schema.json"),
        ],
        { encoding: "utf8" },
      ),
    );
    const literals: string[] = [];
    const leaves: { path: string; payload: Record<string, unknown> }[] = [];
    for (const [path, specimen, contexts] of rows) {
      let value = specimen;
      // Schema fixtures guarantee an object provider and nonempty property paths.
      // Each cursor is initialized as an object before the assertions below.
      const payload: Record<string, unknown> = {
        provider: { kind: "oneharness", bin: boundary, history: false },
      };
      for (const [prefix, context] of Object.entries(contexts)) {
        if (!prefix) continue;
        let cursor = payload;
        const parts = prefix.split(".");
        for (const part of parts.slice(0, -1)) {
          cursor[part] ??= {};
          cursor = cursor[part] as Record<string, unknown>;
        }
        cursor[parts.at(-1) as string] = { ...context };
      }
      const provider = payload.provider as Record<string, unknown>;
      if (provider.kind === "command") provider.command = [FAKE_PROVIDER];
      else provider.bin = boundary;
      if (path === "provider.bin") value = boundary;
      if (path === "provider.command") value = [FAKE_PROVIDER];
      if (path === "models" || path === "platforms") value = ["surface"];
      let cursor = payload;
      const parts = path.split(".");
      for (const part of parts.slice(0, -1)) {
        cursor[part] ??= {};
        cursor = cursor[part] as Record<string, unknown>;
      }
      cursor[parts.at(-1) as string] = value;
      literals.push(
        `const example${literals.length}: ConfigOverrides = ${JSON.stringify(payload)};`,
      );
      leaves.push({ path, payload });
    }
    await Promise.all(
      leaves.map(async ({ path, payload }, index) => {
        const { wrapper, capture } = captureWrapper(index);
        // The payload comes from Config schema specimens; generated object literals
        // below type-check this same payload, and the real CLI validates it at runtime.
        expect(
          (await runSkill(casePath, { bin: wrapper, configOverrides: payload as ConfigOverrides }))
            .passed,
          path,
        ).toBe(true);
        const captured = stringArray(readFileSync(capture, "utf8"), "the captured CLI argv");
        const delivered: Record<string, unknown> = {};
        for (let index = 0; index < captured.length; index++) {
          if (captured[index] !== "--set") continue;
          const assignment = captured[index + 1];
          if (!assignment) throw new Error("--set has no value");
          const boundary = assignment.indexOf("=");
          delivered[assignment.slice(0, boundary)] = JSON.parse(assignment.slice(boundary + 1));
        }
        expect(delivered, path).toEqual(payload);
        // The wrapper runs the real CLI; success proves the names are accepted.
        // The argv equality above proves SDK delivery. Core's differing-value
        // leaf suite separately proves application by the resolver.
      }),
    );
    // Compile real object literals, so a missing generated leaf fails the test
    // even though TypeScript types disappear at runtime.
    const proof = join(scratch, "proof.ts");
    writeFileSync(
      proof,
      // The package's public entry, as a consumer resolves it (tsc reads the
      // declarations beside it).
      `import type { ConfigOverrides } from ${JSON.stringify(fileURLToPath(import.meta.resolve("@skill-test/sdk")))};\n${literals.join("\n")}`,
    );
    // TypeScript 7 has no JavaScript compiler API, so the compiler runs as the
    // `tsc` command; its diagnostics are its output.
    const checked = spawnSync(
      "bunx",
      [
        "tsc",
        // The fixture is checked alone, not as part of the SDK's tsconfig project.
        "--ignoreConfig",
        "--strict",
        "--noEmit",
        // This isolated fixture checks generated override literals; the SDK's
        // normal typecheck owns dependency declaration validation.
        "--skipLibCheck",
        "--target",
        "es2022",
        "--module",
        "nodenext",
        "--moduleResolution",
        "nodenext",
        proof,
      ],
      { cwd: join(REPO_ROOT, "sdks/typescript"), encoding: "utf8" },
    );
    expect(`${checked.stdout}${checked.stderr}`.trim()).toBe("");
    expect(checked.status).toBe(0);
  } finally {
    if (oldProvider !== undefined) process.env.SKILLTEST_PROVIDER = oldProvider;
    Reflect.deleteProperty(process.env, "SDK_REAL_CLI");
    if (oldOneharness !== undefined) process.env.SKILLTEST_ONEHARNESS_BIN = oldOneharness;
    else Reflect.deleteProperty(process.env, "SKILLTEST_ONEHARNESS_BIN");
    rmSync(scratch, { recursive: true, force: true });
  }
});

it("omits undefined overrides and preserves file settings in both run modes", async () => {
  const scratch = mkdtempSync(join(tmpdir(), "skilltest-undefined-ts-"));
  try {
    const config = join(scratch, "config.json");
    writeFileSync(config, JSON.stringify({ models: ["file-model"] }));
    const options = { config, configOverrides: { models: undefined } };
    const report = await runSkill(caseFile("greet_pass.yaml"), options);
    expect(report.passed).toBe(true);
    expect(report.runs.map((run) => run.model)).toEqual(["file-model"]);
    const stream = streamSkill(caseFile("greet_pass.yaml"), options);
    for await (const _event of stream) {
      /* Drain to the terminal report. */
    }
    expect(stream.report?.passed).toBe(true);
    expect(stream.report?.runs.map((run) => run.model)).toEqual(["file-model"]);
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});

it("shares overrides across buffered and streaming calls and retains zero", async () => {
  const configOverrides: ConfigOverrides = { spy: false, mocks: [], judge: null, max_turns: 2 };
  expect((await runSkill(caseFile("greet_pass.yaml"), { configOverrides })).passed).toBe(true);
  const stream = streamSkill(caseFile("greet_pass.yaml"), { configOverrides });
  for await (const _event of stream) {
    /* The terminal report arrives only after this event stream drains. */
  }
  expect(stream.report?.passed).toBe(true);
  await expect(
    runSkill(caseFile("greet_pass.yaml"), { configOverrides: { max_turns: 0 } }),
  ).rejects.toBeInstanceOf(SkilltestUsageError);
});

// llmlint: ignore-block[shell_test_tiers_stay_split] Hermetic, so it stays in this project's tier: the judge endpoint is a loopback HTTP server the test starts, and the CLI's own curl call to it is the boundary under test.
it("routes API judge overrides through HTTP in both run modes", async () => {
  const requests: { model: string; response_format?: unknown }[] = [];
  const server = createServer((request, response) => {
    let body = "";
    request.on("data", (chunk) => {
      body += chunk;
    });
    request.on("end", () => {
      expect(request.url).toBe("/judge");
      expect(request.headers.authorization).toBe("Bearer fixture-key");
      const judgeRequest: unknown = JSON.parse(body);
      if (!isRecord(judgeRequest) || typeof judgeRequest.model !== "string") {
        throw new Error(`the judge request carries no string model: ${body}`);
      }
      requests.push({
        model: judgeRequest.model,
        response_format: judgeRequest.response_format,
      });
      response.setHeader("Content-Type", "application/json");
      response.end(
        JSON.stringify({
          choices: [
            {
              message: {
                content: '{"value":false} reconsider {"value":true,"reason":"revised API verdict"}',
              },
            },
          ],
          usage: { prompt_tokens: 11, completion_tokens: 2 },
        }),
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("HTTP boundary has no port");
  process.env.CONFIG_TEST_API_KEY = "fixture-key";
  const configOverrides: ConfigOverrides = {
    judge: {
      kind: "api",
      vendor: "openai",
      api_key_env: "CONFIG_TEST_API_KEY",
      base_url: `http://127.0.0.1:${address.port}/judge`,
      timeout_secs: 10,
      curl_bin: "curl",
      strict_json: false,
    },
    judge_model: "ts-api-model",
  };
  try {
    const report = await runSkill(caseFile("greet_pass.yaml"), { configOverrides });
    expect(report.passed).toBe(true);
    expect(report.runs[0]?.usage?.input_tokens).toBe(22);
    const stream = streamSkill(caseFile("greet_pass.yaml"), { configOverrides });
    for await (const _event of stream) {
      /* The terminal report arrives only after this event stream drains. */
    }
    expect(stream.report?.passed).toBe(true);
    expect(requests).toHaveLength(4);
    expect(
      requests.every(
        (request) => request.model === "ts-api-model" && request.response_format === undefined,
      ),
    ).toBe(true);
    const fallback = await runSkill(caseFile("greet_pass.yaml"), {
      configOverrides,
      models: ["fallback-model"],
      judgeModel: "",
    });
    expect(fallback.passed).toBe(true);
    expect(requests.slice(4).map((request) => request.model)).toEqual([
      "fallback-model",
      "fallback-model",
    ]);
  } finally {
    Reflect.deleteProperty(process.env, "CONFIG_TEST_API_KEY");
    await new Promise<void>((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
  }
});
// llmlint: ignore-end[shell_test_tiers_stay_split]
