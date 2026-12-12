# x4-corp-mcp

MCP server and in-game bridge for **X4: Foundations 9.00+**. The goal is a
mod-compatible, read-only-first view of the player corporation: money, fleets,
stations, live catalogs (including modded orders/wares), mission events and
mod/debuglog diagnostics. Later stages add write operations with read-after-write
verification and per-object queues.

## Status

This repository contains the **Stage 0 transport spike** and the **Stage 1
read-only scaffold**:

- native Linux TCP bridge for the X4 LuaJIT UI sandbox;
- additive X4 extension (UI + Mission Director), no vanilla UI patches and no
  dependency on `sn_mod_support_apis`;
- local Python MCP server with read-only tools, an event feed, mod/debuglog
  inspection and a development-only `x4_eval`;
- unit tests plus two real integration tests (`luajit` + `x4bridge.so` against
  the Python bridge).

The game must run with **Protected UI Mode off** (`<uisafemode>false</uisafemode>`
in `config.xml`, or disabled in Settings → Extensions). Without it the sandbox
blocks `package.loadlib`, so the native bridge cannot load.

## Layout

```
bridge-native/          x4bridge.c, Makefile, standalone luajit test
x4-mod/x4corp/          X4 extension: content.xml, ui.xml, ui/*.lua, md/*.xml
mcp-server/             Python package, MCP tools, TCP bridge, tests
PLAN.md                 architecture and roadmap
```

## Architecture

```
X4 UI Lua (LuaJIT)                    x4-corp-mcp (Python)
┌─────────────────────────┐           ┌──────────────────────────────┐
│ md/x4corp_md.xml        │           │ TCP NDJSON 127.0.0.1:8765    │
│   events -> raise_lua   │           │  req/res correlation by id   │
│ ui/transport.lua        │  TCP      │  evt ring buffer             │
│   non-blocking tick ────┼──────────>│  per-object writer queue     │
│ ui/state.lua            │  NDJSON   │  heartbeat -> ticking        │
│   pcall(engine API)     │           │  JSONL audit log             │
│ ui/json.lua             │           │ HTTP MCP 127.0.0.1:8766      │
└─────────────────────────┘           └──────────────────────────────┘
```

The game is always the TCP client. It reconnects with exponential backoff after
a save load, `/reloadui`, or a server restart.

## Build the native bridge

Requirements: `gcc`, `make`, LuaJIT headers (`/usr/include/luajit-2.1`).

```bash
cd bridge-native
make                 # builds x4bridge.so
make test            # luajit test_luajit.lua against a real local TCP server
```

The module is deliberately built **without** `-lluajit-5.1`. Its `lua_*`
symbols resolve from the host process, so loading it never creates a second Lua
runtime inside X4. `ldd x4bridge.so` should show only libc.

`make deploy` copies the built module to `x4-mod/x4corp/x4bridge.so` for a
ready-to-install extension directory.

## Install the X4 extension

1. Build and deploy the module (`make -C bridge-native deploy`).
2. Copy or symlink the extension directory:

   ```bash
   ln -s "$PWD/x4-mod/x4corp" \
     "$HOME/Games/SteamLibrary/steamapps/common/X4 Foundations/extensions/x4corp"
   ```

   (or copy it if you prefer; the extension name/folder must be `x4corp`).
3. Disable Protected UI Mode and restart X4.
4. Start the MCP server before loading a save, or let the mod reconnect later.

`content.xml` uses `save="0"`: the scaffold does not intentionally write save
data, and is marked accordingly.

## Run the MCP server

```bash
cd mcp-server
uv sync --dev
uv run x4-corp-mcp
```

- Game bridge: `127.0.0.1:8765` (NDJSON).
- MCP Streamable HTTP: `http://127.0.0.1:8766/mcp`.
- DNS-rebinding protection only allows loopback `Host`/`Origin` values.
- Audit log: `~/.local/state/x4-corp-mcp/audit.jsonl`.
- Override with `X4CORP_BRIDGE_HOST`, `X4CORP_BRIDGE_PORT`,
  `X4CORP_MCP_HOST`, `X4CORP_MCP_PORT`, `X4CORP_AUDIT_LOG`.

## MCP tools (Stage 1)

