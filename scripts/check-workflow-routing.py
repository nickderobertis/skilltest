#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml==6.0.2"]
# ///
# llmlint: ignore-file[new_code_lands_in_a_project] repo-level gate over .github/workflows, which belongs to no Nx project; run workspace-wide from `just check` like scripts/check-release-targets.sh (AGENTS.md: scripts/* are orchestrator-independent glue).
"""Workflow-routing contract: which jobs each GitHub event runs.

The routing (.github/AGENTS.md) lives in the `on:`
triggers, job `if:` guards and `needs:` edges spread over every workflow, where
no single file shows it and a hosted run proves it only after merge. This reads
the committed workflows, evaluates each event the way Actions does — trigger
filters, `if:` expressions (implicit `success()` over `needs`), called
workflows — and asserts the routing:

* a pull request starts `ci.yml` and no other workflow; its jobs report every
  check `.github/governance.json` requires, on a fork head and a docs-only
  change alike; `lint` runs `just lint` and `just supply-chain`, each
  `test-<os>` job runs `just ci-test`, and both select the affected projects
  from the pull request's own base (`NX_BASE` in the workflow `env`);
* an ordinary push to main runs only `budgets` in `ci.yml`, the Rust cache warm
  and every live e2e suite, each from its own push trigger; no pull request
  starts a live suite; `release-plz.yml` runs on that push too, and
  `release.yml` on no push at all;
* the `chore(release):` commit runs `release-plz.yml`, which tags it, and no
  live suite; the `v*` tag starts no workflow, and the GitHub Release
  release-plz publishes starts `release.yml` alone;
* every step running a `just` recipe that reaches Nx (read from the justfile)
  comes after its job installs the pinned bun and the locked workspace, so it
  works on a fresh runner;
* each release.yml job runs its own phases of `just release <job> <phase>` in
  order, `publish` waits for every build job, each platform
  release-platforms.toml ships names a release.yml job and a target the
  toolchain provisions, and no step overrides the registry waiter's bound.

Then it re-runs those assertions over deliberately broken copies of the
workflows, each of which must fail — a gate nobody has watched fail is not known
to work. Quiet on success, one line; `--report` prints the routing table.
"""

from __future__ import annotations

import argparse
import copy
import fnmatch
import json
import re
import sys
import tomllib
from collections.abc import Callable
from dataclasses import dataclass, field
from enum import StrEnum
from pathlib import Path
from typing import Literal, NamedTuple, NewType

import yaml

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / ".github" / "workflows"
TOOLCHAIN = ROOT / "rust-toolchain.toml"
PLATFORMS = ROOT / "release-platforms.toml"
JUSTFILE = ROOT / "justfile"
HARNESS_PROJECTS = (
    ROOT / "live" / "harness"
)  # one Nx project per harness lane: <id>/project.json
HARNESS_RUN = re.compile(r"\bjust test-harness ([A-Za-z0-9_-]+)")
REPO = "nickderobertis/skilltest"
GOVERNANCE = ROOT / ".github" / "governance.json"
# Bun has two readers: the composed workflows install the pin, the live
# workflows the workspace manifest's `packageManager`.
PINS = ROOT / ".github" / "ci-tool-versions"
MANIFEST = ROOT / "package.json"
# The visual-docs step names the capture lane screencomp.toml declares.
SCREENCOMP = ROOT / "screencomp.toml"
VISUAL_DOCS_ACTION = "nickderobertis/screencomp/visual-docs@"
# Every live suite is an `e2e-*.yml` workflow; the set is derived from the files,
# so a new one is held to the same routing without an edit here.
LIVE_GLOB = "e2e-*.yml"
# The one workflow a pull request may start, and what its jobs must run.
PR_WORKFLOW = "ci.yml"
LINT_RECIPES = ("just lint", "just supply-chain")
TEST_RECIPE = "just ci-test"
# What a push to main runs in ci.yml, and the other workflow that push starts.
PUSH_JOBS = ("budgets",)
CACHE_WARM = "rust-cache-warm.yml"
NX_BASE = "${{ github.event.pull_request.base.sha }}"
FIX = "fix the workflow named (.github/AGENTS.md states the intended routing)"


class WorkflowError(ValueError):
    """A workflow file, or an expression in one, this model cannot read."""


WorkflowFile = NewType("WorkflowFile", str)  # a file name under .github/workflows
JobId = NewType("JobId", str)  # a job's key under `jobs:`
EventName = Literal[
    "push", "pull_request", "workflow_dispatch", "workflow_run", "release"
]


TokenKind = Literal["str", "op", "ident"]
_KINDS: dict[str, TokenKind] = {"str": "str", "op": "op", "ident": "ident"}


@dataclass(frozen=True)
class Token:
    kind: TokenKind
    text: str


_TOKEN = re.compile(
    r"\s*(?:(?P<str>'(?:[^']|'')*')|(?P<op>==|!=|&&|\|\||!|\(|\)|,)|(?P<ident>[A-Za-z_][\w.\-]*))"
)


def _tokens(src: str) -> list[Token]:
    out: list[Token] = []
    pos, src = 0, src.strip()
    while pos < len(src):
        m = _TOKEN.match(src, pos)
        if not m or m.end() == pos or m.lastgroup not in _KINDS:
            raise WorkflowError(f"cannot parse expression at {src[pos:]!r}")
        kind = _KINDS[m.lastgroup]
        out.append(Token(kind, m.group(kind)))
        pos = m.end()
        while pos < len(src) and src[pos].isspace():
            pos += 1
    return out


def _truthy(v: object) -> bool:
    return v not in (None, False, "", 0)


def _eq(a: object, b: object) -> bool:
    if isinstance(a, str) and isinstance(b, str):
        return a.lower() == b.lower()  # Actions compares strings case-insensitively
    return a == b


@dataclass(frozen=True)
class Status:
    """The job-status functions an `if:` may call, for one job's `needs`."""

    success: bool = True
    failure: bool = False

    def call(self, name: str) -> bool:
        match name:
            case "success":
                return self.success
            case "failure":
                return self.failure
            case "always":
                return True
            case "cancelled":
                return False
            case _:
                raise WorkflowError(f"unsupported function {name}()")


STATUS_FUNCTIONS = re.compile(r"\b(success|always|failure|cancelled)\(")


