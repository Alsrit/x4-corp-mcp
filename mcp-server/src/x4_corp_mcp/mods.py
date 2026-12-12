"""Offline inspection of installed X4 extensions and the debug log.

Nothing here touches the running game.  It is deliberately tolerant: a broken
or partially downloaded extension must show up as an entry with an error, not
as a traceback that hides every other mod.
"""

from __future__ import annotations

import os
import re
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable

DEFAULT_GAME_PATHS = (
    "~/Games/SteamLibrary/steamapps/common/X4 Foundations",
    "~/.steam/steam/steamapps/common/X4 Foundations",
    "~/.local/share/Steam/steamapps/common/X4 Foundations",
)

DEFAULT_USER_PATHS = (
    "~/.config/EgoSoft/X4",
    "~/.config/EgoSoft/X4 Foundations",
    "~/.local/share/EgoSoft/X4",
    "~/.local/share/EgoSoft/X4 Foundations",
)

ERROR_MARKERS = ("[=ERROR=]", "[=Error=]", "[ERROR]")
WARNING_MARKERS = ("[=WARNING=]", "[=Warning=]", "[=WARN=]", "[WARN]")

EXTENSION_IN_LINE = re.compile(r"(?:extensions|extensions/)[/\\]([\w.\-]+)", re.IGNORECASE)
BRACKET_EXTENSION = re.compile(r"\[(?:extensions?)[/\\]([\w.\-]+)", re.IGNORECASE)


@dataclass(slots=True)
class Dependency:
    id: str
    optional: bool = False
    version: str | None = None

    def as_dict(self) -> dict[str, Any]:
        return {"id": self.id, "optional": self.optional, "version": self.version}


@dataclass(slots=True)
class Extension:
    id: str
    path: Path
    root: Path
    name: str | None = None
    description: str | None = None
    version: str | None = None
    author: str | None = None
    date: str | None = None
    save: str | None = None
    enabled: bool = True
    dependencies: list[Dependency] = field(default_factory=list)
    conflicts: list[str] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)

    def as_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "name": self.name,
            "description": self.description,
            "version": self.version,
            "author": self.author,
            "date": self.date,
            "save": self.save,
            "enabled": self.enabled,
            "root": str(self.root),
            "path": str(self.path),
            "dependencies": [d.as_dict() for d in self.dependencies],
            "conflicts": list(self.conflicts),
            "errors": list(self.errors),
        }


def _local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1].lower()


def _attr(node: ET.Element, name: str) -> str | None:
    if name in node.attrib:
        return node.attrib[name]
    lower = name.lower()
    for key, value in node.attrib.items():
        if _local(key) == lower:
            return value
    return None


def _bool_attr(value: str | None, default: bool = True) -> bool:
    if value is None:
        return default
    return value.strip().lower() not in {"0", "false", "no", "off"}


def parse_content_xml(path: str | os.PathLike[str]) -> Extension:
    """Parse one ``content.xml``. Malformed files return an Extension error."""
    content_path = Path(path)
    root_dir = content_path.parent
    ext = Extension(id=root_dir.name.lower(), path=content_path, root=root_dir)

    try:
        tree = ET.parse(content_path)
    except (ET.ParseError, OSError) as exc:
        ext.errors.append(f"content.xml parse failed: {exc}")
        return ext

    root = tree.getroot()
    if _local(root.tag) != "content":
        ext.errors.append(f"unexpected root element: {root.tag}")
        return ext

    ext.id = (_attr(root, "id") or ext.id).strip().lower()
    ext.version = _attr(root, "version")
    ext.author = _attr(root, "author")
    ext.date = _attr(root, "date")
    ext.save = _attr(root, "save")
    ext.enabled = _bool_attr(_attr(root, "enabled"), True)

    texts: dict[str, dict[str, str]] = {}
    for child in root:
        tag = _local(child.tag)
        if tag == "text":
            lang = (_attr(child, "language") or "0").strip()
            texts[lang] = {
                "name": _attr(child, "name") or "",
                "description": _attr(child, "description") or "",
            }
        elif tag == "dependency":
            dep_id = (_attr(child, "id") or "").strip().lower()
            if dep_id:
                ext.dependencies.append(
                    Dependency(
                        id=dep_id,
                        optional=_bool_attr(_attr(child, "optional"), False),
                        version=_attr(child, "version"),
                    )
                )
        elif tag in {"conflict", "incompatible"}:
            conflict_id = (_attr(child, "id") or "").strip().lower()
            if conflict_id:
                ext.conflicts.append(conflict_id)

    # Prefer English (44), then Russian (7), then any declared text.
    for lang in ("44", "7"):
        if lang in texts:
            ext.name = texts[lang]["name"] or ext.name
            ext.description = texts[lang]["description"] or ext.description
            break
    if not ext.name and texts:
        first = next(iter(texts.values()))
        ext.name = first["name"] or None
        ext.description = first["description"] or None

    ext.name = ext.name or _attr(root, "name") or ext.id
    return ext


