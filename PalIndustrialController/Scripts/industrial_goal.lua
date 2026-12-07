local M = {}

local HEADER = "PalIndustrialGoals\t1"
local CORRUPT_MSG = "目标配置文件损坏 · 补货已暂停"
local BACKOFF_DELAYS = { 15, 30, 60 }
local NEXT_PRIORITY = { [0] = 1, [1] = -1, [-1] = 0 }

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

function M.isSustained(goal)
    return type(goal) == "table" and goal.batchCount == nil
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
                local baseLine, priorityStr = line:match("^(.-)\t(p[%-]?1)$")
                local priority = 0
                if priorityStr then
                    priority = priorityStr == "p1" and 1 or -1
                    line = baseLine
                end
                local campId, itemId, targetStr, enabledStr, hystStr, baseStr, batchStr, completedStr =
                    line:match("^([%w_%-%*]+)\t([%w_%-]+)\t(%d+)\t([01])\t(%d+)\t(%d+)\t(%d+)\t([01])$")
                local isBatchRow = campId ~= nil
                if not isBatchRow and priority == 0 then
                    campId, itemId, targetStr, enabledStr, hystStr, baseStr, batchStr =
                        line:match("^([%w_%-%*]+)\t([%w_%-]+)\t(%d+)\t([01])\t(%d+)\t(%d+)\t(%d+)$")
                    isBatchRow = campId ~= nil
                    completedStr = isBatchRow and "0" or nil
                end
                if not isBatchRow then
                    campId, itemId, targetStr, enabledStr, hystStr =
                        line:match("^([%w_%-%*]+)\t([%w_%-]+)\t(%d+)\t([01])\t(%d+)$")
                end
                if not campId then
                    file:close()
                    return {}, CORRUPT_MSG
                end
                local target = parseStrictInt(targetStr, 1, 1000000)
                local hyst = parseStrictInt(hystStr, 0, 50)
                local baseStock, batchCount, completed = nil, nil, nil
                if isBatchRow then
                    baseStock = parseStrictInt(baseStr, 0, 1000000)
                    batchCount = parseStrictInt(batchStr, 1, 1000000)
                    if not baseStock or not batchCount then
                        file:close()
                        return {}, CORRUPT_MSG
                    end
                    completed = (completedStr == "1")
                end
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
                    priority = priority,
                    hysteresisPct = hyst,
                    baseStock = baseStock,
                    batchCount = batchCount,
                    completed = completed,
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
                        priority = 0,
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
        local priority = parseStrictInt(g.priority == nil and 0 or g.priority, -1, 1)
        if priority == nil then return nil, "无效的目标优先级: " .. tostring(g.priority) end
        local baseStock, batchCount, completed = nil, nil, nil
        if g.batchCount ~= nil then
            batchCount = parseStrictInt(g.batchCount, 1, 1000000)
            if not batchCount then
                return nil, "无效的批次数量: " .. tostring(g.batchCount)
            end
            baseStock = parseStrictInt(g.baseStock == nil and 0 or g.baseStock, 0, 1000000)
            if not baseStock then
                return nil, "无效的基准库存: " .. tostring(g.baseStock)
            end
            completed = (g.completed == true)
        end
        sorted[#sorted + 1] = {
            campId = campId,
            itemId = g.itemId,
            target = target,
            enabled = g.enabled ~= false,
            priority = priority,
            hysteresisPct = hyst,
            baseStock = baseStock,
            batchCount = batchCount,
            completed = completed,
        }
    end
    sortGoals(sorted)
    local lines = { HEADER }
    for _, g in ipairs(sorted) do
        local fields = {g.campId, g.itemId, tostring(g.target), g.enabled and "1" or "0", tostring(g.hysteresisPct)}
        if g.batchCount ~= nil then
            fields[6], fields[7], fields[8] = tostring(g.baseStock or 0), tostring(g.batchCount), g.completed and "1" or "0"
        end
        if g.priority ~= 0 then fields[#fields + 1] = "p" .. g.priority end
        lines[#lines + 1] = table.concat(fields, "\t")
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
    local priority = parseStrictInt(opts.priority, -1, 1)
    if opts.priority ~= nil and priority == nil then return false, "目标优先级无效" end
    local parsedBatch, parsedBase = nil, nil
    if opts.batchCount ~= nil and opts.batchCount ~= false then
        parsedBatch = parseStrictInt(opts.batchCount, 1, 1000000)
        if not parsedBatch then
            return false, "批次数量必须为 1..1000000 的整数"
        end
        local rawBase = opts.baseStock == nil and 0 or opts.baseStock
        parsedBase = parseStrictInt(rawBase, 0, 1000000)
        if not parsedBase then
            return false, "基准库存必须为 0..1000000 的整数"
        end
    end
    local id = M.makeId(normCamp, itemId)
    for _, entry in ipairs(goalList) do
        if entry.id == id or (M.normalizeCampId(entry.campId) == normCamp and entry.itemId == itemId) then
            entry.id = id
            entry.campId = normCamp
            entry.target = parsedTarget
            if priority ~= nil then entry.priority = priority end
            if opts.enabled ~= nil then
                entry.enabled = opts.enabled ~= false
            end
            if opts.hysteresisPct ~= nil then
                entry.hysteresisPct = clampInt(opts.hysteresisPct, 0, 50, 10)
            end
            if parsedBatch ~= nil then
                entry.baseStock = parsedBase
                entry.batchCount = parsedBatch
                entry.completed = (opts.completed == true)
            elseif opts.batchCount == false or (opts.batchCount == nil and opts.preserveBatch ~= true) then
                entry.baseStock = nil
                entry.batchCount = nil
                entry.completed = nil
            elseif opts.completed ~= nil and entry.batchCount ~= nil then
                entry.completed = (opts.completed == true)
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
        priority = priority or 0,
        hysteresisPct = clampInt(opts.hysteresisPct, 0, 50, 10),
        baseStock = parsedBatch and parsedBase or nil,
        batchCount = parsedBatch,
        completed = parsedBatch and (opts.completed == true) or nil,
    }
    goalList[#goalList + 1] = entry
    sortGoals(goalList)
    return true, entry
end

function M.cyclePriority(goalList, goalId)
    for _, goal in ipairs(goalList) do
        if goal.id == goalId then
            local previous = goal.priority
            goal.priority = NEXT_PRIORITY[previous or 0]
            return goal, previous
        end
    end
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
        if g.enabled ~= false and g.itemId and type(g.target) == "number" and g.target > 0
            and not (g.batchCount ~= nil and g.completed == true) then
            if not targets[g.itemId] or g.target > targets[g.itemId] then
                targets[g.itemId] = g.target
            end
        end
    end
    return targets
end

function M.newRuntimeState()
    return { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {}, readySkips = {} }
end

function M.recordArbitration(runtime, selectedGoalId, goalDiagnostics, sharedGoalIds)
    local previous, skipped = runtime.readySkips or {}, {}
    for goalId, diagnostic in pairs(goalDiagnostics) do
        if goalId ~= selectedGoalId and not (sharedGoalIds and sharedGoalIds[goalId]) then
            local code = diagnostic.code
            if code == "ready" or code == "prerequisite" then
                skipped[goalId] = (previous[goalId] or 0) + 1
            elseif code == "queue" or code == "delivery" or code == "material" then
                skipped[goalId] = previous[goalId]
            end
        end
    end
    runtime.readySkips = skipped
end

function M.recordFailure(runtime, key, diagnostic, now, previousAttempts)
    now = now or os.time()
    runtime.failures = runtime.failures or {}
    runtime.lastExceptions = runtime.lastExceptions or {}
    local prev = runtime.failures[key]
    local attempts = math.max(prev and prev.attempts or 0, previousAttempts or 0) + 1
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

local HEALTHY_CODES = {
    covered = true,
    queue = true,
    delivery = true,
    ready = true,
    prerequisite = true,
    recovery = true,
}

local HEALTHY_PHASES = {
    ready = true,
    prerequisite = true,
    materials = true,
}

local HARD_RUNTIME_FAULTS = {
    stall = true,
    delivery_stall = true,
    energy = true,
    path = true,
    blocked = true,
}

local function isBlockingException(exc, pending, automation)
    if not exc or not exc.code then return false end
    local code = exc.code
    if HEALTHY_CODES[code] then return false end
    if exc.phase and HEALTHY_PHASES[exc.phase] then return false end
    if (pending or 0) > 0 and not HARD_RUNTIME_FAULTS[code] then
        return false
    end
    if automation == false and code == "access" then
        return false
    end
    return true
end

function M.evaluate(snapshot, goalList, runtime, options)
    runtime = runtime or M.newRuntimeState()
    runtime.met = runtime.met or {}
    runtime.failures = runtime.failures or {}
    runtime.lastExceptions = runtime.lastExceptions or {}
    options = options or {}

    local defaultHyst = clampInt(options.defaultHysteresisPct, 0, 50, 0)
    local diagnostic = options.diagnostic
    local automation = options.automation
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
        local isBatch = goal.batchCount ~= nil
        local baseStock = isBatch and (tonumber(goal.baseStock) or 0) or nil
        local batchCount = isBatch and math.max(1, math.floor(tonumber(goal.batchCount) or 1)) or nil
        local wasCompleted = isBatch and (goal.completed == true) or false
        local justCompleted = false

        if isBatch and wasCompleted then
            runtime.met[id] = true
        end
        if snapshot and not snapshot.incomplete then
            if isBatch then
                if goal.completed == true or runtime.met[id] == true or current >= target then
                    runtime.met[id] = true
                    goal.completed = true
                    if not wasCompleted then justCompleted = true end
                else
                    runtime.met[id] = false
                    goal.completed = false
                end
            else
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

        local batchDone = isBatch and (goal.completed == true or runtime.met[id] == true)
        local state
        if not enabled then
            state = "paused"
        elseif not snapshot or snapshot.incomplete then
            state = "syncing"
        elseif runtime.met[id] or batchDone then
            state = "met"
        elseif isBlockingException(exc, pending, automation) then
            state = "blocked"
        else
            state = "running"
        end

        local progress
        local batchProduced = nil
        if isBatch then
            if batchDone then
                batchProduced = batchCount
                progress = 1
            else
                batchProduced = math.max(0, math.min(batchCount, current - baseStock))
                progress = math.min(1, math.max(0, batchProduced / batchCount))
            end
        else
            progress = math.min(1, current / target)
        end
        local need = (state == "met" or runtime.met[id] or batchDone) and 0 or math.max(0, target - current)
        local netNeed = (state == "met" or (runtime and runtime.met and runtime.met[id]) or batchDone) and 0
            or math.max(0, target - current - pending)
        local row = {
            id = id,
            campId = campId,
            campName = campName,
            itemId = goal.itemId,
            target = target,
            current = current,
            pending = pending,
            need = need,
            netNeed = netNeed,
            mode = isBatch and "batch" or "maintain",
            progress = progress,
            enabled = enabled,
            priority = goal.priority or 0,
            hysteresisPct = hyst,
            state = state,
            exception = exc,
        }
        if isBatch then
            row.isBatch = true
            row.baseStock = baseStock
            row.batchCount = batchCount
            row.batchProduced = batchProduced
            row.completed = batchDone
            row.justCompleted = justCompleted
        end
        rows[#rows + 1] = row

        if enabled and not runtime.met[id] and not batchDone then
            activeGoals[#activeGoals + 1] = goal
            if snapshot and snapshot.stations and snapshot.recipes then
                local denom = isBatch and batchCount or target
                local weight = math.max(1, (target - current) / denom)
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

local function isCjkCode(code)
    return (code >= 0x3040 and code <= 0x30FF)
        or (code >= 0x3400 and code <= 0x4DBF)
        or (code >= 0x4E00 and code <= 0x9FFF)
end

local function isSeparatorCode(code)
    if code <= 0x20 or code == 0x7F then return true end
    if (code >= 0x21 and code <= 0x2F)
        or (code >= 0x3A and code <= 0x40)
        or (code >= 0x5B and code <= 0x60)
        or (code >= 0x7B and code <= 0x7E) then
        return true
    end
    if code == 0x00A0 or code == 0x00B7
        or code == 0x2014 or code == 0x2018 or code == 0x2019
        or code == 0x201C or code == 0x201D or code == 0x2026 or code == 0x2027
        or code == 0x3000 or code == 0x3001 or code == 0x3002
        or (code >= 0x3008 and code <= 0x301F) or code == 0x30FB
        or (code >= 0xFF01 and code <= 0xFF0F)
        or (code >= 0xFF1A and code <= 0xFF20)
        or (code >= 0xFF3B and code <= 0xFF40)
        or (code >= 0xFF5B and code <= 0xFF65) then
        return true
    end
    return false
end

local function normalizeCodepoint(code)
    if code >= 0x41 and code <= 0x5A then
        return code + 32
    end
    if code >= 0xFF10 and code <= 0xFF19 then
        return code - 0xFF10 + 0x30
    end
    if code >= 0xFF21 and code <= 0xFF3A then
        return code - 0xFF21 + 0x61
    end
    if code >= 0xFF41 and code <= 0xFF5A then
        return code - 0xFF41 + 0x61
    end
    return code
end

function M.normalizeSearchQuery(raw)
    local s = type(raw) == "string" and raw or tostring(raw or "")
    local rawEmpty = (s:match("^%s*$") ~= nil)
    local tokens = {}
    local curToken = {}
    local compactChars = {}
    local cjkChars = {}
    local compactCodes = {}
    local cjkCodes = {}

    local function flushToken()
        if #curToken > 0 then
            tokens[#tokens + 1] = table.concat(curToken)
            curToken = {}
        end
    end

    local ok = pcall(function()
        for _, rawCode in utf8.codes(s) do
            if isSeparatorCode(rawCode) then
                flushToken()
            else
                local code = normalizeCodepoint(rawCode)
                local ch = utf8.char(code)
                curToken[#curToken + 1] = ch
                compactChars[#compactChars + 1] = ch
                compactCodes[#compactCodes + 1] = code
                if isCjkCode(code) then
                    cjkChars[#cjkChars + 1] = ch
                    cjkCodes[#cjkCodes + 1] = code
                end
            end
        end
        flushToken()
    end)

    if not ok then
        tokens, compactChars, cjkChars, compactCodes, cjkCodes = {}, {}, {}, {}, {}
        local asciiClean = s:lower():gsub("[^%w]+", " ")
        for tok in asciiClean:gmatch("%S+") do
            tokens[#tokens + 1] = tok
            compactChars[#compactChars + 1] = tok
            for i = 1, #tok do
                compactCodes[#compactCodes + 1] = tok:byte(i)
            end
        end
    end

    return {
        raw = s,
        rawEmpty = rawEmpty,
        tokens = tokens,
        compact = table.concat(compactChars),
        cjkCore = table.concat(cjkChars),
        compactCodes = compactCodes,
        cjkCodes = cjkCodes,
    }
end

local function isOrderedSubsequence(needleCodes, hayCodes)
    local nLen = #needleCodes
    local hLen = #hayCodes
    if nLen == 0 or hLen < nLen then return false end
    local ni = 1
    for hi = 1, hLen do
        if hayCodes[hi] == needleCodes[ni] then
            ni = ni + 1
            if ni > nLen then return true end
        end
    end
    return false
end

function M.scoreSearchMatch(query, label, itemId)
    local q = type(query) == "table" and query.compact ~= nil and query or M.normalizeSearchQuery(query)
    local compact = q.compact
    if q.rawEmpty or compact == "" then return 1 end

    local lbl = M.normalizeSearchQuery(label or "")
    local idNorm = M.normalizeSearchQuery(itemId or "")
    local normLabel = lbl.compact
    local normId = idNorm.compact

    -- Tier 1: Exact (100)
    if normLabel == compact or normId == compact then
        return 100
    end

    -- Tier 2: Prefix (80)
    local cLen = #compact
    if (normLabel ~= "" and normLabel:sub(1, cLen) == compact)
        or (normId ~= "" and normId:sub(1, cLen) == compact) then
        return 80
    end

    -- Tier 3: Substring (60)
    if (normLabel ~= "" and normLabel:find(compact, 1, true) ~= nil)
        or (normId ~= "" and normId:find(compact, 1, true) ~= nil) then
        return 60
    end

    -- Tier 4: Multi-token AND (50)
    if #q.tokens >= 2 then
        local allFound = true
        for i = 1, #q.tokens do
            local tok = q.tokens[i]
            if not ((normLabel ~= "" and normLabel:find(tok, 1, true) ~= nil)
                or (normId ~= "" and normId:find(tok, 1, true) ~= nil)) then
                allFound = false
                break
            end
        end
        if allFound then return 50 end
    end

    -- Tier 5a: CJK-core exact (48) / substring (45) when mixed with ASCII/noise
    local cjkCore = q.cjkCore
    if cjkCore ~= "" and cjkCore ~= compact then
        if normLabel == cjkCore or lbl.cjkCore == cjkCore then
            return 48
        end
        if normLabel ~= "" and normLabel:find(cjkCore, 1, true) ~= nil then
            return 45
        end
    end

    -- Tier 5b: Ordered UTF-8 subsequence (35)
    if #q.compactCodes >= 2 then
        if isOrderedSubsequence(q.compactCodes, lbl.compactCodes)
            or isOrderedSubsequence(q.compactCodes, idNorm.compactCodes) then
            return 35
        end
    end

    -- Tier 6: CJK bigram / >=50% char overlap fallback (10..29)
    local qCjk = q.cjkCodes
    local lCjk = lbl.cjkCodes
    if #qCjk >= 2 and #lCjk >= 2 then
        local lblCounts = {}
        for i = 1, #lCjk do
            local cp = lCjk[i]
            lblCounts[cp] = (lblCounts[cp] or 0) + 1
        end
        local matched = 0
        for i = 1, #qCjk do
            local cp = qCjk[i]
            local avail = lblCounts[cp]
            if avail and avail > 0 then
                lblCounts[cp] = avail - 1
                matched = matched + 1
            end
        end
        local charRatio = matched / #qCjk
        if matched >= 2 and charRatio >= 0.5 then
            local lblBigrams = {}
            for i = 1, #lCjk - 1 do
                lblBigrams[lCjk[i] * 0x100000 + lCjk[i + 1]] = true
            end
            local bigramHits = 0
            local qBigrams = #qCjk - 1
            for i = 1, qBigrams do
                if lblBigrams[qCjk[i] * 0x100000 + qCjk[i + 1]] then
                    bigramHits = bigramHits + 1
                end
            end
            local bigramRatio = qBigrams > 0 and (bigramHits / qBigrams) or 0
            local base = 10 + math.floor(charRatio * 10 + 0.5)
            local bonus = bigramHits > 0 and math.min(9, 6 + math.floor(bigramRatio * 3 + 0.5)) or 0
            return math.max(10, math.min(29, base + bonus))
        end
    end

    return 0
end

return M
