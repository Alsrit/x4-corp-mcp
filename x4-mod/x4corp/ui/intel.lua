-- Pack A: Crew/Personnel, Logbook, Sector Intel, Diplomacy and CEO Diagnostics
-- for X4: Foundations 9.00+.

local M = {}

local State = rawget(_G, "X4CorpState")

local ffi = rawget(_G, "ffi")
if not ffi then
    local ok, mod = pcall(require, "ffi")
    if ok then ffi = mod end
end
local C = nil
if ffi then
    local ok, mod = pcall(function() return ffi.C end)
    if ok then C = mod end
end

local function get_state()
    if not State then State = rawget(_G, "X4CorpState") end
    return State
end

local function to_64bit_id(id)
    if type(id) == "userdata" then return ConvertIDTo64Bit(id) end
    local st = get_state()
    return (st and st.to_lua_id) and st.to_lua_id(id) or id
end

local function normalize_id(id)
    if type(id) == "userdata" then id = ConvertIDTo64Bit(id) end
    local st = get_state()
    return (st and st.normalize_id) and st.normalize_id(id) or tostring(id)
end

local function cstr(v)
    if v == nil then return nil end
    if type(v) == "string" then return v end
    if type(v) == "cdata" and ffi then
        local ok_t, is_c = pcall(function()
            return ffi.istype("const char*", v) or ffi.istype("char*", v)
        end)
        if ok_t and is_c then
            if v == nil then return nil end
            local ok_s, s = pcall(ffi.string, v)
            if ok_s then return s end
        end
        return tostring(v):gsub("ULL$", ""):gsub("LL$", "")
    end
    return tostring(v)
end

local function as_number(v)
    if type(v) == "number" then return v end
    if type(v) == "cdata" then
        local ok, n = pcall(tonumber, v)
        if ok and n then return n end
        return tonumber(tostring(v):gsub("ULL$", ""):gsub("LL$", ""))
    end
    if type(v) == "string" then return tonumber(v) end
    return nil
end

local function call_global(name, ...)
    local fn = rawget(_G, name)
    if type(fn) ~= "function" then
        return false, "missing global " .. name
    end
    return pcall(fn, ...)
end

local function call_c(name, ...)
    if not C then return false, "ffi.C unavailable" end
    local okget, fn = pcall(function() return C[name] end)
    if not okget or fn == nil then
        return false, "C." .. name .. " unavailable"
    end
    return pcall(fn, ...)
end

local function ensure_cdef(name, decl)
    if not ffi then return false end
    local ok = pcall(ffi.typeof, name)
    if ok then return true end
    local cok = pcall(ffi.cdef, decl)
    return cok and pcall(ffi.typeof, name)
end

-- Compare IDs in their normalised (string) form; fall back to X4CorpState.same_id
-- for builds where LuaID and UniverseID differ.
local function same_id(a, b)
    if a == nil or b == nil then return false end
    local st = get_state()
    if st and st.same_id then
        local ok, res = pcall(st.same_id, a, b)
        if ok then return res == true end
    end
    return normalize_id(a) == normalize_id(b)
end

function M.get_crew(params)
    params = params or {}
    local oid = params.object_id or params.ship_id or params.id
    if not oid then return { ok = false, error = "object_id is required" } end
    local luaid = to_64bit_id(oid)

    local npcs = {}
    local ok_n, raw_npcs = call_global("GetNPCs", luaid)
    if ok_n and type(raw_npcs) == "table" then
        for _, nid in ipairs(raw_npcs) do
            local ok_d, name, postid, postname, skill = call_global(
                "GetComponentData", nid, "name", "postid", "postname", "combinedskill"
            )
            local ok_conv, n64 = call_global("ConvertIDTo64Bit", nid)
            npcs[#npcs + 1] = {
                id = normalize_id(ok_conv and n64 or nid),
                name = ok_d and name or nil,
                post = ok_d and postid or nil,
                postname = ok_d and postname or nil,
                combinedskill = ok_d and as_number(skill) or nil,
            }
        end
    end

    local ok_cap, cap = call_c("GetPeopleCapacity", luaid, "", true)
    local capacity = ok_cap and as_number(cap) or nil

    -- Crew composition (PeopleInfo: id, name, desc, amount, numtiers, canhire).
    local people = {}
    local people_err = nil
    local people_ctype = [[
        typedef struct {
            const char* id;
            const char* name;
            const char* desc;
            uint32_t amount;
            uint32_t numtiers;
            bool canhire;
        } PeopleInfo;
    ]]
    if ffi and C and ensure_cdef("PeopleInfo", people_ctype) then
        local max_p = tonumber(capacity) or 0
        if max_p <= 0 then max_p = 64 end
        if max_p > 512 then max_p = 512 end
        local ok_alloc, pbuf = pcall(ffi.new, "PeopleInfo[?]", max_p)
        if ok_alloc then
            local ok_gp, got = call_c("GetPeople2", pbuf, max_p, luaid, true)
            got = ok_gp and as_number(got) or 0
            for i = 0, got - 1 do
                local p = pbuf[i]
                people[#people + 1] = {
                    id = cstr(p.id),
                    name = cstr(p.name),
                    desc = cstr(p.desc),
                    amount = as_number(p.amount) or 0,
                    numtiers = as_number(p.numtiers) or 0,
                    canhire = p.canhire == true,
                }
            end
        else
            people_err = tostring(pbuf)
        end
    elseif not ffi or not C then
        people_err = "ffi.C unavailable"
    else
        people_err = "PeopleInfo typedef unavailable"
    end

    return {
        ok = true,
        object_id = normalize_id(oid),
        capacity = capacity,
        npcs = npcs,
        npc_count = #npcs,
        people = people,
        people_count = #people,
        people_error = people_err,
    }
