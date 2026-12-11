-- Standalone test for x4bridge.so.
--
-- Uses LuaJIT FFI to run a real local TCP server in the same process, then
-- exercises the native module against it. Run with: luajit test_luajit.lua

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef unsigned int socklen_t;
typedef unsigned int in_addr_t;
typedef unsigned short sa_family_t;

struct in_addr { in_addr_t s_addr; };
struct sockaddr { sa_family_t sa_family; char sa_data[14]; };
struct sockaddr_in {
    sa_family_t sin_family;
    unsigned short sin_port;
    struct in_addr sin_addr;
    unsigned char sin_zero[8];
};
struct pollfd { int fd; short events; short revents; };

int socket(int domain, int type, int protocol);
int setsockopt(int sockfd, int level, int optname, const void *optval, socklen_t optlen);
int bind(int sockfd, const struct sockaddr *addr, socklen_t addrlen);
int listen(int sockfd, int backlog);
int accept(int sockfd, struct sockaddr *addr, socklen_t *addrlen);
int getsockname(int sockfd, struct sockaddr *addr, socklen_t *addrlen);
long recv(int sockfd, void *buf, unsigned long len, int flags);
long send(int sockfd, const void *buf, unsigned long len, int flags);
int close(int fd);
int fcntl(int fd, int cmd, int arg);
int poll(struct pollfd *fds, unsigned long nfds, int timeout);
unsigned short htons(unsigned short hostshort);
unsigned short ntohs(unsigned short netshort);
unsigned int htonl(unsigned int hostlong);
int usleep(unsigned int usec);
]]

local C = ffi.C

local AF_INET, SOCK_STREAM = 2, 1
local SOL_SOCKET, SO_REUSEADDR = 1, 2
local F_GETFL, F_SETFL, O_NONBLOCK = 3, 4, 0x800
local POLLIN, MSG_NOSIGNAL = 0x1, 0x4000

local function set_nonblock(fd)
    local flags = C.fcntl(fd, F_GETFL, 0)
    assert(C.fcntl(fd, F_SETFL, bit.bor(flags, O_NONBLOCK)) == 0, "fcntl failed")
end

local Server = {}
Server.__index = Server

function Server.new()
    local self = setmetatable({
        fd = -1,
        conn = -1,
        port = 0,
        inbuf = "",
        outbuf = "",
        close_after_flush = false,
        accepted = 0,
    }, Server)

    self.fd = C.socket(AF_INET, SOCK_STREAM, 0)
    assert(self.fd >= 0, "socket failed")

    local one = ffi.new("int[1]", 1)
    assert(C.setsockopt(self.fd, SOL_SOCKET, SO_REUSEADDR, one, 4) == 0,
           "setsockopt failed")

    local addr = ffi.new("struct sockaddr_in")
    addr.sin_family = AF_INET
    addr.sin_port = 0
    addr.sin_addr.s_addr = C.htonl(0x7f000001) -- 127.0.0.1

    assert(C.bind(self.fd, ffi.cast("struct sockaddr*", addr), ffi.sizeof(addr)) == 0,
           "bind failed")
    assert(C.listen(self.fd, 8) == 0, "listen failed")

    local alen = ffi.new("socklen_t[1]", ffi.sizeof(addr))
    assert(C.getsockname(self.fd, ffi.cast("struct sockaddr*", addr), alen) == 0,
           "getsockname failed")
    self.port = C.ntohs(addr.sin_port)
    assert(self.port > 0, "bad port")

    set_nonblock(self.fd)
    return self
end

function Server:drop_conn()
    if self.conn >= 0 then
        C.close(self.conn)
    end
    self.conn = -1
    self.inbuf = ""
    self.outbuf = ""
    self.close_after_flush = false
end

function Server:accept()
    if self.conn >= 0 then return end
    local fd = C.accept(self.fd, nil, nil)
    if fd >= 0 then
        self.conn = fd
        self.accepted = self.accepted + 1
        set_nonblock(fd)
    end
