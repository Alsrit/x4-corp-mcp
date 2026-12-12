-- Non-blocking NDJSON transport between the X4 UI Lua state and the local
-- x4-corp-mcp server.  The game is the TCP client and always reconnects.
--
-- Requires Protected UI Mode to be OFF so package.loadlib is available.

local M = {
    host = "127.0.0.1",
    port = 8765,
    mod_version = "0.1.0",
    protocol = 1,

    heartbeat_interval = 1.5,
    connect_timeout = 5.0,
    max_rx_lines_per_tick = 50,
    max_requests_per_tick = 20,
    max_events_per_tick = 40,
    max_event_queue = 200,
    reconnect_min = 1.0,
    reconnect_max = 30.0,
}

local JSON = rawget(_G, "X4CorpJSON")
local State = rawget(_G, "X4CorpState")

local bridge = nil
local bridge_loaded_from = nil
local started = false
local last_tick = 0
local clock_fallback = 0
local last_heartbeat = 0
local attempt = 0
local next_attempt = 0
local connecting_since = nil
local connected_at = nil
local event_queue = {}
local event_dropped = 0
local request_queue = {}
local pending = {}

local function cancel_requests()
    for _, result in pairs(pending) do pcall(result.finish) end
    pending, request_queue = {}, {}
end
local last_logged_error = nil
local last_logged_at = -100
local last_error = ""
local server_last_seen = 0

local function now()
    local fn = rawget(_G, "GetCurRealTime")
    if type(fn) == "function" then
        local ok, value = pcall(fn)
        if ok and type(value) == "number" then
            return value
        end
    end
    local ok2, value2 = pcall(function()
        local g = rawget(_G, "GetCurrentGameTime")
        if type(g) == "function" then return g() end
    end)
    if ok2 and type(value2) == "number" then
        return value2
    end
    if os and os.clock then
        return os.clock()
    end
    return clock_fallback
end

local function log_error(msg, force)
    local t = now()
    if force or msg ~= last_logged_error or (t - last_logged_at) > 10 then
        print("[x4corp] " .. tostring(msg))
        last_logged_error = msg
        last_logged_at = t
    end
end

local function extension_dir()
    if not (debug and debug.getinfo) then return nil end
    local ok, info = pcall(debug.getinfo, 1, "S")
    if not ok or type(info) ~= "table" then return nil end
    if type(info.source) == "string" and info.source:sub(1, 1) == "@" then
        local path = info.source:sub(2)
        local dir = path:match("^(.*)[/\\]ui[/\\]transport%.lua$")
        if dir then return dir end
    end
    return nil
end

