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
    if st and st.normalize_id then return st.normalize_id(id) end
    return id ~= nil and tostring(id):gsub("ULL$", ""):gsub("LL$", "") or nil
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

local function call_global(name, ...)
    local fn = rawget(_G, name)
    if type(fn) ~= "function" then return false, name .. " unavailable" end
    return pcall(fn, ...)
end

local function component_id(id)
    if id == nil then return nil end
    local ok, converted = call_global("ConvertIDTo64Bit", id)
    return ok and converted or to_64bit_id(id)
end

function M.get_build_tasks(params)
    params = params or {}
    if not ffi or not C then return { ok = false, error = "ffi.C unavailable" } end
    local cid = params.container_id and to_64bit_id(params.container_id) or 0
    local bmid = params.build_module_id and to_64bit_id(params.build_module_id) or 0
    local in_prog = params.in_progress == true
    local inc_upg = params.include_upgrade ~= false

    local count, read, args = "GetNumPlayerShipBuildTasks", "GetPlayerShipBuildTasks", { in_prog, inc_upg }
    if params.container_id then
        count, read, args = "GetNumBuildTasks", "GetBuildTasks", { cid, bmid, in_prog, inc_upg }
    end
    local ok_n, n = call_c(count, unpack(args))
    if not ok_n then return { ok = false, error = tostring(n) } end
    n = as_number(n) or 0
    local tasks = {}
    if n > 0 then
        local ok_a, buf = pcall(ffi.new, "BuildTaskInfo[?]", n)
        if not ok_a then return { ok = false, error = tostring(buf) } end
        local ok_g, got = call_c(read, buf, n, unpack(args))
        if not ok_g then return { ok = false, error = tostring(got) } end
        got = as_number(got) or 0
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
    for _, size in ipairs({ sx, sy, sz }) do
        if not (size > 0 and size < math.huge) then
            return { ok = false, error = "plot dimensions must be positive and finite" }
        end
    end
    local faction = tostring(params.faction_id or "player")
    local module_set = tostring(params.module_set or "factory")

    local ok_r, stid = call_c("ReserveBuildPlot", to_64bit_id(sector_id), faction, module_set, loc, sx, sy, sz)
    if not ok_r then
        return { ok = false, error = "ReserveBuildPlot failed: " .. tostring(stid) }
    end
    local norm_st = normalize_id(stid)
    if not norm_st or norm_st == "0" then
        return { ok = false, error = "ReserveBuildPlot rejected the plot" }
    end
    return {
        ok = true,
        verified = true,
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
    local n = C.GetNumImportableConstructionPlans()
    local buf = ffi.new("UIConstructionPlanInfo[?]", n)
    local match
    for i = 0, C.GetImportableConstructionPlans(buf, n) - 1 do
        local file = cstr(buf[i].filename)
        if file == filename or file .. ".xml" == filename then match = file; break end
    end
    if not match then return { ok = false, error = "plan not listed for import: " .. filename } end
    for _, plan in ipairs(M.list_construction_plans().plans) do
        if plan.id == plan_id then
            return { ok = false, error = "plan ID already registered; use a new plan_id for a revised design" }
        end
    end
    local ok_i, err_i = call_c("ImportMapConstructionPlan", match, tostring(plan_id))
    if not ok_i then
        return { ok = false, error = "ImportMapConstructionPlan failed: " .. tostring(err_i) }
    end
    if not C.IsConstructionPlanValid(plan_id, ffi.new("uint32_t[1]")) then
        return { ok = false, error = "imported plan missing or invalid" }
    end
    return { ok = true, filename = filename, plan_id = plan_id }
end

local function inspect_plan(plan_id, station)
    local invalid = ffi.new("uint32_t[1]")
    if not C.IsConstructionPlanValid(plan_id, invalid) then
        return false, { valid = false, invalid_patches = tonumber(invalid[0]), error = "invalid construction plan" }
    end
    -- A saved plan still needs an existing container for the blueprint check.
    if station == 0 then
        station = C.GetPlayerContainerID()
        if station == 0 then station = C.GetPlayerShipID() end
        if station == 0 then return false, { error = "no player container for blueprint check" } end
    end
    local raw = cstr(C.GetMissingConstructionPlanBlueprints3(station, 0, plan_id, false))
    if not raw or raw:match("^error") then
        return false, { error = "could not check construction plan blueprints: " .. tostring(raw) }
    end
    local missing = {}
    for macro in raw:gmatch("[^;]+") do missing[#missing + 1] = macro end
    local result = { valid = true, missing_blueprints = missing }
    if #missing > 0 then result.error = "missing construction plan blueprints" end
    return #missing == 0, result
end

local function summarize_build_storage(storage)
    local ok, money, wanted = call_global("GetComponentData", storage, "money", "wantedmoney")
    money, wanted = as_number(money), as_number(wanted)
    if not ok or not money or not wanted then error("could not read build storage budget") end

    -- The plan resource API requires an open construction holomap. The storage's
    -- buy offers show the outstanding demand for the project already in the game.
    local missing = {}
    for _, offer in pairs(GetTradeList(storage)) do
        local amount = as_number(offer.amount)
        if offer.isbuyoffer and offer.ware and amount and amount > 0 then
            missing[#missing + 1] = { ware = offer.ware, amount = amount }
        end
    end
    return {
        id = normalize_id(storage),
        money = money,
        wanted_money = wanted,
        budget_deficit = math.max(0, wanted - money),
        missing_resources = missing,
        resource_source = "build_storage_buy_offers",
    }
end

-- Keep a successful debit across retries if the game has not yet recorded the plot payment.
local pending_plot_debits = {}

local function pay_project_plot(station, sector, result)
    local size = C.GetBuildPlotSize(station)
    if size.x <= 0 or size.y <= 0 or size.z <= 0 then error("station has no build plot") end
    local center = C.GetBuildPlotCenterOffset(station)
    local position = C.GetObjectPositionInSector(station)
    local price = tonumber(C.GetBuildPlotPrice(sector, position, size.x, size.y, size.z, "player"))
    if price < 0 then error("could not price build plot") end

    local changed = ffi.new("bool[1]")
    local function read_payment()
        local payment = tonumber(C.GetBuildPlotPayment(station, changed))
        local paid_size = C.GetPaidBuildPlotSize(station)
        local sized = paid_size.x >= size.x and paid_size.y >= size.y and paid_size.z >= size.z
        return payment, sized and (not changed[0] or payment >= price)
    end
    local payment, fully_paid = read_payment()
    result.plot = { price = price, paid = fully_paid, paid_amount = payment }
    local station_id = result.station_id
    if fully_paid then
        pending_plot_debits[station_id] = nil
        return
    end

    local due = math.max(0, price - payment)
    local pay_size = C.PayBuildPlotSize
    if due > 0 and not pending_plot_debits[station_id] then
        local ok_money, money = call_global("GetPlayerMoney")
        if not ok_money or not as_number(money) then error("could not read player balance") end
        if as_number(money) < due then error("insufficient funds for build plot") end
        local control = C.GetSectorControlStation(sector)
        if control == 0 then error("sector has no control station to receive plot payment") end
        local ok_pay, paid = call_global("TransferPlayerMoneyTo", due, control)
        if not ok_pay or paid == false then error("plot payment failed: " .. tostring(paid)) end
        pending_plot_debits[station_id] = due
    elseif due > 0 and pending_plot_debits[station_id] ~= due then
        error("plot fee changed after the debit; verify payment in game")
    end
    result.plot.debited = pending_plot_debits[station_id] or 0
    pay_size(station, size, center)
    result.plot.paid_amount, result.plot.paid = read_payment()
    if not result.plot.paid then error("plot payment could not be verified") end
    pending_plot_debits[station_id] = nil
end

local planner_busy = false
local planner_name = "StationConfigurationMenu"

local function require_empty(station)
    assert(C.GetNumStationModules(station, true, true) == 0
        and C.GetNumPlannedStationModules(station, true) == 0, "apply_plan requires an empty station")
end

local function module_counts(station, map)
    local n, buf, got
    if map then
        n = tonumber(C.GetNumBuildMapConstructionPlan(map, false))
        buf = ffi.new("UIConstructionPlanEntry2[?]", n)
        got = C.GetBuildMapConstructionPlan2(map, station, false, buf, n)
    else
        n = tonumber(C.GetNumPlannedStationModules(station, true))
        buf = ffi.new("UIConstructionPlanEntry[?]", n)
        got = C.GetPlannedStationModules(buf, n, station, true)
    end
    assert(tonumber(got) == n, "incomplete construction sequence")
    local counts = {}
    for i = 0, n - 1 do
        local macro = cstr(buf[i].macroid)
        counts[macro] = (counts[macro] or 0) + 1
    end
    return counts, n
end

local function same_modules(a, b)
    for macro, count in pairs(a) do if b[macro] ~= count then return false end end
    for macro in pairs(b) do if not a[macro] then return false end end
    return true
end

local function fund_storage(result, storage, cap)
    assert(GetComponentData(storage, "isplayerowned"), "build storage not owned")
    local before = summarize_build_storage(storage)
    local amount = math.max(0, math.floor(math.min(cap, before.budget_deficit, GetPlayerMoney())))
    result.funded = 0
    if amount > 0 then
        result.funding_requested = amount
        assert(TransferPlayerMoneyTo(amount, storage) ~= false, "build storage transfer failed")
        result.build_storage = summarize_build_storage(storage)
        result.funded = result.build_storage.money - before.money
        assert(result.funded == amount, "build storage transfer not confirmed; inspect balance before retry")
    else
        result.build_storage = before
    end
end

local function start_planner(result, station, storage, params, cap)
    require_empty(station)
    assert(result.plot and result.plot.paid, "plot payment not confirmed")
    local menu = assert(Helper.getMenu(planner_name), "station configuration menu unavailable")
    local phase, map, draft, committed_at = "opening"
    local token = "x4corp:" .. result.station_id .. ":" .. tostring(result)
    local args = { 0, 0, ConvertStringToLuaID(result.station_id), token }
    local function planner_open()
        if type(View) == "table" and type(View.menus) == "table" then
            for _, m in ipairs(View.menus) do
                if type(m) == "table" and m.name == planner_name then return true end
            end
            return false
        end
        return View.getMenu({ Helper = true }) == planner_name
    end
    local function owns_menu()
        return menu.param and menu.param[4] == token and menu.container == station
            and planner_open()
            and (not map or menu.holomap == map)
    end
    result.finish = function()
        planner_busy = false
        if phase ~= "budget" and owns_menu() then menu.closeMenu("back") end
    end
    result.poll = function(elapsed)
        assert(elapsed < 20, "construction planner timeout: " .. phase)
        if phase == "opening" then
            if not owns_menu() or not menu.holomap or menu.holomap == 0 then return end
            require_empty(station)
            assert(not menu.haschanges, "uncommitted changes in planner")
            map = menu.holomap
            menu.dropdownLoad(nil, params.plan_id)
            phase = "loaded"
            return
        end
        if phase ~= "budget" then
            assert(owns_menu() and not menu.loadoutMode, "construction planner interrupted")
        end
        if phase == "loaded" then
            require_empty(station)
            assert(menu.currentCPID == params.plan_id, "construction plan changed")
            draft, result.module_count = module_counts(station, map)
            assert(next(draft) and (not params.expected_modules or same_modules(draft, params.expected_modules)),
                   "draft does not match requested modules")
            assert(menu.confirmModuleChangesActive(), "planner rejected draft; check geometry, plot and blueprints")
            menu.buttonConfirm()
            phase, result.plan_status = "confirming", "commit_sent"
            return
        end
        if phase == "confirming" then
            if menu.updatePlan or not C.CompareMapConstructionSequenceWithPlanned(map, station, false) then return end
            if not same_modules(draft, module_counts(station)) then return end
            menu.closeMenu("back")
            phase, committed_at, result.plan_status = "budget", elapsed, "applied"
        end
        result.build_storage = summarize_build_storage(storage)
        if cap > 0 then
            if result.build_storage.wanted_money == 0 and elapsed - committed_at < 5 then return end
            fund_storage(result, storage, cap)
            if result.build_storage.wanted_money == 0 then result.budget_pending = true end
        end
        result.ok, result.verified = true, true
        return true
    end
    result.plan_status, planner_busy = "pending", true
    local top = Helper.getMenu and Helper.getMenu("TopLevelMenu")
    local opened, err = pcall(function()
        if top and Helper.closeMenuAndOpenNewMenu then
            Helper.closeMenuAndOpenNewMenu(top, planner_name, args)
            return true
        end
        return OpenMenu(planner_name, args, nil)
    end)
    if not opened or err == false then
        planner_busy, result.poll, result.finish = false, nil, nil
        error("could not open construction planner: " .. tostring(err))
    end
end

local function has_blocking_menu()
    if type(View) ~= "table" then return true end
    if type(View.menus) == "table" then
        for _, m in ipairs(View.menus) do
            if type(m) == "table" and m.type == "Helper" and m.name ~= "TopLevelMenu" then
                return true
            end
        end
        return false
    end
    return View.hasMenu and View.hasMenu({ Helper = true }) or false
end

function M.station_project(params)
    params = params or {}
    local station_id, sector_id, plan_id = params.station_id, params.sector_id, params.plan_id
    if not (station_id or sector_id or plan_id) then
        return { ok = false, error = "station_id, sector_id or plan_id is required" }
    end
    local station = station_id and to_64bit_id(station_id) or 0
    local result = { ok = false, station_id = normalize_id(station_id), plan_id = plan_id }
    local cap = params.fund_build_storage or 0
    if type(cap) ~= "number" or cap < 0 or cap >= 2^53 or cap % 1 ~= 0 then
        return { ok = false, error = "invalid build storage budget" }
    end
    if params.apply_plan then
        if not plan_id or not (station_id or sector_id) or planner_busy or has_blocking_menu() then
            return { ok = false, error = "apply_plan requires a plan, station or sector, and free UI" }
        end
        if station_id then
            local empty, err = pcall(require_empty, station)
            if not empty then result.error = tostring(err); return result end
        end
    end
    if plan_id then
        local ok, ready, plan = pcall(inspect_plan, plan_id, station)
        if not ok then
            result.error = "construction plan check failed: " .. tostring(ready)
            return result
        end
        result.plan = plan
        if not ready then
            result.error = plan.error
            return result
        end
    end
    if not station_id and not sector_id then
        result.ok = true
        return result
    end
    if not station_id then
        local reserved = M.create_build_plot({
            sector_id = sector_id,
            x = params.x, y = params.y, z = params.z,
            yaw = params.yaw, pitch = params.pitch, roll = params.roll,
            size_x = params.size_x, size_y = params.size_y, size_z = params.size_z,
        })
        if not reserved.ok then
            result.error = reserved.error
            return result
        end
        result.station_id = reserved.station_id
        result.plot_reserved = true
        station = to_64bit_id(reserved.station_id)
    end

    local ok_info, owned, actual_sector, storage = call_global(
        "GetComponentData", station, "isplayerowned", "sectorid", "buildstorage"
    )
    local sector = component_id(actual_sector)
    if not ok_info or owned ~= true or not sector or normalize_id(sector) == "0" then
        result.error = "could not read a player-owned station and its sector"
        return result
    end
    result.sector_id = normalize_id(sector)
    if sector_id and result.sector_id ~= normalize_id(sector_id) then
        result.error = "station does not belong to sector_id"
        return result
    end

    local ok_pay, pay_error = true
    if params.pay_plot ~= false then
        ok_pay, pay_error = pcall(pay_project_plot, station, sector, result)
    end
    local storage_id = component_id(storage)
    local ok_summary, summary = true
    if storage_id and normalize_id(storage_id) ~= "0" then
        ok_summary, summary = pcall(summarize_build_storage, storage_id)
        if ok_summary then result.build_storage = summary end
    else
        result.build_storage_available = false
    end
    result.ok = ok_pay and ok_summary
    if not ok_pay then
        result.error = tostring(pay_error)
    elseif not ok_summary then
        result.error = tostring(summary)
    elseif params.apply_plan or cap > 0 then
        local ok, err = pcall(function()
            assert(result.build_storage, "build storage not available")
            if params.apply_plan then
                start_planner(result, station, storage_id, params, cap)
            else
                fund_storage(result, storage_id, cap)
            end
        end)
        if not ok then result.ok, result.error = false, tostring(err) end
    end
    return result
end

function M.hire_builder(params)
    params = params or {}
    local builder_id = params.builder_ship_id
    local station_id = params.station_id
    if not builder_id or not station_id then
        return { ok = false, error = "builder_ship_id and station_id are required" }
    end
    local builder = to_64bit_id(builder_id)
    local ok_busy, busy = call_c("IsBuilderBusy", builder)
    if not ok_busy then return { ok = false, error = "IsBuilderBusy failed: " .. tostring(busy) } end
    if busy then return { ok = false, error = "builder is already busy" } end

    local ok_ship, ship = call_global("ConvertStringToLuaID", normalize_id(builder_id))
    local ok_station, station = call_global("ConvertStringToLuaID", normalize_id(station_id))
    if not (ok_ship and ship and ok_station and station) then
        return { ok = false, error = "could not convert builder or station to a LuaID" }
    end
    local ok_select, selectable = call_c("IsOrderSelectableFor", "DeployToStation", builder)
    if not ok_select or selectable then
        local ok_create, idx = call_c("CreateDeployToStationOrder", builder)
        idx = ok_create and as_number(idx)
        if idx and idx > 0 then
            -- DeployToStation's first order parameter is named station.
            local ok_set, set = call_global("SetOrderParam", ship, idx, 1, nil, station)
            if ok_set and set ~= false then
                local ok_enable, enabled = call_c("EnableOrder", builder, idx)
                if ok_enable and enabled == true then
                    return {
                        ok = true,
                        ship_id = normalize_id(builder_id),
                        station_id = normalize_id(station_id),
                        order_id = "DeployToStation",
                        order_idx = idx,
                    }
                end
            end
            local ok_remove, removed = call_c("RemoveOrder2", builder, idx, false, false, false)
            if not ok_remove or removed == false then
                return { ok = false, error = "could not configure or remove DeployToStation", order_idx = idx }
            end
        end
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
    local ok, list = call_global("GetContainedBuildStoragesByOwner", "player")
    if not ok or type(list) ~= "table" then
        return { ok = false, error = "could not read player build storages: " .. tostring(list) }
    end
    local sector = normalize_id(sector_id)
    local out = {}
    for _, bsid in pairs(list) do
        local ok_sector, storage_sector = call_global("GetComponentData", bsid, "sectorid")
        if ok_sector and normalize_id(component_id(storage_sector)) == sector then
            local ok_money, money = call_global("GetComponentData", bsid, "money")
            out[#out + 1] = {
                id = normalize_id(component_id(bsid)),
                money = ok_money and as_number(money) or nil,
            }
        end
    end
    return { ok = true, sector_id = sector, count = #out, storages = out }
end

local function estimate_hull_price(shipyard, macro)
    local ok_ware, ware = call_global("GetMacroData", macro, "ware")
    if ok_ware and type(ware) == "string" and ware ~= "" then
        local ok_price, price = call_c("GetBuildWarePrice", shipyard, ware)
        if ok_price and (as_number(price) or 0) > 0 then return price end
    end
    local ok, price = call_c("GetEstimatedBuildPrice", shipyard, macro)
    if ok and (as_number(price) or 0) > 0 then return price end
end

function M.shipyard_quote(params)
    params = params or {}
    if not params.shipyard_id then return { ok = false, error = "shipyard_id is required" } end
    local shipyard = to_64bit_id(params.shipyard_id)
    local ok_count, count = call_c("GetNumContainerBuilderMacros", shipyard)
    if not ok_count then return { ok = false, error = tostring(count) } end
    local hulls = {}
    if count > 0 then
        local buf = ffi.new("const char*[?]", count)
        local ok_list, got = call_c("GetContainerBuilderMacros", buf, count, shipyard)
        if not ok_list then return { ok = false, error = tostring(got) } end
        for i = 0, math.min(count, got) - 1 do
            local macro = cstr(buf[i])
            if macro and (not params.macro or macro == params.macro) then
                local ok_name, name = call_global("GetMacroData", macro, "name")
                local ok_class, class = call_c("GetMacroClass", macro)
                hulls[#hulls + 1] = {
                    macro = macro,
                    name = ok_name and name or nil,
                    class = ok_class and cstr(class) or nil,
                    estimated_price = as_number(estimate_hull_price(shipyard, macro)),
                }
            end
        end
    end
    return { ok = true, shipyard_id = normalize_id(params.shipyard_id), count = #hulls, hulls = hulls }
end

local loadout_fields = {
    { "weapons", "UILoadoutMacroData2", "macro" },
    { "turrets", "UILoadoutMacroData2", "macro" },
    { "shields", "UILoadoutMacroData2", "macro" },
    { "engines", "UILoadoutMacroData2", "macro" },
    { "turretgroups", "UILoadoutGroupData2", "macro" },
    { "shieldgroups", "UILoadoutGroupData2", "macro" },
    { "ammo", "UILoadoutAmmoData", "macro" },
    { "units", "UILoadoutAmmoData", "macro" },
    { "software", "UILoadoutSoftwareData", "ware" },
    { "crew", "UILoadoutCrewData", "roleid" },
}

local function alloc_loadout2(counts)
    local lo = ffi.new("UILoadout2")
    local keep = {}
    lo.thruster.macro = ""
    for _, spec in ipairs(loadout_fields) do
        local field, ctype = spec[1], spec[2]
        local nfield = "num" .. field
        local n = counts[nfield]
        lo[nfield] = n
        if n > 0 then
            local arr = ffi.new(ctype .. "[?]", n)
            lo[field] = arr
            keep[field] = arr
        end
    end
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
    if not (level >= 0 and level <= 1) then
        return { ok = false, error = "loadout_level must be between 0 and 1" }
    end

    local ok_c, counts = pcall(ffi.new, "UILoadoutCounts2")
    if not ok_c then return { ok = false, error = "UILoadoutCounts2 struct unavailable" } end

    local saved = type(loadout_id) == "string" and loadout_id ~= ""
    local count_fn, fill_fn, args
    if saved then
        local ok_can, can_b = call_c("CanBuildLoadout", syid, 0, macro, loadout_id)
        if not ok_can then return { ok = false, error = tostring(can_b) } end
        if not can_b then
            return { ok = false, error = "shipyard cannot build loadout '" .. loadout_id .. "' for " .. macro }
        end
        count_fn, fill_fn, args = "GetLoadoutCounts2", "GetLoadout2", { 0, macro, loadout_id }
    else
        local ok_can, can_g = call_c("CanGenerateValidLoadout", syid, macro)
        if not ok_can then return { ok = false, error = tostring(can_g) } end
        if not can_g then
            return { ok = false, error = "shipyard cannot build ship macro '" .. macro .. "'" }
        end
        count_fn, fill_fn, args = "GenerateShipLoadoutCounts2", "GenerateShipLoadout2", { syid, 0, macro, level }
    end
    local ok_counts, count_result = call_c(count_fn, counts, unpack(args))
    if not ok_counts or count_result == false then
        return { ok = false, error = count_fn .. " failed: " .. tostring(count_result) }
    end
    if counts.numengines == 0 then return { ok = false, error = count_fn .. " returned no engines" } end

    local ok_lo, lo, keep = pcall(alloc_loadout2, counts)
    if not ok_lo then
        return { ok = false, error = "failed to allocate UILoadout2: " .. tostring(lo) }
    end

    local ok_fill, fill_result = call_c(fill_fn, lo, unpack(args))
    if not ok_fill or fill_result == false then
        return { ok = false, error = fill_fn .. " failed: " .. tostring(fill_result) }
    end
    if lo.numengines == 0 then return { ok = false, error = fill_fn .. " returned no engines" } end
    for _, spec in ipairs(loadout_fields) do
        local field, key = spec[1], spec[3]
        local nfield = "num" .. field
        if lo[nfield] > counts[nfield] or (lo[nfield] > 0 and lo[field] == nil) then
            return { ok = false, error = fill_fn .. " returned invalid " .. field }
        end
        for i = 0, lo[nfield] - 1 do
            if lo[field][i][key] == nil then
                return { ok = false, error = fill_fn .. " left " .. field .. " unfilled" }
            end
        end
    end

    local price = estimate_hull_price(syid, macro)
    if not price then return { ok = false, error = "could not estimate hull price" } end
    local ok_owner, owned = call_global("GetComponentData", syid, "isplayerowned")
    if not ok_owner then return { ok = false, error = tostring(owned) } end

    local ok_crew, crew_tx = pcall(ffi.new, "CrewTransferInfo2")
    if not ok_crew then return { ok = false, error = tostring(crew_tx) } end
    local ok_add_info, add_info = pcall(ffi.new, "AddBuildTask6Container", { paintmodwareid = "" })
    if not ok_add_info then return { ok = false, error = tostring(add_info) } end
    local ok_add, task_id = call_c(
        "AddBuildTask6",
        syid, 0, macro, lo, owned and 0 or price, crew_tx, false, custom_name, add_info
    )
    -- keep reference alive across FFI call
    local _ = keep
    if not ok_add then
        return { ok = false, error = "AddBuildTask6 failed: " .. tostring(task_id) }
    end
    local tid = normalize_id(task_id)
    local paid_ok = true
    if tid and tid ~= "0" and not owned and (as_number(price) or 0) > 0 then
        local ok_pay, paid = call_global("TransferPlayerMoneyTo", tonumber(price), ConvertStringToLuaID(normalize_id(shipyard_id)))
        if ok_pay and paid ~= false then
            pcall(call_c, "SetBuildTaskTransferredMoney", task_id, price)
        else
            paid_ok = false
        end
    end
    return {
        ok = tid ~= nil and tid ~= "0",
        verified = tid ~= nil and tid ~= "0",
        build_task_id = tid,
        shipyard_id = normalize_id(shipyard_id),
        macro = macro,
        estimated_price = as_number(price),
        paid = paid_ok,
        loadout_id = loadout_id,
        loadout_level = level,
    }
end

local equip_pending, equip_seq = {}, 0
if RegisterEvent then
    RegisterEvent("x4corp.equip.result", function(_, payload)
        local id, status, price, paid = tostring(payload):match("^(%d+)|([^|]+)|([^|]+)|([^|]+)$")
        local info = equip_pending[id]
        if info then
            info.equip_status, info.price, info.transferred_amount = status, tonumber(price), tonumber(paid)
        end
    end)
end

local function check_equip(ship, shipyard, task, info, bind)
    info.verified, info.equip_status = false, "pending"
    if not AddUITriggeredEvent or not RegisterEvent then
        info.equip_status = "unconfirmed"
        if bind then error("MD bridge unavailable") end
        return
    end
    equip_seq = equip_seq + 1
    local id = tostring(equip_seq)
    equip_pending[id] = info
    -- Vanilla modinstalled events pass LuaID components, not JSON numbers.
    local sent, err = pcall(AddUITriggeredEvent, "x4corp.equip", "check", {
        ConvertStringToLuaID(normalize_id(shipyard)), ConvertStringToLuaID(normalize_id(ship)), id, bind and 1 or 0,
    })
    if not sent then equip_pending[id] = nil; error(err) end
    info.finish = function() equip_pending[id] = nil end
    info.poll = function(elapsed)
        if info.equip_status == "pending" then
            if elapsed < 6 then return end
            info.equip_status = "unconfirmed"
        end
        if info.equip_status == "bound" or info.equip_status == "linked" then
            local live = C.GetBuildTaskInfo(task)
            info.verified = live.id == task and live.component == ship and live.buildingcontainer == shipyard
        end
        if bind and not info.verified then error("could not verify Equip: " .. info.equip_status) end
        return true
    end
end

local function equip_deployables(ship, shipyard, requested, info)
    local owned_ship, pilot = GetComponentData(ship, "isplayerowned", "assignedpilot")
    if owned_ship == false or not pilot or normalize_id(pilot) == "0" then error("player ship with pilot required") end
    local loop = ffi.new("bool[1]")
    if call_c("GetOrderQueueFirstLoopIdx", ship, loop) and loop[0] == true then error("ship has an order loop") end
    local bind = info.action == "bind_equip"
    local Helper = rawget(_G, "Helper")
    if not Helper or not Helper.callLoadoutFunction or not ffi or not C then
        error("Helper.callLoadoutFunction or ffi.C unavailable", 0)
    end
    if not C.CanContainerSupplyShip(shipyard, ship) and not C.CanContainerEquipShip(shipyard, ship) then
        error("shipyard cannot supply or equip this ship", 0)
    end
    -- Pending upgrades are not yet reflected in onboard ammo. A second
    -- absolute loadout would overwrite the first and charge for it again.
    local existing
    for _, in_progress in ipairs({ true, false }) do
        local count = C.GetNumBuildTasks(shipyard, 0, in_progress, true)
        if count > 0 then
            local tasks = ffi.new("BuildTaskInfo[?]", count)
            local got = C.GetBuildTasks(tasks, count, shipyard, 0, in_progress, true)
            for i = 0, got - 1 do
                if tasks[i].component == ship then
                    info.build_task_id = normalize_id(tasks[i].id)
                    if not bind or existing or in_progress then
                        error("ship already has a build task; use bind_equip only for a unique queued task", 0)
                    end
                    existing = tasks[i].id
                end
            end
        end
    end

    if bind then
        if not existing then error("no queued task at this yard") end
        return check_equip(ship, shipyard, existing, info, true)
    end
    local offers = {}
    local count = C.GetNumAvailableEquipment(shipyard, "")
    if count > 0 then
        local equipment = ffi.new("EquipmentWareInfo[?]", count)
        count = C.GetAvailableEquipment(equipment, count, shipyard, "")
        for i = 0, count - 1 do
            local entry = equipment[i]
            local kind = cstr(entry.type)
            if get_state().deployable_types[kind] then
                offers[cstr(entry.macro)] = cstr(entry.ware)
            end
        end
    end

    local owned = GetComponentData(shipyard, "isplayerowned")
    if owned == nil then error("cannot determine shipyard ownership", 0) end
    local storage = get_state().deployable_storage(ship)
    info.capacity, info.used, info.free = storage.capacity, storage.used, storage.free
    local deployables = storage.items
    local price, quantity = 0, 0
    for _, entry in ipairs(requested) do
        local ware = offers[entry.macro]
        if not ware or ware == "" then
            error("shipyard does not offer deployable " .. entry.macro, 0)
        end
        quantity = quantity + entry.count
        entry.ware, entry.unit_price = ware, 0
        -- menu_ship_configuration.insertWare: normal consumables cost the
        -- station's build-ware price for each new unit; volatile wares are free.
        if not owned and not GetWareData(ware, "volatile") then
            local unit = tonumber(C.GetBuildWarePrice(shipyard, ware))
            if not unit or unit < 0 then error("invalid price for " .. ware, 0) end
            entry.unit_price = unit
            price = price + entry.count * unit
            if price > 9007199254740991 then error("price exceeds exact integer range", 0) end
        end
    end
    info.estimated_price, info.requested = price, quantity
    if quantity > storage.free then
        error("not enough deployable storage on ship", 0)
    end
    if info.budget and price > info.budget then error("deployables exceed budget", 0) end
    if price > 0 and GetPlayerMoney() < price then error("insufficient funds for deployables", 0) end
    for _, entry in ipairs(requested) do
        deployables[entry.macro] = (deployables[entry.macro] or 0) + entry.count
    end

    local transfer = rawget(_G, "TransferPlayerMoneyTo")
    local set_transferred
    if price > 0 then
        if type(transfer) ~= "function" then error("TransferPlayerMoneyTo unavailable", 0) end
        set_transferred = C.SetBuildTaskTransferredMoney
    end

    local additional = ffi.new("AddBuildTask6Container", { paintmodwareid = "" })
    local btid = Helper.callLoadoutFunction({ deployable = deployables }, nil, function(loadout, crewtransfer)
        return C.AddBuildTask6(shipyard, ship, "", loadout, price, crewtransfer, false, "", additional)
    end, nil, "UILoadout2")
    local tid = normalize_id(btid)
    if not btid or not tid or tid == "0" then error("AddBuildTask6 rejected the upgrade", 0) end
    info.build_task_id, info.payment = tid, "not_required"

    -- Complete both steps before returning to the game tick. A rejected task
    -- never debits the player, and the transferred amount prevents a second debit.
    if price > 0 then
        local ok_pay, paid = pcall(transfer, price, shipyard)
        if not ok_pay or paid == false then
            info.payment = "unconfirmed"
            error("upgrade queued but payment failed: " .. tostring(paid), 0)
        end
        local ok_record, record_error = pcall(set_transferred, btid, price)
        if not ok_record or record_error == false then
            info.payment = "paid_unrecorded"
            error("upgrade paid but transferred amount could not be recorded: " .. tostring(record_error), 0)
        end
        info.payment = "recorded"
    end
    check_equip(ship, shipyard, btid, info, false)
end

function M.ship_repair_resupply(params)
    params = params or {}
    local ship_id = params.ship_id
    local shipyard_id = params.shipyard_id
    local action = tostring(params.action or "repair"):lower()
    if not ship_id or not shipyard_id or normalize_id(ship_id) == "0" or normalize_id(shipyard_id) == "0" then
        return { ok = false, error = "ship_id and shipyard_id are required" }
    end
    if action == "bind_equip" then
        local info = { action = action, ship_id = ship_id, shipyard_id = shipyard_id,
                       payment = "not_required", verified = false }
        local ok, err = pcall(equip_deployables, to_64bit_id(ship_id), to_64bit_id(shipyard_id), nil, info)
        info.ok = ok
        if not ok then info.error = tostring(err) end
        return info
    end
    if action == "equip" then
        local budget = tonumber(params.budget)
        if params.budget ~= nil and (not budget or budget < 0 or budget > 9007199254740991 or budget % 1 ~= 0) then
            return { ok = false, error = "budget must be a non-negative integer" }
        end
        local deployables = params.deployables
        if type(deployables) ~= "table" then
            return { ok = false, error = "deployables map {macro: count} is required for action=equip" }
        end
        local ammo = {}
        for macro_name, cnt in pairs(deployables) do
            local n = tonumber(cnt)
            if type(macro_name) ~= "string" or not macro_name:match("^%S+$") or not n or n < 1 or n > 4294967295 or n % 1 ~= 0 then
                return { ok = false, error = "invalid deployable macro or count: " .. tostring(macro_name) }
            end
            ammo[#ammo + 1] = { macro = macro_name, count = n }
        end
        if #ammo == 0 then
            return { ok = false, error = "deployables must contain at least one positive count" }
        end
        local info = {
            action = action, budget = budget, payment = "not_started",
            ship_id = normalize_id(ship_id),
            shipyard_id = normalize_id(shipyard_id),
            deployables = ammo,
        }
        local ok, err = pcall(equip_deployables, to_64bit_id(ship_id), to_64bit_id(shipyard_id), ammo, info)
        info.ok, info.verified = ok, false
        if not ok then info.error = tostring(err) end
        return info
    end
    if action ~= "resupply" and action ~= "repair" then
        return { ok = false, error = "action must be repair, resupply, equip or bind_equip" }
    end
    local orders = rawget(_G, "X4CorpOrders")
    if not orders or not orders.give_order then
        return { ok = false, error = "X4CorpOrders unavailable" }
    end
    local resupply = action == "resupply"
    local result = orders.give_order({
        ship_id = ship_id,
        order_id = resupply and "Resupply" or "Repair",
        params = resupply and { param_station = shipyard_id } or { destination = shipyard_id, hullpercent = 100 },
        is_default = false,
        enable = true,
    })
    result.action, result.shipyard_id = action, normalize_id(shipyard_id)
    return result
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
    elseif method == "shipyard_quote" then
        return M.shipyard_quote(params)
    elseif method == "ship_repair_resupply" then
        return M.ship_repair_resupply(params)
    elseif method == "station_module_control" then
        return M.station_module_control(params)
    elseif method == "station_build_settings" then
        return M.station_build_settings(params)
    elseif method == "create_build_plot" then
        return M.create_build_plot(params)
    elseif method == "station_project" then
        return M.station_project(params)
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
