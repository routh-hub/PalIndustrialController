local M = {}
local journal = require("industrial_journal")
local util = require("industrial_util")

local defaultMaxBatch = 20
local unlimitedBatchCap = 999999
local maxDepth = 16
local readySkipLimit = 4
local deadlineWindowSec = 600
local NIL_SENTINEL = {}

local roleSuitabilityBonus = {
    smelting = { [1] = true },
    manufacturing = { [5] = true, [10] = true },
    farming = { [2] = true, [3] = true, [6] = true, [13] = true },
    mining = { [7] = true, [8] = true, [9] = true },
}

local sourceWaitMessages = {
    farm = "等待农田种植产出材料",
    ranch = "等待牧场产出补充材料",
    expedition = "等待远征获取补充材料",
}

local blockingBottleneckKinds = {
    missing_recipe = true, missing_station = true, raw_material = true,
    cycle = true, budget = true, external_conflict = true,
    disabled_station = true, unloaded_base = true, energy = true, syncing = true,
}

local classifyRankOpts = { skipDisabled = true, checkAwaiting = true, checkIdle = true, checkRejected = true }
local classifyMissingOpts = { skipDisabled = true, checkIdle = true, checkRejected = true }
local classifySimOpts = { filterOnlyCamp = true }
local simStatusKind = {
    unloaded_base = "unloaded_base",
    disabled = "disabled_station",
    external_conflict = "external_conflict",
    energy = "energy",
}

local function resolveMaxBatch(options)
    if options and options.unlimitedBatch == true then return unlimitedBatchCap end
    if options and type(options.maxBatch) == "number" then
        if options.maxBatch == 0 then return unlimitedBatchCap end
        if options.maxBatch >= 1 then
            return util.clampInt(options.maxBatch, 1, unlimitedBatchCap, defaultMaxBatch)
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
        local cur, pend = tonumber(opts.current) or 0, tonumber(opts.pending) or 0
        local resumeThresh = tonumber(opts.resumeThreshold)
        if floorB == 0 and resumeThresh and (cur + pend) > resumeThresh then return 0 end
        if floorB >= 1 and (not resumeThresh or (cur + pend + floorB * count) > resumeThresh) then
            return math.min(cap, floorB)
        end
    end
    return math.min(cap, math.max(1, math.ceil(n / count)))
end

local function stationRoleMatch(state, station)
    local role = state and state.campRoles and station and station.camp and state.campRoles[station.camp]
    return (role and station.workSuitability and roleSuitabilityBonus[role]
        and roleSuitabilityBonus[role][station.workSuitability]) and 1 or 0
end

local function getCampSuitPower(campSuitabilityPower, campId, suit)
    local campPowers = type(campSuitabilityPower) == "table" and campId and suit and campSuitabilityPower[campId]
    return (type(campPowers) == "table" and type(campPowers[suit]) == "number") and campPowers[suit] or 0
end

local function evalPerfScore(fn, stationId, recipeId)
    if type(fn) ~= "function" then return 0 end
    local ok, score = pcall(fn, stationId, recipeId)
    return (ok and type(score) == "number" and score == score) and score or 0
end

local function isExternalOccupied(externalOccupied, stationId)
    return type(externalOccupied) == "table" and stationId ~= nil
        and externalOccupied[stationId] ~= nil and externalOccupied[stationId] ~= false
end

local function submissionHeld(snapshot, campId)
    return snapshot and snapshot.submissionHeldCamps and snapshot.submissionHeldCamps[campId] == true
end

local function isBaseUnloaded(snapshot, campId)
    return snapshot ~= nil and campId ~= nil
        and type(snapshot.baseAvailability) == "table"
        and snapshot.baseAvailability[campId] == "unloaded_or_inaccessible"
end

-- Unified external reserve deduction across baseSupply, maxCraftable, and simulateGoal.
-- Mutates campAvailByCamp (and optional campFutureByCamp / campPendingOut) in-place;
-- never mutates snapshot or externalReserves.
local function deductExternalReserves(campAvailByCamp, totalAvail, item, externalReserves, campFutureByCamp, campPendingOut)
    local hasExt = type(externalReserves) == "table"
    local extGlobal = 0
    if hasExt and type(externalReserves.global) == "table" then
        local v = tonumber(externalReserves.global[item]) or 0
        if v > 0 then extGlobal = v end
    end
    local byCampRes = hasExt and type(externalReserves.byCamp) == "table" and externalReserves.byCamp or nil
    local lockedByCamp, actualSum, futureSum, extraUnfilled = 0, 0, 0, 0
    if type(campAvailByCamp) == "table" then
        for campId, avail in pairs(campAvailByCamp) do
            local cMap = byCampRes and byCampRes[campId]
            local cRes = (type(cMap) == "table" and tonumber(cMap[item]) or 0)
            if cRes < 0 then cRes = 0 end
            local rem = 0
            if type(avail) == "number" and avail > 0 then
                local deducted = math.min(avail, cRes)
                rem = avail - deducted
                campAvailByCamp[campId] = rem
                lockedByCamp = lockedByCamp + deducted
                actualSum = actualSum + rem
            end
            if campFutureByCamp then
                local fut = campFutureByCamp[campId] or 0
                local futRem = math.max(0, fut - cRes)
                campFutureByCamp[campId] = futRem
                futureSum = futureSum + futRem
                if campPendingOut then campPendingOut[campId] = math.max(0, futRem - rem) end
                if cRes > fut then extraUnfilled = extraUnfilled + (cRes - fut) end
            end
        end
        if campFutureByCamp and extGlobal > 0 then
            local maxActual, maxFuture = math.max(0, actualSum - extGlobal), math.max(0, futureSum - extGlobal)
            for campId, rem in pairs(campAvailByCamp) do
                if rem > maxActual then campAvailByCamp[campId], rem = maxActual, maxActual end
                if campPendingOut and rem + (campPendingOut[campId] or 0) > maxFuture then
                    campPendingOut[campId] = math.max(0, maxFuture - rem)
                end
            end
        end
    elseif byCampRes then
        for _, cMap in pairs(byCampRes) do
            if type(cMap) == "table" then
                local v = tonumber(cMap[item]) or 0
                if v > 0 then lockedByCamp = lockedByCamp + v end
            end
        end
    end
    return math.max(0, (totalAvail or 0) - lockedByCamp - extGlobal),
        math.max(0, actualSum - extGlobal), lockedByCamp, extGlobal, actualSum, futureSum, extraUnfilled
end

local function deadlineUrgency(goal, now)
    if type(goal) ~= "table" or type(goal.deadlineAt) ~= "number" or type(now) ~= "number" then return 0 end
    local rem = goal.deadlineAt - now
    return (rem > 0 and rem <= deadlineWindowSec) and ((deadlineWindowSec - rem) / deadlineWindowSec) or 0
end

