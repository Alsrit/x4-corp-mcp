# x4-corp-mcp

MCP server and in-game bridge for **X4: Foundations 9.00+**. Start with
`x4_brief`, then inspect or manage fleets, stations, personnel and markets by
ID. The full profile exposes **68 tools**; `X4CORP_PROFILE=core` keeps the
16-tool subset. Orders and economic writes use per-object queues.

## Status

Components:

- native Linux TCP bridge for the X4 LuaJIT UI sandbox;
- additive X4 extension (UI + Mission Director), no vanilla UI patches and no
  dependency on `sn_mod_support_apis`;
- local Python MCP server with management tools, an event feed, mod/debuglog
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

`content.xml` uses `save="0"`. Orders, purchases and other changes made
through the game still persist when you save.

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

## MCP tools

| Tool | Purpose |
|---|---|
| `x4_brief` | Compact snapshot, recent events, hourly `pnl` and watchdog `alerts`; pass `since` for deltas |
| `x4_status` | Bridge health, `ticking`, in-game time/version, mod summary |
| `x4_ping` | Round-trip ping through Lua |
| `x4_empire_overview` | Money, ship/station/build/alert counts |
| `x4_list_fleets` | Player ships and commander grouping |
| `x4_list_stations` | Player stations and module counts |
| `x4_catalog_search` | Live orders, wares, factions, sectors (mod-aware) |
| `x4_get_events` | Ring buffer of MD events |
| `x4_mods_inspect` | `extensions/*/content.xml` graph + `debuglog.txt` tail |
| `x4_eval` | Development escape hatch: isolated Lua snippet |

### Management groups

- **Ships and fleets:** `x4_ship_get_orders`, `x4_order_capabilities`,
  `x4_ship_give_order`, `x4_ship_manage_orders`, fleet assignment/rename,
  batch orders and renames, deployables, turrets, drones and group flags.
- **Economy and policy:** `x4_market_scan`, `x4_trade_execute`, station
  economy, budgets, funds, ware policies, trade rules, blacklists and responses.
- **Construction and research:** station projects, plots, plans, builders,
  build storage/tasks, modules, shipyard quotes, loadouts, purchase, repair,
  resupply, sale and `x4_research_manage`.
- **Intelligence:** sector intel and tactical snapshots, crew and post
  assignment, diplomacy, logbook, corporate diagnostics and autosave.

### Planning and monitoring (full profile)

- `x4_treasury_rebalance(target_ratio=1.0, sweep_above_ratio=1.5,
  min_player_reserve=1000000)` previews whole-credit transfers. Stations
  above 150% of budget return their surplus down to 100%, then the lowest
  balance/budget ratios receive funding first. Missing or nonpositive budgets
  are skipped. `expected_player_balance` is a forecast. With `execute=true`,
  inspect `plan[].verified` and `error`: a failed sweep cannot fund top-ups.
- `x4_auto_deploy_fleet(role="mine", max_jumps=1, only_idle=true)` previews
  default orders for independent AI ships. Optionally restrict `ship_ids`.
  Solid and liquid miners rotate through compatible resources with buyers.
  Below three stars, `MiningRoutine_Basic` needs local demand; advanced
  miners and container traders can sell up to the pilot's jump limit.
  `role="trade"` uses `TradeRoutine` if selectable or the vanilla player
  wrapper `TradeRoutine_Advanced`. Review `skipped` and `warnings` before
  passing `execute=true`. Each order is verified independently.
- `x4_factory_advisor(sector_id=None, max_jumps=3, wares=None, top=8)`
  ranks positive deficits (`deficit_index` = buy units minus sell units)
  across known markets, or within the specified gate radius. Prices are
  demand-weighted; the demand/supply ratio is null for zero supply. Hubs
  are ranked by local demand. Production costs and recipes are not included.
- `x4_factory_advisor(mode="terran", shipyard_tier="medium",
  factory_sunlight="13%", energy_site_sunlight="714%")` computes an offline
  Terran production chain, workforce, storage, mining and freight requirements.
  Omit the energy site for local solar. Ship demand uses estimated class bills
  of materials; use `shipyard_tier="none"` with `module_targets` or
  `sell_per_hour` to size production independently of a shipyard.
