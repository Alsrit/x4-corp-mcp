-- Minimal stand-in for the X4 UI transport, used by the Python integration test.
--
-- usage: luajit x4_bridge_client.lua <x4bridge.so> <port> <json.lua>

local ffi = require("ffi")
ffi.cdef[[ int usleep(unsigned int usec); ]]

local so_path = assert(arg[1], "missing x4bridge.so path")
local port = tonumber((assert(arg[2], "missing port")))
local json_path = assert(arg[3], "missing json.lua path")
local json = dofile(json_path)

local loader, err = package.loadlib(so_path, "luaopen_x4bridge")
if not loader then
    io.stderr:write("loadlib failed: " .. tostring(err) .. "\n")
    os.exit(2)
end
local bridge = loader()
if type(bridge) ~= "table" then
    io.stderr:write("luaopen_x4bridge returned no table\n")
    os.exit(2)
end

local connected = false
local connecting = false
local last_hb = 0

local function send(obj)
    local text, jerr = json.encode(obj)
    if not text then
        io.stderr:write("json encode failed: " .. tostring(jerr) .. "\n")
        return false
    end
    local ok, serr = bridge.send(text)
    if not ok then
        io.stderr:write("send failed: " .. tostring(serr) .. "\n")
        connected = false
        return false
    end
    return true
end

local function handle_request(msg)
    local method = msg.method
    local result
    if method == "ping" then
        result = { ok = true, pong = true, ticking = true, game_time = os.clock() }
    elseif method == "status" then
        result = {
            ok = true,
            status = {
                ok = true,
                ticking = true,
                game_time = os.clock(),
                player_name = "luajit-test",
                money = 1000,
            },
        }
    elseif method == "eval" then
        local code = (msg.params or {}).code or ""
        local chunk, load_err = loadstring(code, "integration_eval")
        if not chunk then
            result = { ok = false, error = tostring(load_err) }
        else
            local ok, value = pcall(chunk)
            result = { ok = ok, result = tostring(value) }
        end
    else
        result = { ok = false, error = "unknown method: " .. tostring(method) }
    end
    send({
        type = "res",
        id = msg.id,
        ok = result.ok ~= false,
        result = result,
    })
end

print("LUACLIENT start")
io.stdout:flush()

while true do
    if not connected then
        if not connecting then
            connecting = true
            if bridge.connect("127.0.0.1", port) == nil then
                connecting = false
                ffi.C.usleep(20000)
            end
        elseif bridge.is_connected() then
            connected = true
            connecting = false
            send({ type = "hello", protocol = 1, mod = "x4corp", version = "test" })
            send({ type = "hb", ticking = true, game_time = os.clock() })
            last_hb = os.clock()
            print("LUACLIENT ready")
            io.stdout:flush()
        else
            local st = bridge.status()
            if not st.connecting and st.last_error ~= "" then
                io.stderr:write("connect failed: " .. tostring(st.last_error) .. "\n")
                os.exit(1)
            end
        end
    else
        bridge.flush()
        local lines = bridge.recv_lines(100)
        for i = 1, #lines do
            local msg, derr = json.decode(lines[i])
            if not msg then
                io.stderr:write("bad json from server: " .. tostring(derr) .. "\n")
            elseif msg.type == "req" then
                handle_request(msg)
            end
        end
        local now = os.clock()
        if now - last_hb >= 0.5 then
            last_hb = now
            send({ type = "hb", ticking = true, game_time = now })
        end
        local st = bridge.status()
        if not st.connected then
            connected = false
            if st.last_error ~= "" then
                io.stderr:write("disconnected: " .. tostring(st.last_error) .. "\n")
            end
        end
    end
    ffi.C.usleep(5000)
end
