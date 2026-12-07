import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  cpSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join, resolve } from "node:path";
import test from "node:test";
import YAML from "yaml";
import { releaseVersion } from "../macos-policy.mjs";
import { workflow as validateWorkflow, workload } from "../validation.mjs";
import {
  loadGraph,
  matrixRows,
  resolveRun,
  scenarioRuns,
  sourceDigest,
  stepEnv,
  triggered,
  triggerOf,
} from "../workflow-graph.mjs";
import { classifyCLI, event, history } from "./history.mjs";

const graph = loadGraph();
const classes = [
  ["pr-opened", "pull_request", "opened"],
  ["pr-synchronize", "pull_request", "synchronize"],
  ["pr-reopened", "pull_request", "reopened"],
  ["base-push", "push"],
  ["release-pr-merge", "push"],
  ["release-tag", "push"],
  ["release-published", "release"],
  ["downstream", "workflow_run"],
  ["dispatch", "repository_dispatch"],
  ["schedule", "schedule"],
  ["manual-default", "workflow_dispatch"],
  ["manual-opt-in", "workflow_dispatch"],
];
// Validation refuses telemetry that omits any class it demands, so recording
// a different list would fail every budget run rather than measure less.
assert.deepEqual(
  classes.map(([label]) => label),
  workload.eventClasses,
);
function scenario(label, name, action, diff, ownership) {
  const e = event({
    label: `${label}/${diff}/${ownership}`,
    event_name: name,
    action,
    changed:
      diff === "source"
        ? ["crates/skilltest-core/src/runner.rs"]
        : diff === "dependency"
          ? ["Cargo.toml"]
          : ["CHANGELOG.md", "sdks/typescript/package.json"],
    ref: label === "release-tag" ? "refs/tags/v0.13.0" : "refs/heads/main",
    head_commit: {
      message: label === "release-pr-merge" ? "chore(release): 0.13.0" : "feat: ordinary change",
    },
    inputs: { macos_diagnostic: label === "manual-opt-in" },
    workflow_run: {
      name: "publish",
      id: 123,
      head_sha: "exact-head",
      head_branch: "v0.13.0",
      head_repository: { full_name: "nickderobertis/skilltest" },
      event: "push",
      conclusion: "success",
    },
  });
  if (diff === "source") e.pull_request.head.ref = "feature";
  if (ownership === "fork") e.pull_request.head.repo.full_name = "fork/skilltest";
  return e;
}
// llmlint: ignore[shell_test_tiers_stay_split] The task requires these deterministic real subprocess boundaries in the integrated workflow-recording test target; no external-service or model probe runs here.
test("actual workflow graph across the complete workload records telemetry", (t) => {
  const h = history(t);
  const runs = [];
  const scenarios = [];
  const lifecycles = [];
  for (const diff of ["source", "version-only", "dependency"])
    for (const ownership of ["same-repository", "fork"]) {
      const byClass = {};
      for (const [label, name, action] of classes) {
        const e = scenario(label, name, action, diff, ownership);
        const classified = classifyCLI(
          h,
          e,
          diff === "source" ? h.source : diff === "dependency" ? h.dependency : h.release,
        );
        const resolved = scenarioRuns(graph, e, classified);
        scenarios.push({
          label: e.label,
          trigger: triggerOf(e),
          workflows: Object.keys(graph).filter((file) => triggered(graph[file], e)),
          classification: classified,
        });
        byClass[label] = [];
        for (const run of resolved) {
          const id = `${e.label}:${run.workflow}`;
          runs.push({
            id,
            scenario: e.label,
            event: name,
            workflow: run.workflow,
            manual: label.startsWith("manual-"),
            declaredJobs: Object.keys(graph[run.workflow].jobs),
            jobs: run.rows,
          });
          byClass[label].push(id);
          const mac = run.rows.filter((j) => j.requested && j.runner.startsWith("macos-"));
          for (const row of mac) {
            assert.ok(
              (run.workflow === "ci.yml" &&
                name === "pull_request" &&
                classified.macosRequired &&
                row.job === "mac-check") ||
                (run.workflow === "publish.yml" &&
                  (label === "release-tag" || label === "manual-opt-in") &&
                  row.job === "darwin"),
              JSON.stringify(row),
            );
          }
          if (
            label === "manual-default" ||
            name === "schedule" ||
            label === "base-push" ||
            label === "release-pr-merge" ||
            name === "workflow_run"
          )
            assert.deepEqual(mac, []);
        }
        if (name === "pull_request") {
          const names = resolved.flatMap((r) =>
            r.rows.filter((j) => j.requested).map((j) => j.name),
          );
          for (const required of [
            "check (macos-latest)",
            "check (ubuntu-latest)",
            "llmlint",
            "pr-title",
          ])
            assert.equal(names.filter((n) => n === required).length, 1, `${e.label}: ${required}`);
          const ci = resolved.find((r) => r.workflow === "ci.yml");
          assert.equal(
            ci.results["mac-check"].result,
            classified.macosRequired ? "success" : "skipped",
          );
        }
        if (label === "manual-opt-in") {
          const diagnostic = resolved.find((r) => r.workflow === "publish.yml");
          for (const job of ["crates", "pypi", "npm", "verify-windows"])
            assert.equal(diagnostic.results[job].result, "skipped");
        }
        if (label === "release-tag") {
          const publish = resolved.find((r) => r.workflow === "publish.yml");
          assert.equal(publish.results.darwin.result, "success");
          assert.equal(publish.rows.filter((j) => j.job === "darwin").length, 1);
          assert.deepEqual(
            publish.rows
              .filter((j) => j.job === "binaries")
              .map((j) => j.target)
              .sort(),
            [
              "x86_64-unknown-linux-gnu",
              "aarch64-unknown-linux-gnu",
              "x86_64-pc-windows-msvc",
              "aarch64-pc-windows-msvc",
            ].sort(),
          );
          assert.equal(
            resolved.some((r) => r.workflow === "release.yml"),
            false,
            "archives wait for exact build artifacts",
          );
        }
      }
      for (let optional = 0; optional < 8; optional++)
        lifecycles.push({
          id: `${diff}/${ownership}/publish-${optional}`,
          optionalPublish: {
            crates: Boolean(optional & 1),
            pypi: Boolean(optional & 2),
            npm: Boolean(optional & 4),
          },
          runs: [
            "pr-synchronize",
            "base-push",
            "pr-opened",
            "release-pr-merge",
            "release-tag",
            "release-published",
            "downstream",
          ].flatMap((label) => (label === "pr-opened" ? [] : byClass[label])),
        });
    }
  // A source change's lifecycle contains its ordinary PR AND the subsequent automation release PR.
  for (const lifecycle of lifecycles) {
    const [diff, ownership] = lifecycle.id.split("/");
    const releasePR = runs
      .filter((r) => r.scenario === "pr-opened/version-only/same-repository")
      .map((r) => r.id);
    lifecycle.runs.push(...releasePR);
    assert.ok(lifecycle.runs.length > 0, `${diff}/${ownership}`);
  }
  mkdirSync(".github/.telemetry", { recursive: true });
  writeFileSync(
    ".github/.telemetry/macos-policy.json",
    `${JSON.stringify(
      { schema_version: 2, sourceDigest: sourceDigest(), scenarios, runs, lifecycles },
      null,
      2,
    )}\n`,
  );
});

