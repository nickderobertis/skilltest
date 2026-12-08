import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import YAML from "yaml";
import { workflow as validateWorkflow } from "../validation.mjs";
import {
  loadGraph,
  matrixRows,
  RELEASE_WORKFLOWS,
  resolveRun,
  triggered,
} from "../workflow-graph.mjs";

// The release path — publish.yml, release.yml and semantic-release.yml — runs only
// from a tag, a completed publish run or a manual dispatch, so no pull request's
// CI exercises it. These tests hold its routing and its release-script contracts.
const graph = loadGraph();
const scratch = process.env.ONEPIPELINE_NODE_SCRATCH_DIR ?? process.env.TMPDIR ?? "/tmp";
// The one version grammar every release script accepts.
const releaseVersion = /^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$/;

/** @param {string} event_name @param {Record<string, unknown>} overrides */
function scenario(event_name, overrides = {}) {
  return {
    event_name,
    ref: "refs/heads/main",
    changed: [],
    repository: { full_name: "nickderobertis/skilltest" },
    sender: { login: "nickderobertis" },
    head_commit: { message: "feat: ordinary change" },
    inputs: { macos_diagnostic: false },
    workflow_run: {
      name: "publish",
      id: 123,
      head_sha: "exact-head",
      head_branch: "v0.13.0",
      head_repository: { full_name: "nickderobertis/skilltest" },
      event: "push",
      conclusion: "success",
    },
    ...overrides,
  };
}
const tag = (name = "v0.13.0") => scenario("push", { ref: `refs/tags/${name}` });
const fired = (e) => RELEASE_WORKFLOWS.filter((file) => triggered(graph[file], e));

