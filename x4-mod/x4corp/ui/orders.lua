-- Stage 2: Fleet and order management for X4: Foundations 9.00+.
--
-- Every write operation performs:
--   1. Pre-check (IsOrderSelectableFor / CanBeSubordinateOf when applicable)
--   2. Safe pcall-wrapped engine mutation
--   3. Read-after-write verification (X4 silently drops invalid orders/params)
--
-- Works with both vanilla and modded orders via GetOrderParams introspection.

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
    if not State then
        State = rawget(_G, "X4CorpState")
    end
    return State
end

local function cstr(v)
    if v == nil then return nil end
    local tv = type(v)
    if tv == "string" then return v end
    if tv == "cdata" and ffi then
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

local function to_64bit_id(id)
    local st = get_state()
    if st and st.to_lua_id then
        return st.to_lua_id(id)
    end
    return id
end

local function normalize_id(id)
    local st = get_state()
    if st and st.normalize_id then
        return st.normalize_id(id)
    end
    return id ~= nil and tostring(id) or nil
end

-- SetOrderParam for component/object/sector parameters expects LuaID (userdata
-- or 64-bit string converted via ConvertStringToLuaID).
local function to_param_lua_id(id)
    if id == nil then return nil end
    local norm = normalize_id(id)
    if not norm then return nil end
    local conv = rawget(_G, "ConvertStringToLuaID")
    if type(conv) == "function" then
        local ok, r = pcall(conv, norm)
        if ok and r ~= nil then return r end
    end
    return to_64bit_id(norm)
end

local OBJECT_PARAM_TYPES = {
    object = true,
    component = true,
    sector = true,
    cluster = true,
    station = true,
    ship = true,
    zone = true,
    space = true,
    destructible = true,
    container = true,
}

local NUMBER_PARAM_TYPES = {
    number = true,
    length = true,
    time = true,
    money = true,
    integer = true,
    unsigned = true,
    int = true,
}

local function convert_param_value(raw, ptype)
    local t = type(ptype) == "string" and ptype:lower() or ""
    if OBJECT_PARAM_TYPES[t] then
        return to_param_lua_id(raw)
    elseif t == "position" then
        if type(raw) == "table" then
            if raw.sector ~= nil then
                return {
                    to_param_lua_id(raw.sector),
                    { tonumber(raw.x) or 0, tonumber(raw.y) or 0, tonumber(raw.z) or 0 },
                }
            elseif raw[1] ~= nil and type(raw[2]) == "table" then
                return {
                    to_param_lua_id(raw[1]),
                    {
                        tonumber(raw[2][1] or raw[2].x) or 0,
                        tonumber(raw[2][2] or raw[2].y) or 0,
                        tonumber(raw[2][3] or raw[2].z) or 0,
                    },
                }
            end
        end
        return raw
    elseif t == "bool" or t == "boolean" then
        if type(raw) == "boolean" then return raw end
        if type(raw) == "number" then return raw ~= 0 end
        if type(raw) == "string" then
            local s = raw:lower()
            return s == "true" or s == "1" or s == "yes"
        end
        return raw and true or false
    elseif NUMBER_PARAM_TYPES[t] then
        local n = tonumber(raw)
        if n ~= nil then return n end
        return raw
    end
    return raw
end

local function serialize_param_value(v)
    if v == nil then return nil end
    local tv = type(v)
    if tv == "string" or tv == "number" or tv == "boolean" then
        return v
    elseif tv == "userdata" then
        local conv = rawget(_G, "ConvertIDTo64Bit")
        if type(conv) == "function" then
            local ok, u64 = pcall(conv, v)
            if ok and u64 ~= nil then
                return normalize_id(u64)
            end
        end
        return normalize_id(tostring(v))
    elseif tv == "cdata" then
        return cstr(v)
    elseif tv == "table" then
        local out = {}
        local n = #v
        if n > 0 then
            for i = 1, math.min(n, 50) do
                out[i] = serialize_param_value(v[i])
            end
        else
            local count = 0
            for k, val in pairs(v) do
                count = count + 1
                if count > 50 then break end
                if type(k) == "string" or type(k) == "number" then
                    out[tostring(k)] = serialize_param_value(val)
                end
            end
        end
        return out
    end
    return tostring(v)
