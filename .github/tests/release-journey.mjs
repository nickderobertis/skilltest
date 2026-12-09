// Invoked only from release-packaging:packaging, after the real builders ran.
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join, resolve } from "node:path";

if (process.argv.length !== 4 || !process.argv[2] || !process.argv[3])
  throw new Error(
    "usage: release-journey.mjs <existing-builder-scratch-dir> <declared-native-target>",
  );
const work = resolve(process.argv[2]);
const native = process.argv[3];
if (
  !statSync(work).isDirectory() ||
  !statSync(join(work, "contracts", native)).isDirectory() ||
  !statSync(join(work, "native-products")).isDirectory()
)
  throw new Error("builder scratch inputs missing; run release-product-test");
const declared = JSON.parse(
  execFileSync(
    "python3",
    [
      "-c",
      "import json,tomllib;print(json.dumps([p['target'] for p in tomllib.load(open('release-platforms.toml','rb'))['platform']]))",
    ],
    { encoding: "utf8" },
  ),
);
if (!Array.isArray(declared) || !declared.includes(native))
  throw new Error("undeclared native target");
const fixture = join(work, "transport");
rmSync(fixture, { recursive: true, force: true });
mkdirSync(fixture, { recursive: true });
for (const path of [
  "Cargo.toml",
  "package.json",
  "bun.lock",
  // bun resolves `workspace:*` from bun.lock, which names every workspace, so
  // every workspace manifest the root `package.json` lists must be present.
  ".github/package.json",
  "sdks/typescript-e2e/package.json",
  "plugins/vitest-e2e/package.json",
  "release-platforms.toml",
  "sdks/python",
  "plugins/pytest",
  "sdks/typescript",
  "plugins/vitest",
  "scripts/verify-release-archive.sh",
  "scripts/verify-staged-archives.sh",
  "scripts/release-checksums.txt",
  "scripts/stage-and-verify-release-product.py",
  "scripts/check-release-identity.sh",
  "scripts/release.sh",
  // release.sh installs the workspace through `just bootstrap-node`.
  "justfile",
])
  cpSync(path, join(fixture, path), {
    recursive: true,
    filter: (src) =>
      !src.includes("node_modules") &&
      !src.includes("/dist/") &&
      !src.includes("/_bin/") &&
      !src.includes("/bin/"),
  });
for (const path of ["sdks/typescript/dist", "plugins/vitest/dist"]) {
  cpSync(path, join(fixture, path), { recursive: true });
  // tsc's incremental state sits beside the build; each package's `files` keeps
  // it out of the tarball, which the packed members below are held to.
  assert.ok(
    existsSync(join(fixture, path, "tsconfig.build.tsbuildinfo")),
    `${path} has no build info; build the package before this journey`,
  );
}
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
// Every platform's products, staged outside the checkout: a release job's runner holds
// only the targets it built, so each run below stages only its own job's.
const staged = join(work, "transport-staged");
rmSync(staged, { recursive: true, force: true });
for (const p of platforms)
  cpSync(
    p.target === native
      ? join(work, "native-products")
      : join(work, "contracts", p.target, "products"),
    join(staged, p.target),
    { recursive: true },
  );
const jobs = [...new Set(platforms.map((p) => p.job))];
const targetsOf = (job) => platforms.filter((p) => p.job === job).map((p) => p.target);
/** Leave `products/` holding exactly what `job` built. */
function stage(job) {
  rmSync(join(fixture, "products"), { recursive: true, force: true });
  for (const target of targetsOf(job))
    cpSync(join(staged, target), join(fixture, "products", target), { recursive: true });
}
for (const path of ["sdks/typescript", "plugins/vitest"])
  symlinkSync(resolve(path, "node_modules"), join(fixture, path, "node_modules"), "dir");
