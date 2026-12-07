"""Ordered stub responses (`stub(responses=...)`) compile to the case schema's
sequence form and are refused at construction when malformed."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest

from skilltest_sdk import SkilltestUsageError, stub
from skilltest_sdk.mock import EXIT_CODE_MAX, EXIT_CODE_MIN, compile_decls

RESPONSES: list[str | dict[str, str | int]] = [
    "build-42: queued",
    {"output": "build-42: failed (retrying)", "exit_code": 1},
    "build-42: passed",
]


def test_responses_compile_to_the_yaml_sequence_form() -> None:
    (decl,) = compile_decls([stub("jobctl status", responses=RESPONSES)])
    assert decl["stub"] == [
        "build-42: queued",
        {"output": "build-42: failed (retrying)", "exit_code": 1},
        "build-42: passed",
    ]
    # An item without an exit code gets the default, like a single stub.
    (decl,) = compile_decls([stub("x", responses=[{"output": "a"}, "b"])])
    assert decl["stub"] == [{"output": "a", "exit_code": 0}, "b"]


@pytest.mark.parametrize(
    ("kwargs", "message"),
    [
        ({"responses": ["a"], "output": "b"}, "not both"),
        ({"responses": ["a"], "exit_code": 1}, "not both"),
        ({}, "needs `output`"),
        ({"responses": []}, "at least one response"),
        ({"responses": "ab"}, "needs a sequence"),
        ({"responses": ["a", ""]}, "response 1 must not be empty"),
        ({"responses": [{"output": "a", "exit_cod": 2}]}, "(?s)exit_cod.*Extra inputs"),
        ({"responses": [{"exit_code": 2}]}, "(?s)output.*Field required"),
        ({"responses": [{"output": "a", "exit_code": "2"}]}, "(?s)exit_code.*valid integer"),
        ({"responses": [{"output": "a", "exit_code": 2**31}]}, "outside the 32-bit range"),
        ({"responses": [{"output": "a", "exit_code": None}]}, "null exit code"),
        ({"responses": [3]}, "output string"),
    ],
)
# `Any`: these keyword combinations break stub()'s declared types on purpose, to
# reach the runtime checks an untyped caller would hit.
def test_malformed_stubs_are_refused_at_construction(kwargs: dict[str, Any], message: str) -> None:
    with pytest.raises(SkilltestUsageError, match=message):
        stub("jobctl status", **kwargs)


def test_single_output_stub_is_unchanged() -> None:
    (decl,) = compile_decls([stub("git push", output="ok")])
    assert decl["stub"] == {"output": "ok", "exit_code": 0}
    (decl,) = compile_decls([stub("git push", output="no", exit_code=2)])
    assert decl["stub"] == {"output": "no", "exit_code": 2}


def test_exit_code_bounds_match_the_case_schema(schemas: Path) -> None:
    # The SDK's range check restates the schema's integer format; fail here if
    # the Rust type (and so the generated schema) ever widens or narrows.
    schema = json.loads((schemas / "case.schema.json").read_text())
    exit_code = schema["definitions"]["StubOutput"]["properties"]["exit_code"]
    assert exit_code["format"] == "int32"
    assert (EXIT_CODE_MIN, EXIT_CODE_MAX) == (-(2**31), 2**31 - 1)
