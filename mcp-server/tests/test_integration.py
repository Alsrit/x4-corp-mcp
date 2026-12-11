from __future__ import annotations

import asyncio
import shutil
from pathlib import Path

import pytest

from tests.conftest import wait_until
from x4_corp_mcp.bridge import X4BridgeServer

REPO_ROOT = Path(__file__).resolve().parents[2]
BRIDGE_SO = REPO_ROOT / "bridge-native" / "x4bridge.so"
JSON_LUA = REPO_ROOT / "x4-mod" / "x4corp" / "ui" / "json.lua"
CLIENT_LUA = Path(__file__).resolve().parent / "lua" / "x4_bridge_client.lua"


async def test_luajit_native_bridge_roundtrip(tmp_path):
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
        str(CLIENT_LUA),
        str(BRIDGE_SO),
        str(bridge.bound_port),
        str(JSON_LUA),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    try:
        await wait_until(lambda: bridge.connected, timeout=5.0)
        await wait_until(lambda: bridge.status()["ticking"], timeout=5.0)

        pong = await bridge.request("ping", timeout=3.0)
        assert pong["pong"] is True

        status = await bridge.request("status", timeout=3.0)
        assert status["status"]["player_name"] == "luajit-test"

        evaluated = await bridge.request("eval", {"code": "return 2 + 3"}, timeout=3.0)
        assert evaluated["ok"] is True
        assert evaluated["result"] == "5"

        assert proc.returncode is None
    finally:
        if proc.returncode is None:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), timeout=3.0)
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()
        stderr = (await proc.stderr.read()).decode(errors="replace") if proc.stderr else ""
        stdout = (await proc.stdout.read()).decode(errors="replace") if proc.stdout else ""
        await bridge.stop()
    assert proc.returncode in (0, -15), f"luajit exited {proc.returncode}\n{stdout}\n{stderr}"
    assert "LUACLIENT ready" in stdout
