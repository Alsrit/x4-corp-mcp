"""Generate X4: Foundations station construction plan XML files from scratch."""

from __future__ import annotations

import math
import os
import re
import xml.etree.ElementTree as ET
from collections import Counter
from pathlib import Path
from typing import Any

from .station_layout import LayoutResult, layout_station, plan_to_xml

SAFE_ID_RE = re.compile(r"^[a-zA-Z0-9_\-]+$")


def find_constructionplan_dir() -> Path:
    """Locate the user's X4 constructionplan directory (Linux Steam per-SteamID)."""
    env = os.environ.get("X4_CONSTRUCTIONPLAN_DIR")
    if env:
        p = Path(env).expanduser()
        p.mkdir(parents=True, exist_ok=True)
        return p

    base = Path("~/.config/EgoSoft/X4").expanduser()
    if base.is_dir():
        for sub in sorted(base.iterdir()):
            if sub.is_dir() and sub.name.isdigit():
                cp_dir = sub / "constructionplan"
                cp_dir.mkdir(parents=True, exist_ok=True)
                return cp_dir

    fallback = base / "constructionplan"
    fallback.mkdir(parents=True, exist_ok=True)
    return fallback


def generate_station_plan_xml(
    plan_id: str,
    name: str,
    modules: list[dict[str, Any]],
    *,
    spacing: float = 450.0,
) -> tuple[str, Path]:
    """Write a plan and preserve the legacy (XML, path) return shape."""
    xml, path, _ = design_station_plan(plan_id, name, modules, spacing=spacing)
    return xml, path


def expected_modules(plan_id: str) -> dict[str, int] | None:
    """Optional independent check for locally generated/imported plans."""
    if not SAFE_ID_RE.fullmatch(plan_id):
        return None
    path = find_constructionplan_dir() / f"{plan_id}.xml"
    if path.is_file():
        plan = ET.parse(path).find(f"./plan[@id='{plan_id}']")
        if plan is not None:
            return dict(Counter(entry.attrib["macro"] for entry in plan.findall("entry")))
    return None


def design_station_plan(plan_id: str, name: str, modules: list[dict[str, Any]], *,
                        spacing: float = 450.0) -> tuple[str, Path, LayoutResult]:
    pid = plan_id.strip()
    if not SAFE_ID_RE.fullmatch(pid):
        raise ValueError("plan_id must match ^[a-zA-Z0-9_-]+$")
    if not math.isfinite(spacing) or spacing < 0:
        raise ValueError("spacing must be finite and nonnegative")
    # Scale the legacy centre spacing into clearance between hulls.
    layout = layout_station(modules, gap=max(1.0, spacing * 200 / 450))
    xml = plan_to_xml(pid, name.strip() or pid, layout.placed)
    path = find_constructionplan_dir() / f"{pid}.xml"
    path.write_text(xml, encoding="utf-8")
    return xml, path, layout
