local game = require("industrial_game")
local panel = require("industrial_panel")
local dashboard = require("industrial_dashboard")
local planner = require("industrial_planner")
local journal = require("industrial_journal")

local function optionalRequire(name)
    local ok, mod = pcall(require, name)
    return (ok and type(mod) == "table") and mod or nil
end

local goalMod = optionalRequire("industrial_goal")
local configMod = optionalRequire("industrial_config")
local i18n = optionalRequire("industrial_i18n")
local workforce = optionalRequire("industrial_workforce")
local workforceOpt = optionalRequire("industrial_workforce_opt")
local runtimeMod = optionalRequire("industrial_runtime")
local diagnosticsMod = optionalRequire("industrial_diagnostics")
local eventsMod = optionalRequire("industrial_events")
local demandMod = optionalRequire("industrial_demand")
local reservationMod = optionalRequire("industrial_reservation")
local serviceMod = optionalRequire("industrial_service")
local sharedStorageMod = optionalRequire("industrial_shared_storage")
local buildMod = optionalRequire("industrial_build")
local onlineMod = optionalRequire("industrial_online")

local snapshot, snapshotProfile, workforceSnapshot
local goals, changedLabels = {}, {}
local goalList = {}
local goalRuntime = goalMod and goalMod.newRuntimeState()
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
    inspectorOpen = false,
    viewPage = 1,
    candidateCache = nil,
    displayedPlan = nil,
    lastDiagnostic = nil,
}
local orderProgressTrack = {}
local stationCollectCooldown = {}
local stationCollectBlocked = {}
local selfHealLog = {}
local selfHealState = runtimeMod and runtimeMod.newSelfHealState() or {
    stallAttempts = {}, stallLastAt = {}, stallEscalated = {}, stallExcludedPals = {},
    chestProbeAt = {}, chestSig = {}, stationMissingLogged = {},
    expSkipCount = 0, expBackoffUntil = 0, expSkipCountById = {}, expBackoffUntilById = {},
    gathererCollectAt = {},
}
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
        etaCacheOnlyCamp = nil,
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
    timers = runtimeMod and runtimeMod.newTimerQueue() or nil,
    hookMode = false,
    inTick = false,
    hookDisabled = false,
    hookErrorCount = 0,
    goalListVersion = 0,
}

local cfg = configMod and configMod.defaults() or {
    language = "zh-CN",
    goalHysteresisPct = 10,
    palAutoDispatch = true,
    remoteDispatch = true,
    sharedBaseStorage = true,
    experimentalRemoteDispatch = false,
    experimentalPalAutoAssign = false,
    experimentalAutoExpedition = false,
    campRoles = {},
    disabledStations = {},
}
local buildUi = {
    feedbackText = nil,
    feedbackTone = nil,
    catalog = nil,
    sharedHooksReady = false,
    buildHookReady = false,
}
local buildOps = {}
local modManagedPals = {}
local workforceOptState = {}
local detectedConflicts = {}
local automation = false
local schedule, runAction
local rejected, deliveries = {}, journal.wrapRecords({})
local blocked
local directory = assert(debug.getinfo(1, "S").source:match("^@(.+[\\/])[^\\/]+$"))

local p3 = {
    sessionToken = "pic_" .. tostring(os.time()) .. "_" .. tostring(rt.sessionGen),
    eventBus = eventsMod and eventsMod.newBus({ sessionToken = "pic_" .. tostring(os.time()) .. "_" .. tostring(rt.sessionGen) }) or nil,
    demandStore = demandMod and demandMod.newStore() or nil,
    reservationStore = reservationMod and reservationMod.newStore() or nil,
    demandsPath = nil,
    reservationsPath = nil,
    baseCache = {},
    abstractSimReg = runtimeMod and runtimeMod.newAbstractSimRegistry() or nil,
    pendingServiceTransfers = {}, knownServiceTransfers = {},
    nextOrderSeq = 0,
    nextTransferSeq = 1,
    lastSummaryPublishAt = 0,
}
if p3.eventBus then p3.eventBus.sessionToken = p3.sessionToken end
local svc = nil

local function log(message)
    print("[PalIndustrialController] " .. message .. "\n")
end

local input = runtimeMod and runtimeMod.newInputState(game, log) or nil
local p3Ops = {}

function p3Ops.makeSessionToken()
    return "pic_" .. tostring(os.time()) .. "_" .. tostring(rt.sessionGen)
end

function p3Ops.getModRef()
    return rawget(_G, "ModRef")
end

