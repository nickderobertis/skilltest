/**
 * Stream a running skilltest case as an async iterable of tool events.
 *
 * Opt-in on top of the buffered {@link runSkill}: iterate a {@link SkillStream}
 * with `for await` to receive each normalized tool event the instant the skill
 * takes it, and `break` to **short-circuit** — the CLI subprocess is killed,
 * which closes oneharness's stream and tears the harness down, so a bad turn is
 * cut off instead of paid for in full. After the stream completes normally,
 * `.report` holds the final {@link Report}.
 *
 * ```ts
 * const stream = streamSkill("cases/edit.skilltest.yaml");
 * for await (const ev of stream) {
 *   if (ev.event.name === "bash" && String(ev.event.input).includes("rm -rf")) {
 *     break; // disallowed action — abort the run now
 *   }
 * }
 * const report = stream.report; // the full Report, when it ran to completion
 * ```
 */
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { isTestCaseInput, type TestCaseInput } from "./case.js";
import { SkilltestProviderError } from "./errors.js";
import type { ReportError } from "./generated/error.js";
import type { Report } from "./generated/report.js";
import type { StreamEvent, StreamLine } from "./generated/stream.js";
import { bindMocks, type ToolSpy } from "./mock.js";
import {
  buildRunArgs,
  caseRunArgs,
  childEnv,
  ENV_BIN,
  mockRunArgs,
  type RunOptions,
  raiseForCode,
  resolveBin,
} from "./runner.js";

/**
 * One streamed tool event, tagged with the run it belongs to — generated, with
 * the line envelope it rides in, from `schemas/stream.schema.json`.
 */
export type { StreamEvent };

/**
 * An async iterable of {@link StreamEvent}s from a running case. Iterate with
 * `for await`; `break` to short-circuit. When the stream runs to completion,
 * `report` holds the final {@link Report}.
 */
export interface SkillStream extends AsyncIterable<StreamEvent> {
  readonly report: Report | undefined;
}

class SkillStreamImpl implements SkillStream {
  report: Report | undefined;

  constructor(
    private readonly bin: string,
    private readonly args: string[],
    private readonly cwd: string | undefined,
    private readonly mocks: readonly ToolSpy[],
    private readonly cleanup: () => void,
  ) {}

  async *[Symbol.asyncIterator](): AsyncIterator<StreamEvent> {
    const child = spawn(this.bin, this.args, { cwd: this.cwd, env: childEnv() });
    let spawnError: Error | undefined;
    child.on("error", (err) => {
      spawnError = err;
    });
    let stderr = "";
    child.stderr.on("data", (chunk: Buffer) => {
      stderr += chunk.toString();
    });
    const rl = createInterface({ input: child.stdout });
    let structured: ReportError | undefined;
    try {
      for await (const line of rl) {
        const trimmed = line.trim();
        if (!trimmed) continue;
        // The CLI's own output, typed by the generated envelope: the contract
        // drift gate guarantees its shape (AGENTS.md "Invariants"). A line type
        // this SDK does not know matches no branch and is skipped.
        const parsed = JSON.parse(trimmed) as StreamLine;
        if (parsed.type === "event") {
          yield parsed;
        } else if (parsed.type === "result") {
          this.report = parsed.report;
          // Mocks bind only on a completed run — an aborted stream leaves
          // them unbound (reading one then throws, never counts as zero).
          if (this.mocks.length > 0) bindMocks(this.mocks, this.report.runs);
        } else if (parsed.type === "error") {
          // The terminal error line for a failed streamed run — carries the
          // same structured `kind`/`context` as the buffered output.
          structured = parsed.error;
        }
      }
      const code = await new Promise<number | null>((resolve) => {
        if (child.exitCode !== null || spawnError) resolve(child.exitCode);
        else child.on("close", resolve);
      });
      if (spawnError) {
        throw new SkilltestProviderError(
          `could not run skilltest binary \`${this.bin}\`: ${spawnError.message}. ` +
            `Set ${ENV_BIN} or pass bin.`,
        );
      }
      raiseForCode(code, stderr.trim(), structured);
    } finally {
      // The consumer stopped early (break): kill the CLI so oneharness's stream
      // closes and the harness is torn down.
      rl.close();
      if (child.exitCode === null && !spawnError) child.kill();
      this.cleanup();
    }
  }
}

/**
 * Start a streaming run and return a {@link SkillStream} to iterate. Same options
 * as {@link runSkill} — `caseInput` may be a code-defined {@link TestCaseInput}
 * or a path, and a case's own `mocks` bind alongside `options.mocks`. The run
 * does not begin until iteration starts.
 */
export function streamSkill(
  caseInput: string | TestCaseInput,
  options: RunOptions = {},
): SkillStream {
  const caseArgs = caseRunArgs(caseInput);
  const mocks = mockRunArgs(options.mocks);
  const args = buildRunArgs(caseArgs.args, options, "json-stream", mocks.args);
  const caseMocks = isTestCaseInput(caseInput) ? (caseInput.mocks ?? []) : [];
  return new SkillStreamImpl(
    resolveBin(options.bin),
    args,
    options.cwd,
    [...caseMocks, ...(options.mocks ?? [])],
    () => {
      mocks.cleanup();
      caseArgs.cleanup();
    },
  );
}