end

function M.get_logbook(params)
    params = params or {}
    local category = tostring(params.category or "all")
    local limit = tonumber(params.limit) or 30
    if limit > 200 then limit = 200 end
    local start_idx = tonumber(params.start_idx) or 1

    local ok_n, total = call_global("GetNumLogbook", category)
    local ok_l, raw = call_global("GetLogbook", start_idx, limit, category)
    if not ok_l or type(raw) ~= "table" then
        return { ok = false, error = "GetLogbook unavailable", entries = {}, count = 0 }
    end

    local entries = {}
    for _, e in ipairs(raw) do
        if type(e) == "table" then
            entries[#entries + 1] = {
                title = e.title,
                text = type(e.text) == "string" and e.text:sub(1, 500) or nil,
                category = e.category,
                factionname = e.factionname,
                money = as_number(e.money),
                time = as_number(e.time),
            }
        end
    end

    return {
        ok = true,
        category = category,
        total = ok_n and as_number(total) or #entries,
        count = #entries,
        entries = entries,
    }
end

local function known(id)
    local ok, value = call_c("IsKnownToPlayer", to_64bit_id(id))
    if ok then return value end
end

local function sector_position(id)
    local ok, pos = call_c("GetObjectPositionInSector", to_64bit_id(id))
    if ok and pos then return { x = pos.x, y = pos.y, z = pos.z } end
end

