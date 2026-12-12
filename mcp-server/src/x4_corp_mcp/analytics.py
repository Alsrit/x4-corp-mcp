"""Bounded cash-flow history in host wall-clock seconds."""

import asyncio
import json
import logging
import math
import os
import time
from collections import defaultdict, deque
from pathlib import Path


def civilian(ship):
    return ship.get("primarypurpose") in ("mine", "trade")


def number(value):
    if isinstance(value, (float, int)) and math.isfinite(value):
        return value
    return None


def trade_flow(trade):
    amount, price = number(trade.get("amount")), number(trade.get("unit_price"))
    if amount is None or price is None or "player_seller" not in trade:
        return None
    return amount * price * (int(bool(trade["player_seller"])) - int(bool(trade.get("player_buyer"))))


class Analytics:
    def __init__(self, clock=time.time, state_path=None):
        self.clock = clock
        self.path = Path(state_path).expanduser() if state_path else None
        self.last_write = -math.inf
        self._writer = None
        self.reset()
        if self.path:
            self._load()

    def reset(self):
        self.started = self.clock()
        self.session_net = 0
        self.trades = deque(maxlen=20000)
        self.balances = deque(maxlen=4096)
        self.ships = {}

    def _load(self):
        try:
            state = json.loads(self.path.read_text())
            if state["version"] != 1 or number(state["started"]) is None or number(state["net"]) is None:
                raise ValueError("invalid analytics header")
            for t, trade in state["trades"]:
                if number(t) is None or not isinstance(trade, dict):
                    raise ValueError("invalid trade")
                self.trades.append((t, trade))
            for t, balance in state["balances"]:
                if number(t) is None or number(balance) is None:
                    raise ValueError("invalid balance")
                self.balances.append((t, balance))
            self.started, self.session_net = state["started"], state["net"]
        except FileNotFoundError:
            pass
        except (OSError, ValueError, KeyError, TypeError, OverflowError) as exc:
            logging.warning("Ignoring analytics state: %s", exc)
            self.reset()

    def flush(self):
        if not self.path:
            return
        self.last_write = self.clock()
        snapshot = dict(version=1, started=self.started, net=self.session_net,
                        trades=list(self.trades), balances=list(self.balances))
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return self._write(snapshot)
        previous = self._writer

        async def save():
            if previous:
                await previous
            await asyncio.to_thread(self._write, snapshot)

        self._writer = loop.create_task(save())
        return self._writer

    def _write(self, snapshot):
        tmp = self.path.with_suffix(self.path.suffix + ".tmp")
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            tmp.write_text(json.dumps(snapshot, allow_nan=False, separators=(",", ":")))
            os.replace(tmp, self.path)
        except (OSError, ValueError, TypeError) as exc:
            logging.warning("Cannot save analytics: %s", exc)

    def _changed(self):
        if self.path and self.clock() - self.last_write >= 10:
            self.flush()

    def observe(self, method, data):
        if method in ("empire_overview", "monitor_snapshot"):
            money = number(data.get("overview", data).get("money"))
            if money is not None:
                self.balances.append((self.clock(), money))
                self._changed()
        if method in ("list_fleets", "monitor_snapshot"):
            if method == "monitor_snapshot":
                self.ships.clear()
            self.ships.update((s["id"], s) for s in data.get("ships", []) if s.get("id"))

    def event(self, name, data):
        if name == "trade_completed":
            self.trades.append((self.clock(), data))
            self.session_net += trade_flow(data) or 0
            self._changed()
        elif name == "object_destroyed" and data.get("id"):
            for key, ship in list(self.ships.items()):
                if data.get("id") in (key, ship.get("idcode")):
                    del self.ships[key]

    def report(self, window_minutes=60, top=10):
        now = self.clock()
        start = now - window_minutes * 60
        samples = [(t, v) for t, v in self.balances if start <= t <= now]
        balance_rate = None
        if samples and samples[-1][0] > samples[0][0]:
            balance_rate = (samples[-1][1] - samples[0][1]) * 3600 / (samples[-1][0] - samples[0][0])

        objects = defaultdict(float)
        wares = defaultdict(lambda: dict(revenue=0, volume=0, profit=0))
        count = unpriced = 0
        revenue = net = cost = 0
        quarter = hour = 0
        for stamp, trade in self.trades:
            if stamp > now or stamp < min(start, now - 3600):
                continue
            flow = trade_flow(trade)
            if stamp >= now - 3600:
                hour += flow or 0
                if stamp >= now - 900:
                    quarter += flow or 0
            if stamp < start:
                continue
            count += 1
            if flow is None:
                unpriced += 1
                continue
            sale, purchase = trade["player_seller"], trade.get("player_buyer")
            if bool(sale) == bool(purchase):  # internal transfers and free exchanges
                continue
            amount = trade["amount"]
            value = flow if sale else -flow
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
            "trend": dict(cr_per_hour_15m=quarter * 4, cr_per_hour_60m=hour,
                          cr_per_hour_session=self.session_net * 3600 / (now - self.started)
                          if now > self.started else None),
            "by_ware": [dict(ware=w, **wares[w]) for w in ranked[:top]],
            "by_object": [{"id": k, "profit": objects[k]}
                          for k in sorted(objects, key=objects.get, reverse=True)[:top]],
            "zero_profit_ships": zero[:top], "zero_profit_count": len(zero),
        }

    def brief(self):
        report = self.report(top=1)
        return {"cr_per_hour": report["cr_per_hour"], "trades_window": report["trade_count"],
                "top_ware": next((w["ware"] for w in report["by_ware"]), None)}
