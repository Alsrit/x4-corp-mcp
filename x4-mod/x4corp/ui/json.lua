-- Compact, dependency-free JSON encode/decode for the X4 Corp MCP UI addon.
-- Pure Lua 5.1 / LuaJIT compatible. Exposes X4CorpJSON globally because each
-- file listed in ui.xml is loaded as its own chunk.

local M = {}

local MAX_DEPTH = 64
local MAX_ITEMS = 20000
local NULL_TEXT = "null"

local function quote(s)
    local out = { '"' }
    local i = 1
    while i <= #s do
        local c = s:sub(i, i)
        local b = s:byte(i)
        if c == '"' then
            out[#out + 1] = '\\"'
        elseif c == "\\" then
            out[#out + 1] = "\\\\"
        elseif c == "\n" then
            out[#out + 1] = "\\n"
        elseif c == "\r" then
            out[#out + 1] = "\\r"
        elseif c == "\t" then
            out[#out + 1] = "\\t"
        elseif c == "\b" then
            out[#out + 1] = "\\b"
        elseif c == "\f" then
            out[#out + 1] = "\\f"
        elseif b < 0x20 then
            out[#out + 1] = string.format("\\u%04x", b)
        else
            out[#out + 1] = c
        end
        i = i + 1
    end
    out[#out + 1] = '"'
    return table.concat(out)
end

local function is_array(t)
    local mt = getmetatable(t)
    if mt and mt.__jsontype == "array" then
        return true
    end
    if mt and mt.__jsontype == "object" then
        return false
    end
    local n = #t
    if n == 0 then
        return false
    end
    local count = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then
            return false
        end
        count = count + 1
    end
    return count == n
end

local function encode_unsafe(value)
    local out = {}
    local seen = {}
    local depth = 0

    local function add(s)
        out[#out + 1] = s
    end

    local enc

    local function enc_string(s)
        add(quote(s))
    end

    local function enc_table(t)
        if seen[t] then
            error("json.encode: cycle detected")
        end
        if depth >= MAX_DEPTH then
            error("json.encode: max depth exceeded")
        end
        seen[t] = true
        depth = depth + 1

        if is_array(t) then
            add("[")
            local n = #t
            if n > MAX_ITEMS then
                n = MAX_ITEMS
            end
            for i = 1, n do
                if i > 1 then add(",") end
                enc(t[i])
            end
            add("]")
        else
            add("{")
            local keys = {}
            local count = 0
            for k in pairs(t) do
                local kt = type(k)
                if kt ~= "string" and kt ~= "number" then
                    error("json.encode: unsupported key type " .. kt)
                end
                keys[#keys + 1] = k
                count = count + 1
                if count > MAX_ITEMS then
                    error("json.encode: too many keys")
                end
            end
            table.sort(keys, function(a, b)
                return tostring(a) < tostring(b)
            end)
            for i = 1, #keys do
                if i > 1 then add(",") end
                enc_string(tostring(keys[i]))
                add(":")
                enc(t[keys[i]])
            end
            add("}")
        end

        depth = depth - 1
        seen[t] = nil
    end

    enc = function(v)
        local tv = type(v)
        if v == nil then
            add(NULL_TEXT)
        elseif tv == "boolean" then
            add(v and "true" or "false")
        elseif tv == "number" then
            if v ~= v or v == math.huge or v == -math.huge then
                add(NULL_TEXT)
            elseif v % 1 == 0 and math.abs(v) < 1e15 then
                add(string.format("%.0f", v))
            else
                add(string.format("%.14g", v))
            end
        elseif tv == "string" then
            enc_string(v)
        elseif tv == "table" then
            enc_table(v)
        elseif tv == "cdata" then
            local s = tostring(v):gsub("ULL$", ""):gsub("LL$", "")
            if s:match("^%-?%d+$") then
                if #s > 15 then
                    enc_string(s)
                else
                    enc(tonumber(s))
                end
            else
                enc_string(s)
            end
        else
            add(NULL_TEXT)
        end
    end

    enc(value)
    return table.concat(out)
end

function M.encode(value)
    local ok, result = pcall(encode_unsafe, value)
    if not ok then
        return nil, tostring(result)
    end
    return result
end

-- Marks a table as an array (useful for empty arrays).
function M.array(t)
    t = t or {}
    return setmetatable(t, { __jsontype = "array" })
end

function M.object(t)
    t = t or {}
    return setmetatable(t, { __jsontype = "object" })
end

local function utf8_char(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40),
                           0x80 + (cp % 0x40))
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
                           0x80 + (math.floor(cp / 0x40) % 0x40),
                           0x80 + (cp % 0x40))
    end
    return string.char(0xF0 + math.floor(cp / 0x40000),
                       0x80 + (math.floor(cp / 0x1000) % 0x40),
                       0x80 + (math.floor(cp / 0x40) % 0x40),
                       0x80 + (cp % 0x40))
end

local function decode_unsafe(text)
    local pos = 1
    local len = #text

    local function fail(msg)
        error(string.format("json.decode: %s at byte %d", msg, pos))
    end

    local function skip_ws()
        while pos <= len do
            local b = text:byte(pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parse_value

    local function parse_string()
        -- assumes text:byte(pos) == '"'
        pos = pos + 1
        local parts = {}
        local start = pos
        while pos <= len do
            local b = text:byte(pos)
            if b == 34 then -- closing quote
                if pos > start then
                    parts[#parts + 1] = text:sub(start, pos - 1)
                end
                pos = pos + 1
                return table.concat(parts)
            elseif b == 92 then -- backslash
                if pos > start then
                    parts[#parts + 1] = text:sub(start, pos - 1)
                end
                pos = pos + 1
                local e = text:sub(pos, pos)
                if e == '"' or e == "\\" or e == "/" then
                    parts[#parts + 1] = e
                    pos = pos + 1
                elseif e == "b" then
                    parts[#parts + 1] = "\b"; pos = pos + 1
                elseif e == "f" then
                    parts[#parts + 1] = "\f"; pos = pos + 1
                elseif e == "n" then
                    parts[#parts + 1] = "\n"; pos = pos + 1
                elseif e == "r" then
                    parts[#parts + 1] = "\r"; pos = pos + 1
                elseif e == "t" then
                    parts[#parts + 1] = "\t"; pos = pos + 1
                elseif e == "u" then
                    local hex = text:sub(pos + 1, pos + 4)
                    if #hex ~= 4 or hex:match("^[0-9a-fA-F]+$") == nil then
                        fail("bad unicode escape")
                    end
                    local cp = tonumber(hex, 16)
                    pos = pos + 5
                    if cp >= 0xD800 and cp <= 0xDBFF then
                        -- surrogate pair
                        if text:sub(pos, pos + 1) ~= "\\u" then
                            fail("unpaired high surrogate")
                        end
                        local lowhex = text:sub(pos + 2, pos + 5)
                        if #lowhex ~= 4 or lowhex:match("^[0-9a-fA-F]+$") == nil then
                            fail("bad low surrogate")
                        end
                        local low = tonumber(lowhex, 16)
                        if low < 0xDC00 or low > 0xDFFF then
                            fail("bad low surrogate")
                        end
                        pos = pos + 6
                        cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
                    elseif cp >= 0xDC00 and cp <= 0xDFFF then
                        fail("unpaired low surrogate")
                    end
                    parts[#parts + 1] = utf8_char(cp)
                else
                    fail("bad escape")
                end
                start = pos
            elseif b < 0x20 then
                fail("control character in string")
            else
                pos = pos + 1
            end
        end
        fail("unterminated string")
    end

    local function parse_number()
        local rest = text:sub(pos)
        local numstr = rest:match("^-?%d+%.?%d*[eE]?[+-]?%d*")
        if not numstr or numstr == "" then
            fail("bad number")
        end
        -- Reject malformed forms such as "1." / "1e" unless tonumber accepts.
        local n = tonumber(numstr)
        if not n then
            fail("bad number")
        end
        pos = pos + #numstr
        return n
    end

    local function parse_array(depth)
        pos = pos + 1
        local result = M.array({})
        skip_ws()
        if text:sub(pos, pos) == "]" then
            pos = pos + 1
            return result
        end
        while true do
            result[#result + 1] = parse_value(depth + 1)
            skip_ws()
            local c = text:sub(pos, pos)
            if c == "," then
                pos = pos + 1
                skip_ws()
            elseif c == "]" then
                pos = pos + 1
                return result
            else
                fail("expected ',' or ']'")
            end
        end
    end

    local function parse_object(depth)
        pos = pos + 1
        local result = M.object({})
        skip_ws()
        if text:sub(pos, pos) == "}" then
            pos = pos + 1
            return result
        end
        while true do
            skip_ws()
            if text:sub(pos, pos) ~= '"' then
                fail("expected object key")
            end
            local key = parse_string()
            skip_ws()
            if text:sub(pos, pos) ~= ":" then
                fail("expected ':'")
            end
            pos = pos + 1
            skip_ws()
            result[key] = parse_value(depth + 1)
            skip_ws()
            local c = text:sub(pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "}" then
                pos = pos + 1
                return result
            else
                fail("expected ',' or '}'")
            end
        end
    end

    parse_value = function(depth)
        if depth > MAX_DEPTH then
            fail("max depth exceeded")
        end
        skip_ws()
        if pos > len then
            fail("unexpected end of input")
        end
        local c = text:sub(pos, pos)
        if c == '"' then
            return parse_string()
        elseif c == "{" then
            return parse_object(depth)
        elseif c == "[" then
            return parse_array(depth)
        elseif c == "t" then
            if text:sub(pos, pos + 3) == "true" then
                pos = pos + 4
                return true
            end
            fail("bad literal")
        elseif c == "f" then
            if text:sub(pos, pos + 4) == "false" then
                pos = pos + 5
                return false
            end
            fail("bad literal")
        elseif c == "n" then
            if text:sub(pos, pos + 3) == "null" then
                pos = pos + 4
                return nil
            end
            fail("bad literal")
        else
            return parse_number()
        end
    end

    local result = parse_value(0)
    skip_ws()
    if pos <= len then
        fail("trailing data")
    end
    return result
end

function M.decode(text)
    if type(text) ~= "string" then
        return nil, "json.decode: expected string"
    end
    if #text == 0 then
        return nil, "json.decode: empty input"
    end
    local ok, result = pcall(decode_unsafe, text)
    if not ok then
        return nil, tostring(result)
    end
    return result
end

_G.X4CorpJSON = M
return M
