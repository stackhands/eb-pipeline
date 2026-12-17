"""Pytest fixtures shared across eb-pipeline integration tests."""

from __future__ import annotations

from pathlib import Path
from typing import Callable

import pytest

from helpers import SiteFixture


@pytest.fixture
def site_factory(tmp_path: Path) -> Callable[[str], SiteFixture]:
    """Return a factory creating isolated SiteFixture workspaces under tmp_path."""
    counter = 0

    def _make(extra: str = "") -> SiteFixture:
        nonlocal counter
        counter += 1
        root = tmp_path / f"site_{counter}"
        root.mkdir(parents=True, exist_ok=True)
        return SiteFixture.create(root, extra)

    return _make
