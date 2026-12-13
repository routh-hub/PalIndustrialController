package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local runtime = require("industrial_runtime")
local goals = require("industrial_goal")
local diagnostics = require("industrial_diagnostics")
local game = require("industrial_game")
local workforce = require("industrial_workforce")
local dispatch = require("industrial_workforce_opt")
local failures, passed = 0, 0

local function test(name, run)
    local ok, err = xpcall(run, debug.traceback)
    if ok then
        passed = passed + 1
        print("PASS " .. name)
    else
        failures = failures + 1
        print("FAIL " .. name .. "\n" .. err)
    end
end

local function equal(actual, expected)
    assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
end

test("O09 three bases retain independent stalls, alerts and recovery", function()
    local snap = { at = 100, camps = {}, campById = {}, stations = {}, stationIds = {}, stock = {}, pending = {} }
    local deliveries, goalList, healed = {}, {}, {}
    local goalRuntime = goals.newRuntimeState()
    local deps = {
        goalRuntime = goalRuntime, orderProgressTrack = {}, deliveries = deliveries,
        selfHealState = runtime.newSelfHealState(), isAutomationActive = true,
        recordSelfHeal = function(event) healed[event.station] = event end,
    }
    for i = 1, 3 do
        local camp, station, order = "camp" .. i, "station" .. i, "order" .. i
        local c = { id = camp, name = camp, stock = {} }
        local st = { id = station, camp = camp, activeRecipe = "recipe", queueItem = "Ingot", queueCount = 4 }
        snap.camps[i], snap.campById[camp] = c, c
        snap.stations[i], snap.stationIds[station] = st, st
        deliveries[order] = { kind = "P", item = "Ingot", recipe = "recipe", first = station, second = camp, orderId = order }
        goalList[i] = { campId = camp, itemId = "Ingot", target = 8 }
    end
    runtime.updateOrderStalls(deps, snap)
    snap.at = 190
    runtime.updateOrderStalls(deps, snap)
    local rows = goals.evaluate(snap, goalList, goalRuntime, { automation = true }).rows
    for i = 1, 3 do
        local row = rows[i]
        assert(row.exception, "missing stall for " .. row.campId)
        equal(row.exception.station, "station" .. i)
    end
    local alerts = diagnostics.buildGoalExceptions({ snapshot = snap, goalRuntime = goalRuntime, automation = true }, snap, rows)
    local alertCamps = {}
    for _, alert in ipairs(alerts) do alertCamps[alert.campId] = true end
    runtime.runSelfHealing(deps, {}, snap)
    for i = 1, 3 do
        equal(alertCamps["camp" .. i], true)
        local retry = healed["station" .. i]
        equal(retry.item, "Ingot")
        equal(retry.detail, "cleared_backoff_retry")
        equal(retry.outcome, nil) -- No managed worker to release; this is a retry, not recovery.
    end
    equal(goalRuntime.stallDiagnostics.Ingot.station, "station1")

    snap.at = 200
    snap.stations[1].workProgress = 0.5
    runtime.updateOrderStalls(deps, snap)
    equal(goalRuntime.stallDiagnosticsByOrder.order1, nil)
    equal(goalRuntime.stallDiagnosticsByOrder.order2.station, "station2")
    equal(goalRuntime.stallDiagnosticsByOrder.order3.station, "station3")
    equal(goalRuntime.stallDiagnosticsByCamp.camp1, nil)
    snap.incomplete = true
    runtime.updateOrderStalls(deps, snap)
    equal(next(goalRuntime.stallDiagnosticsByOrder), nil)
    equal(next(goalRuntime.stallDiagnosticsByCamp), nil)
end)