class _Parser:
    def __init__(self, src: str, ctx: dict[str, object], status: Status) -> None:
        self.toks, self.i, self.ctx, self.status = _tokens(src), 0, ctx, status

    def peek(self) -> str | None:
        return self.toks[self.i].text if self.i < len(self.toks) else None

    def take(self, expect: str | None = None) -> Token:
        if self.i >= len(self.toks):
            raise WorkflowError(
                f"expression ends early{f', expected {expect!r}' if expect else ''}"
            )
        tok = self.toks[self.i]
        if expect is not None and tok.text != expect:
            raise WorkflowError(f"expected {expect!r}, found {tok.text!r}")
        self.i += 1
        return tok

    def parse(self) -> object:
        v = self.or_()
        if self.i != len(self.toks):
            raise WorkflowError(
                f"trailing tokens: {[t.text for t in self.toks[self.i :]]}"
            )
        return v

    def or_(self) -> object:
        v = self.and_()
        while self.peek() == "||":
            self.take()
            rhs = self.and_()
            v = v if _truthy(v) else rhs
        return v

    def and_(self) -> object:
        v = self.cmp()
        while self.peek() == "&&":
            self.take()
            rhs = self.cmp()
            v = rhs if _truthy(v) else v
        return v

    def cmp(self) -> object:
        v = self.unary()
        while self.peek() in ("==", "!="):
            op = self.take().text
            rhs = self.unary()
            v = _eq(v, rhs) if op == "==" else not _eq(v, rhs)
        return v

    def unary(self) -> object:
        if self.peek() == "!":
            self.take()
            return not _truthy(self.unary())
        return self.atom()

    def atom(self) -> object:
        tok = self.take()
        match tok:
            case Token(kind="op", text="("):
                v = self.or_()
                self.take(")")
                return v
            case Token(kind="str", text=text):
                return text[1:-1].replace("''", "'")
            case Token(kind="ident", text=("true" | "false") as text):
                return text == "true"
            case Token(kind="ident", text=name) if self.peek() == "(":
                self.take("(")
                args: list[object] = []
                if self.peek() != ")":
                    args.append(self.or_())
                    while self.peek() == ",":
                        self.take(",")
                        args.append(self.or_())
                self.take(")")
                return self.call(name, args)
            case Token(kind="ident", text=path):
                return self.lookup(path)
            case _:
                raise WorkflowError(f"unexpected {tok.text!r}")

    def call(self, name: str, args: list[object]) -> object:
        match name, args:
            case "toJSON", [a]:
                return json.dumps(a)
            case "startsWith", [a, b]:
                return (
                    ("" if a is None else str(a))
                    .lower()
                    .startswith(("" if b is None else str(b)).lower())
                )
            case (("success" | "failure" | "always" | "cancelled"), []):
                return self.status.call(name)
            case _:
                raise WorkflowError(
                    f"unsupported function {name}() with {len(args)} argument(s)"
                )

    def lookup(self, path: str) -> object:
        cur: object = self.ctx
        for part in path.split("."):
            if not isinstance(cur, dict):
                return None
            cur = cur.get(part)
        return cur


def evaluate(
    expr: object, ctx: dict[str, object], status: Status | None = None
) -> object:
    """An `if:` value: a bare expression or one `${{ }}`, else the literal itself."""
    if not isinstance(expr, str):
        return expr
    m = re.fullmatch(r"\s*\$\{\{(.*)\}\}\s*", expr, re.DOTALL)
    return _Parser(m.group(1) if m else expr, ctx, status or Status()).parse()


def interpolate(text: str, ctx: dict[str, object]) -> str:
    """A string value: literal text with each `${{ }}` replaced by its value."""
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: str(evaluate(m.group(1), ctx)), text)


@dataclass(frozen=True)
class Step:
    run: str | None
    uses: str | None
    cond: object
    env: dict[str, str]


@dataclass(frozen=True)
class Job:
    id: JobId
    name: str | None
    needs: tuple[JobId, ...]
    cond: object
    uses: str | None
    matrix: dict[str, object]
    steps: tuple[Step, ...]


@dataclass(frozen=True)
class Workflow:
    filename: WorkflowFile
    triggers: dict[str, dict[str, object]]
    jobs: dict[JobId, Job]
    env: dict[str, str] = field(default_factory=dict)


def _mapping(value: object, where: str) -> dict:
    match value:
        case None:
            return {}
        case dict():
            return value
        case _:
            raise WorkflowError(f"{where} must be a mapping")


def _required_mapping(value: object, where: str) -> dict:
    """A mapping that must be present: absent or null is refused, not read as empty."""
    if value is None:
        raise WorkflowError(f"{where} is missing or null")
    return _mapping(value, where)


def _no_continue_on_error(spec: dict, where: str) -> None:
    """`continue-on-error` changes how a failure propagates to `needs`; the model
    does not simulate it, so it is refused rather than silently ignored."""
    if "continue-on-error" in spec:
        raise WorkflowError(
            f"{where}.continue-on-error is not simulated by this model; remove it or model it here"
        )


def _optional_str(value: object, where: str) -> str | None:
    match value:
        case None | str():
            return value
        case _:
            raise WorkflowError(f"{where} must be a string")


def _condition(value: object, where: str) -> object:
    match value:
        case None | bool() | str():
            return value
        case _:
            raise WorkflowError(f"{where} must be an expression string or a boolean")


# The filters `triggered()` simulates, per trigger. A filter outside this table
# (branches-ignore, a pull_request branch filter, push paths, ...) is refused rather
# than ignored, so the model can never report routing Actions would not do; add
# the filter to `triggered()` and here together. `inputs`/`secrets`/`outputs`
# shape a call or dispatch, not whether it fires, so they are accepted as given.
LIST_FILTERS: dict[str, frozenset[str]] = {
    "push": frozenset({"branches", "tags"}),
    "pull_request": frozenset({"types", "paths"}),
    "workflow_run": frozenset({"types", "workflows"}),
    "release": frozenset({"types"}),
}
MAP_FILTERS = frozenset({"inputs", "secrets", "outputs"})


def _filters(trigger: str, spec: dict, where: str) -> dict[str, object]:
    lists = LIST_FILTERS.get(trigger, frozenset())
    for key, value in spec.items():
        match key, value:
            case "paths", list(items) if any(str(i).startswith("!") for i in items):
                raise WorkflowError(
                    f"{where}.paths: a negated (`!`) pattern is not simulated by this model"
                )
            case str(k), list(items) if k in lists and all(
                isinstance(i, str) for i in items
            ):
                pass
            case str(k), (None | dict()) if k in MAP_FILTERS:
                pass
            case _:
                allowed = ", ".join(sorted(lists | MAP_FILTERS))
                raise WorkflowError(
                    f"{where}.{key} is not a filter this model simulates for `{trigger}` ({allowed})"
                )
    return spec


def _triggers(filename: str, on: object) -> dict[str, dict[str, object]]:
    # GitHub refuses this trigger on a public repository by default: the run ends
    # `startup_failure` with no job, so a required context on it never reports.
    if on == "pull_request_target" or (
        isinstance(on, list | dict) and "pull_request_target" in on
    ):
        raise WorkflowError(
            f"{filename}: on.pull_request_target never starts on this public repository, so its jobs report nothing; trigger on pull_request instead"
        )
    return _declared_triggers(filename, on)


