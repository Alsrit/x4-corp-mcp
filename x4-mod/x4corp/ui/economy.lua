-- Stage 4: Station economy, budgets, ware policies, market scan and rules
-- for X4: Foundations 9.00+.
--
-- All mutations perform read-after-write verification and wrap engine calls in pcall.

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
    if st and st.to_lua_id then return st.to_lua_id(id) end
    return id
end

local function normalize_id(id)
    local st = get_state()
    if st and st.normalize_id then return st.normalize_id(id) end
    return id ~= nil and tostring(id):gsub("ULL$", ""):gsub("LL$", "") or nil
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

local function id_from_lua(id)
    if id == nil then return nil end
    local ok, converted = call_global("ConvertIDTo64Bit", id)
    return normalize_id(ok and converted or id)
end

local function read_stock_limit(station, ware)
    local count = C.GetNumContainerStockLimitOverrides(station)
    if count == 0 then return nil end
    local buf = ffi.new("UIWareInfo[?]", count)
    local got = C.GetContainerStockLimitOverrides(buf, count, station)
    for i = 0, math.min(count, got) - 1 do
        if ffi.string(buf[i].ware) == ware then return as_number(buf[i].amount) end
    end
end

local function read_ware_policy(stid, ware)
    local info = { ware = ware }
    local ok_wd, wname, wmin, wavg, wmax = call_global("GetWareData", ware, "name", "minprice", "avgprice", "maxprice")
    if ok_wd then
        info.name = wname
        info.minprice = wmin
        info.avgprice = wavg
        info.maxprice = wmax
    end
    local ok_b, buyable = call_c("GetContainerWareIsBuyable", stid, ware)
    if ok_b then info.buyable = (buyable == true) end
    local ok_s, sellable = call_c("GetContainerWareIsSellable", stid, ware)
    if ok_s then info.sellable = (sellable == true) end

    local ok_bp, bprice = call_global("GetContainerWarePrice", stid, ware, true)
    if ok_bp then info.buy_price = as_number(bprice) end
    local ok_sp, sprice = call_global("GetContainerWarePrice", stid, ware, false)
    if ok_sp then info.sell_price = as_number(sprice) end

    local ok_bpo, bpo = call_global("HasContainerWarePriceOverride", stid, ware, true)
    if ok_bpo then info.buy_price_override = (bpo == true) end
    local ok_spo, spo = call_global("HasContainerWarePriceOverride", stid, ware, false)
    if ok_spo then info.sell_price_override = (spo == true) end

    local ok_bl, bl = call_c("GetContainerBuyLimit", stid, ware)
    if ok_bl then info.buy_limit = as_number(bl) end
    local ok_sl, sl = call_c("GetContainerSellLimit", stid, ware)
    if ok_sl then info.sell_limit = as_number(sl) end

    local ok_slo, slo = call_global("HasContainerStockLimitOverride", stid, ware)
    if ok_slo then
        info.stock_limit_override = (slo == true)
        if info.stock_limit_override then
            local ok_limit, limit = pcall(read_stock_limit, stid, ware)
            if ok_limit then info.stock_limit = limit end
        end
    end

    local ok_trb, trb = call_c("GetContainerTradeRuleID", stid, "buy", ware)
    if ok_trb then info.buy_trade_rule_id = as_number(trb) end
    local ok_trs, trs = call_c("GetContainerTradeRuleID", stid, "sell", ware)
    if ok_trs then info.sell_trade_rule_id = as_number(trs) end

    return info
end