local function bridge_candidates()
    local paths = {}
    if M.bridge_path then
        paths[#paths + 1] = M.bridge_path
    end
    local dir = extension_dir()
    if dir then
        paths[#paths + 1] = dir .. "/x4bridge.so"
    end
    paths[#paths + 1] = "extensions/x4corp/x4bridge.so"
    paths[#paths + 1] = "extensions/x4corp/bridge-native/x4bridge.so"
    paths[#paths + 1] = "x4bridge.so"
    paths[#paths + 1] = "./x4bridge.so"
    return paths
end

local function load_bridge()
    if type(package) ~= "table" or type(package.loadlib) ~= "function" then
        return nil, "package.loadlib unavailable (Protected UI Mode?)"
    end
    local errors = {}
    for _, path in ipairs(bridge_candidates()) do
        local loader, err = package.loadlib(path, "luaopen_x4bridge")
        if loader then
            local ok, mod = pcall(loader)
            if ok and type(mod) == "table" then
                bridge_loaded_from = path
                return mod, nil
            end
            errors[#errors + 1] = path .. ": " .. tostring(mod)
        else
            errors[#errors + 1] = path .. ": " .. tostring(err)
        end
    end
    return nil, table.concat(errors, "; ")
end

local function send_object(obj)
    if not bridge then return false end
    if not JSON then
        log_error("json module missing")
        return false
    end
    local text, err = JSON.encode(obj)
    if not text then
        log_error("json.encode failed: " .. tostring(err))
        return false
    end
    local ok, serr = bridge.send(text)
    if not ok then
        last_error = tostring(serr)
        bridge.close()
        return false
    end
    return true
end

local function queue_event(name, data)
    if #event_queue >= M.max_event_queue then
        table.remove(event_queue, 1)
        event_dropped = event_dropped + 1
    end
    event_queue[#event_queue + 1] = {
        name = name or "event",
        data = data,
        t = now(),
    }
end

-- MD -> Lua raise_lua_event only carries scalars/components in X4, so the MD
-- companion sends a compact pipe-delimited string instead of a table.
local function parse_md_event(param)
    if type(param) ~= "string" then
        return "md_event", { raw = param }
    end
    local fields = {}
    for field in (param .. "|"):gmatch("(.-)|") do
        fields[#fields + 1] = field
    end
    local name = table.remove(fields, 1) or "md_event"
    local data
    if name == "object_destroyed" then
        data = { id = fields[1] }
    elseif name == "object_attacked" then
        data = { id = fields[1], attacker = fields[2] }
    elseif name == "build_finished" then
        data = { id = fields[1] }
    elseif name == "trade_completed" then
        data = { ware = fields[1], buyer = fields[2], seller = fields[3] }
        if fields[7] then
            data.amount, data.unit_price = tonumber(fields[4]), tonumber(fields[5])
            data.player_buyer, data.player_seller = fields[6] == "1", fields[7] == "1"
        end
    elseif name == "ui_triggered" then
        data = { control = fields[1] }
    else
        data = { args = fields }
    end
    return name, data
end

function M.on_event(_, param)
    -- RegisterEvent passes (dispatcher, payload); accept the direct form too.
    if param == nil and type(_) == "table" then param = _ end
    local name, data
    if type(param) == "table" then
        name = param.name or param["$name"] or param[1] or "md_event"
        data = param.data
        if data == nil then data = param["$data"] end
        if data == nil then data = param end
    else
        name, data = parse_md_event(param)
    end
    if name == "game_loaded" then cancel_requests() end
    queue_event(name, data)
end

function M.on_ui_triggered(_, param)
    if param == nil and _ ~= nil then param = _ end
    local name, data = parse_md_event(param)
    queue_event(name, data)
end

local function dispatch_line(line)
    local msg, err = JSON.decode(line)
    if not msg then
        log_error("bad JSON from server: " .. tostring(err))
        return
    end

    local kind = msg.type
    if kind == "req" then
        if #request_queue < 100 then
            request_queue[#request_queue + 1] = msg
        end
    elseif kind == "hb" or kind == "hello" then
        server_last_seen = now()
    elseif kind == "res" then
        -- The game does not originate requests; ignore stray responses.
    else
        log_error("unknown message type: " .. tostring(kind))
    end
end

local function respond(id, result)
    send_object({ type = "res", id = id, ok = result.ok ~= false, result = result })
end

local function process_requests()
    -- Keep the RPC and its per-object lock until the UI/MD acknowledgement.
    for id, result in pairs(pending) do
        local ok, done = pcall(result.poll, now() - result.started)
        if not ok or done then
            pending[id] = nil
            local closed, err = pcall(result.finish)
            result.poll, result.finish, result.started = nil, nil, nil
            if not ok or not closed then
                result.ok, result.verified, result.error = false, false, tostring(not ok and done or err)
            end
            respond(id, result)
        end
    end
    local n = 0
    while #request_queue > 0 and n < M.max_requests_per_tick do
        local req = table.remove(request_queue, 1)
        n = n + 1
        local ok, result = pcall(function()
            if not State then
                return { ok = false, error = "state module missing" }
            end
            return State.handle(req.method, req.params)
        end)
        if not ok then
            result = { ok = false, error = tostring(result) }
        elseif type(result) ~= "table" then
            result = { ok = true, result = result }
        end
        if type(result.poll) == "function" then
            result.started, pending[req.id] = now(), result
        else
            respond(req.id, result)
        end
    end
end

local function schedule_reconnect(reason)
    cancel_requests()
    if bridge then
        bridge.close()
        bridge = nil
    end
    connected_at = nil
    connecting_since = nil
    attempt = attempt + 1
    local delay = M.reconnect_min * (2 ^ math.min(attempt - 1, 5))
    if delay > M.reconnect_max then delay = M.reconnect_max end
    next_attempt = now() + delay
    last_error = tostring(reason or last_error)
    log_error("disconnected: " .. last_error .. "; retry in " .. string.format("%.1fs", delay))
end

local function try_connect()
    local mod, err = load_bridge()
    if not mod then
        next_attempt = now() + M.reconnect_max
        last_error = tostring(err)
        log_error("bridge load failed: " .. last_error)
        return
    end
    bridge = mod
    local ok, cerr = bridge.connect(M.host, M.port)
    if not ok then
        last_error = tostring(cerr)
        -- Keep the module: a later is_connected() can complete EINPROGRESS.
        if not bridge.status().connecting then
            schedule_reconnect(last_error)
            return
        end
    end
    connecting_since = now()
end

local function on_connected()
    attempt = 0
    connected_at = now()
    connecting_since = nil
    last_error = ""
    log_error("connected to " .. M.host .. ":" .. M.port, true)
    if not send_object({
        type = "hello",
        protocol = M.protocol,
        mod = "x4corp",
        version = M.mod_version,
        bridge = bridge_loaded_from,
        lua = _VERSION,
    }) then
        schedule_reconnect(last_error)
        return
    end
    last_heartbeat = 0
end

local function pump_connected()
    local ok, flush_err = bridge.flush()
    if ok == nil then
        schedule_reconnect(flush_err)
        return
    end

    local lines = bridge.recv_lines(M.max_rx_lines_per_tick)
    for i = 1, #lines do
        dispatch_line(lines[i])
    end

    process_requests()

    local t = now()
    if t - last_heartbeat >= M.heartbeat_interval then
        last_heartbeat = t
        local status = bridge.status()
        local game_time = nil
        if type(State) == "table" and State.status then
            local okst, st = pcall(State.status)
            if okst and type(st) == "table" then game_time = st.game_time end
        end
        if not send_object({
            type = "hb",
            ticking = (t - last_tick) < (M.heartbeat_interval * 2),
            t = t,
            game_time = game_time,
            tx_queued = status.tx_queued,
            rx_buffered = status.rx_buffered,
            dropped_events = event_dropped,
        }) then
            schedule_reconnect(last_error)
            return
        end
    end

    local sent = 0
    while #event_queue > 0 and sent < M.max_events_per_tick do
        local ev = table.remove(event_queue, 1)
        if send_object({
            type = "evt",
            name = ev.name,
            data = ev.data,
            t = ev.t,
        }) then
            sent = sent + 1
        else
            -- Keep the event for the next connection.
            table.insert(event_queue, 1, ev)
            schedule_reconnect(last_error)
            return
        end
    end

    if bridge and not bridge.status().connected then
        schedule_reconnect(bridge.status().last_error)
    end
end

function M.tick(dt)
    if not started then return end
    dt = tonumber(dt) or 0.016
    clock_fallback = clock_fallback + dt
    last_tick = now()

    if not bridge then
        if last_tick >= next_attempt then
            try_connect()
        end
        return
    end

    local st = bridge.status()
    if not st.connected then
        if bridge.is_connected() then
            on_connected()
        else
            local t = now()
            if st.last_error ~= "" and not st.connecting then
                schedule_reconnect(st.last_error)
            elseif connecting_since and (t - connecting_since) > M.connect_timeout then
                schedule_reconnect("connect timeout")
            end
            return
        end
    end

    pump_connected()
end

function M.start(options)
    if started then return true end
    options = options or {}
    for k, v in pairs(options) do
        M[k] = v
    end
    started = true
    next_attempt = 0
    attempt = 0

    local ok_reg, reg_err = pcall(function()
        if type(RegisterEvent) == "function" then
            RegisterEvent("x4corp.evt", M.on_event)
            RegisterEvent("x4corp.ui_triggered", M.on_ui_triggered)
        end
        if type(SetScript) == "function" then
            SetScript("onUpdate", M.tick)
        end
    end)
    if not ok_reg then
        log_error("handler registration failed: " .. tostring(reg_err), true)
    end

    return true
end

function M.stop()
    if not started then return true end
    started = false
    cancel_requests()
    pcall(function()
        if type(UnregisterEvent) == "function" then
            UnregisterEvent("x4corp.evt", M.on_event)
            UnregisterEvent("x4corp.ui_triggered", M.on_ui_triggered)
        end
        if type(RemoveScript) == "function" then
            RemoveScript("onUpdate", M.tick)
        end
    end)
    if bridge then
        bridge.close()
        bridge = nil
    end
    return true
end

function M.status()
    local st = nil
    if bridge then
        local ok, s = pcall(bridge.status)
        if ok then st = s end
    end
    st = st or {
        connected = false, connecting = false,
        tx_queued = 0, rx_buffered = 0, last_error = last_error,
    }
    return {
        started = started,
        connected = st.connected,
        connecting = st.connecting,
        ticking = (now() - last_tick) < (M.heartbeat_interval * 2),
        attempt = attempt,
        next_attempt = next_attempt,
        host = M.host,
        port = M.port,
        bridge_path = bridge_loaded_from,
        tx_queued = st.tx_queued,
        rx_buffered = st.rx_buffered,
        queued_events = #event_queue,
        dropped_events = event_dropped,
        queued_requests = #request_queue,
        last_error = (st.last_error ~= "" and st.last_error) or last_error,
        connected_at = connected_at,
    }
end

function M.force_reconnect()
    if bridge then bridge.close(); bridge = nil end
    attempt = 0
    next_attempt = 0
end

_G.X4CorpTransport = M
return M