def _declared_triggers(filename: str, on: object) -> dict[str, dict[str, object]]:
    match on:
        case str():
            return {on: {}}
        case list() if all(isinstance(k, str) for k in on):
            return {k: {} for k in on}
        case dict() if all(isinstance(k, str) for k in on):
            out: dict[str, dict[str, object]] = {}
            for name, spec in on.items():
                match name, spec:
                    case "schedule", list():
                        out[name] = {}  # crons: no event modelled here reads them
                    case _, (None | dict()):
                        out[name] = _filters(
                            name,
                            _mapping(spec, f"{filename}: on.{name}"),
                            f"{filename}: on.{name}",
                        )
                    case _:
                        raise WorkflowError(
                            f"{filename}: on.{name} must be a mapping of filters"
                        )
            return out
        case _:
            raise WorkflowError(
                f"{filename}: `on` must be an event name, a list of them, or a mapping"
            )


def _matrix(value: object, where: str) -> dict[str, object]:
    """A matrix in a form `_contexts()` expands exactly: one axis, or only `include` rows.

    A cartesian product, `exclude`, or `include` merged into axes is refused
    rather than mis-expanded."""
    matrix = _mapping(value, where)
    match matrix:
        case _ if not matrix:
            pass
        case {"include": list(rows)} if len(matrix) == 1 and all(
            isinstance(r, dict) for r in rows
        ):
            pass
        case _ if len(matrix) == 1 and not {"include", "exclude"} & set(matrix):
            axis, values = next(iter(matrix.items()))
            if not isinstance(values, list):
                raise WorkflowError(f"{where}.{axis} must be a list of values")
        case _:
            raise WorkflowError(
                f"{where} must be one axis or only `include` rows; this model does not expand {list(matrix)}"
            )
    return matrix


def _steps(value: object, where: str) -> tuple[Step, ...]:
    match value:
        case None:
            return ()
        case list(raw_steps):
            pass
        case _:
            raise WorkflowError(f"{where}.steps must be a list")
    steps = []
    for i, raw_step in enumerate(raw_steps):
        at = f"{where}.steps[{i}]"
        step = _required_mapping(raw_step, at)
        _no_continue_on_error(step, at)
        env = _mapping(step.get("env"), f"{at}.env")
        if not all(isinstance(v, str | int | float | bool) for v in env.values()):
            raise WorkflowError(f"{at}.env values must be scalars")
        steps.append(
            Step(
                _optional_str(step.get("run"), f"{at}.run"),
                _optional_str(step.get("uses"), f"{at}.uses"),
                _condition(step.get("if", True), f"{at}.if"),
                {str(k): str(v) for k, v in env.items()},
            )
        )
    return tuple(steps)


def parse_workflow(filename: str, raw: object) -> Workflow:
    doc = _mapping(raw, filename)
    triggers = _triggers(
        filename, doc.get(True, doc.get("on"))
    )  # YAML 1.1 reads a bare `on` as True
    jobs: dict[JobId, Job] = {}
    for job_id, raw_job in _required_mapping(
        doc.get("jobs"), f"{filename}: jobs"
    ).items():
        if not isinstance(job_id, str):
            raise WorkflowError(f"{filename}: job id {job_id!r} must be a string")
        where = f"{filename}: jobs.{job_id}"
        job = _required_mapping(raw_job, where)
        _no_continue_on_error(job, where)
        match job.get("needs", []):
            case str(one):
                needs: list[str] = [one]
            case list(many) if all(isinstance(n, str) for n in many):
                needs = many
            case _:
                raise WorkflowError(f"{where}.needs must be a job id or a list of them")
        strategy = _mapping(job.get("strategy"), f"{where}.strategy")
        jobs[JobId(job_id)] = Job(
            id=JobId(job_id),
            name=_optional_str(job.get("name"), f"{where}.name"),
            needs=tuple(JobId(n) for n in needs),
            cond=_condition(job.get("if"), f"{where}.if"),
            uses=_optional_str(job.get("uses"), f"{where}.uses"),
            matrix=_matrix(strategy.get("matrix"), f"{where}.strategy.matrix"),
            steps=_steps(job.get("steps"), where),
        )
    env = _mapping(doc.get("env"), f"{filename}: env")
    if not all(isinstance(v, str | int | float | bool) for v in env.values()):
        raise WorkflowError(f"{filename}: env values must be scalars")
    return Workflow(
        WorkflowFile(filename), triggers, jobs, {str(k): str(v) for k, v in env.items()}
    )


def required_checks(path: Path) -> tuple[str, ...]:
    """The checks `.github/governance.json` asks branch protection to require."""
    match json.loads(path.read_text()):
        case {"required_checks": [*checks]} if checks and all(
            isinstance(c, str) for c in checks
        ):
            return tuple(checks)
        case _:
            raise WorkflowError(
                f"{path.name}: needs a non-empty `required_checks` list of check names"
            )


def bun_versions(pins: Path, manifest: Path) -> tuple[str, str]:
    """Bun as `.github/ci-tool-versions` pins it and as `package.json` declares it."""
    pinned = re.findall(r"^bun=(\S+)$", pins.read_text(), re.MULTILINE)
    if len(pinned) != 1:
        raise WorkflowError(f"{pins.name}: needs exactly one `bun=VERSION` line")
    match json.loads(manifest.read_text()):
        case {"packageManager": str(manager)} if re.fullmatch(r"bun@\S+", manager):
            return pinned[0], manager.removeprefix("bun@")
        case _:
            raise WorkflowError(
                f"{manifest.name}: needs a `packageManager` of the form bun@VERSION"
            )


def visual_docs_arch_drift(raw: dict[str, object], config: Path) -> list[str]:
    """Each visual-docs step's `arch` that screencomp.toml does not capture."""
    match tomllib.loads(config.read_text()):
        case {"capture": {"arches": [*arches]}} if all(
            isinstance(a, str) for a in arches
        ):
            pass
        case _:
            raise WorkflowError(
                f"{config.name}: needs a [capture] table with an `arches` list"
            )
    out = []
    for name, doc in raw.items():
        jobs = doc.get("jobs") if isinstance(doc, dict) else None
        for job_id, job in (jobs if isinstance(jobs, dict) else {}).items():
            steps = job.get("steps") if isinstance(job, dict) else None
            for step in steps if isinstance(steps, list) else []:
                match step:
                    case {"uses": str(uses), "with": {"arch": arch}} if (
                        uses.startswith(VISUAL_DOCS_ACTION) and arch not in arches
                    ):
                        out.append(
                            f"{name}:{job_id} compares the visual docs for arch {arch!r}, which "
                            f"{config.name} does not capture ({', '.join(arches)}); name one lane in both"
                        )
                    case _:
                        pass
    return out


def load_raw(directory: Path) -> dict[str, object]:
    return {
        path.name: yaml.safe_load(path.read_text())
        for path in sorted(directory.glob("*.yml"))
    }


def parse_all(raw: dict[str, object]) -> dict[WorkflowFile, Workflow]:
    return {WorkflowFile(name): parse_workflow(name, doc) for name, doc in raw.items()}


