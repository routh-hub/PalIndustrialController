local M = {}

local HEADER = "PalIndustrialGoals\t1"
local CORRUPT_MSG = "目标配置文件损坏 · 补货已暂停"
local BACKOFF_DELAYS = { 15, 30, 60 }

local function clampInt(value, minVal, maxVal, fallback)
    local n = tonumber(value)
    if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
        return fallback
    end
    n = math.floor(n)
    if n < minVal then return minVal end
    if n > maxVal then return maxVal end
    return n
end

local function parseStrictInt(value, minVal, maxVal)
    local n = tonumber(value)
    if type(n) ~= "number" or n ~= math.floor(n) then return nil end
    n = math.floor(n)
    if n < minVal or n > maxVal then return nil end
    return n
end

function M.normalizeCampId(campId)
    if campId == nil or campId == "" or campId == "*" then
        return "*"
    end
    return tostring(campId)
end

function M.makeId(campId, itemId)
    return M.normalizeCampId(campId) .. ":" .. tostring(itemId)
end

local function sortGoals(list)
    table.sort(list, function(a, b)
        if a.campId ~= b.campId then return a.campId < b.campId end
        return a.itemId < b.itemId
    end)
    return list
end

function M.read(path, readLegacyTargets)
    local goals = {}
    local seen = {}
    local file, _, openCode
    if path then
        file, _, openCode = io.open(path, "rb")
        if not file and openCode == 2 then
            file, _, openCode = io.open(path .. ".previous", "rb")
        end
        if not file and openCode ~= 2 then return {}, CORRUPT_MSG end
    end
    if file then
        local header = file:read("*l")
        if header then header = header:gsub("\r$", "") end
        if header ~= HEADER then
            file:close()
            return {}, CORRUPT_MSG
        end
        for rawLine in file:lines() do
            local line = rawLine:gsub("\r$", "")
            if line ~= "" then
                local campId, itemId, targetStr, enabledStr, hystStr =
                    line:match("^([%w_%-%*]+)\t([%w_%-]+)\t(%d+)\t([01])\t(%d+)$")
                if not campId then
                    file:close()
                    return {}, CORRUPT_MSG
                end
                local target = parseStrictInt(targetStr, 1, 1000000)
                local hyst = parseStrictInt(hystStr, 0, 50)
                if not target or not hyst then
                    file:close()
                    return {}, CORRUPT_MSG
                end
                campId = M.normalizeCampId(campId)
                local id = M.makeId(campId, itemId)
                if seen[id] then
                    file:close()
                    return {}, CORRUPT_MSG
                end
                seen[id] = true
                goals[#goals + 1] = {
                    id = id,
                    campId = campId,
                    itemId = itemId,
                    target = target,
                    enabled = enabledStr == "1",
                    hysteresisPct = hyst,
                }
            end
        end
        file:close()
        return sortGoals(goals)
    end

    if readLegacyTargets then
        local legacyTargets, err = readLegacyTargets()
        if err then return {}, err end
        for itemId, target in pairs(legacyTargets) do
            if type(itemId) == "string" and itemId:match("^[%w_%-]+$") then
                local parsedTarget = parseStrictInt(target, 1, 1000000)
                local id = M.makeId("*", itemId)
                if parsedTarget and not seen[id] then
                    seen[id] = true
                    goals[#goals + 1] = {
                        id = id,
                        campId = "*",
                        itemId = itemId,
                        target = parsedTarget,
                        enabled = true,
                        hysteresisPct = 0,
                    }
                end
            end
        end
    end

    return sortGoals(goals)
end

function M.write(path, goalList, replaceFn)
    local writer = replaceFn
    if not writer then
        local journal = require("industrial_journal")
        writer = journal.replace
    end
    local sorted = {}
    for _, g in ipairs(goalList or {}) do
        local campId = M.normalizeCampId(g.campId)
        if not campId:match("^[%w_%-%*]+$") then
            return nil, "无效的据点 ID: " .. tostring(g.campId)
        end
        if type(g.itemId) ~= "string" or not g.itemId:match("^[%w_%-]+$") then
            return nil, "无效的物品 ID: " .. tostring(g.itemId)
        end
        local target = parseStrictInt(g.target, 1, 1000000)
        if not target then
            return nil, "无效的目标数量: " .. tostring(g.target)
        end
        local hyst = clampInt(g.hysteresisPct, 0, 50, 0)
        sorted[#sorted + 1] = {
            campId = campId,
            itemId = g.itemId,
            target = target,
            enabled = g.enabled ~= false,
            hysteresisPct = hyst,
        }
    end
    sortGoals(sorted)
    local lines = { HEADER }
    for _, g in ipairs(sorted) do
        lines[#lines + 1] = table.concat({
            g.campId,
            g.itemId,
            tostring(g.target),
            g.enabled and "1" or "0",
            tostring(g.hysteresisPct),
        }, "\t")
    end
    return writer(path, lines)