// llmlint: ignore[shell_test_tiers_stay_split] scenarioRuns resolves visual-docs' capture matrix through the real screencomp reader the reusable workflow runs, as the task requires; deterministic, with no network, service or model.
test("base master pushes and automatic diagnostic attempts never spend Mac", () => {
  for (const event_name of ["push", "workflow_run", "schedule", "repository_dispatch", "release"]) {
    const e = scenario("base-push", event_name, undefined, "source", "same-repository");
    e.ref = "refs/heads/master";
    e.inputs.macos_diagnostic = true;
    assert.equal(
      resolveRun(graph, "publish.yml", e, { macosRequired: false }).results.darwin.result,
      event_name === "push" ? "success" : "skipped",
    );
    const runs = scenarioRuns(graph, e, { macosRequired: false });
    assert.deepEqual(
      runs.flatMap((r) => r.rows).filter((j) => j.requested && j.runner.startsWith("macos-")),
      [],
    );
  }
});

// llmlint: ignore[shell_test_tiers_stay_split] This task mandates real subprocess boundaries in the deterministic workflow-recording target; these are integrated contract proofs without external-service or model probes.
test("required carrier command propagates third-party results and distinguishes authorized omission", () => {
  const ci = graph["ci.yml"];
  const carrier = ci.jobs["mac-result"];
  assert.equal(carrier.name, "check (macos-latest)");
  assert.match(carrier.if, /always\(\)/);
  assert.deepEqual(carrier.needs, ["policy", "mac-check"]);
  const step = carrier.steps.find((s) => s.run);
  const command = step.run;
  assert.equal(command, "node .github/required-result.mjs");
  for (const policy of ["success", "failure", "cancelled", "skipped", undefined])
    for (const mac of ["success", "failure", "cancelled", "skipped", undefined])
      for (const required of ["true", "false", "", undefined]) {
        const needs = {
          policy: {
            result: policy,
            outputs: required === undefined ? {} : { macosRequired: required },
          },
          "mac-check": { result: mac, outputs: {} },
        };
        // The carrier's env is evaluated from ci.yml, so a miswired variable fails here.
        const result = spawnSync("bash", ["-c", command], {
          encoding: "utf8",
          env: { ...process.env, ...stepEnv(step, { needs, github: {} }) },
        });
        const allowed =
          policy === "success" &&
          ((required === "true" && mac === "success") ||
            (required === "false" && mac === "skipped"));
        assert.equal(
          result.status === 0,
          allowed,
          JSON.stringify({ policy, mac, required, stdout: result.stdout, stderr: result.stderr }),
        );
        if (allowed && required === "false") assert.match(result.stdout, /no Mac tests ran/);
      }
  const e = scenario("pr-synchronize", "pull_request", "synchronize", "source", "same-repository");
  for (const outcome of ["failure", "cancelled", "skipped"]) {
    const resolved = resolveRun(
      graph,
      "ci.yml",
      e,
      { macosRequired: true },
      { "ci.yml:policy": outcome },
    );
    assert.equal(resolved.results["mac-check"].result, "success");
    assert.equal(resolved.rows.find((j) => j.job === "mac-result").requested, true);
    assert.equal(resolved.results["mac-result"].result, "failure");
  }
  for (const outcome of ["failure", "cancelled", "skipped"]) {
    const resolved = resolveRun(
      graph,
      "ci.yml",
      e,
      { macosRequired: true },
      { "ci.yml:mac-check": outcome },
    );
    assert.equal(resolved.results["mac-result"].result, "failure");
  }
  assert.equal(
    resolveRun(graph, "ci.yml", e, { macosRequired: false }).results["mac-result"].result,
    "success",
  );
});

// llmlint: ignore[shell_test_tiers_stay_split] resolveRun drives the required carrier as its real result-handling subprocess, the boundary the task requires; deterministic, with no network, service or model.
test("routing resolver rejects unsupported calls, runners, needs and matrix inputs", () => {
  const e = scenario("pr-opened", "pull_request", "opened", "source", "same-repository");
  for (const mutation of [
    (g) => {
      // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
      g["ci.yml"].jobs["mac-check"]["runs-on"] = "${{ vars.unknown }}";
    },
    (g) => {
      g["ci.yml"].jobs["mac-check"].uses = "other/repo/workflow.yml@v1";
    },
    (g) => {
      g["ci.yml"].jobs["mac-check"].needs = ["missing"];
    },
    (g) => {
      // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
      g["ci.yml"].jobs["mac-check"].strategy = { matrix: { os: "${{ vars.missing }}" } };
    },
  ]) {
    const broken = structuredClone(graph);
    mutation(broken);
    assert.throws(() => resolveRun(broken, "ci.yml", e, { macosRequired: true }), /unresolved/);
  }
  assert.deepEqual(
    matrixRows({
      os: ["linux", "mac"],
      arch: ["a", "b"],
      exclude: [{ os: "mac", arch: "a" }],
      include: [
        { os: "linux", extra: 1 },
        { os: "win", arch: "a" },
      ],
    }),
    [
      { os: "linux", arch: "a", extra: 1 },
      { os: "linux", arch: "b", extra: 1 },
      { os: "mac", arch: "b" },
      { os: "win", arch: "a" },
    ],
  );
  // Exclusion applies to the base combinations only, so an include row that
  // names an excluded value is a new combination, as GitHub expands it.
  assert.deepEqual(
    matrixRows({
      os: ["linux", "mac"],
      exclude: [{ os: "mac" }],
      include: [{ os: "mac", extra: 1 }],
    }),
    [{ os: "linux" }, { os: "mac", extra: 1 }],
  );
});