const version = JSON.parse(readFileSync("sdks/typescript/package.json", "utf8")).version;
const git = (...args) => execFileSync("git", args, { cwd: fixture, encoding: "utf8" }).trim();
git("init", "--quiet");
git("config", "user.email", "packaging@example.invalid");
git("config", "user.name", "Packaging fixture");
git("add", ".");
git("commit", "--quiet", "-m", "staged release");
git("tag", `v${version}`);
const tools = join(work, "transport-tools");
rmSync(tools, { recursive: true, force: true });
mkdirSync(tools);
const real = Object.fromEntries(
  ["uv", "cargo", "bun"].map((command) => [
    command,
    execFileSync("bash", ["-c", `command -v ${command}`], { encoding: "utf8" }).trim(),
  ]),
);
// The registries and the forge are doubled; so are the dependency install and the nx build,
// whose outputs the real builders left before this journey ran.
const shim = `#!/usr/bin/env python3
import json, os, pathlib, shutil, sys
command=pathlib.Path(sys.argv[0]).name
args=sys.argv[1:]
log=pathlib.Path(os.environ['TRANSPORT_LOG'])
def record():
    with log.open('a') as f: f.write(json.dumps({'command':command,'args':args})+'\\n')
flags=int(os.environ['PUBLISHED_FLAGS'])
if command=='gh':
    record()
    if args[:2]==['release','upload']:
        if os.environ.get('UPLOAD_FAILS')=='1':sys.exit(1)
        for path in args[2:]:
            if path.startswith('products/'):assert pathlib.Path(path).is_file()
    sys.exit(0)
if command=='curl':
    url=' '.join(args)
    live=bool(flags & 1)
    for line in log.read_text().splitlines():
        call=json.loads(line)
        if call['command']=='cargo' and call['args'][-1] in url:live=True
    sys.exit(0 if live else 22)
if command=='npm' and args[0]=='view':
    if flags & 2:print(args[1].rsplit('@',1)[1])
    sys.exit(0 if flags & 2 else 1)
if command=='npm' and args[0]=='publish':
    packed=pathlib.Path(args[1])
    assert packed.is_file()
    assert 'NODE_AUTH_TOKEN' in pathlib.Path(args[args.index('--userconfig')+1]).read_text()
    if not packed.name.startswith('skill-test-cli-'):shutil.copy(packed,os.environ['TRANSPORT_PACKS'])
    record();sys.exit(0)
if command=='uv' and args[0]=='publish':
    assert args[1:3]==['--check-url','https://pypi.org/simple/']
    for path in args[3:]:assert pathlib.Path(path).is_file()
    record();sys.exit(0)
if command=='cargo' and args[0]=='publish':record();sys.exit(0)
if command=='bunx' or (command=='bun' and args[0]=='install'):sys.exit(0)
os.execv(os.environ['REAL_'+command.upper()],[command,*args])
`;
for (const command of ["gh", "curl", "npm", "uv", "cargo", "bun", "bunx"]) {
  const path = join(tools, command);
  writeFileSync(path, shim);
  chmodSync(path, 0o755);
}
const packs = join(work, "transport-packs");
rmSync(packs, { recursive: true, force: true });
mkdirSync(packs);
const tokens = {
  GH_TOKEN: "forge-credential",
  NODE_AUTH_TOKEN: "npm-credential",
  UV_PUBLISH_TOKEN: "pypi-credential",
  CARGO_REGISTRY_TOKEN: "crates-credential",
};
const env = {
  ...process.env,
  ...tokens,
  PATH: `${tools}:${process.env.PATH}`,
  REAL_UV: real.uv,
  REAL_CARGO: real.cargo,
  REAL_BUN: real.bun,
  TRANSPORT_PACKS: packs,
  GITHUB_REPOSITORY: "nickderobertis/skilltest",
  SKILLTEST_REGISTRY_INTERVAL: "0",
};
/** One phase of one release job, as release.yml's step runs it. */
function release(job, phase, log, { flags = 0, tag = `v${version}`, extra = {} } = {}) {
  return spawnSync("bash", ["scripts/release.sh", job, phase, "--tag", tag], {
    cwd: fixture,
    encoding: "utf8",
    env: { ...env, ...extra, PUBLISHED_FLAGS: String(flags), TRANSPORT_LOG: log },
    timeout: 300000,
  });
}
const callsOf = (log) =>
  readFileSync(log, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
const said = (result) => `${result.stdout}\n${result.stderr}`;

// The publish job packs the SDK and both plugins once; every run below publishes those files.
const buildLog = join(work, "publish-build.jsonl");
writeFileSync(buildLog, "");
let result = release("publish", "build", buildLog);
assert.equal(result.status, 0, said(result));
assert.equal(result.stdout, `release: publish build passed for v${version}\n`);
assert.equal(readFileSync(buildLog, "utf8"), "", "the build phase published something");

// Bit 1: crates.io already serves this version; bit 2: npm does. Each is skipped when served.
const declaredAssets = (targets) =>
  platforms
    .filter((p) => targets.includes(p.target))
    .flatMap((p) => {
      const asset = `products/${p.target}/skilltest-${p.target}.${p.bin.endsWith(".exe") ? "zip" : "tar.gz"}`;
      return [asset, `${asset}.sha256`, `products/${p.target}/skilltest-${p.target}.sha256`];
    });
for (let flags = 0; flags < 4; flags++) {
  const log = join(work, `publication-${flags}.jsonl`);
  writeFileSync(log, "");
  for (const job of jobs) {
    stage(job);
    result = release(job, "publish", log, { flags });
    assert.equal(result.status, 0, said(result));
    assert.equal(
      result.stdout,
      `release: ${job} publish passed for v${version} (${targetsOf(job).join(" ")})\n`,
    );
  }
  result = release("publish", "publish", log, { flags });
  assert.equal(result.status, 0, said(result));
  const calls = callsOf(log);
  // No credential reaches a command line.
  for (const token of Object.values(tokens)) assert.ok(!readFileSync(log, "utf8").includes(token));
  // Exactly the declared archives and checksums reach the forge, each job's own.
  const uploads = calls.filter((c) => c.command === "gh");
  assert.deepEqual(
    uploads.map((c) => c.args.slice(0, 6)),
    jobs.map(() => [
      "release",
      "upload",
      `v${version}`,
      "--repo",
      env.GITHUB_REPOSITORY,
      "--clobber",
    ]),
  );
  jobs.forEach((job, i) => {
    assert.deepEqual(uploads[i].args.slice(6).sort(), declaredAssets(targetsOf(job)).sort());
  });
  assert.deepEqual(
    calls.filter((c) => c.command === "cargo").map((c) => c.args.at(-1)),
    flags & 1 ? [] : ["skilltest-core", "skilltest-cli", "skilltest-fake-provider"],
  );
  // Every platform carrier, then the SDK and the vitest plugin.
  assert.equal(
    calls.filter((c) => c.command === "npm").length,
    flags & 2 ? 0 : platforms.length + 2,
  );
  // uv skips what PyPI already serves itself (--check-url), so every file is always offered:
  // each platform's wheel, then the SDK's pure wheel and sdist and the pytest plugin's.
  const offered = calls.filter((c) => c.command === "uv").flatMap((c) => c.args.slice(3));
  const names = offered.map((path) => path.split("/").at(-1));
  for (const p of platforms)
    assert.ok(names.includes(`skilltest_sdk-${version}-py3-none-${p.wheel_tag}.whl`), p.target);
  for (const name of [
    `skilltest_sdk-${version}-py3-none-any.whl`,
    `skilltest_sdk-${version}.tar.gz`,
    `skilltest_pytest-${version}-py3-none-any.whl`,
    `skilltest_pytest-${version}.tar.gz`,
  ])
    assert.ok(names.includes(name), `${name} not in ${names}`);
  assert.equal(names.length, platforms.length + 4);
}
// The packed SDK and plugin name this release's version for every in-workspace
// dependency, never a `workspace:` specifier.
const packedNames = [];
for (const packed of readdirSync(packs)) {
  const manifest = JSON.parse(
    execFileSync("tar", ["-xOf", join(packs, packed), "package/package.json"], {
      encoding: "utf8",
    }),
  );
  packedNames.push(manifest.name);
  const members = execFileSync("tar", ["-tf", join(packs, packed)], { encoding: "utf8" })
    .trim()
    .split("\n");
  assert.ok(members.includes("package/dist/index.js"), `${manifest.name}: ${members}`);
  assert.deepEqual(
    members.filter((member) => member.endsWith(".tsbuildinfo")),
    [],
    `${manifest.name} ships tsc's build info`,
  );
  for (const [name, pin] of Object.entries({
    ...manifest.dependencies,
    ...manifest.optionalDependencies,
  })) {
    assert.ok(!pin.startsWith("workspace:"), `${manifest.name} ${name}: ${pin}`);
    if (name.startsWith("@skill-test/")) assert.equal(pin, version, `${manifest.name} ${name}`);
  }
}
assert.deepEqual(packedNames.sort(), ["@skill-test/sdk", "@skill-test/vitest"]);
// Each failure below is one build job's publish phase over its own staged products.
const first = platforms[0];
const publishFirst = (log, options) => release(first.job, "publish", log, options);
stage(first.job);
// An undeclared asset staged in products stops the upload before any is sent.
const stray = join(fixture, "products", first.target, "skilltest-undeclared.zip");
writeFileSync(stray, "not a declared release asset");
const strayLog = join(work, "stray-asset.jsonl");
writeFileSync(strayLog, "");
result = publishFirst(strayLog);
assert.equal(result.status, 1, said(result));
assert.match(result.stderr, /skilltest-undeclared\.zip is not a declared release asset/);
assert.equal(readFileSync(strayLog, "utf8"), "");
rmSync(stray);
// A refused forge upload fails the phase, and nothing is published after it.
const failedUploadLog = join(work, "failed-upload.jsonl");
writeFileSync(failedUploadLog, "");
result = publishFirst(failedUploadLog, { extra: { UPLOAD_FAILS: "1" } });
assert.equal(result.status, 1, said(result));
assert.match(result.stderr, /could not upload the archives to the v\S+ GitHub Release/);
assert.deepEqual(
  callsOf(failedUploadLog).map((c) => c.command),
  ["gh"],
);
// A phase that cannot authenticate is refused before it reads a product.
for (const token of ["GH_TOKEN", "NODE_AUTH_TOKEN", "UV_PUBLISH_TOKEN"]) {
  result = publishFirst(failedUploadLog, { extra: { [token]: "" } });
  assert.equal(result.status, 2, said(result));
  assert.match(result.stderr, new RegExp(`${token} is empty`));
}
const wheelDir = join(fixture, "products", first.target);
const wheelFile = join(
  wheelDir,
  readdirSync(wheelDir).find((n) => n.endsWith(".whl")),
);
const wheelBytes = readFileSync(wheelFile);
rmSync(wheelFile);
const wheelLog = join(work, "missing-wheel.jsonl");
writeFileSync(wheelLog, "");
result = publishFirst(wheelLog);
assert.notEqual(result.status, 0);
assert.match(result.stderr, /missing staged platform wheel/);
assert.equal(readFileSync(wheelLog, "utf8"), "");
writeFileSync(wheelFile, wheelBytes);
// A declared field that would escape its staged directory is refused before
// any path is built from it.
const declaration = join(fixture, "release-platforms.toml");
const declarationText = readFileSync(declaration, "utf8");
const escaping = declarationText.replace(`npm_dir = "${first.npm_dir}"`, 'npm_dir = "../escape"');
assert.notEqual(escaping, declarationText);
writeFileSync(declaration, escaping);
result = spawnSync(
  "python3",
  ["scripts/stage-and-verify-release-product.py", "--check-carriers", "products"],
  { cwd: fixture, encoding: "utf8" },
);
assert.notEqual(result.status, 0);
assert.match(result.stderr, /invalid platform npm_dir: '\.\.\/escape'/);
writeFileSync(declaration, declarationText);
for (const [mutation, message] of [
  ["malformed", /File is not a zip file/],
  ["duplicate", /duplicate wheel member/],
  ["metadata", /invalid wheel metadata/],
  ["identity", /invalid staged wheel identity/],
  ["payload", /wheel binary differs/],
  ["provider", /wheel contains fake provider/],
  ["tags", /invalid wheel tags/],
  ["module", /wheel module differs from source: skilltest_sdk\/runner\.py/],
  ["extra", /unexpected wheel members: extra \['skilltest_sdk\/injected\.py'\]/],
  ["directory", /wheel holds a directory entry/],
  ["record-row", /invalid wheel RECORD row/],
  ["record-duplicate", /duplicate wheel RECORD row: skilltest_sdk\/runner\.py/],
  ["record-missing", /wheel RECORD does not list exactly its members/],
  ["record-self", /wheel RECORD hashes itself/],
  ["record-hash", /wheel RECORD hash differs: skilltest_sdk\/runner\.py/],
]) {
  const changed = spawnSync(
    "python3",
    [
      "-c",
      `
import sys, zipfile, io
path, mutation = sys.argv[1:]
if mutation == "malformed":
    open(path, "wb").write(b"invalid zip")
else:
    source = zipfile.ZipFile(path)
    entries = [(n, source.read(n)) for n in source.namelist()]
    source.close()
    with zipfile.ZipFile(path, "w") as out:
        for name, data in entries:
            if mutation == "metadata" and name.endswith(".dist-info/METADATA"):
                continue
            if mutation == "identity" and name.endswith(".dist-info/METADATA"):
                data = b"Name: wrong\\nVersion: 0.0.0\\n"
            if mutation == "payload" and "/_bin/" in name:
                data = b"wrong binary"
            if mutation == "module" and name == "skilltest_sdk/runner.py":
                data = data + b"\\nraise SystemExit('altered')\\n"
            if name.endswith(".dist-info/RECORD") and mutation.startswith("record-"):
                rows = data.decode().splitlines()
                runner = next(r for r in rows if r.startswith("skilltest_sdk/runner.py,"))
                if mutation == "record-row":
                    rows.append("skilltest_sdk/runner.py,sha256=x")
                if mutation == "record-duplicate":
                    rows.append(runner)
                if mutation == "record-missing":
                    rows.remove(runner)
                if mutation == "record-self":
                    rows = [r + "sha256=x" if r.endswith("/RECORD,,") else r for r in rows]
                if mutation == "record-hash":
                    rows[rows.index(runner)] = runner.split(",")[0] + ",sha256=AAAA," + runner.split(",")[2]
                data = ("\\n".join(rows) + "\\n").encode()
            if mutation == "tags" and name.endswith(".dist-info/WHEEL"):
                data = b"Wheel-Version: 1.0\\nRoot-Is-Purelib: true\\nTag: py3-none-any\\n"
            out.writestr(name, data)
        if mutation == "duplicate":
            out.writestr(entries[0][0], entries[0][1])
        if mutation == "directory":
            out.writestr(zipfile.ZipInfo("skilltest_sdk/sub/"), b"")
        if mutation == "extra":
            out.writestr("skilltest_sdk/injected.py", b"print('injected')\\n")
        if mutation == "provider":
            out.writestr("skilltest_sdk/_bin/skilltest-fake-provider", b"fake")
`,
      wheelFile,
      mutation,
    ],
    { encoding: "utf8" },
  );
  assert.equal(changed.status, 0, changed.stderr);
  writeFileSync(wheelLog, "");
  result = publishFirst(wheelLog);
  assert.notEqual(result.status, 0, mutation);
  assert.match(result.stderr, message);
  assert.equal(readFileSync(wheelLog, "utf8"), "");
  writeFileSync(wheelFile, wheelBytes);
}
// The wheel check reads each wheel's binary from its staged archive, so a
// missing, re-checksummed or widened archive must refuse publication.
const wheelArchive = join(
  wheelDir,
  `skilltest-${first.target}.${first.bin.endsWith(".exe") ? "zip" : "tar.gz"}`,
);
const wheelArchiveBytes = readFileSync(wheelArchive);
const wheelChecksums = [
  `${wheelArchive}.sha256`,
  join(wheelDir, `skilltest-${first.target}.sha256`),
];
const wheelChecksumText = readFileSync(wheelChecksums[0], "utf8");
for (const [mutation, message] of [
  ["missing", /missing staged archive/],
  ["missing-checksum", /missing staged checksum: .*\.tar\.gz\.sha256/],
  ["missing-legacy-checksum", /missing staged checksum: .*-gnu\.sha256/],
  ["checksum", /staged archive checksum differs/],
  ["widened", /unexpected archive contents/],
]) {
  if (mutation === "missing") rmSync(wheelArchive);
  if (mutation === "missing-checksum") rmSync(wheelChecksums[0]);
  if (mutation === "missing-legacy-checksum") rmSync(wheelChecksums[1]);
  if (mutation === "checksum") writeFileSync(wheelChecksums[1], `${"0".repeat(64)}  x\n`);
  if (mutation === "widened")
    execFileSync("python3", [
      "-c",
      `import hashlib,io,os,sys,tarfile,zipfile
path,*checksums=sys.argv[1:]
if path.endswith('.zip'):
 with zipfile.ZipFile(path,'a') as z: z.writestr('extra','x')
else:
 with tarfile.open(path) as t: entries=[(m,t.extractfile(m).read()) for m in t.getmembers()]
 with tarfile.open(path,'w:gz') as t:
  for m,data in entries: t.addfile(m,io.BytesIO(data))
  extra=tarfile.TarInfo('extra');extra.size=1;t.addfile(extra,io.BytesIO(b'x'))
for checksum in checksums: open(checksum,'w').write(hashlib.sha256(open(path,'rb').read()).hexdigest()+'  '+os.path.basename(path)+'\\n')`,
      wheelArchive,
      ...wheelChecksums,
    ]);
  // The archive verifier runs first in the phase, so the wheel check's own refusal is
  // read from the command the phase runs next.
  result = spawnSync(
    "python3",
    [
      "scripts/stage-and-verify-release-product.py",
      "--check-wheels",
      "products",
      ...targetsOf(first.job),
    ],
    { cwd: fixture, encoding: "utf8" },
  );
  assert.equal(result.status, 1, mutation);
  assert.match(result.stderr, message);
  writeFileSync(wheelLog, "");
  result = publishFirst(wheelLog);
  assert.equal(result.status, 1, mutation);
  assert.equal(readFileSync(wheelLog, "utf8"), "");
  writeFileSync(wheelArchive, wheelArchiveBytes);
  for (const checksum of wheelChecksums) writeFileSync(checksum, wheelChecksumText);
}
const extraWheel = join(wheelDir, "unexpected.whl");
writeFileSync(extraWheel, wheelBytes);
writeFileSync(wheelLog, "");
result = publishFirst(wheelLog);
assert.notEqual(result.status, 0);
assert.match(result.stderr, /unexpected staged wheel/);
assert.equal(readFileSync(wheelLog, "utf8"), "");
rmSync(extraWheel);
// Carrier metadata and archive corruption must fail at the actual publication boundary.
const carrier = join(
  fixture,
  "products",
  first.target,
  readdirSync(join(fixture, "products", first.target)).find((n) => n.endsWith(".tgz")),
);
const savedCarrier = readFileSync(carrier);
execFileSync("python3", [
  "-c",
  `import io,json,sys,tarfile
path=sys.argv[1]
with tarfile.open(path) as t: entries=[(m,t.extractfile(m).read()) for m in t.getmembers()]
with tarfile.open(path,'w:gz') as t:
 for m,data in entries:
  if m.name=='package/package.json':
   doc=json.loads(data);doc['name']='@skill-test/cli-forged';data=json.dumps(doc).encode()
  m.size=len(data);t.addfile(m,io.BytesIO(data))`,
  carrier,
]);
const carrierLog = join(work, "corrupt-carrier.jsonl");
writeFileSync(carrierLog, "");
result = publishFirst(carrierLog);
assert.notEqual(result.status, 0);
assert.match(result.stderr, /carrier identity differs/);
assert.equal(readFileSync(carrierLog, "utf8"), "");
writeFileSync(carrier, savedCarrier);
// Payload and member corruption must also refuse before any npm publish.
for (const [mutation, message] of [
  ["payload", /npm binary differs/],
  ["member", /unexpected npm contents/],
  ["duplicate", /unexpected npm contents/],
  ["link", /unexpected npm contents/],
  ["scripts", /packed npm manifest differs from source/],
]) {
  execFileSync("python3", [
    "-c",
    `import io,json,sys,tarfile
path,mutation=sys.argv[1:]
with tarfile.open(path) as t: entries=[(m,t.extractfile(m).read()) for m in t.getmembers()]
with tarfile.open(path,'w:gz') as t:
 for m,data in entries:
  if m.name.startswith('package/bin/'):
   if mutation=='payload': data=b'not the archived binary'
   if mutation=='link':
    m.type=tarfile.SYMTYPE;m.linkname='/bin/sh';m.size=0;t.addfile(m);continue
  if mutation=='scripts' and m.name=='package/package.json':
   doc=json.loads(data);doc['scripts']={'postinstall':'node -e 0'};data=json.dumps(doc).encode()
  if mutation=='duplicate' and m.name=='package/package.json': t.addfile(m,io.BytesIO(data))
  m.size=len(data);t.addfile(m,io.BytesIO(data))
 if mutation=='member':
  extra=tarfile.TarInfo('package/postinstall.js');extra.size=1;t.addfile(extra,io.BytesIO(b'x'))`,
    carrier,
    mutation,
  ]);
  writeFileSync(carrierLog, "");
  result = publishFirst(carrierLog);
  assert.notEqual(result.status, 0, mutation);
  assert.match(result.stderr, message, mutation);
  assert.equal(readFileSync(carrierLog, "utf8"), "", mutation);
  writeFileSync(carrier, savedCarrier);
}
const extraCarrier = join(fixture, "products", "skill-test-cli-extra.tgz");
writeFileSync(extraCarrier, savedCarrier);
writeFileSync(carrierLog, "");
result = publishFirst(carrierLog);
assert.notEqual(result.status, 0);
assert.match(result.stderr, /unexpected staged npm carrier/);
assert.equal(readFileSync(carrierLog, "utf8"), "");
rmSync(extraCarrier);
const archiveName = `skilltest-${first.target}.${first.bin.endsWith(".exe") ? "zip" : "tar.gz"}`;
const archivePath = join(fixture, "products", first.target, archiveName);
const savedArchive = readFileSync(archivePath);
writeFileSync(archivePath, Buffer.concat([savedArchive, Buffer.from("tampered")]));
writeFileSync(carrierLog, "");
result = publishFirst(carrierLog);
assert.equal(result.status, 1, said(result));
assert.match(result.stderr, /checksum mismatch/);
assert.equal(readFileSync(carrierLog, "utf8"), "");
writeFileSync(archivePath, savedArchive);
// A missing staged carrier must fail before any package can be substituted.
rmSync(carrier);
result = publishFirst(carrierLog);
assert.equal(result.status, 1, said(result));
assert.match(result.stderr, /missing or ambiguous npm carrier/);
assert.equal(readFileSync(carrierLog, "utf8"), "");
writeFileSync(carrier, savedCarrier);
// Only the tagged commit releases: an unknown tag, a job no platform names and a phase
// the job lacks are invalid invocations, and a checkout that moved past the tag is refused.
for (const [job, phase, tag, message] of [
  [first.job, "publish", "v999.0.0", /this checkout has no tag 'v999\.0\.0'/],
  ["build-plan9", "publish", `v${version}`, /gives no platform the job 'build-plan9'/],
  [first.job, "available", `v${version}`, /is no phase of a release job/],
]) {
  result = release(job, phase, carrierLog, { tag });
  assert.equal(result.status, 2, said(result));
  assert.match(result.stderr, message);
}
git("commit", "--quiet", "--allow-empty", "-m", "after the release");
result = publishFirst(carrierLog);
assert.equal(result.status, 1, said(result));
assert.match(result.stderr, /is not this checkout at version/);
assert.equal(readFileSync(carrierLog, "utf8"), "");
console.log(
  "release transport: every job's publish phase passed with only the registries and the forge doubled",
);
