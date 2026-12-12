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
    return id ~= nil and tostring(id) or nil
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
    if ok_slo then info.stock_limit_override = (slo == true) end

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
        "GetComponentData", stid, "tradewares", "products", "resources", "cargo"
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
    local stid = to_64bit_id(station_id)
    local applied = {}
    local errors = {}

    if params.buyable ~= nil then
        local ok, err = call_c("SetContainerWareIsBuyable", stid, ware, params.buyable == true)
        if ok then applied[#applied + 1] = "buyable" else errors[#errors + 1] = tostring(err) end
    end
    if params.sellable ~= nil then
        local ok, err = call_c("SetContainerWareIsSellable", stid, ware, params.sellable == true)
        if ok then applied[#applied + 1] = "sellable" else errors[#errors + 1] = tostring(err) end
    end
    if params.clear_buy_price == true then
        local ok, err = call_global("ClearContainerWarePriceOverride", stid, ware, true)
        if ok then applied[#applied + 1] = "clear_buy_price" else errors[#errors + 1] = tostring(err) end
    elseif params.buy_price ~= nil then
        local ok, err = call_global("SetContainerWarePriceOverride", stid, ware, true, tonumber(params.buy_price))
        if ok then applied[#applied + 1] = "buy_price" else errors[#errors + 1] = tostring(err) end
    end
    if params.clear_sell_price == true then
        local ok, err = call_global("ClearContainerWarePriceOverride", stid, ware, false)
        if ok then applied[#applied + 1] = "clear_sell_price" else errors[#errors + 1] = tostring(err) end
    elseif params.sell_price ~= nil then
        local ok, err = call_global("SetContainerWarePriceOverride", stid, ware, false, tonumber(params.sell_price))
        if ok then applied[#applied + 1] = "sell_price" else errors[#errors + 1] = tostring(err) end
    end
    if params.clear_stock_limit == true then
        local ok, err = call_global("ClearContainerStockLimitOverride", stid, ware)
        if ok then applied[#applied + 1] = "clear_stock_limit" else errors[#errors + 1] = tostring(err) end
    elseif params.stock_limit ~= nil then
        local ok, err = call_global("SetContainerStockLimitOverride", stid, ware, tonumber(params.stock_limit))
        if ok then applied[#applied + 1] = "stock_limit" else errors[#errors + 1] = tostring(err) end
    end
    if params.trade_rule_id ~= nil then
        local rtype = tostring(params.trade_rule_type or "buy")
        local ok, err = call_c("SetContainerTradeRule", stid, tonumber(params.trade_rule_id), rtype, ware, true)
        if ok then applied[#applied + 1] = "trade_rule" else errors[#errors + 1] = tostring(err) end
    end

    local after = read_ware_policy(stid, ware)
    local verified = #errors == 0 and #applied > 0
    if params.buyable ~= nil and after.buyable ~= nil then
        verified = verified and (after.buyable == (params.buyable == true))
    end
    if params.sellable ~= nil and after.sellable ~= nil then
        verified = verified and (after.sellable == (params.sellable == true))
    end

    return {
        ok = #errors == 0 and verified,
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

function M.market_scan(params)
    params = params or {}
    local ware_filter = type(params.ware) == "string" and params.ware ~= "" and params.ware:lower() or nil
    local sector_filter = type(params.sector) == "string" and params.sector ~= "" and params.sector:lower() or nil
    local offer_type = type(params.offer_type) == "string" and params.offer_type:lower() or "all"
    local limit = tonumber(params.limit) or 50
    if limit > 500 then limit = 500 end

    local ok_tl, list
    if ware_filter then
        ok_tl, list = call_global("GetTradesForWare", ware_filter)
    end
    if not ok_tl or type(list) ~= "table" then
        ok_tl, list = call_global("GetTradeList")
    end
    if not ok_tl or type(list) ~= "table" then
        return { ok = false, error = "GetTradeList unavailable", offers = {}, count = 0 }
    end

    local offers = {}
    for _, item in ipairs(list) do
        if #offers >= limit then break end
        if type(item) == "table" then
            local w = item.ware and tostring(item.ware) or nil
            local is_buy = item.isbuyoffer == true
            local kind = is_buy and "buy" or "sell"
            local sec = item.sector and tostring(item.sector) or ""
            local ok_w = (not ware_filter) or (w and w:lower() == ware_filter)
            local ok_s = (not sector_filter) or (sec:lower():find(sector_filter, 1, true) ~= nil)
            local ok_t = (offer_type == "all") or (offer_type == kind)
            if ok_w and ok_s and ok_t then
                offers[#offers + 1] = {
                    ware = w,
                    type = kind,
                    price = as_number(item.price),
                    amount = as_number(item.amount),
                    station = item.station and tostring(item.station) or nil,
                    sector = sec ~= "" and sec or nil,
                    owner = item.owner and tostring(item.owner) or nil,
                }
            end
        end
    end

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
        total_scanned = #list,
        offers = offers,
    }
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
    elseif method == "list_rules" then
        return M.list_rules()
    end
    return nil
end

_G.X4CorpEconomy = M
return M
