"""Selection cases through the Python SDK, driven through the built binary +
fake provider: a `TestCase` with a ``workspace`` and an ``invoked()`` eval
reports whether the agent picked the skill under test on its own."""

from __future__ import annotations

from pathlib import Path

import pytest
from skilltest_sdk import (
    SkilltestProviderError,
    SkilltestUsageError,
    TestCase,
    describe_failures,
    invoked,
    run_skill,
)


def scheduler_case(fixtures: Path, prompt: str, *, workspace: bool = True) -> TestCase:
    folder = fixtures / "selection" / "workspace"
    return TestCase(
        skill=folder / ".claude" / "skills" / "scheduler",
        workspace=folder if workspace else None,
        input=prompt,
        evals=[invoked()],
    )


def test_an_invoked_skill_passes(fixtures: Path) -> None:
    report = run_skill(scheduler_case(fixtures, "Please book a visit for Mr. Okafor."))
    assert report.passed, describe_failures(report)
    detail = report.runs[0].evals[0].detail
    assert detail.kind == "invoked"
    assert detail.skill == "scheduler"
    assert detail.invoked is True
    assert detail.skills_invoked == ["scheduler"]


def test_another_skill_fails_and_lists_what_was_invoked(fixtures: Path) -> None:
    report = run_skill(scheduler_case(fixtures, "Please remind Mr. Okafor about his visit."))
    assert not report.passed
    detail = report.runs[0].evals[0].detail
    assert detail.kind == "invoked"
    assert detail.invoked is False
    assert detail.skills_invoked == ["reminders"]
    assert describe_failures(report).endswith(
        "invoked: `scheduler` not invoked; the agent invoked `reminders` instead"
    )


def test_a_platform_reporting_no_invocations_raises_a_provider_error(fixtures: Path) -> None:
    with pytest.raises(SkilltestProviderError, match="did not report which skills"):
        run_skill(scheduler_case(fixtures, "This prompt is unreported by the platform."))


def test_invoked_without_a_workspace_is_a_usage_error(fixtures: Path) -> None:
    with pytest.raises(SkilltestUsageError, match="`invoked` eval but no `workspace`"):
        run_skill(scheduler_case(fixtures, "Please book a visit.", workspace=False))


def test_a_yaml_selection_case_runs_through_the_sdk(fixtures: Path) -> None:
    report = run_skill(fixtures / "selection" / "cases" / "books_visit.yaml")
    assert report.passed, describe_failures(report)
