local M = {}

local defaultMaxBatch = 20
local unlimitedBatchCap = 999999
local maxDepth = 16

local function resolveMaxBatch(options)
    if options and options.unlimitedBatch == true then
        return unlimitedBatchCap
    end
    if options and type(options.maxBatch) == "number" then
        if options.maxBatch == 0 then
            return unlimitedBatchCap
        end
        if options.maxBatch >= 1 then
            return math.min(unlimitedBatchCap, math.floor(options.maxBatch))
        end
    end
    return defaultMaxBatch
end

local roleSuitabilityBonus = {
    smelting = { [1] = true },
    manufacturing = { [5] = true },
    farming = { [2] = true, [3] = true, [10] = true },
    mining = { [8] = true, [7] = true },
}

local function sortedKeys(map)
    local keys = {}
    for key in pairs(map) do keys[#keys + 1] = key end
    table.sort(keys)
    return keys
end

local function block(code, message, item, camp, station, suitability)
    return { code = code, message = message, item = item, camp = camp, station = station, suitability = suitability }
end

local function orderStatus(snapshot, item)
    local stationId = snapshot.awaiting[item]
    local station = snapshot.stationIds[stationId]
    if station then
        if station.energyRequired and station.energyWaiting then
            return block("energy", "设备缺电，等待供电恢复", item, station.camp, station.id, 4)
        end
        if station.cannotApproach then
            return block("path", "帕鲁无法接近设备，请检查路径", item, station.camp, station.id, station.workSuitability)
        end
        if station.queueItem == item and (station.queueCount or 0) > 0 then
            return block("queue", "原版生产排队中", item, station.camp, station.id, station.workSuitability)
        end
        if station.outputItem == item and (station.outputCount or 0) > 0 then
            return block("delivery", "成品等待搬运", item, station.camp, station.id, 12)
        end
    end
    return block("delivery", "等待核验订单或入库", item, station and station.camp, stationId, 12)
end

function M.routeKey(source, destination, item)
    return source .. "/" .. destination .. "/" .. item
end

local function planItem(state, item, needed, preferredCamp, depth, visiting)
    if state.snapshot.unknownPending[item] then return nil, block("queue", "原版队列数量未知", item) end
    if state.snapshot.awaiting[item] then return nil, orderStatus(state.snapshot, item) end
    if needed <= 0 then return nil, block("queue", "等待在产物品", item) end
    if visiting[item] then return nil, block("recipe", "配方存在循环", item) end
    if depth > maxDepth or state.budget <= 0 then return nil, block("recipe", "配方依赖超过规划上限", item) end
    local choices = state.byOutput[item]
    if not choices then return nil, block("recipe", "缺少已解锁的配方或兼容设备", item) end

    local best, dependencies, reason = nil, {}, nil
    for _, choice in ipairs(choices) do
        local recipe, station = choice.recipe, choice.station
        local accessible = not state.onlyCamp or station.camp == state.onlyCamp
        local rejected = state.rejected[station.id .. "/" .. recipe.id]
        if state.disabledStations and state.disabledStations[station.id] then
            reason = reason or block("access", "设备已被手动禁用", item, station.camp, station.id, station.workSuitability)
        elseif not station.idle then
            local full = (station.outputCount or 0) > 0
            if station.energyRequired and station.energyWaiting then
                reason = reason or block("energy", "设备缺电，等待供电恢复", item, station.camp, station.id, 4)
            elseif station.cannotApproach then
                reason = reason or block("path", "帕鲁无法接近设备", item, station.camp, station.id, station.workSuitability)
            else
                reason = reason or block(full and "delivery" or "queue",
                    full and "设备有待搬产物" or "等待设备空闲", item, station.camp, station.id,
                    full and 12 or station.workSuitability)
            end
        elseif station.energyRequired and station.energyWaiting then
            reason = reason or block("energy", "空闲设备缺电，等待供电", item, station.camp, station.id, 4)
        elseif rejected then
            reason = reason or rejected.diagnostic
        else
            local camp = state.snapshot.campById[station.camp]
            local adaptiveCap = not state.unlimitedBatch and state.adaptiveBatches and state.adaptiveBatches[item]
            local batchCap = adaptiveCap or state.maxBatch
            if type(batchCap) ~= "number" or batchCap < 1 then
                batchCap = state.maxBatch
            else
                batchCap = math.min(unlimitedBatchCap, math.floor(batchCap))
            end
            local batches = math.min(batchCap, math.ceil(needed / recipe.count))
            local runnable = batches
            for _, material in ipairs(choice.materialOrder) do
                local surplus, localStock
                if state.campReserve or state.globalReserve then
                    local gReserve = state.globalReserve and state.globalReserve[material] or 0
                    local globalSurplus = math.max(0, (state.snapshot.stock[material] or 0) - gReserve)
                    local totalCampSurplus = 0
                    for _, c in ipairs(state.snapshot.camps or {}) do
                        local cr = state.campReserve and state.campReserve[c.id] and state.campReserve[c.id][material] or 0
                        totalCampSurplus = totalCampSurplus + math.max(0, (c.stock[material] or 0) - cr)
                    end
                    surplus = math.min(globalSurplus, totalCampSurplus)
                    local localReserve = state.campReserve and state.campReserve[camp.id] and state.campReserve[camp.id][material] or 0
                    local localAvail = math.max(0, (camp.stock[material] or 0) - localReserve)
                    localStock = math.min(surplus, localAvail)
                else
                    local reserve = state.goals[material] or 0
                    surplus = math.max(0, (state.snapshot.stock[material] or 0) - reserve)
                    localStock = math.min(surplus, camp.stock[material] or 0)
                end
                local units = recipe.materials[material]
                runnable = math.min(runnable, math.floor(localStock / units))
                if localStock < units then
                    dependencies[#dependencies + 1] = {
                        camp = camp.id, item = material, localStock = localStock, surplus = surplus,
                        required = units, batchNeeds = batches * units,
                    }
                end
            end
            if runnable > 0 and accessible then
                local role = state.campRoles and state.campRoles[station.camp]
                local roleMatch = role and station.workSuitability and roleSuitabilityBonus[role]
                    and roleSuitabilityBonus[role][station.workSuitability] and 1 or 0
                local tieBase = batchCap + 1
                local score = ((station.camp == preferredCamp and 2 or 0) + roleMatch) * tieBase + runnable
                if not best or best.score < score then
                    best = { kind = "produce", item = item, recipe = recipe, station = station,
                        batches = runnable, score = score }
                end
            elseif runnable > 0 then
                reason = reason or block("access", "等待进入目标据点", item, station.camp, station.id, station.workSuitability)
            end
        end
    end
    if best then return best end
    if #dependencies == 0 then
        return nil, reason or block("access", "等待进入有兼容设备的据点", item, choices[1].station.camp)
    end

    visiting[item] = true
    local checked = {}
    local firstBlock
    for _, dependency in ipairs(dependencies) do
        local key = dependency.camp .. "/" .. dependency.item .. "/" .. tostring(dependency.batchNeeds)
        if not checked[key] and state.budget > 0 then
            checked[key] = true
            state.budget = state.budget - 1
            if dependency.surplus >= dependency.required and state.onlyCamp and dependency.camp ~= state.onlyCamp then
                firstBlock = firstBlock or block("access", "进入目标据点后可调拨原料", dependency.item, dependency.camp)
            elseif dependency.surplus >= dependency.required then
                local bestSource, bestAmount
                for _, source in ipairs(state.snapshot.camps) do
                    local sourceReserve = state.campReserve and state.campReserve[source.id]
                        and state.campReserve[source.id][dependency.item] or 0
                    local sourceAvail = math.max(0, (source.stock[dependency.item] or 0) - sourceReserve)
                    local available = math.min(sourceAvail,
                        dependency.surplus - dependency.localStock, dependency.batchNeeds - dependency.localStock)
                    local route = M.routeKey(source.id, dependency.camp, dependency.item)
                    if source.id ~= dependency.camp and available > 0 then
                        if not state.rejected[route] and (not bestAmount or available > bestAmount) then
                            bestSource, bestAmount = source.id, available
                        elseif state.rejected[route] then
                            firstBlock = firstBlock or state.rejected[route].diagnostic
                        end
                    end
                end
                if bestSource then
                    visiting[item] = nil
                    return { kind = "transfer", item = dependency.item, source = bestSource,
                        destination = dependency.camp, amount = bestAmount }
                end
            else
                local pending = state.snapshot.pending[dependency.item] or 0
                local missing = dependency.batchNeeds - dependency.surplus - pending
                local action, blocked = planItem(state, dependency.item, missing, dependency.camp, depth + 1, visiting)
                if action then visiting[item] = nil; return action end
                if not state.byOutput[dependency.item] and blocked.code == "recipe" then
                    blocked = block("material", "缺料 · 无法安排上游生产", dependency.item, dependency.camp)
                end
                firstBlock = firstBlock or blocked
            end
        end
    end
    visiting[item] = nil
    return nil, firstBlock or reason or block("material", "依赖材料尚未就绪", item)
end

local function index(snapshot)
    local byOutput, materials = {}, {}
    for _, station in ipairs(snapshot.stations or {}) do
        for _, id in ipairs(sortedKeys(station.recipes or {})) do
            local recipe = snapshot.recipes and snapshot.recipes[id]
            if recipe then
                materials[id] = materials[id] or sortedKeys(recipe.materials or {})
                local choices = byOutput[recipe.output] or {}
                choices[#choices + 1] = { recipe = recipe, station = station, materialOrder = materials[id] }
                byOutput[recipe.output] = choices
            end
        end
    end
    return byOutput
end

function M.next(snapshot, goals, rejected, onlyCamp, options)
    if snapshot.incomplete then return nil, block("access", "库存未同步") end
    options = options or {}
    snapshot.recipesByOutput = snapshot.recipesByOutput or index(snapshot)
    local maxBatch = resolveMaxBatch(options)
    local unlimited = options.unlimitedBatch == true or options.maxBatch == 0
    local hysteresisPct = type(options.hysteresisPct) == "number" and options.hysteresisPct > 0 and options.hysteresisPct or 0
    local state = {
        snapshot = snapshot, goals = goals, byOutput = snapshot.recipesByOutput,
        rejected = rejected or {}, onlyCamp = onlyCamp, budget = 300,
        maxBatch = maxBatch,
        unlimitedBatch = unlimited,
        campRoles = options.campRoles,
        disabledStations = options.disabledStations,
        adaptiveBatches = options.adaptiveBatches,
    }
    local priorityBonus = options.priorityBonus or {}
    local shortage = {}
    for item, target in pairs(goals) do
        local stock = snapshot.stock[item] or 0
        local pending = snapshot.pending[item] or 0
        local needed = target - stock - pending
        local triggerGap = hysteresisPct > 0 and math.ceil(target * hysteresisPct / 100) or 1
        if needed > 0 and (pending > 0 or snapshot.awaiting[item] or needed >= triggerGap) then
            local score = (needed / target) + (priorityBonus[item] or 0)
            shortage[#shortage + 1] = { id = item, needed = needed, fraction = score }
        end
    end
    table.sort(shortage, function(a, b)
        return a.fraction > b.fraction or (a.fraction == b.fraction and a.id < b.id)
    end)
    local reason
    for _, goal in ipairs(shortage) do
        local action, blocked = planItem(state, goal.id, goal.needed, nil, 1, {})
        if action then
            action.goal = goal.id
            return action
        end
        if not reason then
            reason = { code = blocked.code, message = blocked.message, item = blocked.item,
                camp = blocked.camp, station = blocked.station, goal = goal.id, suitability = blocked.suitability }
        end
    end
    if reason then return nil, reason end
    if next(snapshot.awaiting) then return nil, orderStatus(snapshot, sortedKeys(snapshot.awaiting)[1]) end
    for item, target in pairs(goals) do
        if (snapshot.stock[item] or 0) < target then return nil, block("queue", "剩余缺口已有排队或待搬产物", item) end
    end
    return nil, block("covered", "目标已达标")
end

local function campPendingForItem(snapshot, campId, itemId)
    if campId == "*" then
        return (snapshot.pending and snapshot.pending[itemId]) or 0
    end
    local total = 0
    for _, st in ipairs(snapshot.stations or {}) do
        if st.camp == campId then
            if st.queueItem == itemId and (st.queueCount or 0) > 0 then
                total = total + st.queueCount
            end
            if st.outputItem == itemId and (st.outputCount or 0) > 0 then
                total = total + st.outputCount
            end
        end
    end
    if snapshot.inTransitByCamp and snapshot.inTransitByCamp[campId] then
        total = total + (snapshot.inTransitByCamp[campId][itemId] or 0)
    elseif snapshot.inTransit and (snapshot.inTransit[itemId] or 0) > 0 then
        local awaitingStId = snapshot.awaiting and snapshot.awaiting[itemId]
        local awaitingSt = awaitingStId and snapshot.stationIds and snapshot.stationIds[awaitingStId]
        if awaitingSt and awaitingSt.camp == campId then
            total = total + snapshot.inTransit[itemId]
        end
    end
    return total
end

function M.nextForGoals(snapshot, goalList, rejected, onlyCamp, options)
    if snapshot.incomplete then return nil, block("access", "库存未同步") end
    options = options or {}
    snapshot.recipesByOutput = snapshot.recipesByOutput or index(snapshot)
    local maxBatch = resolveMaxBatch(options)
    local unlimited = options.unlimitedBatch == true or options.maxBatch == 0
    local defaultHyst = type(options.hysteresisPct) == "number" and options.hysteresisPct > 0 and options.hysteresisPct or 0
    local runtime = options.runtime
    local priorityBonus = options.priorityBonus or {}
    local goalDiags = type(options.goalDiagnostics) == "table" and options.goalDiagnostics or nil

    local enabledGoals = {}
    local campReserve = {}
    local globalReserve = {}
    local legacyGoals = {}

    for _, goal in ipairs(goalList or {}) do
        if goal.enabled ~= false and goal.itemId and type(goal.target) == "number" and goal.target > 0 then
            local campId = (goal.campId == nil or goal.campId == "" or goal.campId == "*") and "*" or tostring(goal.campId)
            local goalId = goal.id or (campId .. ":" .. goal.itemId)
            enabledGoals[#enabledGoals + 1] = {
                id = goalId,
                campId = campId,
                itemId = goal.itemId,
                target = goal.target,
                hysteresisPct = goal.hysteresisPct,
            }
            if campId == "*" then
                if not globalReserve[goal.itemId] or goal.target > globalReserve[goal.itemId] then
                    globalReserve[goal.itemId] = goal.target
                end
            else
                campReserve[campId] = campReserve[campId] or {}
                if not campReserve[campId][goal.itemId] or goal.target > campReserve[campId][goal.itemId] then
                    campReserve[campId][goal.itemId] = goal.target
                end
            end
            if not legacyGoals[goal.itemId] or goal.target > legacyGoals[goal.itemId] then
                legacyGoals[goal.itemId] = goal.target
            end
        end
    end

    if goalDiags then
        local enabledSet = {}
        for _, g in ipairs(enabledGoals) do enabledSet[g.id] = true end
        for k in pairs(goalDiags) do
            if not enabledSet[k] then goalDiags[k] = nil end
        end
    end

    if #enabledGoals == 0 then
        return nil, block("covered", "暂无启用的目标")
    end

    local state = {
        snapshot = snapshot,
        goals = legacyGoals,
        campReserve = campReserve,
        globalReserve = globalReserve,
        byOutput = snapshot.recipesByOutput,
        rejected = rejected or {},
        onlyCamp = onlyCamp,
        budget = 300,
        maxBatch = maxBatch,
        unlimitedBatch = unlimited,
        campRoles = options.campRoles,
        disabledStations = options.disabledStations,
        adaptiveBatches = options.adaptiveBatches,
    }

    local shortage = {}
    for _, goal in ipairs(enabledGoals) do
        local isMet = runtime and runtime.met and runtime.met[goal.id] == true
        if not isMet then
            local current
            if goal.campId == "*" then
                current = (snapshot.stock and snapshot.stock[goal.itemId]) or 0
            else
                local camp = snapshot.campById and snapshot.campById[goal.campId]
                current = (camp and camp.stock and camp.stock[goal.itemId]) or 0
            end
            local pending = campPendingForItem(snapshot, goal.campId, goal.itemId)
            local needed = goal.target - current - pending
            local active = needed > 0
            if active and not (runtime and runtime.met) then
                local hyst = goal.hysteresisPct ~= nil and goal.hysteresisPct or defaultHyst
                local triggerGap = hyst > 0 and math.ceil(goal.target * hyst / 100) or 1
                active = pending > 0 or (snapshot.awaiting and snapshot.awaiting[goal.itemId]) or needed >= triggerGap
            end
            if active then
                local score = (needed / goal.target) + (priorityBonus[goal.itemId] or 0)
                shortage[#shortage + 1] = {
                    id = goal.id,
                    campId = goal.campId,
                    item = goal.itemId,
                    needed = needed,
                    fraction = score,
                }
            elseif goalDiags then
                goalDiags[goal.id] = nil
            end
        elseif goalDiags then
            goalDiags[goal.id] = nil
        end
    end

    table.sort(shortage, function(a, b)
        return a.fraction > b.fraction or (a.fraction == b.fraction and a.id < b.id)
    end)

    local chosenAction = nil
    local reason = nil
    for _, entry in ipairs(shortage) do
        local transferBlocked
        local transferableSurplus = 0
        local entryAction = nil
        -- 1. For camp-specific goals, prefer transferring surplus from another camp first
        if entry.campId ~= "*" and snapshot.campById and snapshot.campById[entry.campId] then
            local bestSource, bestAmount
            for _, src in ipairs(snapshot.camps or {}) do
                if src.id ~= entry.campId then
                    local srcRes = campReserve[src.id] and campReserve[src.id][entry.item] or 0
                    local avail = math.max(0, (src.stock[entry.item] or 0) - srcRes)
                    if avail > 0 then
                        local route = M.routeKey(src.id, entry.campId, entry.item)
                        if not state.rejected[route] then
                            transferableSurplus = transferableSurplus + avail
                            if not bestAmount or avail > bestAmount then
                                bestSource, bestAmount = src.id, avail
                            end
                        else
                            transferBlocked = transferBlocked or state.rejected[route].diagnostic
                        end
                    end
                end
            end
            if bestSource then
                if onlyCamp and entry.campId ~= onlyCamp then
                    transferBlocked = transferBlocked or block("access", "进入目标据点后可调拨成品", entry.item, entry.campId)
                else
                    entryAction = {
                        kind = "transfer",
                        item = entry.item,
                        source = bestSource,
                        destination = entry.campId,
                        amount = math.min(bestAmount, entry.needed),
                        goal = entry.item,
                        goalId = entry.id,
                        targetCamp = entry.campId,
                    }
                end
            end
        end

        -- 2. Otherwise plan recursive production only for remaining shortage beyond transferable surplus
        local blocked
        if not entryAction then
            local remainingNeeded = entry.needed - transferableSurplus
            if remainingNeeded > 0 then
                local preferredCamp = entry.campId ~= "*" and entry.campId or nil
                if chosenAction and state.budget < 64 then
                    state.budget = 64
                end
                entryAction, blocked = planItem(state, entry.item, remainingNeeded, preferredCamp, 1, {})
            end
            if entryAction then
                entryAction.goal = entry.item
                entryAction.goalId = entry.id
                entryAction.targetCamp = entry.campId
            end
        end

        if entryAction then
            if goalDiags then
                goalDiags[entry.id] = nil
                if not chosenAction then
                    chosenAction = entryAction
                end
            else
                return entryAction
            end
        else
            local diag = blocked or transferBlocked
            if diag then
                local entryDiag = {
                    code = diag.code,
                    message = diag.message,
                    item = diag.item,
                    camp = diag.camp,
                    station = diag.station,
                    goal = entry.item,
                    goalId = entry.id,
                    targetCamp = entry.campId,
                    suitability = diag.suitability,
                }
                if goalDiags then
                    goalDiags[entry.id] = entryDiag
                end
                if not reason then
                    reason = entryDiag
                end
            elseif goalDiags then
                goalDiags[entry.id] = nil
            end
        end
    end

    if chosenAction then return chosenAction end
    if reason then return nil, reason end
    if snapshot.awaiting and next(snapshot.awaiting) then
        return nil, orderStatus(snapshot, sortedKeys(snapshot.awaiting)[1])
    end
    for _, goal in ipairs(enabledGoals) do
        local isMet = runtime and runtime.met and runtime.met[goal.id] == true
        if not isMet then
            local current
            if goal.campId == "*" then
                current = (snapshot.stock and snapshot.stock[goal.itemId]) or 0
            else
                local camp = snapshot.campById and snapshot.campById[goal.campId]
                current = (camp and camp.stock and camp.stock[goal.itemId]) or 0
            end
            if current < goal.target then
                return nil, block("queue", "剩余缺口已有排队或待搬产物", goal.itemId, goal.campId ~= "*" and goal.campId or nil)
            end
        end
    end
    return nil, block("covered", "目标已达标")
end

-- Computes real inventory breakdown per item: actual, reserved (floor), available, incoming, shortfall.
function M.inventorySummary(snapshot, goals, item)
    local actual = (snapshot and snapshot.stock and snapshot.stock[item]) or 0
    local target = goals and goals[item] or nil
    local reserved = target and math.min(actual, target) or 0
    local available = math.max(0, actual - reserved)
    local incoming = (snapshot and snapshot.pending and snapshot.pending[item]) or 0
    local shortfall = target and math.max(0, target - actual - incoming) or 0
    return {
        actual = actual,
        reserved = reserved,
        available = available,
        incoming = incoming,
        shortfall = shortfall,
        target = target,
    }
end

-- Returns a short recipe dependency preview for an item (e.g., "MetalIngot×2").
function M.dependencyChain(snapshot, item, itemLabelFn)
    if not snapshot or not item then return "" end
    snapshot.recipesByOutput = snapshot.recipesByOutput or index(snapshot)
    local choices = snapshot.recipesByOutput[item]
    if not choices or not choices[1] then return "" end
    local recipe = choices[1].recipe
    local parts = {}
    for _, mat in ipairs(choices[1].materialOrder) do
        local name = itemLabelFn and itemLabelFn(mat) or mat
        parts[#parts + 1] = ("%s×%d"):format(name, recipe.materials[mat])
    end
    return table.concat(parts, " + ")
end

-- Scans unmet enabled goals and their recursive missing ingredients (up to depth 6)
-- and returns { [itemId] = missingAmount } for raw / uncraftable materials with stock < required.
function M.collectMissingMaterials(snapshot, goalList, options)
    local missing = {}
    if not snapshot or snapshot.incomplete or type(goalList) ~= "table" then
        return missing
    end
    options = options or {}
    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local maxRecDepth = type(options.maxDepth) == "number" and options.maxDepth >= 1 and math.floor(options.maxDepth) or 6
    local runtime = options.runtime
    local stockMap = snapshot.stock or {}
    local pendingMap = snapshot.pending or {}
    local budget = 256

    local function pickRecipeChoice(choices, needed)
        local bestChoice, bestScore = nil, nil
        local seenRecipe = {}
        for _, choice in ipairs(choices) do
            local r = choice.recipe
            if r and not seenRecipe[r.id] then
                seenRecipe[r.id] = true
                local batches = math.ceil(needed / math.max(1, r.count or 1))
                local totalReq, totalShort = 0, 0
                for _, mat in ipairs(choice.materialOrder) do
                    local req = batches * (r.materials[mat] or 0)
                    totalReq = totalReq + req
                    local avail = (stockMap[mat] or 0) + (pendingMap[mat] or 0)
                    if req > avail then
                        totalShort = totalShort + (req - avail)
                    end
                end
                local ratio = totalReq > 0 and (totalShort / totalReq) or 0
                if not bestChoice or ratio < bestScore then
                    bestChoice, bestScore = choice, ratio
                end
            end
        end
        return bestChoice
    end

    local reserveMap = {}
    local function walk(item, needed, depth, visiting)
        if not item or needed <= 0 or visiting[item] or budget <= 0 then return end
        budget = budget - 1
        local choices = byOutput[item]
        if not choices or #choices == 0 then
            missing[item] = (missing[item] or 0) + math.ceil(needed)
            return
        end
        if depth >= maxRecDepth then
            return
        end
        local choice = pickRecipeChoice(choices, needed)
        if not choice or not choice.recipe then
            missing[item] = (missing[item] or 0) + math.ceil(needed)
            return
        end
        local recipe = choice.recipe
        local batches = math.ceil(needed / math.max(1, recipe.count or 1))
        visiting[item] = true
        for _, mat in ipairs(choice.materialOrder) do
            local units = recipe.materials[mat] or 0
            if units > 0 then
                local req = batches * units
                local floorReserve = reserveMap[mat] or 0
                local avail = math.max(0, (stockMap[mat] or 0) - floorReserve) + (pendingMap[mat] or 0)
                local matShort = req - avail
                if matShort > 0 then
                    walk(mat, matShort, depth + 1, visiting)
                end
            end
        end
        visiting[item] = nil
    end

    -- Support both v0.5 array of goal structs and legacy { [itemId] = target } maps.
    local entries = {}
    if #goalList > 0 then
        for _, goal in ipairs(goalList) do
            if type(goal) == "table" and goal.enabled ~= false and goal.itemId
                and type(goal.target) == "number" and goal.target > 0 then
                if not reserveMap[goal.itemId] or goal.target > reserveMap[goal.itemId] then
                    reserveMap[goal.itemId] = goal.target
                end
                local campId = (goal.campId == nil or goal.campId == "" or goal.campId == "*") and "*" or tostring(goal.campId)
                local goalId = goal.id or (campId .. ":" .. goal.itemId)
                if not (runtime and runtime.met and runtime.met[goalId] == true) then
                    entries[#entries + 1] = { campId = campId, itemId = goal.itemId, target = goal.target }
                end
            end
        end
    else
        for _, itemId in ipairs(sortedKeys(goalList)) do
            local target = goalList[itemId]
            if type(target) == "number" and target > 0 then
                reserveMap[itemId] = target
                entries[#entries + 1] = { campId = "*", itemId = itemId, target = target }
            end
        end
    end

    for _, goal in ipairs(entries) do
        local current
        if goal.campId == "*" then
            current = stockMap[goal.itemId] or 0
        else
            local camp = snapshot.campById and snapshot.campById[goal.campId]
            current = (camp and camp.stock and camp.stock[goal.itemId]) or 0
        end
        local pending = campPendingForItem(snapshot, goal.campId, goal.itemId)
        local needed = goal.target - current - pending
        if needed > 0 then
            walk(goal.itemId, needed, 0, {})
        end
    end

    return missing
end

-- Pure, cycle-safe calculation of how many units of itemId can be crafted right now
-- from current guild stock, recursively respecting shared ingredients across recipes.
function M.maxCraftable(snapshot, itemId)
    if not snapshot or not itemId or type(snapshot.stock) ~= "table" then
        return 0
    end
    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local topChoices = byOutput[itemId]
    if not topChoices or #topChoices == 0 then
        return 0
    end

    local stockMap = snapshot.stock
    local maxRecDepth = 6
    local maxBatchSearch = 1000000

    local function rollback(used, log, mark)
        for i = #log, mark + 1, -1 do
            local entry = log[i]
            used[entry[1]] = entry[2]
            log[i] = nil
        end
    end

    local function addUsed(used, log, item, delta)
        local prev = used[item]
        log[#log + 1] = { item, prev }
        used[item] = (prev or 0) + delta
    end

    local nodeBudget = 512
    local function tryConsume(used, log, item, amount, depth, visiting)
        if amount <= 0 then return true end
        if nodeBudget <= 0 then return false end
        nodeBudget = nodeBudget - 1
        local avail = (stockMap[item] or 0) - (used[item] or 0)
        if avail >= amount then
            addUsed(used, log, item, amount)
            return true
        end
        if depth >= maxRecDepth or visiting[item] then
            return false
        end
        local choices = byOutput[item]
        if not choices or #choices == 0 then
            return false
        end

        local mark = #log
        if avail > 0 then
            addUsed(used, log, item, avail)
        end
        local deficit = amount - math.max(0, avail)

        visiting[item] = true
        local seenRecipe = {}
        for _, choice in ipairs(choices) do
            local r = choice.recipe
            if r and not seenRecipe[r.id] and #choice.materialOrder > 0 then
                seenRecipe[r.id] = true
                local rMark = #log
                local count = math.max(1, r.count or 1)
                local batches = math.ceil(deficit / count)
                local ok = true
                for _, mat in ipairs(choice.materialOrder) do
                    local units = r.materials[mat] or 0
                    if units > 0 then
                        if not tryConsume(used, log, mat, batches * units, depth + 1, visiting) then
                            ok = false
                            break
                        end
                    end
                end
                if ok then
                    local leftover = batches * count - deficit
                    if leftover > 0 then
                        addUsed(used, log, item, -leftover)
                    end
                    visiting[item] = nil
                    return true
                end
                rollback(used, log, rMark)
            end
        end
        visiting[item] = nil
        rollback(used, log, mark)
        return false
    end

    local bestUnits = 0
    local seenTop = {}
    for _, choice in ipairs(topChoices) do
        local r = choice.recipe
        if r and not seenTop[r.id] and #choice.materialOrder > 0 then
            seenTop[r.id] = true
            local count = math.max(1, r.count or 1)
            local function canCraftBatches(batches)
                if batches <= 0 then return true end
                nodeBudget = 512
                local used, log = { [itemId] = stockMap[itemId] or 0 }, {}
                local visiting = { [itemId] = true }
                for _, mat in ipairs(choice.materialOrder) do
                    local units = r.materials[mat] or 0
                    if units > 0 then
                        if not tryConsume(used, log, mat, batches * units, 1, visiting) then
                            return false
                        end
                    end
                end
                return true
            end

            if canCraftBatches(1) then
                local lo, hi = 1, 2
                while hi < maxBatchSearch and canCraftBatches(hi) do
                    lo = hi
                    hi = math.min(maxBatchSearch, hi * 2)
                end
                if hi == maxBatchSearch and canCraftBatches(hi) then
                    lo = hi
                else
                    while lo + 1 < hi do
                        local mid = math.floor((lo + hi) / 2)
                        if canCraftBatches(mid) then
                            lo = mid
                        else
                            hi = mid
                        end
                    end
                end
                local units = lo * count
                if units > bestUnits then
                    bestUnits = units
                end
            end
        end
    end

    return bestUnits
end

return M
