// llmlint: ignore-file[shell_test_tiers_stay_split, expensive_tests_stay_behind_their_own_edge] The version every manifest takes is the one the pinned release-plz proposes, observable only by running it over a scratch history, and this project's test target is where the release workflows' contract is held; the runs are deterministic and reach no service or model; a pull request that touches none of its inputs replays it from the Nx cache.
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  appendFileSync,
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import test from "node:test";

// The version step of release-plz.yml (`just release-version`), run for real in a
// disposable copy of this repository: the pinned release-plz decides the version from
// a scratch history, and scripts/set-version.sh moves every other manifest to it.
const scratch = process.env.ONEPIPELINE_NODE_SCRATCH_DIR ?? process.env.TMPDIR ?? "/tmp";

const releasePlz = execFileSync("bash", ["scripts/install-release-plz.sh"], {
  encoding: "utf8",
}).trim();

const realBunx = execFileSync("bash", ["-c", "command -v bunx"], { encoding: "utf8" }).trim();

/** @param {string} path */
const readJson = (path) => JSON.parse(readFileSync(path, "utf8"));
/** @param {string} path @param {RegExp} pattern */
function capture(path, pattern) {
  const found = pattern.exec(readFileSync(path, "utf8"));
  assert.ok(found, `${path} has no ${pattern}`);
  return found[1];
}

/**
 * A copy of the working tree as its own repository, released at its current
 * version (tag `v<version>`), with the pinned release-plz already in place.
 * @param {import("node:test").TestContext} t
 */
function releasedCopy(t) {
  const dir = mkdtempSync(join(scratch, "release-version-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const files = execFileSync(
    "git",
    ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
    {
      encoding: "utf8",
    },
  )
    .split("\0")
    .filter((file) => file && existsSync(file));
  assert.ok(files.includes("scripts/set-version.sh"), "git listed no tracked tree to copy");
  for (const file of files) {
    mkdirSync(join(dir, dirname(file)), { recursive: true });
    // CLAUDE.md is a relative link; resolved, it would point back into this clone.
    cpSync(file, join(dir, file), { verbatimSymlinks: true });
  }
  const tool = dirname(releasePlz);
  cpSync(tool, join(dir, "target", "tools", basename(tool)), { recursive: true });
  const git = (...args) => execFileSync("git", args, { cwd: dir, encoding: "utf8" }).trim();
  git("init", "--quiet", "--initial-branch", "main");
  git("config", "user.email", "release@example.invalid");
  git("config", "user.name", "Release fixture");
  git("add", "--all");
  git("commit", "--quiet", "-m", "chore: the released tree");
  const version = capture(join(dir, "Cargo.toml"), /^version = "(\d+\.\d+\.\d+)"$/m);
  git("tag", `v${version}`);
  // Nx needs the installed workspace, and release-plz copies the checkout and refuses a
  // link out of it: this `bunx` links node_modules only while the command it runs lasts.
  const bin = join(dir, "target", "tools", "bin");
  mkdirSync(bin);
  writeFileSync(
    join(bin, "bunx"),
    `#!/bin/sh\nln -s "${resolve("node_modules")}" "${dir}/node_modules" || exit 70\n"${realBunx}" "$@"\nstatus=$?\nrm "${dir}/node_modules" || exit 70\nexit $status\n`,
    { mode: 0o755 },
  );
  let changes = 0;
  /** @param {string} subject @param {string} file */
  const change = (subject, file = "crates/skilltest-core/src/lib.rs") => {
    appendFileSync(join(dir, file), file.endsWith(".md") ? "\nA change.\n" : "\n// a change\n");
    // A second apart, so an order read from commit times is the history's order.
    const at = `${1_800_000_000 + ++changes} +0000`;
    execFileSync("git", ["commit", "--quiet", "--all", "-m", subject], {
      cwd: dir,
      env: { ...process.env, GIT_AUTHOR_DATE: at, GIT_COMMITTER_DATE: at },
    });
  };
  const prepare = (env = {}) =>
    spawnSync("just", ["release-version"], {
      cwd: dir,
      encoding: "utf8",
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, ...env },
    });
  return { dir, bin, git, version, change, prepare };
}

