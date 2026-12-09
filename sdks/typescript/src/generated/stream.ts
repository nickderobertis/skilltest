/* eslint-disable -- Generated schema declarations are checked by tsc and contract drift; hand-written lint rewrites would violate the Rust contract. */
/**
 * Generated from the golden JSON Schemas in schemas/ by `just gen-contract`.
 * DO NOT MODIFY BY HAND — change the Rust report types and regenerate; the
 * contract drift gate fails while this file is stale.
 */

/**
 * One line of the `skilltest run --format json-stream` NDJSON output, tagged by
 * `type`: an `event` line per tool event as it happens, then exactly one
 * terminal line — `result` with the full [`Report`], or `error` with the
 * [`ReportError`] when the run could not produce one. `skilltest schema
 * stream` emits its schema (the golden `schemas/stream.schema.json`).
 *
 * The variant titles name the generated SDK type for each line, so keep them
 * stable.
 */
export type StreamLine = StreamEventLine | StreamResultLine | StreamErrorLine;
/**
 * One tool event, tagged with the run it belongs to.
 */
export type StreamEventLine = StreamEvent & {
  type: "event";
};
/**
 * What a [`ToolEvent`] records. A closed set: the two kinds of tool activity
 * are all skilltest surfaces, so a consumer can match on the value without a
 * fallback arm. oneharness also reports the agent's prose (`message`,
 * `reasoning`) and leaves its own `kind` open for future ones; none of those
 * is tool activity, and the oneharness provider drops them before they reach
 * this type.
 */
export type ToolEventKind = "tool_call" | "tool_result";
/**
 * The kind-specific detail of an eval outcome, for reporting.
 *
 * The variant titles name the generated SDK model for each union arm, so keep
 * them stable: they are part of the SDK API surface.
 */
export type EvalDetail = BooleanDetail | NumericDetail | CallsDetail | InvokedDetail;
/**
 * How a numeric score is compared to its threshold.
 */
export type Comparator = "gte" | "gt" | "lte" | "lt";
/**
 * What a `called` / `not_called` eval required of the number of matching
 * calls. One value says it whole, so a verdict cannot carry an exact count
 * beside "none".
 *
 * The variant titles name the generated SDK model for each union arm, so keep
 * them stable: they are part of the SDK API surface.
 */
export type CallExpectation = ExpectNoCalls | ExpectAtLeastOneCall | ExpectExactCalls;
/**
 * The verdict the mock/spy channel applied to one tool call. A closed set: a
 * provider's `mock_calls` record or a spy-log line with any other verdict is
 * refused instead of being counted as an interception.
 */
export type MockAction = "allow" | "deny" | "rewrite" | "stub";
/**
 * Who produced a message.
 */
export type Role = "user" | "assistant" | "system";
/**
 * Which class of failure a [`ReportError`] describes. Mirrors the process exit
 * code so a JSON consumer gets the same coarse classification as a shell script
 * branching on `$?`.
 */
export type ErrorCode = "usage" | "provider";
/**
 * Structured classification of a provider failure.
 *
 * This is the machine-readable category SDK/plugin consumers branch on instead
 * of matching substrings in the human message (the reason this type exists: a
 * timeout is [`ProviderErrorKind::Timeout`], not `message.contains("timed
 * out")`). It is part of the JSON error contract — it serializes as a
 * snake_case string and is re-exported through every SDK's generated models, so
 * the vocabulary here is the vocabulary consumers see.
 *
 * The set is closed on purpose so the generated SDK types are exhaustive
 * unions; a failure skilltest cannot map to a specific category (e.g. a
 * provider or oneharness failure label added upstream that this version does
 * not recognize) becomes [`ProviderErrorKind::Other`] rather than a new,
 * unhandled string.
 */
export type ProviderErrorKind =
  "auth" | "rate_limit" | "model_not_found" | "quota" | "overloaded" | "timeout" | "spawn" | "protocol" | "other";

/**
 * One streamed tool event, tagged with the run it belongs to: the payload of a
 * `--format json-stream` `event` line. The runner delivers each one live to its
 * streaming sink, so a consumer can watch what a skill does and short-circuit.
 */
