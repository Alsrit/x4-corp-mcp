"""Token-saving response projections, schema trimming, and compact serialization."""

from __future__ import annotations

import hashlib
import json
from typing import Any

from mcp.types import CallToolResult, TextContent

_NOISY_ORDER_PARAMS = frozenset({
    "debugchance",
    "skipalignment",
    "fidget",
    "attacker",
    "noattackresponse",
})


def compact_json(data: Any) -> str:
    """Serialize payload as minified UTF-8 JSON (saves ~25-30% tokens vs indent=2)."""
    return json.dumps(data, ensure_ascii=False, separators=(",", ":"), default=str)


def make_tool_result(data: dict[str, Any]) -> CallToolResult:
    """Return both minified TextContent and structured_content from one compact dict."""
    return CallToolResult(
        content=[TextContent(type="text", text=compact_json(data))],
        structured_content=data,
    )


def strip_schema_titles(obj: Any) -> Any:
    """Recursively drop Pydantic-generated 'title' keys from JSON schemas (~22% smaller)."""
    if isinstance(obj, list):
        return [strip_schema_titles(item) for item in obj]
    if isinstance(obj, dict):
        return {
            k: strip_schema_titles(v)
            for k, v in obj.items()
            if k != "title"
        }
    return obj


def _as_list(val: Any) -> list[Any]:
    if isinstance(val, list):
        return val
    return []


