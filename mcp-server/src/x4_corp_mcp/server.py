"""Local HTTP MCP server for X4 Corp.

Two sockets are involved:

* ``127.0.0.1:8765`` - TCP NDJSON, the X4 mod is the client (bridge.py).
* ``127.0.0.1:8766`` - Streamable HTTP MCP endpoint for agent clients.

Only loopback Host/Origin values are accepted by the MCP transport.
"""

from __future__ import annotations

import asyncio
import contextlib
import os
import time
from collections.abc import AsyncIterator
from typing import Any

from mcp.server.mcpserver import MCPServer
from mcp.server.transport_security import TransportSecuritySettings

from . import mods as mods_parser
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
AUDIT_PATH = os.environ.get("X4CORP_AUDIT_LOG") or None

_bridge: X4BridgeServer | None = None
_catalog_cache: dict[str, Any] = {"at": 0.0, "data": None, "error": None}
_mods_cache: dict[str, Any] = {"at": 0.0, "data": None}
CATALOG_TTL = 300.0
MODS_TTL = 30.0


def get_bridge() -> X4BridgeServer:
    if _bridge is None:
        raise BridgeNotConnected("bridge is not running")
    return _bridge


def _tool_error(exc: Exception) -> RuntimeError:
    if isinstance(exc, (BridgeNotConnected, BridgeTimeout, BridgeRequestError, BridgeError)):
        return RuntimeError(str(exc))
    return RuntimeError(f"{type(exc).__name__}: {exc}")


async def _call(
    method: str,
    params: dict[str, Any] | None = None,
    timeout: float = 15.0,
    object_id: str | int | None = None,
) -> Any:
    try:
        return await get_bridge().request(method, params, timeout=timeout, object_id=object_id)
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


def build_server() -> MCPServer:
    @contextlib.asynccontextmanager
    async def lifespan(_server: MCPServer) -> AsyncIterator[dict[str, Any]]:
        global _bridge
        bridge = X4BridgeServer(
            host=BRIDGE_HOST,
            port=BRIDGE_PORT,
            audit_path=AUDIT_PATH,
        )
        await bridge.start()
        _bridge = bridge
        try:
            yield {"bridge": bridge}
        finally:
            _bridge = None
            await bridge.stop()

    mcp = MCPServer(
        name="x4-corp-mcp",
        version="0.1.0",
        instructions=(
            "Read-only X4: Foundations corporation telemetry. The game must be "
            "running with the x4corp extension and Protected UI Mode disabled."
        ),
        lifespan=lifespan,
    )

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
    async def x4_list_fleets(limit: int = 200) -> dict[str, Any]:
        """List player ships with commander grouping (read-only snapshot)."""
        limit = max(1, min(int(limit), 1000))
        result = await _call("list_fleets", {"limit": limit}, timeout=30.0)
        if isinstance(result, dict) and result.get("ok") is False:
            raise RuntimeError(str(result.get("error")))
        return result

    @mcp.tool()
    async def x4_list_stations(limit: int = 200) -> dict[str, Any]:
        """List player stations with module counts (read-only snapshot)."""
        limit = max(1, min(int(limit), 1000))
        result = await _call("list_stations", {"limit": limit}, timeout=30.0)
        if isinstance(result, dict) and result.get("ok") is False:
            raise RuntimeError(str(result.get("error")))
        return result

    @mcp.tool()
    async def x4_catalog_search(
        query: str = "",
        kind: str = "all",
        limit: int = 50,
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
    async def x4_ship_get_orders(ship_id: str) -> dict[str, Any]:
        """Inspect a ship's default behavior and queued orders with live parameters."""
        if not str(ship_id).strip():
            raise ValueError("ship_id must be non-empty")
        return await _call("get_orders", {"ship_id": str(ship_id).strip()}, object_id=ship_id)

    @mcp.tool()
    async def x4_ship_give_order(
        ship_id: str,
        order_id: str,
        params: dict[str, Any] | None = None,
        is_default: bool = False,
        enable: bool = True,
    ) -> dict[str, Any]:
        """Issue any vanilla or modded order to a ship with pre-check and read-after-write verification.

        ``params`` maps order parameter names (from ``x4_ship_get_orders`` / ``GetOrderParams``)
        or 1-based indices to values. Component/sector IDs and ``{sector, x, y, z}`` positions
        are converted automatically.
        """
        if not str(ship_id).strip() or not str(order_id).strip():
            raise ValueError("ship_id and order_id must be non-empty")
        payload: dict[str, Any] = {
            "ship_id": str(ship_id).strip(),
            "order_id": str(order_id).strip(),
            "is_default": bool(is_default),
            "enable": bool(enable),
        }
        if params:
            payload["params"] = params
        return await _call("give_order", payload, timeout=20.0, object_id=ship_id)

    @mcp.tool()
    async def x4_ship_manage_orders(
        ship_id: str,
        action: str,
        order_idx: int | None = None,
        loop: bool | None = None,
    ) -> dict[str, Any]:
        """Manage a ship's order queue: action is remove, remove_all, set_loop or enable."""
        act = action.lower().strip()
        if act not in {"remove", "remove_all", "set_loop", "enable"}:
            raise ValueError("action must be remove, remove_all, set_loop or enable")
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
    async def x4_get_station_economy(station_id: str) -> dict[str, Any]:
        """Inspect station account/budgets, ware buy/sell policies, prices, limits and production modules."""
        if not str(station_id).strip():
            raise ValueError("station_id must be non-empty")
        return await _call(
            "get_station_economy",
            {"station_id": str(station_id).strip()},
            timeout=20.0,
            object_id=station_id,
        )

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
    ) -> dict[str, Any]:
        """Transfer credits between player account and a station (direction: to_station or to_player)."""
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
        limit: int = 50,
    ) -> dict[str, Any]:
        """Scan known trade offers in the galaxy, optionally filtered by ware, sector and buy/sell."""
        ot = offer_type.lower().strip()
        if ot not in {"all", "buy", "sell"}:
            raise ValueError("offer_type must be all, buy or sell")
        payload: dict[str, Any] = {"offer_type": ot, "limit": max(1, min(int(limit), 500))}
        if ware:
            payload["ware"] = ware.strip()
        if sector:
            payload["sector"] = sector.strip()
        return await _call("market_scan", payload, timeout=20.0)

    @mcp.tool()
    async def x4_list_rules() -> dict[str, Any]:
        """List counts of player trade rules, blacklists and fight rules."""
        return await _call("list_rules", {}, timeout=15.0)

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
