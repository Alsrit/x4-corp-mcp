-- Pack B: Shipyards, build tasks, construction plans, loadouts, sell ship,
-- module pause/unpause and build settings for X4: Foundations 9.00+.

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

local function call_c(name, ...)
    if not C then return false, "ffi.C unavailable" end
    local okget, fn = pcall(function() return C[name] end)
    if not okget or fn == nil then
        return false, "C." .. name .. " unavailable"
    end
    return pcall(fn, ...)
end

function M.get_build_tasks(params)
    params = params or {}
    if not ffi or not C then return { ok = false, error = "ffi.C unavailable" } end
    local cid = params.container_id and to_64bit_id(params.container_id) or 0
    local bmid = params.build_module_id and to_64bit_id(params.build_module_id) or 0
    local in_prog = params.in_progress == true
    local inc_upg = params.include_upgrade ~= false

    local ok_n, n = call_c("GetNumBuildTasks", cid, bmid, in_prog, inc_upg)
    n = ok_n and as_number(n) or 0
    local tasks = {}
    if n > 0 then
        local ok_a, buf = pcall(ffi.new, "BuildTaskInfo[?]", n)
        if ok_a then
            local ok_g, got = call_c("GetBuildTasks", buf, n, cid, bmid, in_prog, inc_upg)
            got = ok_g and as_number(got) or 0
            for i = 0, got - 1 do
                local t = buf[i]
                tasks[#tasks + 1] = {
                    id = normalize_id(t.id),
                    buildingcontainer = normalize_id(t.buildingcontainer),
                    component = normalize_id(t.component),
                    macro = cstr(t.macro),
                    factionid = cstr(t.factionid),
                    buildercomponent = normalize_id(t.buildercomponent),
                    price = as_number(t.price),
                    ismissingresources = t.ismissingresources == true,
                    queueposition = as_number(t.queueposition),
                }
            end
        end
    end

    return { ok = true, count = #tasks, tasks = tasks }
end

function M.list_construction_plans()
    if not ffi or not C then return { ok = false, error = "ffi.C unavailable" } end
    local ok_n, n = call_c("GetNumConstructionPlans")
    n = ok_n and as_number(n) or 0
    local plans = {}
    if n > 0 then
        local ok_a, buf = pcall(ffi.new, "UIConstructionPlan[?]", n)
        if ok_a then
            local ok_g, got = call_c("GetConstructionPlans", buf, n)
            got = ok_g and as_number(got) or 0
            for i = 0, got - 1 do
                plans[#plans + 1] = {
                    id = cstr(buf[i].id),
                    name = cstr(buf[i].name),
                    source = cstr(buf[i].source),
                    deleteable = buf[i].deleteable == true,
                }
            end
        end
    end
    return { ok = true, count = #plans, plans = plans }
end

function M.list_loadouts(params)
    params = params or {}
    if not ffi or not C then return { ok = false, error = "ffi.C unavailable" } end
    local cid = params.component_id and to_64bit_id(params.component_id) or 0
    local macro = tostring(params.macro or "")
    local ok_n, n = call_c("GetNumLoadoutsInfo", cid, macro)
    n = ok_n and as_number(n) or 0
    local loadouts = {}
    if n > 0 then
        local ok_a, buf = pcall(ffi.new, "UILoadoutInfo[?]", n)
        if ok_a then
            local ok_g, got = call_c("GetLoadoutsInfo", buf, n, cid, macro)
            got = ok_g and as_number(got) or 0
            for i = 0, got - 1 do
                loadouts[#loadouts + 1] = {
                    id = cstr(buf[i].id),
                    name = cstr(buf[i].name),
                    iconid = cstr(buf[i].iconid),
                    deleteable = buf[i].deleteable == true,
                }
            end
        end
    end
    return { ok = true, count = #loadouts, loadouts = loadouts }
end

function M.sell_ship(params)
    params = params or {}
    local ship_id = params.ship_id
    local shipyard_id = params.shipyard_id
    if not ship_id or not shipyard_id then
        return { ok = false, error = "ship_id and shipyard_id are required" }
    end
    local ok_s, err_s = call_c("SellPlayerShip", to_64bit_id(ship_id), to_64bit_id(shipyard_id))
    if not ok_s then
        return { ok = false, error = "SellPlayerShip failed: " .. tostring(err_s) }
    end
    return {
        ok = true,
        ship_id = normalize_id(ship_id),
        shipyard_id = normalize_id(shipyard_id),
        sold = true,
    }
end

function M.station_module_control(params)
    params = params or {}
    local module_id = params.module_id
    if not module_id then return { ok = false, error = "module_id is required" } end
    local pause = params.pause == true
    local fn = (params.is_processing == true) and "PauseProcessingModule" or "PauseProductionModule"
    local ok_p, err_p = call_c(fn, to_64bit_id(module_id), pause)
    if not ok_p then
        return { ok = false, error = fn .. " failed: " .. tostring(err_p) }
    end
    return { ok = true, module_id = normalize_id(module_id), paused = pause, method = fn }
end

function M.station_build_settings(params)
    params = params or {}
    local station_id = params.station_id or params.id
    if not station_id then return { ok = false, error = "station_id is required" } end
    local stid = to_64bit_id(station_id)
    local applied = {}
    local errors = {}

    if params.build_method ~= nil then
        local ok_m, err_m = call_c("SetContainerBuildMethod", stid, tostring(params.build_method))
        if ok_m then applied[#applied + 1] = "build_method" else errors[#errors + 1] = tostring(err_m) end
    end
    if params.price_factor ~= nil then
        local ok_f, err_f = call_c("SetContainerBuildPriceFactor", stid, tonumber(params.price_factor))
        if ok_f then applied[#applied + 1] = "price_factor" else errors[#errors + 1] = tostring(err_f) end
    end

    local ok_gm, cur_method = call_c("GetContainerBuildMethod", stid)
    local ok_gf, cur_factor = call_c("GetContainerBuildPriceFactor", stid)
    return {
        ok = #errors == 0,
        station_id = normalize_id(station_id),
        applied = applied,
        errors = errors,
        build_method = ok_gm and cstr(cur_method) or nil,
        price_factor = ok_gf and as_number(cur_factor) or nil,
    }
end

function M.remove_build_plot(params)
    params = params or {}
    local station_id = params.station_id or params.id
    if not station_id then return { ok = false, error = "station_id is required" } end
    local ok_r, res_r = call_c("RemoveBuildPlot2", to_64bit_id(station_id), params.remove_cargo == true)
    if not ok_r then
        return { ok = false, error = "RemoveBuildPlot2 failed: " .. tostring(res_r) }
    end
    return { ok = res_r == true, station_id = normalize_id(station_id), removed = res_r == true }
end

function M.handle(method, params)
    if method == "get_build_tasks" then
        return M.get_build_tasks(params)
    elseif method == "list_construction_plans" then
        return M.list_construction_plans()
    elseif method == "list_loadouts" then
        return M.list_loadouts(params)
    elseif method == "sell_ship" then
        return M.sell_ship(params)
    elseif method == "station_module_control" then
        return M.station_module_control(params)
    elseif method == "station_build_settings" then
        return M.station_build_settings(params)
    elseif method == "remove_build_plot" then
        return M.remove_build_plot(params)
    end
    return nil
end

_G.X4CorpConstruction = M
return M