end

local function read_order_params(luaid, idx)
    local ok, raw = call_global("GetOrderParams", luaid, idx)
    if not ok or type(raw) ~= "table" then
        return {}
    end
    local out = {}
    for i, item in ipairs(raw) do
        if type(item) == "table" then
            out[#out + 1] = {
                index = i,
                name = item.name,
                type = item.type,
                value = serialize_param_value(item.value),
                input = item.input == true,
                canedit = item.canedit == true,
            }
        end
    end
    return out
end

function M.get_orders(params)
    params = params or {}
    local ship_id = params.ship_id or params.id
    if not ship_id then
        return { ok = false, error = "ship_id is required" }
    end
    local luaid = to_64bit_id(ship_id)
    local norm_id = normalize_id(ship_id)

    -- Default order
    local default_order = nil
    if ffi and C then
        local ok_alloc, buf = pcall(ffi.new, "Order[1]")
        if ok_alloc then
            local ok_def, has_def = call_c("GetDefaultOrder", buf, luaid)
            if ok_def and has_def then
                local def_id = cstr(buf[0].orderdef)
                default_order = {
                    id = def_id,
                    params = read_order_params(luaid, "default"),
                }
            end
        end
    end

    -- Queued orders
    local orders = {}
    local ok_n, n = call_c("GetNumOrders", luaid)
    n = (ok_n and as_number(n)) or 0
    if n > 0 and ffi and C then
        local ok_alloc, buf = pcall(ffi.new, "Order3[?]", n)
        if ok_alloc then
            local ok_get, got = call_c("GetOrders3", buf, n, luaid)
            got = (ok_get and as_number(got)) or 0
            for i = 0, got - 1 do
                local o = buf[i]
                local qidx = as_number(o.queueidx) or (i + 1)
                orders[#orders + 1] = {
                    index = i + 1,
                    queueidx = qidx,
                    orderdef = cstr(o.orderdef),
                    state = cstr(o.state),
                    statename = cstr(o.statename),
                    enabled = o.enabled == true,
                    isinfinite = o.isinfinite == true,
                    istemporder = o.istemporder == true,
                    isoverride = o.isoverride == true,
                    params = read_order_params(luaid, i + 1),
                }
            end
        end
    end

    local loop, loop_start
    if ffi then
        local allocated, flag = pcall(ffi.new, "bool[1]", 0)
        if allocated then
            local ok, first = call_c("GetOrderQueueFirstLoopIdx", luaid, flag)
            if ok then
                loop = flag[0]
                if loop then loop_start = as_number(first) end
            end
        end
    end
    local st = get_state()
    local ok_storage, storage = pcall(st.deployable_storage, luaid)
    if ok_storage then
        storage.reserved = {}
        for _, order in ipairs(orders) do
            if order.orderdef == "DeployObjectAtPosition" then
                local macros = order.params[2] and order.params[2].value
                local amounts = order.params[3] and order.params[3].value
                for i, macro in ipairs(type(macros) == "table" and macros or {}) do
                    local n = type(amounts) == "table" and as_number(amounts[i]) or 1
                    storage.reserved[macro] = (storage.reserved[macro] or 0) + n
                end
            end
        end
    end
    local parent, station = call_global("GetCommander", luaid)
    local station_ops
    if parent and station and normalize_id(station) ~= "0" then
        local commander = to_64bit_id(normalize_id(station))
        local checked, is_station = call_c("IsComponentClass", commander, "station")
        if checked and is_station then station_ops = st.station_operations(commander) end
    end
    return {
        ok = true,
        ship_id = norm_id,
        loop = loop, loop_start = loop_start,
        deployables = ok_storage and storage or nil,
        storage_error = not ok_storage and tostring(storage) or nil,
        operations = st.ship_operations(luaid, station_ops),
        default_order = default_order,
        orders = orders,
        count = #orders,
    }
end

