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
optionalRequire("industrial_json")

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
    expSkipCount = 0, expBackoffUntil = 0, gathererCollectAt = {},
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
    return goals, options, effectiveGoals, demandByGoalId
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

function rtOps.buildDiagDeps(context)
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
    local diagDeps = rtOps.buildDiagDeps(context)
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
                        tostring(row.id), tostring(row.target), tostring(row.current),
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
    local candidates, candPage, candPages, totalCandidates = rtOps.findGoalCandidates(
        context, ui.goalQuery, ui.goalCandPage, rowByItem, availableMaterial, drawRanchSupply, diagDeps)
    local candidatesMs = (os.clock() - candStart) * 1000
    ui.goalCandPage = candPage
    local exceptions, needsReview = {}, false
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
    if ui.goalItemId then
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
    content.inspectorOpen = ui.inspectorOpen == true
    content.inspector = inspector
    content.hasExternalDemands = externalCount > 0
    content.externalDemandCount = externalCount
    content.activeReservationCount = reservationCount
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
        inspector = inspector,
        inspectorOpen = ui.inspectorOpen == true,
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
    elseif (next(goals) or p3Ops.hasActiveExternalDemands()) and why then
        ui.displayedPlan = why.item and ("%s · %s"):format(why.message, itemLabel(context, why.item)) or why.message
    end
end

local function saveJournal()
    local transferState = p3.nextTransferSeq > 1
        and { seq = p3.nextTransferSeq, requests = p3.knownServiceTransfers } or nil
    local saved, reason = journal.write(rt.journalPath, deliveries, transferState)
    if not saved then
        rt.journalError = "任务记录无法保存 · 补货已暂停"
        automation, blocked = false, rt.journalError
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

