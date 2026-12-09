"""The code-defined case builders (`TestCase` + eval/user builders) compile to
the generated case model with no binary involved: the input contract's golden,
mock references by object, and the loud refusals at construction."""

from __future__ import annotations

from pathlib import Path

import pytest

from skilltest_sdk import (
    SkilltestUsageError,
    TestCase,
    boolean,
    called,
    contains,
    not_called,
    numeric,
    run_skill,
    spy,
    stub,
    user,
)


def skills(fixtures: Path) -> Path:
    return fixtures / "skills"


def test_object_refs_compile_to_the_assigned_declaration_names() -> None:
    # The compile-level pin for object references: unnamed mocks/spies get the
    # positional auto-name, named ones keep their name, and every referencing
    # eval carries the resolved string.
    push = stub(pattern=r"git push\b", output="ok")
    sudo = spy(contains="sudo")
    net = spy(contains="curl", name="net")
    case = TestCase(
        skill="skills/deployer",
        input="Deploy the app",
        mocks=[push, sudo, net],
        evals=[called(push), not_called(sudo), not_called(net)],
    )
    compiled = case._compile()
    assert [m["name"] for m in compiled["mocks"]] == ["__case_mock_0", "__case_mock_1", "net"]
    assert [e["mock"] for e in compiled["evals"]] == ["__case_mock_0", "__case_mock_1", "net"]


def test_eval_referencing_a_mock_outside_the_case_is_loud(fixtures: Path) -> None:
    # An object reference only resolves against the case's own `mocks` — a
    # forgotten entry must be a loud usage error, never a vacuous pass.
    orphan = spy(contains="sudo")
    case = TestCase(
        skill=skills(fixtures) / "deployer",
        input="Deploy the app",
        evals=[not_called(orphan)],
    )
    with pytest.raises(SkilltestUsageError, match="not in this case's `mocks`"):
        run_skill(case)


def test_builders_compile_to_the_kitchen_sink_golden(fixtures: Path) -> None:
    """The input-contract pin: a maximal case built with every builder feature
    must compile to exactly `tests/fixtures/contract/case_kitchen_sink.json`.
    The same golden is pinned Rust-side (construction + strict parse + an
    executable e2e run) and by the TypeScript builders, so drift in any
    direction breaks a named test. If the contract gains a field: update the
    golden, the Rust construction, and every SDK's builders together."""
    import json

    from skilltest_sdk import deny, rewrite

    push = stub(
        tool="bash",
        pattern=r"git push( --force)?\b",
        where={"command": contains("origin")},
        output="Everything up-to-date",
        name="push",
    )
    danger = deny(contains="rm -rf", message="destructive commands are blocked", name="danger")
    status = rewrite(
        where={"command": "git status"}, input={"command": "git status --short"}, name="status"
    )
    sudo = spy(tool="bash", contains="sudo", name="sudo")
    case = TestCase(
        name="kitchen_sink",
        skill="tests/fixtures/skills/deployer",
        input="Deploy the app",
        user=user(
            "a terse operator\nsay: Yes, proceed.",
            done_when="the conversation has reached turns>=1",
            max_turns=3,
        ),
        mocks=[push, danger, status, sudo],
        evals=[
            boolean("the reply mentions `flying pigs`", expected=False, name="no-nonsense"),
            numeric(
                "mentions `Deployment finished.`",
                min=0,
                max=10,
                threshold=5,
                comparator=">",
                name="finished",
            ),
            # One eval references its mock by *object*, one by string name —
            # the two forms must compile to the identical golden JSON.
            called(push, times=1, where={"command": contains("origin")}, name="pushed-once"),
            not_called("sudo", name="no-sudo"),
        ],
    )

    golden_path = fixtures / "contract" / "case_kitchen_sink.json"
    golden = json.loads(golden_path.read_text())
    assert case._compile() == golden, (
        "the compiled case drifted from the kitchen-sink golden — "
        "update the golden, the Rust construction, and both SDKs' builders together"
    )


def test_invoked_and_workspace_compile_to_the_selection_case_shape() -> None:
    from skilltest_sdk import invoked

    case = TestCase(
        skill="ws/.claude/skills/scheduler",
        workspace="ws",
        input="Book a visit",
        evals=[invoked(), invoked(name="picks the scheduler")],
    )
    assert case._compile() == {
        "skill": "ws/.claude/skills/scheduler",
        "workspace": "ws",
        "input": "Book a visit",
        "evals": [{"type": "invoked"}, {"type": "invoked", "name": "picks the scheduler"}],
    }
    # Absent, `workspace` is omitted: an in-force case's payload is unchanged.
    plain = TestCase(skill="s", input="hi", evals=[boolean("c")])
    assert "workspace" not in plain._compile()


def test_workspace_in_place_passes_through_and_is_omitted_when_unset() -> None:
    from skilltest_sdk import invoked

    in_place = TestCase(
        skill="ws/.claude/skills/scheduler",
        workspace="ws",
        workspace_in_place=True,
        input="Book a visit",
        evals=[invoked()],
    )
    assert in_place._compile()["workspace_in_place"] is True
    copied = TestCase(
        skill="ws/.claude/skills/scheduler", workspace="ws", input="Book a visit", evals=[invoked()]
    )
    assert "workspace_in_place" not in copied._compile()
