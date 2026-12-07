"""E2e tests for the pytest integration.

The happy path of auto-collection is also exercised by `collected/`
(`greet.skilltest.yaml` runs as part of this very suite); the `pytester` tests
here drive a *child* pytest end-to-end so the failure path — a collected case
whose eval fails — can be asserted on too.
"""

from __future__ import annotations

import asyncio
from pathlib import Path

import pytest
from skilltest_pytest import describe_failures, run_skill, stream_skill, tool_calls

SKILL_MD = """\
---
name: greeter
description: A local greeter skill used to exercise pytest auto-collection.
---
# Greeter

Greet the user by name.

<!-- fake-reply: Hello, Dr. Smith! Welcome to the clinic. -->
"""


def write_skill(root: Path) -> None:
    skill = root / "greeter"
    skill.mkdir()
    (skill / "SKILL.md").write_text(SKILL_MD)


def test_sdk_api_is_reexported_and_works(cases: Path) -> None:
    # One dependency is enough for a pytest suite: the SDK's code-level API is
    # available straight from skilltest_pytest.
    report = run_skill(cases / "greet_pass.yaml")
    assert report.passed, describe_failures(report)


def test_tool_events_and_streaming_reexported_and_work(cases: Path) -> None:
    # The tool-event and streaming surfaces are re-exported from the plugin too.
    report = run_skill(cases / "tool_events.yaml")
    assert [c.name for c in tool_calls(report.runs[0].transcript)] == ["edit_file", "bash"]

    async def go() -> list[str | None]:
        names: list[str | None] = []
        async for ev in stream_skill(cases / "tool_events.yaml"):
            names.append(ev.event.name)
        return names

    assert asyncio.run(go()) == ["edit_file", "bash"]


def test_collected_case_passes(pytester: pytest.Pytester) -> None:
    write_skill(pytester.path)
    pytester.makefile(
        ".skilltest.yaml",
        greet="""
        name: collected_greet
        skill: ./greeter
        input: "Greet Dr. Smith."
        evals:
          - type: boolean
            name: names-the-patient
            criterion: "the reply greets `Dr. Smith` by name"
        """,
    )
    result = pytester.runpytest_subprocess()
    result.assert_outcomes(passed=1)


def test_collected_case_failure_reports_judge_reason(pytester: pytest.Pytester) -> None:
    write_skill(pytester.path)
    pytester.makefile(
        ".skilltest.yaml",
        farewell="""
        name: collected_farewell
        skill: ./greeter
        input: "Greet Dr. Smith."
        evals:
          - type: boolean
            name: says-goodbye
            criterion: "the reply contains a `goodbye`"
        """,
    )
    result = pytester.runpytest_subprocess()
    result.assert_outcomes(failed=1)
    result.stdout.fnmatch_lines(["*skilltest case failed:*", "*says-goodbye*"])


def test_code_defined_case_is_reexported_and_runs(fixtures: Path) -> None:
    # The recommended form: build the whole case in code and hand it to
    # run_skill — the case API rides the same one-dependency re-export.
    from skilltest_pytest import TestCase, boolean, run_skill

    case = TestCase(
        skill=fixtures / "skills" / "greeter",
        input="Greet Dr. Smith, who has an appointment today.",
        evals=[boolean("the reply greets `Dr. Smith` by name")],
    )
    report = run_skill(case)
    assert report.passed, describe_failures(report)


