"""The mock/spy builders validate and compile at construction, before any run:
unbound access is loud, and criteria must compile to the hook side."""

from __future__ import annotations

import pytest

from skilltest_sdk import (
    Matcher,
    SkilltestUsageError,
    ToolMock,
    anything,
    contains,
    deny,
    matching,
    spy,
    stub,
)
from skilltest_sdk.mock import compile_decls


def test_unbound_access_raises_never_reads_as_zero() -> None:
    lonely = spy(tool="bash")
    with pytest.raises(SkilltestUsageError, match="not bound"):
        _ = lonely.calls
    with pytest.raises(SkilltestUsageError, match="not bound"):
        lonely.assert_not_called()
    with pytest.raises(SkilltestUsageError, match="not bound"):
        lonely.where(command=contains("x"))


def test_spy_criteria_are_validated_at_construction() -> None:
    with pytest.raises(SkilltestUsageError, match="at least one criterion"):
        spy()
    with pytest.raises(SkilltestUsageError, match="match everything"):
        spy(contains="")
    with pytest.raises(SkilltestUsageError, match="non-empty"):
        contains("")


def test_mock_criteria_must_compile_to_the_hook_side() -> None:
    # A predicate cannot run inside the harness: loud at construction-compile,
    # never a silently narrower mock.
    predicate_mock = stub(tool="bash", where={"command": lambda v: "x" in v}, output="y")
    with pytest.raises(SkilltestUsageError, match="cannot be compiled"):
        compile_decls([predicate_mock])
    # anything() is spy-only for the same reason.
    exists_mock = deny(tool="bash", where={"command": anything()}, message="no")
    with pytest.raises(SkilltestUsageError, match="cannot be compiled"):
        compile_decls([exists_mock])
    # The shipped matchers and exact strings compile fine.
    ok = stub(
        tool="bash",
        where={"command": contains("git"), "flag": matching(r"^-"), "mode": "fast"},
        output="y",
    )
    (decl,) = compile_decls([ok])
    assert decl["match"]["input"] == {
        "command": {"contains": "git"},
        "flag": {"pattern": "^-"},
        "mode": "fast",
    }
    assert decl["stub"] == {"output": "y", "exit_code": 0}


def test_a_mock_built_from_an_unrecognised_action_is_refused_at_construction() -> None:
    # The mapping form is a declaration's single action key; anything else
    # would otherwise reach the CLI as a declaration it refuses mid-run.
    with pytest.raises(SkilltestUsageError, match="exactly one of `stub`, `deny` or `rewrite`"):
        ToolMock({"block": "no"}, tool="bash")
    with pytest.raises(SkilltestUsageError, match="exactly one of"):
        ToolMock({"deny": "no", "stub": "also"}, tool="bash")
    with pytest.raises(SkilltestUsageError, match="action is not valid"):
        ToolMock({"stub": {"output": "ok", "exit_code": "2"}}, tool="bash")


def test_a_stub_mapping_with_an_exit_code_the_cli_refuses_is_refused_at_construction() -> None:
    # The generated model allows a null and any integer; the CLI takes an i32.
    with pytest.raises(SkilltestUsageError, match="a mock's stub has a null exit code"):
        ToolMock({"stub": {"output": "ok", "exit_code": None}}, tool="bash")
    with pytest.raises(SkilltestUsageError, match="exit code 2147483648, outside the 32-bit"):
        ToolMock({"stub": {"output": "ok", "exit_code": 2**31}}, tool="bash")
    with pytest.raises(SkilltestUsageError, match=r"stub\(\) has exit code 2147483648"):
        stub("git push", output="ok", exit_code=2**31)
    with pytest.raises(SkilltestUsageError, match="stub response 1 has a null exit code"):
        ToolMock({"stub": ["first", {"output": "ok", "exit_code": None}]}, tool="bash")
    with pytest.raises(SkilltestUsageError, match="stub response 0 has exit code -2147483649"):
        ToolMock({"stub": [{"output": "ok", "exit_code": -(2**31) - 1}]}, tool="bash")


def test_a_mock_built_from_an_action_mapping_compiles_as_the_builders_do() -> None:
    by_mapping = ToolMock({"deny": "not allowed"}, contains="git push")
    assert compile_decls([by_mapping]) == compile_decls([deny("git push", message="not allowed")])
    stubbed = ToolMock({"stub": {"output": "ok", "exit_code": 2}}, contains="git push")
    assert compile_decls([stubbed]) == compile_decls([stub("git push", output="ok", exit_code=2)])
    rewritten = ToolMock({"rewrite": {"file_path": None}}, tool="read")
    assert compile_decls([rewritten]) == [
        {"name": "__mock_0", "match": {"tool": "read"}, "rewrite": {"file_path": None}}
    ]


def test_a_matcher_keeps_its_compiled_mapping_and_refuses_an_unknown_predicate() -> None:
    assert contains("git").compiled == {"contains": "git"}
    assert anything().compiled is None
    custom = Matcher(lambda value: value == "fast", "exactly fast", {"equals": "fast"})
    (decl,) = compile_decls([stub(tool="bash", where={"mode": custom}, output="y")])
    assert decl["match"]["input"] == {"mode": {"equals": "fast"}}
    custom.compiled = {"contains": "fa"}
    assert custom.compiled == {"contains": "fa"}
    with pytest.raises(SkilltestUsageError, match="compiled predicate must set only"):
        Matcher(lambda _value: True, "typo", {"contain": "git"})


def test_editing_a_matchers_compiled_mapping_in_place_changes_what_it_lowers_to() -> None:
    custom = Matcher(lambda value: "fa" in value, "has fa", {"equals": "fast"})
    mock = stub(tool="bash", where={"mode": custom}, output="y")
    assert custom.compiled is not None
    del custom.compiled["equals"]
    custom.compiled["contains"] = "fa"
    (decl,) = compile_decls([mock])
    assert decl["match"]["input"] == {"mode": {"contains": "fa"}}
    custom.compiled["contain"] = "typo"
    with pytest.raises(SkilltestUsageError, match="compiled predicate must set only"):
        compile_decls([mock])