/** @param {string} version @param {"minor" | "patch"} part */
function bumped(version, part) {
  const [major, minor, patch] = version.split(".").map(Number);
  return part === "minor" ? `${major}.${minor + 1}.0` : `${major}.${minor}.${patch + 1}`;
}

/** Every version a release carries, by where it is written. @param {string} dir */
function versions(dir, packed = true) {
  /** @type {Record<string, string>} */
  const found = {};
  const at = (...parts) => join(dir, ...parts);
  found["Cargo.toml [workspace.package]"] = capture(at("Cargo.toml"), /^version = "([^"]+)"$/m);
  found["Cargo.toml skilltest-core pin"] = capture(
    at("Cargo.toml"),
    /^skilltest-core = \{ path = "crates\/skilltest-core", version = "([^"]+)" \}$/m,
  );
  // cargo's own reading of each published crate, through the workspace inheritance.
  const metadata = JSON.parse(
    execFileSync("cargo", ["metadata", "--no-deps", "--format-version", "1", "--offline"], {
      cwd: dir,
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    }),
  );
  for (const crate of ["skilltest-core", "skilltest-cli", "skilltest-fake-provider"]) {
    const pkg = metadata.packages.find((p) => p.name === crate);
    assert.ok(pkg, `cargo metadata lists no ${crate}`);
    found[`crate ${crate}`] = pkg.version;
    found[`Cargo.lock ${crate}`] = capture(
      at("Cargo.lock"),
      new RegExp(`name = "${crate}"\\nversion = "([^"]+)"`),
    );
  }
  for (const [name, path] of [
    ["skilltest-sdk", "sdks/python/pyproject.toml"],
    ["skilltest-pytest", "plugins/pytest/pyproject.toml"],
  ]) {
    found[path] = capture(at(path), /^version = "([^"]+)"$/m);
    found[`uv.lock ${name}`] = capture(
      at("uv.lock"),
      new RegExp(`name = "${name}"\\nversion = "([^"]+)"`),
    );
  }
  found["skilltest-pytest's skilltest-sdk pin"] = capture(
    at("plugins/pytest/pyproject.toml"),
    /"skilltest-sdk==([^"]+)"/,
  );
  const platforms = readdirSync(at("sdks/typescript/platforms")).map(
    (name) => `sdks/typescript/platforms/${name}`,
  );
  assert.ok(platforms.length > 0, "no @skill-test/cli-* platform package to version");
  for (const path of ["sdks/typescript", "plugins/vitest", ...platforms]) {
    found[`${path}/package.json`] = readJson(at(path, "package.json")).version;
    found[`bun.lock ${path}`] = capture(
      at("bun.lock"),
      new RegExp(`"${path}": \\{\\n\\s*"name": "[^"]+",\\n\\s*"version": "([^"]+)"`),
    );
  }
  if (!packed) return found;
  // What the release publishes: `bun pm pack` rewrites each `workspace:*` pin
  // from bun.lock, so the packed manifests are where those pins are read.
  const packs = at("packs");
  mkdirSync(packs);
  for (const path of ["sdks/typescript", "plugins/vitest"]) {
    execFileSync("bun", ["pm", "pack", "--quiet", "--destination", packs], { cwd: at(path) });
  }
  let pins = 0;
  for (const packed of readdirSync(packs)) {
    const manifest = JSON.parse(
      execFileSync("tar", ["-xOf", join(packs, packed), "package/package.json"], {
        encoding: "utf8",
      }),
    );
    for (const [name, pin] of Object.entries({
      ...manifest.dependencies,
      ...manifest.optionalDependencies,
    })) {
      if (!name.startsWith("@skill-test/")) continue;
      found[`packed ${manifest.name} -> ${name}`] = pin;
      pins++;
    }
  }
  // The SDK pins every platform package, and the plugin pins the SDK.
  assert.equal(pins, platforms.length + 1, "a packed in-workspace pin is missing");
  return found;
}

