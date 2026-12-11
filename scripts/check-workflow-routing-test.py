#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml==6.0.2"]
# ///
"""Test of scripts/check-workflow-routing.py, driven as a subprocess.

The checker's own mutations prove its routing assertions can fail; this proves
its command boundary: green on a copy of the committed workflows, exit 1 naming
the drift when a copy breaks the routing, reaches Nx before installing the
workspace, the toolchain falls behind a release platform, or a release job
drops one of its phases, and exit 2 on input it cannot model — a malformed workflow, a malformed
`if:` expression, unreadable TOML — or an unknown argument. Quiet on success,
one line.
"""

from __future__ import annotations

import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path
from typing import NamedTuple

ROOT = Path(__file__).resolve().parent.parent
CHECKER = ROOT / "scripts" / "check-workflow-routing.py"
FIX = "fix scripts/check-workflow-routing.py (or this test, if the contract changed on purpose)"


class Case(NamedTuple):
    label: str
    # (workflows dir, toolchain file): edits the scratch copies
    edit: Callable[[Path, Path], object]
    exit_code: int
    needle: str
    extra_args: tuple[str, ...] = ()


def _replace(path: Path, old: str, new: str) -> None:
    text = path.read_text()
    if old not in text:
        raise SystemExit(
            f"check-workflow-routing-test: {path.name} no longer contains {old!r}; update this test's edit"
        )
    path.write_text(text.replace(old, new, 1))


def _replace_in_job(path: Path, job: str, old: str, new: str) -> None:
    """Replace the first `old` after `job`'s key, so one job of several is edited."""
    text = path.read_text()
    start = text.find(f"\n  {job}:\n")
    following = re.search(r"\n  [\w-]+:\n", text[start + 1 :]) if start >= 0 else None
    end = start + 1 + following.start() if following else len(text)
    at = text.find(old, start, end) if start >= 0 else -1
    if at < 0:
        raise SystemExit(
            f"check-workflow-routing-test: {path.name} has no {old!r} under `{job}`; update this test's edit"
        )
    path.write_text(text[:at] + new + text[at + len(old) :])


def _unchanged(_wf: Path, _tc: Path) -> None:
    return None


def _unscheduled(wf: Path, _tc: Path) -> None:
    _replace(wf / "visual-docs.yml", "  schedule:\n", "  workflow_dispatch:\n")
    _replace(wf / "visual-docs.yml", '    - cron: "27 4 1 * *"\n', "")


VISUAL_DOCS = "visual-docs.yml"
GROUP = "      group: visual-docs-gallery\n"
DELETES = "pull_request (same-repo, closed, crates/skilltest-core/src/lib.rs): no gh-pages-maintenance step deletes #42's preview"


def _ungrouped(job: str) -> Case:
    return Case(
        f"visual-docs `{job}` outside the gallery's concurrency group",
        lambda wf, _tc: _replace_in_job(
            wf / VISUAL_DOCS, job, GROUP, "      group: elsewhere\n"
        ),
        1,
        f"visual-docs.yml:{job} writes the gallery outside the `visual-docs-gallery` concurrency group",
    )


