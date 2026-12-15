local M = {}

local util = require("industrial_util")
local wfMod = require("industrial_workforce")

local sortedKeys = util.sortedKeys
local suitNames = wfMod.suitabilityNames
local isPalSick = wfMod.isPalSick
local isUnhealthy = wfMod.isUnhealthy
local isNocturnal = wfMod.isNocturnal

local defaultDwellSec = 120
-- Critical continuous infrastructure suitabilities: never pull Pals off Generator (4), Cooling (11), or Ranch (13)
local criticalInfraSuits = { [4] = true, [11] = true, [13] = true }

local passiveSkillBonus = {
    CraftSpeed_up2 = 30, PAL_CorporateSlave = 20, CraftSpeed_up1 = 15,
    Nocturnal = 12, Sanity_Down_1 = 8, Sanity_Down_2 = 8,
    CraftSpeed_down1 = -15, CraftSpeed_down2 = -15,
}

local function passiveBonus(pal)
    local list = pal.passives or pal.passiveSkills
    if type(list) ~= "table" then return 0 end
    local bonus, counted = 0, {}
    for _, v in ipairs(list) do
        if type(v) == "string" and passiveSkillBonus[v] and not counted[v] then
            counted[v] = true
            bonus = bonus + passiveSkillBonus[v]
        end
    end
    for k, enabled in pairs(list) do
        if type(k) == "string" and enabled and passiveSkillBonus[k] and not counted[k] then
            counted[k] = true
            bonus = bonus + passiveSkillBonus[k]
        end
    end
    return bonus
end

