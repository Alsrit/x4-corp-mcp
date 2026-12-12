-- Pack C: Combat doctrine (turrets, drones, subordinate group flags),
-- deployables and PHQ research for X4: Foundations 9.00+.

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
    if type(fn) ~= "function" then return false, "missing global " .. name end
    return pcall(fn, ...)
end

local function call_c(name, ...)
    if not C then return false, "ffi.C unavailable" end
    local okget, fn = pcall(function() return C[name] end)
    if not okget or fn == nil then return false, "C." .. name .. " unavailable" end
    return pcall(fn, ...)
end

function M.ship_set_turrets(params)
    params = params or {}
    local ship_id = params.ship_id or params.id
    if not ship_id then return { ok = false, error = "ship_id is required" } end
    local sid = to_64bit_id(ship_id)
    local scope = tostring(params.scope or "all"):lower()
    local applied = {}
    local errors = {}

    if params.mode ~= nil then
        local mode = tostring(params.mode)
        local fn = "SetAllTurretModes"
        if scope == "missile" then
            fn = "SetAllMissileTurretModes"
        elseif scope == "non_missile" then
            fn = "SetAllNonMissileTurretModes"
        end
        local ok, err = call_c(fn, sid, mode)
        if ok then applied[#applied + 1] = fn else errors[#errors + 1] = tostring(err) end
    end
    if params.armed ~= nil then
        local ok, err = call_c("SetAllTurretsArmed", sid, params.armed == true)
        if ok then applied[#applied + 1] = "SetAllTurretsArmed" else errors[#errors + 1] = tostring(err) end
    end

    return {
        ok = #errors == 0 and #applied > 0,
        ship_id = normalize_id(ship_id),
        scope = scope,
        applied = applied,
        errors = errors,
    }
end

function M.ship_set_drones(params)
    params = params or {}
    local ship_id = params.ship_id or params.id
    if not ship_id then return { ok = false, error = "ship_id is required" } end
    local sid = to_64bit_id(ship_id)
    local drone_type = params.drone_type and tostring(params.drone_type) or nil
    local applied = {}
    local errors = {}

    if drone_type and params.mode ~= nil then
        local ok, err = call_c("SetDroneMode", sid, drone_type, tostring(params.mode))
        if ok then applied[#applied + 1] = "SetDroneMode" else errors[#errors + 1] = tostring(err) end
    end
    if params.armed ~= nil then
        if drone_type then
            local ok, err = call_c("SetDroneTypeArmed", sid, drone_type, params.armed == true)
            if ok then applied[#applied + 1] = "SetDroneTypeArmed" else errors[#errors + 1] = tostring(err) end
        else
            local ok, err = call_c("SetAllDronesArmed", sid, params.armed == true)
            if ok then applied[#applied + 1] = "SetAllDronesArmed" else errors[#errors + 1] = tostring(err) end
        end
    end

    local current_mode = nil
    if drone_type then
        local ok_m, cur = call_c("GetCurrentDroneMode", sid, drone_type)
        if ok_m and cur ~= nil then current_mode = cstr(cur) end
    end

    return {
        ok = #errors == 0 and (#applied > 0 or current_mode ~= nil),
        ship_id = normalize_id(ship_id),
        drone_type = drone_type,
        current_mode = current_mode,
        applied = applied,
        errors = errors,
    }
end

function M.fleet_group_flags(params)
    params = params or {}
    local commander_id = params.commander_id or params.ship_id or params.id
    local group = tonumber(params.group)
    if not commander_id or not group then
        return { ok = false, error = "commander_id and group are required" }
    end
    local cid = to_64bit_id(commander_id)
    local applied = {}
    local errors = {}

    local flag_map = {
        { key = "attack_on_sight", fn = "SetSubordinateGroupAttackOnSight" },
        { key = "dock_at_commander", fn = "SetSubordinateGroupDockAtCommander" },
        { key = "reinforce_fleet", fn = "SetSubordinateGroupReinforceFleet" },
        { key = "respond_to_distress", fn = "SetSubordinateGroupRespondToDistressCalls" },
        { key = "resupply_at_fleet", fn = "SetSubordinateGroupResupplyAtFleet" },
    }
    for _, item in ipairs(flag_map) do
        if params[item.key] ~= nil then
            local ok, err = call_c(item.fn, cid, group, params[item.key] == true)
            if ok then applied[#applied + 1] = item.key else errors[#errors + 1] = item.fn .. ": " .. tostring(err) end
        end
    end

    return {
        ok = #errors == 0 and #applied > 0,
        commander_id = normalize_id(commander_id),
        group = group,
        applied = applied,
        errors = errors,
    }
end

function M.research_manage(params)
    params = params or {}
    local action = tostring(params.action or "list"):lower()
    if action == "start" then
        local ware_id = params.ware_id
        local mod_id = params.research_module_id or 0
        if not ware_id then return { ok = false, error = "ware_id is required for action=start" } end
        local ok_s, err_s = call_c("StartResearch", tostring(ware_id), mod_id ~= 0 and to_64bit_id(mod_id) or 0)
        if not ok_s then
            return { ok = false, error = "StartResearch failed: " .. tostring(err_s) }
        end
        return { ok = true, started = true, ware_id = ware_id }
    end

    -- List available research wares from library
    local ok_lib, lib = call_global("GetLibrary", "research")
    local items = {}
    if ok_lib and type(lib) == "table" then
        for _, entry in ipairs(lib) do
            if type(entry) == "table" then
                items[#items + 1] = {
                    id = entry.id,
                    name = entry.name,
                    description = type(entry.description) == "string" and entry.description:sub(1, 200) or nil,
                }
            end
        end
    end
    return { ok = true, count = #items, research = items }
end

function M.ship_deploy_object(params)
    params = params or {}
    local orders = rawget(_G, "X4CorpOrders")
    if not orders or not orders.give_order then
        return { ok = false, error = "X4CorpOrders unavailable" }
    end
    local ship_id = params.ship_id or params.id
    local macro = params.macro
    local sector_id = params.sector_id
    if not ship_id or not macro or not sector_id then
        return { ok = false, error = "ship_id, macro and sector_id are required" }
    end
    return orders.give_order({
        ship_id = ship_id,
        order_id = "DeployObjectAtPosition",
        params = {
            destination = {
                sector = sector_id,
                x = params.x,
                y = params.y,
                z = params.z,
            },
            objectstodeploy = { macro },
            amountstodeploy = { params.amount or 1 },
        },
        is_default = false,
        enable = true,
    })
end

function M.handle(method, params)
    if method == "ship_set_turrets" then
        return M.ship_set_turrets(params)
    elseif method == "ship_set_drones" then
        return M.ship_set_drones(params)
    elseif method == "fleet_group_flags" then
        return M.fleet_group_flags(params)
    elseif method == "research_manage" then
        return M.research_manage(params)
    elseif method == "ship_deploy_object" then
        return M.ship_deploy_object(params)
    end
    return nil
end

_G.X4CorpCombat = M
return M
