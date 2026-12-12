"""Async TCP NDJSON bridge between the MCP server and the X4 Lua mod.

The game is always the TCP client.  The server owns one active connection,
correlates ``req``/``res`` messages by integer id, stores the ``evt`` feed in a
ring buffer, and serialises mutating work per game object.
"""

from __future__ import annotations

import asyncio
import contextlib
import itertools
import json
import os
import time
from collections import deque
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from weakref import WeakValueDictionary

from .analytics import Analytics
from .watchdog import Watchdog


class BridgeError(RuntimeError):
    """Base class for bridge failures."""


class BridgeNotConnected(BridgeError):
    """No X4 client is currently connected."""


class BridgeTimeout(BridgeError):
    """The game did not answer a request in time."""


class BridgeRequestError(BridgeError):
    """The game answered ``ok: false``."""

    def __init__(self, method: str, error: str, result: Any = None) -> None:
        super().__init__(f"{method}: {error}")
        self.method = method
        self.error = error
        self.result = result


@dataclass(slots=True)
class EventRecord:
    seq: int
    name: str
    data: Any
    ts: float

    def as_dict(self) -> dict[str, Any]:
        return {
            "seq": self.seq,
            "name": self.name,
            "data": self.data,
            "ts": self.ts,
        }


def _truncate(value: Any, limit: int = 8000) -> Any:
    """Keep audit lines bounded without losing the shape of small payloads."""
    try:
        text = json.dumps(value, ensure_ascii=False, default=str)
    except Exception:
        return repr(value)[:limit]
    if len(text) <= limit:
        return value
    return text[:limit] + "...<truncated>"


