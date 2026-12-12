from __future__ import annotations

from x4_corp_mcp.server import build_server, transport_security


async def test_all_required_tools_registered():
    server = build_server()
    tools = await server.list_tools()
    names = {tool.name for tool in tools}
    assert {
        "x4_status",
        "x4_ping",
        "x4_empire_overview",
        "x4_list_fleets",
        "x4_list_stations",
        "x4_catalog_search",
        "x4_get_events",
        "x4_mods_inspect",
        "x4_eval",
    } <= names


def test_transport_security_is_loopback_only():
    settings = transport_security()
    assert settings.enable_dns_rebinding_protection is True
    assert all(host.startswith(("127.0.0.1:", "localhost:", "[::1]:")) for host in settings.allowed_hosts)
    assert all(
        origin.startswith(("http://127.0.0.1:", "http://localhost:"))
        for origin in settings.allowed_origins
    )
    assert "http://evil.example" not in settings.allowed_origins


class _FakeBridge:
    def status(self):
        return {"connected": True, "ticking": True, "client": {"mod": "x4corp"}}

    async def request(self, method, params=None, timeout=None):
        assert method == "status"
        return {"ok": True, "status": {"game_time": 12.5, "player_name": "Tester"}}

    def events(self, **kwargs):
        return {"events": [], "count": 0, "next_since": 0, "buffered": 0}


async def test_status_tool_merges_game_and_mods(monkeypatch):
    import x4_corp_mcp.server as server_module

    monkeypatch.setattr(server_module, "_bridge", _FakeBridge())
    mcp = build_server()
    result = await mcp.call_tool("x4_status", {})
    payload = result.structured_content
    assert payload["game"]["status"]["player_name"] == "Tester"
    assert payload["bridge"]["ticking"] is True
    # Verify minified JSON without indent=2 newlines
    assert "\n" not in result.content[0].text


async def test_core_profile_and_trimmed_schemas():
    core = build_server(profile="core")
    tools = await core.list_tools()
    assert len(tools) == 16
    assert any(t.name == "x4_brief" for t in tools)
    for t in tools:
        assert t.output_schema is None
        assert "title" not in (t.input_schema or {})

