import asyncio
import subprocess
from pathlib import Path
from unittest.mock import AsyncMock

import pytest

from x4_corp_mcp import server, strategy
from x4_corp_mcp.analytics import Analytics
from x4_corp_mcp.bridge import X4BridgeServer
from x4_corp_mcp.watchdog import Watchdog


@pytest.fixture
def api(monkeypatch):
    bridge = X4BridgeServer()
    monkeypatch.setattr(server, "_bridge", bridge)
    bridge.request = AsyncMock()
    mcp = server.build_server("full")

    async def call(tool, **args):
        return (await mcp.call_tool("x4_" + tool, args)).structured_content

    return bridge, call


async def test_treasury_priority_reserve_partial_and_failed_sweep(api):
    bridge, call = api
    snap = dict(money=1010, stations=[
        dict(id=str(i), operations=dict(balance=b, recommended_budget=r))
        for i, (b, r) in enumerate([(5, 10), (10, 100), (200, 100), (150, 100), (200, 0)], 1)])
    bridge.request.return_value = snap
    dry = await call("treasury_rebalance", min_player_reserve=1018)
    assert bridge.request.await_count == 1
    assert dry["expected_player_balance"] == 1018
    assert [(r["station_id"], r["amount"]) for r in dry["plan"]] == [("3", 100), ("2", 90), ("1", 2)]
    assert dry["stations"][-1]["skipped"]
    bridge.request.side_effect = [snap] + [dict(verified=True)] * 3
    done = await call("treasury_rebalance", min_player_reserve=1018, execute=True)
    assert all(r["verified"] for r in done["plan"])
    writes = bridge.request.await_args_list[-3:]
    assert [c.args[1]["direction"] for c in writes] == ["to_player", "to_station", "to_station"]
    assert all(c.args[0] == "station_transfer_funds" for c in writes)
    bridge.request.side_effect = [snap, server.ToolError("failed")]
    failed = await call("treasury_rebalance", min_player_reserve=1018, execute=True)
    assert all(not r["verified"] for r in failed["plan"])
    with pytest.raises(server.ToolError):
        await call("treasury_rebalance", target_ratio=2)


def market():
    return dict(sectors=[
        dict(id="1", known=True, neighbors=["2"], resources=[
            dict(ware=w, current=100) for w in ("ore", "ice", "helium")],
            offers=[["ore", "a", True, 10, 40], ["ice", "b", True, 2, 4],
                    ["food", "a", False, 1, 10], ["ore", "c", False, 1, 20]]),
        dict(id="2", known=True, neighbors=["1", "3"], resources=[], offers=[
            ["food", "b", True, 5, 30], ["food", "b", True, 10, 10], ["helium", "a", True, 9, 5]]),
        dict(id="3", known=True, neighbors=[], resources=[], offers=[["food", "e", True, 4, 1000]])])


async def test_factory_scope_weighted_price_and_zero_supply(api):
    bridge, call = api
    bridge.request.return_value = market()
    result = await call("factory_advisor", sector_id="1", max_jumps=1, wares=["food", "ice"])
    food, ice = result["recommendations"]
    assert food["buyer_count"] == 1 and food["recommended_sector"] == "2"
    assert food["demand_supply_ratio"] == 4 and food["deficit_index"] == 30
    assert food["avg_buy_price"] == 6.25 and food["max_buy_price"] == 10
    assert ice["demand_supply_ratio"] is None and ice["total_sell_supply"] == 0
    global_top, = (await call("factory_advisor", top=1))["recommendations"]
    assert global_top["recommended_sector"] == "3" and global_top["total_buy_demand"] == 1040


def ship(sid, cargo, stars, queued=0):
    return dict(id=sid, primarypurpose="trade" if cargo == "container" else "mine",
                cargo=cargo, trade_order="TradeRoutine_Advanced",
                operations=dict(pilot_stars=stars, has_pilot=True, queued=queued, default="Wait",
                                drones={"mining": 0}))


async def test_autodeploy_idle_skills_diversity_and_order_results(api):
    bridge, call = api
    snap = market() | dict(ships=[ship("1", "solid", 2), ship("2", "solid", 4),
                                 ship("3", "liquid", 3) | {"class": "ship_l"},
                                 ship("4", "liquid", 2), ship("5", "solid", 4, 1)])
    bridge.request.return_value = snap
    dry = await call("auto_deploy_fleet")
    basic, solid, liquid = dry["plan"]
    assert basic["order_id"] == "MiningRoutine_Basic" and basic["params"] == dict(warebasket="ore", range="1")
    assert solid["params"]["warebasket"] == ["ice"] and solid["order_id"] == "MiningRoutine_Advanced"
    assert liquid["params"]["warebasket"] == ["helium"] and liquid["warnings"]
    assert [r["ship_id"] for r in dry["skipped"]] == ["4", "5"]
    assert bridge.request.await_count == 1
    bridge.request.side_effect = [snap, server.ToolError("busy"), dict(verified=True)]
    done = await call("auto_deploy_fleet", ship_ids=["1", "5", "99"], execute=True, only_idle=False)
    assert done["skipped"][0]["ship_id"] == "99"
    assert [r["verified"] for r in done["plan"]] == [False, True]
    assert all(c.args[0] == "give_order" and c.args[1]["is_default"] for c in bridge.request.await_args_list[-2:])


