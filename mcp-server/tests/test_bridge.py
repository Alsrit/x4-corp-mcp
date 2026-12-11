from __future__ import annotations

import asyncio
import json

import pytest

from x4_corp_mcp.bridge import BridgeNotConnected, BridgeRequestError, BridgeTimeout

from tests.conftest import MockX4, wait_until


async def test_ping_status_heartbeat_and_events(bridge, mock_x4):
    await mock_x4.hello()
    await wait_until(lambda: bridge.status()["ticking"])

    request_task = asyncio.create_task(bridge.request("ping"))
    request = await mock_x4.recv()
    assert request == {"type": "req", "id": request["id"], "method": "ping", "params": {}}
    await mock_x4.respond(request, {"pong": True})
    assert await request_task == {"pong": True}

    for i in range(5):
        await mock_x4.send({"type": "evt", "name": "test", "data": {"i": i}, "t": 1.0 + i})
    await wait_until(lambda: bridge.events()["buffered"] == 3)

    feed = bridge.events()
    assert [e["data"]["i"] for e in feed["events"]] == [2, 3, 4]
    assert feed["next_since"] == feed["events"][-1]["seq"]
    only = bridge.events(since=feed["events"][0]["seq"], name="test")
    assert [e["data"]["i"] for e in only["events"]] == [3, 4]

    status = bridge.status()
    assert status["connected"] is True
    assert status["ticking"] is True
    assert status["client"]["mod"] == "x4corp"

    # Stop heartbeats: the game UI is treated as not ticking.
    await asyncio.sleep(0.4)
    assert bridge.status()["ticking"] is False
    assert bridge.status()["connected"] is True


async def test_timeout_keeps_bridge_usable(bridge, mock_x4):
    await mock_x4.hello()
    await wait_until(lambda: bridge.connected)

    slow = asyncio.create_task(bridge.request("slow", timeout=0.15))
    request = await mock_x4.recv()
    with pytest.raises(BridgeTimeout):
        await slow
    await mock_x4.respond(request, {"late": True})

    # A failed request must not poison the correlation table.
    follow = asyncio.create_task(bridge.request("ping"))
    next_request = await mock_x4.recv()
    await mock_x4.respond(next_request, {"pong": True})
    assert await follow == {"pong": True}


async def test_request_error_is_raised(bridge, mock_x4):
    await mock_x4.hello()
    await wait_until(lambda: bridge.connected)

    task = asyncio.create_task(bridge.request("eval"))
    request = await mock_x4.recv()
    await mock_x4.send(
        {"type": "res", "id": request["id"], "ok": False, "error": "boom", "result": {}}
    )
    with pytest.raises(BridgeRequestError) as exc:
        await task
    assert "boom" in str(exc.value)


async def test_per_object_writer_queue(bridge, mock_x4):
    await mock_x4.hello()
    await wait_until(lambda: bridge.connected)

    first = asyncio.create_task(bridge.request("one", object_id="ship:1"))
    req1 = await mock_x4.recv()

    second = asyncio.create_task(bridge.request("two", object_id="ship:1"))
    with pytest.raises(asyncio.TimeoutError):
        await mock_x4.recv(timeout=0.1)

    await mock_x4.respond(req1, {"order": "first"})
    assert await first == {"order": "first"}

    req2 = await mock_x4.recv()
    assert req2["method"] == "two"
    await mock_x4.respond(req2, {"order": "second"})
    assert await second == {"order": "second"}

    # A different object is not blocked by ship:1's lock.
    third = asyncio.create_task(bridge.request("three", object_id="ship:2"))
    req3 = await mock_x4.recv()
    await mock_x4.respond(req3, {"order": "third"})
    assert await third == {"order": "third"}


async def test_reconnect_and_disconnect_errors(bridge):
    first = await MockX4.connect(bridge.bound_port)
    await first.hello()
    await wait_until(lambda: bridge.connected)

    await first.close()
    await wait_until(lambda: not bridge.connected)
    with pytest.raises(BridgeNotConnected):
        await bridge.request("ping")

    second = await MockX4.connect(bridge.bound_port)
    try:
        await second.hello()
        await wait_until(lambda: bridge.connected)
        task = asyncio.create_task(bridge.request("ping"))
        request = await second.recv()
        await second.respond(request, {"pong": True})
        assert await task == {"pong": True}
    finally:
        await second.close()


async def test_audit_log(bridge, mock_x4, tmp_path):
    await mock_x4.hello()
    await wait_until(lambda: bridge.connected)

    task = asyncio.create_task(bridge.request("ping"))
    request = await mock_x4.recv()
    await mock_x4.respond(request, {"pong": True})
    await task
    await asyncio.sleep(0.05)

    audit_path = tmp_path / "audit.jsonl"
    lines = [json.loads(line) for line in audit_path.read_text().splitlines()]
    assert any(entry.get("event") == "request" and entry.get("method") == "ping" for entry in lines)
