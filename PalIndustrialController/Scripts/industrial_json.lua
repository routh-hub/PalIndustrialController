-- Pure Lua 5.4 RFC 8259 JSON codec & value sanitizer for PalIndustrialController.
-- Zero coroutines, zero external libraries, zero global mutations, never uses load/loadstring.

local M = {}

local DEFAULT_MAX_DEPTH = 16
local DEFAULT_MAX_BYTES = 65536

local ESCAPE_MAP = {
    ['"']  = '\\"',
    ['\\'] = '\\\\',
    ['\b'] = '\\b',
    ['\f'] = '\\f',
    ['\n'] = '\\n',
    ['\r'] = '\\r',
    ['\t'] = '\\t',
}

local UNESCAPE_MAP = {
    ['"']  = '"',
    ['\\'] = '\\',
    ['/']  = '/',
    ['b']  = '\b',
    ['f']  = '\f',
    ['n']  = '\n',
    ['r']  = '\r',
    ['t']  = '\t',
}

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function resolvePositiveInt(val, defaultVal, allowZero)
    if not isFiniteNumber(val) then
        return defaultVal
    end
    local n = math.floor(val)
    if allowZero then
        if n < 0 then return defaultVal end
    else
        if n < 1 then return defaultVal end
    end
    return n
end

local function escapeChar(ch)
    local mapped = ESCAPE_MAP[ch]
    if mapped then
        return mapped
    end
    return string.format("\\u%04x", string.byte(ch))
end

local function encodeString(s)
    return '"' .. s:gsub('[\0-\31\\"]', escapeChar) .. '"'
end

local function encodeNumber(n)
    if n == 0 then
        return "0"
    end
    if math.type(n) == "integer" then
        return tostring(n)
    end
    local s = tostring(n)
    if tonumber(s) == n then
        return s
    end
    return string.format("%.17g", n)
end

