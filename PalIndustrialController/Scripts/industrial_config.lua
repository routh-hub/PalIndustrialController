local journal = require("industrial_journal")

local M = {}

local HEADER = "PalIndustrialConfig\t1"

M.campRoles = { "general", "mining", "smelting", "manufacturing", "farming" }

function M.defaults()
    return {
        language = "zh-CN",
        goalHysteresisPct = 10,
        palAutoDispatch = true,
        remoteDispatch = true,
        experimentalRemoteDispatch = false,
        experimentalPalAutoAssign = false,
        experimentalAutoExpedition = false,
        campRoles = {},
        disabledStations = {},
    }
end

local function parseBool(v, fallback)
    if v == "1" or v == "true" then return true end
    if v == "0" or v == "false" then return false end
    return fallback
end

local function validChoice(list, value)
    for _, v in ipairs(list) do
        if v == value then return true end
    end
    return false
end

function M.read(path)
    local cfg = M.defaults()
    local file = io.open(path, "rb") or io.open(path .. ".previous", "rb")
    if not file then return cfg end
    local header = file:read("*l")
    if header then header = header:gsub("\r$", "") end
    if header ~= HEADER then
        file:close()
        return cfg, "配置文件版本不兼容，已回退默认配置"
    end
    for rawLine in file:lines() do
        local line = rawLine:gsub("\r$", "")
        if line ~= "" then
            local key, value = line:match("^([%w_%.:%-]+)\t(.*)$")
            if not key then
                file:close()
                return M.defaults(), "配置文件格式损坏，已回退默认配置"
            end
            if key == "language" and (value == "zh-CN" or value == "en-US") then
                cfg.language = value
            elseif key == "goalHysteresisPct" then
                local n = tonumber(value)
                if type(n) == "number" and n == math.floor(n) then
                    n = math.floor(n)
                    if n < 0 then n = 0 elseif n > 50 then n = 50 end
                    cfg.goalHysteresisPct = n
                end
            elseif key == "palAutoDispatch" then
                cfg.palAutoDispatch = parseBool(value, true)
            elseif key == "remoteDispatch" then
                cfg.remoteDispatch = parseBool(value, true)
            elseif key == "experimentalRemoteDispatch" then
                cfg.experimentalRemoteDispatch = parseBool(value, false)
            elseif key == "experimentalPalAutoAssign" then
                cfg.experimentalPalAutoAssign = parseBool(value, false)
            elseif key == "experimentalAutoExpedition" then
                cfg.experimentalAutoExpedition = parseBool(value, false)
            else
                -- Ignore legacy/unknown keys cleanly while preserving campRoles and disabledStations.
                local campId = key:match("^role%.(%x+)$")
                if campId and validChoice(M.campRoles, value) then
                    cfg.campRoles[campId] = value
                end
                local stId = key:match("^disable%.(%x+)$")
                if stId and parseBool(value, false) then
                    cfg.disabledStations[stId] = true
                end
            end
        end
    end
    file:close()
    return cfg
end

function M.write(path, cfg)
    local lines = {
        HEADER,
        "language\t" .. tostring(cfg.language or "zh-CN"),
        "goalHysteresisPct\t" .. tostring(math.max(0, math.min(50, math.floor(tonumber(cfg.goalHysteresisPct) or 10)))),
        "palAutoDispatch\t" .. (cfg.palAutoDispatch ~= false and "1" or "0"),
        "remoteDispatch\t" .. (cfg.remoteDispatch ~= false and "1" or "0"),
        "experimentalRemoteDispatch\t" .. (cfg.experimentalRemoteDispatch == true and "1" or "0"),
        "experimentalPalAutoAssign\t" .. (cfg.experimentalPalAutoAssign == true and "1" or "0"),
        "experimentalAutoExpedition\t" .. (cfg.experimentalAutoExpedition == true and "1" or "0"),
    }
    local roleLines = {}
    for campId, role in pairs(cfg.campRoles or {}) do
        if campId:match("^%x+$") and validChoice(M.campRoles, role) and role ~= "general" then
            roleLines[#roleLines + 1] = "role." .. campId .. "\t" .. role
        end
    end
    table.sort(roleLines)
    for _, l in ipairs(roleLines) do lines[#lines + 1] = l end

    local disLines = {}
    for stId, disabled in pairs(cfg.disabledStations or {}) do
        if disabled and stId:match("^%x+$") then
            disLines[#disLines + 1] = "disable." .. stId .. "\t1"
        end
    end
    table.sort(disLines)
    for _, l in ipairs(disLines) do lines[#lines + 1] = l end

    return journal.replace(path, lines)
end

return M
