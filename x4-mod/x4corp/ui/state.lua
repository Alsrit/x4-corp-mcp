-- Read-only X4 state access for the X4 Corp MCP bridge.
--
-- Every engine call is wrapped in pcall: a missing/renamed function, an FFI
-- proxy restriction, or a transient engine error must never kill the UI tick.
-- All 64-bit IDs are normalised to strings before they are serialised.

local M = {}

local JSON = rawget(_G, "X4CorpJSON")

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

local MAX_LIST = 500
local MAX_EVAL_RESULT = 65536

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function as_number(v)
    if type(v) == "number" then return v end
    if type(v) == "cdata" then
        local ok, n = pcall(tonumber, v)
        if ok and n then return n end
        local s = tostring(v):gsub("ULL$", ""):gsub("LL$", "")
        return tonumber(s)
    end
    if type(v) == "string" then return tonumber(v) end
    return nil
end

local function strip_cdata_suffix(s)
    return (s:gsub("ULL$", ""):gsub("LL$", ""))
end

local function decimal_to_uint64(s)
    if not ffi or not s:match("^%d+$") then return nil end
    local acc = ffi.new("uint64_t", 0)
    for i = 1, #s do
        acc = acc * 10 + tonumber(s:sub(i, i))
    end
    return acc
end

local function hex_to_uint64_string(hex)
    if ffi then
        local ok, v = pcall(function()
            local acc = ffi.new("uint64_t", 0)
            for i = 1, #hex do
                acc = acc * 16 + tonumber(hex:sub(i, i), 16)
            end
            return acc
        end)
        if ok and v then
            return strip_cdata_suffix(tostring(v))
        end
    end
    -- Fallback for environments without FFI; may lose precision above 2^53.
    local n = tonumber(hex, 16)
    if n then return string.format("%.0f", n) end
    return "0x" .. hex:lower()
end

function M.normalize_id(v)
    if v == nil then return nil end
    local tv = type(v)
    if tv == "number" then
        if v % 1 == 0 and math.abs(v) < 1e15 then
            return string.format("%.0f", v)
        end
        return tostring(v)
    elseif tv == "cdata" then
        local s = strip_cdata_suffix(tostring(v))
        return s
    elseif tv == "string" then
        local s = trim(v)
        s = s:gsub("^ID:%s*", "")
        -- Strip surrounding [] used by some MD representations.
        local inner = s:match("^%[%s*([^%]]+)%s*%]$")
        if inner then s = trim(inner) end
        local hex = s:match("^0[xX]([0-9a-fA-F]+)$")
        if hex then
            return hex_to_uint64_string(hex)
        end
        if s:match("^%d+$") then
            return (s:gsub("^0+(%d)", "%1"))
        end
        return s
    end
    return tostring(v)
end

function M.same_id(a, b)
    local na, nb = M.normalize_id(a), M.normalize_id(b)
    if na == nil or nb == nil then return na == nb end
    if na == nb then return true end
    if ffi and na:match("^%d+$") and nb:match("^%d+$") then
        local oka, ua = pcall(decimal_to_uint64, na)
        local okb, ub = pcall(decimal_to_uint64, nb)
        if oka and okb and ua and ub then return ua == ub end
    end
    return false
end

function M.to_lua_id(v)
    if v == nil then return nil end
    if type(v) == "cdata" then return v end

    local s = M.normalize_id(v)
    if not s then return nil end

    -- UI APIs take UniverseID (uint64), not LuaID. Prefer the string -> 64-bit
    -- conversion; LuaID is only a last-resort compatibility fallback.
    local g64 = rawget(_G, "ConvertStringTo64Bit")
    if type(g64) == "function" then
        local ok, r = pcall(g64, s)
        if ok and r ~= nil then return r end
    end
    if C then
        local okget, fn = pcall(function() return C.ConvertStringTo64Bit end)
        if okget and fn ~= nil then
            local ok, r = pcall(fn, s)
            if ok and r ~= nil then return r end
        end
    end
    if ffi and s:match("^%d+$") then
        local ok, r = pcall(decimal_to_uint64, s)
        if ok and r then return r end
    end
    local glua = rawget(_G, "ConvertStringToLuaID")
    if type(glua) == "function" then
        local ok, r = pcall(glua, s)
        if ok and r ~= nil then return r end
    end
    return s
