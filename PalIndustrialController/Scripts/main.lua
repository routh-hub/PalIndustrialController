local game = require("industrial_game")
local panel = require("industrial_panel")
local dashboard = require("industrial_dashboard")
local planner = require("industrial_planner")
local journal = require("industrial_journal")
local goalLoaded, goalMod = pcall(require, "industrial_goal")
local configLoaded, configMod = pcall(require, "industrial_config")
local i18nLoaded, i18n = pcall(require, "industrial_i18n")
local workforceLoaded, workforce = pcall(require, "industrial_workforce")
local workforceOptLoaded, workforceOpt = pcall(require, "industrial_workforce_opt")

local snapshot, snapshotProfile, workforceSnapshot
local goals, changedLabels = {}, {}
local goalList = {}
local goalRuntime = goalLoaded and goalMod.newRuntimeState()
    or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
local ui = {
    goalCampId = "*",
    goalItemId = nil,
    goalQuery = "",
    goalMode = "batch",
    goalCandPage = 1,
    goalSearchDraft = nil,
    goalTargetDraft = "10",
    goalTargetError = nil,
    lastLiveSearchText = "",
    activeExceptions = {},
    selectedException = nil,
    reviewModalOpen = false,
    viewPage = 1,
    candidateCache = nil,
    displayedPlan = nil,
    lastDiagnostic = nil,
}
local orderProgressTrack = {}
local stationCollectCooldown = {}
local stationCollectBlocked = {}
local function newSelfHealState()
    return {
        stallAttempts = {},
        stallLastAt = {},
        stallEscalated = {},
        stallExcludedPals = {},
        chestProbeAt = {},
        chestSig = {},
        stationMissingLogged = {},
        expSkipCount = 0,
        expBackoffUntil = 0,
        gathererCollectAt = {},
    }
end
local selfHealLog = {}
local selfHealState = newSelfHealState()
local p2
local function resetP2State()
    p2 = {
        telemetry = dashboard.newTelemetryState(),
        stallLogged = {},
        ownership = journal.newOwnershipState(),
        externalOccupied = {},
        externalConflictCount = 0,
        etaCache = {},
        etaCacheSnap = nil,
        etaCacheSnapAt = nil,
        etaCacheLang = nil,
        etaCacheExt = nil,
        etaCacheGoalVer = nil,
    }