local function apply_order_params(luaid, target_idx, param_map)
    if type(param_map) ~= "table" then
        return {}, {}
    end
    local ok_p, defs = call_global("GetOrderParams", luaid, target_idx)
    if not ok_p or type(defs) ~= "table" then
        return {}, { "GetOrderParams unavailable for target order" }
    end

    local by_name = {}
    for i, item in ipairs(defs) do
        if type(item) == "table" and type(item.name) == "string" then
            by_name[item.name:lower()] = i
        end
    end

    local pending = {}
    local applied = {}
    local errors = {}
    for k, raw_val in pairs(param_map) do
        local index = type(k) == "string" and (by_name[k:lower()] or tonumber(k)) or k
        if type(defs[index]) ~= "table" then
            errors[#errors + 1] = "unknown order parameter: " .. tostring(k)
        else
            pending[index] = { key = k, value = raw_val }
        end
    end

    -- Apply dependencies in definition order, e.g. MiningRoutine_Basic's ware
    -- determines which sectors are valid for range.
    local ship = to_param_lua_id(luaid)
    for index, def in ipairs(defs) do
        local param = pending[index]
        if param then
            local converted = convert_param_value(param.value, def.type)
            local ok_set, err_set = true, nil
            if def.name == "warebasket" and def.type == "list" and type(converted) == "table" then
                -- menu_map.buttonSetOrderParam: nil list index appends ONE ware.
                for i = #(def.value or {}), 1, -1 do
                    ok_set, err_set = call_global("RemoveOrderListParam", ship, target_idx, index, i)
                    if not ok_set or err_set == false then break end
                end
                for _, ware in ipairs(converted) do
                    if not ok_set or err_set == false then break end
                    ok_set, err_set = call_global("SetOrderParam", ship, target_idx, index, nil, ware)
                end
            else
                ok_set, err_set = call_global("SetOrderParam", ship, target_idx, index, nil, converted)
            end
            if ok_set and err_set ~= false then
                applied[#applied + 1] = def.name or tostring(index)
            else
                errors[#errors + 1] = "SetOrderParam(" .. tostring(param.key) .. ") failed: " .. tostring(err_set)
            end
        end
    end

    return applied, errors
end

local function valid_id(id)
    if type(id) ~= "string" and type(id) ~= "number" then return false end
    local s = normalize_id(id)
    return s:match("^[1-9]%d*$") and (#s < 20 or (#s == 20 and s <= "18446744073709551615"))
end

local function move_through_gate(gate_id)
    if not valid_id(gate_id) then return nil, "invalid gate ID" end
    local component = to_64bit_id(gate_id)
    local ok_gate, is_gate = call_c("IsComponentClass", component, "gate")
    local ok_highway, is_highway_entry = call_c("IsComponentClass", component, "highwayentrygate")
    if not (ok_gate and is_gate) and not (ok_highway and is_highway_entry) then
        return nil, "not a gate or highway entry: " .. tostring(gate_id)
    end
    local gate = to_param_lua_id(gate_id)
    local active_ok, active = call_global("GetComponentData", gate, "isactive")
    if ok_gate and is_gate and active_ok and active == false then return nil, "gate is inactive" end
    local ok_exit, exit = call_global("GetComponentData", gate, "destination")
    if not ok_exit or not exit or normalize_id(exit) == "0" then
        return nil, "gate has no connected exit: " .. tostring(gate_id)
    end
    local ok_sector, sector = call_global("GetContextByClass", exit, "sector")
    if not ok_sector or not sector or normalize_id(sector) == "0" then
        return nil, "could not resolve the gate's destination sector"
    end
    local ok_id, exit_id = call_global("ConvertIDTo64Bit", exit)
    if not ok_id or not exit_id or exit_id == 0 then
        return nil, "could not resolve the gate's exit ID"
    end
    local ok_pos, pos = call_c("GetObjectPositionInSector", exit_id)
    if not ok_pos or not pos then return nil, "missing gate exit position" end

    -- menu_map's gate order uses the internal gate parameter. X4 9.00 can
    -- reject that order without the required destination. Keep gate alongside
    -- the exit position: order.move.wait uses it to allow unknown routes.
    return {
        gate = gate,
        destination = { to_param_lua_id(sector), { pos.x, pos.y, pos.z } },
        playerprecise = true,
    }
end

local deploy = "DeployObjectAtPosition"
local navigation = {
    MoveWait = { "destination", "timeout", "withdraw", "precise", "playerprecise", "waitforatgate",
        "recallsubordinates", "noattackresponse", "lookat", "fidget", "noboost", "gate", "safehalt", "debugchance" },
    Explore = { "targetspace", "destination", "radius", "timeout", "deploysatellites", "debugchance" },
    [deploy] = { "destination", "objectstodeploy", "amountstodeploy", "debugchance" },
}

local function number(value, low, high, name)
    local n = tonumber(value)
    if not n or not (n >= low and n <= high) then
        error(name .. " must be a finite number in " .. low .. ".." .. high, 0)
    end
    return n
end

local function is_class(id, class)
    if not valid_id(id) then return false end
    local ok, matches = call_c("IsComponentClass", to_64bit_id(id), class)
    return ok and matches
end

local function position(raw)
    if type(raw) ~= "table" then error("expected destination={sector,x,y,z}", 0) end
    local sector = raw.sector or raw.sector_id or raw[1]
    local xyz = raw
    if raw[1] ~= nil then xyz = raw[2] end
    if not sector or type(xyz) ~= "table" or not is_class(sector, "sector") then
        error("destination requires a valid sector ID and coordinates", 0)
    end
    for key in pairs(xyz) do
        if key ~= "x" and key ~= "y" and key ~= "z" and key ~= "sector" and key ~= "sector_id"
                and key ~= 1 and key ~= 2 and key ~= 3 then
            error("unexpected destination field: " .. tostring(key), 0)
        end
    end
    local result = { sector = sector }
    for i, axis in ipairs({ "x", "y", "z" }) do
        local value = xyz[axis]
        if value == nil then value = xyz[i] end
        result[axis] = value == nil and 0 or number(value, -3.4e38, 3.4e38, axis)
    end
    return result
end

local function prepare_navigation(ship, id, raw, enabled, default)
    local p = {}
    for k, v in pairs(raw) do
        local key = navigation[id][tonumber(k)] or tostring(k):lower()
        if p[key] ~= nil then error("duplicate parameter: " .. key, 0) end
        p[key] = v
    end
    if p.timeout ~= nil then p.timeout = number(p.timeout, 0, id == "Explore" and 86400 or 36000, "timeout") end
    if p.radius ~= nil then p.radius = number(p.radius, 0, 350000, "radius") end
    if p.destination ~= nil then
        local raw_position = p.destination
        p.destination = position(raw_position)
        if id == "Explore" and not p.targetspace and enabled and not default
                and (raw_position[2] or raw_position.x or raw_position.y or raw_position.z) then
            p.targetspace = p.destination.sector
        end
    end
    if enabled and not default then
        local ok, pilot = call_global("GetComponentData", ship, "assignedpilot")
        if ok and (not pilot or normalize_id(pilot) == "0") then error("ship has no assigned pilot", 0) end
    end
    local native = id == deploy or (id == "Explore" and p.targetspace ~= nil) or (id == "MoveWait" and p.gate ~= nil)
    if not native then
        if enabled and not p.destination and not (id == "MoveWait" and p.withdraw == true) then
            error(id .. " requires destination, gate (MoveWait) or targetspace (Explore)", 0)
        end
        return p, false
    end
    if default or not enabled then error("this order requires enable=true and is_default=false", 0) end
    local allowed = {}
    for _, key in ipairs(navigation[id]) do allowed[key] = true end
    for key in pairs(p) do
        if not allowed[key] then error("unknown order parameter: " .. key, 0) end
    end
    if p.destination then p.destination = convert_param_value(p.destination, "position") end
    if id == "MoveWait" then
        if p.destination then error("use either gate or destination", 0) end
        local gate, err = move_through_gate(p.gate)
        if not gate then error(err, 0) end
        p.gate, p.destination, p.playerprecise = gate.gate, gate.destination, p.playerprecise ~= false
    elseif id == "Explore" then
        if is_class(p.targetspace, "sector") then
            if p.destination and normalize_id(serialize_param_value(p.destination[1])) ~= normalize_id(p.targetspace) then
                error("destination sector differs from targetspace", 0)
            end
            p.destination = p.destination or { to_param_lua_id(p.targetspace), {0, 0, 0} }
        else
            local gate, err = move_through_gate(p.targetspace)
            if not gate then error(err, 0) end
            if p.destination and normalize_id(serialize_param_value(p.destination[1]))
                    ~= normalize_id(serialize_param_value(gate.destination[1])) then
                error("destination differs from gate exit sector", 0)
            end
            p.destination = nil
        end
        p.targetspace = to_param_lua_id(p.targetspace)
    else
        local macros, amounts = p.objectstodeploy, p.amountstodeploy
        if not p.destination or type(macros) ~= "table" or #macros == 0 or #macros > 50 then
            error("deploy requires destination and 1..50 objectstodeploy", 0)
        end
        if amounts ~= nil and (type(amounts) ~= "table" or (#amounts > 0 and #amounts ~= #macros)) then
            error("amountstodeploy must match objectstodeploy", 0)
        end
        local snapshot = M.get_orders({ ship_id = ship })
        local storage = snapshot.deployables
        if not storage then error(snapshot.storage_error, 0) end
        p.objectstodeploy, p.amountstodeploy = {}, {}
        for i, item in ipairs(macros) do
            local macro = storage.wares[item] or item
            local n = 1
            if amounts and #amounts > 0 then n = number(amounts[i], 1, 4294967295, "amount") end
            if n % 1 ~= 0 then error("amount must be an integer", 0) end
            local free = (storage.items[macro] or 0) - (storage.reserved[macro] or 0)
            if n > free then error("insufficient " .. tostring(macro) .. " available: " .. free, 0) end
            storage.reserved[macro] = (storage.reserved[macro] or 0) + n
            p.objectstodeploy[i], p.amountstodeploy[i] = macro, n
        end
    end
    return p, true
end

function M.give_order(params)
    params = params or {}
    local ship_id = params.ship_id or params.id
    local order_id = params.order_id
    if not valid_id(ship_id) or type(order_id) ~= "string" or order_id == "" then
        return { ok = false, error = "ship_id and order_id are required" }
    end
    if params.params ~= nil and type(params.params) ~= "table" then
        return { ok = false, error = "params must be a map" }
    end

    local luaid = to_64bit_id(ship_id)
    local is_default = params.is_default == true
    local should_enable = params.enable ~= false
    if params.auto_deploy then
        local owned, pilot = GetComponentData(luaid, "isplayerowned", "assignedpilot")
        local parent = GetCommander(luaid)
        local ops = get_state().ship_operations(luaid)
        if not owned or not pilot or normalize_id(pilot) == "0"
            or normalize_id(C.GetPlayerOccupiedShipID()) == ship_id or (parent and normalize_id(parent) ~= "0")
            or (params.only_idle and (ops.queued ~= 0 or
                (ops.default ~= "Wait" and ops.default ~= "HoldPosition" and not ops.default_failure))) then
            return { ok = false, verified = false, error = "ship no longer eligible" }
        end
    end

    -- 1. Pre-check: IsOrderSelectableFor
    local ok_sel, selectable = call_c("IsOrderSelectableFor", order_id, luaid)
    if ok_sel and not selectable and (order_id == "MoveTo" or order_id == "DeployObjectAtPos") then
        order_id = order_id == "MoveTo" and "MoveWait" or deploy
        ok_sel, selectable = call_c("IsOrderSelectableFor", order_id, luaid)
    end
    if ok_sel and not selectable then
        return {
            ok = false,
            verified = false,
            error = "order '" .. tostring(order_id) .. "' is not selectable for ship " .. tostring(ship_id),
            ship_id = normalize_id(ship_id),
            order_id = order_id,
        }
    end

    -- Internal / player-readonly parameters must be supplied at creation,
    -- as in menu_interactmenu.orderDeployAtPosition and orderExplore.
    local args, native = params.params, false
    if navigation[order_id] then
        local ok
        ok, args, native = pcall(prepare_navigation, luaid, order_id, args or {}, should_enable, is_default)
        if not ok then return { ok = false, verified = false, error = tostring(args) } end
    end
    if native then
        local counted, before = call_c("GetNumOrders", luaid)
        local ok, result = call_global("CreateOrder", luaid, order_id, args, false, false, false, nil, nil, nil, true)
        local index = ok and as_number(result)
        local snap = M.get_orders({ ship_id = ship_id })
        -- Some global wrappers return no index. Accept only a new appended
        -- entry, never an identical order already in the queue.
        if ok and result ~= false and not index and counted and before and snap.count == before + 1 then
            index = snap.count
        end
        if not index or index <= 0 then
            return { ok = false, verified = false, error = "CreateOrder rejected " .. order_id .. ": " .. tostring(result) }
        end
        local verified = false
        for _, order in ipairs(snap.orders) do
            if order.orderdef == order_id and (order.index == index or order.queueidx == index) then
                local values = {}
                for _, param in ipairs(order.params) do
                    if param.name then values[param.name] = param.value end
                end
                verified = order.enabled
                if order_id == deploy then
                    for i, macro in ipairs(args.objectstodeploy) do
                        verified = verified and (values.objectstodeploy or {})[i] == macro
                            and (values.amountstodeploy or {})[i] == args.amountstodeploy[i]
                    end
                else
                    local key = args.gate and "gate" or "targetspace"
                    verified = verified and normalize_id(values[key]) == normalize_id(serialize_param_value(args[key]))
                end
                if verified then break end
            end
        end
        return {
            ok = verified,
            verified = verified,
            ship_id = normalize_id(ship_id),
            order_id = order_id,
            order_idx = index,
            gate = args.gate and normalize_id(serialize_param_value(args.gate)) or nil,
            error = not verified and (order_id .. " created but not confirmed; check queue before retrying") or nil,
            snapshot = snap,
        }
    end

    -- 2. CreateOrder (prefer C.CreateOrder with uint64 UniverseID, fallback to global)
    local ok_cr, order_idx = call_c("CreateOrder", luaid, order_id, is_default)
    if not ok_cr then
        ok_cr, order_idx = call_global("CreateOrder", luaid, order_id, is_default)
    end
    local create_error = not ok_cr and tostring(order_idx) or nil
    order_idx = ok_cr and as_number(order_idx) or nil
    if not ok_cr or not order_idx or (not is_default and order_idx == 0) then
        return {
            ok = false,
            verified = false,
            error = "CreateOrder failed: " .. tostring(create_error or order_idx),
            ship_id = normalize_id(ship_id),
            order_id = order_id,
        }
    end

    local target_idx = is_default and "planneddefault" or order_idx
    if is_default then
        -- CreateOrder returns zero for planned defaults; inspect the draft.
        local draft = ffi.new("Order[1]")
        local ok_draft, found = call_c("GetPlannedDefaultOrder", draft, luaid)
        if not ok_draft or not found or cstr(draft[0].orderdef) ~= order_id then
            return { ok = false, verified = false, error = "could not create planned default order: " .. order_id }
        end
    end

    -- 3. SetOrderParam for any supplied parameters
    local applied, param_errors = apply_order_params(luaid, target_idx, args)

    -- 4. Enable order (only if there were no parameter errors)
    local enable_ok = true
    local enable_err = nil
    if #param_errors > 0 then
        enable_ok = false
        enable_err = "aborted enable due to parameter errors: " .. table.concat(param_errors, "; ")
        if is_default then
            call_c("RemovePlannedDefaultOrder", luaid)
        else
            call_c("RemoveOrder2", luaid, order_idx, false, false, false)
        end
    elseif is_default then
        local ok_en, res_en = call_c("EnablePlannedDefaultOrder", luaid, true)
        if ok_en and res_en then
            ok_en, res_en = call_c("ResetOrderLoop", luaid)
            if ok_en then
                ok_en, res_en = call_c("EnablePlannedDefaultOrder", luaid, false)
            end
        end
        enable_ok = ok_en and res_en == true
        if not enable_ok then
            call_c("RemovePlannedDefaultOrder", luaid)
            enable_err = ok_en and "EnablePlannedDefaultOrder rejected the planned behavior" or tostring(res_en)
        end
    elseif should_enable then
        local ok_en, res_en = call_c("EnableOrder", luaid, order_idx)
        enable_ok = ok_en and (res_en ~= false)
        if not ok_en then enable_err = tostring(res_en) end
        if ok_en and res_en == false then
            call_c("RemoveOrder2", luaid, order_idx, false, false, false)
        end
    end

    -- 5. Read-after-write verification (strict match on order_idx / queueidx)
    local snapshot = M.get_orders({ ship_id = ship_id })
    local verified = false
    if snapshot.ok and enable_ok and #param_errors == 0 then
        if is_default then
            verified = snapshot.default_order ~= nil and snapshot.default_order.id == order_id
        else
            for _, o in ipairs(snapshot.orders or {}) do
                if o.orderdef == order_id and (o.index == order_idx or o.queueidx == order_idx) then
                    verified = not should_enable or o.enabled
                    break
                end
            end
        end
    end

    if not enable_ok and not enable_err then
        enable_err = "EnableOrder returned false (missing or invalid required order parameters)"
    end

    return {
        ok = verified and enable_ok and #param_errors == 0,
        verified = verified,
        enabled = enable_ok and (is_default or should_enable),
        ship_id = normalize_id(ship_id),
        order_id = order_id,
        order_idx = order_idx,
        is_default = is_default,
        applied_params = applied,
        param_errors = param_errors,
        error = enable_err or (not verified and "order not confirmed; check queue before retrying" or nil),
        snapshot = snapshot,
    }
end

function M.manage_orders(params)
    params = params or {}
    local ship_id = params.ship_id or params.id
    local action = type(params.action) == "string" and params.action:lower() or ""
    if not ship_id or action == "" then
        return { ok = false, error = "ship_id and action are required" }
    end

    local luaid = to_64bit_id(ship_id)
    local before = M.get_orders({ ship_id = ship_id })
    local order_idx = tonumber(params.order_idx)
    if order_idx and (order_idx % 1 ~= 0 or order_idx < (action == "set_loop" and 0 or 1)) then
        return { ok = false, error = "invalid order_idx" }
    end

    local ok_op, res_op
    if action == "remove" then
        if not order_idx then
            return { ok = false, error = "order_idx is required for action=remove" }
        end
        ok_op, res_op = call_c("RemoveOrder2", luaid, order_idx, false, false, false)
        if not ok_op then
            ok_op, res_op = call_c("RemoveOrder", luaid, order_idx, false, false)
        end
    elseif action == "remove_all" then
        ok_op, res_op = call_c("RemoveAllOrders", luaid)
    elseif action == "set_loop" then
        -- The third argument is checkonly, not the desired loop state.
        if params.loop == false then
            ok_op, res_op = call_c("ResetOrderLoop", luaid)
        else
            ok_op, res_op = call_c("SetOrderLoop", luaid, order_idx or 0, false)
        end
    elseif action == "enable" then
        if not order_idx then
            return { ok = false, error = "order_idx is required for action=enable" }
        end
        ok_op, res_op = call_c("EnableOrder", luaid, order_idx)
    else
        return { ok = false, error = "unsupported action: " .. tostring(action) }
    end

    local after = M.get_orders({ ship_id = ship_id })
    local verified = ok_op and res_op ~= false
    if action == "remove_all" then
        verified = verified and after.count == 0
    elseif action == "remove" and before.ok and after.ok then
        verified = verified and after.count < before.count
    elseif action == "set_loop" then
        verified = verified and after.loop == (params.loop ~= false)
    elseif action == "enable" then
        local entry = after.orders[order_idx]
        verified = verified and entry ~= nil and entry.enabled
    end

    return {
        ok = ok_op and verified,
        verified = verified,
        action = action,
        ship_id = normalize_id(ship_id),
        before_count = before.count,
        after_count = after.count,
        error = not ok_op and tostring(res_op) or (not verified and action .. " rejected or not confirmed" or nil),
        snapshot = after,
    }
end

function M.fleet_assign(params)
    params = params or {}
    local ship_id = params.ship_id or params.id
    if not ship_id then
        return { ok = false, error = "ship_id is required" }
    end
    local luaid = to_64bit_id(ship_id)
    local norm_id = normalize_id(ship_id)
    local actions_taken = {}
    local errors = {}

    if params.remove_commander == true then
        local ok_rm, res_rm = call_c("RemoveCommander2", luaid)
        if ok_rm then
            actions_taken[#actions_taken + 1] = "remove_commander"
        else
            errors[#errors + 1] = "RemoveCommander2 failed: " .. tostring(res_rm)
        end
    elseif params.commander_id then
        local cmd_luaid = to_64bit_id(params.commander_id)
        local ok_can, can_sub = call_global("CanBeSubordinateOf", luaid, cmd_luaid)
        if ok_can and can_sub == false then
            return {
                ok = false,
                verified = false,
                error = "ship " .. norm_id .. " cannot be subordinate of " .. tostring(params.commander_id),
            }
        end
        local order_params = { commander = params.commander_id }
        if params.assignment then
            order_params.assignment = params.assignment
        end
        if params.group then
            order_params.subordinategroup = tonumber(params.group)
        end
        local res = M.give_order({
            ship_id = ship_id,
            order_id = "AssignCommander",
            params = order_params,
            is_default = false,
            enable = true,
        })
        if res.ok then
            actions_taken[#actions_taken + 1] = "assign_commander"
        else
            errors[#errors + 1] = res.error or "AssignCommander failed"
        end
    end

    -- Subordinate group assignment / docking (on ship_id as commander)
    local group = tonumber(params.group)
    if group and params.assignment and not params.commander_id then
        local ok_sa, res_sa = call_c("SetSubordinateGroupAssignment", luaid, group, tostring(params.assignment))
        if ok_sa then
            actions_taken[#actions_taken + 1] = "set_group_assignment"
        else
            errors[#errors + 1] = "SetSubordinateGroupAssignment failed: " .. tostring(res_sa)
        end
    end
    if group and params.dock_at_commander ~= nil then
        local ok_dk, res_dk = call_c("SetSubordinateGroupDockAtCommander", luaid, group, params.dock_at_commander == true)
        if ok_dk then
            actions_taken[#actions_taken + 1] = "set_group_dock"
        else
            errors[#errors + 1] = "SetSubordinateGroupDockAtCommander failed: " .. tostring(res_dk)
        end
    end

    -- Read-after-write verification
    local ok_cmd, current_cmd = call_global("GetCommander", luaid)
    local norm_cmd = (ok_cmd and current_cmd ~= nil) and normalize_id(serialize_param_value(current_cmd)) or nil
    local group_assignment = nil
    if group then
        local ok_ga, ga = call_c("GetSubordinateGroupAssignment", luaid, group)
        if ok_ga and ga ~= nil then
            group_assignment = cstr(ga)
        end
    end

    local verified = #errors == 0 and #actions_taken > 0
    if params.remove_commander == true then
        verified = verified and (norm_cmd == nil or norm_cmd == "0")
    elseif group and params.assignment and not params.commander_id then
        verified = verified and (group_assignment == tostring(params.assignment))
    end

    return {
        ok = #errors == 0 and verified,
        verified = verified,
        ship_id = norm_id,
        commander = norm_cmd,
        group = group,
        group_assignment = group_assignment,
        actions = actions_taken,
        errors = errors,
    }
end

function M.fleet_rename(params)
    params = params or {}
    local object_id = params.object_id or params.ship_id or params.id
    local new_name = params.name
    if not object_id or type(new_name) ~= "string" or new_name == "" then
        return { ok = false, error = "object_id and non-empty name are required" }
    end
    local luaid = to_64bit_id(object_id)
    local ok_set, err_set = call_global("SetComponentName", luaid, new_name)
    if not ok_set then
        return { ok = false, verified = false, error = "SetComponentName failed: " .. tostring(err_set) }
    end

    local ok_get, actual = call_global("GetComponentData", luaid, "name")
    local verified = ok_get and actual == new_name
    return {
        ok = verified,
        verified = verified,
        object_id = normalize_id(object_id),
        name = actual,
        requested_name = new_name,
    }
end

function M.trigger_autosave()
    local ok_sv, res_sv = call_c("TriggerAutosave", false)
    if not ok_sv then
        return { ok = false, error = "TriggerAutosave failed: " .. tostring(res_sv) }
    end
    return { ok = true, triggered = true }
end

function M.handle(method, params)
    if method == "get_orders" then
        return M.get_orders(params)
    elseif method == "give_order" then
        return M.give_order(params)
    elseif method == "manage_orders" then
        return M.manage_orders(params)
    elseif method == "fleet_assign" then
        return M.fleet_assign(params)
    elseif method == "fleet_rename" then
        return M.fleet_rename(params)
    elseif method == "trigger_autosave" then
        return M.trigger_autosave()
    end
    return nil
end

_G.X4CorpOrders = M
return M
