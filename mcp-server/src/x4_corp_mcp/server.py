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


async def _call(method: str, params: dict[str, Any] | None = None, timeout: float = 15.0) -> Any:
    try:
        return await get_bridge().request(method, params, timeout=timeout)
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
