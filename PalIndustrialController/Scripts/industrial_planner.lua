local M = {}
local journal = require("industrial_journal")

local defaultMaxBatch = 20
local unlimitedBatchCap = 999999
local maxDepth = 16
local readySkipLimit = 4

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

function M.clampBatches(needed, recipeCount, batchCap, opts)
    local n = tonumber(needed) or 0
    if n <= 0 then return 0 end
    local count = math.max(1, math.floor(tonumber(recipeCount) or 1))
    local cap = math.max(1, math.floor(tonumber(batchCap) or 1))
    if opts and opts.sustained == true and count > 1 then
        local floorB = math.floor(n / count)
        local cur = tonumber(opts.current) or 0
        local pend = tonumber(opts.pending) or 0
        local resumeThresh = tonumber(opts.resumeThreshold)
        if floorB == 0 and resumeThresh and (cur + pend) > resumeThresh then
            return 0
        end
        if floorB >= 1 and (not resumeThresh or (cur + pend + floorB * count) > resumeThresh) then
            return math.min(cap, floorB)
        end
    end
    return math.min(cap, math.max(1, math.ceil(n / count)))
end

local roleSuitabilityBonus = {
    smelting = { [1] = true },
    manufacturing = { [5] = true, [10] = true },
    farming = { [2] = true, [3] = true, [6] = true, [13] = true },
    mining = { [7] = true, [8] = true, [9] = true },
}

local function stationRoleMatch(state, station)
    local role = state and state.campRoles and station and station.camp and state.campRoles[station.camp]
    return (role and station.workSuitability and roleSuitabilityBonus[role]
        and roleSuitabilityBonus[role][station.workSuitability]) and 1 or 0
end

local function evalPerfScore(fn, stationId, recipeId)
    if type(fn) ~= "function" then return 0 end
    local ok, score = pcall(fn, stationId, recipeId)
    if not ok or type(score) ~= "number" or score ~= score then
        return 0
    end
    return score
end

local function stationPerfScore(state, stationId, recipeId)
    return evalPerfScore(state and state.stationPerfScoreFn, stationId, recipeId)
end

local function isExternalOccupied(externalOccupied, stationId)
    return type(externalOccupied) == "table" and stationId ~= nil
        and externalOccupied[stationId] ~= nil and externalOccupied[stationId] ~= false
end

local function isBaseUnloaded(snapshot, campId)
    return snapshot ~= nil and campId ~= nil
        and type(snapshot.baseAvailability) == "table"
        and snapshot.baseAvailability[campId] == "unloaded_or_inaccessible"
end

local function awaitingEntryStationId(entry)
    if type(entry) == "table" then
        return entry.stationId or entry.station
    end
    if type(entry) == "string" then
        return entry
    end
    return nil
end

local function isAwaitingAtCamp(snapshot, campId, item)
    if not snapshot or not item then return false end
    if type(snapshot.awaitingByCamp) == "table" then
        if campId ~= nil then
            local byItem = snapshot.awaitingByCamp[campId]
            return type(byItem) == "table" and byItem[item] ~= nil
        end
        for _, byItem in pairs(snapshot.awaitingByCamp) do
            if type(byItem) == "table" and byItem[item] ~= nil then
                return true
            end
        end
        return false
    end
    if not (snapshot.awaiting and snapshot.awaiting[item] ~= nil) then
        return false
    end
    if campId ~= nil and type(snapshot.awaitingCampByItem) == "table" and snapshot.awaitingCampByItem[item] ~= nil then
        return snapshot.awaitingCampByItem[item] == campId
    end
    return true
end

local function externalGlobalReserve(extReserves, item)
    if type(extReserves) ~= "table" or type(extReserves.global) ~= "table" then return 0 end
    local v = tonumber(extReserves.global[item]) or 0
    return v > 0 and v or 0
end

local function externalCampReserve(extReserves, campId, item)
    if type(extReserves) ~= "table" or type(extReserves.byCamp) ~= "table" or not campId then return 0 end
    local campMap = extReserves.byCamp[campId]
    if type(campMap) ~= "table" then return 0 end
    local v = tonumber(campMap[item]) or 0
    return v > 0 and v or 0
end

local function externalTotalCampReserve(extReserves, item)
    if type(extReserves) ~= "table" or type(extReserves.byCamp) ~= "table" then return 0 end
    local sum = 0
    for _, campMap in pairs(extReserves.byCamp) do
        if type(campMap) == "table" then
            local v = tonumber(campMap[item]) or 0
            if v > 0 then sum = sum + v end
        end
    end
    return sum
end

local deadlineWindowSec = 600

local function deadlineUrgency(goal, now)
    if type(goal) ~= "table" or type(goal.deadlineAt) ~= "number" or type(now) ~= "number" then
        return 0
    end
    local rem = goal.deadlineAt - now
    if rem > 0 and rem <= deadlineWindowSec then
        return (deadlineWindowSec - rem) / deadlineWindowSec
    end
    return 0
end

