/**
 * `@skill-test/sdk` — the TypeScript SDK for the `skilltest` CLI.
 *
 * A thin, typed wrapper around the CLI and nothing else: run test cases,
 * validate skills, and get back objects typed by declarations **generated from
 * the CLI's own JSON Schemas** (`just gen-contract`), so the types cannot
 * drift from the binary. Test frameworks build on this — `@skill-test/vitest`
 * adds the vitest helpers on top.
 *
 * Define the whole case in code (the recommended form):
 *
 * ```ts
 * import { runSkill, testCase, boolean, describeFailures } from "@skill-test/sdk";
 *
 * const report = await runSkill(
 *   testCase({
 *     skill: "skills/greeter",
 *     input: "Greet Dr. Smith, who has an appointment today.",
 *     evals: [boolean("the reply greets Dr. Smith by name")],
 *   }),
 * );
 * if (!report.passed) throw new Error(describeFailures(report));
 * ```
 *
 * `runSkill` also takes a path to an existing test-case YAML file (or a
 * directory of them), and the vitest plugin's `discover` collects a tree of
 * `*.skilltest.yaml` files.
 */

export {
  type BooleanEval,
  boolean,
  type CalledEval,
  type CaseEval,
  type ComparatorInput,
  called,
  type Eval,
  type InvokedEval,
  invoked,
  type MockRefEval,
  type NotCalledEval,
  type NumericEval,
  notCalled,
  numeric,
  type SimulatedUser,
  type TestCaseInput,
  testCase,
  user,
} from "./case.js";
export {
  SkilltestAuthError,
  SkilltestError,
  SkilltestModelNotFoundError,
  SkilltestOverloadedError,
  SkilltestProtocolError,
  SkilltestProviderError,
  SkilltestQuotaError,
  SkilltestRateLimitError,
  SkilltestSpawnError,
  SkilltestTimeoutError,
  SkilltestUsageError,
} from "./errors.js";
export type { Config } from "./generated/config.js";
export type { ConfigOverrides } from "./generated/config_overrides.js";
export type { ErrorCode, ProviderErrorKind, ReportError } from "./generated/error.js";
export type {
  BooleanDetail,
  CallExpectation,
  CallsDetail,
  CaseRun,
  Comparator,
  EvalDetail,
  EvalOutcome,
  ExpectAtLeastOneCall,
  ExpectExactCalls,
  ExpectNoCalls,
  InvokedDetail,
  Message,
  MockAction,
  MockCall,
  NumericDetail,
  Report,
  Role,
  Summary,
  ToolEvent,
  ToolEventKind,
  Transcript,
  Usage,
} from "./generated/report.js";
export type { ValidationFinding, ValidationReport } from "./generated/validation.js";
export { assistantText, describeFailures, toolCalls } from "./helpers.js";
export {
  anything,
  type Criterion,
  contains,
  deny,
  type Matcher,
  type MatchOptions,
  matching,
  rewrite,
  type StubOutputOptions,
  type StubResponseInput,
  type StubResponsesOptions,
  spy,
  stub,
  type ToolCall,
  ToolMock,
  ToolSpy,
  type WhereCriteria,
} from "./mock.js";
export { ENV_BIN, ENV_PROVIDER, type RunOptions, runSkill, validateSkill } from "./runner.js";
export { type SkillStream, type StreamEvent, streamSkill } from "./stream.js";
