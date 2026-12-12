"""Local HTTP MCP server for X4 Corp.

Two sockets are involved:

* ``127.0.0.1:8765`` - TCP NDJSON, the X4 mod is the client (bridge.py).
* ``127.0.0.1:8766`` - Streamable HTTP MCP endpoint for agent clients.

Only loopback Host/Origin values are accepted by the MCP transport.
"""

from __future__ import annotations

import asyncio
import contextlib
import hashlib
import json
import math
import os
import time
from uuid import uuid4
from collections.abc import AsyncIterator
from typing import Any

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from mcp.server.transport_security import TransportSecuritySettings
from pydantic import StrictInt

from . import compact
from . import strategy
from . import mods as mods_parser
from . import plans as plans_builder
from .bridge import (
    BridgeError,
    BridgeNotConnected,
    BridgeRequestError,
    BridgeTimeout,
    X4BridgeServer,
)

BRIDGE_HOST = os.environ.get("X4CORP_BRIDGE_HOST", "127.0.0.1")
BRIDGE_PORT = int(os.environ.get("X4CORP_BRIDGE_PORT", "8765"))
MCP_HOST = os.environ.get("X4CORP_MCP_HOST", "127.0.0.1")
MCP_PORT = int(os.environ.get("X4CORP_MCP_PORT", "8766"))
MCP_PROFILE = os.environ.get("X4CORP_PROFILE", "full").lower().strip()
AUDIT_PATH = os.environ.get("X4CORP_AUDIT_LOG") or None

CORE_TOOLS = frozenset({
    "x4_brief",
    "x4_list_fleets",
    "x4_list_stations",
    "x4_ship_get_orders",
    "x4_ship_give_order",
    "x4_ship_manage_orders",
    "x4_fleet_assign",
    "x4_get_station_economy",
    "x4_station_set_ware_policy",
    "x4_station_transfer_funds",
    "x4_market_scan",
    "x4_trade_execute",
    "x4_sector_tactical_snapshot",
    "x4_order_capabilities",
    "x4_catalog_search",
    "x4_batch_fleet_order",
})

_bridge: X4BridgeServer | None = None
OPPORTUNITY_TTL = 12.0
_catalog_cache: dict[str, Any] = {"at": 0.0, "data": None, "error": None}
_mods_cache: dict[str, Any] = {"at": 0.0, "data": None}
CATALOG_TTL = 300.0
MODS_TTL = 30.0


def get_bridge() -> X4BridgeServer:
    if _bridge is None:
        raise BridgeNotConnected("bridge is not running")
    return _bridge


def _tool_error(exc: Exception) -> ToolError | RuntimeError:
    if isinstance(exc, BridgeRequestError) and isinstance(exc.result, dict):
        fields = ("build_task_id", "payment", "estimated_price", "budget", "requested", "free", "capacity",
                  "order_idx", "station_id", "plot_reserved", "plan_status", "funded", "funding_requested",
                  "plot", "equip_status", "price", "transferred_amount")
        details = {key: exc.result[key] for key in fields if key in exc.result}
        if details:
            hint = "; check existing task before retrying" if "build_task_id" in details else ""
            return ToolError(f"{exc}: {compact.compact_json(details)}{hint}")
    if isinstance(exc, (BridgeNotConnected, BridgeTimeout, BridgeRequestError, BridgeError)):
        return ToolError(str(exc))
    return RuntimeError(f"{type(exc).__name__}: {exc}")


def _component_id(value: str, name: str) -> str:
    text = value.strip()
    raw = text.removeprefix("ID:").strip()
    if raw.startswith("[") and raw.endswith("]"):
        raw = raw[1:-1].strip()
    try:
        number = int(raw, 16 if raw.lower().startswith("0x") else 10)
    except ValueError:
        number = 0
    if not 0 < number < 2**64 or not raw.isascii() or not raw.isalnum():
        raise ToolError(f"{name} must be a non-zero 64-bit component ID")
    return str(number)


async def _call(
    method: str,
    params: dict[str, Any] | None = None,
    timeout: float = 15.0,
    object_id: str | int | None = None,
    operation_id: str | None = None,
) -> Any:
    try:
        return await get_bridge().request(
            method, params, timeout=timeout, object_id=object_id, operation_id=operation_id
        )
    except Exception as exc:  # noqa: BLE001 - surfaced to the MCP client
        raise _tool_error(exc) from exc


async def _catalog(force: bool = False) -> dict[str, Any]:
    now = time.monotonic()
    if (
        not force
        and _catalog_cache["data"] is not None
        and now - _catalog_cache["at"] < CATALOG_TTL
    ):
        return _catalog_cache["data"]
    data = await _call("catalog", {"limit": 5000}, timeout=30.0)
    if isinstance(data, dict) and data.get("ok") is False:
        raise RuntimeError(str(data.get("error")))
    if isinstance(data, dict) and isinstance(data.get("catalog"), dict):
        data = data["catalog"]
    _catalog_cache.update({"at": now, "data": data, "error": None})
    return data


def _mods_summary() -> dict[str, Any]:
    now = time.monotonic()
    if (
        _mods_cache["data"] is not None
        and now - _mods_cache["at"] < MODS_TTL
    ):
        data = _mods_cache["data"]
    else:
        data = mods_parser.inspect_mods()
        _mods_cache.update({"at": now, "data": data})
    return {
        "count": data.get("count", 0),
        "ids": [ext.get("id") for ext in data.get("extensions", [])],
        "missing_dependencies": data.get("missing_dependencies", []),
        "debug_errors": (data.get("debuglog") or {}).get("error_count", 0),
    }


def _item_id(operation_id: str, method: str, *values: Any) -> str:
    digest = hashlib.sha256(json.dumps(values, sort_keys=True).encode()).hexdigest()
    return f"{operation_id}:{method}:{digest}"


