from __future__ import annotations

import asyncio
import shutil
from pathlib import Path

import pytest

from tests.conftest import wait_until
from x4_corp_mcp.bridge import X4BridgeServer

REPO_ROOT = Path(__file__).resolve().parents[2]
BRIDGE_SO = REPO_ROOT / "bridge-native" / "x4bridge.so"
UI_DIR = REPO_ROOT / "x4-mod" / "x4corp" / "ui"
HARNESS = Path(__file__).resolve().parent / "lua" / "x4_transport_harness.lua"


async def test_real_transport_modules_against_python_server(tmp_path):
    luajit = shutil.which("luajit")
    if not luajit:
        pytest.skip("luajit is not installed")
    if not BRIDGE_SO.is_file():
        pytest.skip("bridge-native/x4bridge.so not built (run make)")

    bridge = X4BridgeServer(
        port=0,
        request_timeout=3.0,
        heartbeat_timeout=2.0,
        audit_path=tmp_path / "audit.jsonl",
    )
    await bridge.start()
    proc = await asyncio.create_subprocess_exec(
        luajit,
        str(HARNESS),
        str(bridge.bound_port),
        str(BRIDGE_SO),
        str(UI_DIR / "json.lua"),
        str(UI_DIR / "state.lua"),
        str(UI_DIR / "transport.lua"),
        "8",
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    try:
        await wait_until(lambda: bridge.connected, timeout=5.0)
        await wait_until(lambda: bridge.status()["ticking"], timeout=5.0)

        pong = await bridge.request("ping", timeout=3.0)
        assert pong["pong"] is True

        status = await bridge.request("status", timeout=3.0)
        assert status["status"]["player_name"] == "TransportTest"

        await wait_until(
            lambda: {"game_loaded", "object_destroyed"}
            <= {e["name"] for e in bridge.events()["events"]},
            timeout=3.0,
        )
        destroyed = [
            e for e in bridge.events()["events"] if e["name"] == "object_destroyed"
        ][0]
        assert destroyed["data"]["id"] == "12345"
        pnl = bridge.analytics.report()
        assert pnl["trade_count"] == 2 and pnl["unpriced"] == 1
        assert pnl["by_object"] == [{"id": "ABC-123", "profit": 62}]
        evaluated = await bridge.request("eval", {"code": "return 6 * 7"}, timeout=3.0)
        assert evaluated["ok"] is True
        assert evaluated["result"] == "42"
    finally:
        if proc.returncode is None:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), timeout=3.0)
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()
        stdout = (await proc.stdout.read()).decode(errors="replace") if proc.stdout else ""
        stderr = (await proc.stderr.read()).decode(errors="replace") if proc.stderr else ""
        await bridge.stop()

    assert proc.returncode in (0, -15), f"luajit exited {proc.returncode}\n{stdout}\n{stderr}"
    assert "TRANSPORT start" in stdout
    assert "bridge load failed" not in stderr
