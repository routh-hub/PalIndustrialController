local M = {}
local journal = require("industrial_journal")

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
    local station = snapshot.stationIds and snapshot.stationIds[stationId]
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

local function campFloor(state, campId, item)
    return state.campReserve and state.campReserve[campId] and state.campReserve[campId][item] or 0
end

local function goalCampId(goal)
    return (goal.campId == nil or goal.campId == "") and "*" or tostring(goal.campId)
end

local function isCompletedBatch(goal, runtime, goalId)
    if type(goal) ~= "table" or goal.batchCount == nil then return false end
    if goal.completed == true then return true end
    if runtime and runtime.met and goalId and runtime.met[goalId] == true then return true end
    return false
end

local function reserveGoal(state, campId, item, target)
    local floors = state.globalReserve
    if campId ~= "*" then
        state.campReserve[campId] = state.campReserve[campId] or {}
        floors = state.campReserve[campId]
    end
    floors[item] = math.max(floors[item] or 0, target)
end

local function supply(state, item)
    local cached = state.supply[item]
    if cached then return cached end

    local snapshot = state.snapshot
    local floor = (state.globalReserve or state.goals)[item] or 0
    local stocked = (snapshot.stock and snapshot.stock[item]) or 0
    local pending = (snapshot.pending and snapshot.pending[item]) or 0
    local fresh = { camps = {}, pending = {}, undistributed = 0 }
    local awaitingStationId = snapshot.awaiting and snapshot.awaiting[item]
    local awaitingStation = awaitingStationId and snapshot.stationIds and snapshot.stationIds[awaitingStationId]
    local awaitingCamp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[item]
        or (awaitingStation and awaitingStation.camp)
    local pendingAt = {}
    local function addPending(campId, amount)
        if campId and amount and amount > 0 then pendingAt[campId] = (pendingAt[campId] or 0) + amount end
    end
    for _, station in ipairs(snapshot.stations or {}) do
        if station.queueItem == item then addPending(station.camp, station.queueCount) end
        if station.outputItem == item then addPending(station.camp, station.outputCount) end
    end
    if snapshot.inTransitByCamp then
        for campId, items in pairs(snapshot.inTransitByCamp) do addPending(campId, items[item]) end
    elseif snapshot.inTransit and (snapshot.inTransit[item] or 0) > 0 then
        addPending(awaitingCamp, snapshot.inTransit[item])
    end

    local actualCamp, futureCamp, located, unfilled = 0, 0, 0, 0
    for _, camp in ipairs(snapshot.camps or {}) do
        local actual = (camp.stock and camp.stock[item]) or 0
        local protected = campFloor(state, camp.id, item)
        local incoming = pendingAt[camp.id] or 0
        -- Order reconciliation compares the final camp delta with its recorded baseline.
        -- Do not use the baseline or partially delivered stock until the receipt is confirmed.
        local held = journal.holdsStock(snapshot, item, camp.id)
        local surplus = not held and math.max(0, actual - protected) or 0
        local future = math.max(0, actual + incoming - protected)
        fresh.camps[camp.id] = surplus
        fresh.pending[camp.id] = future - surplus
        actualCamp = actualCamp + surplus
        futureCamp = futureCamp + future
        located = located + incoming
        unfilled = unfilled + math.max(0, protected - actual - incoming)
    end
    fresh.undistributed = math.max(0, pending - located - unfilled)
    if not snapshot.camps or #snapshot.camps == 0 then
        actualCamp, futureCamp = awaitingStationId and 0 or stocked, stocked
    end
    fresh.actual = math.min(math.max(0, stocked - floor), actualCamp)
    fresh.future = math.min(math.max(0, stocked + math.max(pending, located) - floor), futureCamp + fresh.undistributed)
    state.supply[item] = fresh
    return fresh
end