test("a release-worthy change moves every manifest, pin and lockfile to release-plz's version", (t) => {
  const copy = releasedCopy(t);
  copy.change("fix(core): a change that warrants a patch release");
  const next = bumped(copy.version, "patch");

  const result = copy.prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(
    result.stdout,
    `prepare-release-version: every manifest moved from ${copy.version} to ${next}\n`,
  );
  const found = versions(copy.dir);
  for (const [where, version] of Object.entries(found)) assert.equal(version, next, where);
  // release-plz's own half: the changelog entry of the version it chose.
  assert.match(
    readFileSync(join(copy.dir, "CHANGELOG.md"), "utf8"),
    new RegExp(
      `^## \\[${next.replaceAll(".", "\\.")}\\].*\\n\\n### Bug Fixes\\n\\n- \\*\\(core\\)\\* a change that warrants a patch release`,
      "m",
    ),
  );
  // What the next step, `release-plz release-pr`, re-derives over this tree: nothing more.
  const before = copy.git("diff");
  execFileSync(releasePlz, ["update", "--config", "target/release-plz.toml"], {
    cwd: copy.dir,
    stdio: "ignore",
  });
  assert.equal(copy.git("diff"), before);
});

test("a feature bumps the minor version, and a breaking change stays below 1.0", (t) => {
  for (const subject of ["feat(core): a new capability", "feat(core)!: a breaking change"]) {
    const copy = releasedCopy(t);
    copy.change(subject);
    const result = copy.prepare();
    assert.equal(result.status, 0, result.stderr);
    const next = bumped(copy.version, "minor");
    assert.match(result.stdout, new RegExp(` to ${next.replaceAll(".", "\\.")}\\n$`), subject);
    assert.equal(readJson(join(copy.dir, "plugins/vitest/package.json")).version, next, subject);
  }
});

// release-plz's `git_only` mode reads each crate at the last release tag, and a crate added
// since has none there: it once failed `cannot find package "<crate>" in workspace`.
test("a git_only crate the last release tag lacks is released with the rest", (t) => {
  const copy = releasedCopy(t);
  // One crate as release-plz.toml configures any, and one with a tag name of its own.
  const crate = "skilltest-later";
  const tagged = "skilltest-later-tagged";
  const manifest = join(copy.dir, "Cargo.toml");
  const members = readFileSync(manifest, "utf8");
  assert.ok(members.includes('  "crates/skilltest-fake-provider",\n'));
  writeFileSync(
    manifest,
    members.replace(
      '  "crates/skilltest-fake-provider",\n',
      `  "crates/skilltest-fake-provider",\n  "crates/${crate}",\n  "crates/${tagged}",\n`,
    ),
  );
  for (const name of [crate, tagged]) {
    mkdirSync(join(copy.dir, "crates", name, "src"), { recursive: true });
    writeFileSync(
      join(copy.dir, "crates", name, "Cargo.toml"),
      `[package]\nname = "${name}"\nversion.workspace = true\nedition.workspace = true\nlicense.workspace = true\n`,
    );
    writeFileSync(
      join(copy.dir, "crates", name, "src", "lib.rs"),
      "//! A crate new since the tag.\n",
    );
  }
  const ownTag = `git_tag_name = "${tagged}-release-{{ version }}"`;
  appendFileSync(
    join(copy.dir, "release-plz.toml"),
    `\n[[package]]\nname = "${crate}"\ngit_only = true\n\n[[package]] # its own tags\nname = "${tagged}"\n${ownTag}\ngit_only = true\n`,
  );
  // cargo writes the new member into Cargo.lock, as committing it would.
  execFileSync("cargo", ["metadata", "--format-version", "1", "--offline"], {
    cwd: copy.dir,
    stdio: "ignore",
  });
  copy.git("add", "--all");
  copy.git("commit", "--quiet", "-m", `feat(${crate}): a crate the last release lacks`);
  // As when the crate first landed: beside a change to a crate the tag carries.
  copy.change("feat(core): a capability the new crate builds on");

  const result = copy.prepare();
  assert.doesNotMatch(result.stderr, /cannot find package/);
  assert.equal(result.status, 0, result.stderr);
  const next = bumped(copy.version, "minor");
  assert.equal(
    result.stdout,
    `prepare-release-version: every manifest moved from ${copy.version} to ${next}\n`,
  );
  const metadata = JSON.parse(
    execFileSync("cargo", ["metadata", "--no-deps", "--format-version", "1", "--offline"], {
      cwd: copy.dir,
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    }),
  );
  for (const name of [crate, tagged])
    assert.equal(metadata.packages.find((p) => p.name === name)?.version, next, name);
  // The configuration release-plz read: the plain crate given its own tag name, the other kept.
  const derived = readFileSync(join(copy.dir, "target", "release-plz.toml"), "utf8");
  assert.ok(
    derived.includes(
      `[[package]]\ngit_tag_name = "{{ package }}-v{{ version }}"\nname = "${crate}"\n`,
    ),
    derived,
  );
  assert.ok(
    derived.includes(`[[package]] # its own tags\nname = "${tagged}"\n${ownTag}\n`),
    derived,
  );
  assert.equal(derived.split("git_tag_name").length, 4, derived);
  for (const [where, version] of Object.entries(versions(copy.dir, false)))
    assert.equal(version, next, where);
  // What `release-plz release-pr` re-derives over this tree, from the configuration
  // release-plz.yml hands it: no error, and nothing more to move.
  const before = copy.git("diff");
  const rederived = spawnSync(releasePlz, ["update", "--config", "target/release-plz.toml"], {
    cwd: copy.dir,
    encoding: "utf8",
  });
  assert.equal(rederived.status, 0, rederived.stderr);
  assert.equal(copy.git("diff"), before);
});

