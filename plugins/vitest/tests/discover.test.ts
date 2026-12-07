/**
 * `discover`'s directory handling, which needs no built CLI: a tree holding no
 * case files is walked without error, and an unreadable directory fails loudly
 * with the path rather than registering an empty suite that passes. Which files
 * it registers, and their runs, is `@skill-test/vitest-e2e`'s job.
 */
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, describe, expect, it } from "vitest";
import { CASE_SUFFIXES, discover } from "../src/index.js";

const scratch = mkdtempSync(join(tmpdir(), "skilltest-vitest-discover-"));
afterAll(() => rmSync(scratch, { recursive: true, force: true }));

describe("discover", () => {
  it("declares the .skilltest.yaml and .skilltest.yml suffixes as its case files", () => {
    expect(CASE_SUFFIXES).toEqual([".skilltest.yaml", ".skilltest.yml"]);
  });

  it("walks a tree with no case files without throwing", () => {
    const empty = join(scratch, "no-cases");
    mkdirSync(join(empty, "nested"), { recursive: true });
    writeFileSync(join(empty, "nested", "notes.yaml"), "name: not-a-case\n");
    expect(() => discover(empty)).not.toThrow();
  });

  it("names the directory it cannot read", () => {
    const missing = join(scratch, "does-not-exist");
    expect(() => discover(missing)).toThrow(
      `skilltest discover: cannot read directory \`${missing}\``,
    );
  });
});