CASES = (
    Case("the committed workflows", _unchanged, 0, "route as .github/AGENTS.md states"),
    Case(
        "an unknown argument",
        _unchanged,
        2,
        "unrecognized arguments: --bogus",
        ("--bogus",),
    ),
    Case(
        "a live suite triggered on pull_request",
        lambda wf, _tc: _replace(
            wf / "e2e-claude.yml",
            "  workflow_dispatch:\n",
            "  workflow_dispatch:\n  pull_request:\n",
        ),
        1,
        "live suite e2e-claude.yml is triggered",
    ),
    Case(
        "a second workflow on pull_request",
        lambda wf, _tc: _replace(
            wf / "rust-cache-warm.yml",
            "on:\n  push:\n",
            "on:\n  pull_request:\n  push:\n",
        ),
        1,
        "rust-cache-warm.yml: declares a pull_request trigger; only ci.yml runs on a pull request",
    ),
    Case(
        "a live suite that no push to main runs",
        lambda wf, _tc: _replace(
            wf / "e2e-qwen.yml", "  push:\n    branches: [main]\n", ""
        ),
        1,
        "live suite e2e-qwen.yml does not run",
    ),
    Case(
        "a live suite running on the release commit",
        lambda wf, _tc: _replace(
            wf / "e2e-goose.yml",
            "!startsWith(github.event.head_commit.message, 'chore(release):')",
            "true",
        ),
        1,
        "chore(release): 0.13.0): e2e-goose.yml runs ['live']",
    ),
    Case(
        "a test job running on a push to main",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "  test-linux:\n    if: github.event_name == 'pull_request'\n",
            "  test-linux:\n",
        ),
        1,
        "ci.yml runs ['test-linux', 'budgets'], not only ['budgets']",
    ),
    Case(
        "a pull request selecting from no explicit base",
        lambda wf, _tc: _replace(
            wf / "ci.yml", "  NX_BASE: ${{ github.event.pull_request.base.sha }}\n", ""
        ),
        1,
        "ci.yml: `env.NX_BASE` is not",
    ),
    Case(
        "lint without the supply-chain audit",
        lambda wf, _tc: _replace(
            wf / "ci.yml", "run: just supply-chain\n", "run: echo skipped\n"
        ),
        1,
        "ci.yml `lint` does not run `just supply-chain`",
    ),
    Case(
        "a test job that runs no tests",
        lambda wf, _tc: _replace(
            wf / "ci.yml", "run: just ci-test\n", "run: echo skipped\n"
        ),
        1,
        "ci.yml `test-linux` does not run `just ci-test`",
    ),
    Case(
        "a required check the workflow does not report",
        lambda _wf, tc: (tc.parent / "governance.json").write_text(
            '{"required_checks": ["lint", "review"], "strict": false}'
        ),
        1,
        "required check `review` is not reported",
        ("--governance", "{tmp}/governance.json"),
    ),
    Case(
        "a governance file naming no required check",
        lambda _wf, tc: (tc.parent / "governance.json").write_text(
            '{"required_checks": []}'
        ),
        2,
        "governance.json: needs a non-empty `required_checks` list",
        ("--governance", "{tmp}/governance.json"),
    ),
    Case(
        "a governance file that is not JSON",
        lambda _wf, tc: (tc.parent / "governance.json").write_text("{"),
        2,
        "cannot model the workflows",
        ("--governance", "{tmp}/governance.json"),
    ),
    Case(
        "a visual-docs lane the capture does not write",
        lambda _wf, tc: (tc.parent / "screencomp.toml").write_text(
            '[capture]\narches = ["arm64"]\n'
        ),
        1,
        "ci.yml:lint compares the visual docs for arch 'x64', which screencomp.toml does not capture (arm64)",
        ("--screencomp", "{tmp}/screencomp.toml"),
    ),
    Case(
        "a screencomp config with no capture lanes",
        lambda _wf, tc: (tc.parent / "screencomp.toml").write_text("[comment]\n"),
        2,
        "screencomp.toml: needs a [capture] table with an `arches` list",
        ("--screencomp", "{tmp}/screencomp.toml"),
    ),
    Case(
        "a package manager that left the CI pin behind",
        lambda _wf, tc: (tc.parent / "package.json").write_text(
            '{"packageManager": "bun@0.0.1"}'
        ),
        1,
        "package.json declares bun@0.0.1",
        ("--manifest", "{tmp}/package.json"),
    ),
    Case(
        "a manifest that declares no package manager",
        lambda _wf, tc: (tc.parent / "package.json").write_text("{}"),
        2,
        "package.json: needs a `packageManager` of the form bun@VERSION",
        ("--manifest", "{tmp}/package.json"),
    ),
    Case(
        "a pin file that pins no bun",
        lambda _wf, tc: (tc.parent / "pins").write_text(
            "just=1.0.0\nscreencomp=v0.4.8\n"
        ),
        2,
        "pins: needs exactly one `bun=VERSION` line",
        ("--pins", "{tmp}/pins"),
    ),
    Case(
        "a pin file that pins no screencomp",
        lambda _wf, tc: (tc.parent / "pins").write_text("bun=1.0.0\n"),
        2,
        "pins: needs exactly one `screencomp=VERSION` line",
        ("--pins", "{tmp}/pins"),
    ),
    Case(
        "a budgets file without the pull-request job budget",
        lambda _wf, tc: (tc.parent / "budgets.yaml").write_text("budgets: []\n"),
        2,
        "budgets.yaml: needs a `skilltest-ci-job-count` budget",
        ("--budgets", "{tmp}/budgets.yaml"),
    ),
    Case(
        "the main gallery off the push to main",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS, "on:\n  push:\n    branches: [main]\n", "on:\n"
        ),
        1,
        "push to main (feat: something (#99)): does not capture the screens and deploy the main gallery",
    ),
    Case(
        "preview deletion off the closed pull request",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS, "  pull_request:\n    types: [closed]\n", ""
        ),
        1,
        DELETES,
    ),
    Case(
        "history pruning off the schedule",
        _unscheduled,
        1,
        "schedule: no gh-pages-maintenance step prunes the gallery history (mode: prune)",
    ),
    Case(
        "preview publication off ci.yml's completion",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS, "    workflows: [ci]\n", "    workflows: [other]\n"
        ),
        1,
        "workflow_run (ci completed on pull_request, same-repo): no job downloads that run's preview and deploys it",
    ),
    Case(
        "the main gallery published without a capture",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS,
            "        run: just screenshots\n",
            "        run: echo skipped\n",
        ),
        1,
        "schedule: does not capture the screens and deploy the main gallery",
    ),
    Case(
        "the main gallery published to another branch",
        lambda wf, _tc: _replace_in_job(
            wf / VISUAL_DOCS,
            "publish",
            "        with:\n          github-token",
            "        with:\n          publish-branch: gallery-main\n          github-token",
        ),
        1,
        "the gallery writers push to different galleries: nickderobertis/skilltest@gallery-main by visual-docs.yml:publish;",
    ),
    Case(
        "lint handing its preview off under a name the publisher never downloads",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "pages-artifact: screencomp-gallery-x64",
            "pages-artifact: preview-x64",
        ),
        1,
        "downloads 'screencomp-gallery-*', which does not match the preview ci.yml:lint hands off (preview-x64)",
    ),
    Case(
        "the main gallery handed off under a name its deploy never matches",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS,
            "pages-artifact: screencomp-gallery-x64",
            "pages-artifact: main-x64",
        ),
        1,
        "visual-docs.yml:publish deploys the artifacts matching 'screencomp-gallery-*', but only ['main-x64'] are handed off to it",
    ),
    Case(
        "a closed pull request's deletion naming another pull request",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS,
            "pr: ${{ github.event.pull_request.number }}",
            "pr: '1'",
        ),
        1,
        DELETES,
    ),
    Case(
        "a closed pull request's deletion in prune mode",
        lambda wf, _tc: _replace(wf / VISUAL_DOCS, "mode: cleanup", "mode: prune"),
        1,
        DELETES,
    ),
    Case(
        "the scheduled prune in cleanup mode",
        lambda wf, _tc: _replace(wf / VISUAL_DOCS, "mode: prune", "mode: cleanup"),
        1,
        "schedule: no gh-pages-maintenance step prunes the gallery history",
    ),
    *(
        _ungrouped(job)
        for job in (
            "publish",
            "publish-preview",
            "delete-preview",
            "sweep-previews",
            "prune-history",
        )
    ),
    Case(
        "a gallery writer cancelled in flight",
        lambda wf, _tc: _replace_in_job(
            wf / VISUAL_DOCS,
            "prune-history",
            "cancel-in-progress: false",
            "cancel-in-progress: true",
        ),
        1,
        "visual-docs.yml:prune-history writes the gallery under cancel-in-progress",
    ),
    Case(
        "lint deploying its preview itself",
        lambda wf, _tc: _replace(
            wf / "ci.yml", "          pages-artifact: screencomp-gallery-x64\n", ""
        ),
        1,
        "ci.yml:lint writes the gallery outside the `visual-docs-gallery` concurrency group",
    ),
    Case(
        "lint waiting on the gallery lock",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "  lint:\n    if: github.event_name == 'pull_request'\n",
            "  lint:\n    if: github.event_name == 'pull_request'\n    concurrency: visual-docs-gallery\n",
        ),
        1,
        "ci.yml:lint is in the concurrency group 'visual-docs-gallery'",
    ),
    Case(
        "the release commit publishing the main gallery",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS,
            "!startsWith(github.event.head_commit.message, 'chore(release):')",
            "true",
        ),
        1,
        "push to main (chore(release): 0.13.0): publishes the main gallery again",
    ),
    Case(
        "a push to main no longer sweeping missed deletions",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS,
            "(github.event_name == 'push' || github.event_name == 'schedule')",
            "github.event_name == 'schedule'",
        ),
        1,
        "push to main (feat: something (#99)): does not sweep closed pull requests' previews",
    ),
    Case(
        "a screencomp action off the pinned version",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS,
            "screencomp/gh-pages-maintenance@v0.4.8",
            "screencomp/gh-pages-maintenance@v0.4.7",
        ),
        1,
        "uses nickderobertis/screencomp/gh-pages-maintenance@v0.4.7, not the pinned screencomp v0.4.8",
    ),
    Case(
        "the sweep's screencomp checkout off the pinned version",
        lambda wf, _tc: _replace(
            wf / VISUAL_DOCS, "          ref: v0.4.8\n", "          ref: main\n"
        ),
        1,
        "visual-docs.yml:sweep-previews checks out nickderobertis/screencomp at 'main', not the pinned v0.4.8",
    ),
    Case(
        "a sixth job on every pull request",
        lambda wf, _tc: (wf / "ci.yml").write_text(
            (wf / "ci.yml").read_text()
            + "\n  extra:\n    if: github.event_name == 'pull_request'\n    runs-on: ubuntu-latest\n    steps: []\n"
        ),
        1,
        "starts 6 jobs, over the 5 budgets.yaml allows a pull request",
    ),
    Case(
        "the toolchain missing a release target",
        lambda _wf, tc: _replace(tc, '  "aarch64-apple-darwin",\n', ""),
        1,
        "aarch64-apple-darwin is built by",
    ),
    Case(
        "a workflow whose jobs are a list",
        lambda wf, _tc: (wf / "scratch.yml").write_text(
            "on: pull_request\njobs: [a, b]\n"
        ),
        2,
        "scratch.yml: jobs must be a mapping",
    ),
    Case(
        "the title check on the trigger GitHub refuses",
        lambda wf, _tc: _replace(
            wf / "ci.yml", "  pull_request:\n", "  pull_request_target:\n"
        ),
        2,
        "ci.yml: on.pull_request_target never starts on this public repository",
    ),
    Case(
        "an if: with an unclosed parenthesis",
        lambda wf, _tc: _replace(
            wf / "ci.yml", "if: github.event_name ==", "if: (github.event_name =="
        ),
        2,
        "expected ')'",
    ),
    Case(
        "an if: with arguments missing their comma",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "if: github.event_name ==",
            "if: startsWith('a' 'b') ||",
        ),
        2,
        "expected ')'",
    ),
    Case(
        "an if: calling an unsupported function",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "if: github.event_name ==",
            "if: contains(github.ref) ||",
        ),
        2,
        "unsupported function contains()",
    ),
    Case(
        "an unreadable toolchain",
        lambda _wf, tc: tc.write_text("[toolchain\n"),
        2,
        "cannot model the workflows",
    ),
    Case(
        "a trigger filter the model does not simulate",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "    branches: [main]\n",
            "    branches: [main]\n    paths: [src/**]\n",
        ),
        2,
        "on.push.paths is not a filter this model simulates",
    ),
    Case(
        "a negated path filter the model does not simulate",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "  pull_request:\n",
            '  pull_request:\n    paths: ["!docs/**"]\n',
        ),
        2,
        "on.pull_request.paths: a negated (`!`) pattern is not simulated",
    ),
    Case(
        "a required context behind a path filter",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "  pull_request:\n",
            "  pull_request:\n    paths: [crates/**]\n",
        ),
        1,
        "docs-only): required check `lint` is not reported",
    ),
    Case(
        "a workflow env value that is not a scalar",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "  NX_HEAD: ${{ github.event.pull_request.head.sha }}\n",
            "  NX_HEAD: [a, b]\n",
        ),
        2,
        "ci.yml: env values must be scalars",
    ),
    Case(
        "a matrix the model does not expand",
        lambda wf, _tc: _replace(
            wf / "release.yml",
            "  build-linux:\n",
            "  build-linux:\n    strategy:\n      matrix:\n        rust: [a, b]\n        os: [ubuntu-latest]\n",
        ),
        2,
        "must be one axis or only `include` rows",
    ),
    Case(
        "a workflow with a null job",
        lambda wf, _tc: (wf / "scratch.yml").write_text(
            "on: pull_request\njobs:\n  review:\n"
        ),
        2,
        "scratch.yml: jobs.review is missing or null",
    ),
    Case(
        "a workflow without jobs",
        lambda wf, _tc: (wf / "scratch.yml").write_text("on: pull_request\n"),
        2,
        "scratch.yml: jobs is missing or null",
    ),
    Case(
        "a live suite reaching nx before installing the workspace",
        lambda wf, _tc: _replace(
            wf / "e2e-goose.yml",
            "        run: just bootstrap-node\n",
            "        run: echo skipped\n",
        ),
        1,
        "e2e-goose.yml:live runs `just test-harness`, which invokes nx, before installing bun",
    ),
    Case(
        "a justfile with no nx recipe",
        lambda _wf, tc: (tc.parent / "justfile").write_text("default:\n    @echo hi\n"),
        2,
        "no recipe invokes nx",
        ("--justfile", "{tmp}/justfile"),
    ),
    Case(
        "a harness lane with no live project",
        lambda wf, _tc: _replace(
            wf / "e2e-codex.yml",
            "just test-harness codex",
            "just test-harness no-such-harness",
        ),
        1,
        "live/harness/no-such-harness/project.json does not exist",
    ),
    Case(
        "a job that tolerates its own failure",
        lambda wf, _tc: _replace(
            wf / "ci.yml",
            "    runs-on: ubuntu-latest\n",
            "    runs-on: ubuntu-latest\n    continue-on-error: true\n",
        ),
        2,
        "jobs.lint.continue-on-error is not simulated",
    ),
    Case(
        "a matrix target that is not a string",
        lambda wf, _tc: _replace(
            wf / "release.yml",
            "  build-linux:\n",
            "  build-linux:\n    strategy:\n      matrix:\n        include: [{ target: 42 }]\n",
        ),
        2,
        "names a non-string matrix target 42",
    ),
    Case(
        "release-plz no longer running on a push to main",
        lambda wf, _tc: _replace(
            wf / "release-plz.yml",
            "  push:\n    branches: [main, 'cache-promote/**']\n",
            "  workflow_dispatch:\n",
        ),
        1,
        "push to main (feat: something (#99)): release-plz.yml does not run",
    ),
    Case(
        "release.yml started by the tag as well as the Release",
        lambda wf, _tc: _replace(
            wf / "release.yml",
            "on:\n  release:\n",
            "on:\n  push:\n    tags: ['v*']\n  release:\n",
        ),
        1,
        "push tag v0.13.0: release.yml runs on the tag",
    ),
    Case(
        "a release job that no longer verifies what it published",
        lambda wf, _tc: _replace(
            wf / "release.yml",
            'just release build-macos verify --tag "$TAG"',
            "echo skipped",
        ),
        1,
        'release.yml:build-macos does not run `just release build-macos <phase> --tag "$TAG"` for exactly build, publish, verify',
    ),
    Case(
        "publish not waiting for a build job",
        lambda wf, _tc: _replace(
            wf / "release.yml",
            "needs: [build-linux, build-linux-arm64, build-macos, build-windows]",
            "needs: [build-linux, build-linux-arm64, build-macos]",
        ),
        1,
        "release.yml:publish does not wait for `build-windows`",
    ),
    Case(
        "a platform built in a job release.yml lacks",
        lambda _wf, tc: (tc.parent / "platforms.toml").write_text(
            '[[platform]]\ntarget = "x86_64-unknown-linux-gnu"\njob = "build-bsd"\n'
        ),
        1,
        "release-platforms.toml builds x86_64-unknown-linux-gnu in `build-bsd`, which is not a release.yml job",
        ("--platforms", "{tmp}/platforms.toml"),
    ),
    Case(
        "a platform file with no platform",
        lambda _wf, tc: (tc.parent / "platforms.toml").write_text(""),
        2,
        "platforms.toml: needs at least one [[platform]] table",
        ("--platforms", "{tmp}/platforms.toml"),
    ),
    Case(
        "a platform that names no job",
        lambda _wf, tc: (tc.parent / "platforms.toml").write_text(
            '[[platform]]\ntarget = "x86_64-unknown-linux-gnu"\n'
        ),
        2,
        "platforms.toml: every [[platform]] needs a non-empty string `target` and `job`",
        ("--platforms", "{tmp}/platforms.toml"),
    ),
    Case(
        "a platform with an empty job",
        lambda _wf, tc: (tc.parent / "platforms.toml").write_text(
            '[[platform]]\ntarget = "x86_64-unknown-linux-gnu"\njob = ""\n'
        ),
        2,
        "platforms.toml: every [[platform]] needs a non-empty string `target` and `job`",
        ("--platforms", "{tmp}/platforms.toml"),
    ),
    Case(
        "a target two platforms declare",
        lambda _wf, tc: (tc.parent / "platforms.toml").write_text(
            '[[platform]]\ntarget = "x86_64-unknown-linux-gnu"\njob = "build-linux"\n'
            * 2
        ),
        2,
        "platforms.toml: `x86_64-unknown-linux-gnu` is declared by more than one [[platform]]",
        ("--platforms", "{tmp}/platforms.toml"),
    ),
    Case(
        "a called workflow without workflow_call",
        lambda wf, _tc: (wf / "scratch.yml").write_text(
            "on:\n  push:\n    branches: [main]\njobs:\n  call:\n    uses: ./.github/workflows/e2e-codex.yml\n"
        ),
        2,
        "scratch.yml: jobs.call calls e2e-codex.yml, which declares no workflow_call trigger",
    ),
)


