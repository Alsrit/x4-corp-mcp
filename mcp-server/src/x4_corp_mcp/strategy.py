"""Pure planning on a single UI snapshot; no bridge writes here."""

from collections import defaultdict, deque
from heapq import nlargest
from math import ceil, dist, floor, inf

from .analytics import number
from .terran_economy import terran_economy_blueprint as terran_economy_blueprint


def distances(graph, origin, limit=inf):
    hops = {origin: 0}
    queue = deque([origin])
    while queue:
        sid = queue.popleft()
        if hops[sid] < limit:
            for other in graph.get(sid, ()):
                if other in graph and other not in hops:
                    hops[other] = hops[sid] + 1
                    queue.append(other)
    return hops


def treasury_rebalance(snapshot, target_ratio, sweep_above_ratio, min_player_reserve):
    cash = snapshot["money"]
    stations, plan, deficits = [], [], []
    for station in snapshot["stations"]:
        ops = station.get("operations") or {}
        balance, budget = number(ops.get("balance")), number(ops.get("recommended_budget"))
        row = dict(station_id=station["id"], balance=balance, recommended_budget=budget)
        stations.append(row)
        if balance is None or not budget or budget < 0:
            row["skipped"] = "unknown balance or nonpositive budget"
            continue
        target = ceil(budget * target_ratio)
        row.update(target=target, ratio=balance / budget)
        excess = floor(balance - target)
        if balance > budget * sweep_above_ratio and excess > 0:
            plan.append(dict(station_id=station["id"], direction="to_player", amount=excess))
            cash += excess
        elif balance < target:
            deficits.append(row)
    for row in sorted(deficits, key=lambda r: r["ratio"]):
        amount = min(ceil(row["target"] - row["balance"]), floor(cash - min_player_reserve))
        if amount <= 0:
            break
        plan.append(dict(station_id=row["station_id"], direction="to_station", amount=amount))
        cash -= amount
    return dict(player_balance=snapshot["money"], expected_player_balance=cash, stations=stations, plan=plan)


def factory_advisor(snapshot, sector_id, max_jumps, wares, top):
    graph = {s["id"]: s["neighbors"] for s in snapshot["sectors"]}
    scope = distances(graph, sector_id, max_jumps) if sector_id else graph
    markets = defaultdict(list)
    for sector in snapshot["sectors"]:
        if sector["id"] in scope:
            for ware, station, buy, price, amount in sector["offers"]:
                if amount > 0 and price > 0 and (not wares or ware in wares):
                    markets[ware].append((sector["id"], station, buy, price, amount))
    rows = []
    for ware, offers in markets.items():
        hubs = defaultdict(int)
        buyers = set()
        demand = supply = value = peak = 0
        for sid, station, buy, price, amount in offers:
            if buy:
                demand += amount
                value += price * amount
                peak = max(peak, price)
                buyers.add(station)
                hubs[sid] += amount
            else:
                supply += amount
        if demand <= supply:
            continue
        best = nlargest(3, hubs, key=hubs.get)
        rows.append(dict(ware=ware, total_buy_demand=demand, total_sell_supply=supply,
                         demand_supply_ratio=demand / supply if supply else None,
                         deficit_index=demand - supply, avg_buy_price=value / demand,
                         max_buy_price=peak, buyer_count=len(buyers), recommended_sector=best[0],
                         hubs=[dict(sector_id=s, demand=hubs[s]) for s in best]))
    return dict(recommendations=nlargest(top, rows, key=lambda r: r["deficit_index"]))


def _route_index(snapshot, mode, wares, max_jumps, known_only):
    sectors = {s["id"]: s for s in snapshot["sectors"] if not known_only or s.get("known")}
    graph = {sid: s["neighbors"] for sid, s in sectors.items()}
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
            for sid, jumps in distances(graph, origin, max_jumps).items():
                for route, ware, source, cost, supply in entries:
                    if route != kind:
                        continue
                    for target, price, demand in buyers.get((sid, ware), ()):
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

    return routes


def opportunities(snapshot, mode, wares, max_jumps, known_only, limit):
    routes = _route_index(snapshot, mode, wares, max_jumps, known_only)
    return {k: nlargest(limit, routes(k), key=lambda row: row["score"])
            for k in ("trade", "mining") if mode in ("all", k)}