// llmlint: ignore[shell_test_tiers_stay_split] This task mandates real subprocess boundaries in the deterministic workflow-recording target; these are integrated contract proofs without external-service or model probes.
test("release artifact authority retains every platform and enforces pre-publication Darwin proofs", () => {
  const platforms = JSON.parse(
    execFileSync(
      "python3",
      [
        "-c",
        "import json,tomllib;print(json.dumps(tomllib.load(open('release-platforms.toml','rb'))['platform']))",
      ],
      { encoding: "utf8" },
    ),
  );
  // The Linux native journey executes these helpers; Mac execution belongs to
  // the existing native CI lane. Preserve both original bundle assertions here.
  const ciBundle = graph["ci.yml"].jobs["mac-check"].steps.map((s) => s.run ?? "").join("\n");
  assert.match(ciBundle, /scripts\/smoke-python-bundle.sh/);
  assert.match(ciBundle, /scripts\/smoke-npm-bundle.sh/);
  const publish = graph["publish.yml"].jobs;
  // Linux cannot execute Darwin/Rosetta. Native packaging is exercised on the
  // host through release-packaging:packaging; these assertions preserve the
  // Mac job's runtime commands for the actual Apple Silicon runner to execute.
  const darwin = publish.darwin.steps.flatMap((s) => (s.run ? [s.run] : [])).join("\n");
  for (const p of platforms) {
    if (p.target.includes("apple")) assert.ok(darwin.includes(p.target));
    else
      assert.ok(
        publish.binaries.strategy.matrix.include.some(
          (r) => r.target === p.target && r.os === p.runner && r.bin === p.bin,
        ),
      );
  }
  // Both aggregation points verify every declared archive through the one
  // script that reads release-platforms.toml (scripts/verify-release-archive-test.sh
  // drives it over staged products).
  for (const job of [graph["release.yml"].jobs.upload, publish.products])
    assert.ok(
      job.steps.some((s) => /bash scripts\/verify-staged-archives\.sh products /.test(s.run ?? "")),
    );
  // The upload ensures the tag's release itself (scripts/ensure-github-release-test.sh)
  // before uploading, rather than relying on semantic-release's GitHub step.
  const upload = graph["release.yml"].jobs.upload.steps.map((s) => s.run ?? "").join("\n");
  const ensured = upload.indexOf('bash scripts/ensure-github-release.sh "$TAG" CHANGELOG.md');
  assert.ok(ensured >= 0 && ensured < upload.indexOf("gh release upload"));
  assert.doesNotMatch(upload, /gh release (create|edit|delete)/);
  // The Windows install proof waits on each registry for the matrix target's
  // own platform package and wheel. Its run bodies need a Windows runner and
  // the live registries, so they are held structurally here; the helper they
  // call is driven end to end by scripts/await-registry-install-test.sh.
  const verifyWindows = publish["verify-windows"].steps;
  for (const [registry, runs] of [
    ["pypi", "verify_bundled.py"],
    ["npm", "verify-bundled.mjs"],
  ]) {
    const step = verifyWindows.find((s) =>
      (s.run ?? "").includes(`bash scripts/await-registry-install.sh ${registry} "$TARGET"`),
    );
    assert.ok(step, registry);
    // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
    assert.equal(step.env.TARGET, "${{ matrix.target }}");
    assert.ok(step.run.indexOf("await-registry-install.sh") < step.run.indexOf(runs), registry);
    assert.doesNotMatch(step.run, /for i in|sleep/);
  }
  for (const script of [
    "stage-release-product.sh",
    "verify-release-archive.sh",
    "smoke-python-bundle.sh",
    "smoke-npm-bundle.sh",
  ])
    assert.ok(darwin.includes(script));
  // macOS ships Apple Silicon only: the one Mac job builds and proves arm64
  // natively, and no workflow or declaration names an Intel macOS target.
  assert.deepEqual(
    platforms.filter((p) => p.target.includes("apple")).map((p) => p.target),
    ["aarch64-apple-darwin"],
  );
  assert.doesNotMatch(darwin, /x86_64|rosetta|arch -/i);
  assert.ok(!publish.darwin.steps.some((s) => s.with?.architecture));
  for (const file of [
    ...readdirSync(".github/workflows").map((f) => `.github/workflows/${f}`),
    "release-platforms.toml",
    "release-targets.toml",
    "rust-toolchain.toml",
    ".releaserc.json",
    "sdks/typescript/package.json",
  ])
    assert.doesNotMatch(readFileSync(file, "utf8"), /x86_64-apple-darwin|darwin-x64/, file);
  assert.deepEqual(publish.products.needs, ["binaries", "darwin"]);
  for (const job of ["crates", "pypi", "npm"]) {
    assert.equal(publish[job].needs, "products");
    assert.equal(publish[job]["runs-on"], "ubuntu-latest");
  }
  const release = graph["release.yml"];
  assert.deepEqual(release.on.workflow_run.workflows, ["publish"]);
  assert.equal(release.jobs.upload["runs-on"], "ubuntu-latest");
  // Actions artifact retrieval is the forge boundary doubled by the production
  // packaging journey. Its real shell commands run over builder-produced
  // artifacts; these assertions preserve the exact-run/head request arguments
  // that GitHub's hosted action, unavailable locally, sends to that boundary.
  const download = release.jobs.upload.steps.find((s) => s.uses === "actions/download-artifact@v4");
  // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
  assert.equal(download.with["run-id"], "${{ github.event.workflow_run.id }}");
  // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
  assert.equal(release.jobs.upload.steps[0].with.ref, "${{ github.event.workflow_run.head_sha }}");
  for (const invalid of [
    { event: "workflow_dispatch" },
    { head_repository: { full_name: "fork/skilltest" } },
    { head_branch: "main" },
    { head_branch: "v0.0.0" },
    { conclusion: "cancelled" },
  ]) {
    const e = scenario("downstream", "workflow_run", undefined, "source", "same-repository");
    Object.assign(e.workflow_run, invalid);
    assert.equal(
      resolveRun(graph, "release.yml", e, { macosRequired: false }).results.upload.result,
      "skipped",
    );
  }
});

