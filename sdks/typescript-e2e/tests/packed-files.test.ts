/**
 * The published `@skill-test/sdk` tarball carries the compiled SDK and not
 * tsc's incremental build state.
 *
 * `tsconfig.build.json` writes `tsconfig.build.tsbuildinfo` beside the build in
 * `dist`, the directory `package.json`'s `files` ships; the same list excludes
 * that one file. This packs the SDK the way publish.yml does (`bun pm pack`)
 * from the build the test target's `^build` leaves behind, and reads the
 * tarball's members.
 */
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, describe, expect, it } from "vitest";
import { REPO_ROOT } from "./helpers.js";

const SDK = join(REPO_ROOT, "sdks", "typescript");
const BUILD_INFO = "dist/tsconfig.build.tsbuildinfo";
const packs = mkdtempSync(join(tmpdir(), "skilltest-sdk-pack-"));

afterAll(() => {
  rmSync(packs, { recursive: true, force: true });
});

describe("the packed @skill-test/sdk", () => {
  it("ships the build without tsc's build info", () => {
    expect(existsSync(join(SDK, BUILD_INFO)), `${BUILD_INFO} is missing; build the SDK`).toBe(true);

    const packed = execFileSync("bun", ["pm", "pack", "--quiet", "--destination", packs], {
      cwd: SDK,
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
