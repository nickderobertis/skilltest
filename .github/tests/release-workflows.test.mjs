import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { truthy } from "@actions/expressions/result";
import YAML from "yaml";
import { workflow as validateWorkflow } from "../validation.mjs";
import {
  evaluate,
  loadGraph,
  matrixRows,
  RELEASE_WORKFLOWS,
  resolveRun,
  triggered,
} from "../workflow-graph.mjs";

// The release path — release-plz.yml on a push to main, release.yml on the Release it
// publishes — is exercised by no pull request's CI. These tests hold its routing and its
// release-script contracts.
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
    ...overrides,
  };
}
const tag = (name = "v0.13.0") => scenario("push", { ref: `refs/tags/${name}` });
const released = (action = "published") =>
  scenario("release", { action, ref: "refs/tags/v0.13.0", release: { tag_name: "v0.13.0" } });
const fired = (e) => RELEASE_WORKFLOWS.filter((file) => triggered(graph[file], e));
// llmlint: ignore[shell_test_tiers_stay_split] The declared platforms are read through python3's tomllib, the reader the release scripts use; deterministic, with no network, service or model.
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

test("a push to main versions, and only the published Release builds and publishes", () => {
  assert.deepEqual(fired(scenario("push")), ["release-plz.yml"]);
  assert.deepEqual(fired(scenario("push", { ref: "refs/heads/topic" })), []);
  assert.deepEqual(fired(tag()), []);
  assert.deepEqual(fired(scenario("pull_request", { action: "synchronize" })), []);
  assert.deepEqual(fired(released()), ["release.yml"]);
  assert.deepEqual(fired(released("created")), []);

  const run = resolveRun(graph, "release.yml", released());
  for (const job of Object.keys(graph["release.yml"].jobs))
    assert.equal(run.results[job].result, "success", job);
  // A build job that fails publishes nothing platform-independent.
  const broken = resolveRun(graph, "release.yml", released(), {
    "release.yml:build-macos": "failure",
  });
  assert.equal(broken.results.publish.result, "skipped");
});

test("release-plz tags, moves every manifest, then opens the release pull request, on main with a token only", () => {
  const steps = graph["release-plz.yml"].jobs["release-plz"].steps;
  const releasing = [
    "release-plz release --git-token",
    "just bootstrap-node",
    "just release-version",
    "release-plz release-pr --config target/release-plz.toml --git-token",
    "just release-pr",
    'gh pr merge "$pr" --auto --squash',
  ].map((command) => {
    const index = steps.findIndex((s) => (s.run ?? "").includes(command));
    assert.ok(index >= 0, command);
    return index;
  });
  assert.deepEqual(
    releasing,
    [...releasing].sort((a, b) => a - b),
  );
  const runs = (step, ref, enabled) =>
    truthy(
      evaluate(step.if, {
        github: { event_name: "push", ref },
        steps: { guard: { outputs: { enabled } } },
      }),
    );
  for (const index of releasing) {
    assert.equal(runs(steps[index], "refs/heads/main", "true"), true);
    assert.equal(runs(steps[index], "refs/heads/main", "false"), false);
    assert.equal(runs(steps[index], "refs/heads/cache-promote/12", "true"), false);
  }
});

