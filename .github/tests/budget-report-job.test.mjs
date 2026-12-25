import assert from "node:assert/strict";
import test from "node:test";
import { truthy } from "@actions/expressions/result";
import { evaluate, interpolate, loadGraph, resolveRun, triggered } from "../workflow-graph.mjs";

// Only a push to main saves the budget history, so no pull request's CI shows a push whose
// result is lost: replaced while it waits in a shared concurrency group, or never saved.
const graph = loadGraph(["ci.yml"]);
const ci = graph["ci.yml"];
const { budgets } = ci.jobs;

/** @param {string} sha */
const push = (sha) => ({
  github: { workflow: "ci", event_name: "push", ref: "refs/heads/main", sha, event: {} },
});
/** @param {number} number @param {string} sha */
const pullRequest = (number, sha) => ({
  github: {
    workflow: "ci",
    event_name: "pull_request",
    ref: `refs/pull/${number}/merge`,
    sha,
    event: { pull_request: { number } },
  },
});

for (const [level, concurrency] of Object.entries({
  "the workflow": ci.concurrency,
  "the budgets job": budgets.concurrency,
})) {
  test(`${level} groups pushes to main by commit and pull requests by number`, () => {
    assert.ok(concurrency, `${level} declares no concurrency group`);
    /** @param {Record<string, unknown>} context */
    const group = (context) => interpolate(concurrency.group, context);
    assert.notEqual(group(push("a1")), group(push("b2")));
    assert.equal(group(pullRequest(7, "a1")), group(pullRequest(7, "b2")));
    assert.notEqual(group(pullRequest(7, "a1")), group(pullRequest(8, "a1")));
  });
}

test("the budgets job runs on a push to main and saves its history", () => {
  const scenario = { event_name: "push", ref: "refs/heads/main", changed: [] };
  assert.equal(triggered(ci, scenario), true);
  assert.equal(resolveRun(graph, "ci.yml", scenario).results.budgets.result, "success");

  const step = budgets.steps?.find((s) =>
    s.uses?.startsWith("nickderobertis/onebudgetspec-github-action@"),
  );
  assert.ok(step, "the budgets job calls no budget report action");
  assert.equal(step.uses, "nickderobertis/onebudgetspec-github-action@v1");
  assert.ok(truthy(evaluate(step.if ?? true, push("a1"))), "the report step skips a push");
  // Each input's default saves the history; collect-only would also stop enforcing budgets.
  for (const input of ["collect-only", "history-artifact-name"])
    assert.ok(!(input in (step.with ?? {})), `the report step sets ${input}`);
});