_RECIPE = re.compile(r"^@?([a-z][\w-]*)(?:\s[^:]*)?:(?!=)")
_JUST_CALL = re.compile(r"\bjust\s+([a-z][\w-]*)")
_NX_CALL = ("{{nx}}", "{{affected}}", "bunx nx")


def nx_recipes(justfile: Path) -> frozenset[str]:
    """The justfile recipes that invoke Nx, directly or through another recipe."""
    bodies: dict[str, list[str]] = {}
    current: str | None = None
    for line in justfile.read_text().splitlines():
        if line[:1] in (" ", "\t"):
            if current is not None:
                bodies[current].append(line)
        elif m := _RECIPE.match(line):
            current = m.group(1)
            bodies[current] = []
        elif line.strip() and not line.startswith("#"):
            current = None
    found = {
        name
        for name, body in bodies.items()
        if any(n in ln for ln in body for n in _NX_CALL)
    }
    while True:
        more = {
            name
            for name, body in bodies.items()
            if any(c in found for ln in body for c in _JUST_CALL.findall(ln))
        }
        if more <= found:
            break
        found |= more
    if not found:
        raise WorkflowError(
            f"{justfile}: no recipe invokes nx; the justfile is not the one this model reads"
        )
    return frozenset(found)


WORKSPACE_INSTALLS = frozenset(
    {"bootstrap", "bootstrap-node"}
)  # the recipes that install the locked workspace


def _installs_workspace(step: Step) -> bool:
    return any(r in WORKSPACE_INSTALLS for r in _JUST_CALL.findall(step.run or ""))


def nx_without_install(
    wfs: dict[WorkflowFile, Workflow], recipes: frozenset[str]
) -> list[str]:
    """Steps that reach Nx before their job installs bun and the locked workspace."""
    bad = []
    for wf in wfs.values():
        for job in wf.jobs.values():
            bun = installed = False
            for step in job.steps:
                bun = bun or (step.uses or "").startswith("oven-sh/setup-bun@")
                installed = installed or (bun and _installs_workspace(step))
                for recipe in _JUST_CALL.findall(step.run or ""):
                    if recipe in recipes and not installed:
                        bad.append(
                            f"{wf.filename}:{job.id} runs `just {recipe}`, which invokes nx, before installing "
                            "bun (oven-sh/setup-bun) and the locked workspace (`just bootstrap-node` or `just bootstrap`)"
                        )
    return bad


def live_suites(wfs: dict[WorkflowFile, Workflow]) -> tuple[WorkflowFile, ...]:
    return tuple(sorted(f for f in wfs if fnmatch.fnmatch(f, LIVE_GLOB)))


def toolchain_targets(path: Path) -> set[str]:
    """The `targets` rust-toolchain.toml provisions."""
    match tomllib.loads(path.read_text()):
        case {"toolchain": {"targets": list(targets)}}:
            pass
        case _:
            raise WorkflowError(
                f"{path.name}: needs a [toolchain] table with a `targets` list"
            )
    if not all(isinstance(t, str) for t in targets):
        raise WorkflowError(
            f"{path.name}: [toolchain].targets must be a list of target triples"
        )
    return set(targets)


def release_platforms(path: Path) -> dict[str, JobId]:
    """Each Rust target release-platforms.toml ships, with the release.yml job building it."""
    match tomllib.loads(path.read_text()):
        case {"platform": list(rows)} if rows:
            pass
        case _:
            raise WorkflowError(f"{path.name}: needs at least one [[platform]] table")
    out: dict[str, JobId] = {}
    for row in rows:
        match row:
            case {"target": str(target), "job": str(job)} if target and job:
                if target in out:
                    raise WorkflowError(
                        f"{path.name}: `{target}` is declared by more than one [[platform]]"
                    )
                out[target] = JobId(job)
            case _:
                raise WorkflowError(
                    f"{path.name}: every [[platform]] needs a non-empty string `target` and `job`"
                )
    return out


def matrix_targets(wfs: dict[WorkflowFile, Workflow]) -> dict[str, set[str]]:
    """Each Rust target a build matrix names — as a `target` axis or in `include`
    rows — with the workflows naming it."""
    out: dict[str, set[str]] = {}
    for wf in wfs.values():
        for job in wf.jobs.values():
            axis = job.matrix.get("target")
            rows = job.matrix.get("include")
            named = [
                *(axis if isinstance(axis, list) else []),
                *(r.get("target") for r in (rows if isinstance(rows, list) else [])),
            ]
            for target in named:
                match target:
                    case None:
                        pass  # an `include` row that names no target
                    case str():
                        out.setdefault(target, set()).add(wf.filename)
                    case _:
                        raise WorkflowError(
                            f"{wf.filename}: jobs.{job.id} names a non-string matrix target {target!r}"
                        )
    return out


@dataclass(frozen=True)
class Event:
    label: str
    name: EventName  # github.event_name
    ref: str
    payload: dict[str, object] = field(default_factory=dict)
    dispatch: WorkflowFile | None = (
        None  # the workflow file a workflow_dispatch targets
    )
    changed: tuple[
        str, ...
    ] = ()  # the files a pull request changes, read by a `paths` filter

    def ctx(self, matrix: dict[str, object] | None = None) -> dict[str, object]:
        ref_name = self.ref.removeprefix("refs/heads/").removeprefix("refs/tags/")
        github = {
            "event_name": self.name,
            "ref": self.ref,
            "ref_name": ref_name,
            "repository": REPO,
        }
        return {"github": {**github, "event": self.payload}, "matrix": matrix or {}}


# A change to the Rust core, which every path-filtered workflow covers, and a
# docs-only change, which none does: a required context must be reported on both.
CORE_CHANGE = ("crates/skilltest-core/src/lib.rs",)
DOCS_CHANGE = ("docs/e2e.md",)


def pull_request(
    action: str = "synchronize",
    fork: bool = False,
    changed: tuple[str, ...] = CORE_CHANGE,
) -> Event:
    head = "someone/skilltest" if fork else REPO
    what = "docs-only" if changed == DOCS_CHANGE else ", ".join(changed)
    return Event(
        f"pull_request ({'fork' if fork else 'same-repo'}, {action}, {what})",
        "pull_request",
        "refs/pull/1/merge",
        {"action": action, "pull_request": {"head": {"repo": {"full_name": head}}}},
        changed=changed,
    )


def push_main(message: str) -> Event:
    return Event(
        f"push to main ({message})",
        "push",
        "refs/heads/main",
        {"head_commit": {"message": message}},
    )


def release_published(tag: str) -> Event:
    return Event(
        f"release published {tag}",
        "release",
        f"refs/tags/{tag}",
        {"action": "published", "release": {"tag_name": tag}},
    )


def push_tag(tag: str) -> Event:
    return Event(
        f"push tag {tag}",
        "push",
        f"refs/tags/{tag}",
        {"head_commit": {"message": "chore(release): 0.13.0"}},
    )