function M.materialStock(snapshot, goalList, options)
    local runtime = options and options.runtime
    local state = { snapshot = snapshot, campReserve = {}, globalReserve = {}, supply = {} }
    for _, goal in ipairs(goalList or {}) do
        if goal.enabled ~= false and goal.itemId and type(goal.target) == "number" and goal.target > 0 then
            local campId = goalCampId(goal)
            local goalId = goal.id or (campId .. ":" .. goal.itemId)
            if not isCompletedBatch(goal, runtime, goalId) then
                reserveGoal(state, campId, goal.itemId, goal.target)
            end
        end
    end
    return function(campId, item)
        local stock = supply(state, item)
        return math.min(stock.actual, stock.camps[campId] or 0)
    end
end

local function gathererFor(snapshot, item, disabledStations)
    local blockedDiag, blockedRank = nil, 99
    for _, gatherer in ipairs(snapshot.gatherers or {}) do
        if gatherer.productItem == item then
            local disabled = disabledStations and disabledStations[gatherer.id]
            local noEnergy = gatherer.energyRequired and gatherer.energyWaiting
            local noPath = gatherer.cannotApproach
            local unworkable = gatherer.isWorkable == false
            if not disabled and not noEnergy and not noPath and not unworkable then
                return gatherer, nil
            end
            local rank, diag
            if disabled then
                rank, diag = 3, block("access", "采集设施已被手动禁用", item, gatherer.camp, gatherer.id, gatherer.workSuitability)
            elseif noEnergy then
                rank, diag = 1, block("energy", "采集设施缺电，等待供电恢复", item, gatherer.camp, gatherer.id, 4)
            elseif noPath then
                rank, diag = 2, block("path", "帕鲁无法接近采集设施，请检查路径", item, gatherer.camp, gatherer.id, gatherer.workSuitability)
            else
                rank, diag = 4, block("station", "采集设施当前不可作业", item, gatherer.camp, gatherer.id, gatherer.workSuitability)
            end
            if rank < blockedRank then
                blockedRank, blockedDiag = rank, diag
            end
        end
    end
    return nil, blockedDiag
end

local function unavailable(snapshot, item, camp, ingredient, disabledStations)
    local gatherer, gathererBlock = gathererFor(snapshot, item, disabledStations)
    if gatherer then
        local diag = block("material", "等待采集补充材料", item, gatherer.camp or camp,
            gatherer.id, gatherer.workSuitability)
        diag.phase = "materials"
        return diag
    end
    if gathererBlock then
        if not gathererBlock.camp then gathererBlock.camp = camp end
        return gathererBlock
    end
    local status = snapshot.recipeAvailability and snapshot.recipeAvailability[item]
    if status and status.hasRecipe then
        if status.unlocked == false then return block("technology", "配方科技尚未解锁", item, camp) end
        return block("station", "缺少可用的兼容生产设施", item, camp)
    end
    if ingredient then return block("material", "缺料 · 无法安排上游生产", item, camp) end
    return block("recipe", "缺少已解锁的配方或兼容设备", item, camp)
end

