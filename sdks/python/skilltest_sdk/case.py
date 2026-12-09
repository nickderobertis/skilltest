"""Define a full test case in Python — everything a `*.skilltest.yaml` file
carries — and hand it straight to [`run_skill`][skilltest_sdk.runner.run_skill].

```python
from skilltest_sdk import TestCase, run_skill, boolean, numeric, user

case = TestCase(
    skill="skills/greeter",
    input="Greet Dr. Smith, who has an appointment today.",
    evals=[
        boolean("the reply greets Dr. Smith by name"),
        numeric("how warm is the tone", min=0, max=10, threshold=7),
    ],
)

report = run_skill(case)
assert report.passed
```

A `TestCase` is the code twin of the YAML schema (`docs/schema.md`): `skill`
resolves relative to the working directory, `input` is the first user message,
`user` turns the case multi-turn, `mocks` are the same
[`spy`][skilltest_sdk.mock.spy] / [`stub`][skilltest_sdk.mock.stub] /
[`deny`][skilltest_sdk.mock.deny] / [`rewrite`][skilltest_sdk.mock.rewrite]
objects you would pass to ``run_skill(mocks=...)`` (bound for assertions after
the run, and referenceable from a `called`/`not_called` eval — pass the object
itself, or its ``name=``), and `evals` decide pass/fail.

```python
push = stub(pattern=r"git push\\b", output="Everything up-to-date")
case = TestCase(
    skill="skills/deployer",
    input="Deploy the app",
    mocks=[push],
    evals=[called(push, times=1)],  # the object, no string name to keep in sync
)
```

The builders construct models **generated from the CLI's own input schema**
(`schemas/case.schema.json` → ``_case.py``, via ``just gen-contract``), so the
payload shape cannot drift from the Rust parse: a renamed or removed field is a
type error here, not a silently-ignored key at runtime. The CLI then validates
the compiled case semantically, so a malformed one is a loud
[`SkilltestUsageError`][skilltest_sdk.errors.SkilltestUsageError], never a
vacuous pass.

Writing cases in code is the recommended approach — it keeps the case, its
mocks, and any deterministic transcript checks in one typed place. YAML files
remain fully supported (`run_skill("cases/greet.yaml")`) and are what the
plugins auto-discover; see the package README.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, Any, Literal, NamedTuple

from ._case import (
    BooleanEval,
    CalledEval,
    FieldPredicateSpec,
    InvokedEval,
    MockDecl,
    NotCalledEval,
    NumericEval,
    SimulatedUser,
)
from ._case import (
    TestCase as _CaseModel,
)
from .errors import SkilltestUsageError
from .mock import Criterion, Matcher, ToolMock, ToolSpy

if TYPE_CHECKING:
    from collections.abc import Sequence

__all__ = [
    "Eval",
    "MockRefEval",
    "SimulatedUser",
    "TestCase",
    "boolean",
    "called",
    "invoked",
    "not_called",
    "numeric",
    "user",
]

#: One eval, as accepted by a [`TestCase`][skilltest_sdk.case.TestCase] —
#: build with [`boolean`][skilltest_sdk.case.boolean] /
#: [`numeric`][skilltest_sdk.case.numeric] / [`called`][skilltest_sdk.case.called]
#: / [`not_called`][skilltest_sdk.case.not_called] /
#: [`invoked`][skilltest_sdk.case.invoked]. The union arms are models
#: generated from the input contract, plus [`MockRefEval`][skilltest_sdk.case.MockRefEval]
#: (a `called`/`not_called` holding the spy/mock object itself, resolved at
#: compile time).
type Eval = BooleanEval | NumericEval | CalledEval | NotCalledEval | InvokedEval | MockRefEval


def boolean(criterion: str, *, expected: bool = True, name: str | None = None) -> BooleanEval:
    """Assert a plain-English ``criterion`` holds (or, with ``expected=False``,
    that it does not). Scored by the judge against the transcript."""
    return BooleanEval(type="boolean", criterion=criterion, expected=expected, name=name)


#: The comparator sugar accepted by [`numeric`][skilltest_sdk.case.numeric]:
#: the symbol or its canonical wire name.
_COMPARATORS: dict[str, Literal["gte", "gt", "lte", "lt"]] = {
    ">=": "gte",
    ">": "gt",
    "<=": "lte",
    "<": "lt",
    "gte": "gte",
    "gt": "gt",
    "lte": "lte",
    "lt": "lt",
}


def numeric(
    criterion: str,
    *,
    min: float,
    max: float,
    threshold: float,
    comparator: str = ">=",
    name: str | None = None,
) -> NumericEval:
    """Score ``criterion`` on the ``[min, max]`` scale and pass when the score
    satisfies ``comparator`` (``>=`` ``>`` ``<=`` ``<``) against ``threshold``."""
    canonical = _COMPARATORS.get(comparator)
    if canonical is None:
        raise SkilltestUsageError(
            f"unknown comparator {comparator!r}; use one of >= > <= < (or gte/gt/lte/lt)"
        )
    return NumericEval(
        type="numeric",
        criterion=criterion,
        min=min,
        max=max,
        threshold=threshold,
        comparator=canonical,
        name=name,
    )


def _compile_where(
    where: dict[str, Criterion] | None,
) -> dict[str, str | FieldPredicateSpec] | None:
    """Lower ``where`` criteria to the generated predicate models: exact
    strings pass through; [`contains`][skilltest_sdk.mock.contains] /
    [`matching`][skilltest_sdk.mock.matching] lower to their hook-side form.
    Arbitrary predicates cannot run hook-side — loud error."""
    if not where:
        return None
    compiled: dict[str, str | FieldPredicateSpec] = {}
    for key, criterion in where.items():
        match criterion:
            case str():
                compiled[key] = criterion
            case Matcher(predicate=FieldPredicateSpec() as predicate):
                compiled[key] = predicate
            case _:
                raise SkilltestUsageError(
                    f"eval `where` field `{key}` must be an exact string, contains(), or "
                    "matching() — arbitrary predicates cannot run hook-side"
                )
    return compiled


@dataclass(frozen=True)
class MockRefEval:
    """A `called`/`not_called` eval holding the referenced
    [`ToolSpy`][skilltest_sdk.mock.ToolSpy]/[`ToolMock`][skilltest_sdk.mock.ToolMock]
    *object* instead of a string name. Built by passing the object to
    [`called`][skilltest_sdk.case.called]/[`not_called`][skilltest_sdk.case.not_called];
    resolved to the object's compiled declaration name by
    [`TestCase`][skilltest_sdk.case.TestCase] — the object must be in that
    case's ``mocks``."""

    type: Literal["called", "not_called"]
    mock: ToolSpy
    times: int | None
    where: dict[str, str | FieldPredicateSpec] | None
    name: str | None

    def _resolve(self, names: dict[int, str]) -> CalledEval | NotCalledEval:
        """(Internal) The generated eval model, with the object reference
        swapped for its compiled declaration name."""
        resolved = names.get(id(self.mock))
        if resolved is None:
            raise SkilltestUsageError(
                f"a {self.type} eval references a spy/mock object that is not in this "
                "case's `mocks` — pass the same object in TestCase(mocks=[...])"
            )
        if self.type == "called":
            return CalledEval(
                type="called", mock=resolved, times=self.times, where=self.where, name=self.name
            )
        return NotCalledEval(type="not_called", mock=resolved, where=self.where, name=self.name)