def dispatch(filename: WorkflowFile) -> Event:
    return Event(
        f"workflow_dispatch {filename}",
        "workflow_dispatch",
        "refs/heads/main",
        dispatch=filename,
    )


def _matches(patterns: object, name: str) -> bool:
    return isinstance(patterns, list) and any(
        fnmatch.fnmatch(name, str(p)) for p in patterns
    )


def _glob(pattern: str) -> re.Pattern[str]:
    """An Actions path glob: `**` crosses directories, `*` and `?` do not."""
    out = []
    for i, part in enumerate(re.split(r"(\*\*/?|\*|\?)", pattern)):
        if i % 2 == 0:
            out.append(re.escape(part))
        else:
            out.append({"*": "[^/]*", "?": "[^/]"}.get(part, ".*"))
    return re.compile("".join(out))


def _touches(patterns: object, changed: tuple[str, ...]) -> bool:
    return isinstance(patterns, list) and any(
        _glob(str(p)).fullmatch(f) for p in patterns for f in changed
    )


def triggered(wf: Workflow, event: Event) -> bool:
    on = wf.triggers
    match event.name:
        case "workflow_dispatch":
            return "workflow_dispatch" in on and event.dispatch == wf.filename
        case "pull_request":
            kind = "pull_request"
            if kind not in on:
                return False
            declared = on[kind].get("types")
            types = (
                declared
                if isinstance(declared, list) and declared
                else ["opened", "synchronize", "reopened"]
            )
            if "paths" in on[kind] and not _touches(on[kind]["paths"], event.changed):
                return False
            return event.payload["action"] in types
        case "release" if "release" in on:
            # Unfiltered, every release activity fires it.
            declared = on["release"].get("types")
            return not isinstance(declared, list) or event.payload["action"] in declared
        case "push" if "push" in on:
            # Unfiltered, a push of any branch or tag fires it; with a `branches`
            # or `tags` filter, only the refs the present filters match.
            spec = on["push"]
            branches, tags = spec.get("branches"), spec.get("tags")
            if branches is None and tags is None:
                return True
            if event.ref.startswith("refs/tags/"):
                return _matches(tags, event.ref.removeprefix("refs/tags/"))
            return _matches(branches, event.ref.removeprefix("refs/heads/"))
        case _:
            return False


class Result(StrEnum):
    SUCCESS = "success"
    FAILURE = "failure"
    SKIPPED = "skipped"


@dataclass
class JobRun:
    workflow: WorkflowFile
    job: JobId
    result: Result
    contexts: list[str]
    commands: list[str] = field(default_factory=list)
    called: dict[JobId, JobRun] = field(default_factory=dict)


def _contexts(job: Job, event: Event) -> list[str]:
    rows: list[dict[str, object]] = [
        {k: v}
        for k, vals in job.matrix.items()
        if k != "include" and isinstance(vals, list)
        for v in vals
    ]
    include = job.matrix.get("include")
    rows = rows or (list(include) if isinstance(include, list) else []) or [{}]
    out = []
    for row in rows:
        shown = interpolate(job.name or job.id, event.ctx(row))
        if job.name is None and row:
            shown = f"{shown} ({', '.join(str(v) for v in row.values())})"
        out.append(shown)
    return out


def run_workflow(
    filename: WorkflowFile,
    wfs: dict[WorkflowFile, Workflow],
    event: Event,
    fail: frozenset[str],
) -> dict[JobId, JobRun]:
    """Every job's outcome for `event`, failing the `workflow:job` keys in `fail`."""
    jobs = wfs[filename].jobs
    results: dict[JobId, JobRun] = {}
    pending = list(jobs)
    while pending:
        ready = next(
            (j for j in pending if all(n in results for n in jobs[j].needs)), None
        )
        if ready is None:
            raise WorkflowError(
                f"{filename}: needs cycle or unknown job among {pending}"
            )
        pending.remove(ready)
        job = jobs[ready]
        ok = all(results[n].result == Result.SUCCESS for n in job.needs)
        status = Status(
            success=ok,
            failure=any(results[n].result == Result.FAILURE for n in job.needs),
        )
        uses_status = isinstance(job.cond, str) and STATUS_FUNCTIONS.search(job.cond)
        runs = (
            _truthy(evaluate(job.cond, event.ctx(), status))
            if job.cond is not None
            else True
        )
        if not uses_status:
            runs = runs and ok  # Actions' implicit `success() &&`
        run = JobRun(filename, ready, Result.SKIPPED, _contexts(job, event))
        if runs:
            run.result = Result.SUCCESS
            if job.uses and job.uses.startswith("./.github/workflows/"):
                callee = WorkflowFile(job.uses.rsplit("/", 1)[-1])
                if callee not in wfs or "workflow_call" not in wfs[callee].triggers:
                    raise WorkflowError(
                        f"{filename}: jobs.{ready} calls {callee}, which declares no workflow_call trigger"
                    )
                run.called = run_workflow(callee, wfs, event, fail)
                if any(r.result == Result.FAILURE for r in run.called.values()):
                    run.result = Result.FAILURE
            for step in job.steps:
                if not _truthy(evaluate(step.cond, event.ctx(), status)):
                    continue
                match step:
                    case Step(run=str(command)):
                        env = {
                            k: interpolate(v, event.ctx()) for k, v in step.env.items()
                        }
                        # Substitute the step's own env into `"$VAR"`, as the shell would.
                        run.commands.append(
                            re.sub(
                                r'"\$(\w+)"',
                                lambda m, env=env: env.get(m.group(1), m.group(0)),
                                command,
                            ).strip()
                        )
                    case Step(uses=str(action)):
                        run.commands.append(f"uses {action}")
            if f"{filename}:{ready}" in fail:
                run.result = Result.FAILURE
        results[ready] = run
    return results


Runs = dict[WorkflowFile, dict[JobId, JobRun]]


def simulate(
    wfs: dict[WorkflowFile, Workflow], event: Event, fail: frozenset[str] = frozenset()
) -> Runs:
    return {
        f: run_workflow(f, wfs, event, fail)
        for f, wf in wfs.items()
        if triggered(wf, event)
    }


def _ran(runs: Runs, filename: WorkflowFile) -> list[JobId]:
    return [j for j, r in runs.get(filename, {}).items() if r.result != Result.SKIPPED]


def harness_lanes(wfs: dict[WorkflowFile, Workflow]) -> dict[str, WorkflowFile]:
    """Each harness id a workflow runs through `just test-harness <id>`, with the workflow."""
    return {
        m.group(1): wf.filename
        for wf in wfs.values()
        for job in wf.jobs.values()
        for step in job.steps
        if step.run
        for m in HARNESS_RUN.finditer(step.run)
    }


def _first_line(job: Job, needle: str) -> int | None:
    """The position of the first line of `job`'s run scripts containing `needle`."""
    lines = [line for step in job.steps if step.run for line in step.run.splitlines()]
    return next((i for i, line in enumerate(lines) if needle in line), None)