// llmlint: ignore[shell_test_tiers_stay_split] This task mandates real subprocess boundaries in the deterministic workflow-recording target; these are integrated contract proofs without external-service or model probes.
test("budget reporters consume recorded telemetry and refuse stale/missing input", () => {
  for (const metric of ["jobs-per-run", "runs-per-change"]) {
    const result = spawnSync(
      process.execPath,
      [
        ".github/macos-budget.mjs",
        "--metric",
        metric,
        "--telemetry",
        ".github/.telemetry/macos-policy.json",
      ],
      { encoding: "utf8" },
    );
    assert.equal(result.status, 0, result.stderr);
    assert.equal(typeof JSON.parse(result.stdout).value, "number");
  }
  const missing = spawnSync(
    process.execPath,
    [
      ".github/macos-budget.mjs",
      "--metric",
      "jobs-per-run",
      "--telemetry",
      ".github/.telemetry/missing.json",
    ],
    { encoding: "utf8" },
  );
  assert.notEqual(missing.status, 0);
  writeFileSync(
    ".github/.telemetry/stale.json",
    JSON.stringify({
      ...JSON.parse(readFileSync(".github/.telemetry/macos-policy.json", "utf8")),
      sourceDigest: "stale",
    }),
  );
  const stale = spawnSync(
    process.execPath,
    [
      ".github/macos-budget.mjs",
      "--metric",
      "jobs-per-run",
      "--telemetry",
      ".github/.telemetry/stale.json",
    ],
    { encoding: "utf8" },
  );
  assert.notEqual(stale.status, 0);
  assert.match(stale.stderr, /stale/);
});

// llmlint: ignore[shell_test_tiers_stay_split] The task requires real Git/classifier boundaries in this deterministic workflow-recording suite; separating them would break the mandated integrated test target.
test("release tag/version/exact-head checks drive the production command", (t) => {
  const h = history(t);
  const run = (tag, version, head, tagHead) =>
    spawnSync("bash", ["scripts/check-release-identity.sh", tag, version, head, tagHead], {
      encoding: "utf8",
    });
  assert.equal(run("v0.2.0", "0.2.0", h.release, h.release).status, 0);
  for (const [tag, version, head, tagHead] of [
    ["v0.2.0", "0.1.0", h.release, h.release],
    ["v0.2.0", "0.2.0", h.source, h.release],
    ["v0.2.0", "0.2.0", "unknown", h.release],
  ]) {
    const result = run(tag, version, head, tagHead);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /exact commit disagree/);
  }
  assert.ok(
    graph["publish.yml"].jobs.darwin.steps.some((s) =>
      s.run?.includes("scripts/check-release-identity.sh"),
    ),
  );
  assert.ok(
    graph["release.yml"].jobs.upload.steps.some((s) =>
      s.run?.includes("scripts/check-release-identity.sh"),
    ),
  );
});

// llmlint: ignore[shell_test_tiers_stay_split] The task requires real Git/classifier boundaries in this deterministic workflow-recording suite; separating them would break the mandated integrated test target.
test("forged and unreadable PRs drive the actual graph into required Mac coverage", (t) => {
  const h = history(t);
  for (const input of [
    "{",
    "null",
    event({
      pull_request: {
        title: "chore(release): 0.2.0",
        head: { ref: "forged-release", repo: { full_name: "nickderobertis/skilltest" } },
      },
    }),
  ]) {
    const classified = classifyCLI(h, input);
    const e = scenario(
      "pr-synchronize",
      "pull_request",
      "synchronize",
      "version-only",
      "same-repository",
    );
    const runs = scenarioRuns(graph, e, classified);
    assert.equal(runs.find((r) => r.workflow === "ci.yml").results["mac-check"].result, "success");
    for (const name of ["check (macos-latest)", "check (ubuntu-latest)", "llmlint", "pr-title"])
      assert.ok(runs.flatMap((r) => r.rows).some((j) => j.name === name && j.requested));
  }
});

// The gate's own judge: `onebudgetspec check`, the command github-workflows:budgets
// runs, reporting each budget's verdict as JSON.
const checkBudgets = (...paths) => {
  const result = spawnSync("bunx", ["onebudgetspec", "check", "--json", ...paths], {
    encoding: "utf8",
  });
  const results = JSON.parse(result.stdout).results;
  const verdicts = Object.fromEntries(results.map((budget) => [budget.id, budget.verdict]));
  const actuals = Object.fromEntries(results.map((budget) => [budget.id, budget.actual]));
  return { status: result.status, stderr: result.stderr, verdicts, actuals };
};

