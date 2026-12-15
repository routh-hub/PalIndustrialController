-- Pure Lua 5.4 runtime primitives for PalIndustrialController.
-- Extracts frame timer queue, GameThread input polling state, P1/P2 self-healing,
-- P4.4 guild base availability classification, and extensible abstractSimHook registry.
-- Zero coroutines, zero global variable leaks, pure dependency injection.

local util = require("industrial_util")
local okJson, jsonMod = pcall(require, "industrial_json")
if not okJson or type(jsonMod) ~= "table" then
    jsonMod = nil
end

local M = {}

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function clearTableInPlace(tbl)
    if type(tbl) ~= "table" then return end
    for k in pairs(tbl) do
        tbl[k] = nil
    end
end

local function resolveBool(val)
    if type(val) == "function" then
        return val() == true
    end
    return val == true
end

-- ============================================================================
-- 1. Frame Timer Queue
-- ============================================================================

local TimerQueue = {}
TimerQueue.__index = TimerQueue

function M.newTimerQueue()
    return setmetatable({
        _entries = {},
        _clearEpoch = 0,
    }, TimerQueue)
end

function TimerQueue:schedule(delaySec, fn, sessionGen, ignoreGen, nowClk)
    if type(fn) ~= "function" then return false end
    local baseClk = isFiniteNumber(nowClk) and nowClk or os.clock()
    local delay = tonumber(delaySec) or 0
    if delay < 0 then delay = 0 end
    local gen = sessionGen
    if ignoreGen then gen = false end
    local entries = self._entries
    entries[#entries + 1] = {
        dueAt = baseClk + delay,
        gen = gen,
        fn = fn,
    }
    return true
end

function TimerQueue:clear()
    self._entries = {}
    self._clearEpoch = self._clearEpoch + 1
end