function M.get_station_economy(params)
    params = params or {}
    local station_id = params.station_id or params.id
    if not station_id then
        return { ok = false, error = "station_id is required" }
    end
    local stid = to_64bit_id(station_id)
    local norm_id = normalize_id(station_id)

    local ok_name, name, sector = call_global("GetComponentData", stid, "name", "sector")
    local ok_acc, money, minbudget, maxbudget = call_global("GetAccountData", stid, "money", "minbudget", "maxbudget")
    local ok_w, tradewares, products, resources, cargo = call_global(
        "GetComponentData", stid, "tradewares", "products", "allresources", "cargo"
    )

    local ware_set = {}
    local function add_wares(tbl)
        if type(tbl) ~= "table" then return end
        for k, v in pairs(tbl) do
            if type(v) == "string" then
                ware_set[v] = true
            elseif type(k) == "string" then
                ware_set[k] = true
            end
        end
    end
    if ok_w then
        add_wares(tradewares)
        add_wares(products)
        add_wares(resources)
        add_wares(cargo)
    end

    local wares = {}
    for w, _ in pairs(ware_set) do
        local wi = read_ware_policy(stid, w)
        if type(cargo) == "table" and cargo[w] ~= nil then
            wi.cargo = as_number(cargo[w]) or 0
        end
        wares[#wares + 1] = wi
    end
    table.sort(wares, function(a, b) return tostring(a.ware) < tostring(b.ware) end)

    local prod_modules = {}
    local ok_pm, pms = call_global("GetProductionModules", stid)
    if ok_pm and type(pms) == "table" then
        for _, mid in ipairs(pms) do
            local ok_md, mdata = call_global("GetProductionModuleData", mid)
            prod_modules[#prod_modules + 1] = {
                id = normalize_id(mid),
                data = ok_md and type(mdata) == "table" and {
                    state = mdata.state,
                    efficiency = mdata.efficiency,
                    remainingtime = mdata.remainingtime,
                    cycletime = mdata.cycletime,
                    cycleamount = mdata.cycleamount,
                } or nil,
            }
        end
    end

    return {
        ok = true,
        station_id = norm_id,
        operations = get_state().station_operations(stid),
        name = ok_name and name or nil,
        sector = ok_name and sector or nil,
        account = {
            money = ok_acc and as_number(money) or 0,
            minbudget = ok_acc and as_number(minbudget) or 0,
            maxbudget = ok_acc and as_number(maxbudget) or 0,
        },
        wares = wares,
        ware_count = #wares,
        production_modules = prod_modules,
        production_module_count = #prod_modules,
    }
end

function M.station_set_ware_policy(params)
    params = params or {}
    local station_id = params.station_id or params.id
    local ware = params.ware
    if not station_id or type(ware) ~= "string" or ware == "" then
        return { ok = false, error = "station_id and ware are required" }
    end
    for _, field in ipairs({ "buy_price", "sell_price", "stock_limit" }) do
        if params[field] ~= nil and params["clear_" .. field] ~= true then
            local value = tonumber(params[field])
            if not value or value < 0 or value % 1 ~= 0 then
                return { ok = false, error = field .. " must be a nonnegative integer" }
            end
        end
    end
    local stid = to_64bit_id(station_id)
    local applied = {}
    local errors = {}
    local expected = {}

    local function apply(field, call, fn, ...)
        local ok, value = call(fn, ...)
        if ok and value ~= false then
            applied[#applied + 1] = field
        else
            errors[#errors + 1] = field .. ": " .. tostring(value)
        end
    end

    -- Ensure trade ware is registered on trade/mining stations that have no production modules
    if params.remove_trade_ware == true then
        if ffi then
            pcall(ffi.cdef, "void RemoveTradeWare(uint64_t containerid, const char* wareid);")
        end
        apply("remove_trade_ware", call_c, "RemoveTradeWare", stid, ware)
    elseif params.add_trade_ware == true or params.buyable == true or params.sellable == true then
        local ok_tw, tw, pr, rs = call_global("GetComponentData", stid, "tradewares", "products", "allresources")
        local present = false
        local function has_ware(tbl)
            if type(tbl) ~= "table" then return false end
            if tbl[ware] ~= nil then return true end
            for _, v in pairs(tbl) do
                if v == ware then return true end
            end
            return false
        end
        if ok_tw and (has_ware(tw) or has_ware(pr) or has_ware(rs)) then
            present = true
        end
        if not present then
            if ffi then
                pcall(ffi.cdef, "void AddTradeWare(uint64_t containerid, const char* wareid);")
            end
            apply("add_trade_ware", call_c, "AddTradeWare", stid, ware)
        end
    end

    for _, side in ipairs({ "buy", "sell" }) do
        local buy = side == "buy"
        local allowed = side .. "able"
        if params[allowed] ~= nil then
            expected[allowed] = params[allowed] == true
            apply(allowed, call_c, buy and "SetContainerWareIsBuyable" or "SetContainerWareIsSellable",
                stid, ware, expected[allowed])
        end
        local price = side .. "_price"
        local clear = "clear_" .. price
        if params[clear] == true then
            expected[price .. "_override"] = false
            apply(clear, call_global, "ClearContainerWarePriceOverride", stid, ware, buy)
        elseif params[price] ~= nil then
            expected[price] = tonumber(params[price])
            expected[price .. "_override"] = true
            apply(price, call_global, "SetContainerWarePriceOverride", stid, ware, buy, expected[price])
        end
    end
    if params.clear_stock_limit == true then
        expected.stock_limit_override = false
        apply("clear_stock_limit", call_global, "ClearContainerStockLimitOverride", stid, ware)
    elseif params.stock_limit ~= nil then
        expected.stock_limit = tonumber(params.stock_limit)
        expected.stock_limit_override = true
        apply("stock_limit", call_global, "SetContainerStockLimitOverride", stid, ware, expected.stock_limit)
    end
    if params.trade_rule_id ~= nil then
        local rtype = tostring(params.trade_rule_type or "buy")
        apply("trade_rule", call_c, "SetContainerTradeRule", stid, tonumber(params.trade_rule_id), rtype, ware, true)
    end

    local after = read_ware_policy(stid, ware)
    for field, value in pairs(expected) do
        if after[field] ~= value then
            errors[#errors + 1] = field .. ": expected " .. tostring(value) .. ", got " .. tostring(after[field])
        end
    end
    local verified = #errors == 0 and #applied > 0

    return {
        ok = verified,
        verified = verified,
        station_id = normalize_id(station_id),
        ware = ware,
        applied = applied,
        errors = errors,
        policy = after,
    }
end

function M.station_transfer_funds(params)
    params = params or {}
    local station_id = params.station_id or params.id
    local amount = tonumber(params.amount)
    local direction = tostring(params.direction or "to_station"):lower()
    if not station_id or not amount or amount <= 0 then
        return { ok = false, error = "station_id and positive amount are required" }
    end
    if direction ~= "to_station" and direction ~= "to_player" then
        return { ok = false, error = "direction must be to_station or to_player" }
    end

    local stid = to_64bit_id(station_id)
    local ok_bp, before_player = call_global("GetPlayerMoney")
    local ok_bs, before_station = call_global("GetAccountData", stid, "money")
    if params.min_player_reserve then
        -- Recheck inside the transfer tick: a failed sweep or concurrent spending
        -- must not fund a planned top-up out of the player's reserve.
        local cash, balance = as_number(before_player), as_number(before_station)
        if not GetComponentData(stid, "isplayerowned") or not ok_bp or not cash or not ok_bs or not balance
            or (direction == "to_station" and (cash - amount < params.min_player_reserve
                or amount > math.ceil(params.target - balance)))
            or (direction == "to_player" and balance - amount < params.target) then
            return { ok = false, verified = false, error = "ownership or balance changed; replan treasury" }
        end
    end
    before_player = ok_bp and as_number(before_player) or 0
    before_station = ok_bs and as_number(before_station) or 0

    local ok_tx, err_tx
    if direction == "to_station" then
        ok_tx, err_tx = call_global("TransferPlayerMoneyTo", amount, stid)
    else
        ok_tx, err_tx = call_global("TransferMoneyToPlayer", amount, stid)
    end
    if not ok_tx then
        return { ok = false, verified = false, error = "transfer failed: " .. tostring(err_tx) }
    end

    local ok_ap, after_player = call_global("GetPlayerMoney")
    local ok_as, after_station = call_global("GetAccountData", stid, "money")
    after_player = ok_ap and as_number(after_player) or 0
    after_station = ok_as and as_number(after_station) or 0

    local verified = (after_station ~= before_station) or (after_player ~= before_player)
    return {
        ok = verified,
        verified = verified,
        station_id = normalize_id(station_id),
        direction = direction,
        amount = amount,
        before = { player = before_player, station = before_station },
        after = { player = after_player, station = after_station },
    }
end

function M.station_set_budget(params)
    params = params or {}
    local station_id = params.station_id or params.id
    if not station_id then
        return { ok = false, error = "station_id is required" }
    end
    local stid = to_64bit_id(station_id)
    local applied = {}
    local errors = {}

    if params.min_budget ~= nil then
        local ok, err = call_global("SetMinBudget", stid, tonumber(params.min_budget))
        if ok then applied[#applied + 1] = "min_budget" else errors[#errors + 1] = tostring(err) end
    end
    if params.max_budget ~= nil then
        local ok, err = call_global("SetMaxBudget", stid, tonumber(params.max_budget))
        if ok then applied[#applied + 1] = "max_budget" else errors[#errors + 1] = tostring(err) end
    end

    local ok_acc, money, minb, maxb = call_global("GetAccountData", stid, "money", "minbudget", "maxbudget")
    return {
        ok = #errors == 0 and #applied > 0,
        verified = #errors == 0 and #applied > 0,
        station_id = normalize_id(station_id),
        applied = applied,
        errors = errors,
        account = {
            money = ok_acc and as_number(money) or 0,
            minbudget = ok_acc and as_number(minb) or 0,
            maxbudget = ok_acc and as_number(maxb) or 0,
        },
    }
end

local function scan_market(ware, sector_filter, offer_type, limit, station_id)
    local offers, seen = {}, {}
    local total = 0
    local function collect(list, sector, station)
        for _, item in pairs(list) do
            if #offers >= limit then break end
            total = total + 1
            local id
            if type(item) == "table" then
                id = item.id
            else
                id = item
                item = GetTradeData(id)
            end
            local offer_id = id_from_lua(id)
            if type(item) == "table" and item.ware and offer_id and offer_id ~= "0" and not seen[offer_id] then
                local kind = item.isbuyoffer and "buy" or "sell"
                if (not ware or item.ware == ware) and (offer_type == "all" or offer_type == kind) then
                    seen[offer_id] = true
                    offers[#offers + 1] = {
                        offer_id = offer_id,
                        ware = item.ware,
                        type = kind,
                        price = as_number(item.price),
                        amount = as_number(item.amount),
                        station = id_from_lua(item.station or station),
                        sector = sector,
                        owner = item.owner,
                    }
                end
            end
        end
    end

    local function scan_station(station, sector)
        if ware then
            if offer_type ~= "sell" then
                collect(GetTradesForWare(station, ware, true), sector, station)
            end
            if offer_type ~= "buy" and #offers < limit then
                collect(GetTradesForWare(station, ware, false), sector, station)
            end
        else
            collect(GetTradeList(station), sector, station)
        end
    end

    local function matches_sector(name, id)
        return not sector_filter or id == sector_filter
            or (name and name:lower():find(sector_filter, 1, true) ~= nil)
    end

    if station_id then
        local station = to_64bit_id(station_id)
        local name, id = GetComponentData(station, "sector", "sectorid")
        if matches_sector(name, id_from_lua(id)) then scan_station(station, name) end
    else
        for _, cluster in pairs(GetClusters(true)) do
            for _, sector in pairs(GetSectors(cluster)) do
                if #offers >= limit then break end
                local name = GetComponentData(sector, "name")
                if matches_sector(name, id_from_lua(sector)) then
                    for _, station in pairs(GetContainedStations(sector, true)) do
                        if #offers >= limit then break end
                        scan_station(station, name)
                        local storage = GetComponentData(station, "buildstorage")
                        if storage and #offers < limit and id_from_lua(storage) ~= "0" then
                            scan_station(storage, name)
                        end
                    end
                end
            end
            if #offers >= limit then break end
        end
    end
    return offers, total
end

function M.market_scan(params)
    params = params or {}
    local ware_filter = type(params.ware) == "string" and params.ware ~= "" and params.ware:lower() or nil
    local sector_filter = type(params.sector) == "string" and params.sector ~= "" and params.sector:lower() or nil
    local offer_type = type(params.offer_type) == "string" and params.offer_type:lower() or "all"
    local limit = math.max(1, math.min(500, math.floor(tonumber(params.limit) or 50)))
    if offer_type ~= "all" and offer_type ~= "buy" and offer_type ~= "sell" then
        return { ok = false, error = "offer_type must be all, buy or sell" }
    end

    local ok, offers, total = pcall(scan_market, ware_filter, sector_filter, offer_type, limit, params.station_id)
    if not ok then return { ok = false, error = tostring(offers), offers = {}, count = 0 } end

    local ware_ref = nil
    if ware_filter then
        local ok_wd, wname, wmin, wavg, wmax = call_global("GetWareData", ware_filter, "name", "minprice", "avgprice", "maxprice")
        if ok_wd then
            ware_ref = { ware = ware_filter, name = wname, minprice = wmin, avgprice = wavg, maxprice = wmax }
        end
    end

    return {
        ok = true,
        ware_ref = ware_ref,
        count = #offers,
        total_scanned = total,
        offers = offers,
    }
end

function M.trade_execute(params)
    params = params or {}
    local ship_id, offer_id, amount = params.ship_id, params.offer_id, tonumber(params.amount)
    if not ship_id or not offer_id or not amount or amount <= 0 or amount > 2147483647 or amount % 1 ~= 0 then
        return { ok = false, error = "ship_id, offer_id and a positive integer amount are required" }
    end
    local ship = to_64bit_id(ship_id)
    local ok_id, trade_id = call_global("ConvertStringToLuaID", normalize_id(offer_id))
    if not ok_id or not trade_id then return { ok = false, error = "invalid offer_id" } end
    local ok_offer, offer = call_global("GetTradeData", trade_id)
    if not ok_offer or type(offer) ~= "table" or not (offer.ware and offer.station)
        or not (offer.isbuyoffer or offer.isselloffer) then
        return { ok = false, error = "trade offer not found" }
    end
    local ok_can, can_trade = call_global("CanTradeWith", trade_id, ship, amount, offer.isselloffer == true)
    if not ok_can or can_trade ~= true then
        return { ok = false, error = "CanTradeWith rejected the trade: " .. tostring(can_trade) }
    end

    if type(rawget(_G, "GetTradeOrders")) ~= "function" then
        return { ok = false, error = "GetTradeOrders unavailable" }
    end
    local ok_add, added = call_global("AddTradeToShipQueue", trade_id, ship, amount, false)
    local queued_id = ok_add and added and id_from_lua(added)
    if not queued_id or queued_id == "0" then
        return { ok = false, error = "AddTradeToShipQueue failed: " .. tostring(added) }
    end

    local ok_after, after = call_global("GetTradeOrders", ship)
    local result = {
        ok = false,
        verified = false,
        ship_id = normalize_id(ship_id),
        offer_id = normalize_id(offer_id),
        amount = amount,
        queued_trade_id = queued_id,
    }
    if ok_after and type(after) == "table" then
        for _, entry in pairs(after) do
            if id_from_lua(entry.id) == queued_id and as_number(entry.amount) == amount then
                result.ok, result.verified = true, true
                return result
            end
        end
    end
    result.error = ok_after and "trade was not found in the updated queue"
        or ("could not verify trade queue: " .. tostring(after))
    return result
end

function M.list_rules()
    local ok_tr, tr_n = call_c("GetNumAllTradeRules")
    local ok_bl, bl_n = call_c("GetNumAllBlacklists")
    local ok_fr, fr_n = call_c("GetNumAllFightRules")
    return {
        ok = true,
        counts = {
            trade_rules = ok_tr and as_number(tr_n) or 0,
            blacklists = ok_bl and as_number(bl_n) or 0,
            fight_rules = ok_fr and as_number(fr_n) or 0,
        },
    }
end

function M.handle(method, params)
    if method == "get_station_economy" then
        return M.get_station_economy(params)
    elseif method == "station_set_ware_policy" then
        return M.station_set_ware_policy(params)
    elseif method == "station_transfer_funds" then
        return M.station_transfer_funds(params)
    elseif method == "station_set_budget" then
        return M.station_set_budget(params)
    elseif method == "market_scan" then
        return M.market_scan(params)
    elseif method == "trade_execute" then
        return M.trade_execute(params)
    elseif method == "list_rules" then
        return M.list_rules()
    end
    return nil
end

_G.X4CorpEconomy = M
return M