def build_server(profile: str | None = None) -> MCPServer:
    active_profile = (profile or MCP_PROFILE or "full").lower().strip()
    if active_profile not in {"full", "core"}:
        raise ValueError("profile must be full or core")

    @contextlib.asynccontextmanager
    async def lifespan(_server: MCPServer) -> AsyncIterator[dict[str, Any]]:
        global _bridge
        bridge = X4BridgeServer(
            host=BRIDGE_HOST,
            port=BRIDGE_PORT,
            analytics_path=os.environ.get("X4CORP_ANALYTICS_PATH", "~/.local/state/x4-corp-mcp/analytics.json"),
            audit_path=AUDIT_PATH,
            max_line_bytes=8 * 1024 * 1024,  # native X4B_MAX_TX, including market snapshots
        )
        await bridge.start()
        _bridge = bridge
        monitor = asyncio.create_task(bridge.monitor())
        try:
            yield {"bridge": bridge}
        finally:
            monitor.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await monitor
            _bridge = None
            await bridge.stop()

    mcp = MCPServer(
        name="x4-corp-mcp",
        version="0.1.0",
        instructions=(
            "X4: Foundations 9.00+ corporation MCP. Start with x4_brief; fetch details by ID. "
            "Requires x4corp mod and Protected UI Mode off."
        ),
        lifespan=lifespan,
    )

    brief_cache = {}
    opportunities = {}
    snapshot_lock = asyncio.Lock()

    async def opportunity(mode, known_only, wares, *, fresh=False):
        bridge = get_bridge()
        key = (bridge, bridge.generation, mode, known_only, tuple(sorted(set(wares or []))))
        async with snapshot_lock:
            hit = opportunities.get(key)
            if not fresh and hit and time.monotonic() - hit[0] < OPPORTUNITY_TTL:
                return hit[1]
            args = dict(mode=mode, known_only=known_only, wares=list(key[-1]))
            # The Lua snapshot only includes ships and ware transport types with role.
            if mode in ("trade", "mining"):
                args["role"] = "mine" if mode == "mining" else "trade"
            data = await _call("opportunity_snapshot", args, 45)
            if len(opportunities) >= 8:
                opportunities.pop(next(iter(opportunities)))
            if not fresh and data.get("ok", True) and "sectors" in data:
                opportunities[key] = time.monotonic(), data
            elif fresh:
                opportunities.pop(key, None)
            return data

    @mcp.tool()
    async def x4_brief(since: int | None = None, limit: int = 5) -> dict[str, Any]:
        """Compact corporation snapshot (money, counts, top ships/stations, events). Pass since for delta."""
        bridge = get_bridge()
        bstat = bridge.status()
        connected = bool(bstat.get("connected"))
        ticking = bool(bstat.get("ticking"))
        if not connected or not ticking:
            return {
                "ok": False,
                "connected": connected,
                "ticking": ticking,
                "last_error": bstat.get("last_error"),
            }

        lim = max(1, min(int(limit), 25))
        ev_since = int(since) if since is not None else 0
        ev_res = bridge.events(limit=lim, since=ev_since)
        events_raw = ev_res.get("events") if isinstance(ev_res, dict) else []
        next_since = ev_res.get("next_since", ev_since) if isinstance(ev_res, dict) else ev_since

        session = (bridge, bridge.generation)
        ov_raw, fleets_raw, stations_raw = await asyncio.gather(
            _call("empire_overview", timeout=10.0),
            _call("list_fleets", {"limit": lim}, timeout=15.0),
            _call("list_stations", {"limit": lim}, timeout=15.0),
        )
        ov = ov_raw.get("overview") if isinstance(ov_raw, dict) and isinstance(ov_raw.get("overview"), dict) else (ov_raw if isinstance(ov_raw, dict) else {})

        fleets_c = compact.compact_fleets(fleets_raw, limit=lim, detail="compact")
        stations_c = compact.compact_stations(stations_raw, limit=lim, detail="compact")

        compact_events = []
        if isinstance(events_raw, list):
            for e in events_raw[:lim]:
                if isinstance(e, dict):
                    compact_events.append({
                        "seq": e.get("seq"),
                        "name": e.get("name"),
                        "t": e.get("game_time"),
                    })

        payload: dict[str, Any] = {
            "ok": True,
            "connected": True,
            "ticking": True,
            "game_time": ov.get("game_time"),
            "money": ov.get("money"),
            "counts": {
                "ships": ov.get("ships", 0),
                "stations": ov.get("stations", 0),
                "builds": ov.get("ship_build_tasks", 0),
                "alerts": ov.get("alerts", 0),
            },
            "ships": fleets_c.get("ships", []) if isinstance(fleets_c, dict) else [],
            "stations": stations_c.get("stations", []) if isinstance(stations_c, dict) else [],
            "events": compact_events,
            "pnl": bridge.analytics.brief(),
            "alerts": bridge.watchdog.alerts(lim),
            "next_since": next_since,
        }
        fp = compact.brief_fingerprint(payload)
        previous = brief_cache.get(lim)
        brief_cache[lim] = (session, fp, next_since)

        if since is not None and previous == (session, fp, since) and not compact_events:
            return {
                "ok": True,
                "unchanged": True,
                "pnl": payload["pnl"],
                "alerts": payload["alerts"],
                "game_time": payload["game_time"],
                "next_since": next_since,
            }
        return payload

    @mcp.tool()
    async def x4_profit_report(window_minutes: int = 60, top: int = 10) -> dict[str, Any]:
        """Windowed sale revenue, net trade flows, ROI and sampled balance rate (host minutes)."""
        if not 1 <= window_minutes <= 43200 or not 1 <= top <= 100:
            raise ToolError("window_minutes must be 1..43200 and top 1..100")
        return get_bridge().analytics.report(window_minutes, top)

    @mcp.tool()
    async def x4_watchdog_config(
        enabled: bool | None = None, auto_flee_civilians: bool | None = None,
        idle_threshold_minutes: int | None = None, low_budget_ratio: float | None = None,
        qrf_commander_id: str | None = None,
    ) -> dict[str, Any]:
        """Read or update monitoring. Opt into Flee or QRF ProtectPosition; empty commander ID disables QRF."""
        if idle_threshold_minutes is not None and not 1 <= idle_threshold_minutes <= 43200:
            raise ToolError("idle_threshold_minutes must be 1..43200")
        if low_budget_ratio is not None and not 0 <= low_budget_ratio <= 1:
            raise ToolError("low_budget_ratio must be 0..1")
        watch = get_bridge().watchdog
        if qrf_commander_id is not None:
            watch.set_commander(_component_id(qrf_commander_id, "qrf_commander_id") if qrf_commander_id else None)
        changes = dict(enabled=enabled, auto_flee_civilians=auto_flee_civilians,
                       idle_threshold_minutes=idle_threshold_minutes, low_budget_ratio=low_budget_ratio)
        watch.config.update({k: v for k, v in changes.items() if v is not None})
        if enabled is False:
            watch.reset()
        elif auto_flee_civilians is False:
            for task in watch.tasks:
                if task is not watch.qrf_task:
                    task.cancel()
        return {**watch.config, "alerts": watch.alerts(25)}

    treasury_lock = asyncio.Lock()

    @mcp.tool()
    async def x4_treasury_rebalance(
        target_ratio: float = 1.0, sweep_above_ratio: float = 1.5,
        min_player_reserve: float = 1_000_000.0, execute: bool = False, operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Preview sweeps then poorest-first station funding. execute=true transfers whole credits."""
        if not (0 < target_ratio <= sweep_above_ratio < math.inf and 0 <= min_player_reserve < math.inf):
            raise ToolError("require finite 0 < target_ratio <= sweep_above_ratio and nonnegative reserve")
        async with treasury_lock:
            snap = await _call("monitor_snapshot", timeout=30)
            result = strategy.treasury_rebalance(snap, target_ratio, sweep_above_ratio, min_player_reserve)
            result["execute"] = execute
            if execute:
                operation_id = operation_id or uuid4().hex
                result["operation_id"] = operation_id
                targets = {r["station_id"]: r.get("target") for r in result["stations"]}
                cash = result["player_balance"]
                for item in result["plan"]:
                    sid = item["station_id"]
                    sweep = item["direction"] == "to_player"
                    if not sweep and cash - item["amount"] < min_player_reserve:
                        item.update(verified=False, error="insufficient confirmed funds")
                        continue
                    try:
                        payload = {**item, "target": targets[sid], "min_player_reserve": min_player_reserve}
                        res = await _call("station_transfer_funds", payload, 20, object_id=sid,
                                          operation_id=_item_id(operation_id, "treasury_rebalance", payload))
                        item["verified"] = res.get("verified", False)
                        if item["verified"]:
                            delta = item["amount"] if sweep else -item["amount"]
                            cash = res.get("after", {}).get("player", cash + delta)
                        else:
                            item["error"] = res.get("error", "unconfirmed transfer")
                    except (ToolError, RuntimeError) as exc:
                        item.update(verified=False, error=str(exc))
            return result

    @mcp.tool()
    async def x4_auto_deploy_fleet(
        role: str = "mine", max_jumps: int = 1, only_idle: bool = True,
        ship_ids: list[str] | None = None, execute: bool = False, operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Plan independent miners or traders on known routes. execute=true changes default behaviours."""
        if role not in ("mine", "trade") or not 0 <= max_jumps <= 100:
            raise ToolError("use mine/trade and max_jumps 0..100")
        if ship_ids is not None:
            ship_ids = [_component_id(i, "ship_id") for i in ship_ids]
        wares = [w for group in strategy.MINER_WARES.values() for w in group] if role == "mine" else []
        snap = await opportunity("mining" if role == "mine" else "trade", True, wares, fresh=execute)
        if "ships" not in snap:
            raise ToolError("update the x4corp UI extension for fleet deployment")
        result = strategy.auto_deploy_fleet(snap, role, max_jumps, only_idle, ship_ids)
        result["execute"] = execute
        if execute:
            operation_id = operation_id or uuid4().hex
            result["operation_id"] = operation_id
            slots = asyncio.Semaphore(8)

            async def deploy(item):
                sid = item["ship_id"]
                payload = dict(ship_id=sid, order_id=item["order_id"], params=item["params"],
                               is_default=True, enable=True, auto_deploy=True, only_idle=only_idle)
                try:
                    async with slots:
                        res = await _call("give_order", payload, 20, object_id=sid,
                                          operation_id=_item_id(operation_id, "auto_deploy_fleet", payload))
                    item["verified"] = res.get("verified", False)
                    if not item["verified"]:
                        item["error"] = res.get("error", "unconfirmed order")
                except (ToolError, RuntimeError) as exc:
                    item.update(verified=False, error=str(exc))

            await asyncio.gather(*(deploy(item) for item in result["plan"]))
        return result

    @mcp.tool()
    async def x4_factory_advisor(
        sector_id: str | None = None, max_jumps: int = 3, wares: list[str] | None = None, top: int = 8,
        mode: str = "market", shipyard_tier: str = "medium",
        module_targets: dict[str, StrictInt] | None = None, sell_per_hour: dict[str, float] | None = None,
        ships_per_hour: dict[str, float] | None = None, factory_sunlight: float | str = 1.0,
        energy_site_sunlight: float | str | None = None, imports_per_hour: dict[str, float] | None = None,
        workforce: bool = True, miner_cargo_m3: dict[str, float] | None = None,
        miner_trip_min: float = 30, freighter_cargo_m3: float = 30000, freighter_trip_min: float = 40,
        buffer_hours: float = 3,
    ) -> dict[str, Any]:
        """Rank market demand, or mode=terran: offline closed loop (none/medium/mega shipyard tier).
        Use sunlight like '13%' and optional '714%' for a separate energy site. Add docks to station lists.
        """
        if mode == "terran":
            return strategy.terran_economy_blueprint(
                shipyard_tier=shipyard_tier, module_targets=module_targets, sell_per_hour=sell_per_hour,
                ships_per_hour=ships_per_hour, factory_sunlight=factory_sunlight,
                energy_site_sunlight=energy_site_sunlight, imports_per_hour=imports_per_hour,
                workforce=workforce, miner_cargo_m3=miner_cargo_m3, miner_trip_min=miner_trip_min,
                freighter_cargo_m3=freighter_cargo_m3, freighter_trip_min=freighter_trip_min,
                buffer_hours=buffer_hours,
            )
        if mode != "market":
            raise ToolError("mode must be market or terran")
        if not 0 <= max_jumps <= 100 or not 1 <= top <= 100:
            raise ToolError("max_jumps must be 0..100 and top 1..100")
        if sector_id is not None:
            sector_id = _component_id(sector_id, "sector_id")
        snap = await opportunity("trade", True, wares)
        return strategy.factory_advisor(snap, sector_id, max_jumps, wares, top)

    @mcp.tool()
    async def x4_find_opportunities(
        mode: str = "all", wares: list[str] | None = None, max_jumps: int = 2,
        known_only: bool = True, limit: int = 10,
    ) -> dict[str, Any]:
        """Rank mining and/or trade routes by potential Cr per leg. Volume is in ware units."""
        if mode not in ("all", "mining", "trade") or not 0 <= max_jumps <= 100 or not 1 <= limit <= 100:
            raise ToolError("use all/mining/trade, max_jumps 0..100, limit 1..100")
        snap = await opportunity(mode, known_only, wares)
        return strategy.opportunities(snap, mode, wares, max_jumps, known_only, limit)

    @mcp.tool()
    async def x4_scout_plan(
        action: str, sector_id: str | None = None, ship_ids: list[str] | None = None,
        deployable: str | None = None, max_targets: int = 10, execute: bool = False, operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Plan satellites/probes in player or specified sector, or gates across known sectors.
        Defaults to free scouts. Only execute=true appends orders; inspect partial failures before retrying.
        """
        if action not in ("satellites", "probes", "gates") or not 1 <= max_targets <= 100:
            raise ToolError("use satellites/probes/gates and max_targets 1..100")
        args: dict[str, Any] = {"action": action}
        if sector_id is not None:
            args["sector_id"] = _component_id(sector_id, "sector_id")
        if ship_ids is not None:
            args["ship_ids"] = [_component_id(i, "ship_id") for i in ship_ids]
        snap = await _call("scout_snapshot", args, 30)
        result = strategy.scout(snap, action, deployable, max_targets)
        result["execute"] = execute
        if execute:
            operation_id = operation_id or uuid4().hex
            result["operation_id"] = operation_id
            for item in result["plan"]:
                try:
                    if action == "gates":
                        res = await x4_ship_give_order(item["ship_id"], "MoveWait", {"gate": item["gate"]},
                                                       operation_id=_item_id(operation_id, "gate", item))
                    else:
                        res = await x4_ship_deploy_object(**item, operation_id=_item_id(operation_id, "deploy", item))
                    item["verified"] = res.get("verified", False)
                    item["order_idx"] = res.get("order_idx")
                    if not item["verified"]:
                        break
                except (ToolError, RuntimeError) as exc:
                    item.update(verified=False, error=str(exc))
                    break
        return result

    @mcp.tool()
    async def x4_find_best_crew(
        role: str = "manager", min_stars: float = 0.0, limit: int = 10, include_assigned: bool = True,
    ) -> dict[str, Any]:
        """Rank manager/pilot/service/marine candidates. Only entity_id is valid for assign_crew_post."""
        if role not in ("manager", "pilot", "service", "marine") or not 0 <= min_stars <= 5 or not 1 <= limit <= 100:
            raise ToolError("use manager/pilot/service/marine, min_stars 0..5, limit 1..100")
        return await _call("best_crew", dict(role=role, min_stars=min_stars, limit=limit,
                                             include_assigned=include_assigned), 30)

    @mcp.tool()
    async def x4_blueprint_tracker(
        faction: str = "", category: str = "modules", target_macros: list[str] | None = None,
    ) -> dict[str, Any]:
        """Blueprint catalogue: modules/ships/equipment/all. Remaining credits = funding shortfall."""
        if category not in ("modules", "ships", "equipment", "all"):
            raise ToolError("category must be modules, ships, equipment or all")
        snap = await _call("blueprint_snapshot", dict(faction=faction, category=category), 30)
        rates = get_bridge().analytics.brief()["cr_per_hour"]
        rate = rates["balance"] if rates["balance"] is not None else rates["trades"]
        return strategy.blueprints(snap, target_macros, rate)

    @mcp.tool()
    async def x4_status() -> dict[str, Any]:
        """Return bridge health, ticking, game time/version and mod summary."""
        bridge = get_bridge()
        status = bridge.status()
        game_status: Any = None
        game_error: str | None = None
        if status.get("connected") and status.get("ticking"):
            try:
                game_status = await bridge.request("status", timeout=5.0)
            except (BridgeError, asyncio.TimeoutError) as exc:
                game_error = f"{type(exc).__name__}: {exc}"
        mods_summary: dict[str, Any] | None = None
        mods_error: str | None = None
        try:
            mods_summary = _mods_summary()
        except Exception as exc:  # noqa: BLE001 - status must not fail on disk issues
            mods_error = f"{type(exc).__name__}: {exc}"
        return {
            "bridge": status,
            "game": game_status,
            "game_error": game_error,
            "mods": mods_summary,
            "mods_error": mods_error,
        }

    @mcp.tool()
    async def x4_ping() -> dict[str, Any]:
        """Round-trip a ping through the Lua bridge and report game time."""
        return await _call("ping", timeout=5.0)

    @mcp.tool()
    async def x4_empire_overview() -> dict[str, Any]:
        """Player money, ship/station/build counts and active alert count."""
        result = await _call("empire_overview")
        if isinstance(result, dict) and result.get("ok") is False:
            raise RuntimeError(str(result.get("error")))
        return result

    @mcp.tool()
    async def x4_list_fleets(limit: int = 25, detail: str = "compact") -> dict[str, Any]:
        """List ships with orders, pilot, stored drones, default failure and commander station budget/range."""
        limit = max(1, min(int(limit), 1000))
        result = await _call("list_fleets", {"limit": limit}, timeout=30.0)
        if isinstance(result, dict) and result.get("ok") is False:
            raise RuntimeError(str(result.get("error")))
        return compact.compact_fleets(result, limit=limit, detail=detail)

    @mcp.tool()
    async def x4_list_stations(limit: int = 25, detail: str = "compact") -> dict[str, Any]:
        """List stations with manager stars, jump ceiling, balance, recommended budget and drones."""
        limit = max(1, min(int(limit), 1000))
        result = await _call("list_stations", {"limit": limit}, timeout=30.0)
        if isinstance(result, dict) and result.get("ok") is False:
            raise RuntimeError(str(result.get("error")))
        return compact.compact_stations(result, limit=limit, detail=detail)

    @mcp.tool()
    async def x4_catalog_search(
        query: str = "",
        kind: str = "all",
        limit: int = 15,
    ) -> dict[str, Any]:
        """Search the live catalog: orders, wares, factions and sectors.

        ``kind`` is one of all/orders/wares/factions/sectors.
        """
        kind = kind.lower().strip()
        if kind not in {"all", "orders", "wares", "factions", "sectors"}:
            raise ValueError("kind must be all, orders, wares, factions or sectors")
        limit = max(1, min(int(limit), 500))
        needle = query.lower().strip()
        catalog = await _catalog()

        def matches(text: Any) -> bool:
            return needle in str(text).lower()

        result: dict[str, Any] = {
            "query": query,
            "kind": kind,
            "orders": [],
            "wares": [],
            "factions": [],
            "sectors": [],
        }
        if kind in {"all", "orders"}:
            for item in (catalog.get("orders") or {}).get("items", []):
                haystack = " ".join(
                    str(item.get(k, ""))
                    for k in ("id", "name", "category", "categoryname", "description")
                )
                if matches(haystack):
                    result["orders"].append(item)
                    if len(result["orders"]) >= limit:
                        break
        if kind in {"all", "wares"}:
            for ware in (catalog.get("wares") or {}).get("items", []):
                if matches(ware):
                    result["wares"].append(ware)
                    if len(result["wares"]) >= limit:
                        break
        if kind in {"all", "factions"}:
            for faction in (catalog.get("factions") or {}).get("items", []):
                if matches(faction):
                    result["factions"].append(faction)
                    if len(result["factions"]) >= limit:
                        break
        if kind in {"all", "sectors"}:
            for sector in (catalog.get("sectors") or {}).get("items", []):
                haystack = (
                    f"{sector.get('id', '')} {sector.get('name', '')}"
                    if isinstance(sector, dict)
                    else sector
                )
                if matches(haystack):
                    result["sectors"].append(sector)
                    if len(result["sectors"]) >= limit:
                        break
        result["counts"] = {k: len(v) for k, v in result.items() if isinstance(v, list)}
        return result

    @mcp.tool()
    async def x4_get_events(
        limit: int = 50,
        since: int = 0,
        name: str | None = None,
    ) -> dict[str, Any]:
        """Read the ring buffer of MD events (attacks, losses, trades, builds)."""
        return get_bridge().events(limit=limit, since=since, name=name)

    @mcp.tool()
    async def x4_mods_inspect(
        game_dir: str | None = None,
        debuglog: str | None = None,
    ) -> dict[str, Any]:
        """Inspect extensions/*/content.xml and the tail of debuglog.txt."""
        return mods_parser.inspect_mods(game_dir, debuglog=debuglog)

    @mcp.tool()
    async def x4_ship_get_orders(ship_id: str, detail: str = "compact") -> dict[str, Any]:
        """Inspect orders, failures, drones and deployables (items by macro, ware mapping, queued reservations, free slots)."""
        ship_id = _component_id(ship_id, "ship_id")
        res = await _call("get_orders", {"ship_id": ship_id}, object_id=ship_id)
        return compact.compact_orders(res, detail=detail)

    @mcp.tool()
    async def x4_ship_give_order(
        ship_id: str,
        order_id: str,
        params: dict[str, Any] | None = None,
        is_default: bool = False,
        enable: bool = True,
        operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Issue any vanilla or modded order to a ship with pre-check and read-after-write verification.

        ``params`` maps order parameter names (from ``x4_ship_get_orders`` / ``GetOrderParams``)
        or 1-based indices to values. Component/sector IDs and ``{sector, x, y, z}`` positions
        are converted automatically. MoveWait (alias MoveTo) takes destination={sector,x,y,z}
        in metres OR gate=<entry ID> for unknown routes. Explore takes destination or
        targetspace=<sector/gate ID>, radius 0..350000 m. DeployObjectAtPosition:
        destination, objectstodeploy=[macro], amountstodeploy=[1]. Use enabled queued
        orders for gate, targetspace and deployment.
        """
        if not str(ship_id).strip() or not str(order_id).strip():
            raise ToolError("ship_id and order_id must be non-empty")
        ship_id = _component_id(ship_id, "ship_id")
        payload: dict[str, Any] = {
            "ship_id": str(ship_id).strip(),
            "order_id": str(order_id).strip(),
            "is_default": bool(is_default),
            "enable": bool(enable),
        }
        if params:
            payload["params"] = params
        return await _call("give_order", payload, timeout=20.0, object_id=ship_id, operation_id=operation_id)

    @mcp.tool()
    async def x4_ship_manage_orders(
        ship_id: str,
        action: str,
        order_idx: int | None = None,
        loop: bool | None = None,
    ) -> dict[str, Any]:
        """Remove/enable by 1-based order_idx, remove_all, or set_loop (loop=false resets; default start 0)."""
        act = action.lower().strip()
        if act not in {"remove", "remove_all", "set_loop", "enable"}:
            raise ToolError("action must be remove, remove_all, set_loop or enable")
        ship_id = _component_id(ship_id, "ship_id")
        if act in {"remove", "enable"} and (order_idx is None or order_idx < 1):
            raise ToolError("a positive order_idx is required for remove/enable")
        payload: dict[str, Any] = {"ship_id": str(ship_id).strip(), "action": act}
        if order_idx is not None:
            payload["order_idx"] = int(order_idx)
        if loop is not None:
            payload["loop"] = bool(loop)
        return await _call("manage_orders", payload, timeout=20.0, object_id=ship_id)

    @mcp.tool()
    async def x4_fleet_assign(
        ship_id: str,
        commander_id: str | None = None,
        assignment: str | None = None,
        group: int | None = None,
        dock_at_commander: bool | None = None,
        remove_commander: bool = False,
    ) -> dict[str, Any]:
        """Assign/remove a ship's commander or update a subordinate group's assignment/docking."""
        if not str(ship_id).strip():
            raise ValueError("ship_id must be non-empty")
        payload: dict[str, Any] = {
            "ship_id": str(ship_id).strip(),
            "remove_commander": bool(remove_commander),
        }
        if commander_id is not None:
            payload["commander_id"] = str(commander_id).strip()
        if assignment is not None:
            payload["assignment"] = str(assignment).strip()
        if group is not None:
            payload["group"] = int(group)
        if dock_at_commander is not None:
            payload["dock_at_commander"] = bool(dock_at_commander)
        return await _call("fleet_assign", payload, timeout=20.0, object_id=ship_id)

    @mcp.tool()
    async def x4_fleet_rename(object_id: str, name: str) -> dict[str, Any]:
        """Rename any player ship or station with read-after-write verification."""
        if not str(object_id).strip() or not name.strip():
            raise ValueError("object_id and non-empty name are required")
        return await _call(
            "fleet_rename",
            {"object_id": str(object_id).strip(), "name": name.strip()},
            timeout=15.0,
            object_id=object_id,
        )

    @mcp.tool()
    async def x4_trigger_autosave() -> dict[str, Any]:
        """Trigger an in-game autosave (safety net before large fleet/economic batches)."""
        return await _call("trigger_autosave", {}, timeout=15.0)

    @mcp.tool()
    async def x4_get_station_economy(station_id: str, detail: str = "compact") -> dict[str, Any]:
        """Inspect account, recommended budget, manager range, drones and ware policies (compact/full)."""
        if not str(station_id).strip():
            raise ValueError("station_id must be non-empty")
        res = await _call(
            "get_station_economy",
            {"station_id": str(station_id).strip()},
            timeout=20.0,
            object_id=station_id,
        )
        return compact.compact_station_economy(res, detail=detail)

    @mcp.tool()
    async def x4_station_set_ware_policy(
        station_id: str,
        ware: str,
        buyable: bool | None = None,
        sellable: bool | None = None,
        buy_price: int | None = None,
        sell_price: int | None = None,
        clear_buy_price: bool = False,
        clear_sell_price: bool = False,
        stock_limit: int | None = None,
        clear_stock_limit: bool = False,
        trade_rule_id: int | None = None,
        trade_rule_type: str = "buy",
    ) -> dict[str, Any]:
        """Configure a station's buy/sell flags, price overrides, stock limit or trade rule for a ware."""
        if not str(station_id).strip() or not ware.strip():
            raise ValueError("station_id and ware are required")
        payload: dict[str, Any] = {
            "station_id": str(station_id).strip(),
            "ware": ware.strip(),
            "clear_buy_price": bool(clear_buy_price),
            "clear_sell_price": bool(clear_sell_price),
            "clear_stock_limit": bool(clear_stock_limit),
            "trade_rule_type": trade_rule_type.strip(),
        }
        if buyable is not None:
            payload["buyable"] = bool(buyable)
        if sellable is not None:
            payload["sellable"] = bool(sellable)
        if buy_price is not None:
            payload["buy_price"] = int(buy_price)
        if sell_price is not None:
            payload["sell_price"] = int(sell_price)
        if stock_limit is not None:
            payload["stock_limit"] = int(stock_limit)
        if trade_rule_id is not None:
            payload["trade_rule_id"] = int(trade_rule_id)
        return await _call("station_set_ware_policy", payload, timeout=20.0, object_id=station_id)

    @mcp.tool()
    async def x4_station_transfer_funds(
        station_id: str,
        amount: int,
        direction: str = "to_station",
        operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Transfer credits between player account and a station (direction: to_station or to_player).

        Pass ``operation_id`` for idempotency across retries.
        """
        if not str(station_id).strip() or int(amount) <= 0:
            raise ValueError("station_id and positive amount are required")
        d = direction.lower().strip()
        if d not in {"to_station", "to_player"}:
            raise ValueError("direction must be to_station or to_player")
        return await _call(
            "station_transfer_funds",
            {"station_id": str(station_id).strip(), "amount": int(amount), "direction": d},
            timeout=20.0,
            object_id=station_id,
            operation_id=operation_id,
        )

    @mcp.tool()
    async def x4_station_set_budget(
        station_id: str,
        min_budget: int | None = None,
        max_budget: int | None = None,
    ) -> dict[str, Any]:
        """Set a station's minimum and/or maximum operating budget."""
        if not str(station_id).strip():
            raise ValueError("station_id is required")
        payload: dict[str, Any] = {"station_id": str(station_id).strip()}
        if min_budget is not None:
            payload["min_budget"] = int(min_budget)
        if max_budget is not None:
            payload["max_budget"] = int(max_budget)
        return await _call("station_set_budget", payload, timeout=20.0, object_id=station_id)

    @mcp.tool()
    async def x4_market_scan(
        ware: str | None = None,
        sector: str | None = None,
        offer_type: str = "all",
        limit: int = 10,
        detail: str = "compact",
    ) -> dict[str, Any]:
        """Scan top trade offers filtered by ware, sector and buy/sell (detail: compact or full)."""
        ot = offer_type.lower().strip()
        if ot not in {"all", "buy", "sell"}:
            raise ValueError("offer_type must be all, buy or sell")
        lim = max(1, min(int(limit), 500))
        fetch_lim = max(lim, 50) if detail == "compact" else lim
        payload: dict[str, Any] = {"offer_type": ot, "limit": fetch_lim}
        if ware:
            payload["ware"] = ware.strip()
        if sector:
            payload["sector"] = sector.strip()
        res = await _call("market_scan", payload, timeout=20.0)
        return compact.compact_market_scan(res, limit=lim, detail=detail)

    @mcp.tool()
    async def x4_list_rules() -> dict[str, Any]:
        """List all player trade rules, blacklists and fight rules with details."""
        return await _call("list_rules_detail", {}, timeout=15.0)

    # ------------------------------------------------- Pack A: Rules & Intel
    @mcp.tool()
    async def x4_manage_trade_rule(
        action: str,
        name: str | None = None,
        factions: list[str] | None = None,
        is_whitelist: bool = False,
        rule_id: int | None = None,
        set_default_for: str | None = None,
        enabled: bool = True,
    ) -> dict[str, Any]:
        """Create, update, remove or set default trade rules (action: create/update/remove/set_default)."""
        act = action.lower().strip()
        if act not in {"create", "update", "remove", "set_default"}:
            raise ValueError("action must be create, update, remove or set_default")
        payload: dict[str, Any] = {
            "action": act,
            "is_whitelist": bool(is_whitelist),
            "enabled": bool(enabled),
        }
        if name is not None:
            payload["name"] = name
        if factions is not None:
            payload["factions"] = list(factions)
        if rule_id is not None:
            payload["rule_id"] = int(rule_id)
        if set_default_for is not None:
            payload["set_default_for"] = set_default_for
        return await _call("manage_trade_rule", payload, timeout=15.0)

    @mcp.tool()
    async def x4_manage_blacklist(
        action: str,
        name: str | None = None,
        list_type: str = "sectortravel",
        factions: list[str] | None = None,
        macros: list[str] | None = None,
        use_faction_whitelist: bool = False,
        use_macro_whitelist: bool = False,
        relation: str = "enemy",
        hazardous: bool = True,
        blacklist_id: int | None = None,
        default_group: str = "civilian",
        enabled: bool = True,
    ) -> dict[str, Any]:
        """Create, update, remove or set default sector/activity blacklists."""
        act = action.lower().strip()
        if act not in {"create", "update", "remove", "set_default"}:
            raise ValueError("action must be create, update, remove or set_default")
        payload: dict[str, Any] = {
            "action": act,
            "list_type": list_type,
            "use_faction_whitelist": bool(use_faction_whitelist),
            "use_macro_whitelist": bool(use_macro_whitelist),
            "relation": relation,
            "hazardous": bool(hazardous),
            "default_group": default_group,
            "enabled": bool(enabled),
        }
        if name is not None:
            payload["name"] = name
        if factions is not None:
            payload["factions"] = list(factions)
        if macros is not None:
            payload["macros"] = list(macros)
        if blacklist_id is not None:
            payload["blacklist_id"] = int(blacklist_id)
        return await _call("manage_blacklist", payload, timeout=15.0)

    @mcp.tool()
    async def x4_assign_object_rules(
        object_id: str,
        blacklist_id: int | None = None,
        blacklist_type: str = "sectortravel",
        fight_rule_id: int | None = None,
        fight_rule_type: str = "attack",
        enabled: bool = True,
    ) -> dict[str, Any]:
        """Assign or clear a blacklist and/or fight rule on a specific ship or station."""
        payload: dict[str, Any] = {
            "object_id": str(object_id).strip(),
            "blacklist_type": blacklist_type,
            "fight_rule_type": fight_rule_type,
            "enabled": bool(enabled),
        }
        if blacklist_id is not None:
            payload["blacklist_id"] = int(blacklist_id)
        if fight_rule_id is not None:
            payload["fight_rule_id"] = int(fight_rule_id)
        return await _call("assign_object_rules", payload, timeout=15.0, object_id=object_id)

    @mcp.tool()
    async def x4_manage_responses(
        signal_id: str = "pirateharass",
        response: str | None = None,
        ask: bool = False,
        object_id: str | None = None,
        purpose_id: str = "",
    ) -> dict[str, Any]:
        """Get or set global/per-ship default responses (attack, pirateharass, policeinterdiction, foundlockbox, foundabandonedship)."""
        payload: dict[str, Any] = {
            "signal_id": signal_id.strip(),
            "ask": bool(ask),
            "purpose_id": purpose_id.strip(),
        }
        if response is not None:
            payload["response"] = response.strip()
        if object_id is not None:
            payload["object_id"] = str(object_id).strip()
        return await _call("manage_responses", payload, timeout=15.0, object_id=object_id)

    @mcp.tool()
    async def x4_get_crew(object_id: str, detail: str = "compact") -> dict[str, Any]:
        """Inspect NPCs and crew counts of a ship or station (detail: compact or full)."""
        res = await _call("get_crew", {"object_id": str(object_id).strip()}, timeout=15.0)
        return compact.compact_crew(res, detail=detail)

    @mcp.tool()
    async def x4_get_logbook(
        limit: int = 15,
        start_idx: int = 1,
        category: str = "all",
        detail: str = "compact",
    ) -> dict[str, Any]:
        """Read player logbook entries (detail: compact or full)."""
        lim = max(1, min(int(limit), 200))
        res = await _call(
            "get_logbook",
            {"limit": lim, "start_idx": max(1, int(start_idx)), "category": category},
            timeout=15.0,
        )
        return compact.compact_logbook(res, limit=lim, detail=detail)

    @mcp.tool()
    async def x4_get_sector_intel(sector_id: str) -> dict[str, Any]:
        """Inspect gates, known destinations, player deployables, owner, sunlight, population and discovered resources."""
        return await _call("get_sector_intel", {"sector_id": _component_id(sector_id, "sector_id")}, timeout=15.0)

    @mcp.tool()
    async def x4_get_diplomacy() -> dict[str, Any]:
        """List all known factions and player relations."""
        return await _call("get_diplomacy", {}, timeout=15.0)

    @mcp.tool()
    async def x4_corp_diagnostics() -> dict[str, Any]:
        """Find idle ships, failed default orders (including subordinates), damage, unfunded or unmanaged stations."""
        return await _call("corp_diagnostics", {}, timeout=30.0)

    # ------------------------------------------ Pack B: Shipyards & Building
    @mcp.tool()
    async def x4_get_build_tasks(
        container_id: str | None = None,
        in_progress: bool = False,
        include_upgrade: bool = True,
    ) -> dict[str, Any]:
        """Without container_id: player ship tasks. With a yard ID: its queue. Set in_progress for active builds."""
        payload: dict[str, Any] = {
            "in_progress": bool(in_progress),
            "include_upgrade": bool(include_upgrade),
        }
        if container_id is not None:
            payload["container_id"] = str(container_id).strip()
        return await _call("get_build_tasks", payload, timeout=15.0)

    @mcp.tool()
    async def x4_list_construction_plans() -> dict[str, Any]:
        """List all saved station construction plans (constructionplans.xml)."""
        return await _call("list_construction_plans", {}, timeout=15.0)

    @mcp.tool()
    async def x4_list_loadouts(component_id: str | None = None, macro: str = "") -> dict[str, Any]:
        """List saved ship/station loadouts (loadouts.xml) optionally filtered by component or macro."""
        payload: dict[str, Any] = {"macro": macro.strip()}
        if component_id is not None:
            payload["component_id"] = str(component_id).strip()
        return await _call("list_loadouts", payload, timeout=15.0)

    @mcp.tool()
    async def x4_sell_ship(ship_id: str, shipyard_id: str) -> dict[str, Any]:
        """Sell a player ship at a shipyard/wharf."""
        return await _call(
            "sell_ship",
            {"ship_id": str(ship_id).strip(), "shipyard_id": str(shipyard_id).strip()},
            timeout=20.0,
            object_id=ship_id,
        )

    @mcp.tool()
    async def x4_station_module_control(
        module_id: str,
        pause: bool,
        is_processing: bool = False,
    ) -> dict[str, Any]:
        """Pause or resume a station production or processing module."""
        return await _call(
            "station_module_control",
            {"module_id": str(module_id).strip(), "pause": bool(pause), "is_processing": bool(is_processing)},
            timeout=15.0,
            object_id=module_id,
        )

    @mcp.tool()
    async def x4_station_build_settings(
        station_id: str,
        build_method: str | None = None,
        price_factor: float | None = None,
    ) -> dict[str, Any]:
        """Get or set a station/shipyard's build method (default/terran/closedloop) and build price factor."""
        payload: dict[str, Any] = {"station_id": str(station_id).strip()}
        if build_method is not None:
            payload["build_method"] = build_method.strip()
        if price_factor is not None:
            payload["price_factor"] = float(price_factor)
        return await _call("station_build_settings", payload, timeout=15.0, object_id=station_id)

    @mcp.tool()
    async def x4_remove_build_plot(station_id: str, remove_cargo: bool = False) -> dict[str, Any]:
        """Remove an empty or planned station build plot."""
        return await _call(
            "remove_build_plot",
            {"station_id": str(station_id).strip(), "remove_cargo": bool(remove_cargo)},
            timeout=15.0,
            object_id=station_id,
        )

    @mcp.tool()
    async def x4_buy_ship(
        shipyard_id: str,
        macro: str,
        loadout_level: float = 0.5,
        loadout_id: str | None = None,
        custom_name: str = "",
    ) -> dict[str, Any]:
        """Order a new ship at a player or NPC shipyard/wharf using a preset level (0.0-1.0) or saved loadout_id."""
        payload: dict[str, Any] = {
            "shipyard_id": str(shipyard_id).strip(),
            "macro": macro.strip(),
            "loadout_level": max(0.0, min(1.0, float(loadout_level))),
            "custom_name": custom_name.strip(),
        }
        if loadout_id:
            payload["loadout_id"] = loadout_id.strip()
        return await _call("buy_ship", payload, timeout=25.0, object_id=shipyard_id)

    @mcp.tool()
    async def x4_ship_repair_resupply(
        ship_id: str,
        shipyard_id: str,
        action: str = "repair",
        deployables: dict[str, StrictInt] | None = None,
        budget: StrictInt | None = None,
        operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Queue repair/resupply or equip additional deployables {macro: positive count}.

        bind_equip: attach a unique queued modification to an idle ship without another purchase.
        Equip only: budget caps total price in credits (0 permits free upgrades only).
        Success confirms queueing, not completion. Check build_task_id before retrying.
        """
        act = action.lower().strip()
        if act not in {"repair", "resupply", "equip", "bind_equip"}:
            raise ToolError("action must be repair, resupply, equip or bind_equip")
        ship_id = _component_id(ship_id, "ship_id")
        shipyard_id = _component_id(shipyard_id, "shipyard_id")
        if act == "equip" and not deployables:
            raise ToolError("equip requires deployables={macro: positive count}")
        if budget is not None and (act != "equip" or not 0 <= budget < 2**53):
            raise ToolError("budget must be a non-negative exact integer for equip only")
        payload: dict[str, Any] = {
            "ship_id": str(ship_id).strip(),
            "shipyard_id": str(shipyard_id).strip(),
            "action": act,
        }
        if budget is not None:
            payload["budget"] = budget
        if deployables:
            cleaned = {}
            for key, count in deployables.items():
                macro = key.strip()
                if not macro or macro in cleaned or not 1 <= count < 2**32:
                    raise ToolError("deployables require unique non-empty macros and positive uint32 counts")
                cleaned[macro] = count
            payload["deployables"] = cleaned
        return await _call(
            "ship_repair_resupply",
            payload,
            timeout=20.0,
            object_id=ship_id, operation_id=operation_id,
        )

    @mcp.tool()
    async def x4_create_build_plot(
        sector_id: str,
        x: float = 0.0,
        y: float = 0.0,
        z: float = 0.0,
        size_x: float = 4000.0,
        size_y: float = 4000.0,
        size_z: float = 4000.0,
    ) -> dict[str, Any]:
        """Reserve a new station build plot in a sector at the given coordinates and dimensions (in metres)."""
        return await _call(
            "create_build_plot",
            {
                "sector_id": str(sector_id).strip(),
                "x": float(x),
                "y": float(y),
                "z": float(z),
                "size_x": float(size_x),
                "size_y": float(size_y),
                "size_z": float(size_z),
            },
            timeout=20.0,
        )

    @mcp.tool()
    async def x4_extend_build_plot(
        station_id: str,
        pos_x: float = 0.0,
        pos_y: float = 0.0,
        pos_z: float = 0.0,
        neg_x: float = 0.0,
        neg_y: float = 0.0,
        neg_z: float = 0.0,
        allow_reduction: bool = False,
    ) -> dict[str, Any]:
        """Expand (or optionally shrink) an existing station's build plot dimensions."""
        return await _call(
            "extend_build_plot",
            {
                "station_id": str(station_id).strip(),
                "pos_x": float(pos_x),
                "pos_y": float(pos_y),
                "pos_z": float(pos_z),
                "neg_x": float(neg_x),
                "neg_y": float(neg_y),
                "neg_z": float(neg_z),
                "allow_reduction": bool(allow_reduction),
            },
            timeout=15.0,
            object_id=station_id,
        )

    @mcp.tool()
    async def x4_design_station_plan(
        plan_id: str,
        name: str,
        modules: list[dict[str, Any]],
        spacing: float = 450.0,
        import_into_game: bool = True,
    ) -> dict[str, Any]:
        """Design a station construction plan XML from scratch (no existing plan needed) and optionally import it into X4.

        Each module needs macro, optional count, x/y/z (pinned metres), yaw (degrees).
        Pass recommended_plot_size (metres) to x4_station_project.
        """
        _, out_path, layout = await asyncio.to_thread(
            plans_builder.design_station_plan, plan_id, name, modules, spacing=float(spacing)
        )
        imported = False
        import_error = None
        if import_into_game:
            try:
                res = await _call(
                    "import_construction_plan",
                    {"filename": out_path.name, "plan_id": plan_id.strip()},
                    timeout=15.0,
                )
                imported = bool(isinstance(res, dict) and res.get("ok"))
            except Exception as exc:  # noqa: BLE001
                import_error = str(exc)
        return {
            "ok": True,
            "plan_id": plan_id.strip(),
            "name": name.strip(),
            **layout.report(),
            "path": str(out_path),
            "imported": imported,
            "import_error": import_error,
        }

    @mcp.tool()
    async def x4_hire_builder(builder_ship_id: str, station_id: str) -> dict[str, Any]:
        """Assign a player or NPC builder ship to construct a station."""
        return await _call(
            "hire_builder",
            {"builder_ship_id": str(builder_ship_id).strip(), "station_id": str(station_id).strip()},
            timeout=20.0,
            object_id=builder_ship_id,
        )

    @mcp.tool()
    async def x4_get_build_storages(sector_id: str) -> dict[str, Any]:
        """List player station build storages in a sector and their current credit balances."""
        return await _call("get_build_storages", {"sector_id": str(sector_id).strip()}, timeout=15.0)

    @mcp.tool()
    async def x4_assign_crew_post(
        target_id: str,
        entity_id: str,
        post_id: str = "manager",
    ) -> dict[str, Any]:
        """Assign an NPC entity to a control post on a station or ship (e.g. manager, aipilot, shiptradernpc)."""
        return await _call(
            "assign_crew_post",
            {
                "target_id": str(target_id).strip(),
                "entity_id": str(entity_id).strip(),
                "post_id": post_id.strip(),
            },
            timeout=15.0,
            object_id=target_id,
        )

    @mcp.tool()
    async def x4_station_project(
        sector_id: str | None = None,
        station_id: str | None = None,
        plan_id: str | None = None,
        x: float = 0.0,
        y: float = 0.0,
        z: float = 0.0,
        size_x: float = 4000.0,
        size_y: float = 4000.0,
        size_z: float = 4000.0,
        operation_id: str | None = None,
        apply_plan: bool = False,
        fund_build_storage: StrictInt = 0,
    ) -> dict[str, Any]:
        """Validate a plan, reserve/pay a plot and inspect build storage.
        apply_plan opens and confirms the vanilla planner on an empty plot (free UI required).
        fund_build_storage caps the deficit transfer in Cr, separate from plot fees.
        """
        if apply_plan and (not (plan_id or "").strip() or not (station_id or sector_id)):
            raise ToolError("apply_plan needs plan_id and station_id or sector_id")
        if not 0 <= fund_build_storage < 2**53 or (fund_build_storage and not (station_id or apply_plan)):
            raise ToolError("fund_build_storage requires a nonnegative exact Cr cap and station_id or apply_plan")
        payload: dict[str, Any] = {
            "x": float(x),
            "y": float(y),
            "z": float(z),
            "size_x": float(size_x),
            "size_y": float(size_y),
            "size_z": float(size_z),
        }
        if sector_id:
            payload["sector_id"] = str(sector_id).strip()
        if station_id:
            payload["station_id"] = str(station_id).strip()
        if plan_id:
            payload["plan_id"] = plan_id.strip()
        if apply_plan:
            payload["apply_plan"] = True
            expected = await asyncio.to_thread(plans_builder.expected_modules, payload["plan_id"])
            if expected:
                payload["expected_modules"] = expected
        if fund_build_storage:
            payload["fund_build_storage"] = fund_build_storage
        return await _call(
            "station_project",
            payload,
            timeout=25.0,
            object_id=station_id or sector_id,
            operation_id=operation_id,
        )

    @mcp.tool()
    async def x4_shipyard_quote(
        shipyard_id: str,
        macro: str | None = None,
    ) -> dict[str, Any]:
        """List ship hull macros buildable at a shipyard/wharf and estimate build prices."""
        payload: dict[str, Any] = {"shipyard_id": str(shipyard_id).strip()}
        if macro:
            payload["macro"] = macro.strip()
        return await _call("shipyard_quote", payload, timeout=20.0, object_id=shipyard_id)

    @mcp.tool()
    async def x4_trade_execute(
        ship_id: str,
        offer_id: str,
        amount: int,
        operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Validate (CanTradeWith) and queue a specific trade offer (AddTradeToShipQueue) on a ship."""
        if not str(ship_id).strip() or not str(offer_id).strip() or int(amount) <= 0:
            raise ValueError("ship_id, offer_id and positive amount are required")
        return await _call(
            "trade_execute",
            {"ship_id": str(ship_id).strip(), "offer_id": str(offer_id).strip(), "amount": int(amount)},
            timeout=20.0,
            object_id=ship_id,
            operation_id=operation_id,
        )

    @mcp.tool()
    async def x4_sector_tactical_snapshot(
        sector_id: str,
        limit: int = 20,
        detail: str = "compact",
    ) -> dict[str, Any]:
        """Tactical snapshot of detected ships/stations in a sector (detail: compact or full)."""
        lim = max(1, min(int(limit), 300))
        res = await _call(
            "sector_tactical_snapshot",
            {"sector_id": str(sector_id).strip(), "limit": max(lim, 50) if detail == "compact" else lim},
            timeout=20.0,
        )
        return compact.compact_tactical_snapshot(res, limit=lim, detail=detail)

    @mcp.tool()
    async def x4_order_capabilities(
        ship_id: str,
        limit: int = 25,
        include_internal: bool = False,
        detail: str = "compact",
    ) -> dict[str, Any]:
        """List orders selectable for a ship via IsOrderSelectableFor (excludes internal by default)."""
        lim = max(1, min(int(limit), 300))
        res = await _call(
            "order_capabilities",
            {"ship_id": str(ship_id).strip(), "limit": max(lim, 120) if detail == "compact" else lim},
            timeout=20.0,
            object_id=ship_id,
        )
        return compact.compact_order_capabilities(
            res, limit=lim, include_internal=include_internal, detail=detail
        )

    # ------------------------------ Pack C: Combat, Research & CEO Batch Ops
    @mcp.tool()
    async def x4_ship_set_turrets(
        ship_id: str,
        mode: str | None = None,
        armed: bool | None = None,
        scope: str = "all",
    ) -> dict[str, Any]:
        """Set turret firing mode (defend/attackenemies/attackfighters/attackcapitals/missiledefence/mining) and armed state."""
        sc = scope.lower().strip()
        if sc not in {"all", "missile", "non_missile"}:
            raise ValueError("scope must be all, missile or non_missile")
        payload: dict[str, Any] = {"ship_id": str(ship_id).strip(), "scope": sc}
        if mode is not None:
            payload["mode"] = mode.strip()
        if armed is not None:
            payload["armed"] = bool(armed)
        return await _call("ship_set_turrets", payload, timeout=15.0, object_id=ship_id)

    @mcp.tool()
    async def x4_ship_set_drones(
        ship_id: str,
        drone_type: str | None = None,
        mode: str | None = None,
        armed: bool | None = None,
    ) -> dict[str, Any]:
        """Inspect or configure ship/station drone mode (defend/attackenemies/escort/collect/repair) and armed state."""
        payload: dict[str, Any] = {"ship_id": str(ship_id).strip()}
        if drone_type is not None:
            payload["drone_type"] = drone_type.strip()
        if mode is not None:
            payload["mode"] = mode.strip()
        if armed is not None:
            payload["armed"] = bool(armed)
        return await _call("ship_set_drones", payload, timeout=15.0, object_id=ship_id)

    @mcp.tool()
    async def x4_fleet_group_flags(
        commander_id: str,
        group: int,
        attack_on_sight: bool | None = None,
        dock_at_commander: bool | None = None,
        reinforce_fleet: bool | None = None,
        respond_to_distress: bool | None = None,
        resupply_at_fleet: bool | None = None,
    ) -> dict[str, Any]:
        """Configure doctrine flags for a commander's subordinate group."""
        payload: dict[str, Any] = {"commander_id": str(commander_id).strip(), "group": int(group)}
        for k, v in (
            ("attack_on_sight", attack_on_sight),
            ("dock_at_commander", dock_at_commander),
            ("reinforce_fleet", reinforce_fleet),
            ("respond_to_distress", respond_to_distress),
            ("resupply_at_fleet", resupply_at_fleet),
        ):
            if v is not None:
                payload[k] = bool(v)
        return await _call("fleet_group_flags", payload, timeout=15.0, object_id=commander_id)

    @mcp.tool()
    async def x4_research_manage(
        action: str = "list",
        ware_id: str | None = None,
        research_module_id: str | None = None,
    ) -> dict[str, Any]:
        """List PHQ research technologies (action=list) or start researching a ware (action=start)."""
        act = action.lower().strip()
        if act not in {"list", "start"}:
            raise ValueError("action must be list or start")
        payload: dict[str, Any] = {"action": act}
        if ware_id is not None:
            payload["ware_id"] = ware_id.strip()
        if research_module_id is not None:
            payload["research_module_id"] = str(research_module_id).strip()
        return await _call("research_manage", payload, timeout=15.0)

    @mcp.tool()
    async def x4_ship_deploy_object(
        ship_id: str,
        macro: str,
        sector_id: str,
        x: float = 0.0,
        y: float = 0.0,
        z: float = 0.0,
        amount: StrictInt = 1,
        operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Deploy satellites, probes, navigation beacons, laser towers or mines at sector coordinates (m).

        Use an onboard macro or ware from x4_ship_get_orders.deployables.
        """
        ship_id = _component_id(ship_id, "ship_id")
        sector_id = _component_id(sector_id, "sector_id")
        if not macro.strip() or not 1 <= amount < 2**32:
            raise ToolError("a non-empty macro/ware and positive uint32 amount are required")
        if not all(math.isfinite(v) and abs(v) <= 3.4e38 for v in (x, y, z)):
            raise ToolError("coordinates must be finite float32 values in metres")
        return await _call(
            "ship_deploy_object",
            {
                "ship_id": str(ship_id).strip(),
                "macro": macro.strip(),
                "amount": amount,
                "sector_id": str(sector_id).strip(),
                "x": float(x),
                "y": float(y),
                "z": float(z),
            },
            timeout=20.0,
            object_id=ship_id, operation_id=operation_id,
        )

    async def batch(method, id_field, payloads, output, operation_id):
        operation_id = operation_id or uuid4().hex
        slots = asyncio.Semaphore(8)

        async def one(payload):
            oid = payload[id_field]
            try:
                async with slots:
                    res = await _call(method, payload, timeout=20, object_id=oid,
                                      operation_id=_item_id(operation_id, method, payload))
                return {id_field: oid, "ok": bool(res.get("ok")), output: res.get(output)}
            except Exception as exc:
                return {id_field: oid, "ok": False, "error": str(exc)}

        results = await asyncio.gather(*(one(p) for p in payloads))
        succeeded = sum(r["ok"] for r in results)
        return dict(ok=succeeded == len(results), total=len(results), succeeded=succeeded,
                    results=results, operation_id=operation_id)

    @mcp.tool()
    async def x4_batch_fleet_order(
        ship_ids: list[str], order_id: str, params: dict[str, Any] | None = None,
        is_default: bool = False, operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Issue orders with per-ship serialization. Reuse operation_id for retries."""
        payloads = [dict(ship_id=sid.strip(), order_id=order_id.strip(), params=params or {},
                         is_default=is_default, enable=True) for sid in ship_ids]
        return await batch("give_order", "ship_id", payloads, "verified", operation_id)

    @mcp.tool()
    async def x4_batch_rename(renames: dict[str, str], operation_id: str | None = None) -> dict[str, Any]:
        """Batch rename ships/stations: maps object_id -> new_name with read-after-write verification."""
        payloads = [dict(object_id=oid.strip(), name=name.strip()) for oid, name in renames.items()]
        return await batch("fleet_rename", "object_id", payloads, "name", operation_id)

    @mcp.tool()
    async def x4_batch_station_policy(
        station_ids: list[str], ware: str, buyable: bool | None = None, sellable: bool | None = None,
        buy_price: int | None = None, sell_price: int | None = None, trade_rule_id: int | None = None,
        trade_rule_type: str = "buy", operation_id: str | None = None,
    ) -> dict[str, Any]:
        """Apply a ware policy across multiple stations in one batch call."""
        policy = dict(ware=ware.strip(), trade_rule_type=trade_rule_type.strip(), buyable=buyable,
                      sellable=sellable, buy_price=buy_price, sell_price=sell_price, trade_rule_id=trade_rule_id)
        fields = {k: v for k, v in policy.items() if v is not None}
        payloads = [dict(station_id=sid.strip(), **fields) for sid in station_ids]
        return await batch("station_set_ware_policy", "station_id", payloads, "verified", operation_id)

    @mcp.tool()
    async def x4_eval(code: str) -> dict[str, Any]:
        """Run a trusted Lua snippet in the game UI context (development only)."""
        if not isinstance(code, str) or not code.strip():
            raise ValueError("code must be a non-empty string")
        if len(code) > 65536:
            raise ValueError("code exceeds 64 KiB")
        result = await _call("eval", {"code": code}, timeout=30.0)
        if isinstance(result, dict) and result.get("ok") is False:
            return result
        return result

    # Apply profile filter, strip verbose schema titles/outputSchema, and minify TextContent JSON
    tm = getattr(mcp, "_tool_manager", None)
    if tm is not None and hasattr(tm, "_tools"):
        if active_profile == "core":
            for name in list(tm._tools.keys()):
                if name not in CORE_TOOLS:
                    del tm._tools[name]
        for tool in tm._tools.values():
            if isinstance(tool.parameters, dict):
                tool.parameters = compact.strip_schema_titles(tool.parameters)
            tool.output_schema = None

        orig_call_tool = tm.call_tool

        async def _compact_call_tool(
            name: str,
            arguments: dict[str, Any],
            context: Any = None,
            convert_result: bool = False,
        ) -> Any:
            res = await orig_call_tool(name, arguments, context=context, convert_result=convert_result)
            if convert_result and hasattr(res, "content") and hasattr(res, "structured_content"):
                sc = res.structured_content
                if isinstance(sc, dict) and not getattr(res, "is_error", False):
                    return compact.make_tool_result(sc)
            return res

        tm.call_tool = _compact_call_tool  # type: ignore[method-assign]

    return mcp


def transport_security() -> TransportSecuritySettings:
    hosts = [f"127.0.0.1:{MCP_PORT}", f"localhost:{MCP_PORT}", f"[::1]:{MCP_PORT}"]
    origins = [f"http://127.0.0.1:{MCP_PORT}", f"http://localhost:{MCP_PORT}"]
    return TransportSecuritySettings(
        enable_dns_rebinding_protection=True,
        allowed_hosts=hosts,
        allowed_origins=origins,
    )


def main() -> None:
    server = build_server()
    server.run(
        transport="streamable-http",
        host=MCP_HOST,
        port=MCP_PORT,
        streamable_http_path="/mcp",
        transport_security=transport_security(),
    )


if __name__ == "__main__":
    main()