local function attachDeliveries(nextSnapshot)
    nextSnapshot.manualReview = {}
    nextSnapshot.awaiting = {}
    nextSnapshot.awaitingCampByItem = {}
    nextSnapshot.awaitingByCamp = {}
    for _, record in pairs(deliveries) do
        if type(record) == "table" then
            if record.kind == "T" or record.manual then
                nextSnapshot.manualReview[record.item] = true
            else
                nextSnapshot.awaiting[record.item] = record.first
                if record.second then
                    nextSnapshot.awaitingCampByItem[record.item] = record.second
                    nextSnapshot.awaitingByCamp[record.second] = nextSnapshot.awaitingByCamp[record.second] or {}
                    nextSnapshot.awaitingByCamp[record.second][record.item] = record.first
                end
            end
        end
    end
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
                    nextSnapshot.awaiting[record.item] = record.first
                    if record.second then
                        nextSnapshot.awaitingCampByItem[record.item] = record.second
                        nextSnapshot.awaitingByCamp[record.second] = nextSnapshot.awaitingByCamp[record.second] or {}
                        nextSnapshot.awaitingByCamp[record.second][record.item] = record.first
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
        return "据点原版订单待确认 · 暂缓新请求"
    end
    local remote = requestCamp ~= context.currentCamp
    local function handleRequestError()
        if not intent then error(result) end
        intent.manual = true
        intent.reasonCode = action.kind == "transfer" and "transfer_unconfirmed" or "request_unconfirmed"
        nextSnapshot.manualReview[action.item] = true
        blocked = action.kind == "transfer" and "调拨待核验 · 补货已暂停" or ("订单待核验 · " .. action.item)
        saveJournal()
        automation = false
        p3Ops.emit(eventsMod and eventsMod.TOPICS.ORDER_MANUAL_REVIEW, {
            orderId = intent.orderId,
            itemId = action.item,
            campId = requestCamp,
            reasonCode = intent.reasonCode,
        }, { orderId = intent.orderId })
        log(("Native %s outcome unknown camp=%s item=%s: %s"):format(action.kind, requestCamp, action.item, tostring(result)))
        return blocked
    end
    if action.kind == "produce" then
        local orderedBatches = action.batches
        local count = orderedBatches * action.recipe.count
        local camp = nextSnapshot.campById[action.station.camp]
        local canStart, denyReason = journal.canStartOrder(deliveries, nextSnapshot, camp and camp.id, action.item, action.station.id)
        if not canStart then
            log(("Skipped duplicate/serialized production start camp=%s station=%s item=%s reason=%s"):format(
                tostring(camp and camp.id), tostring(action.station.id), tostring(action.item), tostring(denyReason)))
            return "该据点或设备已有同物品在产订单"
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
            end
            return reason
        end
        if result ~= nil then
            rt.justSubmittedOrder = true
            rejected[key] = nil
            if goalMod then goalMod.clearFailure(goalRuntime, key) end
            nextSnapshot.awaiting[action.item] = action.station.id
            nextSnapshot.awaitingCampByItem = nextSnapshot.awaitingCampByItem or {}
            nextSnapshot.awaitingCampByItem[action.item] = camp.id
            nextSnapshot.awaitingByCamp = nextSnapshot.awaitingByCamp or {}
            nextSnapshot.awaitingByCamp[camp.id] = nextSnapshot.awaitingByCamp[camp.id] or {}
            nextSnapshot.awaitingByCamp[camp.id][action.item] = action.station.id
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
                nextSnapshot.queued[action.item] = (nextSnapshot.queued[action.item] or 0) + count
                action.station.activeRecipe = action.recipe.id
                action.station.queueItem, action.station.queueCount = action.item, count
                log(("Automatic order accepted: %s ×%d order=%s demands=%s"):format(
                    action.recipe.id, orderedBatches, intent and intent.orderId or "-",
                    table.concat(intent and intent.demandIds or {}, ",")))
                return ("已下单 %s ×%d"):format(itemLabel(context, action.item), count)
            end
            nextSnapshot.inTransit[action.item] = (nextSnapshot.inTransit[action.item] or 0) + count
            nextSnapshot.inTransitByCamp = nextSnapshot.inTransitByCamp or {}
            nextSnapshot.inTransitByCamp[camp.id] = nextSnapshot.inTransitByCamp[camp.id] or {}
            nextSnapshot.inTransitByCamp[camp.id][action.item] = (nextSnapshot.inTransitByCamp[camp.id][action.item] or 0) + count
            return "已提交订单，等待设备确认"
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
                if not pcall(saveJournal) then return rt.journalError end
                if not p3Ops.settlePlannerTransfer(false, intent, now) then
                    automation, intent.manual = false, true
                    nextSnapshot.manualReview[intent.item] = true
                    blocked = rt.journalError or "调拨已确认，需求结算待恢复"
                    log(blocked)
                    return blocked
                end
            else
                deliveries[false] = nil
                if not pcall(saveJournal) then
                    deliveries[false] = intent
                    return rt.journalError
                end
            end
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
            return ("已调拨 %s ×%d"):format(itemLabel(context, action.item), result)
        end
        if intent then
            automation = false
            intent.manual = true
            intent.reasonCode = "transfer_unconfirmed"
            nextSnapshot.manualReview[action.item] = true
            blocked = "调拨待核验 · 补货已暂停"
            saveJournal()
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
    return reason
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
        if not reservationMod or not reservations then return hold() end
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
    local processed, limit = 0, math.min(2, #p3.pendingServiceTransfers)
    while processed < limit and #p3.pendingServiceTransfers > 0 and not blocked and not deliveries[false] do
        local req = table.remove(p3.pendingServiceTransfers, 1)
        processed = processed + 1
        local remaining = req.amount - (req.moved or 0)
        local srcAvail = nextSnapshot.baseAvailability and nextSnapshot.baseAvailability[req.sourceCamp]
        local dstAvail = nextSnapshot.baseAvailability and nextSnapshot.baseAvailability[req.destCamp]
        local srcCamp = nextSnapshot.campById and nextSnapshot.campById[req.sourceCamp]
        local dstCamp = nextSnapshot.campById and nextSnapshot.campById[req.destCamp]
        local held = nextSnapshot.submissionHeldCamps
        if held and (held[req.sourceCamp] or held[req.destCamp]) then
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
                local safetyFloors = nil
                if type(goalList) == "table" and #goalList > 0 then
                    safetyFloors = { byCamp = {}, global = {} }
                    for _, g in ipairs(goalList) do
                        if g.enabled ~= false and g.batchCount == nil and g.itemId and (g.target or 0) > 0 then
                            if g.campId == "*" then
                                safetyFloors.global[g.itemId] = math.max(safetyFloors.global[g.itemId] or 0, g.target)
                            elseif type(g.campId) == "string" then
                                safetyFloors.byCamp[g.campId] = safetyFloors.byCamp[g.campId] or {}
                                safetyFloors.byCamp[g.campId][g.itemId] = math.max(safetyFloors.byCamp[g.campId][g.itemId] or 0, g.target)
                            end
                        end
                    end
                end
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
                    if snapshot.awaitingByCamp and rec.second and snapshot.awaitingByCamp[rec.second] then
                        snapshot.awaitingByCamp[rec.second][rec.item] = nil
                    end
                    local otherSameItem = deliveries[rec.item]
                    if otherSameItem and otherSameItem.kind == "P" then
                        if snapshot.awaiting then snapshot.awaiting[rec.item] = otherSameItem.first end
                        if snapshot.awaitingCampByItem then snapshot.awaitingCampByItem[rec.item] = otherSameItem.second end
                    else
                        if snapshot.awaiting then snapshot.awaiting[rec.item] = nil end
                        if snapshot.awaitingCampByItem then snapshot.awaitingCampByItem[rec.item] = nil end
                        if snapshot.inTransit then snapshot.inTransit[rec.item] = nil end
                    end
                    if snapshot.inTransitByCamp and rec.second and snapshot.inTransitByCamp[rec.second] then
                        snapshot.inTransitByCamp[rec.second][rec.item] = nil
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
    local targets = {}
    for _, st in ipairs(nextSnapshot.stations or {}) do
        local isTracked = isStationTrackedForOutput(nextSnapshot, st)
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

local function runPalAutoDispatch(context, nextSnapshot, allowAssign)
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
    local missingMaterials = nil
    local computedMissing = false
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
    if not hasManaged and not hasActiveQueue and not needsPower then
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
        maxPerTick = 2,
    })
    if not okPlan or not dPlan then return true end
    for _, u in ipairs(dPlan.unassigns or {}) do
        if u.skipRpc == true then
            local dropKey = u.instKey or u.dwellKey
            if dropKey then modManagedPals[dropKey] = nil end
            if u.reason == "reallocated_to_power" then
                recordSelfHeal({
                    at = now, kind = "power_emergency", camp = u.campKey,
                    station = u.targetStationId or u.stationId, item = u.productItem,
                    pal = u.palName, outcome = "recovered", detail = "reallocated_to_power",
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
    if not game.collectExpeditionReward or deliveries[false] then return false end
    local now = nextSnapshot.at or os.time()
    local remote = isRemoteDispatchEnabled()
    for _, exp in ipairs(nextSnapshot.expeditions or {}) do
        if exp.state == 3 and (exp.camp == context.currentCamp or remote)
            and not (cfg.disabledStations and cfg.disabledStations[exp.id]) then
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
                        camp.stock[item] = (camp.stock[item] or 0) + received
                        nextSnapshot.stock[item] = (nextSnapshot.stock[item] or 0) + received
                        selfHealState.expSkipCount, selfHealState.expBackoffUntil = 0, 0
                        rt.lastExpeditionError = nil
                        log(("Expedition reward stored: station=%s camp=%s item=%s count=%d")
                            :format(exp.id, exp.camp, item, received))
                        return true
                    end
                    received = err
                end
                automation = false
                nextSnapshot.manualReview[intent.item] = true
                blocked = rt.journalError or rtOps.transferReviewBlock(intent)
                log(("Expedition reward needs review: containers=%s order=%s result=%s")
                    :format(intent.storageKey, intent.orderId, tostring(received or item)))
                return false
            end
        end
    end
    return false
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
        and #detectedConflicts == 0 and workforceOpt and workforceOpt.canStaffGatherer
    for _, g in ipairs(nextSnapshot.gatherers or {}) do
        if g.productItem and not (cfg.disabledStations and cfg.disabledStations[g.id])
            and not g.cannotApproach and not g.energyWaiting then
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
            local picked = workforceOpt and workforceOpt.selectExpeditionMission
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
                lastErr = "当前未读到可选目的地，也没有已选定的远征任务"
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
    p3Ops.runHousekeeping(context, nextSnapshot)
    local expeditionRewardMoved = false
    if automation and scheduled and not blocked and not nextSnapshot.incomplete
        and cfg.experimentalAutoExpedition == true then
        expeditionRewardMoved = rtOps.collectExpeditionReward(context, nextSnapshot)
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
            local activeRej, nextExpiry = activeRejections(nextSnapshot.at, context.currentCamp)
            goalRuntime.goalDiagnostics = {}
            planOpts.goalDiagnostics = goalRuntime.goalDiagnostics
            local action, why
            if goalMod and #effectiveGoals > 0 and planner.nextForGoals then
                action, why = planner.nextForGoals(nextSnapshot, effectiveGoals, activeRej, onlyCamp, planOpts)
                if not nextSnapshot.incomplete then
                    goalMod.recordArbitration(goalRuntime, action and action.goalId, goalRuntime.goalDiagnostics, action and action.sharedGoalIds)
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
    if not deferHeavySteps and not blocked and not expeditionRewardMoved
        and (forceExpedition or (automation and scheduled and cfg.experimentalAutoExpedition == true and nowExpSec >= (selfHealState.expBackoffUntil or 0)))
        and not nextSnapshot.incomplete then
        local expStart = os.clock()
        local missingMaterials = nil
        local _, planOpts, effectiveGoals = planningInputs(nextSnapshot)
        if goalMod and #effectiveGoals > 0 and planner.collectMissingMaterials then
            if not isRemoteDispatchEnabled() then planOpts.onlyCamp = context.currentCamp end
            planOpts.rejected = activeRejections(nil, context.currentCamp)
            local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, effectiveGoals, planOpts)
            if okMiss and type(miss) == "table" then missingMaterials = miss end
        end
        pcall(runExpeditionCycle, context, nextSnapshot, missingMaterials, forceExpedition == true)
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
    if demandMod then
        local dStore, dErr = demandMod.read(p3.demandsPath)
        if dErr then
            log("Demands file warning (" .. profile .. "): " .. tostring(dErr))
            rt.serviceLedgerError = "外部需求账本不可读取 · 补货已暂停"
        end
        p3.demandStore = dStore or demandMod.newStore()
        p3Ops.syncPlayerDemands(nil)
    end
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
    if reservationMod then
        local rStore, rErr = reservationMod.read(p3.reservationsPath)
        if rErr then
            log("Reservations file warning (" .. profile .. "): " .. tostring(rErr))
            rt.serviceLedgerError = "库存预留账本不可读取 · 补货已暂停"
        end
        p3.reservationStore = rStore or reservationMod.newStore()
        for _, rec in pairs(deliveries) do
            local req = rec.transferRequestId and p3.knownServiceTransfers[rec.transferRequestId]
            if req and req.reservationId and p3.reservationStore.byId[req.reservationId] then
                p3.reservationStore.inFlight[req.reservationId] = true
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
    deliveries = p3Ops.normalizeLoadedDeliveries(rawDeliv)
    blocked = rt.contextError or rt.journalError or rt.goalError or rt.servicePersistenceError or rt.serviceLedgerError
    for _, record in pairs(deliveries) do
        if record.kind == "T" then
            local transferBlock = rtOps.transferReviewBlock(record)
            blocked = blocked or transferBlock
        elseif record.manual then
            blocked = blocked or ("订单待核验 · " .. record.item)
        end
    end
    p3Ops.initForProfile(profile, transferState)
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
    if profile ~= snapshotProfile then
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
            and action ~= "escape" and action ~= "refresh"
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
        ui.goalCandPage = 1
        local cands = rtOps.findGoalCandidates(context, ui.goalQuery, 1)
        if cands[1] then ui.goalItemId = cands[1].id end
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
            log(("Player goal saved: item=%s camp=%s value=%d mode=%s batch=%s runNow=%s"):format(
                item, campId, batchQty, isMaintain and "maintain" or "batch",
                entry.batchId or "-", tostring(runNow == true)))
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
        end
        if runNow and not blocked then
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
    if action == "toggleLanguage" then
        applyConfigKey("language", cfg.language == "en-US" and "zh-CN" or "en-US")
    elseif action == "toggleAutoExpedition" then
        applyConfigKey("experimentalAutoExpedition", not (cfg.experimentalAutoExpedition == true))
        if cfg.experimentalAutoExpedition == true then
            if selfHealState then
                selfHealState.expSkipCount = 0
                selfHealState.expBackoffUntil = 0
            end
            rt.lastPalDispatchNote = "远征自动已开启。缺料时尝试派遣，完成后将奖励送入本据点仓库。"
        else
            rt.lastPalDispatchNote = "远征自动派遣和领奖已关闭。"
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
    elseif action == "retryException" then
        ui.selectedException = nil
        ui.reviewModalOpen = false
        ui.inspectorOpen = false
        rt.lastExpeditionError = nil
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
    elseif action == "goalToggleMode" then
        ui.goalMode = (ui.goalMode == "maintain") and "batch" or "maintain"
        ui.goalTargetError = nil
    elseif action == "goalSearchItem" then
        local text = panel.readSearchText(context) or ""
        ui.lastLiveSearchText = text
        ui.goalQuery = text:match("^%s*(.-)%s*$")
        ui.goalCandPage = 1
        ui.goalSearchDraft = nil
        local cands = snapshot and rtOps.findGoalCandidates(context, ui.goalQuery, 1) or {}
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
                local okUp, errUp = upsertGoalAndStart(campId, item, batchQty, true)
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
                blocked = rt.journalError or rt.goalError or otherReview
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
                    pcall(p3Ops.switchProfile, ctx, prof)
                end
            end
        end
        p3Ops.expireReservations(nowSec)
        if serviceMod and svc then
            if svc.state == "transitioning" and snapshotProfile ~= nil then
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
    if game.resetCaches then pcall(game.resetCaches) end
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
    changedLabels = {}
    ui.displayedPlan = nil
    goalList, ui.goalItemId, ui.goalQuery, ui.goalCandPage = {}, nil, "", 1
    ui.goalMode = "batch"
    ui.goalSearchDraft, ui.goalTargetDraft, ui.goalTargetError = nil, "10", nil
    ui.lastLiveSearchText = ""
    ui.activeExceptions, ui.selectedException, ui.reviewModalOpen, ui.inspectorOpen = {}, nil, false, false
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

log("Loaded v" .. (serviceMod and serviceMod.MOD_VERSION or "1.0.2-rc.3"))
