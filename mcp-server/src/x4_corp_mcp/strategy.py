"""Pure planning on a single UI snapshot; no bridge writes here."""

from collections import defaultdict, deque
from heapq import nlargest
from math import dist


def opportunities(snapshot, mode, wares, max_jumps, known_only, limit):
    sectors = {s["id"]: s for s in snapshot["sectors"] if not known_only or s.get("known")}
    buyers = defaultdict(list)
    sources = defaultdict(list)
    for sid, sector in sectors.items():
        # Compact wire format avoids repeating station/sector keys for thousands of offers.
        for ware, station, buy, price, amount in sector["offers"]:
            if (not wares or ware in wares) and price > 0 and amount > 0:
                if buy:
                    buyers[sid, ware].append((station, price, amount))
                elif mode != "mining":
                    sources[sid].append(("trade", ware, station, price, amount))
        if mode != "trade":
            for resource in sector["resources"]:
                ware = resource["ware"]
                if (not wares or ware in wares) and resource["current"] > 0:
                    sources[sid].append(("mining", ware, None, 0, resource["current"]))

    def routes(kind):
        for origin, entries in sources.items():
            queue = deque([(origin, 0)])
            seen = {origin}
            while queue:
                sid, jumps = queue.popleft()
                if jumps < max_jumps:
                    for other in sectors[sid]["neighbors"]:
                        if other in sectors and other not in seen:
                            queue.append((other, jumps + 1))
                            seen.add(other)
                for route, ware, source, cost, supply in entries:
                    if route != kind:
                        continue
                    for target, price, demand in buyers[sid, ware]:
                        if source == target or price <= cost:
                            continue
                        volume = min(supply, demand)
                        profit = (price - cost) * volume
                        score = profit / (1 + jumps)
                        row = dict(ware=ware, sell_station=target, sell_sector=sid, sell_price=price,
                                   max_volume=volume, jumps=jumps)
                        if kind == "trade":
                            row.update(buy_station=source, buy_sector=origin, buy_price=cost,
                                       unit_profit=price - cost, est_trip_profit=profit)
                        else:
                            if not sectors[origin]["known"]:
                                score *= 0.5
                            row.update(mining_sector=origin, reserves=supply, demand=demand)
                        yield dict(row, score=round(score, 2))

    return {k: nlargest(limit, routes(k), key=lambda row: row["score"])
            for k in ("trade", "mining") if mode in ("all", k)}


def radius(macro):
    return 75000 if "satellite_02" in macro or "advanced" in macro else 30000


def point(position):
    return tuple(position[key] for key in "xyz")


def scout(snapshot, action, deployable, limit):
    ships = snapshot["ships"]
    probes = action == "probes"
    kind = "resourceprobe" if probes else "satellite"
    stock = []
    for ship in ships:
        storage = ship.get("deployables") or {}
        requested = (storage.get("wares") or {}).get(deployable, deployable)
        for macro, amount in (storage.get("items") or {}).items():
            if kind in macro and (not requested or macro == requested):
                free = amount - (storage.get("reserved") or {}).get(macro, 0)
                if free > 0:
                    stock.append([ship["id"], macro, free])
    plan = []
    pending = []
    uncovered = 0
    for sector in snapshot["sectors"]:
        sid = sector["sector_id"]
        gates = [g for g in sector["gates"] if g.get("known") and g.get("active") is not False]
        if action == "gates":
            for gate in gates:
                if gate.get("connected") and gate.get("destination_known") is False:
                    uncovered += 1
                    if len(plan) < min(limit, len(ships)):
                        plan.append(dict(ship_id=ships[len(plan)]["id"], gate=gate["id"], sector_id=sid))
                    elif len(plan) + len(pending) < limit:
                        pending.append(dict(gate=gate["id"], sector_id=sid))
            continue
        covered = []
        for obj in sector["deployed"]:
            macro = obj.get("macro", "")
            if (obj.get("class") == kind or kind in macro) and obj.get("position"):
                covered.append((point(obj["position"]), 3000 if probes else radius(macro)))
        targets = (sorted(sector["points"], key=lambda p: -p["yield"]) if probes
                   else [*sector["stations"], *gates])
        for target in targets:
            pos = target.get("position")
            if not pos or any(dist(point(pos), center) <= r for center, r in covered):
                continue
            uncovered += 1
            if not stock or len(plan) >= limit:
                if len(plan) + len(pending) < limit:
                    pending.append(dict(sector_id=sid, **pos))
                continue
            ship, macro, free = stock[0]
            plan.append(dict(ship_id=ship, macro=macro, sector_id=sid, **pos))
            covered.append((point(pos), 3000 if probes else radius(macro)))
            stock.pop(0)
            if free > 1:
                stock.append([ship, macro, free - 1])
    return dict(plan=plan, unassigned=uncovered - len(plan), pending=pending, eligible_ships=len(ships))


def blueprints(snapshot, targets, rate):
    rows = [b for b in snapshot["blueprints"] if not targets or b["macro"] in targets]
    missing = sorted((b for b in rows if not b["owned"]), key=lambda b: b["price"])
    total = sum(b["price"] for b in missing)
    money = snapshot["player_money"]
    gap = max(0, total - money)
    return dict(owned_count=len(rows) - len(missing), missing_count=len(missing),
                missing_total_cost=total, player_money=money, remaining_credits=gap,
                eta_hours=0 if not gap else gap / rate if rate and rate > 0 else None,
                missing=missing[:10], unmatched=sorted(set(targets or []) - {b["macro"] for b in rows}))