end

function Server:flush()
    while self.conn >= 0 and #self.outbuf > 0 do
        local n = tonumber(C.send(self.conn, self.outbuf, #self.outbuf, MSG_NOSIGNAL))
        if n and n > 0 then
            self.outbuf = self.outbuf:sub(n + 1)
        elseif n < 0 then
            local err = ffi.errno()
            if err == 11 or err == 4 then -- EAGAIN / EINTR
                return
            end
            self:drop_conn()
            return
        else
            self:drop_conn()
            return
        end
    end
    if self.conn >= 0 and self.close_after_flush and #self.outbuf == 0 then
        self:drop_conn()
    end
end

function Server:handle_line(line)
    if line == "ping" then
        self.outbuf = self.outbuf .. "pong\n"
    elseif line == "close" then
        self.outbuf = self.outbuf .. "bye\n"
        self.close_after_flush = true
    elseif line:sub(1, 5) == "echo:" then
        self.outbuf = self.outbuf .. line:sub(6) .. "\n"
    elseif line:sub(1, 6) == "multi:" then
        local n = tonumber(line:sub(7)) or 0
        for i = 1, n do
            self.outbuf = self.outbuf .. "line-" .. i .. "\n"
        end
    elseif line:sub(1, 6) == "burst:" then
        local n = tonumber(line:sub(7)) or 0
        for i = 1, n do
            self.outbuf = self.outbuf .. string.rep("x", 2048) .. i .. "\n"
        end
    else
        self.outbuf = self.outbuf .. "ack:" .. line .. "\n"
    end
end

function Server:pump()
    self:accept()
    if self.conn < 0 then return end

    local pfd = ffi.new("struct pollfd[1]")
    pfd[0].fd = self.conn
    pfd[0].events = POLLIN
    pfd[0].revents = 0

    local rc = C.poll(pfd, 1, 0)
    if rc > 0 and bit.band(pfd[0].revents, POLLIN) ~= 0 then
        local buf = ffi.new("char[?]", 65536)
        while true do
            local n = tonumber(C.recv(self.conn, buf, 65536, 0))
            if n and n > 0 then
                self.inbuf = self.inbuf .. ffi.string(buf, n)
            elseif n == 0 then
                self:drop_conn()
                break
            else
                local err = ffi.errno()
                if err == 11 or err == 4 then -- EAGAIN / EINTR
                    break
                end
                self:drop_conn()
                break
            end
        end
    elseif rc > 0 and bit.band(pfd[0].revents, 0x10) ~= 0 then -- POLLHUP
        self:drop_conn()
    end

    if self.conn < 0 then return end

    while true do
        local pos = self.inbuf:find("\n", 1, true)
        if not pos then break end
        local line = self.inbuf:sub(1, pos - 1):gsub("\r$", "")
        self.inbuf = self.inbuf:sub(pos + 1)
        self:handle_line(line)
    end

    self:flush()
end

function Server:close()
    self:drop_conn()
    if self.fd >= 0 then
        C.close(self.fd)
        self.fd = -1
    end
end

local function now()
    return os.clock()
end

local function pump_until(server, predicate, timeout_ms)
    local deadline = now() + (timeout_ms or 3000) / 1000
    repeat
        server:pump()
        if predicate() then return true end
        C.usleep(500)
    until now() >= deadline
    server:pump()
    return predicate()
end

local function drain(bridge, server, want, timeout_ms)
    local got = {}
    local ok = pump_until(server, function()
        local lines = bridge.recv_lines(100)
        for i = 1, #lines do got[#got + 1] = lines[i] end
        return #got >= want
    end, timeout_ms)
    return ok, got
end

local function fail(msg)
    io.stderr:write("FAIL: " .. msg .. "\n")
    os.exit(1)
end

local function check(cond, msg)
    if not cond then fail(msg) end
end

-- Load the module the same way X4 will: package.loadlib, no linked LuaJIT.
local here = (arg and arg[0] and arg[0]:match("^(.*)[/\\]")) or "."
local loader, loaderr = package.loadlib(here .. "/x4bridge.so", "luaopen_x4bridge")
if not loader then fail("loadlib: " .. tostring(loaderr)) end
local ok, bridge = pcall(loader)
check(ok, "luaopen_x4bridge failed: " .. tostring(bridge))
check(type(bridge) == "table", "luaopen must return a table")

for _, name in ipairs({ "connect", "is_connected", "send", "flush",
                        "recv_lines", "close", "status" }) do
    check(type(bridge[name]) == "function", "missing method: " .. name)
end

local server = Server.new()

local cok, cerr = bridge.connect("127.0.0.1", server.port)
check(cok, "connect: " .. tostring(cerr))

-- Status right after connect may still be connecting.
local st = bridge.status()
check(st.connecting or st.connected, "status must report connecting or connected")

check(pump_until(server, function() return bridge.is_connected() end, 3000),
      "non-blocking connect did not complete")
st = bridge.status()
check(st.connected == true, "status.connected must be true")
check(st.connecting == false, "status.connecting must be false")

-- ping/pong
check(bridge.send("ping"), "send ping failed")
local okp, lines = drain(bridge, server, 1, 3000)
check(okp, "no pong")
check(lines[1] == "pong", "expected pong, got " .. tostring(lines[1]))

-- two queued lines preserve order
check(bridge.send("echo:one"), "send one failed")
check(bridge.send("echo:two"), "send two failed")
local ok2, two = drain(bridge, server, 2, 3000)
check(ok2 and #two >= 2, "no echo responses")
check(two[1] == "one" and two[2] == "two", "order broken: " ..
      tostring(two[1]) .. "," .. tostring(two[2]))

-- recv_lines(max) must leave the remainder buffered
check(bridge.send("multi:25"), "send multi failed")
pump_until(server, function() return #server.outbuf == 0 end, 3000)
local first = {}
local got_first = pump_until(server, function()
    first = bridge.recv_lines(10)
    return #first > 0
end, 3000)
check(got_first and #first == 10, "first recv_lines(10) should return 10, got " ..
      tostring(#first))
local second = bridge.recv_lines(10)
local third = bridge.recv_lines(10)
check(#second == 10 and #third == 5, "recv_lines remainder broken: " ..
      tostring(#second) .. "/" .. tostring(#third))

-- large burst split across reads
check(bridge.send("burst:200"), "send burst failed")
local okb, burst = drain(bridge, server, 200, 5000)
check(okb and #burst == 200, "burst lines lost: " .. tostring(#burst))

-- a server-side close must be detected
check(bridge.send("close"), "send close failed")
local okc, bye = drain(bridge, server, 1, 3000)
check(okc and bye[1] == "bye", "no bye")
pump_until(server, function()
    bridge.recv_lines(10)
    return not bridge.status().connected
end, 3000)
st = bridge.status()
check(st.connected == false, "peer close not detected")
check(st.last_error:find("closed") ~= nil, "last_error should mention close, got: " ..
      tostring(st.last_error))

-- reconnect after peer close
local rok, rerr = bridge.connect("127.0.0.1", server.port)
check(rok, "reconnect: " .. tostring(rerr))
check(pump_until(server, function() return bridge.is_connected() end, 3000),
      "reconnect did not complete")
check(bridge.send("ping"), "send after reconnect failed")
local okr, rpong = drain(bridge, server, 1, 3000)
check(okr and rpong[1] == "pong", "no pong after reconnect")

-- close() must reset state and buffers
bridge.close()
st = bridge.status()
check(st.connected == false and st.connecting == false, "close() did not reset")
check(st.tx_queued == 0 and st.rx_buffered == 0, "close() did not clear buffers")

server:close()

print("OK: x4bridge.so passed all luajit tests")
