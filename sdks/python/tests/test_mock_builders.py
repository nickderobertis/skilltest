"""The mock/spy builders validate and compile at construction, before any run:
unbound access is loud, and criteria must compile to the hook side."""

from __future__ import annotations

import pytest

from skilltest_sdk import (
    SkilltestUsageError,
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
