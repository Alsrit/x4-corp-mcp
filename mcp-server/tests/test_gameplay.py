from pathlib import Path
import shutil
import subprocess

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from x4_corp_mcp import compact, server
from x4_corp_mcp.bridge import BridgeRequestError


@pytest.mark.skipif(not shutil.which("luajit"), reason="LuaJIT unavailable")
def test_gameplay_lua():
    script = Path(__file__).with_name("gameplay.lua").resolve()
    subprocess.run(["luajit", script], cwd=script.parents[2] / "x4-mod/x4corp/ui", check=True)


async def test_deploy_and_equip_tools(monkeypatch):
    calls = []

    async def capture(method, params, **kwargs):
        calls.append((method, params, kwargs["object_id"]))
        return {"ok": True}

    monkeypatch.setattr(server, "_call", capture)
    mcp = server.build_server()
    deploy = dict(ship_id=" 42 ", sector_id="0x10", macro=" probe ", amount=2, x=-1)
    equip = dict(ship_id="42", shipyard_id="3", action="equip", deployables={"probe": 2}, budget=0)
    await mcp.call_tool("x4_ship_deploy_object", deploy)
    await mcp.call_tool("x4_ship_repair_resupply", equip)
    assert calls == [
        ("ship_deploy_object", dict(ship_id="42", sector_id="16", macro="probe", amount=2, x=-1, y=0, z=0), "42"),
        ("ship_repair_resupply", equip, "42"),
    ]
    for bad in ({"amount": 0}, {"sector_id": "0"}, {"macro": " "}, {"ship_id": str(2**64)}):
        with pytest.raises(ToolError, match="amount|macro|sector_id|ship_id"):
            await mcp.call_tool("x4_ship_deploy_object", deploy | bad)
    for bad in ({"budget": -1}, {"action": "repair"}, {"deployables": {}},
                {"deployables": {"a": 1, " a": 2}}, {"deployables": {"a": True}},
                {"deployables": {"a": 1.1}}, {"deployables": {"a": -1}}):
        with pytest.raises(ToolError, match="budget|deployables"):
            await mcp.call_tool("x4_ship_repair_resupply", equip | bad)
    assert len(calls) == 2


def test_equip_failure_keeps_task_id():
    exc = BridgeRequestError("equip", "payment failed", {"build_task_id": "123", "payment": "unconfirmed"})
    message = str(server._tool_error(exc))
    assert "123" in message and "unconfirmed" in message and "before retrying" in message


def test_compact_operations_and_internal_targets():
    ops = {"manager_stars": 0, "manager_max_jumps": 0, "balance": 0, "drones": {"mining": 0}}
    data = {"operations": ops, "deployables": {"free": 0}, "orders": [{"params": [
        {"name": name, "type": "internal", "value": "123"} for name in ("gate", "targetspace", "noise")
    ]}]}
    orders = compact.compact_orders(data)
    assert orders["orders"][0]["params"] == {"gate": "123", "targetspace": "123"}
    assert orders["deployables"]["free"] == 0
    assert orders["operations"] == compact.compact_station_economy(data)["operations"] == ops
    assert compact.compact_fleets({"ships": [data]})["ships"][0]["operations"] == ops
    assert compact.compact_stations({"stations": [data]})["stations"][0]["operations"] == ops
    ware = {"ware": "ore", "buyable": True, "buy_limit": 0, "buy_trade_rule_id": 0}
    row = compact.compact_station_economy({"wares": [ware]})["wares"][0]
    assert row["buy_limit"] == row["buy_rule"] == 0
