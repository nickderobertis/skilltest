/**
 * Shared test setup: point the SDK at the locally built Rust binaries.
 * Importing this module sets `SKILLTEST_BIN`/`SKILLTEST_PROVIDER` defaults, so
 * import it before invoking the runner.
 */
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
export const REPO_ROOT = join(here, "..", "..", "..");
const TARGET = join(REPO_ROOT, "target", "debug");

export const SKILLTEST_BIN = join(TARGET, "skilltest");
export const FAKE_PROVIDER = join(TARGET, "skilltest-fake-provider");
export const FIXTURES = join(REPO_ROOT, "tests", "fixtures");

export function caseFile(name: string): string {
  return join(FIXTURES, "cases", name);
}

export function skillDir(name: string): string {
  return join(FIXTURES, "skills", name);
}

/** The selection fixtures' workspace: an AGENTS.md, the `scheduler` skill under
 * test and the `reminders` distractor. */
export function selectionWorkspace(): string {
  return join(FIXTURES, "selection", "workspace");
}

process.env.SKILLTEST_BIN ??= SKILLTEST_BIN;
process.env.SKILLTEST_PROVIDER ??= FAKE_PROVIDER;

export function requireBinaries(): void {
  for (const path of [SKILLTEST_BIN, FAKE_PROVIDER]) {
    if (!existsSync(path)) {
      throw new Error(
        `built binary not found: ${path}. Run \`just bootstrap\` (cargo build) first.`,
      );
    }
  }
}

/** The `@skill-test/cli-*` package carrying the CLI for this host. */
export function platformPackage(): string {
  return `@skill-test/cli-${process.platform}-${process.arch}`;
}

/**
 * The native `oneharness` binary the SDK's `oneharness-cli` dependency installed
 * for this host, or `undefined` when none resolves (a checkout without `bun
 * install`, or a host oneharness publishes no binary for). Resolved in the SDK's
 * own dependency scope, the way an installed SDK finds it.
 */
export function bundledOneharness(): string | undefined {
  const sdk = createRequire(join(REPO_ROOT, "sdks", "typescript", "package.json"));
  try {
    const cli = createRequire(sdk.resolve("oneharness-cli/package.json"));
    const manifest = cli.resolve(
      `@oneharness/cli-${process.platform}-${process.arch}/package.json`,
    );
    const exe = process.platform === "win32" ? "oneharness.exe" : "oneharness";
    const native = join(dirname(manifest), "bin", exe);
    return existsSync(native) ? native : undefined;
  } catch {
    return undefined;
  }
}