end

function M.upsert(goalList, campId, itemId, target, opts)
    opts = opts or {}
    local normCamp = M.normalizeCampId(campId)
    if not normCamp:match("^[%w_%-%*]+$") then
        return false, "据点 ID 格式无效"
    end
    if type(itemId) ~= "string" or not itemId:match("^[%w_%-]+$") then
        return false, "物品 ID 格式无效"
    end
    local parsedTarget = parseStrictInt(target, 1, 1000000)
    if not parsedTarget then
        return false, "目标数量必须为 1..1000000 的整数"
    end
    local id = M.makeId(normCamp, itemId)
    for _, entry in ipairs(goalList) do
        if entry.id == id or (M.normalizeCampId(entry.campId) == normCamp and entry.itemId == itemId) then
            entry.id = id
            entry.campId = normCamp
            entry.target = parsedTarget
            if opts.enabled ~= nil then
                entry.enabled = opts.enabled ~= false
            end
            if opts.hysteresisPct ~= nil then
                entry.hysteresisPct = clampInt(opts.hysteresisPct, 0, 50, 10)
            end
            sortGoals(goalList)
            return true, entry
        end
    end
    local entry = {
        id = id,
        campId = normCamp,
        itemId = itemId,
        target = parsedTarget,
        enabled = opts.enabled ~= false,
        hysteresisPct = clampInt(opts.hysteresisPct, 0, 50, 10),
    }
    goalList[#goalList + 1] = entry
    sortGoals(goalList)
    return true, entry
end

function M.remove(goalList, goalId)
    for i, entry in ipairs(goalList or {}) do
        if entry.id == goalId then
            table.remove(goalList, i)
            return true
        end
    end
    return false
end

function M.toggle(goalList, goalId)
    for _, entry in ipairs(goalList or {}) do
        if entry.id == goalId then
            entry.enabled = not (entry.enabled ~= false)
            return entry
        end
    end
    return nil
end

function M.toLegacyTargets(goalList)
    local targets = {}
    for _, g in ipairs(goalList or {}) do
        if g.enabled ~= false and g.itemId and type(g.target) == "number" and g.target > 0 then
            if not targets[g.itemId] or g.target > targets[g.itemId] then
                targets[g.itemId] = g.target
            end
        end
    end
    return targets
end

function M.newRuntimeState()
    return { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
end

function M.recordFailure(runtime, key, diagnostic, now)
    now = now or os.time()
    runtime.failures = runtime.failures or {}
    runtime.lastExceptions = runtime.lastExceptions or {}
    local prev = runtime.failures[key]
    local attempts = (prev and prev.attempts or 0) + 1
    local delay = BACKOFF_DELAYS[math.min(attempts, #BACKOFF_DELAYS)]
    local record = {
        untilTime = now + delay,
        attempts = attempts,
        escalated = attempts >= 3,
        diagnostic = diagnostic,
    }
    runtime.failures[key] = record
    runtime.lastExceptions[key] = diagnostic
    return record
end

function M.clearFailure(runtime, key)
    if not runtime then return end
    if runtime.failures then runtime.failures[key] = nil end
    if runtime.lastExceptions then runtime.lastExceptions[key] = nil end
end

function M.pruneFailures(runtime, now)
    if not runtime or not runtime.failures then return end
    now = now or os.time()
    for key, rec in pairs(runtime.failures) do
        if rec.untilTime and rec.untilTime <= now then
            runtime.failures[key] = nil
        end
    end
end

function M.campStock(snapshot, campId, itemId)
    if not snapshot or not itemId then return 0 end
    local normCamp = M.normalizeCampId(campId)
    if normCamp == "*" then
        return (snapshot.stock and snapshot.stock[itemId]) or 0
    end
    local camp = snapshot.campById and snapshot.campById[normCamp]
    return (camp and camp.stock and camp.stock[itemId]) or 0
end

function M.campPending(snapshot, campId, itemId)
    if not snapshot or not itemId then return 0 end
    local normCamp = M.normalizeCampId(campId)
    if normCamp == "*" then
        return (snapshot.pending and snapshot.pending[itemId]) or 0
    end
    local total = 0
    for _, st in ipairs(snapshot.stations or {}) do
        if st.camp == normCamp then
            if st.queueItem == itemId and (st.queueCount or 0) > 0 then
                total = total + st.queueCount
            end
            if st.outputItem == itemId and (st.outputCount or 0) > 0 then
                total = total + st.outputCount
            end
        end
    end
    if snapshot.inTransitByCamp and snapshot.inTransitByCamp[normCamp] then
        total = total + (snapshot.inTransitByCamp[normCamp][itemId] or 0)
    elseif snapshot.inTransit and (snapshot.inTransit[itemId] or 0) > 0 then
        local awaitingStId = snapshot.awaiting and snapshot.awaiting[itemId]
        local awaitingSt = awaitingStId and snapshot.stationIds and snapshot.stationIds[awaitingStId]
        if awaitingSt and awaitingSt.camp == normCamp then
            total = total + snapshot.inTransit[itemId]
        end
    end
    return total
end

function M.evaluate(snapshot, goalList, runtime, options)
    runtime = runtime or M.newRuntimeState()
    runtime.met = runtime.met or {}
    runtime.failures = runtime.failures or {}
    runtime.lastExceptions = runtime.lastExceptions or {}
    options = options or {}

    local defaultHyst = clampInt(options.defaultHysteresisPct, 0, 50, 0)
    local diagnostic = options.diagnostic
    local rows = {}
    local activeGoals = {}
    local suitabilityDemands = {}

    for _, goal in ipairs(goalList or {}) do
        local campId = M.normalizeCampId(goal.campId)
        local id = goal.id or M.makeId(campId, goal.itemId)
        local camp = campId ~= "*" and snapshot and snapshot.campById and snapshot.campById[campId] or nil
        local campName = campId == "*" and "全公会" or (camp and camp.name or campId)
        local target = (type(goal.target) == "number" and goal.target > 0) and goal.target or 1
        local hyst = goal.hysteresisPct ~= nil and clampInt(goal.hysteresisPct, 0, 50, defaultHyst) or defaultHyst
        local enabled = goal.enabled ~= false
        local current = M.campStock(snapshot, campId, goal.itemId)
        local pending = M.campPending(snapshot, campId, goal.itemId)

        if snapshot and not snapshot.incomplete then
            if current >= target then
                runtime.met[id] = true
            elseif runtime.met[id] then
                local resumeThreshold = target - math.max(1, math.ceil(target * hyst / 100))
                if current + pending <= resumeThreshold then
                    runtime.met[id] = false
                end
            else
                runtime.met[id] = false
            end
        end

        local stallDiag = runtime.stallDiagnostics and runtime.stallDiagnostics[goal.itemId] or nil
        if stallDiag and campId ~= "*" and stallDiag.camp and stallDiag.camp ~= campId then
            stallDiag = nil
        end
        local exc = stallDiag
            or (runtime.goalDiagnostics and runtime.goalDiagnostics[id])
            or runtime.lastExceptions[id]
        if not exc and diagnostic then
            if diagnostic.goalId == id or (not diagnostic.goalId and diagnostic.goal == goal.itemId) then
                exc = diagnostic
            end
        end

        local state
        if not enabled then
            state = "paused"
        elseif not snapshot or snapshot.incomplete then
            state = "syncing"
        elseif runtime.met[id] then
            state = "met"
        elseif exc and exc.code and exc.code ~= "covered" and exc.code ~= "queue" and exc.code ~= "delivery" then
            state = "blocked"
        else
            state = "running"
        end

        local progress = math.min(1, current / target)
        rows[#rows + 1] = {
            id = id,
            campId = campId,
            campName = campName,
            itemId = goal.itemId,
            target = target,
            current = current,
            pending = pending,
            progress = progress,
            enabled = enabled,
            hysteresisPct = hyst,
            state = state,
            exception = exc,
        }

        if enabled and not runtime.met[id] then
            activeGoals[#activeGoals + 1] = goal
            if snapshot and snapshot.stations and snapshot.recipes then
                local weight = math.max(1, (target - current) / target)
                for _, st in ipairs(snapshot.stations) do
                    if (campId == "*" or st.camp == campId) and st.workSuitability then
                        for recipeId in pairs(st.recipes or {}) do
                            local recipe = snapshot.recipes[recipeId]
                            if recipe and recipe.output == goal.itemId then
                                suitabilityDemands[st.workSuitability] =
                                    (suitabilityDemands[st.workSuitability] or 0) + weight
                                break
                            end
                        end
                    end
                end
            end
        end
    end

    return {
        rows = rows,
        activeGoals = activeGoals,
        suitabilityDemands = suitabilityDemands,
    }
end

return M