// The run that merges a release pull request cuts its tag through GitHub's API after the
// checkout, then prepares the next version: it once failed `tag v0.14.0 is not in this clone`.
test("the last release's tag, pushed to origin after the clone was checked out, is fetched", (t) => {
  const copy = releasedCopy(t);
  const tag = `v${copy.version}`;
  const origin = mkdtempSync(join(scratch, "release-version-origin-"));
  t.after(() => rmSync(origin, { recursive: true, force: true }));
  execFileSync("git", ["init", "--quiet", "--bare", origin]);
  copy.git("remote", "add", "origin", origin);
  copy.git("tag", "--delete", tag);
  copy.change("fix(core): a change that warrants a patch release");
  copy.git("push", "--quiet", "origin", "main");
  // What `release-plz release` does on the forge: the tag lands on origin alone.
  execFileSync("git", ["tag", tag, "main~1"], { cwd: origin });

  const result = copy.prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(
    result.stdout,
    `prepare-release-version: every manifest moved from ${copy.version} to ${bumped(copy.version, "patch")}\n`,
  );
  assert.equal(copy.git("rev-parse", `${tag}^{commit}`), copy.git("rev-parse", "HEAD~1"));
});

test("a change that warrants no release leaves every manifest alone", (t) => {
  const copy = releasedCopy(t);
  copy.change("docs(core): a comment");
  const result = copy.prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(
    result.stdout,
    `prepare-release-version: nothing proposes a release; every manifest stays at ${copy.version}\n`,
  );
  assert.equal(copy.git("status", "--porcelain", "--untracked-files=no"), "");
  assert.equal(readFileSync(join(copy.dir, "target/release-proposal"), "utf8"), "none\n");
});

