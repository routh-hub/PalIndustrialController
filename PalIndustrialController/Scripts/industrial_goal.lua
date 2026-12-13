local util = require("industrial_util")

local M = {}

local HEADER = "PalIndustrialGoals\t1"
local BATCH_HEADER = "PalIndustrialGoals\t2"
local CORRUPT_MSG = "目标配置文件损坏 · 补货已暂停"
local BACKOFF_DELAYS = { 15, 30, 60 }
local NEXT_PRIORITY = { [0] = 1, [1] = -1, [-1] = 0 }

local clampInt, parseStrictInt = util.clampInt, util.parseStrictInt
M.normalizeCampId = util.normalizeCampId
M.campStock = util.campStock
M.campPending = util.campPending

function M.makeId(campId, itemId) return M.normalizeCampId(campId) .. ":" .. tostring(itemId) end
function M.isSustained(goal) return type(goal) == "table" and goal.batchCount == nil end
function M.playerDemandId(goal)
    local id = "plr:" .. (goal.id or M.makeId(goal.campId, goal.itemId))
    return goal.batchId and (id .. ":" .. goal.batchId) or id
end

function M.applyDelivery(goalList, allocation)
    for _, goal in ipairs(goalList) do
        if goal.batchCount and M.playerDemandId(goal) == allocation.demandId then
            goal.deliveredQty = math.max(goal.deliveredQty or 0, math.min(allocation.completedQty, goal.batchCount))
            if allocation.completed and goal.deliveredQty >= goal.batchCount then goal.completed = true end
            return true
        end
    end
    return false
end

local function newBatchId()
    return ("%x-%08x-%08x"):format(os.time(), math.random(0, 0x7fffffff), math.random(0, 0x7fffffff))
end

local function sortGoals(list)
    table.sort(list, function(a, b)
        if a.campId ~= b.campId then return a.campId < b.campId end
        return a.itemId < b.itemId
    end)
    return list
end

local function isDigits(v) return type(v) == "string" and v:match("^%d+$") ~= nil end

local function validateGoalFields(rawCamp, itemId, target, priority, batchCount, baseStock, strictDigits)
    if strictDigits and (type(rawCamp) ~= "string" or rawCamp == "") then return nil, "campId" end
    local campId = M.normalizeCampId(rawCamp)
    if not campId:match("^[%w_%-%*]+$") then return nil, "campId" end
    if type(itemId) ~= "string" or not itemId:match("^[%w_%-]+$") then return nil, "itemId" end
    if strictDigits and not isDigits(target) then return nil, "target" end
    local parsedTarget = parseStrictInt(target, 1, 1000000)
    if not parsedTarget then return nil, "target" end
    local parsedPriority = priority == nil and 0 or parseStrictInt(priority, -1, 1)
    if parsedPriority == nil then return nil, "priority" end
    local parsedBatch, parsedBase = nil, nil
    if batchCount ~= nil and batchCount ~= false then
        if strictDigits and not isDigits(batchCount) then return nil, "batchCount" end
        parsedBatch = parseStrictInt(batchCount, 1, 1000000)
        if not parsedBatch then return nil, "batchCount" end
        local rawBase = baseStock == nil and 0 or baseStock
        if strictDigits and not isDigits(rawBase) then return nil, "baseStock" end
        parsedBase = parseStrictInt(rawBase, 0, 1000000)
        if not parsedBase then return nil, "baseStock" end
    end
    return { campId = campId, itemId = itemId, target = parsedTarget, priority = parsedPriority, batchCount = parsedBatch, baseStock = parsedBase }
end