function TimerQueue:drain(nowClk, currentSessionGen, logFn)
    local entries = self._entries
    local n = #entries
    if n == 0 then return 0 end
    local clk = isFiniteNumber(nowClk) and nowClk or os.clock()
    local due = nil
    local writeIdx = 1
    local function getGen()
        if type(currentSessionGen) == "function" then
            return currentSessionGen()
        end
        return currentSessionGen
    end
    local genAtStart = getGen()
    for i = 1, n do
        local entry = entries[i]
        entries[i] = nil
        if entry.gen ~= false and entry.gen ~= genAtStart then
            -- drop stale-generation entry
        elseif clk >= entry.dueAt then
            if not due then due = {} end
            due[#due + 1] = entry
        else
            entries[writeIdx] = entry
            writeIdx = writeIdx + 1
        end
    end
    local ran = 0
    if due then
        local epoch = self._clearEpoch
        for i = 1, #due do
            local entry = due[i]
            if self._clearEpoch ~= epoch then
                break
            end
            if entry.gen == false or entry.gen == getGen() then
                ran = ran + 1
                local ok, err = pcall(entry.fn)
                if not ok and type(logFn) == "function" then
                    logFn("Frame timer error: " .. tostring(err))
                end
            end
        end
    end
    return ran
end

-- ============================================================================
-- 2. Allocation-Free GameThread Input State & World-Transition Grace Window
-- ============================================================================

function M.newInputState(gameMod, logFn, envHooks)
    local hooks = type(envHooks) == "table" and envHooks or nil
    local function isValidObj(obj)
        if gameMod and type(gameMod.valid) == "function" then
            return gameMod.valid(obj) == true
        end
        return obj ~= nil
    end
    local function getFNameFn()
        if hooks and type(hooks.getFName) == "function" then
            return hooks.getFName()
        end
        return rawget(_G, "FName")
    end
    local function getStaticFindObjectFn()
        if hooks and type(hooks.getStaticFindObject) == "function" then
            return hooks.getStaticFindObject()
        end
        return rawget(_G, "StaticFindObject")
    end
    local function emitLog(msg)
        if type(logFn) == "function" then
            logFn(msg)
        end
    end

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
        transitionGraceUntil = 0,
    }

    function input.readIndex(o, k)
        return o[k]
    end

    function input.callGet(p)
        return p:get()
    end

    function input.callFName(name)
        local fn = getFNameFn()
        return fn(name)
    end

    function input.callIsInputKeyDown(pc, fkey)
        return pc:IsInputKeyDown(fkey)
    end

    -- A short tap can begin and end within one HUD frame. APlayerController
    -- (1.1 Engine.hpp:9071) retains the pressed edge for that frame.
    local function justPressed(pc, fkey)
        return pc.WasInputKeyJustPressed and pc:WasInputKeyJustPressed(fkey)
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
        local fnMaker = getFNameFn()
        if fnMaker == nil then return nil end
        if input.fkeyCache and input.fkeyMaker == fnMaker then return input.fkeyCache end
        local built = {}
        for i = 1, #input.pollKeyNames do
            local name = input.pollKeyNames[i]
            local ok, fname = pcall(input.callFName, name)
            if not ok or not fname then return nil end
            built[name] = { KeyName = fname }
        end
        input.fkeyCache = built
        input.fkeyMaker = fnMaker
        return input.fkeyCache
    end

    function input.getPalUiUtility()
        local finder = getStaticFindObjectFn()
        if finder == nil then return nil end
        if input.cachedPalUiFinder ~= finder then
            input.cachedPalUi = nil
            input.cachedPalUiFinder = finder
        end
        if input.cachedPalUi and isValidObj(input.cachedPalUi) then return input.cachedPalUi end
        local ok, found = pcall(finder, "/Script/Pal.Default__PalUIUtility")
        if ok and isValidObj(found) then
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

    function input.resetForWorldTransition(nowClk, graceSec)
        input.resetAllKeyStates()
        input.fkeyCache = nil
        input.fkeyMaker = nil
        input.cachedPalUiFinder = nil
        input.tickContext.pc = nil
        local baseClk = isFiniteNumber(nowClk) and nowClk or os.clock()
        local grace = isFiniteNumber(graceSec) and math.max(0, graceSec) or 1.5
        input.transitionGraceUntil = baseClk + grace
    end

    function input.inTransitionGrace(nowClk)
        local clk = isFiniteNumber(nowClk) and nowClk or os.clock()
        return clk < (input.transitionGraceUntil or 0)
    end

    function input.pollKeyEdge(pc, keyName, nowClk)
        local clk = isFiniteNumber(nowClk) and nowClk or os.clock()
        if input.keyPollRetryAt > 0 and clk < input.keyPollRetryAt then return false end
        local keys = input.ensureFKeys()
        if not keys then return false end
        local fkey = keys[keyName]
        if not fkey then return false end
        local st = input.keyStates[keyName]
        if not st then return false end
        local ok, down = pcall(input.callIsInputKeyDown, pc, fkey)
        if not ok then
            if not input.keyFailThisTick then
                input.keyFailThisTick = true
                input.keyFailStreak = input.keyFailStreak + 1
                if input.keyFailStreak >= 30 then
                    input.keyPollRetryAt = clk + 5.0
                    input.keyFailStreak = 0
                    if not input.keyPollWarned then
                        input.keyPollWarned = true
                        emitLog("Key polling backing off 5s after 30 consecutive IsInputKeyDown failures: " .. tostring(down))
                    end
                end
            end
            return false
        end
        input.keyFailStreak = 0
        input.keyPollRetryAt = 0
        input.keyPollWarned = false
        local isDown = (down == true)
        local prev = st.prev
        st.prev = isDown
        if keyName == "F10" and not isDown and prev == false then
            local read, tapped = pcall(justPressed, pc, fkey)
            return read and tapped == true
        end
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

    return input
end

-- ============================================================================
-- 3. Self-Healing State & Stall / Full-Chest Recovery Pipelines (P1/P2)
-- ============================================================================

function M.newSelfHealState()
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
        expSkipCountById = {},
        expBackoffUntilById = {},
        gathererCollectAt = {},
    }
end

local function setOldestStall(index, diag)
    local current = index[diag.item]
    if current == nil or diag.since < current.since or (diag.since == current.since
        and (diag.station < current.station or (diag.station == current.station and diag.orderKey < current.orderKey))) then
        index[diag.item] = diag
    end