async def test_autotrade_container_only(api):
    bridge, call = api
    bridge.request.return_value = market() | dict(
        ships=[ship("1", "container", 3), ship("2", "container", 2)],
        transport={"ore": "solid", "food": "container"})
    assert not (await call("auto_deploy_fleet", role="trade", max_jumps=0))["plan"]
    row, = (await call("auto_deploy_fleet", role="trade", max_jumps=10))["plan"]
    assert row["order_id"] == "TradeRoutine_Advanced"
    assert row["params"] == dict(warebasket=["food"], range="1", maxbuy=0, maxsell=3)


def test_analytics_restart_throttle_windows_and_corrupt_file(tmp_path):
    path = tmp_path / "state" / "analytics.json"
    now = 1000
    a = Analytics(lambda: now, state_path=path)
    sale = dict(player_seller=True, amount=10, unit_price=5)
    a.event("trade_completed", sale)
    first = path.read_bytes()
    now += 2
    a.observe("monitor_snapshot", dict(money=20))
    assert path.read_bytes() == first
    now += 2000
    a.event("trade_completed", sale)
    assert path.read_bytes() != first
    now += 1998
    a.event("trade_completed", dict(player_seller=False, player_buyer=True, amount=1, unit_price=10))
    a.observe("monitor_snapshot", dict(money=100))
    a.flush()
    b = Analytics(lambda: now, state_path=path)
    report = b.report(1)
    assert report["net_profit"] == -10
    assert report["trend"] == dict(cr_per_hour_15m=-40, cr_per_hour_60m=40, cr_per_hour_session=81)
    assert b.report(100)["cr_per_hour"]["balance"] > 0
    assert list(path.parent.iterdir()) == [path]
    path.write_text("bad json")
    assert Analytics(lambda: now, state_path=path).report()["trade_count"] == 0


async def test_server_persists_until_game_load(tmp_path, monkeypatch):
    monkeypatch.setenv("X4CORP_ANALYTICS_PATH", str(tmp_path / "custom.json"))
    monkeypatch.setattr(server, "BRIDGE_PORT", 0)
    monkeypatch.setattr(server, "AUDIT_PATH", str(tmp_path / "audit.jsonl"))
    mcp = server.build_server()
    async with mcp.settings.lifespan(mcp):
        for _ in range(2):
            server.get_bridge().analytics.event("trade_completed", dict(player_seller=True, amount=1, unit_price=4))
    async with mcp.settings.lifespan(mcp):
        report = (await mcp.call_tool("x4_profit_report", {})).structured_content
        assert report["trend"]["cr_per_hour_60m"] == 8
        await server.get_bridge()._dispatch(dict(type="evt", name="game_loaded"))
    assert Analytics(state_path=tmp_path / "custom.json").report()["trade_count"] == 0


async def test_qrf_config_self_cooldown_and_disable(api):
    bridge, call = api
    now = 0
    bridge.request.return_value = dict(status="ProtectPosition")
    watch = bridge.watchdog = Watchdog(bridge.request, lambda: now)
    await call("watchdog_config", qrf_commander_id="ID:[9]")
    watch.event("object_attacked", {"id": "9"})
    watch.event("object_attacked", {"id": "A"})
    watch.event("object_attacked", {"id": "B"})
    await asyncio.gather(*watch.tasks)
    bridge.request.assert_awaited_once_with("qrf_protect", dict(commander_id="9", idcode="A"), object_id="9")
    assert watch.alerts()[1]["qrf"] == "ProtectPosition"
    now = 119
    watch.event("object_attacked", {"id": "C"})
    assert not watch.tasks
    now = 120
    watch.event("object_attacked", {"id": "D"})
    await asyncio.gather(*watch.tasks)
    await call("watchdog_config", qrf_commander_id="")
    now = 240
    watch.event("object_attacked", {"id": "E"})
    assert not watch.tasks and bridge.request.await_count == 2


@pytest.mark.parametrize("action", ["gates", "satellites", "probes"])
def test_scout_directed_hops_and_local_distance(action):
    target = dict(id="8", known=True, connected=True, destination_known=False,
                  position=dict(x=10, y=0, z=0), **{"yield": 100})
    sector = dict(sector_id="3", gates=[target], stations=[], points=[target], deployed=[])
    storage = dict(items={"satellite_01": 1, "resourceprobe_01": 1})
    ships = [dict(id=str(i), sector_id=sid, position=dict(x=x, y=0, z=0), deployables=storage)
             for i, (sid, x) in enumerate([("1", 10), ("2", 0), ("3", 300), ("3", 20)])]
    for n, expected in [(2, "1"), (4, "3")]:
        snap = dict(graph={"1": ["2"], "2": ["3"], "3": []}, sectors=[sector], ships=ships[:n])
        assert strategy.scout(snap, action, None, 1)["plan"][0]["ship_id"] == expected


def test_make_deploy_with_spaces(tmp_path):
    root = Path(__file__).resolve().parents[2]
    dest = tmp_path / "X4 Foundations" / "x4corp"
    (dest / "ui").mkdir(parents=True)
    (dest / "md").mkdir()
    (dest / "content.xml").touch()
    (dest / "ui/orders.lua").write_bytes(b"old")
    subprocess.run(["make", "deploy", f"DEST={dest}"], cwd=root, check=True)
    src = root / "x4-mod/x4corp"
    for path in [*src.glob("ui/*.lua"), src / "md/x4corp_md.xml"]:
        assert (dest / path.relative_to(src)).read_bytes() == path.read_bytes()