// release-plz reads only the crates' commits; Nx's project graph decides for the rest.
test("a release-worthy change to a published SDK or plugin alone starts the same lockstep release", (t) => {
  const copy = releasedCopy(t);
  // Neither moves a version: a type that releases nothing, and a file no published project owns.
  copy.change("docs(sdk): a clearer docstring", "sdks/typescript/src/index.ts");
  copy.change("fix(docs): a corrected sentence (#7)", "docs/e2e.md");
  let result = copy.prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /nothing proposes a release/);
  assert.equal(copy.git("status", "--porcelain", "--untracked-files=no"), "");

  copy.change(
    "fix(sdk): resolve the bundled binary on a read-only install (#8)",
    "sdks/python/skilltest_sdk/__init__.py",
  );
  // An answer from Nx that is not a list of project names is refused, not read as "none".
  const bin = join(copy.dir, "garbled-bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "bunx"), '#!/bin/sh\necho \'{"projects": "@skill-test/sdk"}\'\n', {
    mode: 0o755,
  });
  result = copy.prepare({ PATH: `${bin}:${process.env.PATH}` });
  assert.equal(result.status, 1, result.stdout);
  assert.match(result.stderr, /is not a JSON array of project names/);
  assert.match(result.stderr, /bunx nx show projects --affected/);
  rmSync(bin, { recursive: true });
  assert.equal(copy.git("status", "--porcelain", "--untracked-files=no"), "");
  // A declared manifest outside the repository is refused before its path is opened.
  const targets = join(copy.dir, "release-targets.toml");
  const declared = readFileSync(targets, "utf8");
  assert.ok(declared.includes('manifest = "sdks/python/pyproject.toml"'));
  writeFileSync(
    targets,
    declared.replace(
      'manifest = "sdks/python/pyproject.toml"',
      'manifest = "../outside/pyproject.toml"',
    ),
  );
  copy.git("commit", "--quiet", "--all", "-m", "chore: a manifest outside the repository");
  result = copy.prepare();
  assert.equal(result.status, 1, result.stdout);
  assert.match(
    result.stderr,
    /the manifest '\.\.\/outside\/pyproject\.toml' is outside this repository/,
  );
  copy.git("reset", "--quiet", "--hard", "HEAD~1");
  const next = bumped(copy.version, "patch");
  result = copy.prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(
    result.stdout,
    `prepare-release-version: every manifest moved from ${copy.version} to ${next}, for a release Nx selected (no crate changed)\n`,
  );
  for (const [where, version] of Object.entries(versions(copy.dir)))
    assert.equal(version, next, where);
  assert.equal(readFileSync(join(copy.dir, "target/release-proposal"), "utf8"), `nx ${next}\n`);
  // The changelog section release-plz would have written, from its own grouping.
  const changelog = readFileSync(join(copy.dir, "CHANGELOG.md"), "utf8");
  const repo = "https://github.com/nickderobertis/skilltest";
  assert.ok(
    changelog.startsWith(
      `# Changelog\n\n## [${next}](${repo}/compare/v${copy.version}...v${next}) - `,
    ),
    changelog.slice(0, 200),
  );
  assert.ok(
    changelog.includes(
      `\n### Bug Fixes\n\n- *(sdk)* resolve the bundled binary on a read-only install ([#8](${repo}/pull/8))\n- *(docs)* a corrected sentence ([#7](${repo}/pull/7))\n\n### Documentation\n\n- *(sdk)* a clearer docstring\n\n## [${copy.version}]`,
    ),
    changelog.slice(0, 600),
  );
});

// release-plz reads the crate's fix alone; the SDK's feature raises the whole window to a minor.
test("a crate fix beside an SDK feature releases at the minor, in the one pull request release-plz opens", (t) => {
  const copy = releasedCopy(t);
  copy.change("fix(core): a crate fix (#5)");
  copy.change("feat(sdk): an SDK feature (#6)", "sdks/typescript/src/index.ts");
  const next = bumped(copy.version, "minor");

  const result = copy.prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(
    result.stdout,
    `prepare-release-version: every manifest moved from ${copy.version} to ${next}, the level a published SDK or plugin change raised release-plz's ${bumped(copy.version, "patch")} to\n`,
  );
  for (const [where, version] of Object.entries(versions(copy.dir)))
    assert.equal(version, next, where);
  assert.equal(
    readFileSync(join(copy.dir, "target/release-proposal"), "utf8"),
    `release-plz ${next}\n`,
  );
  const changelog = readFileSync(join(copy.dir, "CHANGELOG.md"), "utf8");
  const repo = "https://github.com/nickderobertis/skilltest";
  assert.ok(
    changelog.startsWith(
      `# Changelog\n\n## [${next}](${repo}/compare/v${copy.version}...v${next}) - `,
    ),
    changelog.slice(0, 200),
  );
  assert.ok(
    changelog.includes(
      `\n### Bug Fixes\n\n- *(core)* a crate fix ([#5](${repo}/pull/5))\n\n### Features\n\n- *(sdk)* an SDK feature ([#6](${repo}/pull/6))\n\n## [${copy.version}]`,
    ),
    changelog.slice(0, 600),
  );
  // What `release-plz release-pr` re-derives over this tree: the crates at the minor the
  // workspace carries, which it opens its pull request for, and nothing more to move.
  const before = copy.git("diff");
  const rederived = spawnSync(releasePlz, ["update", "--config", "target/release-plz.toml"], {
    cwd: copy.dir,
    encoding: "utf8",
  });
  assert.equal(rederived.status, 0, rederived.stderr);
  assert.match(rederived.stdout, new RegExp(`\`skilltest-cli\`: ${copy.version} -> ${next}`));
  assert.equal(copy.git("diff"), before);
  // So `just release-pr` opens no second pull request beside it.
  const gh = join(copy.dir, "gh-bin");
  const calls = join(copy.dir, "gh-calls");
  mkdirSync(gh);
  writeFileSync(
    join(gh, "gh"),
    `#!/bin/sh\n[ "$1 $2" = "pr list" ] && exit 0\necho "$*" >>"${calls}"\n`,
    { mode: 0o755 },
  );
  const opened = spawnSync("just", ["release-pr"], {
    cwd: copy.dir,
    encoding: "utf8",
    env: { ...process.env, PATH: `${gh}:${process.env.PATH}` },
  });
  assert.equal(opened.status, 0, opened.stderr);
  assert.equal(opened.stdout, "open-release-pr: no release for this script to open\n");
  assert.equal(existsSync(calls), false, "it called gh to open or close a pull request");
});