def called(
    mock: str | ToolSpy,
    *,
    times: int | None = None,
    where: dict[str, Criterion] | None = None,
    name: str | None = None,
) -> CalledEval | MockRefEval:
    """Deterministic (no judge): assert the ``mock``/spy observed at least
    one matching call, or exactly ``times``. Pass the
    [`spy`][skilltest_sdk.mock.spy]/[`stub`][skilltest_sdk.mock.stub]/… object
    from the case's ``mocks`` directly, or reference it by the ``name=`` you
    gave it. ``where`` narrows by input field (exact string or
    [`contains`][skilltest_sdk.mock.contains]/
    [`matching`][skilltest_sdk.mock.matching])."""
    if isinstance(mock, ToolSpy):
        return MockRefEval(
            type="called", mock=mock, times=times, where=_compile_where(where), name=name
        )
    return CalledEval(type="called", mock=mock, times=times, where=_compile_where(where), name=name)


def not_called(
    mock: str | ToolSpy,
    *,
    where: dict[str, Criterion] | None = None,
    name: str | None = None,
) -> NotCalledEval | MockRefEval:
    """Deterministic: assert the ``mock``/spy (the object from the case's
    ``mocks``, or its ``name=``) observed **no** matching call (optionally
    narrowed by ``where``)."""
    if isinstance(mock, ToolSpy):
        return MockRefEval(
            type="not_called", mock=mock, times=None, where=_compile_where(where), name=name
        )
    return NotCalledEval(type="not_called", mock=mock, where=_compile_where(where), name=name)


def invoked(*, name: str | None = None) -> InvokedEval:
    """Deterministic: assert the agent invoked the skill under test on its own.

    Only valid on a selection case — a [`TestCase`][skilltest_sdk.case.TestCase]
    with a ``workspace`` — where the agent is not handed the skill and must
    find it. Passes when the skill's ``SKILL.md`` ``name`` is among the skills
    the run reported invoking; no judge is called."""
    return InvokedEval(type="invoked", name=name)


def user(
    persona: str, *, done_when: str | None = None, max_turns: int | None = None
) -> SimulatedUser:
    """A simulated user for a multi-turn case: after each assistant turn the
    judge plays ``persona`` until ``done_when`` holds, the skill reports done,
    or ``max_turns`` is reached."""
    return SimulatedUser(persona=persona, done_when=done_when, max_turns=max_turns)


