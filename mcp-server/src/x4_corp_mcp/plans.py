"""Generate X4: Foundations station construction plan XML files from scratch."""

from __future__ import annotations

import os
import re
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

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
    """Generate a valid X4 constructionplan XML file from a list of module specs.

    Each item in ``modules`` is a dict with:
      - ``macro`` (required): X4 module macro name (e.g. ``dockarea_arg_m_station_01_lowtech_macro``)
      - ``x``, ``y``, ``z`` (optional): explicit coordinates; if omitted, modules are placed
        on a clean 3D grid separated by ``spacing`` metres to avoid collisions.
      - ``yaw`` (optional): rotation in degrees.
    """
    pid = plan_id.strip()
    if not pid or not SAFE_ID_RE.match(pid):
        raise ValueError("plan_id must match ^[a-zA-Z0-9_-]+$")
    if not modules:
        raise ValueError("modules must be a non-empty list")

    root = ET.Element("plans")
    plan = ET.SubElement(root, "plan", {"id": pid, "name": name.strip() or pid})

    grid_cols = 4
    for idx, mod in enumerate(modules, 1):
        macro = str(mod.get("macro") or "").strip()
        if not macro:
            raise ValueError(f"module #{idx} is missing 'macro'")
        entry = ET.SubElement(plan, "entry", {"index": str(idx), "macro": macro})

        if "x" in mod or "y" in mod or "z" in mod:
            x = float(mod.get("x", 0.0))
            y = float(mod.get("y", 0.0))
            z = float(mod.get("z", 0.0))
        else:
            layer = (idx - 1) // (grid_cols * grid_cols)
            rem = (idx - 1) % (grid_cols * grid_cols)
            row = rem // grid_cols
            col = rem % grid_cols
            x = (col - 1.5) * spacing
            y = layer * spacing
            z = (row - 1.5) * spacing

        offset = ET.SubElement(entry, "offset")
        ET.SubElement(offset, "position", {"x": f"{x:.1f}", "y": f"{y:.1f}", "z": f"{z:.1f}"})
        if mod.get("yaw"):
            ET.SubElement(offset, "rotation", {"yaw": f"{float(mod['yaw']):.1f}"})

    ET.indent(root, space="  ")
    xml_text = '<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(root, encoding="unicode") + "\n"

    cp_dir = find_constructionplan_dir()
    out_path = cp_dir / f"{pid}.xml"
    out_path.write_text(xml_text, encoding="utf-8")
    return xml_text, out_path
