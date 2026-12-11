/*
 * x4bridge.so - minimal non-blocking TCP client for the X4 Corp MCP bridge.
 *
 * Build as a LuaJIT 5.1 ABI module.  Do NOT link against libluajit: the
 * lua_* symbols must resolve from the host process (X4 or the luajit
 * executable) so that a second Lua runtime is never pulled into the game.
 *
 * Wire format is NDJSON, but this module only deals in lines; JSON is the
 * caller's business.
 */

#define _GNU_SOURCE

#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#define X4B_MAX_TX (8u * 1024u * 1024u)
#define X4B_MAX_RX (8u * 1024u * 1024u)
#define X4B_CHUNK  (64u * 1024u)

typedef struct {
    int fd;
    int connecting;
    int connected;
    char *tx;
    size_t tx_len;
    size_t tx_cap;
    char *rx;
    size_t rx_len;
    size_t rx_cap;
    char last_error[256];
} x4bridge_state;

static x4bridge_state g_bridge = {
    -1, 0, 0, NULL, 0, 0, NULL, 0, 0, ""
};

static void x4b_set_error(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(g_bridge.last_error, sizeof(g_bridge.last_error), fmt, ap);
    va_end(ap);
}

static void x4b_close_socket(void)
{
    if (g_bridge.fd >= 0) {
        close(g_bridge.fd);
    }
    g_bridge.fd = -1;
    g_bridge.connecting = 0;
    g_bridge.connected = 0;
}

static void x4b_clear_buffers(void)
{
    free(g_bridge.tx);
    free(g_bridge.rx);
    g_bridge.tx = NULL;
    g_bridge.rx = NULL;
    g_bridge.tx_len = g_bridge.tx_cap = 0;
    g_bridge.rx_len = g_bridge.rx_cap = 0;
}

static int x4b_reserve_tx(size_t extra)
{
    size_t need = g_bridge.tx_len + extra;
    size_t cap;
    char *p;

    if (need <= g_bridge.tx_cap) {
        return 1;
    }
    if (need > X4B_MAX_TX) {
        x4b_set_error("tx buffer limit exceeded (%u bytes)", X4B_MAX_TX);
        return 0;
    }
    cap = g_bridge.tx_cap ? g_bridge.tx_cap : X4B_CHUNK;
    while (cap < need) {
        cap *= 2;
    }
    if (cap > X4B_MAX_TX) {
        cap = X4B_MAX_TX;
    }
    p = realloc(g_bridge.tx, cap);
    if (!p) {
        x4b_set_error("out of memory growing tx buffer");
        return 0;
    }
    g_bridge.tx = p;
    g_bridge.tx_cap = cap;
    return 1;
}

static int x4b_reserve_rx(size_t extra)
{
    size_t need = g_bridge.rx_len + extra;
    size_t cap;
    char *p;

    if (need <= g_bridge.rx_cap) {
        return 1;
    }
    if (need > X4B_MAX_RX) {
        x4b_set_error("rx buffer limit exceeded (%u bytes)", X4B_MAX_RX);
        return 0;
    }
    cap = g_bridge.rx_cap ? g_bridge.rx_cap : X4B_CHUNK;
    while (cap < need) {
        cap *= 2;
    }
    if (cap > X4B_MAX_RX) {
        cap = X4B_MAX_RX;
    }
    p = realloc(g_bridge.rx, cap);
    if (!p) {
        x4b_set_error("out of memory growing rx buffer");
        return 0;
    }
    g_bridge.rx = p;
    g_bridge.rx_cap = cap;
    return 1;
}

/* Returns 1 on progress/ok, 0 on EAGAIN, -1 on fatal error. */
static int x4b_flush_internal(void)
{
    size_t off = 0;

    if (!g_bridge.connected) {
        return 0;
    }

    while (off < g_bridge.tx_len) {
        ssize_t n = send(g_bridge.fd, g_bridge.tx + off,
                         g_bridge.tx_len - off, MSG_NOSIGNAL);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n == 0) {
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            break;
        }
        x4b_set_error("send failed: %s", strerror(errno));
        x4b_close_socket();
        return -1;
    }

    if (off > 0) {
        memmove(g_bridge.tx, g_bridge.tx + off, g_bridge.tx_len - off);
        g_bridge.tx_len -= off;
    }
    return 1;
}

/*
 * Complete a pending non-blocking connect.
 * Returns 1 connected, 0 still connecting, -1 failed.
 */