- Matching opportunity previews share a 12-second snapshot. Fleet execution
  refreshes it. For batches and `execute=true`, pass a unique `operation_id`
  and reuse it only on retries. Per-item outcomes are cached for the current
  connection/save (500 entries). Inspect unconfirmed writes before retrying.
- `x4_profit_report(window_minutes=60, top=10)` counts completed trades.
  Revenue is gross sales; net flow subtracts purchases; ROI is net flow
  divided by purchases, not return on fleet capital. Internal transfers are
  neutral. `cr_per_hour.trades` uses the requested window, while `.balance`
  uses elapsed time between the first and last balance samples (including
  non-trade spending). Missing rates are null. `by_object` uses MD idcodes;
  zero/nonpositive earners use fleet IDs. Legacy events count as `unpriced`.
  `trend` reports net Cr/hour over 15 and 60 minutes and the elapsed session
  (host time, not SETA). A game load starts a new session. Server restarts
  retain session totals, up to 20,000 trades and 4,096 balance samples in
  `~/.local/state/x4-corp-mcp/analytics.json`. Set `X4CORP_ANALYTICS_PATH`
  to override the file or to an empty string to disable persistence.
  Writes are atomic, throttled to ten seconds and flushed at shutdown.
- `x4_find_opportunities(mode="all", wares=["ore"], max_jumps=2)` scans
  discovered resources and station offers once. `mining` and `trade` rank
  potential proceeds or margin divided by `1 + jumps` over active gate links.
  `known_only=false` allows undiscovered links where the engine exposes them.
  Volumes are ware units, before cargo capacity, restrictions or travel costs.
- `x4_scout_plan(action="satellites", sector_id="…", ship_ids=["…"])`
  previews a queue. Pass `execute=true` to issue orders. Omitting ships
  selects free scouts; explicit ships can append deployments. Satellites
  cover stations and gates within 30/75 km. `probes` samples a 25 km grid
  within ±100 km of sector centre at y=0, skipping points within 3 km of
  existing probes. Both use the player's sector by default and subtract
  queued reservations. `gates` searches all known sectors by default and
  sends one free ship per unknown exit. Local scouts are preferred by
  distance, then remote scouts by known gate hops. Check `unassigned` and each order's
  `verified` flag; a failed write stops the batch without undoing prior orders.
- `x4_find_best_crew(role="manager", min_stars=3)` ranks management,
  piloting, engineering or boarding (morale breaks ties) for `manager`,
  `pilot`, `service` or `marine`. Pass `entity_id` to `x4_assign_crew_post`.
  Non-entity crew have a container-scoped `person_seed` instead; these need
  promotion/transfer in game before entity assignment.
- `x4_blueprint_tracker(faction="argon", category="modules")` compares the
  trader catalogue with owned blueprints. Also accepts `ships`, `equipment`,
  `all`, and `target_macros`. Empty faction means no faction filter.
  Prices follow the vanilla trader; licence restrictions can still prevent
  purchase. `remaining_credits` is the shortfall. ETA uses balance growth
  when available, otherwise net trade rate. Unknown targets appear in `unmatched`.
- `x4_watchdog_config()` returns settings and alerts. Monitoring defaults to
  enabled, a 10-minute idle threshold and 25% of recommended station budget.
  A minute timer samples the empire while the bridge ticks; brief/list calls
  also update observations. Empty queues with a wait default or failed
  behaviour count as idle. `auto_flee_civilians=true` opts into priority
  `Flee` orders for attacked AI miners/traders (one attempt per idcode per
  minute, existing Flee orders skipped). Set `qrf_commander_id` to a ship
  component ID to dispatch a piloted, unoccupied commander with an empty
  queue to protect the attacked player's ship or station position for 120 s.
  Self-targets are excluded; cooldown is 120 host seconds. QRF starts off;
  pass `qrf_commander_id=""` to turn it off. Settings last for the server session.