function M.read(path, readLegacyTargets)
    local goals, seen = {}, {}
    if path then
        local lines, status, _, source = util.readTsvLines(path)
        if status == "open_error" then return {}, CORRUPT_MSG end
        if status == "ok" then
            local withProgress = lines[1] == BATCH_HEADER
            local last = #lines
            if withProgress then
                if source == "previous" or lines[last] ~= ("END\t" .. (last - 2)) then return {}, CORRUPT_MSG end
                last = last - 1
            elseif lines[1] ~= HEADER then return {}, CORRUPT_MSG end
            for i = 2, last do
                local line = lines[i]
                if line ~= "" then
                    local cols = util.splitTabs(line)
                    local n, priority = #cols, 0
                    local batchId, deliveredQty
                    if withProgress and n >= 10 then
                        batchId = cols[n - 1]:match("^b:([%x%-]+)$")
                        deliveredQty = parseStrictInt(cols[n], 0, 1000000)
                        if not batchId or #batchId > 48 or deliveredQty == nil then return {}, CORRUPT_MSG end
                        if batchId == "-" then batchId = nil end
                        n = n - 2
                    end
                    if n == 6 or n == 9 then
                        local pStr = cols[n]
                        if pStr == "p1" then priority = 1
                        elseif pStr == "p-1" then priority = -1
                        else return {}, CORRUPT_MSG end
                        n = n - 1
                    end
                    if n ~= 5 and n ~= 7 and n ~= 8 then return {}, CORRUPT_MSG end
                    local isBatch, enabledStr = n >= 7, cols[4]
                    local completedStr = n == 8 and cols[8] or (isBatch and "0" or nil)
                    if (enabledStr ~= "0" and enabledStr ~= "1")
                        or (isBatch and completedStr ~= "0" and completedStr ~= "1")
                        or not isDigits(cols[5]) then
                        return {}, CORRUPT_MSG
                    end
                    local hyst = parseStrictInt(cols[5], 0, 50)
                    local parsed = hyst and validateGoalFields(cols[1], cols[2], cols[3], priority,
                        isBatch and cols[7] or nil, isBatch and cols[6] or nil, true) or nil
                    if not parsed then return {}, CORRUPT_MSG end
                    if deliveredQty ~= nil and (not parsed.batchCount or deliveredQty > parsed.batchCount) then return {}, CORRUPT_MSG end
                    local id = M.makeId(parsed.campId, parsed.itemId)
                    if seen[id] then return {}, CORRUPT_MSG end
                    seen[id] = true
                    local completed = nil
                    if isBatch then completed = (completedStr == "1") end
                    goals[#goals + 1] = {
                        id = id, campId = parsed.campId, itemId = parsed.itemId, target = parsed.target,
                        enabled = enabledStr == "1", priority = parsed.priority, hysteresisPct = hyst,
                        baseStock = parsed.baseStock, batchCount = parsed.batchCount, completed = completed,
                        batchId = batchId, deliveredQty = deliveredQty,
                    }
                end
            end
            return sortGoals(goals)
        end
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
                    goals[#goals + 1] = { id = id, campId = "*", itemId = itemId, target = parsedTarget, enabled = true, priority = 0, hysteresisPct = 0 }
                end
            end
        end
    end
    return sortGoals(goals)
end

local WRITE_ERR = {
    campId = "无效的据点 ID: ", itemId = "无效的物品 ID: ", target = "无效的目标数量: ",
    priority = "无效的目标优先级: ", batchCount = "无效的批次数量: ", baseStock = "无效的基准库存: ",
}
local UPSERT_ERR = {
    campId = "据点 ID 格式无效", itemId = "物品 ID 格式无效", target = "目标数量必须为 1..1000000 的整数",
    priority = "目标优先级无效", batchCount = "批次数量必须为 1..1000000 的整数", baseStock = "基准库存必须为 0..1000000 的整数",
}

function M.write(path, goalList, replaceFn)
    local writer = replaceFn or require("industrial_journal").replace
    local sorted, withProgress = {}, false
    for _, g in ipairs(goalList or {}) do
        local parsed, errField = validateGoalFields(g.campId, g.itemId, g.target, g.priority, g.batchCount, g.baseStock, false)
        if not parsed then return nil, (WRITE_ERR[errField] or "无效的目标字段: ") .. tostring(g[errField]) end
        local completed = nil
        if parsed.batchCount ~= nil then completed = (g.completed == true) end
        local batchId, deliveredQty
        if parsed.batchCount ~= nil then
            batchId, deliveredQty = g.batchId, g.deliveredQty
            if batchId ~= nil and (type(batchId) ~= "string" or #batchId > 48 or batchId == "-"
                or not batchId:match("^[%x%-]+$")) then return nil, "invalid_batch_id" end
            if deliveredQty ~= nil and not parseStrictInt(deliveredQty, 0, parsed.batchCount) then return nil, "invalid_batch_progress" end
            withProgress = withProgress or batchId ~= nil or deliveredQty ~= nil
        end
        sorted[#sorted + 1] = {
            campId = parsed.campId, itemId = parsed.itemId, target = parsed.target, enabled = g.enabled ~= false,
            priority = parsed.priority, hysteresisPct = clampInt(g.hysteresisPct, 0, 50, 0),
            baseStock = parsed.baseStock, batchCount = parsed.batchCount, completed = completed,
            batchId = batchId, deliveredQty = deliveredQty,
        }
    end
    sortGoals(sorted)
    local lines = { withProgress and BATCH_HEADER or HEADER }
    for _, g in ipairs(sorted) do
        local fields = { g.campId, g.itemId, tostring(g.target), g.enabled and "1" or "0", tostring(g.hysteresisPct) }
        if g.batchCount ~= nil then
            fields[6], fields[7], fields[8] = tostring(g.baseStock or 0), tostring(g.batchCount), g.completed and "1" or "0"
        end
        if g.priority ~= 0 then fields[#fields + 1] = "p" .. g.priority end
        if g.batchId ~= nil or g.deliveredQty ~= nil then
            fields[#fields + 1], fields[#fields + 2] = "b:" .. (g.batchId or "-"), tostring(g.deliveredQty or 0)
        end
        lines[#lines + 1] = table.concat(fields, "\t")
    end
    if withProgress then lines[#lines + 1] = "END\t" .. (#lines - 1) end
    return writer(path, lines)
end

function M.upsert(goalList, campId, itemId, target, opts)
    opts = opts or {}
    local parsed, errField = validateGoalFields(campId, itemId, target, opts.priority, opts.batchCount, opts.baseStock, false)
    if not parsed then return false, UPSERT_ERR[errField] or "目标字段无效" end
    local id = M.makeId(parsed.campId, parsed.itemId)
    for _, entry in ipairs(goalList) do
        if entry.id == id or (M.normalizeCampId(entry.campId) == parsed.campId and entry.itemId == parsed.itemId) then
            entry.id, entry.campId, entry.target = id, parsed.campId, parsed.target
            if opts.priority ~= nil then entry.priority = parsed.priority end
            if opts.enabled ~= nil then entry.enabled = opts.enabled ~= false end
            if opts.hysteresisPct ~= nil then entry.hysteresisPct = clampInt(opts.hysteresisPct, 0, 50, 10) end
            if parsed.batchCount ~= nil then
                if opts.newBatch == true or (entry.batchId and (not entry.batchCount
                    or (entry.completed and opts.completed ~= true) or entry.baseStock ~= parsed.baseStock)) then
                    entry.batchId, entry.deliveredQty = newBatchId(), 0
                elseif entry.deliveredQty then
                    entry.deliveredQty = math.min(entry.deliveredQty, parsed.batchCount)
                end
                entry.baseStock, entry.batchCount, entry.completed = parsed.baseStock, parsed.batchCount, opts.completed == true
            elseif opts.batchCount == false or (opts.batchCount == nil and opts.preserveBatch ~= true) then
                entry.baseStock, entry.batchCount, entry.completed = nil, nil, nil
                entry.batchId, entry.deliveredQty = nil, nil
            elseif opts.completed ~= nil and entry.batchCount ~= nil then
                entry.completed = opts.completed == true
            end
            sortGoals(goalList)
            return true, entry
        end
    end
    local completed = nil
    if parsed.batchCount ~= nil then completed = (opts.completed == true) end
    local entry = {
        id = id, campId = parsed.campId, itemId = parsed.itemId, target = parsed.target,
        enabled = opts.enabled ~= false, priority = opts.priority ~= nil and parsed.priority or 0,
        hysteresisPct = clampInt(opts.hysteresisPct, 0, 50, 10),
        baseStock = parsed.batchCount and parsed.baseStock or nil,
        batchCount = parsed.batchCount, completed = completed,
        batchId = parsed.batchCount and opts.newBatch == true and newBatchId() or nil,
        deliveredQty = parsed.batchCount and opts.newBatch == true and 0 or nil,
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
        if entry.id == goalId then table.remove(goalList, i); return true end
    end
    return false
end

function M.toggle(goalList, goalId)
    for _, entry in ipairs(goalList or {}) do
        if entry.id == goalId then entry.enabled = not (entry.enabled ~= false); return entry end
    end
    return nil
end

function M.toLegacyTargets(goalList)
    local targets = {}
    for _, g in ipairs(goalList or {}) do
        if g.enabled ~= false and g.itemId and type(g.target) == "number" and g.target > 0
            and not (g.batchCount ~= nil and g.completed == true) then
            if not targets[g.itemId] or g.target > targets[g.itemId] then targets[g.itemId] = g.target end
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
    local record = { untilTime = now + delay, attempts = attempts, escalated = attempts >= 3, diagnostic = diagnostic }
    runtime.failures[key], runtime.lastExceptions[key] = record, diagnostic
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
        if rec.untilTime and rec.untilTime <= now then runtime.failures[key] = nil end
    end
end

local HEALTHY_CODES = { covered = true, queue = true, delivery = true, ready = true, prerequisite = true, recovery = true }
local HEALTHY_PHASES = { ready = true, prerequisite = true, materials = true }
local HARD_RUNTIME_FAULTS = { stall = true, delivery_stall = true, energy = true, path = true, blocked = true }

local function isBlockingException(exc, pending, automation)
    if not exc or not exc.code then return false end
    local code = exc.code
    if HEALTHY_CODES[code] or (exc.phase and HEALTHY_PHASES[exc.phase]) then return false end
    if (pending or 0) > 0 and not HARD_RUNTIME_FAULTS[code] then return false end
    return not (automation == false and code == "access")
end

local function fastCampPending(snapshot, bufIdx, campId, itemId)
    if not snapshot or not itemId then return 0 end
    if campId == "*" then return (snapshot.pending and snapshot.pending[itemId]) or 0 end
    local campBuf = bufIdx and bufIdx.byCamp[campId]
    local total = (campBuf and campBuf[itemId]) or 0
    return total + util.campInTransit(snapshot, campId, itemId)
end

local function accumulateSuitabilityDemands(snapshot, demandGoals, neededItems, suitabilityDemands)
    if #demandGoals == 0 or not snapshot or not snapshot.stations or not snapshot.recipes then return end
    local stations, recipes = snapshot.stations, snapshot.recipes
    local itemSuitAll, itemSuitByCamp, seenStamp = {}, {}, {}
    for s = 1, #stations do
        local st = stations[s]
        local suit = st.workSuitability
        if suit and st.recipes then
            local stCamp = st.camp
            for recipeId in pairs(st.recipes) do
                local out = recipes[recipeId] and recipes[recipeId].output
                if out and neededItems[out] and seenStamp[out] ~= s then
                    seenStamp[out] = s
                    local allMap = itemSuitAll[out]
                    if not allMap then allMap = {}; itemSuitAll[out] = allMap end
                    allMap[suit] = (allMap[suit] or 0) + 1
                    if stCamp then
                        local byCamp = itemSuitByCamp[out]
                        if not byCamp then byCamp = {}; itemSuitByCamp[out] = byCamp end
                        local cm = byCamp[stCamp]
                        if not cm then cm = {}; byCamp[stCamp] = cm end
                        cm[suit] = (cm[suit] or 0) + 1
                    end
                end
            end
        end
    end
    for i = 1, #demandGoals do
        local dg = demandGoals[i]
        local suitMap = dg.campId == "*" and itemSuitAll[dg.itemId]
            or (itemSuitByCamp[dg.itemId] and itemSuitByCamp[dg.itemId][dg.campId])
        if suitMap then
            for suit, cnt in pairs(suitMap) do
                suitabilityDemands[suit] = (suitabilityDemands[suit] or 0) + dg.weight * cnt
            end
        end
    end
end

function M.evaluate(snapshot, goalList, runtime, options)
    runtime = runtime or M.newRuntimeState()
    runtime.met = runtime.met or {}
    runtime.failures = runtime.failures or {}
    runtime.lastExceptions = runtime.lastExceptions or {}
    options = options or {}

    local defaultHyst = clampInt(options.defaultHysteresisPct, 0, 50, 0)
    local diagnostic, automation = options.diagnostic, options.automation
    local bufIdx = snapshot and util.buildStationBufferedIndex(snapshot) or nil
    local rows, activeGoals, suitabilityDemands, demandGoals, neededItems = {}, {}, {}, {}, {}

    for _, goal in ipairs(goalList or {}) do
        local campId = M.normalizeCampId(goal.campId)
        local id = goal.id or M.makeId(campId, goal.itemId)
        local camp = campId ~= "*" and snapshot and snapshot.campById and snapshot.campById[campId] or nil
        local campName = campId == "*" and "全公会" or (camp and camp.name or campId)
        local target = (type(goal.target) == "number" and goal.target > 0) and goal.target or 1
        local hyst = goal.hysteresisPct ~= nil and clampInt(goal.hysteresisPct, 0, 50, defaultHyst) or defaultHyst
        local enabled = goal.enabled ~= false
        local current = M.campStock(snapshot, campId, goal.itemId)
        local pending = fastCampPending(snapshot, bufIdx, campId, goal.itemId)
        local isBatch = goal.batchCount ~= nil
        local baseStock = isBatch and (tonumber(goal.baseStock) or 0) or nil
        local batchCount = isBatch and math.max(1, math.floor(tonumber(goal.batchCount) or 1)) or nil
        local wasCompleted, justCompleted = isBatch and (goal.completed == true) or false, false
        local confirmed = isBatch and goal.batchId and clampInt(goal.deliveredQty, 0, batchCount, 0)

        -- A new generation shares its camp/item key with older batches, not
        -- their receipts. Ambient stock can also belong to another demand.
        if confirmed then
            goal.completed = confirmed >= batchCount
            runtime.met[id], justCompleted = goal.completed, goal.completed and not wasCompleted
        elseif isBatch and wasCompleted then
            runtime.met[id] = true
        elseif snapshot and not snapshot.incomplete then
            if isBatch then
                if runtime.met[id] == true or current >= target then
                    runtime.met[id], goal.completed = true, true
                    justCompleted = true
                else
                    runtime.met[id], goal.completed = false, false
                end
            elseif current >= target then
                runtime.met[id] = true
            elseif runtime.met[id] then
                if current + pending <= target - math.max(1, math.ceil(target * hyst / 100)) then runtime.met[id] = false end
            else
                runtime.met[id] = false
            end
        end

        local stallDiag
        if campId ~= "*" and runtime.stallDiagnosticsByCamp then
            local campStalls = runtime.stallDiagnosticsByCamp[campId]
            stallDiag = campStalls and campStalls[goal.itemId]
        else
            stallDiag = runtime.stallDiagnostics and runtime.stallDiagnostics[goal.itemId]
            if stallDiag and campId ~= "*" and stallDiag.camp and stallDiag.camp ~= campId then stallDiag = nil end
        end
        local exc = stallDiag or (runtime.goalDiagnostics and runtime.goalDiagnostics[id]) or runtime.lastExceptions[id]
        if not exc and diagnostic and (diagnostic.goalId == id or (not diagnostic.goalId and diagnostic.goal == goal.itemId)) then
            exc = diagnostic
        end

        local batchDone = isBatch and (goal.completed == true or runtime.met[id] == true)
        local state = (not enabled and "paused")
            or ((not snapshot or snapshot.incomplete) and "syncing")
            or ((runtime.met[id] or batchDone) and "met")
            or (isBlockingException(exc, pending, automation) and "blocked")
            or "running"

        local batchProduced = isBatch and (confirmed or batchDone and batchCount or math.max(0, math.min(batchCount, current - baseStock))) or nil
        local progress = isBatch and (batchDone and 1 or math.min(1, math.max(0, batchProduced / batchCount))) or math.min(1, current / target)
        local isMet = state == "met" or runtime.met[id] or batchDone
        local need = isMet and 0 or (confirmed and batchCount - confirmed or math.max(0, target - current))
        local row = {
            id = id, campId = campId, campName = campName, itemId = goal.itemId, target = target,
            current = current, pending = pending, need = need, netNeed = math.max(0, need - pending),
            mode = isBatch and "batch" or "maintain", progress = progress, enabled = enabled,
            priority = goal.priority or 0, hysteresisPct = hyst, state = state, exception = exc,
        }
        if isBatch then
            row.isBatch, row.baseStock, row.batchCount = true, baseStock, batchCount
            row.batchProduced, row.completed, row.justCompleted = batchProduced, batchDone, justCompleted
        end
        rows[#rows + 1] = row

        if enabled and not runtime.met[id] and not batchDone then
            activeGoals[#activeGoals + 1] = goal
            demandGoals[#demandGoals + 1] = { campId = campId, itemId = goal.itemId, weight = math.max(1, need / (isBatch and batchCount or target)) }
            neededItems[goal.itemId] = true
        end
    end

    accumulateSuitabilityDemands(snapshot, demandGoals, neededItems, suitabilityDemands)
    return { rows = rows, activeGoals = activeGoals, suitabilityDemands = suitabilityDemands }
end

local function isCjkCode(code)
    return (code >= 0x3040 and code <= 0x30FF) or (code >= 0x3400 and code <= 0x4DBF) or (code >= 0x4E00 and code <= 0x9FFF)
end

local function isSeparatorCode(code)
    if code <= 0x20 or code == 0x7F or (code >= 0x21 and code <= 0x2F) or (code >= 0x3A and code <= 0x40)
        or (code >= 0x5B and code <= 0x60) or (code >= 0x7B and code <= 0x7E) then
        return true
    end
    return code == 0x00A0 or code == 0x00B7 or code == 0x2014 or code == 0x2018 or code == 0x2019
        or code == 0x201C or code == 0x201D or code == 0x2026 or code == 0x2027
        or code == 0x3000 or code == 0x3001 or code == 0x3002 or (code >= 0x3008 and code <= 0x301F) or code == 0x30FB
        or (code >= 0xFF01 and code <= 0xFF0F) or (code >= 0xFF1A and code <= 0xFF20)
        or (code >= 0xFF3B and code <= 0xFF40) or (code >= 0xFF5B and code <= 0xFF65)
end

local function normalizeCodepoint(code)
    if code >= 0x41 and code <= 0x5A then return code + 32 end
    if code >= 0xFF10 and code <= 0xFF19 then return code - 0xFF10 + 0x30 end
    if code >= 0xFF21 and code <= 0xFF3A then return code - 0xFF21 + 0x61 end
    if code >= 0xFF41 and code <= 0xFF5A then return code - 0xFF41 + 0x61 end
    return code
end

local function parseUtf8Into(s, tokens, compactChars, cjkChars, compactCodes, cjkCodes)
    local curToken = {}
    for _, rawCode in utf8.codes(s) do
        if isSeparatorCode(rawCode) then
            if #curToken > 0 then tokens[#tokens + 1] = table.concat(curToken); curToken = {} end
        else
            local code = normalizeCodepoint(rawCode)
            local ch = utf8.char(code)
            curToken[#curToken + 1], compactChars[#compactChars + 1], compactCodes[#compactCodes + 1] = ch, ch, code
            if isCjkCode(code) then cjkChars[#cjkChars + 1], cjkCodes[#cjkCodes + 1] = ch, code end
        end
    end
    if #curToken > 0 then tokens[#tokens + 1] = table.concat(curToken) end
end

function M.normalizeSearchQuery(raw)
    local s = type(raw) == "string" and raw or tostring(raw or "")
    local rawEmpty = s:match("^%s*$") ~= nil
    if not s:find("[\128-\255]") then
        local tokens, compactCodes = {}, {}
        for tok in s:lower():gmatch("[0-9a-z]+") do tokens[#tokens + 1] = tok end
        local compact = table.concat(tokens)
        for i = 1, #compact do compactCodes[i] = compact:byte(i) end
        return { raw = s, rawEmpty = rawEmpty, tokens = tokens, compact = compact, cjkCore = "", compactCodes = compactCodes, cjkCodes = {} }
    end
    local tokens, compactChars, cjkChars, compactCodes, cjkCodes = {}, {}, {}, {}, {}
    if not pcall(parseUtf8Into, s, tokens, compactChars, cjkChars, compactCodes, cjkCodes) then
        tokens, compactChars, cjkChars, compactCodes, cjkCodes = {}, {}, {}, {}, {}
        for tok in s:lower():gsub("[^%w]+", " "):gmatch("%S+") do
            tokens[#tokens + 1], compactChars[#compactChars + 1] = tok, tok
            for i = 1, #tok do compactCodes[#compactCodes + 1] = tok:byte(i) end
        end
    end
    return {
        raw = s, rawEmpty = rawEmpty, tokens = tokens, compact = table.concat(compactChars),
        cjkCore = table.concat(cjkChars), compactCodes = compactCodes, cjkCodes = cjkCodes,
    }
end

local NORM_CACHE_MAX = 2048
local normTextCache, normCacheSize = {}, 0

local function normalizeCached(raw)
    if type(raw) == "table" and raw.compact ~= nil then return raw end
    local s = type(raw) == "string" and raw or tostring(raw or "")
    local cached = normTextCache[s]
    if cached then return cached end
    local norm = M.normalizeSearchQuery(s)
    if normCacheSize >= NORM_CACHE_MAX then normTextCache, normCacheSize = {}, 0 end
    normTextCache[s], normCacheSize = norm, normCacheSize + 1
    return norm
end

local function isOrderedSubsequence(needleCodes, hayCodes)
    local nLen, hLen = #needleCodes, #hayCodes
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
    local q = normalizeCached(query)
    local compact = q.compact
    if q.rawEmpty or compact == "" then return 1 end
    if label == compact or itemId == compact then return 100 end

    local lbl, idNorm = normalizeCached(label or ""), normalizeCached(itemId or "")
    local normLabel, normId = lbl.compact, idNorm.compact
    if normLabel == compact or normId == compact then return 100 end

    local cLen = #compact
    if (normLabel ~= "" and normLabel:sub(1, cLen) == compact) or (normId ~= "" and normId:sub(1, cLen) == compact) then return 80 end
    if (normLabel ~= "" and normLabel:find(compact, 1, true) ~= nil) or (normId ~= "" and normId:find(compact, 1, true) ~= nil) then return 60 end

    if #q.tokens >= 2 then
        local allFound = true
        for i = 1, #q.tokens do
            local tok = q.tokens[i]
            if not ((normLabel ~= "" and normLabel:find(tok, 1, true) ~= nil) or (normId ~= "" and normId:find(tok, 1, true) ~= nil)) then
                allFound = false; break
            end
        end
        if allFound then return 50 end
    end

    local cjkCore = q.cjkCore
    if cjkCore ~= "" and cjkCore ~= compact then
        if normLabel == cjkCore or lbl.cjkCore == cjkCore then return 48 end
        if normLabel ~= "" and normLabel:find(cjkCore, 1, true) ~= nil then return 45 end
    end

    if #q.compactCodes >= 2 and (isOrderedSubsequence(q.compactCodes, lbl.compactCodes) or isOrderedSubsequence(q.compactCodes, idNorm.compactCodes)) then
        return 35
    end

    local qCjk, lCjk = q.cjkCodes, lbl.cjkCodes
    if #qCjk >= 2 and #lCjk >= 2 then
        local lblCounts = {}
        for i = 1, #lCjk do lblCounts[lCjk[i]] = (lblCounts[lCjk[i]] or 0) + 1 end
        local matched = 0
        for i = 1, #qCjk do
            local cp = qCjk[i]
            local avail = lblCounts[cp]
            if avail and avail > 0 then lblCounts[cp], matched = avail - 1, matched + 1 end
        end
        local charRatio = matched / #qCjk
        if matched >= 2 and charRatio >= 0.5 then
            local lblBigrams, bigramHits, qBigrams = {}, 0, #qCjk - 1
            for i = 1, #lCjk - 1 do lblBigrams[lCjk[i] * 0x100000 + lCjk[i + 1]] = true end
            for i = 1, qBigrams do
                if lblBigrams[qCjk[i] * 0x100000 + qCjk[i + 1]] then bigramHits = bigramHits + 1 end
            end
            local base = 10 + math.floor(charRatio * 10 + 0.5)
            local bonus = bigramHits > 0 and math.min(9, 6 + math.floor((qBigrams > 0 and bigramHits / qBigrams or 0) * 3 + 0.5)) or 0
            return math.max(10, math.min(29, base + bonus))
        end
    end
    return 0
end

return M