test("a crate feature beside an SDK fix keeps release-plz's minor version", (t) => {
  const copy = releasedCopy(t);
  copy.change("feat(core): a crate feature");
  copy.change("fix(sdk): an SDK fix", "sdks/typescript/src/index.ts");
  const next = bumped(copy.version, "minor");

  const result = copy.prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(
    result.stdout,
    `prepare-release-version: every manifest moved from ${copy.version} to ${next}\n`,
  );
  for (const [where, version] of Object.entries(versions(copy.dir, false)))
    assert.equal(version, next, where);
  assert.equal(
    readFileSync(join(copy.dir, "target/release-proposal"), "utf8"),
    `release-plz ${next}\n`,
  );
});

test("a feature or a breaking change in a plugin alone bumps the minor version", (t) => {
  for (const subject of [
    "feat(vitest): a new helper",
    "fix(vitest)!: a renamed option",
    "fix(vitest): a renamed option\n\nBREAKING CHANGE: the old name is gone",
  ]) {
    const copy = releasedCopy(t);
    copy.change(subject, "plugins/vitest/src/index.ts");
    const result = copy.prepare();
    assert.equal(result.status, 0, result.stderr);
    const next = bumped(copy.version, "minor");
    assert.match(
      result.stdout,
      new RegExp(` to ${next.replaceAll(".", "\\.")}, for a release Nx selected`),
      subject,
    );
    assert.equal(capture(join(copy.dir, "Cargo.toml"), /^version = "([^"]+)"$/m), next, subject);
  }
});

// The selector restates two of release-plz's rules (which commit types raise the minor
// version, and how a changelog section reads), so both are held to release-plz's own
// output: one history, landed once on a crate and once on an SDK.
test("a release Nx selects is versioned and described exactly as release-plz would", (t) => {
  const subjects = [
    "fix(sdk): a first fix (#3)",
    "feat: a new capability",
    "docs(readme): a clearer sentence",
    "perf(core): a faster path (#4)",
    "fix(api)!: a renamed option",
  ];
  const [byReleasePlz, byNx] = [
    "crates/skilltest-core/src/lib.rs",
    "sdks/typescript/src/index.ts",
  ].map((file) => {
    const copy = releasedCopy(t);
    for (const subject of subjects) copy.change(subject, file);
    const result = copy.prepare();
    assert.equal(result.status, 0, result.stderr);
    const changelog = readFileSync(join(copy.dir, "CHANGELOG.md"), "utf8");
    const end = changelog.indexOf(`\n## [${copy.version}]`);
    assert.ok(end > 0, changelog.slice(0, 200));
    return {
      said: result.stdout,
      version: capture(join(copy.dir, "Cargo.toml"), /^version = "([^"]+)"$/m),
      section: changelog.slice(0, end),
    };
  });
  assert.doesNotMatch(byReleasePlz.said, /Nx selected/);
  assert.match(byNx.said, /Nx selected/);
  assert.equal(byNx.version, byReleasePlz.version);
  assert.equal(byNx.section, byReleasePlz.section);
});