// Two commits of a scratch repository, for the scripts that compare real ones.
function commits(t) {
  const dir = mkdtempSync(join(scratch, "release-identity-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const git = (...args) => execFileSync("git", args, { cwd: dir, encoding: "utf8" }).trim();
  git("init", "--quiet");
  git("config", "user.email", "test@example.invalid");
  git("config", "user.name", "Fixture");
  const commit = (text) => {
    writeFileSync(join(dir, "CHANGELOG.md"), text);
    git("add", ".");
    git("commit", "--quiet", "-m", text.trim());
    return git("rev-parse", "HEAD");
  };
  return { release: commit("0.2.0\n"), source: commit("next\n") };
}

test("each release event fires only its workflow, and only a tag publishes", () => {
  assert.deepEqual(fired(tag()), ["publish.yml"]);
  assert.deepEqual(fired(scenario("push")), []);
  assert.deepEqual(fired(scenario("pull_request", { action: "synchronize" })), []);
  assert.deepEqual(fired(scenario("workflow_run", { action: "completed" })), ["release.yml"]);

  const published = resolveRun(graph, "publish.yml", tag());
  for (const job of Object.keys(graph["publish.yml"].jobs))
    assert.equal(published.results[job].result, "success", job);
  // One Apple Silicon job, and one native job per other declared target.
  const mac = published.rows.filter((row) => row.runner.startsWith("macos-"));
  assert.deepEqual(
    mac.map((row) => row.job),
    ["darwin"],
  );
  assert.deepEqual(
    published.rows
      .filter((row) => row.job === "binaries")
      .map((row) => row.target)
      .sort(),
    [
      "aarch64-pc-windows-msvc",
      "aarch64-unknown-linux-gnu",
      "x86_64-pc-windows-msvc",
      "x86_64-unknown-linux-gnu",
    ],
  );
  // The seed tag anchors the first version and builds nothing.
  const seed = resolveRun(graph, "publish.yml", tag("v0.0.0"));
  for (const job of Object.keys(graph["publish.yml"].jobs))
    assert.equal(seed.results[job].result, "skipped", job);
});

test("a manual publish run builds without publishing, and spends Mac only when asked", () => {
  const dispatch = (macos_diagnostic) =>
    resolveRun(
      graph,
      "publish.yml",
      scenario("workflow_dispatch", { inputs: { macos_diagnostic } }),
    );
  for (const diagnostic of [false, true]) {
    const run = dispatch(diagnostic);
    assert.equal(run.results.binaries.result, "success");
    assert.equal(run.results.darwin.result, diagnostic ? "success" : "skipped");
    for (const job of ["crates", "pypi", "npm", "verify-windows"])
      assert.equal(run.results[job].result, "skipped", job);
    assert.equal(
      run.rows.filter((row) => row.requested && row.runner.startsWith("macos-")).length,
      diagnostic ? 1 : 0,
    );
  }
});

test("the manual release lever runs on main only, and never on the release commit", () => {
  const lever = (overrides) =>
    resolveRun(graph, "semantic-release.yml", scenario("workflow_dispatch", overrides)).results
      .release.result;
  assert.equal(lever({}), "success");
  assert.equal(lever({ ref: "refs/heads/topic" }), "skipped");
  assert.equal(lever({ head_commit: { message: "chore(release): 0.13.0" } }), "skipped");
});

test("routing resolver rejects unsupported calls, runners, needs and matrix inputs", () => {
  for (const mutation of [
    (g) => {
      // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
      g["publish.yml"].jobs.darwin["runs-on"] = "${{ vars.unknown }}";
    },
    (g) => {
      g["publish.yml"].jobs.darwin.uses = "other/repo/workflow.yml@v1";
    },
    (g) => {
      g["publish.yml"].jobs.darwin.needs = ["missing"];
    },
    (g) => {
      // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
      g["publish.yml"].jobs.darwin.strategy = { matrix: { os: "${{ vars.missing }}" } };
    },
    (g) => {
      g["publish.yml"].jobs.darwin.if = "env.FORCE == 'true'";
    },
  ]) {
    const broken = structuredClone(graph);
    mutation(broken);
    assert.throws(() => resolveRun(broken, "publish.yml", tag()), /unresolved|unsupported env/);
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

// llmlint: ignore[shell_test_tiers_stay_split] The declared platforms are read through python3's tomllib, the reader the release scripts use; deterministic, with no network, service or model.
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
  assert.ok(
    Array.isArray(platforms) && platforms.length > 0,
    "release-platforms.toml declares no platform",
  );
  for (const platform of platforms) {
    for (const field of ["target", "runner", "bin"]) {
      assert.equal(
        typeof platform?.[field],
        "string",
        `release-platforms.toml: a platform has no string ${field}: ${JSON.stringify(platform)}`,
      );
    }
  }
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
    const e = scenario("workflow_run");
    Object.assign(e.workflow_run, invalid);
    assert.equal(resolveRun(graph, "release.yml", e).results.upload.result, "skipped");
  }
  assert.equal(
    resolveRun(graph, "release.yml", scenario("workflow_run")).results.upload.result,
    "success",
  );
});

// llmlint: ignore[shell_test_tiers_stay_split] check-release-identity.sh compares real commits, so the test hands it two from a scratch Git history; no network, service or model is reached.
test("release tag/version/exact-head checks drive the production command", (t) => {
  const h = commits(t);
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

test("workflow decoder refuses fields it does not model instead of dropping them", () => {
  for (const [mutate, message] of [
    [
      (w) => {
        w.jobs.darwin["continue-on-error"] = true;
      },
      /continue-on-error/,
    ],
    [
      (w) => {
        w.jobs.darwin["runner-group"] = "mac";
      },
      /unsupported field runner-group/,
    ],
    [
      (w) => {
        w.jobs.darwin.steps[0].retry = 3;
      },
      /unsupported field retry/,
    ],
    [
      (w) => {
        w.jobs.darwin.strategy = { matrix: {}, retries: 2 };
      },
      /unsupported field retries/,
    ],
    [
      (w) => {
        w.jobs.darwin.steps[0]["continue-on-error"] = true;
      },
      /step outcome control/,
    ],
    [
      (w) => {
        w.jobs.darwin.steps[0]["timeout-minutes"] = 5;
      },
      /step outcome control/,
    ],
  ]) {
    const raw = YAML.parse(readFileSync(".github/workflows/publish.yml", "utf8"));
    mutate(raw);
    assert.throws(() => validateWorkflow(raw), message);
  }
});

// llmlint: ignore[shell_test_tiers_stay_split] Each release script's version grammar is exercised through its own interpreter, which is the drift this test exists to catch; no network, service or model is reached.
test("every release script accepts exactly one version grammar", (t) => {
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
  assert.deepEqual(python("scripts/stage-and-verify-release-product.py"), expected);
  assert.deepEqual(shell, expected);
  assert.deepEqual(writer, expected);
  assert.deepEqual(verifier, expected);
  assert.deepEqual(consumer, expected);
});

// llmlint: ignore[shell_test_tiers_stay_split] Each tool's exit status is its CLI contract, observable only by running it; no network, service or model is reached.
test("release tools exit 2 for invalid invocation and 1 for failures", () => {
  const status = (command, args, input, env = {}) =>
    spawnSync(command, args, { encoding: "utf8", input, env: { ...process.env, ...env } }).status;
  const sha = "a".repeat(40);
  for (const [usage, failure] of [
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

/**
 * bun.lock is JSON with trailing commas; drop each comma that closes an object
 * or array, leaving string contents alone.
 * @param {string} text
 */
function withoutTrailingCommas(text) {
  const closes = /\s*[\]}]/y;
  let out = "";
  let quoted = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (quoted) {
      out += ch;
      if (ch === "\\") out += text[++i] ?? "";
      else if (ch === '"') quoted = false;
    } else if (ch === '"') {
      quoted = true;
      out += ch;
    } else {
      closes.lastIndex = i + 1;
      if (ch !== "," || !closes.test(text)) out += ch;
    }
  }
  return out;
}

// `bun pm pack` reads each workspace's version from bun.lock to rewrite
// `workspace:*`, and bun never refreshes it, so scripts/set-version.sh writes it.
test("bun.lock records every workspace package's own version", () => {
  const lock = JSON.parse(withoutTrailingCommas(readFileSync("bun.lock", "utf8")));
  assert.ok(
    lock?.workspaces !== null &&
      typeof lock?.workspaces === "object" &&
      !Array.isArray(lock.workspaces),
    "bun.lock has no workspaces mapping",
  );
  const workspaces = Object.entries(lock.workspaces).filter(([path]) => path !== "");
  assert.ok(workspaces.length > 0, "bun.lock names no workspace");
  for (const [path, entry] of workspaces) {
    const manifest = JSON.parse(readFileSync(join(path, "package.json"), "utf8"));
    for (const [what, record] of [
      ["bun.lock's entry", entry],
      ["package.json", manifest],
    ]) {
      assert.equal(typeof record?.name, "string", `${path}: ${what} has no string name`);
      // A private workspace that is never packed carries no version in either file.
      assert.ok(
        record.version === undefined || typeof record.version === "string",
        `${path}: ${what} has a version that is not a string`,
      );
    }
    assert.equal(entry.name, manifest.name, path);
    assert.equal(
      entry.version,
      manifest.version,
      `${path}: bun.lock records ${entry.version}; run scripts/set-version.sh ${manifest.version}`,
    );
  }
});