@dataclass
class TestCase:
    """A full test case defined in code — the twin of a `*.skilltest.yaml` file.

    Pass one to [`run_skill`][skilltest_sdk.runner.run_skill] /
    [`stream_skill`][skilltest_sdk.stream.stream_skill] in place of a path.
    """

    # Its name starts with `Test`, but this is not a pytest test class — tell
    # pytest not to try to collect it (avoids a PytestCollectionWarning wherever
    # a user imports it into a test module). Unannotated, so `@dataclass` ignores
    # it as a field.
    __test__ = False

    #: Skill directory under test (a dir containing SKILL.md), resolved relative
    #: to the working directory.
    skill: str | Path
    #: The initial data/prompt handed to the skill as the first user message.
    input: str
    #: The evals that decide pass/fail (must be non-empty).
    evals: Sequence[Eval]
    #: Optional report label (defaults to ``case`` when omitted).
    name: str | None = None
    #: The folder holding the AGENTS.md and installed skills the agent runs
    #: with, resolved relative to the working directory. Setting it makes this
    #: a **selection case**: the agent runs in a temporary copy of the folder,
    #: is not handed the skill's instructions, and
    #: [`invoked`][skilltest_sdk.case.invoked] asks whether it picked ``skill``
    #: on its own.
    workspace: str | Path | None = None
    #: Run the agent in the ``workspace`` folder itself instead of a temporary
    #: copy: nothing is copied and nothing is removed after the run. For a
    #: caller that prepares a disposable folder per run and disposes of it
    #: afterwards; repeated runs of one case share the folder. Requires
    #: ``workspace``.
    workspace_in_place: bool = False
    #: Present => multi-turn (see [`user`][skilltest_sdk.case.user]).
    user: SimulatedUser | None = None
    #: Mock/spy objects for this case — the same builders ``run_skill(mocks=)``
    #: takes. Bound for assertions after the run; referenceable from a
    #: `called`/`not_called` eval (pass the object itself, or give it a
    #: ``name=`` and reference that).
    mocks: Sequence[ToolSpy] = field(default_factory=tuple)
    #: Force the observation channel even without mocks (implied when ``mocks``
    #: is non-empty), so the report carries ``mock_calls``.
    spy: bool = False

    # `Any` values: this is the case's JSON object, as `json.dump` takes it.
    def _compile(self) -> dict[str, Any]:
        """The JSON the CLI ingests via ``--case-json``, built through the
        generated [`_case.TestCase`] model so the payload shape is pinned to
        the input contract. Assigns names to the case's mocks (so binding and
        `called`/`not_called` references resolve — including evals holding the
        mock/spy *object*) and turns the spy channel on when any mock/spy is
        present."""
        referenced = {id(e.mock) for e in self.evals if isinstance(e, MockRefEval)}
        compiled = _compile_case_mocks(self.mocks, referenced)
        model = _CaseModel(
            name=self.name,
            skill=str(self.skill),
            input=self.input,
            workspace=None if self.workspace is None else str(self.workspace),
            workspace_in_place=True if self.workspace_in_place else None,
            user=self.user,
            mocks=compiled.decls or None,
            spy=True if (self.spy or self.mocks) else None,
            evals=[
                e._resolve(compiled.names) if isinstance(e, MockRefEval) else e for e in self.evals
            ],
        )
        # exclude_none mirrors the Rust types' skip-absent serialization, so
        # the emitted JSON is the canonical minimal form the kitchen-sink
        # golden pins.
        return model.model_dump(exclude_none=True)


class _CompiledMocks(NamedTuple):
    """A case's ``mocks`` as the CLI takes them."""

    #: The declarations of the case's `mocks:` block.
    decls: list[MockDecl]
    #: `id()` of each declared mock/spy object → the name it was declared
    #: under, which an eval holding that object resolves through.
    names: dict[int, str]


def _compile_case_mocks(mocks: Sequence[ToolSpy], referenced: set[int]) -> _CompiledMocks:
    """Compile a case's ``mocks``: every intercepting mock (stub/deny/rewrite)
    becomes an action declaration; a **named** spy — or an unnamed one whose
    id is in ``referenced`` (held by a `called`/`not_called` eval) — becomes a
    no-action declaration. Other unnamed spies contribute nothing here — they
    filter locally after the run — but still turn the channel on via the
    case's ``spy`` flag."""
    compiled = _CompiledMocks(decls=[], names={})
    for index, mock in enumerate(mocks):
        match mock:
            case ToolMock(_user_name=user_name):
                assigned = user_name or f"__case_mock_{index}"
                decl = mock._decl(assigned)
            case ToolSpy(_user_name=str() as assigned):
                decl = mock._case_decl(assigned)
            case ToolSpy() if id(mock) in referenced:
                assigned = f"__case_mock_{index}"
                decl = mock._case_decl(assigned)
            case _:
                continue
        compiled.decls.append(decl)
        compiled.names[id(mock)] = assigned
    return compiled
