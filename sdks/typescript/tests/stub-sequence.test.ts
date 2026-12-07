/**
 * Ordered stub responses (`stub({ responses })`): how a response list compiles
 * and which ones the builder refuses. Running them through the built CLI is
 * `sdks/typescript-e2e/tests/stub-sequence.test.ts`.
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { SkilltestUsageError, type StubResponseInput, stub } from "../src/index.js";
import { compileDecls, EXIT_CODE_MAX, EXIT_CODE_MIN } from "../src/mock.js";
import { REPO_ROOT } from "./paths.js";

const RESPONSES: StubResponseInput[] = [
  "build-42: queued",
  { output: "build-42: failed (retrying)", exitCode: 1 },
  "build-42: passed",
];

describe("ordered stub responses", () => {
  it("compiles to the YAML sequence form", () => {
    const [decl] = compileDecls([stub({ contains: "jobctl status", responses: RESPONSES })]);
    expect(decl?.stub).toEqual([
      "build-42: queued",
      { output: "build-42: failed (retrying)", exit_code: 1 },
      "build-42: passed",
    ]);
    const [single] = compileDecls([stub({ contains: "git push", output: "ok" })]);
    expect(single?.stub).toEqual({ output: "ok", exit_code: 0 });
  });

  it.each([
    [{ responses: ["a"], output: "b" }, "not both"],
    [{ responses: ["a"], exitCode: 1 }, "not both"],
    [{}, "needs `output`"],
    [{ responses: [] }, "at least one response"],
    [{ responses: "ab" }, "needs an array"],
    [{ responses: ["a", ""] }, "response 1 must not be empty"],
    [{ responses: [{ output: "a", exit_code: 2 }] }, "unknown key"],
    [{ responses: [{ exitCode: 2 }] }, "string `output`"],
    [{ responses: [{ output: "a", exitCode: 1.5 }] }, "integer `exitCode`"],
    [{ responses: [{ output: "a", exitCode: 2 ** 31 }] }, "integer `exitCode`"],
    [{ responses: [{ output: "a", exitCode: null }] }, "integer `exitCode`"],
    [{ responses: [3] }, "output string"],
    [{ output: "a", exitCode: "2" }, "integer `exitCode`"],
  ])("refuses %j at construction", (options, message) => {
    // Typed callers cannot even write most of these; JavaScript callers can.
    const build = stub as (options: object) => unknown;
    expect(() => build({ contains: "jobctl status", ...options })).toThrow(SkilltestUsageError);
    expect(() => build({ contains: "jobctl status", ...options })).toThrow(message);
  });

  it("keeps its exit-code bounds in step with the case schema", () => {
    // The SDK's range check restates the schema's integer format; fail here if
    // the Rust type (and so the generated schema) ever widens or narrows.
    const schema = JSON.parse(readFileSync(join(REPO_ROOT, "schemas", "case.schema.json"), "utf8"));
    expect(schema.definitions.StubOutput.properties.exit_code.format).toBe("int32");
    expect([EXIT_CODE_MIN, EXIT_CODE_MAX]).toEqual([-(2 ** 31), 2 ** 31 - 1]);
  });
});