end

-- A multi-role station can advance while its aggregate bar stays unchanged.
-- Track each role's best reading for this batch, ignoring dropouts and jitter.
local function observeRoleProgress(track, roles, now)
    if type(roles) ~= "table" then return end
    track.roleProgress = track.roleProgress or {}
    for suit, role in pairs(roles) do
        local rate = type(role) == "table" and role.progress
        if isFiniteNumber(rate) and rate >= 0 and rate <= 1 then
            local before = track.roleProgress[suit]
            if before == nil then
                track.roleProgress[suit] = rate
            elseif rate >= before + 0.0001 then
                track.roleProgress[suit], track.since = rate, now
            end
        end
    end
end

function M.updateOrderStalls(deps, nextSnapshot)
    deps = type(deps) == "table" and deps or {}
    local goalRuntime = deps.goalRuntime
    if type(goalRuntime) ~= "table" then return end
    goalRuntime.stallDiagnostics = goalRuntime.stallDiagnostics or {}
    goalRuntime.stallDiagnosticsByCamp = goalRuntime.stallDiagnosticsByCamp or {}
    goalRuntime.stallDiagnosticsByOrder = goalRuntime.stallDiagnosticsByOrder or {}
    local stalledByItem = goalRuntime.stallDiagnostics
    local stalledByCamp = goalRuntime.stallDiagnosticsByCamp
    local stalledByOrder = goalRuntime.stallDiagnosticsByOrder
    clearTableInPlace(stalledByItem)
    clearTableInPlace(stalledByCamp)
    clearTableInPlace(stalledByOrder)
    local orderProgressTrack = deps.orderProgressTrack
    local p2 = deps.p2
    local automationActive = resolveBool(deps.isAutomationActive)

    if not automationActive or not nextSnapshot or nextSnapshot.incomplete then
        clearTableInPlace(orderProgressTrack)
        if type(p2) == "table" then
            clearTableInPlace(p2.stallLogged)
        end
        return
    end

    if type(orderProgressTrack) ~= "table" then
        orderProgressTrack = {}
        deps.orderProgressTrack = orderProgressTrack
    end
    local deliveries = deps.deliveries or {}
    local dash = deps.dashboard
    local stallLogged = type(p2) == "table" and p2.stallLogged or nil
    if type(p2) == "table" and type(stallLogged) ~= "table" then
        stallLogged = {}
        p2.stallLogged = stallLogged
    end

    local now = nextSnapshot.at or os.time()
    local activeTrackKeys = {}
    local activeStallEpisodes = {}
    for _, rec in pairs(deliveries) do
        if type(rec) == "table" and rec.kind == "P" and not rec.manual and rec.item and rec.first then
            local st = nextSnapshot.stationIds and nextSnapshot.stationIds[rec.first]
            local queued = st and st.activeRecipe == rec.recipe and st.queueItem == rec.item and (st.queueCount or 0) or 0
            local buffered = st and st.outputItem == rec.item and (st.outputCount or 0) or 0
            local waitingForPickup = st and not st.queueUnknown and (st.queueCount or 0) == 0 and buffered > 0
            if st and st.camp == rec.second and (queued > 0 or waitingForPickup) then
                local trackKey = rec.orderId or (tostring(st.id) .. "|" .. tostring(rec.item))
                activeTrackKeys[trackKey] = true
                local progBp = math.floor((st.workProgress or 0) * 10000 + 0.5)
                local sig = ("%s:%d:%d:%d"):format(st.id, queued, buffered, queued > 0 and progBp or 0)
                local prev = orderProgressTrack[trackKey]
                if not prev or prev.sig ~= sig then
                    prev = { sig = sig, since = now }
                    orderProgressTrack[trackKey] = prev
                end
                if queued > 0 then observeRoleProgress(prev, st.workRoles, now) end
                if (now - prev.since) >= 90 then
                    local diag = {
                        code = waitingForPickup and "delivery_stall" or "stall",
                        message = waitingForPickup and ("成品超 90 秒未入箱（设备内 %d）"):format(buffered)
                            or ("设备停滞超90秒（余 %d），请检查路径/供电/帕鲁"):format(queued),
                        messageEn = waitingForPickup and ("Finished item waiting over 90 seconds (%d at station)"):format(buffered) or nil,
                        item = rec.item,
                        camp = st.camp,
                        station = st.id,
                        orderKey = trackKey,
                        orderId = rec.orderId,
                        since = prev.since,
                        suitability = waitingForPickup and 12 or st.workSuitability,
                        severity = "error",
                    }
                    stalledByOrder[trackKey] = diag
                    local campStalls = stalledByCamp[st.camp] or {}
                    stalledByCamp[st.camp] = campStalls
                    setOldestStall(campStalls, diag)
                    setOldestStall(stalledByItem, diag)
                    local epKey = tostring(st.id) .. "|" .. tostring(rec.recipe)
                    activeStallEpisodes[epKey] = true
                    if stallLogged and not stallLogged[epKey] then
                        stallLogged[epKey] = true
                        if dash and type(dash.recordOrderStall) == "function" and p2 then
                            pcall(dash.recordOrderStall, p2.telemetry, st.id, rec.recipe, rec.item, now)
                        end
                    end
                end
            end
        end
    end

    for trackKey in pairs(orderProgressTrack) do
        if not activeTrackKeys[trackKey] then orderProgressTrack[trackKey] = nil end
    end
    if stallLogged then
        for epKey in pairs(stallLogged) do
            if not activeStallEpisodes[epKey] then stallLogged[epKey] = nil end
        end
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

