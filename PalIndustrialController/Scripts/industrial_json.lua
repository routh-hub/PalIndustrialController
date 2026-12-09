-- Pure Lua 5.4 RFC 8259 JSON codec & value sanitizer for PalIndustrialController.
-- Zero coroutines, zero external libraries, zero global mutations, never uses load/loadstring.

local util = require("industrial_util")
local isFiniteNumber = util.isFiniteNumber

local M = {}

local DEFAULT_MAX_DEPTH = 16
local DEFAULT_MAX_BYTES = 65536

local ESCAPE_MAP = {
    ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
    ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}
local UNESCAPE_MAP = {
    ['"'] = '"', ['\\'] = '\\', ['/'] = '/',
    b = '\b', f = '\f', n = '\n', r = '\r', t = '\t',
}
local P_HEX4 = "^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]"
local P_LOW_SURR = "^\\u([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])"

local function resolvePositiveInt(val, defaultVal, allowZero)
    if not isFiniteNumber(val) then return defaultVal end
    local n = math.floor(val)
    return n >= (allowZero and 0 or 1) and n or defaultVal
end

local function escapeChar(ch)
    return ESCAPE_MAP[ch] or string.format("\\u%04x", string.byte(ch))
end

local function encodeString(s)
    return '"' .. s:gsub('[\0-\31\\"]', escapeChar) .. '"'
end

local function encodeNumber(n)
    if n == 0 then return "0" end
    if math.type(n) == "integer" then return tostring(n) end
    local s = tostring(n)
    return tonumber(s) == n and s or string.format("%.17g", n)
end

-- Value Sanitizer
local function sanitizeRecursive(value, depth, maxDepth, visiting)
    local t = type(value)
    if t == "nil" or t == "boolean" or t == "string" then return value end
    if t == "number" then return isFiniteNumber(value) and value or nil end
    if t ~= "table" then return nil end

    local nextDepth = depth + 1
    if visiting[value] or nextDepth > maxDepth then return nil end

    visiting[value] = true
    local copy = {}
    for k, v in next, value do
        local kt, cleanKey = type(k), nil
        if kt == "string" then
            cleanKey = k
        elseif kt == "number" and isFiniteNumber(k) then
            local intKey = math.tointeger(k)
            if intKey ~= nil then
                cleanKey = intKey
            else
                local strKey = tostring(k)
                if rawget(value, strKey) == nil and copy[strKey] == nil then cleanKey = strKey end
            end
        end
        if cleanKey ~= nil then
            local cleanVal = sanitizeRecursive(v, nextDepth, maxDepth, visiting)
            if cleanVal ~= nil then copy[cleanKey] = cleanVal end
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

