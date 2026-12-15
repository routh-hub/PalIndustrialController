local util = require("industrial_util")

local M = {}

local HEADER = "PalIndustrialConfig\t1"

M.campRoles = { "general", "mining", "smelting", "manufacturing", "farming" }
local VALID_ROLES = {}
for i = 1, #M.campRoles do VALID_ROLES[M.campRoles[i]] = true end

local BOOL_KEYS = {
    { key = "palAutoDispatch", default = true },
    { key = "remoteDispatch", default = true },
    { key = "sharedBaseStorage", default = true },
    { key = "experimentalRemoteDispatch", default = false },
    { key = "experimentalPalAutoAssign", default = false },
    { key = "experimentalAutoExpedition", default = false },
}
local BOOL_DEFAULTS = {}
for i = 1, #BOOL_KEYS do BOOL_DEFAULTS[BOOL_KEYS[i].key] = BOOL_KEYS[i].default end

function M.defaults()
    local cfg = { language = "zh-CN", goalHysteresisPct = 10, campRoles = {}, disabledStations = {} }
    for i = 1, #BOOL_KEYS do cfg[BOOL_KEYS[i].key] = BOOL_KEYS[i].default end
    return cfg
end

local function parseBool(v, fallback)
    if v == "1" or v == "true" then return true end
    if v == "0" or v == "false" then return false end
    return fallback
end

function M.read(path)
    local cfg = M.defaults()
    local lines, status = util.readTsvLines(path, true)
    if status ~= "ok" then return cfg end
    if lines[1] ~= HEADER then return cfg, "配置文件版本不兼容，已回退默认配置" end
    for i = 2, #lines do
        local line = lines[i]
        if line ~= "" then
            local cols = util.splitTabs(line)
            local key = cols[1]
            if #cols < 2 or not key:match("^[%w_%.:%-]+$") then
                return M.defaults(), "配置文件格式损坏，已回退默认配置"
            end
            local value = #cols == 2 and cols[2] or table.concat(cols, "\t", 2)
            if key == "language" and (value == "zh-CN" or value == "en-US") then
                cfg.language = value
            elseif key == "goalHysteresisPct" then
                local n = util.parseStrictInt(value)
                if n then cfg.goalHysteresisPct = util.clampInt(n, 0, 50, 10) end
            elseif BOOL_DEFAULTS[key] ~= nil then
                cfg[key] = parseBool(value, BOOL_DEFAULTS[key])
            else
                local campId = key:match("^role%.(%x+)$")
                if campId and VALID_ROLES[value] then cfg.campRoles[campId] = value end
                local stId = key:match("^disable%.(%x+)$")
                if stId and parseBool(value, false) then cfg.disabledStations[stId] = true end
            end
        end
    end
    return cfg
end

function M.write(path, cfg)
    cfg = cfg or {}
    local lines = {
        HEADER,
        "language\t" .. tostring(cfg.language or "zh-CN"),
        "goalHysteresisPct\t" .. tostring(util.clampInt(cfg.goalHysteresisPct, 0, 50, 10)),
    }
    for i = 1, #BOOL_KEYS do
        local b = BOOL_KEYS[i]
        local enabled = b.default and (cfg[b.key] ~= false) or (cfg[b.key] == true)
        lines[#lines + 1] = b.key .. "\t" .. (enabled and "1" or "0")
    end
    local roleLines, disLines = {}, {}
    for campId, role in pairs(cfg.campRoles or {}) do
        if campId:match("^%x+$") and VALID_ROLES[role] and role ~= "general" then
            roleLines[#roleLines + 1] = "role." .. campId .. "\t" .. role
        end
    end
    for stId, disabled in pairs(cfg.disabledStations or {}) do
        if disabled and stId:match("^%x+$") then disLines[#disLines + 1] = "disable." .. stId .. "\t1" end
    end
    table.sort(roleLines)
    table.sort(disLines)
    for i = 1, #roleLines do lines[#lines + 1] = roleLines[i] end
    for i = 1, #disLines do lines[#lines + 1] = disLines[i] end
    return util.atomicReplace(path, lines)
end

return M
