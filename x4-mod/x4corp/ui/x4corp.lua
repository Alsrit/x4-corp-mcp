-- Entry point listed last in ui.xml. All other modules have already executed
-- and exposed their namespaces on _G.

local Transport = rawget(_G, "X4CorpTransport")
local State = rawget(_G, "X4CorpState")
local JSON = rawget(_G, "X4CorpJSON")

_G.X4Corp = {
    version = "0.1.0",
    transport = Transport,
    state = State,
    json = JSON,
}

if type(Transport) ~= "table" or type(Transport.start) ~= "function" then
    print("[x4corp] transport module missing; bridge not started")
    return
end

Transport.start({
    host = "127.0.0.1",
    port = 8765,
})