-- Only order prerequisites for the most attainable recipe. A raw source may still
-- become available through a later delivery, so distinguish it from a known hard block.
local function recipeRank(state, choice, batches, depth, visiting, available, budget, balance, route)
    if depth > maxDepth then
        return 4, block("recipe", "配方依赖超过规划上限", choice.recipe.output, choice.station.camp), balance, route
    end
    if budget.left <= 0 then return 3, nil, balance, route end
    budget.left = budget.left - 1
    local rank, reason = 0, nil
    for _, material in ipairs(choice.materialOrder) do
        local stock = balance[material] or available(material)
        local short = batches * choice.recipe.materials[material] - stock
        balance[material] = math.max(0, -short)
        if short > 0 then
            local materialRank, diag
            local choices = state.byOutput[material]
            if visiting[material] then
                materialRank, diag = 4, block("recipe", "配方存在循环", material, choice.station.camp)
            elseif state.snapshot.unknownPending and state.snapshot.unknownPending[material] then
                materialRank = 3
            elseif choices then
                materialRank = 4
                local seen, bestBalance, bestRoute = {}, nil, nil
                local bestAccessible = false
                visiting[material] = true
                for _, alternative in ipairs(choices) do
                    local station, recipeId = alternative.station, alternative.recipe.id
                    local accessible = not state.onlyCamp or station.camp == state.onlyCamp
                    local rejected = state.rejected and state.rejected[station.id .. "/" .. recipeId]
                    local waiting = rejected or not station.idle or (station.energyRequired and station.energyWaiting)
                    local key = recipeId .. (accessible and "/local" or "/remote") .. (waiting and "/waiting" or "")
                    if not seen[key] and not (state.disabledStations and state.disabledStations[station.id]) then
                        seen[key] = true
                        local alternativeBatches = math.ceil(short / alternative.recipe.count)
                        local trial, trialRoute = {}, {}
                        for item, amount in pairs(balance) do trial[item] = amount end
                        for item, recipeId in pairs(route) do trialRoute[item] = recipeId end
                        local nextRank, nextReason, remaining, resolved = recipeRank(state, alternative,
                            alternativeBatches, depth + 1, visiting, available, budget, trial, trialRoute)
                        if (waiting or not accessible) and nextRank < 2 then nextRank = 2 end
                        if not bestBalance or nextRank < materialRank
                            or (nextRank == materialRank and accessible and not bestAccessible) then
                            materialRank, diag, bestBalance, bestRoute = nextRank, nextReason, remaining, resolved
                            bestAccessible = accessible
                            bestBalance[material] = alternativeBatches * alternative.recipe.count - short
                            bestRoute[material] = alternative.recipe.id
                        end
                        if materialRank == 0 and bestAccessible then break end
                    end
                end
                visiting[material] = nil
                if bestBalance then balance, route = bestBalance, bestRoute end
                if materialRank == 4 and not diag then
                    diag = block("access", "兼容生产设施已被手动禁用", material, choice.station.camp)
                end
            else
                diag = unavailable(state.snapshot, material, choice.station.camp, true, state.disabledStations)
                materialRank = diag.phase == "materials" and 1 or (diag.code == "material" and 3 or 4)
            end
            if materialRank > rank then rank, reason = materialRank, diag end
            if rank == 4 then break end
        end
    end
    return rank, reason, balance, route
end