RELEASE = WorkflowFile("release.yml")
RELEASE_PLZ = WorkflowFile("release-plz.yml")
RELEASE_CALL = re.compile(r"^just release (\S+) (\S+) --tag \"\$TAG\"$", re.M)
BUILD_PHASES = ("build", "publish", "verify")
# `publish` first confirms the registries serve what every build job published.
PUBLISH_JOB = JobId("publish")
PUBLISH_PHASES = ("available", *BUILD_PHASES)


def release_pipeline(
    wfs: dict[WorkflowFile, Workflow], platforms: dict[str, JobId]
) -> list[str]:
    """Where release.yml no longer runs each job's own release phases to completion."""
    release = wfs.get(RELEASE)
    if release is None:
        return [f"{RELEASE} is missing: nothing publishes a release"]
    bad = [
        f"release-platforms.toml builds {target} in `{job}`, which is not a {RELEASE} job"
        for target, job in sorted(platforms.items())
        if job not in release.jobs
    ]
    builders = set(platforms.values())
    for job in release.jobs.values():
        calls = [c for st in job.steps for c in RELEASE_CALL.findall(st.run or "")]
        expected = PUBLISH_PHASES if job.id == PUBLISH_JOB else BUILD_PHASES
        if calls != [(job.id, phase) for phase in expected]:
            bad.append(
                f'{RELEASE}:{job.id} does not run `just release {job.id} <phase> --tag "$TAG"` '
                f"for exactly {', '.join(expected)}, in that order"
            )
        if job.id != PUBLISH_JOB and job.id not in builders:
            bad.append(
                f"{RELEASE}:{job.id} builds no platform release-platforms.toml names"
            )
        bad += [
            f"{RELEASE}:{job.id} overrides {key}; the install bound is the script's own default"
            for st in job.steps
            for key in st.env
            if key.startswith("SKILLTEST_REGISTRY_")
        ]
    publish = release.jobs.get(PUBLISH_JOB)
    if publish is None:
        bad.append(f"{RELEASE} has no `{PUBLISH_JOB}` job")
    else:
        bad += [
            f"{RELEASE}:{PUBLISH_JOB} does not wait for `{job}`"
            for job in sorted(set(release.jobs) - {PUBLISH_JOB} - set(publish.needs))
        ]
    helper = (ROOT / "scripts" / "await-registry-install.sh").read_text()
    bad += [
        f"scripts/await-registry-install.sh no longer defaults to `{default}`; a release's install bound is 10 attempts 30 s apart"
        for default in (
            "${SKILLTEST_REGISTRY_ATTEMPTS:-10}",
            "${SKILLTEST_REGISTRY_INTERVAL:-30}",
        )
        if default not in helper
    ]
    return bad


def _commands(run: JobRun | None) -> list[str]:
    """Each line of the shell a job ran, so a recipe is found inside a longer script."""
    return [ln.strip() for c in (run.commands if run else []) for ln in c.splitlines()]


def violations(
    wfs: dict[WorkflowFile, Workflow],
    provisioned: set[str],
    recipes: frozenset[str],
    required: tuple[str, ...],
    platforms: dict[str, JobId],
    lane_root: Path = HARNESS_PROJECTS,
) -> list[str]:
    """Every way the workflows break the routing, given the toolchain's targets, Nx recipes, required checks, release platforms and lanes."""
    bad: list[str] = nx_without_install(wfs, recipes)
    bad += release_pipeline(wfs, platforms)
    # Every per-harness lane a workflow runs is a live project of its own.
    bad += [
        f"{wf} runs `just test-harness {hid}`, but live/harness/{hid}/project.json does not exist"
        for hid, wf in sorted(harness_lanes(wfs).items())
        if not (lane_root / hid / "project.json").is_file()
    ]
    if PR_WORKFLOW not in wfs:
        return [f"{PR_WORKFLOW} is missing: the gate has no workflow"]
    ci = wfs[WorkflowFile(PR_WORKFLOW)]
    lives = live_suites(wfs)
    if not lives:
        bad.append(f"no live suite ({LIVE_GLOB}) exists to route")

    # The toolchain provisions exactly the targets a release job or a build matrix names.
    built = matrix_targets(wfs)
    for target, job in platforms.items():
        built.setdefault(target, set()).add(f"{RELEASE}:{job}")
    bad += [
        f"{target} is built by {', '.join(sorted(by))} but missing from rust-toolchain.toml's targets"
        for target, by in sorted(built.items())
        if target not in provisioned
    ]
    bad += [
        f"rust-toolchain.toml provisions {t}, which no release platform or build matrix names"
        for t in sorted(provisioned - set(built))
    ]

    # Pull requests: ci.yml alone, every required check reported, the affected
    # projects from the pull request's own base. Same-repo and fork heads alike,
    # and a docs-only change no path filter matches.
    bad += [
        f"{wf.filename}: declares a pull_request trigger; only {PR_WORKFLOW} runs on a pull request"
        for wf in wfs.values()
        if "pull_request" in wf.triggers and wf.filename != PR_WORKFLOW
    ]
    if ci.env.get("NX_BASE") != NX_BASE:
        bad.append(
            f"{PR_WORKFLOW}: `env.NX_BASE` is not `{NX_BASE}`, so the affected projects are not selected from the pull request's own base"
        )
    for event in (
        pull_request("opened"),
        pull_request("synchronize"),
        pull_request("synchronize", fork=True),
        pull_request("synchronize", changed=DOCS_CHANGE),
    ):
        runs = simulate(wfs, event)
        bad += [
            f"{event.label}: {wf} is started; only {PR_WORKFLOW} runs on a pull request"
            for wf in runs
            if wf != PR_WORKFLOW and wf not in lives
        ]
        bad += [
            f"{event.label}: live suite {live} is triggered"
            for live in lives
            if live in runs
        ]
        ci_runs = runs.get(WorkflowFile(PR_WORKFLOW), {})
        reported = {
            c
            for r in ci_runs.values()
            if r.result != Result.SKIPPED
            for c in r.contexts
        }
        bad += [
            f"{event.label}: required check `{c}` is not reported"
            for c in required
            if c not in reported
        ]
        for job_id, r in ci_runs.items():
            bad += [
                f"{event.label}: {PR_WORKFLOW}:{job_id} calls {sub.workflow}"
                for sub in r.called.values()
                if sub.result != Result.SKIPPED
            ]
        lint = _commands(ci_runs.get(JobId("lint")))
        bad += [
            f"{event.label}: {PR_WORKFLOW} `lint` does not run `{recipe}`"
            for recipe in LINT_RECIPES
            if recipe not in lint
        ]
        tests = [j for j in ci_runs if j.startswith("test-")]
        if not tests:
            bad.append(f"{event.label}: {PR_WORKFLOW} runs no `test-<os>` job")
        bad += [
            f"{event.label}: {PR_WORKFLOW} `{job_id}` does not run `{TEST_RECIPE}`"
            for job_id in tests
            if TEST_RECIPE not in _commands(ci_runs[job_id])
        ]

    # An ordinary push to main: the base history's budget record, the cache warm
    # and every live suite, plus release-plz; nothing a pull request already proved,
    # and no publishing.
    feat = push_main("feat: something (#99)")
    runs = simulate(wfs, feat)
    ran = _ran(runs, WorkflowFile(PR_WORKFLOW))
    if sorted(ran) != sorted(PUSH_JOBS):
        bad.append(
            f"{feat.label}: {PR_WORKFLOW} runs {ran}, not only {list(PUSH_JOBS)}"
        )
    if not _ran(runs, WorkflowFile(CACHE_WARM)):
        bad.append(f"{feat.label}: {CACHE_WARM} does not run")
    bad += [
        f"{feat.label}: live suite {live} does not run"
        for live in lives
        if not _ran(runs, live)
    ]
    if not _ran(runs, RELEASE_PLZ):
        bad.append(f"{feat.label}: {RELEASE_PLZ} does not run")
    if _ran(runs, RELEASE):
        bad.append(f"{feat.label}: {RELEASE} is triggered by the push")

    # The release commit: release-plz tags it, and no live suite runs again.
    rel = push_main("chore(release): 0.13.0")
    runs = simulate(wfs, rel)
    if not _ran(runs, RELEASE_PLZ):
        bad.append(f"{rel.label}: {RELEASE_PLZ} does not run, so nothing tags it")
    bad += [
        f"{rel.label}: {wf} runs {_ran(runs, wf)}"
        for wf in (RELEASE, *lives)
        if _ran(runs, wf)
    ]
    for wf, rs in runs.items():
        bad += [
            f"{rel.label}: {wf}:{r.job} calls a workflow"
            for r in rs.values()
            if any(s.result != Result.SKIPPED for s in r.called.values())
        ]
    # The tag starts nothing; the Release published on it starts release.yml alone.
    tag = push_tag("v0.13.0")
    bad += [
        f"{tag.label}: {wf} runs on the tag"
        for wf, rs in simulate(wfs, tag).items()
        if _ran({wf: rs}, wf)
    ]
    published = release_published("v0.13.0")
    runs = simulate(wfs, published)
    if RELEASE in wfs and sorted(_ran(runs, RELEASE)) != sorted(wfs[RELEASE].jobs):
        bad.append(
            f"{published.label}: {RELEASE} runs {_ran(runs, RELEASE)}, not every job"
        )
    bad += [
        f"{published.label}: {wf} runs on the release"
        for wf in runs
        if wf != RELEASE and _ran(runs, wf)
    ]

    # Each live suite is still runnable by hand.
    bad += [
        f"{dispatch(live).label}: does not run"
        for live in lives
        if not _ran(simulate(wfs, dispatch(live)), live)
    ]
    return bad


