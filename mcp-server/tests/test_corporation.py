import asyncio
import subprocess
from pathlib import Path
from unittest.mock import AsyncMock

import pytest

from x4_corp_mcp import server, strategy
from x4_corp_mcp.analytics import Analytics
from x4_corp_mcp.bridge import X4BridgeServer
from x4_corp_mcp.watchdog import Watchdog


def test_window_signed_flows_and_balance():
    now = 0
    a = Analytics(lambda: now)
    trade = dict(ware="ore", player_seller=True, seller="A", buyer="B", amount=10, unit_price=100)
    a.event("trade_completed", trade)
    now = 90
    a.observe("empire_overview", {"overview": {"money": 500}})
    a.observe("list_fleets", {"ships": [
        dict(id="1", idcode="A", primarypurpose="mine"), dict(id="2", primarypurpose="trade"),
        dict(id="3", primarypurpose="fight")]})
    a.event("trade_completed", trade)
    a.event("trade_completed", trade | dict(player_seller=False, player_buyer=True, buyer="A", unit_price=40))
    a.event("trade_completed", trade | dict(player_buyer=True))
    now = 120
    a.observe("monitor_snapshot", {"money": 550, "ships": list(a.ships.values())})
    r = a.report(1)
    assert r["trade_count"] == 3 and r["total_revenue"] == 1000
    assert r["roi"] == 1.5 and r["by_object"] == [dict(id="A", profit=600)]
    assert r["zero_profit_ships"] == ["2"]
    assert r["cr_per_hour"] == {"trades": 36000, "balance": 6000}
    assert r["by_ware"][0]["volume"] == 20
    now = 181
    assert a.report(1)["trade_count"] == 0
    assert a.report(1)["cr_per_hour"]["balance"] is None


def test_routes_directed_cycles_unknown_and_volume():
    snap = {"sectors": [
        dict(id="1", known=True, neighbors=["2"], resources=[dict(ware="ore", current=6)],
             offers=[["ore", "a", False, 4, 10], ["ore", "a", True, 5, 2]]),
        dict(id="2", known=False, neighbors=["1", "3"], resources=[], offers=[]),
        dict(id="3", known=True, neighbors=[], resources=[],
             offers=[["ore", "b", True, 9, 8], ["ore", "c", True, 3, 20]])]}
    assert not strategy.opportunities(snap, "trade", None, 2, True, 10)["trade"]
    assert not strategy.opportunities(snap, "trade", None, 1, False, 10)["trade"]
    result = strategy.opportunities(snap, "all", ["ore"], 2, False, 1)
    trade, = result["trade"]
    assert trade["unit_profit"] == 5 and trade["est_trip_profit"] == 40 and trade["jumps"] == 2
    assert result["mining"][0]["max_volume"] == 6
    assert strategy.opportunities(snap, "mining", ["ice"], 2, False, 10) == {"mining": []}


def test_watchdog_soft_conditions_expire_and_reset():
    now = 0
    watch = Watchdog(None, lambda: now)
    ship = dict(id="1", idcode="A", primarypurpose="trade", operations={"queued": 0, "default": "Wait"})
    station = dict(id="2", operations=dict(balance=24, recommended_budget=100))
    snap = {"ships": [ship], "stations": [station]}
    watch.observe("monitor_snapshot", snap)
    assert [a["type"] for a in watch.alerts()] == ["low_budget"]
    now = 601
    station["operations"]["balance"] = 25
    watch.observe("monitor_snapshot", snap)
    assert watch.alerts() == [dict(type="idle", id="A", minutes=10)]
    watch.event("trade_completed", {"seller": "A"})
    assert not watch.alerts()
    watch.observe("monitor_snapshot", snap)
    now += 700
    ship["operations"]["default"] = "MiningRoutine"
    watch.observe("monitor_snapshot", snap)
    assert not watch.alerts()