def compact_fleets(data: Any, *, limit: int = 25, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    ships = _as_list(data.get("ships"))
    total = len(ships)
    projected = []
    for s in ships[:limit]:
        if not isinstance(s, dict):
            continue
        row: dict[str, Any] = {
            "id": s.get("id"),
            "name": s.get("name"),
            "class": s.get("class"),
            "sector": s.get("sector"),
            "sectorid": s.get("sectorid"),
            "hull": s.get("hullpercent"),
        }
        if s.get("idcode"):
            row["code"] = s["idcode"]
        if s.get("shieldpercent") not in (None, 100):
            row["shield"] = s["shieldpercent"]
        if s.get("commander"):
            row["commander"] = s["commander"]
        if s.get("subordinates"):
            row["subs"] = s["subordinates"]
        if s.get("operations"):
            row["operations"] = s["operations"]
        projected.append(row)
    out: dict[str, Any] = {
        "ok": True,
        "total": total,
        "returned": len(projected),
        "ships": projected,
    }
    if total > len(projected):
        out["truncated"] = True
    return out


def compact_stations(data: Any, *, limit: int = 25, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    stations = _as_list(data.get("stations"))
    total = len(stations)
    projected = []
    for st in stations[:limit]:
        if not isinstance(st, dict):
            continue
        row: dict[str, Any] = {
            "id": st.get("id"),
            "name": st.get("name"),
            "sector": st.get("sector"),
            "sectorid": st.get("sectorid"),
            "modules": st.get("modules"),
        }
        if st.get("idcode"):
            row["code"] = st["idcode"]
        if st.get("operations"):
            row["operations"] = st["operations"]
        if st.get("hullpercent") not in (None, 100):
            row["hull"] = st["hullpercent"]
        projected.append(row)
    out: dict[str, Any] = {
        "ok": True,
        "total": total,
        "returned": len(projected),
        "stations": projected,
    }
    if total > len(projected):
        out["truncated"] = True
    return out


def _compact_order_params(params: Any) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for p in _as_list(params):
        if not isinstance(p, dict):
            continue
        ptype = str(p.get("type") or "").lower()
        name = str(p.get("name") or "")
        if not name or name.lower() in _NOISY_ORDER_PARAMS:
            continue
        if ptype == "internal" and name.lower() not in {"gate", "targetspace"}:
            continue
        val = p.get("value")
        if val is None or val == "" or val == {} or val == []:
            continue
        out[name] = val
    return out


def compact_orders(data: Any, *, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    out: dict[str, Any] = {
        "ok": True,
        "ship_id": data.get("ship_id"),
        "count": data.get("count", 0),
    }
    for key in ("deployables", "storage_error", "operations", "loop", "loop_start"):
        if key in data:
            out[key] = data[key]
    default_order = data.get("default_order")
    if isinstance(default_order, dict):
        drow: dict[str, Any] = {"id": default_order.get("id")}
        dparams = _compact_order_params(default_order.get("params"))
        if dparams:
            drow["params"] = dparams
        out["default"] = drow
    orders = []
    for o in _as_list(data.get("orders")):
        if not isinstance(o, dict):
            continue
        orow: dict[str, Any] = {
            "idx": o.get("index"),
            "id": o.get("orderdef"),
            "state": o.get("state"),
        }
        if o.get("enabled") is False:
            orow["enabled"] = False
        oparams = _compact_order_params(o.get("params"))
        if oparams:
            orow["params"] = oparams
        orders.append(orow)
    out["orders"] = orders
    return out


def compact_order_capabilities(
    data: Any, *, limit: int = 25, include_internal: bool = False, detail: str = "compact"
) -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    raw_orders = _as_list(data.get("orders"))
    filtered = []
    for o in raw_orders:
        if not isinstance(o, dict):
            continue
        cat = str(o.get("category") or "")
        if not include_internal and cat == "internal":
            continue
        row: dict[str, Any] = {"id": o.get("id"), "name": o.get("name"), "cat": cat}
        if o.get("requiredskill"):
            row["skill"] = o["requiredskill"]
        if o.get("infinite"):
            row["inf"] = True
        filtered.append(row)
    total = len(filtered)
    sliced = filtered[:limit]
    out: dict[str, Any] = {
        "ok": True,
        "ship_id": data.get("ship_id"),
        "total": total,
        "returned": len(sliced),
        "orders": sliced,
    }
    if total > len(sliced):
        out["truncated"] = True
    return out


def compact_tactical_snapshot(data: Any, *, limit: int = 20, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    ships = _as_list(data.get("ships"))
    stations = _as_list(data.get("stations"))

    def _proj_obj(obj: dict[str, Any]) -> dict[str, Any]:
        row: dict[str, Any] = {
            "id": obj.get("id"),
            "name": obj.get("name"),
            "owner": obj.get("owner"),
            "rel": obj.get("relation"),
        }
        if obj.get("class"):
            row["class"] = obj["class"]
        if obj.get("hullpercent") not in (None, 100):
            row["hull"] = obj["hullpercent"]
        if obj.get("isplayerowned"):
            row["own"] = True
        return row

    # Prioritize hostile and player-owned ships first
    def _ship_rank(s: dict[str, Any]) -> tuple[int, int]:
        rel = s.get("relation")
        is_hostile = isinstance(rel, (int, float)) and rel < -10
        is_own = bool(s.get("isplayerowned"))
        return (0 if is_hostile else (1 if is_own else 2), 0)

    ships_sorted = sorted([s for s in ships if isinstance(s, dict)], key=_ship_rank)
    hostiles = sum(
        1 for s in ships_sorted if isinstance(s.get("relation"), (int, float)) and s["relation"] < -10
    )
    own_ships = sum(1 for s in ships_sorted if s.get("isplayerowned"))

    ship_budget = max(1, (limit * 2) // 3)
    station_budget = max(1, limit - ship_budget)
    proj_ships = [_proj_obj(s) for s in ships_sorted[:ship_budget]]
    proj_stations = [_proj_obj(st) for st in stations[:station_budget] if isinstance(st, dict)]

    return {
        "ok": True,
        "sector_id": data.get("sector_id"),
        "summary": {
            "ships": len(ships),
            "stations": len(stations),
            "own_ships": own_ships,
            "hostile_ships": hostiles,
        },
        "ships": proj_ships,
        "stations": proj_stations,
    }


def compact_crew(data: Any, *, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    npcs = []
    for n in _as_list(data.get("npcs")):
        if not isinstance(n, dict):
            continue
        row: dict[str, Any] = {"id": n.get("id"), "name": n.get("name")}
        if n.get("postname"):
            row["post"] = n["postname"]
        if n.get("combinedskill"):
            row["skill"] = n["combinedskill"]
        npcs.append(row)
    people = {}
    for p in _as_list(data.get("people")):
        if not isinstance(p, dict):
            continue
        amt = p.get("amount") or 0
        if amt > 0:
            people[str(p.get("id") or p.get("name"))] = amt
    return {
        "ok": True,
        "object_id": data.get("object_id"),
        "capacity": data.get("capacity"),
        "npcs": npcs,
        "people": people,
    }


def compact_station_economy(data: Any, *, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    wares = []
    for w in _as_list(data.get("wares")):
        if not isinstance(w, dict):
            continue
        row: dict[str, Any] = {
            "ware": w.get("ware"),
            "name": w.get("name"),
            "cargo": w.get("cargo", 0),
        }
        if w.get("buyable"):
            row["buy"] = w.get("buy_price")
            if w.get("buy_trade_rule_id") is not None:
                row["buy_rule"] = w["buy_trade_rule_id"]
            if w.get("buy_limit") is not None:
                row["buy_limit"] = w["buy_limit"]
        if w.get("sellable"):
            row["sell"] = w.get("sell_price")
            if w.get("sell_trade_rule_id") is not None:
                row["sell_rule"] = w["sell_trade_rule_id"]
            if w.get("sell_limit") is not None:
                row["sell_limit"] = w["sell_limit"]
        wares.append(row)
    out: dict[str, Any] = {
        "ok": True,
        "station_id": data.get("station_id"),
        "name": data.get("name"),
        "sector": data.get("sector"),
        "account": data.get("account"),
        "wares": wares,
    }
    if data.get("operations"):
        out["operations"] = data["operations"]
    pm_count = data.get("production_module_count", 0)
    if pm_count:
        out["production_modules"] = pm_count
    return out


def compact_market_scan(data: Any, *, limit: int = 10, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    offers = [o for o in _as_list(data.get("offers")) if isinstance(o, dict)]
    # Sort: sell offers (station selling to player) cheapest first; buy offers highest first
    offers.sort(
        key=lambda o: (
            0 if not o.get("is_buy") else 1,
            o.get("price", 0) if not o.get("is_buy") else -o.get("price", 0),
            str(o.get("offer_id") or ""),
        )
    )
    projected = []
    for o in offers[:limit]:
        row: dict[str, Any] = {
            "offer_id": o.get("offer_id"),
            "station_id": o.get("station_id"),
            "station": o.get("station") or o.get("station_name"),
            "price": o.get("price"),
            "amount": o.get("amount"),
            "side": "buy" if o.get("is_buy") else "sell",
        }
        if o.get("sector"):
            row["sector"] = o["sector"]
        projected.append(row)
    out: dict[str, Any] = {
        "ok": True,
        "total": len(offers),
        "returned": len(projected),
        "offers": projected,
    }
    if data.get("ware_ref"):
        out["ware_ref"] = data["ware_ref"]
    return out


def compact_logbook(data: Any, *, limit: int = 15, detail: str = "compact") -> Any:
    if detail == "full" or not isinstance(data, dict) or data.get("ok") is False:
        return data
    entries = []
    for e in _as_list(data.get("entries"))[:limit]:
        if not isinstance(e, dict):
            continue
        row: dict[str, Any] = {
            "time": e.get("time"),
            "cat": e.get("category"),
            "title": e.get("title"),
        }
        txt = e.get("text")
        if isinstance(txt, str) and txt:
            row["text"] = txt[:120] + ("…" if len(txt) > 120 else "")
        entries.append(row)
    return {"ok": True, "count": len(entries), "entries": entries}


def brief_fingerprint(payload: dict[str, Any]) -> str:
    """Stable hash of brief state (excluding volatile timestamps) for unchanged delta detection."""
    stable = {
        "connected": payload.get("connected"),
        "ticking": payload.get("ticking"),
        "money": payload.get("money"),
        "counts": payload.get("counts"),
        "ships": payload.get("ships"),
        "stations": payload.get("stations"),
        "events": payload.get("events"),
        "alerts": payload.get("alerts"),
        "pnl": payload.get("pnl"),
    }
    return hashlib.sha256(compact_json(stable).encode("utf-8")).hexdigest()[:16]
