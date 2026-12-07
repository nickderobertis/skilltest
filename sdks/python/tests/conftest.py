"""Shared setup for the fast tier: paths into the repo's shared fixtures and
the generated schemas. Nothing here needs the built CLI — the suites that drive
it live in `sdks/python-e2e`."""

from __future__ import annotations

from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]


@pytest.fixture
def fixtures() -> Path:
    return REPO_ROOT / "tests" / "fixtures"


@pytest.fixture
def schemas() -> Path:
    return REPO_ROOT / "schemas"