function M.probeBlockedStationChests(deps, nextSnapshot)
    deps = type(deps) == "table" and deps or {}
    local stationCollectBlocked = deps.stationCollectBlocked
    local stationCollectCooldown = deps.stationCollectCooldown
    local selfHealState = deps.selfHealState
    if not nextSnapshot or nextSnapshot.incomplete or type(stationCollectBlocked) ~= "table" or type(selfHealState) ~= "table" then
        return
    end
    selfHealState.chestSig = selfHealState.chestSig or {}
    selfHealState.chestProbeAt = selfHealState.chestProbeAt or {}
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
                if type(stationCollectCooldown) == "table" then
                    stationCollectCooldown[stId] = nil
                end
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

function M.runSelfHealing(deps, context, nextSnapshot)
    deps = type(deps) == "table" and deps or {}
    if not resolveBool(deps.isAutomationActive) or resolveBool(deps.isBlocked)
        or not nextSnapshot or nextSnapshot.incomplete then
        return
    end
    local selfHealState = deps.selfHealState
    if type(selfHealState) ~= "table" then return end
    selfHealState.stallAttempts = selfHealState.stallAttempts or {}
    selfHealState.stallLastAt = selfHealState.stallLastAt or {}
    selfHealState.stallEscalated = selfHealState.stallEscalated or {}
    selfHealState.stallExcludedPals = selfHealState.stallExcludedPals or {}

    local goalRuntime = deps.goalRuntime
    local p2 = deps.p2
    local modManagedPals = deps.modManagedPals or {}
    local workforceOptState = deps.workforceOptState
    local logFn = type(deps.log) == "function" and deps.log or nil
    local recordSelfHealFn = type(deps.recordSelfHeal) == "function" and deps.recordSelfHeal or nil
    local unassignFn = type(deps.unassignModManagedPal) == "function" and deps.unassignModManagedPal or nil
    local gameUnassign = (not unassignFn) and deps.game and type(deps.game.unassignWorker) == "function" and deps.game.unassignWorker or nil

    local function isExtOccupied(stId)
        if type(deps.isExternalOccupied) == "function" then
            return deps.isExternalOccupied(stId) == true
        end
        return p2 ~= nil and type(p2.externalOccupied) == "table" and p2.externalOccupied[stId] ~= nil
    end

    local now = nextSnapshot.at or os.time()

    -- (a) 90s Stall Recovery: release stalled MOD-managed worker, exclude for 180s, and force redispatch
    local activeStallStations = {}
    local stalls = (goalRuntime and (goalRuntime.stallDiagnosticsByOrder or goalRuntime.stallDiagnostics)) or {}
    local stallKeys = {}
    for key in pairs(stalls) do
        stallKeys[#stallKeys + 1] = key
    end
    table.sort(stallKeys)
    for _, key in ipairs(stallKeys) do
        local stall = stalls[key]
        local item = stall.item or key
        local stId = stall and stall.station
        if stall and stall.code == "stall" and stId then
            local st = nextSnapshot.stationIds and nextSnapshot.stationIds[stId]
            if st and not st.energyWaiting and not st.cannotApproach and not isExtOccupied(stId) then
                activeStallStations[stId] = true
                local attempts = selfHealState.stallAttempts[stId] or 0
                if attempts < 2 then
                    if now - (selfHealState.stallLastAt[stId] or 0) >= 60 then
                        local releasedPalName = nil
                        local managedOnStation = {}
                        for instKey, entry in pairs(modManagedPals) do
                            if type(entry) == "table" and entry.stationId == stId then
                                managedOnStation[#managedOnStation + 1] = instKey
                            end
                        end
                        table.sort(managedOnStation)
                        local releasedCount = 0
                        for _, instKey in ipairs(managedOnStation) do
                            local entry = modManagedPals[instKey]
                            if entry and (unassignFn or gameUnassign) then
                                local okU, doneU, errU
                                if unassignFn then
                                    okU, doneU, errU = pcall(unassignFn, context, instKey, entry)
                                else
                                    okU, doneU, errU = pcall(gameUnassign, context, entry.campGuid, entry.workGuid, entry.palIdTable)
                                end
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
                                elseif logFn then
                                    logFn(("Self-heal stall unassign deferred for %s on %s: %s"):format(
                                        tostring(entry.palName or instKey), tostring(stId), tostring(okU and errU or doneU)))
                                end
                            end
                        end
                        if type(workforceOptState) == "table" then
                            if workforceOptState.stationFailUntil then workforceOptState.stationFailUntil[stId] = nil end
                            if workforceOptState.stationFailCount then workforceOptState.stationFailCount[stId] = nil end
                        end
                        if type(deps.setJustSubmittedOrder) == "function" then
                            deps.setJustSubmittedOrder(true)
                        end
                        selfHealState.stallAttempts[stId] = attempts + 1
                        selfHealState.stallLastAt[stId] = now
                        if recordSelfHealFn then
                            local outcome
                            if releasedCount < #managedOnStation then outcome = "failed"
                            elseif releasedCount > 0 then outcome = "recovered" end
                            recordSelfHealFn({
                                at = now,
                                kind = "stall_redispatch",
                                camp = stall.camp,
                                station = stId,
                                item = item,
                                pal = releasedPalName,
                                outcome = outcome,
                                detail = outcome == "recovered" and "released_stalled_worker" or "cleared_backoff_retry",
                            })
                        end
                        if logFn then
                            logFn(("Self-heal stall redispatch (attempt %d/2): station=%s item=%s pal=%s"):format(
                                attempts + 1, tostring(stId), tostring(item), tostring(releasedPalName or "none")))
                        end
                    end
                elseif not selfHealState.stallEscalated[stId] and (now - (selfHealState.stallLastAt[stId] or 0) >= 60) then
                    selfHealState.stallEscalated[stId] = true
                    if recordSelfHealFn then
                        recordSelfHealFn({
                            at = now,
                            kind = "stall_redispatch",
                            camp = stall.camp,
                            station = stId,
                            item = item,
                            outcome = "escalated",
                            detail = "max_stall_retries_reached",
                        })
                    end
                    if logFn then
                        logFn(("Self-heal stall escalated after %d attempts: station=%s item=%s"):format(
                            attempts, tostring(stId), tostring(item)))
                    end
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

-- ============================================================================
-- 4. P4.4 Base Availability Classification
-- ============================================================================

local function addCampId(set, list, id)
    if type(id) ~= "string" or id == "" or id == "*" then return end
    if not set[id] then
        set[id] = true
        list[#list + 1] = id
    end
end

function M.classifyBases(snapshot, context, prevBaseCache, deliveries, cfg)
    if type(snapshot) ~= "table" then
        return {}, {}
    end

    local campLookup = {}
    if type(snapshot.campById) == "table" then
        for cid, c in pairs(snapshot.campById) do
            if type(cid) == "string" and cid ~= "" then
                campLookup[cid] = c
            end
        end
    end
    if type(snapshot.camps) == "table" then
        for i = 1, #snapshot.camps do
            local c = snapshot.camps[i]
            if type(c) == "table" and type(c.id) == "string" and c.id ~= "" and campLookup[c.id] == nil then
                campLookup[c.id] = c
            end
        end
    end

    local campIdSet, campIdList = {}, {}
    for cid in pairs(campLookup) do
        addCampId(campIdSet, campIdList, cid)
    end
    if type(prevBaseCache) == "table" then
        for cid in pairs(prevBaseCache) do
            addCampId(campIdSet, campIdList, cid)
        end
    end

    local manualLockCamps = {}
    if type(deliveries) == "table" then
        for key, rec in pairs(deliveries) do
            if type(rec) == "table" then
                if rec.kind == "P" then
                    addCampId(campIdSet, campIdList, rec.second)
                    if rec.manual == true and type(rec.second) == "string" then
                        manualLockCamps[rec.second] = true
                    end
                elseif rec.kind == "T" or key == false then
                    addCampId(campIdSet, campIdList, rec.first)
                    addCampId(campIdSet, campIdList, rec.second)
                    if rec.manual == true or rec.kind == "T" then
                        if type(rec.first) == "string" then manualLockCamps[rec.first] = true end
                        if type(rec.second) == "string" then manualLockCamps[rec.second] = true end
                    end
                end
            end
        end
    end
    table.sort(campIdList)

    local stationsByCamp = {}
    if type(snapshot.stations) == "table" then
        for i = 1, #snapshot.stations do
            local st = snapshot.stations[i]
            if type(st) == "table" and type(st.camp) == "string" and st.camp ~= "" then
                local bucket = stationsByCamp[st.camp]
                if not bucket then
                    bucket = {}
                    stationsByCamp[st.camp] = bucket
                end
                bucket[#bucket + 1] = st
            end
        end
    end

    local generatorsByCamp = {}
    if type(snapshot.generators) == "table" then
        for i = 1, #snapshot.generators do
            local gen = snapshot.generators[i]
            if type(gen) == "table" and type(gen.camp) == "string" and gen.camp ~= "" then
                local bucket = generatorsByCamp[gen.camp]
                if not bucket then
                    bucket = {}
                    generatorsByCamp[gen.camp] = bucket
                end
                bucket[#bucket + 1] = gen
            end
        end
    end

    local currentCamp = type(context) == "table" and context.currentCamp or nil
    local availability = {}
    local details = {}
    local now = snapshot.at or os.time()

    for i = 1, #campIdList do
        local campId = campIdList[i]
        local camp = campLookup[campId]
        local isPlayerCamp = (currentCamp ~= nil and currentCamp == campId)
        local campStations = stationsByCamp[campId] or {}
        local campGenerators = generatorsByCamp[campId] or {}

        local chestCount = 0
        local stationCount = 0
        if type(camp) == "table" then
            if isFiniteNumber(camp.chestCount) then
                chestCount = math.max(0, math.floor(camp.chestCount))
            elseif type(camp.containers) == "table" then
                chestCount = #camp.containers
            end
            if isFiniteNumber(camp.stationCount) then
                stationCount = math.max(0, math.floor(camp.stationCount))
            else
                stationCount = #campStations
            end
        end

        local prev = type(prevBaseCache) == "table" and prevBaseCache[campId] or nil
        local prevHadStructures = type(prev) == "table"
            and (((tonumber(prev.chestCount) or 0) > 0) or ((tonumber(prev.stationCount) or 0) > 0))

        local state, reason
        if type(camp) ~= "table" then
            state = "unloaded_or_inaccessible"
            reason = "camp_missing"
        elseif camp.unavailable == true then
            state = "unloaded_or_inaccessible"
            reason = "camp_unavailable"
        elseif (not isPlayerCamp) and chestCount == 0 and stationCount == 0 and prevHadStructures then
            state = "unloaded_or_inaccessible"
            reason = "streamed_out"
        else
            local hasManualLock = manualLockCamps[campId] == true
                or camp.manualLock == true
                or (type(snapshot.campManualReview) == "table" and snapshot.campManualReview[campId] == true)
            local hasStorageError = (camp.storageError ~= nil and camp.storageError ~= false)
                or camp.storageTopologyError == true
                or (type(snapshot.storageErrors) == "table" and snapshot.storageErrors[campId] ~= nil and snapshot.storageErrors[campId] ~= false)
            local hasPowerOutage = false
            if #campStations > 0 then
                local allWaiting = true
                for j = 1, #campStations do
                    if campStations[j].energyWaiting ~= true then
                        allWaiting = false
                        break
                    end
                end
                if allWaiting then
                    local genWithRatio = 0
                    local allLow = true
                    for j = 1, #campGenerators do
                        local r = campGenerators[j].energyRatio
                        if isFiniteNumber(r) then
                            genWithRatio = genWithRatio + 1
                            if r >= 0.05 then
                                allLow = false
                                break
                            end
                        end
                    end
                    if genWithRatio > 0 and allLow then
                        hasPowerOutage = true
                    elseif isFiniteNumber(camp.energyRatio) and camp.energyRatio < 0.05 then
                        hasPowerOutage = true
                    end
                end
            end

            if hasManualLock then
                state = "temporarily_blocked"
                reason = "manual_review"
            elseif hasStorageError then
                state = "temporarily_blocked"
                reason = "storage_error"
            elseif hasPowerOutage then
                state = "temporarily_blocked"
                reason = "power_outage"
            elseif isPlayerCamp then
                state = "player_present"
                reason = "player_in_camp"
            else
                state = "loaded_remote"
                reason = "remote_loaded"
            end
        end

        if type(prevBaseCache) == "table" and type(camp) == "table"
            and state ~= "unloaded_or_inaccessible"
            and (chestCount > 0 or stationCount > 0) then
            prevBaseCache[campId] = {
                chestCount = chestCount,
                stationCount = stationCount,
                lastSeenAt = now,
            }
        end

        availability[campId] = state
        details[campId] = {
            state = state,
            reason = reason,
            chestCount = chestCount,
            stationCount = stationCount,
            isPlayerCamp = isPlayerCamp,
        }
    end

    snapshot.baseAvailability = availability
    snapshot.baseAvailabilityDetails = details
    return availability, details
end

-- ============================================================================
-- 5. P4.4 Extensible abstractSimHook Registry (Strictly Isolated & Sanitized)
-- ============================================================================

local function sanitizeValue(val)
    if jsonMod and type(jsonMod.sanitize) == "function" then
        return jsonMod.sanitize(val, { maxDepth = 8 })
    end
    local tv = type(val)
    if tv == "nil" or tv == "boolean" or tv == "string" then
        return val
    elseif tv == "number" then
        return isFiniteNumber(val) and val or nil
    elseif tv ~= "table" then
        return nil
    end
    local out = {}
    for k, v in next, val do
        if type(k) == "string" or (type(k) == "number" and isFiniteNumber(k)) then
            local sv = sanitizeValue(v)
            if sv ~= nil then
                out[k] = sv
            end
        end
    end
    return out
end

local function sanitizeSimPayload(raw)
    if type(raw) ~= "table" then return nil end
    local whitelisted = {
        advisoryStock = raw.advisoryStock,
        estimatedThroughput = raw.estimatedThroughput,
        canAbstractFulfill = raw.canAbstractFulfill,
        note = raw.note,
    }
    local clean = sanitizeValue(whitelisted)
    if type(clean) ~= "table" then return nil end

    local result = {}
    local hasField = false

    if type(clean.advisoryStock) == "table" then
        local stockMap = {}
        local count = 0
        for itemId, qty in next, clean.advisoryStock do
            if type(itemId) == "string" and itemId ~= "" and isFiniteNumber(qty) and qty >= 0 then
                stockMap[itemId] = qty
                count = count + 1
            end
        end
        if count > 0 then
            result.advisoryStock = stockMap
            hasField = true
        end
    end

    if isFiniteNumber(clean.estimatedThroughput) and clean.estimatedThroughput >= 0 then
        result.estimatedThroughput = clean.estimatedThroughput
        hasField = true
    elseif type(clean.estimatedThroughput) == "table" then
        local tpMap = {}
        local count = 0
        for k, v in next, clean.estimatedThroughput do
            if type(k) == "string" and k ~= "" and isFiniteNumber(v) and v >= 0 then
                tpMap[k] = v
                count = count + 1
            end
        end
        if count > 0 then
            result.estimatedThroughput = tpMap
            hasField = true
        end
    end

    if type(clean.canAbstractFulfill) == "boolean" then
        result.canAbstractFulfill = clean.canAbstractFulfill
        hasField = true
    end

    if type(clean.note) == "string" and clean.note ~= "" then
        result.note = util.truncateUtf8Bytes(clean.note, 256)
        hasField = true
    end

    if not hasField then return nil end
    return result
end

function M.newAbstractSimRegistry()
    return {
        hooks = {},
        order = {},
    }
end

function M.registerAbstractSimHook(reg, name, fn)
    if type(reg) ~= "table" or type(name) ~= "string" or name == "" or type(fn) ~= "function" then
        return false, "invalid_args"
    end
    reg.hooks = type(reg.hooks) == "table" and reg.hooks or {}
    reg.order = type(reg.order) == "table" and reg.order or {}
    if reg.hooks[name] == nil then
        reg.order[#reg.order + 1] = name
    end
    reg.hooks[name] = fn
    return true
end

function M.unregisterAbstractSimHook(reg, name)
    if type(reg) ~= "table" or type(name) ~= "string" or name == "" then
        return false
    end
    if type(reg.hooks) ~= "table" or reg.hooks[name] == nil then
        return false
    end
    reg.hooks[name] = nil
    if type(reg.order) == "table" then
        for i = #reg.order, 1, -1 do
            if reg.order[i] == name then
                table.remove(reg.order, i)
            end
        end
    end
    return true
end

function M.evaluateAbstractSim(reg, campId, availabilityState, meta)
    local errors = {}
    if type(reg) ~= "table" or type(reg.hooks) ~= "table" or type(reg.order) ~= "table" then
        return nil, errors
    end

    local safeMeta = meta ~= nil and sanitizeValue(meta) or nil
    local results = {}
    local sources = {}
    local mergedStock = nil
    local mergedThroughput = nil
    local canFulfill = nil
    local notes = {}

    for i = 1, #reg.order do
        local name = reg.order[i]
        local fn = reg.hooks[name]
        if type(fn) == "function" then
            local ok, raw = pcall(fn, campId, availabilityState, safeMeta)
            if not ok then
                errors[#errors + 1] = { hook = name, error = tostring(raw) }
            elseif raw ~= nil then
                local sanitized = sanitizeSimPayload(raw)
                if sanitized then
                    sanitized.hook = name
                    results[#results + 1] = sanitized
                    sources[#sources + 1] = name
                    if sanitized.advisoryStock then
                        mergedStock = mergedStock or {}
                        for itemId, qty in pairs(sanitized.advisoryStock) do
                            mergedStock[itemId] = qty
                        end
                    end
                    if sanitized.estimatedThroughput ~= nil then
                        mergedThroughput = sanitized.estimatedThroughput
                    end
                    if sanitized.canAbstractFulfill == true then
                        canFulfill = true
                    elseif sanitized.canAbstractFulfill == false and canFulfill == nil then
                        canFulfill = false
                    end
                    if sanitized.note then
                        notes[#notes + 1] = sanitized.note
                    end
                end
            end
        end
    end

    if #results == 0 then
        return nil, errors
    end

    return {
        advisoryStock = mergedStock,
        estimatedThroughput = mergedThroughput,
        canAbstractFulfill = canFulfill,
        note = #notes > 0 and table.concat(notes, " | ") or nil,
        sources = sources,
        results = results,
    }, errors
end

return M
