/**
 * How a failed run's exit code and structured error become a thrown SDK error,
 * with no CLI in the loop: each provider failure `kind` the CLI can report
 * surfaces as its own subclass (so a handler can `instanceof`-check one
 * category), `other` and unclassified failures as the base, and the report
 * exit codes throw nothing. The CLI emitting those envelopes is the e2e tier's.
 */
import { assert, describe, expect, it } from "vitest";
import type { ProviderErrorKind, ReportError } from "../src/generated/error.js";
import {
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
} from "../src/index.js";
import { parseReportError, raiseForCode } from "../src/runner.js";

// Typed against the generated kind union, so a kind added to the Rust enum
// fails `tsc` here until it has a row.
const SUBCLASS: Record<ProviderErrorKind, typeof SkilltestProviderError> = {
  auth: SkilltestAuthError,
  rate_limit: SkilltestRateLimitError,
  model_not_found: SkilltestModelNotFoundError,
  quota: SkilltestQuotaError,
  overloaded: SkilltestOverloadedError,
  timeout: SkilltestTimeoutError,
  spawn: SkilltestSpawnError,
  protocol: SkilltestProtocolError,
  other: SkilltestProviderError,
};

function thrown(code: number | null, detail: string, structured?: ReportError): unknown {
  try {
    raiseForCode(code, detail, structured);
  } catch (err) {
    return err;
  }
  return undefined;
}

describe("raiseForCode", () => {
  // Object.entries widens every key to string; SUBCLASS is a Record over
  // ProviderErrorKind, so each key is one of its kinds.
  it.each(Object.entries(SUBCLASS) as [ProviderErrorKind, typeof SkilltestProviderError][])(
    "maps a provider failure of kind %s to its class",
    (kind, cls) => {
      const err = thrown(3, "stderr text", {
        code: "provider",
        kind,
        context: "oneharness:claude-code",
        message: `the ${kind} failure`,
      });
      expect(err).toBeInstanceOf(cls);
      assert(
        err instanceof SkilltestProviderError,
        `expected a provider error, got ${String(err)}`,
      );
      expect(err.constructor).toBe(cls);
      expect(err.kind).toBe(kind);
      expect(err.context).toBe("oneharness:claude-code");
      expect(err.message).toBe(`the ${kind} failure`);
    },
  );

  it("falls back to the stderr text and the base class without an envelope", () => {
    const err = thrown(3, "provider exploded");
    assert(err instanceof SkilltestProviderError, `expected a provider error, got ${String(err)}`);
    expect(err.constructor).toBe(SkilltestProviderError);
    expect(err.kind).toBeUndefined();
    expect(err.message).toBe("provider exploded");
  });

  it("throws a usage error for bad input and a generic error for an unknown code", () => {
    expect(thrown(2, "no such case")).toBeInstanceOf(SkilltestUsageError);
    const unknown = thrown(70, "internal");
    assert(unknown instanceof SkilltestError, `expected a SkilltestError, got ${String(unknown)}`);
    expect(unknown.constructor).toBe(SkilltestError);
    expect(unknown.message).toBe("skilltest exited 70: internal");
  });

  it("throws nothing for the exit codes that produce a report", () => {
    for (const code of [0, 1, null]) expect(thrown(code, "")).toBeUndefined();
  });
});

describe("parseReportError", () => {
  it("reads the CLI's structured error envelope", () => {
    const envelope = { code: "provider", kind: "timeout", message: "timed out" };
    expect(parseReportError(`${JSON.stringify(envelope)}\n`)).toEqual(envelope);
  });

  it("ignores stdout that is not the envelope", () => {
    expect(parseReportError("")).toBeUndefined();
    expect(parseReportError("not json")).toBeUndefined();
    expect(parseReportError(JSON.stringify({ passed: false, runs: [] }))).toBeUndefined();
  });
});