static int x4b_complete_connect(void)
{
    struct pollfd pfd;
    int err = 0;
    socklen_t elen = sizeof(err);
    int rc;

    if (g_bridge.connected) {
        return 1;
    }
    if (!g_bridge.connecting || g_bridge.fd < 0) {
        return -1;
    }

    pfd.fd = g_bridge.fd;
    pfd.events = POLLOUT;
    pfd.revents = 0;
    rc = poll(&pfd, 1, 0);
    if (rc == 0) {
        return 0;
    }
    if (rc < 0) {
        if (errno == EINTR) {
            return 0;
        }
        x4b_set_error("poll failed: %s", strerror(errno));
        x4b_close_socket();
        return -1;
    }

    if (getsockopt(g_bridge.fd, SOL_SOCKET, SO_ERROR, &err, &elen) < 0) {
        x4b_set_error("getsockopt(SO_ERROR) failed: %s", strerror(errno));
        x4b_close_socket();
        return -1;
    }
    if (err != 0) {
        x4b_set_error("connect failed: %s", strerror(err));
        x4b_close_socket();
        return -1;
    }

    g_bridge.connecting = 0;
    g_bridge.connected = 1;
    if (x4b_flush_internal() < 0) {
        return -1;
    }
    return 1;
}

static int x4b_is_connected_internal(void)
{
    int rc;
    if (g_bridge.connected) {
        return 1;
    }
    rc = x4b_complete_connect();
    return rc == 1;
}

static int l_connect(lua_State *L)
{
    const char *host = luaL_checkstring(L, 1);
    int port = (int)luaL_checkinteger(L, 2);
    char portstr[16];
    struct addrinfo hints;
    struct addrinfo *res = NULL;
    struct addrinfo *ai;
    int fd = -1;
    int rc;
    int one = 1;

    if (port <= 0 || port > 65535) {
        return luaL_error(L, "invalid port: %d", port);
    }

    x4b_close_socket();
    x4b_clear_buffers();
    g_bridge.last_error[0] = '\0';

    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    snprintf(portstr, sizeof(portstr), "%d", port);

    rc = getaddrinfo(host, portstr, &hints, &res);
    if (rc != 0) {
        x4b_set_error("getaddrinfo(%s:%d): %s", host, port,
                      gai_strerror(rc));
        lua_pushnil(L);
        lua_pushstring(L, g_bridge.last_error);
        return 2;
    }

    for (ai = res; ai != NULL; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            continue;
        }
        if (fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK) < 0) {
            close(fd);
            fd = -1;
            continue;
        }
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));

        rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc == 0) {
            g_bridge.fd = fd;
            g_bridge.connected = 1;
            break;
        }
        if (errno == EINPROGRESS) {
            g_bridge.fd = fd;
            g_bridge.connecting = 1;
            break;
        }
        x4b_set_error("connect(%s:%d): %s", host, port, strerror(errno));
        close(fd);
        fd = -1;
    }

    freeaddrinfo(res);

    if (g_bridge.fd < 0) {
        if (g_bridge.last_error[0] == '\0') {
            x4b_set_error("connect(%s:%d): no usable address", host, port);
        }
        lua_pushnil(L);
        lua_pushstring(L, g_bridge.last_error);
        return 2;
    }

    lua_pushboolean(L, 1);
    return 1;
}

static int l_is_connected(lua_State *L)
{
    lua_pushboolean(L, x4b_is_connected_internal());
    return 1;
}

static int l_send(lua_State *L)
{
    size_t len;
    const char *line = luaL_checklstring(L, 1, &len);
    size_t extra;
    int add_newline;

    if (g_bridge.fd < 0) {
        x4b_set_error("not connected");
        lua_pushnil(L);
        lua_pushstring(L, g_bridge.last_error);
        return 2;
    }

    add_newline = (len == 0 || line[len - 1] != '\n');
    extra = len + (add_newline ? 1 : 0);

    if (!x4b_reserve_tx(extra)) {
        x4b_close_socket();
        lua_pushnil(L);
        lua_pushstring(L, g_bridge.last_error);
        return 2;
    }

    memcpy(g_bridge.tx + g_bridge.tx_len, line, len);
    g_bridge.tx_len += len;
    if (add_newline) {
        g_bridge.tx[g_bridge.tx_len++] = '\n';
    }

    if (g_bridge.connected && x4b_flush_internal() < 0) {
        lua_pushnil(L);
        lua_pushstring(L, g_bridge.last_error);
        return 2;
    }

    lua_pushboolean(L, 1);
    return 1;
}