def _candidate_roots(
    game_dir: str | os.PathLike[str] | None,
    extra_dirs: Iterable[str | os.PathLike[str]] | None,
) -> list[Path]:
    roots: list[Path] = []
    explicit_game = game_dir or os.environ.get("X4_GAME_DIR")
    game_paths = [Path(explicit_game).expanduser()] if explicit_game else []
    game_paths += [Path(p).expanduser() for p in DEFAULT_GAME_PATHS]
    for game in game_paths:
        roots.append(game / "extensions")

    for user in (Path(p).expanduser() for p in DEFAULT_USER_PATHS):
        roots.append(user / "extensions")

    for extra in extra_dirs or ():
        p = Path(extra).expanduser()
        roots.append(p)

    uniq: list[Path] = []
    seen: set[str] = set()
    for root in roots:
        try:
            key = str(root.resolve())
        except OSError:
            key = str(root)
        if key in seen:
            continue
        seen.add(key)
        uniq.append(root)
    return uniq


def discover_extensions(
    game_dir: str | os.PathLike[str] | None = None,
    *,
    extra_dirs: Iterable[str | os.PathLike[str]] | None = None,
) -> tuple[list[Extension], list[str]]:
    """Find every ``*/content.xml`` under known extension roots.

    Returns ``(extensions, searched_roots)``.  Duplicate ids from different
    roots are both returned; the ``root`` field makes the overlap visible.
    """
    extensions: list[Extension] = []
    searched: list[str] = []
    seen_paths: set[str] = set()

    for root in _candidate_roots(game_dir, extra_dirs):
        searched.append(str(root))
        if not root.is_dir():
            continue
        if (root / "content.xml").is_file():
            candidates = [root]
        else:
            try:
                candidates = [p for p in root.iterdir() if p.is_dir()]
            except OSError:
                continue
        for candidate in sorted(candidates, key=lambda p: p.name.lower()):
            content = candidate / "content.xml"
            if not content.is_file():
                continue
            key = str(content.resolve())
            if key in seen_paths:
                continue
            seen_paths.add(key)
            extensions.append(parse_content_xml(content))

    extensions.sort(key=lambda e: (e.id, str(e.root)))
    return extensions, searched


def build_load_order(
    extensions: list[Extension],
) -> tuple[list[str], list[dict[str, str]], list[list[str]]]:
    """Topological order by declared dependencies (informational)."""
    by_id: dict[str, Extension] = {}
    for ext in extensions:
        by_id.setdefault(ext.id, ext)

    missing: list[dict[str, str]] = []
    edges: dict[str, set[str]] = {ext_id: set() for ext_id in by_id}
    reverse: dict[str, set[str]] = {ext_id: set() for ext_id in by_id}

    for ext in by_id.values():
        for dep in ext.dependencies:
            if dep.id not in by_id:
                if not dep.optional:
                    missing.append({"extension": ext.id, "missing": dep.id})
                continue
            # dep must be loaded before ext
            edges[ext.id].add(dep.id)
            reverse[dep.id].add(ext.id)

    ready = sorted(ext_id for ext_id, deps in edges.items() if not deps)
    order: list[str] = []
    while ready:
        current = ready.pop(0)
        order.append(current)
        for dependent in sorted(reverse[current]):
            edges[dependent].discard(current)
            if not edges[dependent] and dependent not in order and dependent not in ready:
                ready.append(dependent)
        ready.sort()

    cycles: list[list[str]] = []
    remaining = [ext_id for ext_id in by_id if ext_id not in order]
    if remaining:
        # Report each still-cyclic component as a sorted group.
        seen: set[str] = set()
        for start in remaining:
            if start in seen:
                continue
            stack = [start]
            component: set[str] = set()
            while stack:
                node = stack.pop()
                if node in component:
                    continue
                component.add(node)
                seen.add(node)
                stack.extend(edges.get(node, ()))
            cycles.append(sorted(component))

    return order, missing, cycles