def run(case: Case, tmp: Path) -> subprocess.CompletedProcess[str]:
    workflows, toolchain = tmp / "workflows", tmp / "rust-toolchain.toml"
    shutil.copytree(ROOT / ".github" / "workflows", workflows)
    shutil.copy(ROOT / "rust-toolchain.toml", toolchain)
    case.edit(workflows, toolchain)
    args = [
        sys.executable,
        str(CHECKER),
        "--workflows",
        str(workflows),
        "--toolchain",
        str(toolchain),
    ]
    extra = [a.replace("{tmp}", str(tmp)) for a in case.extra_args]
    return subprocess.run([*args, *extra], capture_output=True, text=True, check=False)


def main() -> None:
    for case in CASES:
        try:
            with tempfile.TemporaryDirectory() as tmp:
                out = run(case, Path(tmp))
        except OSError as exc:
            sys.exit(
                f"check-workflow-routing-test: cannot stage {case.label}: {exc}; check that $TMPDIR is writable"
            )
        if (
            out.returncode != case.exit_code
            or case.needle not in out.stdout + out.stderr
        ):
            sys.exit(
                f"check-workflow-routing-test: {case.label}: expected exit {case.exit_code} naming {case.needle!r}, "
                f"got exit {out.returncode}:\n{out.stdout}{out.stderr}\n{FIX}"
            )
    print(
        f"check-workflow-routing-test: {len(CASES)} cases (green, drift, unmodellable input) behave"
    )


if __name__ == "__main__":
    main()