-- Builds a deterministic, lock-respecting workforce optimization plan.
-- Never overrides pal.disabled (player-locked work suitabilities) and enforces
-- anti-oscillation dwell cooldowns. When conflicting mods are detected or
-- experimentalPalAutoAssign is not explicitly enabled, stays strictly advisory.
function M.plan(snapshot, workforce, diagnostic, state, options)
    options = options or {}
    state = state or {}
    state.lastChangeAt = state.lastChangeAt or {}
    local now = options.now or os.time()
    local dwell = options.dwellSeconds or defaultDwellSec
    local conflicts = options.conflicts or {}
    local advisoryOnly = #conflicts > 0 or options.experimentalPalAutoAssign ~= true or options.advisoryOnly == true

    local result = {
        advisoryOnly = advisoryOnly,
        mode = advisoryOnly and "advisory" or "active",
        conflicts = conflicts,
        actions = {},
        suitDistribution = {},
        summary = "",
    }
    if not workforce or not workforce.readable or workforce.fixedScanIncomplete then
        result.summary = "未读取实时帕鲁数据，跳过岗位优化分析。"
        return result
    end

    -- 1. Aggregate real suitability coverage across observed camps
    for _, campId in ipairs(sortedKeys(workforce.camps)) do
        for _, pal in ipairs(workforce.camps[campId]) do
            if not isUnhealthy(pal) and (not pal.sleeping or isNocturnal(pal)) then
                for suit, rank in pairs(pal.suitabilities or {}) do
                    if rank > 0 and not (pal.disabled and pal.disabled[suit]) then
                        local b = result.suitDistribution[suit] or { count = 0, maxRank = 0 }
                        b.count = b.count + 1
                        if rank > b.maxRank then b.maxRank = rank end
                        result.suitDistribution[suit] = b
                    end
                end
            end
        end
    end

    -- 2. Identify active camp demands from busy/waiting stations, goal demands, and current diagnostic
    local campNeeds = {}
    for _, st in ipairs(snapshot and snapshot.stations or {}) do
        if not st.idle and st.workSuitability then
            campNeeds[st.camp] = campNeeds[st.camp] or {}
            campNeeds[st.camp][st.workSuitability] = (campNeeds[st.camp][st.workSuitability] or 0) + 1
        end
        if (st.outputCount or 0) > 0 then
            campNeeds[st.camp] = campNeeds[st.camp] or {}
            campNeeds[st.camp][12] = (campNeeds[st.camp][12] or 0) + 1
        end
    end
    if type(options.goalDemands) == "table" then
        for _, campId in ipairs(sortedKeys(workforce.camps)) do
            for suit, weight in pairs(options.goalDemands) do
                if type(weight) == "number" and weight > 0 then
                    campNeeds[campId] = campNeeds[campId] or {}
                    campNeeds[campId][suit] = (campNeeds[campId][suit] or 0) + weight
                end
            end
        end
    end
    if diagnostic and diagnostic.camp and diagnostic.suitability then
        campNeeds[diagnostic.camp] = campNeeds[diagnostic.camp] or {}
        campNeeds[diagnostic.camp][diagnostic.suitability] = (campNeeds[diagnostic.camp][diagnostic.suitability] or 0) + 2
    end

    -- 3. Generate deterministic, lock-respecting, dwell-guarded optimization actions
    for _, campId in ipairs(sortedKeys(campNeeds)) do
        local needs = campNeeds[campId]
        local workers = workforce.camps and workforce.camps[campId] or {}
        for _, suit in ipairs(sortedKeys(needs)) do
            local priority = needs[suit]
            local activeOnSuit = 0
            local bestReassign = nil
            for _, pal in ipairs(workers) do
                local rank = pal.suitabilities and pal.suitabilities[suit] or 0
                if not pal.dispatchUnknown and rank > 0 and not (pal.disabled and pal.disabled[suit]) then
                    if isUnhealthy(pal) then
                        result.actions[#result.actions + 1] = {
                            kind = "rest", camp = campId, palName = pal.name, suit = suit,
                            reason = ("在岗「%s」帕鲁 %s 状态异常，建议先治疗或恢复 SAN"):format(suitNames[suit] or "?", pal.name),
                        }
                    elseif not pal.sleeping or isNocturnal(pal) then
                        if pal.currentSuitability == suit then
                            activeOnSuit = activeOnSuit + 1
                        else
                            local key = campId .. "/" .. (pal.characterId or pal.name)
                            local lastAt = state.lastChangeAt[key]
                            if not lastAt or now - lastAt >= dwell then
                                local curBusy = pal.currentSuitability or 0
                                local curNeeded = curBusy > 0 and (needs[curBusy] or 0) or 0
                                local score = rank * 10 + passiveBonus(pal) + math.floor(priority * 2) - curNeeded * 12
                                if not bestReassign or score > bestReassign.score
                                    or (score == bestReassign.score and key < bestReassign.key) then
                                    bestReassign = { pal = pal, key = key, rank = rank, fromSuit = curBusy, score = score }
                                end
                            end
                        end
                    end
                end
            end
            if activeOnSuit == 0 and bestReassign and bestReassign.score > 0 then
                if not options.previewOnly then
                    state.lastChangeAt[bestReassign.key] = now
                end
                result.actions[#result.actions + 1] = {
                    kind = "reassign", camp = campId, palName = bestReassign.pal.name,
                    fromSuit = bestReassign.fromSuit, toSuit = suit, priority = priority,
                    score = bestReassign.score,
                    reason = ("建议将 %s 优先分配至「%s」(Lv.%d，未违反锁定且已过 %ds 防震荡冷却)"):format(
                        bestReassign.pal.name, suitNames[suit] or "?", bestReassign.rank, dwell),
                }
            end
        end
    end

    if #conflicts > 0 then
        result.summary = ("检测到同类 MOD（%s），岗位优化保持只读建议以避免抢占。"):format(table.concat(conflicts, ", "))
    elseif #result.actions == 0 then
        result.summary = "当前各据点在岗分工均衡，无须调整。"
    else
        result.summary = ("生成 %d 条岗位优化建议（严格尊重锁定岗位与健康限制）。"):format(#result.actions)
    end
    return result
end

local function findById(list, stationId)
    if not list or not stationId then return nil end
    for i = 1, #list do
        if list[i].id == stationId then return list[i] end
    end
    return nil
end

local function findStationById(snapshot, stationId)
    if not snapshot or not stationId then return nil end
    if snapshot.stationIds and snapshot.stationIds[stationId] then
        return snapshot.stationIds[stationId]
    end
    return findById(snapshot.stations, stationId)
end

local function getRanchDropsFor(workforce, characterId)
    if type(workforce) == "table" and type(workforce.ranchDropsFor) == "function" then
        return workforce.ranchDropsFor(characterId)
    end
    return wfMod.ranchDropsFor(characterId)
end

local function cmpMaterialCandidate(a, b)
    if a.priority ~= b.priority then return a.priority > b.priority end
    if a.shortage ~= b.shortage then return a.shortage > b.shortage end
    if a.effectiveAssigned ~= b.effectiveAssigned then return a.effectiveAssigned < b.effectiveAssigned end
    local ca, cb = a.target.camp or "", b.target.camp or ""
    if ca ~= cb then return ca < cb end
    return (a.target.id or "") < (b.target.id or "")
end

local function cmpPowerCandidate(a, b)
    if a.campWaiting ~= b.campWaiting then return a.campWaiting end
    if a.energyRatio ~= b.energyRatio then return a.energyRatio < b.energyRatio end
    if a.effectiveAssigned ~= b.effectiveAssigned then return a.effectiveAssigned < b.effectiveAssigned end
    local ca, cb = a.gen.camp or "", b.gen.camp or ""
    if ca ~= cb then return ca < cb end
    return (a.gen.id or "") < (b.gen.id or "")
end

local function isBuildSiteActive(site)
    if type(site) ~= "table" or site.workGuid == nil or site.completed == true then return false end
    local prog = tonumber(site.progress) or 0
    if prog >= 1 then return false end
    if site.workState ~= nil and site.workState ~= 1 then return false end
    return true
end

local function findBuildSite(snapshot, stationId, workId)
    local sites = snapshot and snapshot.buildSites
    if type(sites) ~= "table" then return nil end
    for i = 1, #sites do
        local s = sites[i]
        if type(s) == "table" then
            local sid = s.id or s.workId
            if (workId ~= nil and (s.workId == workId or sid == workId))
                or (stationId ~= nil and sid == stationId) then
                return s
            end
        end
    end
    return nil
end

local function cmpBuildCandidate(a, b)
    if a.priority ~= b.priority then return a.priority > b.priority end
    if a.effectiveAssigned ~= b.effectiveAssigned then return a.effectiveAssigned < b.effectiveAssigned end
    if a.progress ~= b.progress then return a.progress > b.progress end
    local ca, cb = a.site.camp or "", b.site.camp or ""
    if ca ~= cb then return ca < cb end
    return (a.siteId or "") < (b.siteId or "")
end

local function isTransportCapable(pal)
    return pal ~= nil
        and ((pal.suitabilities and pal.suitabilities[12] or 0) > 0)
        and not (pal.disabled and pal.disabled[12])
end

local function buildSiteAssignedSet(site)
    if type(site) ~= "table" then return nil end
    local set = nil
    if type(site.assignedPalIds) == "table" then
        for pid, v in pairs(site.assignedPalIds) do
            if v then
                set = set or {}
                set[pid] = true
            end
        end
    end
    if type(site.assignedWorkers) == "table" then
        for i = 1, #site.assignedWorkers do
            local pid = site.assignedWorkers[i]
            if type(pid) == "string" and pid ~= "" then
                set = set or {}
                set[pid] = true
            end
        end
    end
    return set
end

local function isPalInAssigned(entity, instKey)
    if type(entity) ~= "table" or not instKey then return false end
    if type(entity.assignedPalIds) == "table" and entity.assignedPalIds[instKey] == true then
        return true
    end
    if type(entity.assignedWorkers) == "table" then
        for i = 1, #entity.assignedWorkers do
            if entity.assignedWorkers[i] == instKey then return true end
        end
    end
    return false
end

local function countEffectiveAssigned(entity, managedSet)
    local n = (type(entity.assignedWorkers) == "number" and entity.assignedWorkers)
        or (type(entity.assignedCount) == "number" and entity.assignedCount)
        or 0
    if managedSet then
        for pid in pairs(managedSet) do
            if not isPalInAssigned(entity, pid) then
                n = n + 1
            end
        end
    end
    return n
end

local function isStationBlocked(stationId, state, now, options, externalOccupied)
    return (state.stationFailUntil[stationId] and now < state.stationFailUntil[stationId])
        or (options.disabledStations and options.disabledStations[stationId])
        or (externalOccupied and externalOccupied[stationId])
end

local function buildUnassignRecord(entry, instKey, reason, skipRpc, targetStationId, targetSuit)
    local rec = {
        kind = entry.kind,
        productItem = entry.productItem,
        stationMasterId = entry.stationMasterId,
        instKey = entry.instKey or instKey,
        campKey = entry.campKey,
        campGuid = entry.campGuid,
        stationId = entry.stationId,
        workId = entry.workId,
        workGuid = entry.workGuid,
        palIdTable = entry.palIdTable,
        palName = entry.palName,
        suit = entry.suit,
        reason = reason,
        skipRpc = skipRpc,
    }
    if targetStationId ~= nil then rec.targetStationId = targetStationId end
    if targetSuit ~= nil then rec.targetSuit = targetSuit end
    return rec
end

local function buildAssignRecord(kind, best, snapshot, target, suit, now, reason, extra)
    local camp = snapshot.campById and snapshot.campById[target.camp]
    local rec = {
        kind = kind,
        stationMasterId = target.masterId,
        instKey = best.instKey,
        dwellKey = best.key,
        campKey = target.camp,
        campGuid = (camp and camp.guid) or target.campGuid,
        stationId = target.id,
        workId = target.workId,
        workGuid = target.workGuid,
        palIdTable = best.pal.palIdTable,
        palName = best.pal.name,
        suit = suit,
        rank = best.rank,
        speed = best.speed,
        score = best.score,
        assignedAt = now,
        reason = reason,
    }
    if extra then
        for k, v in pairs(extra) do rec[k] = v end
    end
    return rec
end

local function evaluateManagedRelease(entry, instKey, snapshot, wfReadable, palByInst, missingMaterials, externalOccupied, campEnergyWaiting, now)
    local releaseReason, skipRpc, st = nil, false, nil
    if externalOccupied and entry.stationId and externalOccupied[entry.stationId] then
        return "external_conflict", true, nil
    end
    local pal = wfReadable and palByInst[instKey]
    if pal and pal.isFixed and pal.fixedWorkId and entry.workId and pal.fixedWorkId ~= entry.workId then
        return "player_reassigned", true, nil
    end
    if pal and pal.dispatchUnknown then return nil, false, nil end
    if snapshot then
        if entry.kind == "gather" or entry.kind == "farm" then
            st = findById(snapshot.gatherers, entry.stationId)
            local stillNeeded = entry.productItem ~= nil and missingMaterials ~= nil
                and (missingMaterials[entry.productItem] or 0) > 0
            if not st then
                releaseReason = "station_missing"
            elseif entry.workId and st.workId and st.workId ~= entry.workId then
                releaseReason, skipRpc = "work_changed", true
            elseif not stillNeeded then
                releaseReason = "material_satisfied"
            elseif st.kind == "farm" and st.cropState == 1 then
                releaseReason = "gatherer_unworkable"
            elseif st.kind == "farm" and st.cropState == 3 then
                releaseReason = "farm_growing"
            elseif st.isWorkable == false then
                releaseReason = "gatherer_unworkable"
            elseif st.workState ~= 1 then
                releaseReason = "work_not_workable"
            elseif entry.suit and st.workSuitability and st.workSuitability ~= entry.suit then
                releaseReason = "suit_changed"
            elseif st.energyWaiting == true then
                releaseReason = "energy_waiting"
            elseif st.cannotApproach == true then
                releaseReason = "cannot_approach"
            end
        elseif entry.kind == "ranch" then
            st = findById(snapshot.ranches, entry.stationId)
            local stillNeeded = entry.productItem ~= nil and missingMaterials ~= nil
                and (missingMaterials[entry.productItem] or 0) > 0
            if not st then
                releaseReason = "station_missing"
            elseif entry.workId and st.workId and st.workId ~= entry.workId then
                releaseReason, skipRpc = "work_changed", true
            elseif not stillNeeded then
                releaseReason = "material_satisfied"
            elseif st.isWorkable == false or st.workState ~= 1 then
                releaseReason = "work_not_workable"
            elseif st.cannotApproach == true then
                releaseReason = "cannot_approach"
            end
        elseif entry.kind == "power" then
            st = findById(snapshot.generators, entry.stationId)
            local campWaiting = entry.campKey ~= nil and campEnergyWaiting[entry.campKey] == true
            if not st then
                releaseReason = "station_missing"
            elseif entry.workId and st.workId and st.workId ~= entry.workId then
                releaseReason, skipRpc = "work_changed", true
            elseif st.cannotApproach == true then
                releaseReason = "cannot_approach"
            elseif st.workState ~= nil and st.workState ~= 1 then
                releaseReason = "work_not_workable"
            elseif not campWaiting and (st.energyRatio == nil or st.energyRatio >= 0.90) then
                releaseReason = "power_restored"
            end
        elseif entry.kind == "build" then
            st = findBuildSite(snapshot, entry.stationId, entry.workId)
            if not st then
                releaseReason, skipRpc = "build_completed", true
            elseif entry.workId and st.workId and st.workId ~= entry.workId then
                releaseReason, skipRpc = "work_changed", true
            elseif st.completed == true or (tonumber(st.progress) or 0) >= 1 or st.workGuid == nil then
                releaseReason = "build_completed"
                skipRpc = st.workGuid == nil or not (pal and pal.isFixed)
            elseif st.cannotApproach == true then
                releaseReason = "cannot_approach"
            elseif st.workState ~= nil and st.workState ~= 1 then
                releaseReason = "work_not_workable"
            end
        else
            st = findStationById(snapshot, entry.stationId)
            if not st then
                releaseReason = "station_missing"
            elseif entry.workId and st.workId and st.workId ~= entry.workId then
                releaseReason, skipRpc = "work_changed", true
            elseif st.idle == true then
                releaseReason = "station_idle"
            elseif (st.queueCount or 0) <= 0 then
                releaseReason = "queue_empty"
            elseif st.workState ~= 1 then
                releaseReason = "work_not_workable"
            elseif st.energyWaiting == true then
                releaseReason = "energy_waiting"
            elseif st.cannotApproach == true then
                releaseReason = "cannot_approach"
            end
        end
    end
    if not releaseReason and wfReadable then
        local assignedOnStation = isPalInAssigned(st, instKey)
        if not pal then
            releaseReason, skipRpc = "pal_missing", true
        elseif pal.dead == true then
            releaseReason = "pal_dead"
        elseif isPalSick(pal) then
            releaseReason = "pal_sick"
        elseif pal.sanity and pal.sanity < 40 then
            releaseReason = "pal_low_sanity"
        elseif pal.stomachRate and pal.stomachRate < 0.25 then
            releaseReason = "pal_hungry"
        elseif pal.sleeping and not isNocturnal(pal) then
            releaseReason = "pal_sleeping"
        elseif entry.suit and pal.disabled and pal.disabled[entry.suit] then
            releaseReason = "suit_disabled"
        elseif not pal.isFixed and not assignedOnStation and entry.assignedAt and (now - entry.assignedAt) >= 16 then
            releaseReason, skipRpc = "assignment_lost", true
        end
    end
    return releaseReason, skipRpc, st
end

-- Builds a deterministic live Pal dispatch plan (unassign finished/unhealthy mod-managed
-- workers first, then assign best eligible idle/unfixed workers to active stations,
-- needed resource gathering pits/farms, and ranches).
function M.canStaffGatherer(gatherer)
    if type(gatherer) ~= "table" then return false end
    if gatherer.kind == "farm" and (gatherer.cropState == 1 or gatherer.cropState == 3) then
        return false
    end
    local fixedType = gatherer.assignableFixedType
    return gatherer.isWorkable ~= false and gatherer.workState == 1 and gatherer.workGuid ~= nil
        and (fixedType == 0 or fixedType == 2) and not gatherer.energyWaiting
        and not gatherer.cannotApproach and gatherer.workSuitability ~= nil
end

function M.dispatchPlan(snapshot, workforce, modManaged, state, options)
    options = options or {}
    state = state or {}
    state.lastChangeAt = state.lastChangeAt or {}
    state.stationFailCount = state.stationFailCount or {}
    state.stationFailUntil = state.stationFailUntil or {}
    modManaged = modManaged or {}
    local now = options.now or os.time()
    local dwell = options.dwellSeconds or defaultDwellSec
    local powerDwell = options.powerDwellSeconds or 15
    local stationBackoff = options.stationFailBackoffSec or 180
    local maxPerTick = options.maxPerTick or 2
    local conflicts = options.conflicts or {}
    local advisory = #conflicts > 0 or options.palAutoDispatch == false
    local missingMaterials = type(options.missingMaterials) == "table" and options.missingMaterials or nil
    local stationPriorities = type(options.stationPriorities) == "table" and options.stationPriorities or nil
    local materialPriorities = type(options.materialPriorities) == "table" and options.materialPriorities or nil
    local stallExcludedPals = type(options.stallExcludedPals) == "table" and options.stallExcludedPals or nil
    local externalOccupied = type(options.externalOccupied) == "table" and options.externalOccupied or nil

    local campEnergyWaiting = {}
    if snapshot then
        for _, st in ipairs(snapshot.stations or {}) do
            if st.camp and st.energyWaiting == true then campEnergyWaiting[st.camp] = true end
        end
        for _, g in ipairs(snapshot.gatherers or {}) do
            if g.camp and g.energyWaiting == true then campEnergyWaiting[g.camp] = true end
        end
    end

    local result = {
        mode = advisory and "advisory" or "active",
        unassigns = {},
        assigns = {},
        summary = "",
    }

    if workforce and workforce.fixedScanIncomplete then
        result.mode, result.summary = "advisory", "固定派工信息未同步，保留当前岗位，暂不派工。"
        return result
    end

    local palByInst = {}
    local wfReadable = workforce ~= nil and workforce.readable == true
    if wfReadable then
        for _, campKey in ipairs(sortedKeys(workforce.camps)) do
            for _, pal in ipairs(workforce.camps[campKey] or {}) do
                if pal.instKey then palByInst[pal.instKey] = pal end
            end
        end
    end

    -- Step 1 (Unassign cleanup): Always release finished/blocked/unhealthy mod-managed assignments,
    -- even if conflicts are detected or palAutoDispatch was turned off.
    local activeManagedPals = {}
    local activeManagedStations = {}
    local activeManagedGatherers = {}
    local activeManagedRanches = {}
    local activeManagedGenerators = {}
    local activeManagedBuilds = {}
    local releasedPals = {}
    local failedStationsThisTick = {}
    local confirmedStationsThisTick = {}
    local managedKeys = sortedKeys(modManaged)

    for _, instKey in ipairs(managedKeys) do
        local entry = modManaged[instKey]
        if type(entry) == "table" then
            local releaseReason, skipRpc, st = evaluateManagedRelease(
                entry, instKey, snapshot, wfReadable, palByInst,
                missingMaterials, externalOccupied, campEnergyWaiting, now)
            if releaseReason then
                releasedPals[instKey] = true
                if releaseReason == "assignment_lost" and entry.stationId and not options.previewOnly then
                    failedStationsThisTick[entry.stationId] = true
                    local c = (state.stationFailCount[entry.stationId] or 0) + 1
                    if c >= 2 then
                        state.stationFailUntil[entry.stationId] = now + stationBackoff
                        state.stationFailCount[entry.stationId] = 0
                    else
                        state.stationFailCount[entry.stationId] = c
                    end
                end
                result.unassigns[#result.unassigns + 1] = buildUnassignRecord(entry, instKey, releaseReason, skipRpc)
            else
                activeManagedPals[instKey] = true
                if entry.stationId and wfReadable and not options.previewOnly then
                    local pal = palByInst[instKey]
                    local assignedOnStation = isPalInAssigned(st, instKey)
                    if assignedOnStation or (pal and pal.isFixed) then
                        confirmedStationsThisTick[entry.stationId] = true
                    end
                end
                if entry.stationId then
                    if entry.kind == "gather" or entry.kind == "farm" then
                        activeManagedGatherers[entry.stationId] = activeManagedGatherers[entry.stationId] or {}
                        activeManagedGatherers[entry.stationId][instKey] = true
                    elseif entry.kind == "ranch" then
                        activeManagedRanches[entry.stationId] = activeManagedRanches[entry.stationId] or {}
                        activeManagedRanches[entry.stationId][instKey] = true
                    elseif entry.kind == "power" then
                        activeManagedGenerators[entry.stationId] = activeManagedGenerators[entry.stationId] or {}
                        activeManagedGenerators[entry.stationId][instKey] = true
                    elseif entry.kind == "build" then
                        local bKey = entry.workId or entry.stationId
                        activeManagedBuilds[bKey] = activeManagedBuilds[bKey] or {}
                        activeManagedBuilds[bKey][instKey] = true
                    else
                        activeManagedStations[entry.stationId] = true
                    end
                end
            end
        end
    end

    if not options.previewOnly then
        for stId in pairs(confirmedStationsThisTick) do
            if not failedStationsThisTick[stId] then
                state.stationFailCount[stId] = nil
                state.stationFailUntil[stId] = nil
            end
        end
    end

    -- Step 2 (Assign active stations): stay advisory if conflicts present or palAutoDispatch == false
    if advisory then
        result.summary = #conflicts > 0
            and ("检测到同类 MOD（%s），自动派工降级为只读建议（已清理 %d 项完成派工）。"):format(
                table.concat(conflicts, ", "), #result.unassigns)
            or ("帕鲁自动派工已关闭（已清理 %d 项完成派工）。"):format(#result.unassigns)
        return result
    end

    if not snapshot or not wfReadable then
        result.summary = #result.unassigns > 0
            and ("帕鲁自动派工：已释放 %d 项，等待实时帕鲁扫描。"):format(#result.unassigns)
            or "未读取实时帕鲁数据，跳过自动派工。"
        return result
    end

    -- Build set of Pals already working on any active production station (never rip them off!)
    local busyOnActiveStation = {}
    local candidates = {}
    local campHasBuffered = {}
    for _, st in ipairs(snapshot.stations or {}) do
        if st.camp and (st.outputCount or 0) > 0 then campHasBuffered[st.camp] = true end
        if not st.idle and (st.queueCount or 0) > 0 and type(st.assignedPalIds) == "table" then
            for pid in pairs(st.assignedPalIds) do busyOnActiveStation[pid] = true end
        end
        local fixedType = st.assignableFixedType
        local maxWorkers = math.max(1, st.maxWorkers or 1)
        if not st.idle and (st.queueCount or 0) > 0 and st.workState == 1 and st.workGuid ~= nil
            and (fixedType == 0 or fixedType == 2) and not st.energyWaiting and not st.cannotApproach
            and st.workSuitability ~= nil and (st.assignedWorkers or 0) == 0 and (st.fixedWorkers or 0) < maxWorkers
            and not activeManagedStations[st.id] and not isStationBlocked(st.id, state, now, options, externalOccupied) then
            candidates[#candidates + 1] = st
        end
    end
    for _, g in ipairs(snapshot.gatherers or {}) do
        if g.camp and (g.outputCount or 0) > 0 then campHasBuffered[g.camp] = true end
    end
    for _, site in ipairs(snapshot.buildSites or {}) do
        if isBuildSiteActive(site) then
            local bAssigned = buildSiteAssignedSet(site)
            if bAssigned then
                for pid in pairs(bAssigned) do busyOnActiveStation[pid] = true end
            end
        end
    end

    table.sort(candidates, function(a, b)
        local pa = (stationPriorities and type(stationPriorities[a.id]) == "number") and stationPriorities[a.id] or 0
        local pb = (stationPriorities and type(stationPriorities[b.id]) == "number") and stationPriorities[b.id] or 0
        if pa ~= pb then return pa > pb end
        local ca, cb = a.camp or "", b.camp or ""
        if ca ~= cb then return ca < cb end
        return (a.id or "") < (b.id or "")
    end)

    -- Transport Pal protection: count free healthy awake Transport-capable Pals per camp
    local busyOnAnyRanch = {}
    for _, r in ipairs(snapshot.ranches or {}) do
        if type(r.assignedPalIds) == "table" then
            for pid in pairs(r.assignedPalIds) do busyOnAnyRanch[pid] = true end
        end
    end
    local chosenPals = {}
    local freeTransportCount = {}
    for _, campId in ipairs(sortedKeys(workforce.camps)) do
        local count = 0
        for _, pal in ipairs(workforce.camps[campId] or {}) do
            local instKey = pal.instKey or ((campId or "") .. "/" .. (pal.characterId or pal.name or ""))
            local curSuit = pal.currentSuitability
            if not pal.dispatchUnknown and isTransportCapable(pal) and not isUnhealthy(pal) and (not pal.sleeping or isNocturnal(pal))
                and not pal.isFixed and not activeManagedPals[instKey] and not busyOnActiveStation[instKey]
                and not busyOnAnyRanch[instKey] and not (curSuit ~= nil and criticalInfraSuits[curSuit] == true)
                and not releasedPals[instKey] and not chosenPals[instKey] then
                count = count + 1
            end
        end
        freeTransportCount[campId] = count
    end

    local function consumeChosenPal(campId, best)
        chosenPals[best.instKey] = true
        if campId and isTransportCapable(best.pal) and (freeTransportCount[campId] or 0) > 0 then
            freeTransportCount[campId] = freeTransportCount[campId] - 1
        end
        if not options.previewOnly and not options.deferDwell then
            state.lastChangeAt[best.key] = now
        end
    end

    local function isStallExcluded(stationId, instKey)
        if not stallExcludedPals or not stationId or not instKey then return false end
        local map = stallExcludedPals[stationId]
        local untilTime = type(map) == "table" and map[instKey] or nil
        return type(untilTime) == "number" and now < untilTime
    end

    local function checkPalEligible(campId, pal, suit, excludeMap, stationId, effDwell)
        local instKey = pal.instKey or ((campId or "") .. "/" .. (pal.characterId or pal.name or ""))
        local rank = pal.suitabilities and pal.suitabilities[suit] or 0
        local curSuit = pal.currentSuitability
        local onCriticalInfra = curSuit ~= nil and criticalInfraSuits[curSuit] == true and curSuit ~= suit
        local protectTransport = suit ~= 12 and campId ~= nil and campHasBuffered[campId] == true
            and isTransportCapable(pal) and (freeTransportCount[campId] or 0) <= 1
        if pal.dispatchUnknown or rank <= 0 or (pal.disabled and pal.disabled[suit]) or pal.isFixed
            or activeManagedPals[instKey] or busyOnActiveStation[instKey]
            or (excludeMap and excludeMap[instKey]) or isStallExcluded(stationId, instKey)
            or onCriticalInfra or protectTransport or releasedPals[instKey] or chosenPals[instKey]
            or (options.requirePalIdTable and pal.palIdTable == nil)
            or isUnhealthy(pal) or (pal.sleeping and not isNocturnal(pal)) then
            return nil
        end
        local key = (campId or "") .. "/" .. instKey
        local lastAt = state.lastChangeAt[key]
        if lastAt and (now - lastAt) < effDwell then return nil end
        return instKey, key, rank, curSuit
    end

    local function scorePalForSuit(pal, suit, rank, curSuit)
        local speed = (pal.craftSpeeds and pal.craftSpeeds[suit]) or 0
        local idleBonus = (curSuit == 0 or curSuit == nil) and 500 or 0
        return speed, speed + rank * 1000 + passiveBonus(pal) + idleBonus
    end

    local function pickBestPal(campId, suit, excludeMap, stationId, customDwell)
        local workers = workforce.camps and workforce.camps[campId] or {}
        local effDwell = customDwell ~= nil and customDwell or dwell
        local best = nil
        for _, pal in ipairs(workers) do
            local instKey, key, rank, curSuit = checkPalEligible(campId, pal, suit, excludeMap, stationId, effDwell)
            if instKey then
                local speed, score = scorePalForSuit(pal, suit, rank, curSuit)
                if not best or score > best.score or (score == best.score and key < best.key) then
                    best = { pal = pal, instKey = instKey, key = key, rank = rank, speed = speed, score = score }
                end
            end
        end
        return best
    end

    -- Unified managed-Pal reallocation helper (used by Step 2-power-realloc & Step 2a-realloc).
    local function reallocateManagedPal(targets, spec)
        if #targets == 0 or #result.assigns >= maxPerTick then return end
        local reallocs = 0
        for _, target in ipairs(targets) do
            if #result.assigns + reallocs >= maxPerTick then break end
            local suit = spec.suit or target.workSuitability
            local effDwell = spec.effDwell
            local bestRealloc = nil
            for _, instKey in ipairs(managedKeys) do
                if activeManagedPals[instKey] and not releasedPals[instKey] then
                    local entry = modManaged[instKey]
                    local kindOk = type(entry) == "table" and entry.campKey == target.camp
                        and (entry.kind == "gather" or entry.kind == "farm"
                            or (spec.allowCraft and (entry.kind == "craft" or entry.kind == nil)))
                    local assignedOk = spec.requireAssignedAt
                        and (entry.assignedAt and (now - entry.assignedAt) >= effDwell)
                        or (not spec.requireAssignedAt and (not entry.assignedAt or (now - entry.assignedAt) >= effDwell))
                    if kindOk and assignedOk then
                        local pal = palByInst[instKey]
                        local playerFixedElsewhere = pal ~= nil and pal.isFixed
                            and ((pal.fixedWorkId and entry.workId and pal.fixedWorkId ~= entry.workId)
                                or (spec.strictUnboundFixed and not entry.workId and pal.fixedWorkId ~= nil))
                        local rank = pal and pal.suitabilities and pal.suitabilities[suit] or 0
                        local dwellKey = (target.camp or "") .. "/" .. instKey
                        local lastAt = state.lastChangeAt[dwellKey]
                        local curSuit = pal and pal.currentSuitability
                        local onCriticalInfra = curSuit ~= nil and criticalInfraSuits[curSuit] == true and curSuit ~= suit
                        local busyElsewhere = (entry.kind == "gather" or entry.kind == "farm") and busyOnActiveStation[instKey]
                        local blockedByTransport = suit ~= 12 and target.camp ~= nil
                            and campHasBuffered[target.camp] == true and isTransportCapable(pal)
                            and (freeTransportCount[target.camp] or 0) == 0
                        if pal and not pal.dispatchUnknown and not playerFixedElsewhere and not busyElsewhere
                            and (not spec.checkRanch or not busyOnAnyRanch[instKey])
                            and not onCriticalInfra and not blockedByTransport
                            and not isStallExcluded(target.id, instKey)
                            and (not options.requirePalIdTable or pal.palIdTable ~= nil)
                            and not isUnhealthy(pal) and (not pal.sleeping or isNocturnal(pal))
                            and rank > 0 and not (pal.disabled and pal.disabled[suit])
                            and (not lastAt or (now - lastAt) >= effDwell) then
                            local prio = spec.prioFn(entry)
                            local speed = (pal.craftSpeeds and pal.craftSpeeds[suit]) or 0
                            local score = speed + rank * 1000 + passiveBonus(pal)
                            if not bestRealloc or prio < bestRealloc.prio
                                or (prio == bestRealloc.prio and score > bestRealloc.score)
                                or (prio == bestRealloc.prio and score == bestRealloc.score and instKey < bestRealloc.instKey) then
                                bestRealloc = { instKey = instKey, entry = entry, prio = prio, score = score }
                            end
                        end
                    end
                end
            end
            if bestRealloc then
                releasedPals[bestRealloc.instKey] = true
                activeManagedPals[bestRealloc.instKey] = nil
                reallocs = reallocs + 1
                result.unassigns[#result.unassigns + 1] = buildUnassignRecord(
                    bestRealloc.entry, bestRealloc.instKey, spec.reason, false, target.id, suit)
            end
        end
    end

    -- Step 2-power (Highest priority: emergency Electricity Pal dispatch for starving/low generators)
    if type(snapshot.generators) == "table" and #snapshot.generators > 0 and #result.assigns < maxPerTick then
        local powerCandidates = {}
        for _, gen in ipairs(snapshot.generators) do
            local fixedType = gen.assignableFixedType
            local maxWorkers = math.max(1, gen.maxWorkers or 1)
            local effectiveAssigned = countEffectiveAssigned(gen, activeManagedGenerators[gen.id])
            local campWaiting = gen.camp ~= nil and campEnergyWaiting[gen.camp] == true
            local lowAndUnstaffed = gen.energyRatio ~= nil and gen.energyRatio < 0.25
                and (gen.assignedWorkers or 0) == 0 and effectiveAssigned == 0
            if (campWaiting or lowAndUnstaffed) and gen.workGuid ~= nil and not gen.cannotApproach
                and (gen.workState == nil or gen.workState == 1)
                and (fixedType == nil or fixedType == 0 or fixedType == 2)
                and effectiveAssigned < maxWorkers and (gen.fixedWorkers or 0) < maxWorkers
                and not isStationBlocked(gen.id, state, now, options, externalOccupied) then
                powerCandidates[#powerCandidates + 1] = {
                    gen = gen, campWaiting = campWaiting,
                    energyRatio = type(gen.energyRatio) == "number" and gen.energyRatio or 1.0,
                    effectiveAssigned = effectiveAssigned,
                }
            end
        end
        table.sort(powerCandidates, cmpPowerCandidate)

        local unstaffedPower = {}
        for _, item in ipairs(powerCandidates) do
            if #result.assigns >= maxPerTick then break end
            local gen = item.gen
            local best = pickBestPal(gen.camp, 4, gen.assignedPalIds, gen.id, powerDwell)
            if best then
                consumeChosenPal(gen.camp, best)
                result.assigns[#result.assigns + 1] = buildAssignRecord(
                    "power", best, snapshot, gen, 4, now,
                    ("紧急供电派工：%s → 「%s」(Lv.%d，评分 %.0f)"):format(
                        best.pal.name or best.instKey, suitNames[4] or "发电", best.rank, best.score),
                    { dwellSeconds = powerDwell })
            else
                unstaffedPower[#unstaffedPower + 1] = gen
            end
        end

        reallocateManagedPal(unstaffedPower, {
            suit = 4, effDwell = powerDwell, allowCraft = true, requireAssignedAt = false,
            strictUnboundFixed = true, checkRanch = true, reason = "reallocated_to_power",
            prioFn = function(e) return (e.kind == "gather" or e.kind == "farm") and 1 or 2 end,
        })
    end

    -- Step 2a (Active crafting stations)
    local unstaffedCraft = {}
    for _, st in ipairs(candidates) do
        if #result.assigns >= maxPerTick then break end
        local suit = st.workSuitability
        local best = pickBestPal(st.camp, suit, st.assignedPalIds, st.id)
        if best then
            consumeChosenPal(st.camp, best)
            result.assigns[#result.assigns + 1] = buildAssignRecord(
                "craft", best, snapshot, st, suit, now,
                ("自动派工：%s → 「%s」(Lv.%d，评分 %.0f)"):format(
                    best.pal.name or best.instKey, suitNames[suit] or "?", best.rank, best.score))
        else
            unstaffedCraft[#unstaffedCraft + 1] = st
        end
    end

    -- Step 2a-realloc (Bottleneck reallocation from dwell-elapsed gatherer/farm Pals)
    reallocateManagedPal(unstaffedCraft, {
        effDwell = dwell, allowCraft = false, requireAssignedAt = true,
        strictUnboundFixed = false, checkRanch = false, reason = "reallocated_to_bottleneck",
        prioFn = function(e)
            return (materialPriorities and e.productItem and type(materialPriorities[e.productItem]) == "number")
                and materialPriorities[e.productItem] or 0
        end,
    })

    -- Step 2-build (High-priority Handcraft suit=5 dispatch for unfinished construction sites)
    if type(snapshot.buildSites) == "table" and #snapshot.buildSites > 0 and #result.assigns < maxPerTick then
        local buildCandidates = {}
        for i, site in ipairs(snapshot.buildSites) do
            if isBuildSiteActive(site) and not site.cannotApproach then
                local fixedType = site.assignableFixedType
                local maxWorkers = math.max(1, tonumber(site.maxWorkers) or 1)
                local workId = site.workId or site.id
                local siteId = site.id or site.workId or (tostring(site.camp or "") .. ":build:" .. tostring(i))
                local managedSet = (workId and activeManagedBuilds[workId]) or activeManagedBuilds[siteId]
                local effectiveAssigned = countEffectiveAssigned(site, managedSet)
                if (fixedType == nil or fixedType == 0 or fixedType == 2)
                    and effectiveAssigned < maxWorkers and (site.fixedWorkers or 0) < maxWorkers
                    and not isStationBlocked(siteId, state, now, options, externalOccupied) then
                    local label = (type(site.label) == "string" and site.label ~= "")
                        and site.label or tostring(site.masterId or siteId)
                    local prio = (type(site.priority) == "number" and site.priority)
                        or (stationPriorities and type(stationPriorities[siteId]) == "number" and stationPriorities[siteId])
                        or 0
                    buildCandidates[#buildCandidates + 1] = {
                        site = site, siteId = siteId, workId = workId, label = label,
                        maxWorkers = maxWorkers, effectiveAssigned = effectiveAssigned,
                        progress = tonumber(site.progress) or 0, priority = prio,
                    }
                end
            end
        end
        table.sort(buildCandidates, cmpBuildCandidate)

        local unstaffedBuilds = {}
        for _, item in ipairs(buildCandidates) do
            if #result.assigns >= maxPerTick then break end
            local site = item.site
            local slots = math.max(0, item.maxWorkers - item.effectiveAssigned)
            local assignedNow = 0
            local target = {
                id = item.siteId, workId = item.workId, workGuid = site.workGuid,
                camp = site.camp, campGuid = site.campGuid, masterId = site.masterId,
                workSuitability = 5,
            }
            local bAssigned = buildSiteAssignedSet(site)
            for _ = 1, slots do
                if #result.assigns >= maxPerTick then break end
                local best = pickBestPal(site.camp, 5, bAssigned, item.siteId)
                if not best then break end
                consumeChosenPal(site.camp, best)
                assignedNow = assignedNow + 1
                result.assigns[#result.assigns + 1] = buildAssignRecord(
                    "build", best, snapshot, target, 5, now,
                    ("自动建造派工：%s → 「%s」(%s, Lv.%d，评分 %.0f)"):format(
                        best.pal.name or best.instKey, suitNames[5] or "手工作业",
                        item.label, best.rank, best.score),
                    { label = item.label })
            end
            if assignedNow == 0 and item.effectiveAssigned == 0 then
                unstaffedBuilds[#unstaffedBuilds + 1] = target
            end
        end

        reallocateManagedPal(unstaffedBuilds, {
            suit = 5, effDwell = dwell, allowCraft = false, requireAssignedAt = true,
            strictUnboundFixed = false, checkRanch = false, reason = "reallocated_to_build",
            prioFn = function(e)
                return (materialPriorities and e.productItem and type(materialPriorities[e.productItem]) == "number")
                    and materialPriorities[e.productItem] or 0
            end,
        })
    end

    -- Step 2b (Auto-dispatch Pals to Resource Gathering Pits & Farms when raw materials are short)
    local busyOnNeededGatherer = {}
    if #result.assigns < maxPerTick and missingMaterials and next(missingMaterials) ~= nil then
        local gatherCandidates = {}
        for _, g in ipairs(snapshot.gatherers or {}) do
            local shortage = g.productItem and missingMaterials[g.productItem] or 0
            if shortage > 0 then
                if type(g.assignedPalIds) == "table" then
                    for pid in pairs(g.assignedPalIds) do busyOnNeededGatherer[pid] = true end
                end
                local maxWorkers = math.max(1, g.maxWorkers or 1)
                local effectiveAssigned = countEffectiveAssigned(g, activeManagedGatherers[g.id])
                if M.canStaffGatherer(g) and effectiveAssigned < maxWorkers and (g.fixedWorkers or 0) < maxWorkers
                    and not isStationBlocked(g.id, state, now, options, externalOccupied) then
                    local matPrio = (materialPriorities and g.productItem
                        and type(materialPriorities[g.productItem]) == "number")
                        and materialPriorities[g.productItem] or 0
                    gatherCandidates[#gatherCandidates + 1] = {
                        target = g, priority = matPrio, shortage = shortage, effectiveAssigned = effectiveAssigned,
                    }
                end
            end
        end
        table.sort(gatherCandidates, cmpMaterialCandidate)

        for _, item in ipairs(gatherCandidates) do
            if #result.assigns >= maxPerTick then break end
            local g = item.target
            local suit = g.workSuitability
            local best = pickBestPal(g.camp, suit, busyOnNeededGatherer, g.id)
            if best then
                consumeChosenPal(g.camp, best)
                result.assigns[#result.assigns + 1] = buildAssignRecord(
                    (g.kind == "farm") and "farm" or "gather", best, snapshot, g, suit, now,
                    ("缺料采掘派工：%s → 「%s」(%s, Lv.%d，评分 %.0f)"):format(
                        best.pal.name or best.instKey, suitNames[suit] or "?", g.productItem or "?", best.rank, best.score),
                    { productItem = g.productItem })
            end
        end
    end

    -- Step 2c (Auto-dispatch suit-13 Pals to Ranches when ranch-droppable materials are short)
    if #result.assigns < maxPerTick and missingMaterials and next(missingMaterials) ~= nil
        and type(snapshot.ranches) == "table" and #snapshot.ranches > 0 then
        local busyOnRanch = {}
        for pid in pairs(busyOnNeededGatherer) do busyOnRanch[pid] = true end
        for pid in pairs(busyOnAnyRanch) do busyOnRanch[pid] = true end

        local function pickBestRanchPal(campId, ranchId)
            local workers = workforce.camps and workforce.camps[campId] or {}
            local best = nil
            for _, pal in ipairs(workers) do
                local instKey, key, rank, curSuit = checkPalEligible(campId, pal, 13, busyOnRanch, ranchId, dwell)
                if instKey then
                    local drops = getRanchDropsFor(workforce, pal.characterId)
                    local matchedItem, matchedPrio, matchedShortage = nil, -1, 0
                    if type(drops) == "table" then
                        for _, itemId in ipairs(drops) do
                            local shortage = missingMaterials[itemId] or 0
                            if shortage > 0 then
                                local mp = (materialPriorities and type(materialPriorities[itemId]) == "number")
                                    and materialPriorities[itemId] or 0
                                if not matchedItem or mp > matchedPrio
                                    or (mp == matchedPrio and shortage > matchedShortage)
                                    or (mp == matchedPrio and shortage == matchedShortage and itemId < matchedItem) then
                                    matchedItem, matchedPrio, matchedShortage = itemId, mp, shortage
                                end
                            end
                        end
                    end
                    if matchedItem then
                        local speed, score = scorePalForSuit(pal, 13, rank, curSuit)
                        if not best or matchedPrio > best.matchedPrio
                            or (matchedPrio == best.matchedPrio and matchedShortage > best.matchedShortage)
                            or (matchedPrio == best.matchedPrio and matchedShortage == best.matchedShortage and score > best.score)
                            or (matchedPrio == best.matchedPrio and matchedShortage == best.matchedShortage and score == best.score and key < best.key) then
                            best = {
                                pal = pal, instKey = instKey, key = key, rank = rank, speed = speed, score = score,
                                matchedItem = matchedItem, matchedPrio = matchedPrio, matchedShortage = matchedShortage,
                            }
                        end
                    end
                end
            end
            return best
        end

        local ranchCandidates = {}
        for _, r in ipairs(snapshot.ranches) do
            local fixedType = r.assignableFixedType
            local maxWorkers = math.max(1, r.maxWorkers or 1)
            local effectiveAssigned = countEffectiveAssigned(r, activeManagedRanches[r.id])
            if r.isWorkable ~= false and r.workGuid ~= nil and r.workState == 1
                and (fixedType == 0 or fixedType == 2) and not r.cannotApproach and not r.energyWaiting
                and effectiveAssigned < maxWorkers and (r.fixedWorkers or 0) < maxWorkers
                and not isStationBlocked(r.id, state, now, options, externalOccupied) then
                local preview = pickBestRanchPal(r.camp, r.id)
                if preview then
                    ranchCandidates[#ranchCandidates + 1] = {
                        target = r, best = preview,
                        priority = preview.matchedPrio, shortage = preview.matchedShortage,
                        effectiveAssigned = effectiveAssigned,
                    }
                end
            end
        end
        table.sort(ranchCandidates, cmpMaterialCandidate)

        for _, item in ipairs(ranchCandidates) do
            if #result.assigns >= maxPerTick then break end
            local r = item.target
            local best = item.best
            if not best or chosenPals[best.instKey]
                or (r.camp ~= nil and campHasBuffered[r.camp] == true
                    and isTransportCapable(best.pal) and (freeTransportCount[r.camp] or 0) <= 1) then
                best = pickBestRanchPal(r.camp, r.id)
            end
            if best then
                consumeChosenPal(r.camp, best)
                result.assigns[#result.assigns + 1] = buildAssignRecord(
                    "ranch", best, snapshot, r, 13, now,
                    ("缺料牧场派工：%s → 「%s」(%s, Lv.%d，评分 %.0f)"):format(
                        best.pal.name or best.instKey, suitNames[13] or "牧场", best.matchedItem or "?", best.rank, best.score),
                    { productItem = best.matchedItem })
            end
        end
    end

    if #result.assigns > 0 or #result.unassigns > 0 then
        result.summary = ("帕鲁自动派工：释放 %d 项，分配 %d 项。"):format(#result.unassigns, #result.assigns)
    else
        result.summary = "帕鲁自动派工：当前运行设备均已有工人或无待派工项。"
    end
    return result
end

-- Deterministically selects the best unlocked Expedition mission for missing materials.
-- Prefers missions dropping non-local missing materials (weight 2x vs 1x for locally gatherable),
-- with deterministic tie-breaks by matched item count and MissionId.
function M.selectExpeditionMission(expedition, missingMaterials, gatherableSet, options)
    if type(expedition) ~= "table" then return nil end
    options = options or {}
    missingMaterials = type(missingMaterials) == "table" and missingMaterials or {}
    gatherableSet = type(gatherableSet) == "table" and gatherableSet or {}
    local activeMissionCounts = type(options.activeMissionCounts) == "table" and options.activeMissionCounts or nil
    local coveredItems = type(options.coveredItems) == "table" and options.coveredItems or nil

    local best, firstEnabled = nil, nil
    for _, m in ipairs(expedition.missions or {}) do
        if m.enabled ~= false and m.id and m.id ~= "" then
            if not firstEnabled then firstEnabled = m end
            local score, matched = 0, {}
            for _, item in ipairs(m.rewardList or {}) do
                local shortage = missingMaterials[item]
                if type(shortage) == "number" and shortage > 0
                    and (not options.externalOnly or not gatherableSet[item]) then
                    local weight = shortage * (gatherableSet[item] and 1 or 2)
                    if coveredItems then
                        local covered = tonumber(coveredItems[item]) or 0
                        if covered > 0 then
                            weight = weight / (1 + covered)
                        end
                    end
                    score = score + weight
                    matched[#matched + 1] = item
                end
            end
            if score > 0 and activeMissionCounts then
                local activeCount = tonumber(activeMissionCounts[m.id]) or 0
                if activeCount > 0 then
                    score = score / (1 + 0.5 * activeCount)
                end
            end
            if score > 0 then
                if not best or score > best.score
                    or (score == best.score and #matched > #best.matched)
                    or (score == best.score and #matched == #best.matched and m.id < best.missionId) then
                    best = { missionId = m.id, score = score, matched = matched, fallback = false }
                end
            end
        end
    end
    if best then return best end

    if options.allowFallback == true then
        local fallbackId = (expedition.targetMissionId and expedition.targetMissionId ~= "" and expedition.targetMissionId)
            or (firstEnabled and firstEnabled.id)
        if fallbackId then
            return { missionId = fallbackId, score = 0, matched = {}, fallback = true }
        end
    end
    return nil
end

return M