function p3Ops.sanitizeJournalDemandIds(rawIds)
    if type(rawIds) ~= "table" then return {} end
    local out, seen = {}, {}
    for i = 1, #rawIds do
        local dId = rawIds[i]
        if type(dId) == "string" and dId ~= "" and dId ~= "-"
            and dId:match("^[%w_%-%.:%*]+$") and not seen[dId] then
            seen[dId] = true
            out[#out + 1] = dId
        end
    end
    return out
end

local function recordSelfHeal(event)
    if dashboard and dashboard.addSelfHealEvent then
        pcall(dashboard.addSelfHealEvent, selfHealLog, event, 30)
    end
end

local function scheduleFrameTimer(delaySec, fn, ignoreSessionGen)
    if not rt.timers then return false end
    return rt.timers:schedule(delaySec, fn, rt.sessionGen, ignoreSessionGen, os.clock())
end

local function drainFrameTimers(nowClk)
    if not rt.timers then return end
    rt.timers:drain(nowClk, function() return rt.sessionGen end, log)
end

local function t(key)
    if i18n then return i18n.t(cfg.language, key) end
    return key
end

function p3Ops.emit(topic, payload, opts)
    if not eventsMod or not p3.eventBus or not topic then return end
    local callOpts = type(opts) == "table" and opts or {}
    if callOpts.modRef == nil then callOpts.modRef = p3Ops.getModRef() end
    pcall(eventsMod.emit, p3.eventBus, topic, payload, callOpts)
end

function p3Ops.persistDemandsIfDirty()
    if not p3.demandStore or not p3.demandStore.dirty then return true end
    if not demandMod or not p3.demandsPath then return false, "demand path unavailable" end
    local ok, saved, err = pcall(demandMod.write, p3.demandsPath, p3.demandStore, journal.replace)
    if ok and saved then return true end
    local reason = ok and err or saved
    log("Demands save failed: " .. tostring(reason))
    return false, reason
end

function p3Ops.missingExternalDemand(id)
    local store = p3.demandStore
    return id and id:match("^dem_%d+_") and not (store and store.byId and store.byId[id])
end

function p3Ops.pauseLinkedBatches(linked)
    local store = p3.demandStore
    local candidates = {}
    for id in pairs(linked) do
        local d = store and store.byId and store.byId[id]
        if p3Ops.missingExternalDemand(id) then return false end
        if d and d.sourceMod ~= "player" and d.mode == "batch"
            and (d.status == "pending" or d.status == "running" or d.status == "blocked") then
            candidates[#candidates + 1] = { demand = d, status = d.status, updatedAt = d.updatedAt }
        end
    end
    if #candidates == 0 then return true end
    if not demandMod or not p3.demandsPath then return false end

    local paused, now, wasDirty = {}, os.time(), store.dirty
    local function rollback()
        for _, row in ipairs(candidates) do
            row.demand.status, row.demand.updatedAt = row.status, row.updatedAt
        end
        store.dirty = wasDirty
        return false
    end
    for _, row in ipairs(candidates) do
        local ok, changed = pcall(demandMod.pause, store, row.demand.demandId, now)
        if not ok or not changed then return rollback() end
        paused[#paused + 1] = changed
    end
    if not p3Ops.persistServiceMutation(p3Ops.persistDemandsIfDirty) then return rollback() end
    p2.etaCache = {}
    for _, d in ipairs(paused) do
        p3Ops.emit(eventsMod and eventsMod.TOPICS.DEMAND_UPDATED, d,
            { now = now, sourceMod = d.sourceMod, demandId = d.demandId })
    end
    return true
end

function p3Ops.persistReservationsIfDirty()
    if not p3.reservationStore or not p3.reservationStore.dirty then return true end
    if not reservationMod or not p3.reservationsPath then return false, "reservation path unavailable" end
    local ok, saved, err = pcall(reservationMod.write, p3.reservationsPath, p3.reservationStore, journal.replace)
    if ok and saved then return true end
    local reason = ok and err or saved
    log("Reservations save failed: " .. tostring(reason))
    return false, reason
end

function p3Ops.persistServiceMutation(save)
    local ok, reason = save()
    if not ok then
        automation = false
        rt.servicePersistenceError = "工业服务写入待核验 · 请重新进入世界"
        blocked = rt.servicePersistenceError
    end
    return ok, reason
end

local function saveConfig()
    if configMod and rt.configPath then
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
    if configMod and rt.configPath then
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
    if goalMod then
        goals = goalMod.toLegacyTargets(goalList)
    end
end

function p3Ops.syncPlayerDemands(snap)
    if demandMod and p3.demandStore then
        pcall(demandMod.syncFromPlayerGoals, p3.demandStore, goalList, snap or snapshot, os.time())
    end
end

local function persistGoalList(profile, priorityOnly)
    if goalMod and rt.goalsPath then
        local ok, reason = goalMod.write(rt.goalsPath, goalList, journal.replace)
        if not ok then error(reason or "无法保存目标配置") end
    end
    if not priorityOnly then
        syncLegacyGoalsFromList()
        saveGoals(profile)
    end
    p3Ops.syncPlayerDemands(snapshot)
    rt.goalListVersion = rt.goalListVersion + 1
    rt.planDirty = true
end

local function loadAllGoals(profile)
    if goalMod then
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

function p3Ops.normalizeLoadedDeliveries(rawRecords)
    local wrapped = journal.wrapRecords(rawRecords or {})
    if rawget(wrapped, false) == nil then
        for k, rec in pairs(wrapped) do
            if k ~= false and type(rec) == "table" and rec.kind == "T" then
                rawset(wrapped, k, nil)
                rawset(wrapped, false, rec)
                break
            end
        end
    end
    return wrapped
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
            batchId = g.batchId, deliveredQty = g.deliveredQty,
        }
    end
    return copy
end

local function isRemoteDispatchEnabled()
    if cfg.remoteDispatch ~= nil then return cfg.remoteDispatch == true end
    return cfg.experimentalRemoteDispatch ~= false
end

function p3Ops.hasActiveExternalDemands()
    if not demandMod or not p3.demandStore then return false end
    local active = demandMod.list(p3.demandStore, { externalOnly = true, activeOnly = true })
    return #active > 0
end

function p3Ops.compileEffectiveGoals(snap)
    if demandMod and p3.demandStore then
        local compiled, demandByGoalId = demandMod.compilePlannerGoals(p3.demandStore, goalList, snap or snapshot, os.time())
        if type(compiled) == "table" then return compiled, demandByGoalId end
    end
    return goalList, nil
end

local function enrichPlanOptions(options, snap)
    if type(options) ~= "table" then return options end
    if isRemoteDispatchEnabled() then
        options.crossScopeBatch = true
    end
    if workforce and workforce.inferCampRoles and snap then
        local okRoles, effectiveRoles = pcall(workforce.inferCampRoles, snap, workforceSnapshot, cfg.campRoles, cfg.disabledStations)
        if okRoles and type(effectiveRoles) == "table" then
            options.campRoles = effectiveRoles
        end
    end
    if workforce and workforce.campSuitabilityPower and workforceSnapshot and workforceSnapshot.readable then
        local okPow, pow = pcall(workforce.campSuitabilityPower, workforceSnapshot)
        if okPow and type(pow) == "table" then options.campSuitabilityPower = pow end
    end
    if workforce and workforce.ranchSupplyItems and snap then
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
    if reservationMod and p3.reservationStore then
        options.externalReserves = reservationMod.getEffectiveReserves(p3.reservationStore)
    end
    return options
end

local function planningInputs(snap)
    local targetSnap = snap or snapshot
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
    enrichPlanOptions(options, targetSnap)
    local effectiveGoals, demandByGoalId = p3Ops.compileEffectiveGoals(targetSnap)
    if targetSnap and not targetSnap.incomplete and #effectiveGoals > 0 then
        planner.prepareRecipeIndex(targetSnap)
    end
    local held = targetSnap and targetSnap.heldNativeDemandIds
    -- An empty filtered list is meaningful, not a reason to restore old targets.
    local fallbackGoals = held and next(held) and #effectiveGoals == 0 and {} or goals
    return fallbackGoals, options, effectiveGoals, demandByGoalId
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
    if workforce and workforce.suitabilityName then
        return workforce.suitabilityName(suitId, en and "en-US" or "zh-CN")
    end
    return (workforce and workforce.suitabilityNames and workforce.suitabilityNames[suitId]) or nil
end

local baselinePalNames = nil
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
        if (cfg.language or "zh-CN") == "zh-CN" and workforce and workforce.baselineCatalog then
            if not baselinePalNames then
                baselinePalNames = {}
                for _, sp in ipairs(workforce.baselineCatalog() or {}) do
                    if sp.id and sp.name then baselinePalNames[sp.id] = sp.name end
                end
            end
            local baseName = baselinePalNames[charId] or baselinePalNames[cleanId]
            if baseName and baseName ~= "" then return baseName end
        end
        if pal and type(pal.name) == "string" and pal.name ~= "" then return pal.name end
        return charId
    end
    if pal and type(pal.name) == "string" and pal.name ~= "" then return pal.name end
    return tostring(fallbackId or "")
end

local function computeCampChestSig(snap, campId)
    local camp = snap and campId and snap.campById and snap.campById[campId]
    if not camp then return nil end
    local total = 0
    for _, cnt in pairs(camp.stock or {}) do
        if type(cnt) == "number" then total = total + cnt end
    end
    return tostring(camp.storageKey or "") .. ":" .. tostring(total)
end

local rtOps = {}
function rtOps.buildRuntimeDeps()
    return {
        goalRuntime = goalRuntime,
        orderProgressTrack = orderProgressTrack,
        stationCollectBlocked = stationCollectBlocked,
        stationCollectCooldown = stationCollectCooldown,
        selfHealState = selfHealState,
        p2 = p2,
        deliveries = deliveries,
        dashboard = dashboard,
        modManagedPals = modManagedPals,
        workforceOptState = workforceOptState,
        game = game,
        log = log,
        recordSelfHeal = recordSelfHeal,
        isAutomationActive = function() return automation end,
        isBlocked = function() return blocked ~= nil and blocked ~= false end,
        isExternalOccupied = function(stId) return p2.externalOccupied[stId] ~= nil end,
        setJustSubmittedOrder = function(v) rt.justSubmittedOrder = (v == true) end,
    }
end

function rtOps.nativeAckBlocked()
    return not (not rt.goalError and rt.goalsPath and goalMod
        and type(goalMod.playerDemandId) == "function" and type(goalMod.write) == "function")
end

function rtOps.buildDiagDeps(context, includeBuildCatalog)
    local buildCat = nil
    local needBuildCat = (ui.goalSearchScope ~= "item") or (buildOps.parseBuildId(ui.goalItemId) ~= nil)
    if context and buildMod and buildOps.ensureCatalog and needBuildCat
        and (includeBuildCatalog == true or panel.isOpen() or ui.goalSearchScope == "build"
            or (type(ui.goalQuery) == "string" and ui.goalQuery ~= "")) then
        buildCat = buildOps.ensureCatalog(context, false)
    end
    return {
        snapshot = snapshot,
        getSnapshot = function() return snapshot end,
        context = context,
        cfg = cfg,
        ui = ui,
        rt = rt,
        p2 = p2,
        goalList = goalList,
        goalRuntime = goalRuntime,
        goalListVersion = rt.goalListVersion,
        nativeAckBlocked = rtOps.nativeAckBlocked(),
        deliveries = deliveries,
        selfHealLog = selfHealLog,
        workforceSnapshot = workforceSnapshot,
        modManagedPals = modManagedPals,
        detectedConflicts = detectedConflicts,
        blocked = blocked,
        isBlocked = function() return blocked end,
        automation = automation,
        isAutomationActive = function() return automation end,
        game = game,
        dashboard = dashboard,
        planner = planner,
        goalMod = goalMod,
        i18n = i18n,
        workforce = workforce,
        changedLabels = changedLabels,
        t = t,
        itemLabel = itemLabel,
        safeCampLabel = safeCampLabel,
        isRemoteDispatchEnabled = isRemoteDispatchEnabled,
        buildSimOptions = buildSimOptions,
        buildCatalog = buildCat,
        checkBuildMaterials = buildMod and function(snap, camp, entry, shared)
            return buildOps.checkMaterials(context, snap, camp, entry, shared)
        end or nil,
    }
end

function rtOps.ensureSnapshotOutputIndex(snap)
    if diagnosticsMod and diagnosticsMod.ensureSnapshotOutputIndex then
        return diagnosticsMod.ensureSnapshotOutputIndex(snap)
    end
    return nil, nil
end

function rtOps.candidateStatus(item, availableMaterial, required, campId, currentCamp, ranchSupply, diagDeps)
    if not diagnosticsMod then return "blocked", t("goal_state_syncing") end
    return diagnosticsMod.candidateStatus(diagDeps or rtOps.buildDiagDeps(nil), item, availableMaterial, required, campId, currentCamp, ranchSupply)
end

function rtOps.findGoalCandidates(context, needle, page, rowByItem, availableMaterial, ranchSupply, diagDeps)
    if not diagnosticsMod then return {}, 1, 1, 0 end
    return diagnosticsMod.findGoalCandidates(diagDeps or rtOps.buildDiagDeps(context), context, needle, page, rowByItem, availableMaterial, ranchSupply)
end

function rtOps.updateOrderStalls(nextSnapshot)
    if runtimeMod and runtimeMod.updateOrderStalls then
        runtimeMod.updateOrderStalls(rtOps.buildRuntimeDeps(), nextSnapshot)
    end
end

function rtOps.probeBlockedStationChests(nextSnapshot)
    if runtimeMod and runtimeMod.probeBlockedStationChests then
        runtimeMod.probeBlockedStationChests(rtOps.buildRuntimeDeps(), nextSnapshot)
    end
end

function rtOps.runSelfHealing(context, nextSnapshot)
    if runtimeMod and runtimeMod.runSelfHealing then
        runtimeMod.runSelfHealing(rtOps.buildRuntimeDeps(), context, nextSnapshot)
    end
end

function buildOps.hasAuthority(context)
    if type(context) ~= "table" or not game.valid(context.pc) then return false end
    local ok, auth = pcall(function()
        return context.pc.HasAuthority and context.pc:HasAuthority()
    end)
    return ok and auth == true
end

function buildOps.liveContext()
    if not snapshotProfile then return nil end
    local ok, ctx = pcall(game.player)
    if ok and ctx and ctx.world and ctx.guild and ctx.world .. "-" .. ctx.guild == snapshotProfile then
        return ctx
    end
end

function buildOps.ensureHooks(context, throttled)
    if buildUi.sharedHooksReady and buildUi.buildHookReady then return end
    if not buildOps.hasAuthority(context) then return end
    local nowClk = os.clock()
    if throttled and buildUi.lastHookTryAt and (nowClk - buildUi.lastHookTryAt) < 5.0 then return end
    buildUi.lastHookTryAt = nowClk
    if not buildUi.sharedHooksReady and sharedStorageMod and sharedStorageMod.installHooks then
        local ok, installed = pcall(sharedStorageMod.installHooks, {
            getContext = buildOps.liveContext,
            isEnabled = function() return snapshotProfile ~= nil and cfg.sharedBaseStorage ~= false end,
            log = log,
        })
        buildUi.sharedHooksReady = ok and installed == true
    end
    if not buildUi.buildHookReady and buildMod and buildMod.installHooks then
        local ok, installed = pcall(buildMod.installHooks, {
            log = log,
            onBuildResult = function(res)
                local pending = rt.pendingBuild
                if type(res) == "table" and pending and buildOps.finishPending() then
                    local en = (cfg.language == "en-US")
                    log(("Build receipt: buildId=%s result=%s code=%s"):format(
                        pending.buildId, tostring(res.rawResult or "model"), tostring(res.code)))
                    buildUi.feedbackText = en
                        and tostring(res.en or res.code or "")
                        or tostring(res.zh or res.code or "")
                    buildUi.feedbackTone = res.ok and "good" or "danger"
                    buildUi.feedbackCode = res.code
                    buildUi.feedbackKind, buildUi.feedbackId, buildUi.feedbackCamp = "build", pending.buildId, pending.campId
                    -- The server may answer after the click handler has drawn
                    -- "pending". Never issue a second request on receipt.
                    if not buildUi.submitting and panel.isOpen() then
                        if rt.hookMode then
                            scheduleFrameTimer(0.05, function()
                                if panel.isOpen() and not rt.pendingBuild then runAction("buildReceipt") end
                            end)
                        else
                            schedule("buildReceipt")
                        end
                    end
                end
            end,
        })
        buildUi.buildHookReady = ok and installed == true
    end
end

function buildOps.parseBuildId(id)
    if type(id) ~= "string" then return nil end
    if id:sub(1, 6) == "build:" then
        local bid = id:sub(7)
        return bid ~= "" and bid or nil
    end
    return nil
end

function buildOps.resetState()
    rt.facilityChanges, buildUi.facilityChange = {}, nil
    rt.expeditionIssue = nil
    buildUi.lastRejected, buildUi.submitting = nil, nil
    ui.goalSearchScope = "all"
    buildUi.feedbackText = nil
    buildUi.feedbackTone = nil
    buildUi.catalog = nil
    buildUi.catalogAt = nil
    buildUi.reviewing = nil
end

function buildOps.resolveTargetCamp(context, snap)
    local campById = snap and snap.campById
    if ui.goalCampId and ui.goalCampId ~= "*" and campById and campById[ui.goalCampId] then
        return ui.goalCampId
    end
    local cur = context and context.currentCamp
    if cur and campById and campById[cur] then
        return cur
    end
    local camps = snap and snap.camps
    if type(camps) == "table" and camps[1] and camps[1].id then
        return camps[1].id
    end
    return cur
end

function buildOps.ensureCatalog(context, forceRefresh)
    if not buildMod or not buildMod.readBuildCatalog then return {} end
    local nowClk = os.clock()
    if not forceRefresh and type(buildUi.catalog) == "table" and buildUi.catalogAt
        and (nowClk - buildUi.catalogAt) < 5.0 then
        return buildUi.catalog
    end
    local okC, cat = pcall(buildMod.readBuildCatalog, context, { forceRefresh = forceRefresh == true })
    if okC and type(cat) == "table" then
        buildUi.catalog = cat
        buildUi.catalogAt = nowClk
    elseif type(buildUi.catalog) ~= "table" then
        buildUi.catalog = {}
    end
    return buildUi.catalog
end

function buildOps.findCatalogEntry(context, buildId)
    if type(buildId) ~= "string" or buildId == "" then return nil end
    local cat = buildOps.ensureCatalog(context, false)
    for i = 1, #cat do
        if cat[i] and cat[i].buildId == buildId then return cat[i] end
    end
    return nil
end

-- The native cargo count and the physical camp counts are disjoint. Protected
-- materials never enter the budget used for the order or its ingredient list.
function buildOps.freeStock(snap, target, homes)
    local store = p3.reservationStore
    if not (reservationMod and store) then return function() return 0, 0 end end
    local floors = reservationMod.playerSafetyFloors(goalList)
    return function(item)
        local atTarget, sum, byCamp = 0, 0, {}
        -- A general inventory can include a feed box or a newly locked
        -- chest that the build registry rejects. Keep preview and debit
        -- counts aligned without editing the planner's physical totals.
        local excluded, excludedTotal = {}, 0
        if homes then
            for _, st in pairs(snap.storage or {}) do
                if st.chestId and homes[st.chestId] ~= st.camp then
                    local amount = st.stock[item] or 0
                    excluded[st.camp] = (excluded[st.camp] or 0) + amount
                    excludedTotal = excludedTotal + amount
                end
            end
        end
        for _, camp in ipairs(snap.camps or {}) do
            local bd = reservationMod.getStockBreakdown(store, snap, item, camp.id, floors)
            local qty = (bd.stockKnown and not journal.holdsStock(snap, item, camp.id)) and bd.available or 0
            qty = math.max(0, qty - (excluded[camp.id] or 0))
            byCamp[camp.id], sum = qty, sum + qty
            if camp.id == target then atTarget = qty end
        end
        local total = reservationMod.getStockBreakdown(store, snap, item, "*", floors)
        return atTarget, math.min(sum, math.max(0, total.available - excludedTotal)), byCamp
    end
end

function buildOps.checkMaterials(context, snap, target, entry, shared)
    if context.serverGuest then return buildMod.checkMaterials(snap, target, entry, false, context) end
    local homes = shared and sharedStorageMod and sharedStorageMod.buildChestHomes()
    return buildMod.checkMaterials(snap, target, entry, homes ~= nil and homes ~= false, context,
        buildOps.freeStock(snap, target, homes))
end

function buildOps.formatSharedStatus(lang)
    local en = (lang == "en-US")
    if sharedStorageMod and sharedStorageMod.getStatus then
        local okS, st = pcall(sharedStorageMod.getStatus)
        if okS and type(st) == "table" then
            if st.cleanupPending then
                return en and "Unlink pending" or "仓储解绑待重试"
            end
            if cfg.sharedBaseStorage == false then return en and "Shared: OFF" or "资源互通：关" end
            if not st.enabled or st.lastError then return en and "Storage · check links" or "互通 · 待核验" end
            local camps = tonumber(st.camps) or 0
            local chests = tonumber(st.chests) or 0
            return en
                and ("Shared · %d bases / %d chests"):format(camps, chests)
                or ("互通 · %d 据点 / %d 箱"):format(camps, chests)
        end
    end
    return en and "Shared: unavailable" or "资源互通：不可用"
end

function buildOps.formatMaterialSummary(context, entry, matDetails, lang)
    local mats = type(entry) == "table" and type(entry.materials) == "table" and entry.materials or {}
    local keys = {}
    for k in pairs(mats) do keys[#keys + 1] = k end
    table.sort(keys)
    if #keys == 0 then
        return i18n and i18n.t(lang, "build_mat_free") or ((lang == "en-US") and "No materials required" or "无需材料")
    end
    local parts, gaps, moves = {}, {}, {}
    for i = 1, #keys do
        local itemId = keys[i]
        local d = type(matDetails) == "table" and matDetails[itemId] or nil
        local req = (d and tonumber(d.required)) or tonumber(mats[itemId]) or 0
        local avail = (d and tonumber(d.available)) or 0
        local name = itemLabel(context, itemId)
        parts[#parts + 1] = ("%s %d/%d"):format(name, math.floor(avail), math.floor(req))
        if d and d.shortage > 0 then
            gaps[#gaps+1] = name .. " ×" .. d.shortage
        elseif d and d.toMove > 0 then
            moves[#moves+1] = name .. " ×" .. d.toMove
        end
    end
    local en = lang == "en-US"
    if #gaps > 0 then return (en and "Short " or "还缺 ") .. table.concat(gaps, " · ") end
    if #moves > 0 then
        local text = #moves <= 2 and table.concat(moves, " · ")
            or (en and ("%d ingredients"):format(#moves) or ("%d 种材料"):format(#moves))
        return (en and "Transfer " or "调入 ") .. text, true
    end
    if #parts > 2 then return (en and "%d ingredients ready" or "%d 种材料已齐备"):format(#parts) end
    return table.concat(parts, " · ")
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
    ui.inspectorOpen = false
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
    if readOnly and goalMod then
        displayGoals = cloneGoalList(goalList)
        displayRuntime = {}
        for key, value in pairs(goalRuntime) do displayRuntime[key] = value end
        displayRuntime.met = {}
        for id, met in pairs(goalRuntime.met or {}) do displayRuntime.met[id] = met end
    end
    local evalRes = goalMod and goalMod.evaluate(snapshot, displayGoals, displayRuntime, {
        defaultHysteresisPct = cfg.goalHysteresisPct or 10,
        diagnostic = ui.lastDiagnostic,
        automation = automation,
    }) or { rows = {}, activeGoals = {}, suitabilityDemands = {} }
    if not readOnly and goalMod and snapshotProfile then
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
    local diagDeps = rtOps.buildDiagDeps(context, true)
    local availableMaterial = planner.materialStock(snapshot, displayGoals, { runtime = displayRuntime })
    local drawRanchSupply = nil
    if workforce and workforce.ranchSupplyItems and snapshot and type(snapshot.ranches) == "table" and #snapshot.ranches > 0 then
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
                local fallback = rtOps.candidateStatus(row.itemId, availableMaterial,
                    math.max(1, row.need), row.campId, context.currentCamp, drawRanchSupply, diagDeps)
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
        local siteCount = #(snapshot and snapshot.buildSites or {})
        local totalRows = siteCount + #goalRows
        local totalPages = math.max(1, math.ceil(totalRows / pageSize))
        local page = math.max(1, math.min(ui.viewPage or 1, totalPages))
        local displayStart = (page - 1) * pageSize + 1
        local displayEnd = math.min(totalRows, displayStart + pageSize - 1)
        local pageStart = math.max(1, displayStart - siteCount)
        local pageEnd = math.min(#goalRows, displayEnd - siteCount)
        for i = pageStart, pageEnd do
            local row = goalRows[i]
            if row then
                if row.state == "met" or row.state == "done" or row.state == "paused" or row.state == "syncing"
                    or (row.exception and (row.exception.code == "stall" or row.exception.code == "delivery_stall")) then
                    row.etaHint = ""
                else
                    local simKey = table.concat({
                        tostring(row.id), tostring(row.need), tostring(row.current),
                        tostring(row.pending), tostring(row.state), tostring(snapshot.at),
                        tostring(p2.externalConflictCount), tostring(lang),
                        tostring(rt.goalListVersion), tostring(row.exception and row.exception.code or ""),
                    }, "|")
                    local cachedEta = p2.etaCache[simKey]
                    if cachedEta ~= nil then
                        row.etaHint = cachedEta
                    else
                        if not sharedSimOpts then
                            sharedSimOpts = buildSimOptions(context, snapshot)
                        end
                        local okSim, simRes = pcall(planner.simulateGoal, snapshot, {
                            itemId = row.itemId, campId = row.campId, target = row.current + row.need,
                        }, sharedSimOpts)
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
    local candidates, candPage, candPages, totalCandidates = rtOps.findGoalCandidates(
        context, ui.goalQuery, ui.goalCandPage, rowByItem, availableMaterial, drawRanchSupply, diagDeps)
    local candidatesMs = (os.clock() - candStart) * 1000
    ui.goalCandPage = candPage
    local exceptions, needsReview = {}, false
    local report = buildUi.feedbackText
    if report and not rt.pendingBuild and (buildUi.feedbackTone == "warn" or buildUi.feedbackTone == "danger") then
        local id = buildUi.feedbackId
        local entry = id and buildOps.findCatalogEntry(context, id)
        diagDeps.buildAlert = {
            kind = buildUi.feedbackKind, code = buildUi.feedbackCode,
            buildId = id, buildLabel = entry and entry.label,
            campId = buildUi.feedbackCamp, message = report, severity = buildUi.feedbackTone,
        }
    end
    diagDeps.pendingBuildBlock = rt.pendingBuild ~= nil and blocked == buildOps.pendingReason()
    diagDeps.expeditionIssue = rtOps.expIssue(snapshot)
    if diagnosticsMod and diagnosticsMod.buildGoalExceptions then
        exceptions, needsReview = diagnosticsMod.buildGoalExceptions(diagDeps, context, evalRes.rows, en, sharedSimOpts)
    end
    ui.activeExceptions = exceptions
    if ui.selectedException then
        local matched = nil
        for _, ex in ipairs(exceptions) do
            if ex.code == ui.selectedException.code then matched = ex; break end
        end
        ui.selectedException = matched or ui.selectedException
    end
    local dispatchedPals = diagnosticsMod and diagnosticsMod.buildDispatchedPals(diagDeps, context, en) or {}
    local expeditionSummary, expeditionActionKind = nil, nil
    if diagnosticsMod and diagnosticsMod.buildExpeditionSummary then
        expeditionSummary, expeditionActionKind = diagnosticsMod.buildExpeditionSummary(diagDeps, context, en)
    end
    local selStock, selStatus, selReason, selPending, selGuildShared
    local selectedKind, selectedBuildId, selectedBuildLabel = "item", nil, nil
    local selectedBuildIsMod, selectedBuildUnlocked, selectedBuildCanAfford = false, true, false
    local selectedBuildMaterials, selectedBuildCanQueueMissing, needsTransfer = nil, false, false
    local parsedBuildId = buildOps.parseBuildId(ui.goalItemId)
    if parsedBuildId then
        selectedKind = "build"
        selectedBuildId = parsedBuildId
        local entry = buildOps.findCatalogEntry(context, parsedBuildId)
        if entry then
            selectedBuildLabel = entry.label or parsedBuildId
            selectedBuildIsMod = (entry.isMod == true)
            selectedBuildUnlocked = (entry.unlocked == true)
            local targetCampId = buildOps.resolveTargetCamp(context, snapshot)
            local sharedOn = (cfg.sharedBaseStorage ~= false)
            local matDetails = {}
            if buildMod and buildMod.checkMaterials then
                local okM, aff, det = pcall(buildOps.checkMaterials, context, snapshot, targetCampId, entry, sharedOn)
                if okM then
                    selectedBuildCanAfford = (aff == true)
                    matDetails = type(det) == "table" and det or {}
                end
            end
            selectedBuildMaterials, needsTransfer = buildOps.formatMaterialSummary(context, entry, matDetails, lang)
            if not selectedBuildUnlocked then
                selStatus = "blocked"
                selReason = en and "Building is not unlocked in Tech Tree." or "该建筑尚未在科技树解锁。"
            elseif selectedBuildCanAfford then
                selStatus = "ready"
            else
                selStatus = "materials"
                for matId, det in pairs(matDetails) do
                    local shortQty = type(det) == "table" and (tonumber(det.shortage) or tonumber(det.missing) or 0) or 0
                    if shortQty > 0 then
                        local avail = snapshot.recipeAvailability and snapshot.recipeAvailability[matId]
                        if (avail and avail.unlocked) or (snapshot.recipesByOutput and snapshot.recipesByOutput[matId]) then
                            selectedBuildCanQueueMissing = true
                            break
                        end
                    end
                end
            end
        else
            selectedBuildLabel = parsedBuildId
            selectedBuildUnlocked = false
            selStatus = "blocked"
            selReason = en and "Building entry unavailable." or "建筑条目不可用。"
        end
        -- A submitted building and the stock for a *second* one are separate.
        -- Match both the building and base so a receipt cannot relabel another selection.
        local camp = buildOps.resolveTargetCamp(context, snapshot)
        if rt.pendingBuild and rt.pendingBuild.buildId == parsedBuildId and rt.pendingBuild.campId == camp then
            selStatus, selectedBuildCanQueueMissing = "build_waiting", false
        elseif buildUi.feedbackText and buildUi.feedbackTone == "good" and buildUi.feedbackId == parsedBuildId
            and buildUi.feedbackCamp == camp and (buildUi.feedbackCode == "success" or buildUi.feedbackCode == "new_model_verified") then
            selStatus = "build_confirmed"
        end
    elseif ui.goalItemId then
        selStock = goalMod and goalMod.campStock(snapshot, ui.goalCampId, ui.goalItemId)
            or ((snapshot and snapshot.stock and snapshot.stock[ui.goalItemId]) or 0)
        selPending = goalMod and goalMod.campPending(snapshot, ui.goalCampId, ui.goalItemId)
            or ((snapshot and snapshot.pending and snapshot.pending[ui.goalItemId]) or 0)
        local guildStorage = snapshot and snapshot.guildStorage
        if guildStorage and guildStorage.status == "known" then
            selGuildShared = guildStorage.stock[ui.goalItemId]
        end
        local requested = tonumber(ui.goalTargetDraft)
        if requested and requested < 1 then requested = nil end
        selStatus, selReason = rtOps.candidateStatus(ui.goalItemId, availableMaterial, requested, nil, context.currentCamp, drawRanchSupply, diagDeps)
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
    local reviewModal = (ui.reviewModalOpen and diagnosticsMod)
        and diagnosticsMod.buildReviewModal(diagDeps, context, snapshot, deliveries, lang) or nil
    if reviewModal then
        local chosen, first, count
        count = 0
        for _, item in ipairs(reviewModal.items) do
            if not item.readOnly and item.orderId then
                first, count = first or item.orderId, count + 1
                if item.orderId == ui.reviewOrderId then chosen = item.orderId end
            end
        end
        reviewModal.selectedId = chosen or (count == 1 and first or nil)
        reviewModal.canAcknowledge = reviewModal.canAcknowledge and reviewModal.selectedId ~= nil
    end
    local reviewCount = reviewModal and #reviewModal.items
        or (diagnosticsMod and diagnosticsMod.countReviewItems(deliveries) or 0)
    local externalCount = (demandMod and p3.demandStore)
        and #demandMod.list(p3.demandStore, { externalOnly = true, activeOnly = true }) or 0
    local reservationCount = (reservationMod and p3.reservationStore)
        and #reservationMod.list(p3.reservationStore, { activeOnly = true }) or 0
    local inspector = (ui.inspectorOpen and diagnosticsMod and diagnosticsMod.buildDemandInspector)
        and diagnosticsMod.buildDemandInspector(diagDeps, snapshot, p3.demandStore, p3.reservationStore, lang)
        or nil

    local displayRows = {}
    for _, s in ipairs((snapshot and snapshot.buildSites) or {}) do
        local assigned = tonumber(s.assignedCount) or 0
        local maxW = tonumber(s.maxWorkers) or 0
        local siteLabel = s.label or s.masterId or s.buildId or s.id
        displayRows[#displayRows + 1] = {
            id = "site:" .. tostring(s.id),
            siteId = s.id,
            isBuildSite = true,
            mode = "build",
            state = "running",
            label = siteLabel,
            itemLabel = siteLabel,
            camp = s.camp,
            campLabel = safeCampLabel(snapshot, s.camp),
            progress = tonumber(s.progress) or 0,
            assignedCount = assigned,
            maxWorkers = maxW,
        }
    end
    for _, r in ipairs(evalRes.rows or {}) do
        displayRows[#displayRows + 1] = r
    end

    local content = dashboard.goalConsole(snapshot, displayRows, {
        lang = lang,
        serverGuest = context.serverGuest == true,
        facilityLabel = game.stationLabel and function(masterId) return game.stationLabel(context, masterId) end,
        sharedStatus = context.serverGuest and (en and "Online · native requests" or "联机 · 原版请求") or buildOps.formatSharedStatus(lang),
        stageBeforePlacement = needsTransfer and buildMod and buildMod.isPalworld11(context) and buildOps.hasAuthority(context),
        goalMode = ui.goalMode,
        automation = automation,
        blocked = blocked,
        status = blocked and "blocked" or (snapshot.incomplete and "syncing" or (automation and "running" or "paused")),
        campLabel = campLabelText,
        campId = ui.goalCampId,
        itemLabel = selectedBuildLabel or (ui.goalItemId and labelItem(ui.goalItemId) or nil),
        itemId = ui.goalItemId,
        selectedKind = selectedKind,
        selectedBuildId = selectedBuildId,
        selectedBuildIsMod = selectedBuildIsMod,
        selectedBuildUnlocked = selectedBuildUnlocked,
        selectedBuildCanAfford = selectedBuildCanAfford,
        selectedBuildCanQueueMissing = selectedBuildCanQueueMissing,
        selectedBuildMaterials = selectedBuildMaterials,
        searchScope = ui.goalSearchScope or "all",
        buildFeedback = buildUi.feedbackText,
        buildFeedbackTone = buildUi.feedbackTone,
        pendingBuild = rt.pendingBuild,
        pendingBuildCamp = rt.pendingBuild and safeCampLabel(snapshot, rt.pendingBuild.campId) or nil,
        reviewingBuild = (rt.pendingBuild ~= nil and buildUi.reviewing == rt.pendingBuild),
        selectedStock = selStock,
        selectedGuildShared = selGuildShared,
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
        inspectorOpen = ui.inspectorOpen == true,
        inspector = inspector,
        hasExternalDemands = externalCount > 0,
        externalDemandCount = externalCount,
        activeReservationCount = reservationCount,
        needsReview = needsReview,
        currentAction = ui.displayedPlan,
        palPlanNote = palPlanNote,
        palAutoDispatch = cfg.palAutoDispatch ~= false,
        page = ui.viewPage,
    })
    if context.serverGuest then
        local client = rt.online
        content.guestPending = client and client.pending ~= nil or false
        content.guestConfirm = client and client.confirm == true or false
        content.guestCanOrder = client and onlineMod.canOrder(snapshot, context.currentCamp, ui.goalItemId) or false
        if client and client.pending then
            content.buildFeedback, content.buildFeedbackTone = onlineMod.pendingText(client,en), "warn"
        elseif not client then
            content.buildFeedback = en and "Online ledger unavailable. Check the mod folder." or "联机记录不可用，请检查 MOD 目录。"
            content.buildFeedbackTone = "danger"
        end
    end
    ui.viewPage = content.page
    local showStart = os.clock()
    local shown, err = pcall(panel.show, context, { lang = lang, content = content })
    local panelShowMs = (os.clock() - showStart) * 1000
    if not shown then
        pcall(closePanel, context)
        log("Panel unavailable: " .. tostring(err))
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
    elseif (next(goals) or p3Ops.hasActiveExternalDemands()) and why then
        ui.displayedPlan = why.item and ("%s · %s"):format(why.message, itemLabel(context, why.item)) or why.message
    end
end

local function saveJournal()
    local transferState = (p3.nextTransferSeq > 1 or rt.pendingBuild)
        and { seq = p3.nextTransferSeq, requests = p3.knownServiceTransfers, pendingBuild = rt.pendingBuild } or nil
    local saved, reason = journal.write(rt.journalPath, deliveries, transferState)
    if not saved then
        rt.journalError = "任务记录无法保存 · 补货已暂停"
        automation, blocked = false, rt.journalError
        error(reason)
    end
end

function buildOps.pendingReason()
    if rt.pendingBuild then return "建造待核验 · 请查看右下角异常提醒" end
end

-- Called only for a matched live receipt or a deliberate review of the same
-- journal entry. Never replay a build after a restart, timeout or RPC error.
function buildOps.finishPending()
    local previous = rt.pendingBuild
    if not previous or rt.journalError or not snapshotProfile then return false end
    local reason = buildOps.pendingReason()
    rt.pendingBuild = nil
    local ok, err = pcall(saveJournal)
    if not ok then
        rt.pendingBuild = previous
        log("Build settlement write failed: " .. tostring(err))
        return false
    end
    if buildMod and buildMod.clearPending then pcall(buildMod.clearPending) end
    buildUi.reviewing, rt.planDirty = nil, true
    if blocked == reason then blocked = nil end
    return true
end

local function countPending(nextSnapshot)
    nextSnapshot.pending = {}
    for _, category in ipairs({ nextSnapshot.queued, nextSnapshot.buffered, nextSnapshot.inTransit }) do
        for item, count in pairs(category) do
            nextSnapshot.pending[item] = (nextSnapshot.pending[item] or 0) + count
        end
    end
end

function rtOps.rebuildAwaitingIndexes(snap)
    if type(snap) ~= "table" then return end
    local awaiting = {}
    local awaitingCampByItem = {}
    local awaitingByCamp = {}
    local awaitingStations = {}
    local stockHeldByCamp = {}
    local list = journal.listOrders(deliveries)
    for i = 1, #list do
        local rec = list[i]
        if rec.kind == "P" then
            local stationId = rec.station or rec.first
            local campId = rec.second
            local holds = journal.recordHoldsCampStock(rec)
            if stationId and stationId ~= "" then
                awaitingStations[stationId] = {
                    stationId = stationId,
                    camp = campId,
                    item = rec.item,
                    orderId = rec.orderId,
                    managedPickup = rec.managedPickup == true,
                    seen = rec.seen == true,
                    manual = rec.manual == true,
                }
            end
            if awaiting[rec.item] == nil then
                awaiting[rec.item] = stationId
                if campId then awaitingCampByItem[rec.item] = campId end
            end
            if campId then
                awaitingByCamp[campId] = awaitingByCamp[campId] or {}
                if awaitingByCamp[campId][rec.item] == nil or holds then
                    awaitingByCamp[campId][rec.item] = stationId
                end
                if holds then
                    stockHeldByCamp[campId] = stockHeldByCamp[campId] or {}
                    stockHeldByCamp[campId][rec.item] = true
                end
            end
        elseif rec.kind == "T" and journal.recordHoldsCampStock(rec) then
            if rec.first then
                stockHeldByCamp[rec.first] = stockHeldByCamp[rec.first] or {}
                stockHeldByCamp[rec.first][rec.item] = true
            end
            if rec.second then
                stockHeldByCamp[rec.second] = stockHeldByCamp[rec.second] or {}
                stockHeldByCamp[rec.second][rec.item] = true
            end
        end
    end
    snap.awaiting = awaiting
    snap.awaitingCampByItem = awaitingCampByItem
    snap.awaitingByCamp = awaitingByCamp
    snap.awaitingStations = awaitingStations
    snap.stockHeldByCamp = stockHeldByCamp
end

local function attachDeliveries(nextSnapshot)
    nextSnapshot.manualReview = {}
    for _, record in pairs(deliveries) do
        if type(record) == "table" and (record.kind == "T" or record.manual) then
            nextSnapshot.manualReview[record.item] = true
        end
    end
    rtOps.rebuildAwaitingIndexes(nextSnapshot)
end

function p3Ops.releaseTerminalReservations(now)
    if not reservationMod or not p3.reservationStore or not p3.demandStore then return true end
    local released = reservationMod.releaseTerminalDemands(p3.reservationStore, p3.demandStore.byId, now)
    if not p3Ops.persistReservationsIfDirty() then return false end
    for _, res in ipairs(released) do
        p3Ops.emit(eventsMod and eventsMod.TOPICS.RESERVATION_RELEASED, res,
            { now = now, sourceMod = res.sourceMod, demandId = res.demandId })
    end
    return true
end

function p3Ops.applyDeliveryAllocations(record, deltaDelivered, now, receiptId)
    if not demandMod or not p3.demandStore or not deltaDelivered or deltaDelivered <= 0 then
        return false
    end
    -- A lost demand file can look like an empty store. Keep the receipt until
    -- its external owners are known; a valid ingredient may allocate nothing.
    for _, id in ipairs(record.demandIds or {}) do
        if p3Ops.missingExternalDemand(id) then return false end
    end
    local verifiedPickup = record.managedPickup == true
        or (record.kind == "T" and record.transferRequestId ~= nil and journal.validMoveEvidence(record.move))
        or journal.plannerTransferReceiptId(record) ~= nil
    local okAlloc, allocs, replay = pcall(demandMod.allocateDelivery, p3.demandStore, record.item, record.second,
        deltaDelivered, record.demandIds, now, receiptId, verifiedPickup)
    if not okAlloc or type(allocs) ~= "table" then return false end
    if receiptId and not p3Ops.persistDemandsIfDirty() then return false end
    if #allocs == 0 then return true end
    for _, alloc in ipairs(allocs) do
        if alloc.completed and alloc.sourceMod ~= "player" then
            if not p3Ops.releaseTerminalReservations(now) then return false end
            break
        end
    end
    local changedGoals = {}
    for _, alloc in ipairs(allocs) do
        if alloc.sourceMod == "player" and goalMod then
            for _, g in ipairs(goalList) do
                if g.batchCount and goalMod.playerDemandId(g) == alloc.demandId then
                    local completed, qty = g.completed, g.deliveredQty
                    if g.batchId then
                        -- Cumulative quantities make receipt replay idempotent.
                        goalMod.applyDelivery({ g }, alloc)
                    elseif alloc.completed then
                        g.completed = true -- Keep legacy goals in their original format.
                    end
                    if g.completed ~= completed or g.deliveredQty ~= qty then
                        changedGoals[#changedGoals + 1] = { goal = g, completed = completed, deliveredQty = qty }
                    end
                    break
                end
            end
        end
    end
    if #changedGoals > 0 and snapshotProfile then
        local okSave, errSave = pcall(persistGoalList, snapshotProfile)
        if not okSave then
            for _, change in ipairs(changedGoals) do
                change.goal.completed, change.goal.deliveredQty = change.completed, change.deliveredQty
            end
            syncLegacyGoalsFromList()
            log("Failed to persist player delivery progress: " .. tostring(errSave))
            return false
        end
    end
    if replay then return true end
    for i = 1, #allocs do
        local alloc = allocs[i]
        p3Ops.emit(eventsMod and eventsMod.TOPICS.DEMAND_PROGRESS, {
            demandId = alloc.demandId,
            sourceMod = alloc.sourceMod,
            itemId = alloc.itemId,
            campId = alloc.campId,
            granted = alloc.granted,
            completedQty = alloc.completedQty,
            quantity = alloc.quantity,
            completed = alloc.completed,
        }, { now = now, sourceMod = alloc.sourceMod, demandId = alloc.demandId, orderId = record.orderId })
        if alloc.completed then
            p3Ops.emit(eventsMod and eventsMod.TOPICS.DEMAND_COMPLETED, {
                demandId = alloc.demandId,
                sourceMod = alloc.sourceMod,
                itemId = alloc.itemId,
                campId = alloc.campId,
                completedQty = alloc.completedQty,
                quantity = alloc.quantity,
            }, { now = now, sourceMod = alloc.sourceMod, demandId = alloc.demandId, orderId = record.orderId })
        end
    end
    return p3Ops.persistDemandsIfDirty()
end

function p3Ops.productionReceiptId(record)
    return "prod:" .. record.orderId .. ":" .. record.delivered
end

function p3Ops.settleProductionAllocation(record)
    if rt.contextError or rt.journalError or rt.goalError or rt.servicePersistenceError or rt.serviceLedgerError then
        return nil
    end
    local id = p3Ops.productionReceiptId(record)
    if not p3Ops.applyDeliveryAllocations(record, record.pendingAllocation, record.allocationAt, id) then
        automation = false
        blocked = blocked or "生产入库结算未保存 · 补货已暂停"
        return nil
    end
    record.pendingAllocation, record.allocationAt = nil, nil
    return id
end

function p3Ops.settlePlannerTransfer(key, record, now)
    local receiptId = journal.plannerTransferReceiptId(record)
    if not receiptId or rt.contextError or rt.journalError or rt.goalError
        or rt.servicePersistenceError or rt.serviceLedgerError then return false end
    -- Inventory was moved before this point; never issue another RPC here.
    if not p3Ops.applyDeliveryAllocations(record, record.delivered, record.startedAt or now, receiptId) then
        return false
    end
    deliveries[key] = nil
    if not pcall(saveJournal) then
        deliveries[key] = record
        return false
    end
    demandMod.forgetReceipt(p3.demandStore, receiptId)
    p3Ops.persistDemandsIfDirty()
    if record.first ~= record.second then
        p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_COMPLETED, {
            orderId = record.orderId, itemId = record.item, amount = record.delivered,
            sourceCamp = record.first, destCamp = record.second,
        }, { now = now, orderId = record.orderId })
    end
    return true
end

function p3Ops.linkCollectionBatches(intent, now)
    if not demandMod or not demandMod.collectableBatchIds or not p3.demandStore then return end
    local covered = {}
    for _, order in pairs(deliveries) do
        if order.kind == "P" and order.item == intent.item and (order.delivered or 0) < order.count then
            for _, id in ipairs(order.demandIds or {}) do covered[id] = true end
        end
    end
    intent.demandIds = p3Ops.sanitizeJournalDemandIds(demandMod.collectableBatchIds(
        p3.demandStore, intent.item, intent.second, intent.count, now, covered))
    if #intent.demandIds > 0 then intent.txnId = intent.orderId end
end

function p3Ops.retireCollection(intent, quantity, now)
    if intent.txnId then
        intent.delivered = quantity
        local saved, err = pcall(saveJournal)
        if not saved then return false, err end
        if p3Ops.settlePlannerTransfer(false, intent, now) then return true end
        return false, "已确认入箱，需求结算待恢复"
    end
    deliveries[false] = nil
    local cleared, err = pcall(saveJournal)
    if not cleared then deliveries[false] = intent end
    return cleared, err
end

function rtOps.transferReviewBlock(record)
    local rewardTransfer = type(record.orderId) == "string" and record.orderId:match("^T_%d+_expedition_%d+$")
    record.reasonCode = record.reasonCode or (rewardTransfer and "expedition_reward_unconfirmed" or "transfer_unconfirmed")
    if journal.plannerTransferReceiptId(record) then
        return record.first == record.second and "入箱已确认，需求结算待恢复" or "调拨已确认，需求结算待恢复"
    end
    if record.reasonCode == "collect_unconfirmed" then return "设备入箱待核验 · " .. record.item end
    return record.reasonCode == "expedition_reward_unconfirmed"
        and "远征奖励待核验 · 补货已暂停" or "调拨待核验 · 补货已暂停"
end

local function reconcileDeliveries(nextSnapshot)
    blocked = rt.contextError or rt.journalError or rt.goalError or rt.servicePersistenceError or rt.serviceLedgerError
        or buildOps.pendingReason()
    nextSnapshot.manualReview = {}
    nextSnapshot.awaiting = {}
    nextSnapshot.awaitingCampByItem = {}
    nextSnapshot.awaitingByCamp = {}
    nextSnapshot.inTransit = {}
    nextSnapshot.inTransitByCamp = {}
    nextSnapshot.unconfirmedDelivery = {}
    nextSnapshot.unconfirmedDeliveryByCamp = {}
    local changed = false
    local awaitingSubmission = false
    nextSnapshot.submissionHeldCamps = {}
    nextSnapshot.awaitingNativeEnd = false
    nextSnapshot.heldNativeDemandIds = {}
    local now = os.time()
    local keys, settledReceipts, completed = {}, {}, {}
    for key in pairs(deliveries) do
        keys[#keys + 1] = key
    end
    for i = 1, #keys do
        local key = keys[i]
        local record = deliveries[key]
        if type(record) == "table" then
            if record.kind == "T" then
                local req = record.transferRequestId and p3.knownServiceTransfers[record.transferRequestId]
                -- An unrelated manual row may be visited first; it blocks
                -- new work, not replay of a verified planner receipt.
                local recovered = (record.delivered or 0) > 0
                    and ((req and not blocked and p3Ops.settleVerifiedServiceTransfer(req, record, now))
                        or (not record.transferRequestId and p3Ops.settlePlannerTransfer(key, record, now)))
                if not recovered then
                    record.manual = true
                    local transferBlock = rtOps.transferReviewBlock(record)
                    nextSnapshot.manualReview[record.item] = true
                    blocked = blocked or transferBlock
                end
            else
                local receivedDone = false
                local recoveredReceipt
                if record.pendingAllocation then
                    recoveredReceipt = p3Ops.settleProductionAllocation(record)
                    if recoveredReceipt then
                        settledReceipts[#settledReceipts + 1] = recoveredReceipt
                        changed = true
                    end
                end
                local transfer = deliveries[false]
                local sharesUnconfirmedStock = transfer and transfer.item == record.item
                    and (transfer.first == record.second or transfer.second == record.second)
                if record.pendingAllocation or sharesUnconfirmedStock or rt.contextError or rt.journalError or rt.goalError
                    or rt.servicePersistenceError or rt.serviceLedgerError then
                    record.nativeEmptySince = nil
                    if record.second then nextSnapshot.submissionHeldCamps[record.second] = true end
                elseif nextSnapshot.incomplete and not (recoveredReceipt and record.delivered >= record.count) then
                    record.bufferSample, record.nativeEmptySince = nil, nil
                    if not record.manual and record.missingSince ~= nil then
                        record.missingSince = nil
                        changed = true
                    end
                else
                    local since, manual = record.missingSince, record.manual == true
                    local prevDelivered, prevStorageKey = tonumber(record.delivered) or 0, record.storageKey
                    local prevBufferKey, prevBufferedConfirmed = record.bufferKey, record.bufferedConfirmed
                    local state, missing, deltaDelivered
                    if recoveredReceipt and record.delivered >= record.count then
                        state, missing, deltaDelivered = "received", 0, 0
                    else
                        state, missing, deltaDelivered = journal.observe(record, nextSnapshot, nextSnapshot.at or now)
                    end
                    local stationMissing = nextSnapshot.stationIds ~= nil and not nextSnapshot.stationIds[record.first]
                    if state == "topology" then
                        record.reasonCode = "chest_changed"
                    elseif state == "native_ended" then
                        record.reasonCode = "native_order_ended"
                        log(("Native order ended without a confirmed pickup: item=%s order=%s demands=%s"):format(
                            record.item, record.orderId, table.concat(record.demandIds or {}, ",")))
                    elseif state == "uncertain" then
                        record.reasonCode = stationMissing and "station_missing" or "order_timeout"
                    elseif state == "manual" and not record.reasonCode then
                        record.reasonCode = stationMissing and "station_missing" or "prev_session"
                    end
                    -- A later streaming gap must not remove the no-retry protection.
                    if record.manual and state ~= "topology" and stationMissing and record.reasonCode ~= "native_order_ended" then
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
                    if since ~= record.missingSince or manual ~= (record.manual == true)
                        or prevStorageKey ~= record.storageKey
                        or prevBufferKey ~= record.bufferKey or prevBufferedConfirmed ~= record.bufferedConfirmed
                        or prevDelivered ~= (tonumber(record.delivered) or 0) then
                        changed = true
                    end
                    if deltaDelivered and deltaDelivered > 0 then
                        record.pendingAllocation, record.allocationAt = deltaDelivered, now
                        saveJournal()
                        local receipt = p3Ops.settleProductionAllocation(record)
                        if receipt then
                            settledReceipts[#settledReceipts + 1] = receipt
                        else
                            state = "settlement_pending"
                        end
                    end
                    if state == "received" then
                        receivedDone = true
                        local stId = record.station or record.first
                        local dur = (type(record.startedAt) == "number" and record.startedAt > 0 and now >= record.startedAt)
                            and (now - record.startedAt) or nil
                        pcall(dashboard.recordOrderComplete, p2.telemetry, stId, record.recipe, record.item, record.count, dur, now)
                        p2.etaCache = {}
                        if stId then
                            p2.stallLogged[tostring(stId) .. "|" .. tostring(record.recipe)] = nil
                        end
                        completed[#completed + 1] = record
                        deliveries[key] = nil
                        changed = true
                        local proof = record.managedPickup and "Verified station pickup" or "Legacy station delivery reconciled"
                        log(("%s: item=%s qty=%d order=%s demands=%s"):format(
                            proof, record.item, record.delivered or record.count, record.orderId,
                            table.concat(record.demandIds or {}, ",")))
                    else
                        if state == "checking_native_end" then nextSnapshot.awaitingNativeEnd = true end
                        if state == "unobservable" and record.seen and record.managedPickup then
                            for _, id in ipairs(record.demandIds or {}) do nextSnapshot.heldNativeDemandIds[id] = true end
                        end
                        if state == "topology" or state == "uncertain" or state == "native_ended" then
                            p3Ops.emit(eventsMod and eventsMod.TOPICS.ORDER_MANUAL_REVIEW, {
                                orderId = record.orderId,
                                itemId = record.item,
                                campId = record.second,
                                stationId = record.first,
                                reasonCode = record.reasonCode,
                            }, { now = now, orderId = record.orderId })
                        end
                        if missing and missing > 0 then
                            nextSnapshot.inTransit[record.item] = (nextSnapshot.inTransit[record.item] or 0) + missing
                            if record.second then
                                nextSnapshot.inTransitByCamp[record.second] = nextSnapshot.inTransitByCamp[record.second] or {}
                                nextSnapshot.inTransitByCamp[record.second][record.item] =
                                    (nextSnapshot.inTransitByCamp[record.second][record.item] or 0) + missing
                            end
                        end
                        if state == "seen" then
                            record.seen, changed = true, true
                        end
                    end
                end
                if not receivedDone and deliveries[key] then
                    if record.second and not record.managedPickup then
                        local camp = nextSnapshot.campById and nextSnapshot.campById[record.second]
                        local rawDelta = camp and camp.stock
                            and math.max(0, (camp.stock[record.item] or 0) - (record.baseline or 0)) or 0
                        local unconf = record.manual and rawDelta
                            or math.max(0, rawDelta - (tonumber(record.delivered) or 0))
                        if unconf > 0 then
                            nextSnapshot.unconfirmedDelivery[record.item] =
                                (nextSnapshot.unconfirmedDelivery[record.item] or 0) + unconf
                            nextSnapshot.unconfirmedDeliveryByCamp[record.second] =
                                nextSnapshot.unconfirmedDeliveryByCamp[record.second] or {}
                            nextSnapshot.unconfirmedDeliveryByCamp[record.second][record.item] =
                                (nextSnapshot.unconfirmedDeliveryByCamp[record.second][record.item] or 0) + unconf
                        end
                    end
                    if record.manual then
                        record.reasonCode = record.reasonCode or "prev_session"
                        nextSnapshot.manualReview[record.item] = true
                        blocked = blocked or ("订单待核验 · " .. record.item)
                    elseif not record.seen then
                        awaitingSubmission = true
                        if record.second then nextSnapshot.submissionHeldCamps[record.second] = true end
                    end
                end
            end
        end
    end
    if blocked then
        automation = false
    end
    if changed then saveJournal() end
    -- A receipt is only disposable after the journal no longer points to it.
    for _, id in ipairs(settledReceipts) do demandMod.forgetReceipt(p3.demandStore, id) end
    if #settledReceipts > 0 then p3Ops.persistDemandsIfDirty() end
    for _, record in ipairs(completed) do
        p3Ops.emit(eventsMod and eventsMod.TOPICS.ORDER_DELIVERED, {
            orderId = record.orderId, itemId = record.item, campId = record.second,
            stationId = record.station or record.first, count = record.count,
            delivered = record.delivered or record.count, demandIds = record.demandIds,
        }, { now = now, orderId = record.orderId })
    end
    rtOps.rebuildAwaitingIndexes(nextSnapshot)
    countPending(nextSnapshot)
    return awaitingSubmission
end

local function execute(context, nextSnapshot, action)
    local ok, result, reason, code, detail, key, intent
    local remoteEnabled = isRemoteDispatchEnabled()
    local execOpts = { remoteDispatch = remoteEnabled, experimentalRemoteDispatch = remoteEnabled }
    local requestCamp = action.destination or action.station.camp
    execOpts.managedPickup = action.kind == "produce"
    local held = nextSnapshot.submissionHeldCamps
    if held and (held[requestCamp] or (action.source and held[action.source])) then
        return "据点原版订单待确认 · 暂缓新请求", "stopped"
    end
    local remote = requestCamp ~= context.currentCamp
    local function handleRequestError()
        if not intent then error(result) end
        intent.manual = true
        intent.reasonCode = action.kind == "transfer" and "transfer_unconfirmed" or "request_unconfirmed"
        nextSnapshot.manualReview[action.item] = true
        blocked = action.kind == "transfer" and "调拨待核验 · 补货已暂停" or ("订单待核验 · " .. action.item)
        saveJournal()
        rtOps.rebuildAwaitingIndexes(nextSnapshot)
        automation = false
        p3Ops.emit(eventsMod and eventsMod.TOPICS.ORDER_MANUAL_REVIEW, {
            orderId = intent.orderId,
            itemId = action.item,
            campId = requestCamp,
            reasonCode = intent.reasonCode,
        }, { orderId = intent.orderId })
        log(("Native %s outcome unknown camp=%s item=%s: %s"):format(action.kind, requestCamp, action.item, tostring(result)))
        return blocked, "stopped"
    end
    if action.kind == "produce" then
        local orderedBatches = action.batches
        local count = orderedBatches * action.recipe.count
        local camp = nextSnapshot.campById[action.station.camp]
        local canStart, denyReason = journal.canStartOrder(deliveries, nextSnapshot, camp and camp.id, action.item, action.station.id)
        if not canStart then
            log(("Skipped duplicate/serialized production start camp=%s station=%s item=%s reason=%s"):format(
                tostring(camp and camp.id), tostring(action.station.id), tostring(action.item), tostring(denyReason)))
            return "该据点或设备已有同物品在产订单", "stopped"
        end
        key = action.station.id .. "/" .. action.recipe.id
        local now = os.time()
        ok, result, reason, code, detail = pcall(game.startOrder, context, action.station, action.recipe, action.batches, function(actualBatches)
            if type(actualBatches) == "number" and actualBatches >= 1 then
                orderedBatches = actualBatches
                count = actualBatches * action.recipe.count
            end
            p3.nextOrderSeq = p3.nextOrderSeq + 1
            local orderId
            if rawget(deliveries, action.item) == nil and deliveries[action.item] == nil then
                orderId = action.item
            else
                orderId = journal.makeOrderId("P", p3.nextOrderSeq, now)
            end
            local rec = {
                orderId = orderId,
                kind = "P",
                item = action.item,
                first = action.station.id,
                second = camp.id,
                count = count,
                delivered = 0,
                baseline = camp.stock[action.item] or 0,
                recipe = action.recipe.id,
                missingSince = now,
                startedAt = now,
                storageKey = camp.storageKey,
                managedPickup = true,
                demandIds = p3Ops.sanitizeJournalDemandIds(action.demandIds),
            }
            deliveries[orderId] = rec
            saveJournal()
            intent = rec
        end, execOpts)
        if not ok then return handleRequestError() end
        if code == "context_restore" then
            rt.contextError, blocked, automation = reason, reason, false
            log(("Remote context restore failed at %s: %s"):format(action.station.id, tostring(detail or reason)))
            if intent then
                intent.manual, intent.reasonCode = true, code
                nextSnapshot.manualReview[action.item] = true
                saveJournal()
                rtOps.rebuildAwaitingIndexes(nextSnapshot)
            end
            return reason, "stopped"
        end
        if result ~= nil then
            rt.justSubmittedOrder = true
            rejected[key] = nil
            if goalMod then goalMod.clearFailure(goalRuntime, key) end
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
            p3Ops.emit(eventsMod and eventsMod.TOPICS.ORDER_STARTED, {
                orderId = intent and intent.orderId,
                itemId = action.item,
                campId = camp.id,
                stationId = action.station.id,
                recipeId = action.recipe.id,
                count = count,
                demandIds = intent and intent.demandIds or {},
            }, { now = now, orderId = intent and intent.orderId })
            if result then
                if intent then intent.seen = true end
                saveJournal()
                rtOps.rebuildAwaitingIndexes(nextSnapshot)
                nextSnapshot.queued[action.item] = (nextSnapshot.queued[action.item] or 0) + count
                action.station.activeRecipe = action.recipe.id
                action.station.queueItem, action.station.queueCount = action.item, count
                log(("Automatic order accepted: %s ×%d order=%s demands=%s"):format(
                    action.recipe.id, orderedBatches, intent and intent.orderId or "-",
                    table.concat(intent and intent.demandIds or {}, ",")))
                return ("已下单 %s ×%d"):format(itemLabel(context, action.item), count), "executed"
            end
            rtOps.rebuildAwaitingIndexes(nextSnapshot)
            nextSnapshot.submissionHeldCamps = nextSnapshot.submissionHeldCamps or {}
            nextSnapshot.submissionHeldCamps[camp.id] = true
            nextSnapshot.inTransit[action.item] = (nextSnapshot.inTransit[action.item] or 0) + count
            nextSnapshot.inTransitByCamp = nextSnapshot.inTransitByCamp or {}
            nextSnapshot.inTransitByCamp[camp.id] = nextSnapshot.inTransitByCamp[camp.id] or {}
            nextSnapshot.inTransitByCamp[camp.id][action.item] = (nextSnapshot.inTransitByCamp[camp.id][action.item] or 0) + count
            return "已提交订单，等待设备确认", "executed"
        end
    else
        key = planner.routeKey(action.source, action.destination, action.item)
        local now = os.time()
        ok, result, reason, code = pcall(game.move, context, nextSnapshot, action, function(amount, evidence)
            if deliveries[false] or not journal.validMoveEvidence(evidence) then error("自动调拨没有可保存的搬运票据") end
            p3.nextOrderSeq = p3.nextOrderSeq + 1
            local orderId = journal.makeOrderId("T", p3.nextOrderSeq, now)
            local linked = p3Ops.sanitizeJournalDemandIds(action.demandIds)
            local rec = {
                orderId = orderId,
                txnId = #linked > 0 and orderId or nil,
                kind = "T",
                item = action.item,
                first = action.source,
                second = action.destination,
                count = amount,
                delivered = 0,
                baseline = 0,
                startedAt = now,
                demandIds = linked,
                move = evidence,
            }
            deliveries[false] = rec
            saveJournal()
            intent = rec
        end, execOpts)
        if not ok then return handleRequestError() end
        if math.type(result) == "integer" and result > 0 and intent and result <= intent.count then
            rejected[key] = nil
            if goalMod then goalMod.clearFailure(goalRuntime, key) end
            if intent.txnId then
                intent.delivered = result
                if not pcall(saveJournal) then return rt.journalError, "stopped" end
                if not p3Ops.settlePlannerTransfer(false, intent, now) then
                    automation, intent.manual = false, true
                    nextSnapshot.manualReview[intent.item] = true
                    rtOps.rebuildAwaitingIndexes(nextSnapshot)
                    blocked = rt.journalError or "调拨已确认，需求结算待恢复"
                    log(blocked)
                    return blocked, "stopped"
                end
            else
                deliveries[false] = nil
                if not pcall(saveJournal) then
                    deliveries[false] = intent
                    rtOps.rebuildAwaitingIndexes(nextSnapshot)
                    return rt.journalError, "stopped"
                end
            end
            rtOps.rebuildAwaitingIndexes(nextSnapshot)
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
            if not intent.txnId then
                p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_COMPLETED, {
                    orderId = intent.orderId, itemId = action.item, amount = result,
                    sourceCamp = action.source, destCamp = action.destination,
                }, { now = now, orderId = intent.orderId })
            end
            log(("Automatic transfer confirmed: %s ×%d"):format(action.item, result))
            if remote then
                log(("Remote transfer confirmed: playerCamp=%s source=%s destination=%s item=%s count=%d")
                    :format(tostring(context.currentCamp), action.source, action.destination, action.item, result))
            end
            local status = (result < intent.count) and "executed_partial" or "executed"
            return ("已调拨 %s ×%d"):format(itemLabel(context, action.item), result), status
        end
        if intent then
            automation = false
            intent.manual = true
            intent.reasonCode = "transfer_unconfirmed"
            nextSnapshot.manualReview[action.item] = true
            blocked = "调拨待核验 · 补货已暂停"
            saveJournal()
            rtOps.rebuildAwaitingIndexes(nextSnapshot)
            p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                orderId = intent and intent.orderId,
                itemId = action.item,
                sourceCamp = action.source,
                destCamp = action.destination,
                reason = "transfer_unconfirmed",
            }, { now = now, orderId = intent and intent.orderId })
            p3Ops.emit(eventsMod and eventsMod.TOPICS.ORDER_MANUAL_REVIEW, {
                orderId = intent and intent.orderId,
                itemId = action.item,
                campId = action.destination,
                reasonCode = "transfer_unconfirmed",
            }, { now = now, orderId = intent and intent.orderId })
            log(blocked)
            return blocked, "stopped"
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
        if goalMod then goalMod.clearFailure(goalRuntime, key) end
    end
    local backoff = goalMod and goalMod.recordFailure(goalRuntime, key, diag, now, previous and previous.attempts) or nil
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
    return reason, "rejected"
end

function p3Ops.finishTransferRequest(req, status, moved, retired)
    req.status, req.moved = status, moved or req.moved or 0
    if retired then deliveries[false] = nil end
    if pcall(saveJournal) then return true end
    if retired then deliveries[false] = retired; retired.manual = true end
    req.status = "unconfirmed"
    automation = false
    blocked = rt.journalError or "调拨待核验 · 补货已暂停"
    return false
end

function p3Ops.transferReservation(req)
    local store = p3.reservationStore
    local row = store and store.byId[req.reservationId]
    if row and row.sourceMod == req.sourceMod and row.itemId == req.itemId and row.demandId == req.demandId
        and (row.campId == req.sourceCamp or row.campId == "*") then return row end
end

function p3Ops.settleVerifiedServiceTransfer(req, intent, now)
    local moved = intent.delivered
    if math.type(moved) ~= "integer" or moved < 1 or moved > intent.count then return false end
    local previouslyMoved = req.moved or 0
    local total = previouslyMoved + moved
    if not journal.validMoveEvidence(intent.move) or intent.transferRequestId ~= req.transferRequestId
        or intent.first ~= req.sourceCamp or intent.second ~= req.destCamp or intent.item ~= req.itemId
        or total > req.amount or (req.status ~= "moving" and req.status ~= "unconfirmed") then return false end
    local receiptId = intent.txnId or intent.orderId
    local function hold()
        intent.manual, intent.reasonCode = true, "transfer_unconfirmed"
        automation = false
        blocked = "调拨待核验 · 结算未确认"
        p3Ops.finishTransferRequest(req, "unconfirmed")
        return false
    end
    local receipt, reservations = nil, p3.reservationStore
    if req.reservationId then
        if not reservationMod or not reservations or not p3Ops.transferReservation(req) then return hold() end
        local ok, rec = pcall(reservationMod.commit, reservations, req.reservationId, moved, now, receiptId)
        if not ok or not rec or not p3Ops.persistReservationsIfDirty() then return hold() end
        receipt = rec
    end
    local movedAt = (intent.startedAt or 0) > 0 and intent.startedAt or now
    if req.demandId and not p3Ops.applyDeliveryAllocations(intent, moved, movedAt, "move:" .. receiptId) then
        return hold()
    end
    if not p3Ops.finishTransferRequest(req, total == req.amount and "completed" or "partial", total, intent) then
        req.moved = previouslyMoved
        return false
    end
    if req.reservationId and reservations then reservations.inFlight[req.reservationId] = nil end
    if total < req.amount then p3.pendingServiceTransfers[#p3.pendingServiceTransfers + 1] = req end
    return true, receipt
end

function p3Ops.drainPendingServiceTransfers(context, nextSnapshot)
    if blocked or deliveries[false] or not nextSnapshot or nextSnapshot.incomplete or nextSnapshot.awaitingNativeEnd
        or #p3.pendingServiceTransfers == 0 then
        return
    end
    local remoteEnabled = isRemoteDispatchEnabled()
    local execOpts = { remoteDispatch = remoteEnabled, experimentalRemoteDispatch = remoteEnabled }
    local now = nextSnapshot.at or os.time()
    local processed, limit = 0, math.min(4, #p3.pendingServiceTransfers)
    while processed < limit and #p3.pendingServiceTransfers > 0 and not blocked and not deliveries[false] do
        local req = table.remove(p3.pendingServiceTransfers, 1)
        processed = processed + 1
        local remaining = req.amount - (req.moved or 0)
        local srcAvail = nextSnapshot.baseAvailability and nextSnapshot.baseAvailability[req.sourceCamp]
        local dstAvail = nextSnapshot.baseAvailability and nextSnapshot.baseAvailability[req.destCamp]
        local srcCamp = nextSnapshot.campById and nextSnapshot.campById[req.sourceCamp]
        local dstCamp = nextSnapshot.campById and nextSnapshot.campById[req.destCamp]
        local held, linkedHold = nextSnapshot.submissionHeldCamps, nextSnapshot.heldNativeDemandIds
        if (held and (held[req.sourceCamp] or held[req.destCamp])) or (linkedHold and linkedHold[req.demandId]) then
            p3.pendingServiceTransfers[#p3.pendingServiceTransfers + 1] = req
        elseif not srcCamp or not dstCamp or srcAvail == "unloaded_or_inaccessible" or dstAvail == "unloaded_or_inaccessible" then
            p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                transferRequestId = req.transferRequestId,
                itemId = req.itemId,
                sourceCamp = req.sourceCamp,
                destCamp = req.destCamp,
                reason = "unloaded_base",
            }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
        elseif journal.holdsStock(nextSnapshot, req.itemId, req.sourceCamp)
            or journal.holdsStock(nextSnapshot, req.itemId, req.destCamp) then
            p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                transferRequestId = req.transferRequestId,
                itemId = req.itemId,
                sourceCamp = req.sourceCamp,
                destCamp = req.destCamp,
                reason = "stock_held_by_order",
            }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
        else
            local transferAllowed = true
            if reservationMod and p3.reservationStore then
                local safetyFloors = reservationMod.playerSafetyFloors(goalList)
                local usable, reason = reservationMod.getTransferableWithReservation(
                    p3.reservationStore, nextSnapshot, req.sourceCamp, req.itemId, req.sourceMod,
                    req.reservationId, safetyFloors, nil, req.demandId, now)
                if usable and usable < remaining then
                    reason = req.reservationId and "insufficient_reserved_stock" or "insufficient_stock"
                end
                if not usable or reason then
                    transferAllowed = false
                    p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                        transferRequestId = req.transferRequestId, itemId = req.itemId,
                        sourceCamp = req.sourceCamp, destCamp = req.destCamp,
                        reason = reason or "reservation_unavailable",
                    }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
                end
            elseif req.reservationId then
                transferAllowed = false
                p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                    transferRequestId = req.transferRequestId, itemId = req.itemId,
                    sourceCamp = req.sourceCamp, destCamp = req.destCamp, reason = "reservation_unavailable",
                }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
            end
            if transferAllowed and req.demandId
                and not serviceMod.verifyTransferDemand(p3.demandStore, req.demandId, req.sourceMod, req.itemId, req.destCamp) then
                transferAllowed = false
                p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                    transferRequestId = req.transferRequestId, itemId = req.itemId,
                    sourceCamp = req.sourceCamp, destCamp = req.destCamp, reason = "demand_mismatch",
                }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
            end
            if transferAllowed then
            local action = {
                kind = "transfer",
                source = req.sourceCamp,
                destination = req.destCamp,
                item = req.itemId,
                amount = remaining,
                demandIds = p3Ops.sanitizeJournalDemandIds(req.demandId and { req.demandId } or {}),
            }
            local intent = nil
            local ok, result, reason, code = pcall(game.move, context, nextSnapshot, action, function(amount, evidence)
                if deliveries[false] or not journal.validMoveEvidence(evidence) then
                    error("调拨容器或票据不可核验")
                end
                p3.nextOrderSeq = p3.nextOrderSeq + 1
                local orderId = journal.makeOrderId("T", p3.nextOrderSeq, now)
                local rec = {
                    orderId = orderId,
                    kind = "T",
                    item = req.itemId,
                    first = req.sourceCamp,
                    second = req.destCamp,
                    count = amount,
                    delivered = 0,
                    baseline = 0,
                    startedAt = now,
                    demandIds = action.demandIds, move = evidence,
                    txnId = req.transferRequestId .. "_at_" .. tostring(req.moved or 0),
                    transferRequestId = req.transferRequestId,
                }
                deliveries[false], intent, req.status = rec, rec, "moving"
                saveJournal()
                if req.reservationId then p3.reservationStore.inFlight[req.reservationId] = true end
            end, execOpts)
            if ok and intent and math.type(result) == "integer" and result > 0 and result <= intent.count then
                intent.delivered = result
                if not pcall(saveJournal) then return end
                local settled, commitRecord = p3Ops.settleVerifiedServiceTransfer(req, intent, now)
                if not settled then nextSnapshot.manualReview[req.itemId] = true; return end
                if result > 0 then
                    if srcCamp.stock then
                        srcCamp.stock[req.itemId] = math.max(0, (srcCamp.stock[req.itemId] or 0) - result)
                    end
                    if dstCamp.stock then
                        dstCamp.stock[req.itemId] = (dstCamp.stock[req.itemId] or 0) + result
                    end
                    if commitRecord then
                        p3Ops.emit(eventsMod and eventsMod.TOPICS.RESERVATION_COMMITTED, {
                            reservationId = commitRecord.reservationId,
                            demandId = commitRecord.demandId,
                            sourceMod = commitRecord.sourceMod,
                            itemId = commitRecord.itemId,
                            campId = commitRecord.campId,
                            committedQty = commitRecord.committedQty,
                            remainingQty = commitRecord.reservedQty,
                            status = commitRecord.status,
                        }, { now = now, sourceMod = commitRecord.sourceMod, demandId = commitRecord.demandId })
                    end
                end
                if req.status == "completed" then
                    p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_COMPLETED, {
                        transferRequestId = req.transferRequestId,
                        itemId = req.itemId, sourceCamp = req.sourceCamp, destCamp = req.destCamp,
                        amount = req.moved, reservationId = req.reservationId,
                    }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
                end
            elseif intent then
                automation = false
                intent.manual = true
                intent.reasonCode = "transfer_unconfirmed"
                nextSnapshot.manualReview[req.itemId] = true
                blocked = rt.journalError or "调拨待核验 · 补货已暂停"
                p3Ops.finishTransferRequest(req, "unconfirmed")
                p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                    transferRequestId = req.transferRequestId,
                    itemId = req.itemId,
                    sourceCamp = req.sourceCamp,
                    destCamp = req.destCamp,
                    reason = "transfer_unconfirmed",
                }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
                p3Ops.emit(eventsMod and eventsMod.TOPICS.ORDER_MANUAL_REVIEW, {
                    orderId = intent.orderId,
                    itemId = req.itemId,
                    campId = req.destCamp,
                    reasonCode = "transfer_unconfirmed",
                }, { now = now, sourceMod = req.sourceMod, orderId = intent.orderId })
            else
                p3Ops.emit(eventsMod and eventsMod.TOPICS.TRANSFER_FAILED, {
                    transferRequestId = req.transferRequestId,
                    itemId = req.itemId,
                    sourceCamp = req.sourceCamp,
                    destCamp = req.destCamp,
                    reason = tostring((not ok and result) or reason or code or "declined"),
                    code = code,
                }, { now = now, sourceMod = req.sourceMod, demandId = req.demandId })
            end
            end
        end
        if (req.status == "queued" or req.status == "partial")
            and not (deliveries[false] and deliveries[false].transferRequestId == req.transferRequestId)
            and p3.pendingServiceTransfers[#p3.pendingServiceTransfers] ~= req
            and not p3Ops.finishTransferRequest(req, "failed") then return end
    end
end

local function releaseAllModManagedPals(context, reasonTag)
    if rt.contextError or not context or not game.unassignWorker then return end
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
    if rt.contextError then return end
    if not context or not removedGoal or not removedGoal.itemId or removedGoal.completed == true then return 0 end
    local removedNeeds = {}
    collectGoalItemDependencies(snapshot, removedGoal.itemId, removedNeeds)
    local remainingNeeds = {}
    local activeGoalsList = p3Ops.compileEffectiveGoals(snapshot)
    for _, g in ipairs(activeGoalsList or {}) do
        if g.enabled ~= false and g.itemId and (g.hasExternal == true or not (g.batchCount ~= nil and g.completed == true)) then
            local gid = g.id or (goalMod and goalMod.makeId(g.campId, g.itemId))
            if g.hasExternal == true or not (goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true) then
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
                orderProgressTrack[rec.orderId or (tostring(rec.first) .. "|" .. rec.item)] = nil
                if snapshot then rtOps.updateOrderStalls(snapshot) end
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
                    rtOps.rebuildAwaitingIndexes(snapshot)
                    local remainingItemQty, remainingCampItemQty = 0, 0
                    for dKey, dRec in pairs(deliveries) do
                        if dKey ~= false and type(dRec) == "table" and dRec.kind == "P" and dRec.item == rec.item then
                            local otherSt = dRec.first and snapshot.stationIds and snapshot.stationIds[dRec.first]
                            local outstanding = ((otherSt and otherSt.queueItem == dRec.item) and (otherSt.queueCount or 0) or 0)
                                + ((otherSt and otherSt.outputItem == dRec.item) and (otherSt.outputCount or 0) or 0)
                            local rem = math.max(0, (dRec.count or 0) - (dRec.delivered or 0) - outstanding)
                            remainingItemQty = remainingItemQty + rem
                            if dRec.second == rec.second then
                                remainingCampItemQty = remainingCampItemQty + rem
                            end
                        end
                    end
                    if snapshot.inTransit then
                        snapshot.inTransit[rec.item] = remainingItemQty > 0 and remainingItemQty or nil
                    end
                    if snapshot.inTransitByCamp and rec.second and snapshot.inTransitByCamp[rec.second] then
                        snapshot.inTransitByCamp[rec.second][rec.item] = remainingCampItemQty > 0 and remainingCampItemQty or nil
                    end
                    local st = rec.first and snapshot.stationIds and snapshot.stationIds[rec.first]
                    if st then
                        st.collectBlockedReason = nil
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

local function hasActiveUnmetGoal()
    if p3Ops.hasActiveExternalDemands() then return true end
    if not goalList or #goalList == 0 then return false end
    local metMap = goalRuntime and goalRuntime.met
    for _, g in ipairs(goalList) do
        if g.enabled ~= false and not (g.batchCount ~= nil and g.completed == true) then
            local gid = g.id or (goalMod and goalMod.makeId(g.campId, g.itemId))
            if not (metMap and gid and metMap[gid] == true) then
                return true
            end
        end
    end
    return false
end

local function hasInFlightDelivery()
    for _, rec in pairs(deliveries) do
        if type(rec) == "table" then
            if rec.kind ~= "T" and not rec.manual then return true end
            if rec.kind == "T" and (rec.transferRequestId or journal.plannerTransferReceiptId(rec))
                and (rec.delivered or 0) > 0 and not rt.journalError and not rt.serviceLedgerError
                and not rt.servicePersistenceError then return true end
        end
    end
    return false
end

local BLOCKED_IDLE_CODES = {
    material = true, recipe = true, technology = true, access = true,
    station = true, delivery_stall = true, energy = true, path = true,
    workforce = true, suitability = true, pal = true, transport = true,
    fail = true, blocked = true,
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
    if hasInFlightDelivery() or next(modManagedPals) ~= nil or #p3.pendingServiceTransfers > 0 then
        return 8
    end
    if automation and not blocked and cfg.experimentalAutoExpedition == true then
        for _, expedition in ipairs(snapshot and snapshot.expeditions or {}) do
            if expedition.state == 2 or expedition.state == 3 then return 8 end
        end
    end
    if automation and not blocked and snapshot and type(snapshot.buildSites) == "table" and #snapshot.buildSites > 0 then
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
    local effectiveGoals = p3Ops.compileEffectiveGoals(nextSnapshot)
    if goalMod and type(effectiveGoals) == "table" and #effectiveGoals > 0 then
        for _, g in ipairs(effectiveGoals) do
            if g.enabled ~= false and g.itemId and (g.hasExternal == true or not (g.batchCount ~= nil and g.completed == true)) then
                local gid = g.id or goalMod.makeId(g.campId, g.itemId)
                local isMet = (g.hasExternal ~= true) and goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true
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

    local stationsByOutput = rtOps.ensureSnapshotOutputIndex(nextSnapshot)
    local availMat = nil
    if planner and planner.materialStock then
        local okMat, matFn = pcall(planner.materialStock, nextSnapshot, effectiveGoals, { runtime = goalRuntime })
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

local function isStationTrackedForOutput(snap, st)
    if not snap or not st or not st.outputItem then return false end
    if type(snap.awaitingStations) == "table" and st.id then
        local entry = snap.awaitingStations[st.id]
        if type(entry) == "table" and entry.item == st.outputItem
            and (entry.camp == nil or entry.camp == st.camp) then
            return true
        end
    end
    if type(snap.awaitingByCamp) == "table" and st.camp
        and type(snap.awaitingByCamp[st.camp]) == "table"
        and snap.awaitingByCamp[st.camp][st.outputItem] == st.id then
        return true
    end
    return snap.awaiting ~= nil and snap.awaiting[st.outputItem] == st.id
end

local function collectReadyOutputs(context, nextSnapshot)
    syncStationCollectBlocked(nextSnapshot)
    if not automation or blocked or not nextSnapshot or nextSnapshot.incomplete then return false, false end
    if type(game.collectStationOutput) ~= "function" then return false, false end
    local now = nextSnapshot.at or os.time()
    local neededStations = nil
    local trackedTargets, stationTargets, gathererTargets = {}, {}, {}
    for _, st in ipairs(nextSnapshot.stations or {}) do
        local isTracked = isStationTrackedForOutput(nextSnapshot, st)
        local stationEnabled = (isTracked or not (cfg.disabledStations and cfg.disabledStations[st.id]))
            and not p2.externalOccupied[st.id]
        -- In 1.1 a pending reservation can coexist with a full output slot.
        -- The collection path rechecks the active batch and the live slot.
        if st.model ~= nil and ((st.queueCount or 0) == 0 or (isTracked and st.waitingOutput))
            and not st.queueUnknown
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
                if isTracked then
                    trackedTargets[#trackedTargets + 1] = st
                else
                    stationTargets[#stationTargets + 1] = st
                end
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
            local _, planOpts, effectiveGoals = planningInputs(nextSnapshot)
            if goalMod and type(effectiveGoals) == "table" and #effectiveGoals > 0 then
                for _, gl in ipairs(effectiveGoals) do
                    if gl.enabled ~= false and gl.itemId and (gl.hasExternal == true or not (gl.batchCount ~= nil and gl.completed == true)) then
                        local gid = gl.id or goalMod.makeId(gl.campId, gl.itemId)
                        if gl.hasExternal == true or not (goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true) then
                            local cur = goalMod.campStock(nextSnapshot, gl.campId, gl.itemId)
                            if cur < (gl.target or 0) then
                                neededGathererItems[gl.itemId] = true
                            end
                        end
                    end
                end
                if planner.collectMissingMaterials then
                    if not isRemoteDispatchEnabled() then planOpts.onlyCamp = context.currentCamp end
                    planOpts.rejected = activeRejections(now, context.currentCamp)
                    local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, effectiveGoals, planOpts)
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
    local preferredItems = {}
    for _, g in ipairs(nextSnapshot.gatherers or {}) do
        if g.model ~= nil and (g.kind == "gatherer" or g.kind == "multi_product")
            and g.outputKnown ~= false and (g.outputCount or 0) > 0 and g.outputItem ~= nil
            and not (cfg.disabledStations and cfg.disabledStations[g.id]) then
            local lastCollect = selfHealState.gathererCollectAt[g.id] or 0
            for item, count in pairs(g.outputStock or {}) do
                if count > 0 and isGathererItemNeeded(item) and not journal.holdsStock(nextSnapshot, item, g.camp)
                    and (not preferredItems[g.id] or item < preferredItems[g.id]) then
                    preferredItems[g.id] = item
                end
            end
            if (g.outputCount or 0) >= 100
                or (now - lastCollect) >= 32
                or preferredItems[g.id] or isGathererItemNeeded(g.outputItem) then
                gathererTargets[#gathererTargets + 1] = g
            end
        end
    end
    local targets = {}
    for i = 1, #trackedTargets do targets[#targets + 1] = trackedTargets[i] end
    for i = 1, #stationTargets do targets[#targets + 1] = stationTargets[i] end
    for i = 1, #gathererTargets do targets[#targets + 1] = gathererTargets[i] end
    if #targets == 0 then return false, false end

    local collectedAny = false
    local attempts = 0
    for _, st in ipairs(targets) do
        if attempts >= 8 then break end
        local cooldownUntil = stationCollectCooldown[st.id]
        local remoteEnabled = isRemoteDispatchEnabled()
        local allowedCamp = (st.camp == context.currentCamp) or remoteEnabled
        local pickupItem = preferredItems[st.id] or st.outputItem
        local heldByOtherOrder = pickupItem ~= nil
            and journal.holdsStock(nextSnapshot, pickupItem, st.camp)
            and not isStationTrackedForOutput(nextSnapshot, st)
        if allowedCamp and not heldByOtherOrder and (not cooldownUntil or now >= cooldownUntil) then
            attempts = attempts + 1
            local intent
            local execOpts = {
                remoteDispatch = remoteEnabled,
                experimentalRemoteDispatch = remoteEnabled,
                preferredItem = preferredItems[st.id],
                onBeforeRpc = function(item, count, evidence)
                    if deliveries[false] or not journal.validMoveEvidence(evidence) then
                        error("设备成品搬运票据无法保存")
                    end
                    local tracked = journal.findByStation(deliveries, st.id)
                    if tracked and tracked.managedPickup and tracked.item == item and tracked.second == st.camp then
                        local outputKey = evidence.source .. ":" .. math.floor(evidence.slot)
                        if tracked.bufferKey and tracked.bufferKey ~= outputKey then
                            error("原版出料槽已变更，未发出搬运请求")
                        end
                        tracked.bufferKey = outputKey
                    end
                    p3.nextOrderSeq = p3.nextOrderSeq + 1
                    intent = {
                        orderId = journal.makeOrderId("T", "collect_" .. p3.nextOrderSeq, now),
                        kind = "T", item = item, first = st.camp, second = st.camp,
                        count = count, delivered = 0, baseline = evidence.beforeDestination, startedAt = now,
                        storageKey = table.concat({ evidence.source, evidence.destination }, ","),
                        manual = true, reasonCode = "collect_unconfirmed", demandIds = {}, move = evidence,
                    }
                    if st.kind == "gatherer" or st.kind == "multi_product" then
                        p3Ops.linkCollectionBatches(intent, now)
                    end
                    deliveries[false] = intent
                    saveJournal()
                end,
            }
            local ok, received, movedItemOrReason, failCode = pcall(game.collectStationOutput, context, nextSnapshot, st, execOpts)
            local verified = ok and intent and type(received) == "number" and received > 0
                and math.type(received) == "integer" and received <= intent.count and movedItemOrReason == intent.item
            if intent and not verified then
                automation = false
                nextSnapshot.manualReview[intent.item] = true
                blocked = rt.journalError or rtOps.transferReviewBlock(intent)
                log(("Station output collect unconfirmed station=%s camp=%s item=%s: %s"):format(
                    tostring(st.id), tostring(st.camp), intent.item, tostring(ok and movedItemOrReason or received)))
                return collectedAny, true
            elseif not ok then
                stationCollectCooldown[st.id] = now + 60
                log(("Station output collect deferred before RPC station=%s camp=%s item=%s: %s"):format(
                    tostring(st.id), tostring(st.camp), tostring(st.outputItem), tostring(received)))
            elseif verified then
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
                    local rec = journal.findByStation(deliveries, st.id)
                    if rec and rec.kind == "P" and rec.item == item and rec.second == st.camp then
                        journal.recordCollection(rec, received)
                    end
                    local settled = p3Ops.retireCollection(intent, received, now)
                    if not settled then
                        automation = false
                        nextSnapshot.manualReview[intent.item] = true
                        blocked = rt.journalError or rtOps.transferReviewBlock(intent)
                        return collectedAny, true
                    end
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
    local stalledStations = {}
    for _, diag in pairs(goalRuntime.stallDiagnosticsByOrder or goalRuntime.stallDiagnostics or {}) do
        if diag.station then stalledStations[diag.station] = true end
    end
    local effectiveGoals = p3Ops.compileEffectiveGoals(nextSnapshot)
    for _, g in ipairs(effectiveGoals or {}) do
        if g.enabled ~= false and g.itemId and (g.hasExternal == true or not (g.batchCount ~= nil and g.completed == true)) then
            local gid = g.id or (goalMod and goalMod.makeId(g.campId, g.itemId))
            if g.hasExternal == true or not (goalRuntime and goalRuntime.met and gid and goalRuntime.met[gid] == true) then
                local overdue = (gid and (readySkips[gid] or 0) >= 4) and (1000 + (readySkips[gid] or 0) * 10) or 0
                local prio = (g.priority or 0) * 100
                local cur = goalMod and goalMod.campStock(nextSnapshot, g.campId, g.itemId) or 0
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
            if stalledStations[st.id] then w = w + 500 end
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

local function runPalAutoDispatch(context, nextSnapshot, allowAssign, precomputedMissing)
    if rt.contextError then return false end
    if not workforce or not workforce.scanLiveWorkers then return false end
    local hasManaged = next(modManagedPals) ~= nil
    local hasActiveQueue = false
    for _, st in ipairs((nextSnapshot and nextSnapshot.stations) or {}) do
        if (st.queueCount or 0) > 0 then
            hasActiveQueue = true
            break
        end
    end
    local allow = allowAssign and (cfg.palAutoDispatch ~= false)
    local missingMaterials = precomputedMissing
    local computedMissing = (precomputedMissing ~= nil)
    local function loadMissingMaterials()
        if computedMissing then return missingMaterials end
        computedMissing = true
        local _, planOpts, effectiveGoals = planningInputs(nextSnapshot)
        if goalMod and #effectiveGoals > 0 and planner.collectMissingMaterials then
            if not isRemoteDispatchEnabled() then planOpts.onlyCamp = context.currentCamp end
            planOpts.rejected = activeRejections(nil, context.currentCamp)
            local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, effectiveGoals, planOpts)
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
    local hasActiveBuildSites = allow and type(nextSnapshot.buildSites) == "table" and #nextSnapshot.buildSites > 0
    if not hasManaged and not hasActiveQueue and not needsPower and not hasActiveBuildSites then
        local needsGathering = false
        local hasRawFacilities = #(nextSnapshot.gatherers or {}) > 0 or #(nextSnapshot.ranches or {}) > 0
        if allow and hasActiveUnmetGoal() and hasRawFacilities then
            local miss = loadMissingMaterials()
            if miss and next(miss) ~= nil then
                for _, g in ipairs(nextSnapshot.gatherers or {}) do
                    if g.productItem and (miss[g.productItem] or 0) > 0
                        and not (cfg.disabledStations and cfg.disabledStations[g.id])
                        and (not workforceOpt or not workforceOpt.canStaffGatherer or workforceOpt.canStaffGatherer(g)) then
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
        if not needsGathering then return false end
    end
    local okScan, scanned = pcall(workforce.scanLiveWorkers, context, nextSnapshot)
    if not okScan or not scanned then return false end
    workforceSnapshot = scanned
    if not workforceOpt or not workforceOpt.dispatchPlan then return true end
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
        maxPerTick = 8,
    })
    if not okPlan or not dPlan then return true end
    for _, u in ipairs(dPlan.unassigns or {}) do
        if u.skipRpc == true then
            local dropKey = u.instKey or u.dwellKey
            if dropKey then modManagedPals[dropKey] = nil end
            log(("Pal auto-dispatch dropped tracking for %s (%s)"):format(
                tostring(u.palName or u.instKey), tostring(u.reason or "reconciled")))
        elseif game.unassignWorker then
            local okU, doneU, errU = pcall(game.unassignWorker, context, u.campGuid, u.workGuid, u.palIdTable)
            if okU and doneU then
                modManagedPals[u.instKey] = nil
                if u.reason == "reallocated_to_power" then
                    recordSelfHeal({
                        at = now, kind = "power_emergency", camp = u.campKey,
                        station = u.targetStationId or u.stationId, item = u.productItem,
                        pal = u.palName, outcome = "recovered", detail = "reallocated_to_power",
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
                    instKey = a.instKey, campKey = a.campKey, campGuid = a.campGuid,
                    stationId = a.stationId, stationMasterId = a.stationMasterId,
                    workId = a.workId, workGuid = a.workGuid, palIdTable = a.palIdTable,
                    palName = dispName, characterId = palObj and palObj.characterId or nil,
                    suit = a.suit, rank = a.rank, kind = a.kind or "craft",
                    productItem = a.productItem, assignedAt = now,
                }
                local suitName = suitabilityLabel(a.suit, false) or tostring(a.suit)
                if a.kind == "power" then
                    rt.lastPalDispatchNote = ("紧急供电：已派 %s → %s (Lv.%d)"):format(tostring(dispName), suitName, a.rank or 1)
                    recordSelfHeal({
                        at = now, kind = "power_emergency", camp = a.campKey,
                        station = a.stationId, pal = dispName, outcome = "recovered",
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

function rtOps.collectExpeditionReward(context, nextSnapshot)
    if not game.collectExpeditionReward or blocked or deliveries[false] then return false end
    local now = nextSnapshot.at or os.time()
    local remote = isRemoteDispatchEnabled()
    local MAX_EXPEDITION_REWARD_MOVES_PER_TICK = 8
    local movedTotal = 0
    selfHealState.expSkipCountById = selfHealState.expSkipCountById or {}
    selfHealState.expBackoffUntilById = selfHealState.expBackoffUntilById or {}

    for _, exp in ipairs(nextSnapshot.expeditions or {}) do
        if movedTotal >= MAX_EXPEDITION_REWARD_MOVES_PER_TICK or blocked or deliveries[false] then break end
        local unloaded = nextSnapshot.baseAvailability and nextSnapshot.baseAvailability[exp.camp] == "unloaded_or_inaccessible"
        if exp.state == 3 and not unloaded and (exp.camp == context.currentCamp or remote)
            and not (cfg.disabledStations and cfg.disabledStations[exp.id]) then
            while movedTotal < MAX_EXPEDITION_REWARD_MOVES_PER_TICK and not blocked and not deliveries[false] and exp.state == 3 do
                local intent
                local ok, received, item = pcall(game.collectExpeditionReward, context, nextSnapshot, exp, function(itemId, amount, baseline, sourceKey, destKey, evidence)
                    if not journal.validMoveEvidence(evidence) then error("远征请求缺少可保存的搬运票据") end
                    p3.nextOrderSeq = p3.nextOrderSeq + 1
                    intent = {
                        orderId = journal.makeOrderId("T", "expedition_" .. p3.nextOrderSeq, now),
                        kind = "T", item = itemId, first = exp.camp, second = exp.camp,
                        count = amount, delivered = 0, baseline = baseline, startedAt = now,
                        storageKey = table.concat({ exp.id, sourceKey, destKey }, ","),
                        manual = true, reasonCode = "expedition_reward_unconfirmed", demandIds = {}, move = evidence,
                    }
                    p3Ops.linkCollectionBatches(intent, now)
                    deliveries[false] = intent
                    saveJournal()
                end, { remoteDispatch = remote, experimentalRemoteDispatch = remote })
                if intent then
                    if ok and math.type(received) == "integer" and received > 0 and received <= intent.count and item == intent.item then
                        local cleared, err = p3Ops.retireCollection(intent, received, now)
                        if cleared then
                            local camp = nextSnapshot.campById[exp.camp]
                            if camp and camp.stock then
                                camp.stock[item] = (camp.stock[item] or 0) + received
                            end
                            nextSnapshot.stock[item] = (nextSnapshot.stock[item] or 0) + received
                            selfHealState.expSkipCount, selfHealState.expBackoffUntil = 0, 0
                            selfHealState.expSkipCountById[exp.id] = nil
                            selfHealState.expBackoffUntilById[exp.id] = nil
                            rt.lastExpeditionError = nil
                            movedTotal = movedTotal + 1
                            log(("Expedition reward stored: station=%s camp=%s item=%s count=%d")
                                :format(exp.id, exp.camp, item, received))
                            if exp.model ~= nil then
                                local okSt, liveSt = pcall(function() return exp.model.State end)
                                if okSt and type(liveSt) == "number" then
                                    exp.state = liveSt
                                end
                            end
                            if received < intent.count then
                                break
                            end
                        else
                            automation = false
                            nextSnapshot.manualReview[intent.item] = true
                            rtOps.rebuildAwaitingIndexes(nextSnapshot)
                            blocked = rt.journalError or rtOps.transferReviewBlock(intent)
                            log(("Expedition reward needs review: containers=%s order=%s result=%s")
                                :format(intent.storageKey, intent.orderId, tostring(err)))
                            return movedTotal > 0
                        end
                    else
                        automation = false
                        nextSnapshot.manualReview[intent.item] = true
                        rtOps.rebuildAwaitingIndexes(nextSnapshot)
                        blocked = rt.journalError or rtOps.transferReviewBlock(intent)
                        log(("Expedition reward needs review: containers=%s order=%s result=%s")
                            :format(intent.storageKey, intent.orderId, tostring(received or item)))
                        return movedTotal > 0
                    end
                else
                    if exp.model ~= nil then
                        local okSt, liveSt = pcall(function() return exp.model.State end)
                        if okSt and type(liveSt) == "number" then
                            exp.state = liveSt
                        end
                    end
                    break
                end
            end
        end
    end
    return movedTotal > 0
end

-- A mode request is not evidence of a new product. Keep only scalar IDs
-- across scans, never a native object or a stale copy of its work state.
function rtOps.reconcileFacilities(snap)
    if snap.incomplete or not rt.facilityChanges or not next(rt.facilityChanges) then return end
    local now = os.time()
    for _, g in ipairs(snap.gatherers or {}) do
        local pending = rt.facilityChanges[g.id]
        if pending and g.camp == pending.camp and g.kind == pending.kind then
            local current = g.kind == "farm" and g.cropDataId or g.currentProductId
            local confirmed = current == pending.id
            if confirmed or now >= pending.expires then
                rt.facilityChanges[g.id] = nil
                g.pendingSwitch = nil
                if buildUi.facilityChange == pending and buildUi.feedbackKind == "facility" then
                    local en = cfg.language == "en-US"
                    buildUi.facilityChange = nil
                    buildUi.feedbackCode = confirmed and "facility_confirmed" or "facility_unconfirmed"
                    buildUi.feedbackTone = confirmed and "good" or "warn"
                    buildUi.feedbackText = confirmed and ((en and "Switched to " or "已切换为 ") .. pending.label)
                        or (en and "Change unconfirmed. Check the facility." or "原版未确认切换，请核对设施当前产物。")
                end
            else
                g.pendingSwitch = pending.item
            end
        end
    end
    for id, change in pairs(rt.facilityChanges) do
        if now >= change.expires then rt.facilityChanges[id] = nil end
    end
end

function rtOps.switchFacility(context, g, option, manual)
    local farm = g.kind == "farm"
    local fn, id = game.setMultiProductMode, option.productId
    if farm then fn, id = game.setFarmCrop, option.cropId end
    local en = cfg.language == "en-US"
    rt.facilityChanges = rt.facilityChanges or {}
    if not id or not g.id or type(fn) ~= "function" or rt.facilityChanges[g.id] then
        return false, en and "Facility is not ready." or "设施未就绪或正在切换。"
    end
    local ok, done, msg, state = pcall(fn, context, g, id)
    if not ok or not done then return false, tostring(ok and msg or done) end
    if state == "confirmed" or state == "unchanged" then return true end
    local item = option.itemId or option.productItem or id
    local change = { kind=g.kind, camp=g.camp, id=id, item=item, label=option.label or item,
        expires=os.time() + (manual and 16 or 60) }
    rt.facilityChanges[g.id], g.pendingSwitch = change, item
    if manual then
        buildUi.facilityChange = change
        if rt.hookMode then
            for _, delay in ipairs({0.6, 3, 17}) do
                scheduleFrameTimer(delay, function()
                    if panel.isOpen() and buildUi.facilityChange == change then runAction("refresh") end
                end)
            end
        end
    end
    return true, "pending"
end

function rtOps.usableGatherer(g, context, snap, remote)
    return g and (g.camp == context.currentCamp or remote)
        and not (cfg.disabledStations and cfg.disabledStations[g.id]) and not p2.externalOccupied[g.id]
        and not g.cannotApproach and not g.energyWaiting
        and not (snap.baseAvailability and snap.baseAvailability[g.camp] == "unloaded_or_inaccessible")
end

-- Offer an easier unlocked mission after a native team refusal. It is
-- never launched by the failure handler or the ordinary background tick.
function rtOps.alternateMission(exp, rejectedId)
    local current, best
    for _, mission in ipairs(exp.missions or {}) do
        local score = tonumber(mission.recommendedStrength) or 0
        if mission.id == rejectedId then
            current = score
        elseif mission.enabled == true and mission.id and mission.id ~= "" and score > 0
            and (not best or score < best.recommendedStrength) then
            best = mission
        end
    end
    return current and best and best.recommendedStrength < current and best.id or nil
end

function rtOps.expIssue(snap)
    local issue = rt.expeditionIssue
    if not issue or not snap or snap.incomplete then return nil end
    for _, exp in ipairs(snap.expeditions or {}) do
        if exp.id == issue.station and exp.camp == issue.camp and exp.state == 1 then return issue end
    end
    rt.expeditionIssue, rt.lastExpeditionError = nil, nil
end

local function runExpeditionCycle(context, nextSnapshot, missingMaterials, forceRunNow)
    local alternative = type(forceRunNow) == "table" and forceRunNow or nil
    selfHealState.expSkipCountById = selfHealState.expSkipCountById or {}
    selfHealState.expBackoffUntilById = selfHealState.expBackoffUntilById or {}
    if forceRunNow then
        selfHealState.expSkipCount = 0
        selfHealState.expBackoffUntil = 0
        selfHealState.expSkipCountById = {}
        selfHealState.expBackoffUntilById = {}
    end
    if not nextSnapshot or type(nextSnapshot.expeditions) ~= "table" or #nextSnapshot.expeditions == 0 then
        return
    end
    local now = nextSnapshot.at or os.time()
    workforceOptState.expeditionAt = workforceOptState.expeditionAt or {}
    local gatherableSet, remote = {}, isRemoteDispatchEnabled()
    local canAssign = cfg.palAutoDispatch ~= false
        and #detectedConflicts == 0 and workforceOpt and workforceOpt.canStaffGatherer
    for _, g in ipairs(nextSnapshot.gatherers or {}) do
        if g.productItem and rtOps.usableGatherer(g, context, nextSnapshot, remote) then
            local farmGrowing = g.kind == "farm" and g.cropState == 3
            if farmGrowing or (g.isWorkable ~= false and ((g.assignedWorkers or 0) > 0 or (canAssign and workforceOpt.canStaffGatherer(g)))) then
                gatherableSet[g.productItem] = true
            end
        end
    end
    if workforce and workforce.ranchSupplyItems then
        local staffWf = (cfg.palAutoDispatch ~= false and #detectedConflicts == 0) and workforceSnapshot or nil
        local okR, rItems = pcall(workforce.ranchSupplyItems, nextSnapshot, staffWf, cfg.disabledStations)
        if okR and type(rItems) == "table" then
            for itemId in pairs(rItems) do gatherableSet[itemId] = true end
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
    end

    if not game.startExpedition then return end
    local missionById = {}
    local function indexMissions(list)
        if type(list) ~= "table" then return end
        for i = 1, #list do
            local m = list[i]
            if type(m) == "table" and m.id and m.id ~= "" and not missionById[m.id] then
                missionById[m.id] = m
            end
        end
    end

    local eligibleReady = {}
    for _, exp in ipairs(nextSnapshot.expeditions) do
        indexMissions(exp.missions)
        local unloaded = nextSnapshot.baseAvailability and nextSnapshot.baseAvailability[exp.camp] == "unloaded_or_inaccessible"
        local allowedCamp = (exp.camp == context.currentCamp) or remote
        local disabled = cfg.disabledStations and cfg.disabledStations[exp.id]
        local lastExp = workforceOptState.expeditionAt[exp.id]
        local backoffUntil = selfHealState.expBackoffUntilById[exp.id] or 0
        local tooSoon = lastExp and now >= lastExp and now - lastExp < (forceRunNow and 5 or 60)
        if exp.state == 1 and not disabled and allowedCamp and not unloaded and not tooSoon
            and (not alternative or (exp.id == alternative.station and exp.camp == alternative.camp))
            and (forceRunNow or now >= backoffUntil) then
            if game.resolveExpeditionDetails then
                pcall(game.resolveExpeditionDetails, context, exp)
                indexMissions(exp.missions)
            end
            eligibleReady[#eligibleReady + 1] = exp
        end
    end

    local activeMissionCounts, coveredItems = {}, {}
    for _, exp in ipairs(nextSnapshot.expeditions) do
        if exp.state == 2 and exp.targetMissionId and exp.targetMissionId ~= "" then
            activeMissionCounts[exp.targetMissionId] = (activeMissionCounts[exp.targetMissionId] or 0) + 1
            if not missionById[exp.targetMissionId] and game.resolveExpeditionDetails and exp.missions == nil then
                pcall(game.resolveExpeditionDetails, context, exp)
                indexMissions(exp.missions)
            end
            local mInfo = missionById[exp.targetMissionId]
            if mInfo and type(mInfo.rewardList) == "table" then
                for i = 1, #mInfo.rewardList do
                    local rid = mInfo.rewardList[i]
                    coveredItems[rid] = (coveredItems[rid] or 0) + 1
                end
            end
        end
    end

    local launchedCount, lastErr, failure = 0, nil, nil
    local launchedLabels, singleNote = {}, nil
    for _, exp in ipairs(eligibleReady) do
        local expForPick = exp
        if (type(exp.missions) ~= "table" or #exp.missions == 0)
            and exp.targetMissionId and missionById[exp.targetMissionId] then
            expForPick = {
                id = exp.id, camp = exp.camp, state = exp.state,
                targetMissionId = exp.targetMissionId,
                missions = { missionById[exp.targetMissionId] },
            }
        end
        local picked = workforceOpt and workforceOpt.selectExpeditionMission
            and workforceOpt.selectExpeditionMission(expForPick, missingMaterials, gatherableSet, {
                allowFallback = forceRunNow,
                externalOnly = not forceRunNow,
                activeMissionCounts = activeMissionCounts,
                coveredItems = coveredItems,
            })
            or (forceRunNow and exp.targetMissionId and { missionId = exp.targetMissionId, fallback = true } or nil)
        if alternative then
            if exp.targetMissionId ~= alternative.mission or not alternative.other
                or rtOps.alternateMission(exp, alternative.mission) ~= alternative.other then
                rt.expeditionIssue, rt.lastExpeditionError = nil, nil
                return
            end
            picked = {missionId=alternative.other, fallback=true}
        end
        workforceOptState.expeditionAt[exp.id] = now
        if picked and picked.missionId then
            local okE, doneE, msgE, reason = pcall(game.startExpedition, context, exp, {
                autoExpedition = true,
                missionId = picked.missionId,
                requireMissionMatch = true,
            })
            if okE and doneE then
                launchedCount = launchedCount + 1
                selfHealState.expSkipCount = 0
                selfHealState.expBackoffUntil = 0
                selfHealState.expSkipCountById[exp.id] = nil
                selfHealState.expBackoffUntilById[exp.id] = nil
                rt.lastExpeditionError = nil
                if rt.expeditionIssue and rt.expeditionIssue.station == exp.id then rt.expeditionIssue = nil end
                exp.state = 2
                exp.targetMissionId = picked.missionId
                activeMissionCounts[picked.missionId] = (activeMissionCounts[picked.missionId] or 0) + 1
                local mInfo = missionById[picked.missionId]
                if mInfo and type(mInfo.rewardList) == "table" then
                    for i = 1, #mInfo.rewardList do
                        local rid = mInfo.rewardList[i]
                        coveredItems[rid] = (coveredItems[rid] or 0) + 1
                    end
                elseif type(picked.matched) == "table" then
                    for i = 1, #picked.matched do
                        local rid = picked.matched[i]
                        coveredItems[rid] = (coveredItems[rid] or 0) + 1
                    end
                end
                local matchStr = ""
                if picked.matched and #picked.matched > 0 then
                    matchStr = "（补缺：" .. itemLabel(context, picked.matched[1]) .. "）"
                end
                local missionLabel = (game.missionLabel and game.missionLabel(context, picked.missionId))
                    or tostring(picked.missionId)
                launchedLabels[#launchedLabels + 1] = missionLabel
                if launchedCount == 1 then
                    singleNote = ("已派遣远征：%s%s"):format(missionLabel, matchStr)
                end
                log(("Expedition started: %s mission=%s hasUi=%s"):format(
                    tostring(exp.id), tostring(picked.missionId), tostring(exp.hasUiModel)))
            else
                lastErr = tostring(okE and msgE or doneE)
                local alt = reason == "team_refused" and forceRunNow and picked.fallback
                    and not alternative and rtOps.alternateMission(exp, picked.missionId) or nil
                failure = {station=exp.id, camp=exp.camp, mission=picked.missionId, reason=reason, message=lastErr,
                    other=alt, otherLabel=alt and game.missionLabel(context, alt) or alt}
                if not forceRunNow then
                    local n = (selfHealState.expSkipCountById[exp.id] or 0) + 1
                    selfHealState.expSkipCountById[exp.id] = n
                    local delay = math.min(600, 60 * (2 ^ math.min(4, n - 1)))
                    selfHealState.expBackoffUntilById[exp.id] = now + delay
                end
                log(("Expedition skipped (%s): %s"):format(tostring(exp.id), lastErr))
            end
        elseif forceRunNow then
            lastErr = "当前未读到可选目的地，也没有已选定的远征任务"
            failure = {station=exp.id, camp=exp.camp, message=lastErr}
        else
            local n = (selfHealState.expSkipCountById[exp.id] or 0) + 1
            selfHealState.expSkipCountById[exp.id] = n
            local delay = math.min(600, 60 * (2 ^ math.min(4, n - 1)))
            selfHealState.expBackoffUntilById[exp.id] = now + delay
        end
    end

    if launchedCount == 1 then
        rt.lastPalDispatchNote = singleNote
    elseif launchedCount > 1 then
        rt.lastPalDispatchNote = ("已同时派遣 %d 支远征队：%s"):format(launchedCount, table.concat(launchedLabels, "、"))
    elseif lastErr then
        rt.lastPalDispatchNote = nil
    end
    if failure then
        rt.lastExpeditionError, rt.expeditionIssue = lastErr, failure
    end
end

function rtOps.autoOrderFacilities(context, nextSnapshot, missingMaterials)
    if not automation or blocked or not nextSnapshot or nextSnapshot.incomplete then return 0 end
    if type(missingMaterials) ~= "table" or next(missingMaterials) == nil then return 0 end
    local gatherers = nextSnapshot.gatherers
    if type(gatherers) ~= "table" or #gatherers == 0 then return 0 end

    local remote = isRemoteDispatchEnabled()
    local currentlyProduced = {}
    for i = 1, #gatherers do
        local g = gatherers[i]
        if rtOps.usableGatherer(g, context, nextSnapshot, remote) then
            if g.productItem and g.isWorkable ~= false then currentlyProduced[g.productItem] = true end
            -- Suppress duplicate requests without promising supply to any planner.
            if g.pendingSwitch then currentlyProduced[g.pendingSwitch] = true end
        end
    end

    local switches = 0
    local MAX_FACILITY_SWITCHES_PER_TICK = 2

    if type(game.setMultiProductMode) == "function" then
        for i = 1, #gatherers do
            if switches >= MAX_FACILITY_SWITCHES_PER_TICK then break end
            local g = gatherers[i]
            if g and g.kind == "multi_product" and not g.pendingSwitch
                and rtOps.usableGatherer(g, context, nextSnapshot, remote)
                and type(g.availableModes) == "table" and #g.availableModes > 1
                and not (g.productItem and (missingMaterials[g.productItem] or 0) > 0) then
                local curProdId = g.currentProductId or g.productItem
                local bestMode, bestShortage = nil, 0
                for j = 1, #g.availableModes do
                    local m = g.availableModes[j]
                    local prodId = type(m) == "table" and m.productId or nil
                    local itemId = type(m) == "table" and (m.itemId or m.productId) or nil
                    local shortage = itemId and (missingMaterials[itemId] or 0) or 0
                    if prodId and prodId ~= curProdId and shortage > 0 and not currentlyProduced[itemId] then
                        if not bestMode or shortage > bestShortage or (shortage == bestShortage and prodId < bestMode.productId) then
                            bestMode, bestShortage = m, shortage
                        end
                    end
                end
                if bestMode then
                    local doneSw, result = rtOps.switchFacility(context, g, bestMode)
                    if doneSw then
                        switches = switches + 1
                        local nextItem = bestMode.itemId or bestMode.productId
                        currentlyProduced[nextItem] = true
                        log(("Facility change %s: item=%s"):format(result or "confirmed", nextItem))
                    end
                end
            end
        end
    end

    if switches < MAX_FACILITY_SWITCHES_PER_TICK and type(game.setFarmCrop) == "function" then
        for i = 1, #gatherers do
            if switches >= MAX_FACILITY_SWITCHES_PER_TICK then break end
            local f = gatherers[i]
            if f and f.kind == "farm" and f.isSelectableCrop == true and f.cropState == 1
                and not f.pendingSwitch and rtOps.usableGatherer(f, context, nextSnapshot, remote)
                and type(f.availableCrops) == "table" and #f.availableCrops > 0 then
                local bestCrop, bestUncovered, bestShortage = nil, false, 0
                for j = 1, #f.availableCrops do
                    local c = f.availableCrops[j]
                    local cropId = type(c) == "table" and c.cropId or nil
                    local itemId = type(c) == "table" and (c.itemId or c.productItem or c.cropId) or nil
                    local shortage = itemId and (missingMaterials[itemId] or 0) or 0
                    if cropId and shortage > 0 then
                        local uncovered = not currentlyProduced[itemId]
                        if not bestCrop
                            or (uncovered and not bestUncovered)
                            or (uncovered == bestUncovered and shortage > bestShortage)
                            or (uncovered == bestUncovered and shortage == bestShortage and cropId < bestCrop.cropId) then
                            bestCrop, bestUncovered, bestShortage = c, uncovered, shortage
                        end
                    end
                end
                if bestCrop then
                    local doneF, result = rtOps.switchFacility(context, f, bestCrop)
                    if doneF then
                        switches = switches + 1
                        local nextItem = bestCrop.itemId or bestCrop.productItem or bestCrop.cropId
                        currentlyProduced[nextItem] = true
                        log(("Farm change %s: item=%s"):format(result or "confirmed", nextItem))
                    end
                end
            end
        end
    end

    return switches
end

local function discardNativeSnapshotRefs(nextSnapshot)
    for _, station in ipairs(nextSnapshot.stations) do station.model = nil end
    for _, gatherer in ipairs(nextSnapshot.gatherers or {}) do gatherer.model = nil end
    for _, ranch in ipairs(nextSnapshot.ranches or {}) do ranch.model = nil end
    for _, gen in ipairs(nextSnapshot.generators or {}) do gen.model = nil end
    for _, exp in ipairs(nextSnapshot.expeditions or {}) do exp.model = nil; exp.uiModel = nil end
    for _, camp in ipairs(nextSnapshot.camps) do camp.containers = nil end
end

local function formatSnapshotTimings(tInfo)
    if type(tInfo) ~= "table" then return "" end
    return ("camps=%.1f stgFind=%.1f stgScan=%.1f(raw=%d camp=%d slots=%d/%d) stnFind=%.1f stnScan=%.1f cat=%.1f avail=%.1f gath=%.1f exp=%.1f"):format(
        tInfo.campsMs or 0, tInfo.storageFindMs or 0, tInfo.storageScanMs or 0,
        tInfo.rawChests or 0, tInfo.campChests or 0, tInfo.nonEmptySlots or 0, tInfo.totalSlots or 0,
        tInfo.stationsFindMs or 0, tInfo.stationsScanMs or 0,
        tInfo.catalogMs or 0, tInfo.availMs or 0, tInfo.gatherersMs or 0, tInfo.expeditionsMs or 0)
end

function p3Ops.expireReservations(now)
    if not snapshotProfile or not p3.reservationsPath or not reservationMod or not p3.reservationStore
        or rt.serviceLedgerError or rt.servicePersistenceError or rt.journalError then return end
    if p3.lastReservationExpiryAt and now >= p3.lastReservationExpiryAt and now - p3.lastReservationExpiryAt < 10 then return end
    p3.lastReservationExpiryAt = now
    local expired = reservationMod.expire(p3.reservationStore, now)
    if #expired == 0 or not p3Ops.persistServiceMutation(p3Ops.persistReservationsIfDirty) then return end
    rt.planDirty = true
    p2.etaCache = {}
    for _, res in ipairs(expired) do
        p3Ops.emit(eventsMod and eventsMod.TOPICS.RESERVATION_EXPIRED, res,
            { now = now, sourceMod = res.sourceMod, demandId = res.demandId })
    end
end

function p3Ops.runHousekeeping(context, nextSnapshot)
    local now = nextSnapshot and nextSnapshot.at or os.time()
    p3Ops.expireReservations(now)
    if not nextSnapshot or nextSnapshot.incomplete or rt.contextError or rt.goalError or rt.serviceLedgerError
        or rt.servicePersistenceError or rt.journalError then return end
    if runtimeMod and runtimeMod.classifyBases then
        local okCls, availMap = pcall(runtimeMod.classifyBases, nextSnapshot, context, p3.baseCache, deliveries, cfg)
        if okCls and type(availMap) == "table" then
            for campId, state in pairs(availMap) do
                if state == "unloaded_or_inaccessible" or state == "temporarily_blocked" then
                    p3Ops.emit(eventsMod and eventsMod.TOPICS.FACILITY_UNAVAILABLE, {
                        campId = campId,
                        availability = state,
                    }, { now = now, dedupKey = campId .. ":" .. state })
                end
            end
        end
    end
    if demandMod and p3.demandStore then
        -- Settle verified pre-deadline moves before expiring their owners.
        -- A blocked receipt must not freeze unrelated demands.
        local pending = {}
        for _, rec in pairs(deliveries) do
            local req = rec.transferRequestId and p3.knownServiceTransfers[rec.transferRequestId]
            if rec.pendingAllocation or (rec.kind == "T" and (rec.delivered or 0) > 0
                and (journal.plannerTransferReceiptId(rec) or (req and journal.validMoveEvidence(rec.move)))) then
                for _, id in ipairs(rec.demandIds or {}) do pending[id] = true end
                if req and req.demandId then pending[req.demandId] = true end
            end
        end
        local okExp, expiredDemands = pcall(demandMod.expireDeadlines, p3.demandStore, now, pending)
        if not p3Ops.persistDemandsIfDirty() or not p3Ops.releaseTerminalReservations(now) then return end
        if okExp and type(expiredDemands) == "table" then
            for _, d in ipairs(expiredDemands) do
                p3Ops.emit(eventsMod and eventsMod.TOPICS.DEMAND_EXPIRED, d,
                    { now = now, sourceMod = d.sourceMod, demandId = d.demandId })
            end
        end
    end
    if reservationMod and p3.reservationStore then
        local okRecR, conflicts = pcall(reservationMod.reconcile, p3.reservationStore, nextSnapshot, now)
        if okRecR and type(conflicts) == "table" then
            for i = 1, #conflicts do
                local c = conflicts[i]
                p3Ops.emit(eventsMod and eventsMod.TOPICS.RESERVATION_CONFLICT, c,
                    { now = now, sourceMod = c.sourceMod, demandId = c.demandId })
            end
        end
        p3Ops.persistReservationsIfDirty()
    end
    p3Ops.drainPendingServiceTransfers(context, nextSnapshot)
    local modRef = p3Ops.getModRef()
    if modRef and serviceMod and svc and (now - (p3.lastSummaryPublishAt or 0)) >= 10 then
        p3.lastSummaryPublishAt = now
        pcall(serviceMod.publishInventorySummary, svc, modRef, nextSnapshot)
    end
end

local function refreshImpl(context, scheduled, inspect, manual, forceExpedition, forceRecipeReload)
    local totalStart = os.clock()
    buildOps.ensureHooks(context)
    if sharedStorageMod and sharedStorageMod.tick then
        pcall(sharedStorageMod.tick, context, totalStart)
    end
    if (forceRecipeReload or not snapshot) and game.invalidateRecipeEligibility then
        game.invalidateRecipeEligibility()
    end
    local snapStart = os.clock()
    local nextSnapshot = game.snapshot(context)
    rtOps.reconcileFacilities(nextSnapshot)
    if buildMod and buildMod.readBuildSites and nextSnapshot and not nextSnapshot.incomplete and nextSnapshot.buildSites == nil then
        pcall(buildMod.readBuildSites, context, nextSnapshot.camps, nextSnapshot)
    end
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
                p3Ops.emit(eventsMod and eventsMod.TOPICS.CONFLICT_EXTERNAL_ORDER, c, { now = nowOwn })
                log(("External station ownership conflict: kind=%s camp=%s station=%s item=%s expected=%s actual=%s"):format(
                    tostring(c.kind), tostring(c.camp), tostring(c.station), tostring(c.item),
                    tostring(c.expectedRecipe or c.expectedCount or "-"),
                    tostring(c.actualRecipe or c.actualCount or "-")))
            end
            local interferedChanged = false
            for item, info in pairs(interfered or {}) do
                if type(info) == "table" and info.kind == "recipe_changed" then
                    local rec = (info.station and journal.findByStation(deliveries, info.station)) or deliveries[item]
                    if type(rec) == "table" and rec.kind == "P" and not rec.manual then
                        local camp = rec.second and nextSnapshot.campById and nextSnapshot.campById[rec.second]
                        local topologyOk = camp ~= nil and camp.storageKey == rec.storageKey
                        local received
                        if rec.managedPickup == true then
                            received = math.max(tonumber(rec.delivered) or 0, tonumber(rec.collected) or 0)
                        else
                            local campStock = (topologyOk and camp.stock and camp.stock[rec.item or item]) or 0
                            received = topologyOk and math.max(0, campStock - (rec.baseline or 0)) or 0
                        end
                        if (rec.managedPickup == true or topologyOk) and received < (rec.count or 0) then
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
    p3Ops.runHousekeeping(context, nextSnapshot)
    local expeditionRewardMoved = false
    if automation and scheduled and not blocked and not nextSnapshot.incomplete
        and cfg.experimentalAutoExpedition == true then
        expeditionRewardMoved = rtOps.collectExpeditionReward(context, nextSnapshot)
    end
    if expeditionRewardMoved then
        rtOps.rebuildAwaitingIndexes(nextSnapshot)
    end
    if automation and scheduled and not blocked and not nextSnapshot.incomplete then
        pcall(rtOps.probeBlockedStationChests, nextSnapshot)
        local collectedAny, collectFailed = collectReadyOutputs(context, nextSnapshot)
        if collectedAny and not collectFailed then
            awaitingSubmission = reconcileDeliveries(nextSnapshot)
        end
    else
        syncStationCollectBlocked(nextSnapshot)
    end
    rtOps.updateOrderStalls(nextSnapshot)
    if automation and scheduled and not blocked and not nextSnapshot.incomplete then
        local okHeal, errHeal = pcall(rtOps.runSelfHealing, context, nextSnapshot)
        if not okHeal then
            log("Self-healing cycle error: " .. tostring(errHeal))
        end
    end
    if goalMod then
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
        if nextSnapshot.awaitingNativeEnd then
            -- The empty slot is not in production, but scheduling a replacement
            -- before the second read can duplicate it at another base.
            rt.lastTickMessage = "正在核对原版订单是否结束 · 暂缓新请求"
        elseif awaitingSubmission and onlyCamp and nextSnapshot.submissionHeldCamps[onlyCamp] then
            rt.lastTickMessage = "据点原版订单待确认 · 暂缓新请求"
        elseif not onlyCamp and not isRemoteDispatchEnabled() then
            rt.lastTickMessage = "等待进入生产据点"
        else
            local activeGoals, planOpts, effectiveGoals, demandByGoalId = planningInputs(nextSnapshot)
            planOpts.parallelSplit = "same_camp"
            local useGoalPlanner = goalMod and #effectiveGoals > 0 and planner.nextForGoals
            local MAX_DISPATCH_ACTIONS_PER_TICK = 8
            local DISPATCH_TIME_BUDGET_SEC = 0.030
            local dispatchedCount = 0
            local dispatchMessages = {}
            local dispatchedGoalIds = {}
            local primarySelectedGoalId = nil
            local lastWhy, lastNextExpiry, lastRejectMsg = nil, nil, nil
            local firstGoalDiags, finalGoalDiags = nil, {}
            local iterCount = 0

            while dispatchedCount < MAX_DISPATCH_ACTIONS_PER_TICK
                and iterCount < (MAX_DISPATCH_ACTIONS_PER_TICK * 2)
                and (os.clock() - planStart) < DISPATCH_TIME_BUDGET_SEC do
                if blocked or not automation or deliveries[false] ~= nil or nextSnapshot.awaitingNativeEnd then
                    break
                end
                if onlyCamp and nextSnapshot.submissionHeldCamps and nextSnapshot.submissionHeldCamps[onlyCamp] then
                    break
                end
                iterCount = iterCount + 1
                local activeRej, nextExpiry = activeRejections(nextSnapshot.at, context.currentCamp)
                lastNextExpiry = nextExpiry
                local iterDiags = {}
                planOpts.goalDiagnostics = iterDiags
                local action, why
                if useGoalPlanner then
                    action, why = planner.nextForGoals(nextSnapshot, effectiveGoals, activeRej, onlyCamp, planOpts)
                else
                    action, why = planner.next(nextSnapshot, activeGoals, activeRej, onlyCamp, planOpts)
                end
                if not firstGoalDiags then firstGoalDiags = iterDiags end
                finalGoalDiags = iterDiags
                if not action then
                    lastWhy = why
                    break
                end
                local execMsg, execStatus = execute(context, nextSnapshot, action)
                if execStatus == "executed" or execStatus == "executed_partial" then
                    dispatchedCount = dispatchedCount + 1
                    dispatchMessages[#dispatchMessages + 1] = execMsg
                    if action.goalId then
                        primarySelectedGoalId = primarySelectedGoalId or action.goalId
                        dispatchedGoalIds[action.goalId] = true
                    end
                    if type(action.sharedGoalIds) == "table" then
                        for sgid, flag in pairs(action.sharedGoalIds) do
                            if flag then dispatchedGoalIds[sgid] = true end
                        end
                    end
                    if execStatus == "executed_partial" then
                        break
                    end
                    if type(action.splitSiblings) == "table" and #action.splitSiblings > 0 then
                        for sIdx = 1, #action.splitSiblings do
                            if dispatchedCount >= MAX_DISPATCH_ACTIONS_PER_TICK
                                or (os.clock() - planStart) >= DISPATCH_TIME_BUDGET_SEC
                                or blocked or not automation or deliveries[false] ~= nil
                                or nextSnapshot.awaitingNativeEnd then
                                break
                            end
                            local sib = action.splitSiblings[sIdx]
                            if type(sib) == "table" and sib.station and (sib.batches or 0) >= 1 then
                                local sibAction = {
                                    kind = "produce",
                                    item = action.item,
                                    recipe = sib.recipe or action.recipe,
                                    station = sib.station,
                                    batches = sib.batches,
                                    goal = action.goal,
                                    goalId = action.goalId,
                                    targetCamp = action.targetCamp,
                                    demandIds = action.demandIds,
                                }
                                local sibMsg, sibStatus = execute(context, nextSnapshot, sibAction)
                                if sibStatus == "executed" then
                                    dispatchedCount = dispatchedCount + 1
                                    dispatchMessages[#dispatchMessages + 1] = sibMsg
                                elseif sibStatus == "stopped" then
                                    break
                                end
                            end
                        end
                    end
                elseif execStatus == "rejected" then
                    lastRejectMsg = execMsg
                else
                    lastRejectMsg = execMsg
                    break
                end
            end

            goalRuntime.goalDiagnostics = finalGoalDiags
            if useGoalPlanner then
                if not nextSnapshot.incomplete then
                    local arbDiags = {}
                    for gid, d in pairs(finalGoalDiags) do arbDiags[gid] = d end
                    if firstGoalDiags then
                        for gid, d in pairs(firstGoalDiags) do
                            if not dispatchedGoalIds[gid] and type(d) == "table"
                                and (d.code == "ready" or d.code == "prerequisite") then
                                arbDiags[gid] = d
                            end
                        end
                    end
                    goalMod.recordArbitration(goalRuntime, primarySelectedGoalId, arbDiags, dispatchedGoalIds)
                end
                if demandMod and p3.demandStore and type(demandByGoalId) == "table" then
                    local nowBlk = nextSnapshot.at or os.time()
                    for gid, dIds in pairs(demandByGoalId) do
                        local diag = goalRuntime.goalDiagnostics[gid]
                        local isBlocking = type(diag) == "table" and diag.code ~= "covered" and diag.code ~= "queue" and diag.code ~= "producing"
                        for _, dId in ipairs(dIds) do
                            local rec = p3.demandStore.byId and p3.demandStore.byId[dId]
                            if rec and rec.sourceMod ~= "player" then
                                local prevStatus = rec.status
                                demandMod.setBlockReason(p3.demandStore, dId, isBlocking and diag or nil, nowBlk)
                                if isBlocking and prevStatus ~= "blocked" and rec.status == "blocked" then
                                    p3Ops.emit(eventsMod and eventsMod.TOPICS.DEMAND_BLOCKED, {
                                        demandId = dId,
                                        sourceMod = rec.sourceMod,
                                        itemId = rec.itemId,
                                        code = diag.code,
                                        message = diag.message,
                                        campId = diag.camp,
                                        stationId = diag.station,
                                    }, { now = nowBlk, sourceMod = rec.sourceMod, demandId = dId, dedupKey = dId .. "|" .. tostring(diag.code) })
                                end
                            end
                        end
                    end
                    p3Ops.persistDemandsIfDirty()
                end
            end

            if dispatchedCount > 0 then
                rt.lastPlanIdleLogKey = nil
                if dispatchedCount == 1 then
                    rt.lastTickMessage = dispatchMessages[1]
                else
                    local shown = {}
                    for i = 1, math.min(3, #dispatchMessages) do
                        shown[i] = dispatchMessages[i]
                    end
                    local suffix = #dispatchMessages > 3 and "…" or ""
                    rt.lastTickMessage = ("并发派单 %d 项：%s%s"):format(dispatchedCount, table.concat(shown, "；"), suffix)
                end
            elseif lastRejectMsg then
                rt.lastPlanIdleLogKey = nil
                rt.lastTickMessage = lastRejectMsg
            elseif lastWhy then
                if lastWhy.code == "covered" and next(nextSnapshot.heldNativeDemandIds) then
                    lastWhy = { code = "queue", message = "原工位状态不可读 · 暂缓该批次的新请求" }
                end
                rt.lastTickMessage = lastWhy.message
                plannedInRefresh = true
                refreshPlan, refreshWhy, refreshNextExpiry = nil, lastWhy, lastNextExpiry
                local idleKey = ("%s|%s|%s|%s|%s"):format(
                    tostring(context.currentCamp), tostring(isRemoteDispatchEnabled()),
                    tostring(lastWhy and lastWhy.item), tostring(lastWhy and lastWhy.code), tostring(lastWhy and lastWhy.message))
                if manual or idleKey ~= rt.lastPlanIdleLogKey then
                    rt.lastPlanIdleLogKey = idleKey
                    log(("Plan idle: playerCamp=%s remote=%s item=%s goal=%s code=%s reason=%s"):format(
                        tostring(context.currentCamp), tostring(isRemoteDispatchEnabled()),
                        tostring(lastWhy and lastWhy.item), tostring(lastWhy and lastWhy.goal),
                        tostring(lastWhy and lastWhy.code), tostring(lastWhy and lastWhy.message)))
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
    local sharedMissingComputed = false
    local sharedMissingMaterials = nil
    local function getSharedMissingMaterials()
        if sharedMissingComputed then return sharedMissingMaterials end
        sharedMissingComputed = true
        local _, planOpts, effectiveGoals = planningInputs(nextSnapshot)
        if goalMod and #effectiveGoals > 0 and planner.collectMissingMaterials then
            if not isRemoteDispatchEnabled() then planOpts.onlyCamp = context.currentCamp end
            planOpts.rejected = activeRejections(nil, context.currentCamp)
            local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, effectiveGoals, planOpts)
            if okMiss and type(miss) == "table" then sharedMissingMaterials = miss end
        end
        return sharedMissingMaterials
    end
    if automation and scheduled and not blocked and not nextSnapshot.incomplete and not deferHeavySteps
        and (type(game.setMultiProductMode) == "function" or type(game.setFarmCrop) == "function")
        and #(nextSnapshot.gatherers or {}) > 0 then
        local facMiss = getSharedMissingMaterials()
        if type(facMiss) == "table" and next(facMiss) ~= nil then
            pcall(rtOps.autoOrderFacilities, context, nextSnapshot, facMiss)
        end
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
                local okWfRun, didScan = pcall(runPalAutoDispatch, context, nextSnapshot, true,
                    sharedMissingComputed and sharedMissingMaterials or nil)
                if okWfRun and didScan == true then
                    rt.lastWorkforceScanAt = nowSec
                end
            end
        elseif (not (workforceSnapshot and workforceSnapshot.readable) or next(modManagedPals) ~= nil)
            and (nowSec - rt.lastWorkforceScanAt) >= 16 then
            local okWfRun, didScan = pcall(runPalAutoDispatch, context, nextSnapshot, false,
                sharedMissingComputed and sharedMissingMaterials or nil)
            if okWfRun and didScan == true then
                rt.lastWorkforceScanAt = nowSec
            end
        end
    end
    local workforceMs = (os.clock() - wfStart) * 1000
    local expeditionMs = 0
    local nowExpSec = nextSnapshot.at or os.time()
    local hasReadyExpedition = false
    if not forceExpedition and automation and scheduled and cfg.experimentalAutoExpedition == true then
        local backoffMap = selfHealState.expBackoffUntilById
        local remoteExp = isRemoteDispatchEnabled()
        for _, exp in ipairs(nextSnapshot.expeditions or {}) do
            if exp.state == 1 and not (cfg.disabledStations and cfg.disabledStations[exp.id])
                and (exp.camp == context.currentCamp or remoteExp)
                and not (nextSnapshot.baseAvailability and nextSnapshot.baseAvailability[exp.camp] == "unloaded_or_inaccessible")
                and nowExpSec >= ((backoffMap and backoffMap[exp.id]) or 0) then
                hasReadyExpedition = true
                break
            end
        end
    end
    if not deferHeavySteps and not blocked and not deliveries[false]
        and (forceExpedition or hasReadyExpedition)
        and not nextSnapshot.incomplete then
        local expStart = os.clock()
        local missingMaterials = getSharedMissingMaterials()
        local ok, why = pcall(runExpeditionCycle, context, nextSnapshot, missingMaterials, forceExpedition)
        if not ok then log("Expedition check stopped: " .. tostring(why)) end
        expeditionMs = (os.clock() - expStart) * 1000
    end
    discardNativeSnapshotRefs(nextSnapshot)
    snapshot = nextSnapshot
    if eventsMod and p3.eventBus then
        pcall(eventsMod.flush, p3.eventBus, p3Ops.getModRef(), nextSnapshot.at or os.time())
    end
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
        guest = context.serverGuest == true,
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
    local context = game.player(job.guest)
    if not context or context.world .. "-" .. context.guild ~= job.profile
        or context.playerId ~= job.playerId or job.guest ~= (context.serverGuest == true)
        or (job.guest and rt.guestProfile or snapshotProfile) ~= job.profile then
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
            if #coldItems == 0 then finished = true end
        end
    end

    if not finished and job.stage == "labels" then
        local coldItems = job.coldItems or {}
        local totalCold = #coldItems
        while job.coldIdx <= totalCold do
            if didWork and (os.clock() - sliceStart) >= budgetSec then break end
            local item = coldItems[job.coldIdx]
            job.coldIdx = job.coldIdx + 1
            didWork = true
            itemLabel(context, item)
        end
        if job.coldIdx > totalCold then finished = true end
    end

    local sliceMs = (os.clock() - sliceStart) * 1000
    job.slices = job.slices + 1
    job.maxSliceMs = math.max(job.maxSliceMs, sliceMs)
    job.activeCpuMs = (job.activeCpuMs or 0) + sliceMs

    if not finished then
        if rt.hookMode then return end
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
    rtOps.reconcileFacilities(result)
    if not context.serverGuest and buildMod and buildMod.readBuildSites and not result.incomplete and result.buildSites == nil then
        pcall(buildMod.readBuildSites, context, result.camps, result)
    end
    attachDeliveries(result)
    countPending(result)
    syncStationCollectBlocked(result)
    if runtimeMod and runtimeMod.classifyBases then
        pcall(runtimeMod.classifyBases, result, context, p3.baseCache, deliveries, cfg)
    end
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

function p3Ops.loadServiceLedger(mod, path, label)
    if not mod then return nil end
    local ok, store, err = pcall(mod.read, path)
    if not ok or err or type(store) ~= "table" then
        rt.serviceLedgerError = rt.serviceLedgerError or (label .. "不可读取 · 补货已暂停")
        log(label .. ": " .. tostring(ok and err or store))
        return nil
    end
    return store
end

function p3Ops.initForProfile(profile, transferState)
    p3.sessionToken = p3Ops.makeSessionToken()
    p3.baseCache = {}
    p3.pendingServiceTransfers, p3.knownServiceTransfers = {}, transferState and transferState.requests or {}
    p3.nextTransferSeq = transferState and transferState.seq or 1
    for id, req in pairs(p3.knownServiceTransfers) do
        local seq = tonumber(id:match("^xfr_(%d+)_"))
        if seq and seq >= p3.nextTransferSeq then p3.nextTransferSeq = seq + 1 end
        if req.status == "queued" or (req.status == "partial" and req.moved < req.amount) then
            p3.pendingServiceTransfers[#p3.pendingServiceTransfers + 1] = req
        end
    end
    table.sort(p3.pendingServiceTransfers, function(a, b)
        local ai = tonumber(a.transferRequestId:match("^xfr_(%d+)_")) or 0
        local bi = tonumber(b.transferRequestId:match("^xfr_(%d+)_")) or 0
        if ai ~= bi then return ai < bi end
        return a.transferRequestId < b.transferRequestId
    end)
    p3.lastSummaryPublishAt = 0
    p3.lastBootstrapAt, p3.lastReservationExpiryAt = 0, nil
    p3.demandsPath = directory .. "../demands-" .. profile .. ".tsv"
    p3.reservationsPath = directory .. "../reservations-" .. profile .. ".tsv"
    rt.serviceLedgerError = nil
    p3.demandStore = p3Ops.loadServiceLedger(demandMod, p3.demandsPath, "外部需求账本")
    p3Ops.syncPlayerDemands(nil)
    -- Missing files otherwise look like a fresh profile and can issue the
    -- same external ID to a different request before the first reconciliation.
    local missingOwner = "待结算的订单或调拨缺少外部需求记录 · 补货已暂停"
    for _, rec in pairs(deliveries) do
        for _, id in ipairs(rec.demandIds or {}) do
            if p3Ops.missingExternalDemand(id) then rt.serviceLedgerError = rt.serviceLedgerError or missingOwner end
        end
    end
    for _, req in pairs(p3.knownServiceTransfers) do
        if req.status ~= "completed" and req.status ~= "failed" and p3Ops.missingExternalDemand(req.demandId) then
            rt.serviceLedgerError = rt.serviceLedgerError or missingOwner
        end
    end
    p3.reservationStore = p3Ops.loadServiceLedger(reservationMod, p3.reservationsPath, "库存预留账本")
    local missingReservation = "未完成的调拨缺少原预留记录 · 补货已暂停"
    for _, req in pairs(p3.knownServiceTransfers) do
        if req.reservationId and req.status ~= "completed" and req.status ~= "failed" and not p3Ops.transferReservation(req) then
            rt.serviceLedgerError = rt.serviceLedgerError or missingReservation
        end
    end
    for _, rec in pairs(deliveries) do
        local req = rec.transferRequestId and p3.knownServiceTransfers[rec.transferRequestId]
        if req and req.reservationId then
            if p3Ops.transferReservation(req) then
                p3.reservationStore.inFlight[req.reservationId] = true
            else
                rt.serviceLedgerError = rt.serviceLedgerError or missingReservation
            end
        end
    end
    if rt.serviceLedgerError then automation, blocked = false, rt.serviceLedgerError end
    -- A crash after the order was retired can leave a receipt behind. Legacy
    -- order keys may be reused, so retain only receipts still referenced.
    if demandMod and p3.demandStore and not (rt.journalError or rt.serviceLedgerError) then
        local pending = {}
        for _, record in pairs(deliveries) do
            if record.pendingAllocation then pending[p3Ops.productionReceiptId(record)] = true end
            local planned = journal.plannerTransferReceiptId(record)
            if planned then pending[planned] = true end
        end
        for id in pairs(p3.demandStore.receipts) do
            if (id:sub(1, 5) == "prod:" or id:sub(1, 5) == "plan:") and not pending[id] then
                demandMod.forgetReceipt(p3.demandStore, id)
            end
        end
        p3Ops.persistServiceMutation(p3Ops.persistDemandsIfDirty)
    end
    local modRef = p3Ops.getModRef()
    if serviceMod and svc then
        pcall(serviceMod.resetSession, svc, p3.sessionToken, modRef)
        pcall(serviceMod.setReady, svc, true, modRef)
        pcall(serviceMod.publishDiscovery, svc, modRef)
    elseif eventsMod and p3.eventBus then
        pcall(eventsMod.reset, p3.eventBus, p3.sessionToken, modRef)
    end
    p3Ops.emit(eventsMod and eventsMod.TOPICS.SYSTEM_SESSION_READY, {
        sessionToken = p3.sessionToken,
        profile = profile,
        apiVersion = serviceMod and serviceMod.API_VERSION or "1.0.0",
    }, { immediate = true })
end

function p3Ops.switchProfile(context, profile)
    if svc then svc.state = "transitioning" end
    if snapshotProfile then
        if sharedStorageMod and sharedStorageMod.reset then pcall(sharedStorageMod.reset) end
        if buildMod and buildMod.reset then pcall(buildMod.reset) end
    end
    rt.pendingBuild = nil
    if panel.isOpen() then closePanel(context) end
    rt.sessionGen = rt.sessionGen + 1
    cancelPreview()
    ui.candidateCache = nil
    rt.goalListVersion = rt.goalListVersion + 1
    snapshot, snapshotProfile, workforceSnapshot = nil, profile, nil
    rt.goalsPath = directory .. "../goals-" .. profile .. ".tsv"
    goals, goalList, rt.goalError = loadAllGoals(profile)
    goalRuntime = goalMod and goalMod.newRuntimeState()
        or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
    ui.goalCampId = context.currentCamp or "*"
    ui.goalMode = "batch"
    ui.goalItemId, ui.goalQuery, ui.goalCandPage = nil, "", 1
    ui.goalSearchDraft, ui.goalTargetDraft, ui.goalTargetError = nil, "10", nil
    ui.lastLiveSearchText = ""
    ui.activeExceptions, ui.selectedException, ui.reviewModalOpen, ui.inspectorOpen = {}, nil, false, false
    buildOps.resetState(context.currentCamp)
    rt.lastExpeditionError = nil
    rt.lastManualRefreshClock, rt.lastToggleClock, rt.lastWorkforceScanAt, rt.lastAutoScanAt = nil, nil, 0, 0
    rt.pendingImmediateRefresh, rt.justSubmittedOrder = false, false
    orderProgressTrack = {}
    stationCollectCooldown = {}
    stationCollectBlocked = {}
    selfHealLog = {}
    selfHealState = runtimeMod and runtimeMod.newSelfHealState() or {}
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
    if configMod then cfg = configMod.read(rt.configPath) end
    if workforce then
        detectedConflicts = workforce.detectConflicts(directory .. "../../")
    end
    local readOk, rawDeliv, readErr, transferState = pcall(journal.read, rt.journalPath)
    if not readOk then
        log("Task journal read failed: " .. tostring(rawDeliv))
        rawDeliv, readErr, transferState = nil, "任务记录无法读取 · 已暂停补货", nil
    end
    rt.journalError = readErr
    rt.pendingBuild = transferState and transferState.pendingBuild or nil
    deliveries = p3Ops.normalizeLoadedDeliveries(rawDeliv)
    blocked = rt.contextError or rt.journalError or rt.goalError or rt.servicePersistenceError or rt.serviceLedgerError
        or buildOps.pendingReason()
    for _, record in pairs(deliveries) do
        if record.kind == "T" then
            local transferBlock = rtOps.transferReviewBlock(record)
            blocked = blocked or transferBlock
        elseif record.manual then
            blocked = blocked or ("订单待核验 · " .. record.item)
        end
    end
    p3Ops.initForProfile(profile, transferState)
    buildOps.ensureHooks(context)
    if sharedStorageMod and sharedStorageMod.setEnabled then
        pcall(sharedStorageMod.setEnabled, cfg.sharedBaseStorage ~= false, context)
    end
end

function buildOps.readStock(context, shared)
    local homes = shared and sharedStorageMod.buildChestHomes() or nil
    local fresh = game.snapshot(context, { storageOnly = true, buildChestHomes = homes })
    if not fresh or fresh.incomplete then return nil end
    rtOps.rebuildAwaitingIndexes(fresh)
    -- A storage-only scan never reconciles production. Keep unresolved
    -- submissions locked, including their not-yet-debited ingredients.
    fresh.submissionHeldCamps = {}
    for _, rec in ipairs(journal.listOrders(deliveries)) do
        if rec.kind == "P" and rec.second and
            (not rec.seen or rec.manual or rec.pendingAllocation or rec.nativeEmptySince) then
            fresh.submissionHeldCamps[rec.second] = true
        end
    end
    return fresh
end

function buildOps.checkSpending(fresh, target, entry, shared)
    local en = cfg.language == "en-US"
    if not (fresh and fresh.campById and fresh.campById[target]) then
        return false, "snapshot_incomplete", en and "Base inventory is incomplete." or "据点库存不完整，未提交建造"
    end
    local floors = reservationMod.playerSafetyFloors(goalList)
    -- Native spending has no source selector. Recheck each possible source
    -- after staging too, since the transfer may have reduced its headroom.
    for _, camp in ipairs(fresh.camps) do
        if shared or camp.id == target then
            if fresh.submissionHeldCamps[camp.id] then
                return false, "stock_held", en and "Waiting for a production receipt." or "据点生产单尚未确认，暂缓备料。"
            end
            for item, qty in pairs(entry.materials or {}) do
                local bd = reservationMod.getStockBreakdown(p3.reservationStore, fresh, item, camp.id, floors)
                if journal.holdsStock(fresh, item, camp.id) or not bd.stockKnown or bd.available < math.min(bd.actual, qty) then
                    return false, "stock_held", (en and "Protected stock: " or "材料已预留或待核验：") .. item
                end
            end
        end
    end
    return true
end

-- The 1.1 server can acknowledge a shared chest link yet refuse to consume
-- from it (result 19). Use the same journaled, two-sided move as the planner.
-- A partial move stays in the real receiving chest. No synthetic refund, no
-- speculative build, and a later click measures only the remaining shortfall.
function buildOps.stage(context, fresh, target, entry, details)
    local en = cfg.language == "en-US"
    local ids, moves = {}, 0
    for id, d in pairs(details) do
        if d.toMove > 0 then ids[#ids+1] = id end
    end
    if #ids == 0 then return true end
    table.sort(ids)
    local function stop(code, reason)
        if moves > 0 then
            reason = reason .. (en and " Moved items remain at the base." or " 已调入的材料留在目标据点。")
        end
        return false, code, reason
    end
    for _, item in ipairs(ids) do
        local need = details[item].toMove
        while need > 0 do
            if blocked or rt.journalError or rt.pendingBuild or deliveries[false]
                or snapshotProfile ~= context.world .. "-" .. context.guild then
                return stop("blocked", blocked or (en and "Check pending orders." or "请先核验待处理订单。"))
            end
            -- Bound synchronous work for highly fragmented / modded chests.
            if moves >= 12 then
                return stop("staging_partial", en and "Many small stacks. Click again to continue." or "材料堆叠分散，请再次点击继续备料。")
            end
            local _, _, free = buildOps.freeStock(fresh, target)(item)
            local source, amount = nil, 0
            for _, camp in ipairs(fresh.camps) do
                local qty = free and free[camp.id] or 0
                if camp.id ~= target and qty > amount and not (fresh.submissionHeldCamps or {})[camp.id] then
                    source, amount = camp.id, qty
                end
            end
            local label = itemLabel(context, item)
            if not source then
                return stop("stock_held", (en and "No transferable stock: " or "其他据点无可调库存：") .. label)
            end
            local before = fresh.campById[target].stock[item] or 0
            local beforeSource, total = fresh.campById[source].stock[item], fresh.stock[item]
            local why, status = execute(context, fresh, {
                kind = "transfer", item = item, source = source, destination = target, amount = math.min(need, amount),
            })
            if status ~= "executed" and status ~= "executed_partial" then
                return stop("staging_stopped", label .. " · " .. tostring(why))
            end
            moves = moves + 1
            rt.planDirty = true
            local result = (fresh.campById[target].stock[item] or 0) - before
            fresh = buildOps.readStock(context, true)
            local camps = fresh and fresh.campById
            if not camps or fresh.incomplete or not camps[target] or not camps[source]
                or result <= 0 or result > need or fresh.stock[item] ~= total
                or (camps[target].stock[item] or 0) ~= before + result
                or (camps[source].stock[item] or 0) ~= beforeSource - result then
                return stop("snapshot_incomplete", en and "Recheck the two chests. Build not sent." or "请核对两端库存，未发送建造。")
            end
            need = need - result
        end
    end
    local safe, code, why = buildOps.checkSpending(fresh, target, entry, true)
    if not safe then return stop(code, why) end
    local ready = buildOps.checkMaterials(context, fresh, target, entry, false)
    if not ready then
        return stop("staging_changed", en and "Local stock changed." or "本地可用量已变化，请重新核对。")
    end
    log(("Build materials verified locally: buildId=%s moves=%d"):format(entry.buildId, moves))
    return true
end

-- Checks are explicit on player actions. The periodic cache cannot tell us
-- that a new chest exists, or that its lock/ownership just changed.
function buildOps.syncStorage(context, target, reason)
    if not sharedStorageMod then return false end
    local shared = cfg.sharedBaseStorage ~= false
    local status = shared and sharedStorageMod.reconcile(context, reason) or sharedStorageMod.getStatus()
    if not status then return false, nil, "storage_not_ready" end
    if status.cleanupPending then return false, status, "cleanup_pending" end
    if not shared then return false, status end
    if not status.enabled then return false, status, "storage_not_ready" end
    local others, err = status.campErrors or {}, status.lastError
    -- An unloaded unrelated base should not block a healthy destination.
    if others[target] then return false, status, others[target] end
    for _, issue in pairs(others) do if issue == err then err = nil; break end end
    if not err and (status.camps or 0) > 1 and sharedStorageMod.verifyCampLinks then
        local ok, why = sharedStorageMod.verifyCampLinks(context, target)
        if not ok then err = why or "links_unreadable" end
    end
    return not err, status, err
end

function buildOps.submit(context, targetCampId, entry, manual)
    local en = cfg.language == "en-US"
    if rt.pendingBuild or blocked or rt.journalError or not rt.journalPath or rt.refreshing then
        return false, "blocked", en and "Review pending orders first." or (blocked or "库存核验中，请稍后再试")
    end
    if not manual and not buildUi.buildHookReady then
        return false, "receipt_unavailable", en and "No receipt hook. Use manual placement." or "无法核验回执，请手动放置"
    end
    if not entry or not targetCampId then
        return false, "invalid_entry", en and "Refresh the building list." or "请刷新建筑目录和据点"
    end
    if not reservationMod or not p3.reservationStore or rt.serviceLedgerError then
        return false, "stock_held", en and "Reservations could not be verified." or "材料预留记录未核实。"
    end
    local v11 = buildMod.isPalworld11(context)
    if v11 and targetCampId ~= context.currentCamp then
        return false, "wrong_base", en and "Enter the selected base before building." or "请先进入所选据点，原版从当前据点扣料。"
    end
    local shared, status, storageErr = buildOps.syncStorage(context, targetCampId, manual and "manual_build" or "order_build")
    if storageErr then
        log(("Shared storage blocked build: buildId=%s err=%s"):format(tostring(entry.buildId), tostring(storageErr)))
        return false, "storage_unconfirmed", en
            and ("Storage links unconfirmed (" .. tostring(storageErr) .. ").")
            or ("仓储互通状态待核验（" .. tostring(storageErr) .. "）")
    end
    if manual and not (v11 and shared) then return true end
    local fresh = buildOps.readStock(context, shared)
    local safe, holdCode, holdMessage = buildOps.checkSpending(fresh, targetCampId, entry, shared)
    if not safe then return false, holdCode, holdMessage end
    if manual then
        -- This action only stages the materials. The player still chooses the
        -- site and confirms placement in the game's original build UI.
        if not buildOps.hasAuthority(context) then return false, "no_authority", en and "Host only." or "仅房主可调拨材料。" end
        local ready, details, missing = buildOps.checkMaterials(context, fresh, targetCampId, entry, true)
        if not ready then
            local m = missing[1]
            return false, "not_enough_materials", (en and "Short " or "还缺 ") .. itemLabel(context, m.itemId) .. " ×" .. m.shortage
        end
        return buildOps.stage(context, fresh, targetCampId, entry, details)
    end
    local okReq, code, msg, detail = buildMod.requestBuild(context, fresh, targetCampId, entry, function(tf)
        if rt.pendingBuild or blocked or snapshotProfile ~= context.world .. "-" .. context.guild then return false end
        rt.pendingBuild = { campId = targetCampId, buildId = entry.buildId, startedAt = os.time(),
            x = tf.Location.X, y = tf.Location.Y, z = tf.Location.Z }
        local saved, reason = pcall(saveJournal)
        if not saved then
            rt.pendingBuild = nil
            log("Build intent write failed: " .. tostring(reason))
            return false, en and "Journal write failed. No build sent." or "任务记录写入失败，未发送建造请求"
        end
        blocked, rt.planDirty = buildOps.pendingReason(), true
        return true
    end, {
        sharedStorageEnabled = shared,
        freeStock = buildOps.freeStock(fresh, targetCampId),
        prepareMaterials = v11 and shared and function(details)
            return buildOps.stage(context, fresh, targetCampId, entry, details)
        end or nil,
    })
    if okReq and code == "submitted" and rt.pendingBuild and v11 and buildMod.verifyPending then
        local expected = rt.pendingBuild
        local function verify()
            if rt.pendingBuild ~= expected or rt.journalError then return end
            local live = buildOps.liveContext()
            if live then
                local okV, err = pcall(buildMod.verifyPending, live)
                if not okV then log("Build verification error: " .. tostring(err)) end
            end
        end
        if rt.hookMode then
            for _, delay in ipairs({0.35, 1.5, 4.0, 12.0, 30.0}) do scheduleFrameTimer(delay, verify) end
        elseif type(ExecuteWithDelay) == "function" then
            pcall(ExecuteWithDelay, 1000, function() ExecuteInGameThread(verify) end)
        end
    end
    if not okReq and code == "not_enough_materials" then
        local keys = {}
        for mId in pairs(entry.materials or {}) do keys[#keys + 1] = mId end
        table.sort(keys)
        local tgtCampObj = fresh.campById and fresh.campById[targetCampId]
        local parts = {}
        for _, mId in ipairs(keys) do
            local req = entry.materials[mId]
            local lStk = (tgtCampObj and tgtCampObj.stock and tgtCampObj.stock[mId]) or 0
            local gStk = (fresh.stock and fresh.stock[mId]) or 0
            parts[#parts + 1] = ("%s=%s(L=%d,G=%d)"):format(tostring(mId), tostring(req), lStk, gStk)
        end
        local tfLoc = detail and detail.transform and detail.transform.Location
        local locStr = tfLoc and ("(%.0f,%.0f,%.0f)"):format(tfLoc.X, tfLoc.Y, tfLoc.Z) or "nil"
        local src = (detail and detail.nativeResult) and ("native:" .. tostring(detail.nativeResult.rawResult)) or "lua"
        local isV11 = nil
        if buildMod and type(buildMod.isPalworld11) == "function" then
            local okV11, v11 = pcall(buildMod.isPalworld11, context)
            if okV11 then isV11 = v11 == true end
        end
        log(("Build material diag: src=%s v11=%s buildId=%s curCamp=%s tgtCamp=%s shared=%s links=%s loc=%s mats=[%s]"):format(
            src, tostring(isV11), tostring(entry.buildId), tostring(context.currentCamp), tostring(targetCampId),
            tostring(shared), tostring(status and status.injectedLinks), locStr,
            #parts > 0 and table.concat(parts, ",") or "EMPTY"))
        if sharedStorageMod and type(sharedStorageMod.diagnoseCampMaterials) == "function" then
            local diagKey = tostring(entry.buildId) .. "@" .. tostring(targetCampId)
            local nowDiag = os.clock()
            rt.lastStorageDiagAt = rt.lastStorageDiagAt or {}
            if (nowDiag - (rt.lastStorageDiagAt[diagKey] or -999)) >= 30 then
                rt.lastStorageDiagAt[diagKey] = nowDiag
                local okDiag, diagStr = pcall(sharedStorageMod.diagnoseCampMaterials, context, targetCampId, keys)
                if okDiag and type(diagStr) == "string" then
                    log("Build storage diag: " .. diagStr)
                end
            end
        end
    end
    return okReq, code, msg, detail
end

-- Multiplayer clients can view replicated state and hand off placement to
-- the stock UI. They never open host ledgers or run host-only actions.
rtOps.guestActions = { toggle=true, escape=true, search=true, target=true, goalSearchItem=true, goalPickItem=true,
    liveSearch=true, spaceSearch=true, goalCycleSearchScope=true, goalCycleCamp=true, prevPage=true,
    nextPage=true, goalCandPrev=true, goalCandNext=true, manualBuild=true, toggleLanguage=true }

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
            cachedCtx, cachedReason = game.player(true)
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
        elseif ui.inspectorOpen then
            ui.inspectorOpen = false
        elseif ui.selectedException ~= nil then
            ui.selectedException = nil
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
        and not ((automation or next(modManagedPals) ~= nil or hasInFlightDelivery() or #p3.pendingServiceTransfers > 0) and action == "refresh") then
        return
    end

    local context, reason = getPlayer()
    if not context then
        if action ~= "refresh" then log(reason) end
        return
    end
    local profile = context.world .. "-" .. context.guild
    if context.serverGuest then
        if snapshotProfile then closePanel(context); return end
        if rt.guestProfile ~= profile then
            cancelPreview()
            snapshot, rt.guestProfile = nil, profile
            ui.goalItemId, ui.goalCampId, ui.candidateCache = nil, "*", nil
            buildOps.resetState()
            if action ~= "toggle" then closePanel(context); return end
            rt.online = nil
            if onlineMod then
                local opened, state = pcall(onlineMod.open, directory, context)
                if opened then rt.online = state end
            end
            log("Online client: native placement and explicit player requests")
        end
        if action == "guestOrder" or action == "guestTransfer" or action == "guestAcknowledge" or action == "guestCheck" then
            local client, en = rt.online, cfg.language == "en-US"
            if not client or not panel.isOpen() or not snapshot or not snapshot.displayOnly then return end
            local message, tone
            if action == "guestCheck" then
                if panel.isTextFocused(context) or isPreviewActive() then return end
                message, tone = onlineMod.check(client, context, en)
            elseif not fromMouse or type(step) ~= "table" then return
            elseif action == "guestAcknowledge" then
                message, tone = onlineMod.acknowledge(client, context, step.confirm == true, en)
            elseif step.itemId ~= ui.goalItemId or step.campId ~= ui.goalCampId or step.currentCamp ~= context.currentCamp then
                message, tone = en and "Base or selection changed. Reselect." or "据点或选择已改变，请重新选择。", "warn"
            else
                local raw = panel.readTargetText(context)
                if raw then ui.goalTargetDraft = raw end
                cancelPreview()
                if panel.clearTextFocus then panel.clearTextFocus(context) end
                message, tone = onlineMod.submit(client,context,action,ui.goalItemId,ui.goalCampId,raw,en)
            end
            if message then
                buildUi.feedbackText, buildUi.feedbackTone = message, tone
                buildUi.feedbackId, buildUi.feedbackCode, buildUi.feedbackKind = nil, nil, nil
                draw(context, nil, { readOnly=true })
                if tone == "good" then beginPreview(context,profile) end
            end
            return
        end
        if action == "manualRefresh" or action == "refresh" then
            if rt.online and rt.online.nextCheck and os.clock() >= rt.online.nextCheck then
                buildUi.feedbackText, buildUi.feedbackTone = onlineMod.check(rt.online,context,cfg.language == "en-US")
            end
            if panel.isOpen() and not panel.isTextFocused(context) then beginPreview(context, profile) end
            return
        end
        if action == "confirm" and panel.focusedInput(context) == "search" then action = "goalSearchItem" end
        if not rtOps.guestActions[action] then return end
        if action ~= "toggle" and not (snapshot and snapshot.displayOnly) then return end
    elseif action == "guestCheck" or action == "guestOrder" or action == "guestTransfer" or action == "guestAcknowledge" then
        return
    elseif profile ~= snapshotProfile then
        rt.guestProfile, rt.online = nil, nil
        p3Ops.switchProfile(context, profile)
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
        if not automation and not hasInFlightDelivery() and next(modManagedPals) == nil and #p3.pendingServiceTransfers == 0 then
            if isPreviewActive() then return end
            if not panel.isTextFocused(context) then beginPreview(context, profile) end
            return
        end
    end
    if not snapshot and panel.isOpen() and action ~= "refresh" then return end

    if not fromMouse and panel.isTextFocused(context) then
        if action ~= "toggle" and action ~= "close" and action ~= "confirm"
            and action ~= "escape" and action ~= "refresh" and action ~= "buildReceipt"
            and action ~= "spaceSearch" and action ~= "liveSearch" then
            return
        end
    end

    if not fromMouse and (ui.selectedException ~= nil or ui.reviewModalOpen or ui.inspectorOpen) then
        if action == "search" or action == "target" or action == "confirm"
            or action == "spaceSearch" or action == "liveSearch" then
            return
        end
    end

    if action == "spaceSearch" or action == "liveSearch" then
        if not snapshot or ui.selectedException ~= nil or ui.reviewModalOpen or ui.inspectorOpen then return end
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
        buildUi.feedbackText, buildUi.feedbackTone, buildUi.facilityChange = nil, nil, nil
        ui.goalCandPage = 1
        local cands = rtOps.findGoalCandidates(context, ui.goalQuery, 1)
        ui.goalItemId = cands[1] and cands[1].id
        draw(context, rt.cachedPlan, { forceSearchText = false, forceTargetText = false })
        return
    end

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

    local function upsertGoalAndStart(campId, item, batchQty)
        local isMaintain = (ui.goalMode == "maintain")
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
        local curStock = goalMod and goalMod.campStock(snapshot, campId, item)
            or ((snapshot and snapshot.stock and snapshot.stock[item]) or 0)
        local curPending = goalMod and goalMod.campPending(snapshot, campId, item)
            or ((snapshot and snapshot.pending and snapshot.pending[item]) or 0)
        local gid = goalMod and goalMod.makeId(campId, item) or (campId .. ":" .. item)
        local existing = nil
        for _, g in ipairs(goalList) do
            if g.id == gid then existing = g; break end
        end
        local baseStock, target, batchCount
        local resetArbitration, upsertOpts
        if isMaintain then
            target = batchQty
            resetArbitration = (not existing) or (existing.batchCount ~= nil) or (existing.target ~= target)
            upsertOpts = { enabled = true, hysteresisPct = cfg.goalHysteresisPct or 10, batchCount = false }
        else
            local continuesBatch = existing and existing.enabled ~= false and existing.batchCount ~= nil
                and existing.completed ~= true
                and not (goalRuntime and goalRuntime.met and goalRuntime.met[existing.id])
                and (existing.batchId ~= nil or curStock < existing.target)
            baseStock = continuesBatch and (existing.baseStock or curStock) or curStock
            target = math.min(1000000, baseStock + batchQty)
            batchCount = target - baseStock
            if batchCount < 1 then
                return false, cfg.language == "en-US"
                    and "Stock is already at the 1,000,000 cap."
                    or "当前库存已达上限（1000000），无法继续追加制造。"
            end
            resetArbitration = not continuesBatch or existing.target ~= target
            upsertOpts = {
                enabled = true, hysteresisPct = cfg.goalHysteresisPct or 10,
                baseStock = baseStock, batchCount = batchCount, completed = false, newBatch = not continuesBatch,
            }
        end
        local netNeeded = target - curStock - curPending
        if goalMod then
            local prevList = cloneGoalList(goalList)
            local okUp, entry = goalMod.upsert(goalList, campId, item, target, upsertOpts)
            if not okUp then return false, entry end
            if entry.batchId then netNeeded = entry.batchCount - (entry.deliveredQty or 0) - curPending end
            local okSave, errSave = pcall(persistGoalList, profile)
            if not okSave then
                goalList = prevList
                syncLegacyGoalsFromList()
                return false, tostring(errSave)
            end
            log(("Player goal saved: item=%s camp=%s value=%d mode=%s batch=%s"):format(
                item, campId, batchQty, isMaintain and "maintain" or "batch", entry.batchId or "-"))
            if goalRuntime and goalRuntime.met then goalRuntime.met[gid] = nil end
            if resetArbitration and goalRuntime.readySkips then goalRuntime.readySkips[gid] = nil end
            if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[gid] = nil end
            if goalRuntime and goalRuntime.lastExceptions then goalRuntime.lastExceptions[gid] = nil end
        else
            setLegacyTarget(profile, item, target)
        end
        ui.goalTargetDraft = tostring(batchQty)
        ui.goalTargetError = nil
        ui.selectedException = nil
        ui.reviewModalOpen = false
        ui.inspectorOpen = false
        if selfHealState then
            selfHealState.expSkipCount = 0
            selfHealState.expBackoffUntil = 0
            selfHealState.expSkipCountById = {}
            selfHealState.expBackoffUntilById = {}
        end
        if not blocked then
            automation = true
            rt.planDirty = true
            if netNeeded > 0 then
                local isHardBlocked = false
                if snapshot and not snapshot.incomplete then
                    local availMat = planner.materialStock(snapshot, goalList, { runtime = goalRuntime })
                    local st = rtOps.candidateStatus(item, availMat, netNeeded, campId, context.currentCamp)
                    if st == "blocked" then isHardBlocked = true end
                end
                if not isHardBlocked and not rt.pendingImmediateRefresh then
                    rt.pendingImmediateRefresh = true
                    if rt.hookMode then
                        local okDelay = scheduleFrameTimer(0.060, function()
                            rt.pendingImmediateRefresh = false
                            if automation and not blocked then runAction("refresh") end
                        end)
                        if not okDelay then rt.pendingImmediateRefresh = false end
                    else
                        local gen = rt.sessionGen
                        if type(ExecuteWithDelay) == "function" then
                            local okDelay = pcall(ExecuteWithDelay, 60, function()
                                if rt.sessionGen ~= gen then return end
                                rt.pendingImmediateRefresh = false
                                if automation and not blocked then schedule("refresh") end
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
    if action == "orderBuild" or action == "queueBuildMissingMaterials" or action == "manualBuild"
        or action == "cancelBuildSite" or action == "cycleFacilityMode" or action == "cycleFarmCrop" then
        local facility = action == "cycleFacilityMode" or action == "cycleFarmCrop"
        buildUi.facilityChange = nil
        buildUi.feedbackKind = facility and "facility" or "build"
        buildUi.feedbackId = type(step) == "table" and step.buildId or nil
        buildUi.feedbackCamp = not facility and buildOps.resolveTargetCamp(context, snapshot) or nil
        buildUi.feedbackCode = facility and "facility_error" or "build_error"
    end
    if action == "toggleLanguage" then
        local language = cfg.language == "en-US" and "zh-CN" or "en-US"
        if context.serverGuest then cfg.language = language else applyConfigKey("language", language) end
    elseif action == "toggleAutoExpedition" then
        applyConfigKey("experimentalAutoExpedition", not (cfg.experimentalAutoExpedition == true))
        if cfg.experimentalAutoExpedition == true then
            if selfHealState then
                selfHealState.expSkipCount = 0
                selfHealState.expBackoffUntil = 0
                selfHealState.expSkipCountById = {}
                selfHealState.expBackoffUntilById = {}
            end
            rt.lastPalDispatchNote = "远征自动已开启。缺料时尝试派遣，完成后将奖励送入本据点仓库。"
        else
            rt.lastPalDispatchNote = "远征自动派遣和领奖已关闭。"
        end
    elseif action == "goalCycleSearchScope" then
        local cur = ui.goalSearchScope
        local nextScope = (cur == "build") and "item" or ((cur == "item") and "all" or "build")
        ui.goalSearchScope = nextScope
        ui.goalCandPage = 1
        ui.goalTargetError = nil
        buildUi.feedbackText = nil
        buildUi.feedbackTone = nil
        if snapshot then
            if nextScope == "build" then buildOps.ensureCatalog(context, false) end
            local cands = rtOps.findGoalCandidates(context, ui.goalQuery, 1)
            ui.goalItemId = cands[1] and cands[1].id
        end
    elseif action == "reviewBuild" and rt.pendingBuild then
        buildUi.reviewing = rt.pendingBuild
    elseif action == "confirmBuildReview" and rt.pendingBuild and buildUi.reviewing == rt.pendingBuild then
        local en = cfg.language == "en-US"
        if buildOps.finishPending() then
            buildUi.feedbackText = en and "Hold cleared. No order sent." or "已解除待核验状态，未重新下单"
            buildUi.feedbackTone = "good"
            pcall(refresh, context, false, false, false)
        else
            buildUi.feedbackText = en and "Journal write failed." or "保存失败，仍需核验"
            buildUi.feedbackTone = "danger"
        end
    elseif action == "queueBuildMissingMaterials" and type(step) == "table" and step.buildId then
        local en = (cfg.language == "en-US")
        local entry = buildOps.findCatalogEntry(context, step.buildId)
        if not entry or not buildMod or not buildMod.checkMaterials then
            buildUi.feedbackText = en and "Building materials unavailable." or "建筑材料信息不可用。"
            buildUi.feedbackTone = "danger"
        elseif rt.goalError or blocked or rt.pendingBuild then
            buildUi.feedbackText = tostring(rt.goalError or blocked or buildOps.pendingReason())
            buildUi.feedbackTone = "danger"
        else
            -- Recompute before choosing quantities. Never schedule from a stale preview.
            refresh(context, false, false, false)
            local targetCampId = buildOps.resolveTargetCamp(context, snapshot)
            local sharedOn = false
            local okM, aff, det = pcall(function()
                local shared, _, issue = buildOps.syncStorage(context, targetCampId, "queue_materials")
                if issue then error(issue) end
                sharedOn = shared
                local fresh = assert(buildOps.readStock(context, shared))
                for id in pairs(entry.materials or {}) do
                    if journal.holdsStock(fresh, id, not shared and targetCampId or nil) then error("stock_held") end
                end
                return buildOps.checkMaterials(context, fresh, targetCampId, entry, shared)
            end)
            if not okM or not snapshot or snapshot.incomplete or blocked then
                buildUi.feedbackText = blocked or (en and "Inventory is not ready." or "库存尚未核实，未加入产线。")
                buildUi.feedbackTone = "warn"
            elseif aff == true then
                buildUi.feedbackText = en and "All materials are already in stock." or "材料已齐全，可直接一键自动建造。"
                buildUi.feedbackTone = "good"
            elseif okM and type(det) == "table" then
                local matIds = {}
                for matId, info in pairs(det) do
                    local shortQty = type(info) == "table" and (tonumber(info.shortage) or tonumber(info.missing) or 0) or 0
                    if shortQty > 0 then
                        matIds[#matIds + 1] = matId
                    end
                end
                table.sort(matIds)
                local queuedNames = {}
                -- A global shortage needs new output. A destination-only
                -- batch would incorrectly count old stock moved from B to A.
                local campScope = sharedOn and "*" or (targetCampId or normalizeGoalCampId())
                local savedMode, savedDraft = ui.goalMode, ui.goalTargetDraft
                local prevList = cloneGoalList(goalList)
                local touchedIds = {}
                local okLoop, loopErr = pcall(function()
                    local changedAny = false
                    for _, matId in ipairs(matIds) do
                        local normScope = goalMod and goalMod.normalizeCampId and goalMod.normalizeCampId(campScope) or campScope
                        local miss = math.max(1, math.ceil(tonumber(det[matId].shortage) or tonumber(det[matId].missing) or 0))
                        local avail = snapshot.recipeAvailability and snapshot.recipeAvailability[matId]
                        local hasRec = (avail and avail.unlocked) or (snapshot.recipesByOutput and snapshot.recipesByOutput[matId])
                        if hasRec and goalMod and goalMod.upsert then
                            local function lookup(scope)
                                for _, g in ipairs(goalList) do
                                    if goalMod.normalizeCampId(g.campId) == scope and g.itemId == matId then return g end
                                end
                            end
                            local existing = lookup(normScope)
                            if sharedOn then
                                local localGoal = lookup(targetCampId)
                                local globalFloor = existing and goalMod.isSustained(existing)
                                local localBatch = localGoal and not goalMod.isSustained(localGoal) and not localGoal.completed
                                if globalFloor or (localBatch and (not existing or existing.completed)) then
                                    -- Keep the same batch ID and its partial receipts. A local
                                    -- goal must cover the full local gap, including any floor.
                                    local d = det[matId]
                                    local floor = globalFloor and existing.enabled ~= false and existing.target or 0
                                    miss = math.max(miss, d.toMove, d.required - d.carried + floor - d.localStock)
                                    normScope, existing = targetCampId, localGoal
                                end
                            end
                            local targetGoalId = goalMod.makeId(normScope, matId)
                            local curStock = normScope == "*" and det[matId].guildStock or det[matId].localStock
                            if existing and goalMod.isSustained(existing) then
                                error((en and "Maintain target protected: " or "已有保底目标，请另行补充：") .. itemLabel(context, matId), 0)
                            elseif existing and existing.completed ~= true then
                                local base = tonumber(existing.baseStock) or curStock
                                local delivered = existing.batchId and (tonumber(existing.deliveredQty) or 0)
                                    or math.max(0, curStock - base)
                                local neededBatch = math.max(tonumber(existing.batchCount) or 0, delivered + miss)
                                local clampedTarget = math.min(1000000, base + neededBatch)
                                local clampedBatch = math.max(1, clampedTarget - base)
                                local okU = goalMod.upsert(goalList, normScope, matId, clampedTarget, {
                                    priority = existing.priority,
                                    enabled = true,
                                    baseStock = base,
                                    batchCount = clampedBatch,
                                })
                                if okU then
                                    queuedNames[#queuedNames + 1] = ("%s×%d"):format(itemLabel(context, matId), clampedBatch)
                                    touchedIds[#touchedIds + 1] = targetGoalId
                                    changedAny = true
                                end
                            else
                                local clampedTarget = math.min(1000000, curStock + miss)
                                local clampedBatch = clampedTarget - curStock
                                if clampedBatch >= 1 then
                                    local okU = goalMod.upsert(goalList, normScope, matId, clampedTarget, {
                                        enabled = true,
                                        baseStock = curStock,
                                        batchCount = clampedBatch,
                                        newBatch = true,
                                    })
                                    if okU then
                                        queuedNames[#queuedNames + 1] = ("%s×%d"):format(itemLabel(context, matId), clampedBatch)
                                        touchedIds[#touchedIds + 1] = targetGoalId
                                        changedAny = true
                                    end
                                end
                            end
                        end
                    end
                    if changedAny then
                        persistGoalList(profile)
                        for _, gid in ipairs(touchedIds) do
                            if goalRuntime and goalRuntime.met then goalRuntime.met[gid] = nil end
                            if goalRuntime and goalRuntime.readySkips then goalRuntime.readySkips[gid] = nil end
                            if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[gid] = nil end
                            if goalRuntime and goalRuntime.lastExceptions then goalRuntime.lastExceptions[gid] = nil end
                        end
                        if not blocked then automation = true end
                        rt.planDirty = true
                        refresh(context, false, false, false)
                    end
                end)
                ui.goalMode, ui.goalTargetDraft = savedMode, savedDraft
                if not okLoop then
                    goalList = prevList
                    syncLegacyGoalsFromList()
                    buildUi.feedbackText = (en and "Queue failed: " or "加入缺料产线失败：") .. tostring(loopErr)
                    buildUi.feedbackTone = "danger"
                elseif #queuedNames > 0 then
                    buildUi.feedbackText = (en and "Queued missing materials: " or "已将缺料加入产线：")
                        .. table.concat(queuedNames, "、")
                    buildUi.feedbackTone = "good"
                else
                    buildUi.feedbackText = en and "No craftable missing materials found." or "缺少的均为采集原材料，暂无可自动排产配方。"
                    buildUi.feedbackTone = "warn"
                end
            end
        end
    elseif action == "orderBuild" and type(step) == "table" and step.buildId then
        local en = (cfg.language == "en-US")
        if not buildMod or not buildMod.requestBuild then
            buildUi.feedbackText = en and "Build module unavailable." or "建造模块未加载。"
            buildUi.feedbackTone = "danger"
        else
            buildOps.ensureHooks(context)
            local entry = buildOps.findCatalogEntry(context, step.buildId)
            local targetCampId = buildOps.resolveTargetCamp(context, snapshot)
            local prev = buildUi.lastRejected
            if prev and prev.id == step.buildId and prev.camp == targetCampId and os.clock() < prev.untilAt then return end
            buildUi.submitting = true
            local okCall, okReq, code, msg, detail = pcall(buildOps.submit, context, targetCampId, entry)
            buildUi.submitting = nil
            buildUi.feedbackCode = okCall and code or "build_error"
            if okCall and not okReq and (code == "not_enough_materials" or code == "stock_held") then
                buildUi.lastRejected = { id = step.buildId, camp = targetCampId, untilAt = os.clock() + 0.8 }
            end
            if en and detail and detail.nativeResult then msg = detail.nativeResult.en end
            if okCall and not okReq and detail and detail.missing and detail.missing[1] then
                local miss = detail.missing[1]
                msg = (code == "stock_held" and (en and "Reserved stock · Short " or "已扣除预留 · 还缺 ")
                    or (en and "Short " or "还缺 ")) .. itemLabel(context, miss.itemId) .. " ×" .. miss.shortage
            end
            if not okCall then
                buildUi.feedbackText = (en and "Build error: " or "建造异常：") .. tostring(okReq)
                buildUi.feedbackTone = "danger"
                log("Build order error: " .. tostring(okReq))
            elseif okReq and code == "submitted" then
                buildUi.feedbackText = en and "Waiting for confirmation." or "已提交，等待原版确认"
                buildUi.feedbackTone = "warn"
            elseif okReq then
                buildUi.feedbackText = tostring(msg or (en and "Build order submitted." or "建造请求已提交。"))
                buildUi.feedbackTone = "good"
                log(("Build order submitted: buildId=%s camp=%s code=%s"):format(
                    tostring(step.buildId), tostring(targetCampId), tostring(code)))
                rt.justSubmittedOrder = true
                pcall(refresh, context, false, false, false)
                if automation and not blocked and cfg.palAutoDispatch ~= false and snapshot and not snapshot.incomplete then
                    pcall(runPalAutoDispatch, context, snapshot, true)
                end
            else
                buildUi.feedbackText = tostring(msg or (en and ("Build rejected: " .. tostring(code)) or ("无法建造：" .. tostring(code))))
                buildUi.feedbackTone = (code == "not_enough_materials" or code == "no_open_space" or code == "terrain_unloaded") and "warn" or "danger"
                log(("Build order declined: buildId=%s camp=%s code=%s reason=%s"):format(
                    tostring(step.buildId), tostring(targetCampId), tostring(code), tostring(msg)))
            end
        end
    elseif action == "manualBuild" and type(step) == "table" and step.buildId and not rt.pendingBuild then
        local en = (cfg.language == "en-US")
        local entry = buildOps.findCatalogEntry(context, step.buildId)
        if context.serverGuest and (not context.currentCamp or (ui.goalCampId ~= "*" and ui.goalCampId ~= context.currentCamp)
            or buildOps.parseBuildId(ui.goalItemId) ~= step.buildId) then
            buildUi.feedbackText = en and "Enter the selected base before placing." or "请先进入所选据点再手动摆放。"
            buildUi.feedbackTone = "warn"
        elseif not entry or not buildMod or not buildMod.startManualPlacement then
            buildUi.feedbackText = en and "Refresh the building list." or "请先刷新建筑目录。"
            buildUi.feedbackTone = "warn"
        elseif entry.unlocked ~= true then
            buildUi.feedbackText = en and "Building is not unlocked in Tech Tree." or "该建筑尚未在科技树解锁。"
            buildUi.feedbackTone = "warn"
        else
            local prepared = true
            if not context.serverGuest and cfg.sharedBaseStorage ~= false and sharedStorageMod and buildOps.hasAuthority(context) then
                buildOps.ensureHooks(context)
                local target = buildOps.resolveTargetCamp(context, snapshot)
                local ok, ready, code, why = pcall(buildOps.submit, context, target, entry, true)
                prepared = ok and ready
                if not prepared then
                    buildUi.feedbackCode = ok and code or "build_error"
                    buildUi.feedbackText = ok and why or (en and "Cannot verify materials." or "材料核验失败，未启动摆放。")
                    buildUi.feedbackTone = code == "not_enough_materials" and "warn" or "danger"
                    if not ok then log("Manual preparation failed: " .. tostring(ready)) end
                end
            end
            if prepared then
                buildUi.feedbackText, buildUi.feedbackTone = nil, nil
                rt.lastToggleClock = nil
                closePanel(context)
                local okCall, okStart, code, msg = pcall(buildMod.startManualPlacement, context, step.buildId)
                if not okCall or not okStart then
                    buildUi.feedbackText = en and "Cannot start manual placement." or "无法启动手动摆放，请检查建造状态。"
                    buildUi.feedbackTone = "danger"
                    buildUi.feedbackCode = okCall and code or "start_failed"
                    log(("Manual placement failed buildId=%s: %s"):format(
                        tostring(step.buildId), tostring(okCall and (msg or code) or okStart)))
                    if snapshot then draw(context, rt.cachedPlan, { readOnly = true }) end
                end
                return
            end
        end
    elseif action == "cancelBuildSite" and type(step) == "table" and step.id then
        local en = (cfg.language == "en-US")
        if buildMod and buildMod.cancelBuild then
            local targetSite = nil
            for _, s in ipairs((snapshot and snapshot.buildSites) or {}) do
                if s.id == step.id then targetSite = s; break end
            end
            local okCall, okCan, code, msg = pcall(buildMod.cancelBuild, context, step.id, targetSite and targetSite.instanceGuid or nil)
            if okCall and okCan then
                buildUi.feedbackText = tostring(msg or (en and "Build site canceled." or "已提交取消建造请求"))
                buildUi.feedbackTone = "good"
                pcall(refresh, context, false, false, false)
            else
                buildUi.feedbackText = tostring(okCall and (msg or code) or okCan)
                buildUi.feedbackTone = "danger"
            end
        end
    elseif (action == "cycleFacilityMode" or action == "cycleFarmCrop") and type(step) == "table" and step.id then
        local en = cfg.language == "en-US"
        local kind = action == "cycleFarmCrop" and "farm" or "multi_product"
        local g
        for _, row in ipairs((snapshot and snapshot.gatherers) or {}) do
            if row.id == step.id and row.kind == kind then g = row; break end
        end
        local opt = g and dashboard.facilityOptions(g)
        if not opt or snapshot.incomplete or blocked or not buildOps.hasAuthority(context) then
            buildUi.feedbackText = blocked or (en and "Facility unavailable. Refresh as host." or "设施未就绪，请由房主刷新后重试。")
            buildUi.feedbackTone = "warn"
        elseif p2.externalOccupied[g.id] or (g.camp ~= context.currentCamp and not isRemoteDispatchEnabled()) then
            buildUi.feedbackText = en and "Facility occupied or out of range." or "设施已被占用或不在操作范围内。"
            buildUi.feedbackTone = "warn"
        else
            local done, status = rtOps.switchFacility(context, g, opt, true)
            if not done then
                buildUi.feedbackText, buildUi.feedbackTone = status, "danger"
            elseif status == "pending" then
                buildUi.feedbackText = en and "Waiting for facility confirmation." or "已提交切换，等待原版确认。"
                buildUi.feedbackTone, buildUi.feedbackCode = "warn", "facility_pending"
            else
                local label = opt.label or itemLabel(context, opt.itemId or opt.productItem or opt.productId or opt.cropId)
                buildUi.feedbackText = (en and "Switched to " or "已切换为 ") .. label
                buildUi.feedbackTone = "good"
                pcall(refresh, context, false, false, false)
            end
        end
    elseif action == "runExpeditionNow" then
        if buildUi.feedbackTone == "good" then buildUi.feedbackText, buildUi.feedbackTone = nil, nil end
        refresh(context, false, false, false, true)
    elseif action == "togglePalAutoDispatch" then
        local nextVal = not (cfg.palAutoDispatch ~= false)
        applyConfigKey("palAutoDispatch", nextVal)
        if not nextVal then
            releaseAllModManagedPals(context, "toggled_off")
        else
            rt.lastPalDispatchNote = nil
        end
    elseif action == "toggleInspector" then
        if panel.clearTextFocus then panel.clearTextFocus(context) end
        ui.inspectorOpen = not ui.inspectorOpen
        if ui.inspectorOpen then
            ui.selectedException = nil
            ui.reviewModalOpen = false
        end
    elseif action == "closeInspector" then
        ui.inspectorOpen = false
    elseif action == "inspectException" and type(step) == "table" then
        local exc = ui.activeExceptions and ui.activeExceptions[step.index]
        if exc then
            if panel.clearTextFocus then panel.clearTextFocus(context) end
            ui.inspectorOpen = false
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
    elseif action == "retryException" and ui.selectedException and ui.selectedException.expeditionIssue then
        local issue = ui.selectedException.expeditionIssue
        ui.selectedException = nil
        if issue == rt.expeditionIssue and issue.other then
            refresh(context, false, false, false, issue)
        else
            if issue == rt.expeditionIssue then rt.expeditionIssue, rt.lastExpeditionError = nil, nil end
            refresh(context, false, false, false)
        end
    elseif action == "retryException" and ui.selectedException and ui.selectedException.isBuildAlert then
        ui.selectedException, buildUi.feedbackText, buildUi.feedbackTone = nil, nil, nil
        buildUi.catalogAt, buildUi.lastRejected = nil, nil
        refresh(context, false, false, false)
    elseif action == "retryException" then
        ui.selectedException = nil
        ui.reviewModalOpen = false
        ui.inspectorOpen = false
        rt.lastExpeditionError, rt.expeditionIssue = nil, nil
        rejected = {}
        orderProgressTrack = {}
        stationCollectCooldown = {}
        stationCollectBlocked = {}
        selfHealState = runtimeMod and runtimeMod.newSelfHealState() or {}
        if workforceOptState then
            workforceOptState.stationFailCount = {}
            workforceOptState.stationFailUntil = {}
            workforceOptState.expeditionAt = {}
        end
        if goalRuntime then
            goalRuntime.failures = {}
            goalRuntime.goalDiagnostics = {}
            goalRuntime.stallDiagnostics = {}
            goalRuntime.stallDiagnosticsByCamp, goalRuntime.stallDiagnosticsByOrder = {}, {}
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
        ui.inspectorOpen = false
        ui.reviewOrderId = nil
        ui.reviewModalOpen = true
    elseif action == "selectReviewOrder" and type(step) == "table" and ui.reviewModalOpen then
        ui.reviewOrderId = step.orderId
    elseif action == "closeReviewModal" then
        ui.reviewModalOpen, ui.reviewOrderId = false, nil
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
        buildUi.feedbackText, buildUi.feedbackTone = nil, nil
    elseif action == "goalToggleMode" then
        ui.goalMode = (ui.goalMode == "maintain") and "batch" or "maintain"
        ui.goalTargetError = nil
    elseif action == "goalSearchItem" then
        local text = panel.readSearchText(context) or ""
        ui.lastLiveSearchText = text
        ui.goalQuery = text:match("^%s*(.-)%s*$")
        ui.goalCandPage = 1
        ui.goalSearchDraft = nil
        buildUi.feedbackText = nil
        buildUi.feedbackTone = nil
        local cands = snapshot and rtOps.findGoalCandidates(context, ui.goalQuery, 1) or {}
        ui.goalItemId = cands[1] and cands[1].id
        ui.goalTargetError = nil
    elseif action == "goalPickItem" and type(step) == "table" and step.id then
        ui.goalItemId = step.id
        ui.goalTargetError = nil
        buildUi.feedbackText = nil
        buildUi.feedbackTone = nil
    elseif action == "goalAddAndStart" then
        if rt.goalError then
            ui.goalTargetError = rt.goalError
        elseif buildOps.parseBuildId(ui.goalItemId) then
            buildUi.feedbackText = (cfg.language == "en-US")
                and "Click Auto Build or Place to construct this building."
                or "已选中建筑，请点击【一键自动建造】或【手动摆放】。"
            buildUi.feedbackTone = "warn"
        else
            local item = ui.goalItemId
            if not item and snapshot then
                local cands = rtOps.findGoalCandidates(context, ui.goalQuery, ui.goalCandPage)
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
                local okUp, errUp = upsertGoalAndStart(campId, item, batchQty)
                if okUp then
                    forceTargetText = true
                else
                    ui.goalTargetError = errUp
                end
            end
        end
    elseif action == "goalCyclePriority" and type(step) == "table" and step.id
        and panel.isOpen() and goalMod and not rt.goalError then
        local goal, previousPriority = goalMod.cyclePriority(goalList, step.id)
        if goal then
            local okSave, errSave = pcall(persistGoalList, profile, true)
            if not okSave then goal.priority = previousPriority end
            ui.goalTargetError = not okSave and tostring(errSave) or nil
        end
    elseif action == "goalToggle" and type(step) == "table" and step.id and goalMod then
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
                if not isCompletedBatch and goalRuntime and goalRuntime.met then goalRuntime.met[step.id] = nil end
                if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[step.id] = nil end
                if goalRuntime.readySkips then goalRuntime.readySkips[step.id] = nil end
            end
        end
    elseif action == "goalRemove" and type(step) == "table" and step.id and goalMod then
        local removedGoal = nil
        for _, g in ipairs(goalList) do
            if g.id == step.id then
                removedGoal = {
                    id = g.id, campId = g.campId, itemId = g.itemId,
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
    if (action == "acknowledge" or action == "acknowledgeAndResume") and not rt.journalError and not rt.contextError
        and not rt.serviceLedgerError and not rt.servicePersistenceError then
        local selectedId = ui.reviewModalOpen and type(step) == "table" and step.orderId
        if not selectedId then
            local single, count
            count = 0
            for _, record in pairs(deliveries) do
                if record.manual or record.kind == "T" then
                    count = count + 1
                    if not record.transferRequestId and not journal.plannerTransferReceiptId(record) then single = record.orderId end
                end
            end
            -- Retain the old keyboard shortcut only when its exact target is unambiguous.
            if count == 1 then selectedId = single end
        end
        local nextDeliveries, removed, reviewed = journal.wrapRecords({}), false, nil
        local otherReview
        for key, record in pairs(deliveries) do
            local pending = record.manual or record.kind == "T"
            if pending and type(selectedId) == "string" and record.orderId == selectedId
                and not record.transferRequestId and not record.pendingAllocation and not journal.plannerTransferReceiptId(record) then
                removed, reviewed = true, record
            else
                nextDeliveries[key] = record
                if pending then otherReview = otherReview or ("订单或调拨待核验 · " .. record.item) end
            end
        end
        if removed then
            local nativeEnded = reviewed.reasonCode == "native_order_ended"
            local pauseLinked = nativeEnded or journal.isLinkedPlannerTransfer(reviewed)
            if pauseLinked and rtOps.nativeAckBlocked() then
                rt.lastTickMessage = "目标配置不可用，原订单仍保留"
                return
            end
            if automation then
                automation = false
                rt.lastTickMessage = nil
                releaseAllModManagedPals(context, "acknowledge_pause")
            end
            if pauseLinked then
                -- Clearing uncertainty is not permission to replace the batch.
                local linked = {}
                for _, id in ipairs(reviewed.demandIds or {}) do linked[id] = true end
                local legacy = next(linked) == nil
                local oldGoals, paused = cloneGoalList(goalList), false
                for _, g in ipairs(goalList) do
                    -- The station can be making an intermediate item at another base.
                    local related = linked[goalMod.playerDemandId(g)]
                        or (legacy and g.campId == reviewed.second and g.itemId == reviewed.item)
                    if related and g.batchCount ~= nil and g.enabled ~= false and g.completed ~= true then
                        g.enabled, paused = false, true
                    end
                end
                if paused then
                    local okPause, pauseError = pcall(persistGoalList, profile)
                    if not okPause then
                        goalList = oldGoals
                        syncLegacyGoalsFromList()
                        rt.lastTickMessage = "未能保存目标暂停，原订单仍保留"
                        log("Failed to pause goal before retiring an ended native order: " .. tostring(pauseError))
                        return
                    end
                end
                if not p3Ops.pauseLinkedBatches(linked) then
                    rt.lastTickMessage = "未能保存关联需求暂停，原订单仍保留"
                    return
                end
                rt.lastTickMessage = nativeEnded and "原版订单已结束，关联的单次制造目标保持暂停"
                    or "调拨已核验，关联的单次需求保持暂停"
            end
            local prevDeliveries = deliveries
            deliveries = nextDeliveries
            local okSave, errSave = pcall(saveJournal)
            if not okSave then
                deliveries = prevDeliveries
                blocked = rt.journalError or blocked
                log("Failed to persist acknowledged journal: " .. tostring(errSave))
            else
                blocked = rt.journalError or rt.goalError or otherReview or buildOps.pendingReason()
                ui.reviewModalOpen, ui.reviewOrderId = otherReview ~= nil, nil
                ui.selectedException = nil
                selfHealState.stationMissingLogged = {}
                rt.planDirty = true
                log("Player acknowledged unresolved record: " .. selectedId)
                if action == "acknowledgeAndResume" and not blocked and not pauseLinked then
                    automation = true
                    rejected = {}
                    rt.lastTickMessage = "等待下一次库存读取"
                end
            end
        end
    end

    if panel.isOpen() and (
        action == "goalCycleCamp" or action == "goalToggleMode" or action == "goalPickItem"
        or action == "goalAddAndStart" or action == "goalCyclePriority" or action == "goalToggle" or action == "goalRemove"
        or action == "goalSearchItem" or action == "acknowledge" or action == "acknowledgeAndResume"
        or action == "goalCandPrev" or action == "goalCandNext"
        or action == "inspectException" or action == "closeExceptionDetail"
        or action == "reviewOrders" or action == "selectReviewOrder" or action == "closeReviewModal" or action == "escape"
        or action == "toggleInspector" or action == "closeInspector"
        or action == "togglePalAutoDispatch" or action == "toggleAutoExpedition" or action == "runExpeditionNow"
        or action == "goalCycleSearchScope" or action == "queueBuildMissingMaterials"
        or action == "orderBuild" or action == "cancelBuildSite" or action == "reviewBuild" or action == "confirmBuildReview"
        or action == "cycleFacilityMode" or action == "cycleFarmCrop"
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
        and not hasInFlightDelivery() and #p3.pendingServiceTransfers == 0 and panel.isTextFocused(context) then
        return
    end

    if not snapshot or action == "inspect" or action == "refresh" or action == "buildReceipt"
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
        local activeGoals, planOpts, effectiveGoals = planningInputs(snapshot)
        local activeRej, nextExpiry = activeRejections(now, context.currentCamp)
        local onlyCamp
        if not isRemoteDispatchEnabled() then onlyCamp = context.currentCamp end
        if goalMod and #effectiveGoals > 0 and planner.nextForGoals then
            goalRuntime.goalDiagnostics = {}
            planOpts.goalDiagnostics = goalRuntime.goalDiagnostics
            plan, why = planner.nextForGoals(snapshot, effectiveGoals, activeRej, onlyCamp, planOpts)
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
        ui.lastDiagnostic = blocked and { code = "recovery", message = blocked } or why
        updatePlan(context, plan, why)
    else
        plan, why = rt.cachedPlan, rt.cachedWhy
        ui.lastDiagnostic = blocked and { code = "recovery", message = blocked } or why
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
    local gen = rt.sessionGen
    local okDispatch, dispatchErr = pcall(ExecuteInGameThread, function()
        if rt.sessionGen == gen then runAction(action, step, isScan) end
    end)
    if not okDispatch then
        if isScan then rt.refreshing = false end
        if action == "previewSlice" then cancelPreview(step) end
        log("ExecuteInGameThread failed (" .. tostring(action) .. "): " .. tostring(dispatchErr))
    end
end

if serviceMod then
    svc = serviceMod.new({
        sessionToken = p3.sessionToken,
        initialState = "transitioning",
        modRef = p3Ops.getModRef(),
        nowFn = function() return os.time() end,
        log = log,
        getDemandStore = function() return p3.demandStore end,
        getReservationStore = function() return p3.reservationStore end,
        getEventBus = function() return p3.eventBus end,
        getSnapshot = function() return snapshot end,
        getWorkforce = function() return workforceSnapshot end,
        getTelemetry = function() return p2 and p2.telemetry or nil end,
        getPlanOptions = function(snap)
            local _, opts = planningInputs(snap)
            opts.getThroughputFn = function(stId, recId, itemId)
                return dashboard.getThroughput(p2.telemetry, stId, recId, itemId)
            end
            return opts
        end,
        getDeliveries = function() return deliveries end,
        getTransferRequests = function() return p3.knownServiceTransfers end,
        mutationBlock = function() return rt.serviceLedgerError or rt.servicePersistenceError or rt.journalError end,
        getPlayerGoals = function() return goalList end,
        onDemandMutated = function()
            rt.planDirty = true
            p2.etaCache = {}
            return p3Ops.persistServiceMutation(p3Ops.persistDemandsIfDirty)
        end,
        onReservationMutated = function()
            rt.planDirty = true
            p2.etaCache = {}
            return p3Ops.persistServiceMutation(p3Ops.persistReservationsIfDirty)
        end,
        enqueueTransfer = function(req)
            if not rt.journalPath or rt.journalError then
                return nil, "persistence_failed", "transfer journal is unavailable"
            end
            local recordCount = 0
            for _ in pairs(p3.knownServiceTransfers) do recordCount = recordCount + 1 end
            if recordCount >= 1024 then return nil, "transfer_ledger_full", "transfer ledger is full; no request accepted" end
            local transferId = "xfr_" .. tostring(p3.nextTransferSeq) .. "_" .. tostring(req.sourceMod or "ext")
            p3.nextTransferSeq = p3.nextTransferSeq + 1
            req.transferRequestId, req.status, req.moved = transferId, "queued", 0
            p3.knownServiceTransfers[transferId] = req
            if not pcall(saveJournal) then
                p3.knownServiceTransfers[transferId] = nil
                return nil, "persistence_failed", "transfer was not confirmed on disk"
            end
            p3.pendingServiceTransfers[#p3.pendingServiceTransfers + 1] = req
            return { transferRequestId = transferId, status = "queued" }
        end,
        evaluateAbstractSim = function(campId, availState, meta)
            if not runtimeMod or not p3.abstractSimReg then return nil end
            local res = runtimeMod.evaluateAbstractSim(p3.abstractSimReg, campId, availState, meta)
            return res
        end,
    })
    local facade = serviceMod.createFacade(svc)
    if facade then
        facade.registerAbstractSimHook = function(a, b, c)
            local name, fn = (a == facade or a == svc) and b or a, (a == facade or a == svc) and c or b
            if not runtimeMod or not p3.abstractSimReg then return false, "unavailable" end
            return runtimeMod.registerAbstractSimHook(p3.abstractSimReg, name, fn)
        end
        facade.unregisterAbstractSimHook = function(a, b)
            local name = (a == facade or a == svc) and b or a
            if not runtimeMod or not p3.abstractSimReg then return false end
            return runtimeMod.unregisterAbstractSimHook(p3.abstractSimReg, name)
        end
        _G.PalIndustrialService = facade
    end
    local modRef = p3Ops.getModRef()
    pcall(serviceMod.publishDiscovery, svc, modRef)
end

local function onHudTickImpl(hudParam)
    local nowClk = os.clock()
    drainFrameTimers(nowClk)

    if not input then return end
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

    local inGrace = input.inTransitionGrace(nowClk)
    if not inGrace then
        local modRef = p3Ops.getModRef()
        local nowSec = os.time()
        if snapshotProfile == nil and (nowClk - (p3.lastBootstrapAt or 0)) >= 2.0 then
            p3.lastBootstrapAt = nowClk
            local okP, ctx = pcall(game.player)
            if okP and ctx and ctx.world and ctx.guild then
                local prof = ctx.world .. "-" .. ctx.guild
                if prof ~= snapshotProfile then
                    local switched, err = pcall(p3Ops.switchProfile, ctx, prof)
                    if not switched then
                        rt.serviceLedgerError = rt.serviceLedgerError or "档案初始化未完成 · 补货已暂停"
                        automation, blocked = false, rt.serviceLedgerError
                        log("Profile initialization failed: " .. tostring(err))
                    end
                end
            end
        end
        p3Ops.expireReservations(nowSec)
        if serviceMod and svc then
            if svc.state == "transitioning" and snapshotProfile ~= nil and not rt.serviceLedgerError then
                pcall(serviceMod.setReady, svc, true, modRef)
                p3Ops.emit(eventsMod and eventsMod.TOPICS.SYSTEM_SESSION_READY, {
                    sessionToken = p3.sessionToken,
                    apiVersion = serviceMod.API_VERSION,
                }, { now = nowSec })
            end
            pcall(serviceMod.pumpRpc, svc, modRef, nowSec)
            pcall(serviceMod.pumpMutations, svc, 8)
        end
        if eventsMod and p3.eventBus then
            pcall(eventsMod.flush, p3.eventBus, modRef, nowSec)
        end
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

        if snapshot ~= nil and not ui.selectedException and not ui.reviewModalOpen and not ui.inspectorOpen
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

    if not inGrace and (nowClk - input.lastBgCheckAt) >= 1.0 then
        input.lastBgCheckAt = nowClk
        if isOpen and rt.online and rt.online.nextCheck and nowClk >= rt.online.nextCheck then
            runAction("guestCheck")
            return
        end
        if sharedStorageMod and sharedStorageMod.tick and snapshotProfile ~= nil then
            local okDue, due = pcall(sharedStorageMod.isTickDue, nowClk)
            local liveCtx = (not okDue or due or not buildUi.sharedHooksReady) and buildOps.liveContext()
            if liveCtx then
                buildOps.ensureHooks(liveCtx, true)
                pcall(sharedStorageMod.tick, liveCtx, nowClk)
            end
        end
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
    if input then input.tickContext.pc = nil end
    rt.inTick = false
    if ok then
        rt.hookErrorCount = 0
    else
        rt.hookErrorCount = rt.hookErrorCount + 1
        log("TickWorldHUDs hook error: " .. tostring(err))
        if rt.hookErrorCount >= 10 then
            rt.hookDisabled = true
            if rt.timers then rt.timers:clear() end
            pcall(closePanel, nil, { skipDeferred = true })
            log("TickWorldHUDs hook self-disabled after 10 consecutive errors (input released)")
        end
    end
end

local function installLegacyBindings()
    if Key.LEFT_MOUSE_BUTTON then
        RegisterKeyBind(Key.LEFT_MOUSE_BUTTON, function()
            if panel.isOpen() then schedule("click") end
        end)
    end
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
    LoopAsync(8000, function()
        if rt.online and rt.online.nextCheck and os.clock() >= rt.online.nextCheck and panel.isOpen() then
            schedule("guestCheck")
            return false
        end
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
    if svc then svc.state = "transitioning" end
    -- Never flush a rejected or unreadable ledger on world exit. Verified
    -- transaction intents were already written before the physical request.
    if snapshotProfile and not (rt.contextError or rt.servicePersistenceError or rt.serviceLedgerError or rt.journalError) then
        if p3Ops.persistDemandsIfDirty() then p3Ops.persistReservationsIfDirty() end
    end
    rt.contextError = nil
    rt.servicePersistenceError, rt.serviceLedgerError = nil, nil
    rt.sessionGen = rt.sessionGen + 1
    if rt.timers then rt.timers:clear() end
    rt.hookDisabled = false
    rt.hookErrorCount = 0
    if input then input.resetForWorldTransition(os.clock(), 1.5) end
    cancelPreview()
    rt.refreshing = false
    ui.candidateCache = nil
    rt.goalListVersion = rt.goalListVersion + 1
    local ok, reason = pcall(panel.close, nil, { skipDeferred = true })
    if not ok then log(reason) end
    if panel.resetCaches then pcall(panel.resetCaches) end
    if sharedStorageMod and sharedStorageMod.reset then
        local okReset, stats = pcall(sharedStorageMod.reset, buildOps.liveContext())
        if not okReset or (stats and stats.cleanupPending) then log("Shared storage cleanup unconfirmed on map exit") end
    end
    if game.resetCaches then pcall(game.resetCaches) end
    if buildMod and buildMod.reset then pcall(buildMod.reset) end
    rt.pendingBuild = nil
    local modRef = p3Ops.getModRef()
    p3Ops.emit(eventsMod and eventsMod.TOPICS.SYSTEM_WORLD_UNLOADING, {
        sessionToken = p3.sessionToken,
    }, { immediate = true, modRef = modRef })
    local newToken = p3Ops.makeSessionToken()
    p3.sessionToken = newToken
    p3.demandStore = demandMod and demandMod.newStore() or nil
    p3.reservationStore = reservationMod and reservationMod.newStore() or nil
    p3.demandsPath, p3.reservationsPath = nil, nil
    p3.baseCache = {}
    p3.pendingServiceTransfers, p3.knownServiceTransfers, p3.nextTransferSeq = {}, {}, 1
    p3.lastSummaryPublishAt = 0
    p3.lastBootstrapAt, p3.lastReservationExpiryAt = 0, nil
    if serviceMod and svc then
        pcall(serviceMod.resetSession, svc, newToken, modRef)
    elseif eventsMod and p3.eventBus then
        pcall(eventsMod.reset, p3.eventBus, newToken, modRef)
    end
    snapshot, snapshotProfile, workforceSnapshot = nil, nil, nil
    rt.guestProfile, rt.online = nil, nil
    changedLabels = {}
    ui.displayedPlan = nil
    goalList, ui.goalItemId, ui.goalQuery, ui.goalCandPage = {}, nil, "", 1
    ui.goalMode = "batch"
    ui.goalSearchDraft, ui.goalTargetDraft, ui.goalTargetError = nil, "10", nil
    ui.lastLiveSearchText = ""
    ui.activeExceptions, ui.selectedException, ui.reviewModalOpen, ui.inspectorOpen = {}, nil, false, false
    buildOps.resetState(nil)
    rt.lastExpeditionError = nil
    rt.lastManualRefreshClock, rt.lastToggleClock, rt.lastWorkforceScanAt, rt.lastAutoScanAt = nil, nil, 0, 0
    rt.pendingImmediateRefresh, rt.justSubmittedOrder = false, false
    orderProgressTrack = {}
    stationCollectCooldown = {}
    stationCollectBlocked = {}
    selfHealLog = {}
    selfHealState = runtimeMod and runtimeMod.newSelfHealState() or {}
    resetP2State()
    goalRuntime = goalMod and goalMod.newRuntimeState()
        or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
    automation, rejected, deliveries, rt.lastTickMessage, blocked = false, {}, journal.wrapRecords({}), nil, nil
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

log("Loaded v" .. (serviceMod and serviceMod.MOD_VERSION or "1.0.4"))