| Tool | Purpose |
|---|---|
| `x4_status` | Bridge health, `ticking`, in-game time/version, mod summary |
| `x4_ping` | Round-trip ping through Lua |
| `x4_empire_overview` | Money, ship/station/build/alert counts |
| `x4_list_fleets` | Player ships and commander grouping |
| `x4_list_stations` | Player stations and module counts |
| `x4_catalog_search` | Live orders, wares, factions, sectors (mod-aware) |
| `x4_get_events` | Ring buffer of MD events |
| `x4_mods_inspect` | `extensions/*/content.xml` graph + `debuglog.txt` tail |
| `x4_eval` | Development escape hatch: isolated Lua snippet |

## Scouting and troubleshooting (X4 9.00)

- `x4_get_sector_intel` returns `gates` and player `deployed` objects. Check
  `gates_available` / `deployed_available` before interpreting an empty result.
  For a connected gate into an unknown sector, use `x4_ship_give_order` with
  `order_id="MoveWait"` and `params={"gate":"<entry ID>"}`.
- `Explore` accepts `{"targetspace":"<sector or gate ID>"}` or
  `{"destination":{"sector":"<ID>","x":0,"y":0,"z":0},"radius":100000}`.
  Positions and radii are in metres. Position-based `MoveTo` maps to `MoveWait`
  when no selectable `MoveTo` exists.
- `x4_ship_get_orders` shows onboard deployables, ware-to-macro mapping and
  queued reservations. `x4_ship_deploy_object` takes `ship_id`, `sector_id`,
  `macro` (or onboard ware), `x,y,z` and optional `amount` (default 1).
  `x4_ship_repair_resupply` with `action="equip"` adds counts by macro;
  `budget` caps the total in credits. If an error includes `build_task_id`,
  inspect that task before retrying.
- `x4_corp_diagnostics.failed_ships` includes subordinates with a reported
  default-order failure. `operations` in fleet and order results shows stored
  drones, recent failures and the skill ceiling for trade/mining. Actual
  range can be lower due to order settings or restrictions. A past failure
  alone does not establish that a ship is currently idle.

## Protocol (NDJSON)

Lua → Python:

```json
{"type":"hello","protocol":1,"mod":"x4corp","version":"0.1.0"}
{"type":"hb","ticking":true,"t":123.4,"game_time":42.5}
{"type":"res","id":7,"ok":true,"result":{"pong":true}}
{"type":"evt","name":"object_destroyed","data":{...},"t":123.5}
```

Python → Lua:

```json
{"type":"req","id":7,"method":"ping","params":{}}
```

Methods: `ping`, `status`, `catalog`, `empire_overview`, `list_fleets`,
`list_stations`, `eval`. Unknown methods return `{"ok":false,"error":...}`.
`ticking` is derived from heartbeat freshness, so a minimised/paused UI is
reported honestly while TCP may remain open.

MD events cross the `raise_lua_event` boundary as a scalar pipe-delimited
string (`object_destroyed|<idcode>`, `trade_completed|<ware>|<buyer>|<seller>`,
etc.), because X4 does not reliably pass Lua tables through that channel. The
Lua transport parses the string into the `evt.data` object shown above.

## Tests

```bash
make -C bridge-native test
cd mcp-server && uv run pytest
```

The Python suite covers:

- NDJSON correlation, timeouts, reconnect, heartbeat/`ticking`, event ring,
  per-object ordering and the audit log;
- `content.xml` parsing, dependency graph/cycles and `debuglog.txt` errors;
- MCP tool registration and loopback-only transport security;
- real `luajit` + `x4bridge.so` ↔ Python round-trips, including the actual
  `ui/transport.lua` + `ui/state.lua` modules loaded by a fake engine harness.

## Notes and limitations

- This is a scaffold. Exact X4 C-API property availability varies by game
  build/DLC; every engine call is wrapped in `pcall` and reports per-field
  errors instead of crashing the UI tick.
- `GetSectors` is exposed as a Lua helper in some builds; the state module
  falls back to the C export and reports a clear error when neither exists.
- The `x4_eval` tool is an escape hatch intended for development. It runs
  arbitrary Lua with a `_G` fallback environment; do not expose the MCP port
  beyond loopback.
- No write operations, autosave triggers or read-after-write checks are
  implemented yet (Stage 2+).
- `x4bridge.so` is a build artifact and is intentionally gitignored.