test("O09 live role progress resets a stall, but read noise and occupancy changes do not", function()
    local st = { id = "furnace", camp = "camp", activeRecipe = "smelt", queueItem = "Ingot", queueCount = 1,
        outputItem = "Ingot", outputCount = 9, workProgress = 1, assignedPalIds = { fire = true }, assignedWorkers = 1 }
    local snap = { stationIds = { furnace = st } }
    local released, events = 0, {}
    local deps = {
        goalRuntime = goals.newRuntimeState(), selfHealState = runtime.newSelfHealState(), isAutomationActive = true,
        deliveries = { o = { orderId = "o", kind = "P", item = "Ingot", recipe = "smelt", first = st.id, second = st.camp } },
        modManagedPals = { fire = { stationId = st.id } },
        unassignModManagedPal = function() released = released + 1; return true end,
        recordSelfHeal = function(e) events[#events + 1] = e end,
    }
    local function tick(at, cooling)
        snap.at = at
        st.workRoles = cooling and { [1] = { progress = 1 }, [11] = { progress = cooling, atCapacity = at % 2 == 0 } }
        runtime.updateOrderStalls(deps, snap)
        runtime.runSelfHealing(deps, {}, snap)
        return deps.goalRuntime.stallDiagnosticsByOrder.o
    end
    tick(100, 0.1)
    tick(180, 0.2)
    equal(tick(196, 0.3), nil)
    equal(released, 0)
    tick(260, nil)
    equal(tick(285, 0.300001), nil)
    local stalled = assert(tick(286, 0.3))
    equal(stalled.code, "stall"); equal(stalled.since, 196)
    tick(287, 0.300001)
    equal(released, 1); equal(#events, 1); equal(events[1].outcome, "recovered")
    equal(events[1].detail, "released_stalled_worker")
    equal(deps.selfHealState.stallExcludedPals.furnace.fire, 466)
    equal(tick(288, 0.4), nil)
    st.queueCount, st.outputCount = 0, 10
    tick(300, 0.4)
    equal(tick(390, 0.5).code, "delivery_stall")
    equal(#events, 1)
end)

test("W02 player takeover and changed work take precedence over cleanup", function()
    local st = { id = "station", camp = "camp", workId = "oldWork", idle = true }
    local gatherer = { id = "gatherer", camp = "camp", workId = "newGatherWork" }
    local snap = { stations = { st }, stationIds = { station = st }, gatherers = { gatherer } }
    local workers = { readable = true, camps = { camp = {
        { instKey = "a", isFixed = true, fixedWorkId = "playerWork" },
    } } }
    local managed = {
        a = { campKey = "camp", workId = "oldWork", stationId = "station" },
        b = { campKey = "camp", workId = "oldGatherWork", stationId = "gatherer", kind = "gather", productItem = "Ore" },
    }
    local plan = dispatch.dispatchPlan(snap, workers, managed, {}, { palAutoDispatch = false })
    equal(#plan.unassigns, 2)
    equal(plan.unassigns[1].reason, "player_reassigned")
    equal(plan.unassigns[1].skipRpc, true)
    equal(plan.unassigns[2].reason, "work_changed")
    equal(plan.unassigns[2].skipRpc, true)
end)

test("W01 reloaded fixed work is protected without current-session ownership", function()
    local st = {
        id = "station", camp = "camp", workId = "anotherWork", idle = false, queueCount = 10,
        workState = 1, workSuitability = 5, assignableFixedType = 0, assignedWorkers = 0, maxWorkers = 1,
        workGuid = { A = 10, B = 0, C = 0, D = 0 },
    }
    local camp = { id = "camp", guid = { A = 11, B = 0, C = 0, D = 0 } }
    local snap = { stations = { st }, stationIds = { station = st }, campById = { camp = camp } }
    local pal = { instKey = "pal", isFixed = true, fixedWorkId = "unattributedWork", suitabilities = { [5] = 3 } }
    local workers = { readable = true, camps = { camp = { pal } } }
    local plan = dispatch.dispatchPlan(snap, workers, {}, {}, { palAutoDispatch = true })
    equal(#plan.unassigns, 0)
    equal(#plan.assigns, 0)
    pal.isFixed = false
    plan = dispatch.dispatchPlan(snap, workers, {}, {}, { palAutoDispatch = true })
    equal(#plan.assigns, 1)
    equal(plan.assigns[1].instKey, "pal")
end)

local function liveDispatch(mode)
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function unavailable() error("not synchronized") end
    local camp = game.guid(guid(1))
    local station = { id = "s", camp = camp, workId = "w", workGuid = guid(7), queueCount = 1,
        workState = 1, workSuitability = 5, assignableFixedType = 0 }
    local snap = { campById = { [camp] = { guid = guid(1) } }, stations = { station }, stationIds = { s = station } }
    local function worker(id, rank)
        return { IsValid = valid, BaseCampId = guid(1), IndividualId = { InstanceId = guid(id) }, SaveParameter = {},
            GetWorkSuitabilityRankWithCharacterRank = function(_, s) return s == 5 and rank or 0 end }
    end
    local first, second = worker(2, 4), worker(3, 1)
    local lock = { IsValid = valid, IsAssigned = valid, IsFixed = function() return mode == "locked" end,
        GetAssignedIndividualId = function() return first.IndividualId end }
    local items = { { WorkAssign = lock } }
    if mode == "lock_error" then lock.IsFixed = unavailable end
    if mode == "lock_wrapper_error" then items[1] = { get = unavailable } end
    if mode == "lock_missing_id" then lock.IsFixed, lock.GetAssignedIndividualId = valid, function() return nil end end
    if mode == "lock_missing_state" then lock.IsFixed = function() return nil end end
    if mode == "truncated" then for i = 2, 17 do items[i] = items[1] end end
    if mode == "missing_items" then items = nil end
    if mode == "expedition_error" then first.IsAssignedToExpedition = unavailable end
    if mode == "expedition_unknown" then first.IsAssignedToExpedition = function() return nil end end
    if mode == "disabled_error" then first.SaveParameter.WorkSuitabilityOptionInfo = setmetatable({}, { __index = unavailable }) end
    if mode == "entry_error" then
        first.SaveParameter.WorkSuitabilityOptionInfo = { OffWorkSuitabilityList = { { get = unavailable } } }
    end
    local oldFind = FindAllOf
    FindAllOf = function(cls)
        if cls == "PalIndividualCharacterParameter" then return { first, second } end
        if cls == "PalWorkBase" then
            if mode == "scan_error" then unavailable() end
            if mode == "unknown_scan" then return nil end
            return { { IsValid = valid, BaseCampIdBelongTo = guid(1), GetId = function() return guid(9) end,
                AssignRepInfoArray = { Items = items } } }
        end
        return {}
    end
    local ok, workers = pcall(workforce.scanLiveWorkers, {}, snap)
    FindAllOf = oldFind
    assert(ok, workers)
    equal(workers.totalWorkers, 2)
    local opts = { now = 200, requirePalIdTable = true, palAutoDispatch = true }
    local managed = { [game.guid(guid(2))] = { stationId = "s", workId = "w", campKey = camp, assignedAt = 100 } }
    return dispatch.dispatchPlan(snap, workers, {}, {}, opts), dispatch.dispatchPlan(snap, workers, managed, {}, opts)
end

test("W01 incomplete fixed-work scans cannot unlock workers or drop existing assignments", function()
    for _, mode in ipairs({ "scan_error", "unknown_scan", "lock_error", "truncated",
        "lock_wrapper_error", "lock_missing_id", "lock_missing_state", "missing_items" }) do
        local fresh, held = liveDispatch(mode)
        equal(fresh.mode, "advisory")
        equal(#fresh.assigns, 0)
        equal(#held.unassigns, 0)
        equal(#held.assigns, 0)
    end
    local locked = liveDispatch("locked")
    equal(locked.assigns[1].instKey, "00000003000000000000000000000000")
end)

test("W01 per-worker read errors protect that worker only, without breaking older optional APIs", function()
    for _, mode in ipairs({ "expedition_error", "expedition_unknown", "disabled_error", "entry_error" }) do
        local fresh, held = liveDispatch(mode)
        equal(#fresh.assigns, 1)
        equal(fresh.assigns[1].instKey, "00000003000000000000000000000000")
        equal(#held.unassigns, 0)
        equal(#held.assigns, 0)
    end
    local legacy = liveDispatch("optional_apis_absent")
    equal(legacy.assigns[1].instKey, "00000002000000000000000000000000")
end)

test("W02 release checks exact fresh camp, station, work and fixed Pal identity", function()
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local camp, station, workId, palId = guid(9), guid(10), guid(11), guid(12)
    local entry = {
        campKey = game.guid(camp), campGuid = camp, stationId = game.guid(station),
        workId = game.guid(workId), workGuid = workId, palIdTable = { InstanceId = palId },
    }
    local instKey = game.guid(palId)
    local wa = {
        IsValid = valid, IsAssigned = valid, IsFixed = valid,
        GetAssignedIndividualId = function() return { InstanceId = palId } end,
    }
    local work = {
        IsValid = valid, GetId = function() return workId end,
        AssignRepInfoArray = { Items = { { WorkAssign = wa } } },
    }
    local model = {
        IsValid = valid, GetInstanceId = function() return station end,
        GetBaseCampIdBelongTo = function() return camp end,
        GetWorkeeModule = function()
            return { IsValid = valid, GetWork = function() return work end }
        end,
    }
    local seen = 0
    local c = { mapManager = { IsValid = valid, FindConcreteModel = function(_, arg)
        equal(game.guid(arg), entry.stationId)
        seen = seen + 1
        return model
    end } }
    equal(workforce.readManagedAssignment(c, instKey, entry), "fixed")
    equal(workforce.readManagedAssignment(c, game.guid(guid(17)), entry), "unknown")
    equal(seen, 1)
    wa.IsFixed = function() return false end
    equal(workforce.readManagedAssignment(c, instKey, entry), "absent")
    wa.IsFixed = function() error("native state unavailable") end
    equal(workforce.readManagedAssignment(c, instKey, entry), "unknown")
    wa.IsFixed = function() return nil end
    equal(workforce.readManagedAssignment(c, instKey, entry), "unknown")
    work.GetId = function() return guid(19) end
    equal(workforce.readManagedAssignment(c, instKey, entry), "changed")
    work.GetId = function() return workId end
    model.GetBaseCampIdBelongTo = function() return guid(20) end
    equal(workforce.readManagedAssignment(c, instKey, entry), "changed")
end)

test("W02 self-heal uses guarded release and retains unconfirmed tracking", function()
    local st = { id = "station", assignedPalIds = { pal = true }, assignedWorkers = 1 }
    local entry = { palName = "Pal", stationId = st.id }
    local snap = { at = 200, stationIds = { [st.id] = st } }
    local guardedCalls, events, logs = 0, {}, {}
    local deps = {
        isAutomationActive = true,
        selfHealState = runtime.newSelfHealState(),
        workforceOptState = { stationFailUntil = { station = 999 } },
        recordSelfHeal = function(e) events[#events + 1] = e end,
        log = function(message) logs[#logs + 1] = message end,
        goalRuntime = { stallDiagnosticsByOrder = { order1 = { code = "stall", station = st.id, item = "Ingot" } } },
        modManagedPals = { pal = entry },
        game = { unassignWorker = function() error("unsafe native fallback was called") end },
        unassignModManagedPal = function(_, instKey, candidate)
            guardedCalls = guardedCalls + 1
            equal(instKey, "pal")
            equal(candidate, entry)
            return false, "assignment not observable"
        end,
    }
    runtime.runSelfHealing(deps, {}, snap)
    equal(guardedCalls, 1)
    equal(deps.modManagedPals.pal, entry)
    equal(st.assignedPalIds.pal, true)
    equal(st.assignedWorkers, 1)
    equal(events[1].outcome, "failed")
    equal(events[1].detail, "cleared_backoff_retry")
    equal(deps.workforceOptState.stationFailUntil.station, nil)
    assert(logs[1]:find("assignment not observable", 1, true))
    assert(logs[2]:find("redispatch (attempt 1/2)", 1, true))
    snap.at = 259
    runtime.runSelfHealing(deps, {}, snap)
    equal(guardedCalls, 1)
    snap.at = 260
    runtime.runSelfHealing(deps, {}, snap)
    equal(guardedCalls, 2); equal(events[2].outcome, "failed")
    snap.at = 320
    runtime.runSelfHealing(deps, {}, snap)
    equal(guardedCalls, 2); equal(events[3].outcome, "escalated")
end)

local function checkRemoteRestore(mode)
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function name(s) return { ToString = function() return s end } end
    local source, target, stationGuid, parentGuid = guid(1), guid(2), guid(3), guid(4)
    local keep = { A = mode == "already inconsistent" and target.A or source.A, B = 0, C = 0, D = 0 }
    local scoped, locked, attempted, persisted, submitted = false, false, false, 0, 0
    local property = setmetatable({}, {
        __index = keep,
        __newindex = function(_, k, v)
            if locked then error("component write unavailable") end
            if k == "A" and v == target.A then attempted = true end
            keep[k] = v
        end,
    })
    local insideComp = setmetatable({
        IsValid = valid,
        GetInsideBaseCampID = function()
            if mode == "already inconsistent" then return source end
            if mode == "partial switch" and attempted then
                locked = true
                return guid(9)
            end
            return property
        end,
    }, {
        __index = function(_, k) if k == "NowInsideBaseCampID" then return property end end,
        __newindex = function(_, k, v)
            assert(k == "NowInsideBaseCampID")
            if locked then error("component write unavailable") end
            for field, val in pairs(v) do property[field] = val end
        end,
    })
    local factory = {
        IsValid = valid, GetInstanceId = function() return stationGuid end,
        GetModelInstanceId = function() return parentGuid end,
        GetBaseCampIdBelongTo = function() return target end,
        GetProductSlot = function() return nil end,
        GetCurrentRecipeId = function() return name(submitted > 0 and "recipe" or "None") end,
        GetRemainCreateNum = function() return submitted end,
        IsTransportToStorage = function() return true end,
    }
    local oldFind, oldConstruct, oldFName = StaticFindObject, StaticConstructObject, FName
    local ok, err = xpcall(function()
        StaticFindObject = function() return { IsValid = valid } end
        FName = name
        StaticConstructObject = function()
            return {
                IsValid = valid, Initialize = function() end, bCanTransportOut = true,
                ProductSettingModel = {
                    IsValid = valid, SelectRecipe = function() end,
                    SetProductNumByInput = function() end,
                    GetProductNum = function() return 1 end,
                    GetRecipeId = function() return name("recipe") end,
                },
                CanStartProduction = function() return 0 end,
                StartProduction = function()
                    scoped = (keep.A == target.A)
                    submitted = submitted + 1
                    locked = true
                    if mode == "submit threw" then error("request result unknown") end
                end,
            }
        end
        game.resetCaches()
        local context = {
            currentCamp = game.guid(source),
            pc = { IsValid = valid, HasAuthority = function() return true end },
            pawn = { IsValid = valid, InsideBaseCampCheckComponent = insideComp },
            mapManager = {
                IsValid = valid, FindConcreteModel = function() return factory end,
                FindModel = function() return { IsValid = valid } end,
            },
        }
        local station = { id = game.guid(stationGuid), camp = game.guid(target), idle = true, recipes = { recipe = true }, model = factory }
        local result, reason, code = game.startOrder(context, station, { id = "recipe" }, 1, function()
            persisted = persisted + 1
            equal(submitted, 0)
        end, { remoteDispatch = true })
        local beforeSubmission = mode == "partial switch" or mode == "already inconsistent"
        equal(persisted, beforeSubmission and 0 or 1)
        equal(submitted, beforeSubmission and 0 or 1)
        equal(scoped, not beforeSubmission)
        equal(result, nil)
        assert(type(reason) == "string" and reason ~= "")
        equal(code, mode == "already inconsistent" and "access" or "context_restore")
    end, debug.traceback)
    StaticFindObject, StaticConstructObject, FName = oldFind, oldConstruct, oldFName
    game.resetCaches()
    if not ok then error(err, 0) end
end

for _, mode in ipairs({ "partial switch", "submitted", "submit threw", "already inconsistent" }) do
    test("W03 remote context restoration fails closed (" .. mode .. ")", function()
        checkRemoteRestore(mode)
    end)
end

test("W UI never invents Lv.1 when the native rank is missing or the station suitability is zero", function()
    local diagnostics = require("industrial_diagnostics")
    local worker = { instKey = "worker", name = "吹雪狐", hasCustomNick = true,
        suitabilities = { [11] = 4 }, currentSuitability = 11 }
    local deps = { workforceSnapshot = { camps = { CAMP = {worker} } } }
    local st = { workSuitability = 5, queueCount = 1, assignedPalIds = { worker = true }, queueItem = "Item" }
    local snap = { camps = {}, stock = {}, stations = { st } }
    local results = diagnostics.buildDispatchedPals(deps, snap, "zh-CN")
    equal(results[1].rank, nil)
    equal(results[1].rankUnknown, true)
    st.workSuitability = 0
    local actual = diagnostics.buildDispatchedPals(deps, snap, "zh-CN")
    equal(actual[1].rank, 4)
    deps.modManagedPals = { worker = { suit = 5, rank = 1, kind = "craft" } }
    local stale = diagnostics.buildDispatchedPals(deps, snap, "zh-CN")
    equal(stale[1].rank, nil)
    equal(stale[1].rankUnknown, true)
end)

test("W reads real individual work ranks, tries native bulk data on a missing field, and preserves known zero", function()
    local calls = 0
    local indiv = {
        GetWorkSuitabilityRankWithCharacterRank = function(_, suit)
            if suit == 5 then error("native field not available") end
            if suit == 11 then return 4 end
            if suit == 12 then return nil end
            return 0
        end,
        GetWorkSuitabilityRanksWithCharacterRank = function()
            calls = calls + 1
            return { [5] = 7, [11] = 4 }
        end,
        GetWorkSuitabilityRank = function(_, suit) if suit == 12 then return 3 end end,
    }
    local ranks, known, base = workforce.readWorkRanks(indiv, 5)
    equal(ranks[5], 7)
    equal(ranks[11], 4)
    equal(ranks[1], nil)
    equal(known[1], true)
    equal(ranks[12], nil)
    equal(base[12], 3)
    equal(calls, 1)
end)

assert(failures == 0, ("%d of %d workforce cases failed"):format(failures, passed + failures))
print(("%d v1.0.1 workforce cases passed"):format(passed))