// llmlint: ignore[shell_test_tiers_stay_split] This task mandates real subprocess boundaries in the deterministic workflow-recording target; these are integrated contract proofs without external-service or model probes.
test("onebudgetspec alone judges an induced matrix expansion", () => {
  const original = JSON.parse(readFileSync(".github/.telemetry/macos-policy.json", "utf8"));
  const mutated = structuredClone(graph);
  const platforms = JSON.parse(
    execFileSync(
      "python3",
      [
        "-c",
        "import json,tomllib;print(json.dumps(tomllib.load(open('release-platforms.toml','rb'))['platform']))",
      ],
      { encoding: "utf8" },
    ),
  );
  mutated["ci.yml"].jobs["mac-check"].strategy = {
    matrix: { target: platforms.map((p) => p.target) },
  };
  const e = scenario("pr-synchronize", "pull_request", "synchronize", "source", "same-repository");
  const run = resolveRun(mutated, "ci.yml", e, { macosRequired: true });
  const induced = structuredClone(original);
  induced.runs.find((r) => r.id === "pr-synchronize/source/same-repository:ci.yml").jobs = run.rows;
  writeFileSync(".github/.telemetry/induced-matrix.json", JSON.stringify(induced));
  const registered = YAML.parse(readFileSync(".github/budgets.yaml", "utf8"));
  for (const budget of registered.budgets)
    budget.command = [
      process.execPath,
      "../macos-budget.mjs",
      "--metric",
      budget.command[3],
      "--telemetry",
      ".github/.telemetry/induced-matrix.json",
    ];
  writeFileSync(".github/.telemetry/induced-budgets.yaml", YAML.stringify(registered));
  const result = checkBudgets(".github/.telemetry/induced-budgets.yaml");
  assert.equal(result.status, 1, result.stderr);
  assert.equal(result.verdicts["skilltest-macos-jobs-per-run"], "over");
  const downstream = structuredClone(graph);
  downstream["release.yml"].jobs.upload["runs-on"] = "macos-14";
  const extra = resolveRun(
    downstream,
    "release.yml",
    scenario("downstream", "workflow_run", undefined, "source", "same-repository"),
    { macosRequired: false },
  );
  const lifecycle = structuredClone(original);
  lifecycle.runs.find((r) => r.id === "downstream/source/same-repository:release.yml").jobs =
    extra.rows;
  writeFileSync(".github/.telemetry/induced-lifecycle.json", JSON.stringify(lifecycle));
  for (const budget of registered.budgets)
    budget.command[5] = ".github/.telemetry/induced-lifecycle.json";
  writeFileSync(".github/.telemetry/induced-budgets.yaml", YAML.stringify(registered));
  const overLifecycle = checkBudgets(".github/.telemetry/induced-budgets.yaml");
  assert.equal(overLifecycle.status, 1, overLifecycle.stderr);
  assert.equal(overLifecycle.verdicts["skilltest-macos-runs-per-change"], "over");
  // The control: the committed graph measures below each induced one. Whether it is
  // within the committed thresholds is github-workflows:budgets' verdict, not this
  // test's, so a tightened threshold fails that gate rather than this test.
  const committed = checkBudgets(".github/budgets.yaml");
  assert.ok(
    committed.actuals["skilltest-macos-jobs-per-run"] <
      result.actuals["skilltest-macos-jobs-per-run"],
  );
  assert.ok(
    committed.actuals["skilltest-macos-runs-per-change"] <
      overLifecycle.actuals["skilltest-macos-runs-per-change"],
  );
  const manual = original.runs.find((r) => r.manual).id;
  for (const [mutate, message] of [
    [(t) => t.lifecycles[0].runs.push("missing-run"), /unresolved lifecycle run/],
    [
      (t) => {
        t.runs = [];
      },
      /empty or duplicate run telemetry/,
    ],
    [(t) => t.runs.push(structuredClone(t.runs[0])), /empty or duplicate run telemetry/],
    [(t) => t.lifecycles[0].runs.push(t.lifecycles[0].runs[0]), /duplicate lifecycle run/],
    [
      (t) => {
        t.lifecycles[0].runs = [];
      },
      /references no runs/,
    ],
    [(t) => t.lifecycles[0].runs.push(manual), /manual diagnostic in automatic lifecycle/],
    [(t) => t.scenarios.pop(), /incomplete workload: missing/],
    [(t) => t.scenarios.push(structuredClone(t.scenarios[0])), /duplicate scenario/],
    [
      (t) => {
        t.lifecycles = t.lifecycles.slice(1);
      },
      /incomplete workload: no/,
    ],
    [
      (t) => {
        t.runs[0].scenario = "unrecorded";
      },
      /names no recorded scenario/,
    ],
    // An execution record missing a triggered run, a job row or a lifecycle
    // stage would undercount Mac spending, so each is refused.
    [
      (t) => {
        t.runs = t.runs.filter((r) => r.id !== "schedule/source/fork:visual-docs.yml");
      },
      /schedule\/source\/fork has no run for visual-docs.yml/,
    ],
    [
      (t) => {
        const run = t.runs.find((r) => r.id === "release-tag/source/fork:publish.yml");
        run.jobs = run.jobs.filter((j) => j.job !== "darwin");
      },
      /incomplete run release-tag\/source\/fork:publish.yml: no job row for darwin/,
    ],
    [
      (t) => {
        const run = t.runs.find((r) => r.id === "release-pr-merge/source/fork:visual-docs.yml");
        run.jobs = [];
      },
      /no job row for visual-docs/,
    ],
    [
      (t) => {
        t.lifecycles[0].runs = t.lifecycles[0].runs.filter((id) => !id.startsWith("release-tag/"));
      },
      /incomplete lifecycle source\/same-repository\/publish-0: omits release-tag/,
    ],
    [
      (t) => {
        t.lifecycles[0].runs = t.lifecycles[0].runs.filter(
          (id) => !id.startsWith("pr-opened/version-only/same-repository:"),
        );
      },
      /omits pr-opened\/version-only\/same-repository/,
    ],
    // Removing a record together with its declaration is caught against the
    // committed workflows, not just against the telemetry itself.
    [
      (t) => {
        const run = t.runs.find((r) => r.id === "release-tag/source/fork:publish.yml");
        run.declaredJobs = run.declaredJobs.filter((j) => j !== "darwin");
        run.jobs = run.jobs.filter((j) => j.job !== "darwin");
      },
      /release-tag\/source\/fork:publish.yml declares .* but publish.yml declares .*darwin/,
    ],
    [
      (t) => {
        const id = "release-tag/source/same-repository:publish.yml";
        t.runs = t.runs.filter((r) => r.id !== id);
        const scenario = t.scenarios.find((s) => s.label === "release-tag/source/same-repository");
        scenario.workflows = scenario.workflows.filter((w) => w !== "publish.yml");
        for (const lifecycle of t.lifecycles)
          lifecycle.runs = lifecycle.runs.filter((ref) => ref !== id);
      },
      /release-tag\/source\/same-repository records \[.*\] but the committed workflows fire \[.*publish.yml/,
    ],
  ]) {
    const malformed = structuredClone(original);
    mutate(malformed);
    writeFileSync(".github/.telemetry/malformed.json", JSON.stringify(malformed));
    const invalid = spawnSync(
      process.execPath,
      [
        ".github/macos-budget.mjs",
        "--metric",
        "jobs-per-run",
        "--telemetry",
        ".github/.telemetry/malformed.json",
      ],
      { encoding: "utf8" },
    );
    assert.notEqual(invalid.status, 0, String(message));
    assert.match(invalid.stderr, message);
  }
});

test("workflow decoder refuses fields it does not model instead of dropping them", () => {
  for (const [mutate, message] of [
    [
      (w) => {
        w.jobs["mac-check"]["continue-on-error"] = true;
      },
      /continue-on-error/,
    ],
    [
      (w) => {
        w.jobs["mac-check"]["runner-group"] = "mac";
      },
      /unsupported field runner-group/,
    ],
    [
      (w) => {
        w.jobs["mac-check"].steps[0].retry = 3;
      },
      /unsupported field retry/,
    ],
    [
      (w) => {
        w.jobs["mac-check"].strategy = { matrix: {}, retries: 2 };
      },
      /unsupported field retries/,
    ],
  ]) {
    const raw = YAML.parse(readFileSync(".github/workflows/ci.yml", "utf8"));
    mutate(raw);
    assert.throws(() => validateWorkflow(raw), message);
  }
});

// llmlint: ignore[shell_test_tiers_stay_split] Each release script's version grammar is exercised through its own interpreter, which is the drift this test exists to catch; no network, service or model is reached.
test("every release script accepts exactly the classifier's version grammar", (t) => {
  const samples = [
    "0.12.2",
    "10.0.0",
    "1.2.3-rc.1",
    "1.2.3+build.5",
    "1.2.3-alpha-1",
    "1.2",
    "1.2.3.4",
    "v1.2.3",
    "1.2.3-",
    "1.2.3-rc+b",
    "1.2.3-rc_1",
    "1.2.3 ",
    "",
  ];
  const python = (path) =>
    JSON.parse(
      execFileSync(
        "python3",
        [
          "-c",
          `import importlib.util,json,sys
spec=importlib.util.spec_from_file_location("m",sys.argv[1]);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
print(json.dumps([bool(m.VERSION.fullmatch(v)) for v in json.loads(sys.argv[2])]))`,
          path,
          JSON.stringify(samples),
        ],
        { encoding: "utf8" },
      ),
    );
  const sha = "a".repeat(40);
  const shell = samples.map(
    (v) =>
      spawnSync("bash", ["scripts/check-release-identity.sh", `v${v}`, v, sha, sha], {
        encoding: "utf8",
      }).status === 0,
  );
  // set-version.sh writes the version into the repository after validating it,
  // so it runs from a scratch copy whose cargo stops it at its first write step.
  const root = mkdtempSync(
    join(process.env.ONEPIPELINE_NODE_SCRATCH_DIR ?? "/tmp", "set-version-"),
  );
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "scripts"));
  mkdirSync(join(root, "bin"));
  writeFileSync(join(root, "scripts", "set-version.sh"), readFileSync("scripts/set-version.sh"));
  writeFileSync(join(root, "bin", "cargo"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
  const writer = samples.map((v) => {
    const result = spawnSync("bash", [join(root, "scripts", "set-version.sh"), v], {
      cwd: root,
      env: { ...process.env, PATH: `${join(root, "bin")}:${process.env.PATH}` },
      encoding: "utf8",
    });
    assert.notEqual(result.status, 0, "the scratch copy must stop before writing a lockfile");
    if (/refresh Cargo\.lock failed/.test(result.stderr)) return true;
    assert.match(result.stderr, /is not a semver version|requires a semver version/);
    return false;
  });
  const verifier = samples.map((v) => {
    const result = spawnSync(
      "bash",
      ["scripts/verify-release-archive.sh", root, "x86_64-unknown-linux-gnu", "skilltest", v],
      { encoding: "utf8" },
    );
    assert.notEqual(result.status, 0, "the scratch directory holds no archive");
    return !/is not X\.Y\.Z|usage:/.test(result.stderr);
  });
  const consumer = samples.map((v) => {
    const result = spawnSync(
      "bash",
      ["scripts/await-registry-install.sh", "npm", "x86_64-pc-windows-msvc", v, root],
      { encoding: "utf8" },
    );
    assert.notEqual(result.status, 0, "the scratch directory is no npm consumer");
    return !/is not X\.Y\.Z/.test(result.stderr);
  });
  const expected = samples.map((v) => releaseVersion.test(v));
  assert.ok(expected.some(Boolean) && !expected.every(Boolean));
  assert.deepEqual(python(".github/semantic-version-diff.py"), expected);
  assert.deepEqual(python("scripts/stage-and-verify-release-product.py"), expected);
  assert.deepEqual(shell, expected);
  assert.deepEqual(writer, expected);
  assert.deepEqual(verifier, expected);
  assert.deepEqual(consumer, expected);
});

// llmlint: ignore[shell_test_tiers_stay_split] loadGraph reads the lock and fixture relative to its working directory, so each corruption runs it in a scratch copy; no network, service or model is reached.
test("locked reusable workflow bytes, digest and annotations refuse corruption", (t) => {
  const root = mkdtempSync(
    join(process.env.ONEPIPELINE_NODE_SCRATCH_DIR ?? "/tmp", "reusable-lock-"),
  );
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const lock = JSON.parse(readFileSync(".github/reusable-workflows.json", "utf8"));
  const [entry] = Object.values(lock);
  const fixture = readFileSync(entry.path, "utf8");
  const [annotation] = entry.annotations;
  const indent = annotation.before.slice(
    0,
    annotation.before.length - annotation.before.trimStart().length,
  );
  const marker = `${indent}# llmlint: ignore[comments_earn_their_place] ${annotation.reason}\n`;
  const load = (fixtureText, lockDoc) => {
    const dir = mkdtempSync(join(root, "case-"));
    mkdirSync(join(dir, ".github/workflows"), { recursive: true });
    mkdirSync(join(dir, entry.path, ".."), { recursive: true });
    writeFileSync(join(dir, entry.path), fixtureText);
    writeFileSync(join(dir, ".github/reusable-workflows.json"), JSON.stringify(lockDoc));
    return spawnSync(
      process.execPath,
      [
        "--input-type=module",
        "-e",
        `import { loadGraph } from ${JSON.stringify(resolve(".github/workflow-graph.mjs"))}; loadGraph();`,
      ],
      { cwd: dir, encoding: "utf8" },
    );
  };
  assert.equal(load(fixture, lock).status, 0);
  for (const [text, lockDoc, message] of [
    [`${fixture}\n# drifted\n`, lock, /digest mismatch/],
    [fixture.replace(marker, ""), lock, /annotation moved, duplicated or missing/],
    [
      fixture.replace(
        `${marker}${annotation.before}`,
        `${marker}${annotation.before}\n${marker}${annotation.before}`,
      ),
      lock,
      /annotation moved, duplicated or missing/,
    ],
    [
      fixture,
      { ...lock, [Object.keys(lock)[0]]: { ...entry, sha256: "0".repeat(64) } },
      /digest mismatch/,
    ],
  ]) {
    const result = load(text, lockDoc);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, message);
  }
});