static int l_flush(lua_State *L)
{
    int rc = x4b_flush_internal();
    if (rc < 0) {
        lua_pushnil(L);
        lua_pushstring(L, g_bridge.last_error);
        return 2;
    }
    lua_pushboolean(L, rc == 1);
    lua_pushinteger(L, (lua_Integer)g_bridge.tx_len);
    return 2;
}

static int l_recv_lines(lua_State *L)
{
    int max_lines = (int)luaL_optinteger(L, 1, 100);
    int emitted = 0;
    int done = 0;

    if (max_lines <= 0) {
        max_lines = 100;
    }
    if (max_lines > 10000) {
        max_lines = 10000;
    }

    lua_newtable(L);

    if (g_bridge.fd < 0) {
        return 1;
    }

    if (g_bridge.connecting) {
        if (x4b_complete_connect() <= 0) {
            return 1;
        }
    }
    if (!g_bridge.connected) {
        return 1;
    }

    while (!done) {
        ssize_t n;

        if (!x4b_reserve_rx(X4B_CHUNK)) {
            x4b_close_socket();
            break;
        }
        n = recv(g_bridge.fd, g_bridge.rx + g_bridge.rx_len,
                 g_bridge.rx_cap - g_bridge.rx_len, 0);
        if (n > 0) {
            g_bridge.rx_len += (size_t)n;
            if (g_bridge.rx_len == g_bridge.rx_cap &&
                g_bridge.rx_cap >= X4B_MAX_RX) {
                x4b_set_error("rx line exceeds %u bytes", X4B_MAX_RX);
                x4b_close_socket();
                break;
            }
            continue;
        }
        if (n == 0) {
            x4b_set_error("connection closed by peer");
            x4b_close_socket();
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            break;
        }
        x4b_set_error("recv failed: %s", strerror(errno));
        x4b_close_socket();
        break;
    }

    /* Extract complete lines, keeping any partial tail in the buffer. */
    {
        size_t start = 0;
        size_t i;
        size_t consumed = 0;

        for (i = 0; i < g_bridge.rx_len && emitted < max_lines; i++) {
            if (g_bridge.rx[i] != '\n') {
                continue;
            }
            {
                size_t linelen = i - start;
                if (linelen > 0 && g_bridge.rx[start + linelen - 1] == '\r') {
                    linelen--;
                }
                lua_pushlstring(L, g_bridge.rx + start, linelen);
                lua_rawseti(L, -2, ++emitted);
            }
            start = i + 1;
            consumed = start;
        }

        if (consumed > 0) {
            memmove(g_bridge.rx, g_bridge.rx + consumed,
                    g_bridge.rx_len - consumed);
            g_bridge.rx_len -= consumed;
        }
    }

    return 1;
}

static int l_close(lua_State *L)
{
    x4b_close_socket();
    x4b_clear_buffers();
    g_bridge.last_error[0] = '\0';
    lua_pushboolean(L, 1);
    return 1;
}

static int l_status(lua_State *L)
{
    int connected = g_bridge.connected;

    /* Do not silently complete the connect here: status is a snapshot. */
    lua_createtable(L, 0, 5);
    lua_pushboolean(L, connected);
    lua_setfield(L, -2, "connected");
    lua_pushboolean(L, g_bridge.connecting);
    lua_setfield(L, -2, "connecting");
    lua_pushinteger(L, (lua_Integer)g_bridge.tx_len);
    lua_setfield(L, -2, "tx_queued");
    lua_pushinteger(L, (lua_Integer)g_bridge.rx_len);
    lua_setfield(L, -2, "rx_buffered");
    lua_pushstring(L, g_bridge.last_error);
    lua_setfield(L, -2, "last_error");
    return 1;
}

static const luaL_Reg x4bridge_funcs[] = {
    { "connect",      l_connect },
    { "is_connected", l_is_connected },
    { "send",         l_send },
    { "flush",        l_flush },
    { "recv_lines",   l_recv_lines },
    { "close",        l_close },
    { "status",       l_status },
    { NULL, NULL }
};

int luaopen_x4bridge(lua_State *L)
{
    luaL_register(L, "x4bridge", x4bridge_funcs);
    return 1;
}
