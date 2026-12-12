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
    local st = get_state()
    return (st and st.to_lua_id) and st.to_lua_id(id) or id
end

local function normalize_id(id)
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

local function sector_objects(sector)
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
                    if row.destination_known then
                        row.destination_id = normalize_id(adjacent)
                        local named, name = call_global("GetComponentData", adjacent, "name")
                        if named then row.destination = name end
                    end
                end
            end
        end
        gates[#gates + 1] = row
    end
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

    local resources = {}
    if ffi and C then
        local ok_nr, nr = call_c("GetNumDiscoveredSectorResources", luaid)
        nr = ok_nr and as_number(nr) or 0
        if nr > 0 then
            local ok_a, buf = pcall(ffi.new, "WareYield[?]", nr)
            if ok_a then
                local ok_g, got = call_c("GetDiscoveredSectorResources", buf, nr, luaid)
                got = ok_g and as_number(got) or 0
                for i = 0, got - 1 do
                    resources[#resources + 1] = {
                        ware = cstr(buf[i].ware),
                        current = as_number(buf[i].current),
                        max = as_number(buf[i].max),
                    }
                end
            end
        end
    end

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
            local ok_p, p = call_global("GetComponentData", nid, "postid")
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
    if not st or not st.catalog then
        return { ok = false, error = "X4CorpState catalog unavailable" }
    end
    local sid = to_64bit_id(ship_id)
    local cat = st.catalog(500)
    local all_orders = (cat.orders and cat.orders.items) or {}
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

function M.handle(method, params)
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