// llmlint: ignore[shell_test_tiers_stay_split] resolveRun drives the carrier and the screencomp reader as their real subprocesses, the boundaries the task requires; deterministic, with no network, service or model.
test("workflow decoder rejects unsupported step controls and policy output drift", () => {
  for (const control of ["continue-on-error", "timeout-minutes"]) {
    const broken = structuredClone(graph);
    broken["ci.yml"].jobs["mac-check"].steps[0][control] = true;
    assert.throws(() => validateWorkflow(broken["ci.yml"]), /step outcome control/);
  }
  const broken = structuredClone(graph);
  // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
  broken["ci.yml"].jobs.policy.outputs.macosRequired = "${{ steps.other.outputs.macosRequired }}";
  assert.throws(
    () =>
      resolveRun(
        broken,
        "ci.yml",
        scenario("pr-synchronize", "pull_request", "synchronize", "source", "same-repository"),
        { macosRequired: true },
      ),
    /policy output mapping/,
  );
  // The output names step `classify`; the command under another id produces nothing.
  const renamed = structuredClone(graph);
  for (const step of renamed["ci.yml"].jobs.policy.steps)
    if (step.id === "classify") step.id = "classifier";
  assert.throws(
    () =>
      resolveRun(
        renamed,
        "ci.yml",
        scenario("pr-synchronize", "pull_request", "synchronize", "source", "same-repository"),
        { macosRequired: true },
      ),
    /policy output mapping/,
  );
  const reader = structuredClone(graph);
  const reusable = Object.keys(reader).find((f) => f.startsWith("nickderobertis/screencomp/"));
  for (const step of reader[reusable].jobs.arches.steps) if (step.id === "read") step.id = "other";
  assert.throws(
    () =>
      resolveRun(
        reader,
        "visual-docs.yml",
        scenario("pr-synchronize", "pull_request", "synchronize", "source", "same-repository"),
        { macosRequired: true },
      ),
    /screencomp matrix producer/,
  );
});