export interface StreamEvent {
  /**
   * The test case's name.
   */
  case: string;
  /**
   * The normalized tool event.
   */
  event: ToolEvent;
  /**
   * The model under test.
   */
  model: string;
  /**
   * The platform (harness) under test.
   */
  platform: string;
  /**
   * 1-based assistant-turn index within this run.
   */
  turn: number;
}
/**
 * One normalized tool-call / action event the skill took during a turn, lifted
 * from oneharness's `events` array (its `--events` output). Harness-agnostic, so
 * a consumer can inspect *what the skill did* — shell commands, file edits, tool
 * uses — across any harness, not just the final text. Mirrors the oneharness
 * action-event shape; `input` is the structured, tool-shaped args so a consumer
 * can match on the command string or file path without re-parsing.
 *
 * `input` is a free-form JSON value, so `Message`/`Transcript` are `PartialEq`
 * but not `Eq`.
 */
export interface ToolEvent {
  /**
   * Position within the turn, so ordering ("did X before Y") is expressible.
   */
  index?: number;
  /**
   * Structured tool arguments (the command, the file path); `null` when none.
   */
  input?: {
    [k: string]: unknown;
  };
  /**
   * `tool_call` (the skill invoked a tool) or `tool_result` (the observation).
   */
  kind: ToolEventKind;
  /**
   * Normalized tool name where knowable (e.g. `bash`, `edit_file`); `null` for
   * a `tool_result` or when the harness did not name it.
   */
  name?: string | null;
  /**
   * The result/observation text, when the transcript exposed it.
   */
  output?: string | null;
}
/**
 * The terminal line of a completed run.
 */
export interface StreamResultLine {
  /**
   * The same report `--format json` emits.
   */
  report: Report;
  type: "result";
}
/**
 * The top-level report for a `skilltest run` invocation.
 */
export interface Report {
  /**
   * True iff every run passed.
   */
  passed: boolean;
  /**
   * Every individual run.
   */
  runs: CaseRun[];
  /**
   * Aggregate counts.
   */
  summary: Summary;
}
/**
 * The result of running one test case on one (platform, model) pair.
 */
export interface CaseRun {
  /**
   * The test case name.
   */
  case: string;
  /**
   * Per-eval outcomes, in declaration order.
   */
  evals: EvalOutcome[];
  /**
   * A ready-to-run command that replays this run's recorded transcript — e.g.
   * `oneharness history show <name> --history-dir <dir>` — so a past run can
   * be reviewed after the fact. Present only when the run was recorded (the
   * oneharness provider with history enabled); `null` for providers/configs
   * that record no history.
   */
  history_command?: string | null;
  /**
   * Every tool call the mock/spy channel observed, in order, with the
   * original (pre-rewrite) input and the verdict applied. `null` when the
   * channel was off for this run (no `mocks`, no `spy`); an empty array
   * means the channel was on and the skill made no tool calls — SDKs use
   * that distinction so a spy on a channel-less run errs instead of reading
   * as "zero calls".
   */
  mock_calls?: MockCall[] | null;
  /**
   * The model this run used.
   */
  model: string;
  /**
   * True iff every eval in this run passed.
   */
  passed: boolean;
  /**
   * The harness platform this run used.
   */
  platform: string;
  /**
   * Absolute-ish path to the skill that was exercised.
   */
  skill: string;
  /**
   * The full conversation, for debugging and deterministic mix-in checks.
   */
  transcript: Transcript;
  /**
   * Number of assistant turns produced.
   */
  turns: number;
  /**
   * Aggregated token/cost usage across every provider call in this run
   * (skill turns + simulated-user turns + judge calls). Omitted when no
   * usage was reported (e.g. the fake provider or a harness that doesn't
   * surface usage).
   */
  usage?: Usage | null;
}
/**
 * The result of running one eval against a transcript.
 */
export interface EvalOutcome {
  /**
   * Kind-specific verdict detail.
   */
  detail: EvalDetail;
  /**
   * The eval's label (name or criterion).
   */
  label: string;
  /**
   * Whether the eval passed.
   */
  passed: boolean;
  /**
   * The judge's stated reason.
   */
  reason: string;
}
export interface BooleanDetail {
  expected: boolean;
  kind: "boolean";
  value: boolean;
}
export interface NumericDetail {
  comparator: Comparator;
  kind: "numeric";
  threshold: number;
  value: number;
}
/**
 * The deterministic `called`/`not_called` verdict: how many observed calls
 * matched, against what expectation.
 */
export interface CallsDetail {
  /**
   * Matching calls observed.
   */
  count: number;
  /**
   * What the eval required of that count.
   */
  expected: CallExpectation;
  kind: "calls";
}
/**
 * `not_called`: no matching call.
 */
export interface ExpectNoCalls {
  rule: "none";
}
/**
 * `called` without `times`: one matching call or more.
 */
export interface ExpectAtLeastOneCall {
  rule: "at_least_once";
}
/**
 * `called` with `times`: that many matching calls, no more and no fewer.
 */