def test_full_code_defined_case_surface_is_reexported(fixtures: Path) -> None:
    # Every case builder rides the one-dependency re-export: a multi-turn case
    # with judge evals, and a mocked case with a deterministic call eval —
    # streamed and buffered — defined entirely in code through the plugin.
    from skilltest_pytest import (
        TestCase,
        boolean,
        called,
        numeric,
        run_skill,
        stream_skill,
        stub,
        user,
    )

    multi = TestCase(
        skill=fixtures / "skills" / "greeter",
        input="I'd like to confirm my appointment, please.",
        user=user(
            "You are a terse patient.\nsay: Yes, please go ahead.",
            done_when="the conversation has reached turns>=2",
            max_turns=4,
        ),
        evals=[
            boolean("the assistant confirmed the appointment (`confirmed`)"),
            numeric("mentions `confirmed`", min=0, max=10, threshold=5, comparator=">"),
        ],
    )
    report = run_skill(multi)
    assert report.passed, describe_failures(report)
    assert report.runs[0].turns == 2

    # The eval references the stub by object — no name to keep in sync — and
    # the reference resolves through the plugin's re-export and streaming path.
    push = stub(pattern=r"git push( --force)?\b", output="Everything up-to-date")
    mocked = TestCase(
        skill=fixtures / "skills" / "deployer",
        input="Deploy the app",
        mocks=[push],
        evals=[called(push, times=1)],
    )
    stream = stream_skill(mocked)

    async def drain() -> None:
        async for _ in stream:
            pass

    asyncio.run(drain())
    assert stream.report is not None and stream.report.passed
    push.assert_called_once()


def test_reexported_stub_takes_ordered_responses(fixtures: Path) -> None:
    # `responses=` rides the plugin's re-export: successive intercepted calls
    # get successive responses, the last repeating, across a two-turn run.
    from skilltest_pytest import TestCase, called, run_skill, stub, user

    status = stub(
        "jobctl status",
        responses=["queued", {"output": "failed", "exit_code": 1}, "passed"],
    )
    case = TestCase(
        skill=fixtures / "skills" / "poller",
        input="Watch build-42 until it settles.",
        user=user("You are an operator.\nsay: Check again, please.", max_turns=2),
        mocks=[status],
        evals=[called(status, times=4)],
    )
    report = run_skill(case)
    assert report.passed, describe_failures(report)
    outputs = [
        (event.output or "").strip()
        for message in report.runs[0].transcript.messages
        for event in message.events or []
    ]
    assert outputs == ["queued", "failed", "passed", "passed"]


def test_provider_error_subclass_is_reexported_and_raised(
    cases: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # The kind-specific error surface rides the one-dependency re-export, and a
    # provider failure through the plugin's run_skill raises it — so a plugin
    # user can `except SkilltestTimeoutError` without importing the SDK.
    from skilltest_pytest import SkilltestProviderError, SkilltestTimeoutError

    monkeypatch.delenv("SKILLTEST_PROVIDER", raising=False)
    # llmlint: ignore-block[e2e_not_mocked] A wire-format stub of `oneharness`, a separately
    # published CLI, not a reproduction of it: it tests the SDK's own handling of that output
    # through the real built CLI. The real binary is proven by crates/skilltest-oneharness-e2e
    # (`just test-oneharness`) and ci.yml's `live-*` jobs.
    oh = tmp_path / "oneharness"
    oh.write_text(
        "#!/bin/sh\ncat >/dev/null\n"
        'printf \'%s\' \'{"results":[{"status":"timeout","stderr":"deadline"}]}\'\n'
    )
    oh.chmod(0o755)
    # llmlint: ignore-end[e2e_not_mocked]
    cfg = tmp_path / "skilltest.yaml"
    cfg.write_text(
        f"provider:\n  kind: oneharness\n  bin: {oh}\n  judge_harness: claude-code\n"
        "  timeout_secs: 5\nplatforms: [claude-code]\nmodels: [sonnet]\n"
    )
    with pytest.raises(SkilltestTimeoutError) as exc:
        run_skill(cases / "greet_pass.yaml", config=cfg)
    assert isinstance(exc.value, SkilltestProviderError)
    assert exc.value.kind == "timeout"


def test_mock_api_is_reexported_and_binds(cases: Path) -> None:
    # The mock/spy API rides the one-dependency re-export; code-level mocks
    # intercept and bind through the plugin's SDK exactly as through the SDK.
    from skilltest_pytest import contains, matching, run_skill, spy, stub

    push = stub(pattern=r"git push( --force)?\b", output="Everything up-to-date")
    git = spy(tool="bash", pattern=r"\bgit\b")
    report = run_skill(cases / "deploy_plain.yaml", mocks=[push, git])
    assert report.passed
    push.assert_called_once()
    assert push.calls[0].command == "git push origin main"
    git.assert_called_with(command=contains("git status"))
    git.where(command=matching(r"\bsudo\b")).assert_not_called()
