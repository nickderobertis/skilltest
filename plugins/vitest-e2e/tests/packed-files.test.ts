/**
 * The published `@skill-test/vitest` tarball carries the compiled plugin and not
 * tsc's incremental build state.
 *
 * `tsconfig.build.json` writes `tsconfig.build.tsbuildinfo` beside the build in
 * `dist`, the directory `package.json`'s `files` ships; the same list excludes
 * that one file. This packs the plugin the way the release does (`bun pm pack`)
 * from the build the test target's `^build` leaves behind, and reads the
 * tarball's members.
 */
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, describe, expect, it } from "vitest";
import { REPO_ROOT } from "./helpers.js";

const PLUGIN = join(REPO_ROOT, "plugins", "vitest");
const BUILD_INFO = "dist/tsconfig.build.tsbuildinfo";
const packs = mkdtempSync(join(tmpdir(), "skilltest-vitest-pack-"));

afterAll(() => {
  rmSync(packs, { recursive: true, force: true });
});

describe("the packed @skill-test/vitest", () => {
  it("ships the build without tsc's build info", () => {
    expect(existsSync(join(PLUGIN, BUILD_INFO)), `${BUILD_INFO} is missing; build the plugin`).toBe(
      true,
    );

    const packed = execFileSync("bun", ["pm", "pack", "--quiet", "--destination", packs], {
      cwd: PLUGIN,
      encoding: "utf8",
    })
      .trim()
      .split("\n")
      .at(-1);
    const members = execFileSync("tar", ["-tf", String(packed)], { encoding: "utf8" })
      .trim()
      .split("\n");

    expect(members).toContain("package/dist/index.js");
    expect(members).toContain("package/dist/index.d.ts");
    expect(members.filter((member) => member.endsWith(".tsbuildinfo"))).toEqual([]);
  });
});
