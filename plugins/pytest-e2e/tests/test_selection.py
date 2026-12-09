"""Selection cases through the pytest plugin: one fixture workspace, one
parametrized line per prompt.

A selection case has a ``workspace`` (a folder holding an AGENTS.md and the
skills it makes available) and asks, with ``invoked()``, whether the agent
reached for the skill under test on its own. The prompts a skill should
trigger on are a parametrize list, so each is its own pytest result.
"""

from __future__ import annotations

from pathlib import Path

import pytest
from skilltest_pytest import TestCase, describe_failures, invoked, run_skill

SELECTS_THE_SCHEDULER = [
    "Can you book Mr. Okafor in for a check-up next Tuesday morning?",
    "Mrs. Lindqvist needs to reschedule her 3pm to sometime Thursday.",
    "Is there an appointment free this week for a new patient?",
]


def scheduler_case(fixtures: Path, prompt: str) -> TestCase:
    workspace = fixtures / "selection" / "workspace"
    return TestCase(
        skill=workspace / ".claude" / "skills" / "scheduler",
        workspace=workspace,
        input=prompt,
        evals=[invoked()],
    )


@pytest.mark.parametrize("prompt", SELECTS_THE_SCHEDULER)
def test_prompt_selects_the_scheduler(fixtures: Path, prompt: str) -> None:
    report = run_skill(scheduler_case(fixtures, prompt))
    assert report.passed, describe_failures(report)
    detail = report.runs[0].evals[0].detail
    assert detail.kind == "invoked"
    assert (detail.skill, detail.invoked, detail.skills_invoked) == (
        "scheduler",
        True,
        ["scheduler"],
    )


def test_each_prompt_is_its_own_pass_or_fail(pytester: pytest.Pytester, fixtures: Path) -> None:
    # A child pytest over the same parametrized shape, with one prompt that
    # makes the agent pick the other skill: three pass, that one fails, and its
    # failure says which skill was invoked instead.
    workspace = fixtures / "selection" / "workspace"
    pytester.makepyfile(
        test_selects=f"""
        import pytest
        from skilltest_pytest import TestCase, describe_failures, invoked, run_skill

        WORKSPACE = {str(workspace)!r}

        @pytest.mark.parametrize(
            "prompt",
            [
                "Can you book Mr. Okafor in for a check-up?",
                "Mrs. Lindqvist needs to reschedule her 3pm.",
                "Is there an appointment free this week?",
                "Please remind Mr. Okafor about tomorrow's visit.",
            ],
        )
        def test_prompt_selects_the_scheduler(prompt):
            report = run_skill(
                TestCase(
                    skill=WORKSPACE + "/.claude/skills/scheduler",
                    workspace=WORKSPACE,
                    input=prompt,
                    evals=[invoked()],
                )
            )
            assert report.passed, describe_failures(report)
        """
    )
    result = pytester.runpytest_subprocess("-v")
    result.assert_outcomes(passed=3, failed=1)
    result.stdout.fnmatch_lines(
        [
            "*test_prompt_selects_the_scheduler?Can you book*PASSED*",
            "*test_prompt_selects_the_scheduler?Please remind*FAILED*",
            "*`scheduler` not invoked; the agent invoked `reminders` instead*",
        ]
    )