// llmlint: ignore[shell_test_tiers_stay_split] resolveRun reads the capture matrix through the real screencomp reader the reusable workflow runs, as the task requires of dynamic reusable outputs; it is deterministic and reaches no network, service or model.
test("a caller's arches input drives the reusable capture matrix and its runners", () => {
  const e = scenario("pr-synchronize", "pull_request", "synchronize", "source", "same-repository");
  const overridden = structuredClone(graph);
  overridden["visual-docs.yml"].jobs["visual-docs"].with.arches = '["aarch64","x86_64"]';
  const captures = (g) =>
    resolveRun(g, "visual-docs.yml", e, { macosRequired: true })
      .rows.filter((row) => row.job === "capture")
      .map((row) => `${row.name}@${row.runner}`)
      .sort();
  assert.deepEqual(captures(overridden), [
    "capture (aarch64)@ubuntu-24.04-arm",
    "capture (x86_64)@ubuntu-latest",
  ]);
  // Without the input the matrix is read from screencomp.toml through the real reader.
  assert.deepEqual(captures(graph), ["capture (x86_64)@ubuntu-latest"]);
});

// llmlint: ignore[shell_test_tiers_stay_split] The carrier runs as its real result-handling subprocess, the boundary the task requires its outcomes be driven through; no network, service or model is reached.
test("workflow and job env reach the carrier; job conditions cannot read env", () => {
  assert.equal(graph["e2e-claude.yml"].env?.CARGO_TERM_COLOR, "always");
  const reusable = Object.keys(graph).find((f) => f.startsWith("nickderobertis/screencomp/"));
  assert.match(graph[reusable].jobs.capture.env?.SHOTS_OUT ?? "", /matrix\.arch/);
  const e = scenario("pr-synchronize", "pull_request", "synchronize", "source", "same-repository");
  const carrier = (g) =>
    resolveRun(g, "ci.yml", e, { macosRequired: true }).results["mac-result"].result;
  assert.equal(carrier(graph), "success");
  // The same variable supplied at job level still reaches the command...
  const lifted = structuredClone(graph);
  const job = lifted["ci.yml"].jobs["mac-result"];
  const step = job.steps.find((s) => s.run);
  const { MACOS_REQUIRED, ...rest } = step.env;
  job.env = { MACOS_REQUIRED };
  step.env = rest;
  assert.equal(carrier(lifted), "success");
  // ...and without it anywhere the carrier refuses to claim the Mac lane ran.
  job.env = undefined;
  assert.equal(carrier(lifted), "failure");
  const conditioned = structuredClone(graph);
  conditioned["ci.yml"].jobs["mac-check"].if = "env.FORCE == 'true'";
  assert.throws(
    () => resolveRun(conditioned, "ci.yml", e, { macosRequired: true }),
    /unsupported env reference/,
  );
});