// llmlint: ignore[shell_test_tiers_stay_split] The step is shell written inside the workflow, so what it arms is observable only by running it, here against a gh double that answers from a fixed list; no network, service or model is reached.
test("the auto-merge step arms the release pull request and no other", (t) => {
  const step = graph["release-plz.yml"].jobs["release-plz"].steps.find((s) =>
    (s.run ?? "").includes("gh pr merge"),
  );
  assert.ok(step, "release-plz.yml has no step that arms auto-merge");
  const dir = mkdtempSync(join(scratch, "auto-merge-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const calls = join(dir, "calls");
  // gh: `pr list` answers $OPEN_PRS, cut to the step's own --json fields, through its --jq;
  // anything else is recorded.
  writeFileSync(
    join(dir, "gh"),
    `#!/usr/bin/env bash
set -euo pipefail
if [ "$1 $2" = "pr list" ]; then
  fields="" filter=""
  while [ "$#" -gt 1 ]; do
    case "$1" in
      --json) fields="$2" ;;
      --jq) filter="$2" ;;
    esac
    shift
  done
  [ -n "$fields" ] && [ -n "$filter" ] || exit 64
  jq --arg fields "$fields" 'map(with_entries(select(.key as $k | $fields | split(",") | index($k))))' <<<"$OPEN_PRS" |
    jq -r "$filter"
  exit
fi
echo "$*" >>"$CALLS"
[ -z "\${GH_REFUSES:-}" ] || { echo "gh: HTTP 422" >&2; exit 1; }
`,
    { mode: 0o755 },
  );
  /** @param {object[]} open @param {Record<string, string>} env */
  const arm = (open, env = {}) => {
    writeFileSync(calls, "");
    // The shell a `run:` step gets on a Linux runner.
    const result = spawnSync("bash", ["-e", "-c", step.run], {
      encoding: "utf8",
      env: {
        ...process.env,
        PATH: `${dir}:${process.env.PATH}`,
        CALLS: calls,
        OPEN_PRS: JSON.stringify(open),
        ...env,
      },
    });
    return { status: result.status, stderr: result.stderr, calls: readFileSync(calls, "utf8") };
  };
  const feature = { number: 5, headRefName: "feature/release-plz-notes", isCrossRepository: false };
  // A fork's pull request names its own branch, so the prefix alone says nothing of who opened it.
  const outside = { number: 3, headRefName: "release-plz-lockstep", isCrossRepository: true };
  for (const headRefName of ["release-plz-2026-12-08T10-00-00Z", "release-plz-lockstep"]) {
    const armed = arm([outside, feature, { number: 7, headRefName, isCrossRepository: false }]);
    assert.equal(armed.status, 0, armed.stderr);
    assert.equal(armed.calls, "pr merge 7 --auto --squash\n", headRefName);
  }
  const none = arm([feature]);
  assert.equal(none.status, 0, none.stderr);
  assert.equal(none.calls, "", "it armed a pull request that is not the release's");
  for (const stranger of [outside, { number: 4, headRefName: "release-plz-lockstep" }]) {
    const unarmed = arm([stranger]);
    assert.equal(unarmed.status, 0, unarmed.stderr);
    assert.equal(unarmed.calls, "", "it armed a pull request not known to be this repository's");
  }
  const unnumbered = arm([
    { number: "twelve", headRefName: "release-plz-lockstep", isCrossRepository: false },
  ]);
  assert.equal(unnumbered.status, 1, "a pull request gh did not number left the step green");
  assert.match(unnumbered.stderr, /gh named 'twelve' as the release pull request, not a number/);
  assert.equal(unnumbered.calls, "", "it armed a pull request gh did not number");
  const refused = arm(
    [{ number: 7, headRefName: "release-plz-lockstep", isCrossRepository: false }],
    { GH_REFUSES: "1" },
  );
  assert.notEqual(refused.status, 0, "a refused auto-merge left the step green");
  assert.match(refused.stderr, /HTTP 422/);
});

test("routing resolver rejects unsupported calls, runners, needs and matrix inputs", () => {
  for (const mutation of [
    (g) => {
      // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
      g["release.yml"].jobs["build-macos"]["runs-on"] = "${{ vars.unknown }}";
    },
    (g) => {
      g["release.yml"].jobs["build-macos"].uses = "other/repo/workflow.yml@v1";
    },
    (g) => {
      g["release.yml"].jobs["build-macos"].needs = ["missing"];
    },
    (g) => {
      // biome-ignore lint/suspicious/noTemplateCurlyInString: a literal GitHub Actions expression, compared with the workflow YAML's own text
      g["release.yml"].jobs["build-macos"].strategy = { matrix: { os: "${{ vars.missing }}" } };
    },
    (g) => {
      g["release.yml"].jobs["build-macos"].if = "env.FORCE == 'true'";
    },
  ]) {
    const broken = structuredClone(graph);
    mutation(broken);
    assert.throws(
      () => resolveRun(broken, "release.yml", released()),
      /unresolved|unsupported env/,
    );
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

test("every declared platform is built by its own release job on its own runner", () => {
  assert.ok(
    Array.isArray(platforms) && platforms.length > 0,
    "release-platforms.toml declares no platform",
  );
  for (const platform of platforms) {
    for (const field of ["target", "runner", "job", "bin"]) {
      assert.equal(
        typeof platform?.[field],
        "string",
        `release-platforms.toml: a platform has no string ${field}: ${JSON.stringify(platform)}`,
      );
    }
  }
  const jobs = graph["release.yml"].jobs;
  const rows = resolveRun(graph, "release.yml", released()).rows;
  for (const platform of platforms) {
    assert.ok(jobs[platform.job], `${platform.target}: release.yml has no job ${platform.job}`);
    assert.equal(rows.find((row) => row.job === platform.job)?.runner, platform.runner);
  }
  // Every job besides `publish` builds a declared platform, and installs the
  // Rust target of one it builds.
  for (const [id, job] of Object.entries(jobs)) {
    if (id === "publish") continue;
    const targets = platforms.filter((p) => p.job === id).map((p) => p.target);
    assert.ok(targets.length > 0, `release.yml:${id} builds no declared platform`);
    const rust = job.steps.find((s) =>
      s.uses?.startsWith("actions-rust-lang/setup-rust-toolchain@"),
    );
    assert.ok(
      targets.includes(rust?.with?.target),
      `release.yml:${id} installs no target it builds`,
    );
  }
  assert.deepEqual(
    jobs.publish.needs,
    Object.keys(jobs).filter((id) => id !== "publish"),
  );
  // macOS ships Apple Silicon only, built natively on an Apple Silicon runner.
  assert.deepEqual(
    platforms.filter((p) => p.target.includes("apple")).map((p) => p.target),
    ["aarch64-apple-darwin"],
  );
  assert.ok(!jobs["build-macos"].steps.some((s) => s.with?.architecture));
  for (const file of [
    ...readdirSync(".github/workflows").map((f) => `.github/workflows/${f}`),
    "release-platforms.toml",
    "release-targets.toml",
    "rust-toolchain.toml",
    "scripts/release.sh",
    "sdks/typescript/package.json",
  ])
    assert.doesNotMatch(readFileSync(file, "utf8"), /x86_64-apple-darwin|darwin-x64/, file);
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
});

test("workflow decoder refuses fields it does not model instead of dropping them", () => {
  for (const [mutate, message] of [
    [
      (w) => {
        w.jobs["build-macos"]["continue-on-error"] = true;
      },
      /continue-on-error/,
    ],
    [
      (w) => {
        w.jobs["build-macos"]["runner-group"] = "mac";
      },
      /unsupported field runner-group/,
    ],
    [
      (w) => {
        w.jobs["build-macos"].steps[0].retry = 3;
      },
      /unsupported field retry/,
    ],
    [
      (w) => {
        w.jobs["build-macos"].strategy = { matrix: {}, retries: 2 };
      },
      /unsupported field retries/,
    ],
    [
      (w) => {
        w.jobs["build-macos"].steps[0].background = "yes";
      },
      /step\.background: expected a boolean/,
    ],
    [
      (w) => {
        w.jobs["build-macos"].steps[0].cancel = "";
      },
      /step\.cancel: expected a nonempty string/,
    ],
    [
      (w) => {
        w.jobs["build-macos"].steps[0]["continue-on-error"] = true;
      },
      /step outcome control/,
    ],
    [
      (w) => {
        w.jobs["build-macos"].steps[0]["timeout-minutes"] = 5;
      },
      /step outcome control/,
    ],
  ]) {
    const raw = YAML.parse(readFileSync(".github/workflows/release.yml", "utf8"));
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
  // so it runs from a scratch copy with no manifest, which stops its first write.
  const root = mkdtempSync(
    join(process.env.ONEPIPELINE_NODE_SCRATCH_DIR ?? "/tmp", "set-version-"),
  );
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "scripts"));
  writeFileSync(join(root, "scripts", "set-version.sh"), readFileSync("scripts/set-version.sh"));
  const writer = samples.map((v) => {
    const result = spawnSync("bash", [join(root, "scripts", "set-version.sh"), v], {
      cwd: root,
      encoding: "utf8",
    });
    assert.notEqual(result.status, 0, "the scratch copy must stop before writing a manifest");
    if (/Cargo\.toml is missing or not writable/.test(result.stderr)) return true;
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
  // install.sh takes the tag a release carries (`v` + the version) and, in a
  // dry run, stops after resolving it; `uname` is doubled so the host it
  // detects never decides the outcome.
  mkdirSync(join(root, "host"));
  writeFileSync(
    join(root, "host", "uname"),
    '#!/bin/sh\ncase "$1" in -s) echo Linux ;; -m) echo x86_64 ;; esac\n',
    { mode: 0o755 },
  );
  const installer = samples.map((v) => {
    const result = spawnSync("sh", ["scripts/install.sh"], {
      encoding: "utf8",
      env: {
        ...process.env,
        PATH: `${join(root, "host")}:${process.env.PATH}`,
        SKILLTEST_VERSION: `v${v}`,
        SKILLTEST_DRY_RUN: "1",
      },
    });
    if (result.status === 0) return true;
    assert.match(result.stderr, /is not a release tag/);
    return false;
  });
  const expected = samples.map((v) => releaseVersion.test(v));
  assert.ok(expected.some(Boolean) && !expected.every(Boolean));
  assert.deepEqual(python("scripts/stage-and-verify-release-product.py"), expected);
  assert.deepEqual(shell, expected);
  assert.deepEqual(writer, expected);
  assert.deepEqual(verifier, expected);
  assert.deepEqual(consumer, expected);
  assert.deepEqual(installer, expected);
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