end

local function call_global(name, ...)
    local fn = rawget(_G, name)
    if type(fn) ~= "function" then
        return false, "missing global " .. name
    end
    return pcall(fn, ...)
end

local function call_c(name, ...)
    if not C then
        return false, "ffi.C unavailable"
    end
    local okget, fn = pcall(function() return C[name] end)
    if not okget then
        return false, "C." .. name .. " unavailable: " .. tostring(fn)
    end
    if fn == nil then
        return false, "missing C." .. name
    end
    return pcall(fn, ...)
end

local function call_any(name, ...)
    local fn = rawget(_G, name)
    if type(fn) == "function" then
        return pcall(fn, ...)
    end
    return call_c(name, ...)
end

local function first_value(ok, ...)
    if not ok then return nil, (select(1, ...)) end
    return (select(1, ...))
end

local function cdata_to_string(v)
    if not ffi or v == nil then return nil end
    local ok_t, is_cstr = pcall(function()
        return ffi.istype("const char*", v) or ffi.istype("char*", v)
    end)
    if ok_t and is_cstr then
        if v == nil then return nil end
        local ok_s, s = pcall(ffi.string, v)
        if ok_s then return s end
    end
    return nil
end

local function scalar(v)
    if v == nil then return nil end
    local tv = type(v)
    if tv == "string" or tv == "number" or tv == "boolean" then
        return v
    elseif tv == "cdata" then
        local cstr = cdata_to_string(v)
        if cstr ~= nil then
            return cstr
        end
        local s = strip_cdata_suffix(tostring(v))
        local n = tonumber(s)
        if n and s:match("^%-?%d+$") then
            return s -- keep 64-bit precision as a decimal string
        end
        return s
    elseif tv == "userdata" then
        local conv = rawget(_G, "ConvertIDTo64Bit")
        if type(conv) == "function" then
            local ok, u64 = pcall(conv, v)
            if ok and u64 ~= nil then
                return M.normalize_id(u64)
            end
        end
        return M.normalize_id(tostring(v))
    end
    return nil
end

local function ensure_cdef(name, decl)
    if not ffi then return false end
    local ok = pcall(ffi.typeof, name)
    if ok then return true end
    local cok = pcall(ffi.cdef, decl)
    return cok and pcall(ffi.typeof, name)
end

local function component_field(id, field)
    local luaid = M.to_lua_id(id)
    local ok, value = call_any("GetComponentData", luaid, field)
    if not ok then
        -- Some builds expose GetComponentData2 with an out struct only; skip.
        return nil
    end
    return scalar(value)
end