// llmlint: ignore[shell_test_tiers_stay_split] The classify step's own command runs against a generated Git history, the real boundary its routing depends on; no network, service or model is reached.
test("ci.yml's classify step, as wired, classifies the PR's own base and head", (t) => {
  const h = history(t);
  // The checkout's own .github, as the runner sees it; only the installed
  // tooling packages are linked rather than copied.
  cpSync(".github", join(h.dir, ".github"), {
    recursive: true,
    filter: (src) => !/[/\\](node_modules|\.telemetry|\.tools)$/.test(src),
  });
  symlinkSync(resolve(".github/node_modules"), join(h.dir, ".github", "node_modules"));
  const step = graph["ci.yml"].jobs.policy.steps.find((s) => s.id === "classify");
  assert.ok(step?.run);
  for (const [head, releaseOnly] of [
    [h.release, true],
    [h.source, false],
  ]) {
    const payload = event();
    payload.pull_request.base.sha = h.base;
    payload.pull_request.head.sha = head;
    const eventFile = join(h.dir, ".git", "classify-event.json");
    const outputFile = join(h.dir, ".git", "classify-output");
    writeFileSync(eventFile, JSON.stringify(payload));
    writeFileSync(outputFile, "");
    const result = spawnSync("bash", ["-c", step.run], {
      cwd: h.dir,
      encoding: "utf8",
      env: {
        ...process.env,
        ...stepEnv(step, { github: { event: payload } }),
        GITHUB_EVENT_PATH: eventFile,
        GITHUB_EVENT_NAME: "pull_request",
        GITHUB_OUTPUT: outputFile,
      },
    });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(JSON.parse(result.stdout).isReleaseOnly, releaseOnly);
    assert.match(readFileSync(outputFile, "utf8"), new RegExp(`macosRequired=${!releaseOnly}`));
  }
});

// llmlint: ignore[shell_test_tiers_stay_split] Each tool's exit status is its CLI contract, observable only by running it; no network, service or model is reached.
test("release and policy tools exit 2 for invalid invocation and 1 for failures", () => {
  const status = (command, args, input, env = {}) =>
    spawnSync(command, args, { encoding: "utf8", input, env: { ...process.env, ...env } }).status;
  const sha = "a".repeat(40);
  for (const [usage, failure] of [
    [
      [process.execPath, [".github/macos-policy.mjs", "classify", "--event"]],
      // An unreadable event still classifies (fail closed); only an unwritable
      // result is a failure.
      [
        process.execPath,
        [
          ".github/macos-policy.mjs",
          "classify",
          "--event",
          "missing.json",
          "--base",
          "x",
          "--head",
          "y",
        ],
        undefined,
        { GITHUB_OUTPUT: ".github" },
      ],
    ],
    [
      [process.execPath, [".github/macos-budget.mjs", "--metric", "unknown", "--telemetry", "x"]],
      [
        process.execPath,
        [".github/macos-budget.mjs", "--metric", "jobs-per-run", "--telemetry", "missing.json"],
      ],
    ],
    [
      ["python3", [".github/semantic-version-diff.py"]],
      ["python3", [".github/semantic-version-diff.py", "Cargo.toml"], "not = [toml"],
    ],
    [
      ["python3", ["scripts/stage-and-verify-release-product.py"]],
      [
        "python3",
        ["scripts/stage-and-verify-release-product.py", "--check-wheels", "missing-products"],
      ],
    ],
    [
      ["bash", ["scripts/check-release-identity.sh", "v1.2.3"]],
      ["bash", ["scripts/check-release-identity.sh", "v1.2.3", "1.2.4", sha, sha]],
    ],
    [
      ["bash", ["scripts/verify-staged-archives.sh", "missing-products"]],
      ["bash", ["scripts/verify-staged-archives.sh", ".github", "1.2.3"]],
    ],
    [
      [
        "bash",
        [
          "scripts/verify-release-archive.sh",
          ".github",
          "x86_64-unknown-linux-gnu",
          "skilltest",
          "v1",
        ],
      ],
      [
        "bash",
        [
          "scripts/verify-release-archive.sh",
          ".github",
          "x86_64-unknown-linux-gnu",
          "skilltest",
          "1.2.3",
        ],
      ],
    ],
  ]) {
    assert.equal(status(...usage), 2, usage.flat().join(" "));
    assert.equal(status(...failure), 1, failure.flat().join(" "));
  }
});

test("production screencomp reader matches the installer and locked reusable version", () => {
  const caller = graph["visual-docs.yml"].jobs["visual-docs"];
  const installer = readFileSync(".github/setup-screencomp.sh", "utf8");
  const version = installer.match(/screencomp ([0-9]+\.[0-9]+\.[0-9]+)/)?.[1];
  assert.ok(version);
  // The installer uses this input verbatim as the release tag and archive stem. That installer
  // is screencomp's action step, run only inside the reusable workflow on GitHub and fetching
  // from GitHub's releases, so this offline gate asserts the tag it is handed; visual-docs'
  // own run on each pull request is the integration proof that the tag downloads.
  assert.equal(caller.with["screencomp-version"], `v${version}`);
  assert.ok(caller.uses.endsWith(`@v${version}`));
});
