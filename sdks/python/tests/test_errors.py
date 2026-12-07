"""The SDK's error hierarchy against the generated contract: every provider
failure kind the Rust enum can report maps to exactly one subclass."""

from __future__ import annotations

from typing import Any, get_args

from skilltest_sdk import ProviderErrorKind, SkilltestProviderError


def test_provider_error_subclasses_cover_every_kind() -> None:
    # Drift guard: every generated `ProviderErrorKind` (bar the `other`
    # catch-all, which maps to the base) has a registered subclass, and none is
    # extra — so a kind added to the Rust enum fails here until its subclass
    # exists.
    registered = set(SkilltestProviderError._registry)
    expected = set(get_args(ProviderErrorKind)) - {"other"}
    assert registered == expected
    # `other` and unclassified failures resolve to the base type.
    assert type(SkilltestProviderError.for_kind("x", kind="other")) is SkilltestProviderError
    assert type(SkilltestProviderError.for_kind("x")) is SkilltestProviderError


def _literal_strings(annotation: Any) -> set[str]:
    """Every string literal reachable in a typing annotation (recursing through
    ``Optional``/unions into the ``Literal`` members)."""
    found: set[str] = set()
    for arg in get_args(annotation):
        if isinstance(arg, str):
            found.add(arg)
        else:
            found |= _literal_strings(arg)
    return found


def test_provider_error_kind_matches_generated_contract() -> None:
    # Drift guard: the hand-written `ProviderErrorKind` literal must match the
    # generated `ReportError.kind` vocabulary (the contract gate regenerates the
    # latter from the Rust enum, but not this alias).
    from skilltest_sdk._error import ReportError

    generated = _literal_strings(ReportError.model_fields["kind"].annotation)
    assert generated == set(get_args(ProviderErrorKind))
