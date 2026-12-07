/**
 * Repo paths the fast tier reads: the shared fixtures and the repo root. Nothing
 * here needs the built CLI — the suites that drive it live in
 * `sdks/typescript-e2e`.
 */
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
// sdks/typescript/tests -> repo root
export const REPO_ROOT = join(here, "..", "..", "..");
export const FIXTURES = join(REPO_ROOT, "tests", "fixtures");

export function skillDir(name: string): string {
  return join(FIXTURES, "skills", name);
}