class X4BridgeServer:
    def __init__(
        self,
        host: str = "127.0.0.1",
        port: int = 8765,
        *,
        event_buffer: int = 1000,
        request_timeout: float = 10.0,
        heartbeat_timeout: float = 4.0,
        audit_path: str | os.PathLike[str] | None = None,
        analytics_path: str | os.PathLike[str] | None = None,
        max_line_bytes: int = 2 * 1024 * 1024,
    ) -> None:
        self.host = host
        self.port = port
        self.event_buffer = event_buffer
        self.request_timeout = request_timeout
        self.heartbeat_timeout = heartbeat_timeout
        self.max_line_bytes = max_line_bytes

        if audit_path is None:
            audit_path = Path.home() / ".local/state/x4-corp-mcp/audit.jsonl"
        self.audit_path = Path(audit_path) if audit_path is not None else None

        self._server: asyncio.AbstractServer | None = None
        self._writer: asyncio.StreamWriter | None = None
        self._reader: asyncio.StreamReader | None = None
        self._write_queue: asyncio.Queue[tuple[int, bytes] | None] | None = None
        self._client_task: asyncio.Task[Any] | None = None
        self._writer_task: asyncio.Task[Any] | None = None

        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._ids = itertools.count(1)
        self._object_locks: WeakValueDictionary[str, asyncio.Lock] = WeakValueDictionary()
        self._operation_locks: WeakValueDictionary[str, asyncio.Lock] = WeakValueDictionary()
        self._op_cache: dict[str, dict[str, Any] | None] = {}
        self.generation = 0

        self._events: deque[EventRecord] = deque(maxlen=event_buffer)
        self._event_seq = 0
        self._event_waiters: list[asyncio.Event] = []
        self.analytics = Analytics(state_path=analytics_path)
        self.watchdog = Watchdog(self.request)

        self._client_info: dict[str, Any] = {}
        self._connected_at: float | None = None
        self._last_msg = 0.0
        self._last_hb = 0.0
        self._last_error: str | None = None
        self._audit_lock = asyncio.Lock()
        self._closed = False

    # ------------------------------------------------------------------ life
    @property
    def connected(self) -> bool:
        return self._writer is not None and not self._writer.is_closing()

    @property
    def bound_port(self) -> int:
        if self._server and self._server.sockets:
            return int(self._server.sockets[0].getsockname()[1])
        return self.port

    async def start(self) -> None:
        if self._server is not None:
            return
        self._server = await asyncio.start_server(
            self._handle_client,
            host=self.host,
            port=self.port,
            limit=self.max_line_bytes,
        )
        await self._audit({"event": "listen", "host": self.host, "port": self.bound_port})

    async def stop(self) -> None:
        self.watchdog.reset()
        self._closed = True
        if self._server is not None:
            self._server.close()
            with contextlib.suppress(Exception):
                await self._server.wait_closed()
            self._server = None

        writer = self._writer
        self._writer = None
        self._reader = None
        if self._write_queue is not None:
            with contextlib.suppress(asyncio.QueueFull):
                self._write_queue.put_nowait(None)
        if writer is not None:
            writer.close()
            with contextlib.suppress(Exception):
                await writer.wait_closed()

        for task in (self._writer_task, self._client_task):
            if task is not None:
                task.cancel()
                with contextlib.suppress(asyncio.CancelledError, Exception):
                    await task
        self._writer_task = None
        self._client_task = None
        self._fail_pending(BridgeNotConnected("bridge stopped"))
        write = self.analytics.flush()
        if write:
            await write
        await self._audit({"event": "stop"})

    # --------------------------------------------------------------- client
    async def _handle_client(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        old_writer = self._writer
        old_queue = self._write_queue
        self._reader = reader
        self._writer = writer
        self._write_queue = asyncio.Queue()
        self._client_task = asyncio.current_task()
        self.generation += 1
        self._op_cache.clear()
        self._client_info = {}
        self._connected_at = time.monotonic()
        self._last_msg = self._connected_at
        self._last_hb = 0.0
        self._last_error = None

        # Swap queues and fail only the old session's requests before yielding.
        if old_queue is not None:
            with contextlib.suppress(asyncio.QueueFull):
                old_queue.put_nowait(None)
        if old_writer is not None and old_writer is not writer:
            self.watchdog.reset()
            self._fail_pending(BridgeNotConnected("client reconnected"))
            old_writer.close()

        peer = writer.get_extra_info("peername")
        assert self._write_queue is not None
        my_writer_task = asyncio.create_task(
            self._writer_loop(self._write_queue, writer),
            name="x4bridge-writer",
        )
        self._writer_task = my_writer_task

        try:
            await self._audit({"event": "client_connected", "peer": str(peer)})
            while self._writer is writer:
                line = await reader.readline()
                if not line or self._writer is not writer:
                    break
                if len(line) > self.max_line_bytes:
                    self._last_error = "line exceeds max size"
                    break
                self._last_msg = time.monotonic()
                try:
                    msg = json.loads(line)
                except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                    self._last_error = f"bad json: {exc}"
                    await self._audit({"event": "bad_json", "error": str(exc)})
                    continue
                if isinstance(msg, dict):
                    await self._dispatch(msg)
        except (asyncio.CancelledError, ConnectionError, OSError, ValueError, asyncio.LimitOverrunError) as exc:
            if not isinstance(exc, asyncio.CancelledError):
                self._last_error = f"client error: {exc}"
        finally:
            if self._writer is writer:
                self.watchdog.reset()
                self._writer = None
                self._reader = None
                self._write_queue = None
                self._fail_pending(BridgeNotConnected("client disconnected"))
            with contextlib.suppress(Exception):
                writer.close()
                await writer.wait_closed()
            my_writer_task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await my_writer_task
            if self._writer_task is my_writer_task:
                self._writer_task = None
            if self._client_task is asyncio.current_task():
                self._client_task = None
            await self._audit({"event": "client_disconnected", "error": self._last_error})

    async def _writer_loop(
        self, queue: asyncio.Queue[tuple[int, bytes] | None], writer: asyncio.StreamWriter
    ) -> None:
        try:
            while True:
                item = await queue.get()
                if item is None:
                    return
                req_id, line = item
                if req_id not in self._pending or self._pending[req_id].done():
                    continue
                writer.write(line)
                await writer.drain()
        except OSError:
            writer.close()

    async def _dispatch(self, msg: dict[str, Any]) -> None:
        kind = msg.get("type")
        if kind == "res":
            req_id = msg.get("id")
            if type(req_id) is int:
                future = self._pending.pop(req_id, None)
                if future is not None and not future.done():
                    future.set_result(msg)
            return
        if kind == "evt":
            self._event_seq += 1
            record = EventRecord(
                seq=self._event_seq,
                name=str(msg.get("name") or "event"),
                data=msg.get("data"),
                ts=float(msg.get("t") or time.time()),
            )
            self._events.append(record)
            if record.name == "game_loaded":
                self.generation += 1
                self._op_cache.clear()
                self._fail_pending(BridgeNotConnected("game loaded"))
                self.analytics.reset()
                self.analytics.flush()
                self.watchdog.reset()
            elif isinstance(record.data, dict):
                self.analytics.event(record.name, record.data)
                self.watchdog.event(record.name, record.data)
            for waiter in self._event_waiters:
                waiter.set()
            self._event_waiters.clear()
            return
        if kind == "hb":
            self._last_hb = time.monotonic()
            self._client_info["ticking"] = bool(msg.get("ticking"))
            for key in ("game_time", "tx_queued", "rx_buffered", "dropped_events"):
                if key in msg:
                    self._client_info[key] = msg[key]
            return
        if kind == "hello":
            self._client_info = dict(msg)
            self._client_info.pop("type", None)
            return
        await self._audit({"event": "unknown_message", "kind": kind})

    def _fail_pending(self, exc: Exception) -> None:
        pending = list(self._pending.items())
        self._pending.clear()
        for _, future in pending:
            if not future.done():
                future.set_exception(exc)

    # -------------------------------------------------------------- requests
    async def request(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        *,
        timeout: float | None = None,
        object_id: str | int | None = None,
        operation_id: str | None = None,
    ) -> Any:
        """Send one request and await the matching response.

        ``object_id`` serialises calls that touch the same game object, so a
        second mutation cannot overtake an in-flight read-after-write check.
        ``operation_id`` provides idempotency: a repeated call with the same
        ``operation_id`` returns the cached outcome instead of duplicating
        financial transfers, ship orders or plot reservations.
        """
        generation = self.generation

        def remember(outcome: dict[str, Any] | None) -> None:
            if operation_id and generation == self.generation:
                if len(self._op_cache) >= 500:
                    self._op_cache.pop(next(iter(self._op_cache)))
                self._op_cache[operation_id] = outcome

        async def _run() -> Any:
            if generation != self.generation:
                raise BridgeNotConnected("game session changed")
            if operation_id and operation_id in self._op_cache:
                cached = self._op_cache[operation_id]
                if cached is None:
                    raise BridgeTimeout(f"{method}: previous outcome unknown; inspect game state before retry")
                return {**cached, "idempotent_replay": True}
            try:
                res = await self._request_unlocked(method, params, timeout, object_id, operation_id)
            except (BridgeTimeout, asyncio.CancelledError):
                # A lost response is not evidence that the game skipped a debit.
                remember(None)
                raise
            if isinstance(res, dict):
                remember(dict(res))
            return res

        async with contextlib.AsyncExitStack() as locks:
            if operation_id:
                await locks.enter_async_context(self._operation_locks.setdefault(operation_id, asyncio.Lock()))
            if object_id is not None:
                await locks.enter_async_context(self._object_locks.setdefault(str(object_id).strip(), asyncio.Lock()))
            return await _run()

    async def _request_unlocked(
        self,
        method: str,
        params: dict[str, Any] | None,
        timeout: float | None,
        object_id: str | int | None,
        operation_id: str | None,
    ) -> Any:
        writer = self._writer
        queue = self._write_queue
        if writer is None or queue is None or writer.is_closing():
            raise BridgeNotConnected("X4 is not connected")

        req_id = next(self._ids)
        payload = {"type": "req", "id": req_id, "method": method, "params": params or {}}
        try:
            line = json.dumps(payload, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode() + b"\n"
        except (TypeError, ValueError, RecursionError) as exc:
            raise BridgeError(f"{method}: invalid JSON payload: {exc}") from exc
        if len(line) > self.max_line_bytes:
            raise BridgeError(f"{method}: request exceeds {self.max_line_bytes} bytes")
        future: asyncio.Future[dict[str, Any]] = (
            asyncio.get_running_loop().create_future()
        )
        self._pending[req_id] = future
        queue.put_nowait((req_id, line))

        started = time.monotonic()
        try:
            msg = await asyncio.wait_for(
                future, timeout=self.request_timeout if timeout is None else timeout
            )
        except asyncio.TimeoutError as exc:
            self._pending.pop(req_id, None)
            await self._audit(
                {
                    "event": "request_timeout",
                    "method": method,
                    "object_id": object_id,
                    "operation_id": operation_id,
                    "duration": round(time.monotonic() - started, 4),
                }
            )
            raise BridgeTimeout(f"{method}: no response in time") from exc
        finally:
            self._pending.pop(req_id, None)

        duration = time.monotonic() - started
        ok = bool(msg.get("ok", True))
        result = msg.get("result")
        error = msg.get("error") or (result.get("error") if isinstance(result, dict) else None)
        await self._audit(
            {
                "event": "request",
                "method": method,
                "params": _truncate(params or {}),
                "ok": ok,
                "error": _truncate(error),
                "duration": round(duration, 4),
            }
        )
        if not ok:
            raise BridgeRequestError(method, str(error or "unknown error"), result)
        if isinstance(result, dict):
            self.analytics.observe(method, result)
            if method in ("list_fleets", "list_stations", "monitor_snapshot"):
                self.watchdog.observe(method, result)
        return result

    async def monitor(self) -> None:
        while True:
            await asyncio.sleep(60)
            if self.status()["ticking"]:
                with contextlib.suppress(BridgeError):
                    await self.request("monitor_snapshot" if self.watchdog.config["enabled"] else "empire_overview")

    # ---------------------------------------------------------------- events
    def events(
        self, *, limit: int = 50, since: int = 0, name: str | None = None
    ) -> dict[str, Any]:
        limit = max(1, min(int(limit), self.event_buffer))
        selected = [
            ev.as_dict()
            for ev in self._events
            if ev.seq > since and (name is None or ev.name == name)
        ]
        selected = selected[-limit:]
        return {
            "events": selected,
            "count": len(selected),
            "next_since": selected[-1]["seq"] if selected else since,
            "buffered": len(self._events),
        }

    async def wait_for_event(self, timeout: float = 5.0) -> bool:
        waiter = asyncio.Event()
        self._event_waiters.append(waiter)
        try:
            await asyncio.wait_for(waiter.wait(), timeout)
            return True
        except asyncio.TimeoutError:
            return False
        finally:
            with contextlib.suppress(ValueError):
                self._event_waiters.remove(waiter)

    # ---------------------------------------------------------------- status
    def status(self) -> dict[str, Any]:
        now = time.monotonic()
        connected = self.connected
        hb_age = None if self._last_hb == 0 else round(now - self._last_hb, 3)
        msg_age = None if self._last_msg == 0 else round(now - self._last_msg, 3)
        ticking = bool(
            connected
            and self._last_hb > 0
            and (now - self._last_hb) < self.heartbeat_timeout
            and self._client_info.get("ticking", True)
        )
        return {
            "connected": connected,
            "ticking": ticking,
            "port": self.bound_port,
            "connected_for": (
                round(now - self._connected_at, 3)
                if connected and self._connected_at
                else None
            ),
            "heartbeat_age": hb_age,
            "message_age": msg_age,
            "client": dict(self._client_info),
            "pending_requests": len(self._pending),
            "events_buffered": len(self._events),
            "last_error": self._last_error,
            "audit_log": str(self.audit_path) if self.audit_path else None,
        }

    # ----------------------------------------------------------------- audit
    async def _audit(self, entry: dict[str, Any]) -> None:
        if self.audit_path is None:
            return
        record = {
            "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            **entry,
        }
        line = json.dumps(record, ensure_ascii=False, default=str) + "\n"
        async with self._audit_lock:
            try:
                self.audit_path.parent.mkdir(parents=True, exist_ok=True)
                await asyncio.to_thread(self._append_audit, line)
            except OSError:
                # Auditing must never break the bridge.
                pass

    def _append_audit(self, line: str) -> None:
        assert self.audit_path is not None
        with open(self.audit_path, "a", encoding="utf-8") as fh:
            fh.write(line)
