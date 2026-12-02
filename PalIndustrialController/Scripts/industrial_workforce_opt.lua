local M = {}

local suitNames = {
    [1] = "生火", [2] = "浇水", [3] = "播种", [4] = "发电",
    [5] = "手工作业", [6] = "采集", [7] = "伐木", [8] = "采矿",
    [9] = "采油", [10] = "制药", [11] = "冷却", [12] = "搬运", [13] = "牧场",
}

local defaultDwellSec = 120

local passiveSkillBonus = {
    CraftSpeed_up2 = 30,
    PAL_CorporateSlave = 20,
    CraftSpeed_up1 = 15,
    Nocturnal = 12,
    Sanity_Down_1 = 8,
    Sanity_Down_2 = 8,
    CraftSpeed_down1 = -15,
    CraftSpeed_down2 = -15,
}

local function sortedKeys(map)
    local keys = {}
    for k in pairs(map or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys
end

local function isPalSick(pal)
    if type(pal.sickType) == "number" and pal.sickType > 0 then return true end
    if type(pal.sick) == "number" then return pal.sick > 0 end
    return pal.sick == true
end

local function isUnhealthy(pal)
    return pal.dead == true or isPalSick(pal) or (pal.sanity and pal.sanity < 40)
        or (pal.stomachRate and pal.stomachRate < 0.25)
end

local function hasPassive(pal, skillName)
    local list = pal.passives or pal.passiveSkills
    if type(list) ~= "table" then return false end
    if list[skillName] then return true end
    for _, v in ipairs(list) do
        if v == skillName then return true end
    end
    return false
end

local function isNocturnal(pal)
    return pal.nocturnal == true or hasPassive(pal, "Nocturnal")
end

local function passiveBonus(pal)
    local list = pal.passives or pal.passiveSkills
    if type(list) ~= "table" then return 0 end
    local bonus = 0
    local counted = {}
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
    local mode = advisoryOnly and "advisory" or "active"

    local result = {
        advisoryOnly = advisoryOnly,
        mode = mode,
        conflicts = conflicts,
        actions = {},
        suitDistribution = {},
        summary = "",
    }
    if not workforce or not workforce.readable then
        result.summary = "未读取实时帕鲁数据，跳过岗位优化分析。"
        return result
    end

    -- 1. Aggregate real suitability coverage across observed camps
    for _, campId in ipairs(sortedKeys(workforce.camps)) do
        local workers = workforce.camps[campId]
        for _, pal in ipairs(workers) do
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
                local locked = pal.disabled and pal.disabled[suit]
                if rank > 0 and not locked then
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
                    kind = "reassign",
                    camp = campId,
                    palName = bestReassign.pal.name,
                    fromSuit = bestReassign.fromSuit,
                    toSuit = suit,
                    priority = priority,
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

local function findStationById(snapshot, stationId)
    if not snapshot or not stationId then return nil end
    if snapshot.stationIds and snapshot.stationIds[stationId] then
        return snapshot.stationIds[stationId]
    end
    for _, st in ipairs(snapshot.stations or {}) do
        if st.id == stationId then return st end
    end
    return nil
end

local function findGathererById(snapshot, stationId)
    if not snapshot or not stationId then return nil end
    for _, g in ipairs(snapshot.gatherers or {}) do
        if g.id == stationId then return g end
    end
    return nil
end

-- Builds a deterministic live Pal dispatch plan (unassign finished/unhealthy mod-managed
-- workers first, then assign best eligible idle/unfixed workers to active stations
-- and needed resource gathering pits).
function M.canStaffGatherer(gatherer)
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
    local stationBackoff = options.stationFailBackoffSec or 180
    local maxPerTick = options.maxPerTick or 2
    local conflicts = options.conflicts or {}
    local advisory = #conflicts > 0 or options.palAutoDispatch == false
    local missingMaterials = type(options.missingMaterials) == "table" and options.missingMaterials or nil

    local result = {
        mode = advisory and "advisory" or "active",
        unassigns = {},
        assigns = {},
        summary = "",
    }

    -- Index live Pals by instKey when workforce is readable
    local palByInst = {}
    local wfReadable = workforce ~= nil and workforce.readable == true
    if wfReadable then
        for _, campKey in ipairs(sortedKeys(workforce.camps)) do
            for _, pal in ipairs(workforce.camps[campKey] or {}) do
                if pal.instKey then
                    palByInst[pal.instKey] = pal
                end
            end
        end
    end

    -- Step 1 (Unassign cleanup): Always release finished/blocked/unhealthy mod-managed assignments,
    -- even if conflicts are detected or palAutoDispatch was turned off.
    local activeManagedPals = {}
    local activeManagedStations = {}
    local activeManagedGatherers = {}
    local releasedPals = {}
    local failedStationsThisTick = {}
    local confirmedStationsThisTick = {}

    for _, instKey in ipairs(sortedKeys(modManaged)) do
        local entry = modManaged[instKey]
        if type(entry) == "table" then
            local releaseReason = nil
            local skipRpc = false
            local st = nil
            if snapshot then
                if entry.kind == "gather" then
                    st = findGathererById(snapshot, entry.stationId)
                    local stillNeeded = entry.productItem ~= nil
                        and missingMaterials ~= nil
                        and (missingMaterials[entry.productItem] or 0) > 0
                    if not st then
                        releaseReason = "station_missing"
                    elseif not stillNeeded then
                        releaseReason = "material_satisfied"
                    elseif entry.workId and st.workId and st.workId ~= entry.workId then
                        releaseReason = "work_changed"
                        skipRpc = true
                    elseif st.isWorkable == false then
                        releaseReason = "gatherer_unworkable"
                    elseif st.workState ~= 1 then
                        releaseReason = "work_not_workable"
                    elseif st.energyWaiting == true then
                        releaseReason = "energy_waiting"
                    elseif st.cannotApproach == true then
                        releaseReason = "cannot_approach"
                    end
                else
                    st = findStationById(snapshot, entry.stationId)
                    if not st then
                        releaseReason = "station_missing"
                    elseif entry.workId and st.workId and st.workId ~= entry.workId then
                        releaseReason = "work_changed"
                        skipRpc = true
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
                local pal = palByInst[instKey]
                local assignedOnStation = st ~= nil and st.assignedPalIds ~= nil and st.assignedPalIds[instKey] == true
                if not pal then
                    releaseReason = "pal_missing"
                    skipRpc = true
                elseif pal.isFixed and pal.fixedWorkId and entry.workId and pal.fixedWorkId ~= entry.workId then
                    releaseReason = "player_reassigned"
                    skipRpc = true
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
                    releaseReason = "assignment_lost"
                    skipRpc = true
                end
            end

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
                result.unassigns[#result.unassigns + 1] = {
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
                    reason = releaseReason,
                    skipRpc = skipRpc,
                }
            else
                activeManagedPals[instKey] = true
                if entry.stationId and wfReadable and not options.previewOnly then
                    local pal = palByInst[instKey]
                    local assignedOnStation = st ~= nil and st.assignedPalIds ~= nil and st.assignedPalIds[instKey] == true
                    if assignedOnStation or (pal and pal.isFixed) then
                        confirmedStationsThisTick[entry.stationId] = true
                    end
                end
                if entry.stationId then
                    if entry.kind == "gather" then
                        activeManagedGatherers[entry.stationId] = activeManagedGatherers[entry.stationId] or {}
                        activeManagedGatherers[entry.stationId][instKey] = true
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
        if #conflicts > 0 then
            result.summary = ("检测到同类 MOD（%s），自动派工降级为只读建议（已清理 %d 项完成派工）。"):format(
                table.concat(conflicts, ", "), #result.unassigns)
        else
            result.summary = ("帕鲁自动派工已关闭（已清理 %d 项完成派工）。"):format(#result.unassigns)
        end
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
    for _, st in ipairs(snapshot.stations or {}) do
        if not st.idle and (st.queueCount or 0) > 0 and type(st.assignedPalIds) == "table" then
            for pid in pairs(st.assignedPalIds) do
                busyOnActiveStation[pid] = true
            end
        end
        local fixedType = st.assignableFixedType
        local maxWorkers = math.max(1, st.maxWorkers or 1)
        if not st.idle
            and (st.queueCount or 0) > 0
            and st.workState == 1
            and st.workGuid ~= nil
            and (fixedType == 0 or fixedType == 2)
            and not st.energyWaiting
            and not st.cannotApproach
            and st.workSuitability ~= nil
            and (st.assignedWorkers or 0) == 0
            and (st.fixedWorkers or 0) < maxWorkers
            and not activeManagedStations[st.id]
            and not (state.stationFailUntil[st.id] and now < state.stationFailUntil[st.id])
            and not (options.disabledStations and options.disabledStations[st.id]) then
            candidates[#candidates + 1] = st
        end
    end

    table.sort(candidates, function(a, b)
        local ca, cb = a.camp or "", b.camp or ""
        if ca ~= cb then return ca < cb end
        return (a.id or "") < (b.id or "")
    end)

    -- Critical continuous infrastructure suitabilities: never pull Pals off Generator (4), Cooling (11), or Ranch (13)
    local criticalInfraSuits = { [4] = true, [11] = true, [13] = true }

    local chosenPals = {}
    local function pickBestPal(campId, suit, excludeMap)
        local workers = workforce.camps and workforce.camps[campId] or {}
        local best = nil
        for _, pal in ipairs(workers) do
            local instKey = pal.instKey or ((campId or "") .. "/" .. (pal.characterId or pal.name or ""))
            local rank = pal.suitabilities and pal.suitabilities[suit] or 0
            local locked = pal.disabled and pal.disabled[suit]
            local curSuit = pal.currentSuitability
            local onCriticalInfra = curSuit ~= nil and criticalInfraSuits[curSuit] == true and curSuit ~= suit
            if rank > 0
                and not locked
                and not pal.isFixed
                and not activeManagedPals[instKey]
                and not busyOnActiveStation[instKey]
                and not (excludeMap and excludeMap[instKey])
                and not onCriticalInfra
                and not releasedPals[instKey]
                and not chosenPals[instKey]
                and (not options.requirePalIdTable or pal.palIdTable ~= nil)
                and not isUnhealthy(pal)
                and (not pal.sleeping or isNocturnal(pal)) then
                local key = (campId or "") .. "/" .. instKey
                local lastAt = state.lastChangeAt[key]
                if not lastAt or (now - lastAt) >= dwell then
                    local speed = (pal.craftSpeeds and pal.craftSpeeds[suit]) or 0
                    local idleBonus = (curSuit == 0 or curSuit == nil) and 500 or 0
                    local score = speed + rank * 1000 + passiveBonus(pal) + idleBonus
                    if not best or score > best.score or (score == best.score and key < best.key) then
                        best = { pal = pal, instKey = instKey, key = key, rank = rank, speed = speed, score = score }
                    end
                end
            end
        end
        return best
    end

    for _, st in ipairs(candidates) do
        if #result.assigns >= maxPerTick then break end
        local suit = st.workSuitability
        local best = pickBestPal(st.camp, suit, st.assignedPalIds)
        if best then
            chosenPals[best.instKey] = true
            if not options.previewOnly and not options.deferDwell then
                state.lastChangeAt[best.key] = now
            end
            local camp = snapshot.campById and snapshot.campById[st.camp]
            local campGuid = (camp and camp.guid) or st.campGuid
            result.assigns[#result.assigns + 1] = {
                kind = "craft",
                stationMasterId = st.masterId,
                instKey = best.instKey,
                dwellKey = best.key,
                campKey = st.camp,
                campGuid = campGuid,
                stationId = st.id,
                workId = st.workId,
                workGuid = st.workGuid,
                palIdTable = best.pal.palIdTable,
                palName = best.pal.name,
                suit = suit,
                rank = best.rank,
                speed = best.speed,
                score = best.score,
                assignedAt = now,
                reason = ("自动派工：%s → 「%s」(Lv.%d，评分 %.0f)"):format(
                    best.pal.name or best.instKey, suitNames[suit] or "?", best.rank, best.score),
            }
        end
    end

    -- Step 2b (Auto-dispatch Pals to Resource Gathering Pits when raw materials are short)
    if #result.assigns < maxPerTick and missingMaterials and next(missingMaterials) ~= nil then
        local busyOnNeededGatherer = {}
        local gatherCandidates = {}
        for _, g in ipairs(snapshot.gatherers or {}) do
            local shortage = g.productItem and missingMaterials[g.productItem] or 0
            if shortage > 0 then
                if type(g.assignedPalIds) == "table" then
                    for pid in pairs(g.assignedPalIds) do
                        busyOnNeededGatherer[pid] = true
                    end
                end
                local maxWorkers = math.max(1, g.maxWorkers or 1)
                local effectiveAssigned = g.assignedWorkers or 0
                local managedSet = activeManagedGatherers[g.id]
                if managedSet then
                    for pid in pairs(managedSet) do
                        if not (g.assignedPalIds and g.assignedPalIds[pid]) then
                            effectiveAssigned = effectiveAssigned + 1
                        end
                    end
                end
                if M.canStaffGatherer(g)
                    and effectiveAssigned < maxWorkers
                    and (g.fixedWorkers or 0) < maxWorkers
                    and not (state.stationFailUntil[g.id] and now < state.stationFailUntil[g.id])
                    and not (options.disabledStations and options.disabledStations[g.id]) then
                    gatherCandidates[#gatherCandidates + 1] = {
                        gatherer = g,
                        shortage = shortage,
                        effectiveAssigned = effectiveAssigned,
                    }
                end
            end
        end

        table.sort(gatherCandidates, function(a, b)
            if a.shortage ~= b.shortage then return a.shortage > b.shortage end
            if a.effectiveAssigned ~= b.effectiveAssigned then return a.effectiveAssigned < b.effectiveAssigned end
            local ca, cb = a.gatherer.camp or "", b.gatherer.camp or ""
            if ca ~= cb then return ca < cb end
            return (a.gatherer.id or "") < (b.gatherer.id or "")
        end)

        for _, item in ipairs(gatherCandidates) do
            if #result.assigns >= maxPerTick then break end
            local g = item.gatherer
            local suit = g.workSuitability
            local best = pickBestPal(g.camp, suit, busyOnNeededGatherer)
            if best then
                chosenPals[best.instKey] = true
                if not options.previewOnly and not options.deferDwell then
                    state.lastChangeAt[best.key] = now
                end
                local camp = snapshot.campById and snapshot.campById[g.camp]
                local campGuid = (camp and camp.guid) or g.campGuid
                result.assigns[#result.assigns + 1] = {
                    kind = "gather",
                    productItem = g.productItem,
                    stationMasterId = g.masterId,
                    instKey = best.instKey,
                    dwellKey = best.key,
                    campKey = g.camp,
                    campGuid = campGuid,
                    stationId = g.id,
                    workId = g.workId,
                    workGuid = g.workGuid,
                    palIdTable = best.pal.palIdTable,
                    palName = best.pal.name,
                    suit = suit,
                    rank = best.rank,
                    speed = best.speed,
                    score = best.score,
                    assignedAt = now,
                    reason = ("缺料采掘派工：%s → 「%s」(%s, Lv.%d，评分 %.0f)"):format(
                        best.pal.name or best.instKey, suitNames[suit] or "?", g.productItem or "?", best.rank, best.score),
                }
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

    local best = nil
    local firstEnabled = nil
    for _, m in ipairs(expedition.missions or {}) do
        if m.enabled ~= false and m.id and m.id ~= "" then
            if not firstEnabled then firstEnabled = m end
            local score, matched = 0, {}
            for _, item in ipairs(m.rewardList or {}) do
                local shortage = missingMaterials[item]
                if type(shortage) == "number" and shortage > 0
                    and (not options.externalOnly or not gatherableSet[item]) then
                    local weight = gatherableSet[item] and 1 or 2
                    score = score + shortage * weight
                    matched[#matched + 1] = item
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
