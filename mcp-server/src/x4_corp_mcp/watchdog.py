"""Passive observations and opt-in, non-blocking civilian withdrawal."""

import asyncio
import time
from collections import deque

from .analytics import civilian, number


class Watchdog:
    def __init__(self, request, clock=time.monotonic):
        self.request, self.clock = request, clock
        self.config = dict(enabled=True, auto_flee_civilians=False,
                           idle_threshold_minutes=10, low_budget_ratio=0.25, qrf_commander_id=None)
        self.qrf_task = None
        self.qrf_until = 0
        self.tasks = set()
        self.incidents = deque(maxlen=100)
        self.conditions = {}
        self.idle = {}
        self.cooldown = {}

    def reset(self):
        for task in self.tasks:
            task.cancel()
        self.incidents.clear()
        self.conditions.clear()
        self.idle.clear()
        self.cooldown.clear()
        self.qrf_until = 0

    def set_commander(self, commander):
        if commander != self.config["qrf_commander_id"]:
            if self.qrf_task:
                self.qrf_task.cancel()
            self.config["qrf_commander_id"] = commander

    def alerts(self, limit=10):
        recent = list(reversed(self.incidents))
        active = list(self.conditions.values())
        first = min(len(recent), max(1, limit - len(active), limit // 2))
        return (recent[:first] + active + recent[first:])[:limit]

    def event(self, name, data):
        if not self.config["enabled"]:
            return
        if name == "trade_completed":
            for key in ("buyer", "seller"):
                self.idle.pop(data.get(key), None)
                self.conditions.pop(("idle", data.get(key)), None)
            return
        code = data.get("id")
        if not isinstance(code, str) or not code or name not in ("object_attacked", "object_destroyed"):
            return
        now = self.clock()
        alert = dict(type=name, id=code, timestamp=time.time())
        self.incidents.append(alert)
        if name == "object_destroyed":
            self.idle.pop(code, None)
            for kind in ("idle", "low_budget"):
                self.conditions.pop((kind, code), None)
            return
        alert["attacker"] = data.get("attacker")
        commander = self.config["qrf_commander_id"]
        if (commander and code != commander and now >= self.qrf_until
                and (not self.qrf_task or self.qrf_task.done())):
            self.qrf_until = now + 120
            self.qrf_task = asyncio.create_task(self._protect(commander, code, alert))
            self.tasks.add(self.qrf_task)
            self.qrf_task.add_done_callback(self.tasks.discard)
        if self.config["auto_flee_civilians"] and now >= self.cooldown.get(code, 0):
            self.cooldown = {k: t for k, t in self.cooldown.items() if t > now}
            self.cooldown[code] = now + 60
            task = asyncio.create_task(self._withdraw(code, alert))
            self.tasks.add(task)
            task.add_done_callback(self.tasks.discard)

    async def _protect(self, commander, code, alert):
        try:
            result = await self.request("qrf_protect", dict(commander_id=commander, idcode=code),
                                        object_id=commander)
            alert["qrf"] = result.get("status")
            if alert["qrf"] == "ineligible":
                self.qrf_until = 0
        except Exception as exc:
            alert["qrf"] = str(exc)[:160]

    async def _withdraw(self, code, alert):
        try:
            # Resolve idcode and recheck ownership, role and queue in the same UI tick.
            result = await self.request("civilian_flee", {"idcode": code}, object_id=code)
            alert["withdrawal"] = result.get("status")
        except Exception as exc:
            alert["withdrawal"] = str(exc)[:160]

    def observe(self, method, data):
        if not self.config["enabled"]:
            return
        now = self.clock()
        if method == "monitor_snapshot":
            self.conditions.clear()
            live = {s.get("idcode") or s["id"] for s in data.get("ships", [])}
            self.idle = {k: t for k, t in self.idle.items() if k in live}
        for ship in data.get("ships", []):
            key = ship.get("idcode") or ship["id"]
            ops = ship.get("operations") or {}
            if (civilian(ship) and ops.get("queued") == 0
                    and (ops.get("default") in ("Wait", "HoldPosition") or ops.get("default_failure"))):
                elapsed = now - self.idle.setdefault(key, now)
                if elapsed >= self.config["idle_threshold_minutes"] * 60:
                    self.conditions["idle", key] = dict(type="idle", id=key, minutes=int(elapsed / 60))
            else:
                self.idle.pop(key, None)
                self.conditions.pop(("idle", key), None)
        for station in data.get("stations", []):
            key = station.get("idcode") or station["id"]
            ops = station.get("operations") or {}
            balance, budget = number(ops.get("balance")), number(ops.get("recommended_budget"))
            if budget and budget > 0 and balance is not None and balance < budget * self.config["low_budget_ratio"]:
                self.conditions["low_budget", key] = dict(type="low_budget", id=key, balance=balance,
                                                           recommended_budget=budget)
            else:
                self.conditions.pop(("low_budget", key), None)
