"""Unit tests for Stage 2 (orders/fleets) and Stage 4 (economy/market) MCP tools."""

from __future__ import annotations

import asyncio
import json
import pytest

from x4_corp_mcp import server as srv
from x4_corp_mcp.bridge import X4BridgeServer


@pytest.mark.asyncio
async def test_stage2_and_stage4_tools_over_bridge(tmp_path) -> None:
    bridge = X4BridgeServer(host="127.0.0.1", port=0, audit_path=tmp_path / "audit.jsonl")
    await bridge.start()
    srv._bridge = bridge

    received: list[dict] = []

    async def fake_game() -> None:
        port = bridge.status()["port"]
        reader, writer = await asyncio.open_connection("127.0.0.1", port)
        writer.write((json.dumps({"type": "hello", "protocol": 1, "mod": "x4corp"}) + "\n").encode())
        await writer.drain()
        try:
            while True:
                line = await reader.readline()
                if not line:
                    break
                msg = json.loads(line.decode())
                if msg.get("type") == "req":
                    received.append(msg)
                    method = msg["method"]
                    params = msg.get("params") or {}
                    if method == "give_order":
                        res = {"ok": True, "verified": True, "order_id": params["order_id"], "order_idx": 1}
                    elif method == "manage_orders":
                        res = {"ok": True, "verified": True, "action": params["action"], "after_count": 0}
                    elif method == "fleet_rename":
                        res = {"ok": True, "verified": True, "name": params["name"]}
                    elif method == "get_station_economy":
                        res = {"ok": True, "station_id": params["station_id"], "account": {"money": 5000}}
                    elif method == "station_transfer_funds":
                        res = {"ok": True, "verified": True, "amount": params["amount"], "direction": params["direction"]}
                    elif method == "market_scan":
                        res = {"ok": True, "count": 1, "offers": [{"ware": "energycells", "price": 12}]}
                    elif method == "list_rules":
                        res = {"ok": True, "counts": {"trade_rules": 1, "blacklists": 0, "fight_rules": 0}}
                    else:
                        res = {"ok": True, "echo": method}
                    writer.write((json.dumps({"type": "res", "id": msg["id"], "ok": True, "result": res}) + "\n").encode())
                    await writer.drain()
        finally:
            writer.close()

    game_task = asyncio.create_task(fake_game())
    try:
        for _ in range(50):
            if bridge.status()["connected"]:
                break
            await asyncio.sleep(0.02)
        assert bridge.status()["connected"]

        mcp = srv.build_server()
        # Original 65 tools plus three autopilot tools.
        tools = {t.name for t in await mcp.list_tools()}
        assert len(tools) == 68
        for expected in (
            "x4_treasury_rebalance", "x4_auto_deploy_fleet", "x4_factory_advisor",
            "x4_profit_report", "x4_find_opportunities", "x4_scout_plan",
            "x4_find_best_crew", "x4_blueprint_tracker", "x4_watchdog_config",
            "x4_brief",
            "x4_ship_get_orders",
            "x4_ship_give_order",
            "x4_ship_manage_orders",
            "x4_fleet_assign",
            "x4_fleet_rename",
            "x4_trigger_autosave",
            "x4_get_station_economy",
            "x4_station_set_ware_policy",
            "x4_station_transfer_funds",
            "x4_station_set_budget",
            "x4_market_scan",
            "x4_list_rules",
            "x4_manage_trade_rule",
            "x4_manage_blacklist",
            "x4_assign_object_rules",
            "x4_manage_responses",
            "x4_get_crew",
            "x4_assign_crew_post",
            "x4_get_logbook",
            "x4_get_sector_intel",
            "x4_get_diplomacy",
            "x4_corp_diagnostics",
            "x4_get_build_tasks",
            "x4_list_construction_plans",
            "x4_list_loadouts",
            "x4_buy_ship",
            "x4_ship_repair_resupply",
            "x4_sell_ship",
            "x4_station_module_control",
            "x4_station_build_settings",
            "x4_create_build_plot",
            "x4_extend_build_plot",
            "x4_remove_build_plot",
            "x4_design_station_plan",
            "x4_hire_builder",
            "x4_get_build_storages",
            "x4_ship_set_turrets",
            "x4_ship_set_drones",
            "x4_fleet_group_flags",
            "x4_research_manage",
            "x4_ship_deploy_object",
            "x4_batch_fleet_order",
            "x4_batch_rename",
            "x4_batch_station_policy",
            "x4_station_project",
            "x4_shipyard_quote",
            "x4_trade_execute",
            "x4_sector_tactical_snapshot",
            "x4_order_capabilities",
        ):
            assert expected in tools

        r1 = await bridge.request("give_order", {"ship_id": "101", "order_id": "MoveWait"}, object_id="101")
        assert r1["verified"] is True
        r2 = await bridge.request("manage_orders", {"ship_id": "101", "action": "remove", "order_idx": 1}, object_id="101")
        assert r2["after_count"] == 0
        r3 = await bridge.request("fleet_rename", {"object_id": "101", "name": "Scout Alpha"}, object_id="101")
        assert r3["name"] == "Scout Alpha"
        r4 = await bridge.request("get_station_economy", {"station_id": "202"}, object_id="202")
        assert r4["account"]["money"] == 5000
        r5 = await bridge.request(
            "station_transfer_funds",
            {"station_id": "202", "amount": 1000, "direction": "to_station"},
            object_id="202",
            operation_id="op-tx-1",
        )
        assert r5["verified"] is True
        r5_replay = await bridge.request(
            "station_transfer_funds",
            {"station_id": "202", "amount": 1000, "direction": "to_station"},
            object_id="202",
            operation_id="op-tx-1",
        )
        assert r5_replay["idempotent_replay"] is True
        r6 = await bridge.request("market_scan", {"ware": "energycells"})
        assert r6["count"] == 1
        r7 = await bridge.request("list_rules", {})
        assert r7["counts"]["trade_rules"] == 1
    finally:
        srv._bridge = None
        game_task.cancel()
        await bridge.stop()
