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

function M.create_build_plot(params)
    params = params or {}
    local sector_id = params.sector_id
    if not sector_id then return { ok = false, error = "sector_id is required" } end
    if not ffi or not C then return { ok = false, error = "ffi.C unavailable" } end

    local ok_p, loc = pcall(ffi.new, "UIPosRot")
    if not ok_p then return { ok = false, error = "UIPosRot struct unavailable" } end
    loc.x = tonumber(params.x) or 0
    loc.y = tonumber(params.y) or 0
    loc.z = tonumber(params.z) or 0
    loc.yaw = tonumber(params.yaw) or 0
    loc.pitch = tonumber(params.pitch) or 0
    loc.roll = tonumber(params.roll) or 0

    local sx = tonumber(params.size_x) or 4000
    local sy = tonumber(params.size_y) or 4000
    local sz = tonumber(params.size_z) or 4000
    local faction = tostring(params.faction_id or "player")

    local ok_r, stid = call_c("ReserveBuildPlot", to_64bit_id(sector_id), faction, "", loc, sx, sy, sz)
    if not ok_r then
        return { ok = false, error = "ReserveBuildPlot failed: " .. tostring(stid) }
    end
    local norm_st = normalize_id(stid)
    return {
        ok = norm_st ~= nil and norm_st ~= "0",
        verified = norm_st ~= nil and norm_st ~= "0",
        station_id = norm_st,
        sector_id = normalize_id(sector_id),
        position = { x = loc.x, y = loc.y, z = loc.z },
        size = { x = sx, y = sy, z = sz },
    }
end

function M.extend_build_plot(params)
    params = params or {}
    local station_id = params.station_id or params.id
    if not station_id then return { ok = false, error = "station_id is required" } end
    if not ffi or not C then return { ok = false, error = "ffi.C unavailable" } end

    local ok_c, pos = pcall(ffi.new, "Coord3D")
    local ok_n, neg = pcall(ffi.new, "Coord3D")
    if not (ok_c and ok_n) then return { ok = false, error = "Coord3D struct unavailable" } end
    pos.x = tonumber(params.pos_x) or 0
    pos.y = tonumber(params.pos_y) or 0
    pos.z = tonumber(params.pos_z) or 0
    neg.x = tonumber(params.neg_x) or 0
    neg.y = tonumber(params.neg_y) or 0
    neg.z = tonumber(params.neg_z) or 0

    local ok_e, res_e = call_c("ExtendBuildPlot", to_64bit_id(station_id), pos, neg, params.allow_reduction == true)
    if not ok_e then
        return { ok = false, error = "ExtendBuildPlot failed: " .. tostring(res_e) }
    end
    return { ok = res_e == true, verified = res_e == true, station_id = normalize_id(station_id) }
end

function M.import_construction_plan(params)
    params = params or {}
    local filename = params.filename
    local plan_id = params.plan_id
    if not filename or not plan_id then
        return { ok = false, error = "filename and plan_id are required" }
    end
    local ok_i, err_i = call_c("ImportMapConstructionPlan", tostring(filename), tostring(plan_id))
    if not ok_i then
        return { ok = false, error = "ImportMapConstructionPlan failed: " .. tostring(err_i) }
    end
    return { ok = true, filename = filename, plan_id = plan_id }
end

function M.hire_builder(params)
    params = params or {}
    local builder_id = params.builder_ship_id
    local station_id = params.station_id
    if not builder_id or not station_id then
        return { ok = false, error = "builder_ship_id and station_id are required" }
    end
    local orders = rawget(_G, "X4CorpOrders")
    if not orders or not orders.give_order then
        return { ok = false, error = "X4CorpOrders unavailable" }
    end
    return orders.give_order({
        ship_id = builder_id,
        order_id = "AssignToBuild",
        params = { buildobject = station_id },
        is_default = false,
        enable = true,
    })
end