def _debuglog_candidates(
    game_dir: str | os.PathLike[str] | None,
    debuglog: str | os.PathLike[str] | None,
) -> list[Path]:
    if debuglog:
        return [Path(debuglog).expanduser()]
    candidates: list[Path] = []
    env = os.environ.get("X4_DEBUGLOG")
    if env:
        candidates.append(Path(env).expanduser())

    games = []
    explicit = game_dir or os.environ.get("X4_GAME_DIR")
    if explicit:
        games.append(Path(explicit).expanduser())
    games += [Path(p).expanduser() for p in DEFAULT_GAME_PATHS]
    for game in games:
        candidates += [
            game / "log" / "debug.log",
            game / "log" / "debuglog.txt",
            game / "debug.log",
            game / "debuglog.txt",
        ]

    for user in (Path(p).expanduser() for p in DEFAULT_USER_PATHS):
        candidates += [
            user / "log" / "debug.log",
            user / "log" / "debuglog.txt",
            user / "debug.log",
            user / "debuglog.txt",
        ]
        # Linux Steam X4 stores per-SteamID config/logs under ~/.config/EgoSoft/X4/<steamid>/
        if user.is_dir():
            try:
                for sub in user.iterdir():
                    if sub.is_dir() and sub.name.isdigit():
                        candidates += [
                            sub / "debuglog.txt",
                            sub / "debug.log",
                            sub / "log" / "debuglog.txt",
                            sub / "log" / "debug.log",
                        ]
            except OSError:
                pass
    return candidates


def find_debuglog(
    game_dir: str | os.PathLike[str] | None = None,
    debuglog: str | os.PathLike[str] | None = None,
) -> Path | None:
    existing = [p for p in _debuglog_candidates(game_dir, debuglog) if p.is_file()]
    if not existing:
        return None
    return max(existing, key=lambda p: p.stat().st_mtime)


def _extension_from_line(line: str) -> str | None:
    match = EXTENSION_IN_LINE.search(line) or BRACKET_EXTENSION.search(line)
    if not match:
        return None
    return match.group(1).lower()


def parse_debuglog(
    path: str | os.PathLike[str],
    *,
    max_bytes: int = 512 * 1024,
    max_entries: int = 200,
) -> dict[str, Any]:
    log_path = Path(path)
    result: dict[str, Any] = {
        "path": str(log_path),
        "exists": log_path.is_file(),
        "scanned_lines": 0,
        "errors": [],
        "warnings": [],
        "error_count": 0,
        "warning_count": 0,
        "truncated": False,
    }
    if not log_path.is_file():
        return result

    size = log_path.stat().st_size
    with open(log_path, "rb") as fh:
        if size > max_bytes:
            fh.seek(size - max_bytes)
            result["truncated"] = True
        raw = fh.read()
    text = raw.decode("utf-8", errors="replace")
    lines = text.splitlines()
    if result["truncated"] and lines:
        lines = lines[1:]  # first line is probably cut mid-line

    result["scanned_lines"] = len(lines)
    for number, line in enumerate(lines, 1):
        is_error = any(marker in line for marker in ERROR_MARKERS)
        is_warning = any(marker in line for marker in WARNING_MARKERS)
        if not (is_error or is_warning):
            continue
        entry = {
            "line": number,
            "text": line.strip()[:2000],
            "extension": _extension_from_line(line),
        }
        if is_error:
            result["error_count"] += 1
            if len(result["errors"]) < max_entries:
                result["errors"].append(entry)
        if is_warning:
            result["warning_count"] += 1
            if len(result["warnings"]) < max_entries:
                result["warnings"].append(entry)

    return result


def inspect_mods(
    game_dir: str | os.PathLike[str] | None = None,
    *,
    extra_dirs: Iterable[str | os.PathLike[str]] | None = None,
    debuglog: str | os.PathLike[str] | None = None,
) -> dict[str, Any]:
    extensions, searched = discover_extensions(game_dir, extra_dirs=extra_dirs)
    order, missing, cycles = build_load_order(extensions)
    log_path = find_debuglog(game_dir, debuglog)
    log_info = parse_debuglog(log_path) if log_path else None

    by_id: dict[str, list[str]] = {}
    for ext in extensions:
        by_id.setdefault(ext.id, []).append(str(ext.root))

    return {
        "game_dir": str(Path(game_dir).expanduser()) if game_dir else os.environ.get("X4_GAME_DIR"),
        "searched_roots": searched,
        "count": len(extensions),
        "extensions": [ext.as_dict() for ext in extensions],
        "duplicate_ids": {k: v for k, v in by_id.items() if len(v) > 1},
        "load_order": order,
        "missing_dependencies": missing,
        "dependency_cycles": cycles,
        "debuglog": log_info,
    }