local function unionStringLists(a, b)
    local out, seen = {}, {}
    local function append(list)
        if type(list) ~= "table" then return end
        for i = 1, #list do
            local id = list[i]
            if id ~= nil and not seen[id] then seen[id] = true; out[#out + 1] = id end
        end
    end
    append(a); append(b)
    return #out > 0 and out or nil
end

local function copyStringList(list) return unionStringLists(list, nil) end

-- Flat zero-allocation undo-log helpers (NIL_SENTINEL avoids Lua array holes).
local function logSet(log, map, key, value)
    local n, prev = #log, map[key]
    log[n + 1], log[n + 2], log[n + 3] = map, key, prev == nil and NIL_SENTINEL or prev
    map[key] = value
end

local function rollbackLog(map, log, mark)
    for i = #log, mark + 1, -3 do
        local prev = log[i]
        if prev == NIL_SENTINEL then prev = nil end
        local target = map or log[i - 2]
        target[log[i - 1]] = prev
        log[i], log[i - 1], log[i - 2] = nil, nil, nil
    end
end

local function block(code, message, item, camp, station, suitability)
    return { code = code, message = message, item = item, camp = camp, station = station, suitability = suitability }
end

local function withGoalMeta(diag, goalItem, goalId, targetCamp)
    return {
        code = diag.code, message = diag.message, item = diag.item, camp = diag.camp,
        station = diag.station, suitability = diag.suitability, phase = diag.phase,
        goal = goalItem, goalId = goalId, targetCamp = targetCamp,
    }
end

local function firstAwaitingItem(snapshot)
    if not snapshot then return nil, nil end
    if type(snapshot.awaitingByCamp) == "table" then
        for _, campId in ipairs(util.sortedKeys(snapshot.awaitingByCamp)) do
            local byItem = snapshot.awaitingByCamp[campId]
            if type(byItem) == "table" and next(byItem) then return util.sortedKeys(byItem)[1], campId end
        end
    end
    if type(snapshot.awaiting) == "table" and next(snapshot.awaiting) then
        return util.sortedKeys(snapshot.awaiting)[1], nil
    end
    return nil, nil
end

local function stationDeliveryStall(snapshot, station, item)
    if not station or not ((station.outputCount or 0) > 0 and (station.queueCount or 0) == 0 and not station.queueUnknown) then
        return nil
    end
    if station.collectBlockedReason then
        return block("delivery_stall", "设备产出无法入箱：" .. tostring(station.collectBlockedReason),
            item or station.outputItem, station.camp, station.id, 12)
    end
    local stEntry = snapshot and util.awaitingEntryForStation(snapshot, station.id)
    local isTracked = (stEntry ~= nil and (type(stEntry) ~= "table" or stEntry.item == nil or stEntry.item == station.outputItem))
        or (snapshot and station.outputItem and util.awaitingStationFor(snapshot, station.outputItem, station.camp) == station.id)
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

local function orderStatus(snapshot, item, campId, knownStationId)
    local stationId = knownStationId or util.awaitingStationFor(snapshot, item, campId)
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
            return stationDeliveryStall(snapshot, station, item)
                or block("delivery", "成品等待搬运", item, station.camp, station.id, 12)
        end
    end
    return block("delivery", "等待核验订单或入库", item, (station and station.camp) or campId, stationId, 12)
end

-- Unified station-choice guard classifier across planItem, recipeRank,
-- collectMissingMaterials, and simulateGoal. Returns: status, diag, accessible.
local function classifyStationChoice(state, choice, item, opts)
    local recipe, station = choice.recipe, choice.station
    if not station then return "skip", nil, false end
    local snapshot = state.snapshot
    local accessible = not state.onlyCamp or station.camp == state.onlyCamp
    if opts and opts.requiredRecipe and recipe.id ~= opts.requiredRecipe then return "skip", nil, accessible end
    if opts and opts.filterOnlyCamp and not accessible then return "inaccessible", nil, false end
    local disabled = state.disabledStations and state.disabledStations[station.id]
    if opts and opts.skipDisabled and disabled then return "disabled", nil, accessible end
    local wantDiag = opts and opts.wantDiag
    if opts and opts.checkAwaiting then
        if util.isStationAwaiting(snapshot, station.id) then
            return "awaiting", wantDiag and orderStatus(snapshot, item, station.camp, station.id) or nil, accessible
        end
        if (type(snapshot.stockHeldByCamp) == "table" or type(snapshot.awaitingByCamp) == "table")
            and journal.holdsStock(snapshot, item, station.camp) then
            return "awaiting", wantDiag and orderStatus(snapshot, item, station.camp) or nil, accessible
        end
    end
    if submissionHeld(snapshot, station.camp) then
        return "awaiting", wantDiag and block("queue", "该据点的原版订单待确认", item, station.camp, station.id) or nil, accessible
    end
    if isBaseUnloaded(snapshot, station.camp) then
        return "unloaded_base", wantDiag and block("unloaded_base", "目标据点未加载或暂不可访问，任务已挂起",
            item, station.camp, station.id, station.workSuitability) or nil, accessible
    end
    if disabled then
        return "disabled", wantDiag and block("access", "设备已被手动禁用",
            item, station.camp, station.id, station.workSuitability) or nil, accessible
    end
    if isExternalOccupied(state.externalOccupied, station.id) then
        return "external_conflict", wantDiag and block("external_conflict", "设备正由玩家或其他 MOD 使用，已避让",
            item, station.camp, station.id, station.workSuitability) or nil, accessible
    end
    if opts and opts.checkIdle and not station.idle then
        if station.energyRequired and station.energyWaiting then
            return "energy", wantDiag and block("energy", "设备缺电，等待供电恢复", item, station.camp, station.id, 4) or nil, accessible
        end
        if opts.checkPath and station.cannotApproach then
            return "path", wantDiag and block("path", "帕鲁无法接近设备", item, station.camp, station.id, station.workSuitability) or nil, accessible
        end
        local diag
        if wantDiag then
            local full = (station.outputCount or 0) > 0
            diag = stationDeliveryStall(snapshot, station, item) or block(full and "delivery" or "queue",
                full and "设备有待搬产物" or "等待设备空闲", item, station.camp, station.id, full and 12 or station.workSuitability)
        end
        return "waiting", diag, accessible
    end
    if station.energyRequired and station.energyWaiting then
        return "energy", wantDiag and block("energy", "空闲设备缺电，等待供电", item, station.camp, station.id, 4) or nil, accessible
    end
    if opts and opts.checkRejected then
        local rejected = state.rejected and state.rejected[station.id .. "/" .. recipe.id]
        if rejected then return "rejected", wantDiag and rejected.diagnostic or nil, accessible end
    end
    return "ok", nil, accessible
end

-- Unified candidate comparator shared by planItem and simulateGoal.
-- Priority: (sim feasibility) > locScore > runnable > non-flaky(>= -20) > suitPower > perfScore > station.id (> recipe.id).
local function isBetterCandidate(cand, best)
    if not best then return true end
    if cand.unproducible ~= best.unproducible then return (cand.unproducible or 0) < (best.unproducible or 0) end
    if cand.missingRawUnits ~= best.missingRawUnits then return (cand.missingRawUnits or 0) < (best.missingRawUnits or 0) end
    if cand.missingInputs ~= best.missingInputs then return (cand.missingInputs or 0) < (best.missingInputs or 0) end
    if cand.locScore ~= best.locScore then return cand.locScore > best.locScore end
    if cand.runnable ~= best.runnable then return (cand.runnable or 0) > (best.runnable or 0) end
    if cand.isFlaky ~= best.isFlaky then return not cand.isFlaky end
    if cand.suitPower ~= best.suitPower then return cand.suitPower > best.suitPower end
    if cand.perfScore ~= best.perfScore then return cand.perfScore > best.perfScore end
    local candStId, bestStId = tostring(cand.station and cand.station.id or ""), tostring(best.station and best.station.id or "")
    if candStId ~= bestStId then return candStId < bestStId end
    if cand.tieBreakRecipe then
        return tostring(cand.recipe and cand.recipe.id or "") < tostring(best.recipe and best.recipe.id or "")
    end
    return false
end

function M.routeKey(source, destination, item) return source .. "/" .. destination .. "/" .. item end

local function campFloor(state, campId, item)
    return state.campReserve and state.campReserve[campId] and state.campReserve[campId][item] or 0
end

local function isCompletedBatch(goal, runtime, goalId)
    if type(goal) ~= "table" or goal.batchCount == nil or goal.hasExternal == true then return false end
    return goal.completed == true or (runtime and runtime.met and goalId and runtime.met[goalId] == true) or false
end

local function reserveGoal(reserves, campId, item, target)
    local floors = reserves.globalReserve
    if campId ~= "*" then
        reserves.campReserve[campId] = reserves.campReserve[campId] or {}
        floors = reserves.campReserve[campId]
    end
    floors[item] = math.max(floors[item] or 0, target)
end

local function collectGoalReserves(snapshot, goals, options)
    local runtime = options and options.runtime
    local reserves, enabled = { campReserve = {}, globalReserve = {} }, {}
    if type(goals) ~= "table" then return reserves, enabled end
    if #goals > 0 then
        for _, goal in ipairs(goals) do
            if type(goal) == "table" and goal.enabled ~= false and goal.itemId
                and type(goal.target) == "number" and goal.target > 0 then
                local campId = util.normalizeCampId(goal.campId)
                local goalId = goal.id or (campId .. ":" .. goal.itemId)
                if not isCompletedBatch(goal, runtime, goalId) then
                    reserveGoal(reserves, campId, goal.itemId, goal.target)
                    enabled[#enabled + 1] = {
                        id = goalId, campId = campId, itemId = goal.itemId, target = goal.target,
                        priority = tonumber(goal.priority) or 0, hysteresisPct = goal.hysteresisPct,
                        baseStock = goal.baseStock, batchCount = goal.batchCount, completed = goal.completed,
                        deadlineAt = goal.deadlineAt, demandIds = copyStringList(goal.demandIds),
                        hasExternal = goal.hasExternal == true,
                    }
                end
            end
        end
    else
        for _, itemId in ipairs(util.sortedKeys(goals)) do
            local target = goals[itemId]
            if type(target) == "number" and target > 0 then
                reserveGoal(reserves, "*", itemId, target)
                enabled[#enabled + 1] = { id = "*:" .. itemId, campId = "*", itemId = itemId, target = target, priority = 0, hasExternal = false }
            end
        end
    end
    return reserves, enabled
end

local function baseSupply(state, item)
    local cached = state.supply[item]
    if cached then return cached end

    local snapshot = state.snapshot
    local floor = (state.globalReserve or state.goals)[item] or 0
    local stocked = (snapshot.stock and snapshot.stock[item]) or 0
    local pending = (snapshot.pending and snapshot.pending[item]) or 0
    local fresh = { camps = {}, pending = {}, undistributed = 0 }
    local awaitingStationId = util.awaitingStationFor(snapshot, item)
    local awaitingStation = awaitingStationId and snapshot.stationIds and snapshot.stationIds[awaitingStationId]
    local awaitingCamp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[item]
        or (awaitingStation and awaitingStation.camp)
    if not state.stationBufIdx then state.stationBufIdx = util.buildStationBufferedIndex(snapshot) end
    local bufByCamp = state.stationBufIdx.byCamp

    local camps = snapshot.camps
    local hasCamps = type(camps) == "table" and #camps > 0
    local campFuture = hasCamps and {} or nil
    local located, unfilled = 0, 0
    if hasCamps then
        for _, camp in ipairs(camps) do
            local actual = (camp.stock and camp.stock[item]) or 0
            local cFloor = campFloor(state, camp.id, item)
            local incoming = (bufByCamp[camp.id] and bufByCamp[camp.id][item]) or 0
            if snapshot.inTransitByCamp then
                local it = snapshot.inTransitByCamp[camp.id] and snapshot.inTransitByCamp[camp.id][item]
                if it and it > 0 then incoming = incoming + it end
            elseif camp.id == awaitingCamp and snapshot.inTransit and (snapshot.inTransit[item] or 0) > 0 then
                incoming = incoming + snapshot.inTransit[item]
            end
            -- Order reconciliation compares the final camp delta with its recorded baseline.
            -- Do not use the baseline or partially delivered stock until the receipt is confirmed.
            local held = journal.holdsStock(snapshot, item, camp.id)
            fresh.camps[camp.id] = not held and math.max(0, actual - cFloor) or 0
            campFuture[camp.id] = math.max(0, actual + incoming - cFloor)
            located = located + incoming
            unfilled = unfilled + math.max(0, cFloor - actual - incoming)
        end
    end

    local _, _, lockedByCamp, extGlobal, actualCamp, futureCamp, extraUnfilled =
        deductExternalReserves(hasCamps and fresh.camps or nil, stocked, item, state.externalReserves, campFuture, fresh.pending)
    unfilled = unfilled + extraUnfilled
    fresh.undistributed = math.max(0, pending - located - unfilled)
    if not hasCamps then
        local spendableStock = math.max(0, stocked - lockedByCamp)
        local anyAwaiting = type(snapshot.stockHeldByCamp) == "table"
            and journal.holdsStock(snapshot, item, nil)
            or (util.isAwaitingAtCamp(snapshot, nil, item) or awaitingStationId ~= nil)
        actualCamp, futureCamp = anyAwaiting and 0 or spendableStock, spendableStock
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
        local used = math.min(surplus, campDeduct[campId] or 0)
        camps[campId] = surplus - used
        totalDeduct = totalDeduct + used
    end
    if totalDeduct <= 0 then return base end
    return {
        camps = camps, pending = base.pending, undistributed = base.undistributed,
        actual = math.max(0, base.actual - totalDeduct), future = math.max(0, base.future - totalDeduct),
    }
end

function M.materialStock(snapshot, goalList, options)
    local reserves = collectGoalReserves(snapshot, goalList, options)
    local state = {
        snapshot = snapshot, campReserve = reserves.campReserve, globalReserve = reserves.globalReserve,
        externalReserves = options and options.externalReserves,
        stationBufIdx = util.buildStationBufferedIndex(snapshot), supply = {},
    }
    return function(campId, item)
        local stock = supply(state, item)
        return math.min(stock.actual, stock.camps[campId] or 0)
    end
end

local function sourceBlockForItem(label, facility, item, suit, disabledStations, unworkable)
    if disabledStations and disabledStations[facility.id] then
        return 3, block("access", label .. "已被手动禁用", item, facility.camp, facility.id, suit)
    end
    if facility.energyRequired and facility.energyWaiting then
        return 1, block("energy", label .. "缺电，等待供电恢复", item, facility.camp, facility.id, 4)
    end
    if facility.cannotApproach then
        return 2, block("path", "帕鲁无法接近" .. label .. "，请检查路径", item, facility.camp, facility.id, suit)
    end
    if unworkable then
        return 4, block("station", label .. "当前不可作业", item, facility.camp, facility.id, suit)
    end
    return 0, nil
end

local function gathererFor(snapshot, item, disabledStations, options)
    local blockedDiag, blockedRank = nil, 99
    for _, g in ipairs(snapshot.gatherers or {}) do
        if g.productItem == item then
            local unworkable
            if g.kind == "farm" then
                unworkable = (g.cropState == 1) or (g.cropState ~= 3 and g.isWorkable == false)
            else
                unworkable = g.isWorkable == false
            end
            local rank, diag = sourceBlockForItem("采集设施", g, item, g.workSuitability, disabledStations, unworkable)
            if rank == 0 then return g, nil end
            if rank < blockedRank then blockedRank, blockedDiag = rank, diag end
        end
    end
    for _, ranch in ipairs(snapshot.ranches or {}) do
        if ranch.producedItems and ranch.producedItems[item] then
            local suit = ranch.workSuitability or 13
            local rank, diag = sourceBlockForItem("牧场", ranch, item, suit, disabledStations, ranch.isWorkable == false)
            if rank == 0 then return { id = ranch.id, camp = ranch.camp, workSuitability = suit, kind = "ranch" }, nil end
            if rank < blockedRank then blockedRank, blockedDiag = rank, diag end
        end
    end
    if options and options.ranchSupplyItems and options.ranchSupplyItems[item] then
        local val = options.ranchSupplyItems[item]
        local campId = type(val) == "string" and val or (type(val) == "table" and val.camp or nil)
        return { camp = campId, workSuitability = 13, kind = "ranch" }, nil
    end
    if options and options.expeditionSupplyItems and options.expeditionSupplyItems[item] then
        local val = options.expeditionSupplyItems[item]
        return { camp = type(val) == "table" and val.camp or nil, kind = "expedition" }, nil
    end
    return nil, blockedDiag
end

local function unavailable(snapshot, item, camp, ingredient, disabledStations, options)
    local gatherer, gathererBlock = gathererFor(snapshot, item, disabledStations, options)
    if gatherer then
        local diag = block("material", sourceWaitMessages[gatherer.kind] or "等待采集补充材料",
            item, gatherer.camp or camp, gatherer.id, gatherer.workSuitability)
        diag.phase = "materials"
        return diag
    end
    if gathererBlock then
        gathererBlock.camp = gathererBlock.camp or camp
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

local function captureDelta(log, mark)
    local delta = {}
    for i = mark + 1, #log, 3 do
        local m, k = log[i], log[i + 1]
        local v, n = m[k], #delta
        delta[n + 1], delta[n + 2], delta[n + 3] = m, k, v == nil and NIL_SENTINEL or v
    end
    return delta
end

local function replayDelta(log, delta)
    for i = 1, #delta, 3 do
        local v = delta[i + 2]
        if v == NIL_SENTINEL then v = nil end
        logSet(log, delta[i], delta[i + 1], v)
    end
end

-- Only order prerequisites for the most attainable recipe. A raw source may still
-- become available through a later delivery, so distinguish it from a known hard block.
-- Uses undo-log instead of deep-copying balance & route on every branch.
local function recipeRank(state, choice, batches, depth, visiting, available, budget, balance, route, log)
    log = log or {}
    if depth > maxDepth then
        return 4, block("recipe", "配方依赖超过规划上限", choice.recipe.output, choice.station.camp), balance, route
    end
    if budget.left <= 0 then return 3, nil, balance, route end
    budget.left = budget.left - 1
    local rank, reason = 0, nil
    for _, material in ipairs(choice.materialOrder) do
        local stock = balance[material] or available(material)
        local short = batches * choice.recipe.materials[material] - stock
        logSet(log, balance, material, math.max(0, -short))
        if short > 0 then
            local materialRank, diag
            local choices = state.byOutput[material]
            if visiting[material] then
                materialRank, diag = 4, block("recipe", "配方存在循环", material, choice.station.camp)
            elseif state.snapshot.unknownPending and state.snapshot.unknownPending[material] then
                materialRank = 3
            elseif choices then
                materialRank = 4
                local seen, bestDelta, hasBest, bestAccessible = {}, nil, false, false
                local branchMark = #log
                visiting[material] = true
                for _, alternative in ipairs(choices) do
                    local status, _, accessible = classifyStationChoice(state, alternative, material, classifyRankOpts)
                    if status ~= "disabled" and status ~= "skip" then
                        local waiting, recipeId = status ~= "ok", alternative.recipe.id
                        local key = recipeId .. (accessible and "/local" or "/remote") .. (waiting and "/waiting" or "")
                        if not seen[key] then
                            seen[key] = true
                            local altBatches = math.ceil(short / alternative.recipe.count)
                            local nextRank, nextReason = recipeRank(state, alternative, altBatches,
                                depth + 1, visiting, available, budget, balance, route, log)
                            if (waiting or not accessible) and nextRank < 2 then nextRank = 2 end
                            if not hasBest or nextRank < materialRank
                                or (nextRank == materialRank and accessible and not bestAccessible) then
                                materialRank, diag, hasBest, bestAccessible = nextRank, nextReason, true, accessible
                                logSet(log, balance, material, altBatches * alternative.recipe.count - short)
                                logSet(log, route, material, recipeId)
                                if materialRank == 0 and bestAccessible then bestDelta = nil; break end
                                bestDelta = captureDelta(log, branchMark)
                            end
                            rollbackLog(nil, log, branchMark)
                        end
                    end
                end
                visiting[material] = nil
                if bestDelta then replayDelta(log, bestDelta) end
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

local function rankChoiceWithPartial(state, choice, batches, depth, visiting, available, rankBudget, allowPartial)
    local rank, diag, _, route = recipeRank(state, choice, batches, depth, visiting, available, rankBudget, {}, {}, {})
    local partial = false
    if allowPartial and rank == 4 and batches > 1 and rankBudget.left > 0 then
        local firstRank, _, _, firstRoute = recipeRank(state, choice, 1, depth, visiting, available, rankBudget, {}, {}, {})
        if firstRank < 4 then rank, partial, route = firstRank, true, firstRoute end
    end
    return rank, diag, route, partial
end

local function findTransferSource(state, item, destCamp, stock, availCap)
    local bestSource, bestAmount, blocked = nil, nil, nil
    local transferable, incoming, unloadedSurplus = 0, 0, 0
    for _, src in ipairs(state.snapshot.camps or {}) do
        if src.id ~= destCamp then
            local campAvail = stock.camps[src.id] or 0
            local avail = availCap and math.min(campAvail, availCap) or campAvail
            if submissionHeld(state.snapshot, src.id) then
                if avail > 0 then blocked = blocked or block("queue", "源据点原版订单待确认", item, src.id) end
            elseif isBaseUnloaded(state.snapshot, src.id) then
                unloadedSurplus = unloadedSurplus + campAvail + (stock.pending[src.id] or 0)
                if avail > 0 then
                    blocked = blocked or block("unloaded_base", "源据点未加载或暂不可访问，任务已挂起", item, src.id)
                end
            else
                local rejectedRoute = state.rejected[M.routeKey(src.id, destCamp, item)]
                if not rejectedRoute then incoming = incoming + (stock.pending[src.id] or 0) end
                if avail > 0 then
                    if not rejectedRoute then
                        transferable = transferable + avail
                        if not bestAmount or avail > bestAmount then bestSource, bestAmount = src.id, avail end
                    else
                        blocked = blocked or rejectedRoute.diagnostic
                    end
                end
            end
        end
    end
    return bestSource, bestAmount, blocked, transferable, incoming, unloadedSurplus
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
                local amount = math.min(math.min(stock.actual, stock.camps[campId] or 0), batches * units)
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
    local hasScopedAwaiting = type(state.snapshot.awaitingByCamp) == "table"
        or type(state.snapshot.stockHeldByCamp) == "table"
        or type(state.snapshot.awaitingStations) == "table"
    if state.snapshot.unknownPending and state.snapshot.unknownPending[item] then return nil, block("queue", "原版队列数量未知", item) end
    if not hasScopedAwaiting and state.snapshot.awaiting and state.snapshot.awaiting[item] then return nil, orderStatus(state.snapshot, item) end
    if needed <= 0 then return nil, block("queue", "等待在产物品", item) end
    if visiting[item] then return nil, block("recipe", "配方存在循环", item) end
    if depth > maxDepth or state.budget <= 0 then return nil, block("recipe", "配方依赖超过规划上限", item) end
    local choices = state.byOutput[item]
    if not choices then return nil, unavailable(state.snapshot, item, preferredCamp, depth > 1, state.disabledStations, state.sourceOptions) end

    local best, runnableCands, groups, reason, readyWaitingReason, waitingChoices = nil, {}, {}, nil, nil, {}
    local classifyOpts = {
        requiredRecipe = requiredRecipe, checkAwaiting = true, checkIdle = true,
        checkPath = true, checkRejected = true, wantDiag = true,
    }
    for _, choice in ipairs(choices) do
        local recipe, station = choice.recipe, choice.station
        local status, diag, accessible = classifyStationChoice(state, choice, item, classifyOpts)
        if status == "skip" then
            -- The parent allocated shared inventory to a particular prerequisite recipe.
        elseif status ~= "ok" then
            reason = reason or diag
            if status == "waiting" then
                waitingChoices[#waitingChoices + 1] = { choice = choice, diag = diag, accessible = accessible }
            end
        else
            local camp = state.snapshot.campById[station.camp]
            local adaptiveCap = not state.unlimitedBatch and state.adaptiveBatches and state.adaptiveBatches[item]
            local batchCap = (type(adaptiveCap) == "number" and adaptiveCap >= 1)
                and util.clampInt(adaptiveCap, 1, unlimitedBatchCap, state.maxBatch) or state.maxBatch
            local batches = M.clampBatches(needed, recipe.count, batchCap, depth == 1 and goalMeta or nil)
            if batches <= 0 then
                reason = block("covered", "当前库存已高于补货阈值，防超产不追加整批", item, station.camp, station.id)
            else
                local capacity, dependencies = batchCap, {}
                local missingInputs, fullMissingQty, oneBatchMissingQty = 0, 0, 0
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
                    local locScore = (station.camp == preferredCamp and 2 or 0) + stationRoleMatch(state, station)
                    local perfScore = evalPerfScore(state.stationPerfScoreFn, station.id, recipe.id)
                    local cand = {
                        kind = "produce", item = item, recipe = recipe, station = station,
                        batches = runnable, runnable = runnable, score = locScore * (batchCap + 1) + runnable,
                        batchCapacity = capacity, locScore = locScore,
                        suitPower = getCampSuitPower(state.campSuitabilityPower, station.camp, station.workSuitability),
                        perfScore = perfScore, isFlaky = perfScore < -20,
                    }
                    runnableCands[#runnableCands + 1] = cand
                    if isBetterCandidate(cand, best) then best = cand end
                elseif runnable > 0 then
                    local waitDiag = block("access", "等待进入目标据点", item, station.camp, station.id, station.workSuitability)
                    reason, readyWaitingReason = reason or waitDiag, readyWaitingReason or waitDiag
                elseif #dependencies > 0 then
                    groups[#groups + 1] = {
                        choice = choice, batches = batches, dependencies = dependencies,
                        accessible = accessible, missingInputs = missingInputs,
                        fullMissingQty = fullMissingQty, oneBatchMissingQty = oneBatchMissingQty,
                    }
                end
            end
        end
    end
    if best then
        best.runnable = nil
        local parallelStations, parallelList, seenSt = 1, { best }, { [best.station.id] = true }
        if not best.isFlaky and #runnableCands > 1 then
            local requireSameCamp = preferredCamp ~= nil and best.station.camp == preferredCamp
            for i = 1, #runnableCands do
                local cand = runnableCands[i]
                local stId = cand.station and cand.station.id
                if stId and not seenSt[stId]
                    and not cand.isFlaky
                    and cand.locScore == best.locScore
                    and cand.recipe.id == best.recipe.id
                    and (cand.batchCapacity or 0) >= 1
                    and (not requireSameCamp or cand.station.camp == best.station.camp) then
                    seenSt[stId] = true
                    parallelStations = parallelStations + 1
                    parallelList[#parallelList + 1] = cand
                end
            end
            if #parallelList > 1 then
                local siblings = {}
                for i = 2, #parallelList do siblings[i - 1] = parallelList[i] end
                table.sort(siblings, isBetterCandidate)
                parallelList = { best }
                for i = 1, #siblings do parallelList[i + 1] = siblings[i] end
            end
        end
        best.parallelStations = parallelStations
        if parallelStations > 1 then
            local list = {}
            for i = 1, #parallelList do
                local c = parallelList[i]
                list[i] = {
                    station = c.station,
                    recipe = c.recipe,
                    batchCapacity = c.batchCapacity,
                }
            end
            best.parallelStationList = list
        end
        return best
    end
    if #groups == 0 then
        if depth == 1 and #waitingChoices > 0 and reason == waitingChoices[1].diag and waitingChoices[1].accessible then
            local wc = waitingChoices[1]
            state.lastPlanReserve = collectChoiceReserve(state, wc.choice, M.clampBatches(needed, wc.choice.recipe.count, state.maxBatch, goalMeta))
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
        local rank, diag, route, partial = rankChoiceWithPartial(state, group.choice, group.batches, depth, visiting, available, rankBudget, true)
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
            local ancestorMats
            if (depth == 1 or parentMaterials ~= nil) and #group.dependencies == 1 and (partial or group.missingInputs == 1) then
                ancestorMats = {}
                if parentMaterials then for mat in pairs(parentMaterials) do ancestorMats[mat] = true end end
                for mat in pairs(group.choice.recipe.materials or {}) do ancestorMats[mat] = true end
            end
            for _, dep in ipairs(group.dependencies) do
                if partial then dep.batchNeeds = dep.units end
                dep.recipe, dep.route, dep.group, dep.partial = depRoute[dep.item], depRoute, group, partial
                if ancestorMats then dep.ancestorMaterials = ancestorMats end
                dependencies[#dependencies + 1] = dep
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
                if recipeRank(state, wc.choice, 1, depth, visiting, available, rankBudget, {}, {}, {}) < 3 then
                    if wc.accessible then
                        if depth == 1 then
                            state.lastPlanReserve = collectChoiceReserve(state, wc.choice, M.clampBatches(needed, wc.choice.recipe.count, state.maxBatch, goalMeta))
                        end
                        visiting[item] = nil
                        return nil, wc.diag
                    end
                    fallbackWaiting = fallbackWaiting or wc.diag
                end
            end
        end
        if fallbackWaiting then visiting[item] = nil; return nil, fallbackWaiting end
    end
    if #dependencies == 0 then
        visiting[item] = nil
        return nil, hardBlock or reason or block("recipe", "配方依赖无法完成", item, preferredCamp)
    end

    local function reserveDep(dep, extraExclude)
        return collectChoiceReserve(state, dep.group.choice, dep.partial and 1 or dep.group.batches, dep.item, extraExclude)
    end

    local checked, distinct, firstBlock, firstBlockReserve = {}, {}, nil, nil
    for _, dep in ipairs(dependencies) do
        local key = dep.camp .. "/" .. dep.item .. "/" .. tostring(dep.batchNeeds) .. "/" .. (dep.recipe or "")
        if not checked[key] and state.budget > 0 then
            checked[key] = true
            state.budget = state.budget - 1
            distinct[#distinct + 1] = dep
            local availCap = math.min(dep.stock.actual - dep.localStock, dep.batchNeeds - dep.localStock)
            local bestSource, bestAmount, routeBlock, _, _, unloadedSurplus =
                findTransferSource(state, dep.item, dep.camp, dep.stock, availCap)
            firstBlock = firstBlock or routeBlock
            dep.unloadedSurplus = unloadedSurplus
            if bestSource then
                if journal.holdsStock(state.snapshot, dep.item, dep.camp) then
                    local diag = orderStatus(state.snapshot, dep.item, dep.camp)
                    if diag.code == "queue" or diag.code == "delivery" then
                        diag.phase = "prerequisite"
                        if depth == 1 and not firstBlock then firstBlockReserve = reserveDep(dep) end
                    end
                    firstBlock = firstBlock or diag
                elseif state.onlyCamp and dep.camp ~= state.onlyCamp then
                    firstBlock = firstBlock or block("access", "进入目标据点后可调拨原料", dep.item, dep.camp)
                else
                    if depth == 1 then state.lastPlanReserve = reserveDep(dep) end
                    visiting[item] = nil
                    return { kind = "transfer", item = dep.item, source = bestSource, destination = dep.camp, amount = bestAmount }
                end
            end
        end
    end
    for _, dep in ipairs(distinct) do
        local effectiveFuture = math.max(0, dep.stock.future - (dep.unloadedSurplus or 0))
        local missing = dep.batchNeeds - effectiveFuture
        if missing > 0 or effectiveFuture > dep.stock.actual then
            local action, blocked = planItem(state, dep.item, missing, dep.camp, depth + 1, visiting, dep.route, dep.ancestorMaterials)
            if action then
                if dep.ancestorMaterials and action.kind == "produce" and action.item == dep.item
                    and action.station.camp == dep.camp and ((state.snapshot.pending or {})[dep.item] or 0) == 0 then
                    -- Extra prerequisite batches must leave every ancestor recipe's other inputs available.
                    local usesParentMaterial = false
                    for material in pairs(action.recipe.materials or {}) do
                        if dep.ancestorMaterials[material] then usesParentMaterial = true; break end
                    end
                    if not usesParentMaterial then action.sharedDemand = dep.batchNeeds end
                end
                if depth == 1 then state.lastPlanReserve = reserveDep(dep, action.item) end
                visiting[item] = nil
                return action
            end
            if blocked.code == "queue" or blocked.code == "delivery" then
                local diag = block(blocked.code, blocked.message, blocked.item, blocked.camp, blocked.station, blocked.suitability)
                diag.phase = "prerequisite"
                blocked = diag
                if depth == 1 and not firstBlock then firstBlockReserve = reserveDep(dep, blocked.item) end
            end
            firstBlock = firstBlock or blocked
        end
    end
    if depth == 1 and firstBlockReserve then state.lastPlanReserve = firstBlockReserve end
    visiting[item] = nil
    return nil, firstBlock or reason or block("material", "依赖材料尚未就绪", item)
end

local function index(snapshot)
    local byOutput, materials = {}, {}
    for _, station in ipairs(snapshot.stations or {}) do
        for _, id in ipairs(util.sortedKeys(station.recipes or {})) do
            local recipe = snapshot.recipes and snapshot.recipes[id]
            if recipe then
                materials[id] = materials[id] or util.sortedKeys(recipe.materials or {})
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
            if not seen[choice.recipe.id] then count, seen[choice.recipe.id] = count + 1, true end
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

-- Only the snapshot owner opts in. Choices reference this scan's stations, not cached decisions.
function M.prepareRecipeIndex(snapshot)
    snapshot.recipesByOutput = snapshot.recipesByOutput or index(snapshot)
end

local function newPlannerState(snapshot, reserves, byOutput, rejected, onlyCamp, options)
    return {
        snapshot = snapshot, campReserve = reserves.campReserve, globalReserve = reserves.globalReserve,
        byOutput = byOutput, rejected = rejected or {}, onlyCamp = onlyCamp, budget = 300,
        maxBatch = resolveMaxBatch(options), unlimitedBatch = options.unlimitedBatch == true or options.maxBatch == 0,
        campRoles = options.campRoles, campSuitabilityPower = options.campSuitabilityPower,
        crossScopeBatch = options.crossScopeBatch == true, disabledStations = options.disabledStations,
        externalOccupied = options.externalOccupied, externalReserves = options.externalReserves,
        stationPerfScoreFn = options.stationPerfScoreFn, adaptiveBatches = options.adaptiveBatches,
        sourceOptions = options, stationBufIdx = util.buildStationBufferedIndex(snapshot), supply = {},
    }
end

local function applyParallelSplit(action, options)
    if not action or action.kind ~= "produce" then return action end
    local mode = options and options.parallelSplit
    if mode ~= true and mode ~= "same_camp" then return action end
    local totalBatches = action.batches or 0
    if totalBatches <= 1 then return action end
    local plist = action.parallelStationList
    local eligible = {}
    if type(plist) == "table" and #plist > 1 then
        eligible[1] = plist[1]
        for i = 2, #plist do
            local sib = plist[i]
            if mode ~= "same_camp" or (action.station and sib.station and sib.station.camp == action.station.camp) then
                eligible[#eligible + 1] = sib
            end
        end
    end
    local parallel = #eligible > 0 and #eligible or (mode == true and (action.parallelStations or 1) or 1)
    if parallel <= 1 then return action end
    local cap = action.batchCapacity or totalBatches
    local splitBatches = math.min(cap, math.max(1, math.ceil(totalBatches / parallel)))
    if splitBatches >= totalBatches then return action end
    action.batches = splitBatches
    local rem = totalBatches - splitBatches
    if #eligible > 1 then
        local campRemainingCap = {}
        if action.station and action.station.camp then
            campRemainingCap[action.station.camp] = math.max(0, cap - splitBatches)
        end
        local siblings = {}
        local slotsLeft = #eligible - 1
        for i = 2, #eligible do
            if rem <= 0 then break end
            local sib = eligible[i]
            local sibCamp = sib.station and sib.station.camp
            local availCap = sib.batchCapacity or rem
            if sibCamp and campRemainingCap[sibCamp] ~= nil then
                availCap = math.min(availCap, campRemainingCap[sibCamp])
            end
            if availCap >= 1 then
                local share = math.min(availCap, math.max(1, math.ceil(rem / slotsLeft)))
                siblings[#siblings + 1] = {
                    station = sib.station,
                    recipe = sib.recipe,
                    batches = share,
                    batchCapacity = availCap,
                }
                rem = rem - share
                if sibCamp then
                    local prevCap = campRemainingCap[sibCamp]
                    if prevCap ~= nil then
                        campRemainingCap[sibCamp] = math.max(0, prevCap - share)
                    else
                        campRemainingCap[sibCamp] = math.max(0, (sib.batchCapacity or share) - share)
                    end
                end
            end
            slotsLeft = slotsLeft - 1
        end
        if rem > 0 and action.batches < cap then
            local extra = math.min(rem, cap - action.batches)
            action.batches = action.batches + extra
            rem = rem - extra
        end
        if #siblings > 0 then
            action.splitSiblings = siblings
        end
    end
    if action.sharedDemand and action.batches < totalBatches then
        action.sharedSplitRemaining = totalBatches - action.batches
    end
    return action
end

function M.next(snapshot, goals, rejected, onlyCamp, options)
    if snapshot.incomplete then return nil, block("access", "库存未同步") end
    options = options or {}
    M.prepareRecipeIndex(snapshot)
    local hysteresisPct = type(options.hysteresisPct) == "number" and options.hysteresisPct > 0 and options.hysteresisPct or 0
    local reserves = collectGoalReserves(snapshot, goals, options)
    local state = newPlannerState(snapshot, reserves, snapshot.recipesByOutput, rejected, onlyCamp, options)
    state.goals = goals

    local priorityBonus, shortage = options.priorityBonus or {}, {}
    for item, target in pairs(goals) do
        local stock, pending = snapshot.stock[item] or 0, snapshot.pending[item] or 0
        local needed = target - stock - pending
        local triggerGap = hysteresisPct > 0 and math.ceil(target * hysteresisPct / 100) or 1
        if needed > 0 and (pending > 0 or util.isAwaitingAtCamp(snapshot, nil, item) or needed >= triggerGap) then
            shortage[#shortage + 1] = { id = item, needed = needed, fraction = (needed / target) + (priorityBonus[item] or 0) }
        end
    end
    table.sort(shortage, function(a, b) return a.fraction > b.fraction or (a.fraction == b.fraction and a.id < b.id) end)
    local reason
    for _, goal in ipairs(shortage) do
        local action, blocked = planItem(state, goal.id, goal.needed, nil, 1, {})
        if action then action.goal = goal.id; return applyParallelSplit(action, options) end
        reason = reason or withGoalMeta(blocked, goal.id)
    end
    if reason then return nil, reason end
    local awaitingItem, awaitingCampId = firstAwaitingItem(snapshot)
    if awaitingItem then return nil, orderStatus(snapshot, awaitingItem, awaitingCampId) end
    for item, target in pairs(goals) do
        if (snapshot.stock[item] or 0) < target then
            return nil, findOutputStallForItem(snapshot, "*", item) or block("queue", "剩余缺口已有排队或待搬产物", item)
        end
    end
    return nil, block("covered", "目标已达标")
end

function M.nextForGoals(snapshot, goalList, rejected, onlyCamp, options)
    if snapshot.incomplete then return nil, block("access", "库存未同步") end
    options = options or {}
    M.prepareRecipeIndex(snapshot)
    local defaultHyst = type(options.hysteresisPct) == "number" and options.hysteresisPct > 0 and options.hysteresisPct or 0
    local runtime = options.runtime
    local readySkips = runtime and runtime.readySkips
    local priorityBonus = options.priorityBonus or {}
    local goalDiags = type(options.goalDiagnostics) == "table" and options.goalDiagnostics or nil
    local now = (type(options.now) == "number" and options.now) or (type(snapshot.at) == "number" and snapshot.at) or nil

    local reserves, enabledGoals = collectGoalReserves(snapshot, goalList, options)
    if goalDiags then
        local enabledSet = {}
        for _, g in ipairs(enabledGoals) do enabledSet[g.id] = true end
        for k in pairs(goalDiags) do if not enabledSet[k] then goalDiags[k] = nil end end
    end
    if #enabledGoals == 0 then return nil, block("covered", "暂无启用的目标") end

    local state = newPlannerState(snapshot, reserves, snapshot.recipesByOutput, rejected, onlyCamp, options)
    state.softReserve = {}

    local shortage, unloadedReason = {}, nil
    for _, goal in ipairs(enabledGoals) do
        local isMet = (goal.hasExternal ~= true) and runtime and runtime.met and runtime.met[goal.id] == true
        if not isMet then
            if goal.campId ~= "*" and (isBaseUnloaded(snapshot, goal.campId) or submissionHeld(snapshot, goal.campId)) then
                local held = submissionHeld(snapshot, goal.campId)
                local uDiag = withGoalMeta(block(held and "queue" or "unloaded_base",
                    held and "该据点的原版订单待确认" or "目标据点未加载或暂不可访问，任务已挂起", goal.itemId, goal.campId),
                    goal.itemId, goal.id, goal.campId)
                if goalDiags then goalDiags[goal.id] = uDiag end
                unloadedReason = unloadedReason or uDiag
            else
                local current = util.campStock(snapshot, goal.campId, goal.itemId)
                local pending = util.campPending(snapshot, goal.campId, goal.itemId)
                local needed = goal.target - current - pending
                local hyst = goal.hysteresisPct ~= nil and goal.hysteresisPct or defaultHyst
                local resumeThreshold = hyst > 0 and (goal.target - math.max(1, math.ceil(goal.target * hyst / 100))) or (goal.target - 1)
                local active = needed > 0
                if active and not (runtime and runtime.met) then
                    local triggerGap = hyst > 0 and math.ceil(goal.target * hyst / 100) or 1
                    active = pending > 0 or util.isAwaitingAtCamp(snapshot, goal.campId ~= "*" and goal.campId or nil, goal.itemId) or needed >= triggerGap
                end
                if active then
                    local skipped = (readySkips and readySkips[goal.id]) or 0
                    shortage[#shortage + 1] = {
                        id = goal.id, campId = goal.campId, item = goal.itemId, needed = needed, current = current,
                        pending = pending, sustained = goal.batchCount == nil, hasExternal = goal.hasExternal == true,
                        resumeThreshold = resumeThreshold, priority = goal.priority, deadlineBoost = deadlineUrgency(goal, now),
                        fraction = (needed / goal.target) + (priorityBonus[goal.itemId] or 0),
                        overdue = skipped >= readySkipLimit and skipped or 0, demandIds = goal.demandIds,
                    }
                elseif goalDiags then
                    local stall = current < goal.target and findOutputStallForItem(snapshot, goal.campId, goal.itemId) or nil
                    if stall then
                        goalDiags[goal.id] = withGoalMeta(stall, goal.itemId, goal.id, goal.campId)
                    elseif current < goal.target and needed <= 0 then
                        local q = block("queue", "在产/待搬库存已覆盖目标，防超产等待入库", goal.itemId)
                        q.phase = "queue"
                        goalDiags[goal.id] = withGoalMeta(q, goal.itemId, goal.id, goal.campId)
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
        local aBoost, bBoost = a.deadlineBoost or 0, b.deadlineBoost or 0
        if aBoost ~= bBoost then return aBoost > bBoost end
        return a.fraction > b.fraction or (a.fraction == b.fraction and a.id < b.id)
    end)

    local function commitSoftReserve(entries, tier)
        if not entries then return end
        for i = 1, #entries do
            local r = entries[i]
            if r.camp and r.item and r.amount and r.amount > 0 then
                local list = state.softReserve[r.item] or {}
                state.softReserve[r.item] = list
                list[#list + 1] = { camp = r.camp, amount = r.amount, tier = tier }
            end
        end
    end

    local chosenAction, sharedGoals, sharedItems, sharedGlobalItems, reason
    for _, entry in ipairs(shortage) do
        local tier = (entry.overdue and entry.overdue > 0) and (1000 + entry.overdue) or (entry.priority or 0)
        state.currentTier, state.lastPlanReserve = tier, nil
        local transferBlocked, transferableSurplus, incomingSurplus, entryAction = nil, 0, 0, nil
        local destination = entry.campId ~= "*" and snapshot.campById and snapshot.campById[entry.campId]
        -- 1. For camp-specific goals, prefer transferring surplus from another camp first
        if destination and journal.holdsStock(snapshot, entry.item, entry.campId) then
            transferBlocked = orderStatus(snapshot, entry.item, entry.campId)
        elseif destination and isBaseUnloaded(snapshot, entry.campId) then
            transferBlocked = block("unloaded_base", "目标据点未加载或暂不可访问，任务已挂起", entry.item, entry.campId)
        elseif destination then
            local bestSource, bestAmount, routeBlock
            bestSource, bestAmount, routeBlock, transferableSurplus, incomingSurplus =
                findTransferSource(state, entry.item, entry.campId, supply(state, entry.item))
            transferBlocked = routeBlock
            if bestSource then
                if onlyCamp and entry.campId ~= onlyCamp then
                    transferBlocked = transferBlocked or block("access", "进入目标据点后可调拨成品", entry.item, entry.campId)
                else
                    entryAction = {
                        kind = "transfer", item = entry.item, source = bestSource, destination = entry.campId,
                        amount = math.min(bestAmount, entry.needed), goal = entry.item, goalId = entry.id,
                        targetCamp = entry.campId, demandIds = copyStringList(entry.demandIds),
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
                if chosenAction and state.budget < 64 then state.budget = 64 end
                local goalMeta = {
                    sustained = entry.sustained, current = entry.current,
                    pending = entry.pending + transferableSurplus + incomingSurplus,
                    resumeThreshold = entry.resumeThreshold,
                }
                entryAction, blocked = planItem(state, entry.item, remainingNeeded, entry.campId ~= "*" and entry.campId or nil, 1, {}, nil, nil, goalMeta)
            elseif incomingSurplus > 0 then
                blocked = block("queue", "等待异地在产物品入库后调拨", entry.item, entry.campId)
            end
            if entryAction then
                entryAction.goal, entryAction.goalId, entryAction.targetCamp = entry.item, entry.id, entry.campId
                entryAction.demandIds = copyStringList(entry.demandIds)
            end
        end

        if entryAction then
            if entryAction.item ~= entry.item and state.lastPlanReserve then commitSoftReserve(state.lastPlanReserve, tier) end
            if not chosenAction then
                chosenAction = entryAction
                if chosenAction.sharedDemand then
                    sharedGoals, sharedItems = { [entry.id] = true }, { [entry.item] = true }
                    sharedGlobalItems = entry.campId == "*" and { [entry.item] = true } or {}
                    chosenAction.sharedGoalIds = sharedGoals
                end
            elseif sharedGoals and entryAction.sharedDemand and not sharedGoals[entry.id]
                and not (sharedItems[entry.item] and (entry.campId == "*" or sharedGlobalItems[entry.item]))
                and (entryAction.targetCamp == chosenAction.targetCamp or entryAction.targetCamp == "*"
                    or chosenAction.targetCamp == "*" or state.crossScopeBatch == true)
                and entryAction.item == chosenAction.item
                and entryAction.station == chosenAction.station and entryAction.recipe == chosenAction.recipe
                and chosenAction.batches < chosenAction.batchCapacity then
                sharedGoals[entry.id], sharedItems[entry.item] = true, true
                if entry.campId == "*" then sharedGlobalItems[entry.item] = true end
                chosenAction.demandIds = unionStringLists(chosenAction.demandIds, entryAction.demandIds)
                -- Both goals draw from the same supply. Deduct it only once before rounding.
                chosenAction.sharedDemand = chosenAction.sharedDemand + entryAction.sharedDemand
                local missing = chosenAction.sharedDemand - supply(state, chosenAction.item).future
                chosenAction.batches = math.min(chosenAction.batchCapacity, math.ceil(missing / chosenAction.recipe.count))
            end
            if goalDiags then
                local isPrereq = entryAction.item ~= entry.item
                local phase = isPrereq and "prerequisite" or "ready"
                local msg = isPrereq
                    and (entryAction.kind == "transfer" and "正在补充前置材料" or "正在安排前置生产")
                    or (entryAction.kind == "transfer" and "库存充足，待跨据点调拨" or "材料充足，待提交生产")
                goalDiags[entry.id] = {
                    code = phase, phase = phase, message = msg, item = entryAction.item,
                    camp = entryAction.destination or (entryAction.station and entryAction.station.camp),
                    station = entryAction.station and entryAction.station.id,
                    goal = entry.item, goalId = entry.id, targetCamp = entry.campId,
                }
            elseif not sharedGoals or chosenAction.batches >= chosenAction.batchCapacity then
                return applyParallelSplit(chosenAction, options)
            end
        else
            local diag = blocked or transferBlocked
            if diag then
                if state.lastPlanReserve and (diag.phase == "prerequisite" or diag.code == "queue" or diag.code == "delivery") then
                    commitSoftReserve(state.lastPlanReserve, tier)
                end
                local entryDiag = withGoalMeta(diag, entry.item, entry.id, entry.campId)
                if diag.code == "covered" and entry.sustained and entry.current > entry.resumeThreshold
                    and entry.hasExternal ~= true and runtime and runtime.met then
                    runtime.met[entry.id] = true
                end
                if goalDiags then goalDiags[entry.id] = entryDiag end
                if not reason and diag.code ~= "covered" then reason = entryDiag end
            elseif goalDiags then
                goalDiags[entry.id] = nil
            end
        end
    end

    if chosenAction then return applyParallelSplit(chosenAction, options) end
    if reason then return nil, reason end
    if unloadedReason then return nil, unloadedReason end
    local awaitingItem, awaitingCampId = firstAwaitingItem(snapshot)
    if awaitingItem then return nil, orderStatus(snapshot, awaitingItem, awaitingCampId) end
    for _, goal in ipairs(enabledGoals) do
        local isMet = (goal.hasExternal ~= true) and runtime and runtime.met and runtime.met[goal.id] == true
        if not isMet then
            local current = util.campStock(snapshot, goal.campId, goal.itemId)
            if current < goal.target then
                local stall = findOutputStallForItem(snapshot, goal.campId, goal.itemId)
                if stall then return nil, withGoalMeta(stall, goal.itemId, goal.id, goal.campId) end
                local camp = goal.campId ~= "*" and goal.campId or nil
                if current + util.campPending(snapshot, goal.campId, goal.itemId) >= goal.target then
                    local diag = block("queue", "在产/待搬库存已覆盖目标，防超产等待入库", goal.itemId, camp)
                    diag.phase = "queue"
                    return nil, diag
                end
                return nil, block("queue", "剩余缺口已有排队或待搬产物", goal.itemId, camp)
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
    local incoming = (snapshot and snapshot.pending and snapshot.pending[item]) or 0
    return {
        actual = actual, reserved = reserved, available = math.max(0, actual - reserved),
        incoming = incoming, shortfall = target and math.max(0, target - actual - incoming) or 0, target = target,
    }
end

-- Returns a short recipe dependency preview for an item (e.g., "MetalIngot×2").
function M.dependencyChain(snapshot, item, itemLabelFn)
    if not snapshot or not item then return "" end
    M.prepareRecipeIndex(snapshot)
    local choices = snapshot.recipesByOutput[item]
    if not choices or not choices[1] then return "" end
    local recipe, parts = choices[1].recipe, {}
    for _, mat in ipairs(choices[1].materialOrder) do
        parts[#parts + 1] = ("%s×%d"):format(itemLabelFn and itemLabelFn(mat) or mat, recipe.materials[mat])
    end
    return table.concat(parts, " + ")
end

-- Forecast raw deficits across enabled goals, allocating real and pending stock once.
function M.collectMissingMaterials(snapshot, goalList, options)
    local missing = {}
    if not snapshot or snapshot.incomplete or type(goalList) ~= "table" then return missing end
    options = options or {}
    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local maxRecDepth = util.clampInt(options.maxDepth, 1, maxDepth, maxDepth)
    local runtime = options.runtime
    local reserves, enabled = collectGoalReserves(snapshot, goalList, options)
    local state = newPlannerState(snapshot, reserves, byOutput, options.rejected, options.onlyCamp, options)
    local entries = {}
    for _, goal in ipairs(enabled) do
        if not ((goal.hasExternal ~= true) and runtime and runtime.met and runtime.met[goal.id] == true) then
            entries[#entries + 1] = { id = goal.id, campId = goal.campId, itemId = goal.itemId, target = goal.target }
        end
    end

    local balance, changes, visiting, transferSupply = {}, {}, {}, {}
    local budget, rankBudget = 512, { left = 256 }
    local function available(item)
        if balance[item] ~= nil then return balance[item] end
        local stock = supply(state, item)
        if transferSupply[item] ~= nil then return math.min(stock.future, transferSupply[item] + stock.undistributed) end
        return stock.future
    end

    local function walk(item, needed, depth)
        if needed <= 0 then return true end
        if visiting[item] or depth > maxRecDepth or budget <= 0 then return false end
        budget = budget - 1
        if snapshot.unknownPending and snapshot.unknownPending[item] then return false end
        local choices = byOutput[item]
        if not choices then
            local availability = snapshot.recipeAvailability and snapshot.recipeAvailability[item]
            if availability and availability.hasRecipe and not gathererFor(snapshot, item, options.disabledStations, options) then
                return false
            end
            logSet(changes, missing, item, (missing[item] or 0) + math.ceil(needed))
            return true
        end

        local candidates, seen = {}, {}
        visiting[item] = true
        for _, choice in ipairs(choices) do
            local status, _, accessible = classifyStationChoice(state, choice, item, classifyMissingOpts)
            if status ~= "disabled" and status ~= "skip" then
                local waiting, recipe = status ~= "ok", choice.recipe
                local key = recipe.id .. (accessible and "/local" or "/remote") .. (waiting and "/waiting" or "")
                if not seen[key] then
                    seen[key] = true
                    local batches = math.ceil(needed / recipe.count)
                    local total, deficit = 0, 0
                    for _, material in ipairs(choice.materialOrder) do
                        local amount = batches * recipe.materials[material]
                        total, deficit = total + amount, deficit + math.max(0, amount - available(material))
                    end
                    local rank, _, _, partial = rankChoiceWithPartial(state, choice, batches, depth, visiting, available, rankBudget, depth == 0)
                    if partial then batches = 1 end
                    if (waiting or not accessible) and rank < 2 then rank = 2 end
                    candidates[#candidates + 1] = {
                        choice = choice, batches = batches, rank = rank, partial = partial,
                        accessible = accessible, ratio = total > 0 and deficit / total or 0,
                    }
                end
            end
        end
        table.sort(candidates, function(a, b)
            if a.rank ~= b.rank then return a.rank < b.rank end
            if a.accessible ~= b.accessible then return a.accessible end
            if a.partial ~= b.partial then return not a.partial end
            return a.ratio < b.ratio or (a.ratio == b.ratio and a.choice.recipe.id < b.choice.recipe.id)
        end)
        for _, candidate in ipairs(candidates) do
            local mark, ok, recipe = #changes, true, candidate.choice.recipe
            for _, material in ipairs(candidate.choice.materialOrder) do
                local amount, onHand = candidate.batches * recipe.materials[material], available(material)
                logSet(changes, balance, material, math.max(0, onHand - amount))
                if not walk(material, amount - onHand, depth + 1) then ok = false; break end
            end
            if ok then
                visiting[item] = nil
                local remainder = candidate.batches * recipe.count - needed
                if remainder > 0 then logSet(changes, balance, item, available(item) + remainder) end
                return true
            end
            rollbackLog(nil, changes, mark)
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
        local item, isGlobal = goal.itemId, goal.campId == "*"
        if isGlobal or (snapshot.campById and snapshot.campById[goal.campId]) then
            local needed = math.max(0, goal.target - util.campStock(snapshot, goal.campId, item) - util.campPending(snapshot, goal.campId, item))
            if not isGlobal and needed > 0 then
                if transferSupply[item] == nil then
                    local stock, transferable = supply(state, item), 0
                    for id, amount in pairs(stock.camps) do transferable = transferable + amount + (stock.pending[id] or 0) end
                    transferSupply[item] = transferable
                end
                local transferred = math.min(needed, transferSupply[item])
                needed, transferSupply[item] = needed - transferred, transferSupply[item] - transferred
            end
            goal.needed = needed
        end
    end
    for _, goal in ipairs(entries) do
        if goal.needed then
            local item, isGlobal, needed = goal.itemId, goal.campId == "*", goal.needed
            if isGlobal then needed = needed - (plannedScoped[item] or 0) end
            if walk(item, needed, 0) and not isGlobal then plannedScoped[item] = (plannedScoped[item] or 0) + needed end
            changes = {}
        end
    end
    return missing
end

-- Pure, cycle-safe calculation of how many units of itemId can be crafted right now
-- from current guild stock, recursively respecting shared ingredients across recipes.
function M.maxCraftable(snapshot, itemId, options)
    if not snapshot or not itemId or type(snapshot.stock) ~= "table" then return 0 end
    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local topChoices = byOutput[itemId]
    if not topChoices or #topChoices == 0 then return 0 end

    local stockMap = snapshot.stock
    local extReserves = type(options) == "table" and options.externalReserves or nil
    local spendableCache = extReserves and {} or nil
    local hasCamps = type(snapshot.camps) == "table" and #snapshot.camps > 0
    local function spendableStock(item)
        local raw = stockMap[item] or 0
        if not extReserves or raw <= 0 then return raw end
        local cached = spendableCache[item]
        if cached ~= nil then return cached end
        local campMap
        if hasCamps then
            campMap = {}
            for _, camp in ipairs(snapshot.camps) do
                if camp.id then campMap[camp.id] = (camp.stock and camp.stock[item]) or 0 end
            end
        end
        local rem = deductExternalReserves(campMap, raw, item, extReserves)
        spendableCache[item] = rem
        return rem
    end

    local maxRecDepth, maxBatchSearch, nodeBudget = 6, 1000000, 512
    local function tryConsume(used, log, item, amount, depth, visiting)
        if amount <= 0 then return true end
        if nodeBudget <= 0 then return false end
        nodeBudget = nodeBudget - 1
        local avail = spendableStock(item) - (used[item] or 0)
        if avail >= amount then logSet(log, used, item, (used[item] or 0) + amount); return true end
        if depth >= maxRecDepth or visiting[item] then return false end
        local choices = byOutput[item]
        if not choices or #choices == 0 then return false end

        local mark = #log
        if avail > 0 then logSet(log, used, item, (used[item] or 0) + avail) end
        local deficit = amount - math.max(0, avail)

        visiting[item] = true
        local seenRecipe = {}
        for _, choice in ipairs(choices) do
            local r = choice.recipe
            if r and not seenRecipe[r.id] and #choice.materialOrder > 0 then
                seenRecipe[r.id] = true
                local rMark, count, ok = #log, math.max(1, r.count or 1), true
                local batches = math.ceil(deficit / count)
                for _, mat in ipairs(choice.materialOrder) do
                    local units = r.materials[mat] or 0
                    if units > 0 and not tryConsume(used, log, mat, batches * units, depth + 1, visiting) then ok = false; break end
                end
                if ok then
                    local leftover = batches * count - deficit
                    if leftover > 0 then logSet(log, used, item, (used[item] or 0) - leftover) end
                    visiting[item] = nil
                    return true
                end
                rollbackLog(used, log, rMark)
            end
        end
        visiting[item] = nil
        rollbackLog(used, log, mark)
        return false
    end

    local bestUnits, seenTop = 0, {}
    for _, choice in ipairs(topChoices) do
        local r = choice.recipe
        if r and not seenTop[r.id] and #choice.materialOrder > 0 then
            seenTop[r.id] = true
            local count = math.max(1, r.count or 1)
            local function canCraftBatches(batches)
                if batches <= 0 then return true end
                nodeBudget = 512
                local used, log, visiting = { [itemId] = spendableStock(itemId) }, {}, { [itemId] = true }
                for _, mat in ipairs(choice.materialOrder) do
                    local units = r.materials[mat] or 0
                    if units > 0 and not tryConsume(used, log, mat, batches * units, 1, visiting) then return false end
                end
                return true
            end
            if canCraftBatches(1) then
                local lo, hi = 1, 2
                while hi < maxBatchSearch and canCraftBatches(hi) do lo, hi = hi, math.min(maxBatchSearch, hi * 2) end
                if hi == maxBatchSearch and canCraftBatches(hi) then
                    lo = hi
                else
                    while lo + 1 < hi do
                        local mid = math.floor((lo + hi) / 2)
                        if canCraftBatches(mid) then lo = mid else hi = mid end
                    end
                end
                bestUnits = math.max(bestUnits, lo * count)
            end
        end
    end
    return bestUnits
end

local function queryThroughputSecPerUnit(getThroughputFn, stationId, recipeId, itemId)
    if type(getThroughputFn) ~= "function" then return nil end
    local ok, tp = pcall(getThroughputFn, stationId, recipeId, itemId)
    local spu = ok and type(tp) == "table" and tp.emaSecPerUnit or nil
    return (type(spu) == "number" and spu > 0 and spu == spu and spu < math.huge) and spu or nil
end

local function suitPowerEtaFactor(power)
    if power >= 400 then return 0.6 end
    if power >= 200 then return 0.8 end
    return power > 0 and 1.0 or 1.5
end

local function hasRecipeInSnapshot(snapshot, itemId)
    if not snapshot or not itemId then return false end
    local byOut = type(snapshot.recipesByOutput) == "table" and snapshot.recipesByOutput[itemId]
    if byOut and #byOut > 0 then return true end
    local avail = snapshot.recipeAvailability and snapshot.recipeAvailability[itemId]
    if avail and avail.hasRecipe then return true end
    if type(snapshot.recipes) == "table" then
        for _, r in pairs(snapshot.recipes) do
            if type(r) == "table" and r.output == itemId then return true end
        end
    end
    return false
end

local function simResult(craftableNow, totalDeficit, steps, transfers, bottlenecks, etaSec, etaConfidence)
    return {
        craftableNow = craftableNow or 0, totalDeficit = totalDeficit or 0,
        steps = steps or {}, transfers = transfers or {}, bottlenecks = bottlenecks or {},
        etaSec = etaSec, etaConfidence = etaConfidence or "unknown",
    }
end

-- Pure read-only production simulation and ETA estimator. Never mutates snapshot, goal, or opts.
function M.simulateGoal(snapshot, goal, opts)
    local itemId = type(goal) == "table" and (goal.itemId or goal.item) or nil
    local campId = util.normalizeCampId(type(goal) == "table" and goal.campId or nil)
    local target = math.max(0, tonumber(type(goal) == "table" and goal.target or 0) or 0)
    opts = type(opts) == "table" and opts or {}
    if type(snapshot) ~= "table" or not itemId then return simResult(0, 0) end

    local current, pending = util.campStock(snapshot, campId, itemId), util.campPending(snapshot, campId, itemId)
    local totalDeficit = math.max(0, target - current - pending)
    if snapshot.incomplete then
        return simResult(0, totalDeficit, nil, nil, { { kind = "syncing", item = itemId, missing = totalDeficit } })
    end

    local byOutput = snapshot.recipesByOutput or index(snapshot)
    local craftableNow = M.maxCraftable(snapshot, itemId, opts) or 0
    local simMaxDepth, maxBudget = util.clampInt(opts.maxDepth, 1, nil, 12), util.clampInt(opts.nodeBudget, 1, nil, 256)
    local defaultBatchSec = (type(opts.defaultBatchSec) == "number" and opts.defaultBatchSec > 0) and opts.defaultBatchSec or 15
    local getThroughputFn = type(opts.getThroughputFn) == "function" and opts.getThroughputFn or nil
    local perfScoreFn = type(opts.stationPerfScoreFn) == "function" and opts.stationPerfScoreFn or nil
    local campSuitabilityPower, disabledStations = opts.campSuitabilityPower, opts.disabledStations
    local simState = {
        snapshot = snapshot, campRoles = opts.campRoles, disabledStations = disabledStations,
        externalOccupied = opts.externalOccupied, onlyCamp = opts.onlyCamp,
    }

    local function estimateInFlightEta(unitsNeeded)
        if unitsNeeded <= 0 then return 0, "measured" end
        local spu = queryThroughputSecPerUnit(getThroughputFn, nil, nil, itemId)
        if spu then return math.max(1, math.ceil(unitsNeeded * spu)), "measured" end
        local choices = byOutput[itemId]
        local recipeCount = (choices and choices[1] and choices[1].recipe)
            and math.max(1, math.floor(tonumber(choices[1].recipe.count) or 1)) or 1
        return math.max(1, math.ceil(unitsNeeded * (defaultBatchSec / recipeCount))), "estimated"
    end

    if totalDeficit <= 0 then
        if current >= target then return simResult(craftableNow, 0, nil, nil, nil, 0, "measured") end
        local inFlightEta, inFlightConf = estimateInFlightEta(math.max(0, target - current))
        return simResult(craftableNow, 0, nil, nil, nil, inFlightEta, inFlightConf)
    end

    -- Clone virtual stock (per-camp and global) so snapshot is never mutated.
    local extReserves = opts.externalReserves
    local vStock = { byCamp = {}, total = {}, campOrder = {} }
    local allItems, campRawByItem, unloadedByItem = {}, {}, {}
    for _, camp in ipairs(snapshot.camps or {}) do
        if camp.id then
            vStock.campOrder[#vStock.campOrder + 1], vStock.byCamp[camp.id] = camp.id, {}
            local campUnloaded = isBaseUnloaded(snapshot, camp.id)
            for k, v in pairs(camp.stock or {}) do
                if type(v) == "number" and v > 0 then
                    allItems[k] = true
                    if campUnloaded then
                        unloadedByItem[k] = (unloadedByItem[k] or 0) + v
                    else
                        local cm = campRawByItem[k] or {}
                        campRawByItem[k], cm[camp.id] = cm, v
                    end
                end
            end
        end
    end
    table.sort(vStock.campOrder)
    for k, v in pairs(snapshot.stock or {}) do if type(v) == "number" and v > 0 then allItems[k] = true end end
    local hasCamps = #vStock.campOrder > 0
    for k in pairs(allItems) do
        local rawTotal = math.max(0, ((snapshot.stock and snapshot.stock[k]) or 0) - (unloadedByItem[k] or 0))
        local campAvail = hasCamps and (campRawByItem[k] or {}) or nil
        local spendableTotal, spendableCamp = deductExternalReserves(campAvail, rawTotal, k, extReserves)
        if campAvail then
            for cId, rem in pairs(campAvail) do if rem > 0 then vStock.byCamp[cId][k] = rem end end
        end
        local tot = math.max(spendableTotal, spendableCamp)
        if tot > 0 then vStock.total[k] = tot end
    end

    -- Reserve the goal item's already-counted current stock so deficit is not double-counted.
    if campId == "*" then
        vStock.total[itemId] = 0
        for _, cId in ipairs(vStock.campOrder) do if vStock.byCamp[cId] then vStock.byCamp[cId][itemId] = 0 end end
    elseif current > 0 then
        if vStock.byCamp[campId] then
            local loc = vStock.byCamp[campId][itemId] or 0
            vStock.byCamp[campId][itemId] = loc - math.min(loc, current)
        end
        vStock.total[itemId] = math.max(0, (vStock.total[itemId] or 0) - current)
    end

    local steps, transfers, bottlenecks, visiting = {}, {}, {}, {}
    local budget, hardBlocked, runnableCache = { left = maxBudget }, false, {}

    local function pushBottleneck(kind, item, missing, camp, station, suit)
        bottlenecks[#bottlenecks + 1] = {
            kind = kind, item = item, missing = missing,
            camp = (camp ~= "*" and camp) or nil, station = station, suitability = suit,
        }
        hardBlocked = true
    end

    local function consumeVirtualStock(item, needQty, destCamp)
        local rem, totalAvail = needQty, vStock.total[item] or 0
        if rem <= 0 or totalAvail <= 0 then return rem end
        local function takeFrom(cId, recordTransfer)
            local campMap = vStock.byCamp[cId]
            local avail = math.min((campMap and campMap[item]) or 0, totalAvail)
            if avail <= 0 then return end
            local take = math.min(rem, avail)
            campMap[item], totalAvail, rem = campMap[item] - take, totalAvail - take, rem - take
            vStock.total[item] = totalAvail
            if recordTransfer and destCamp and destCamp ~= "*" then
                transfers[#transfers + 1] = { item = item, source = cId, destination = destCamp, amount = take }
            end
        end
        if destCamp and destCamp ~= "*" and not isBaseUnloaded(snapshot, destCamp) and vStock.byCamp[destCamp] then
            takeFrom(destCamp, false)
        end
        if rem <= 0 or totalAvail <= 0 then return rem end
        local remainingInCamps = 0
        for _, cId in ipairs(vStock.campOrder) do
            if cId ~= destCamp and not isBaseUnloaded(snapshot, cId) and rem > 0 and totalAvail > 0 then
                takeFrom(cId, true)
            end
            if vStock.byCamp[cId] then remainingInCamps = remainingInCamps + (vStock.byCamp[cId][item] or 0) end
        end
        -- Fallback for unattributed stock when snapshot.camps omits camp stock tables.
        if rem > 0 and totalAvail > 0 and remainingInCamps == 0 then
            local take = math.min(rem, totalAvail)
            vStock.total[item], rem = totalAvail - take, rem - take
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
        local cached = runnableCache[item]
        if cached ~= nil then return cached end
        local ok = false
        for _, ch in ipairs(byOutput[item] or {}) do
            if classifyStationChoice(simState, ch, item, classifySimOpts) == "ok" then ok = true; break end
        end
        runnableCache[item] = ok
        return ok
    end

    local function simNeed(item, needQty, destCamp, depth)
        if needQty <= 0 then return end
        if budget.left <= 0 then pushBottleneck("budget", item, needQty, destCamp); return end
        budget.left = budget.left - 1
        if depth > simMaxDepth then pushBottleneck("cycle", item, needQty, destCamp); return end

        local rem = consumeVirtualStock(item, needQty, destCamp)
        if rem <= 0 then return end
        if visiting[item] then pushBottleneck("cycle", item, rem, destCamp); return end

        local choices = byOutput[item]
        if not choices or #choices == 0 then
            local avail = snapshot.recipeAvailability and snapshot.recipeAvailability[item]
            local gatherer, gathererBlock = gathererFor(snapshot, item, disabledStations, opts)
            local kind
            if gatherer or gathererBlock then kind = "raw_material"
            elseif avail and avail.hasRecipe then kind = avail.unlocked == false and "missing_recipe" or "missing_station"
            elseif depth > 0 then kind = "raw_material"
            elseif hasRecipeInSnapshot(snapshot, item) then kind = "missing_station"
            else kind = "missing_recipe" end
            pushBottleneck(kind, item, rem, destCamp)
            return
        end

        local runnableChoices, diagsByStatus = {}, {}
        for _, choice in ipairs(choices) do
            local st, status = choice.station, classifyStationChoice(simState, choice, item, classifySimOpts)
            if status == "ok" then
                runnableChoices[#runnableChoices + 1] = choice
            elseif simStatusKind[status] and not diagsByStatus[status] then
                diagsByStatus[status] = {
                    kind = simStatusKind[status], item = item, missing = rem,
                    camp = st.camp, station = st.id, suitability = status == "energy" and 4 or st.workSuitability,
                }
            end
        end
        if #runnableChoices == 0 then
            bottlenecks[#bottlenecks + 1] = diagsByStatus.external_conflict or diagsByStatus.energy
                or diagsByStatus.unloaded_base or diagsByStatus.disabled
                or { kind = "missing_station", item = item, missing = rem, camp = destCamp ~= "*" and destCamp or nil }
            hardBlocked = true
            return
        end

        local bestCand = nil
        for _, choice in ipairs(runnableChoices) do
            local recipe, station = choice.recipe, choice.station
            local count = math.max(1, math.floor(tonumber(recipe.count) or 1))
            local batches = math.ceil(rem / count)
            local unproducible, missingInputs, missingRawUnits = 0, 0, 0
            local matOrder = choice.materialOrder or util.sortedKeys(recipe.materials or {})
            for _, mat in ipairs(matOrder) do
                local units = recipe.materials[mat] or 0
                if units > 0 then
                    local req, avail = batches * units, vStock.total[mat] or 0
                    if req > avail then
                        missingInputs = missingInputs + 1
                        if visiting[mat] or not hasRunnableChoiceFor(mat) then
                            unproducible, missingRawUnits = unproducible + 1, missingRawUnits + (req - avail)
                        end
                    end
                end
            end
            local perfScore = evalPerfScore(perfScoreFn, station.id, recipe.id)
            local cand = {
                choice = choice, recipe = recipe, station = station, count = count, batches = batches,
                unproducible = unproducible, missingRawUnits = missingRawUnits, missingInputs = missingInputs,
                locScore = (destCamp and destCamp ~= "*" and station.camp == destCamp and 2 or 0) + stationRoleMatch(simState, station),
                suitPower = getCampSuitPower(campSuitabilityPower, station.camp, station.workSuitability),
                perfScore = perfScore, isFlaky = perfScore < -20, tieBreakRecipe = true,
            }
            if isBetterCandidate(cand, bestCand) then bestCand = cand end
        end

        local recipe, station, batches = bestCand.recipe, bestCand.station, bestCand.batches
        local stepUnits = batches * bestCand.count
        visiting[item] = true
        for _, mat in ipairs(bestCand.choice.materialOrder or util.sortedKeys(recipe.materials or {})) do
            local units = recipe.materials[mat] or 0
            if units > 0 then simNeed(mat, batches * units, station.camp or destCamp, depth + 1) end
        end
        visiting[item] = nil

        local spu = queryThroughputSecPerUnit(getThroughputFn, station.id, recipe.id, item)
        local stepEtaSec = spu and math.max(1, math.ceil(stepUnits * spu))
            or math.max(1, math.ceil(batches * defaultBatchSec * suitPowerEtaFactor(bestCand.suitPower)))
        steps[#steps + 1] = {
            item = item, recipeId = recipe.id, stationId = station.id, camp = station.camp,
            batches = batches, units = stepUnits, suitability = station.workSuitability,
            stepEtaSec = stepEtaSec, etaSource = spu and "measured" or "estimated",
        }
        if destCamp and destCamp ~= "*" and station.camp and station.camp ~= destCamp then
            transfers[#transfers + 1] = { item = item, source = station.camp, destination = destCamp, amount = rem }
        end
        creditVirtualStock(item, station.camp, stepUnits - rem)
    end

    simNeed(itemId, totalDeficit, campId, 0)

    local hasBlockingBottleneck = hardBlocked
    if not hasBlockingBottleneck then
        for _, b in ipairs(bottlenecks) do
            if blockingBottleneckKinds[b.kind] then hasBlockingBottleneck = true; break end
        end
    end

    local etaSec, etaConfidence = nil, "unknown"
    if not hasBlockingBottleneck then
        local totalSec, measuredCount, estimatedCount = 0, 0, 0
        for _, step in ipairs(steps) do
            totalSec = totalSec + (step.stepEtaSec or 0)
            if step.etaSource == "measured" then measuredCount = measuredCount + 1 else estimatedCount = estimatedCount + 1 end
        end
        if pending > 0 then
            local inFlightEta, inFlightConf = estimateInFlightEta(pending)
            totalSec = totalSec + inFlightEta
            if inFlightConf == "measured" then measuredCount = measuredCount + 1 else estimatedCount = estimatedCount + 1 end
        end
        etaSec = totalSec
        etaConfidence = (measuredCount > 0 and estimatedCount > 0) and "partial"
            or (estimatedCount > 0 and "estimated" or "measured")
    end
    return simResult(craftableNow, totalDeficit, steps, transfers, bottlenecks, etaSec, etaConfidence)
end

return M