end
resetP2State()
local rt = {
    lastManualRefreshClock = nil,
    lastToggleClock = nil,
    lastWorkforceScanAt = 0,
    lastAutoScanAt = 0,
    pendingImmediateRefresh = false,
    justSubmittedOrder = false,
    lastPalDispatchNote = nil,
    lastExpeditionError = nil,
    cachedPlan = nil,
    cachedWhy = nil,
    planDirty = true,
    planCamp = nil,
    planRejectedExpiry = nil,
    journalPath = nil,
    configPath = nil,
    goalsPath = nil,
    journalError = nil,
    goalError = nil,
    lastTickMessage = nil,
    lastPlanIdleLogKey = nil,
    refreshing = false,
    previewScan = nil,
    sessionGen = 0,
    frameTimers = {},
    hookMode = false,
    inTick = false,
    hookDisabled = false,
    hookErrorCount = 0,
    goalListVersion = 0,
}
local cfg = configLoaded and configMod.defaults() or {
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
local modManagedPals = {}
local workforceOptState = {}
local detectedConflicts = {}
local automation = false
local schedule, runAction
local rejected, deliveries = {}, {}
local blocked
local directory = assert(debug.getinfo(1, "S").source:match("^@(.+[\\/])[^\\/]+$"))

local suitabilityNamesEn = {
    [1] = "Kindling",
    [2] = "Watering",
    [3] = "Planting",
    [4] = "Generating Electricity",
    [5] = "Handiwork",
    [6] = "Gathering",
    [7] = "Lumbering",
    [8] = "Mining",
    [9] = "Oil Extraction",
    [10] = "Medicine Production",
    [11] = "Cooling",
    [12] = "Transporting",
    [13] = "Farming",
}

local function log(message)
    print("[PalIndustrialController] " .. message .. "\n")
end

local function recordSelfHeal(event)
    if dashboard and dashboard.addSelfHealEvent then
        pcall(dashboard.addSelfHealEvent, selfHealLog, event, 30)
    end
end

local function scheduleFrameTimer(delaySec, fn, ignoreSessionGen)
    if type(fn) ~= "function" then return false end
    rt.frameTimers[#rt.frameTimers + 1] = {
        dueAt = os.clock() + math.max(0, tonumber(delaySec) or 0),
        gen = ignoreSessionGen and false or rt.sessionGen,
        fn = fn,
    }
    return true
end

local function drainFrameTimers(nowClk)
    local n = #rt.frameTimers
    if n == 0 then return end
    local due = nil
    local writeIdx = 1
    for i = 1, n do
        local entry = rt.frameTimers[i]
        rt.frameTimers[i] = nil
        if entry.gen ~= false and entry.gen ~= rt.sessionGen then
            -- drop stale-generation entry
        elseif nowClk >= entry.dueAt then
            if not due then due = {} end
            due[#due + 1] = entry
        else
            rt.frameTimers[writeIdx] = entry
            writeIdx = writeIdx + 1
        end
    end
    if due then
        for i = 1, #due do
            local entry = due[i]
            if entry.gen == false or entry.gen == rt.sessionGen then
                local ok, err = pcall(entry.fn)
                if not ok then
                    log("Frame timer error: " .. tostring(err))
                end
            end
        end
    end
end

local function t(key)
    if i18nLoaded then return i18n.t(cfg.language, key) end
    return key
end

local function saveConfig()
    if configLoaded and rt.configPath then
        local ok, saved, reason = pcall(configMod.write, rt.configPath, cfg)
        if ok and saved then return true end
        log("Config save failed: " .. tostring(ok and reason or saved))
    end
    return false
end

local function applyConfigKey(key, newValue)
    local previous = cfg[key]
    if previous == newValue then return true end
    cfg[key] = newValue
    if configLoaded and rt.configPath then
        if saveConfig() then
            rt.planDirty = true
            p2.etaCache = {}
            return true
        end
        cfg[key] = previous
        return false
    end
    rt.planDirty = true
    p2.etaCache = {}
    return true
end

local function safeCampLabel(snap, campId)
    if not campId then return cfg.language == "en-US" and "Unknown base" or "未知据点" end
    if snap and snap.campById and dashboard.campLabel then
        return dashboard.campLabel(snap, campId, cfg.language)
    end
    return tostring(campId):sub(1, 6)
end

local function loadGoals(guild)
    local result = {}
    local path = directory .. "../targets-" .. guild .. ".tsv"
    local file = io.open(path, "r") or io.open(path .. ".previous", "r")
    if not file then return result end
    for line in file:lines() do
        local item, target = line:match("^([%w_%-]+)\t(%d+)\r?$")
        target = tonumber(target)
        if line ~= "" and not (item and target and target >= 1 and target <= 1000000 and not result[item]) then
            file:close()
            return {}, "库存目标文件损坏 · 补货已暂停"
        end
        if item then result[item] = target end
    end
    file:close()
    return result
end

local function saveGoals(guild)
    local name = directory .. "../targets-" .. guild .. ".tsv"
    local lines = {}
    for item, target in pairs(goals) do
        lines[#lines + 1] = item .. "\t" .. target
    end
    table.sort(lines)
    assert(journal.replace(name, lines))
end

local function syncLegacyGoalsFromList()
    if goalLoaded then
        goals = goalMod.toLegacyTargets(goalList)
    end
end

local function persistGoalList(profile, priorityOnly)
    if goalLoaded and rt.goalsPath then
        local ok, reason = goalMod.write(rt.goalsPath, goalList, journal.replace)
        if not ok then error(reason or "无法保存目标配置") end
    end
    if not priorityOnly then
        syncLegacyGoalsFromList()
        saveGoals(profile)
    end
    rt.goalListVersion = rt.goalListVersion + 1
    rt.planDirty = true
end

local function loadAllGoals(profile)
    if goalLoaded then
        local path = directory .. "../goals-" .. profile .. ".tsv"
        local loaded, err = goalMod.read(path, function() return loadGoals(profile) end)
        if err then return {}, {}, err end
        return goalMod.toLegacyTargets(loaded), loaded, nil
    end
    local legacy, legacyErr = loadGoals(profile)
    return legacy, {}, legacyErr
end

local function setLegacyTarget(profile, item, target)
    if rt.goalError then error(rt.goalError) end
    if not item:match("^[%w_%-]+$") then error("不能保存此物品 ID") end
    local previous = goals[item]
    goals[item] = target > 0 and target or nil
    local saved, message = pcall(saveGoals, profile)
    if not saved then
        goals[item] = previous
        error(message)
    end
    rt.goalListVersion = rt.goalListVersion + 1
    rt.planDirty = true
end

local function goalCampChoices(context)
    local list = {}
    local seen = {}
    if context and context.currentCamp and snapshot and snapshot.campById and snapshot.campById[context.currentCamp] then
        list[#list + 1] = context.currentCamp
        seen[context.currentCamp] = true
    end
    for _, camp in ipairs((snapshot and snapshot.camps) or {}) do
        if not seen[camp.id] then
            list[#list + 1] = camp.id
            seen[camp.id] = true
        end
    end
    list[#list + 1] = "*"
    return list
end

local function normalizeGoalCampId()
    if ui.goalCampId ~= "*" and snapshot and snapshot.campById and not snapshot.campById[ui.goalCampId] then
        ui.goalCampId = "*"
    end
    return ui.goalCampId
end

local function cloneGoalList(list)
    local copy = {}
    for i, g in ipairs(list or {}) do
        copy[i] = {
            id = g.id, campId = g.campId, itemId = g.itemId,
            target = g.target, enabled = g.enabled, hysteresisPct = g.hysteresisPct, priority = g.priority,
            baseStock = g.baseStock, batchCount = g.batchCount, completed = g.completed,
        }
    end
    return copy
end

local function isRemoteDispatchEnabled()
    if cfg.remoteDispatch ~= nil then return cfg.remoteDispatch == true end
    return cfg.experimentalRemoteDispatch ~= false
end

local function enrichPlanOptions(options, snap)
    if type(options) ~= "table" then return options end
    if isRemoteDispatchEnabled() then
        options.crossScopeBatch = true
    end
    if workforceLoaded and workforce.inferCampRoles and snap then
        local okRoles, effectiveRoles = pcall(workforce.inferCampRoles, snap, workforceSnapshot, cfg.campRoles, cfg.disabledStations)
        if okRoles and type(effectiveRoles) == "table" then
            options.campRoles = effectiveRoles
        end
    end
    if workforceLoaded and workforce.campSuitabilityPower and workforceSnapshot and workforceSnapshot.readable then
        local okPow, pow = pcall(workforce.campSuitabilityPower, workforceSnapshot)
        if okPow and type(pow) == "table" then options.campSuitabilityPower = pow end
    end
    if workforceLoaded and workforce.ranchSupplyItems and snap then
        local staffWf = (cfg.palAutoDispatch ~= false and #detectedConflicts == 0) and workforceSnapshot or nil
        local okRanch, ranchItems = pcall(workforce.ranchSupplyItems, snap, staffWf, cfg.disabledStations)
        if okRanch and type(ranchItems) == "table" and next(ranchItems) ~= nil then
            options.ranchSupplyItems = ranchItems
        end
    end
    if cfg.experimentalAutoExpedition == true and snap and type(snap.expeditions) == "table" then
        local expItems = nil
        for _, exp in ipairs(snap.expeditions) do
            for _, m in ipairs(exp.missions or {}) do
                if m.enabled ~= false then
                    for _, rid in ipairs(m.rewardList or {}) do
                        expItems = expItems or {}
                        expItems[rid] = true
                    end
                end
            end
        end
        if expItems then options.expeditionSupplyItems = expItems end
    end
    options.stationPerfScoreFn = function(stId, recId)
        return dashboard.stationThroughputScore(p2.telemetry, stId, recId)
    end
    options.externalOccupied = p2.externalOccupied
    return options
end

local function planningInputs(snap)
    local hyst = cfg.goalHysteresisPct or 10
    local options = {
        maxBatch = 9999,
        unlimitedBatch = true,
        hysteresisPct = hyst,
        defaultHysteresisPct = hyst,
        runtime = goalRuntime,
        campRoles = cfg.campRoles,
        disabledStations = cfg.disabledStations,
    }
    enrichPlanOptions(options, snap or snapshot)
    return goals, options
end

local function buildSimOptions(context, snap)
    local _, simOpts = planningInputs(snap)
    if not isRemoteDispatchEnabled() and context and context.currentCamp then
        simOpts.onlyCamp = context.currentCamp
    end
    simOpts.getThroughputFn = function(stId, recId, itemId)
        return dashboard.getThroughput(p2.telemetry, stId, recId, itemId)
    end
    return simOpts
end

local function itemLabel(context, item)
    if not changedLabels[item] then changedLabels[item] = game.itemLabel(context, item) end
    return changedLabels[item]
end

local function suitabilityLabel(suitId, en)
    if not suitId then return nil end
    if en then return suitabilityNamesEn[suitId] end
    return (workforceLoaded and workforce.suitabilityNames and workforce.suitabilityNames[suitId]) or nil
end

local function resolveSuitability(suitId, stationId, itemId)
    if suitId then return suitId end
    if stationId and snapshot and snapshot.stationIds and snapshot.stationIds[stationId] then
        local st = snapshot.stationIds[stationId]
        if st and st.workSuitability then return st.workSuitability end
    end
    if itemId and snapshot then
        for _, st in ipairs(snapshot.stations or {}) do
            if st.queueItem == itemId and st.workSuitability then
                return st.workSuitability
            end
        end
        for _, st in ipairs(snapshot.stations or {}) do
            if st.workSuitability and type(st.recipes) == "table" then
                for rid in pairs(st.recipes) do
                    local rec = snapshot.recipes and snapshot.recipes[rid]
                    if rec and rec.output == itemId then
                        return st.workSuitability
                    end
                end
            end
        end
        for _, g in ipairs(snapshot.gatherers or {}) do
            if g.productItem == itemId and g.workSuitability then
                return g.workSuitability
            end
        end
    end
    return nil
end

local baselinePalNames = nil
local function getBaselinePalName(charId)
    if type(charId) ~= "string" or charId == "" then return nil end
    if not baselinePalNames then
        baselinePalNames = {}
        if workforceLoaded and workforce.baselineCatalog then
            for _, sp in ipairs(workforce.baselineCatalog() or {}) do
                if sp.id and sp.name then
                    baselinePalNames[sp.id] = sp.name
                end
            end
        end
    end
    if baselinePalNames[charId] then return baselinePalNames[charId] end
    local clean = charId:gsub("^[Bb][Oo][Ss][Ss]_", "")
        :gsub("^[Pp][Rr][Ee][Dd][Aa][Tt][Oo][Rr]_", "")
        :gsub("^[Gg][Yy][Mm]_", "")
    return baselinePalNames[clean]
end

local function palDisplayName(context, pal, fallbackId)
    if pal and pal.hasCustomNick and type(pal.name) == "string" and pal.name ~= "" then
        return pal.name
    end
    local charId = (pal and pal.characterId) or fallbackId
    if type(charId) == "string" and charId ~= "" then
        local localized = game.palLabel and game.palLabel(context, charId) or nil
        local cleanId = charId:gsub("^[Bb][Oo][Ss][Ss]_", "")
            :gsub("^[Pp][Rr][Ee][Dd][Aa][Tt][Oo][Rr]_", "")
            :gsub("^[Gg][Yy][Mm]_", "")
        if type(localized) == "string" and localized ~= "" and localized ~= charId and localized ~= cleanId then
            return localized
        end
        if (cfg.language or "zh-CN") == "zh-CN" then
            local baseName = getBaselinePalName(charId)
            if baseName and baseName ~= "" then
                return baseName
            end
        end
        if pal and type(pal.name) == "string" and pal.name ~= "" then
            return pal.name
        end
        return charId
    end
    if pal and type(pal.name) == "string" and pal.name ~= "" then
        return pal.name
    end
    return tostring(fallbackId or "")
end

local function ensureSnapshotOutputIndex(snap)
    if not snap then return nil, nil end
    if snap.stationsByOutput and snap.gatherersByOutput then
        return snap.stationsByOutput, snap.gatherersByOutput
    end
    local byStation = {}
    for _, station in ipairs(snap.stations or {}) do
        for id in pairs(station.recipes or {}) do
            local recipe = snap.recipes and snap.recipes[id]
            if recipe and recipe.output then
                local list = byStation[recipe.output]
                if not list then
                    list = {}
                    byStation[recipe.output] = list
                end
                list[#list + 1] = { station = station, recipe = recipe }
            end
        end
    end
    local byGatherer = {}
    for _, gatherer in ipairs(snap.gatherers or {}) do
        if gatherer.productItem then
            local list = byGatherer[gatherer.productItem]
            if not list then
                list = {}
                byGatherer[gatherer.productItem] = list
            end
            list[#list + 1] = gatherer
        end
    end
    snap.stationsByOutput = byStation
    snap.gatherersByOutput = byGatherer
    return byStation, byGatherer
end

local function candidateStatus(item, availableMaterial, required, campId, currentCamp, ranchSupply)
    if not snapshot or snapshot.incomplete then return "blocked", t("goal_state_syncing") end
    local en = cfg.language == "en-US"
    if blocked or snapshot.manualReview[item] or snapshot.unknownPending[item] then
        return "blocked", en and "Production requires verification" or "生产需要先核验"
    end
    local availability = snapshot.recipeAvailability and snapshot.recipeAvailability[item]
    local scopeCamp = campId or ui.goalCampId
    local pending = goalLoaded and goalMod.campPending(snapshot, scopeCamp, item)
        or (snapshot.pending and snapshot.pending[item]) or 0
    if pending > 0 then
        local hasActiveQueueOrTransit = false
        if scopeCamp == "*" then
            hasActiveQueueOrTransit = ((snapshot.queued and snapshot.queued[item]) or 0) > 0
                or ((snapshot.inTransit and snapshot.inTransit[item]) or 0) > 0
        else
            for _, st in ipairs(snapshot.stations or {}) do
                if st.camp == scopeCamp and st.queueItem == item and ((st.queueCount or 0) > 0 or st.queueUnknown) then
                    hasActiveQueueOrTransit = true
                    break
                end
            end
            if not hasActiveQueueOrTransit and snapshot.inTransitByCamp and snapshot.inTransitByCamp[scopeCamp]
                and (snapshot.inTransitByCamp[scopeCamp][item] or 0) > 0 then
                hasActiveQueueOrTransit = true
            end
        end
        if not hasActiveQueueOrTransit then
            local hasUnblockedOutput, blockedReason = false, nil
            for _, st in ipairs(snapshot.stations or {}) do
                if (scopeCamp == "*" or st.camp == scopeCamp)
                    and st.outputItem == item and (st.outputCount or 0) > 0
                    and (st.queueCount or 0) == 0 and not st.queueUnknown then
                    if st.collectBlockedReason then
                        blockedReason = blockedReason or st.collectBlockedReason
                    elseif st.canTransportOut == false
                        and not (snapshot.awaiting and snapshot.awaiting[item] == st.id) then
                        blockedReason = blockedReason or (en and "Manual output (transport off)" or "残留未开启搬运的成品")
                    else
                        hasUnblockedOutput = true
                    end
                end
            end
            if blockedReason and not hasUnblockedOutput then
                return "blocked", en
                    and ("Station output blocked: " .. tostring(blockedReason))
                    or ("设备产出槽无法入箱：" .. tostring(blockedReason))
            end
        end
        return "producing"
    end
    if availability and not availability.unlocked then
        return "blocked", en and "Recipe technology is locked" or "配方科技未解锁"
    end
    local stationsByOutput, gatherersByOutput = ensureSnapshotOutputIndex(snapshot)
    local found = false
    local disabledStationFound = false
    local unavailableStationReason
    local stationEntries = stationsByOutput and stationsByOutput[item]
    if stationEntries then
        for _, entry in ipairs(stationEntries) do
            local station = entry.station
            local recipe = entry.recipe
            local disabled = cfg.disabledStations and cfg.disabledStations[station.id]
            if disabled then
                disabledStationFound = true
            elseif not isRemoteDispatchEnabled() and station.camp ~= currentCamp then
                unavailableStationReason = unavailableStationReason or
                    (en and "Enter a base with a compatible facility" or "请进入有兼容设施的据点")
            elseif station.energyRequired and station.energyWaiting then
                unavailableStationReason = en and "Compatible facility lacks power" or "兼容生产设施缺电"
            elseif station.cannotApproach then
                unavailableStationReason = en and "Pals cannot reach the facility" or "帕鲁无法接近生产设施"
            elseif (station.outputCount or 0) > 0 and (station.queueCount or 0) == 0
                and not station.queueUnknown and station.collectBlockedReason then
                unavailableStationReason = en
                    and ("Station output blocked: " .. tostring(station.collectBlockedReason))
                    or ("设备产出槽无法入箱：" .. tostring(station.collectBlockedReason))
            else
                found = true
                local batches = math.max(1, math.ceil((required or recipe.count) / recipe.count))
                local enough = true
                for material, units in pairs(recipe.materials or {}) do
                    if availableMaterial(station.camp, material) < units * batches then
                        enough = false
                        break
                    end
                end
                if enough then return "ready" end
            end
        end
    end
    if found then return "materials" end
    if unavailableStationReason then return "blocked", unavailableStationReason end
    if disabledStationFound then
        return "blocked", en and "Compatible station is disabled" or "兼容生产设施已被手动禁用"
    end
    local gathererReason, gathererRank = nil, 99
    local gathererEntries = gatherersByOutput and gatherersByOutput[item]
    if gathererEntries then
        for _, gatherer in ipairs(gathererEntries) do
            local disabled = cfg.disabledStations and cfg.disabledStations[gatherer.id]
            local noEnergy = gatherer.energyRequired and gatherer.energyWaiting
            local noPath = gatherer.cannotApproach
            local isFarmGrowup = gatherer.kind == "farm" and gatherer.cropState == 3
            local isFarmNoSelect = gatherer.kind == "farm" and gatherer.cropState == 1
            local unworkable = not isFarmGrowup and (isFarmNoSelect or gatherer.isWorkable == false)
            if not disabled and not noEnergy and not noPath and not unworkable then
                return "materials"
            end
            local rank, reason
            if disabled then
                rank, reason = 3, en and "Gathering facility is disabled" or "采集设施已被手动禁用"
            elseif noEnergy then
                rank, reason = 1, en and "Gathering facility lacks power" or "采集设施缺电，等待供电恢复"
            elseif noPath then
                rank, reason = 2, en and "Pals cannot reach gathering facility" or "帕鲁无法接近采集设施，请检查路径"
            elseif isFarmNoSelect then
                rank, reason = 4, en and "Plantation has no crop selected" or "农田尚未选定作物"
            else
                rank, reason = 4, en and "Gathering facility is not workable" or "采集设施当前不可作业"
            end
            if rank < gathererRank then
                gathererRank, gathererReason = rank, reason
            end
        end
    end
    if snapshot and type(snapshot.ranches) == "table" and #snapshot.ranches > 0 then
        local rItems = ranchSupply
        if rItems == nil and workforceLoaded and workforce.ranchSupplyItems then
            local staffWf = (cfg.palAutoDispatch ~= false and #detectedConflicts == 0) and workforceSnapshot or nil
            local okR, computed = pcall(workforce.ranchSupplyItems, snapshot, staffWf, cfg.disabledStations)
            if okR and type(computed) == "table" then rItems = computed end
        end
        if type(rItems) == "table" and rItems[item] then
            return "materials"
        end
        for _, ranch in ipairs(snapshot.ranches) do
            local disabled = cfg.disabledStations and cfg.disabledStations[ranch.id]
            if not disabled and not ranch.cannotApproach and not (ranch.energyRequired and ranch.energyWaiting)
                and ranch.producedItems and ranch.producedItems[item] then
                return "materials"
            end
        end
    end
    if gathererReason then
        return "blocked", gathererReason
    end
    if availability then
        return "blocked", en and "Compatible production facility unavailable" or "缺少可用生产设施"
    end
    return "blocked", en and "No automatic supply known" or "暂无自动获取途径"
end

local function candidateRanks()
    local items = {}
    for _, goal in ipairs(goalList) do items[goal.itemId] = true end
    for item in pairs((snapshot and snapshot.stock) or {}) do items[item] = true end
    for item in pairs((snapshot and snapshot.recipeCatalogByOutput) or {}) do items[item] = true end
    for _, recipe in pairs((snapshot and snapshot.recipes) or {}) do
        if recipe.output then items[recipe.output] = true end
    end
    for _, gatherer in ipairs((snapshot and snapshot.gatherers) or {}) do
        if gatherer.productItem then items[gatherer.productItem] = true end
    end
    for item in pairs(items) do
        local stock = goalLoaded and goalMod.campStock(snapshot, ui.goalCampId, item)
            or ((snapshot and snapshot.stock and snapshot.stock[item]) or 0)
        local hasRecipe = (snapshot and snapshot.recipeAvailability and snapshot.recipeAvailability[item] ~= nil)
            or (snapshot and snapshot.recipesByOutput and snapshot.recipesByOutput[item] ~= nil)
        -- Prefer recipes first, then positive stock for items with the same search score.
        items[item] = (hasRecipe and 2 or 0) + (stock > 0 and 1 or 0)
    end
    return items
end

local function sameCandidateRanks(previous, current)
    for item, rank in pairs(current) do
        if previous[item] ~= rank then return false end
    end
    for item in pairs(previous) do
        if current[item] == nil then return false end
    end
    return true
end

local function findGoalCandidates(context, needle, page, rowByItem, availableMaterial, ranchSupply)
    local rawQuery = tostring(needle or "")
    local lang = cfg.language or "zh-CN"
    local cache = ui.candidateCache
    local sameScope = cache and cache.campId == ui.goalCampId and cache.goalListVersion == rt.goalListVersion
    local ranks = (sameScope and cache.snapshot == snapshot) and cache.ranks or candidateRanks()
    local matches
    if sameScope and cache.query == rawQuery and cache.language == lang
        and (cache.ranks == ranks or sameCandidateRanks(cache.ranks, ranks)) then
        cache.snapshot = snapshot
        matches = cache.matches
    else
        local trimmedQuery = rawQuery:match("^%s*(.-)%s*$")
        local normQuery = (trimmedQuery ~= "" and goalLoaded and goalMod.normalizeSearchQuery)
            and goalMod.normalizeSearchQuery(rawQuery) or nil
        local hasQuery = trimmedQuery ~= "" and (not normQuery or normQuery.compact ~= "")
        local useFuzzy = hasQuery and goalLoaded and goalMod.scoreSearchMatch ~= nil
        local lowerQ = trimmedQuery:lower()
        matches = {}
        for item, rank in pairs(ranks) do
            local name = itemLabel(context, item)
            local score = 1
            if hasQuery then
                if useFuzzy then
                    score = goalMod.scoreSearchMatch(normQuery or rawQuery, name, item) or 0
                else
                    local nl, il = name:lower(), item:lower()
                    if nl == lowerQ or il == lowerQ then
                        score = 100
                    elseif nl:find(lowerQ, 1, true) or il:find(lowerQ, 1, true) then
                        score = 60
                    else
                        score = 0
                    end
                end
            end
            if score > 0 then
                matches[#matches + 1] = {
                    id = item, label = name, rank = rank, score = score,
                }
            end
        end
        table.sort(matches, function(a, b)
            if a.score ~= b.score then return a.score > b.score end
            if a.rank ~= b.rank then return a.rank > b.rank end
            return a.label < b.label or (a.label == b.label and a.id < b.id)
        end)
        local baseCounts = {}
        for _, m in ipairs(matches) do
            baseCounts[m.label] = (baseCounts[m.label] or 0) + 1
        end
        for _, m in ipairs(matches) do
            if (baseCounts[m.label] or 0) > 1 then
                m.label = m.label .. " · " .. m.id
            end
        end
        ui.candidateCache = {
            snapshot = snapshot,
            ranks = ranks,
            campId = ui.goalCampId,
            query = rawQuery,
            goalListVersion = rt.goalListVersion,
            language = lang,
            matches = matches,
        }
    end
    local perPage = 4
    local total = #matches
    local pages = math.max(1, math.ceil(total / perPage))
    local p = math.max(1, math.min(tonumber(page) or 1, pages))
    local firstIdx = (p - 1) * perPage + 1
    local lastIdx = math.min(p * perPage, total)
    local out = {}
    local matStock = availableMaterial or (snapshot and planner.materialStock(snapshot, goalList))
    for i = firstIdx, lastIdx do
        local m = matches[i]
        local item = m.id
        local liveStock = goalLoaded and goalMod.campStock(snapshot, ui.goalCampId, item)
            or ((snapshot and snapshot.stock and snapshot.stock[item]) or 0)
        local liveHasRecipe = (snapshot and snapshot.recipeAvailability and snapshot.recipeAvailability[item] ~= nil)
            or (snapshot and snapshot.recipesByOutput and snapshot.recipesByOutput[item] ~= nil) or false
        local pend = goalLoaded and goalMod.campPending(snapshot, ui.goalCampId, item)
            or ((snapshot and snapshot.pending and snapshot.pending[item]) or 0)
        local status, reason = candidateStatus(item, matStock, nil, nil, context.currentCamp, ranchSupply)
        local matchedRow = rowByItem and rowByItem[item]
        if matchedRow and matchedRow.productionStatus then
            status = matchedRow.productionStatus
            reason = matchedRow.exception and matchedRow.exception.message or reason
        end
        out[#out + 1] = {
            id = item,
            label = m.label,
            stock = liveStock,
            hasRecipe = liveHasRecipe,
            status = status,
            reason = reason,
            pending = pend,
        }
    end
    return out, p, pages, total
end

local function formatStrengthCompact(val)
    local n = tonumber(val) or 0
    if n >= 10000 then
        return ("%dk"):format(math.floor(n / 1000 + 0.5))
    elseif n >= 1000 then
        return ("%.1fk"):format(n / 1000)
    end
    return tostring(math.floor(n + 0.5))
end

local function buildDispatchedPals(context, en)
    local out, seen = {}, {}
    if snapshot and type(snapshot.expeditions) == "table" then
        for _, e in ipairs(snapshot.expeditions) do
            if #out >= 4 then break end
            if e.state == 2 or e.state == 3 then
                local count = tonumber(e.assignedCount) or 0
                if count <= 0 and type(e.assignedPals) == "table" then
                    count = #e.assignedPals
                end
                local nameText
                if e.state == 3 then
                    if count > 0 then
                        nameText = (en and "Exp. Done (%d)" or "远征完成 (%d只)"):format(count)
                    else
                        nameText = en and "Exp. Done" or "远征完成"
                    end
                else
                    if count > 0 then
                        nameText = (en and "Expedition (%d)" or "远征队 (%d只)"):format(count)
                    else
                        nameText = en and "Expedition" or "远征队"
                    end
                end
                local missionName = (e.targetMissionId and game.missionLabel and game.missionLabel(context, e.targetMissionId))
                    or e.targetMissionId or (en and "Expedition" or "远征")
                local previewSuffix = nil
                if type(e.assignedPals) == "table" and #e.assignedPals > 0 then
                    local firstRaw = type(e.assignedPals[1]) == "table" and e.assignedPals[1].name or e.assignedPals[1]
                    if type(firstRaw) == "string" and firstRaw ~= "" then
                        local firstName = (not en and getBaselinePalName(firstRaw)) or firstRaw
                        if count > 1 or #e.assignedPals > 1 then
                            previewSuffix = en and (firstName .. " +") or (firstName .. "等")
                        else
                            previewSuffix = firstName
                        end
                    end
                end
                if not previewSuffix and (tonumber(e.totalStrength) or 0) > 0 then
                    previewSuffix = (en and "PWR %s" or "战力%s"):format(formatStrengthCompact(e.totalStrength))
                end
                local targetText = previewSuffix and (missionName .. " · " .. previewSuffix) or missionName
                local stateText
                if e.state == 3 then
                    stateText = en and "Claim at station" or "待领奖 (回所领)"
                elseif type(e.remainSeconds) == "number" then
                    local mins = math.max(1, math.ceil(e.remainSeconds / 60))
                    if type(e.progress) == "number" then
                        local pct = math.max(0, math.min(100, math.floor(e.progress * 100 + 0.5)))
                        stateText = en and ("%dm · %d%%"):format(mins, pct) or ("剩 %d分 · %d%%"):format(mins, pct)
                    else
                        stateText = en and ("%dm"):format(mins) or ("剩 %d分"):format(mins)
                    end
                else
                    stateText = en and "Active" or "远征中"
                end
                out[#out + 1] = {
                    name = nameText,
                    target = targetText,
                    suitLabel = en and "Expedition" or "远征",
                    rank = nil,
                    sanity = nil,
                    stateLabel = stateText,
                    kind = "expedition",
                    expState = e.state,
                    assignedCount = count,
                    remainSeconds = e.remainSeconds,
                    progress = e.progress,
                }
            end
        end
    end
    local palLookup = {}
    if workforceSnapshot and workforceSnapshot.camps then
        for _, workers in pairs(workforceSnapshot.camps) do
            for _, pal in ipairs(workers) do
                if pal.instKey then palLookup[pal.instKey] = pal end
            end
        end
    end
    local function kindActiveLabel(kind)
        if kind == "gather" then return en and "Gathering" or "采集中" end
        if kind == "farm" then return en and "Farming" or "农作中" end
        if kind == "ranch" then return en and "Ranching" or "牧场中" end
        if kind == "power" then return en and "Powering" or "发电中" end
        return en and "Working" or "工作中"
    end
    local function stateStr(pal, kind)
        if not pal then return kindActiveLabel(kind) end
        if pal.dead then return en and "Incap" or "濒死" end
        if pal.sick == true or (type(pal.sickType) == "number" and pal.sickType > 0) then return en and "Sick" or "生病" end
        if pal.sanity and pal.sanity < 50 then return en and "Low SAN" or "低SAN" end
        if pal.sleeping and not pal.nocturnal then return en and "Sleeping" or "睡眠中" end
        return kindActiveLabel(kind)
    end
    local managedKeys = {}
    for k in pairs(modManagedPals) do managedKeys[#managedKeys + 1] = k end
    table.sort(managedKeys)
    for _, instKey in ipairs(managedKeys) do
        if #out >= 4 then break end
        local entry = modManagedPals[instKey]
        local pal = palLookup[instKey]
        local rank = (pal and pal.suitabilities and entry.suit and pal.suitabilities[entry.suit]) or entry.rank or 1
        local sName = suitabilityLabel(entry.suit, en) or (en and "Work" or "作业")
        local targetText
        if entry.kind == "gather" or entry.kind == "farm" or entry.kind == "ranch" then
            local matLabel = entry.productItem and itemLabel(context, entry.productItem)
                or (entry.stationMasterId and game.stationLabel and game.stationLabel(context, entry.stationMasterId))
                or entry.stationMasterId
                or (entry.kind == "farm" and (en and "Plantation" or "农田")
                    or (entry.kind == "ranch" and (en and "Ranch" or "牧场")
                    or (en and "Gathering Pit" or "采集点")))
            local prefix = entry.kind == "farm" and (en and "Farm · %s" or "农作 · %s")
                or (entry.kind == "ranch" and (en and "Ranch · %s" or "牧场 · %s")
                or (en and "Gather · %s" or "采集 · %s"))
            targetText = prefix:format(matLabel)
        elseif entry.kind == "power" then
            local genLabel = (entry.stationMasterId and game.stationLabel and game.stationLabel(context, entry.stationMasterId))
                or entry.stationMasterId or (en and "Power Generator" or "发电机")
            targetText = (en and "Power · %s" or "发电 · %s"):format(genLabel)
        else
            local st = entry.stationId and snapshot and snapshot.stationIds and snapshot.stationIds[entry.stationId]
            local queueItem = st and st.queueItem
            if queueItem then
                targetText = itemLabel(context, queueItem)
            elseif entry.stationMasterId and game.stationLabel then
                targetText = game.stationLabel(context, entry.stationMasterId)
            else
                targetText = entry.stationMasterId or (en and "Station" or "设备")
            end
        end
        seen[instKey] = true
        local dispName
        if pal then
            dispName = palDisplayName(context, pal, entry.characterId or entry.palName or instKey:sub(1, 8))
        elseif entry.characterId then
            dispName = palDisplayName(context, nil, entry.characterId)
        else
            dispName = palDisplayName(context, nil, entry.palName or instKey:sub(1, 8))
        end
        out[#out + 1] = {
            name = dispName,
            target = targetText,
            suitLabel = sName,
            rank = rank,
            sanity = pal and pal.sanity and math.floor(pal.sanity + 0.5) or 100,
            stateLabel = stateStr(pal, entry.kind),
            kind = entry.kind or "craft",
        }
    end
    if #out < 4 and snapshot and snapshot.stations then
        for _, st in ipairs(snapshot.stations) do
            if #out >= 4 then break end
            if not st.idle and (st.queueCount or 0) > 0 and type(st.assignedPalIds) == "table" then
                for pid in pairs(st.assignedPalIds) do
                    if #out >= 4 then break end
                    if not seen[pid] then
                        local pal = palLookup[pid]
                        if pal then
                            seen[pid] = true
                            local suit = st.workSuitability or pal.currentSuitability
                            local sName = suitabilityLabel(suit, en) or (en and "Work" or "作业")
                            local rank = (pal.suitabilities and suit and pal.suitabilities[suit]) or 1
                            local itemText = st.queueItem and itemLabel(context, st.queueItem)
                                or (st.masterId and game.stationLabel and game.stationLabel(context, st.masterId))
                                or st.masterId or (en and "Crafting" or "生产")
                            out[#out + 1] = {
                                name = palDisplayName(context, pal, pid:sub(1, 8)),
                                target = itemText,
                                suitLabel = sName,
                                rank = rank,
                                sanity = pal.sanity and math.floor(pal.sanity + 0.5) or 100,
                                stateLabel = stateStr(pal, "craft"),
                                kind = "craft",
                            }
                        end
                    end
                end
            end
        end
    end
    return out
end

local function buildExpeditionSummary(context, en)
    local exps = snapshot and snapshot.expeditions
    if type(exps) ~= "table" or #exps == 0 then return nil, nil end
    local ready, running, reward, minRemain = 0, 0, 0, nil
    local runningPals, singleRunning, singleReward = 0, nil, nil
    for _, e in ipairs(exps) do
        if e.state == 3 then
            reward = reward + 1
            singleReward = e
        elseif e.state == 2 then
            running = running + 1
            singleRunning = e
            local cnt = tonumber(e.assignedCount) or (type(e.assignedPals) == "table" and #e.assignedPals or 0)
            runningPals = runningPals + cnt
            if type(e.remainSeconds) == "number" and e.remainSeconds >= 0 then
                if not minRemain or e.remainSeconds < minRemain then minRemain = e.remainSeconds end
            end
        elseif e.state == 1 then
            ready = ready + 1
        end
    end
    local function missionText(e)
        if not e or not e.targetMissionId then return nil end
        return (game.missionLabel and game.missionLabel(context, e.targetMissionId)) or e.targetMissionId
    end
    local parts = {}
    if reward > 0 then
        local mName = reward == 1 and missionText(singleReward) or nil
        if mName then
            parts[#parts + 1] = (en and "%s ready to claim" or "%s 待到远征所领奖"):format(mName)
        else
            parts[#parts + 1] = (en and "%d to claim at station" or "%d 请到远征所领奖"):format(reward)
        end
    end
    if running > 0 then
        local mins = minRemain and math.max(1, math.ceil(minRemain / 60)) or nil
        local mName = running == 1 and missionText(singleRunning) or nil
        if mName then
            local meta = {}
            if runningPals > 0 then
                meta[#meta + 1] = (en and "%d Pals" or "%d只"):format(runningPals)
            end
            if mins then
                meta[#meta + 1] = (en and "%dm" or "剩%d分"):format(mins)
            end
            if #meta > 0 then
                parts[#parts + 1] = ("%s (%s)"):format(mName, table.concat(meta, " · "))
            else
                parts[#parts + 1] = (en and "%s (active)" or "%s (远征中)"):format(mName)
            end
        elseif mins and runningPals > 0 then
            parts[#parts + 1] = (en and "%d active (%d Pals · %dm)" or "%d 远征中(%d只 · 约%d分)"):format(running, runningPals, mins)
        elseif mins then
            parts[#parts + 1] = (en and "%d active (%dm)" or "%d 远征中(约%d分)"):format(running, mins)
        elseif runningPals > 0 then
            parts[#parts + 1] = (en and "%d active (%d Pals)" or "%d 远征中(%d只)"):format(running, runningPals)
        else
            parts[#parts + 1] = (en and "%d active" or "%d 远征中"):format(running)
        end
    end
    if ready > 0 then parts[#parts + 1] = (en and "%d idle" or "%d 空闲"):format(ready) end
    if #parts == 0 then return nil, nil end
    local actionKind = ready > 0 and "start" or nil
    return (en and "Expedition: " or "远征：") .. table.concat(parts, " / "), actionKind
end

local function describeResourceSupport(context, itemId, en)
    local pits, activePits, pitSuitId = 0, 0, nil
    for _, g in ipairs((snapshot and snapshot.gatherers) or {}) do
        if g.productItem == itemId then
            pits = pits + 1
            if not pitSuitId and g.workSuitability then pitSuitId = g.workSuitability end
            if (g.assignedWorkers or 0) > 0 or (g.kind == "farm" and g.cropState == 3) then activePits = activePits + 1 end
        end
    end
    for _, r in ipairs((snapshot and snapshot.ranches) or {}) do
        if r.producedItems and r.producedItems[itemId] then
            pits = pits + 1
            if not pitSuitId then pitSuitId = 13 end
            if (r.assignedWorkers or 0) > 0 then activePits = activePits + 1 end
        end
    end
    local pitText
    if pits > 0 then
        if activePits > 0 then
            pitText = en and ("Local gathering pit found (%d/%d active); Pals are harvesting."):format(activePits, pits)
                or ("基地已有对应采集点（%d/%d 运行中），系统正在派帕鲁持续补采。"):format(activePits, pits)
        else
            pitText = en and ("Local gathering pit found (%d idle); Pal auto-dispatch will assign idle workers."):format(pits)
                or ("基地已有 %d 个对应采集点（当前空闲），开启帕鲁自动调度后会自动派闲置帕鲁采集。"):format(pits)
        end
    else
        pitText = en and "No local gathering pit produces this raw material in your bases."
            or "当前所有据点均未建造可产出该原料的采集/采矿设施。"
    end
    local exps = snapshot and snapshot.expeditions
    local expText, expStepHint
    if type(exps) ~= "table" or #exps == 0 then
        expText = en and "Auto-expedition skipped: no Pal Expedition Station built in your bases."
            or "未自动派远征原因：当前据点未建造帕鲁远征所。"
        expStepHint = en and "Build a Pal Expedition Station and unlock its destinations, or harvest/farm this material manually."
            or "建造帕鲁远征所并解锁对应目的地，或直接手动采集/讨伐获取。"
    else
        local ready, running, reward, minRemain = 0, 0, 0, nil
        local totalMissions, matchedMission, lockedMatched = 0, nil, false
        for _, e in ipairs(exps) do
            if e.state == 3 then
                reward = reward + 1
            elseif e.state == 2 then
                running = running + 1
                if type(e.remainSeconds) == "number" and e.remainSeconds > 0 then
                    if not minRemain or e.remainSeconds < minRemain then minRemain = e.remainSeconds end
                end
            elseif e.state == 1 then
                ready = ready + 1
            end
            if type(e.missions) == "table" and #e.missions > 0 then
                for _, m in ipairs(e.missions) do
                    local dropsItem = false
                    if itemId then
                        if type(m.rewards) == "table" and m.rewards[itemId] then
                            dropsItem = true
                        elseif type(m.rewardList) == "table" then
                            for _, rid in ipairs(m.rewardList) do
                                if rid == itemId then dropsItem = true; break end
                            end
                        end
                    end
                    if m.enabled ~= false then
                        totalMissions = totalMissions + 1
                        if dropsItem and not matchedMission then
                            matchedMission = m.id or m.missionId or true
                        end
                    elseif dropsItem then
                        lockedMatched = true
                    end
                end
            end
        end
        local itemStr = itemId and itemLabel(context, itemId) or (en and "this material" or "该材料")
        if lockedMatched and not matchedMission then
            expText = (en and "Auto-expedition skipped: an expedition destination drops %s, but it is still locked (unlock it first)."
                or "未自动派远征原因：存在可产出「%s」的远征目的地，但该目的地尚未解锁，系统无法自动派遣。"):format(itemStr)
            expStepHint = (en and "Unlock the required expedition destination first, or gather/farm %s manually."
                or "请先解锁产出「%s」的远征目的地，或直接手动采集/讨伐获取。"):format(itemStr)
        elseif totalMissions > 0 and not matchedMission then
            expText = (en and "Auto-expedition skipped: none of the %d unlocked expedition destinations drop %s (destination not unlocked yet, or not obtainable via expedition)."
                or "未自动派远征原因：当前已解锁的 %d 个远征目的地奖励中均不含「%s」（可能未解锁对应目的地，或该材料无法通过远征产出）。"):format(totalMissions, itemStr)
            expStepHint = (en and "Unlock a higher-tier expedition destination that drops %s, or gather/farm it manually."
                or "请先解锁可产出「%s」的远征目的地，或直接手动采集/讨伐获取。"):format(itemStr)
        elseif reward > 0 then
            expText = en and "Auto-expedition skipped: an expedition has finished and awaits reward collection at the vanilla Expedition Station."
                or "未自动派远征原因：远征所已有完成任务待领奖，需先前往原版远征所领奖后才能派下一轮。"
            expStepHint = en and "Claim the completed expedition reward at the vanilla station first, then keep Auto-Expedition ON."
                or "请先前往原版远征所领取奖励，领完后保持「远征自动：开」即可自动派发。"
        elseif running > 0 then
            local remStr = minRemain
                and ((en and " (~%dm left)" or "（约剩 %d 分钟）"):format(math.max(1, math.ceil(minRemain / 60))))
                or ""
            expText = (en and "Auto-expedition skipped: your Expedition Station is currently busy on another mission%s; it cannot launch a new one until that finishes and rewards are claimed."
                or "未自动派远征原因：远征所正在执行其他远征任务%s，需等当前任务结束并领奖后才能自动派遣。"):format(remStr)
            expStepHint = en and "Wait for the active expedition to finish and claim rewards, or gather this material manually if urgent."
                or "等待当前远征结束并到远征所领奖；若急需该材料，也可先手动采集/讨伐。"
        elseif not cfg.experimentalAutoExpedition then
            expText = matchedMission
                and (en and "Auto-expedition skipped: a matching unlocked destination exists, but Auto-Expedition is OFF."
                    or "未自动派远征原因：已解锁目的地可产出该材料，但右侧「远征自动」开关当前为关闭状态。")
                or (en and "Auto-expedition skipped: Auto-Expedition toggle is OFF."
                    or "未自动派远征原因：右侧「远征自动」开关处于关闭状态，开启后才会按缺料自动派遣。")
            expStepHint = en and "Turn ON 'Auto-Exp: ON' on the right panel (or click 'Run Expedition') to dispatch."
                or "开启右侧「远征自动：开」（或点击「立即派远征」）即可自动尝试派遣。"
        elseif not automation then
            expText = en and "Auto-expedition skipped: automation is currently paused."
                or "未自动派远征原因：自动运行当前已暂停，恢复运行后系统会自动尝试派遣。"
            expStepHint = en and "Click 'Resume' at the top right to start automatic expedition dispatch."
                or "点击上方「继续运行」即可触发自动远征派遣。"
        elseif totalMissions == 0 then
            expText = en and "Auto-expedition skipped: unlocked expedition destinations have not been read yet (approach or open the Expedition Station UI once)."
                or "未自动派远征原因：未能读取到已解锁的远征目的地列表（请靠近或打开一次远征所界面后再试）。"
            expStepHint = en and "Approach or open your Expedition Station once, then click 'Re-plan & Retry'."
                or "靠近或打开一次原版远征所界面以刷新任务列表，再点击「立即重规划并重试」。"
        elseif rt.lastExpeditionError and rt.lastExpeditionError ~= "" then
            expText = (en and "Auto-expedition skipped: last native launch was rejected (%s; e.g. insufficient team firepower or not at expedition base)."
                or "未自动派远征原因：上次自动派遣未通过原版校验（%s；常见原因：队伍战力不足或不在远征所据点）。"):format(rt.lastExpeditionError)
            expStepHint = en and "Check Palbox firepower for the expedition or visit the expedition base, then click 'Re-plan & Retry'."
                or "检查远征可用帕鲁战力或回到远征所据点后，点击「立即重规划并重试」。"
        else
            expText = en and "A matching unlocked expedition destination is available and will be attempted on the next dispatch tick."
                or "已匹配到可产出该材料的远征目的地，将在下一轮调度或点击「立即重规划并重试」时尝试派遣。"
            expStepHint = en and "Click 'Re-plan & Retry' to trigger expedition dispatch immediately."
                or "点击下方「立即重规划并重试」立即触发远征派遣尝试。"
        end
    end
    return pitText, expText, pits > 0, pitSuitId, expStepHint
end

local function suitabilityHint(suitId, en)
    local name = suitabilityLabel(suitId, en)
    if name then
        return en and ("Assign a Pal with [%s] suitability to this base."):format(name)
            or ("请安排具备【%s】适应性的帕鲁驻场。"):format(name)
    end
    return en and "Assign a Pal with the required work suitability to this base."
        or "请安排具备对应工作适应性的帕鲁驻场。"
end

local function buildTraceForCode(context, code, itemId, campId, rawMsg, row, en, extra)
    local itemStr = itemId and itemLabel(context, itemId) or (en and "Unknown item" or "未知物品")
    local campStr = (campId and campId ~= "*") and safeCampLabel(snapshot, campId) or (en and "Any camp" or "全局据点")
    local stationId = extra and extra.station or nil
    local effectiveCampId = (campId and campId ~= "*") and campId or nil
    local suitId = resolveSuitability(extra and extra.suitability, stationId, itemId)
    local orderSummary
    if row then
        orderSummary = (en and "Goal: %s | Camp: %s | Stock: %d / Target: %d (In-flight: +%d)"
            or "异常目标：%s ｜ 目标据点：%s ｜ 当前库存：%d / 目标：%d（在产：+%d）"):format(
            row.itemLabel or itemStr, row.campLabel or campStr,
            tonumber(row.current) or 0, tonumber(row.target) or 0, tonumber(row.pending) or 0)
    else
        orderSummary = (en and "Item: %s | Camp: %s | Status: %s"
            or "涉及物品：%s ｜ 所在据点：%s ｜ 当前状态：%s"):format(itemStr, campStr, tostring(rawMsg or code))
    end

    local function finalizeTrace(causeText, stepList, suggestionText)
        local finalSteps = {}
        local seenStep = {}
        for _, s in ipairs(stepList or {}) do
            if #finalSteps >= 4 then break end
            if type(s) == "string" and s ~= "" and not seenStep[s] then
                seenStep[s] = true
                finalSteps[#finalSteps + 1] = s
            end
        end
        if #finalSteps < 4 and workforceLoaded and workforce.buildCapacityRecommendations then
            local okRec, rec = pcall(workforce.buildCapacityRecommendations, snapshot, workforceSnapshot, {
                code = code,
                itemId = itemId,
                itemLabel = itemStr,
                campId = effectiveCampId,
                suitId = suitId,
                lang = cfg.language,
            })
            if okRec and type(rec) == "table" and type(rec.lines) == "table" then
                for _, line in ipairs(rec.lines) do
                    if #finalSteps >= 4 then break end
                    if type(line) == "string" and line ~= "" and not seenStep[line] then
                        seenStep[line] = true
                        finalSteps[#finalSteps + 1] = line
                    end
                end
            end
        end
        local finalCause = causeText or ""
        if snapshot and not snapshot.incomplete and planner.simulateGoal and code ~= "blocked" then
            local goalObj = nil
            local targetGoalId = (row and row.id) or (extra and extra.goalId) or nil
            if targetGoalId and type(goalList) == "table" then
                for _, g in ipairs(goalList) do
                    if g.id == targetGoalId then goalObj = g; break end
                end
            end
            if not goalObj and extra and extra.goal and type(goalList) == "table" then
                for _, g in ipairs(goalList) do
                    if g.itemId == extra.goal and g.enabled ~= false then goalObj = g; break end
                end
            end
            if not goalObj and row and row.itemId and row.target then
                goalObj = row
            end
            if goalObj then
                local simOpts = (extra and extra.simOpts) or buildSimOptions(context, snapshot)
                local okSim, simRes = pcall(planner.simulateGoal, snapshot, goalObj, simOpts)
                if okSim and type(simRes) == "table" and type(simRes.bottlenecks) == "table" and #simRes.bottlenecks > 0 then
                    local b = simRes.bottlenecks[1]
                    if type(b) == "table" and b.kind and b.kind ~= "syncing" then
                        local bLang = cfg.language or (en and "en-US" or "zh-CN")
                        local bItem = b.item and itemLabel(context, b.item) or nil
                        local bSuit = nil
                        if b.suitability then
                            if workforceLoaded and workforce.suitabilityName then
                                bSuit = workforce.suitabilityName(b.suitability, bLang)
                            else
                                bSuit = suitabilityLabel(b.suitability, en)
                            end
                        end
                        local bMissing = (type(b.missing) == "number" and b.missing > 0) and math.ceil(b.missing) or nil
                        local kindText
                        if b.kind == "raw_material" then
                            kindText = en and "Raw material short" or "缺基础原料"
                        elseif b.kind == "external_conflict" then
                            kindText = en and "Station in external use" or "设备外部占用中"
                        elseif b.kind == "missing_station" then
                            kindText = en and "No compatible station" or "缺兼容设备"
                        elseif b.kind == "missing_recipe" then
                            kindText = en and "Recipe locked" or "配方未解锁"
                        elseif b.kind == "disabled_station" then
                            kindText = en and "Station disabled" or "设备已禁用"
                        elseif b.kind == "energy" then
                            kindText = en and "Waiting for power" or "等待供电"
                        elseif b.kind == "cycle" then
                            kindText = en and "Recipe cycle" or "配方循环"
                        elseif b.kind == "budget" then
                            kindText = en and "Dependency chain too deep" or "配方链过深"
                        end
                        if kindText then
                            local parts = { kindText }
                            if bItem and bItem ~= "" then
                                parts[#parts + 1] = bMissing and ("%s ×%d"):format(bItem, bMissing) or bItem
                            end
                            if bSuit and bSuit ~= "" then
                                parts[#parts + 1] = bSuit
                            end
                            local bHint = table.concat(parts, " · ")
                            if not finalCause:find(bHint, 1, true) then
                                local prefix = en and "\nTop bottleneck: " or "\n首要瓶颈："
                                finalCause = finalCause .. prefix .. bHint
                            end
                        end
                    end
                end
            end
        end
        if dashboard and dashboard.recentSelfHealSummary and type(selfHealLog) == "table" and #selfHealLog > 0 then
            local okHeal, healSummary = pcall(dashboard.recentSelfHealSummary, selfHealLog, {
                item = itemId,
                station = stationId,
                camp = effectiveCampId,
            }, 2, cfg.language)
            if not (okHeal and type(healSummary) == "string" and healSummary ~= "") then
                healSummary = nil
            end
            if not healSummary and code == "energy" and effectiveCampId then
                local powerEvents = {}
                for _, ev in ipairs(selfHealLog) do
                    if type(ev) == "table" and ev.kind == "power_emergency" and ev.camp == effectiveCampId then
                        powerEvents[#powerEvents + 1] = ev
                    end
                end
                if #powerEvents > 0 then
                    local okPow, powSum = pcall(dashboard.recentSelfHealSummary, powerEvents, { camp = effectiveCampId }, 2, cfg.language)
                    if okPow and type(powSum) == "string" and powSum ~= "" then
                        healSummary = powSum
                    end
                end
            end
            if healSummary then
                local prefix = en and "\nRecent self-heal: " or "\n最近自愈记录："
                finalCause = finalCause .. prefix .. healSummary
            end
        end
        return orderSummary, finalCause, finalSteps, suggestionText
    end

    if code == "material" then
        local pitText, expText, hasPit, pitSuitId, expStepHint = describeResourceSupport(context, itemId, en)
        local gatherSuit = pitSuitId or suitId
        local gatherSuitName = suitabilityLabel(gatherSuit, en)
        local cause = (en and "Missing raw material: %s (%s).\n%s\n%s"
            or "缺少上游原材料：%s（%s）。\n%s\n%s"):format(itemStr, tostring(rawMsg or "库存不足"), pitText, expText)
        local step1
        if hasPit then
            if gatherSuitName then
                step1 = en and ("Keep Pal Auto ON and assign an idle Pal with [%s] suitability to this base."):format(gatherSuitName)
                    or ("保持「帕鲁调度：开」，并安排具备【%s】适应性的闲置帕鲁驻场采集。"):format(gatherSuitName)
            else
                step1 = en and "Keep Pal Auto ON so idle workers automatically fill the gathering pit."
                    or "保持右侧「帕鲁调度：开」，系统会自动派闲置采集/采矿帕鲁补齐原料。"
            end
        else
            step1 = en and ("Build a gathering pit for %s in any guild base, or harvest it directly."):format(itemStr)
                or ("在任意据点建造可产出「%s」的采集/采矿设施，或直接采集补充库存。"):format(itemStr)
        end
        local steps = hasPit and {
            step1,
            en and "Check if the gathering pit is reachable and has free worker slots."
                or "若长时间无产出，检查对应采集点路径是否被阻挡或工作位已满。",
            en and "Click 'Re-plan & Retry' once raw stock starts arriving."
                or "原料入库后系统会自动继续下单，也可点击下方「立即重规划并重试」。",
        } or {
            expStepHint or step1,
            step1,
            en and "Click 'Re-plan & Retry' after replenishing stock."
                or "补充库存或领取远征奖励后，点击「立即重规划并重试」。",
        }
        return finalizeTrace(cause, steps, (not hasPit and expStepHint) or step1)
    elseif code == "delivery_stall" then
        local detailSuffix = (type(rawMsg) == "string" and rawMsg ~= "") and ("（" .. rawMsg .. "）") or ""
        local detailSuffixEn = (type(rawMsg) == "string" and rawMsg ~= "") and (" (" .. rawMsg .. ")") or ""
        local cause = en
            and ("The finished item is still in the production station and has not reached base storage" .. detailSuffixEn .. ".")
            or ("成品仍留在生产设备，尚未进入对应据点的箱子" .. detailSuffix .. "。")
        local step = (en and "At %s, check that a chest accepts the item and has free slots (or a Pal can carry it)."
            or "检查 %s 是否有空余且允许收纳该物品的箱子，或搬运帕鲁是否可到达。"):format(campStr)
        local manual = en and "To take over, move the output from the station to a chest in the same base."
            or "需要接管时，将该设备的成品取出并放入同一据点的箱子。"
        return finalizeTrace(cause, { step, manual }, step)
    elseif code == "stall" then
        local hint = suitabilityHint(suitId, en)
        local cause = (en and "Active order made zero progress for over 90 seconds (%s). Usually caused by no matching Pal stationed, blocked pathing, low SAN/hungry Pal, or unpowered electric station."
            or "进行中的生产订单已连续 90 秒以上进度无变化（%s）。常见原因：据点缺少对应适应性帕鲁、帕鲁卡路径、电力不足或帕鲁饥饿/低 SAN。"):format(tostring(rawMsg or ""))
        local steps = {
            hint,
            en and "Verify the station is powered, unobstructed, and Pal Auto-Dispatch is ON."
                or "确认生产设备未被建筑阻挡、发电正常，且右侧「帕鲁调度：开」。",
            en and "Click 'Re-plan & Retry' to trigger a fresh scan and Pal auto-dispatch."
                or "处理后点击「立即重规划并重试」，立即重新扫描并触发帕鲁自动调度。",
        }
        return finalizeTrace(cause, steps, hint)
    elseif code == "workforce" or code == "suitability" or code == "pal" then
        local hint = suitabilityHint(suitId, en)
        local cause = (en and "No available Pal with the required work suitability at %s (%s)."
            or "据点 %s 缺少可用的对应适应性帕鲁（%s）。"):format(campStr, tostring(rawMsg or code))
        local steps = {
            hint,
            en and "Keep Pal Auto-Dispatch ON and click 'Re-plan & Retry'."
                or "确认右侧「帕鲁调度：开」，然后点击「立即重规划并重试」。",
        }
        return finalizeTrace(cause, steps, hint)
    elseif code == "path" then
        local sName = suitabilityLabel(suitId, en)
        local cause = en and "Pals cannot reach the target facility (blocked pathing)."
            or "帕鲁无法接近目标设施（路径受阻）。"
        local step1 = en and "Clear obstacles around the facility so Pals can walk to it freely."
            or "清理目标设施周边遮挡物，确保帕鲁能够正常通行。"
        local step2 = sName
            and (en and ("Ensure a Pal with [%s] suitability is stationed at this base, then click 'Re-plan & Retry'."):format(sName)
                or ("确认据点内有具备【%s】适应性的帕鲁驻场，然后点击「立即重规划并重试」。"):format(sName))
            or (en and "Click 'Re-plan & Retry' once the path is clear."
                or "通道畅通后点击「立即重规划并重试」。")
        return finalizeTrace(cause, { step1, step2 }, step1)
    elseif code == "access" then
        local cause = (en and "Vanilla safety gate requires being inside the production/destination base (%s) before placing orders or moving items."
            or "为遵循原版安全校验，下单或调拨需要角色位于目标生产据点（%s）范围内，当前角色不在该据点内。"):format(campStr)
        local step1 = (en and "Fast-travel to base '%s' so the controller can submit the order safely."
            or "传送回据点「%s」，系统将在进入范围后自动继续下单或调拨。"):format(campStr)
        local steps = {
            step1,
            en and "Click 'Re-plan & Retry' after arriving to submit immediately."
                or "抵达据点后可等待自动扫描，或点击「立即重规划并重试」立即提交。",
        }
        return finalizeTrace(cause, steps, step1)
    elseif code == "energy" then
        local cause = en and "Target crafting or gathering station reports insufficient power (Energy Waiting)."
            or "目标生产/采集设备处于「电力不足」等待状态，原版引擎拒绝启动生产。"
        local step1 = en and "Assign a Pal with [Generating Electricity] suitability to your Power Generator or add another generator."
            or "请安排具备【发电】适应性的帕鲁驻场为发电机供电，或补充发电机。"
        local steps = {
            step1,
            en and "Click 'Re-plan & Retry' once power is restored."
                or "电力恢复后点击「立即重规划并重试」立即恢复下单。",
        }
        return finalizeTrace(cause, steps, step1)
    elseif code == "technology" then
        local cause = (en and "The recipe for %s is locked by Technology." or "「%s」的配方科技尚未解锁。"):format(itemStr)
        local step1 = en and "Unlock the recipe in Technology. The saved goal will resume automatically."
            or "在科技树解锁对应配方。系统会自动重新评估保留的目标。"
        return finalizeTrace(cause, { step1 }, step1)
    elseif code == "station" or code == "recipe" then
        local cause = (en and "No unlocked/built station in guild bases can craft %s (%s)."
            or "当前公会据点中没有已建成且解锁对应配方的生产设备来制造「%s」（%s）。"):format(itemStr, tostring(rawMsg or ""))
        local step1 = en and "Unlock the recipe in Technology and build the required crafting bench/furnace."
            or "确认已在科技树解锁该配方，并在据点建造对应的作业台/熔炉/流水线。"
        local steps = {
            step1,
            en and "Click 'Re-plan & Retry' to refresh unlocked recipes immediately."
                or "建造完成后点击「立即重规划并重试」刷新配方缓存并重新派单。",
        }
        return finalizeTrace(cause, steps, step1)
    elseif code == "external_conflict" then
        local langKey = en and "en-US" or "zh-CN"
        local cause = i18nLoaded and i18n.t(langKey, "external_conflict_cause")
            or (en and "Player or another MOD modified or occupied this station; auto-yielding and routing to alternate stations without cancelling external orders."
                or "检测到玩家或其他 MOD 正在使用或修改该设备队列，总控已自动避让并改派其他空闲设备，绝不取消外部订单。")
        local step1 = i18nLoaded and i18n.t(langKey, "external_conflict_step1")
            or (en and "Wait for the external order on this station to finish; control resumes automatically after cooldown."
                or "等待玩家或其他 MOD 完成当前设备订单后，冷却结束即自动恢复接管。")
        local step2 = i18nLoaded and i18n.t(langKey, "external_conflict_step2")
            or (en and "Build an additional compatible station in the base if you want parallel automated production."
                or "如需加速并行生产，可在据点增建同型空闲工位供自动总控独立调度。")
        return finalizeTrace(cause, { step1, step2 }, step1)
    elseif code == "blocked" then
        local cause = (en and "An earlier order or transfer was interrupted before confirmation (%s). Automation paused to protect your inventory from duplicate orders."
            or "上一笔订单或据点调拨在确认前中断（%s）。为避免重复下单或物资错账，系统已自动暂停等待核验。"):format(tostring(rawMsg or ""))
        local step1 = en and "Click 'Review pending orders' to inspect unresolved records against your in-game chests and stations."
            or "点击「前往核验订单」打开核验清单，对照游戏内仓库与设备队列核对物资。"
        local steps = {
            step1,
            en and "After confirming in-game, click 'Confirm Takeover' in the review modal (or press Ctrl+Shift+R) to resume."
                or "核对无误后在核验窗口点击「确认接管」（或按 Ctrl+Shift+R）解除锁定并恢复运行。",
        }
        return finalizeTrace(cause, steps, step1)
    end

    local cause = tostring(rawMsg or code or (en and "Execution blocked" or "执行受阻"))
    local step1 = suitId and suitabilityHint(suitId, en)
        or (en and "Inspect the affected station and base inventory."
            or "检查对应据点的生产设备队列与材料库存。")
    local steps = {
        step1,
        en and "Click 'Re-plan & Retry' to clear retry backoff and re-evaluate immediately."
            or "点击下方「立即重规划并重试」清除重试冷却并立即重新评估。",
    }
    return finalizeTrace(cause, steps, step1)
end

local function alertCategoryPrefix(code, en)
    if code == "blocked" then return en and "Review · " or "需核验 · "
    elseif code == "external_conflict" then
        return i18nLoaded and i18n.t(en and "en-US" or "zh-CN", "alert_prefix_yield")
            or (en and "Yield · " or "避让 · ")
    elseif code == "delivery_stall" then return en and "Pickup stalled · " or "待搬运 · "
    elseif code == "stall" then return en and "Stalled · " or "停滞 · "
    elseif code == "energy" then return en and "No Power · " or "缺电 · "
    elseif code == "path" then return en and "Path · " or "路径 · "
    elseif code == "technology" then return en and "Tech · " or "缺科技 · "
    elseif code == "station" or code == "recipe" then return en and "Station · " or "缺设施 · "
    elseif code == "material" then return en and "Material · " or "缺原料 · "
    elseif code == "access" then return en and "Enter Base · " or "需进据点 · "
    elseif code == "workforce" or code == "suitability" or code == "pal" then return en and "Pal · " or "缺帕鲁 · "
    elseif code == "transport" then return en and "Transfer · " or "调拨 · "
    elseif code == "fail" then return en and "Failed · " or "反复失败 · "
    end
    return en and "Alert · " or "异常 · "
end

local function classifyAlertSeverity(code, phase, pending, isAutomation)
    if not code then return nil end
    if code == "covered" or code == "queue" or code == "delivery"
        or code == "recovery" or code == "ready" or code == "prerequisite" then
        return nil
    end
    if phase == "ready" or phase == "prerequisite" or phase == "materials" then
        return nil
    end
    if code == "external_conflict" then
        return "warn"
    end
    if code == "material" then
        if (pending or 0) > 0 then return nil end
        return "warn"
    end
    if code == "access" then
        if isAutomation ~= true or (pending or 0) > 0 then return nil end
        return "warn"
    end
    if code == "blocked" or code == "stall" or code == "delivery_stall" or code == "energy" or code == "path"
        or code == "technology" or code == "station" or code == "recipe" or code == "fail" then
        return "error"
    end
    if (pending or 0) > 0 then return nil end
    return "error"
end

local function buildGoalExceptions(context, evalRows, en, sharedSimOpts)
    local errorList, warnList = {}, {}
    local seen, seenCodeItem = {}, {}
    local needsReview = false
    local function getSimOpts()
        if sharedSimOpts ~= nil then return sharedSimOpts end
        if snapshot and not snapshot.incomplete then
            sharedSimOpts = buildSimOptions(context, snapshot)
        end
        return sharedSimOpts
    end
    local function addExc(key, dedupCode, dedupItem, title, detail, canReview, severity, trace)
        if seen[key] then return end
        local ciKey = dedupCode and (tostring(dedupCode) .. ":" .. tostring(dedupItem or "")) or nil
        if ciKey and seenCodeItem[ciKey] then return end
        local bucket = (severity == "warn") and warnList or errorList
        if #bucket >= 4 then return end
        seen[key] = true
        if ciKey then seenCodeItem[ciKey] = true end
        if canReview then needsReview = true end
        local entry = {
            code = key, title = title, detail = detail,
            canReview = canReview == true, severity = severity or "error",
        }
        if type(trace) == "table" then
            entry.orderSummary = trace.orderSummary
            entry.cause = trace.cause
            entry.steps = trace.steps
            entry.suggestion = trace.suggestion
            entry.itemId = trace.itemId
            entry.campId = trace.campId
            entry.goalId = trace.goalId
        end
        bucket[#bucket + 1] = entry
    end
    if blocked then
        local manualCount, firstManualItem = 0, nil
        for key, rec in pairs(deliveries) do
            if (key == false and (rec.manual or rec.kind == "T"))
                or (key ~= false and rec.kind == "P" and rec.manual) then
                manualCount = manualCount + 1
                if not firstManualItem and rec.item then firstManualItem = rec.item end
            end
        end
        local hasManual = manualCount > 0
        local titleSuffix
        if manualCount == 1 and firstManualItem then
            titleSuffix = itemLabel(context, firstManualItem)
        elseif manualCount > 1 then
            titleSuffix = (en and "%d pending records" or "%d 笔待核验"):format(manualCount)
        else
            titleSuffix = en and "Manual verification required" or "待人工核验"
        end
        local summary, cause, steps, suggestion = buildTraceForCode(context, "blocked", firstManualItem, nil, blocked, nil, en)
        addExc("blocked", "blocked", firstManualItem or "*",
            alertCategoryPrefix("blocked", en) .. titleSuffix,
            blocked, hasManual, "error", {
                orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                itemId = firstManualItem,
            })
    end
    if goalRuntime and goalRuntime.stallDiagnostics then
        local stallKeys = {}
        for item in pairs(goalRuntime.stallDiagnostics) do stallKeys[#stallKeys + 1] = item end
        table.sort(stallKeys)
        for _, item in ipairs(stallKeys) do
            local stDiag = goalRuntime.stallDiagnostics[item]
            local code = stDiag.code
            local itemStr = itemLabel(context, item)
            local campStr = stDiag.camp and safeCampLabel(snapshot, stDiag.camp) or ""
            local detail = en and stDiag.messageEn or stDiag.message or ""
            if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
            local summary, cause, steps, suggestion = buildTraceForCode(
                context, code, item, stDiag.camp, detail, nil, en,
                { station = stDiag.station, suitability = stDiag.suitability })
            addExc(code .. ":" .. item, code, item,
                alertCategoryPrefix(code, en) .. itemStr,
                detail, false, "error", {
                    orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                    itemId = item, campId = stDiag.camp,
                })
        end
    end
    for _, row in ipairs(evalRows or {}) do
        if row.state == "blocked" and row.exception then
            local exc = row.exception
            local code = exc.code or "unknown"
            local sev = classifyAlertSeverity(code, exc.phase, row.pending, automation)
            if sev then
                local excItem = exc.item or row.itemId
                local titleItem = excItem and itemLabel(context, excItem) or (row.itemLabel or row.itemId)
                local title = alertCategoryPrefix(code, en) .. titleItem
                local campStr = (exc.camp and exc.camp ~= "*") and safeCampLabel(snapshot, exc.camp)
                    or ((row.campId and row.campId ~= "*") and (row.campLabel or safeCampLabel(snapshot, row.campId)) or "")
                local detail = exc.message or code
                if exc.item and exc.item ~= row.itemId then
                    detail = detail .. " · " .. (row.itemLabel or itemLabel(context, row.itemId))
                end
                if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
                local summary, cause, steps, suggestion = buildTraceForCode(
                    context, code, excItem, exc.camp or row.campId, detail, row, en,
                    { station = exc.station, suitability = exc.suitability, goalId = row.id, goal = row.itemId, simOpts = getSimOpts() })
                addExc("row:" .. row.id, code, excItem, title, detail, false, sev, {
                    orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                    itemId = excItem, campId = exc.camp or row.campId, goalId = row.id,
                })
            end
        end
    end
    if ui.lastDiagnostic and ui.lastDiagnostic.code then
        local c = ui.lastDiagnostic.code
        local dItem = ui.lastDiagnostic.item
        local dPending = (dItem and snapshot and snapshot.pending and snapshot.pending[dItem]) or 0
        local sev = classifyAlertSeverity(c, ui.lastDiagnostic.phase, dPending, automation)
        if sev then
            local itemStr = dItem and itemLabel(context, dItem) or ""
            local campStr = ui.lastDiagnostic.camp and safeCampLabel(snapshot, ui.lastDiagnostic.camp) or ""
            local detail = ui.lastDiagnostic.message or ""
            if itemStr ~= "" then detail = detail .. " · " .. itemStr end
            if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
            local rowKey = ui.lastDiagnostic.goalId and ("row:" .. ui.lastDiagnostic.goalId) or nil
            if not (rowKey and seen[rowKey]) then
                local summary, cause, steps, suggestion = buildTraceForCode(
                    context, c, dItem, ui.lastDiagnostic.camp, detail, nil, en,
                    { station = ui.lastDiagnostic.station, suitability = ui.lastDiagnostic.suitability,
                      goalId = ui.lastDiagnostic.goalId, goal = ui.lastDiagnostic.goal, simOpts = getSimOpts() })
                local titleSuffix = itemStr ~= "" and itemStr or (ui.lastDiagnostic.message or c)
                addExc("diag:" .. c .. ":" .. tostring(dItem), c, dItem,
                    alertCategoryPrefix(c, en) .. titleSuffix,
                    detail, false, sev, {
                        orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                        itemId = dItem, campId = ui.lastDiagnostic.camp, goalId = ui.lastDiagnostic.goalId,
                    })
            end
        end
    end
    local escalatedMap = {}
    local retryingGoals = {}
    for _, row in ipairs(evalRows or {}) do
        if row.state == "blocked" then retryingGoals[row.id] = true end
    end
    local now = os.time()
    if goalRuntime and goalRuntime.failures then
        for key, rec in pairs(goalRuntime.failures) do
            if rec.escalated and rec.untilTime > now and rec.diagnostic and retryingGoals[rec.diagnostic.goalId] then
                escalatedMap[key] = rec.diagnostic
            end
        end
    end
    if next(escalatedMap) then
        local failKeys = {}
        for key in pairs(escalatedMap) do failKeys[#failKeys + 1] = key end
        table.sort(failKeys)
        for _, key in ipairs(failKeys) do
            local d = escalatedMap[key]
            local itemStr = d.item and itemLabel(context, d.item) or key
            local detail = (d.message or key) .. (d.item and (" · " .. itemStr) or "")
            local summary, cause, steps, suggestion = buildTraceForCode(
                context, d.code or "unknown", d.item, d.camp, detail, nil, en,
                { station = d.station, suitability = d.suitability,
                  goalId = d.goalId, goal = d.goal, simOpts = getSimOpts() })
            addExc("fail:" .. key, "fail", d.item or key,
                alertCategoryPrefix("fail", en) .. itemStr,
                detail, false, "error", {
                    orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                    itemId = d.item, campId = d.camp, goalId = d.goalId,
                })
        end
    end
    local exceptions = {}
    for _, e in ipairs(errorList) do
        if #exceptions >= 4 then break end
        exceptions[#exceptions + 1] = e
    end
    for _, e in ipairs(warnList) do
        if #exceptions >= 4 then break end
        exceptions[#exceptions + 1] = e
    end
    return exceptions, needsReview
end

local function reviewReasonCopy(reasonCode, en)
    if reasonCode == "transfer_unconfirmed" then
        return en and "Cross-base transfer not confirmed" or "跨据点调拨未即时确认",
            en and "Check source/dest chests to confirm whether items moved, then confirm below."
                or "核对来源与目标据点箱子库存是否已转移，确认无误后点击下方解除锁定。"
    elseif reasonCode == "chest_changed" then
        return en and "Base chests changed during order" or "生产期间据点箱子发生变动",
            en and "Check station queue and chest stock for finished items, then confirm below."
                or "核对生产设备队列与据点箱子成品数量，确认无误后点击下方继续。"
    elseif reasonCode == "order_timeout" then
        return en and "Order unconfirmed after 90s" or "订单超 90 秒未在队列或库存中确认",
            en and "Check if the order finished into chests or was canceled, then confirm below."
                or "核对设备是否已完成入箱或被手动取消，确认无误后点击下方继续。"
    elseif reasonCode == "request_unconfirmed" then
        return en and "Production request outcome unknown" or "生产请求结果待核验",
            en and "Check the station queue and base chests before continuing."
                or "核对生产设备队列和据点箱子后再继续。"
    elseif reasonCode == "collect_unconfirmed" then
        return en and "Station output collection mismatch" or "设备成品入箱数量异常",
            en and "Check the station output slot and base chests for item count before resuming."
                or "核对设备产出槽与据点箱子内物品数量，确认无误后点击下方解除锁定。"
    elseif reasonCode == "station_missing" then
        return en and "Production station missing or dismantled" or "生产设备已拆除或失联",
            en and "Check if finished items entered base chests before the station was removed, then confirm below."
                or "核对设备拆除前成品是否已进入据点箱子，确认无误后点击下方解除锁定。"
    elseif reasonCode == "external_conflict" then
        local langKey = en and "en-US" or "zh-CN"
        local label = i18nLoaded and i18n.t(langKey, "external_conflict_short")
            or (en and "Yielding (External)" or "外部占用避让")
        local hint = i18nLoaded and i18n.t(langKey, "review_reason_external_conflict")
            or (en and "Station recipe was changed externally; verify station output and chest stock before taking over."
                or "设备订单被外部改写，请确认该设备当前产出与箱内库存后点击接管。")
        return label, hint
    end
    return en and "Unconfirmed record from previous session" or "上次会话遗留的未确认记录",
        en and "Verify current station queue and base stock, then confirm below to continue."
            or "核对当前生产设备队列与据点库存是否正常，确认后点击下方接管继续。"
end

local function buildReviewModal(context, snap, deliv, lang)
    local en = lang == "en-US"
    local items = {}
    if type(deliv) == "table" then
        local pendingTransfer = deliv[false]
        if pendingTransfer and (pendingTransfer.manual or pendingTransfer.kind == "T") then
            local srcCamp = safeCampLabel(snap, pendingTransfer.first)
            local dstCamp = safeCampLabel(snap, pendingTransfer.second)
            local srcObj = snap and snap.campById and snap.campById[pendingTransfer.first]
            local dstObj = snap and snap.campById and snap.campById[pendingTransfer.second]
            local srcStock = (srcObj and srcObj.stock and tonumber(srcObj.stock[pendingTransfer.item])) or 0
            local dstStock = (dstObj and dstObj.stock and tonumber(dstObj.stock[pendingTransfer.item])) or 0
            local qty = tonumber(pendingTransfer.count) or 0
            local reasonLabel, checkHint = reviewReasonCopy(pendingTransfer.reasonCode or "transfer_unconfirmed", en)
            local evidence = (en and "Source stock %d · Dest stock %d" or "来源库存 %d · 目标库存 %d"):format(srcStock, dstStock)
            items[#items + 1] = {
                kind = "transfer",
                reasonCode = pendingTransfer.reasonCode or "transfer_unconfirmed",
                reasonLabel = reasonLabel,
                camp = srcCamp .. " → " .. dstCamp,
                item = ("%s ×%d"):format(itemLabel(context, pendingTransfer.item), qty),
                evidence = evidence,
                checkHint = checkHint,
                detail = evidence,
                status = reasonLabel,
            }
        end
        local prodRecords = {}
        for key, rec in pairs(deliv) do
            if key ~= false and rec.kind == "P" and rec.manual then
                prodRecords[#prodRecords + 1] = rec
            end
        end
        table.sort(prodRecords, function(a, b) return (a.item or "") < (b.item or "") end)
        for _, rec in ipairs(prodRecords) do
            local campStr = safeCampLabel(snap, rec.second)
            local st = snap and snap.stationIds and snap.stationIds[rec.first]
            local stName = (st and st.masterId and game.stationLabel and game.stationLabel(context, st.masterId))
                or (st and st.masterId)
                or ((en and "Station " or "设备 ") .. (type(rec.first) == "string" and rec.first:sub(1, 6) or "?"))
            local qCount = (st and st.queueItem == rec.item and tonumber(st.queueCount)) or 0
            local bufCount = (st and st.outputItem == rec.item and tonumber(st.outputCount)) or 0
            local liveQueue = qCount + bufCount
            local campObj = snap and snap.campById and snap.campById[rec.second]
            local curStock = (campObj and campObj.stock and tonumber(campObj.stock[rec.item])) or 0
            local baseStock = tonumber(rec.baseline) or 0
            local delta = curStock - baseStock
            local deltaStr = delta >= 0 and ("+" .. tostring(delta)) or tostring(delta)
            local qty = tonumber(rec.count) or 0
            local reasonCode = rec.reasonCode or "prev_session"
            local reasonLabel, checkHint = reviewReasonCopy(reasonCode, en)
            local evidence = (en and "%s · Queue %d · Stock %d (%s vs baseline)"
                or "%s · 队列 %d · 据点库存 %d（较下单 %s）"):format(stName, liveQueue, curStock, deltaStr)
            items[#items + 1] = {
                kind = "order",
                reasonCode = reasonCode,
                reasonLabel = reasonLabel,
                camp = campStr,
                item = ("%s ×%d"):format(itemLabel(context, rec.item), qty),
                evidence = evidence,
                checkHint = checkHint,
                detail = evidence,
                status = reasonLabel,
            }
        end
    end
    local pauseHint = rt.journalError and tostring(rt.journalError) or nil
    return {
        title = en and "Pending Orders & Transfers · Manual Review" or "待核验订单与调拨 · 一键接管",
        subtitle = en and "Verify in-game chests and station queues below. Click 'Verified · Unlock & Resume' to clear locks and resume automation in one step."
            or "请对照下方实时数据核对游戏内仓库与设备队列。确认无误后点击「已核对 · 解锁并继续运行」即可一键解除锁定并恢复运行。",
        canAcknowledge = (not rt.journalError) and (#items > 0),
        needsPause = false,
        pauseHint = pauseHint,
        items = items,
    }
end

local function countReviewItems(deliv)
    local count = 0
    for key, rec in pairs(deliv or {}) do
        if (key == false and (rec.manual or rec.kind == "T"))
            or (key ~= false and rec.kind == "P" and rec.manual) then
            count = count + 1
        end
    end
    return count
end

local function cancelPreview(target)
    local job = target or rt.previewScan
    if target and rt.previewScan == target then
        rt.previewScan = nil
    elseif not target then
        rt.previewScan = nil
    end
    if type(job) == "table" then
        local st = job.stepper
        job.stepper = nil
        job.result = nil
        job.coldItems = nil
        if type(st) == "table" and type(st.cancel) == "function" then
            pcall(st.cancel, st)
        end
    end
end

local function closePanel(context, opts)
    cancelPreview()
    ui.selectedException = nil
    ui.reviewModalOpen = false
    ui.lastLiveSearchText = nil
    panel.close(context, opts)
end

local function draw(context, plan, drawOpts)
    local drawStart = os.clock()
    local function labelItem(id) return itemLabel(context, id) end
    local lang = cfg.language or "zh-CN"
    local en = lang == "en-US"
    normalizeGoalCampId()
    local readOnly = (snapshot and snapshot.displayOnly) or (drawOpts and drawOpts.readOnly)
    local displayGoals, displayRuntime = goalList, goalRuntime
    if readOnly and goalLoaded then
        displayGoals = cloneGoalList(goalList)
        displayRuntime = {}
        for key, value in pairs(goalRuntime) do displayRuntime[key] = value end
        displayRuntime.met = {}
        for id, met in pairs(goalRuntime.met or {}) do displayRuntime.met[id] = met end
    end
    local evalRes = goalLoaded and goalMod.evaluate(snapshot, displayGoals, displayRuntime, {
        defaultHysteresisPct = cfg.goalHysteresisPct or 10,
        diagnostic = ui.lastDiagnostic,
        automation = automation,
    }) or { rows = {}, activeGoals = {}, suitabilityDemands = {} }
    if not readOnly and goalLoaded and snapshotProfile then
        local anyJustCompleted = false
        for _, row in ipairs(evalRes.rows or {}) do
            if row.justCompleted == true then anyJustCompleted = true; break end
        end
        if anyJustCompleted then
            local okPersist, errPersist = pcall(persistGoalList, snapshotProfile)
            if not okPersist then
                log("Failed to persist completed batch goal: " .. tostring(errPersist))
            end
        end
    end
    local availableMaterial = planner.materialStock(snapshot, displayGoals, { runtime = displayRuntime })
    local drawRanchSupply = nil
    if workforceLoaded and workforce.ranchSupplyItems and snapshot and type(snapshot.ranches) == "table" and #snapshot.ranches > 0 then
        local staffWf = (cfg.palAutoDispatch ~= false and #detectedConflicts == 0) and workforceSnapshot or nil
        local okR, rItems = pcall(workforce.ranchSupplyItems, snapshot, staffWf, cfg.disabledStations)
        if okR and type(rItems) == "table" then drawRanchSupply = rItems end
    end
    local rowByItem = {}
    for _, row in ipairs(evalRes.rows) do
        row.itemLabel = labelItem(row.itemId)
        row.campLabel = row.campId == "*" and t("goal_camp_any") or safeCampLabel(snapshot, row.campId)
        local exc = row.exception
        if row.state == "blocked" then
            row.productionStatus = "blocked"
        elseif row.state == "running" then
            if row.pending > 0 then
                row.productionStatus = "producing"
            elseif exc and (exc.phase == "ready" or exc.phase == "prerequisite" or exc.phase == "materials") then
                row.productionStatus = exc.phase
            elseif plan and plan.goalId == row.id then
                row.productionStatus = plan.item == row.itemId and "ready" or "prerequisite"
            else
                local fallback = candidateStatus(row.itemId, availableMaterial,
                    math.max(1, row.target - row.current), row.campId, context.currentCamp, drawRanchSupply)
                if fallback == "producing" or fallback == "ready" or fallback == "materials" then
                    row.productionStatus = fallback
                else
                    row.productionStatus = "materials"
                end
            end
        end
        if row.campId == ui.goalCampId then
            rowByItem[row.itemId] = row
        end
    end
    local sharedSimOpts = nil
    local goalRows = evalRes.rows or {}
    if snapshot and not snapshot.incomplete and #goalRows > 0 and planner.simulateGoal and dashboard.formatEtaHint then
        local onlyCamp = not isRemoteDispatchEnabled() and context.currentCamp or nil
        if p2.etaCacheSnap ~= snapshot
            or p2.etaCacheSnapAt ~= snapshot.at
            or p2.etaCacheLang ~= lang
            or p2.etaCacheExt ~= p2.externalConflictCount
            or p2.etaCacheGoalVer ~= rt.goalListVersion
            or p2.etaCacheOnlyCamp ~= onlyCamp then
            p2.etaCache = {}
            p2.etaCacheSnap = snapshot
            p2.etaCacheSnapAt = snapshot.at
            p2.etaCacheLang = lang
            p2.etaCacheExt = p2.externalConflictCount
            p2.etaCacheGoalVer = rt.goalListVersion
            p2.etaCacheOnlyCamp = onlyCamp
        end
        local pageSize = 7
        local totalPages = math.max(1, math.ceil(#goalRows / pageSize))
        local page = math.max(1, math.min(ui.viewPage or 1, totalPages))
        local pageStart = (page - 1) * pageSize + 1
        local pageEnd = math.min(#goalRows, pageStart + pageSize - 1)
        local goalById = {}
        for _, g in ipairs(displayGoals or {}) do
            if g.id then goalById[g.id] = g end
        end
        for i = pageStart, pageEnd do
            local row = goalRows[i]
            if row then
                if row.state == "met" or row.state == "done" or row.state == "paused" or row.state == "syncing"
                    or (row.exception and (row.exception.code == "stall" or row.exception.code == "delivery_stall")) then
                    row.etaHint = ""
                else
                    local simKey = table.concat({
                        tostring(row.id),
                        tostring(row.target),
                        tostring(row.current),
                        tostring(row.pending),
                        tostring(row.state),
                        tostring(snapshot.at),
                        tostring(p2.externalConflictCount),
                        tostring(lang),
                        tostring(rt.goalListVersion),
                        tostring(row.exception and row.exception.code or ""),
                    }, "|")
                    local cachedEta = p2.etaCache[simKey]
                    if cachedEta ~= nil then
                        row.etaHint = cachedEta
                    else
                        if not sharedSimOpts then
                            sharedSimOpts = buildSimOptions(context, snapshot)
                        end
                        local okSim, simRes = pcall(planner.simulateGoal, snapshot, goalById[row.id] or row, sharedSimOpts)
                        if okSim and type(simRes) == "table" then
                            local tpStep = nil
                            if type(simRes.steps) == "table" and #simRes.steps > 0 then
                                local lastStep = simRes.steps[#simRes.steps]
                                tpStep = (lastStep and lastStep.item == row.itemId) and lastStep or simRes.steps[1]
                            end
                            local tp = dashboard.getThroughput(
                                p2.telemetry,
                                tpStep and tpStep.stationId or nil,
                                tpStep and tpStep.recipeId or nil,
                                row.itemId
                            )
                            local hint = dashboard.formatEtaHint(simRes, tp, lang)
                            row.etaHint = hint
                            p2.etaCache[simKey] = hint or ""
                        end
                    end
                end
            end
        end
    end
    local candStart = os.clock()
    local candidates, candPage, candPages, totalCandidates = findGoalCandidates(
        context, ui.goalQuery, ui.goalCandPage, rowByItem, availableMaterial, drawRanchSupply)
    local candidatesMs = (os.clock() - candStart) * 1000
    ui.goalCandPage = candPage
    local exceptions, needsReview = buildGoalExceptions(context, evalRes.rows, en, sharedSimOpts)
    ui.activeExceptions = exceptions
    if ui.selectedException then
        local matched = nil
        for _, ex in ipairs(exceptions) do
            if ex.code == ui.selectedException.code then matched = ex; break end
        end
        ui.selectedException = matched or ui.selectedException
    end
    local dispatchedPals = buildDispatchedPals(context, en)
    local expeditionSummary, expeditionActionKind = buildExpeditionSummary(context, en)
    local selStock, selStatus, selReason, selPending
    if ui.goalItemId then
        selStock = goalLoaded and goalMod.campStock(snapshot, ui.goalCampId, ui.goalItemId)
            or ((snapshot and snapshot.stock and snapshot.stock[ui.goalItemId]) or 0)
        selPending = goalLoaded and goalMod.campPending(snapshot, ui.goalCampId, ui.goalItemId)
            or ((snapshot and snapshot.pending and snapshot.pending[ui.goalItemId]) or 0)
        local requested = tonumber(ui.goalTargetDraft)
        if requested and requested < 1 then requested = nil end
        selStatus, selReason = candidateStatus(ui.goalItemId, availableMaterial, requested, nil, context.currentCamp, drawRanchSupply)
        local matchedRow = rowByItem[ui.goalItemId]
        if matchedRow and matchedRow.productionStatus then
            selStatus = matchedRow.productionStatus
            selReason = matchedRow.exception and matchedRow.exception.message or selReason
        end
    end
    local palPlanNote = nil
    if #detectedConflicts > 0 then
        palPlanNote = en and ("Conflicting mod detected (" .. table.concat(detectedConflicts, ", ") .. "); Pal auto-assign locked read-only.")
            or ("检测到同类 MOD（" .. table.concat(detectedConflicts, ", ") .. "），帕鲁调度已锁定为只读。")
    elseif rt.lastPalDispatchNote and rt.lastPalDispatchNote ~= "" then
        palPlanNote = rt.lastPalDispatchNote
    elseif cfg.palAutoDispatch == false then
        palPlanNote = en and "Pal auto-assign is OFF (vanilla AI & manual locks active)."
            or "帕鲁自动调度已关闭（保持原版 AI 与手动锁定）。"
    elseif workforceSnapshot and workforceSnapshot.readable then
        local managedCount = 0
        for _ in pairs(modManagedPals) do managedCount = managedCount + 1 end
        if managedCount > 0 then
            palPlanNote = en and ("Pal auto-assign active: %d assigned (%d base Pals, locks respected)."):format(managedCount, workforceSnapshot.totalWorkers or 0)
                or ("帕鲁自动调度运行中 · 已调配 %d / %d 只在岗帕鲁（尊重锁定）"):format(managedCount, workforceSnapshot.totalWorkers or 0)
        else
            palPlanNote = en and ("Pal auto-assign ready: %d base Pals monitored (locks respected)."):format(workforceSnapshot.totalWorkers or 0)
                or ("帕鲁自动调度就绪 · 已监测 %d 只在岗帕鲁（严格尊重手动锁定）"):format(workforceSnapshot.totalWorkers or 0)
        end
    else
        palPlanNote = en and "Pal auto-assign ready (activates automatically when running)."
            or "帕鲁自动调度就绪 · 启动自主执行后自动匹配最佳帕鲁。"
    end
    if p2.externalConflictCount > 0 then
        local yieldNote = en
            and (" · Yielding %d ext station(s)"):format(p2.externalConflictCount)
            or (" · 避让 %d 台外部设备"):format(p2.externalConflictCount)
        palPlanNote = (palPlanNote and palPlanNote ~= "") and (palPlanNote .. yieldNote)
            or (en and ("Yielding %d ext station(s)"):format(p2.externalConflictCount)
                or ("避让 %d 台外部设备"):format(p2.externalConflictCount))
    end
    local campLabelText = ui.goalCampId == "*" and t("goal_camp_any")
        or (snapshot.campById and snapshot.campById[ui.goalCampId] and safeCampLabel(snapshot, ui.goalCampId) or t("goal_camp_any"))
    local reviewModal = ui.reviewModalOpen and buildReviewModal(context, snapshot, deliveries, lang) or nil
    local reviewCount = reviewModal and #reviewModal.items or countReviewItems(deliveries)
    local content = dashboard.goalConsole(snapshot, evalRes.rows, {
        lang = lang,
        goalMode = ui.goalMode,
        automation = automation,
        blocked = blocked,
        status = blocked and "blocked" or (snapshot.incomplete and "syncing" or (automation and "running" or "paused")),
        campLabel = campLabelText,
        campId = ui.goalCampId,
        itemLabel = ui.goalItemId and labelItem(ui.goalItemId) or nil,
        itemId = ui.goalItemId,
        selectedStock = selStock,
        selectedStatus = selStatus,
        selectedReason = selReason,
        selectedPending = selPending,
        candidates = candidates,
        candPage = candPage,
        candPages = candPages,
        totalCandidates = totalCandidates,
        searchQuery = ui.goalQuery,
        searchDraft = ui.goalSearchDraft,
        forceSearchText = drawOpts and drawOpts.forceSearchText == true or false,
        targetDraft = ui.goalTargetDraft,
        forceTargetText = drawOpts and drawOpts.forceTargetText == true or false,
        targetError = ui.goalTargetError,
        dispatchedPals = dispatchedPals,
        expeditionSummary = expeditionSummary,
        expeditionActionKind = expeditionActionKind,
        autoExpedition = cfg.experimentalAutoExpedition == true,
        exceptions = exceptions,
        selectedException = ui.selectedException,
        exceptionDetail = ui.selectedException,
        reviewModal = reviewModal,
        reviewCount = reviewCount,
        needsReview = needsReview,
        currentAction = ui.displayedPlan,
        palPlanNote = palPlanNote,
        palAutoDispatch = cfg.palAutoDispatch ~= false,
        page = ui.viewPage,
    })
    if content.rows then
        local perPage = 7
        content.pages = math.max(1, math.ceil(#content.rows / perPage))
        content.page = math.max(1, math.min(ui.viewPage, content.pages))
        ui.viewPage = content.page
        content.first = (content.page - 1) * perPage + 1
        content.last = math.min(content.page * perPage, #content.rows)
    end
    content.page = content.page or ui.viewPage
    content.selectedException = ui.selectedException
    content.exceptionDetail = ui.selectedException
    content.reviewModal = reviewModal
    local modeLabel = blocked and t("status_manual") or (automation and t("status_running") or t("status_paused"))
    local showStart = os.clock()
    local shown, clamped = pcall(panel.show, context, {
        title = t("goal_console_title"),
        modeLabel = modeLabel,
        section = "goal_console",
        lang = lang,
        automation = automation,
        blocked = blocked,
        content = content,
        reviewModal = reviewModal,
        exceptionDetail = ui.selectedException,
        selectedException = ui.selectedException,
    })
    local panelShowMs = (os.clock() - showStart) * 1000
    if shown then
        if type(clamped) == "number" then ui.viewPage = math.max(1, clamped) end
    else
        pcall(closePanel, context)
        log("Panel unavailable: " .. tostring(clamped))
    end
    local drawMs = (os.clock() - drawStart) * 1000
    if drawMs >= 25 then
        log(("Draw timings total=%.1f ms candidates=%.1f panelShow=%.1f"):format(
            drawMs, candidatesMs, panelShowMs))
    end
end

local function activeRejections(now, currentCamp)
    now = now or os.time()
    local active = {}
    local earliestExpiry = nil
    for id, entry in pairs(rejected) do
        if entry.expiry > now and (not entry.remoteCamp or entry.remoteCamp ~= currentCamp) then
            active[id] = entry
            if not earliestExpiry or entry.expiry < earliestExpiry then
                earliestExpiry = entry.expiry
            end
        end
    end
    return active, earliestExpiry
end

local function updatePlan(context, action, why)
    ui.displayedPlan = nil
    if action and action.kind == "produce" then
        local verb = (isRemoteDispatchEnabled() or action.station.camp == context.currentCamp)
            and "计划生产" or "到达目标据点后生产"
        ui.displayedPlan = ("%s · %s  ×%d"):format(verb, itemLabel(context, action.item), action.batches * action.recipe.count)
    elseif action and action.kind == "transfer" then
        ui.displayedPlan = ("计划调拨 · %s  ×%d"):format(itemLabel(context, action.item), action.amount)
    elseif next(goals) and why then
        ui.displayedPlan = why.item and ("%s · %s"):format(why.message, itemLabel(context, why.item)) or why.message
    end
end

local function saveJournal()
    local saved, reason = journal.write(rt.journalPath, deliveries)
    if not saved then
        rt.journalError = "任务记录无法保存 · 补货已暂停"
        error(reason)
    end
end

local function countPending(nextSnapshot)
    nextSnapshot.pending = {}
    for _, category in ipairs({ nextSnapshot.queued, nextSnapshot.buffered, nextSnapshot.inTransit }) do
        for item, count in pairs(category) do
            nextSnapshot.pending[item] = (nextSnapshot.pending[item] or 0) + count
        end
    end
end

local function reconcileDeliveries(nextSnapshot)
    blocked = rt.journalError or rt.goalError
    nextSnapshot.manualReview = {}
    nextSnapshot.awaitingCampByItem = {}
    nextSnapshot.inTransitByCamp = {}
    local changed = false
    local awaitingSubmission = false
    local now = os.time()
    for key, record in pairs(deliveries) do
        if record.kind == "T" then
            record.manual = true
            record.reasonCode = record.reasonCode or "transfer_unconfirmed"
            nextSnapshot.manualReview[record.item] = true
            blocked = blocked or "调拨待核验 · 补货已暂停"
        else
            nextSnapshot.awaiting[record.item] = record.first
            if record.second then
                nextSnapshot.awaitingCampByItem[record.item] = record.second
            end
            if not nextSnapshot.incomplete then
                local since, manual = record.missingSince, record.manual == true
                local state, missing = journal.observe(record, nextSnapshot, now)
                local stationMissing = nextSnapshot.stationIds ~= nil and not nextSnapshot.stationIds[record.first]
                if state == "topology" then
                    record.reasonCode = "chest_changed"
                elseif state == "uncertain" then
                    record.reasonCode = stationMissing and "station_missing" or "order_timeout"
                elseif state == "manual" and not record.reasonCode then
                    record.reasonCode = stationMissing and "station_missing" or "prev_session"
                end
                if record.manual and state ~= "topology" and stationMissing then
                    record.reasonCode = "station_missing"
                    local missKey = tostring(record.first) .. ":" .. tostring(record.item)
                    if not selfHealState.stationMissingLogged[missKey] then
                        selfHealState.stationMissingLogged[missKey] = true
                        recordSelfHeal({
                            at = now,
                            kind = "station_failover",
                            camp = record.second,
                            station = record.first,
                            item = record.item,
                            outcome = "escalated",
                            detail = "station_missing",
                        })
                        log(("Self-heal station failover escalated: station=%s missing for item=%s"):format(
                            tostring(record.first), tostring(record.item)))
                    end
                end
                if since ~= record.missingSince or manual ~= (record.manual == true) then changed = true end
                nextSnapshot.inTransit[record.item] = missing
                if state == "received" then
                    local stId = record.station or record.first
                    local dur = (type(record.startedAt) == "number" and record.startedAt > 0 and now >= record.startedAt)
                        and (now - record.startedAt) or nil
                    pcall(dashboard.recordOrderComplete, p2.telemetry, stId, record.recipe, record.item, record.count, dur, now)
                    p2.etaCache = {}
                    if stId then
                        p2.stallLogged[tostring(stId) .. "|" .. tostring(record.recipe)] = nil
                    end
                    deliveries[key], nextSnapshot.awaiting[record.item], nextSnapshot.awaitingCampByItem[record.item] = nil, nil, nil
                    changed = true
                    log("Delivery inferred from station and camp stock: " .. record.item)
                else
                    if record.second and missing and missing > 0 then
                        nextSnapshot.inTransitByCamp[record.second] = nextSnapshot.inTransitByCamp[record.second] or {}
                        nextSnapshot.inTransitByCamp[record.second][record.item] =
                            (nextSnapshot.inTransitByCamp[record.second][record.item] or 0) + missing
                    end
                    if state == "seen" then
                        record.seen, changed = true, true
                    end
                end
            end
            if record.manual and deliveries[key] then
                record.reasonCode = record.reasonCode or "prev_session"
                nextSnapshot.manualReview[record.item] = true
                blocked = blocked or ("订单待核验 · " .. record.item)
            elseif not record.seen then
                awaitingSubmission = true
            end
        end
    end
    if blocked then
        automation = false
    end
    if changed then saveJournal() end
    countPending(nextSnapshot)
    return awaitingSubmission
end

local function execute(context, nextSnapshot, action)
    local ok, result, reason, code, detail, key, intent
    local remoteEnabled = isRemoteDispatchEnabled()
    local execOpts = { remoteDispatch = remoteEnabled, experimentalRemoteDispatch = remoteEnabled }
    local requestCamp = action.destination or action.station.camp
    local remote = requestCamp ~= context.currentCamp
    local function handleRequestError()
        if not intent then error(result) end
        intent.manual = true
        intent.reasonCode = action.kind == "transfer" and "transfer_unconfirmed" or "request_unconfirmed"
        nextSnapshot.manualReview[action.item] = true
        blocked = action.kind == "transfer" and "调拨待核验 · 补货已暂停" or ("订单待核验 · " .. action.item)
        saveJournal()
        automation = false
        log(("Native %s outcome unknown camp=%s item=%s: %s"):format(action.kind, requestCamp, action.item, tostring(result)))
        return blocked
    end
    if action.kind == "produce" then
        local orderedBatches = action.batches
        local count = orderedBatches * action.recipe.count
        local camp = nextSnapshot.campById[action.station.camp]
        key = action.station.id .. "/" .. action.recipe.id
        local now = os.time()
        ok, result, reason, code, detail = pcall(game.startOrder, context, action.station, action.recipe, action.batches, function(actualBatches)
            if type(actualBatches) == "number" and actualBatches >= 1 then
                orderedBatches = actualBatches
                count = actualBatches * action.recipe.count
            end
            deliveries[action.item] = {
                kind = "P", item = action.item, first = action.station.id,
                second = camp.id, count = count, baseline = camp.stock[action.item] or 0, recipe = action.recipe.id,
                missingSince = now, startedAt = now, storageKey = camp.storageKey,
            }
            saveJournal()
            intent = deliveries[action.item]
        end, execOpts)
        if not ok then return handleRequestError() end
        if result ~= nil then
            rt.justSubmittedOrder = true
            rejected[key] = nil
            if goalLoaded then goalMod.clearFailure(goalRuntime, key) end
            nextSnapshot.awaiting[action.item] = action.station.id
            nextSnapshot.awaitingCampByItem = nextSnapshot.awaitingCampByItem or {}
            nextSnapshot.awaitingCampByItem[action.item] = camp.id
            nextSnapshot.pending[action.item] = (nextSnapshot.pending[action.item] or 0) + count
            action.station.idle = false
            for mat, units in pairs((action.recipe and action.recipe.materials) or {}) do
                local consumed = orderedBatches * units
                if consumed > 0 then
                    camp.stock[mat] = math.max(0, (camp.stock[mat] or 0) - consumed)
                    nextSnapshot.stock[mat] = math.max(0, (nextSnapshot.stock[mat] or 0) - consumed)
                end
            end
            if remote then
                log(("Remote order %s: playerCamp=%s productionCamp=%s deliveryCamp=%s station=%s recipe=%s batches=%d")
                    :format(result and "queue confirmed" or "awaiting queue", tostring(context.currentCamp),
                        camp.id, tostring(action.targetCamp), action.station.id, action.recipe.id, orderedBatches))
            end
            if result then
                deliveries[action.item].seen = true
                saveJournal()
                nextSnapshot.queued[action.item] = (nextSnapshot.queued[action.item] or 0) + count
                action.station.activeRecipe = action.recipe.id
                action.station.queueItem, action.station.queueCount = action.item, count
                log(("Automatic order accepted: %s ×%d"):format(action.recipe.id, orderedBatches))
                return ("已下单 %s ×%d"):format(itemLabel(context, action.item), count)
            end
            nextSnapshot.inTransit[action.item] = count
            nextSnapshot.inTransitByCamp = nextSnapshot.inTransitByCamp or {}
            nextSnapshot.inTransitByCamp[camp.id] = nextSnapshot.inTransitByCamp[camp.id] or {}
            nextSnapshot.inTransitByCamp[camp.id][action.item] = count
            return "已提交订单，等待设备确认"
        end
    else
        key = planner.routeKey(action.source, action.destination, action.item)
        ok, result, reason, code = pcall(game.move, context, nextSnapshot, action, function(amount)
            deliveries[false] = {
                kind = "T", item = action.item, first = action.source,
                second = action.destination, count = amount, baseline = 0,
            }
            saveJournal()
            intent = deliveries[false]
        end, execOpts)
        if not ok then return handleRequestError() end
        if result then
            rejected[key] = nil
            if goalLoaded then goalMod.clearFailure(goalRuntime, key) end
            deliveries[false] = nil
            saveJournal()
            if type(result) == "number" and result > 0 then
                local srcCamp = nextSnapshot.campById and nextSnapshot.campById[action.source]
                local dstCamp = nextSnapshot.campById and nextSnapshot.campById[action.destination]
                if srcCamp and srcCamp.stock then
                    srcCamp.stock[action.item] = math.max(0, (srcCamp.stock[action.item] or 0) - result)
                end
                if dstCamp and dstCamp.stock then
                    dstCamp.stock[action.item] = (dstCamp.stock[action.item] or 0) + result
                end
            end
            log(("Automatic transfer confirmed: %s ×%d"):format(action.item, result))
            if remote then
                log(("Remote transfer confirmed: playerCamp=%s source=%s destination=%s item=%s count=%d")
                    :format(tostring(context.currentCamp), action.source, action.destination, action.item, result))
            end
            return ("已调拨 %s ×%d"):format(itemLabel(context, action.item), result)
        end
        if result == false then
            automation = false
            deliveries[false].manual = true
            deliveries[false].reasonCode = "transfer_unconfirmed"
            nextSnapshot.manualReview[action.item] = true
            blocked = "调拨待核验 · 补货已暂停"
            saveJournal()
            log(blocked)
            return blocked
        end
    end
    local now = os.time()
    if action.kind == "produce" and code ~= "external_conflict" then
        pcall(dashboard.recordOrderDecline, p2.telemetry,
            action.station and action.station.id, action.recipe and action.recipe.id, action.item, now)
    end
    local diag = {
        code = code or (action.kind == "transfer" and "transport" or "unknown"),
        message = reason,
        item = action.item,
        goal = action.goal,
        goalId = action.goalId,
        camp = action.destination or (action.station and action.station.camp),
        station = action.station and action.station.id,
        suitability = action.station and action.station.workSuitability,
    }
    local previous = rejected[key]
    if previous and previous.remoteCamp == context.currentCamp and previous.remoteCamp ~= nil then
        previous = nil
        if goalLoaded then goalMod.clearFailure(goalRuntime, key) end
    end
    local backoff = goalLoaded and goalMod.recordFailure(goalRuntime, key, diag, now, previous and previous.attempts) or nil
    local attempts = backoff and backoff.attempts or (previous and previous.attempts + 1 or 1)
    local expiry = backoff and backoff.untilTime or (now + 30)
    local isStationChanged = action.kind == "produce" and type(reason) == "string"
        and (reason:find("设备已变动", 1, true) ~= nil or reason:find("远程设备已变动或未同步", 1, true) ~= nil)
    if isStationChanged then
        expiry = math.max(expiry, now + 300)
        local failedId = action.station and action.station.id
        local recipeId = action.recipe and action.recipe.id
        local hasFallback = false
        if recipeId and nextSnapshot and type(nextSnapshot.stations) == "table" then
            for _, st in ipairs(nextSnapshot.stations) do
                if st.id ~= failedId and st.idle == true
                    and not (cfg.disabledStations and cfg.disabledStations[st.id])
                    and not (st.energyRequired and st.energyWaiting)
                    and not st.cannotApproach
                    and st.recipes and st.recipes[recipeId] then
                    hasFallback = true
                    break
                end
            end
        end
        if hasFallback then
            recordSelfHeal({
                at = now,
                kind = "station_failover",
                camp = action.station and action.station.camp,
                station = failedId,
                item = action.item,
                outcome = "recovered",
                detail = "fallback_compatible_station",
            })
            log(("Self-heal station failover: blacklisted changed station=%s for 300s, fallback available for %s"):format(
                tostring(failedId), tostring(action.item)))
        end
    end
    rejected[key] = {
        attempts = attempts,
        expiry = expiry,
        diagnostic = diag,
        remoteCamp = remote and requestCamp or nil,
    }
    local detailSuffix = (type(detail) == "string" and detail ~= "") and (" detail=" .. detail) or ""
    if remote then
        log(("Remote %s declined before request: playerCamp=%s targetCamp=%s route=%s code=%s reason=%s%s")
            :format(action.kind, tostring(context.currentCamp), requestCamp, key, tostring(code), tostring(reason), detailSuffix))
    else
        log(("Local %s declined before request: playerCamp=%s targetCamp=%s route=%s code=%s reason=%s%s")
            :format(action.kind, tostring(context.currentCamp), requestCamp, key, tostring(code), tostring(reason), detailSuffix))
    end
    return reason
end

local function releaseAllModManagedPals(context, reasonTag)
    if not context or not game.unassignWorker then return end
    local released = 0
    for instKey, entry in pairs(modManagedPals) do
        if entry.stationId and p2.externalOccupied[entry.stationId] then
            modManagedPals[instKey] = nil
            log(("Pal auto-dispatch dropped tracking for %s (external_conflict)"):format(tostring(entry.palName or instKey)))
        else
            local ok, done, err = pcall(game.unassignWorker, context, entry.campGuid, entry.workGuid, entry.palIdTable)
            if ok and done then
                modManagedPals[instKey] = nil
                released = released + 1
                log(("Pal auto-dispatch released %s (%s)"):format(tostring(entry.palName or instKey), tostring(reasonTag or "reset")))
            else
                log(("Pal auto-dispatch release deferred for %s: %s"):format(
                    tostring(entry.palName or instKey), tostring(ok and err or done)))
            end
        end
    end
    if released > 0 then
        rt.lastPalDispatchNote = ("已释放 %d 只自动调配帕鲁，交还原版 AI。"):format(released)
    end
end

local function collectGoalItemDependencies(snap, rootItem, outSet)
    if not rootItem then return end
    outSet[rootItem] = true
    if not snap then return end
    local byOutput = {}
    for _, rec in pairs(snap.recipes or {}) do
        if rec and rec.output then
            byOutput[rec.output] = byOutput[rec.output] or {}
            byOutput[rec.output][#byOutput[rec.output] + 1] = rec
        end
    end
    for outItem, list in pairs(snap.recipeCatalogByOutput or {}) do
        if not byOutput[outItem] then
            byOutput[outItem] = list
        end
    end
    local queue = { { item = rootItem, depth = 0 } }
    local head = 1
    while head <= #queue do
        local cur = queue[head]
        head = head + 1
        if cur.depth < 16 then
            for _, rec in ipairs(byOutput[cur.item] or {}) do
                for mat, units in pairs(rec.materials or {}) do
                    if type(units) == "number" and units > 0 and not outSet[mat] then
                        outSet[mat] = true
                        queue[#queue + 1] = { item = mat, depth = cur.depth + 1 }
                    end
                end
            end
        end
    end
end

local function cancelOrphanedOrdersForRemovedGoal(context, removedGoal)
    if not context or not removedGoal or not removedGoal.itemId or removedGoal.completed == true then return 0 end
    local removedNeeds = {}
    collectGoalItemDependencies(snapshot, removedGoal.itemId, removedNeeds)
    local remainingNeeds = {}
    for _, g in ipairs(goalList or {}) do
        if g.enabled ~= false and g.itemId and not (g.batchCount ~= nil and g.completed == true) then
            local gid = g.id or (goalLoaded and goalMod.makeId(g.campId, g.itemId))
            if not (goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true) then
                collectGoalItemDependencies(snapshot, g.itemId, remainingNeeds)
            end
        end
    end

    local toCancel = {}
    for key, rec in pairs(deliveries) do
        if key ~= false and type(rec) == "table" and rec.kind == "P" and not rec.manual
            and not (rec.first and p2.externalOccupied[rec.first])
            and rec.item and removedNeeds[rec.item] and not remainingNeeds[rec.item] then
            toCancel[#toCancel + 1] = { key = key, rec = rec }
        end
    end
    table.sort(toCancel, function(a, b) return tostring(a.rec.item) < tostring(b.rec.item) end)

    local cancelledCount = 0
    local journalChanged = false
    for _, entry in ipairs(toCancel) do
        local rec = entry.rec
        if type(game.cancelOrder) == "function" then
            local okC, doneC, noteC = pcall(game.cancelOrder, context, rec.first, rec.recipe, rec.second)
            local canDropRecord = okC and doneC == true and (noteC == "cancelled" or rec.seen == true)
            if canDropRecord then
                if noteC == "cancelled" then
                    cancelledCount = cancelledCount + 1
                end
                deliveries[entry.key] = nil
                journalChanged = true
                orderProgressTrack[rec.item] = nil
                if goalRuntime and goalRuntime.stallDiagnostics then
                    goalRuntime.stallDiagnostics[rec.item] = nil
                end
                if rec.first then
                    p2.stallLogged[tostring(rec.first) .. "|" .. tostring(rec.recipe)] = nil
                    stationCollectCooldown[rec.first] = nil
                    stationCollectBlocked[rec.first] = nil
                    for instKey, palEntry in pairs(modManagedPals) do
                        if palEntry.stationId == rec.first and game.unassignWorker then
                            local okU, doneU = pcall(game.unassignWorker, context, palEntry.campGuid, palEntry.workGuid, palEntry.palIdTable)
                            if okU and doneU then
                                modManagedPals[instKey] = nil
                                log(("Pal auto-dispatch released %s (goal_cancelled)"):format(tostring(palEntry.palName or instKey)))
                            end
                        end
                    end
                end
                if snapshot then
                    if snapshot.awaiting then snapshot.awaiting[rec.item] = nil end
                    if snapshot.awaitingCampByItem then snapshot.awaitingCampByItem[rec.item] = nil end
                    if snapshot.inTransit then snapshot.inTransit[rec.item] = nil end
                    if snapshot.inTransitByCamp and rec.second and snapshot.inTransitByCamp[rec.second] then
                        snapshot.inTransitByCamp[rec.second][rec.item] = nil
                    end
                    local st = rec.first and snapshot.stationIds and snapshot.stationIds[rec.first]
                    if st then st.collectBlockedReason = nil end
                    if st then
                        st.queueItem = nil
                        st.queueCount = 0
                        st.activeRecipe = nil
                        st.idle = ((st.outputCount or 0) == 0)
                    end
                    local remainingQueued = 0
                    for _, s in ipairs(snapshot.stations or {}) do
                        if s.queueItem == rec.item and (s.queueCount or 0) > 0 then
                            remainingQueued = remainingQueued + s.queueCount
                        end
                    end
                    if snapshot.queued then
                        snapshot.queued[rec.item] = remainingQueued > 0 and remainingQueued or nil
                    end
                    countPending(snapshot)
                end
                log(("Cancelled native station order on goal removal: station=%s camp=%s recipe=%s item=%s (%s)"):format(
                    tostring(rec.first), tostring(rec.second), tostring(rec.recipe), tostring(rec.item), tostring(noteC or "cancelled")))
            else
                log(("Station order cancel deferred on goal removal: station=%s item=%s (%s)"):format(
                    tostring(rec.first), tostring(rec.item), tostring(okC and noteC or doneC)))
            end
        end
    end

    -- Also release any MOD-managed gathering/farm/ranch Pals exclusively serving the removed goal
    if game.unassignWorker then
        for instKey, palEntry in pairs(modManagedPals) do
            if (palEntry.kind == "gather" or palEntry.kind == "farm" or palEntry.kind == "ranch")
                and palEntry.productItem and removedNeeds[palEntry.productItem] and not remainingNeeds[palEntry.productItem] then
                local okU, doneU = pcall(game.unassignWorker, context, palEntry.campGuid, palEntry.workGuid, palEntry.palIdTable)
                if okU and doneU then
                    modManagedPals[instKey] = nil
                    log(("Pal auto-dispatch released %s (%s goal_cancelled)"):format(
                        tostring(palEntry.palName or instKey), tostring(palEntry.productItem)))
                end
            end
        end
    end

    if journalChanged then
        local okSave, errSave = pcall(saveJournal)
        if not okSave then
            blocked = rt.journalError or blocked
            automation = false
            log("Failed to save journal after goal cancellation: " .. tostring(errSave))
        end
        rt.planDirty = true
    end
    return cancelledCount
end

local function updateOrderStalls(nextSnapshot)
    goalRuntime.stallDiagnostics = goalRuntime.stallDiagnostics or {}
    if not automation or not nextSnapshot or nextSnapshot.incomplete then
        orderProgressTrack = {}
        goalRuntime.stallDiagnostics = {}
        p2.stallLogged = {}
        return
    end
    local now = nextSnapshot.at or os.time()
    local activeItems = {}
    local activeStallEpisodes = {}
    for _, rec in pairs(deliveries) do
        if rec.kind == "P" and not rec.manual and rec.item and rec.first then
            local st = nextSnapshot.stationIds and nextSnapshot.stationIds[rec.first]
            local queued = st and st.activeRecipe == rec.recipe and st.queueItem == rec.item and (st.queueCount or 0) or 0
            local buffered = st and st.outputItem == rec.item and (st.outputCount or 0) or 0
            local waitingForPickup = st and not st.queueUnknown and (st.queueCount or 0) == 0 and buffered > 0
            if st and st.camp == rec.second and (queued > 0 or waitingForPickup) then
                activeItems[rec.item] = true
                local progBp = math.floor((st.workProgress or 0) * 10000 + 0.5)
                local sig = ("%s:%d:%d:%d"):format(st.id, queued, buffered, queued > 0 and progBp or 0)
                local prev = orderProgressTrack[rec.item]
                if not prev or prev.sig ~= sig then
                    orderProgressTrack[rec.item] = { sig = sig, since = now }
                    goalRuntime.stallDiagnostics[rec.item] = nil
                elseif (now - prev.since) >= 90 then
                    goalRuntime.stallDiagnostics[rec.item] = {
                        code = waitingForPickup and "delivery_stall" or "stall",
                        message = waitingForPickup and ("成品超 90 秒未入箱（设备内 %d）"):format(buffered)
                            or ("设备停滞超90秒（余 %d），请检查路径/供电/帕鲁"):format(queued),
                        messageEn = waitingForPickup and ("Finished item waiting over 90 seconds (%d at station)"):format(buffered) or nil,
                        item = rec.item,
                        camp = st.camp,
                        station = st.id,
                        suitability = waitingForPickup and 12 or st.workSuitability,
                        severity = "error",
                    }
                    local epKey = tostring(st.id) .. "|" .. tostring(rec.recipe)
                    activeStallEpisodes[epKey] = true
                    if not p2.stallLogged[epKey] then
                        p2.stallLogged[epKey] = true
                        pcall(dashboard.recordOrderStall, p2.telemetry, st.id, rec.recipe, rec.item, now)
                    end
                end
            end
        end
    end
    for item in pairs(orderProgressTrack) do
        if not activeItems[item] then orderProgressTrack[item] = nil end
    end
    for item in pairs(goalRuntime.stallDiagnostics) do
        if not activeItems[item] then goalRuntime.stallDiagnostics[item] = nil end
    end
    for epKey in pairs(p2.stallLogged) do
        if not activeStallEpisodes[epKey] then p2.stallLogged[epKey] = nil end
    end
end

local function computeCampChestSig(snap, campId, cache)
    local camp = snap and campId and snap.campById and snap.campById[campId]
    if not camp then return nil end
    local total = cache and cache[campId]
    if total == nil then
        total = 0
        for _, cnt in pairs(camp.stock or {}) do
            if type(cnt) == "number" then total = total + cnt end
        end
        if cache then cache[campId] = total end
    end
    return tostring(camp.storageKey or "") .. ":" .. tostring(total)
end

local function runSelfHealing(context, nextSnapshot)
    if not automation or blocked or not nextSnapshot or nextSnapshot.incomplete then return end
    local now = nextSnapshot.at or os.time()

    -- (a) 90s Stall Recovery: release stalled MOD-managed worker, exclude for 180s, and force redispatch
    local activeStallStations = {}
    local stallItems = {}
    for item in pairs((goalRuntime and goalRuntime.stallDiagnostics) or {}) do
        stallItems[#stallItems + 1] = item
    end
    table.sort(stallItems)
    for _, item in ipairs(stallItems) do
        local stall = goalRuntime.stallDiagnostics[item]
        local stId = stall and stall.station
        if stall and stall.code == "stall" and stId then
            local st = nextSnapshot.stationIds and nextSnapshot.stationIds[stId]
            if st and not st.energyWaiting and not st.cannotApproach and not p2.externalOccupied[stId] then
                activeStallStations[stId] = true
                local attempts = selfHealState.stallAttempts[stId] or 0
                if attempts < 2 then
                    if now - (selfHealState.stallLastAt[stId] or 0) >= 60 then
                        local releasedPalName = nil
                        local managedOnStation = {}
                        for instKey, entry in pairs(modManagedPals) do
                            if entry.stationId == stId then
                                managedOnStation[#managedOnStation + 1] = instKey
                            end
                        end
                        table.sort(managedOnStation)
                        local releasedCount = 0
                        for _, instKey in ipairs(managedOnStation) do
                            local entry = modManagedPals[instKey]
                            if entry and game.unassignWorker then
                                local okU, doneU, errU = pcall(game.unassignWorker, context, entry.campGuid, entry.workGuid, entry.palIdTable)
                                if okU and doneU then
                                    releasedCount = releasedCount + 1
                                    modManagedPals[instKey] = nil
                                    selfHealState.stallExcludedPals[stId] = selfHealState.stallExcludedPals[stId] or {}
                                    selfHealState.stallExcludedPals[stId][instKey] = now + 180
                                    if st.assignedPalIds and st.assignedPalIds[instKey] then
                                        st.assignedPalIds[instKey] = nil
                                        st.assignedWorkers = math.max(0, (st.assignedWorkers or 1) - 1)
                                    end
                                    if not releasedPalName then
                                        releasedPalName = entry.palName or instKey
                                    end
                                else
                                    log(("Self-heal stall unassign deferred for %s on %s: %s"):format(
                                        tostring(entry.palName or instKey), tostring(stId), tostring(okU and errU or doneU)))
                                end
                            end
                        end
                        if workforceOptState then
                            if workforceOptState.stationFailUntil then workforceOptState.stationFailUntil[stId] = nil end
                            if workforceOptState.stationFailCount then workforceOptState.stationFailCount[stId] = nil end
                        end
                        rt.justSubmittedOrder = true
                        selfHealState.stallAttempts[stId] = attempts + 1
                        selfHealState.stallLastAt[stId] = now
                        recordSelfHeal({
                            at = now,
                            kind = "stall_redispatch",
                            camp = stall.camp,
                            station = stId,
                            item = item,
                            pal = releasedPalName,
                            outcome = "recovered",
                            detail = releasedCount > 0 and "released_stalled_worker" or "cleared_backoff_retry",
                        })
                        log(("Self-heal stall redispatch (attempt %d/2): station=%s item=%s pal=%s"):format(
                            attempts + 1, tostring(stId), tostring(item), tostring(releasedPalName or "none")))
                    end
                elseif not selfHealState.stallEscalated[stId] and (now - (selfHealState.stallLastAt[stId] or 0) >= 60) then
                    selfHealState.stallEscalated[stId] = true
                    recordSelfHeal({
                        at = now,
                        kind = "stall_redispatch",
                        camp = stall.camp,
                        station = stId,
                        item = item,
                        outcome = "escalated",
                        detail = "max_stall_retries_reached",
                    })
                    log(("Self-heal stall escalated after %d attempts: station=%s item=%s"):format(
                        attempts, tostring(stId), tostring(item)))
                end
            end
        end
    end
    for stId in pairs(selfHealState.stallAttempts) do
        if not activeStallStations[stId] then
            selfHealState.stallAttempts[stId] = nil
            selfHealState.stallLastAt[stId] = nil
            selfHealState.stallEscalated[stId] = nil
        end
    end
    for stId, exMap in pairs(selfHealState.stallExcludedPals) do
        if type(exMap) == "table" then
            for instKey, untilTime in pairs(exMap) do
                if type(untilTime) ~= "number" or now >= untilTime then
                    exMap[instKey] = nil
                end
            end
            if next(exMap) == nil then
                selfHealState.stallExcludedPals[stId] = nil
            end
        else
            selfHealState.stallExcludedPals[stId] = nil
        end
    end

end

-- (d) Full-Chest Recovery Probe: run BEFORE collectReadyOutputs so newly freed chest space collects on the same tick
local function probeBlockedStationChests(nextSnapshot)
    if not nextSnapshot or nextSnapshot.incomplete or type(stationCollectBlocked) ~= "table" then return end
    local now = nextSnapshot.at or os.time()
    local blockedIds = {}
    for stId in pairs(stationCollectBlocked) do
        blockedIds[#blockedIds + 1] = stId
    end
    table.sort(blockedIds)
    local campStockCache = {}
    for _, stId in ipairs(blockedIds) do
        local st = nextSnapshot.stationIds and nextSnapshot.stationIds[stId]
        if st and st.camp then
            local sig = computeCampChestSig(nextSnapshot, st.camp, campStockCache)
            local prevSig = selfHealState.chestSig[stId]
            local lastProbe = selfHealState.chestProbeAt[stId] or 0
            if (prevSig ~= nil and sig ~= prevSig) or (now - lastProbe >= 45) then
                stationCollectCooldown[stId] = nil
                selfHealState.chestSig[stId] = sig
                selfHealState.chestProbeAt[stId] = now
            elseif prevSig == nil then
                selfHealState.chestSig[stId] = sig
                selfHealState.chestProbeAt[stId] = now
            end
        end
    end
    for stId in pairs(selfHealState.chestSig) do
        if not stationCollectBlocked[stId] then
            selfHealState.chestSig[stId] = nil
            selfHealState.chestProbeAt[stId] = nil
        end
    end
end

local function hasActiveUnmetGoal()
    if not goalList or #goalList == 0 then return false end
    local metMap = goalRuntime and goalRuntime.met
    for _, g in ipairs(goalList) do
        if g.enabled ~= false and not (g.batchCount ~= nil and g.completed == true) then
            local gid = g.id or (goalLoaded and goalMod.makeId(g.campId, g.itemId))
            if not (metMap and gid and metMap[gid] == true) then
                return true
            end
        end
    end
    return false
end

local function hasInFlightDelivery()
    for _, rec in pairs(deliveries) do
        if rec.kind ~= "T" and not rec.manual then return true end
    end
    return false
end

local BLOCKED_IDLE_CODES = {
    material = true,
    recipe = true,
    technology = true,
    access = true,
    station = true,
    delivery_stall = true,
    energy = true,
    path = true,
    workforce = true,
    suitability = true,
    pal = true,
    transport = true,
    fail = true,
    blocked = true,
}

local function isAllUnmetBlocked()
    if rt.planDirty or rt.cachedPlan ~= nil then return false end
    if not rt.cachedWhy or not rt.cachedWhy.code then return false end
    if rt.cachedWhy.phase == "ready" or rt.cachedWhy.phase == "prerequisite" or rt.cachedWhy.phase == "materials" then
        return false
    end
    if not BLOCKED_IDLE_CODES[rt.cachedWhy.code] then return false end
    local now = os.time()
    if rt.planRejectedExpiry ~= nil and now >= rt.planRejectedExpiry then
        return false
    end
    for _, entry in pairs(rejected) do
        if entry.expiry > now and entry.remoteCamp ~= nil then
            return false
        end
    end
    return true
end

local function backgroundScanInterval()
    if hasInFlightDelivery() or next(modManagedPals) ~= nil then
        return 8
    end
    if automation and hasActiveUnmetGoal() then
        if isAllUnmetBlocked() then
            return panel.isOpen() and 15 or 20
        end
        return 8
    end
    if panel.isOpen() then
        return 15
    end
    if automation then
        return 25
    end
    return nil
end

local function syncStationCollectBlocked(nextSnapshot)
    if not nextSnapshot or not nextSnapshot.stations then return end
    local now = nextSnapshot.at or os.time()
    for _, st in ipairs(nextSnapshot.stations) do
        if (st.outputCount or 0) == 0 then
            stationCollectBlocked[st.id] = nil
            stationCollectCooldown[st.id] = nil
            selfHealState.chestSig[st.id] = nil
            selfHealState.chestProbeAt[st.id] = nil
            st.collectBlockedReason = nil
        else
            local blk = stationCollectBlocked[st.id]
            if blk and blk.untilTime and now < blk.untilTime then
                st.collectBlockedReason = blk.reason
            else
                if blk then
                    stationCollectBlocked[st.id] = nil
                    selfHealState.chestSig[st.id] = nil
                    selfHealState.chestProbeAt[st.id] = nil
                end
                st.collectBlockedReason = nil
            end
        end
    end
end

-- Identifies crafting stations needed (directly or via up to 4-hop recipe prerequisites)
-- by currently enabled, non-completed, unmet goals. Used so collectReadyOutputs can safely
-- clear a manual canTransportOut==false residual output ONLY when an active goal needs that station.
local function neededStationsForActiveGoals(nextSnapshot)
    local needed = {}
    if not nextSnapshot or not nextSnapshot.stations then return needed end
    local disabledMap = cfg.disabledStations or {}
    local activeUnmetGoalIds = {}
    local queue = {}
    local visited = {}
    local function pushItem(itemId, depth)
        if not itemId or visited[itemId] or depth > 4 then return end
        visited[itemId] = true
        queue[#queue + 1] = { item = itemId, depth = depth }
    end
    local function markSameOutputStations(campId, itemId)
        for _, st in ipairs(nextSnapshot.stations) do
            if not disabledMap[st.id] and st.outputItem == itemId and (st.outputCount or 0) > 0
                and (campId == "*" or st.camp == campId) then
                needed[st.id] = true
            end
        end
    end
    if goalLoaded and type(goalList) == "table" and #goalList > 0 then
        for _, g in ipairs(goalList) do
            if g.enabled ~= false and g.itemId and not (g.batchCount ~= nil and g.completed == true) then
                local gid = g.id or goalMod.makeId(g.campId, g.itemId)
                local isMet = goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true
                local cur = goalMod.campStock(nextSnapshot, g.campId, g.itemId)
                local target = g.target or 0
                if not isMet and cur < target then
                    if gid then activeUnmetGoalIds[gid] = true end
                    markSameOutputStations(g.campId, g.itemId)
                    local pend = goalMod.campPending(nextSnapshot, g.campId, g.itemId)
                    if cur + pend < target then
                        pushItem(g.itemId, 0)
                    end
                end
            end
        end
    elseif type(goals) == "table" then
        for itemId, target in pairs(goals) do
            local cur = (nextSnapshot.stock and nextSnapshot.stock[itemId]) or 0
            if type(target) == "number" and cur < target then
                activeUnmetGoalIds["*:" .. itemId] = true
                markSameOutputStations("*", itemId)
                local pend = (nextSnapshot.pending and nextSnapshot.pending[itemId]) or 0
                if cur + pend < target then
                    pushItem(itemId, 0)
                end
            end
        end
    end

    -- Only honor prior-tick delivery diagnostics whose owning goal is still enabled, uncompleted, and unmet.
    local goalDiags = goalRuntime and goalRuntime.goalDiagnostics
    if type(goalDiags) == "table" then
        for gid, diag in pairs(goalDiags) do
            if activeUnmetGoalIds[gid] and type(diag) == "table" and diag.station
                and not disabledMap[diag.station]
                and (diag.code == "delivery" or diag.code == "delivery_stall") then
                needed[diag.station] = true
            end
        end
    end
    if #queue == 0 then return needed end

    local stationsByOutput = ensureSnapshotOutputIndex(nextSnapshot)
    local availMat = nil
    if planner and planner.materialStock then
        local okMat, matFn = pcall(planner.materialStock, nextSnapshot, goalList, { runtime = goalRuntime })
        if okMat and type(matFn) == "function" then availMat = matFn end
    end

    local head = 1
    while head <= #queue do
        local node = queue[head]
        head = head + 1
        local entries = stationsByOutput and stationsByOutput[node.item]
        if entries then
            for _, entry in ipairs(entries) do
                if not disabledMap[entry.station.id] then
                    needed[entry.station.id] = true
                    if node.depth < 4 then
                        for mat, units in pairs((entry.recipe and entry.recipe.materials) or {}) do
                            local needQty = math.max(1, tonumber(units) or 1)
                            local hasEnough = false
                            if availMat then
                                local okA, a = pcall(availMat, entry.station.camp, mat)
                                if okA and type(a) == "number" and a >= needQty then
                                    hasEnough = true
                                end
                            end
                            if not hasEnough then
                                pushItem(mat, node.depth + 1)
                            end
                        end
                    end
                end
            end
        end
    end
    return needed
end

local function collectReadyOutputs(context, nextSnapshot)
    syncStationCollectBlocked(nextSnapshot)
    if not automation or blocked or not nextSnapshot or nextSnapshot.incomplete then return false, false end
    if type(game.collectStationOutput) ~= "function" then return false, false end
    local now = nextSnapshot.at or os.time()
    local neededStations = nil
    local targets = {}
    for _, st in ipairs(nextSnapshot.stations or {}) do
        local isTracked = st.outputItem ~= nil and nextSnapshot.awaiting and nextSnapshot.awaiting[st.outputItem] == st.id
        local stationEnabled = (isTracked or not (cfg.disabledStations and cfg.disabledStations[st.id]))
            and not p2.externalOccupied[st.id]
        if st.model ~= nil and (st.queueCount or 0) == 0 and not st.queueUnknown
            and (st.outputCount or 0) > 0 and st.outputItem ~= nil
            and stationEnabled then
            local transportAllowed = isTracked or (st.canTransportOut ~= false)
            if not transportAllowed then
                if neededStations == nil then
                    neededStations = neededStationsForActiveGoals(nextSnapshot)
                end
                if neededStations[st.id] == true then
                    transportAllowed = true
                end
            end
            if transportAllowed then
                targets[#targets + 1] = st
            end
        end
    end
    local neededGathererItems = nil
    local computedNeededGatherer = false
    local function isGathererItemNeeded(itemId)
        if not itemId then return false end
        if not computedNeededGatherer then
            computedNeededGatherer = true
            neededGathererItems = {}
            if goalLoaded and type(goalList) == "table" and #goalList > 0 then
                for _, gl in ipairs(goalList) do
                    if gl.enabled ~= false and gl.itemId and not (gl.batchCount ~= nil and gl.completed == true) then
                        local gid = gl.id or goalMod.makeId(gl.campId, gl.itemId)
                        if not (goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true) then
                            local cur = goalMod.campStock(nextSnapshot, gl.campId, gl.itemId)
                            if cur < (gl.target or 0) then
                                neededGathererItems[gl.itemId] = true
                            end
                        end
                    end
                end
                if planner.collectMissingMaterials then
                    local _, planOpts = planningInputs(nextSnapshot)
                    if not isRemoteDispatchEnabled() then planOpts.onlyCamp = context.currentCamp end
                    planOpts.rejected = activeRejections(now, context.currentCamp)
                    local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, goalList, planOpts)
                    if okMiss and type(miss) == "table" then
                        for mat, qty in pairs(miss) do
                            if type(qty) == "number" and qty > 0 then
                                neededGathererItems[mat] = true
                            end
                        end
                    end
                end
            end
        end
        return neededGathererItems[itemId] == true
    end
    for _, g in ipairs(nextSnapshot.gatherers or {}) do
        if g.model ~= nil and (g.kind == "gatherer" or g.kind == "multi_product")
            and (g.outputCount or 0) > 0 and g.outputItem ~= nil
            and not (cfg.disabledStations and cfg.disabledStations[g.id]) then
            local lastCollect = selfHealState.gathererCollectAt[g.id] or 0
            if (g.outputCount or 0) >= 100
                or (now - lastCollect) >= 32
                or isGathererItemNeeded(g.outputItem) then
                targets[#targets + 1] = g
            end
        end
    end
    if #targets == 0 then return false, false end

    local collectedAny = false
    local attempts = 0
    for _, st in ipairs(targets) do
        if attempts >= 2 then break end
        local cooldownUntil = stationCollectCooldown[st.id]
        local remoteEnabled = isRemoteDispatchEnabled()
        local allowedCamp = (st.camp == context.currentCamp) or remoteEnabled
        local heldByOtherOrder = st.outputItem ~= nil
            and journal.holdsStock(nextSnapshot, st.outputItem, st.camp)
            and (not nextSnapshot.awaiting or nextSnapshot.awaiting[st.outputItem] ~= st.id)
        if allowedCamp and not heldByOtherOrder and (not cooldownUntil or now >= cooldownUntil) then
            attempts = attempts + 1
            local rpcAttempted = false
            local execOpts = {
                remoteDispatch = remoteEnabled,
                experimentalRemoteDispatch = remoteEnabled,
                onBeforeRpc = function() rpcAttempted = true end,
            }
            local ok, received, movedItemOrReason, failCode = pcall(game.collectStationOutput, context, nextSnapshot, st, execOpts)
            if not ok then
                if not rpcAttempted then
                    stationCollectCooldown[st.id] = now + 60
                    log(("Station output collect deferred before RPC station=%s camp=%s item=%s: %s"):format(
                        tostring(st.id), tostring(st.camp), tostring(st.outputItem), tostring(received)))
                else
                    automation = false
                    local item = st.outputItem or "Unknown"
                    local rec = st.outputItem and deliveries[st.outputItem]
                    if rec and rec.kind == "P" and rec.first == st.id then
                        rec.manual = true
                        rec.reasonCode = "collect_unconfirmed"
                        nextSnapshot.manualReview[rec.item] = true
                        blocked = "订单待核验 · " .. rec.item
                        pcall(saveJournal)
                    else
                        if st.outputItem and st.outputItem:match("^[%w_%-]+$") and not deliveries[false] then
                            deliveries[false] = {
                                kind = "T", item = st.outputItem, first = st.camp, second = st.camp,
                                count = math.max(1, tonumber(st.outputCount) or 1), baseline = 0,
                                manual = true, reasonCode = "collect_unconfirmed",
                            }
                            pcall(saveJournal)
                        end
                        nextSnapshot.manualReview[item] = true
                        blocked = "设备入箱待核验 · " .. tostring(item)
                    end
                    log(("Station output collect conservation error station=%s camp=%s item=%s: %s"):format(
                        tostring(st.id), tostring(st.camp), tostring(item), tostring(received)))
                    return collectedAny, true
                end
            elseif type(received) == "number" and received > 0 then
                local wasBlocked = stationCollectBlocked[st.id] ~= nil
                stationCollectCooldown[st.id] = nil
                stationCollectBlocked[st.id] = nil
                selfHealState.chestSig[st.id] = nil
                selfHealState.chestProbeAt[st.id] = nil
                st.collectBlockedReason = nil
                if st.kind == "gatherer" or st.kind == "multi_product" then
                    selfHealState.gathererCollectAt[st.id] = now
                end
                local item = type(movedItemOrReason) == "string" and movedItemOrReason or st.outputItem
                if wasBlocked then
                    recordSelfHeal({
                        at = now,
                        kind = "chest_probe",
                        camp = st.camp,
                        station = st.id,
                        item = item,
                        outcome = "recovered",
                        detail = "chest_space_available",
                    })
                    log(("Self-heal chest probe recovered: station=%s camp=%s item=%s count=%d"):format(
                        tostring(st.id), tostring(st.camp), tostring(item), received))
                end
                if item then
                    local camp = nextSnapshot.campById and nextSnapshot.campById[st.camp]
                    if camp and camp.stock then
                        camp.stock[item] = (camp.stock[item] or 0) + received
                    end
                    if nextSnapshot.stock then
                        nextSnapshot.stock[item] = (nextSnapshot.stock[item] or 0) + received
                    end
                    if st.outputItem == item then
                        st.outputCount = math.max(0, (st.outputCount or 0) - received)
                        if st.outputCount == 0 then st.outputItem = nil end
                    end
                    if st.kind == nil and nextSnapshot.buffered and nextSnapshot.buffered[item] then
                        local remBuf = math.max(0, nextSnapshot.buffered[item] - received)
                        nextSnapshot.buffered[item] = remBuf > 0 and remBuf or nil
                    end
                    if st.kind == nil and (st.outputCount or 0) == 0 and (st.queueCount or 0) == 0 then
                        if st.activeRecipe and st.model and st.model.GetCurrentRecipeId then
                            local okRec, liveRec = pcall(function() return game.name(st.model:GetCurrentRecipeId()) end)
                            if okRec and liveRec == nil then
                                st.activeRecipe = nil
                            end
                        end
                        if not st.activeRecipe then
                            st.idle = true
                        end
                    end
                end
                collectedAny = true
                log(("Station output collected to chest: station=%s camp=%s item=%s count=%d"):format(
                    tostring(st.id), tostring(st.camp), tostring(item), received))
            else
                local isHardBlock = failCode == "transport"
                    or movedItemOrReason == "原版未允许直接搬运出设备，等待帕鲁搬运"
                    or movedItemOrReason == "请在单人或房主模式下使用"
                if isHardBlock then
                    stationCollectCooldown[st.id] = now + 120
                    if st.kind == nil then
                        local why = (type(movedItemOrReason) == "string" and movedItemOrReason ~= "")
                            and movedItemOrReason or "仓库已满或无法自动入箱"
                        stationCollectBlocked[st.id] = { untilTime = now + 120, reason = why }
                        selfHealState.chestSig[st.id] = computeCampChestSig(nextSnapshot, st.camp)
                        selfHealState.chestProbeAt[st.id] = now
                        st.collectBlockedReason = why
                        log(("Station output collect blocked: station=%s camp=%s item=%s reason=%s"):format(
                            tostring(st.id), tostring(st.camp), tostring(st.outputItem), why))
                    end
                elseif failCode == "access" then
                    stationCollectCooldown[st.id] = now + 10
                elseif st.kind ~= nil then
                    stationCollectCooldown[st.id] = now + 120
                end
            end
        end
    end
    return collectedAny, false
end

local function buildDispatchPriorities(nextSnapshot, missingMaterials)
    local stationPriorities = {}
    local materialPriorities = {}
    local itemWeight = {}
    local readySkips = goalRuntime and goalRuntime.readySkips or {}
    local goalDiags = goalRuntime and goalRuntime.goalDiagnostics or {}
    local stallDiags = goalRuntime and goalRuntime.stallDiagnostics or {}
    for _, g in ipairs(goalList or {}) do
        if g.enabled ~= false and g.itemId and not (g.batchCount ~= nil and g.completed == true) then
            local gid = g.id or (goalLoaded and goalMod.makeId(g.campId, g.itemId))
            if not (goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true) then
                local overdue = (gid and (readySkips[gid] or 0) >= 4) and (1000 + (readySkips[gid] or 0) * 10) or 0
                local prio = (g.priority or 0) * 100
                local cur = goalLoaded and goalMod.campStock(nextSnapshot, g.campId, g.itemId) or 0
                local target = math.max(1, tonumber(g.target) or 1)
                local urgency = math.max(0, math.min(50, math.floor((target - cur) / target * 50)))
                local w = overdue + prio + urgency + 10
                if not itemWeight[g.itemId] or w > itemWeight[g.itemId] then
                    itemWeight[g.itemId] = w
                end
                local diag = gid and goalDiags[gid]
                if diag then
                    if diag.station and (not stationPriorities[diag.station] or w > stationPriorities[diag.station]) then
                        stationPriorities[diag.station] = w
                    end
                    if diag.item and (not itemWeight[diag.item] or w > itemWeight[diag.item]) then
                        itemWeight[diag.item] = w
                    end
                end
            end
        end
    end
    for _, st in ipairs((nextSnapshot and nextSnapshot.stations) or {}) do
        if st.id and st.queueItem then
            local w = itemWeight[st.queueItem] or 0
            if stallDiags[st.queueItem] then w = w + 500 end
            if w > 0 and (not stationPriorities[st.id] or w > stationPriorities[st.id]) then
                stationPriorities[st.id] = w
            end
        end
    end
    for mat, qty in pairs(missingMaterials or {}) do
        if type(qty) == "number" and qty > 0 then
            materialPriorities[mat] = (itemWeight[mat] or 0) + math.min(50, qty)
        end
    end
    return stationPriorities, materialPriorities
end

local function runPalAutoDispatch(context, nextSnapshot, allowAssign)
    if not workforceLoaded or not workforce.scanLiveWorkers then return false end
    local hasManaged = next(modManagedPals) ~= nil
    local hasActiveQueue = false
    for _, st in ipairs((nextSnapshot and nextSnapshot.stations) or {}) do
        if (st.queueCount or 0) > 0 then
            hasActiveQueue = true
            break
        end
    end
    local allow = allowAssign and (cfg.palAutoDispatch ~= false)
    local missingMaterials = nil
    local computedMissing = false
    local function loadMissingMaterials()
        if computedMissing then return missingMaterials end
        computedMissing = true
        if goalLoaded and #goalList > 0 and planner.collectMissingMaterials then
            local _, planOpts = planningInputs(nextSnapshot)
            if not isRemoteDispatchEnabled() then planOpts.onlyCamp = context.currentCamp end
            planOpts.rejected = activeRejections(nil, context.currentCamp)
            local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, goalList, planOpts)
            if okMiss and type(miss) == "table" then missingMaterials = miss end
        end
        return missingMaterials
    end
    local needsPower = false
    if allow and type(nextSnapshot.generators) == "table" and #nextSnapshot.generators > 0 then
        local campEnergyWait = {}
        for _, st in ipairs(nextSnapshot.stations or {}) do
            if st.energyWaiting == true and st.camp then campEnergyWait[st.camp] = true end
        end
        for _, g in ipairs(nextSnapshot.gatherers or {}) do
            if g.energyWaiting == true and g.camp then campEnergyWait[g.camp] = true end
        end
        for _, gen in ipairs(nextSnapshot.generators) do
            if gen.workGuid ~= nil
                and not (cfg.disabledStations and cfg.disabledStations[gen.id])
                and not gen.cannotApproach
                and (gen.workState == nil or gen.workState == 1)
                and (gen.assignedWorkers or 0) < math.max(1, gen.maxWorkers or 1)
                and ((gen.camp and campEnergyWait[gen.camp]) or (type(gen.energyRatio) == "number" and gen.energyRatio < 0.25 and (gen.assignedWorkers or 0) == 0)) then
                needsPower = true
                break
            end
        end
    end
    if not hasManaged and not hasActiveQueue and not needsPower then
        local needsGathering = false
        local hasRawFacilities = #(nextSnapshot.gatherers or {}) > 0 or #(nextSnapshot.ranches or {}) > 0
        if allow and hasActiveUnmetGoal() and hasRawFacilities then
            local miss = loadMissingMaterials()
            if miss and next(miss) ~= nil then
                for _, g in ipairs(nextSnapshot.gatherers or {}) do
                    if g.productItem and (miss[g.productItem] or 0) > 0
                        and not (cfg.disabledStations and cfg.disabledStations[g.id])
                        and (not workforceOptLoaded or not workforceOpt.canStaffGatherer or workforceOpt.canStaffGatherer(g)) then
                        needsGathering = true
                        break
                    end
                end
                if not needsGathering then
                    for _, r in ipairs(nextSnapshot.ranches or {}) do
                        if not (cfg.disabledStations and cfg.disabledStations[r.id])
                            and r.isWorkable ~= false
                            and (r.workState == nil or r.workState == 1)
                            and not r.cannotApproach and not r.energyWaiting
                            and (r.assignedWorkers or 0) < math.max(1, r.maxWorkers or 1) then
                            needsGathering = true
                            break
                        end
                    end
                end
            end
        end
        if not needsGathering then
            return false
        end
    end
    local okScan, scanned = pcall(workforce.scanLiveWorkers, context, nextSnapshot)
    if not okScan or not scanned then return false end
    workforceSnapshot = scanned
    if not workforceOptLoaded or not workforceOpt.dispatchPlan then return true end
    if not allowAssign and not hasManaged then return true end
    local now = nextSnapshot.at or os.time()
    loadMissingMaterials()
    local stationPriorities, materialPriorities = buildDispatchPriorities(nextSnapshot, missingMaterials)
    local okPlan, dPlan = pcall(workforceOpt.dispatchPlan, nextSnapshot, workforceSnapshot, modManagedPals, workforceOptState, {
        conflicts = detectedConflicts,
        palAutoDispatch = allow,
        disabledStations = cfg.disabledStations,
        externalOccupied = p2.externalOccupied,
        missingMaterials = missingMaterials,
        stationPriorities = stationPriorities,
        materialPriorities = materialPriorities,
        stallExcludedPals = selfHealState.stallExcludedPals,
        requirePalIdTable = true,
        deferDwell = true,
        now = now,
        maxPerTick = 2,
    })
    if not okPlan or not dPlan then return true end
    for _, u in ipairs(dPlan.unassigns or {}) do
        if u.skipRpc == true then
            local dropKey = u.instKey or u.dwellKey
            if dropKey then modManagedPals[dropKey] = nil end
            if u.reason == "reallocated_to_power" then
                recordSelfHeal({
                    at = now,
                    kind = "power_emergency",
                    camp = u.campKey,
                    station = u.targetStationId or u.stationId,
                    item = u.productItem,
                    pal = u.palName,
                    outcome = "recovered",
                    detail = "reallocated_to_power",
                })
            end
            log(("Pal auto-dispatch dropped tracking for %s (%s)"):format(
                tostring(u.palName or u.instKey), tostring(u.reason or "reconciled")))
        elseif game.unassignWorker then
            local okU, doneU, errU = pcall(game.unassignWorker, context, u.campGuid, u.workGuid, u.palIdTable)
            if okU and doneU then
                modManagedPals[u.instKey] = nil
                if u.reason == "reallocated_to_power" then
                    recordSelfHeal({
                        at = now,
                        kind = "power_emergency",
                        camp = u.campKey,
                        station = u.targetStationId or u.stationId,
                        item = u.productItem,
                        pal = u.palName,
                        outcome = "recovered",
                        detail = "reallocated_to_power",
                    })
                end
                log(("Pal auto-dispatch unassigned %s (%s)"):format(tostring(u.palName or u.instKey), tostring(u.reason or "done")))
            else
                log("Pal auto-dispatch unassign deferred: " .. tostring(okU and errU or doneU))
            end
        end
    end
    if allow and dPlan.mode == "active" and game.assignWorker then
        local palByInst = {}
        if workforceSnapshot and workforceSnapshot.camps then
            for _, workers in pairs(workforceSnapshot.camps) do
                for _, p in ipairs(workers) do
                    if p.instKey then palByInst[p.instKey] = p end
                end
            end
        end
        workforceOptState.lastChangeAt = workforceOptState.lastChangeAt or {}
        for _, a in ipairs(dPlan.assigns or {}) do
            local okA, doneA, errA = pcall(game.assignWorker, context, a.campGuid, a.workGuid, a.palIdTable, {
                palAutoDispatch = true,
            })
            if okA and doneA then
                if a.dwellKey then workforceOptState.lastChangeAt[a.dwellKey] = now end
                local palObj = palByInst[a.instKey]
                local dispName = palDisplayName(context, palObj, a.palName)
                modManagedPals[a.instKey] = {
                    instKey = a.instKey,
                    campKey = a.campKey,
                    campGuid = a.campGuid,
                    stationId = a.stationId,
                    stationMasterId = a.stationMasterId,
                    workId = a.workId,
                    workGuid = a.workGuid,
                    palIdTable = a.palIdTable,
                    palName = dispName,
                    characterId = palObj and palObj.characterId or nil,
                    suit = a.suit,
                    rank = a.rank,
                    kind = a.kind or "craft",
                    productItem = a.productItem,
                    assignedAt = now,
                }
                local suitName = suitabilityLabel(a.suit, false) or tostring(a.suit)
                if a.kind == "power" then
                    rt.lastPalDispatchNote = ("紧急供电：已派 %s → %s (Lv.%d)"):format(tostring(dispName), suitName, a.rank or 1)
                    recordSelfHeal({
                        at = now,
                        kind = "power_emergency",
                        camp = a.campKey,
                        station = a.stationId,
                        pal = dispName,
                        outcome = "recovered",
                        detail = "dispatched_power_pal",
                    })
                elseif (a.kind == "gather" or a.kind == "farm" or a.kind == "ranch") and a.productItem then
                    local verb = a.kind == "farm" and "农作" or (a.kind == "ranch" and "牧场产出" or "采集")
                    rt.lastPalDispatchNote = ("已派 %s %s %s (%sLv.%d)"):format(
                        tostring(dispName), verb, itemLabel(context, a.productItem), suitName, a.rank or 1)
                else
                    rt.lastPalDispatchNote = ("已指派 %s → %s (Lv.%d)"):format(tostring(dispName), suitName, a.rank or 1)
                end
                log(("Pal auto-dispatch assigned (%s) %s -> camp=%s station=%s suit=%s Lv.%d spd=%s"):format(
                    tostring(a.kind or "craft"), tostring(dispName), tostring(a.campKey), tostring(a.stationId), suitName, a.rank or 1, tostring(a.speed or 0)))
            else
                log("Pal auto-dispatch assign skipped: " .. tostring(okA and errA or doneA))
            end
        end
    end
    return true
end

local function runExpeditionCycle(context, nextSnapshot, missingMaterials, forceRunNow)
    if forceRunNow then
        selfHealState.expSkipCount = 0
        selfHealState.expBackoffUntil = 0
    end
    if not nextSnapshot or type(nextSnapshot.expeditions) ~= "table" or #nextSnapshot.expeditions == 0 then
        if forceRunNow then
            rt.lastPalDispatchNote = "当前据点未检测到已建成的帕鲁远征所。"
        end
        return
    end
    local now = nextSnapshot.at or os.time()
    if not forceRunNow and now < (selfHealState.expBackoffUntil or 0) then
        return
    end
    workforceOptState.expeditionAt = workforceOptState.expeditionAt or {}
    local gatherableSet = {}
    local canAssign = cfg.palAutoDispatch ~= false
        and #detectedConflicts == 0 and workforceOptLoaded and workforceOpt.canStaffGatherer
    for _, g in ipairs(nextSnapshot.gatherers or {}) do
        if g.productItem and not (cfg.disabledStations and cfg.disabledStations[g.id])
            and not g.cannotApproach and not g.energyWaiting then
            local farmGrowing = g.kind == "farm" and g.cropState == 3
            if farmGrowing or (g.isWorkable ~= false and ((g.assignedWorkers or 0) > 0 or (canAssign and workforceOpt.canStaffGatherer(g)))) then
                gatherableSet[g.productItem] = true
            end
        end
    end
    if workforceLoaded and workforce.ranchSupplyItems then
        local staffWf = (cfg.palAutoDispatch ~= false and #detectedConflicts == 0) and workforceSnapshot or nil
        local okR, rItems = pcall(workforce.ranchSupplyItems, nextSnapshot, staffWf, cfg.disabledStations)
        if okR and type(rItems) == "table" then
            for itemId in pairs(rItems) do
                gatherableSet[itemId] = true
            end
        end
    end
    if not forceRunNow then
        local needNonLocal = false
        for mat, qty in pairs(missingMaterials or {}) do
            if type(qty) == "number" and qty > 0 and not gatherableSet[mat] then
                needNonLocal = true
                break
            end
        end
        if not needNonLocal then return end
        for _, exp in ipairs(nextSnapshot.expeditions) do
            if exp.state == 2 or exp.state == 3 then return end
        end
    end

    if not game.startExpedition then return end
    local launched, lastErr, triedReady = false, nil, false
    for _, exp in ipairs(nextSnapshot.expeditions) do
        local lastExp = workforceOptState.expeditionAt[exp.id]
        if exp.state == 1 and (forceRunNow or not lastExp or (now - lastExp) >= 60) then
            triedReady = true
            if game.resolveExpeditionDetails then
                pcall(game.resolveExpeditionDetails, context, exp)
            end
            local picked = workforceOptLoaded and workforceOpt.selectExpeditionMission
                and workforceOpt.selectExpeditionMission(exp, missingMaterials, gatherableSet,
                    { allowFallback = forceRunNow, externalOnly = not forceRunNow })
                or (forceRunNow and exp.targetMissionId and { missionId = exp.targetMissionId, fallback = true } or nil)
            workforceOptState.expeditionAt[exp.id] = now
            if picked and picked.missionId then
                local okE, doneE, msgE = pcall(game.startExpedition, context, exp, {
                    autoExpedition = true,
                    missionId = picked.missionId,
                    requireMissionMatch = not forceRunNow,
                })
                if okE and doneE then
                    launched = true
                    selfHealState.expSkipCount = 0
                    selfHealState.expBackoffUntil = 0
                    rt.lastExpeditionError = nil
                    exp.state = 2
                    exp.targetMissionId = picked.missionId
                    local matchStr = ""
                    if picked.matched and #picked.matched > 0 then
                        matchStr = "（补缺：" .. itemLabel(context, picked.matched[1]) .. "）"
                    end
                    local missionLabel = (game.missionLabel and game.missionLabel(context, picked.missionId))
                        or tostring(picked.missionId)
                    rt.lastPalDispatchNote = ("已派遣远征：%s%s"):format(missionLabel, matchStr)
                    log(("Expedition started: %s mission=%s hasUi=%s"):format(
                        tostring(exp.id), tostring(picked.missionId), tostring(exp.hasUiModel)))
                    break
                else
                    lastErr = tostring(okE and msgE or doneE)
                    log(("Expedition skipped (%s): %s"):format(tostring(exp.id), lastErr))
                end
            elseif forceRunNow then
                lastErr = "未检测到可选远征任务（请靠近或打开一次远征所界面）"
            end
        end
    end
    if not launched and not forceRunNow and triedReady then
        selfHealState.expSkipCount = (selfHealState.expSkipCount or 0) + 1
        local delay = math.min(600, 60 * (2 ^ math.min(4, selfHealState.expSkipCount - 1)))
        selfHealState.expBackoffUntil = now + delay
    end
    if not launched and lastErr then
        rt.lastExpeditionError = lastErr
        rt.lastPalDispatchNote = "远征派遣提示：" .. lastErr
    end
end

local function discardNativeSnapshotRefs(nextSnapshot)
    for _, station in ipairs(nextSnapshot.stations) do station.model = nil end
    for _, gatherer in ipairs(nextSnapshot.gatherers or {}) do gatherer.model = nil end
    for _, ranch in ipairs(nextSnapshot.ranches or {}) do ranch.model = nil end
    for _, gen in ipairs(nextSnapshot.generators or {}) do gen.model = nil end
    for _, exp in ipairs(nextSnapshot.expeditions or {}) do exp.model = nil; exp.uiModel = nil end
    for _, camp in ipairs(nextSnapshot.camps) do camp.containers = nil end
end

local function formatSnapshotTimings(t)
    if type(t) ~= "table" then return "" end
    return ("camps=%.1f stgFind=%.1f stgScan=%.1f(raw=%d camp=%d slots=%d/%d) stnFind=%.1f stnScan=%.1f cat=%.1f avail=%.1f gath=%.1f exp=%.1f"):format(
        t.campsMs or 0, t.storageFindMs or 0, t.storageScanMs or 0,
        t.rawChests or 0, t.campChests or 0, t.nonEmptySlots or 0, t.totalSlots or 0,
        t.stationsFindMs or 0, t.stationsScanMs or 0,
        t.catalogMs or 0, t.availMs or 0, t.gatherersMs or 0, t.expeditionsMs or 0)
end

local function refreshImpl(context, scheduled, inspect, manual, forceExpedition, forceRecipeReload)
    local totalStart = os.clock()
    if (forceRecipeReload or not snapshot) and game.invalidateRecipeEligibility then
        game.invalidateRecipeEligibility()
    end
    local snapStart = os.clock()
    local nextSnapshot = game.snapshot(context)
    local snapMs = (os.clock() - snapStart) * 1000
    rt.lastAutoScanAt = os.clock()
    if manual then
        log(("Manual inventory scan elapsed=%.1f ms camps=%d chests=%d stations=%d incomplete=%s"):format(
            snapMs, #nextSnapshot.camps, nextSnapshot.chests,
            #nextSnapshot.stations, tostring(nextSnapshot.incomplete == true)))
    end
    nextSnapshot.at = os.time()
    if inspect or not snapshot or #nextSnapshot.camps ~= #snapshot.camps or nextSnapshot.chests ~= snapshot.chests
        or #nextSnapshot.stations ~= #snapshot.stations or #(nextSnapshot.gatherers or {}) ~= #(snapshot.gatherers or {})
        or #(nextSnapshot.expeditions or {}) ~= #(snapshot.expeditions or {}) or nextSnapshot.incomplete ~= snapshot.incomplete then
        local recipeCount = 0
        for _ in pairs(nextSnapshot.recipes) do recipeCount = recipeCount + 1 end
        log(("Scan camps=%d chests=%d stations=%d gatherers=%d expeditions=%d recipes=%d incomplete=%s"):format(
            #nextSnapshot.camps, nextSnapshot.chests, #nextSnapshot.stations,
            #(nextSnapshot.gatherers or {}), #(nextSnapshot.expeditions or {}),
            recipeCount, tostring(nextSnapshot.incomplete == true)))
        for idx, exp in ipairs(nextSnapshot.expeditions or {}) do
            log(("Expedition[%d] id=%s state=%s target=%s"):format(
                idx, tostring(exp.id), tostring(exp.state), tostring(exp.targetMissionId)))
        end
    end
    local wasAutomation = automation
    local recStart = os.clock()
    if nextSnapshot and not nextSnapshot.incomplete then
        local nowOwn = nextSnapshot.at or os.time()
        local okOwn, extMap, newConflicts, interfered = pcall(
            journal.observeStationOwnership, p2.ownership, nextSnapshot, deliveries, nowOwn, 180)
        if okOwn then
            p2.externalOccupied = type(extMap) == "table" and extMap or {}
            local extCount = 0
            for _ in pairs(p2.externalOccupied) do extCount = extCount + 1 end
            p2.externalConflictCount = extCount
            for _, c in ipairs(newConflicts or {}) do
                log(("External station ownership conflict: kind=%s camp=%s station=%s item=%s expected=%s actual=%s"):format(
                    tostring(c.kind), tostring(c.camp), tostring(c.station), tostring(c.item),
                    tostring(c.expectedRecipe or c.expectedCount or "-"),
                    tostring(c.actualRecipe or c.actualCount or "-")))
            end
            local interferedChanged = false
            for item, info in pairs(interfered or {}) do
                if type(info) == "table" and info.kind == "recipe_changed" then
                    local rec = deliveries[item]
                    if type(rec) == "table" and rec.kind == "P" and not rec.manual then
                        local camp = rec.second and nextSnapshot.campById and nextSnapshot.campById[rec.second]
                        local topologyOk = camp ~= nil and camp.storageKey == rec.storageKey
                        local campStock = (topologyOk and camp.stock and camp.stock[rec.item or item]) or 0
                        local received = topologyOk and math.max(0, campStock - (rec.baseline or 0)) or 0
                        if topologyOk and received < (rec.count or 0) then
                            rec.manual = true
                            rec.reasonCode = "external_conflict"
                            rec.reason = t("review_reason_external_conflict")
                            interferedChanged = true
                            log(("Order marked for manual review (external recipe change): item=%s station=%s expected=%s actual=%s"):format(
                                tostring(item), tostring(info.station), tostring(info.expectedRecipe), tostring(info.actualRecipe)))
                        end
                    end
                end
            end
            if interferedChanged then
                local okSave, errSave = pcall(saveJournal)
                if not okSave then
                    log("Failed to save journal after external conflict: " .. tostring(errSave))
                end
            end
        end
    end
    local awaitingSubmission = reconcileDeliveries(nextSnapshot)
    if automation and scheduled and not blocked and not nextSnapshot.incomplete then
        pcall(probeBlockedStationChests, nextSnapshot)
        local collectedAny, collectFailed = collectReadyOutputs(context, nextSnapshot)
        if collectedAny and not collectFailed then
            awaitingSubmission = reconcileDeliveries(nextSnapshot)
        end
    else
        syncStationCollectBlocked(nextSnapshot)
    end
    updateOrderStalls(nextSnapshot)
    if automation and scheduled and not blocked and not nextSnapshot.incomplete then
        local okHeal, errHeal = pcall(runSelfHealing, context, nextSnapshot)
        if not okHeal then
            log("Self-healing cycle error: " .. tostring(errHeal))
        end
    end
    if goalLoaded then
        goalMod.pruneFailures(goalRuntime, nextSnapshot.at)
        goalRuntime.goalDiagnostics = goalRuntime.goalDiagnostics or {}
        if #goalList > 0 and not nextSnapshot.incomplete then
            local evalRes = goalMod.evaluate(nextSnapshot, goalList, goalRuntime, {
                defaultHysteresisPct = cfg.goalHysteresisPct or 10,
                diagnostic = ui.lastDiagnostic,
                automation = automation,
            })
            local anyJustCompleted = false
            for _, row in ipairs(evalRes and evalRes.rows or {}) do
                if row.justCompleted == true then anyJustCompleted = true; break end
            end
            if anyJustCompleted and snapshotProfile then
                local okPersist, errPersist = pcall(persistGoalList, snapshotProfile)
                if not okPersist then
                    log("Failed to persist completed batch goal: " .. tostring(errPersist))
                end
            end
        end
    end
    local reconcileMs = (os.clock() - recStart) * 1000
    local planMs = 0
    local plannedInRefresh, refreshPlan, refreshWhy, refreshNextExpiry = false, nil, nil, nil
    if automation and scheduled then
        local planStart = os.clock()
        local onlyCamp
        if not isRemoteDispatchEnabled() then onlyCamp = context.currentCamp end
        if awaitingSubmission then
            rt.lastTickMessage = "原版订单待确认 · 暂缓新请求"
        elseif not onlyCamp and not isRemoteDispatchEnabled() then
            rt.lastTickMessage = "等待进入生产据点"
        else
            local activeGoals, planOpts = planningInputs(nextSnapshot)
            local activeRej, nextExpiry = activeRejections(nextSnapshot.at, context.currentCamp)
            goalRuntime.goalDiagnostics = {}
            planOpts.goalDiagnostics = goalRuntime.goalDiagnostics
            local action, why
            if goalLoaded and #goalList > 0 and planner.nextForGoals then
                action, why = planner.nextForGoals(nextSnapshot, goalList, activeRej, onlyCamp, planOpts)
                if not nextSnapshot.incomplete then
                    goalMod.recordArbitration(goalRuntime, action and action.goalId, goalRuntime.goalDiagnostics, action and action.sharedGoalIds)
                end
            else
                action, why = planner.next(nextSnapshot, activeGoals, activeRej, onlyCamp, planOpts)
            end
            if action then
                rt.lastPlanIdleLogKey = nil
                rt.lastTickMessage = execute(context, nextSnapshot, action)
            else
                rt.lastTickMessage = why.message
                plannedInRefresh = true
                refreshPlan, refreshWhy, refreshNextExpiry = nil, why, nextExpiry
                local idleKey = ("%s|%s|%s|%s|%s"):format(
                    tostring(context.currentCamp), tostring(isRemoteDispatchEnabled()),
                    tostring(why and why.item), tostring(why and why.code), tostring(why and why.message))
                if manual or idleKey ~= rt.lastPlanIdleLogKey then
                    rt.lastPlanIdleLogKey = idleKey
                    log(("Plan idle: playerCamp=%s remote=%s item=%s goal=%s code=%s reason=%s"):format(
                        tostring(context.currentCamp), tostring(isRemoteDispatchEnabled()),
                        tostring(why and why.item), tostring(why and why.goal),
                        tostring(why and why.code), tostring(why and why.message)))
                end
            end
        end
        planMs = (os.clock() - planStart) * 1000
    end
    local nowHeavySec = nextSnapshot.at or os.time()
    local heavyConsecutive = selfHealState.heavyDeferredConsecutive or 0
    local deferHeavySteps = scheduled and not manual and not forceExpedition and not rt.justSubmittedOrder
        and snapMs >= 60 and heavyConsecutive < 1 and (nowHeavySec - rt.lastWorkforceScanAt) < 32
    if deferHeavySteps then
        selfHealState.heavyDeferredConsecutive = heavyConsecutive + 1
    else
        selfHealState.heavyDeferredConsecutive = 0
    end
    local wfStart = os.clock()
    if wasAutomation and not automation and next(modManagedPals) ~= nil then
        pcall(releaseAllModManagedPals, context, "auto_paused")
    end
    if not nextSnapshot.incomplete and not deferHeavySteps then
        local nowSec = nextSnapshot.at or os.time()
        local bypassThrottle = rt.justSubmittedOrder == true
        rt.justSubmittedOrder = false
        if automation and scheduled then
            if bypassThrottle or (nowSec - rt.lastWorkforceScanAt) >= 16 then
                local okWfRun, didScan = pcall(runPalAutoDispatch, context, nextSnapshot, true)
                if okWfRun and didScan == true then
                    rt.lastWorkforceScanAt = nowSec
                end
            end
        elseif (not (workforceSnapshot and workforceSnapshot.readable) or next(modManagedPals) ~= nil)
            and (nowSec - rt.lastWorkforceScanAt) >= 16 then
            local okWfRun, didScan = pcall(runPalAutoDispatch, context, nextSnapshot, false)
            if okWfRun and didScan == true then
                rt.lastWorkforceScanAt = nowSec
            end
        end
    end
    local workforceMs = (os.clock() - wfStart) * 1000
    local expeditionMs = 0
    local nowExpSec = nextSnapshot.at or os.time()
    if not deferHeavySteps
        and (forceExpedition or (automation and scheduled and cfg.experimentalAutoExpedition == true and nowExpSec >= (selfHealState.expBackoffUntil or 0)))
        and not nextSnapshot.incomplete then
        local expStart = os.clock()
        local missingMaterials = nil
        if goalLoaded and #goalList > 0 and planner.collectMissingMaterials then
            local _, planOpts = planningInputs(nextSnapshot)
            if not isRemoteDispatchEnabled() then planOpts.onlyCamp = context.currentCamp end
            planOpts.rejected = activeRejections(nil, context.currentCamp)
            local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, goalList, planOpts)
            if okMiss and type(miss) == "table" then missingMaterials = miss end
        end
        pcall(runExpeditionCycle, context, nextSnapshot, missingMaterials, forceExpedition == true)
        expeditionMs = (os.clock() - expStart) * 1000
    end
    discardNativeSnapshotRefs(nextSnapshot)
    snapshot = nextSnapshot
    if plannedInRefresh and not blocked then
        rt.cachedPlan, rt.cachedWhy = refreshPlan, refreshWhy
        rt.planCamp = context.currentCamp
        rt.planRejectedExpiry = refreshNextExpiry
        rt.planDirty = false
        ui.lastDiagnostic = refreshWhy
        updatePlan(context, refreshPlan, refreshWhy)
    else
        rt.planDirty = true
    end
    local totalMs = (os.clock() - totalStart) * 1000
    if manual or totalMs >= 40 then
        local timingStr = formatSnapshotTimings(nextSnapshot.timings)
        log(("Refresh timings total=%.1f ms snap=%.1f rec=%.1f plan=%.1f wf=%.1f exp=%.1f%s"):format(
            totalMs, snapMs, reconcileMs, planMs, workforceMs, expeditionMs,
            timingStr ~= "" and (" | " .. timingStr) or ""))
    end
end

local function refresh(context, scheduled, inspect, manual, forceExpedition, forceRecipeReload)
    cancelPreview()
    local ownLock = not rt.refreshing
    if ownLock then rt.refreshing = true end
    local ok, err = pcall(refreshImpl, context, scheduled, inspect, manual, forceExpedition, forceRecipeReload)
    if ownLock then rt.refreshing = false end
    if not ok then error(err) end
end

local function isPreviewActive()
    if not rt.previewScan then return false end
    if rt.previewScan.lastQueuedAt and (os.clock() - rt.previewScan.lastQueuedAt) > 10 then
        log("Abandoning stale preview scan (>10s without progress)")
        cancelPreview()
        return false
    end
    return true
end

local function queuePreviewSlice(job)
    if type(ExecuteWithDelay) ~= "function" then
        log("Preview slice unavailable: ExecuteWithDelay missing")
        return false
    end
    local gen = job.sessionGen
    job.lastQueuedAt = os.clock()
    local okQueue, errQueue = pcall(ExecuteWithDelay, 12, function()
        if rt.sessionGen == gen and rt.previewScan == job then
            local okSched, errSched = pcall(schedule, "previewSlice", job)
            if not okSched then
                cancelPreview(job)
                log("Preview slice schedule failed: " .. tostring(errSched))
            end
        end
    end)
    if not okQueue then
        log("Preview slice ExecuteWithDelay failed: " .. tostring(errQueue))
        return false
    end
    return true
end

local function beginPreview(context, profile)
    if isPreviewActive() then return end
    local job = {
        playerId = context.playerId,
        profile = profile,
        sessionGen = rt.sessionGen,
        started = os.clock(),
        slices = 0,
        maxSliceMs = 0,
        activeCpuMs = 0,
        stage = "scan",
        stepper = game.createPreviewStepper(context),
        result = nil,
        coldItems = nil,
        coldIdx = 1,
    }
    if rt.hookMode then
        job.lastQueuedAt = os.clock()
        rt.previewScan = job
        return
    end
    rt.previewScan = job
    if not queuePreviewSlice(job) then
        cancelPreview(job)
        log("Failed to queue initial preview slice")
        if not snapshot then closePanel(context) end
    end
end

local function advancePreview(job)
    if rt.previewScan ~= job then return end
    if job.sessionGen ~= rt.sessionGen or not panel.isOpen() then
        cancelPreview(job)
        return
    end
    local context = game.player()
    if not context or context.world .. "-" .. context.guild ~= job.profile
        or context.playerId ~= job.playerId or snapshotProfile ~= job.profile then
        closePanel(context)
        return
    end
    local sliceStart = os.clock()
    job.lastQueuedAt = sliceStart
    local budgetSec = 0.006
    local didWork = false
    local finished = false

    if job.stage == "scan" then
        didWork = true
        local okStep, done, res = pcall(job.stepper.step, job.stepper, context, budgetSec)
        if not okStep then
            local sliceMs = (os.clock() - sliceStart) * 1000
            job.slices = job.slices + 1
            job.maxSliceMs = math.max(job.maxSliceMs, sliceMs)
            job.activeCpuMs = (job.activeCpuMs or 0) + sliceMs
            cancelPreview(job)
            log("Preview scan aborted: " .. tostring(done))
            if not snapshot then closePanel(context) end
            return
        end
        if done then
            if not res then
                cancelPreview(job)
                if not snapshot then closePanel(context) end
                return
            end
            discardNativeSnapshotRefs(res)
            job.result = res
            job.stepper = nil
            local coldItems = {}
            local seenCold = {}
            for _, items in ipairs({ res.stock, res.recipeCatalogByOutput or {} }) do
                for item in pairs(items) do
                    if not changedLabels[item] and not seenCold[item] then
                        seenCold[item] = true
                        coldItems[#coldItems + 1] = item
                    end
                end
            end
            for _, rec in pairs(res.recipes or {}) do
                local out = rec.output
                if out and not changedLabels[out] and not seenCold[out] then
                    seenCold[out] = true
                    coldItems[#coldItems + 1] = out
                end
            end
            job.coldItems = coldItems
            job.coldIdx = 1
            job.stage = "labels"
            if #coldItems == 0 then
                finished = true
            end
        end
    end

    if not finished and job.stage == "labels" then
        local coldItems = job.coldItems or {}
        local totalCold = #coldItems
        while job.coldIdx <= totalCold do
            if didWork and (os.clock() - sliceStart) >= budgetSec then
                break
            end
            local item = coldItems[job.coldIdx]
            job.coldIdx = job.coldIdx + 1
            didWork = true
            itemLabel(context, item)
        end
        if job.coldIdx > totalCold then
            finished = true
        end
    end

    local sliceMs = (os.clock() - sliceStart) * 1000
    job.slices = job.slices + 1
    job.maxSliceMs = math.max(job.maxSliceMs, sliceMs)
    job.activeCpuMs = (job.activeCpuMs or 0) + sliceMs

    if not finished then
        if rt.hookMode then
            return
        end
        if not queuePreviewSlice(job) then
            cancelPreview(job)
            log("Failed to queue next preview slice")
            if not snapshot then closePanel(context) end
        end
        return
    end

    local result = job.result
    cancelPreview(job)
    result.displayOnly = true
    result.at = os.time()
    result.manualReview = result.manualReview or {}
    result.awaiting = result.awaiting or {}
    result.awaitingCampByItem = {}
    for _, record in pairs(deliveries) do
        if record.kind == "T" or record.manual then
            result.manualReview[record.item] = true
        else
            result.awaiting[record.item] = record.first
            result.awaitingCampByItem[record.item] = record.second
        end
    end
    countPending(result)
    syncStationCollectBlocked(result)
    snapshot = result
    rt.planDirty = true
    if not automation and not hasInFlightDelivery() and next(modManagedPals) == nil then
        rt.lastAutoScanAt = os.clock()
    end
    if not panel.isTextFocused(context) then
        draw(context, rt.cachedPlan, { readOnly = true })
    end
    local timingStr = formatSnapshotTimings(result.timings)
    log(("Inventory preview elapsed=%.1f ms cpu=%.1f ms slices=%d slowest=%.1f ms incomplete=%s%s"):format(
        (os.clock() - job.started) * 1000, job.activeCpuMs or 0, job.slices, job.maxSliceMs,
        tostring(result.incomplete == true),
        timingStr ~= "" and (" | " .. timingStr) or ""))
end

local function handle(action, step)
    if action == "previewSlice" then
        advancePreview(step)
        return
    end
    local fromMouse = (action == "click" or action == "deferredClick" or action == "directClick")
    local cachedCtx, cachedReason, playerChecked = nil, nil, false
    local function getPlayer()
        if not playerChecked then
            playerChecked = true
            cachedCtx, cachedReason = game.player()
        end
        return cachedCtx, cachedReason
    end

    if action == "deferredClick" or action == "directClick" then
        if not panel.isOpen() or type(step) ~= "table" then return end
        action, step = step.action, step
        if not action then return end
    elseif action == "click" then
        if not panel.isOpen() then return end
        local hit = panel.hitTest(getPlayer(), function(deferredAction)
            if type(deferredAction) == "table" then
                schedule("deferredClick", deferredAction)
            end
        end)
        if not hit then return end
        action, step = hit.action, hit
    end
    if fromMouse and action == "refresh" then
        action = "manualRefresh"
    end

    if action == "toggle" then
        local nowClk = os.clock()
        if rt.lastToggleClock and (nowClk - rt.lastToggleClock) < 0.15 then
            return
        end
        rt.lastToggleClock = nowClk
    end

    if (action == "toggle" or action == "close") and panel.isOpen() then
        if action == "close" then rt.lastToggleClock = nil end
        closePanel(getPlayer())
        return
    end
    if action == "escape" and panel.isOpen() then
        local cancelCtx = getPlayer()
        if ui.reviewModalOpen then
            ui.reviewModalOpen = false
            -- fall through to redraw Goal Console without review modal
        elseif ui.selectedException ~= nil then
            ui.selectedException = nil
            -- fall through to redraw Goal Console without exception modal
        elseif panel.isTextFocused(cancelCtx) then
            if panel.clearTextFocus then panel.clearTextFocus(cancelCtx) end
            return
        else
            rt.lastToggleClock = nil
            closePanel(cancelCtx, { fromEscape = true })
            return
        end
    end
    if action ~= "toggle" and action ~= "inspect"
        and not panel.isOpen()
        and not ((automation or next(modManagedPals) ~= nil or hasInFlightDelivery()) and action == "refresh") then return end

    local context, reason = getPlayer()
    if not context then
        if action ~= "refresh" then log(reason) end
        return
    end
    local profile = context.world .. "-" .. context.guild
    if profile ~= snapshotProfile then
        if panel.isOpen() then
            closePanel(context)
        end
        rt.sessionGen = rt.sessionGen + 1
        cancelPreview()
        ui.candidateCache = nil
        rt.goalListVersion = rt.goalListVersion + 1
        snapshot, snapshotProfile, workforceSnapshot = nil, profile, nil
        rt.goalsPath = directory .. "../goals-" .. profile .. ".tsv"
        goals, goalList, rt.goalError = loadAllGoals(profile)
        goalRuntime = goalLoaded and goalMod.newRuntimeState()
            or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
        ui.goalCampId = context.currentCamp or "*"
        ui.goalMode = "batch"
        ui.goalItemId, ui.goalQuery, ui.goalCandPage = nil, "", 1
        ui.goalSearchDraft, ui.goalTargetDraft, ui.goalTargetError = nil, "10", nil
        ui.lastLiveSearchText = ""
        ui.activeExceptions, ui.selectedException, ui.reviewModalOpen = {}, nil, false
        rt.lastExpeditionError = nil
        rt.lastManualRefreshClock, rt.lastToggleClock, rt.lastWorkforceScanAt, rt.lastAutoScanAt = nil, nil, 0, 0
        rt.pendingImmediateRefresh, rt.justSubmittedOrder = false, false
        orderProgressTrack = {}
        stationCollectCooldown = {}
        stationCollectBlocked = {}
        selfHealLog = {}
        selfHealState = newSelfHealState()
        resetP2State()
        changedLabels = {}
        ui.displayedPlan = nil
        ui.viewPage, ui.lastDiagnostic = 1, nil
        workforceOptState = {}
        modManagedPals, rt.lastPalDispatchNote = {}, nil
        rt.cachedPlan, rt.cachedWhy, rt.planDirty, rt.planCamp, rt.planRejectedExpiry = nil, nil, true, nil, nil
        automation, rejected, rt.lastTickMessage, rt.lastPlanIdleLogKey = false, {}, nil, nil
        rt.journalPath = directory .. "../orders-" .. profile .. ".tsv"
        rt.configPath = directory .. "../config-" .. profile .. ".tsv"
        if configLoaded then cfg = configMod.read(rt.configPath) end
        if workforceLoaded then
            detectedConflicts = workforce.detectConflicts(directory .. "../../")
        end
        deliveries, rt.journalError = journal.read(rt.journalPath)
        deliveries = deliveries or {}
        blocked = rt.journalError or rt.goalError
        for _, record in pairs(deliveries) do
            if record.kind == "T" then
                blocked = blocked or "调拨待核验 · 补货已暂停"
            elseif record.manual then
                blocked = blocked or ("订单待核验 · " .. record.item)
            end
        end
    end

    if action == "toggle" then
        local started = os.clock()
        rt.lastToggleClock = started
        if snapshot then
            draw(context, rt.cachedPlan, { readOnly = true })
        else
            local okLoad, errLoad = pcall(panel.showLoading, context, cfg.language)
            if not okLoad then
                log("Loading panel unavailable: " .. tostring(errLoad))
                pcall(closePanel, context)
                return
            end
        end
        if panel.isOpen() then
            local freshAuth = snapshot ~= nil and not snapshot.displayOnly
                and rt.lastAutoScanAt > 0 and (os.clock() - rt.lastAutoScanAt) < 2.0
            if not freshAuth then
                beginPreview(context, profile)
            end
            log(("Panel opened elapsed=%.1f ms cached=%s freshAuth=%s"):format(
                (os.clock() - started) * 1000, tostring(snapshot ~= nil), tostring(freshAuth)))
        end
        rt.lastToggleClock = os.clock()
        return
    end
    if action == "refresh" and panel.isOpen() then
        if not automation and not hasInFlightDelivery() and next(modManagedPals) == nil then
            if isPreviewActive() then return end
            if not panel.isTextFocused(context) then beginPreview(context, profile) end
            return
        end
    end
    if not snapshot and panel.isOpen() and action ~= "refresh" then return end

    -- While an inline text field has keyboard focus, allow only safe control actions
    -- so standard text editing shortcuts and Chinese IME selection are never stolen.
    if not fromMouse and panel.isTextFocused(context) then
        if action ~= "toggle" and action ~= "close" and action ~= "confirm"
            and action ~= "escape" and action ~= "refresh"
            and action ~= "spaceSearch" and action ~= "liveSearch" then
            return
        end
    end

    -- While an in-place modal overlay is open, block background keyboard shortcuts.
    if not fromMouse and (ui.selectedException ~= nil or ui.reviewModalOpen) then
        if action == "search" or action == "target" or action == "confirm"
            or action == "spaceSearch" or action == "liveSearch" then
            return
        end
    end

    if action == "spaceSearch" or action == "liveSearch" then
        if not snapshot or ui.selectedException ~= nil or ui.reviewModalOpen then return end
        if panel.focusedInput(context) ~= "search" then return end
        local raw = panel.readSearchText(context)
        if action == "liveSearch" then
            if raw == nil or (raw == ui.lastLiveSearchText and raw == ui.goalQuery) then return end
        else
            if raw == nil then return end
        end
        ui.lastLiveSearchText = raw
        ui.goalQuery = raw
        ui.goalSearchDraft = raw
        ui.goalCandPage = 1
        local cands = findGoalCandidates(context, ui.goalQuery, 1)
        if cands[1] then ui.goalItemId = cands[1].id end
        draw(context, rt.cachedPlan, { forceSearchText = false, forceTargetText = false })
        return
    end

    -- F4 confirms active text input or toggles automation
    if action == "confirm" then
        local focused = panel.focusedInput(context)
        if focused == "search" then
            action = "goalSearchItem"
        elseif focused == "target" then
            action = "goalAddAndStart"
        else
            action = "automation"
        end
    end

    local function upsertGoalAndStart(campId, item, rawQty, runNow)
        local isMaintain = (ui.goalMode == "maintain")
        local batchQty = math.floor(tonumber(rawQty) or 0)
        if batchQty < 1 or batchQty > 1000000 then
            if isMaintain then
                return false, cfg.language == "en-US"
                    and "Enter a target stock between 1 and 1000000."
                    or "请输入 1 到 1000000 之间的目标库存。"
            end
            return false, cfg.language == "en-US"
                and "Enter a craft quantity between 1 and 1000000."
                or "请输入 1 到 1000000 之间的制造数量。"
        end
        refresh(context, false, false, false)
        if not snapshot or snapshot.incomplete then
            return false, cfg.language == "en-US"
                and "Inventory is still syncing; try again shortly."
                or "库存正在同步中，请稍后再设定制造数量。"
        end
        if campId ~= "*" and not (snapshot.campById and snapshot.campById[campId]) then
            ui.goalCampId = normalizeGoalCampId()
            return false, cfg.language == "en-US"
                and "Selected base no longer exists; please re-select a base."
                or "所选据点已不存在，请重新选择据点。"
        end
        local curStock = goalLoaded and goalMod.campStock(snapshot, campId, item)
            or ((snapshot and snapshot.stock and snapshot.stock[item]) or 0)
        local curPending = goalLoaded and goalMod.campPending(snapshot, campId, item)
            or ((snapshot and snapshot.pending and snapshot.pending[item]) or 0)
        local gid = goalLoaded and goalMod.makeId(campId, item) or (campId .. ":" .. item)
        local existing = nil
        for _, g in ipairs(goalList) do
            if g.id == gid then existing = g; break end
        end
        local baseStock, target, batchCount
        local resetArbitration, upsertOpts
        if isMaintain then
            target = batchQty
            resetArbitration = (not existing) or (existing.batchCount ~= nil) or (existing.target ~= target)
            upsertOpts = {
                enabled = true,
                hysteresisPct = cfg.goalHysteresisPct or 10,
                batchCount = false,
            }
        else
            local continuesBatch = existing and existing.enabled ~= false and existing.batchCount ~= nil
                and existing.completed ~= true
                and not (goalRuntime and goalRuntime.met and goalRuntime.met[existing.id])
                and curStock < existing.target
            if continuesBatch then
                baseStock = existing.baseStock or curStock
                target = math.min(1000000, baseStock + batchQty)
                batchCount = target - baseStock
            else
                baseStock = curStock
                target = math.min(1000000, baseStock + batchQty)
                batchCount = target - baseStock
            end
            if batchCount < 1 then
                return false, cfg.language == "en-US"
                    and "Stock is already at the 1,000,000 cap."
                    or "当前库存已达上限（1000000），无法继续追加制造。"
            end
            resetArbitration = not continuesBatch or existing.target ~= target
            upsertOpts = {
                enabled = true,
                hysteresisPct = cfg.goalHysteresisPct or 10,
                baseStock = baseStock,
                batchCount = batchCount,
                completed = false,
            }
        end
        if goalLoaded then
            local prevList = cloneGoalList(goalList)
            local okUp, errUp = goalMod.upsert(goalList, campId, item, target, upsertOpts)
            if not okUp then return false, errUp end
            local okSave, errSave = pcall(persistGoalList, profile)
            if not okSave then
                goalList = prevList
                syncLegacyGoalsFromList()
                return false, tostring(errSave)
            end
            if goalRuntime and goalRuntime.met then goalRuntime.met[gid] = nil end
            if resetArbitration and goalRuntime.readySkips then
                goalRuntime.readySkips[gid] = nil
            end
            if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[gid] = nil end
            if goalRuntime and goalRuntime.lastExceptions then goalRuntime.lastExceptions[gid] = nil end
        else
            setLegacyTarget(profile, item, target)
        end
        ui.goalTargetDraft = tostring(batchQty)
        ui.goalTargetError = nil
        ui.selectedException = nil
        ui.reviewModalOpen = false
        if selfHealState then
            selfHealState.expSkipCount = 0
            selfHealState.expBackoffUntil = 0
        end
        if runNow and not blocked then
            automation = true
            rt.planDirty = true
            if target > curStock + curPending then
                local isHardBlocked = false
                if snapshot and not snapshot.incomplete then
                    local availMat = planner.materialStock(snapshot, goalList, { runtime = goalRuntime })
                    local st = candidateStatus(item, availMat, math.max(1, target - curStock - curPending), campId, context.currentCamp)
                    if st == "blocked" then isHardBlocked = true end
                end
                if not isHardBlocked and not rt.pendingImmediateRefresh then
                    rt.pendingImmediateRefresh = true
                    if rt.hookMode then
                        local okDelay = scheduleFrameTimer(0.060, function()
                            rt.pendingImmediateRefresh = false
                            if automation and not blocked then
                                runAction("refresh")
                            end
                        end)
                        if not okDelay then rt.pendingImmediateRefresh = false end
                    else
                        local gen = rt.sessionGen
                        if type(ExecuteWithDelay) == "function" then
                            local okDelay = pcall(ExecuteWithDelay, 60, function()
                                if rt.sessionGen ~= gen then return end
                                rt.pendingImmediateRefresh = false
                                if automation and not blocked then
                                    schedule("refresh")
                                end
                            end)
                            if not okDelay then rt.pendingImmediateRefresh = false end
                        else
                            rt.pendingImmediateRefresh = false
                        end
                    end
                end
            end
        end
        return true
    end

    local forceSearchText, forceTargetText = false, false
    if action == "toggleLanguage" then
        local nextLang = cfg.language == "en-US" and "zh-CN" or "en-US"
        applyConfigKey("language", nextLang)
    elseif action == "toggleAutoExpedition" then
        local nextVal = not (cfg.experimentalAutoExpedition == true)
        applyConfigKey("experimentalAutoExpedition", nextVal)
        if cfg.experimentalAutoExpedition == true then
            if selfHealState then
                selfHealState.expSkipCount = 0
                selfHealState.expBackoffUntil = 0
            end
            rt.lastPalDispatchNote = "远征自动派遣已开启（缺料时自动选任务和选队，奖励请到远征所领取）。"
        else
            rt.lastPalDispatchNote = "远征自动派遣已关闭。"
        end
    elseif action == "runExpeditionNow" then
        refresh(context, false, false, false, true)
    elseif action == "togglePalAutoDispatch" then
        local nextVal = not (cfg.palAutoDispatch ~= false)
        applyConfigKey("palAutoDispatch", nextVal)
        if not nextVal then
            releaseAllModManagedPals(context, "toggled_off")
        else
            rt.lastPalDispatchNote = nil
        end
    elseif action == "inspectException" and type(step) == "table" then
        local exc = ui.activeExceptions and ui.activeExceptions[step.index]
        if exc then
            if panel.clearTextFocus then panel.clearTextFocus(context) end
            if exc.canReview == true then
                ui.selectedException = nil
                ui.reviewModalOpen = true
            else
                if snapshot and type(snapshot.expeditions) == "table" and game.resolveExpeditionDetails then
                    for _, exp in ipairs(snapshot.expeditions) do
                        if exp.missions == nil then
                            pcall(game.resolveExpeditionDetails, context, exp)
                            exp.uiModel = nil
                        end
                    end
                end
                ui.reviewModalOpen = false
                ui.selectedException = exc
            end
        end
    elseif action == "closeExceptionDetail" then
        ui.selectedException = nil
    elseif action == "retryException" then
        ui.selectedException = nil
        ui.reviewModalOpen = false
        rt.lastExpeditionError = nil
        rejected = {}
        orderProgressTrack = {}
        stationCollectCooldown = {}
        stationCollectBlocked = {}
        selfHealState.stallAttempts = {}
        selfHealState.stallLastAt = {}
        selfHealState.stallEscalated = {}
        selfHealState.stallExcludedPals = {}
        selfHealState.chestProbeAt = {}
        selfHealState.chestSig = {}
        selfHealState.stationMissingLogged = {}
        selfHealState.expSkipCount = 0
        selfHealState.expBackoffUntil = 0
        if workforceOptState then
            workforceOptState.stationFailCount = {}
            workforceOptState.stationFailUntil = {}
            workforceOptState.expeditionAt = {}
        end
        if goalRuntime then
            goalRuntime.failures = {}
            goalRuntime.goalDiagnostics = {}
            goalRuntime.stallDiagnostics = {}
        end
        rt.planDirty = true
        if not blocked then
            automation = true
            refresh(context, true, false, true, false, true)
        else
            refresh(context, false, false, true, false, true)
        end
    elseif action == "reviewOrders" then
        if panel.clearTextFocus then panel.clearTextFocus(context) end
        ui.selectedException = nil
        ui.reviewModalOpen = true
    elseif action == "closeReviewModal" then
        ui.reviewModalOpen = false
    elseif action == "prevPage" then
        ui.viewPage = math.max(1, ui.viewPage - 1)
    elseif action == "nextPage" then
        ui.viewPage = ui.viewPage + 1
    elseif action == "goalCandPrev" then
        ui.goalCandPage = math.max(1, ui.goalCandPage - 1)
    elseif action == "goalCandNext" then
        ui.goalCandPage = ui.goalCandPage + 1
    elseif action == "goalCycleCamp" then
        local choices = goalCampChoices(context)
        local nextIdx = 1
        for i, cid in ipairs(choices) do
            if cid == ui.goalCampId then nextIdx = (i % #choices) + 1; break end
        end
        ui.goalCampId = choices[nextIdx] or "*"
    elseif action == "goalToggleMode" then
        ui.goalMode = (ui.goalMode == "maintain") and "batch" or "maintain"
        ui.goalTargetError = nil
    elseif action == "goalSearchItem" then
        local text = panel.readSearchText(context) or ""
        ui.lastLiveSearchText = text
        ui.goalQuery = text:match("^%s*(.-)%s*$")
        ui.goalCandPage = 1
        ui.goalSearchDraft = nil
        local cands = snapshot and findGoalCandidates(context, ui.goalQuery, 1) or {}
        if cands[1] then ui.goalItemId = cands[1].id end
        ui.goalTargetError = nil
    elseif action == "goalPickItem" and type(step) == "table" and step.id then
        ui.goalItemId = step.id
        ui.goalTargetError = nil
    elseif action == "goalAddAndStart" then
        if rt.goalError then
            ui.goalTargetError = rt.goalError
        else
            local item = ui.goalItemId
            if not item and snapshot then
                local cands = findGoalCandidates(context, ui.goalQuery, ui.goalCandPage)
                if cands[1] then item = cands[1].id; ui.goalItemId = item end
            end
            local raw = (panel.readTargetText(context) or ui.goalTargetDraft or ""):match("^%s*(.-)%s*$")
            local parsedQty = tonumber(raw)
            local batchQty = (parsedQty and parsedQty == math.floor(parsedQty)) and math.floor(parsedQty) or 0
            if not item then
                ui.goalTargetError = cfg.language == "en-US" and "Select a target item first." or "请先搜索或点选目标物品。"
            elseif batchQty < 1 or batchQty > 1000000 then
                ui.goalTargetDraft = raw
                if ui.goalMode == "maintain" then
                    ui.goalTargetError = cfg.language == "en-US"
                        and "Enter a target stock between 1 and 1000000."
                        or "请输入 1 到 1000000 之间的目标库存。"
                else
                    ui.goalTargetError = cfg.language == "en-US"
                        and "Enter a craft quantity between 1 and 1000000."
                        or "请输入 1 到 1000000 之间的制造数量。"
                end
            else
                local campId = normalizeGoalCampId()
                local okUp, errUp = upsertGoalAndStart(campId, item, batchQty, true)
                if okUp then
                    forceTargetText = true
                else
                    ui.goalTargetError = errUp
                end
            end
        end
    elseif action == "goalCyclePriority" and type(step) == "table" and step.id
        and panel.isOpen() and goalLoaded and not rt.goalError then
        local goal, previousPriority = goalMod.cyclePriority(goalList, step.id)
        if goal then
            local okSave, errSave = pcall(persistGoalList, profile, true)
            if not okSave then goal.priority = previousPriority end
            ui.goalTargetError = not okSave and tostring(errSave) or nil
        end
    elseif action == "goalToggle" and type(step) == "table" and step.id and goalLoaded then
        local prevList = cloneGoalList(goalList)
        local toggled = goalMod.toggle(goalList, step.id)
        if toggled then
            local okSave, errSave = pcall(persistGoalList, profile)
            if not okSave then
                goalList = prevList
                syncLegacyGoalsFromList()
                ui.goalTargetError = tostring(errSave)
            else
                local isCompletedBatch = toggled.batchCount ~= nil and toggled.completed == true
                if not isCompletedBatch and goalRuntime and goalRuntime.met then
                    goalRuntime.met[step.id] = nil
                end
                if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[step.id] = nil end
                if goalRuntime.readySkips then goalRuntime.readySkips[step.id] = nil end
            end
        end
    elseif action == "goalRemove" and type(step) == "table" and step.id and goalLoaded then
        local removedGoal = nil
        for _, g in ipairs(goalList) do
            if g.id == step.id then
                removedGoal = {
                    id = g.id,
                    campId = g.campId,
                    itemId = g.itemId,
                    completed = (g.batchCount ~= nil and g.completed == true),
                }
                break
            end
        end
        local prevList = cloneGoalList(goalList)
        if goalMod.remove(goalList, step.id) then
            local okSave, errSave = pcall(persistGoalList, profile)
            if not okSave then
                goalList = prevList
                syncLegacyGoalsFromList()
                ui.goalTargetError = tostring(errSave)
            else
                if goalRuntime and goalRuntime.met then goalRuntime.met[step.id] = nil end
                if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[step.id] = nil end
                if goalRuntime.readySkips then goalRuntime.readySkips[step.id] = nil end
                local cancelled = cancelOrphanedOrdersForRemovedGoal(context, removedGoal)
                if cancelled > 0 then
                    rt.lastTickMessage = (cfg.language == "en-US"
                        and ("Cancelled %d active station order(s) for removed goal"):format(cancelled)
                        or ("已取消该目标对应的 %d 笔设备在产订单"):format(cancelled))
                end
            end
        end
    end

    if action == "automation" then
        automation = not automation and not blocked
        if automation then
            rejected = {}
            rt.lastTickMessage = "等待下一次库存读取"
            log(rt.lastTickMessage)
        else
            rt.lastTickMessage = nil
            releaseAllModManagedPals(context, "automation_paused")
            log("补货已暂停")
        end
        rt.planDirty = true
    end
    if (action == "acknowledge" or action == "acknowledgeAndResume") and not rt.journalError then
        local resumeAfter = (action == "acknowledgeAndResume")
        if automation then
            automation = false
            rt.lastTickMessage = nil
            releaseAllModManagedPals(context, "acknowledge_pause")
        end
        local nextDeliveries, changed = {}, false
        for key, record in pairs(deliveries) do
            if record.manual or record.kind == "T" then
                changed = true
            else
                nextDeliveries[key] = record
            end
        end
        local clearedOk = true
        if changed then
            local prevDeliveries = deliveries
            deliveries = nextDeliveries
            local okSave, errSave = pcall(saveJournal)
            if not okSave then
                deliveries = prevDeliveries
                blocked = rt.journalError or blocked
                clearedOk = false
                log("Failed to persist acknowledged journal: " .. tostring(errSave))
            else
                blocked = rt.journalError or rt.goalError
                ui.reviewModalOpen = false
                ui.selectedException = nil
                selfHealState.stationMissingLogged = {}
                rt.planDirty = true
                log("Player acknowledged unresolved orders or transfers")
            end
        else
            blocked = rt.journalError or rt.goalError
            ui.reviewModalOpen = false
            ui.selectedException = nil
        end
        if clearedOk and resumeAfter and not blocked then
            automation = true
            rejected = {}
            rt.planDirty = true
            rt.lastTickMessage = "等待下一次库存读取"
        end
    end

    if panel.isOpen() and (
        action == "goalCycleCamp" or action == "goalToggleMode" or action == "goalPickItem"
        or action == "goalAddAndStart" or action == "goalCyclePriority" or action == "goalToggle" or action == "goalRemove"
        or action == "goalSearchItem" or action == "acknowledge" or action == "acknowledgeAndResume"
        or action == "goalCandPrev" or action == "goalCandNext"
        or action == "inspectException" or action == "closeExceptionDetail"
        or action == "reviewOrders" or action == "closeReviewModal" or action == "escape"
        or action == "togglePalAutoDispatch" or action == "toggleAutoExpedition" or action == "runExpeditionNow"
        or action == "toggleLanguage"
        or action == "manualRefresh" or action == "refresh"
        or action == "automation" or action == "prevPage" or action == "nextPage"
    ) then
        if action ~= "goalSearchItem" then
            local liveS = panel.readSearchText(context)
            if liveS ~= nil then ui.goalSearchDraft = liveS end
        end
        if action ~= "goalAddAndStart" then
            local liveT = panel.readTargetText(context)
            if liveT ~= nil then ui.goalTargetDraft = liveT end
        end
    end

    if action == "refresh" and snapshot and not automation and next(modManagedPals) == nil
        and not hasInFlightDelivery() and panel.isTextFocused(context) then
        return
    end

    if not snapshot or action == "inspect" or action == "refresh"
        or action == "manualRefresh" or action == "acknowledge" or action == "acknowledgeAndResume" then
        local skipDebounce = false
        if action == "manualRefresh" and snapshot ~= nil then
            local nowClk = os.clock()
            if rt.lastManualRefreshClock and (nowClk - rt.lastManualRefreshClock) < 1.5 then
                skipDebounce = true
            else
                rt.lastManualRefreshClock = nowClk
            end
        end
        if not skipDebounce then
            refresh(context, action == "refresh", action == "inspect", action == "manualRefresh")
        end
    end
    if action == "inspect" then return end
    if not panel.isOpen() then return end
    -- Never destroy EditableTextBox / interrupt Chinese IME during background ticks!
    if action == "refresh" and panel.isTextFocused(context) then return end

    if action == "search" then
        panel.focusSearch(context)
        return
    end
    if action == "target" then
        panel.focusTarget(context)
        return
    end

    if snapshot.displayOnly then
        if action == "automation" then
            ui.displayedPlan = rt.lastTickMessage
        end
        draw(context, rt.cachedPlan, { forceSearchText = forceSearchText, forceTargetText = forceTargetText, readOnly = true })
        return
    end

    local now = os.time()
    local rejectionExpired = rt.planRejectedExpiry ~= nil and now >= rt.planRejectedExpiry
    local plan, why
    if rt.planDirty or context.currentCamp ~= rt.planCamp or rejectionExpired then
        local activeGoals, planOpts = planningInputs(snapshot)
        local activeRej, nextExpiry = activeRejections(now, context.currentCamp)
        local onlyCamp
        if not isRemoteDispatchEnabled() then onlyCamp = context.currentCamp end
        if goalLoaded and #goalList > 0 and planner.nextForGoals then
            goalRuntime.goalDiagnostics = {}
            planOpts.goalDiagnostics = goalRuntime.goalDiagnostics
            plan, why = planner.nextForGoals(snapshot, goalList, activeRej, onlyCamp, planOpts)
        else
            if goalRuntime then goalRuntime.goalDiagnostics = {} end
            plan, why = planner.next(snapshot, activeGoals, activeRej, onlyCamp, planOpts)
        end
        if not onlyCamp and not isRemoteDispatchEnabled() and plan then
            why = {
                code = "access",
                message = "等待进入生产据点",
                item = plan.item,
                camp = plan.destination or plan.station.camp,
                goal = plan.goal,
                goalId = plan.goalId,
            }
        end
        rt.cachedPlan, rt.cachedWhy = plan, why
        rt.planCamp = context.currentCamp
        rt.planRejectedExpiry = nextExpiry
        rt.planDirty = false
        if blocked then
            ui.lastDiagnostic = { code = "recovery", message = blocked }
        else
            ui.lastDiagnostic = why
        end
        updatePlan(context, plan, why)
    else
        plan, why = rt.cachedPlan, rt.cachedWhy
        if blocked then
            ui.lastDiagnostic = { code = "recovery", message = blocked }
        else
            ui.lastDiagnostic = why
        end
    end
    if rt.lastTickMessage and (automation or action == "automation" or action == "refresh") then
        ui.displayedPlan = rt.lastTickMessage
    end
    draw(context, plan, {
        forceSearchText = forceSearchText,
        forceTargetText = forceTargetText,
    })
end

runAction = function(action, step, lockHeld)
    local isScan = (action == "refresh" or action == "manualRefresh")
    if isScan and not lockHeld then
        if rt.refreshing then return end
        rt.refreshing = true
    end
    if panel.beginHandleFrame then panel.beginHandleFrame() end
    local ok, reason = xpcall(handle, debug.traceback, action, step)
    if panel.endHandleFrame then panel.endHandleFrame() end
    if isScan then rt.refreshing = false end
    if not ok then
        if action == "previewSlice" then cancelPreview(step) end
        if automation and action ~= "previewSlice" then
            automation = false
            rt.lastTickMessage = "出现接口错误，补货已暂停"
            if next(modManagedPals) ~= nil then
                pcall(function()
                    local c = game.player()
                    if c then releaseAllModManagedPals(c, "error_paused") end
                end)
            end
        end
        log(reason)
    end
end

schedule = function(action, step)
    if rt.hookMode then
        runAction(action, step)
        return
    end
    local isScan = (action == "refresh" or action == "manualRefresh")
    if isScan then
        if rt.refreshing then return end
        rt.refreshing = true
    end
    local okDispatch, dispatchErr = pcall(ExecuteInGameThread, function()
        runAction(action, step, isScan)
    end)
    if not okDispatch then
        if isScan then rt.refreshing = false end
        if action == "previewSlice" then cancelPreview(step) end
        log("ExecuteInGameThread failed (" .. tostring(action) .. "): " .. tostring(dispatchErr))
    end
end

-- Allocation-free GameThread input polling helpers (used only when TickWorldHUDs hook is active)
local input = {
    pollKeyNames = {
        "F10", "Escape", "F4", "F", "G", "R",
        "LeftControl", "RightControl", "LeftShift", "RightShift",
    },
    fkeyCache = nil,
    fkeyMaker = nil,
    cachedPalUi = nil,
    cachedPalUiFinder = nil,
    keyStates = {
        F10 = { prev = nil },
        Escape = { prev = nil },
        F4 = { prev = nil },
        F = { prev = nil },
        G = { prev = nil },
        R = { prev = nil },
    },
    keyFailStreak = 0,
    keyPollRetryAt = 0,
    keyPollWarned = false,
    keyFailThisTick = false,
    wasPanelOpen = false,
    lastBgCheckAt = 0,
    lastLiveSearchPollAt = 0,
    hudTickSeen = false,
    tickContext = { pc = nil },
}

function input.readIndex(o, k)
    return o[k]
end

function input.callGet(p)
    return p:get()
end

function input.callFName(name)
    return FName(name)
end

function input.callIsInputKeyDown(pc, fkey)
    return pc:IsInputKeyDown(fkey)
end

function input.callIsControlDown(palUi)
    return palUi:IsControlDown_ForUI()
end

function input.callIsShiftDown(palUi)
    return palUi:IsShiftDown_ForUI()
end

function input.unwrapParam(p)
    if p == nil then return nil end
    local tp = type(p)
    if tp == "userdata" or tp == "table" then
        local okGetter, getter = pcall(input.readIndex, p, "get")
        if okGetter and type(getter) == "function" then
            local okVal, val = pcall(input.callGet, p)
            if okVal then return val end
            return nil
        end
    end
    return p
end

function input.ensureFKeys()
    if FName == nil then return nil end
    if input.fkeyCache and input.fkeyMaker == FName then return input.fkeyCache end
    local built = {}
    for i = 1, #input.pollKeyNames do
        local name = input.pollKeyNames[i]
        local ok, fname = pcall(input.callFName, name)
        if not ok or not fname then return nil end
        built[name] = { KeyName = fname }
    end
    input.fkeyCache = built
    input.fkeyMaker = FName
    return input.fkeyCache
end

function input.getPalUiUtility()
    if StaticFindObject == nil then return nil end
    if input.cachedPalUiFinder ~= StaticFindObject then
        input.cachedPalUi = nil
        input.cachedPalUiFinder = StaticFindObject
    end
    if input.cachedPalUi and game.valid(input.cachedPalUi) then return input.cachedPalUi end
    local ok, found = pcall(StaticFindObject, "/Script/Pal.Default__PalUIUtility")
    if ok and game.valid(found) then
        input.cachedPalUi = found
        return found
    end
    input.cachedPalUi = nil
    return nil
end

function input.resetOpenKeyStates()
    input.keyStates.Escape.prev = nil
    input.keyStates.F4.prev = nil
    input.keyStates.F.prev = nil
    input.keyStates.G.prev = nil
    input.keyStates.R.prev = nil
end

function input.resetAllKeyStates()
    input.keyStates.F10.prev = nil
    input.resetOpenKeyStates()
    input.wasPanelOpen = false
    input.lastBgCheckAt = 0
    input.lastLiveSearchPollAt = 0
    input.keyFailStreak = 0
    input.keyPollRetryAt = 0
    input.keyPollWarned = false
    input.keyFailThisTick = false
    input.hudTickSeen = false
    input.cachedPalUi = nil
end

function input.pollKeyEdge(pc, keyName, nowClk)
    if input.keyPollRetryAt > 0 and nowClk < input.keyPollRetryAt then return false end
    local keys = input.ensureFKeys()
    if not keys then return false end
    local fkey = keys[keyName]
    if not fkey then return false end
    local ok, down = pcall(input.callIsInputKeyDown, pc, fkey)
    if not ok then
        if not input.keyFailThisTick then
            input.keyFailThisTick = true
            input.keyFailStreak = input.keyFailStreak + 1
            if input.keyFailStreak >= 30 then
                input.keyPollRetryAt = nowClk + 5.0
                input.keyFailStreak = 0
                if not input.keyPollWarned then
                    input.keyPollWarned = true
                    log("Key polling backing off 5s after 30 consecutive IsInputKeyDown failures: " .. tostring(down))
                end
            end
        end
        return false
    end
    input.keyFailStreak = 0
    input.keyPollRetryAt = 0
    input.keyPollWarned = false
    local isDown = (down == true)
    local st = input.keyStates[keyName]
    local prev = st.prev
    st.prev = isDown
    return isDown and prev == false
end

function input.isCtrlDown(pc)
    local keys = input.ensureFKeys()
    if keys then
        local okL, downL = pcall(input.callIsInputKeyDown, pc, keys.LeftControl)
        if okL and downL == true then return true end
        local okR, downR = pcall(input.callIsInputKeyDown, pc, keys.RightControl)
        if okR and downR == true then return true end
    end
    local palUi = input.getPalUiUtility()
    if palUi then
        local okU, downU = pcall(input.callIsControlDown, palUi)
        if okU and downU == true then return true end
    end
    return false
end

function input.isShiftDown(pc)
    local keys = input.ensureFKeys()
    if keys then
        local okL, downL = pcall(input.callIsInputKeyDown, pc, keys.LeftShift)
        if okL and downL == true then return true end
        local okR, downR = pcall(input.callIsInputKeyDown, pc, keys.RightShift)
        if okR and downR == true then return true end
    end
    local palUi = input.getPalUiUtility()
    if palUi then
        local okU, downU = pcall(input.callIsShiftDown, palUi)
        if okU and downU == true then return true end
    end
    return false
end

local function onHudTickImpl(hudParam)
    local nowClk = os.clock()
    drainFrameTimers(nowClk)

    local hud = input.unwrapParam(hudParam)
    if not game.valid(hud) then return end
    local okPc, rawPc = pcall(input.readIndex, hud, "PlayerOwner")
    if not okPc or rawPc == nil then return end
    local pc = input.unwrapParam(rawPc)
    if not game.valid(pc) then return end

    if not input.hudTickSeen then
        input.hudTickSeen = true
        log("TickWorldHUDs active (keysArmed=" .. tostring(input.ensureFKeys() ~= nil) .. ")")
    end

    local isOpen = panel.isOpen()
    if isOpen ~= input.wasPanelOpen then
        input.wasPanelOpen = isOpen
        input.resetOpenKeyStates()
    end

    input.keyFailThisTick = false
    local keyPollActive = (input.keyPollRetryAt == 0 or nowClk >= input.keyPollRetryAt)
    if keyPollActive and input.pollKeyEdge(pc, "F10", nowClk) then
        runAction("toggle")
        return
    end

    if isOpen then
        if panel.pollButtonPress then
            input.tickContext.pc = pc
            local okBtn, act = pcall(panel.pollButtonPress, input.tickContext)
            input.tickContext.pc = nil
            if okBtn and act then
                runAction("directClick", act)
                return
            end
        end

        if input.keyPollRetryAt == 0 or nowClk >= input.keyPollRetryAt then
            if input.pollKeyEdge(pc, "Escape", nowClk) then runAction("escape"); return end
            if input.pollKeyEdge(pc, "F4", nowClk) then runAction("confirm"); return end
            if input.pollKeyEdge(pc, "F", nowClk) and input.isCtrlDown(pc) then runAction("search"); return end
            if input.pollKeyEdge(pc, "G", nowClk) and input.isCtrlDown(pc) then runAction("target"); return end
            if input.pollKeyEdge(pc, "R", nowClk) and input.isCtrlDown(pc) and input.isShiftDown(pc) then runAction("acknowledge"); return end
        end

        if rt.previewScan ~= nil then
            runAction("previewSlice", rt.previewScan)
            return
        end

        if snapshot ~= nil and not ui.selectedException and not ui.reviewModalOpen
            and panel.pollSearchTextIfFocused
            and (nowClk - input.lastLiveSearchPollAt) >= 0.20 then
            input.lastLiveSearchPollAt = nowClk
            input.tickContext.pc = pc
            local okSearch, raw = pcall(panel.pollSearchTextIfFocused, input.tickContext)
            input.tickContext.pc = nil
            if okSearch and raw ~= nil and (raw ~= ui.lastLiveSearchText or raw ~= ui.goalQuery) then
                runAction("liveSearch")
                return
            end
        end
    end

    if (nowClk - input.lastBgCheckAt) >= 1.0 then
        input.lastBgCheckAt = nowClk
        local interval = backgroundScanInterval()
        if interval and (rt.lastAutoScanAt == 0 or (nowClk - rt.lastAutoScanAt) >= (interval - 0.5)) then
            runAction("refresh")
        end
    end
end

local function onHudTick(hudParam)
    if rt.hookDisabled or rt.inTick then return end
    rt.inTick = true
    local ok, err = xpcall(onHudTickImpl, debug.traceback, hudParam)
    input.tickContext.pc = nil
    rt.inTick = false
    if ok then
        rt.hookErrorCount = 0
    else
        rt.hookErrorCount = rt.hookErrorCount + 1
        log("TickWorldHUDs hook error: " .. tostring(err))
        if rt.hookErrorCount >= 10 then
            rt.hookDisabled = true
            rt.frameTimers = {}
            pcall(closePanel, nil, { skipDeferred = true })
            log("TickWorldHUDs hook self-disabled after 10 consecutive errors (input released)")
        end
    end
end

local function installLegacyBindings()
    -- Real mouse click binding (active only when panel is open; Enter is left to IME/Slate).
    -- All keybind callbacks check only pure Lua state and never touch UObject/UMG on the keybind thread.
    if Key.LEFT_MOUSE_BUTTON then
        RegisterKeyBind(Key.LEFT_MOUSE_BUTTON, function()
            if panel.isOpen() then schedule("click") end
        end)
    end

    -- Safe shortcuts (bare F10 avoids Ctrl dodge-roll; bare arrow/Home/PgUp/PgDn never bound so Chinese IME never conflicts)
    RegisterKeyBind(Key.F10, function() schedule("toggle") end)
    RegisterKeyBind(Key.F, { ModifierKey.CONTROL }, function() if panel.isOpen() then schedule("search") end end)
    RegisterKeyBind(Key.G, { ModifierKey.CONTROL }, function() if panel.isOpen() then schedule("target") end end)
    RegisterKeyBind(Key.F4, function() if panel.isOpen() then schedule("confirm") end end)
    RegisterKeyBind(Key.R, { ModifierKey.CONTROL, ModifierKey.SHIFT }, function() if panel.isOpen() then schedule("acknowledge") end end)
    RegisterKeyBind(Key.ESCAPE, function() if panel.isOpen() then schedule("escape") end end)
    if Key.SPACE_BAR then
        RegisterKeyBind(Key.SPACE_BAR, function()
            if panel.isOpen() and panel.isSearchBoxActive and panel.isSearchBoxActive() then
                local gen = rt.sessionGen
                if type(ExecuteWithDelay) == "function" then
                    local ok = pcall(ExecuteWithDelay, 50, function()
                        if rt.sessionGen == gen and panel.isOpen() and panel.isSearchBoxActive and panel.isSearchBoxActive() then
                            schedule("spaceSearch")
                        end
                    end)
                    if not ok then schedule("spaceSearch") end
                else
                    schedule("spaceSearch")
                end
            end
        end)
    end

    -- Adaptive background heartbeat (8s active / 15s idle+panel open / 25s idle+panel closed / 0 paused+closed)
    -- Zero high-frequency polling loops so UE4SS Lua thread never contends with vanilla UI clicks.
    LoopAsync(8000, function()
        local interval = backgroundScanInterval()
        if interval then
            local nowClk = os.clock()
            if rt.lastAutoScanAt == 0 or (nowClk - rt.lastAutoScanAt) >= (interval - 0.5) then
                schedule("refresh")
            end
        end
        return false
    end)
end

local function tryInstallGameThreadHook()
    if type(RegisterHook) ~= "function" then
        return false
    end
    local ok, err = pcall(RegisterHook, "/Script/Pal.PalHUDInGame:TickWorldHUDs", onHudTick)
    if ok then
        rt.hookMode = true
        return true
    end
    log("TickWorldHUDs RegisterHook failed: " .. tostring(err))
    rt.hookMode = false
    return false
end

RegisterLoadMapPreHook(function()
    rt.sessionGen = rt.sessionGen + 1
    rt.frameTimers = {}
    rt.hookDisabled = false
    rt.hookErrorCount = 0
    input.resetAllKeyStates()
    cancelPreview()
    rt.refreshing = false
    ui.candidateCache = nil
    rt.goalListVersion = rt.goalListVersion + 1
    local ok, reason = pcall(panel.close, nil, { skipDeferred = true })
    if not ok then log(reason) end
    if panel.resetCaches then pcall(panel.resetCaches) end
    if game.resetCaches then pcall(game.resetCaches) end
    snapshot, snapshotProfile, workforceSnapshot = nil, nil, nil
    changedLabels = {}
    ui.displayedPlan = nil
    goalList, ui.goalItemId, ui.goalQuery, ui.goalCandPage = {}, nil, "", 1
    ui.goalMode = "batch"
    ui.goalSearchDraft, ui.goalTargetDraft, ui.goalTargetError = nil, "10", nil
    ui.lastLiveSearchText = ""
    ui.activeExceptions, ui.selectedException, ui.reviewModalOpen = {}, nil, false
    rt.lastExpeditionError = nil
    rt.lastManualRefreshClock, rt.lastToggleClock, rt.lastWorkforceScanAt, rt.lastAutoScanAt = nil, nil, 0, 0
    rt.pendingImmediateRefresh, rt.justSubmittedOrder = false, false
    orderProgressTrack = {}
    stationCollectCooldown = {}
    stationCollectBlocked = {}
    selfHealLog = {}
    selfHealState = newSelfHealState()
    resetP2State()
    goalRuntime = goalLoaded and goalMod.newRuntimeState()
        or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
    automation, rejected, deliveries, rt.lastTickMessage, blocked = false, {}, {}, nil, nil
    workforceOptState = {}
    modManagedPals, rt.lastPalDispatchNote = {}, nil
    rt.planDirty, rt.cachedPlan, rt.cachedWhy, rt.planCamp, rt.planRejectedExpiry = true, nil, nil, nil, nil
end)

if tryInstallGameThreadHook() then
    if panel.setTimerScheduler then
        panel.setTimerScheduler(function(delayMs, fn)
            return scheduleFrameTimer((delayMs or 0) / 1000, fn, true)
        end)
    end
    log("Input/timer driver: GameThread TickWorldHUDs hook (single-threaded)")
else
    if panel.setTimerScheduler then
        panel.setTimerScheduler(nil)
    end
    installLegacyBindings()
    log("Input/timer driver: legacy keybind/async fallback")
end

log("Loaded v0.8.0")
