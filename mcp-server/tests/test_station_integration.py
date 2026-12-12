import asyncio
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path
from unittest.mock import AsyncMock

import pytest

from x4_corp_mcp import plans, server, strategy
from x4_corp_mcp.bridge import BridgeTimeout, X4BridgeServer
from x4_corp_mcp.station_layout import Box, classify, rotated_size, verify_no_overlap
from x4_corp_mcp.terran_economy import RAW
from tests.conftest import MockX4, wait_until


def test_large_plan_xml_and_approach_clearance(tmp_path, monkeypatch):
    monkeypatch.setenv("X4_CONSTRUCTIONPLAN_DIR", str(tmp_path))
    modules = [
        dict(macro="prod_ter_energycells_macro", count=20, yaw=90),
        dict(macro="prod_ter_computronicsubstrate_macro", count=18),
        dict(macro="storage_ter_l_container_01_macro", count=10),
        dict(macro="hab_ter_l_01_macro", count=6),
        dict(macro="pier_ter_harbor_03_macro"),
        dict(macro="buildmodule_ter_ships_xl_macro"),
        dict(macro="dockarea_ter_m_station_01_standard_macro", count=2),
    ]
    xml, path, layout = plans.design_station_plan("large", "A & B", modules)
    report = layout.report()
    assert path.read_text() == xml and report["module_count"] == 58
    assert not verify_no_overlap(layout.placed, gap=150)
    assert sum(p.corridor is not None for p in layout.placed) == 4
    half = [report["recommended_plot_size"][f"size_{k}"] / 2 for k in "xyz"]
    boxes = []
    for entry in ET.fromstring(xml).findall("plan/entry"):
        pos = tuple(float(entry.find("offset/position").get(k)) for k in "xyz")
        rot = entry.find("offset/rotation")
        yaw = float(rot.get("yaw")) if rot is not None else 0
        box = Box.around(pos, rotated_size(classify(entry.get("macro")).size, yaw))
        assert not any(box.overlaps(other) for other in boxes)
        assert all(-h <= lo < hi <= h for h, lo, hi in zip(half, box.lo, box.hi))
        boxes.append(box)
    assert len(boxes) == 58 and layout.placed[0].yaw == 90
    assert plans.expected_modules("large")["prod_ter_energycells_macro"] == 20


def test_pins_and_legacy_plan_signature(tmp_path, monkeypatch):
    monkeypatch.setenv("X4_CONSTRUCTIONPLAN_DIR", str(tmp_path))
    pin = dict(macro="storage_ter_l_container_01_macro", x=5000)
    xml, path = plans.generate_station_plan_xml("pin", "", [pin], spacing=450)
    assert path.read_text() == xml
    assert plans.layout_station([pin]).report()["recommended_plot_size"]["size_x"] >= 11000
    with pytest.raises(ValueError, match="collisions"):
        plans.generate_station_plan_xml("pin", "", [pin, pin])
    assert path.read_text() == xml


def test_terran_balance_and_remote_solar():
    local = strategy.terran_economy_blueprint(factory_sunlight="13%")
    remote = strategy.terran_economy_blueprint(factory_sunlight=13, energy_site_sunlight="714%")
    for result in (local, remote):
        assert all(b["surplus_h"] >= 0 for w, b in result["balance"].items() if w not in RAW)
        assert result["miner_total"] and result["workforce"]["habitats"] * 500 >= result["workforce"]["workers"]
        assert all(m["count"] > 0 for m in result["layout_modules"])
    assert local["production_modules"]["energycells"]["per_module_h"] == 390
    assert remote["production_modules"]["energycells"]["count"] < local["production_modules"]["energycells"]["count"]
    assert remote["stations"]["solar_farm"] and remote["transport_total"]
    with pytest.raises(ValueError):
        strategy.terran_economy_blueprint(factory_sunlight=0)


@pytest.fixture
def api(monkeypatch):
    bridge = X4BridgeServer()
    monkeypatch.setattr(server, "_bridge", bridge)
    mcp = server.build_server("full")

    async def call(tool, **args):
        return (await mcp.call_tool("x4_" + tool, args)).structured_content

    return bridge, call