# Deliberately broken edits of the raw workflow documents (YAML 1.1 parses the
# bare `on` key as True), each of which the contract must reject.
class Mutation(NamedTuple):
    label: str
    apply: Callable[[dict], object]


def _jobs(d: dict, workflow: str) -> dict:
    return d[workflow]["jobs"]


def _retarget(job: dict, target: str) -> None:
    job["strategy"]["matrix"]["include"][0]["target"] = target


def _drop_run(job: dict, recipe: str) -> None:
    job["steps"] = [s for s in job["steps"] if s.get("run", "").strip() != recipe]


def _drop_job(d: dict, workflow: str, job_id: str) -> None:
    jobs = _jobs(d, workflow)
    jobs.pop(job_id)
    for job in jobs.values():
        if isinstance(job.get("needs"), list) and job_id in job["needs"]:
            job["needs"].remove(job_id)


def _without_release_guard(job: dict) -> None:
    job["if"] = job["if"].replace(
        "!startsWith(github.event.head_commit.message, 'chore(release):')", "true"
    )


def _new_live_suite(d: dict) -> None:
    suite = copy.deepcopy(d["e2e-codex.yml"])
    suite[True].pop("push")
    d["e2e-new.yml"] = suite


FORK_GUARD = "github.event.pull_request.head.repo.full_name == github.repository"
MUTATIONS: tuple[Mutation, ...] = (
    Mutation(
        "a live suite triggered on pull_request",
        lambda d: d["e2e-claude.yml"][True].update({"pull_request": None}),
    ),
    Mutation(
        "a second workflow on pull_request",
        lambda d: d[CACHE_WARM][True].update({"pull_request": None}),
    ),
    Mutation(
        "a live suite without its push-to-main trigger",
        lambda d: d["e2e-qwen.yml"][True].pop("push"),
    ),
    Mutation("a new live suite no push to main runs", _new_live_suite),
    Mutation(
        "a live suite without the release-commit guard",
        lambda d: _without_release_guard(_jobs(d, "e2e-goose.yml")["live"]),
    ),
    Mutation(
        "release-plz off its push-to-main trigger",
        lambda d: d[RELEASE_PLZ].update({True: {"workflow_dispatch": None}}),
    ),
    Mutation(
        "release.yml started by the tag as well as the Release",
        lambda d: d[RELEASE][True].update({"push": {"tags": ["v*"]}}),
    ),
    Mutation(
        "release.yml off the published Release",
        lambda d: d[RELEASE][True]["release"].update({"types": ["created"]}),
    ),
    Mutation(
        "a live suite started by the published Release",
        lambda d: d["e2e-claude.yml"][True].update({"release": None}),
    ),
    Mutation(
        "a test job running on a push to main",
        lambda d: _jobs(d, PR_WORKFLOW)["test-linux"].pop("if"),
    ),
    Mutation(
        "budgets skipped on a push to main",
        lambda d: _jobs(d, PR_WORKFLOW)["budgets"].update(
            {"if": "github.event_name == 'pull_request'"}
        ),
    ),
    Mutation(
        "the cache warm off its push trigger",
        lambda d: d[CACHE_WARM].update({True: {"workflow_dispatch": None}}),
    ),
    Mutation(
        "no explicit NX_BASE on a pull request",
        lambda d: d[PR_WORKFLOW]["env"].pop("NX_BASE"),
    ),
    Mutation(
        "lint without the supply-chain audit",
        lambda d: _drop_run(_jobs(d, PR_WORKFLOW)["lint"], "just supply-chain"),
    ),
    Mutation(
        "a test job that runs no tests",
        lambda d: _drop_run(_jobs(d, PR_WORKFLOW)["test-macos"], TEST_RECIPE),
    ),
    Mutation(
        "a required check skipped on a fork pull request",
        lambda d: _jobs(d, PR_WORKFLOW)["lint"].update({"if": FORK_GUARD}),
    ),
    Mutation(
        "a required check no job reports",
        lambda d: _drop_job(d, PR_WORKFLOW, "test-windows"),
    ),
    Mutation(
        "a required check behind a path filter",
        lambda d: d[PR_WORKFLOW][True].update(
            {"pull_request": {"paths": ["crates/**"]}}
        ),
    ),
    Mutation(
        "a live suite reaching nx before installing the workspace",
        lambda d: _jobs(d, "e2e-judge-api.yml")["live"].update(
            steps=[
                s
                for s in _jobs(d, "e2e-judge-api.yml")["live"]["steps"]
                if "bootstrap" not in s.get("run", "")
            ]
        ),
    ),
    Mutation(
        "a release job that skips its verify phase",
        lambda d: _jobs(d, RELEASE)["build-macos"].update(
            steps=[
                st
                for st in _jobs(d, RELEASE)["build-macos"]["steps"]
                if "build-macos verify" not in st.get("run", "")
            ]
        ),
    ),
    Mutation(
        "a release job publishing before it builds",
        lambda d: _jobs(d, RELEASE)["build-linux"]["steps"].reverse(),
    ),
    Mutation(
        "a release job running another job's phase",
        lambda d: [
            st.update({"run": st["run"].replace("build-windows", "build-linux")})
            for st in _jobs(d, RELEASE)["build-windows"]["steps"]
            if "run" in st
        ],
    ),
    Mutation(
        "publish not waiting for a build job",
        lambda d: _jobs(d, RELEASE)[PUBLISH_JOB]["needs"].remove("build-macos"),
    ),
    Mutation(
        "a release job no platform builds in",
        lambda d: _jobs(d, RELEASE).update(
            {"build-extra": copy.deepcopy(_jobs(d, RELEASE)["build-linux"])}
        ),
    ),
    Mutation(
        "a release step overriding the registry waiter's bound",
        lambda d: _jobs(d, RELEASE)["build-windows"]["steps"][-1].update(
            {"env": {"SKILLTEST_REGISTRY_ATTEMPTS": "1"}}
        ),
    ),
    Mutation(
        "a harness lane with no live project",
        lambda d: [
            s.update({"run": "just test-harness no-such-harness"})
            for s in _jobs(d, "e2e-codex.yml")["live"]["steps"]
            if "test-harness" in s.get("run", "")
        ],
    ),
)