function M.component(id)
    local out = { id = M.normalize_id(id) }
    local luaid = M.to_lua_id(id)
    local fields = {
        "name", "owner", "sector", "sectorid",
        "hull", "hullmax", "hullpercent", "shield", "shieldmax", "shieldpercent",
        "isplayerowned", "macro", "idcode",
    }
    local failures = {}
    for _, field in ipairs(fields) do
        local v = component_field(id, field)
        if v ~= nil then
            if field == "owner" or field == "sectorid" then
                out[field] = M.normalize_id(v)
            elseif field == "idcode" then
                out.idcode = tostring(v)
            else
                out[field] = v
            end
        else
            failures[#failures + 1] = field
        end
    end

    -- Class via C.GetComponentClass (or GetComponentData fallback for mocks).
    local ok_cls, cls = call_c("GetComponentClass", luaid)
    if ok_cls and cls ~= nil then
        out.class = scalar(cls)
    else
        local cls_data = component_field(id, "class")
        if cls_data ~= nil then out.class = cls_data end
    end

    -- Commander via global GetCommander (or GetComponentData fallback for mocks).
    local ok_cmd, cmd = call_global("GetCommander", luaid)
    if ok_cmd and cmd ~= nil then
        local norm_cmd = M.normalize_id(scalar(cmd) or cmd)
        if norm_cmd and norm_cmd ~= "0" and norm_cmd ~= "" then
            out.commander = norm_cmd
        end
    else
        local cmd_data = component_field(id, "commander")
        if cmd_data ~= nil then
            local norm_cmd = M.normalize_id(cmd_data)
            if norm_cmd and norm_cmd ~= "0" and norm_cmd ~= "" then
                out.commander = norm_cmd
            end
        end
    end

    -- Subordinates / iscommander via global GetSubordinates.
    local ok_sub, subs = call_global("GetSubordinates", luaid)
    if ok_sub and type(subs) == "table" then
        out.subordinates = #subs
        out.iscommander = (#subs > 0)
    else
        local iscmd = component_field(id, "iscommander")
        if iscmd ~= nil then out.iscommander = (iscmd == true) end
    end

    if #failures > 0 then
        out.missing_fields = failures
    end
    return out
end

local function count_any(name, ...)
    local ok, v = call_any(name, ...)
    if not ok then return nil end
    return as_number(v)
end

local function get_player_ship_ids(limit)
    local n = count_any("GetNumAllFactionShips", "player")
    if not n then
        return nil, "GetNumAllFactionShips unavailable"
    end
    if limit and n > limit then n = limit end
    if n <= 0 then return {}, nil end
    if not ensure_cdef("UniverseID", "typedef uint64_t UniverseID;") then
        return nil, "UniverseID typedef unavailable"
    end
    local ok, arr = pcall(ffi.new, "UniverseID[?]", n)
    if not ok then return nil, "alloc failed: " .. tostring(arr) end
    local okfill, got = call_c("GetAllFactionShips", arr, n, "player")
    if not okfill then
        return nil, "GetAllFactionShips failed: " .. tostring(got)
    end
    got = as_number(got) or 0
    local out = {}
    for i = 0, got - 1 do
        out[#out + 1] = M.normalize_id(arr[i])
    end
    return out, nil
end

local function get_player_station_ids(limit)
    local n = count_any("GetNumAllFactionStations", "player")
    if not n then
        return nil, "GetNumAllFactionStations unavailable"
    end
    if limit and n > limit then n = limit end
    if n <= 0 then return {}, nil end
    if not ensure_cdef("UniverseID", "typedef uint64_t UniverseID;") then
        return nil, "UniverseID typedef unavailable"
    end
    local ok, arr = pcall(ffi.new, "UniverseID[?]", n)
    if not ok then return nil, "alloc failed: " .. tostring(arr) end
    local okfill, got = call_c("GetAllFactionStations", arr, n, "player")
    if not okfill then
        return nil, "GetAllFactionStations failed: " .. tostring(got)
    end
    got = as_number(got) or 0
    local out = {}
    for i = 0, got - 1 do
        out[#out + 1] = M.normalize_id(arr[i])
    end
    return out, nil
end

M.ship_ids, M.station_ids = get_player_ship_ids, get_player_station_ids

local function get_order_definitions(limit)
    if not ffi then return nil, "ffi unavailable" end
    local okcdef = ensure_cdef("OrderDefinition", [[
        typedef struct {
            const char* id;
            const char* name;
            const char* icon;
            const char* description;
            const char* category;
            const char* categoryname;
            bool infinite;
            uint32_t requiredSkill;
        } OrderDefinition;
    ]])
    if not okcdef then return nil, "OrderDefinition typedef unavailable" end

    local n = count_any("GetNumOrderDefinitions") or 0
    if limit and n > limit then n = limit end
    if n <= 0 then return {}, nil end

    local ok, arr = pcall(ffi.new, "OrderDefinition[?]", n)
    if not ok then return nil, "alloc failed: " .. tostring(arr) end
    local okfill, got = call_c("GetOrderDefinitions", arr, n)
    if not okfill then
        return nil, "GetOrderDefinitions failed: " .. tostring(got)
    end
    got = as_number(got) or 0
    local out = {}
    for i = 0, got - 1 do
        local d = arr[i]
        out[#out + 1] = {
            id = d.id ~= nil and ffi.string(d.id) or nil,
            name = d.name ~= nil and ffi.string(d.name) or nil,
            category = d.category ~= nil and ffi.string(d.category) or nil,
            categoryname = d.categoryname ~= nil and ffi.string(d.categoryname) or nil,
            description = d.description ~= nil and ffi.string(d.description) or nil,
            infinite = d.infinite == true,
            requiredskill = as_number(d.requiredSkill),
        }
    end
    return out, nil
end

M.orders = get_order_definitions

local function get_wares(limit)
    if not ffi then return nil, "ffi unavailable" end
    local tags, research, licence, exclusion = "", false, nil, ""
    local n = count_any("GetNumWares", tags, research, licence, exclusion) or 0
    if limit and n > limit then n = limit end
    if n <= 0 then return {}, nil end

    local ok, arr = pcall(ffi.new, "const char*[?]", n)
    if not ok then return nil, "alloc failed: " .. tostring(arr) end
    local okfill, got = call_c("GetWares", arr, n, tags, research, licence, exclusion)
    if not okfill then
        return nil, "GetWares failed: " .. tostring(got)
    end
    got = as_number(got) or 0
    local out = {}
    for i = 0, got - 1 do
        if arr[i] ~= nil then
            out[#out + 1] = ffi.string(arr[i])
        end
    end
    return out, nil
end

local function get_factions(limit)
    if not ffi then return nil, "ffi unavailable" end
    local n = count_any("GetNumAllFactions", false) or 0
    if limit and n > limit then n = limit end
    if n <= 0 then return {}, nil end

    local ok, arr = pcall(ffi.new, "const char*[?]", n)
    if not ok then return nil, "alloc failed: " .. tostring(arr) end
    local okfill, got = call_c("GetAllFactions", arr, n, false)
    if not okfill then
        return nil, "GetAllFactions failed: " .. tostring(got)
    end
    got = as_number(got) or 0
    local out = {}
    for i = 0, got - 1 do
        if arr[i] ~= nil then
            out[#out + 1] = ffi.string(arr[i])
        end
    end
    return out, nil
end

local function get_sectors(limit)
    -- In X4 9.00, GetSectors(cluster) takes a cluster ID; enumerate via GetClusters.
    local ok_cl, clusters = call_global("GetClusters", true)
    if ok_cl and type(clusters) == "table" and #clusters > 0 then
        local out = {}
        local seen = {}
        for i = 1, #clusters do
            local ok_s, secs = call_global("GetSectors", clusters[i])
            if ok_s and type(secs) == "table" then
                for j = 1, #secs do
                    if limit and #out >= limit then break end
                    local sid = scalar(secs[j]) or M.normalize_id(secs[j])
                    if sid and not seen[sid] then
                        seen[sid] = true
                        local ok_n, sname = call_global("GetComponentData", secs[j], "name")
                        out[#out + 1] = {
                            id = sid,
                            name = (ok_n and sname) or nil,
                        }
                    end
                end
            end
            if limit and #out >= limit then break end
        end
        return out, nil
    end
    -- Fallback: GetSectors() without arguments (used in mocks/older builds).
    local ok, result = call_global("GetSectors")
    if ok and type(result) == "table" then
        local out = {}
        for i = 1, #result do
            if limit and #out >= limit then break end
            out[#out + 1] = M.normalize_id(result[i])
        end
        return out, nil
    end
    local okc, resultc = call_c("GetSectors")
    if okc and type(resultc) == "table" then
        local out = {}
        for i = 1, #resultc do
            if limit and #out >= limit then break end
            out[#out + 1] = M.normalize_id(resultc[i])
        end
        return out, nil
    end
    return nil, "GetSectors unavailable (Lua helper and C export)"
end

M.sectors = get_sectors

function M.status()
    local out = {
        ok = true,
        lua = _VERSION,
        game_time = first_value(call_any("GetCurrentGameTime")),
    }
    local ok, player_id = call_any("GetPlayerID")
    if ok then out.player_id = M.normalize_id(player_id) end
    local okn, player_name = call_any("GetPlayerName")
    if okn then out.player_name = scalar(player_name) end
    local okf, faction = call_any("GetPlayerFactionName", false)
    if okf then out.player_faction = scalar(faction) end
    local okm, money = call_any("GetPlayerMoney")
    if okm then out.money = scalar(money) end
    local okv, version = call_any("GetBuildVersionSuffix")
    if okv then out.build_version = scalar(version) end
    local oks, safe_mode = call_any("GetUISafeModeOption")
    if oks then out.ui_safe_mode = (safe_mode == true) end
    out.ticking = true
    return out
end

function M.catalog(limit)
    limit = limit or MAX_LIST
    local out = {}
    local orders, order_err = get_order_definitions(limit)
    out.orders = { count = orders and #orders or 0, items = orders or {}, error = order_err }
    local wares, ware_err = get_wares(limit)
    out.wares = { count = wares and #wares or 0, items = wares or {}, error = ware_err }
    local factions, faction_err = get_factions(limit)
    out.factions = { count = factions and #factions or 0, items = factions or {}, error = faction_err }
    local sectors, sector_err = get_sectors(limit)
    out.sectors = { count = sectors and #sectors or 0, items = sectors or {}, error = sector_err }
    return out
end

function M.empire_overview()
    local out = {
        ok = true,
        game_time = first_value(call_any("GetCurrentGameTime")),
        money = first_value(call_any("GetPlayerMoney")),
        ships = 0,
        stations = 0,
        ship_build_tasks = 0,
        alerts = 0,
    }
    local n = count_any("GetNumAllFactionShips", "player")
    if n then out.ships = n end
    local s = count_any("GetNumAllFactionStations", "player")
    if s then out.stations = s end
    local b = count_any("GetNumPlayerShipBuildTasks", false, true)
    if b then out.ship_build_tasks = b end
    local a = count_any("GetNumPlayerAlerts")
    if a then out.alerts = a end
    local ok, pid = call_any("GetPlayerID")
    if ok then out.player_id = M.normalize_id(pid) end
    return out
end

M.deployable_types = {
    lasertower = "LaserTowers", mine = "Mines", navbeacon = "NavBeacons",
    resourceprobe = "ResourceProbes", satellite = "Satellites",
}

-- Read the entire shared storage, including types not being purchased.
-- Fail closed on missing APIs: an incomplete loadout could sell existing stock.
function M.deployable_storage(ship)
    local storage = { capacity = tonumber(C.GetDefensibleDeployableCapacity(ship)), used = 0, items = {}, wares = {} }
    for _, suffix in pairs(M.deployable_types) do
        local count = C["GetNumAll" .. suffix](ship)
        if count > 0 then
            local items = ffi.new("AmmoData[?]", count)
            local got = C["GetAll" .. suffix](items, count, ship)
            if got ~= count then error("incomplete inventory: " .. suffix, 0) end
            for i = 0, got - 1 do
                local macro, amount = scalar(items[i].macro), tonumber(items[i].amount)
                local ware = scalar(items[i].ware)
                if ware and ware ~= "" then storage.wares[ware] = macro end
                storage.items[macro] = (storage.items[macro] or 0) + amount
                storage.used = storage.used + amount
            end
        end
    end
    storage.free = storage.capacity - storage.used
    return storage
end

local function npc_skill(id, role, skill, textid)
    local ok, npc = call_global("GetComponentData", id, role)
    if not ok then return nil end
    if not npc or scalar(npc) == "0" then return false end
    local found, skills = call_global("GetComponentData", npc, "skills")
    if found and type(skills) == "table" then
        for _, entry in ipairs(skills) do
            if entry.id == skill or entry.name == skill or entry.textid == textid then
                return true, as_number(entry.value)
            end
        end
    end
    return true
end

local function drones(id)
    local result = {}
    for key, category in pairs({ mining = "orecollector", transport = "transport" }) do
        local ok, n = call_c("GetNumStoredUnits", id, category, false)
        if ok then result[key] = as_number(n) end
    end
    if next(result) then return result end
end

function M.station_operations(id)
    local present, skill = npc_skill(id, "tradenpc", "management", 301)
    local out = { has_manager = present, drones = drones(id) }
    if skill then
        out.manager_stars = math.floor(skill * 100 / 3 + 0.5) / 100
        out.manager_max_jumps = math.floor(skill / 3)
    end
    local ok, money, production = call_global("GetComponentData", id, "money", "productionmoney")
    local supply_ok, supply = call_c("GetSupplyBudget", id)
    local trade_ok, trade = call_c("GetTradeWareBudget", id)
    if ok then out.balance = as_number(money) end
    if ok and as_number(production) and supply_ok and trade_ok and supply and trade then
        out.recommended_budget = as_number(production) + (as_number(supply) + as_number(trade)) / 100
    end
    return out
end

function M.ship_operations(id, station)
    local present, skill = npc_skill(id, "assignedpilot", "piloting", 501)
    local out = { has_pilot = present, drones = drones(id), station = station }
    if skill then
        out.pilot_stars = math.floor(skill * 100 / 3 + 0.5) / 100
        -- Skill ceiling in order.trade.routine and order.mining.routine;
        -- actual order limits and blacklists may narrow it further.
        if not station or station.manager_max_jumps or station.has_manager == false then
            out.skill_max_jumps = math.max(math.floor(skill / 3), station and station.manager_max_jumps or 0)
        end
    end
    local ok, n = call_c("GetNumOrders", id)
    if ok then out.queued = as_number(n) end
    if ffi and C then
        pcall(function()
            local default = ffi.new("Order[1]")
            if C.GetDefaultOrder(default, id) then out.default = scalar(default[0].orderdef) end
            if out.queued and out.queued > 0 then
                local orders = ffi.new("Order3[?]", out.queued)
                local count = C.GetOrders3(orders, out.queued, id)
                local got, index = call_c("GetOrderQueueCurrentIdx", id)
                index = got and as_number(index) or 1
                if index >= 1 and index <= count then
                    out.current = scalar(orders[index - 1].orderdef)
                    out.state = scalar(orders[index - 1].statename)
                end
            end
        end)
        pcall(function()
            local failure = ffi.new("OrderFailure")
            if C.GetDefaultOrderFailure(failure, id) then
                out.default_failure = scalar(failure.message)
            end
            local n = C.GetNumOrderFailures(id, true)
            if n > 0 then
                local failures = ffi.new("OrderFailure[?]", n)
                n = C.GetOrderFailures(failures, n, id, true)
                for i = 0, n - 1 do
                    local f = failures[i]
                    if not out.last_failure or f.timestamp > out.last_failure.time then
                        out.last_failure = {
                            time = tonumber(f.timestamp), order = scalar(f.orderdef), message = scalar(f.message),
                        }
                    end
                end
            end
        end)
    end
    return out
end

function M.list_fleets(params)
    params = params or {}
    local limit = tonumber(params.limit) or 200
    if limit > 1000 then limit = 1000 end

    local ids, err = get_player_ship_ids(limit)
    if not ids then
        return { ok = false, error = err, ships = {}, groups = {}, count = 0 }
    end

    local ships = {}
    local groups = {}
    local stations = {}
    for _, id in ipairs(ids) do
        local c = M.component(id)
        if c.commander and stations[c.commander] == nil then
            local parent = M.to_lua_id(c.commander)
            local ok, station = call_c("IsComponentClass", parent, "station")
            stations[c.commander] = ok and station and M.station_operations(parent) or false
        end
        c.operations = M.ship_operations(M.to_lua_id(id), stations[c.commander] or nil)
        c.primarypurpose = component_field(id, "primarypurpose")
        ships[#ships + 1] = c
        local commander = c.commander
        if commander and commander ~= "0" then
            local g = groups[commander]
            if not g then
                g = { commander = commander, ships = {} }
                groups[commander] = g
            end
            g.ships[#g.ships + 1] = id
        elseif c.iscommander == true then
            local g = groups[id]
            if not g then
                g = { commander = id, ships = {} }
                groups[id] = g
            end
        end
    end

    local group_list = {}
    for _, g in pairs(groups) do
        g.count = #g.ships
        group_list[#group_list + 1] = g
    end

    return {
        ok = true,
        count = #ships,
        ships = ships,
        groups = group_list,
    }
end

function M.list_stations(params)
    params = params or {}
    local limit = tonumber(params.limit) or 200
    if limit > 1000 then limit = 1000 end

    local ids, err = get_player_station_ids(limit)
    if not ids then
        return { ok = false, error = err, stations = {}, count = 0 }
    end

    local stations = {}
    for _, id in ipairs(ids) do
        local c = M.component(id)
        local modules = count_any("GetNumStationModules", M.to_lua_id(id), true, false)
        c.operations = M.station_operations(M.to_lua_id(id))
        if modules then c.modules = modules end
        stations[#stations + 1] = c
    end

    return { ok = true, count = #stations, stations = stations }
end

local function jsonable(v, depth, seen)
    depth = depth or 0
    seen = seen or {}
    if depth > 8 then return "<max-depth>" end
    local tv = type(v)
    if v == nil then return nil end
    if tv == "string" then
        if #v > 8192 then return v:sub(1, 8192) .. "...<truncated>" end
        return v
    elseif tv == "number" or tv == "boolean" then
        return v
    elseif tv == "cdata" then
        return strip_cdata_suffix(tostring(v))
    elseif tv == "function" then
        return "<function>"
    elseif tv == "table" then
        if seen[v] then return "<cycle>" end
        seen[v] = true
        local out = {}
        local n = #v
        if n > 0 then
            local cap = n > 2000 and 2000 or n
            for i = 1, cap do out[i] = jsonable(v[i], depth + 1, seen) end
        else
            local count = 0
            for k, val in pairs(v) do
                count = count + 1
                if count > 2000 then break end
                local kt = type(k)
                if kt == "string" or kt == "number" then
                    out[tostring(k)] = jsonable(val, depth + 1, seen)
                end
            end
        end
        seen[v] = nil
        return out
    elseif tv == "userdata" then
        return "<userdata>"
    end
    return nil
end

function M.eval(code)
    if type(code) ~= "string" then
        return { ok = false, error = "code must be a string" }
    end
    if #code > 65536 then
        return { ok = false, error = "code exceeds 64 KiB" }
    end

    local chunk, load_err
    if loadstring then
        chunk, load_err = loadstring(code, "x4corp_eval")
    elseif load then
        chunk, load_err = load(code, "x4corp_eval")
    else
        return { ok = false, error = "no loadstring/load available" }
    end
    if not chunk then
        return { ok = false, error = tostring(load_err) }
    end

    local env = setmetatable({}, { __index = _G })
    if setfenv then
        pcall(setfenv, chunk, env)
    end

    local results = { pcall(chunk) }
    local ok = table.remove(results, 1)
    if not ok then
        return { ok = false, error = tostring(results[1]) }
    end

    local value = results[1]
    local okjson, encoded = pcall(function()
        return JSON.encode(jsonable(value))
    end)
    if not okjson then
        return { ok = true, result = "<unserialisable>", encode_error = tostring(encoded) }
    end
    if encoded and #encoded > MAX_EVAL_RESULT then
        return { ok = true, result = encoded:sub(1, MAX_EVAL_RESULT), truncated = true }
    end
    return { ok = true, result = encoded or "null" }
end

function M.handle(method, params)
    if method == "ping" then
        return { ok = true, pong = true, ticking = true, game_time = first_value(call_any("GetCurrentGameTime")) }
    elseif method == "status" then
        return { ok = true, status = M.status() }
    elseif method == "catalog" then
        return { ok = true, catalog = M.catalog(params and params.limit) }
    elseif method == "empire_overview" then
        return { ok = true, overview = M.empire_overview() }
    elseif method == "list_fleets" then
        return M.list_fleets(params)
    elseif method == "list_stations" then
        return M.list_stations(params)
    elseif method == "eval" then
        return M.eval(params and params.code)
    end
    for _, mod_name in ipairs({ "X4CorpOrders", "X4CorpEconomy", "X4CorpRules", "X4CorpIntel", "X4CorpConstruction", "X4CorpCombat" }) do
        local sub = rawget(_G, mod_name)
        if type(sub) == "table" and type(sub.handle) == "function" then
            local res = sub.handle(method, params)
            if res ~= nil then
                return res
            end
        end
    end
    return { ok = false, error = "unknown method: " .. tostring(method) }
end

_G.X4CorpState = M
return M
