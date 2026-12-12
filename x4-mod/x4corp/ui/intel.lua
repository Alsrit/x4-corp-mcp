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
    return {
        ok = true,
        object_id = normalize_id(oid),
        capacity = ok_cap and as_number(cap) or nil,
        npcs = npcs,
        npc_count = #npcs,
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

function M.get_sector_intel(params)
    params = params or {}
    local sector_id = params.sector_id or params.id
    if not sector_id then return { ok = false, error = "sector_id is required" } end
    local luaid = to_64bit_id(sector_id)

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

    local idle_ships = {}
    local damaged_ships = {}
    local stations_no_money = {}
    local stations_no_manager = {}

    for _, ship in ipairs(fleets.ships or {}) do
        local sid = to_64bit_id(ship.id)
        if ship.hullpercent ~= nil and ship.hullpercent < 95 then
            damaged_ships[#damaged_ships + 1] = {
                id = ship.id, idcode = ship.idcode, name = ship.name,
                hullpercent = ship.hullpercent, sector = ship.sector,
            }
        end
        local ok_no, num_orders = call_c("GetNumOrders", sid)
        num_orders = ok_no and as_number(num_orders) or 0
        if num_orders == 0 and not ship.commander then
            local def_id = nil
            if ffi and C then
                local ok_b, buf = pcall(ffi.new, "Order[1]")
                if ok_b then
                    local ok_d, has_d = call_c("GetDefaultOrder", buf, sid)
                    if ok_d and has_d then def_id = cstr(buf[0].orderdef) end
                end
            end
            if def_id == nil or def_id == "Wait" or def_id == "HoldPosition" then
                idle_ships[#idle_ships + 1] = {
                    id = ship.id, idcode = ship.idcode, name = ship.name,
                    class = ship.class, sector = ship.sector, default_order = def_id,
                }
            end
        end
    end

    for _, station in ipairs(stations.stations or {}) do
        local stid = to_64bit_id(station.id)
        local ok_a, money = call_global("GetAccountData", stid, "money")
        money = ok_a and as_number(money) or 0
        if money <= 0 then
            stations_no_money[#stations_no_money + 1] = {
                id = station.id, idcode = station.idcode, name = station.name, sector = station.sector,
            }
        end
        local has_manager = false
        local ok_n, npcs = call_global("GetNPCs", stid)
        if ok_n and type(npcs) == "table" then
            for _, nid in ipairs(npcs) do
                local ok_p, post = call_global("GetComponentData", nid, "postid")
                if ok_p and post == "manager" then
                    has_manager = true
                    break
                end
            end
        end
        if not has_manager then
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
            damaged_ships = #damaged_ships,
            stations_no_money = #stations_no_money,
            stations_no_manager = #stations_no_manager,
        },
        idle_ships = idle_ships,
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

    -- Read-after-write verification: check if target now has an NPC on post_id
    local verified = (res_s == true)
    local ok_n, npcs = call_global("GetNPCs", t64)
    if ok_n and type(npcs) == "table" then
        for _, nid in ipairs(npcs) do
            local ok_p, p = call_global("GetComponentData", nid, "postid")
            if ok_p and p == post_id then
                verified = true
                break
            end
        end
    end

    return {
        ok = res_s == true,
        verified = verified,
        target_id = normalize_id(target_id),
        entity_id = normalize_id(entity_id),
        post_id = post_id,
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
    elseif method == "get_diplomacy" then
        return M.get_diplomacy()
    elseif method == "corp_diagnostics" then
        return M.corp_diagnostics()
    end
    return nil
end

_G.X4CorpIntel = M
return M
