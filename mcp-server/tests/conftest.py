from __future__ import annotations

import asyncio
import json
from typing import Any

import pytest

from x4_corp_mcp.bridge import X4BridgeServer


async def wait_until(predicate, timeout: float = 3.0, interval: float = 0.01) -> None:
    deadline = asyncio.get_running_loop().time() + timeout
    while asyncio.get_running_loop().time() < deadline:
        if predicate():
            return
        await asyncio.sleep(interval)
    raise AssertionError("condition not met in time")


class MockX4:
    """Minimal X4-side TCP client used by bridge tests."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.reader = reader
        self.writer = writer

    @classmethod
    async def connect(cls, port: int) -> "MockX4":
        reader, writer = await asyncio.open_connection("127.0.0.1", port)
        return cls(reader, writer)

    async def send(self, obj: dict[str, Any]) -> None:
        self.writer.write(json.dumps(obj).encode() + b"\n")
        await self.writer.drain()

    async def recv(self, timeout: float = 1.0) -> dict[str, Any]:
        line = await asyncio.wait_for(self.reader.readline(), timeout)
        assert line, "server closed the connection"
        return json.loads(line)

    async def hello(self, *, ticking: bool = True) -> None:
        await self.send({"type": "hello", "protocol": 1, "mod": "x4corp", "version": "test"})
        await self.send({"type": "hb", "ticking": ticking, "game_time": 42.0})

    async def respond(self, request: dict[str, Any], result: Any) -> None:
        await self.send({"type": "res", "id": request["id"], "ok": True, "result": result})

    async def close(self) -> None:
        self.writer.close()
        try:
            await self.writer.wait_closed()
        except Exception:
            pass


@pytest.fixture
async def bridge(tmp_path):
    server = X4BridgeServer(
        port=0,
        request_timeout=1.0,
        heartbeat_timeout=0.3,
        event_buffer=3,
        audit_path=tmp_path / "audit.jsonl",
    )
    await server.start()
    try:
        yield server
    finally:
        await server.stop()


@pytest.fixture
async def mock_x4(bridge):
    client = await MockX4.connect(bridge.bound_port)
    try:
        yield client
    finally:
        await client.close()