MINER_WARES = {"solid": ("ore", "silicon", "ice"), "liquid": ("hydrogen", "methane", "helium")}


def auto_deploy_fleet(snapshot, role, max_jumps, only_idle, ship_ids):
    mode = "mining" if role == "mine" else "trade"
    # Keep the best leg per ware and distance, including local-only Basic routes.
    best = {}
    routes = _route_index(snapshot, mode, None, min(5, max_jumps), True)
    for route in routes(mode):
        if role == "trade" and snapshot["transport"].get(route["ware"]) != "container":
            continue
        key = route["ware"], route["jumps"]
        if key not in best or route["score"] > best[key]["score"]:
            best[key] = route
    plan, skipped = [], []
    assigned = defaultdict(int)
    missing = set(ship_ids or ())
    for ship in snapshot["ships"]:
        sid = ship["id"]
        if ship["primarypurpose"] != role or (ship_ids is not None and sid not in ship_ids):
            continue
        missing.discard(sid)
        ops = ship["operations"]
        stars = ops.get("pilot_stars")
        idle = ops.get("queued") == 0 and (ops.get("default") in ("Wait", "HoldPosition")
                                          or ops.get("default_failure"))
        warnings = []
        if role == "mine" and ship.get("class") in ("ship_l", "ship_xl") and (
                ops.get("drones") or {}).get("mining") == 0:
            warnings.append("no mining drones")
        reason = None
        if ship.get("occupied") or ship.get("commander"):
            reason = "occupied or subordinate"
        elif only_idle and not idle:
            reason = "busy"
        elif not ops.get("has_pilot") or stars is None or (role == "trade" and stars < 3):
            reason = "missing or insufficient pilot skill"
        if reason:
            skipped.append(dict(ship_id=sid, reason=reason, warnings=warnings))
            continue
        cargo = ship["cargo"]
        basic = (stars or 0) < 3
        jumps = 0 if basic else min(max_jumps, floor(stars))
        candidates = []
        for (ware, hops), route in best.items():
            fits = ware in MINER_WARES.get(cargo, ()) if role == "mine" else cargo == "container"
            if fits and hops <= jumps:
                candidates.append(route)
        if not candidates:
            skipped.append(dict(ship_id=sid, reason="no compatible route", warnings=warnings))
            continue
        route = min(candidates, key=lambda r: (assigned[r["ware"]], -r["score"]))
        ware = route["ware"]
        assigned[ware] += 1
        order = "MiningRoutine_Basic" if basic else "MiningRoutine_Advanced"
        if role == "trade":
            order = ship["trade_order"]
        params = dict(range=route.get("mining_sector") or route.get("buy_sector"),
                      warebasket=ware if basic else [ware])
        if not basic:
            params.update(maxbuy=0, maxsell=jumps)
        plan.append(dict(ship_id=sid, order_id=order, params=params, warnings=warnings, route=route))
    for sid in sorted(missing):
        skipped.append(dict(ship_id=sid, reason="not found or wrong role", warnings=[]))
    return dict(plan=plan, skipped=skipped)


def radius(macro):
    return 75000 if "satellite_02" in macro or "advanced" in macro else 30000


def point(position):
    return tuple(position[key] for key in "xyz")


def scout(snapshot, action, deployable, limit):
    ships = snapshot["ships"]
    available = {s["id"]: s for s in ships}
    graph = snapshot.get("graph") or {}
    hops = {s: distances(graph, s) for s in {ship.get("sector_id") for ship in ships}}

    def proximity(ship_id, position):
        ship = available[ship_id]
        origin = ship.get("sector_id")
        if origin == sid and ship.get("position") and position:
            return 0, dist(point(ship["position"]), point(position))
        return hops[origin].get(sid, inf), inf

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
                    if available and len(plan) < limit:
                        nearest = min(available, key=lambda i: proximity(i, gate.get("position")))
                        del available[nearest]
                        plan.append(dict(ship_id=nearest, gate=gate["id"], sector_id=sid))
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
            index = min(range(len(stock)), key=lambda i: proximity(stock[i][0], pos))
            ship, macro, free = stock.pop(index)
            plan.append(dict(ship_id=ship, macro=macro, sector_id=sid, **pos))
            covered.append((point(pos), 3000 if probes else radius(macro)))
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
