from __future__ import annotations

from pathlib import Path

from x4_corp_mcp import mods


def _write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def _content(mod_id: str, name: str, deps: str = "") -> str:
    return f"""<?xml version="1.0" encoding="utf-8"?>
<content id="{mod_id}" name="{name}" version="1.2.3" author="tester" date="2026-12-12" save="0">
  <text language="44" name="{name}" description="English description" />
  {deps}
</content>
"""


def test_parse_and_load_order(tmp_path, monkeypatch):
    monkeypatch.setattr(mods, "DEFAULT_GAME_PATHS", ())
    monkeypatch.setattr(mods, "DEFAULT_USER_PATHS", ())
    game = tmp_path / "game"
    root = game / "extensions"
    _write(root / "mod_a" / "content.xml", _content("mod_a", "Mod A"))
    _write(
        root / "mod_b" / "content.xml",
        _content("mod_b", "Mod B", '<dependency id="mod_a" />'),
    )
    _write(
        root / "mod_c" / "content.xml",
        _content("mod_c", "Mod C", '<dependency id="missing_mod" />'),
    )

    data = mods.inspect_mods(game)
    assert data["count"] == 3
    by_id = {e["id"]: e for e in data["extensions"]}
    assert by_id["mod_a"]["name"] == "Mod A"
    assert by_id["mod_a"]["version"] == "1.2.3"
    assert by_id["mod_b"]["dependencies"] == [
        {"id": "mod_a", "optional": False, "version": None}
    ]
    order = data["load_order"]
    assert order.index("mod_a") < order.index("mod_b")
    assert {"extension": "mod_c", "missing": "missing_mod"} in data["missing_dependencies"]


def test_malformed_content_xml(tmp_path, monkeypatch):
    monkeypatch.setattr(mods, "DEFAULT_GAME_PATHS", ())
    monkeypatch.setattr(mods, "DEFAULT_USER_PATHS", ())
    root = tmp_path / "game" / "extensions"
    _write(root / "broken" / "content.xml", "<content><text></content>")

    data = mods.inspect_mods(tmp_path / "game")
    assert data["count"] == 1
    entry = data["extensions"][0]
    assert entry["id"] == "broken"
    assert entry["errors"]


def test_dependency_cycle(tmp_path, monkeypatch):
    monkeypatch.setattr(mods, "DEFAULT_GAME_PATHS", ())
    monkeypatch.setattr(mods, "DEFAULT_USER_PATHS", ())
    root = tmp_path / "game" / "extensions"
    _write(root / "cyc_a" / "content.xml", _content("cyc_a", "A", '<dependency id="cyc_b" />'))
    _write(root / "cyc_b" / "content.xml", _content("cyc_b", "B", '<dependency id="cyc_a" />'))

    data = mods.inspect_mods(tmp_path / "game")
    assert data["dependency_cycles"]
    assert sorted(data["dependency_cycles"][0]) == ["cyc_a", "cyc_b"]


def test_debuglog_parser(tmp_path):
    log = tmp_path / "debuglog.txt"
    _write(
        log,
        "\n".join(
            [
                "normal line",
                "[=ERROR=] extensions/mod_a/ui/foo.lua: something broke",
                "[=WARNING=] [extensions/mod_b] optional dependency absent",
                "[=ERROR=] unrelated subsystem failure",
            ]
        )
        + "\n",
    )
    result = mods.parse_debuglog(log)
    assert result["exists"] is True
    assert result["error_count"] == 2
    assert result["warning_count"] == 1
    assert result["errors"][0]["extension"] == "mod_a"
    assert result["warnings"][0]["extension"] == "mod_b"
    assert result["scanned_lines"] == 4


def test_find_debuglog_prefers_newest(tmp_path, monkeypatch):
    monkeypatch.setattr(mods, "DEFAULT_GAME_PATHS", ())
    monkeypatch.setattr(mods, "DEFAULT_USER_PATHS", ())
    game = tmp_path / "game"
    old = game / "log" / "debug.log"
    new = game / "log" / "debuglog.txt"
    _write(old, "[=ERROR=] old\n")
    _write(new, "[=ERROR=] new\n")
    import os

    os.utime(old, (1, 1))
    os.utime(new, (2, 2))
    assert mods.find_debuglog(game) == new
