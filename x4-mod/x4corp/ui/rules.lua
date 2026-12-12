-- Pack A: Trade rules, blacklists, fight rules CRUD and default signal responses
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

local function call_c(name, ...)
    if not C then return false, "ffi.C unavailable" end
    local okget, fn = pcall(function() return C[name] end)
    if not okget or fn == nil then
        return false, "C." .. name .. " unavailable"
    end
    return pcall(fn, ...)
end

local function make_cstr_array(list)
    if type(list) ~= "table" or #list == 0 then
        return nil, 0
    end
    local n = #list
    local arr = ffi.new("const char*[?]", n)
    for i = 1, n do
        arr[i - 1] = tostring(list[i])
    end
    return arr, n
end

function M.list_rules_detail()
    local trade_rules = {}
    local blacklists = {}
    local fight_rules = {}

    if ffi and C then
        -- Trade rules
        local ok_nt, nt = call_c("GetNumAllTradeRules")
        nt = ok_nt and as_number(nt) or 0
        if nt > 0 then
            local ok_a, ids = pcall(ffi.new, "TradeRuleID[?]", nt)
            if ok_a then
                local ok_g, got = call_c("GetAllTradeRules", ids, nt)
                got = ok_g and as_number(got) or 0
                for i = 0, got - 1 do
                    local rid = as_number(ids[i])
                    local entry = { id = rid }
                    local ok_i, info = pcall(ffi.new, "TradeRuleInfo[1]")
                    if ok_i then
                        local ok_gi, found = call_c("GetTradeRuleInfo", info, ids[i])
                        if ok_gi and found then
                            entry.name = cstr(info[0].name)
                            entry.is_whitelist = info[0].iswhitelist == true
                            entry.num_factions = as_number(info[0].numfactions) or 0
                        end
                    end
                    trade_rules[#trade_rules + 1] = entry
                end
            end
        end

        -- Blacklists
        local ok_nb, nb = call_c("GetNumAllBlacklists")
        nb = ok_nb and as_number(nb) or 0
        if nb > 0 then
            local ok_a, ids = pcall(ffi.new, "BlacklistID[?]", nb)
            if ok_a then
                local ok_g, got = call_c("GetAllBlacklists", ids, nb)
                got = ok_g and as_number(got) or 0
                for i = 0, got - 1 do
                    blacklists[#blacklists + 1] = { id = as_number(ids[i]) }
                end
            end
        end

        -- Fight rules
        local ok_nf, nf = call_c("GetNumAllFightRules")
        nf = ok_nf and as_number(nf) or 0
        if nf > 0 then
            local ok_a, ids = pcall(ffi.new, "FightRuleID[?]", nf)
            if ok_a then
                local ok_g, got = call_c("GetAllFightRules", ids, nf)
                got = ok_g and as_number(got) or 0
                for i = 0, got - 1 do
                    fight_rules[#fight_rules + 1] = { id = as_number(ids[i]) }
                end
            end
        end
    end

    return {
        ok = true,
        trade_rules = trade_rules,
        blacklists = blacklists,
        fight_rules = fight_rules,
        counts = {
            trade_rules = #trade_rules,
            blacklists = #blacklists,
            fight_rules = #fight_rules,
        },
    }
end

function M.manage_trade_rule(params)
    params = params or {}
    local action = tostring(params.action or ""):lower()
    if not ffi or not C then
        return { ok = false, error = "ffi.C unavailable" }
    end

    if action == "create" or action == "update" then
        local name = tostring(params.name or "X4Corp Rule")
        local ok_s, info = pcall(ffi.new, "TradeRuleInfo")
        if not ok_s then
            return { ok = false, error = "TradeRuleInfo struct unavailable" }
        end
        local factions_arr, nf = make_cstr_array(params.factions or {})
        info.id = tonumber(params.rule_id) or 0
        info.name = name
        info.numfactions = nf
        info.factions = factions_arr
        info.iswhitelist = (params.is_whitelist == true)

        if action == "create" then
            local ok_c, rid = call_c("CreateTradeRule", info)
            if not ok_c then
                return { ok = false, error = "CreateTradeRule failed: " .. tostring(rid) }
            end
            local new_id = as_number(rid)
            if params.set_default_for and new_id then
                call_c("SetPlayerTradeRuleDefault", new_id, tostring(params.set_default_for), true)
            end
            return { ok = true, verified = new_id ~= nil and new_id > 0, action = "create", rule_id = new_id, name = name }
        else
            if not params.rule_id then
                return { ok = false, error = "rule_id is required for update" }
            end
            local ok_u, err_u = call_c("UpdateTradeRule", info)
            if not ok_u then
                return { ok = false, error = "UpdateTradeRule failed: " .. tostring(err_u) }
            end
            return { ok = true, verified = true, action = "update", rule_id = tonumber(params.rule_id), name = name }
        end
    elseif action == "remove" then
        local rid = tonumber(params.rule_id)
        if not rid then return { ok = false, error = "rule_id is required for remove" } end
        local ok_r, err_r = call_c("RemoveTradeRule", rid)
        if not ok_r then return { ok = false, error = "RemoveTradeRule failed: " .. tostring(err_r) } end
        return { ok = true, verified = true, action = "remove", rule_id = rid }
    elseif action == "set_default" then
        local rid = tonumber(params.rule_id)
        local rtype = tostring(params.set_default_for or "buy")
        if not rid then return { ok = false, error = "rule_id is required for set_default" } end
        local ok_d, err_d = call_c("SetPlayerTradeRuleDefault", rid, rtype, params.enabled ~= false)
        if not ok_d then return { ok = false, error = "SetPlayerTradeRuleDefault failed: " .. tostring(err_d) } end
        return { ok = true, verified = true, action = "set_default", rule_id = rid, ruletype = rtype }
    end

    return { ok = false, error = "action must be create, update, remove or set_default" }
end

function M.manage_blacklist(params)
    params = params or {}
    local action = tostring(params.action or ""):lower()
    if not ffi or not C then
        return { ok = false, error = "ffi.C unavailable" }
    end

    if action == "create" or action == "update" then
        local ok_s, info = pcall(ffi.new, "BlacklistInfo2")
        if not ok_s then
            return { ok = false, error = "BlacklistInfo2 struct unavailable" }
        end
        local name = tostring(params.name or "X4Corp Blacklist")
        local btype = tostring(params.list_type or "sectortravel")
        local factions_arr, nf = make_cstr_array(params.factions or {})
        local macros_arr, nm = make_cstr_array(params.macros or {})

        info.id = tonumber(params.blacklist_id) or 0
        info.type = btype
        info.name = name
        info.usemacrowhitelist = (params.use_macro_whitelist == true)
        info.nummacros = nm
        info.macros = macros_arr
        info.usefactionwhitelist = (params.use_faction_whitelist == true)
        info.numfactions = nf
        info.factions = factions_arr
        info.relation = tostring(params.relation or "enemy")
        info.hazardous = (params.hazardous == true)

        if action == "create" then
            local ok_c, bid = call_c("CreateBlacklist2", info)
            if not ok_c then
                return { ok = false, error = "CreateBlacklist2 failed: " .. tostring(bid) }
            end
            local new_id = as_number(bid)
            return { ok = true, verified = new_id ~= nil and new_id > 0, action = "create", blacklist_id = new_id, name = name, type = btype }
        else
            if not params.blacklist_id then
                return { ok = false, error = "blacklist_id is required for update" }
            end
            local ok_u, err_u = call_c("UpdateBlacklist2", info)
            if not ok_u then
                return { ok = false, error = "UpdateBlacklist2 failed: " .. tostring(err_u) }
            end
            return { ok = true, verified = true, action = "update", blacklist_id = tonumber(params.blacklist_id), name = name }
        end
    elseif action == "remove" then
        local bid = tonumber(params.blacklist_id)
        if not bid then return { ok = false, error = "blacklist_id is required for remove" } end
        local ok_r, err_r = call_c("RemoveBlacklist", bid)
        if not ok_r then return { ok = false, error = "RemoveBlacklist failed: " .. tostring(err_r) } end
        return { ok = true, verified = true, action = "remove", blacklist_id = bid }
    elseif action == "set_default" then
        local bid = tonumber(params.blacklist_id)
        local btype = tostring(params.list_type or "sectortravel")
        local group = tostring(params.default_group or "civilian")
        if not bid then return { ok = false, error = "blacklist_id is required for set_default" } end
        local ok_d, err_d = call_c("SetPlayerBlacklistDefault", bid, btype, group, params.enabled ~= false)
        if not ok_d then return { ok = false, error = "SetPlayerBlacklistDefault failed: " .. tostring(err_d) } end
        return { ok = true, verified = true, action = "set_default", blacklist_id = bid, list_type = btype, default_group = group }
    end

    return { ok = false, error = "action must be create, update, remove or set_default" }
end

function M.assign_object_rules(params)
    params = params or {}
    local oid = params.object_id or params.id
    if not oid then return { ok = false, error = "object_id is required" } end
    local luaid = to_64bit_id(oid)
    local applied = {}
    local errors = {}

    if params.blacklist_id ~= nil then
        local btype = tostring(params.blacklist_type or "sectortravel")
        local ok_b, err_b = call_c("SetControllableBlacklist", luaid, tonumber(params.blacklist_id), btype, params.enabled ~= false)
        if ok_b then applied[#applied + 1] = "blacklist" else errors[#errors + 1] = tostring(err_b) end
    end
    if params.fight_rule_id ~= nil then
        local ftype = tostring(params.fight_rule_type or "attack")
        local ok_f, err_f = call_c("SetControllableFightRule", luaid, tonumber(params.fight_rule_id), ftype, params.enabled ~= false)
        if ok_f then applied[#applied + 1] = "fight_rule" else errors[#errors + 1] = tostring(err_f) end
    end

    return {
        ok = #errors == 0 and #applied > 0,
        verified = #errors == 0 and #applied > 0,
        object_id = normalize_id(oid),
        applied = applied,
        errors = errors,
    }
end

function M.manage_responses(params)
    params = params or {}
    local signal_id = tostring(params.signal_id or "pirateharass")
    local object_id = params.object_id
    local purpose_id = tostring(params.purpose_id or "")

    if params.response ~= nil then
        local new_resp = tostring(params.response)
        local ask = (params.ask == true)
        if object_id then
            local luaid = to_64bit_id(object_id)
            local ok_s, res_s = call_c("SetDefaultResponseToSignalForControllable", new_resp, ask, signal_id, luaid)
            local ok_g, cur = call_c("GetDefaultResponseToSignalForControllable", signal_id, luaid)
            return {
                ok = ok_s and res_s ~= false,
                verified = ok_g and cstr(cur) == new_resp,
                signal_id = signal_id,
                object_id = normalize_id(object_id),
                response = ok_g and cstr(cur) or nil,
            }
        else
            local ok_s, res_s = call_c("SetDefaultResponseToSignalForFaction2", new_resp, ask, signal_id, "player", purpose_id)
            local ok_g, cur = call_c("GetDefaultResponseToSignalForFaction2", signal_id, "player", purpose_id)
            return {
                ok = ok_s and res_s ~= false,
                verified = ok_g and cstr(cur) == new_resp,
                signal_id = signal_id,
                purpose_id = purpose_id,
                response = ok_g and cstr(cur) or nil,
            }
        end
    else
        if object_id then
            local luaid = to_64bit_id(object_id)
            local ok_g, cur = call_c("GetDefaultResponseToSignalForControllable", signal_id, luaid)
            return {
                ok = ok_g,
                signal_id = signal_id,
                object_id = normalize_id(object_id),
                response = ok_g and cstr(cur) or nil,
            }
        else
            local ok_g, cur = call_c("GetDefaultResponseToSignalForFaction2", signal_id, "player", purpose_id)
            return {
                ok = ok_g,
                signal_id = signal_id,
                purpose_id = purpose_id,
                response = ok_g and cstr(cur) or nil,
            }
        end
    end
end

function M.handle(method, params)
    if method == "list_rules_detail" then
        return M.list_rules_detail()
    elseif method == "manage_trade_rule" then
        return M.manage_trade_rule(params)
    elseif method == "manage_blacklist" then
        return M.manage_blacklist(params)
    elseif method == "assign_object_rules" then
        return M.assign_object_rules(params)
    elseif method == "manage_responses" then
        return M.manage_responses(params)
    end
    return nil
end

_G.X4CorpRules = M
return M