local function copyStringList(list)
    if type(list) ~= "table" or #list == 0 then return nil end
    local out, seen = {}, {}
    for i = 1, #list do
        local id = list[i]
        if id ~= nil and not seen[id] then
            seen[id] = true
            out[#out + 1] = id
        end
    end
    return #out > 0 and out or nil
end

local function unionStringLists(a, b)
    if (type(a) ~= "table" or #a == 0) and (type(b) ~= "table" or #b == 0) then
        return nil
    end
    local out, seen = {}, {}
    if type(a) == "table" then
        for i = 1, #a do
            local id = a[i]
            if id ~= nil and not seen[id] then
                seen[id] = true
                out[#out + 1] = id
            end
        end
    end
    if type(b) == "table" then
        for i = 1, #b do
            local id = b[i]
            if id ~= nil and not seen[id] then
                seen[id] = true
                out[#out + 1] = id
            end
        end
    end
    return #out > 0 and out or nil
end

local function sortedKeys(map)
    local keys = {}
    for key in pairs(map) do keys[#keys + 1] = key end
    table.sort(keys)
    return keys
end

local function awaitingStationIdFor(snapshot, item, campId)
    if not snapshot or not item then return nil end
    if type(snapshot.awaitingByCamp) == "table" then
        if campId ~= nil then
            local byItem = snapshot.awaitingByCamp[campId]
            if type(byItem) == "table" and byItem[item] ~= nil then
                local stId = awaitingEntryStationId(byItem[item])
                if stId ~= nil then return stId end
            end
        else
            for _, cId in ipairs(sortedKeys(snapshot.awaitingByCamp)) do
                local byItem = snapshot.awaitingByCamp[cId]
                if type(byItem) == "table" and byItem[item] ~= nil then
                    local stId = awaitingEntryStationId(byItem[item])
                    if stId ~= nil then return stId end
                end
            end
        end
    end
    return snapshot.awaiting and snapshot.awaiting[item] or nil
end

local function firstAwaitingItem(snapshot)
    if not snapshot then return nil, nil end
    if type(snapshot.awaitingByCamp) == "table" then
        for _, campId in ipairs(sortedKeys(snapshot.awaitingByCamp)) do
            local byItem = snapshot.awaitingByCamp[campId]
            if type(byItem) == "table" and next(byItem) then
                return sortedKeys(byItem)[1], campId
            end
        end
    end
    if type(snapshot.awaiting) == "table" and next(snapshot.awaiting) then
        return sortedKeys(snapshot.awaiting)[1], nil
    end
    return nil, nil
end

local function block(code, message, item, camp, station, suitability)
    return { code = code, message = message, item = item, camp = camp, station = station, suitability = suitability }
end

local function stationDeliveryStall(snapshot, station, item)
    if not station then return nil end
    local finishedOutput = (station.outputCount or 0) > 0 and (station.queueCount or 0) == 0 and not station.queueUnknown
    if not finishedOutput then return nil end
    if station.collectBlockedReason then
        return block("delivery_stall", "设备产出无法入箱：" .. tostring(station.collectBlockedReason),
            item or station.outputItem, station.camp, station.id, 12)
    end
    local isTracked = false
    if snapshot and station.outputItem then
        if type(snapshot.awaitingByCamp) == "table" and station.camp then
            local byItem = snapshot.awaitingByCamp[station.camp]
            if type(byItem) == "table" and byItem[station.outputItem] ~= nil then
                isTracked = awaitingEntryStationId(byItem[station.outputItem]) == station.id
            end
        end
        if not isTracked and snapshot.awaiting then
            isTracked = snapshot.awaiting[station.outputItem] == station.id
        end
    end
    if station.canTransportOut == false and not isTracked then
        return block("delivery_stall", "设备残留未开启搬运的成品，待自动入箱或手动取走",
            item or station.outputItem, station.camp, station.id, 12)
    end
    return nil
end

local function findOutputStallForItem(snapshot, campId, item)
    if not snapshot or not item then return nil end
    for _, st in ipairs(snapshot.stations or {}) do
        if st.outputItem == item and (campId == "*" or not campId or st.camp == campId) then
            local stall = stationDeliveryStall(snapshot, st, item)
            if stall then return stall end
        end
    end
    return nil
end

local function orderStatus(snapshot, item, campId)
    local stationId = awaitingStationIdFor(snapshot, item, campId)
    local station = stationId and snapshot.stationIds and snapshot.stationIds[stationId]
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
            local stall = stationDeliveryStall(snapshot, station, item)
            if stall then return stall end
            return block("delivery", "成品等待搬运", item, station.camp, station.id, 12)
        end
    end
    return block("delivery", "等待核验订单或入库", item, (station and station.camp) or campId, stationId, 12)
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
    if goal.hasExternal == true then return false end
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

local function baseSupply(state, item)
    local cached = state.supply[item]
    if cached then return cached end

    local snapshot = state.snapshot
    local floor = (state.globalReserve or state.goals)[item] or 0
    local extGlobal = externalGlobalReserve(state.externalReserves, item)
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
        local protected = campFloor(state, camp.id, item) + externalCampReserve(state.externalReserves, camp.id, item)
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
        local extCampSum = externalTotalCampReserve(state.externalReserves, item)
        local spendableStock = math.max(0, stocked - extCampSum)
        local anyAwaiting = isAwaitingAtCamp(snapshot, nil, item) or awaitingStationId ~= nil
        actualCamp, futureCamp = anyAwaiting and 0 or spendableStock, spendableStock
    end
    if extGlobal > 0 then
        local maxActualSpendable = math.max(0, actualCamp - extGlobal)
        local maxFutureSpendable = math.max(0, futureCamp - extGlobal)
        for campId, surplus in pairs(fresh.camps) do
            if surplus > maxActualSpendable then
                fresh.camps[campId] = maxActualSpendable
            end
            local campFut = (fresh.camps[campId] or 0) + (fresh.pending[campId] or 0)
            if campFut > maxFutureSpendable then
                fresh.pending[campId] = math.max(0, maxFutureSpendable - (fresh.camps[campId] or 0))
            end
        end
    end
    local totalGlobalFloor = floor + extGlobal
    fresh.actual = math.min(math.max(0, stocked - totalGlobalFloor), math.max(0, actualCamp - extGlobal))
    fresh.future = math.min(math.max(0, stocked + math.max(pending, located) - totalGlobalFloor),
        math.max(0, futureCamp + fresh.undistributed - extGlobal))
    state.supply[item] = fresh
    return fresh
end

local function supply(state, item)
    local base = baseSupply(state, item)
    local entries = state.softReserve and state.softReserve[item]
    if not entries or state.currentTier == nil then return base end
    local campDeduct, totalDeduct = nil, 0
    for i = 1, #entries do
        local r = entries[i]
        if state.currentTier < r.tier and r.amount > 0 then
            campDeduct = campDeduct or {}
            campDeduct[r.camp] = (campDeduct[r.camp] or 0) + r.amount
        end
    end
    if not campDeduct then return base end
    local camps = {}
    for campId, surplus in pairs(base.camps) do
        local d = campDeduct[campId] or 0
        if d > 0 then
            local used = math.min(surplus, d)
            camps[campId] = surplus - used
            totalDeduct = totalDeduct + used
        else
            camps[campId] = surplus
        end
    end
    if totalDeduct <= 0 then return base end
    return {
        camps = camps,
        pending = base.pending,
        undistributed = base.undistributed,
        actual = math.max(0, base.actual - totalDeduct),
        future = math.max(0, base.future - totalDeduct),
    }
end

function M.materialStock(snapshot, goalList, options)
    local runtime = options and options.runtime
    local state = {
        snapshot = snapshot,
        campReserve = {},
        globalReserve = {},
        externalReserves = options and options.externalReserves,
        supply = {},
    }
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

local function gathererFor(snapshot, item, disabledStations, options)
    local blockedDiag, blockedRank = nil, 99
    for _, gatherer in ipairs(snapshot.gatherers or {}) do
        if gatherer.productItem == item then
            local disabled = disabledStations and disabledStations[gatherer.id]
            local noEnergy = gatherer.energyRequired and gatherer.energyWaiting
            local noPath = gatherer.cannotApproach
            local unworkable
            if gatherer.kind == "farm" then
                unworkable = (gatherer.cropState == 1)
                    or (gatherer.cropState ~= 3 and gatherer.isWorkable == false)
            else
                unworkable = gatherer.isWorkable == false
            end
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
    for _, ranch in ipairs(snapshot.ranches or {}) do
        local produces = ranch.producedItems and ranch.producedItems[item]
        if produces then
            local disabled = disabledStations and disabledStations[ranch.id]
            local noEnergy = ranch.energyRequired and ranch.energyWaiting
            local noPath = ranch.cannotApproach
            local unworkable = ranch.isWorkable == false
            local suit = ranch.workSuitability or 13
            if not disabled and not noEnergy and not noPath and not unworkable then
                return {
                    id = ranch.id,
                    camp = ranch.camp,
                    workSuitability = suit,
                    kind = "ranch",
                }, nil
            end
            local rank, diag
            if disabled then
                rank, diag = 3, block("access", "牧场已被手动禁用", item, ranch.camp, ranch.id, suit)
            elseif noEnergy then
                rank, diag = 1, block("energy", "牧场缺电，等待供电恢复", item, ranch.camp, ranch.id, 4)
            elseif noPath then
                rank, diag = 2, block("path", "帕鲁无法接近牧场，请检查路径", item, ranch.camp, ranch.id, suit)
            else
                rank, diag = 4, block("station", "牧场当前不可作业", item, ranch.camp, ranch.id, suit)
            end
            if rank < blockedRank then
                blockedRank, blockedDiag = rank, diag
            end
        end
    end
    if options and options.ranchSupplyItems and options.ranchSupplyItems[item] then
        local val = options.ranchSupplyItems[item]
        local campId = type(val) == "string" and val or (type(val) == "table" and val.camp or nil)
        return { camp = campId, workSuitability = 13, kind = "ranch" }, nil
    end
    if options and options.expeditionSupplyItems and options.expeditionSupplyItems[item] then
        local val = options.expeditionSupplyItems[item]
        local campId = type(val) == "table" and val.camp or nil
        return { camp = campId, kind = "expedition" }, nil
    end
    return nil, blockedDiag
end

local function unavailable(snapshot, item, camp, ingredient, disabledStations, options)
    local gatherer, gathererBlock = gathererFor(snapshot, item, disabledStations, options)
    if gatherer then
        local msg = "等待采集补充材料"
        if gatherer.kind == "farm" then
            msg = "等待农田种植产出材料"
        elseif gatherer.kind == "ranch" then
            msg = "等待牧场产出补充材料"
        elseif gatherer.kind == "expedition" then
            msg = "等待远征获取补充材料"
        end
        local diag = block("material", msg, item, gatherer.camp or camp,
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
                    local extOccupied = isExternalOccupied(state.externalOccupied, station.id)
                    local unloaded = isBaseUnloaded(state.snapshot, station.camp)
                    local campAwaiting = type(state.snapshot.awaitingByCamp) == "table"
                        and isAwaitingAtCamp(state.snapshot, station.camp, material)
                    local waiting = rejected or extOccupied or unloaded or campAwaiting or not station.idle or (station.energyRequired and station.energyWaiting)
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
                diag = unavailable(state.snapshot, material, choice.station.camp, true, state.disabledStations, state.sourceOptions)
                materialRank = diag.phase == "materials" and 1 or (diag.code == "material" and 3 or 4)
            end
            if materialRank > rank then rank, reason = materialRank, diag end
            if rank == 4 then break end
        end
    end
    return rank, reason, balance, route
end

local function collectChoiceReserve(state, choice, batches, excludeA, excludeB)
    if not state.softReserve or not choice or not choice.station or not choice.recipe then return nil end
    local campId = choice.station.camp
    if not campId or batches <= 0 then return nil end
    local reserved = nil
    for _, material in ipairs(choice.materialOrder or {}) do
        if material ~= excludeA and material ~= excludeB then
            local units = choice.recipe.materials and choice.recipe.materials[material] or 0
            if units > 0 then
                local stock = supply(state, material)
                local localStock = math.min(stock.actual, stock.camps[campId] or 0)
                local amount = math.min(localStock, batches * units)
                if amount > 0 then
                    reserved = reserved or {}
                    reserved[#reserved + 1] = { camp = campId, item = material, amount = amount }
                end
            end
        end
    end
    return reserved
end

local function planItem(state, item, needed, preferredCamp, depth, visiting, requiredRoute, parentMaterials, goalMeta)
    local requiredRecipe = requiredRoute and requiredRoute[item]
    local hasAwaitingByCamp = type(state.snapshot.awaitingByCamp) == "table"
    if state.snapshot.unknownPending and state.snapshot.unknownPending[item] then return nil, block("queue", "原版队列数量未知", item) end
    if not hasAwaitingByCamp and state.snapshot.awaiting and state.snapshot.awaiting[item] then return nil, orderStatus(state.snapshot, item) end
    if needed <= 0 then return nil, block("queue", "等待在产物品", item) end
    if visiting[item] then return nil, block("recipe", "配方存在循环", item) end
    if depth > maxDepth or state.budget <= 0 then return nil, block("recipe", "配方依赖超过规划上限", item) end
    local choices = state.byOutput[item]
    if not choices then return nil, unavailable(state.snapshot, item, preferredCamp, depth > 1, state.disabledStations, state.sourceOptions) end

    local best, groups, reason = nil, {}, nil
    local readyWaitingReason, waitingChoices = nil, {}
    for _, choice in ipairs(choices) do
        local recipe, station = choice.recipe, choice.station
        local accessible = not state.onlyCamp or station.camp == state.onlyCamp
        local rejected = state.rejected[station.id .. "/" .. recipe.id]
        if requiredRecipe and recipe.id ~= requiredRecipe then
            -- The parent allocated shared inventory to a particular prerequisite recipe.
        elseif hasAwaitingByCamp and isAwaitingAtCamp(state.snapshot, station.camp, item) then
            reason = reason or orderStatus(state.snapshot, item, station.camp)
        elseif isBaseUnloaded(state.snapshot, station.camp) then
            reason = reason or block("unloaded_base", "目标据点未加载或暂不可访问，任务已挂起",
                item, station.camp, station.id, station.workSuitability)
        elseif state.disabledStations and state.disabledStations[station.id] then
            reason = reason or block("access", "设备已被手动禁用", item, station.camp, station.id, station.workSuitability)
        elseif isExternalOccupied(state.externalOccupied, station.id) then
            reason = reason or block("external_conflict", "设备正由玩家或其他 MOD 使用，已避让",
                item, station.camp, station.id, station.workSuitability)
        elseif not station.idle then
            local full = (station.outputCount or 0) > 0
            if station.energyRequired and station.energyWaiting then
                reason = reason or block("energy", "设备缺电，等待供电恢复", item, station.camp, station.id, 4)
            elseif station.cannotApproach then
                reason = reason or block("path", "帕鲁无法接近设备", item, station.camp, station.id, station.workSuitability)
            else
                local diag = stationDeliveryStall(state.snapshot, station, item)
                    or block(full and "delivery" or "queue",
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
            local batches = M.clampBatches(needed, recipe.count, batchCap, depth == 1 and goalMeta or nil)
            if batches <= 0 then
                reason = block("covered", "当前库存已高于补货阈值，防超产不追加整批", item, station.camp, station.id)
            else
            local capacity = batchCap
            local dependencies = {}
            local missingInputs = 0
            local fullMissingQty, oneBatchMissingQty = 0, 0
            for _, material in ipairs(choice.materialOrder) do
                local stock = supply(state, material)
                local localStock = math.min(stock.actual, stock.camps[camp.id] or 0)
                local units = recipe.materials[material]
                capacity = math.min(capacity, math.floor(localStock / units))
                if localStock < batches * units then
                    missingInputs = missingInputs + 1
                    fullMissingQty = fullMissingQty + (batches * units - localStock)
                end
                if localStock < units then
                    oneBatchMissingQty = oneBatchMissingQty + (units - localStock)
                    dependencies[#dependencies + 1] = {
                        camp = camp.id, item = material, localStock = localStock, stock = stock,
                        units = units, batchNeeds = batches * units,
                    }
                end
            end
            local runnable = math.min(batches, capacity)
            if runnable > 0 and accessible then
                local roleMatch = stationRoleMatch(state, station)
                local locScore = (station.camp == preferredCamp and 2 or 0) + roleMatch
                local suitPower = 0
                if state.campSuitabilityPower and station.camp and station.workSuitability then
                    local campPowers = state.campSuitabilityPower[station.camp]
                    if campPowers and type(campPowers[station.workSuitability]) == "number" then
                        suitPower = campPowers[station.workSuitability]
                    end
                end
                local perfScore = stationPerfScore(state, station.id, recipe.id)
                local isFlaky = perfScore < -20
                local tieBase = batchCap + 1
                local score = locScore * tieBase + runnable
                local isBetter = false
                if not best then
                    isBetter = true
                elseif locScore ~= best.locScore then
                    isBetter = locScore > best.locScore
                elseif runnable ~= best.batches then
                    isBetter = runnable > best.batches
                elseif isFlaky ~= best.isFlaky then
                    isBetter = not isFlaky
                elseif suitPower ~= best.suitPower then
                    isBetter = suitPower > best.suitPower
                elseif perfScore ~= best.perfScore then
                    isBetter = perfScore > best.perfScore
                else
                    isBetter = tostring(station.id or "") < tostring(best.station.id or "")
                end
                if isBetter then
                    best = { kind = "produce", item = item, recipe = recipe, station = station,
                        batches = runnable, score = score, batchCapacity = capacity,
                        locScore = locScore, suitPower = suitPower,
                        perfScore = perfScore, isFlaky = isFlaky }
                end
            elseif runnable > 0 then
                local diag = block("access", "等待进入目标据点", item, station.camp, station.id, station.workSuitability)
                reason = reason or diag
                readyWaitingReason = readyWaitingReason or diag
            elseif #dependencies > 0 then
                groups[#groups + 1] = { choice = choice, batches = batches, dependencies = dependencies,
                    accessible = accessible, missingInputs = missingInputs,
                    fullMissingQty = fullMissingQty, oneBatchMissingQty = oneBatchMissingQty }
            end
            end
        end
    end
    if best then return best end
    if #groups == 0 then
        if depth == 1 and #waitingChoices > 0 and reason == waitingChoices[1].diag and waitingChoices[1].accessible then
            local wc = waitingChoices[1]
            local wcBatches = M.clampBatches(needed, wc.choice.recipe.count, state.maxBatch, goalMeta)
            state.lastPlanReserve = collectChoiceReserve(state, wc.choice, wcBatches)
        end
        return nil, reason or block("access", "等待进入有兼容设备的据点", item, choices[1].station.camp)
    end

    visiting[item] = true
    local function available(material) return supply(state, material).future end
    local rankBudget = { left = 128 }
    local dependencies, preferredRank, preferredPartial, hardBlock = {}, 4, true, nil
    local preferredAccessible = false
    local preferredDeps, preferredMissingInputs, preferredMissingQty, preferredRoleMatch = math.huge, math.huge, math.huge, -1
    for _, group in ipairs(groups) do
        local rank, diag, _, route = recipeRank(state, group.choice, group.batches, depth, visiting, available, rankBudget, {}, {})
        local partial = false
        if rank == 4 and group.batches > 1 and rankBudget.left > 0 then
            local firstRank, _, _, firstRoute = recipeRank(state, group.choice, 1, depth, visiting, available, rankBudget, {}, {})
            if firstRank < 4 then rank, partial, route = firstRank, true, firstRoute end
        end
        local effDeps = #group.dependencies
        local effMissingInputs = partial and effDeps or group.missingInputs
        local effMissingQty = partial and group.oneBatchMissingQty or group.fullMissingQty
        local groupRoleMatch = stationRoleMatch(state, group.choice.station)
        local isBetter = rank < preferredRank
            or (rank == preferredRank and (
                (not preferredAccessible and group.accessible)
                or (group.accessible == preferredAccessible and preferredPartial and not partial)
                or (group.accessible == preferredAccessible and partial == preferredPartial and (
                    effDeps < preferredDeps
                    or (effDeps == preferredDeps and effMissingInputs < preferredMissingInputs)
                    or (effDeps == preferredDeps and effMissingInputs == preferredMissingInputs and (
                        effMissingQty < preferredMissingQty
                        or (effMissingQty == preferredMissingQty and groupRoleMatch > preferredRoleMatch)
                    ))
                ))
            ))
        if isBetter then
            dependencies, preferredRank, preferredPartial, preferredAccessible = {}, rank, partial, group.accessible
            preferredDeps, preferredMissingInputs, preferredMissingQty, preferredRoleMatch =
                effDeps, effMissingInputs, effMissingQty, groupRoleMatch
        end
        if rank == preferredRank and rank < 4 and partial == preferredPartial and group.accessible == preferredAccessible
            and effDeps == preferredDeps and effMissingInputs == preferredMissingInputs
            and effMissingQty == preferredMissingQty and groupRoleMatch == preferredRoleMatch then
            local depRoute = route
            if requiredRoute then
                depRoute = {}
                for k, v in pairs(route) do depRoute[k] = v end
                for k, v in pairs(requiredRoute) do depRoute[k] = v end
            end
            local canShareChain = (depth == 1 or parentMaterials ~= nil)
                and #group.dependencies == 1 and (partial or group.missingInputs == 1)
            local ancestorMats
            if canShareChain then
                ancestorMats = {}
                if parentMaterials then
                    for mat in pairs(parentMaterials) do ancestorMats[mat] = true end
                end
                for mat in pairs(group.choice.recipe.materials or {}) do
                    ancestorMats[mat] = true
                end
            end
            for _, dependency in ipairs(group.dependencies) do
                if partial then dependency.batchNeeds = dependency.units end
                dependency.recipe = depRoute[dependency.item]
                dependency.route = depRoute
                dependency.group = group
                dependency.partial = partial
                if ancestorMats then
                    dependency.ancestorMaterials = ancestorMats
                end
                dependencies[#dependencies + 1] = dependency
            end
        elseif rank == 4 then
            hardBlock = hardBlock or diag
        end
    end
    if preferredRank >= 3 then
        local fallbackWaiting, fallbackChoice = readyWaitingReason, nil
        for _, wc in ipairs(waitingChoices) do
            if rankBudget.left <= 0 then break end
            if wc.accessible or not fallbackWaiting then
                local wcRank = recipeRank(state, wc.choice, 1, depth, visiting, available, rankBudget, {}, {})
                if wcRank < 3 then
                    if wc.accessible then
                        if depth == 1 then
                            local wcBatches = M.clampBatches(needed, wc.choice.recipe.count, state.maxBatch, goalMeta)
                            state.lastPlanReserve = collectChoiceReserve(state, wc.choice, wcBatches)
                        end
                        visiting[item] = nil
                        return nil, wc.diag
                    end
                    if not fallbackWaiting then
                        fallbackWaiting, fallbackChoice = wc.diag, wc.choice
                    end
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
    local firstBlock, firstBlockReserve
    for _, dependency in ipairs(dependencies) do
        local key = dependency.camp .. "/" .. dependency.item .. "/" .. tostring(dependency.batchNeeds)
            .. "/" .. (dependency.recipe or "")
        if not checked[key] and state.budget > 0 then
            checked[key] = true
            state.budget = state.budget - 1
            distinct[#distinct + 1] = dependency
            local bestSource, bestAmount
            local unloadedSurplus = 0
            for _, source in ipairs(state.snapshot.camps or {}) do
                local available = math.min(dependency.stock.camps[source.id] or 0,
                    dependency.stock.actual - dependency.localStock, dependency.batchNeeds - dependency.localStock)
                local rejection = state.rejected[M.routeKey(source.id, dependency.camp, dependency.item)]
                if source.id ~= dependency.camp then
                    if isBaseUnloaded(state.snapshot, source.id) then
                        unloadedSurplus = unloadedSurplus + (dependency.stock.camps[source.id] or 0) + (dependency.stock.pending[source.id] or 0)
                        if available > 0 then
                            firstBlock = firstBlock or block("unloaded_base", "源据点未加载或暂不可访问，任务已挂起",
                                dependency.item, source.id)
                        end
                    elseif available > 0 then
                        if rejection then
                            firstBlock = firstBlock or rejection.diagnostic
                        elseif not bestAmount or available > bestAmount then
                            bestSource, bestAmount = source.id, available
                        end
                    end
                end
            end
            dependency.unloadedSurplus = unloadedSurplus
            if bestSource then
                if journal.holdsStock(state.snapshot, dependency.item, dependency.camp) then
                    local diag = orderStatus(state.snapshot, dependency.item, dependency.camp)
                    if diag.code == "queue" or diag.code == "delivery" then
                        diag.phase = "prerequisite"
                        if depth == 1 and not firstBlock then
                            local effBatches = dependency.partial and 1 or dependency.group.batches
                            firstBlockReserve = collectChoiceReserve(state, dependency.group.choice, effBatches, dependency.item)
                        end
                    end
                    firstBlock = firstBlock or diag
                elseif state.onlyCamp and dependency.camp ~= state.onlyCamp then
                    firstBlock = firstBlock or block("access", "进入目标据点后可调拨原料", dependency.item, dependency.camp)
                else
                    if depth == 1 then
                        local effBatches = dependency.partial and 1 or dependency.group.batches
                        state.lastPlanReserve = collectChoiceReserve(state, dependency.group.choice, effBatches, dependency.item)
                    end
                    visiting[item] = nil
                    return { kind = "transfer", item = dependency.item, source = bestSource,
                        destination = dependency.camp, amount = bestAmount }
                end
            end
        end
    end
    for _, dependency in ipairs(distinct) do
        local effectiveFuture = math.max(0, dependency.stock.future - (dependency.unloadedSurplus or 0))
        local missing = dependency.batchNeeds - effectiveFuture
        if missing > 0 or effectiveFuture > dependency.stock.actual then
            local action, blocked = planItem(state, dependency.item, missing, dependency.camp,
                depth + 1, visiting, dependency.route, dependency.ancestorMaterials)
            if action then
                if dependency.ancestorMaterials and action.kind == "produce" and action.item == dependency.item
                    and action.station.camp == dependency.camp
                    and ((state.snapshot.pending or {})[dependency.item] or 0) == 0 then
                    -- Extra prerequisite batches must leave every ancestor recipe's other inputs available.
                    local usesParentMaterial = false
                    for material in pairs(action.recipe.materials or {}) do
                        if dependency.ancestorMaterials[material] then
                            usesParentMaterial = true
                            break
                        end
                    end
                    if not usesParentMaterial then action.sharedDemand = dependency.batchNeeds end
                end
                if depth == 1 then
                    local effBatches = dependency.partial and 1 or dependency.group.batches
                    state.lastPlanReserve = collectChoiceReserve(state, dependency.group.choice, effBatches, dependency.item, action.item)
                end
                visiting[item] = nil
                return action
            end
            if blocked.code == "queue" or blocked.code == "delivery" then
                local diag = block(blocked.code, blocked.message, blocked.item, blocked.camp, blocked.station, blocked.suitability)
                diag.phase = "prerequisite"
                blocked = diag
                if depth == 1 and not firstBlock then
                    local effBatches = dependency.partial and 1 or dependency.group.batches
                    firstBlockReserve = collectChoiceReserve(state, dependency.group.choice, effBatches, dependency.item, blocked.item)
                end
            end
            firstBlock = firstBlock or blocked
        end
    end
    if depth == 1 and firstBlockReserve then
        state.lastPlanReserve = firstBlockReserve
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
        campSuitabilityPower = options.campSuitabilityPower,
        disabledStations = options.disabledStations,
        externalOccupied = options.externalOccupied,
        externalReserves = options.externalReserves,
        stationPerfScoreFn = options.stationPerfScoreFn,
        adaptiveBatches = options.adaptiveBatches,
        sourceOptions = options,
    }
    local priorityBonus = options.priorityBonus or {}
    local shortage = {}
    for item, target in pairs(goals) do
        local stock = snapshot.stock[item] or 0
        local pending = snapshot.pending[item] or 0
        local needed = target - stock - pending
        local triggerGap = hysteresisPct > 0 and math.ceil(target * hysteresisPct / 100) or 1
        if needed > 0 and (pending > 0 or isAwaitingAtCamp(snapshot, nil, item) or needed >= triggerGap) then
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
    local awaitingItem, awaitingCampId = firstAwaitingItem(snapshot)
    if awaitingItem then return nil, orderStatus(snapshot, awaitingItem, awaitingCampId) end
    for item, target in pairs(goals) do
        if (snapshot.stock[item] or 0) < target then
            local stall = findOutputStallForItem(snapshot, "*", item)
            if stall then return nil, stall end
            return nil, block("queue", "剩余缺口已有排队或待搬产物", item)
        end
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
        local awaitingStId = awaitingStationIdFor(snapshot, itemId, campId)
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
    local readySkips = runtime and runtime.readySkips
    local priorityBonus = options.priorityBonus or {}
    local goalDiags = type(options.goalDiagnostics) == "table" and options.goalDiagnostics or nil
    local now = (type(options.now) == "number" and options.now)
        or (type(snapshot.at) == "number" and snapshot.at) or nil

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
                    priority = tonumber(goal.priority) or 0,
                    hysteresisPct = goal.hysteresisPct,
                    baseStock = goal.baseStock,
                    batchCount = goal.batchCount,
                    completed = goal.completed,
                    deadlineAt = goal.deadlineAt,
                    demandIds = copyStringList(goal.demandIds),
                    hasExternal = goal.hasExternal == true,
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
        campSuitabilityPower = options.campSuitabilityPower,
        crossScopeBatch = options.crossScopeBatch == true,
        disabledStations = options.disabledStations,
        externalOccupied = options.externalOccupied,
        externalReserves = options.externalReserves,
        stationPerfScoreFn = options.stationPerfScoreFn,
        adaptiveBatches = options.adaptiveBatches,
        sourceOptions = options,
        softReserve = {},
        supply = {},
    }

    local shortage = {}
    local unloadedReason = nil
    for _, goal in ipairs(enabledGoals) do
        local isMet = (goal.hasExternal ~= true) and runtime and runtime.met and runtime.met[goal.id] == true
        if not isMet then
            if goal.campId ~= "*" and isBaseUnloaded(snapshot, goal.campId) then
                local uDiag = {
                    code = "unloaded_base",
                    message = "目标据点未加载或暂不可访问，任务已挂起",
                    item = goal.itemId,
                    camp = goal.campId,
                    goal = goal.itemId,
                    goalId = goal.id,
                    targetCamp = goal.campId,
                }
                if goalDiags then goalDiags[goal.id] = uDiag end
                if not unloadedReason then unloadedReason = uDiag end
            else
            local current
            if goal.campId == "*" then
                current = (snapshot.stock and snapshot.stock[goal.itemId]) or 0
            else
                local camp = snapshot.campById and snapshot.campById[goal.campId]
                current = (camp and camp.stock and camp.stock[goal.itemId]) or 0
            end
            local pending = campPendingForItem(snapshot, goal.campId, goal.itemId)
            local needed = goal.target - current - pending
            local hyst = goal.hysteresisPct ~= nil and goal.hysteresisPct or defaultHyst
            local resumeThreshold = hyst > 0 and (goal.target - math.max(1, math.ceil(goal.target * hyst / 100))) or (goal.target - 1)
            local active = needed > 0
            if active and not (runtime and runtime.met) then
                local triggerGap = hyst > 0 and math.ceil(goal.target * hyst / 100) or 1
                local campScope = goal.campId ~= "*" and goal.campId or nil
                active = pending > 0 or isAwaitingAtCamp(snapshot, campScope, goal.itemId) or needed >= triggerGap
            end
            if active then
                local score = (needed / goal.target) + (priorityBonus[goal.itemId] or 0)
                local skipped = (readySkips and readySkips[goal.id]) or 0
                shortage[#shortage + 1] = {
                    id = goal.id,
                    campId = goal.campId,
                    item = goal.itemId,
                    needed = needed,
                    current = current,
                    pending = pending,
                    sustained = goal.batchCount == nil,
                    hasExternal = goal.hasExternal == true,
                    resumeThreshold = resumeThreshold,
                    priority = goal.priority,
                    deadlineBoost = deadlineUrgency(goal, now),
                    fraction = score,
                    overdue = skipped >= readySkipLimit and skipped or 0,
                    demandIds = goal.demandIds,
                }
            elseif goalDiags then
                local stall = current < goal.target and findOutputStallForItem(snapshot, goal.campId, goal.itemId) or nil
                if stall then
                    goalDiags[goal.id] = {
                        code = stall.code,
                        message = stall.message,
                        item = stall.item,
                        camp = stall.camp,
                        station = stall.station,
                        goal = goal.itemId,
                        goalId = goal.id,
                        targetCamp = goal.campId,
                        suitability = stall.suitability,
                    }
                elseif current < goal.target and needed <= 0 then
                    goalDiags[goal.id] = {
                        code = "queue",
                        phase = "queue",
                        message = "在产/待搬库存已覆盖目标，防超产等待入库",
                        item = goal.itemId,
                        goal = goal.itemId,
                        goalId = goal.id,
                        targetCamp = goal.campId,
                    }
                else
                    goalDiags[goal.id] = nil
                end
            end
            end
        elseif goalDiags then
            goalDiags[goal.id] = nil
        end
    end

    table.sort(shortage, function(a, b)
        if a.overdue ~= b.overdue then return a.overdue > b.overdue end
        if a.priority ~= b.priority then return a.priority > b.priority end
        local aBoost = a.deadlineBoost or 0
        local bBoost = b.deadlineBoost or 0
        if aBoost ~= bBoost then return aBoost > bBoost end
        return a.fraction > b.fraction or (a.fraction == b.fraction and a.id < b.id)
    end)

    local function commitSoftReserve(entries, tier)
        if not entries then return end
        for i = 1, #entries do
            local r = entries[i]
            if r.camp and r.item and r.amount and r.amount > 0 then
                local list = state.softReserve[r.item]
                if not list then
                    list = {}
                    state.softReserve[r.item] = list
                end
                list[#list + 1] = { camp = r.camp, amount = r.amount, tier = tier }
            end
        end
    end

    local chosenAction, sharedGoals, sharedItems, sharedGlobalItems
    local reason = nil
    for _, entry in ipairs(shortage) do
        local tier = (entry.overdue and entry.overdue > 0) and (1000 + entry.overdue) or (entry.priority or 0)
        state.currentTier = tier
        state.lastPlanReserve = nil
        local transferBlocked
        local transferableSurplus, incomingSurplus = 0, 0
        local entryAction = nil
        local destination = entry.campId ~= "*" and snapshot.campById and snapshot.campById[entry.campId]
        -- 1. For camp-specific goals, prefer transferring surplus from another camp first
        if destination and journal.holdsStock(snapshot, entry.item, entry.campId) then
            transferBlocked = orderStatus(snapshot, entry.item, entry.campId)
        elseif destination and isBaseUnloaded(snapshot, entry.campId) then
            transferBlocked = block("unloaded_base", "目标据点未加载或暂不可访问，任务已挂起", entry.item, entry.campId)
        elseif destination then
            local bestSource, bestAmount
            local stock = supply(state, entry.item)
            for _, src in ipairs(snapshot.camps or {}) do
                if src.id ~= entry.campId then
                    if isBaseUnloaded(snapshot, src.id) then
                        local avail = stock.camps[src.id] or 0
                        if avail > 0 then
                            transferBlocked = transferBlocked or block("unloaded_base", "源据点未加载或暂不可访问，任务已挂起", entry.item, src.id)
                        end
                    else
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
                        demandIds = copyStringList(entry.demandIds),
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
                local goalMeta = {
                    sustained = entry.sustained,
                    current = entry.current,
                    pending = entry.pending + transferableSurplus + incomingSurplus,
                    resumeThreshold = entry.resumeThreshold,
                }
                entryAction, blocked = planItem(state, entry.item, remainingNeeded, preferredCamp, 1, {}, nil, nil, goalMeta)
            elseif incomingSurplus > 0 then
                blocked = block("queue", "等待异地在产物品入库后调拨", entry.item, entry.campId)
            end
            if entryAction then
                entryAction.goal = entry.item
                entryAction.goalId = entry.id
                entryAction.targetCamp = entry.campId
                entryAction.demandIds = copyStringList(entry.demandIds)
            end
        end

        if entryAction then
            if entryAction.item ~= entry.item and state.lastPlanReserve then
                commitSoftReserve(state.lastPlanReserve, tier)
            end
            if not chosenAction then
                chosenAction = entryAction
                if chosenAction.sharedDemand then
                    sharedGoals = { [entry.id] = true }
                    sharedItems = { [entry.item] = true }
                    sharedGlobalItems = entry.campId == "*" and { [entry.item] = true } or {}
                    chosenAction.sharedGoalIds = sharedGoals
                end
            elseif sharedGoals and entryAction.sharedDemand and not sharedGoals[entry.id]
                and not (sharedItems[entry.item] and (entry.campId == "*" or sharedGlobalItems[entry.item]))
                and (entryAction.targetCamp == chosenAction.targetCamp
                    or entryAction.targetCamp == "*"
                    or chosenAction.targetCamp == "*"
                    or state.crossScopeBatch == true)
                and entryAction.item == chosenAction.item
                and entryAction.station == chosenAction.station and entryAction.recipe == chosenAction.recipe
                and chosenAction.batches < chosenAction.batchCapacity then
                sharedGoals[entry.id] = true
                sharedItems[entry.item] = true
                if entry.campId == "*" then sharedGlobalItems[entry.item] = true end
                chosenAction.demandIds = unionStringLists(chosenAction.demandIds, entryAction.demandIds)
                -- Both goals draw from the same supply. Deduct it only once before rounding.
                chosenAction.sharedDemand = chosenAction.sharedDemand + entryAction.sharedDemand
                local missing = chosenAction.sharedDemand - supply(state, chosenAction.item).future
                chosenAction.batches = math.min(chosenAction.batchCapacity,
                    math.ceil(missing / chosenAction.recipe.count))
            end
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
            elseif not sharedGoals or chosenAction.batches >= chosenAction.batchCapacity then
                return chosenAction
            end
        else
            local diag = blocked or transferBlocked
            if diag then
                if state.lastPlanReserve
                    and (diag.phase == "prerequisite" or diag.code == "queue" or diag.code == "delivery") then
                    commitSoftReserve(state.lastPlanReserve, tier)
                end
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
                if diag.code == "covered" and entry.sustained and entry.current > entry.resumeThreshold
                    and entry.hasExternal ~= true and runtime and runtime.met then
                    runtime.met[entry.id] = true
                end
                if goalDiags then
                    goalDiags[entry.id] = entryDiag
                end
                if not reason and diag.code ~= "covered" then
                    reason = entryDiag
                end
            elseif goalDiags then
                goalDiags[entry.id] = nil
            end
        end
    end

    if chosenAction then return chosenAction end
    if reason then return nil, reason end
    if unloadedReason then return nil, unloadedReason end
    local awaitingItem, awaitingCampId = firstAwaitingItem(snapshot)
    if awaitingItem then
        return nil, orderStatus(snapshot, awaitingItem, awaitingCampId)
    end
    for _, goal in ipairs(enabledGoals) do
        local isMet = (goal.hasExternal ~= true) and runtime and runtime.met and runtime.met[goal.id] == true
        if not isMet then
            local current
            if goal.campId == "*" then
                current = (snapshot.stock and snapshot.stock[goal.itemId]) or 0
            else
                local camp = snapshot.campById and snapshot.campById[goal.campId]
                current = (camp and camp.stock and camp.stock[goal.itemId]) or 0
            end
            if current < goal.target then
                local stall = findOutputStallForItem(snapshot, goal.campId, goal.itemId)
                if stall then
                    return nil, {
                        code = stall.code,
                        message = stall.message,
                        item = stall.item,
                        camp = stall.camp,
                        station = stall.station,
                        goal = goal.itemId,
                        goalId = goal.id,
                        targetCamp = goal.campId,
                        suitability = stall.suitability,
                    }
                end
                local pending = campPendingForItem(snapshot, goal.campId, goal.itemId)
                if current + pending >= goal.target then
                    local diag = block("queue", "在产/待搬库存已覆盖目标，防超产等待入库", goal.itemId,
                        goal.campId ~= "*" and goal.campId or nil)
                    diag.phase = "queue"
                    return nil, diag
                end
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
        byOutput = byOutput, disabledStations = options.disabledStations,
        externalOccupied = options.externalOccupied, externalReserves = options.externalReserves,
        onlyCamp = options.onlyCamp, rejected = options.rejected, sourceOptions = options }
    local entries = {}
    if #goalList > 0 then
        for _, goal in ipairs(goalList) do
            if type(goal) == "table" and goal.enabled ~= false and goal.itemId
                and type(goal.target) == "number" and goal.target > 0 then
                local campId = goalCampId(goal)
                local goalId = goal.id or (campId .. ":" .. goal.itemId)
                if not isCompletedBatch(goal, runtime, goalId) then
                    reserveGoal(state, campId, goal.itemId, goal.target)
                    local isMet = (goal.hasExternal ~= true) and runtime and runtime.met and runtime.met[goalId] == true
                    if not isMet then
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
            if availability and availability.hasRecipe and not gathererFor(snapshot, item, options.disabledStations, options) then return false end
            setValue(missing, item, (missing[item] or 0) + math.ceil(needed))
            return true
        end

        local candidates, seen = {}, {}
        visiting[item] = true
        for _, choice in ipairs(choices) do
            local station, recipe = choice.station, choice.recipe
            local accessible = not options.onlyCamp or station.camp == options.onlyCamp
            local rejected = options.rejected and options.rejected[station.id .. "/" .. recipe.id]
            local extOccupied = isExternalOccupied(options.externalOccupied, station.id)
            local unloaded = isBaseUnloaded(snapshot, station.camp)
            local waiting = rejected or extOccupied or unloaded or not station.idle or (station.energyRequired and station.energyWaiting)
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
function M.maxCraftable(snapshot, itemId, options)
    if not snapshot or not itemId or type(snapshot.stock) ~= "table" then
        return 0
    end
    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local topChoices = byOutput[itemId]
    if not topChoices or #topChoices == 0 then
        return 0
    end

    local stockMap = snapshot.stock
    local extReserves = type(options) == "table" and options.externalReserves or nil
    local spendableCache = extReserves and {} or nil
    local function spendableStock(item)
        local raw = stockMap[item] or 0
        if not extReserves or raw <= 0 then return raw end
        local cached = spendableCache[item]
        if cached ~= nil then return cached end
        local lockedByCamp = 0
        if type(snapshot.camps) == "table" and #snapshot.camps > 0 then
            for _, camp in ipairs(snapshot.camps) do
                if camp.id then
                    local campQty = (camp.stock and camp.stock[item]) or 0
                    if campQty > 0 then
                        local cRes = externalCampReserve(extReserves, camp.id, item)
                        if cRes > 0 then
                            lockedByCamp = lockedByCamp + math.min(campQty, cRes)
                        end
                    end
                end
            end
        else
            lockedByCamp = externalTotalCampReserve(extReserves, item)
        end
        local extGlob = externalGlobalReserve(extReserves, item)
        local rem = math.max(0, raw - lockedByCamp - extGlob)
        spendableCache[item] = rem
        return rem
    end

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
        local avail = spendableStock(item) - (used[item] or 0)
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
                local used, log = { [itemId] = spendableStock(itemId) }, {}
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

local function findCampStock(snapshot, campId, itemId)
    if not snapshot or not campId or not itemId then return 0 end
    local camp = snapshot.campById and snapshot.campById[campId]
    if not camp and type(snapshot.camps) == "table" then
        for _, c in ipairs(snapshot.camps) do
            if c.id == campId then
                camp = c
                break
            end
        end
    end
    return (camp and camp.stock and camp.stock[itemId]) or 0
end

local function queryThroughputSecPerUnit(getThroughputFn, stationId, recipeId, itemId)
    if type(getThroughputFn) ~= "function" then return nil end
    local ok, tp = pcall(getThroughputFn, stationId, recipeId, itemId)
    if not ok or type(tp) ~= "table" then return nil end
    local spu = tp.emaSecPerUnit
    if type(spu) == "number" and spu > 0 and spu == spu and spu < math.huge then
        return spu
    end
    return nil
end

local function getCampSuitPower(campSuitabilityPower, campId, suit)
    if type(campSuitabilityPower) == "table" and campId and suit then
        local campPowers = campSuitabilityPower[campId]
        if type(campPowers) == "table" and type(campPowers[suit]) == "number" then
            return campPowers[suit]
        end
    end
    return 0
end

local function suitPowerEtaFactor(power)
    if power >= 400 then return 0.6 end
    if power >= 200 then return 0.8 end
    if power > 0 then return 1.0 end
    return 1.5
end

local function hasRecipeInSnapshot(snapshot, itemId)
    if not snapshot or not itemId then return false end
    if type(snapshot.recipes) == "table" then
        for _, r in pairs(snapshot.recipes) do
            if type(r) == "table" and r.output == itemId then
                return true
            end
        end
    end
    return false
end

local blockingBottleneckKinds = {
    missing_recipe = true,
    missing_station = true,
    raw_material = true,
    cycle = true,
    budget = true,
    external_conflict = true,
    disabled_station = true,
    unloaded_base = true,
    energy = true,
    syncing = true,
}

-- Pure read-only production simulation and ETA estimator.
-- Never mutates snapshot, goal, or opts.
function M.simulateGoal(snapshot, goal, opts)
    local itemId = type(goal) == "table" and (goal.itemId or goal.item) or nil
    local campId = (type(goal) == "table" and goal.campId ~= nil and goal.campId ~= "")
        and tostring(goal.campId) or "*"
    local target = math.max(0, tonumber(type(goal) == "table" and goal.target or 0) or 0)
    opts = type(opts) == "table" and opts or {}

    if type(snapshot) ~= "table" or not itemId then
        return {
            craftableNow = 0,
            totalDeficit = 0,
            steps = {},
            transfers = {},
            bottlenecks = {},
            etaSec = nil,
            etaConfidence = "unknown",
        }
    end

    local current
    if campId == "*" then
        current = (snapshot.stock and snapshot.stock[itemId]) or 0
    else
        current = findCampStock(snapshot, campId, itemId)
    end
    local pending = campPendingForItem(snapshot, campId, itemId)
    local totalDeficit = math.max(0, target - current - pending)

    if snapshot.incomplete then
        return {
            craftableNow = 0,
            totalDeficit = totalDeficit,
            steps = {},
            transfers = {},
            bottlenecks = { { kind = "syncing", item = itemId, missing = totalDeficit } },
            etaSec = nil,
            etaConfidence = "unknown",
        }
    end

    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local craftableNow = M.maxCraftable(snapshot, itemId, opts) or 0
    local simMaxDepth = (type(opts.maxDepth) == "number" and opts.maxDepth >= 1)
        and math.floor(opts.maxDepth) or 12
    local maxBudget = (type(opts.nodeBudget) == "number" and opts.nodeBudget >= 1)
        and math.floor(opts.nodeBudget) or 256
    local defaultBatchSec = (type(opts.defaultBatchSec) == "number" and opts.defaultBatchSec > 0)
        and opts.defaultBatchSec or 15
    local getThroughputFn = type(opts.getThroughputFn) == "function" and opts.getThroughputFn or nil
    local campSuitabilityPower = opts.campSuitabilityPower
    local campRoles = opts.campRoles
    local disabledStations = opts.disabledStations
    local externalOccupied = opts.externalOccupied
    local onlyCamp = opts.onlyCamp
    local perfScoreFn = type(opts.stationPerfScoreFn) == "function" and opts.stationPerfScoreFn or nil
    local simRoleState = campRoles and { campRoles = campRoles } or nil

    local function estimateInFlightEta(unitsNeeded)
        if unitsNeeded <= 0 then return 0, "measured" end
        local spu = queryThroughputSecPerUnit(getThroughputFn, nil, nil, itemId)
        if spu then
            return math.max(1, math.ceil(unitsNeeded * spu)), "measured"
        end
        local choices = byOutput[itemId]
        local recipeCount = 1
        if choices and choices[1] and choices[1].recipe then
            recipeCount = math.max(1, math.floor(tonumber(choices[1].recipe.count) or 1))
        end
        return math.max(1, math.ceil(unitsNeeded * (defaultBatchSec / recipeCount))), "estimated"
    end

    if totalDeficit <= 0 then
        if current >= target then
            return {
                craftableNow = craftableNow,
                totalDeficit = 0,
                steps = {},
                transfers = {},
                bottlenecks = {},
                etaSec = 0,
                etaConfidence = "measured",
            }
        end
        local inFlightEta, inFlightConf = estimateInFlightEta(math.max(0, target - current))
        return {
            craftableNow = craftableNow,
            totalDeficit = 0,
            steps = {},
            transfers = {},
            bottlenecks = {},
            etaSec = inFlightEta,
            etaConfidence = inFlightConf,
        }
    end

    -- Clone virtual stock (per-camp and global) so snapshot is never mutated.
    local extReserves = opts.externalReserves
    local vStock = { byCamp = {}, total = {}, campOrder = {} }
    local campSumByItem = {}
    local campReservedByItem = {}
    for _, camp in ipairs(snapshot.camps or {}) do
        if camp.id then
            vStock.campOrder[#vStock.campOrder + 1] = camp.id
            local copy = {}
            local campUnloaded = isBaseUnloaded(snapshot, camp.id)
            for k, v in pairs(camp.stock or {}) do
                if type(v) == "number" and v > 0 then
                    local deducted
                    if campUnloaded then
                        deducted = v
                    else
                        local cRes = externalCampReserve(extReserves, camp.id, k)
                        deducted = math.min(v, cRes)
                    end
                    local rem = v - deducted
                    if deducted > 0 then
                        campReservedByItem[k] = (campReservedByItem[k] or 0) + deducted
                    end
                    if rem > 0 then
                        copy[k] = rem
                        campSumByItem[k] = (campSumByItem[k] or 0) + rem
                    end
                end
            end
            vStock.byCamp[camp.id] = copy
        end
    end
    table.sort(vStock.campOrder)
    for k, v in pairs(snapshot.stock or {}) do
        if type(v) == "number" and v > 0 then
            local deductedCamp = campReservedByItem[k] or 0
            if #vStock.campOrder == 0 then
                deductedCamp = externalTotalCampReserve(extReserves, k)
            end
            local extGlob = externalGlobalReserve(extReserves, k)
            local rem = math.max(0, v - deductedCamp - extGlob)
            if rem > 0 then
                vStock.total[k] = rem
            end
        end
    end
    for k, sum in pairs(campSumByItem) do
        local extGlob = externalGlobalReserve(extReserves, k)
        local campAvail = math.max(0, sum - extGlob)
        if (vStock.total[k] or 0) < campAvail then
            vStock.total[k] = campAvail
        end
    end

    -- Reserve the goal item's already-counted current stock so deficit is not double-counted.
    if campId == "*" then
        vStock.total[itemId] = 0
        for _, cId in ipairs(vStock.campOrder) do
            if vStock.byCamp[cId] then
                vStock.byCamp[cId][itemId] = 0
            end
        end
    elseif current > 0 then
        if vStock.byCamp[campId] then
            local loc = vStock.byCamp[campId][itemId] or 0
            local deduct = math.min(loc, current)
            vStock.byCamp[campId][itemId] = loc - deduct
        end
        vStock.total[itemId] = math.max(0, (vStock.total[itemId] or 0) - current)
    end

    local steps = {}
    local transfers = {}
    local bottlenecks = {}
    local visiting = {}
    local budget = { left = maxBudget }
    local hardBlocked = false

    local function consumeVirtualStock(item, needQty, destCamp)
        local rem = needQty
        if rem <= 0 then return 0 end
        local totalAvail = vStock.total[item] or 0
        if totalAvail <= 0 then return rem end

        if destCamp and destCamp ~= "*" and not isBaseUnloaded(snapshot, destCamp) and vStock.byCamp[destCamp] then
            local loc = math.min(vStock.byCamp[destCamp][item] or 0, totalAvail)
            if loc > 0 then
                local take = math.min(rem, loc)
                vStock.byCamp[destCamp][item] = (vStock.byCamp[destCamp][item] or 0) - take
                vStock.total[item] = totalAvail - take
                totalAvail = vStock.total[item]
                rem = rem - take
            end
        end

        if rem <= 0 or totalAvail <= 0 then return rem end

        local remainingInCamps = 0
        for _, cId in ipairs(vStock.campOrder) do
            local campMap = vStock.byCamp[cId]
            if cId ~= destCamp and not isBaseUnloaded(snapshot, cId) then
                local avail = math.min((campMap and campMap[item]) or 0, totalAvail)
                if rem > 0 and totalAvail > 0 and avail > 0 then
                    local take = math.min(rem, avail)
                    campMap[item] = campMap[item] - take
                    vStock.total[item] = totalAvail - take
                    totalAvail = vStock.total[item]
                    rem = rem - take
                    if destCamp and destCamp ~= "*" then
                        transfers[#transfers + 1] = {
                            item = item,
                            source = cId,
                            destination = destCamp,
                            amount = take,
                        }
                    end
                end
            end
            if campMap then
                remainingInCamps = remainingInCamps + (campMap[item] or 0)
            end
        end

        -- Fallback for unattributed stock when snapshot.camps omits camp stock tables.
        if rem > 0 and totalAvail > 0 and remainingInCamps == 0 then
            local take = math.min(rem, totalAvail)
            vStock.total[item] = totalAvail - take
            rem = rem - take
        end

        return rem
    end

    local function creditVirtualStock(item, targetCamp, surplus)
        if surplus <= 0 then return end
        vStock.total[item] = (vStock.total[item] or 0) + surplus
        if targetCamp and targetCamp ~= "*" then
            if not vStock.byCamp[targetCamp] then
                vStock.byCamp[targetCamp] = {}
                vStock.campOrder[#vStock.campOrder + 1] = targetCamp
                table.sort(vStock.campOrder)
            end
            vStock.byCamp[targetCamp][item] = (vStock.byCamp[targetCamp][item] or 0) + surplus
        end
    end

    local function hasRunnableChoiceFor(item)
        local choices = byOutput[item]
        if not choices then return false end
        for _, ch in ipairs(choices) do
            local st = ch.station
            if st
                and (not onlyCamp or st.camp == onlyCamp)
                and not isBaseUnloaded(snapshot, st.camp)
                and not (disabledStations and disabledStations[st.id])
                and not isExternalOccupied(externalOccupied, st.id)
                and not (st.energyRequired and st.energyWaiting) then
                return true
            end
        end
        return false
    end

    local function simNeed(item, needQty, destCamp, depth)
        if needQty <= 0 then return end
        if budget.left <= 0 then
            bottlenecks[#bottlenecks + 1] = {
                kind = "budget",
                item = item,
                missing = needQty,
                camp = destCamp ~= "*" and destCamp or nil,
            }
            hardBlocked = true
            return
        end
        budget.left = budget.left - 1

        if depth > simMaxDepth then
            bottlenecks[#bottlenecks + 1] = {
                kind = "cycle",
                item = item,
                missing = needQty,
                camp = destCamp ~= "*" and destCamp or nil,
            }
            hardBlocked = true
            return
        end

        local rem = consumeVirtualStock(item, needQty, destCamp)
        if rem <= 0 then return end

        if visiting[item] then
            bottlenecks[#bottlenecks + 1] = {
                kind = "cycle",
                item = item,
                missing = rem,
                camp = destCamp ~= "*" and destCamp or nil,
            }
            hardBlocked = true
            return
        end

        local choices = byOutput[item]
        if not choices or #choices == 0 then
            local kind
            local avail = snapshot.recipeAvailability and snapshot.recipeAvailability[item]
            local gatherer, gathererBlock = gathererFor(snapshot, item, disabledStations, opts)
            if gatherer or gathererBlock then
                kind = "raw_material"
            elseif avail and avail.hasRecipe then
                kind = avail.unlocked == false and "missing_recipe" or "missing_station"
            elseif depth > 0 then
                kind = "raw_material"
            elseif hasRecipeInSnapshot(snapshot, item) then
                kind = "missing_station"
            else
                kind = "missing_recipe"
            end
            bottlenecks[#bottlenecks + 1] = {
                kind = kind,
                item = item,
                missing = rem,
                camp = destCamp ~= "*" and destCamp or nil,
            }
            hardBlocked = true
            return
        end

        local runnableChoices = {}
        local extDiag, energyDiag, disabledDiag, unloadedDiag
        for _, choice in ipairs(choices) do
            local st = choice.station
            if st then
                if onlyCamp and st.camp ~= onlyCamp then
                    -- Outside scoped camp filter
                elseif isBaseUnloaded(snapshot, st.camp) then
                    unloadedDiag = unloadedDiag or {
                        kind = "unloaded_base",
                        item = item,
                        missing = rem,
                        camp = st.camp,
                        station = st.id,
                        suitability = st.workSuitability,
                    }
                elseif disabledStations and disabledStations[st.id] then
                    disabledDiag = disabledDiag or {
                        kind = "disabled_station",
                        item = item,
                        missing = rem,
                        camp = st.camp,
                        station = st.id,
                        suitability = st.workSuitability,
                    }
                elseif isExternalOccupied(externalOccupied, st.id) then
                    extDiag = extDiag or {
                        kind = "external_conflict",
                        item = item,
                        missing = rem,
                        camp = st.camp,
                        station = st.id,
                        suitability = st.workSuitability,
                    }
                elseif st.energyRequired and st.energyWaiting then
                    energyDiag = energyDiag or {
                        kind = "energy",
                        item = item,
                        missing = rem,
                        camp = st.camp,
                        station = st.id,
                        suitability = 4,
                    }
                else
                    runnableChoices[#runnableChoices + 1] = choice
                end
            end
        end

        if #runnableChoices == 0 then
            local diag = extDiag or energyDiag or unloadedDiag or disabledDiag or {
                kind = "missing_station",
                item = item,
                missing = rem,
                camp = destCamp ~= "*" and destCamp or nil,
            }
            bottlenecks[#bottlenecks + 1] = diag
            hardBlocked = true
            return
        end

        local bestCand = nil
        for _, choice in ipairs(runnableChoices) do
            local recipe, station = choice.recipe, choice.station
            local count = math.max(1, math.floor(tonumber(recipe.count) or 1))
            local batches = math.ceil(rem / count)
            local unproducible = 0
            local missingInputs = 0
            local missingRawUnits = 0
            for _, mat in ipairs(sortedKeys(recipe.materials or {})) do
                local units = recipe.materials[mat] or 0
                if units > 0 then
                    local req = batches * units
                    local avail = vStock.total[mat] or 0
                    if req > avail then
                        missingInputs = missingInputs + 1
                        if visiting[mat] or not hasRunnableChoiceFor(mat) then
                            unproducible = unproducible + 1
                            missingRawUnits = missingRawUnits + (req - avail)
                        end
                    end
                end
            end
            local roleMatch = stationRoleMatch(simRoleState, station)
            local locScore = (destCamp and destCamp ~= "*" and station.camp == destCamp and 2 or 0) + roleMatch
            local suitPower = getCampSuitPower(campSuitabilityPower, station.camp, station.workSuitability)
            local perfScore = evalPerfScore(perfScoreFn, station.id, recipe.id)
            local isFlaky = perfScore < -20

            local isBetter = false
            if not bestCand then
                isBetter = true
            elseif unproducible ~= bestCand.unproducible then
                isBetter = unproducible < bestCand.unproducible
            elseif missingRawUnits ~= bestCand.missingRawUnits then
                isBetter = missingRawUnits < bestCand.missingRawUnits
            elseif missingInputs ~= bestCand.missingInputs then
                isBetter = missingInputs < bestCand.missingInputs
            elseif locScore ~= bestCand.locScore then
                isBetter = locScore > bestCand.locScore
            elseif isFlaky ~= bestCand.isFlaky then
                isBetter = not isFlaky
            elseif suitPower ~= bestCand.suitPower then
                isBetter = suitPower > bestCand.suitPower
            elseif perfScore ~= bestCand.perfScore then
                isBetter = perfScore > bestCand.perfScore
            elseif tostring(station.id or "") ~= tostring(bestCand.station.id or "") then
                isBetter = tostring(station.id or "") < tostring(bestCand.station.id or "")
            else
                isBetter = tostring(recipe.id or "") < tostring(bestCand.recipe.id or "")
            end

            if isBetter then
                bestCand = {
                    choice = choice,
                    recipe = recipe,
                    station = station,
                    count = count,
                    batches = batches,
                    unproducible = unproducible,
                    missingRawUnits = missingRawUnits,
                    missingInputs = missingInputs,
                    locScore = locScore,
                    suitPower = suitPower,
                    perfScore = perfScore,
                    isFlaky = isFlaky,
                }
            end
        end

        local recipe = bestCand.recipe
        local station = bestCand.station
        local batches = bestCand.batches
        local stepUnits = batches * bestCand.count

        visiting[item] = true
        for _, mat in ipairs(sortedKeys(recipe.materials or {})) do
            local units = recipe.materials[mat] or 0
            if units > 0 then
                simNeed(mat, batches * units, station.camp or destCamp, depth + 1)
            end
        end
        visiting[item] = nil

        local spu = queryThroughputSecPerUnit(getThroughputFn, station.id, recipe.id, item)
        local stepEtaSec, etaSource
        if spu then
            stepEtaSec = math.max(1, math.ceil(stepUnits * spu))
            etaSource = "measured"
        else
            local factor = suitPowerEtaFactor(bestCand.suitPower)
            stepEtaSec = math.max(1, math.ceil(batches * defaultBatchSec * factor))
            etaSource = "estimated"
        end

        steps[#steps + 1] = {
            item = item,
            recipeId = recipe.id,
            stationId = station.id,
            camp = station.camp,
            batches = batches,
            units = stepUnits,
            suitability = station.workSuitability,
            stepEtaSec = stepEtaSec,
            etaSource = etaSource,
        }

        if destCamp and destCamp ~= "*" and station.camp and station.camp ~= destCamp then
            transfers[#transfers + 1] = {
                item = item,
                source = station.camp,
                destination = destCamp,
                amount = rem,
            }
        end

        creditVirtualStock(item, station.camp, stepUnits - rem)
    end

    simNeed(itemId, totalDeficit, campId, 0)

    local hasBlockingBottleneck = hardBlocked
    if not hasBlockingBottleneck then
        for _, b in ipairs(bottlenecks) do
            if blockingBottleneckKinds[b.kind] then
                hasBlockingBottleneck = true
                break
            end
        end
    end

    local etaSec, etaConfidence
    if hasBlockingBottleneck then
        etaSec = nil
        etaConfidence = "unknown"
    else
        local totalSec = 0
        local measuredCount, estimatedCount = 0, 0
        for _, step in ipairs(steps) do
            totalSec = totalSec + (step.stepEtaSec or 0)
            if step.etaSource == "measured" then
                measuredCount = measuredCount + 1
            else
                estimatedCount = estimatedCount + 1
            end
        end
        if pending > 0 then
            local inFlightEta, inFlightConf = estimateInFlightEta(pending)
            totalSec = totalSec + inFlightEta
            if inFlightConf == "measured" then
                measuredCount = measuredCount + 1
            else
                estimatedCount = estimatedCount + 1
            end
        end
        etaSec = totalSec
        if measuredCount > 0 and estimatedCount > 0 then
            etaConfidence = "partial"
        elseif estimatedCount > 0 then
            etaConfidence = "estimated"
        else
            etaConfidence = "measured"
        end
    end

    return {
        craftableNow = craftableNow,
        totalDeficit = totalDeficit,
        steps = steps,
        transfers = transfers,
        bottlenecks = bottlenecks,
        etaSec = etaSec,
        etaConfidence = etaConfidence,
    }
end

return M