local function sector_objects(sector, graph, include_unknown)
    local gates, deployed = {}, {}
    local ok, ids = call_global("GetGates", sector)
    local gates_available = ok and type(ids) == "table"
    for _, id in ipairs(gates_available and ids or {}) do
        local row = { id = normalize_id(id), known = known(id), position = sector_position(id) }
        local read, class, active, exit = call_global("GetComponentData", id, "classid", "isactive", "destination")
        if read then
            row.class, row.active = class, active
            local got, accelerator = call_global("GetComponentData", id, "isaccelerator")
            if got then row.is_accelerator = accelerator end
            row.connected = exit ~= nil and exit ~= false and normalize_id(exit) ~= "0"
            if row.connected then
                local found, adjacent = call_global("GetContextByClass", exit, "sector")
                if found and adjacent and normalize_id(adjacent) ~= "0" then
                    row.destination_known = known(adjacent)
                    if row.destination_known or include_unknown then
                        row.destination_id = normalize_id(adjacent)
                        local named, name = call_global("GetComponentData", adjacent, "name")
                        if named then row.destination = name end
                    end
                end
            end
        end
        gates[#gates + 1] = row
    end
    if graph then return gates, nil, gates_available end
    local owned, objects = call_global("GetContainedObjectsByOwner", "player", sector)
    local objects_available = owned and type(objects) == "table"
    for _, id in ipairs(objects_available and objects or {}) do
        local read, deployable, class, macro = call_global("GetComponentData", id, "isdeployable", "classid", "macro")
        if read and (deployable or get_state().deployable_types[class]) then
            deployed[#deployed + 1] = {
                id = normalize_id(id), class = class, macro = macro, position = sector_position(id),
            }
        end
    end
    return gates, deployed, gates_available, objects_available
end

local function sector_resources(luaid)
    local resources = {}
    local n = C.GetNumDiscoveredSectorResources(luaid)
    if n > 0 then
        local buf = ffi.new("WareYield[?]", n)
        for i = 0, C.GetDiscoveredSectorResources(buf, n, luaid) - 1 do
            resources[#resources + 1] = {
                ware = cstr(buf[i].ware), current = as_number(buf[i].current), max = as_number(buf[i].max),
            }
        end
    end
    return resources
end

function M.get_sector_intel(params)
    params = params or {}
    local sector_id = params.sector_id or params.id
    if not sector_id then return { ok = false, error = "sector_id is required" } end
    local luaid = to_64bit_id(sector_id)
    local checked, sector = call_c("IsComponentClass", luaid, "sector")
    if checked and not sector then return { ok = false, error = "not a sector: " .. tostring(sector_id) } end
    local gates, deployed, gates_available, objects_available = sector_objects(luaid)

    local ok_d, name, owner, sunlight, population = call_global(
        "GetComponentData", luaid, "name", "owner", "sunlight", "population"
    )

    local read, resources = pcall(sector_resources, luaid)
    if not read then resources = {} end

    return {
        ok = true,
        sector_id = normalize_id(sector_id),
        known = known(sector_id),
        gates = gates, gates_available = gates_available,
        deployed = deployed, deployed_available = objects_available,
        name = ok_d and name or nil,
        owner = ok_d and owner or nil,
        sunlight = ok_d and as_number(sunlight) or nil,
        population = ok_d and as_number(population) or nil,
        resources = resources,
        resource_count = #resources,
    }
end

function M.get_diplomacy()
    local st = get_state()
    local factions = {}
    if st and st.catalog then
        local cat = st.catalog(200)
        local ids = (cat.factions and cat.factions.items) or {}
        for _, fid in ipairs(ids) do
            local ok_k, known = call_global("IsFactionKnown", fid)
            local ok_d, name, shortname = call_global("GetFactionData", fid, "name", "shortname")
            local ok_r, uirel = call_global("GetUIRelation", fid)
            factions[#factions + 1] = {
                id = fid,
                name = ok_d and name or fid,
                shortname = ok_d and shortname or nil,
                known = ok_k and (known == true) or false,
                relation = ok_r and as_number(uirel) or nil,
            }
        end
    end
    return { ok = true, count = #factions, factions = factions }
end

function M.corp_diagnostics()
    local st = get_state()
    if not st then return { ok = false, error = "X4CorpState missing" } end

    local fleets = st.list_fleets({ limit = 500 })
    local stations = st.list_stations({ limit = 200 })
    if not fleets.ok then return fleets end
    if not stations.ok then return stations end

    local idle_ships = {}
    local failed_ships = {}
    local damaged_ships = {}
    local stations_no_money = {}
    local stations_no_manager = {}

    for _, ship in ipairs(fleets.ships or {}) do
        local ops = ship.operations
        if ship.hullpercent ~= nil and ship.hullpercent < 95 then
            damaged_ships[#damaged_ships + 1] = {
                id = ship.id, idcode = ship.idcode, name = ship.name,
                hullpercent = ship.hullpercent, sector = ship.sector,
            }
        end
        if ops.default_failure and ops.default_failure ~= "" then
            failed_ships[#failed_ships + 1] = {
                id = ship.id, name = ship.name, sector = ship.sector,
                commander = ship.commander, operations = ops,
            }
        end
        if ops.queued == 0 and not ship.commander then
            local def_id = ops.default
            if def_id == nil or def_id == "Wait" or def_id == "HoldPosition" then
                idle_ships[#idle_ships + 1] = {
                    id = ship.id, idcode = ship.idcode, name = ship.name,
                    class = ship.class, sector = ship.sector, default_order = def_id, operations = ops,
                }
            end
        end
    end

    for _, station in ipairs(stations.stations or {}) do
        local money = station.operations.balance
        if money and money <= 0 then
            stations_no_money[#stations_no_money + 1] = {
                id = station.id, idcode = station.idcode, name = station.name, sector = station.sector,
            }
        end
        if station.operations.has_manager == false then
            stations_no_manager[#stations_no_manager + 1] = {
                id = station.id, idcode = station.idcode, name = station.name, sector = station.sector,
            }
        end
    end

    return {
        ok = true,
        summary = {
            total_ships = fleets.count or 0,
            total_stations = stations.count or 0,
            idle_ships = #idle_ships,
            failed_ships = #failed_ships,
            damaged_ships = #damaged_ships,
            stations_no_money = #stations_no_money,
            stations_no_manager = #stations_no_manager,
        },
        idle_ships = idle_ships,
        failed_ships = failed_ships,
        damaged_ships = damaged_ships,
        stations_no_money = stations_no_money,
        stations_no_manager = stations_no_manager,
    }
end

function M.assign_crew_post(params)
    params = params or {}
    local target_id = params.target_id
    local entity_id = params.entity_id
    local post_id = tostring(params.post_id or "manager")
    if not target_id or not entity_id then
        return { ok = false, error = "target_id and entity_id are required" }
    end
    local t64 = to_64bit_id(target_id)
    local e64 = to_64bit_id(entity_id)
    local ok_s, res_s = call_c("SetEntityToPost", t64, e64, post_id)
    if not ok_s then
        return { ok = false, error = "SetEntityToPost failed: " .. tostring(res_s) }
    end

    -- Read-after-write verification: the NPC standing on post_id must be exactly
    -- the requested entity_id (normalised-ID comparison), not just any NPC.
    local want_entity = normalize_id(entity_id)
    local verified = false
    local actual_entity_on_post = nil
    local ok_n, npcs = call_global("GetNPCs", t64)
    if ok_n and type(npcs) == "table" then
        for _, nid in ipairs(npcs) do
            local ok_p, p = call_global("GetComponentData", nid, "poststring")
            if not ok_p or not p then ok_p, p = call_global("GetComponentData", nid, "postid") end
            if ok_p and tostring(p) == post_id then
                local ok_conv, n64 = call_global("ConvertIDTo64Bit", nid)
                local found_id = normalize_id(ok_conv and n64 or nid)
                if actual_entity_on_post == nil then
                    actual_entity_on_post = found_id
                end
                if same_id(found_id, want_entity) then
                    actual_entity_on_post = found_id
                    verified = true
                    break
                end
            end
        end
    end

    return {
        ok = (res_s == true) and verified,
        verified = verified,
        target_id = normalize_id(target_id),
        entity_id = want_entity,
        actual_entity_on_post = actual_entity_on_post,
        post_id = post_id,
    }
end

local function collect_contained(sector_luaid, global_name, c_num_name, c_get_name, limit)
    local ids = {}
    -- Prefer the documented Lua helpers; showonmap=true keeps the scan to
    -- detected objects, and the third flag (stations) includes construction.
    local ok_g, glist = call_global(global_name, sector_luaid, true, true)
    if ok_g and type(glist) == "table" then
        for i = 1, math.min(#glist, limit) do
            local ok_conv, u64 = call_global("ConvertIDTo64Bit", glist[i])
            ids[#ids + 1] = normalize_id(ok_conv and u64 or glist[i])
        end
        return ids
    end
    -- Fallback for builds that expose the C array exporters instead.
    if ffi and C and ensure_cdef("UniverseID", "typedef uint64_t UniverseID;") then
        local ok_n, n = call_c(c_num_name, sector_luaid, true)
        n = ok_n and as_number(n) or 0
        if n > limit then n = limit end
        if n > 0 then
            local ok_a, buf = pcall(ffi.new, "UniverseID[?]", n)
            if ok_a then
                local ok_f, got = call_c(c_get_name, buf, n, sector_luaid, true)
                got = ok_f and as_number(got) or 0
                for i = 0, got - 1 do
                    ids[#ids + 1] = normalize_id(buf[i])
                end
            end
        end
    end
    return ids
end

local function tactical_entry(oid)
    local luaid = to_64bit_id(oid)
    local ok_d, name, idcode, owner, hullp, shieldp, isplayer = call_global(
        "GetComponentData", luaid, "name", "idcode", "owner", "hullpercent", "shieldpercent", "isplayerowned"
    )
    local norm_owner = ok_d and normalize_id(owner) or nil

    local cls = nil
    local ok_cls, cls_val = call_c("GetComponentClass", luaid)
    if ok_cls and cls_val ~= nil then
        cls = cstr(cls_val)
    else
        local ok_cd, cls_data = call_global("GetComponentData", luaid, "class")
        if ok_cd and cls_data ~= nil then cls = cstr(cls_data) end
    end

    local rel = nil
    if norm_owner and norm_owner ~= "" and norm_owner ~= "0" then
        local ok_r, r = call_global("GetUIRelation", norm_owner)
        if ok_r then rel = as_number(r) end
    end

    local player_owned = false
    if ok_d then
        if isplayer == true then
            player_owned = true
        else
            local nval = as_number(isplayer)
            if nval and nval ~= 0 then player_owned = true end
        end
    end

    return {
        id = normalize_id(oid),
        idcode = ok_d and idcode ~= nil and tostring(idcode) or nil,
        name = ok_d and name or nil,
        owner = norm_owner or (ok_d and owner or nil),
        class = cls,
        hullpercent = ok_d and as_number(hullp) or nil,
        shieldpercent = ok_d and as_number(shieldp) or nil,
        isplayerowned = player_owned,
        relation = rel,
    }
end

function M.sector_tactical_snapshot(params)
    params = params or {}
    local sector_id = params.sector_id or params.id
    if not sector_id then return { ok = false, error = "sector_id is required" } end
    local limit = tonumber(params.limit) or 100
    if limit < 1 then limit = 100 end
    if limit > 300 then limit = 300 end
    local sec64 = to_64bit_id(sector_id)

    local ship_ids = collect_contained(sec64, "GetContainedShips", "GetNumContainedShips", "GetContainedShips", limit)
    local station_ids = collect_contained(sec64, "GetContainedStations", "GetNumContainedStations", "GetContainedStations", limit)

    local ships = {}
    for _, sid in ipairs(ship_ids) do
        ships[#ships + 1] = tactical_entry(sid)
    end
    local stations = {}
    for _, stid in ipairs(station_ids) do
        stations[#stations + 1] = tactical_entry(stid)
    end

    return {
        ok = true,
        sector_id = normalize_id(sector_id),
        ship_count = #ships,
        station_count = #stations,
        ships = ships,
        stations = stations,
    }
end

function M.order_capabilities(params)
    params = params or {}
    local ship_id = params.ship_id or params.id
    if not ship_id then return { ok = false, error = "ship_id is required" } end
    local limit = tonumber(params.limit) or 100
    if limit < 1 then limit = 100 end
    if limit > 300 then limit = 300 end
    local st = get_state()
    if not st or not st.orders then
        return { ok = false, error = "X4CorpState catalog unavailable" }
    end
    local sid = to_64bit_id(ship_id)
    local all_orders, err = st.orders(500)
    if not all_orders then return { ok = false, error = err } end
    local selectable = {}
    for _, item in ipairs(all_orders) do
        if #selectable >= limit then break end
        if type(item) == "table" and type(item.id) == "string" then
            local ok_s, is_sel = call_c("IsOrderSelectableFor", item.id, sid)
            if not ok_s then
                ok_s, is_sel = call_global("IsOrderSelectableFor", item.id, sid)
            end
            local selectable_now = ok_s and (is_sel == true or as_number(is_sel) == 1)
            if selectable_now then
                selectable[#selectable + 1] = {
                    id = item.id,
                    name = item.name,
                    category = item.category,
                    infinite = item.infinite == true,
                    requiredskill = item.requiredskill,
                }
            end
        end
    end
    return {
        ok = true,
        ship_id = normalize_id(ship_id),
        limit = limit,
        count = #selectable,
        orders = selectable,
    }
end

local function array()
    return setmetatable({}, { __jsontype = "array" })
end

local function neighbors(gates, include_unknown)
    local result = array()
    for _, gate in ipairs(gates) do
        if gate.destination_id and gate.active ~= false and (gate.known or include_unknown) then
            result[#result + 1] = gate.destination_id
        end
    end
    return result
end

local function deployment_ships(role)
    local ships = array()
    local occupied = normalize_id(C.GetPlayerOccupiedShipID())
    for _, id in ipairs(assert(get_state().ship_ids())) do
        local ship = to_64bit_id(id)
        local purpose, macro = GetComponentData(ship, "primarypurpose", "macro")
        if purpose == role then
            -- menu_ship_configuration: storage tags are a map, not an array.
            local tags = GetMacroData(macro, "storagetags") or {}
            local parent = GetCommander(ship)
            local cargo = role == "trade" and (tags.container or tags.universal) and "container"
                or tags.solid and "solid" or tags.liquid and "liquid" or "unknown"
            local row = { id = id, primarypurpose = purpose, cargo = cargo, occupied = id == occupied,
                commander = parent and normalize_id(parent) ~= "0" or false,
                operations = get_state().ship_operations(ship) }
            if C.IsComponentClass(ship, "ship_l") then row.class = "ship_l"
            elseif C.IsComponentClass(ship, "ship_xl") then row.class = "ship_xl" end
            if role == "trade" then
                -- TradeRoutine is internal in vanilla 9.00; use the player wrapper there.
                row.trade_order = C.IsOrderSelectableFor("TradeRoutine", ship) and "TradeRoutine" or "TradeRoutine_Advanced"
            end
            ships[#ships + 1] = row
        end
    end
    return ships
end

function M.opportunity_snapshot(p)
    local sectors, wanted, transport = array(), {}, {}
    for _, ware in ipairs(p.wares) do wanted[ware] = true end
    for _, entry in ipairs(assert(get_state().sectors())) do
        local id = type(entry) == "table" and entry.id or entry
        local sector, discovered = to_64bit_id(id), known(id)
        if discovered or not p.known_only then
            local row = { id = id, known = discovered, neighbors = {}, offers = {}, resources = {} }
            sectors[#sectors + 1] = row
            local gates, _, available = sector_objects(sector, true, not p.known_only)
            assert(available, "gate list unavailable")
            row.neighbors = neighbors(gates, not p.known_only)
            if p.mode ~= "trade" then row.resources = sector_resources(sector) end
            for _, station in ipairs(GetContainedStations(sector, p.known_only)) do
                if not p.known_only or known(station) then
                    for _, item in pairs(GetTradeList(station)) do
                        local t = type(item) == "table" and item or GetTradeData(item)
                        if t and t.ware and (not next(wanted) or wanted[t.ware])
                            and (p.mode ~= "mining" or t.isbuyoffer) and t.price and t.amount then
                            if p.role == "trade" and not transport[t.ware] then
                                transport[t.ware] = GetWareData(t.ware, "transport")
                            end
                            row.offers[#row.offers + 1] = {
                                t.ware, normalize_id(station), t.isbuyoffer == true, tonumber(t.price), tonumber(t.amount),
                            }
                        end
                    end
                end
            end
        end
    end
    return { ok = true, sectors = sectors, ships = p.role and deployment_ships(p.role),
        transport = p.role and transport }
end

-- menu_interactmenu: sample real mineral/gas yields on a bounded sector grid.
local function probe_points(sector)
    local points = {}
    for x = -4, 4 do
        for z = -4, 4 do
            local position = { x = x * 25000, y = 0, z = z * 25000 }
            local pos = ffi.new("Coord3D", position)
            local n = C.GetNumMineablesAtSectorPos(sector, pos)
            if n > 0 then
                local buf = ffi.new("YieldInfo[?]", n)
                local amount = 0
                for i = 0, C.GetMineablesAtSectorPos(buf, n, sector, pos) - 1 do
                    amount = amount + tonumber(buf[i].amount)
                end
                if amount > 10 then points[#points + 1] = { position = position, yield = amount } end
            end
        end
    end
    return points
end

function M.scout_snapshot(p)
    local ships, sectors, selected = array(), array(), {}
    for _, id in ipairs(p.ship_ids or {}) do selected[id] = true end
    local occupied = normalize_id(C.GetPlayerOccupiedShipID())
    for _, id in ipairs(assert(get_state().ship_ids())) do
        local ship = to_64bit_id(id)
        local pilot, kind = GetComponentData(ship, "assignedpilot", "shiptype")
        local auto = not p.ship_ids and kind == "scout"
        local commander = auto and GetCommander(ship)
        if id ~= occupied and pilot and normalize_id(pilot) ~= "0" and
            (selected[id] or (auto and (not commander or normalize_id(commander) == "0"))) then
            local snap = X4CorpOrders.get_orders({ ship_id = id })
            local def = snap.default_order and snap.default_order.id
            local free = snap.operations.queued == 0 and (def == "Wait" or def == "HoldPosition")
            if (free or (selected[id] and p.action ~= "gates")) and snap.count == snap.operations.queued then
                local sector = GetComponentData(ship, "sectorid")
                ships[#ships + 1] = { id = id, deployables = snap.deployables,
                    sector_id = sector and normalize_id(sector), position = sector_position(ship) }
            end
        end
    end
    local ids
    if p.sector_id then
        ids = { { id = p.sector_id } }
    elseif p.action == "gates" then
        ids = assert(get_state().sectors())
    else
        ids = { { id = normalize_id(C.GetContextByClass(C.GetPlayerID(), "sector", false)) } }
    end
    for _, entry in ipairs(ids) do
        local id = type(entry) == "table" and entry.id or entry
        if known(id) then
            local sector = to_64bit_id(id)
            local row
            if p.action == "gates" then
                local gates, _, available = sector_objects(sector, true)
                row = { ok = C.IsComponentClass(sector, "sector"), sector_id = id, gates = gates,
                    gates_available = available, error = "not a sector" }
            else
                row = M.get_sector_intel({ sector_id = id })
            end
            assert(row.ok, row.error)
            assert(row.gates_available or p.action == "probes", "gate list unavailable")
            assert(row.deployed_available or p.action == "gates", "deployable list unavailable")
            if p.action == "satellites" then
                row.stations = {}
                for _, station in ipairs(GetContainedStations(sector, true)) do
                    if known(station) then
                        row.stations[#row.stations + 1] = { id = normalize_id(station), position = sector_position(station) }
                    end
                end
            elseif p.action == "probes" then
                row.points = probe_points(sector)
            end
            sectors[#sectors + 1] = row
        end
    end
    assert(#sectors > 0, "no known sector")
    local graph = {}
    for _, row in ipairs(sectors) do graph[row.sector_id] = neighbors(row.gates) end
    if #ships > 1 and (p.sector_id or p.action ~= "gates") then
        for _, entry in ipairs(assert(get_state().sectors())) do
            local id = type(entry) == "table" and entry.id or entry
            if not graph[id] and known(id) then
                graph[id] = neighbors(sector_objects(to_64bit_id(id), true))
            end
        end
    end
    return { ok = true, ships = ships, sectors = sectors, graph = graph }
end

function M.qrf_protect(p)
    local commander = to_64bit_id(p.commander_id)
    local owned, pilot, code = GetComponentData(commander, "isplayerowned", "assignedpilot", "idcode")
    if not owned or not pilot or normalize_id(pilot) == "0" or code == p.idcode
        or normalize_id(C.GetPlayerOccupiedShipID()) == p.commander_id
        or not C.IsComponentClass(commander, "ship") then
        return { ok = true, status = "ineligible" }
    end
    if C.GetNumOrders(commander) ~= 0 then return { ok = true, status = "busy" } end
    for _, ids in ipairs({get_state().ship_ids, get_state().station_ids}) do
        for _, id in ipairs(assert(ids())) do
            local target = to_64bit_id(id)
            if GetComponentData(target, "idcode") == p.idcode and GetComponentData(target, "isplayerowned") then
                local sector = GetComponentData(target, "sectorid")
                local pos = sector_position(target)
                if not pos or not sector or normalize_id(sector) == "0" then
                    return { ok = true, status = "unknown position" }
                end
                pos.sector = normalize_id(sector)
                -- order.fight.protect.position.xml: position pair and duration in seconds.
                local result = X4CorpOrders.give_order({ship_id=p.commander_id, order_id="ProtectPosition",
                    params={destination=pos, timeout=120}})
                result.status = result.verified and "ProtectPosition" or "unconfirmed"
                return result
            end
        end
    end
    return { ok = true, status = "target unavailable" }
end

function M.monitor_snapshot()
    local ships, stations = array(), array()
    local default, failure = ffi.new("Order[1]"), ffi.new("OrderFailure")
    for _, id in ipairs(assert(get_state().ship_ids())) do
        local ship = to_64bit_id(id)
        local purpose, code = GetComponentData(ship, "primarypurpose", "idcode")
        if purpose == "mine" or purpose == "trade" then
            local ops = { queued = tonumber(C.GetNumOrders(ship)) }
            if ops.queued == 0 then
                if C.GetDefaultOrder(default, ship) then ops.default = cstr(default[0].orderdef) end
                ops.default_failure = C.GetDefaultOrderFailure(failure, ship)
            end
            ships[#ships + 1] = { id = id, idcode = code, primarypurpose = purpose, operations = ops }
        end
    end
    for _, id in ipairs(assert(get_state().station_ids())) do
        local station = to_64bit_id(id)
        stations[#stations + 1] = { id = id, idcode = GetComponentData(station, "idcode"),
            operations = get_state().station_operations(station) }
    end
    return { ok = true, money = GetPlayerMoney(), ships = ships, stations = stations }
end

-- menu_interactmenu.orderWithdrawFromCombat / setOrderImmediate, without clearing orders.
function M.civilian_flee(p)
    for _, id in ipairs(assert(get_state().ship_ids())) do
        local ship = to_64bit_id(id)
        if GetComponentData(ship, "idcode") == p.idcode then
            local purpose, pilot, owned = GetComponentData(ship, "primarypurpose", "assignedpilot", "isplayerowned")
            if not owned or not pilot or normalize_id(pilot) == "0" or normalize_id(C.GetPlayerOccupiedShipID()) == id
                or (purpose ~= "mine" and purpose ~= "trade") or not C.IsOrderSelectableFor("Flee", ship) then break end
            local n = C.GetNumOrders(ship)
            if n > 0 then
                local orders = ffi.new("Order3[?]", n)
                assert(C.GetOrders3(orders, n, ship) == n, "incomplete queue")
                for i = 0, n - 1 do
                    if cstr(orders[i].orderdef) == "Flee" then return { ok = true, status = "already fleeing" } end
                end
            end
            local idx = C.CreateOrder3(ship, "Flee", false, true, true)
            assert(idx > 0, "Flee rejected")
            SetOrderParam(ship, idx, 1, nil, "boost")
            SetOrderParam(ship, idx, 3, nil, true)
            C.EnableOrder(ship, idx)
            local first = C.AdjustOrder(ship, idx, 1, true, false, true) and 1 or 2
            local moved = C.AdjustOrder(ship, idx, first, true, false, false)
            return { ok = true, status = moved and "Flee" or "Flee priority unconfirmed" }
        end
    end
    return { ok = true, status = "ineligible" }
end

-- menu_playerinfo employee enumeration; menu_map uses SkillInfo for NPCSeed.
-- A seed is scoped to its container and is NOT an entity UniverseID.
function M.best_crew(p)
    local skill = ({ manager = "management", pilot = "piloting", service = "engineering", marine = "boarding" })[p.role]
    local rows, seen = array(), {}
    local function add(row, skills)
        if not p.include_assigned and row.post and row.post ~= "" and row.post ~= "unassigned" then return end
        local value = skills[skill]
        if p.role == "marine" then
            value = value or skills.morale
            row.morale = (skills.morale or 0) / 3
        end
        if not value or value / 3 < p.min_stars then return end
        row.stars = value / 3
        rows[#rows + 1] = row
    end
    local function entities(container, id, name, ...)
        local npcs = GetNPCs(container) or {}
        for _, npc in pairs({...}) do
            if npc then npcs[#npcs + 1] = npc end
        end
        for _, npc in ipairs(npcs) do
            local entity = normalize_id(ConvertIDTo64Bit(npc))
            local owned, npcname, post, raw = GetComponentData(npc, "isplayerowned", "name", "poststring", "skills")
            if owned and not seen[entity] then
                seen[entity] = true
                local skills = {}
                for _, entry in ipairs(raw or {}) do
                    local key = entry.name or entry.id
                    if key then skills[key] = tonumber(entry.value) end
                end
                add({ entity_id = entity, name = npcname, post = post, object_id = id, location = name }, skills)
            end
        end
    end
    local nskills, nroles = C.GetNumSkills(), C.GetNumAllRoles()
    local buf, people = ffi.new("SkillInfo[?]", nskills), ffi.new("PeopleInfo[?]", nroles)
    for _, id in ipairs(assert(get_state().ship_ids())) do
        local ship = to_64bit_id(id)
        local name, deployed, pilot = GetComponentData(ship, "name", "isdeployable", "assignedaipilot")
        if not deployed and not C.IsUnit(ship) then
            entities(ship, id, name, pilot)
            local function persons(role, level)
                for _, person in ipairs(GetRoleTierNPCs(ship, role, level)) do
                    local skills = {}
                    local seed = C.ConvertStringTo64Bit(tostring(person.seed))
                    for j = 0, C.GetPersonSkills3(buf, nskills, seed, ship) - 1 do
                        skills[cstr(buf[j].id)] = tonumber(buf[j].value)
                    end
                    add({ person_seed = normalize_id(seed), object_id = id, location = name,
                        name = person.name, post = role }, skills)
                end
            end
            for i = 0, C.GetPeople2(people, nroles, ship, true) - 1 do
                local role, n = cstr(people[i].id), people[i].numtiers
                if role == "unassigned" then
                    persons(role, 0)
                elseif p.include_assigned and n > 0 then
                    local tiers = ffi.new("RoleTierData[?]", n)
                    for j = 0, C.GetRoleTiers(tiers, n, ship, role) - 1 do
                        if tiers[j].amount > 0 then persons(role, tiers[j].skilllevel) end
                    end
                end
            end
        end
    end
    for _, id in ipairs(assert(get_state().station_ids())) do
        local station = to_64bit_id(id)
        entities(station, id, GetComponentData(station, "name", "tradenpc", "shiptrader"))
    end
    table.sort(rows, function(a, b)
        if a.stars == b.stars then return (a.morale or 0) > (b.morale or 0) end
        return a.stars > b.stars
    end)
    local count = #rows
    for i = count, p.limit + 1, -1 do rows[i] = nil end
    return { ok = true, candidates = rows, count = count, skill = skill }
end

-- Price rules, tags and ownership keys from menu_trader_blueprintsorlicences.
function M.blueprint_snapshot(p)
    local owned, seen, rows = {}, {}, array()
    local n = C.GetNumBlueprints("", "", "")
    local buf = ffi.new("UIBlueprint[?]", n)
    for i = 0, C.GetBlueprints(buf, n, "", "", "") - 1 do
        owned[cstr(buf[i].ware)] = true
    end
    local tags = {
        modules = { "module" }, ships = { "ship" },
        equipment = { "weapon", "turret", "shield", "engine", "thruster", "missile", "drone",
            "lasertower satellite mine navbeacon resourceprobe", "countermeasure" },
    }
    local exclude = "noplayerblueprint missiononly"
    for category, list in pairs(tags) do
        if p.category == "all" or p.category == category then
            for _, tag in ipairs(list) do
                n = C.GetNumWares(tag, false, p.faction, exclude)
                local wares = ffi.new("const char*[?]", n)
                for i = 0, C.GetWares(wares, n, tag, false, p.faction, exclude) - 1 do
                    local ware = cstr(wares[i])
                    local avg, max, bp, macro, licence = GetWareData(ware, "avgprice", "maxprice",
                        "hasblueprint", "component", "tradelicence")
                    local valid = bp
                    if category == "equipment" then
                        valid = not (macro and macro ~= "" and GetMacroData(macro, "hasinfoalias"))
                    end
                    if valid and not seen[ware] then
                        seen[ware] = true
                        local row = { ware = ware, macro = macro or "", category = category, owned = owned[ware] == true,
                            price = tag == "module" and max or avg * 10, licence = licence }
                        if p.faction ~= "" and licence and licence ~= "" then
                            row.licensed = HasLicence("player", licence, p.faction)
                        end
                        rows[#rows + 1] = row
                    end
                end
            end
        end
    end
    return { ok = true, blueprints = rows, player_money = GetPlayerMoney() }
end

function M.handle(method, params)
    if method == "opportunity_snapshot" or method == "scout_snapshot" or method == "monitor_snapshot"
        or method == "civilian_flee" or method == "qrf_protect" or method == "best_crew" or method == "blueprint_snapshot" then
        local ok, result = pcall(M[method], params or {})
        if not ok then return { ok = false, error = tostring(result) } end
        return result
    end
    if method == "get_crew" then
        return M.get_crew(params)
    elseif method == "assign_crew_post" then
        return M.assign_crew_post(params)
    elseif method == "get_logbook" then
        return M.get_logbook(params)
    elseif method == "get_sector_intel" then
        return M.get_sector_intel(params)
    elseif method == "sector_tactical_snapshot" then
        return M.sector_tactical_snapshot(params)
    elseif method == "order_capabilities" then
        return M.order_capabilities(params)
    elseif method == "get_diplomacy" then
        return M.get_diplomacy()
    elseif method == "corp_diagnostics" then
        return M.corp_diagnostics()
    end
    return nil
end

_G.X4CorpIntel = M
return M