-- Pure Lua UTF-8 encoder for a Unicode scalar value (0x0000..0x10FFFF).
local function codepointToUtf8(cp)
    if cp <= 0x7F then
        return string.char(cp)
    elseif cp <= 0x7FF then
        local b1 = 0xC0 + (cp // 0x40)
        local b2 = 0x80 + (cp % 0x40)
        return string.char(b1, b2)
    elseif cp <= 0xFFFF then
        local b1 = 0xE0 + (cp // 0x1000)
        local b2 = 0x80 + ((cp // 0x40) % 0x40)
        local b3 = 0x80 + (cp % 0x40)
        return string.char(b1, b2, b3)
    elseif cp <= 0x10FFFF then
        local b1 = 0xF0 + (cp // 0x40000)
        local b2 = 0x80 + ((cp // 0x1000) % 0x40)
        local b3 = 0x80 + ((cp // 0x40) % 0x40)
        local b4 = 0x80 + (cp % 0x40)
        return string.char(b1, b2, b3, b4)
    end
    return nil
end

local function sanitizeRecursive(value, depth, maxDepth, visiting)
    local t = type(value)
    if t == "nil" or t == "boolean" or t == "string" then
        return value
    elseif t == "number" then
        if isFiniteNumber(value) then
            return value
        end
        return nil
    elseif t ~= "table" then
        -- Strip function, userdata, thread cleanly.
        return nil
    end

    if visiting[value] then
        return nil
    end
    local nextDepth = depth + 1
    if nextDepth > maxDepth then
        return nil
    end

    visiting[value] = true
    local copy = {}
    for k, v in next, value do
        local kt = type(k)
        local cleanKey = nil
        if kt == "string" then
            cleanKey = k
        elseif kt == "number" and isFiniteNumber(k) then
            local intKey = math.tointeger(k)
            if intKey ~= nil then
                cleanKey = intKey
            else
                local strKey = tostring(k)
                if rawget(value, strKey) == nil and copy[strKey] == nil then
                    cleanKey = strKey
                end
            end
        end

        if cleanKey ~= nil then
            local cleanVal = sanitizeRecursive(v, nextDepth, maxDepth, visiting)
            if cleanVal ~= nil then
                copy[cleanKey] = cleanVal
            end
        end
    end
    visiting[value] = nil
    return copy
end

function M.sanitize(value, opts)
    local maxDepth = DEFAULT_MAX_DEPTH
    if type(opts) == "table" and opts.maxDepth ~= nil then
        maxDepth = resolvePositiveInt(opts.maxDepth, DEFAULT_MAX_DEPTH, true)
    end
    return sanitizeRecursive(value, 0, maxDepth, {})
end

local function appendPiece(state, s)
    local newBytes = state.bytes + #s
    if newBytes > state.maxBytes then
        return false, "max_bytes_exceeded"
    end
    state.bytes = newBytes
    state.buf[#state.buf + 1] = s
    return true
end

local function isArrayTable(tbl, emptyAsArray)
    local count = 0
    local maxIndex = 0
    local allPosInt = true
    for k in next, tbl do
        count = count + 1
        if allPosInt then
            if type(k) == "number" and math.type(k) == "integer" and k >= 1 then
                if k > maxIndex then
                    maxIndex = k
                end
            else
                allPosInt = false
            end
        end
    end
    if count == 0 then
        if emptyAsArray then
            return true, 0
        end
        local mt = getmetatable(tbl)
        if type(mt) == "table" and rawget(mt, "__isArray") == true then
            return true, 0
        end
        return false, 0
    end
    if allPosInt and maxIndex == count then
        return true, count
    end
    return false, count
end

local function compareObjectEntries(a, b)
    return a.keyStr < b.keyStr
end

local function encodeValue(value, depth, state)
    local t = type(value)
    if t == "nil" then
        return appendPiece(state, "null")
    elseif t == "boolean" then
        return appendPiece(state, value and "true" or "false")
    elseif t == "number" then
        if not isFiniteNumber(value) then
            return false, "non_finite_number"
        end
        return appendPiece(state, encodeNumber(value))
    elseif t == "string" then
        return appendPiece(state, encodeString(value))
    elseif t ~= "table" then
        return false, "unsupported_type"
    end

    if state.visiting[value] then
        return false, "cycle_detected"
    end
    local nextDepth = depth + 1
    if nextDepth > state.maxDepth then
        return false, "max_depth_exceeded"
    end

    state.visiting[value] = true

    local isArr, count = isArrayTable(value, state.emptyAsArray)
    if isArr then
        local ok, err = appendPiece(state, "[")
        if not ok then
            state.visiting[value] = nil
            return false, err
        end
        for i = 1, count do
            if i > 1 then
                ok, err = appendPiece(state, ",")
                if not ok then
                    state.visiting[value] = nil
                    return false, err
                end
            end
            ok, err = encodeValue(rawget(value, i), nextDepth, state)
            if not ok then
                state.visiting[value] = nil
                return false, err
            end
        end
        state.visiting[value] = nil
        return appendPiece(state, "]")
    end

    local entries = {}
    local seenKeys = {}
    for k, v in next, value do
        local kt = type(k)
        local keyStr
        if kt == "string" then
            keyStr = k
        elseif kt == "number" then
            if not isFiniteNumber(k) then
                state.visiting[value] = nil
                return false, "non_finite_number"
            end
            keyStr = encodeNumber(k)
        else
            state.visiting[value] = nil
            return false, "unsupported_key_type"
        end

        if seenKeys[keyStr] then
            state.visiting[value] = nil
            return false, "duplicate_object_key"
        end
        seenKeys[keyStr] = true
        entries[#entries + 1] = { keyStr = keyStr, val = v }
    end

    if state.sortKeys and #entries > 1 then
        table.sort(entries, compareObjectEntries)
    end

    local ok, err = appendPiece(state, "{")
    if not ok then
        state.visiting[value] = nil
        return false, err
    end
    for i = 1, #entries do
        if i > 1 then
            ok, err = appendPiece(state, ",")
            if not ok then
                state.visiting[value] = nil
                return false, err
            end
        end
        local entry = entries[i]
        ok, err = appendPiece(state, encodeString(entry.keyStr) .. ":")
        if not ok then
            state.visiting[value] = nil
            return false, err
        end
        ok, err = encodeValue(entry.val, nextDepth, state)
        if not ok then
            state.visiting[value] = nil
            return false, err
        end
    end
    state.visiting[value] = nil
    return appendPiece(state, "}")
end

function M.encode(value, opts)
    local maxDepth = DEFAULT_MAX_DEPTH
    local maxBytes = DEFAULT_MAX_BYTES
    local sortKeys = true
    local doSanitize = false
    local emptyAsArray = false

    if type(opts) == "table" then
        if opts.maxDepth ~= nil then
            maxDepth = resolvePositiveInt(opts.maxDepth, DEFAULT_MAX_DEPTH, true)
        end
        if opts.maxBytes ~= nil then
            maxBytes = resolvePositiveInt(opts.maxBytes, DEFAULT_MAX_BYTES, false)
        end
        if opts.sortKeys == false then
            sortKeys = false
        end
        if opts.sanitize == true then
            doSanitize = true
        end
        if opts.emptyAsArray == true then
            emptyAsArray = true
        end
    end

    if doSanitize then
        value = M.sanitize(value, { maxDepth = maxDepth })
    end

    local state = {
        buf = {},
        bytes = 0,
        maxDepth = maxDepth,
        maxBytes = maxBytes,
        sortKeys = sortKeys,
        emptyAsArray = emptyAsArray,
        visiting = {},
    }

    local ok, err = encodeValue(value, 0, state)
    if not ok then
        return nil, err
    end
    return table.concat(state.buf), nil
end

-- Strict RFC 8259 recursive-descent decoder.

local function skipWs(str, pos, len)
    while pos <= len do
        local b = string.byte(str, pos)
        if b == 32 or b == 9 or b == 10 or b == 13 then
            pos = pos + 1
        else
            break
        end
    end
    return pos
end

local function parseHex4(str, pos, len)
    if pos + 3 > len then
        return nil
    end
    local hex = str:sub(pos, pos + 3)
    if not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
        return nil
    end
    return tonumber(hex, 16)
end

local function parseString(str, pos, len)
    -- pos points at opening '"'
    pos = pos + 1
    local parts = {}
    local chunkStart = pos

    while pos <= len do
        local b = string.byte(str, pos)
        if b == 34 then -- '"'
            if pos > chunkStart then
                parts[#parts + 1] = str:sub(chunkStart, pos - 1)
            end
            return true, table.concat(parts), pos + 1
        elseif b == 92 then -- '\'
            if pos > chunkStart then
                parts[#parts + 1] = str:sub(chunkStart, pos - 1)
            end
            pos = pos + 1
            if pos > len then
                return false, "unterminated_string", pos
            end
            local esc = str:sub(pos, pos)
            local simple = UNESCAPE_MAP[esc]
            if simple then
                parts[#parts + 1] = simple
                pos = pos + 1
                chunkStart = pos
            elseif esc == "u" then
                local code = parseHex4(str, pos + 1, len)
                if not code then
                    return false, "invalid_unicode_escape", pos
                end
                pos = pos + 5
                local cp
                if code >= 0xD800 and code <= 0xDBFF then
                    -- High surrogate must be followed by \uXXXX low surrogate.
                    if pos + 5 > len or str:sub(pos, pos + 1) ~= "\\u" then
                        return false, "invalid_surrogate_pair", pos
                    end
                    local low = parseHex4(str, pos + 2, len)
                    if not low or low < 0xDC00 or low > 0xDFFF then
                        return false, "invalid_surrogate_pair", pos
                    end
                    pos = pos + 6
                    cp = 0x10000 + ((code - 0xD800) * 0x400) + (low - 0xDC00)
                elseif code >= 0xDC00 and code <= 0xDFFF then
                    return false, "invalid_surrogate_pair", pos
                else
                    cp = code
                end
                local utf8Str = codepointToUtf8(cp)
                if not utf8Str then
                    return false, "invalid_unicode_escape", pos
                end
                parts[#parts + 1] = utf8Str
                chunkStart = pos
            else
                return false, "invalid_escape", pos
            end
        elseif b < 32 then
            return false, "unescaped_control_char", pos
        else
            pos = pos + 1
        end
    end

    return false, "unterminated_string", pos
end

local function parseNumber(str, pos, len)
    local startPos = pos
    local b = string.byte(str, pos)

    if b == 45 then -- '-'
        pos = pos + 1
        if pos > len then
            return false, "invalid_number", pos
        end
        b = string.byte(str, pos)
    end

    -- Integer part: "0" or [1-9][0-9]*
    if b == 48 then -- '0'
        pos = pos + 1
        if pos <= len then
            local nb = string.byte(str, pos)
            if nb >= 48 and nb <= 57 then
                return false, "invalid_number", pos
            end
        end
    elseif b >= 49 and b <= 57 then -- '1'..'9'
        pos = pos + 1
        while pos <= len do
            local nb = string.byte(str, pos)
            if nb >= 48 and nb <= 57 then
                pos = pos + 1
            else
                break
            end
        end
    else
        return false, "invalid_number", pos
    end

    -- Optional fractional part: "." [0-9]+
    if pos <= len and string.byte(str, pos) == 46 then -- '.'
        pos = pos + 1
        local fracStart = pos
        while pos <= len do
            local nb = string.byte(str, pos)
            if nb >= 48 and nb <= 57 then
                pos = pos + 1
            else
                break
            end
        end
        if pos == fracStart then
            return false, "invalid_number", pos
        end
    end

    -- Optional exponent part: [eE] [+-]? [0-9]+
    if pos <= len then
        local eb = string.byte(str, pos)
        if eb == 101 or eb == 69 then -- 'e' or 'E'
            pos = pos + 1
            if pos <= len then
                local sb = string.byte(str, pos)
                if sb == 43 or sb == 45 then -- '+' or '-'
                    pos = pos + 1
                end
            end
            local expStart = pos
            while pos <= len do
                local nb = string.byte(str, pos)
                if nb >= 48 and nb <= 57 then
                    pos = pos + 1
                else
                    break
                end
            end
            if pos == expStart then
                return false, "invalid_number", pos
            end
        end
    end

    local numStr = str:sub(startPos, pos - 1)
    local num = tonumber(numStr)
    if not isFiniteNumber(num) then
        return false, "number_overflow", startPos
    end
    return true, num, pos
end

local parseValue -- forward declaration

local function parseArray(str, pos, len, depth, maxDepth)
    local nextDepth = depth + 1
    if nextDepth > maxDepth then
        return false, "max_depth_exceeded", pos
    end

    pos = skipWs(str, pos + 1, len)
    if pos > len then
        return false, "unterminated_array", pos
    end

    local arr = {}
    if string.byte(str, pos) == 93 then -- ']'
        return true, arr, pos + 1
    end

    local idx = 1
    while true do
        local ok, val, nextPos = parseValue(str, pos, len, nextDepth, maxDepth)
        if not ok then
            return false, val, nextPos
        end
        arr[idx] = val
        idx = idx + 1

        pos = skipWs(str, nextPos, len)
        if pos > len then
            return false, "unterminated_array", pos
        end
        local b = string.byte(str, pos)
        if b == 93 then -- ']'
            return true, arr, pos + 1
        elseif b == 44 then -- ','
            pos = skipWs(str, pos + 1, len)
            if pos > len then
                return false, "unterminated_array", pos
            end
            if string.byte(str, pos) == 93 then
                return false, "trailing_comma", pos
            end
        else
            return false, "expected_comma_or_closing_bracket", pos
        end
    end
end

local function parseObject(str, pos, len, depth, maxDepth)
    local nextDepth = depth + 1
    if nextDepth > maxDepth then
        return false, "max_depth_exceeded", pos
    end

    pos = skipWs(str, pos + 1, len)
    if pos > len then
        return false, "unterminated_object", pos
    end

    local obj = {}
    if string.byte(str, pos) == 125 then -- '}'
        return true, obj, pos + 1
    end

    while true do
        if string.byte(str, pos) ~= 34 then -- '"'
            return false, "expected_object_key", pos
        end
        local okKey, key, afterKey = parseString(str, pos, len)
        if not okKey then
            return false, key, afterKey
        end

        pos = skipWs(str, afterKey, len)
        if pos > len or string.byte(str, pos) ~= 58 then -- ':'
            return false, "expected_colon", pos
        end

        pos = skipWs(str, pos + 1, len)
        if pos > len then
            return false, "unexpected_eof", pos
        end

        local okVal, val, afterVal = parseValue(str, pos, len, nextDepth, maxDepth)
        if not okVal then
            return false, val, afterVal
        end
        obj[key] = val

        pos = skipWs(str, afterVal, len)
        if pos > len then
            return false, "unterminated_object", pos
        end
        local b = string.byte(str, pos)
        if b == 125 then -- '}'
            return true, obj, pos + 1
        elseif b == 44 then -- ','
            pos = skipWs(str, pos + 1, len)
            if pos > len then
                return false, "unterminated_object", pos
            end
            if string.byte(str, pos) == 125 then
                return false, "trailing_comma", pos
            end
        else
            return false, "expected_comma_or_closing_brace", pos
        end
    end
end

parseValue = function(str, pos, len, depth, maxDepth)
    pos = skipWs(str, pos, len)
    if pos > len then
        return false, "unexpected_eof", pos
    end

    local b = string.byte(str, pos)
    if b == 123 then -- '{'
        return parseObject(str, pos, len, depth, maxDepth)
    elseif b == 91 then -- '['
        return parseArray(str, pos, len, depth, maxDepth)
    elseif b == 34 then -- '"'
        return parseString(str, pos, len)
    elseif b == 116 then -- 't'
        if str:sub(pos, pos + 3) == "true" then
            return true, true, pos + 4
        end
        return false, "invalid_literal", pos
    elseif b == 102 then -- 'f'
        if str:sub(pos, pos + 4) == "false" then
            return true, false, pos + 5
        end
        return false, "invalid_literal", pos
    elseif b == 110 then -- 'n'
        if str:sub(pos, pos + 3) == "null" then
            return true, nil, pos + 4
        end
        return false, "invalid_literal", pos
    elseif b == 45 or (b >= 48 and b <= 57) then -- '-' or '0'..'9'
        return parseNumber(str, pos, len)
    end

    return false, "unexpected_token", pos
end

function M.decode(str, opts)
    if type(str) ~= "string" then
        return nil, "expected_string"
    end
    local len = #str
    if len == 0 then
        return nil, "empty_input"
    end

    local maxDepth = DEFAULT_MAX_DEPTH
    local maxBytes = DEFAULT_MAX_BYTES
    if type(opts) == "table" then
        if opts.maxDepth ~= nil then
            maxDepth = resolvePositiveInt(opts.maxDepth, DEFAULT_MAX_DEPTH, true)
        end
        if opts.maxBytes ~= nil then
            maxBytes = resolvePositiveInt(opts.maxBytes, DEFAULT_MAX_BYTES, false)
        end
    end

    if len > maxBytes then
        return nil, "max_bytes_exceeded"
    end

    local ok, valueOrErr, nextPos = parseValue(str, 1, len, 0, maxDepth)
    if not ok then
        return nil, valueOrErr
    end

    local endPos = skipWs(str, nextPos, len)
    if endPos <= len then
        return nil, "trailing_garbage"
    end

    return valueOrErr, nil
end

return M
