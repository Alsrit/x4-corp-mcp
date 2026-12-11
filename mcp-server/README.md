# x4-corp-mcp server

Python MCP server for the X4 Corp bridge. The X4 mod dials the TCP NDJSON
endpoint on `127.0.0.1:8765`; MCP clients use the local HTTP endpoint on
`127.0.0.1:8766`.

```bash
uv sync --dev
uv run pytest
uv run x4-corp-mcp
```
