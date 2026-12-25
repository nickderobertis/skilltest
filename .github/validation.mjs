/** @param {unknown} value @param {string} where @returns {Record<string,unknown>} */
export function object(value, where) {
  if (!value || typeof value !== "object" || Array.isArray(value))
    throw new Error(`${where}: expected an object`);
  // The runtime checks reject null, arrays and primitives; this assertion only
  // supplies the index signature TypeScript cannot infer from typeof object.
  return /** @type {Record<string,unknown>} */ (value);
}
/** @param {unknown} value @param {string} where */
export function string(value, where) {
  if (typeof value !== "string" || !value) throw new Error(`${where}: expected a nonempty string`);
  return value;
}
/** @param {unknown} value @param {string} where @returns {unknown[]} */
export function array(value, where) {
  if (!Array.isArray(value)) throw new Error(`${where}: expected an array`);
  return value;
}
/** @param {unknown} value @param {string} where */
export function strings(value, where) {
  return array(value, where).map((v) => string(v, where));
}
/** @param {unknown} value @param {string} where */
function optionalString(value, where) {
  return value === undefined ? undefined : string(value, where);
}
/** @param {unknown} value @param {string} where */
function optionalStrings(value, where) {
  return value === undefined ? undefined : strings(value, where);
}
/** @param {unknown} value @param {string} where */
function condition(value, where) {
  return typeof value === "boolean" || value === undefined ? value : string(value, where);
}
/** @param {unknown} value @param {string} where */
function optionalObject(value, where) {
  return value === undefined ? undefined : object(value, where);
}
/** @param {unknown} value @param {string} where */
function stringMap(value, where) {
  return Object.fromEntries(
    Object.entries(object(value, where)).map(([key, v]) => [key, string(v, where)]),
  );
}
/** GitHub accepts a bare group name or a mapping. @param {unknown} value @param {string} where @returns {import('./models.js').Concurrency|undefined} */
function concurrency(value, where) {
  if (value === undefined) return undefined;
  if (typeof value === "string") return { group: string(value, where) };
  const raw = object(value, where);
  onlyFields(raw, new Set(["group", "cancel-in-progress"]), where);
  return {
    group: string(raw.group, `${where}.group`),
    "cancel-in-progress": condition(raw["cancel-in-progress"], `${where}.cancel-in-progress`),
  };
}
// Fields the resolver models, or that cannot change which runner a job requests
// or how its outcome is reported. Anything else is refused rather than dropped.
const jobFields = new Set([
  "name",
  "uses",
  "if",
  "needs",
  "runs-on",
  "strategy",
  "steps",
  "with",
  "secrets",
  "outputs",
  "permissions",
  "environment",
  "env",
  "defaults",
  "container",
  "concurrency",
  "timeout-minutes",
]);
// `background` and `cancel` start and stop a step that outlives its own turn (the Nx cache
// sidecar); neither changes which jobs run or what they report.
const stepFields = new Set([
  "name",
  "id",
  "uses",
  "run",
  "with",
  "env",
  "if",
  "shell",
  "background",
  "cancel",
]);
const strategyFields = new Set(["matrix", "fail-fast", "max-parallel"]);
/** @param {Record<string,unknown>} raw @param {Set<string>} allowed @param {string} where */
function onlyFields(raw, allowed, where) {
  for (const key of Object.keys(raw))
    if (!allowed.has(key)) throw new Error(`${where}: unsupported field ${key}`);
}
/** @param {unknown} value @returns {import('./models.js').Workflow} */
export function workflow(value) {
  const doc = object(value, "workflow");
  const on =
    typeof doc.on === "string"
      ? { [doc.on]: null }
      : Array.isArray(doc.on)
        ? Object.fromEntries(strings(doc.on, "on").map((n) => [n, null]))
        : object(doc.on, "on");
  /** @type {Record<string,import('./models.js').Trigger|null>} */
  const triggers = {};
  for (const [event, raw] of Object.entries(on)) {
    if (raw === null) {
      triggers[event] = null;
      continue;
    }
    if (event === "schedule") {
      array(raw, "schedule");
      triggers[event] = {};
      continue;
    }
    const filter = object(raw, `on.${event}`);
    const inputs =
      filter.inputs === undefined
        ? undefined
        : Object.fromEntries(
            Object.entries(object(filter.inputs, "inputs")).map(([key, spec]) => [
              key,
              object(spec, "input specification"),
            ]),
          );
    triggers[event] = {
      ...filter,
      branches: optionalStrings(filter.branches, "branches"),
      tags: optionalStrings(filter.tags, "tags"),
      types: optionalStrings(filter.types, "types"),
      paths: optionalStrings(filter.paths, "paths"),
      workflows: optionalStrings(filter.workflows, "workflows"),
      inputs,
    };
  }
  /** @type {Record<string,import('./models.js').Job>} */
  const jobs = {};
  for (const [id, raw] of Object.entries(object(doc.jobs, "workflow.jobs"))) {
    const job = object(raw, `jobs.${id}`);
    if ("continue-on-error" in job) throw new Error("unresolved continue-on-error outcome");
    onlyFields(job, jobFields, `jobs.${id}`);
    const needs = typeof job.needs === "string" ? job.needs : optionalStrings(job.needs, "needs");
    const runner =
      typeof job["runs-on"] === "string"
        ? job["runs-on"]
        : optionalStrings(job["runs-on"], "runner");
    const rawStrategy = optionalObject(job.strategy, "strategy");
    if (rawStrategy) onlyFields(rawStrategy, strategyFields, `jobs.${id}.strategy`);
    const strategy = rawStrategy
      ? { ...rawStrategy, matrix: optionalObject(rawStrategy.matrix, "matrix") }
      : undefined;
    const steps =
      job.steps === undefined
        ? undefined
        : array(job.steps, "steps").map((rawStep) => {
            const step = object(rawStep, "step");
            if ("continue-on-error" in step || "timeout-minutes" in step)
              throw new Error("unresolved step outcome control");
            onlyFields(step, stepFields, `jobs.${id} step`);
            if (step.background !== undefined && typeof step.background !== "boolean")
              throw new Error(`jobs.${id} step.background: expected a boolean`);
            optionalString(step.cancel, `jobs.${id} step.cancel`);
            return {
              id: optionalString(step.id, "step.id"),
              run: optionalString(step.run, "step.run"),
              uses: optionalString(step.uses, "step.uses"),
              if: condition(step.if, "step.if"),
              with: optionalObject(step.with, "step.with"),
              env: optionalObject(step.env, "step.env"),
            };
          });
    jobs[id] = {
      name: optionalString(job.name, "job.name"),
      uses: optionalString(job.uses, "job.uses"),
      if: condition(job.if, "job.if"),
      needs,
      "runs-on": runner,
      strategy,
      steps,
      concurrency: concurrency(job.concurrency, `jobs.${id}.concurrency`),
      with: optionalObject(job.with, "job.with"),
      env: job.env === undefined ? undefined : stringMap(job.env, "job.env"),
      outputs: job.outputs === undefined ? undefined : stringMap(job.outputs, "outputs"),
    };
  }
  // Returning constructed records lets strict tsc check the decoder against the
  // model definitions; no unchecked deserialization assertion bridges them.
  return {
    on: triggers,
    env: doc.env === undefined ? undefined : stringMap(doc.env, "env"),
    concurrency: concurrency(doc.concurrency, "workflow.concurrency"),
    jobs,
  };
}