async def test_watchdog_mcp_and_brief(monkeypatch):
    bridge = X4BridgeServer()
    monkeypatch.setattr(server, "_bridge", bridge)
    bridge.status = lambda: dict(connected=True, ticking=True)
    request = AsyncMock(return_value=dict(status="Flee", overview={"money": 4}, ships=[], stations=[]))
    bridge.request = bridge.watchdog.request = request
    mcp = server.build_server()
    event = dict(type="evt", name="object_attacked", data=dict(id="A", attacker="B"))
    await bridge._dispatch(event)
    config = (await mcp.call_tool("x4_watchdog_config", {})).structured_content
    assert config["enabled"] and not config["auto_flee_civilians"] and config["alerts"][0]["id"] == "A"
    request.assert_not_called()
    await mcp.call_tool("x4_watchdog_config", {"auto_flee_civilians": True})
    await bridge._dispatch(event)
    await bridge._dispatch(event)
    await asyncio.gather(*bridge.watchdog.tasks)
    request.assert_awaited_once_with("civilian_flee", {"idcode": "A"}, object_id="A")
    await bridge._dispatch(dict(type="evt", name="object_destroyed", data={"id": "A"}))
    await bridge._dispatch(dict(type="evt", name="trade_completed", data={"ware": "ore"}))
    brief = (await mcp.call_tool("x4_brief", {})).structured_content
    assert brief["alerts"][0]["type"] == "object_destroyed"
    assert brief["pnl"]["trades_window"] == 1
    await mcp.call_tool("x4_watchdog_config", {"enabled": False})
    await bridge._dispatch(event)
    assert not bridge.watchdog.alerts()
    await bridge._dispatch(dict(type="evt", name="game_loaded"))
    assert bridge.analytics.report()["trade_count"] == 0


def pos(x):
    return {"position": dict(x=x, y=0, z=0)}


async def test_scout_dry_run_reservations_coverage_and_execute(monkeypatch):
    bridge = X4BridgeServer()
    monkeypatch.setattr(server, "_bridge", bridge)
    macro = "eq_arg_satellite_01_macro"
    sector = dict(sector_id="2", gates=[], deployed=[dict(macro="eq_arg_satellite_02_macro", **pos(0))],
                  stations=[pos(75000), pos(76000), pos(77000), pos(150000)])
    ship = dict(id="1", deployables=dict(items={macro: 2}, reserved={macro: 1}, wares={"sat": macro}))
    snap = dict(ships=[ship], sectors=[sector])
    bridge.request = AsyncMock(return_value=snap)
    mcp = server.build_server()
    args = {"action": "satellites", "deployable": "sat"}
    dry = (await mcp.call_tool("x4_scout_plan", args)).structured_content
    assert bridge.request.await_count == 1 and dry["unassigned"] == 1
    assert dry["plan"][0]["x"] == 76000
    bridge.request.side_effect = [snap, {"verified": True, "order_idx": 2}]
    done = (await mcp.call_tool("x4_scout_plan", args | {"execute": True})).structured_content
    assert done["plan"][0]["verified"]
    assert bridge.request.await_args.args[0] == "ship_deploy_object"
    sector["gates"] = [dict(id="5", connected=True, known=True, destination_known=False)]
    bridge.request.side_effect = [snap, {"verified": True}]
    await mcp.call_tool("x4_scout_plan", {"action": "gates", "execute": True})
    assert bridge.request.await_args.args[1]["params"] == {"gate": "5"}
    ship["deployables"] = dict(items={"resourceprobe_01_macro": 3})
    sector.update(points=[dict(pos(1000), **{"yield": 43}), dict(pos(4000), **{"yield": 22})],
                  deployed=[dict(pos(0), macro="resourceprobe_01_macro")])
    assert [i["x"] for i in strategy.scout(snap, "probes", None, 5)["plan"]] == [4000]


async def test_blueprints_eta_and_crew_tool(monkeypatch):
    bridge = X4BridgeServer()
    monkeypatch.setattr(server, "_bridge", bridge)
    bridge.analytics.event("trade_completed", dict(ware="ice", amount=5, unit_price=10, player_seller=True))
    snap = dict(player_money=50, blueprints=[
        dict(macro="a", owned=True), dict(macro="b", owned=False, price=150),
        dict(macro="c", owned=False, price=500)])
    bridge.request = AsyncMock(return_value=snap)
    mcp = server.build_server()
    r = (await mcp.call_tool("x4_blueprint_tracker", {"target_macros": ["a", "b", "d"]})).structured_content
    assert r["owned_count"] == r["missing_count"] == 1 and r["remaining_credits"] == 100
    assert r["eta_hours"] == 2 and r["unmatched"] == ["d"]
    assert strategy.blueprints(snap, None, -1)["eta_hours"] is None
    await mcp.call_tool("x4_find_best_crew", {"role": "pilot", "include_assigned": False})
    assert bridge.request.await_args.args == ("best_crew", dict(role="pilot", min_stars=0, limit=10, include_assigned=False))
    with pytest.raises(server.ToolError):
        await mcp.call_tool("x4_find_best_crew", {"min_stars": 6})


def test_luajit_corporation_handlers():
    root = Path(__file__).resolve().parents[2]
    subprocess.run(["luajit", str(Path(__file__).with_name("corporation.lua"))],
                   cwd=root / "x4-mod/x4corp/ui", check=True)