async def test_shared_market_ttl_and_reload(api, monkeypatch):
    bridge, call = api
    bridge.request = AsyncMock(return_value={"sectors": [], "ships": [], "transport": {}})
    await asyncio.gather(call("factory_advisor"), call("find_opportunities", mode="trade"),
                         call("auto_deploy_fleet", role="trade"))
    assert bridge.request.await_count == 1
    await call("factory_advisor", wares=["ore", "ice"])
    await call("find_opportunities", mode="trade", wares=["ice", "ore"])
    assert bridge.request.await_count == 2
    bridge._op_cache["old"] = {}
    await bridge._dispatch(dict(type="evt", name="game_loaded"))
    assert not bridge._op_cache
    await call("factory_advisor")
    monkeypatch.setattr(server, "OPPORTUNITY_TTL", 0)
    await call("factory_advisor")
    assert bridge.request.await_count == 4


async def test_brief_concurrency_and_delta(api):
    bridge, call = api
    bridge.status = lambda: dict(connected=True, ticking=True)
    active = set()
    gate = asyncio.Event()
    money = 100

    async def request(method, *args, **kwargs):
        active.add(method)
        if len(active) == 3:
            gate.set()
        await asyncio.wait_for(gate.wait(), 1)
        return dict(money=money) if method == "empire_overview" else {}

    bridge.request = request
    first = await call("brief")
    bridge.analytics.brief = lambda: {"cr_per_hour": 999}
    bridge.watchdog.alerts = lambda _: [{"age": 2}]
    delta = await call("brief", since=first["next_since"])
    assert delta["unchanged"] and delta["pnl"]["cr_per_hour"] == 999
    money += 1
    assert (await call("brief", since=delta["next_since"]))["money"] == money
    await bridge._dispatch(dict(type="evt", name="build_finished"))
    assert (await call("brief", since=delta["next_since"]))["events"]


async def test_economy_mode_and_batch_retry_keys(api):
    bridge, call = api
    bridge.request = AsyncMock(return_value=dict(ok=True, verified=True))
    assert (await call("factory_advisor", mode="terran"))["miner_total"]
    bridge.request.assert_not_awaited()
    for order in ("Wait", "Wait", "Explore"):
        await call("batch_fleet_order", ship_ids=["1", "2"], order_id=order, operation_id="run")
    keys = [c.kwargs["operation_id"] for c in bridge.request.await_args_list]
    assert keys[:2] == keys[2:4] and len(set(keys)) == 4


async def test_station_project_forwards_local_manifest(api, tmp_path, monkeypatch):
    monkeypatch.setenv("X4_CONSTRUCTIONPLAN_DIR", str(tmp_path))
    bridge, call = api
    bridge.request = AsyncMock(return_value={"ok": True})
    design = await call("design_station_plan", plan_id="warehouse", name="Warehouse", import_into_game=False,
                        modules=[dict(macro="storage_ter_l_container_01_macro", count=3)])
    await call("station_project", sector_id="42", plan_id="warehouse", **design["recommended_plot_size"],
               apply_plan=True, fund_build_storage=5000, operation_id="project")
    payload = bridge.request.await_args.args[1]
    assert payload["expected_modules"] == {"storage_ter_l_container_01_macro": 3}
    assert payload["apply_plan"] and payload["fund_build_storage"] == 5000
    assert bridge.request.await_args.kwargs["operation_id"] == "project"


async def test_uncertain_write_not_repeated_until_reconnect(bridge, mock_x4):
    await wait_until(lambda: bridge.connected)
    operation = dict(operation_id="transfer", object_id="42", timeout=0.1)
    request = asyncio.create_task(bridge.request("transfer", **operation))
    await mock_x4.recv()
    with pytest.raises(BridgeTimeout):
        await request
    with pytest.raises(BridgeTimeout, match="previous outcome unknown"):
        await bridge.request("transfer", **operation)
    generation = bridge.generation
    replacement = await MockX4.connect(bridge.bound_port)
    try:
        await wait_until(lambda: bridge.generation != generation)
        assert not bridge._op_cache
    finally:
        await replacement.close()


def test_construction_luajit():
    script = Path(__file__).with_name("construction_harness.lua").resolve()
    subprocess.run(["luajit", script], cwd=script.parents[2] / "x4-mod/x4corp/ui", check=True)