function M.get_build_storages(params)
    params = params or {}
    local sector_id = params.sector_id
    if not sector_id then return { ok = false, error = "sector_id is required" } end
    local fn = rawget(_G, "GetContainedBuildStoragesByOwner")
    if type(fn) ~= "function" then
        return { ok = false, error = "GetContainedBuildStoragesByOwner unavailable" }
    end
    local ok, list = pcall(fn, to_64bit_id(sector_id), "player")
    if not ok or type(list) ~= "table" then
        return { ok = true, count = 0, storages = {} }
    end
    local out = {}
    for _, bsid in ipairs(list) do
        local conv = rawget(_G, "ConvertIDTo64Bit")
        local b64 = (type(conv) == "function") and conv(bsid) or bsid
        local ok_a, money = pcall(rawget(_G, "GetAccountData"), bsid, "money")
        out[#out + 1] = {
            id = normalize_id(b64),
            money = ok_a and as_number(money) or 0,
        }
    end
    return { ok = true, sector_id = normalize_id(sector_id), count = #out, storages = out }
end

local function alloc_loadout2(counts)
    local lo = ffi.new("UILoadout2")
    local keep = {}
    local function alloc(field, nfield, ctype, n)
        n = as_number(n) or 0
        lo[nfield] = n
        if n > 0 then
            local arr = ffi.new(ctype .. "[?]", n)
            lo[field] = arr
            keep[#keep + 1] = arr
        end
    end
    alloc("weapons", "numweapons", "UILoadoutMacroData2", counts.numweapons)
    alloc("turrets", "numturrets", "UILoadoutMacroData2", counts.numturrets)
    alloc("shields", "numshields", "UILoadoutMacroData2", counts.numshields)
    alloc("engines", "numengines", "UILoadoutMacroData2", counts.numengines)
    alloc("turretgroups", "numturretgroups", "UILoadoutGroupData2", counts.numturretgroups)
    alloc("shieldgroups", "numshieldgroups", "UILoadoutGroupData2", counts.numshieldgroups)
    alloc("ammo", "numammo", "UILoadoutAmmoData", counts.numammo)
    alloc("units", "numunits", "UILoadoutAmmoData", counts.numunits)
    alloc("software", "numsoftware", "UILoadoutSoftwareData", counts.numsoftware)
    alloc("crew", "numcrew", "UILoadoutCrewData", counts.numcrew)
    return lo, keep
end

function M.buy_ship(params)
    params = params or {}
    local shipyard_id = params.shipyard_id
    local macro = params.macro
    if not shipyard_id or type(macro) ~= "string" or macro == "" then
        return { ok = false, error = "shipyard_id and macro are required" }
    end
    if not ffi or not C then return { ok = false, error = "ffi.C unavailable" } end

    local syid = to_64bit_id(shipyard_id)
    local level = tonumber(params.loadout_level) or 0.5
    local loadout_id = params.loadout_id
    local custom_name = tostring(params.custom_name or "")

    local ok_c, counts = pcall(ffi.new, "UILoadoutCounts2")
    if not ok_c then return { ok = false, error = "UILoadoutCounts2 struct unavailable" } end

    if type(loadout_id) == "string" and loadout_id ~= "" then
        local ok_can, can_b = call_c("CanBuildLoadout", syid, 0, macro, loadout_id)
        if ok_can and not can_b then
            return { ok = false, error = "shipyard cannot build loadout '" .. loadout_id .. "' for " .. macro }
        end
        call_c("GetLoadoutCounts2", counts, 0, macro, loadout_id)
    else
        local ok_can, can_g = call_c("CanGenerateValidLoadout", syid, macro)
        if ok_can and not can_g then
            return { ok = false, error = "shipyard cannot build ship macro '" .. macro .. "'" }
        end
        call_c("GenerateShipLoadoutCounts2", counts, syid, 0, macro, level)
    end

    local ok_lo, lo, keep = pcall(alloc_loadout2, counts)
    if not ok_lo then
        return { ok = false, error = "failed to allocate UILoadout2: " .. tostring(lo) }
    end

    if type(loadout_id) == "string" and loadout_id ~= "" then
        call_c("GetLoadout2", lo, 0, macro, loadout_id)
    else
        call_c("GenerateShipLoadout2", lo, syid, 0, macro, level)
    end

    local ok_pr, price = call_c("GetEstimatedBuildPrice", syid, macro)
    price = ok_pr and as_number(price) or 0

    local crew_tx = ffi.new("CrewTransferInfo2")
    local ok_add, task_id = call_c(
        "AddBuildTask6",
        syid, 0, macro, lo, price, crew_tx, false, custom_name, nil
    )
    -- keep reference alive across FFI call
    local _ = keep
    if not ok_add then
        return { ok = false, error = "AddBuildTask6 failed: " .. tostring(task_id) }
    end
    local tid = normalize_id(task_id)
    return {
        ok = tid ~= nil and tid ~= "0",
        verified = tid ~= nil and tid ~= "0",
        build_task_id = tid,
        shipyard_id = normalize_id(shipyard_id),
        macro = macro,
        estimated_price = price,
        loadout_id = loadout_id,
        loadout_level = level,
    }
end

function M.ship_repair_resupply(params)
    params = params or {}
    local ship_id = params.ship_id
    local shipyard_id = params.shipyard_id
    local action = tostring(params.action or "repair"):lower()
    if not ship_id or not shipyard_id then
        return { ok = false, error = "ship_id and shipyard_id are required" }
    end
    local orders = rawget(_G, "X4CorpOrders")
    if not orders or not orders.give_order then
        return { ok = false, error = "X4CorpOrders unavailable" }
    end
    local order_id = (action == "resupply") and "Resupply" or "Repair"
    return orders.give_order({
        ship_id = ship_id,
        order_id = order_id,
        params = { destination = shipyard_id },
        is_default = false,
        enable = true,
    })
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
    elseif method == "buy_ship" then
        return M.buy_ship(params)
    elseif method == "ship_repair_resupply" then
        return M.ship_repair_resupply(params)
    elseif method == "station_module_control" then
        return M.station_module_control(params)
    elseif method == "station_build_settings" then
        return M.station_build_settings(params)
    elseif method == "create_build_plot" then
        return M.create_build_plot(params)
    elseif method == "extend_build_plot" then
        return M.extend_build_plot(params)
    elseif method == "remove_build_plot" then
        return M.remove_build_plot(params)
    elseif method == "import_construction_plan" then
        return M.import_construction_plan(params)
    elseif method == "hire_builder" then
        return M.hire_builder(params)
    elseif method == "get_build_storages" then
        return M.get_build_storages(params)
    end
    return nil
end

_G.X4CorpConstruction = M
return M