def blind_spots(
    raw: dict[str, object],
    provisioned: set[str],
    recipes: frozenset[str],
    required: tuple[str, ...],
    platforms: dict[str, JobId],
) -> list[str]:
    """The mutations the contract fails to reject."""
    blind = []
    for mutation in MUTATIONS:
        broken = copy.deepcopy(raw)
        mutation.apply(broken)
        try:
            caught = bool(
                violations(parse_all(broken), provisioned, recipes, required, platforms)
            )
        except WorkflowError:
            caught = True  # refusing to model the broken workflows also rejects them
        if not caught:
            blind.append(mutation.label)
    return blind


# llmlint: ignore-block[tool_output_is_signal] `--report` is the opt-in routing table a person asks for when reviewing or changing the routing; the gate's own path (no flag) prints one line.
def report(wfs: dict[WorkflowFile, Workflow]) -> None:
    events = [
        pull_request("synchronize"),
        pull_request("synchronize", fork=True),
        pull_request("synchronize", changed=DOCS_CHANGE),
        push_main("feat: something (#99)"),
        push_main("chore(release): 0.13.0"),
        push_tag("v0.13.0"),
        release_published("v0.13.0"),
    ]
    for event in events:
        print(f"== {event.label}")
        for wf, rs in simulate(wfs, event).items():
            for r in rs.values():
                called = "".join(
                    f" -> {s.workflow}:{s.job} {s.result}" for s in r.called.values()
                )
                cmd = ", ".join(c for c in _commands(r) if c.startswith("just "))
                print(f"  {wf + ':' + r.job:<34} {r.result:<8} {cmd}{called}")


# llmlint: ignore-end[tool_output_is_signal]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="check-workflow-routing", description=__doc__.splitlines()[0]
    )
    parser.add_argument(
        "--report",
        action="store_true",
        help="also print the routing table for each event",
    )
    parser.add_argument(
        "--workflows",
        type=Path,
        default=WORKFLOWS,
        help="workflow directory (default: the repo's)",
    )
    parser.add_argument(
        "--toolchain",
        type=Path,
        default=TOOLCHAIN,
        help="rust-toolchain.toml (default: the repo's)",
    )
    parser.add_argument(
        "--platforms",
        type=Path,
        default=PLATFORMS,
        help="release-platforms.toml (default: the repo's)",
    )
    parser.add_argument(
        "--justfile", type=Path, default=JUSTFILE, help="justfile (default: the repo's)"
    )
    parser.add_argument(
        "--governance",
        type=Path,
        default=GOVERNANCE,
        help="governance.json naming the required checks (default: the repo's)",
    )
    parser.add_argument(
        "--pins",
        type=Path,
        default=PINS,
        help="ci-tool-versions pinning the CI tools (default: the repo's)",
    )
    parser.add_argument(
        "--screencomp",
        type=Path,
        default=SCREENCOMP,
        help="screencomp.toml declaring the capture lanes (default: the repo's)",
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=MANIFEST,
        help="package.json declaring the package manager (default: the repo's)",
    )
    args = parser.parse_args(argv)
    try:
        raw = load_raw(args.workflows)
        wfs = parse_all(raw)
        provisioned = toolchain_targets(args.toolchain)
        if args.report:
            report(wfs)
        recipes = nx_recipes(args.justfile)
        required = required_checks(args.governance)
        platforms = release_platforms(args.platforms)
        problems = violations(wfs, provisioned, recipes, required, platforms)
        problems.extend(visual_docs_arch_drift(raw, args.screencomp))
        pinned, declared = bun_versions(args.pins, args.manifest)
        if pinned != declared:
            problems.append(
                f"{args.pins.name} pins bun {pinned} but {args.manifest.name} declares bun@{declared}; "
                "the composed workflows install the first and the live workflows the second, "
                "so set `packageManager` to the pinned version"
            )
        blind = (
            []
            if problems
            else blind_spots(raw, provisioned, recipes, required, platforms)
        )
    except (
        OSError,
        yaml.YAMLError,
        tomllib.TOMLDecodeError,
        json.JSONDecodeError,
        WorkflowError,
    ) as exc:
        print(
            f"check-workflow-routing: cannot model the workflows: {exc}; {FIX}",
            file=sys.stderr,
        )
        return 2
    if problems:
        print(
            f"check-workflow-routing: {len(problems)} routing violation(s):",
            file=sys.stderr,
        )
        for p in problems:
            print(f"  - {p}", file=sys.stderr)
        print(f"  {FIX}", file=sys.stderr)
        return 1
    if blind:
        print(
            f"check-workflow-routing: the contract no longer catches: {', '.join(blind)}; restore the assertion in "
            "violations() that guards it (or update MUTATIONS if the routing changed on purpose)",
            file=sys.stderr,
        )
        return 1
    print(
        f"check-workflow-routing: {len(wfs)} workflows route as .github/AGENTS.md states; "
        f"{len(MUTATIONS)} broken variants each rejected"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