test("an Nx-selected release dates its changelog section in UTC, as release-plz does, in any zone", (t) => {
  // UTC+14 and UTC-12: at any instant at least one of them is on another
  // calendar day than UTC, so a section dated by the host's zone fails here.
  for (const zone of ["Etc/GMT-14", "Etc/GMT+12"]) {
    const copy = releasedCopy(t);
    copy.change("fix: a fix", "sdks/typescript/src/index.ts");
    const before = new Date().toISOString().slice(0, 10);
    const result = copy.prepare({ TZ: zone });
    const after = new Date().toISOString().slice(0, 10);
    assert.equal(result.status, 0, result.stderr);
    const changelog = readFileSync(join(copy.dir, "CHANGELOG.md"), "utf8");
    const dated = changelog.match(/^## \[[^\]]+\]\([^)]+\) - (\d{4}-\d{2}-\d{2})$/m);
    assert.ok(dated, changelog.slice(0, 300));
    assert.ok([before, after].includes(dated[1]), `${zone}: dated ${dated[1]}, UTC ${before}`);
  }
});

// What a release pull request's own CI run holds: a pull request that moved one manifest
// and left another behind fails here, before it can merge.
test("every manifest, pin and lockfile of this tree carries one version", () => {
  const found = versions(".", false);
  const [first] = Object.values(found);
  for (const [where, version] of Object.entries(found))
    assert.equal(version, first, `${where}; run scripts/set-version.sh ${first}`);
});

test("a failed step names itself and moves nothing it has not finished", (t) => {
  const copy = releasedCopy(t);
  copy.change("fix(core): a change that warrants a patch release");

  const stray = spawnSync("bash", ["scripts/prepare-release-version.sh", "0.1.0"], {
    cwd: copy.dir,
    encoding: "utf8",
  });
  assert.equal(stray.status, 2);
  assert.match(stray.stderr, /takes no arguments and received 1/);

  const absent = spawnSync("bash", ["scripts/prepare-release-version.sh"], {
    cwd: copy.dir,
    encoding: "utf8",
    env: { ...process.env, RELEASE_PLZ: join(copy.dir, "no-such-release-plz") },
  });
  assert.equal(absent.status, 2);
  assert.match(absent.stderr, /is not runnable; install the version/);

  // An installer that fails stops the recipe, even with a release-plz on PATH to fall back to.
  const uninstalled = copy.prepare({
    RELEASE_PLZ_DOWNLOAD_BASE: "http://example.invalid",
    PATH: `${dirname(releasePlz)}:${join(copy.dir, "target", "tools", "bin")}:${process.env.PATH}`,
  });
  assert.notEqual(uninstalled.status, 0);
  assert.match(uninstalled.stderr, /neither an https:\/\/ nor a file:\/\/\/ URL/);
  assert.equal(uninstalled.stdout, "");

  // A version the pre-1.0 policy never proposes has no level to weigh against Nx's.
  const major = join(copy.dir, "major-release-plz");
  writeFileSync(
    major,
    // `-i.bak`: BSD sed (macOS) reads a bare `-i`'s next argument as the backup suffix.
    '#!/bin/sh\nsed -i.bak \'s/^version = "[^"]*"$/version = "1.0.0"/\' Cargo.toml && rm Cargo.toml.bak\n',
    {
      mode: 0o755,
    },
  );
  const unweighed = spawnSync("bash", ["scripts/prepare-release-version.sh"], {
    cwd: copy.dir,
    encoding: "utf8",
    env: { ...process.env, RELEASE_PLZ: major },
  });
  assert.equal(unweighed.status, 1, unweighed.stdout);
  assert.match(
    unweighed.stderr,
    /release-plz proposed 1\.0\.0 after \d+\.\d+\.\d+, neither the next minor nor the next patch; check release-plz\.toml/,
  );
  copy.git("checkout", "--", ".");
  rmSync(major);

  // A tree an earlier preparation left bumped would be read as the baseline.
  writeFileSync(join(copy.dir, "README.md"), "edited\n");
  const dirty = copy.prepare();
  assert.equal(dirty.status, 1);
  assert.match(dirty.stderr, /uncommitted changes to tracked files; commit or restore them/);
  copy.git("checkout", "--", "README.md");

  // Without the last release's tag, here or on origin, there is no workspace to read each
  // crate's baseline from.
  copy.git("tag", "--delete", `v${copy.version}`);
  const untagged = copy.prepare();
  copy.git("tag", `v${copy.version}`, "HEAD~1");
  assert.equal(untagged.status, 1);
  assert.match(
    untagged.stderr,
    /tag v\d+\.\d+\.\d+ is not in this clone, and origin did not serve it \(git's reason above\); fetch it/,
  );
  assert.equal(copy.git("status", "--porcelain", "--untracked-files=no"), "");

  // set-version.sh's lock refresh fails: the run stops red, naming the script.
  const bin = join(copy.dir, "failing-bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "uv"), "#!/bin/sh\necho 'uv: no network' >&2\nexit 1\n");
  chmodSync(join(bin, "uv"), 0o755);
  const refused = copy.prepare({ PATH: `${bin}:${copy.bin}:${process.env.PATH}` });
  assert.equal(refused.status, 1);
  assert.match(refused.stderr, /refresh uv\.lock failed/);
  assert.match(refused.stderr, /set-version\.sh could not move every manifest to /);
  copy.git("checkout", "--", ".");

  // A manifest set-version.sh cannot write is named, with the script.
  const manifest = join(copy.dir, "plugins", "vitest", "package.json");
  chmodSync(manifest, 0o444);
  const readOnly = copy.prepare();
  chmodSync(manifest, 0o644);
  assert.equal(readOnly.status, 1);
  assert.match(readOnly.stderr, /plugins\/vitest\/package\.json is missing or not writable/);
  assert.match(readOnly.stderr, /set-version\.sh could not move every manifest to /);
  copy.git("checkout", "--", ".");

  // A pin set-version.sh's substitution no longer matches is named, though the file's own version moved.
  const pytest = join(copy.dir, "plugins", "pytest", "pyproject.toml");
  writeFileSync(pytest, readFileSync(pytest, "utf8").replace(/"(skilltest-sdk==[^"]*)"/, "'$1'"));
  copy.git("commit", "--quiet", "--all", "-m", "chore: quote the pin another way");
  const unpinned = copy.prepare();
  assert.equal(unpinned.status, 1);
  assert.match(
    unpinned.stderr,
    /plugins\/pytest\/pyproject\.toml does not carry a line matching '"skilltest-sdk==/,
  );
  copy.git("reset", "--quiet", "--hard", "HEAD~1");

  // A [[package]] entry of the wrong shape is named, never read as some default.
  appendFileSync(
    join(copy.dir, "release-plz.toml"),
    '\n[[package]]\nname = "skilltest-core-extra"\ngit_only = "false"\n',
  );
  copy.git("commit", "--quiet", "--all", "-m", "chore: a quoted git_only");
  const misTyped = copy.prepare();
  assert.equal(misTyped.status, 1);
  assert.match(
    misTyped.stderr,
    /has a \[\[package\]\] .*'git_only': 'false'.*git_only, if set, true or false/,
  );
  copy.git("reset", "--quiet", "--hard", "HEAD~1");
  writeFileSync(join(copy.dir, "release-plz.toml"), "package = 1\n\n[workspace]\n");
  copy.git("commit", "--quiet", "--all", "-m", "chore: a package that is not a table");
  const notTables = copy.prepare();
  assert.equal(notTables.status, 1);
  assert.match(notTables.stderr, /`package` is not a list of \[\[package\]\] tables/);
  copy.git("reset", "--quiet", "--hard", "HEAD~1");

  rmSync(join(copy.dir, "release-plz.toml"));
  copy.git("commit", "--quiet", "--all", "-m", "chore: drop the release configuration");
  writeFileSync(join(copy.dir, "release-plz.toml"), "[workspace\n");
  copy.git("add", "release-plz.toml");
  copy.git("commit", "--quiet", "-m", "chore: a malformed release configuration");
  const broken = copy.prepare();
  assert.equal(broken.status, 1);
  assert.match(broken.stderr, /release-plz\.toml is not valid TOML/);
  assert.match(broken.stderr, /could not write target\/release-plz\.toml from release-plz\.toml/);

  // Valid TOML that release-plz itself refuses is reported as release-plz's.
  writeFileSync(join(copy.dir, "release-plz.toml"), "[workspace]\nno_such_option = true\n");
  copy.git("commit", "--quiet", "--all", "-m", "chore: an unknown release option");
  const refusedConfig = copy.prepare();
  assert.equal(refusedConfig.status, 1);
  assert.match(refusedConfig.stderr, /release-plz could not decide the next version/);
});