-- Encoder (with single-pass inline sanitize-on-encode support)
local function appendPiece(state, s)
    local newBytes = state.bytes + #s
    if newBytes > state.maxBytes then return false, "max_bytes_exceeded" end
    state.bytes = newBytes
    state.buf[#state.buf + 1] = s
    return true
end

local function isDroppedOnSanitize(v, nextDepth, state)
    local vt = type(v)
    if vt == "boolean" or vt == "string" then return false end
    if vt == "number" then return not isFiniteNumber(v) end
    if vt == "table" then return state.visiting[v] == true or (nextDepth + 1) > state.maxDepth end
    return true
end

local function classifyTable(tbl, nextDepth, state)
    local sanitize = state.sanitize
    local count, maxIdx = 0, 0
    for k, v in next, tbl do
        if not (sanitize and isDroppedOnSanitize(v, nextDepth, state)) then
            local kt = type(k)
            if kt == "number" and math.type(k) == "integer" and k >= 1 then
                count = count + 1
                if k > maxIdx then maxIdx = k end
            elseif sanitize and (kt ~= "string" and (kt ~= "number" or not isFiniteNumber(k))) then
                -- Skip unsupported/non-finite keys when sanitizing.
            elseif sanitize and kt == "number" and rawget(tbl, tostring(k)) ~= nil then
                -- Skip float key shadowed by existing string key when sanitizing.
            else
                return false, 0
            end
        end
    end
    if count == 0 then
        if state.emptyAsArray then return true, 0 end
        local mt = getmetatable(tbl)
        return type(mt) == "table" and rawget(mt, "__isArray") == true, 0
    end
    return maxIdx == count, count
end

local encodeValue -- forward declaration

local function encodeTableBody(tbl, nextDepth, state)
    local isArr, count = classifyTable(tbl, nextDepth, state)
    if isArr then
        if not appendPiece(state, "[") then return false, "max_bytes_exceeded" end
        for i = 1, count do
            if i > 1 and not appendPiece(state, ",") then return false, "max_bytes_exceeded" end
            local ok, err = encodeValue(rawget(tbl, i), nextDepth, state)
            if not ok then return false, err end
        end
        return appendPiece(state, "]")
    end

    local sanitize = state.sanitize
    local keys, vals = {}, {}
    for k, v in next, tbl do
        if not (sanitize and isDroppedOnSanitize(v, nextDepth, state)) then
            local kt, keyStr, isFloatKey = type(k), nil, false
            if kt == "string" then
                keyStr = k
            elseif kt == "number" then
                if not isFiniteNumber(k) then
                    if not sanitize then return false, "non_finite_number" end
                elseif sanitize and math.type(k) ~= "integer" then
                    local s = tostring(k)
                    if rawget(tbl, s) == nil and vals[s] == nil then
                        keyStr, isFloatKey = s, true
                    end
                else
                    keyStr = encodeNumber(k)
                end
            elseif not sanitize then
                return false, "unsupported_key_type"
            end

            if keyStr ~= nil then
                if vals[keyStr] ~= nil then
                    if not isFloatKey then return false, "duplicate_object_key" end
                else
                    vals[keyStr] = v
                    keys[#keys + 1] = keyStr
                end
            end
        end
    end

    if state.sortKeys and #keys > 1 then table.sort(keys) end
    if not appendPiece(state, "{") then return false, "max_bytes_exceeded" end
    for i = 1, #keys do
        if i > 1 and not appendPiece(state, ",") then return false, "max_bytes_exceeded" end
        local k = keys[i]
        if not appendPiece(state, encodeString(k) .. ":") then return false, "max_bytes_exceeded" end
        local ok, err = encodeValue(vals[k], nextDepth, state)
        if not ok then return false, err end
    end
    return appendPiece(state, "}")
end

encodeValue = function(value, depth, state)
    local t = type(value)
    if t == "nil" then return appendPiece(state, "null")
    elseif t == "boolean" then return appendPiece(state, value and "true" or "false")
    elseif t == "string" then return appendPiece(state, encodeString(value))
    elseif t == "number" then
        if isFiniteNumber(value) then return appendPiece(state, encodeNumber(value)) end
        if state.sanitize then return appendPiece(state, "null") end
        return false, "non_finite_number"
    elseif t ~= "table" then
        if state.sanitize then return appendPiece(state, "null") end
        return false, "unsupported_type"
    end

    if state.visiting[value] then
        if state.sanitize then return appendPiece(state, "null") end
        return false, "cycle_detected"
    end
    local nextDepth = depth + 1
    if nextDepth > state.maxDepth then
        if state.sanitize then return appendPiece(state, "null") end
        return false, "max_depth_exceeded"
    end

    state.visiting[value] = true
    local ok, err = encodeTableBody(value, nextDepth, state)
    state.visiting[value] = nil
    return ok, err
end

function M.encode(value, opts)
    local hasOpts = type(opts) == "table"
    local state = {
        buf = {},
        bytes = 0,
        maxDepth = hasOpts and opts.maxDepth ~= nil and resolvePositiveInt(opts.maxDepth, DEFAULT_MAX_DEPTH, true) or DEFAULT_MAX_DEPTH,
        maxBytes = hasOpts and opts.maxBytes ~= nil and resolvePositiveInt(opts.maxBytes, DEFAULT_MAX_BYTES, false) or DEFAULT_MAX_BYTES,
        sortKeys = not (hasOpts and opts.sortKeys == false),
        sanitize = hasOpts and opts.sanitize == true or false,
        emptyAsArray = hasOpts and opts.emptyAsArray == true or false,
        visiting = {},
    }
    local ok, err = encodeValue(value, 0, state)
    if not ok then return nil, err end
    return table.concat(state.buf), nil
end

-- Strict RFC 8259 Recursive-Descent Decoder (C-pattern accelerated)
local function skipWs(str, pos)
    return str:match("^[\t\n\r ]*()", pos)
end

local function parseString(str, pos, len)
    pos = pos + 1
    local parts, chunkStart = nil, pos

    while pos <= len do
        local hit = str:find('[\\"\0-\31]', pos)
        if not hit then return false, "unterminated_string", len + 1 end
        local b = string.byte(str, hit)
        if b == 34 then -- '"'
            if not parts then return true, str:sub(chunkStart, hit - 1), hit + 1 end
            if hit > chunkStart then parts[#parts + 1] = str:sub(chunkStart, hit - 1) end
            return true, table.concat(parts), hit + 1
        elseif b < 32 then
            return false, "unescaped_control_char", hit
        end

        if not parts then parts = {} end
        if hit > chunkStart then parts[#parts + 1] = str:sub(chunkStart, hit - 1) end
        pos = hit + 1
        if pos > len then return false, "unterminated_string", pos end

        local esc = str:sub(pos, pos)
        local simple = UNESCAPE_MAP[esc]
        if simple then
            parts[#parts + 1] = simple
            pos = pos + 1
        elseif esc == "u" then
            local hex = str:match(P_HEX4, pos + 1)
            if not hex then return false, "invalid_unicode_escape", pos end
            local code = tonumber(hex, 16)
            pos = pos + 5
            local cp = code
            if code >= 0xD800 and code <= 0xDBFF then
                local lowHex = str:match(P_LOW_SURR, pos)
                local low = lowHex and tonumber(lowHex, 16)
                if not low or low < 0xDC00 or low > 0xDFFF then return false, "invalid_surrogate_pair", pos end
                pos = pos + 6
                cp = 0x10000 + ((code - 0xD800) * 0x400) + (low - 0xDC00)
            elseif code >= 0xDC00 and code <= 0xDFFF then
                return false, "invalid_surrogate_pair", pos
            end
            parts[#parts + 1] = utf8.char(cp)
        else
            return false, "invalid_escape", pos
        end
        chunkStart = pos
    end
    return false, "unterminated_string", pos
end

local function parseNumber(str, pos)
    local startPos = pos
    if string.byte(str, pos) == 45 then pos = pos + 1 end

    local intEnd = str:match("^0()", pos)
    if intEnd then
        if str:match("^%d", intEnd) then return false, "invalid_number", intEnd end
        pos = intEnd
    else
        intEnd = str:match("^[1-9]%d*()", pos)
        if not intEnd then return false, "invalid_number", pos end
        pos = intEnd
    end

    if string.byte(str, pos) == 46 then
        local fracEnd = str:match("^%d+()", pos + 1)
        if not fracEnd then return false, "invalid_number", pos + 1 end
        pos = fracEnd
    end

    local eb = string.byte(str, pos)
    if eb == 101 or eb == 69 then
        local expEnd = str:match("^[+-]?%d+()", pos + 1)
        if not expEnd then return false, "invalid_number", pos + 1 end
        pos = expEnd
    end

    local num = tonumber(str:sub(startPos, pos - 1))
    if not isFiniteNumber(num) then return false, "number_overflow", startPos end
    return true, num, pos
end

local parseValue -- forward declaration

local function parseArray(str, pos, len, depth, maxDepth)
    local nextDepth = depth + 1
    if nextDepth > maxDepth then return false, "max_depth_exceeded", pos end
    pos = skipWs(str, pos + 1)
    if pos > len then return false, "unterminated_array", pos end
    local arr = {}
    if string.byte(str, pos) == 93 then return true, arr, pos + 1 end

    local idx = 1
    while true do
        local ok, val, nextPos = parseValue(str, pos, len, nextDepth, maxDepth)
        if not ok then return false, val, nextPos end
        arr[idx], idx = val, idx + 1
        pos = skipWs(str, nextPos)
        if pos > len then return false, "unterminated_array", pos end
        local b = string.byte(str, pos)
        if b == 93 then return true, arr, pos + 1 end
        if b ~= 44 then return false, "expected_comma_or_closing_bracket", pos end
        pos = skipWs(str, pos + 1)
        if pos > len then return false, "unterminated_array", pos end
        if string.byte(str, pos) == 93 then return false, "trailing_comma", pos end
    end
end

local function parseObject(str, pos, len, depth, maxDepth)
    local nextDepth = depth + 1
    if nextDepth > maxDepth then return false, "max_depth_exceeded", pos end
    pos = skipWs(str, pos + 1)
    if pos > len then return false, "unterminated_object", pos end
    local obj = {}
    if string.byte(str, pos) == 125 then return true, obj, pos + 1 end

    while true do
        if string.byte(str, pos) ~= 34 then return false, "expected_object_key", pos end
        local okKey, key, afterKey = parseString(str, pos, len)
        if not okKey then return false, key, afterKey end
        pos = skipWs(str, afterKey)
        if pos > len or string.byte(str, pos) ~= 58 then return false, "expected_colon", pos end
        pos = skipWs(str, pos + 1)
        if pos > len then return false, "unexpected_eof", pos end
        local okVal, val, afterVal = parseValue(str, pos, len, nextDepth, maxDepth)
        if not okVal then return false, val, afterVal end
        obj[key] = val
        pos = skipWs(str, afterVal)
        if pos > len then return false, "unterminated_object", pos end
        local b = string.byte(str, pos)
        if b == 125 then return true, obj, pos + 1 end
        if b ~= 44 then return false, "expected_comma_or_closing_brace", pos end
        pos = skipWs(str, pos + 1)
        if pos > len then return false, "unterminated_object", pos end
        if string.byte(str, pos) == 125 then return false, "trailing_comma", pos end
    end
end

parseValue = function(str, pos, len, depth, maxDepth)
    pos = skipWs(str, pos)
    if pos > len then return false, "unexpected_eof", pos end
    local b = string.byte(str, pos)
    if b == 123 then return parseObject(str, pos, len, depth, maxDepth)
    elseif b == 91 then return parseArray(str, pos, len, depth, maxDepth)
    elseif b == 34 then return parseString(str, pos, len)
    elseif b == 116 then
        if str:sub(pos, pos + 3) == "true" then return true, true, pos + 4 end
        return false, "invalid_literal", pos
    elseif b == 102 then
        if str:sub(pos, pos + 4) == "false" then return true, false, pos + 5 end
        return false, "invalid_literal", pos
    elseif b == 110 then
        if str:sub(pos, pos + 3) == "null" then return true, nil, pos + 4 end
        return false, "invalid_literal", pos
    elseif b == 45 or (b >= 48 and b <= 57) then
        return parseNumber(str, pos)
    end
    return false, "unexpected_token", pos
end

function M.decode(str, opts)
    if type(str) ~= "string" then return nil, "expected_string" end
    local len = #str
    if len == 0 then return nil, "empty_input" end

    local hasOpts = type(opts) == "table"
    local maxDepth = hasOpts and opts.maxDepth ~= nil and resolvePositiveInt(opts.maxDepth, DEFAULT_MAX_DEPTH, true) or DEFAULT_MAX_DEPTH
    local maxBytes = hasOpts and opts.maxBytes ~= nil and resolvePositiveInt(opts.maxBytes, DEFAULT_MAX_BYTES, false) or DEFAULT_MAX_BYTES
    if len > maxBytes then return nil, "max_bytes_exceeded" end

    local ok, valueOrErr, nextPos = parseValue(str, 1, len, 0, maxDepth)
    if not ok then return nil, valueOrErr end
    if skipWs(str, nextPos) <= len then return nil, "trailing_garbage" end
    return valueOrErr, nil
end

return M
