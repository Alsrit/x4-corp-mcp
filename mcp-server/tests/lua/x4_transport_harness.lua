-- Loads the real UI modules (json/state/transport) outside X4 with a small
-- fake engine surface, then ticks the transport against the Python server.
--
-- usage: luajit x4_transport_harness.lua <port> <so> <json.lua> <state.lua> <transport.lua> <seconds>

local ffi = require("ffi")
ffi.cdef[[ int usleep(unsigned int usec); ]]

local port = tonumber((assert(arg[1], "port")))
local so_path = assert(arg[2], "so")
local json_path = assert(arg[3], "json")
local state_path = assert(arg[4], "state")
local transport_path = assert(arg[5], "transport")
local seconds = tonumber(arg[6] or "8")

local json = dofile(json_path)
_G.X4CorpJSON = json

local fake_time = 0

-- Deterministic fake engine surface.
_G.GetCurRealTime = function() return fake_time end
_G.GetCurrentGameTime = function() return 42.5 end
_G.GetPlayerID = function() return "0x00000000000000ff" end
_G.GetPlayerName = function() return "TransportTest" end
_G.GetPlayerFactionName = function() return "player" end
_G.GetPlayerMoney = function() return 777000 end
_G.GetComponentData = function(id, field)
    return ({
        name = "Test Ship",
        class = "ship",
        owner = "0x1",
        sector = "0x2",
        commander = "0x0",
    })[field]
end
_G.GetSectors = function() return { "0x10", "0x11" } end
_G.RegisterEvent = function() end
_G.UnregisterEvent = function() end
_G.SetScript = function() end
_G.RemoveScript = function() end

local state = dofile(state_path)
local transport = dofile(transport_path)

transport.start({ port = port, bridge_path = so_path, heartbeat_interval = 0.4 })
transport.on_event(nil, "game_loaded")
transport.on_event(nil, "trade_completed|ore|old|old")
transport.on_event(nil, "trade_completed|ore||ABC-123|4|15.5|0|1")
transport.on_event(nil, "object_destroyed|12345")

print("TRANSPORT start")
io.stdout:flush()

local elapsed = 0
while elapsed < seconds do
    fake_time = fake_time + 0.05
    transport.tick(0.05)
    elapsed = elapsed + 0.05
    ffi.C.usleep(50000)
end
print("TRANSPORT done")
io.stdout:flush()