local function planItem(state, item, needed, preferredCamp, depth, visiting, requiredRoute)
    local requiredRecipe = requiredRoute and requiredRoute[item]
    if state.snapshot.unknownPending[item] then return nil, block("queue", "原版队列数量未知", item) end
    if state.snapshot.awaiting[item] then return nil, orderStatus(state.snapshot, item) end
    if needed <= 0 then return nil, block("queue", "等待在产物品", item) end
    if visiting[item] then return nil, block("recipe", "配方存在循环", item) end
    if depth > maxDepth or state.budget <= 0 then return nil, block("recipe", "配方依赖超过规划上限", item) end
    local choices = state.byOutput[item]
    if not choices then return nil, unavailable(state.snapshot, item, preferredCamp, depth > 1, state.disabledStations) end

    local best, groups, reason = nil, {}, nil
    local readyWaitingReason, waitingChoices = nil, {}
    for _, choice in ipairs(choices) do
        local recipe, station = choice.recipe, choice.station
        local accessible = not state.onlyCamp or station.camp == state.onlyCamp
        local rejected = state.rejected[station.id .. "/" .. recipe.id]
        if requiredRecipe and recipe.id ~= requiredRecipe then
            -- The parent allocated shared inventory to a particular prerequisite recipe.
        elseif state.disabledStations and state.disabledStations[station.id] then
            reason = reason or block("access", "设备已被手动禁用", item, station.camp, station.id, station.workSuitability)
        elseif not station.idle then
            local full = (station.outputCount or 0) > 0
            if station.energyRequired and station.energyWaiting then
                reason = reason or block("energy", "设备缺电，等待供电恢复", item, station.camp, station.id, 4)
            elseif station.cannotApproach then
                reason = reason or block("path", "帕鲁无法接近设备", item, station.camp, station.id, station.workSuitability)
            else
                local diag = block(full and "delivery" or "queue",
                    full and "设备有待搬产物" or "等待设备空闲", item, station.camp, station.id,
                    full and 12 or station.workSuitability)
                reason = reason or diag
                waitingChoices[#waitingChoices + 1] = { choice = choice, diag = diag, accessible = accessible }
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
            local dependencies = {}
            for _, material in ipairs(choice.materialOrder) do
                local stock = supply(state, material)
                local localStock = math.min(stock.actual, stock.camps[camp.id] or 0)
                local units = recipe.materials[material]
                runnable = math.min(runnable, math.floor(localStock / units))
                if localStock < units then
                    dependencies[#dependencies + 1] = {
                        camp = camp.id, item = material, localStock = localStock, stock = stock,
                        units = units, batchNeeds = batches * units,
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
                local diag = block("access", "等待进入目标据点", item, station.camp, station.id, station.workSuitability)
                reason = reason or diag
                readyWaitingReason = readyWaitingReason or diag
            elseif #dependencies > 0 then
                groups[#groups + 1] = { choice = choice, batches = batches, dependencies = dependencies,
                    accessible = accessible }
            end
        end
    end
    if best then return best end
    if #groups == 0 then
        return nil, reason or block("access", "等待进入有兼容设备的据点", item, choices[1].station.camp)
    end

    visiting[item] = true
    local function available(material) return supply(state, material).future end
    local rankBudget = { left = 128 }
    local dependencies, preferredRank, preferredPartial, hardBlock = {}, 4, true, nil
    local preferredAccessible = false
    for _, group in ipairs(groups) do
        local rank, diag, _, route = recipeRank(state, group.choice, group.batches, depth, visiting, available, rankBudget, {}, {})
        local partial = false
        if rank == 4 and group.batches > 1 and rankBudget.left > 0 then
            local firstRank, _, _, firstRoute = recipeRank(state, group.choice, 1, depth, visiting, available, rankBudget, {}, {})
            if firstRank < 4 then rank, partial, route = firstRank, true, firstRoute end
        end
        if rank < preferredRank or (rank == preferredRank and
            ((not preferredAccessible and group.accessible)
                or (group.accessible == preferredAccessible and preferredPartial and not partial))) then
            dependencies, preferredRank, preferredPartial, preferredAccessible = {}, rank, partial, group.accessible
        end
        if rank == preferredRank and rank < 4 and partial == preferredPartial and group.accessible == preferredAccessible then
            local depRoute = route
            if requiredRoute then
                depRoute = {}
                for k, v in pairs(route) do depRoute[k] = v end
                for k, v in pairs(requiredRoute) do depRoute[k] = v end
            end
            for _, dependency in ipairs(group.dependencies) do
                if partial then dependency.batchNeeds = dependency.units end
                dependency.recipe = depRoute[dependency.item]
                dependency.route = depRoute
                dependencies[#dependencies + 1] = dependency
            end
        elseif rank == 4 then
            hardBlock = hardBlock or diag
        end
    end
    if preferredRank >= 3 then
        local fallbackWaiting = readyWaitingReason
        for _, wc in ipairs(waitingChoices) do
            if rankBudget.left <= 0 then break end
            if wc.accessible or not fallbackWaiting then
                local wcRank = recipeRank(state, wc.choice, 1, depth, visiting, available, rankBudget, {}, {})
                if wcRank < 3 then
                    if wc.accessible then
                        visiting[item] = nil
                        return nil, wc.diag
                    end
                    fallbackWaiting = fallbackWaiting or wc.diag
                end
            end
        end
        if fallbackWaiting then
            visiting[item] = nil
            return nil, fallbackWaiting
        end
    end
    if #dependencies == 0 then
        visiting[item] = nil
        return nil, hardBlock or reason or block("recipe", "配方依赖无法完成", item, preferredCamp)
    end

    local checked, distinct = {}, {}
    local firstBlock
    for _, dependency in ipairs(dependencies) do
        local key = dependency.camp .. "/" .. dependency.item .. "/" .. tostring(dependency.batchNeeds)
            .. "/" .. (dependency.recipe or "")
        if not checked[key] and state.budget > 0 then
            checked[key] = true
            state.budget = state.budget - 1
            distinct[#distinct + 1] = dependency
            local bestSource, bestAmount
            for _, source in ipairs(state.snapshot.camps or {}) do
                local available = math.min(dependency.stock.camps[source.id] or 0,
                    dependency.stock.actual - dependency.localStock, dependency.batchNeeds - dependency.localStock)
                local rejection = state.rejected[M.routeKey(source.id, dependency.camp, dependency.item)]
                if source.id ~= dependency.camp and available > 0 then
                    if rejection then
                        firstBlock = firstBlock or rejection.diagnostic
                    elseif not bestAmount or available > bestAmount then
                        bestSource, bestAmount = source.id, available
                    end
                end
            end
            if bestSource then
                if journal.holdsStock(state.snapshot, dependency.item, dependency.camp) then
                    local diag = orderStatus(state.snapshot, dependency.item)
                    if diag.code == "queue" or diag.code == "delivery" then diag.phase = "prerequisite" end
                    firstBlock = firstBlock or diag
                elseif state.onlyCamp and dependency.camp ~= state.onlyCamp then
                    firstBlock = firstBlock or block("access", "进入目标据点后可调拨原料", dependency.item, dependency.camp)
                else
                    visiting[item] = nil
                    return { kind = "transfer", item = dependency.item, source = bestSource,
                        destination = dependency.camp, amount = bestAmount }
                end
            end
        end
    end
    for _, dependency in ipairs(distinct) do
        local missing = dependency.batchNeeds - dependency.stock.future
        if missing > 0 or dependency.stock.future > dependency.stock.actual then
            local action, blocked = planItem(state, dependency.item, missing, dependency.camp, depth + 1, visiting, dependency.route)
            if action then visiting[item] = nil; return action end
            if blocked.code == "queue" or blocked.code == "delivery" then
                local diag = block(blocked.code, blocked.message, blocked.item, blocked.camp, blocked.station, blocked.suitability)
                diag.phase = "prerequisite"
                blocked = diag
            end
            firstBlock = firstBlock or blocked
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
    local recipeCounts = {}
    for item, choices in pairs(byOutput) do
        local count, seen = 0, {}
        for _, choice in ipairs(choices) do
            local id = choice.recipe.id
            if not seen[id] then count, seen[id] = count + 1, true end
        end
        recipeCounts[item] = count
    end
    -- Allocate the least flexible inputs first so alternatives can use what remains.
    for _, order in pairs(materials) do
        table.sort(order, function(a, b)
            local aCount, bCount = recipeCounts[a] or 0, recipeCounts[b] or 0
            return aCount < bCount or (aCount == bCount and a < b)
        end)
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
        snapshot = snapshot, goals = goals, byOutput = snapshot.recipesByOutput, supply = {},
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
                camp = blocked.camp, station = blocked.station, goal = goal.id, suitability = blocked.suitability,
                phase = blocked.phase }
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
    local reserves = { campReserve = {}, globalReserve = {} }

    for _, goal in ipairs(goalList or {}) do
        if goal.enabled ~= false and goal.itemId and type(goal.target) == "number" and goal.target > 0 then
            local campId = goalCampId(goal)
            local goalId = goal.id or (campId .. ":" .. goal.itemId)
            if not isCompletedBatch(goal, runtime, goalId) then
                enabledGoals[#enabledGoals + 1] = {
                    id = goalId,
                    campId = campId,
                    itemId = goal.itemId,
                    target = goal.target,
                    hysteresisPct = goal.hysteresisPct,
                    baseStock = goal.baseStock,
                    batchCount = goal.batchCount,
                    completed = goal.completed,
                }
                reserveGoal(reserves, campId, goal.itemId, goal.target)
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
        campReserve = reserves.campReserve,
        globalReserve = reserves.globalReserve,
        byOutput = snapshot.recipesByOutput,
        rejected = rejected or {},
        onlyCamp = onlyCamp,
        budget = 300,
        maxBatch = maxBatch,
        unlimitedBatch = unlimited,
        campRoles = options.campRoles,
        disabledStations = options.disabledStations,
        adaptiveBatches = options.adaptiveBatches,
        supply = {},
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
        local transferableSurplus, incomingSurplus = 0, 0
        local entryAction = nil
        local destination = entry.campId ~= "*" and snapshot.campById and snapshot.campById[entry.campId]
        -- 1. For camp-specific goals, prefer transferring surplus from another camp first
        if destination and journal.holdsStock(snapshot, entry.item, entry.campId) then
            transferBlocked = orderStatus(snapshot, entry.item)
        elseif destination then
            local bestSource, bestAmount
            local stock = supply(state, entry.item)
            for _, src in ipairs(snapshot.camps or {}) do
                if src.id ~= entry.campId then
                    local route = M.routeKey(src.id, entry.campId, entry.item)
                    local rejectedRoute = state.rejected[route]
                    local avail = stock.camps[src.id] or 0
                    if not rejectedRoute then incomingSurplus = incomingSurplus + (stock.pending[src.id] or 0) end
                    if avail > 0 then
                        if not rejectedRoute then
                            transferableSurplus = transferableSurplus + avail
                            if not bestAmount or avail > bestAmount then
                                bestSource, bestAmount = src.id, avail
                            end
                        else
                            transferBlocked = transferBlocked or rejectedRoute.diagnostic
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
            local remainingNeeded = entry.needed - transferableSurplus - incomingSurplus
            if entry.campId ~= "*" and not destination then
                blocked = block("access", "目标据点不存在或尚未同步", entry.item, entry.campId)
            elseif remainingNeeded > 0 then
                local preferredCamp = entry.campId ~= "*" and entry.campId or nil
                if chosenAction and state.budget < 64 then
                    state.budget = 64
                end
                entryAction, blocked = planItem(state, entry.item, remainingNeeded, preferredCamp, 1, {})
            elseif incomingSurplus > 0 then
                blocked = block("queue", "等待异地在产物品入库后调拨", entry.item, entry.campId)
            end
            if entryAction then
                entryAction.goal = entry.item
                entryAction.goalId = entry.id
                entryAction.targetCamp = entry.campId
            end
        end

        if entryAction then
            if goalDiags then
                if entryAction.item ~= entry.item then
                    goalDiags[entry.id] = {
                        code = "prerequisite",
                        phase = "prerequisite",
                        message = entryAction.kind == "transfer" and "正在补充前置材料" or "正在安排前置生产",
                        item = entryAction.item,
                        camp = entryAction.destination or (entryAction.station and entryAction.station.camp),
                        station = entryAction.station and entryAction.station.id,
                        goal = entry.item,
                        goalId = entry.id,
                        targetCamp = entry.campId,
                    }
                else
                    goalDiags[entry.id] = {
                        code = "ready",
                        phase = "ready",
                        message = entryAction.kind == "transfer" and "库存充足，待跨据点调拨" or "材料充足，待提交生产",
                        item = entryAction.item,
                        camp = entryAction.destination or (entryAction.station and entryAction.station.camp),
                        station = entryAction.station and entryAction.station.id,
                        goal = entry.item,
                        goalId = entry.id,
                        targetCamp = entry.campId,
                    }
                end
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
                    phase = diag.phase,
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

-- Forecast raw deficits across enabled goals, allocating real and pending stock once.
function M.collectMissingMaterials(snapshot, goalList, options)
    local missing = {}
    if not snapshot or snapshot.incomplete or type(goalList) ~= "table" then
        return missing
    end
    options = options or {}
    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local maxRecDepth = type(options.maxDepth) == "number" and options.maxDepth >= 1
        and math.min(maxDepth, math.floor(options.maxDepth)) or maxDepth
    local runtime = options.runtime
    local stockMap = snapshot.stock or {}
    local pendingMap = snapshot.pending or {}
    local state = { snapshot = snapshot, campReserve = {}, globalReserve = {}, supply = {},
        byOutput = byOutput, disabledStations = options.disabledStations, onlyCamp = options.onlyCamp,
        rejected = options.rejected }
    local entries = {}
    if #goalList > 0 then
        for _, goal in ipairs(goalList) do
            if type(goal) == "table" and goal.enabled ~= false and goal.itemId
                and type(goal.target) == "number" and goal.target > 0 then
                local campId = goalCampId(goal)
                local goalId = goal.id or (campId .. ":" .. goal.itemId)
                if not isCompletedBatch(goal, runtime, goalId) then
                    reserveGoal(state, campId, goal.itemId, goal.target)
                    if not (runtime and runtime.met and runtime.met[goalId] == true) then
                        entries[#entries + 1] = { id = goalId, campId = campId, itemId = goal.itemId, target = goal.target }
                    end
                end
            end
        end
    else
        for _, itemId in ipairs(sortedKeys(goalList)) do
            local target = goalList[itemId]
            if type(target) == "number" and target > 0 then
                state.globalReserve[itemId] = target
                entries[#entries + 1] = { id = "*:" .. itemId, campId = "*", itemId = itemId, target = target }
            end
        end
    end

    local balance, changes, visiting = {}, {}, {}
    local transferSupply = {}
    local budget = 512
    local rankBudget = { left = 256 }
    local function available(item)
        if balance[item] ~= nil then return balance[item] end
        local stock = supply(state, item)
        if transferSupply[item] ~= nil then
            return math.min(stock.future, transferSupply[item] + stock.undistributed)
        end
        return stock.future
    end

    local function setValue(map, item, value)
        changes[#changes + 1] = { map, item, map[item] }
        map[item] = value
    end

    local function rollback(mark)
        for i = #changes, mark + 1, -1 do
            local change = changes[i]
            change[1][change[2]] = change[3]
            changes[i] = nil
        end
    end

    local function walk(item, needed, depth)
        if needed <= 0 then return true end
        if visiting[item] or depth > maxRecDepth or budget <= 0 then return false end
        budget = budget - 1
        if snapshot.unknownPending and snapshot.unknownPending[item] then return false end
        local choices = byOutput[item]
        if not choices then
            local availability = snapshot.recipeAvailability and snapshot.recipeAvailability[item]
            if availability and availability.hasRecipe and not gathererFor(snapshot, item, options.disabledStations) then return false end
            setValue(missing, item, (missing[item] or 0) + math.ceil(needed))
            return true
        end

        local candidates, seen = {}, {}
        visiting[item] = true
        for _, choice in ipairs(choices) do
            local station, recipe = choice.station, choice.recipe
            local accessible = not options.onlyCamp or station.camp == options.onlyCamp
            local rejected = options.rejected and options.rejected[station.id .. "/" .. recipe.id]
            local waiting = rejected or not station.idle or (station.energyRequired and station.energyWaiting)
            local key = recipe.id .. (accessible and "/local" or "/remote") .. (waiting and "/waiting" or "")
            if not seen[key] and not (options.disabledStations and options.disabledStations[station.id]) then
                seen[key] = true
                local batches = math.ceil(needed / recipe.count)
                local total, deficit = 0, 0
                for _, material in ipairs(choice.materialOrder) do
                    local amount = batches * recipe.materials[material]
                    total = total + amount
                    deficit = deficit + math.max(0, amount - available(material))
                end
                local rank = recipeRank(state, choice, batches, depth, visiting, available, rankBudget, {}, {})
                local partial = false
                if rank == 4 and depth == 0 and batches > 1 and rankBudget.left > 0 then
                    local firstRank = recipeRank(state, choice, 1, depth, visiting, available, rankBudget, {}, {})
                    if firstRank < 4 then rank, batches, partial = firstRank, 1, true end
                end
                if (waiting or not accessible) and rank < 2 then rank = 2 end
                candidates[#candidates + 1] = { choice = choice, batches = batches, rank = rank, partial = partial,
                    accessible = accessible,
                    ratio = total > 0 and deficit / total or 0 }
            end
        end
        table.sort(candidates, function(a, b)
            if a.rank ~= b.rank then return a.rank < b.rank end
            if a.accessible ~= b.accessible then return a.accessible end
            if a.partial ~= b.partial then return not a.partial end
            return a.ratio < b.ratio or (a.ratio == b.ratio and a.choice.recipe.id < b.choice.recipe.id)
        end)
        for _, candidate in ipairs(candidates) do
            local mark, ok = #changes, true
            local recipe = candidate.choice.recipe
            for _, material in ipairs(candidate.choice.materialOrder) do
                local amount = candidate.batches * recipe.materials[material]
                local onHand = available(material)
                setValue(balance, material, math.max(0, onHand - amount))
                if not walk(material, amount - onHand, depth + 1) then
                    ok = false
                    break
                end
            end
            if ok then
                visiting[item] = nil
                local remainder = candidate.batches * recipe.count - needed
                if remainder > 0 then setValue(balance, item, available(item) + remainder) end
                return true
            end
            rollback(mark)
        end
        visiting[item] = nil
        return false
    end

    -- Scoped goals are counted first because their newly made stock also contributes to global targets.
    table.sort(entries, function(a, b)
        if (a.campId == "*") ~= (b.campId == "*") then return a.campId ~= "*" end
        return a.id < b.id
    end)
    local plannedScoped = {}
    -- Allocate forecast transfers to scoped inventory floors before any recipe consumes that stock.
    for _, goal in ipairs(entries) do
        local item = goal.itemId
        local isGlobal = goal.campId == "*"
        local camp = not isGlobal and snapshot.campById and snapshot.campById[goal.campId]
        if isGlobal or camp then
            local current = isGlobal and (stockMap[item] or 0) or (camp.stock[item] or 0)
            local pending = isGlobal and (pendingMap[item] or 0) or campPendingForItem(snapshot, goal.campId, item)
            local needed = math.max(0, goal.target - current - pending)
            if not isGlobal and needed > 0 then
                if transferSupply[item] == nil then
                    local stock = supply(state, item)
                    local transferable = 0
                    for id, amount in pairs(stock.camps) do transferable = transferable + amount + (stock.pending[id] or 0) end
                    transferSupply[item] = transferable
                end
                local transferred = math.min(needed, transferSupply[item])
                needed = needed - transferred
                transferSupply[item] = transferSupply[item] - transferred
            end
            goal.needed = needed
        end
    end
    for _, goal in ipairs(entries) do
        if goal.needed then
            local item = goal.itemId
            local isGlobal = goal.campId == "*"
            local needed = goal.needed
            if isGlobal then needed = needed - (plannedScoped[item] or 0) end
            if walk(item, needed, 0) and not isGlobal then
                plannedScoped[item] = (plannedScoped[item] or 0) + needed
            end
            changes = {}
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
