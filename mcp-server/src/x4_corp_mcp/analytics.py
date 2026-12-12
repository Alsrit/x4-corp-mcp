"""Session-local cash flows. All windows use monotonic host seconds."""

import math
import time
from collections import defaultdict, deque


def civilian(ship):
    return ship.get("primarypurpose") in ("mine", "trade")


def number(value):
    if isinstance(value, (float, int)) and math.isfinite(value):
        return value
    return None


class Analytics:
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.trades = deque(maxlen=20000)
        self.balances = deque(maxlen=4096)
        self.ships = {}

    def observe(self, method, data):
        if method in ("empire_overview", "monitor_snapshot"):
            money = number(data.get("overview", data).get("money"))
            if money is not None:
                self.balances.append((self.clock(), money))
        if method in ("list_fleets", "monitor_snapshot"):
            if method == "monitor_snapshot":
                self.ships.clear()
            self.ships.update((s["id"], s) for s in data.get("ships", []) if s.get("id"))

    def event(self, name, data):
        if name == "trade_completed":
            self.trades.append((self.clock(), data))
        elif name == "object_destroyed" and data.get("id"):
            for key, ship in list(self.ships.items()):
                if data.get("id") in (key, ship.get("idcode")):
                    del self.ships[key]

    def report(self, window_minutes=60, top=10):
        start = self.clock() - window_minutes * 60
        samples = [(t, v) for t, v in self.balances if t >= start]
        balance_rate = None
        if samples and samples[-1][0] > samples[0][0]:
            balance_rate = (samples[-1][1] - samples[0][1]) * 3600 / (samples[-1][0] - samples[0][0])

        objects = defaultdict(float)
        wares = defaultdict(lambda: dict(revenue=0, volume=0, profit=0))
        count = unpriced = 0
        revenue = net = cost = 0
        for stamp, trade in self.trades:
            if stamp < start:
                continue
            count += 1
            amount = number(trade.get("amount"))
            price = number(trade.get("unit_price"))
            if amount is None or price is None or "player_seller" not in trade:
                unpriced += 1
                continue
            sale, purchase = trade["player_seller"], trade.get("player_buyer")
            if bool(sale) == bool(purchase):  # internal transfers and free exchanges
                continue
            value = price * amount
            flow = value if sale else -value
            net += flow
            revenue += value if sale else 0
            cost += value if purchase else 0
            objects[trade.get("seller" if sale else "buyer") or "unknown"] += flow
            ware = wares[trade.get("ware") or "unknown"]
            ware["profit"] += flow
            ware["volume"] += amount
            ware["revenue"] += value if sale else 0

        ranked = sorted(wares, key=lambda w: (wares[w]["revenue"], wares[w]["volume"]), reverse=True)
        zero = [key for key, s in self.ships.items() if civilian(s)
                and objects.get(s.get("idcode"), objects.get(key, 0)) <= 0]
        return {
            "window_minutes": window_minutes, "trade_count": count, "unpriced": unpriced,
            "total_revenue": revenue, "net_profit": net, "roi": net / cost if cost else None,
            "cr_per_hour": {"trades": net * 60 / window_minutes, "balance": balance_rate},
            "by_ware": [dict(ware=w, **wares[w]) for w in ranked[:top]],
            "by_object": [{"id": k, "profit": objects[k]}
                          for k in sorted(objects, key=objects.get, reverse=True)[:top]],
            "zero_profit_ships": zero[:top], "zero_profit_count": len(zero),
        }

    def brief(self):
        report = self.report(top=1)
        return {"cr_per_hour": report["cr_per_hour"], "trades_window": report["trade_count"],
                "top_ware": next((w["ware"] for w in report["by_ware"]), None)}