export interface ExpectExactCalls {
  rule: "exactly";
  /**
   * The required count (never 0: that is `not_called`).
   */
  times: number;
}
/**
 * The deterministic `invoked` verdict: whether the agent invoked the
 * skill under test, and everything it did invoke.
 */
export interface InvokedDetail {
  /**
   * Whether `skill` is among `skills_invoked`.
   */
  invoked: boolean;
  kind: "invoked";
  /**
   * The name checked: the skill under test's `SKILL.md` front matter
   * `name`.
   */
  skill: string;
  /**
   * Every skill name the run reported invoking, in order of first
   * invocation.
   */
  skills_invoked: string[];
}
/**
 * One observed tool call, as recorded by the mock/spy channel: the harness
 * hook's spy log for real runs, or the provider's `mock_calls` response for
 * the command protocol. Carries the **original, pre-rewrite** input — the
 * transcript's `events` show post-rewrite reality (the stub that actually
 * ran); this shows what the skill *attempted*.
 */
export interface MockCall {
  /**
   * The verdict applied.
   */
  action: MockAction;
  /**
   * The tool's original input arguments; `null` when the event carried none.
   */
  input?: {
    [k: string]: unknown;
  };
  /**
   * Name of the mock declaration the intercepting rule came from; `null`
   * for `allow`. Filled by the runner, so SDKs bind records to mock objects
   * by name instead of re-deriving rule indices.
   */
  mock?: string | null;
  /**
   * Index of the compiled rule that intercepted; `null` for `allow`.
   */
  rule?: number | null;
  /**
   * Tool name as the harness reported it; `null` when the event named none.
   */
  tool?: string | null;
}
/**
 * An ordered list of messages. Thin wrapper so the type reads clearly at call
 * sites and so we can grow conversation-level helpers without churn.
 */
export interface Transcript {
  messages: Message[];
}
/**
 * A single turn in the conversation.
 */
export interface Message {
  content: string;
  /**
   * The normalized tool events the skill took producing this turn (assistant
   * turns only, and only when the harness exposed a tool transcript via
   * oneharness `--events`). Empty otherwise. Surfaced for post-hoc analysis
   * and streamed live for short-circuiting.
   */
  events?: ToolEvent[];
  role: Role;
}
/**
 * Token / cost usage for one provider call.
 *
 * Each field is independently optional because not every harness reports every
 * signal (cost is commonly absent on subscription auth; some harnesses report
 * no usage at all). The whole struct is `Option<Usage>` on a turn — `None`
 * means "no signal," not "zero."
 */
export interface Usage {
  cost_usd?: number | null;
  input_tokens?: number | null;
  output_tokens?: number | null;
}
/**
 * Aggregate pass/fail counts for a report.
 */
export interface Summary {
  /**
   * Distinct test cases represented.
   */
  cases: number;
  /**
   * Runs that failed.
   */
  failed: number;
  /**
   * Runs that passed.
   */
  passed: number;
  /**
   * Total (case × platform × model) runs.
   */
  runs: number;
  /**
   * Aggregated token/cost usage across every run in the report. Omitted
   * when no run reported usage.
   */
  usage?: Usage | null;
}
/**
 * The terminal line of a run that could not produce a report.
 */
export interface StreamErrorLine {
  /**
   * The same structured error `--format json` emits.
   */
  error: ReportError;
  type: "error";
}
/**
 * A structured error, emitted as the `--format json` / `json-stream` output
 * when a `skilltest run` cannot produce a [`Report`].
 *
 * This is the machine-readable counterpart to the human hint the CLI prints on
 * stderr: it rides on stdout so SDK/plugin consumers get the [`ProviderErrorKind`]
 * (and the `code`/`context`) for targeted handling — retry on
 * [`ProviderErrorKind::Timeout`], fail fast on [`ProviderErrorKind::Auth`] —
 * instead of matching substrings in the message. For `json` the object is
 * emitted bare; for `json-stream` it is the terminal
 * `{"type":"error","error":{…}}` line.
 */
export interface ReportError {
  /**
   * The coarse failure class, matching the process exit code.
   */
  code: ErrorCode;
  /**
   * The provider context the failure came from (e.g. `oneharness:claude-code`,
   * `api-judge`). Absent for usage errors.
   */
  context?: string | null;
  /**
   * The structured provider-failure category, when skilltest could classify
   * it. Absent for usage errors and for unclassified provider failures.
   */
  kind?: ProviderErrorKind | null;
  /**
   * A human-readable description of what went wrong (the same text printed on
   * stderr, minus the suggested-action hint).
   */
  message: string;
}