Update **both** `ui/*.lua` and `md/x4corp_md.xml` in the extension and
restart the MCP server and game after upgrading. The MD companion supplies
trade amounts, unit prices, ownership flags and attacked object IDs.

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
  inspect that task before retrying. `verified` checks the task and its
  associated `Equip` order, not delivery. For an idle ship with one existing
  queued modification, pass the same ship and yard with `action="bind_equip"`
  and no deployables. This neither buys another task nor transfers credits.
- `x4_corp_diagnostics.failed_ships` includes subordinates with a reported
  default-order failure. `operations` in fleet and order results shows stored
  drones, recent failures and the skill ceiling for trade/mining. Actual
  range can be lower due to order settings or restrictions. A past failure
  alone does not establish that a ship is currently idle.

## Station construction

1. Use `x4_design_station_plan` with `modules=[{"macro":"...", "count":2}, ...]`.
   Add docks and piers to the Terran advisor's `stations` lists. Explicit
   coordinates pin modules. The layout checks hull boxes and approach corridors;
   dimensions outside the calibrated Terran set are class estimates.
2. With no other menu open, call `x4_station_project` with the imported
   `plan_id`, `apply_plan=true`, and either an empty `station_id` or a
   `sector_id`, position and the returned `recommended_plot_size` fields
   (`size_x`, `size_y`, `size_z` in metres). The vanilla planner opens and
   confirms automatically. `plan_status="applied"` indicates verified modules.
3. Set `fund_build_storage` to a credit cap, separate from plot payment.
   The transfer is limited to the current deficit and available player funds.
   If `budget_pending`, query again with the station ID and a funding cap,
   without reapplying the plan. Hire a builder separately when required.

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

Methods include `ping`, `status`, `catalog`, `empire_overview`, `list_fleets`,
`list_stations`, `monitor_snapshot`, `scout_snapshot`, `opportunity_snapshot`,
`best_crew`, `blueprint_snapshot`, `civilian_flee`, `qrf_protect` and `eval`.
Unknown methods return `{"ok":false,"error":...}`.
`ticking` is derived from heartbeat freshness, so a minimised/paused UI is
reported honestly while TCP may remain open.

MD events cross the `raise_lua_event` boundary as a scalar pipe-delimited
string (`object_destroyed|<idcode>`, `trade_completed|ware|buyer|seller|amount|unitCr|playerBuys|playerSells`,
etc.), because X4 does not reliably pass Lua tables through that channel. The
Lua transport parses the string into the `evt.data` object shown above.

## Tests and deployment

```bash
make -C bridge-native test
make check-lua  # luajit -bl for every extension UI module
make test       # check-lua, full pytest suite, git diff --check
make deploy     # copy and byte-compare UI Lua and MD XML in an installed mod
```

The root Makefile uses `mcp-server/.venv/bin/pytest` when available.
`make deploy` defaults to `~/Games/SteamLibrary/steamapps/common/X4 Foundations/extensions/x4corp`.
Override with `make deploy DEST="/path/to/extensions/x4corp"`. It requires
an existing `content.xml` and leaves the native bridge and manifests alone.

The Python suite covers:

- NDJSON correlation, timeouts, reconnect, heartbeat/`ticking`, event ring,
  per-object ordering and the audit log;
- `content.xml` parsing, dependency graph/cycles and `debuglog.txt` errors;
- MCP tool registration and loopback-only transport security;
- real `luajit` + `x4bridge.so` ↔ Python round-trips, including the actual
  `ui/transport.lua` + `ui/state.lua` modules loaded by a fake engine harness.

## Notes and limitations

- Engine API availability varies by build/DLC. LuaJIT tests mock the engine;
  verify real order execution, prices and event delivery in game.
- `GetSectors` is exposed as a Lua helper in some builds; the state module
  falls back to the C export and reports a clear error when neither exists.
- The `x4_eval` tool is an escape hatch intended for development. It runs
  arbitrary Lua with a `_G` fallback environment; do not expose the MCP port
  beyond loopback.
- `x4bridge.so` is a build artifact and is intentionally gitignored.

## License

MIT License — see [LICENSE](LICENSE).
