-- Versioned Industrial Service API & Cross-MOD ModRef JSON-RPC Bridge for PalIndustrialController.
-- Pure Lua 5.4, single-threaded GameThread, zero coroutines, zero global mutations, zero UObjects exposed.
-- UE4SS ModRef constraint: SetSharedVariable / GetSharedVariable strictly receive primitives only.

local json = require("industrial_json")
local eventsMod = require("industrial_events")
local demandMod = require("industrial_demand")
local reservationMod = require("industrial_reservation")
local journal = require("industrial_journal")

local okPlanner, planner = pcall(require, "industrial_planner")
if not okPlanner or type(planner) ~= "table" then
    planner = nil
end

local okWorkforce, workforceMod = pcall(require, "industrial_workforce")
if not okWorkforce or type(workforceMod) ~= "table" then
    workforceMod = nil
end

local M = {}

M.API_VERSION = "1.0.0"
M.MOD_VERSION = "1.0.0"
M.PROTOCOL = "json-modref-v1"
M.RPC_SLOTS = 16
M.MAX_RPC_PER_TICK = 8
M.MAX_RPC_BYTES = 65536

local MAX_INVENTORY_SUMMARY_BYTES = 32768
local MAX_RPC_DEDUP_ENTRIES = 128
local MAX_TRANSFER_IDEM_ENTRIES = 256
local MAX_TRANSFER_AMOUNT = 1000000

M.METHODS = {
    "GetVersion",
    "GetCapabilities",
    "SubmitDemand",
    "UpdateDemand",
    "CancelDemand",
    "PauseDemand",
    "ResumeDemand",
    "GetDemandStatus",
    "GetInventory",
    "GetCapacity",
    "EstimateProduction",
    "RequestTransfer",
    "ReserveResources",
    "ReleaseReservation",
    "CommitReservation",
    "SubscribeEvents",
    "UnsubscribeEvents",
}

local METHOD_SET = {}
for i = 1, #M.METHODS do
    METHOD_SET[M.METHODS[i]] = true
end

local MUTATING_METHODS = {
    SubmitDemand = true,
    UpdateDemand = true,
    CancelDemand = true,
    PauseDemand = true,
    ResumeDemand = true,
    RequestTransfer = true,
    ReserveResources = true,
    ReleaseReservation = true,
    CommitReservation = true,
}

-- ============================================================================
-- Internal Utilities
-- ============================================================================

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function parseStrictInt(value, minVal, maxVal)
    if type(value) ~= "number" or not isFiniteNumber(value) or value ~= math.floor(value) then
        return nil
    end
    local n = math.floor(value)
    if minVal ~= nil and n < minVal then return nil end
    if maxVal ~= nil and n > maxVal then return nil end
    return n
end

local function hasControlOrTab(s)
    return s:find("[\t\r\n%z]") ~= nil
end

local function normalizeCampId(campId)
    if campId == nil or campId == "" or campId == "*" then
        return "*"
    end
    return tostring(campId)
end

local function copyArray(arr)
    local out = {}
    for i = 1, #arr do
        out[i] = arr[i]
    end
    return out
end

local function shallowCopy(tbl)
    if type(tbl) ~= "table" then return nil end
    local out = {}
    for k, v in pairs(tbl) do
        out[k] = v
    end
    return out
end

local function isPrimitiveValue(v)
    local t = type(v)
    if t == "string" or t == "boolean" or t == "nil" then
        return true
    end
    if t == "number" then
        return isFiniteNumber(v)
    end
    return false
end

local function canUseModRef(modRef)
    if modRef == nil then
        return false
    end
    local okGet, getFn = pcall(function() return modRef.GetSharedVariable end)
    local okSet, setFn = pcall(function() return modRef.SetSharedVariable end)
    return okGet and type(getFn) == "function" and okSet and type(setFn) == "function"
end

local function safeSetSharedVar(modRef, key, val)
    if not canUseModRef(modRef) then
        return false
    end
    if type(key) ~= "string" or key == "" then
        return false
    end
    if not isPrimitiveValue(val) then
        return false
    end
    local ok = pcall(modRef.SetSharedVariable, modRef, key, val)
    return ok
end

local function safeGetSharedVar(modRef, key)
    if not canUseModRef(modRef) then
        return nil
    end
    if type(key) ~= "string" or key == "" then
        return nil
    end
    local ok, val = pcall(modRef.GetSharedVariable, modRef, key)
    if not ok then
        return nil
    end
    return val
end

local function okResponse(data)
    return {
        ok = true,
        apiVersion = M.API_VERSION,
        data = json.sanitize(data),
    }
end

local function errResponse(code, message)
    return {
        ok = false,
        apiVersion = M.API_VERSION,
        error = {
            code = tostring(code or "internal_error"),
            message = tostring(message or code or "internal error"),
        },
    }
end

local function getNow(svc)
    local fn = svc and svc.deps and svc.deps.nowFn
    if type(fn) == "function" then
        local ok, ts = pcall(fn)
        if ok and isFiniteNumber(ts) and ts >= 0 then
            return math.floor(ts)
        end
    end
    if type(os) == "table" and type(os.time) == "function" then
        local ok, ts = pcall(os.time)
        if ok and isFiniteNumber(ts) then
            return math.floor(ts)
        end
    end
    return 0
end

local function safeLog(svc, msg)
    local logFn = svc and svc.deps and svc.deps.log
    if type(logFn) == "function" then
        pcall(logFn, tostring(msg))
    end
end

local function getDemandStore(svc)
    local deps = svc.deps
    if type(deps.getDemandStore) == "function" then
        local ok, st = pcall(deps.getDemandStore)
        if ok and type(st) == "table" then
            return st
        end
    end
    if type(deps.demandStore) == "table" then
        return deps.demandStore
    end
    if not svc._demandStore then
        svc._demandStore = demandMod.newStore()
    end
    return svc._demandStore
end

local function getReservationStore(svc)
    local deps = svc.deps
    if type(deps.getReservationStore) == "function" then
        local ok, st = pcall(deps.getReservationStore)
        if ok and type(st) == "table" then
            return st
        end
    end
    if type(deps.reservationStore) == "table" then
        return deps.reservationStore
    end
    if not svc._reservationStore then
        svc._reservationStore = reservationMod.newStore()
    end
    return svc._reservationStore
end

local function getEventBus(svc)
    local deps = svc.deps
    if type(deps.getEventBus) == "function" then
        local ok, bus = pcall(deps.getEventBus)
        if ok and type(bus) == "table" then
            return bus
        end
    end
    if type(deps.eventBus) == "table" then
        return deps.eventBus
    end
    if not svc._eventBus then
        svc._eventBus = eventsMod.newBus({ sessionToken = svc.sessionToken })
    end
    return svc._eventBus
end

local function getSnapshot(svc)
    local fn = svc.deps.getSnapshot
    if type(fn) ~= "function" then
        return nil
    end
    local ok, snap = pcall(fn)
    if ok and type(snap) == "table" then
        return snap
    end
    return nil
end

local function getWorkforce(svc)
    local fn = svc.deps.getWorkforce
    if type(fn) ~= "function" then
        return nil
    end
    local ok, wf = pcall(fn)
    if ok and type(wf) == "table" then
        return wf
    end
    return nil
end

local function getTelemetry(svc)
    local fn = svc.deps.getTelemetry
    if type(fn) ~= "function" then
        return nil
    end
    local ok, tel = pcall(fn)
    if ok and type(tel) == "table" then
        return tel
    end
    return nil
end

local function getPlanOptions(svc, snap)
    local fn = svc.deps.getPlanOptions
    if type(fn) ~= "function" then
        return {}
    end
    local ok, opts = pcall(fn, snap)
    if ok and type(opts) == "table" then
        return opts
    end
    return {}
end

local function getDeliveries(svc)
    local fn = svc.deps.getDeliveries
    if type(fn) ~= "function" then
        return {}
    end
    local ok, del = pcall(fn)
    if ok and type(del) == "table" then
        return del
    end
    return {}
end

local function getPlayerGoals(svc)
    local fn = svc.deps.getPlayerGoals
    if type(fn) ~= "function" then
        return {}
    end
    local ok, goals = pcall(fn)
    if ok and type(goals) == "table" then
        return goals
    end
    return {}
end

local function resolveSafetyFloors(svc, snap)
    local deps = svc.deps
    if type(deps.getSafetyFloors) == "function" then
        local ok, floors = pcall(deps.getSafetyFloors, snap)
        if ok and type(floors) == "table" then
            return floors
        end
    end
    local goals = getPlayerGoals(svc)
    if type(goals) ~= "table" or #goals == 0 then
        return nil
    end
    local globalFloors = {}
    local byCamp = {}
    local hasAny = false
    for i = 1, #goals do
        local g = goals[i]
        if type(g) == "table" and g.enabled ~= false and type(g.itemId) == "string" and g.itemId ~= ""
            and g.batchCount == nil and isFiniteNumber(g.target) and g.target > 0 then
            local target = math.floor(g.target)
            local cid = normalizeCampId(g.campId)
            if cid == "*" then
                globalFloors[g.itemId] = math.max(globalFloors[g.itemId] or 0, target)
            else
                byCamp[cid] = byCamp[cid] or {}
                byCamp[cid][g.itemId] = math.max(byCamp[cid][g.itemId] or 0, target)
            end
            hasAny = true
        end
    end
    if not hasAny then
        return nil
    end
    return { global = globalFloors, byCamp = byCamp }
end

local function notifyDemandMutated(svc, demand, op)
    local fn = svc.deps.onDemandMutated
    if type(fn) == "function" then
        local ok, err = pcall(fn, demand, op)
        if not ok then
            safeLog(svc, "onDemandMutated error: " .. tostring(err))
        end
    end
end

local function notifyReservationMutated(svc, res, op)
    local fn = svc.deps.onReservationMutated
    if type(fn) == "function" then
        local ok, err = pcall(fn, res, op)
        if not ok then
            safeLog(svc, "onReservationMutated error: " .. tostring(err))
        end
    end
end

local function emitEvent(svc, topic, payload, opts)
    local bus = getEventBus(svc)
    if not bus then return end
    pcall(eventsMod.emit, bus, topic, payload, opts)
end

local function isInGameThread(svc)
    local flag = svc.inGameThread
    if type(flag) == "function" then
        local ok, res = pcall(flag)
        return ok and res == true
    end
    return flag ~= false
end

local function campListFromSnapshot(snap)
    if type(snap) ~= "table" then return {} end
    if type(snap.camps) == "table" and #snap.camps > 0 then
        return snap.camps
    end
    local list = {}
    if type(snap.campById) == "table" then
        for id, camp in pairs(snap.campById) do
            if type(camp) == "table" then
                if camp.id == nil then camp.id = id end
                list[#list + 1] = camp
            end
        end
        table.sort(list, function(a, b) return tostring(a.id or "") < tostring(b.id or "") end)
    end
    return list
end

local function findCampInSnapshot(snap, campId)
    if type(snap) ~= "table" or type(campId) ~= "string" or campId == "" then
        return nil
    end
    if type(snap.campById) == "table" and type(snap.campById[campId]) == "table" then
        return snap.campById[campId]
    end
    for _, camp in ipairs(snap.camps or {}) do
        if type(camp) == "table" and camp.id == campId then
            return camp
        end
    end
    return nil
end

local function resolveCampAvailability(snap, camp, campId)
    local cid = (type(camp) == "table" and type(camp.id) == "string" and camp.id ~= "" and camp.id)
        or (type(campId) == "string" and campId ~= "" and campId) or nil
    if type(snap) == "table" and type(snap.baseAvailability) == "table" and cid then
        local state = snap.baseAvailability[cid]
        if type(state) == "string" and state ~= "" then
            return state
        end
    end
    if type(camp) ~= "table" then
        return "unloaded_or_inaccessible"
    end
    if type(camp.availability) == "string" and camp.availability ~= "" then
        return camp.availability
    end
    if camp.unloaded == true or camp.inaccessible == true or camp.available == false then
        return "unloaded_or_inaccessible"
    end
    if type(snap) == "table" and snap.incomplete == true then
        return "degraded"
    end
    return "loaded"
end

local function callAbstractSim(svc, campId, availabilityState, meta)
    local fn = svc.deps.evaluateAbstractSim
    if type(fn) ~= "function" then
        return nil
    end
    local ok, result = pcall(fn, campId, availabilityState, meta)
    if not ok or result == nil then
        return nil
    end
    return json.sanitize(result)
end

local function cacheBounded(map, order, key, val, limit)
    if map[key] == nil then
        order[#order + 1] = key
        while #order > limit do
            local oldest = table.remove(order, 1)
            if oldest ~= nil then
                map[oldest] = nil
            end
        end
    end
    map[key] = val
end

local function extractStringField(arg, fieldName)
    if type(arg) == "string" then
        return arg
    elseif type(arg) == "table" then
        local v = arg[fieldName]
        if type(v) == "string" then
            return v
        end
    end
    return nil
end

-- ============================================================================
-- Core 17 Service Method Implementations
-- ============================================================================

local impl = {}

function impl.GetVersion(svc)
    return okResponse({
        apiVersion = M.API_VERSION,
        modVersion = M.MOD_VERSION,
        protocol = M.PROTOCOL,
        sessionToken = svc.sessionToken,
        state = svc.state,
    })
end

function impl.GetCapabilities(svc)
    local dStore = getDemandStore(svc)
    local rStore = getReservationStore(svc)
    local bus = getEventBus(svc)
    return okResponse({
        apiVersion = M.API_VERSION,
        modVersion = M.MOD_VERSION,
        methods = copyArray(M.METHODS),
        transports = { "lua_direct", "modref_json_rpc" },
        limits = {
            maxDemands = (dStore and dStore.maxDemands) or 500,
            maxReservations = (rStore and rStore.maxReservations) or 500,
            maxRpcBytes = M.MAX_RPC_BYTES,
            rpcSlots = M.RPC_SLOTS,
            eventRingSize = (bus and bus.ringSize) or 64,
        },
        features = {
            multiOrder = true,
            reservations = true,
            partialDelivery = true,
            unloadedBaseClassification = true,
            abstractSimHook = true,
            externalConflictYield = true,
        },
    })
end

function impl.SubmitDemand(svc, request)
    if type(request) ~= "table" then
        return errResponse("invalid_argument", "request must be a table")
    end
    if request.sourceMod == "player" then
        return errResponse("forbidden_player_demand", "external service cannot submit demands as player")
    end
    local store = getDemandStore(svc)
    local now = getNow(svc)
    local okCall, demand, deduplicated, errCode = pcall(demandMod.submit, store, request, now)
    if not okCall then
        return errResponse("internal_error", tostring(demand))
    end
    if not demand then
        return errResponse(errCode or "invalid_argument", "failed to submit demand: " .. tostring(errCode or "unknown"))
    end

    if not deduplicated then
        emitEvent(svc, eventsMod.TOPICS.DEMAND_CREATED, demand, {
            now = now,
            sourceMod = demand.sourceMod,
            demandId = demand.demandId,
        })
        notifyDemandMutated(svc, demand, "submit")
    end

    return okResponse({
        demandId = demand.demandId,
        status = demand.status,
        deduplicated = (deduplicated == true),
        demand = demand,
    })
end

function impl.UpdateDemand(svc, arg1, arg2)
    local demandId, changes
    if type(arg1) == "table" and arg2 == nil then
        demandId = arg1.demandId
        if type(arg1.changes) == "table" then
            changes = arg1.changes
        else
            changes = {}
            for k, v in pairs(arg1) do
                if k ~= "demandId" then
                    changes[k] = v
                end
            end
        end
    else
        demandId = arg1
        changes = arg2
    end

    if type(demandId) ~= "string" or demandId == "" then
        return errResponse("invalid_argument", "demandId must be a non-empty string")
    end
    if type(changes) ~= "table" then
        return errResponse("invalid_argument", "changes must be a table")
    end

    local store = getDemandStore(svc)
    local existing = type(store) == "table" and type(store.byId) == "table" and store.byId[demandId] or nil
    if type(existing) == "table" and existing.sourceMod == "player" then
        return errResponse("forbidden_player_demand", "external service cannot mutate player-owned demands")
    end
    local now = getNow(svc)
    local okCall, demand, errCode = pcall(demandMod.update, store, demandId, changes, now)
    if not okCall then
        return errResponse("internal_error", tostring(demand))
    end
    if not demand then
        return errResponse(errCode or "update_failed", "failed to update demand: " .. tostring(errCode or "unknown"))
    end

    emitEvent(svc, eventsMod.TOPICS.DEMAND_UPDATED, demand, {
        now = now,
        sourceMod = demand.sourceMod,
        demandId = demand.demandId,
    })
    local releasedCount = 0
    if demand.status == "completed" then
        local rStore = getReservationStore(svc)
        local okRel, released = pcall(reservationMod.releaseByDemand, rStore, demandId, now)
        if okRel and type(released) == "table" then
            releasedCount = #released
            for i = 1, #released do
                local res = released[i]
                emitEvent(svc, eventsMod.TOPICS.RESERVATION_RELEASED, res, {
                    now = now,
                    sourceMod = res.sourceMod,
                    demandId = res.demandId,
                })
                notifyReservationMutated(svc, res, "release")
            end
        end
        emitEvent(svc, eventsMod.TOPICS.DEMAND_COMPLETED, demand, {
            now = now,
            sourceMod = demand.sourceMod,
            demandId = demand.demandId,
        })
    end
    notifyDemandMutated(svc, demand, "update")

    return okResponse({
        demand = demand,
        releasedReservations = releasedCount > 0 and releasedCount or nil,
    })
end

function impl.CancelDemand(svc, arg1)
    local demandId = extractStringField(arg1, "demandId")
    if type(demandId) ~= "string" or demandId == "" then
        return errResponse("invalid_argument", "demandId must be a non-empty string")
    end

    local dStore = getDemandStore(svc)
    local existing = type(dStore) == "table" and type(dStore.byId) == "table" and dStore.byId[demandId] or nil
    if type(existing) == "table" and existing.sourceMod == "player" then
        return errResponse("forbidden_player_demand", "external service cannot mutate player-owned demands")
    end
    local rStore = getReservationStore(svc)
    local now = getNow(svc)

    local okCall, demand, errCode = pcall(demandMod.cancel, dStore, demandId, now)
    if not okCall then
        return errResponse("internal_error", tostring(demand))
    end
    if not demand then
        return errResponse(errCode or "cancel_failed", "failed to cancel demand: " .. tostring(errCode or "unknown"))
    end

    local okRel, released = pcall(reservationMod.releaseByDemand, rStore, demandId, now)
    if not okRel or type(released) ~= "table" then
        released = {}
    end

    for i = 1, #released do
        local res = released[i]
        emitEvent(svc, eventsMod.TOPICS.RESERVATION_RELEASED, res, {
            now = now,
            sourceMod = res.sourceMod,
            demandId = res.demandId,
        })
        notifyReservationMutated(svc, res, "release")
    end

    emitEvent(svc, eventsMod.TOPICS.DEMAND_CANCELLED, demand, {
        now = now,
        sourceMod = demand.sourceMod,
        demandId = demand.demandId,
    })
    notifyDemandMutated(svc, demand, "cancel")

    return okResponse({
        demand = demand,
        releasedReservations = #released,
    })
end

function impl.PauseDemand(svc, arg1)
    local demandId = extractStringField(arg1, "demandId")
    if type(demandId) ~= "string" or demandId == "" then
        return errResponse("invalid_argument", "demandId must be a non-empty string")
    end

    local store = getDemandStore(svc)
    local existing = type(store) == "table" and type(store.byId) == "table" and store.byId[demandId] or nil
    if type(existing) == "table" and existing.sourceMod == "player" then
        return errResponse("forbidden_player_demand", "external service cannot mutate player-owned demands")
    end
    local now = getNow(svc)
    local okCall, demand, errCode = pcall(demandMod.pause, store, demandId, now)
    if not okCall then
        return errResponse("internal_error", tostring(demand))
    end
    if not demand then
        return errResponse(errCode or "pause_failed", "failed to pause demand: " .. tostring(errCode or "unknown"))
    end

    emitEvent(svc, eventsMod.TOPICS.DEMAND_UPDATED, demand, {
        now = now,
        sourceMod = demand.sourceMod,
        demandId = demand.demandId,
    })
    notifyDemandMutated(svc, demand, "pause")

    return okResponse({ demand = demand })
end

function impl.ResumeDemand(svc, arg1)
    local demandId = extractStringField(arg1, "demandId")
    if type(demandId) ~= "string" or demandId == "" then
        return errResponse("invalid_argument", "demandId must be a non-empty string")
    end

    local store = getDemandStore(svc)
    local existing = type(store) == "table" and type(store.byId) == "table" and store.byId[demandId] or nil
    if type(existing) == "table" and existing.sourceMod == "player" then
        return errResponse("forbidden_player_demand", "external service cannot mutate player-owned demands")
    end
    local now = getNow(svc)
    local okCall, demand, errCode = pcall(demandMod.resume, store, demandId, now)
    if not okCall then
        return errResponse("internal_error", tostring(demand))
    end
    if not demand then
        return errResponse(errCode or "resume_failed", "failed to resume demand: " .. tostring(errCode or "unknown"))
    end

    emitEvent(svc, eventsMod.TOPICS.DEMAND_UPDATED, demand, {
        now = now,
        sourceMod = demand.sourceMod,
        demandId = demand.demandId,
    })
    notifyDemandMutated(svc, demand, "resume")

    return okResponse({ demand = demand })
end

function impl.GetDemandStatus(svc, arg1)
    local store = getDemandStore(svc)
    if type(arg1) == "string" then
        if arg1 == "" then
            return errResponse("invalid_argument", "demandId must be non-empty")
        end
        local okCall, demand = pcall(demandMod.getStatus, store, arg1)
        if not okCall then
            return errResponse("internal_error", tostring(demand))
        end
        if not demand then
            return errResponse("demand_not_found", "demand not found: " .. arg1)
        end
        return okResponse({ demand = demand })
    elseif type(arg1) == "table" and arg1.demandId ~= nil then
        if type(arg1.demandId) ~= "string" or arg1.demandId == "" then
            return errResponse("invalid_argument", "demandId must be a non-empty string")
        end
        local okCall, demand = pcall(demandMod.getStatus, store, arg1.demandId)
        if not okCall then
            return errResponse("internal_error", tostring(demand))
        end
        if not demand then
            return errResponse("demand_not_found", "demand not found: " .. arg1.demandId)
        end
        return okResponse({ demand = demand })
    elseif arg1 == nil or type(arg1) == "table" then
        local okCall, list = pcall(demandMod.list, store, arg1)
        if not okCall then
            return errResponse("internal_error", tostring(list))
        end
        list = type(list) == "table" and list or {}
        return okResponse({
            demands = list,
            count = #list,
        })
    else
        return errResponse("invalid_argument", "expected demandId string, filter table, or nil")
    end
end

function impl.GetInventory(svc, scope)
    if scope ~= nil and type(scope) ~= "table" then
        return errResponse("invalid_argument", "scope must be a table or nil")
    end
    scope = scope or {}
    if scope.itemId ~= nil and (type(scope.itemId) ~= "string" or scope.itemId == "") then
        return errResponse("invalid_argument", "scope.itemId must be a non-empty string")
    end
    if scope.campId ~= nil and type(scope.campId) ~= "string" then
        return errResponse("invalid_argument", "scope.campId must be a string")
    end
    if scope.includeAbstract ~= nil and type(scope.includeAbstract) ~= "boolean" then
        return errResponse("invalid_argument", "scope.includeAbstract must be a boolean")
    end

    local snap = getSnapshot(svc)
    local rStore = getReservationStore(svc)
    local safetyFloors = resolveSafetyFloors(svc, snap)
    local campScope = normalizeCampId(scope.campId)
    local incomplete = (type(snap) ~= "table") or (snap.incomplete == true)
    local camps = campListFromSnapshot(snap)

    local abstractOut = nil
    if scope.includeAbstract == true then
        local absMap = {}
        local hasAbs = false
        for i = 1, #camps do
            local c = camps[i]
            if c.id and (campScope == "*" or c.id == campScope) then
                local avail = resolveCampAvailability(snap, c)
                local simVal = callAbstractSim(svc, c.id, avail, {
                    scope = "inventory",
                    itemId = scope.itemId,
                })
                if simVal ~= nil then
                    absMap[c.id] = simVal
                    hasAbs = true
                end
            end
        end
        if hasAbs then
            abstractOut = absMap
        end
    end

    if scope.itemId ~= nil then
        local itemId = scope.itemId
        local breakdown = reservationMod.getStockBreakdown(rStore, snap, itemId, campScope, safetyFloors)
        local byCamp = {}
        for i = 1, #camps do
            local c = camps[i]
            if c.id and (campScope == "*" or c.id == campScope) then
                local cb = reservationMod.getStockBreakdown(rStore, snap, itemId, c.id, safetyFloors)
                cb.availability = resolveCampAvailability(snap, c)
                byCamp[c.id] = cb
            end
        end
        return okResponse({
            incomplete = incomplete,
            scope = { itemId = itemId, campId = campScope },
            item = breakdown,
            items = { [itemId] = breakdown },
            byCamp = byCamp,
            abstract = abstractOut,
        })
    end

    local itemSet = {}
    if type(snap) == "table" then
        if campScope == "*" and type(snap.stock) == "table" then
            for itemId, qty in pairs(snap.stock) do
                if type(itemId) == "string" and isFiniteNumber(qty) and qty > 0 then
                    itemSet[itemId] = true
                end
            end
        end
        for i = 1, #camps do
            local c = camps[i]
            if c.id and (campScope == "*" or c.id == campScope) and type(c.stock) == "table" then
                for itemId, qty in pairs(c.stock) do
                    if type(itemId) == "string" and isFiniteNumber(qty) and qty > 0 then
                        itemSet[itemId] = true
                    end
                end
            end
        end
    end
    if type(rStore) == "table" and type(rStore.byId) == "table" then
        for _, r in pairs(rStore.byId) do
            if type(r) == "table" and (r.status == "active" or r.status == "partial")
                and (r.reservedQty or 0) > 0 and type(r.itemId) == "string"
                and (campScope == "*" or r.campId == campScope or r.campId == "*") then
                itemSet[r.itemId] = true
            end
        end
    end

    local itemKeys = {}
    for itemId in pairs(itemSet) do
        itemKeys[#itemKeys + 1] = itemId
    end
    table.sort(itemKeys)

    local items = {}
    for i = 1, #itemKeys do
        local itemId = itemKeys[i]
        items[itemId] = reservationMod.getStockBreakdown(rStore, snap, itemId, campScope, safetyFloors)
    end

    local byCamp = {}
    for i = 1, #camps do
        local c = camps[i]
        if c.id and (campScope == "*" or c.id == campScope) then
            local campItems = {}
            if type(c.stock) == "table" then
                for itemId, qty in pairs(c.stock) do
                    if type(itemId) == "string" and isFiniteNumber(qty) and qty > 0 then
                        campItems[itemId] = reservationMod.getStockBreakdown(rStore, snap, itemId, c.id, safetyFloors)
                    end
                end
            end
            byCamp[c.id] = {
                campId = c.id,
                name = tostring(c.name or c.id),
                availability = resolveCampAvailability(snap, c),
                items = campItems,
            }
        end
    end

    return okResponse({
        incomplete = incomplete,
        scope = { campId = campScope },
        items = items,
        byCamp = byCamp,
        abstract = abstractOut,
    })
end

function impl.GetCapacity(svc, scope)
    if scope ~= nil and type(scope) ~= "table" then
        return errResponse("invalid_argument", "scope must be a table or nil")
    end
    scope = scope or {}
    if scope.campId ~= nil and type(scope.campId) ~= "string" then
        return errResponse("invalid_argument", "scope.campId must be a string")
    end
    if scope.includeAbstract ~= nil and type(scope.includeAbstract) ~= "boolean" then
        return errResponse("invalid_argument", "scope.includeAbstract must be a boolean")
    end

    local snap = getSnapshot(svc)
    local incomplete = (type(snap) ~= "table") or (snap.incomplete == true)
    local campScope = normalizeCampId(scope.campId)
    local workforce = getWorkforce(svc)
    local planOpts = getPlanOptions(svc, snap)
    local deliveries = getDeliveries(svc)

    local suitPowerByCamp = {}
    if type(planOpts.campSuitabilityPower) == "table" then
        suitPowerByCamp = planOpts.campSuitabilityPower
    elseif workforceMod and type(workforceMod.campSuitabilityPower) == "function" and workforce then
        local okSp, sp = pcall(workforceMod.campSuitabilityPower, workforce)
        if okSp and type(sp) == "table" then
            suitPowerByCamp = sp
        end
    end

    local campRoles = type(planOpts.campRoles) == "table" and planOpts.campRoles or {}

    local stationStats = {}
    if type(snap) == "table" and type(snap.stations) == "table" then
        for _, st in ipairs(snap.stations) do
            if type(st) == "table" and type(st.camp) == "string" then
                local stat = stationStats[st.camp]
                if not stat then
                    stat = { total = 0, idle = 0, busy = 0 }
                    stationStats[st.camp] = stat
                end
                stat.total = stat.total + 1
                if st.idle == true then
                    stat.idle = stat.idle + 1
                else
                    stat.busy = stat.busy + 1
                end
            end
        end
    end

    local genStats = {}
    if type(snap) == "table" and type(snap.generators) == "table" then
        for _, gen in ipairs(snap.generators) do
            if type(gen) == "table" and type(gen.camp) == "string" then
                local gs = genStats[gen.camp]
                if not gs then
                    gs = { count = 0, minRatio = nil }
                    genStats[gen.camp] = gs
                end
                gs.count = gs.count + 1
                local ratio = nil
                if isFiniteNumber(gen.energyRatio) then
                    ratio = gen.energyRatio
                elseif isFiniteNumber(gen.storedRatio) then
                    ratio = gen.storedRatio
                elseif isFiniteNumber(gen.storedEnergy) and isFiniteNumber(gen.maxEnergy) and gen.maxEnergy > 0 then
                    ratio = gen.storedEnergy / gen.maxEnergy
                end
                if ratio ~= nil then
                    if gs.minRatio == nil or ratio < gs.minRatio then
                        gs.minRatio = ratio
                    end
                end
            end
        end
    end

    local activeOrdersByCamp = {}
    local okOrders, orderList = pcall(journal.listOrders, deliveries)
    if okOrders and type(orderList) == "table" then
        for i = 1, #orderList do
            local rec = orderList[i]
            if type(rec) == "table" then
                if rec.kind == "T" then
                    if type(rec.first) == "string" then
                        activeOrdersByCamp[rec.first] = (activeOrdersByCamp[rec.first] or 0) + 1
                    end
                    if type(rec.second) == "string" and rec.second ~= rec.first then
                        activeOrdersByCamp[rec.second] = (activeOrdersByCamp[rec.second] or 0) + 1
                    end
                elseif type(rec.second) == "string" then
                    activeOrdersByCamp[rec.second] = (activeOrdersByCamp[rec.second] or 0) + 1
                end
            end
        end
    end

    local campsOut = {}
    local campList = campListFromSnapshot(snap)
    for i = 1, #campList do
        local c = campList[i]
        if c.id and (campScope == "*" or c.id == campScope) then
            local cid = c.id
            local stStat = stationStats[cid]
            local stationCount = stStat and stStat.total or (tonumber(c.stationCount) or 0)
            local idleStations = stStat and stStat.idle or 0
            local busyStations = stStat and stStat.busy or 0
            local gStat = genStats[cid]
            local availability = resolveCampAvailability(snap, c)
            local absData = nil
            if scope.includeAbstract == true then
                absData = callAbstractSim(svc, cid, availability, { scope = "capacity" })
            end

            campsOut[cid] = {
                campId = cid,
                name = tostring(c.name or cid),
                availability = availability,
                chestCount = tonumber(c.chestCount) or 0,
                stationCount = stationCount,
                idleStations = idleStations,
                busyStations = busyStations,
                generatorCount = gStat and gStat.count or 0,
                minEnergyRatio = gStat and gStat.minRatio or nil,
                suitabilityPower = suitPowerByCamp[cid] or {},
                activeOrderCount = activeOrdersByCamp[cid] or 0,
                role = campRoles[cid] or c.role or "general",
                abstract = absData,
            }
        end
    end

    return okResponse({
        camps = campsOut,
        incomplete = incomplete,
    })
end

function impl.EstimateProduction(svc, request)
    if type(request) ~= "table" then
        return errResponse("invalid_argument", "request must be a table")
    end
    if type(request.itemId) ~= "string" or request.itemId == "" then
        return errResponse("invalid_argument", "request.itemId must be a non-empty string")
    end
    local quantity = parseStrictInt(request.quantity, 1, MAX_TRANSFER_AMOUNT)
    if not quantity then
        return errResponse("invalid_argument", "request.quantity must be an integer between 1 and " .. MAX_TRANSFER_AMOUNT)
    end
    if request.campId ~= nil and type(request.campId) ~= "string" then
        return errResponse("invalid_argument", "request.campId must be a string")
    end
    if request.includeAbstract ~= nil and type(request.includeAbstract) ~= "boolean" then
        return errResponse("invalid_argument", "request.includeAbstract must be a boolean")
    end

    if not planner or type(planner.simulateGoal) ~= "function" then
        return errResponse("planner_unavailable", "industrial_planner.simulateGoal is not available")
    end

    local snap = getSnapshot(svc)
    if type(snap) ~= "table" then
        return errResponse("snapshot_unavailable", "snapshot is not available")
    end

    local campId = normalizeCampId(request.campId)
    local simOpts = getPlanOptions(svc, snap)
    local goal = {
        itemId = request.itemId,
        target = quantity,
        campId = campId,
    }

    local okSim, sim = pcall(planner.simulateGoal, snap, goal, simOpts)
    if not okSim or type(sim) ~= "table" then
        return errResponse("simulation_failed", tostring(sim))
    end

    local abstractHint = nil
    if request.includeAbstract == true then
        local camp = campId ~= "*" and findCampInSnapshot(snap, campId) or nil
        local avail = camp and resolveCampAvailability(snap, camp) or (snap.incomplete and "degraded" or "loaded")
        abstractHint = callAbstractSim(svc, campId, avail, {
            scope = "estimate",
            itemId = request.itemId,
            quantity = quantity,
        })
    end

    return okResponse({
        craftableNow = sim.craftableNow or 0,
        totalDeficit = sim.totalDeficit or 0,
        steps = sim.steps or {},
        transfers = sim.transfers or {},
        bottlenecks = sim.bottlenecks or {},
        etaSec = sim.etaSec,
        etaConfidence = sim.etaConfidence or "unknown",
        abstractHint = abstractHint,
    })
end

function impl.RequestTransfer(svc, request)
    if type(request) ~= "table" then
        return errResponse("invalid_argument", "request must be a table")
    end

    local sourceCamp = request.sourceCamp
    local destCamp = request.destCamp
    local itemId = request.itemId
    local amount = parseStrictInt(request.amount, 1, MAX_TRANSFER_AMOUNT)
    local sourceMod = request.sourceMod == nil and "external" or request.sourceMod

    if type(sourceCamp) ~= "string" or sourceCamp == "" or sourceCamp == "*" then
        return errResponse("invalid_argument", "sourceCamp must be a specific camp ID")
    end
    if type(destCamp) ~= "string" or destCamp == "" or destCamp == "*" then
        return errResponse("invalid_argument", "destCamp must be a specific camp ID")
    end
    if sourceCamp == destCamp then
        return errResponse("invalid_argument", "sourceCamp and destCamp must differ")
    end
    if type(itemId) ~= "string" or #itemId == 0 or #itemId > 96 or not itemId:match("^[%w_%-]+$") then
        return errResponse("invalid_argument", "invalid itemId")
    end
    if not amount then
        return errResponse("invalid_argument", "amount must be an integer between 1 and " .. MAX_TRANSFER_AMOUNT)
    end
    if type(sourceMod) ~= "string" or #sourceMod == 0 or #sourceMod > 48 or not sourceMod:match("^[%w_%-]+$") then
        return errResponse("invalid_argument", "invalid sourceMod")
    end

    local reservationId = nil
    if request.reservationId ~= nil and request.reservationId ~= "" then
        if type(request.reservationId) ~= "string" or #request.reservationId > 96 or hasControlOrTab(request.reservationId) then
            return errResponse("invalid_argument", "invalid reservationId")
        end
        reservationId = request.reservationId
    end

    local demandId = nil
    if request.demandId ~= nil and request.demandId ~= "" then
        if type(request.demandId) ~= "string" or #request.demandId > 96 or hasControlOrTab(request.demandId) then
            return errResponse("invalid_argument", "invalid demandId")
        end
        demandId = request.demandId
    end

    local idempotencyKey = nil
    local idemFull = nil
    if request.idempotencyKey ~= nil and request.idempotencyKey ~= "" then
        if type(request.idempotencyKey) ~= "string" or #request.idempotencyKey > 128
            or hasControlOrTab(request.idempotencyKey) then
            return errResponse("invalid_argument", "invalid idempotencyKey")
        end
        idempotencyKey = request.idempotencyKey
        idemFull = sourceMod .. "|" .. idempotencyKey
        local cached = svc.transferIdempotency[idemFull]
        if cached then
            local dup = shallowCopy(cached)
            dup.deduplicated = true
            return okResponse(dup)
        end
    end

    local snap = getSnapshot(svc)
    if type(snap) ~= "table" or snap.incomplete == true then
        return errResponse("snapshot_incomplete", "snapshot is missing or incomplete")
    end

    local srcObj = findCampInSnapshot(snap, sourceCamp)
    local dstObj = findCampInSnapshot(snap, destCamp)
    if not srcObj or resolveCampAvailability(snap, srcObj, sourceCamp) == "unloaded_or_inaccessible" then
        return errResponse("unloaded_base", "source camp is unloaded or inaccessible: " .. sourceCamp)
    end
    if not dstObj or resolveCampAvailability(snap, dstObj, destCamp) == "unloaded_or_inaccessible" then
        return errResponse("unloaded_base", "destination camp is unloaded or inaccessible: " .. destCamp)
    end

    if journal.holdsStock(snap, itemId, sourceCamp) or journal.holdsStock(snap, itemId, destCamp) then
        return errResponse("stock_held_by_order", "stock is currently held by an active delivery order")
    end

    local rStore = getReservationStore(svc)
    local safetyFloors = resolveSafetyFloors(svc, snap)
    local breakdown = reservationMod.getStockBreakdown(rStore, snap, itemId, sourceCamp, safetyFloors)
    local avail = breakdown.available or 0

    if reservationId then
        local r = (type(rStore) == "table" and type(rStore.byId) == "table") and rStore.byId[reservationId] or nil
        if type(r) ~= "table" then
            return errResponse("reservation_not_found", "reservation not found: " .. reservationId)
        end
        if r.sourceMod ~= sourceMod then
            return errResponse("forbidden_reservation", "reservation does not belong to sourceMod: " .. sourceMod)
        end
        if (r.status ~= "active" and r.status ~= "partial") or (r.reservedQty or 0) <= 0 then
            return errResponse("reservation_not_active", "reservation is not active: " .. reservationId)
        end
        if r.itemId ~= itemId then
            return errResponse("reservation_mismatch", "reservation item mismatch")
        end
        if r.campId ~= sourceCamp and r.campId ~= "*" then
            return errResponse("reservation_mismatch", "reservation camp mismatch")
        end

        local otherCampReservedAtSource = 0
        if type(rStore.byId) == "table" then
            for _, other in pairs(rStore.byId) do
                if type(other) == "table" and other.reservationId ~= reservationId
                    and (other.status == "active" or other.status == "partial")
                    and (other.reservedQty or 0) > 0
                    and other.itemId == itemId and other.campId == sourceCamp then
                    otherCampReservedAtSource = otherCampReservedAtSource + other.reservedQty
                end
            end
        end

        local actualAtSource = breakdown.actual or 0
        local safetyAtSource = breakdown.safetyReserve or 0
        local reservedAtSource = breakdown.reserved or 0
        local unconfAtSource = breakdown.unconfirmedDelivery or 0
        local maxPhysicalAtSource = math.max(0, actualAtSource - safetyAtSource - otherCampReservedAtSource - unconfAtSource)
        local ownContrib
        if r.campId == sourceCamp then
            ownContrib = math.min(r.reservedQty or 0, reservedAtSource)
        else
            local globalSpillAtSource = math.max(0, reservedAtSource - otherCampReservedAtSource)
            ownContrib = math.min(r.reservedQty or 0, globalSpillAtSource, maxPhysicalAtSource)
        end
        local usableAtSource = math.max(0, actualAtSource - safetyAtSource - math.max(0, reservedAtSource - ownContrib) - unconfAtSource)
        avail = math.min(usableAtSource, maxPhysicalAtSource)
    end

    if avail < amount then
        return errResponse("insufficient_stock", "insufficient available stock at source camp " .. sourceCamp)
    end

    local now = getNow(svc)
    local cleanReq = {
        sourceCamp = sourceCamp,
        destCamp = destCamp,
        itemId = itemId,
        amount = amount,
        reservationId = reservationId,
        demandId = demandId,
        idempotencyKey = idempotencyKey,
        sourceMod = sourceMod,
        queuedAt = now,
    }

    local result
    if type(svc.deps.enqueueTransfer) == "function" then
        local okEnq, resOrNil, errCode, errMsg = pcall(svc.deps.enqueueTransfer, cleanReq)
        if not okEnq then
            return errResponse("internal_error", tostring(resOrNil))
        end
        if type(resOrNil) ~= "table" then
            return errResponse(errCode or "transfer_rejected", errMsg or tostring(errCode or "transfer rejected"))
        end
        result = shallowCopy(resOrNil)
        result.status = result.status or "queued"
        result.deduplicated = false
    else
        local transferId = "xfr_" .. tostring(svc.nextTransferSeq) .. "_" .. sourceMod
        svc.nextTransferSeq = svc.nextTransferSeq + 1
        cleanReq.transferRequestId = transferId
        cleanReq.status = "queued"
        svc.pendingTransfers[#svc.pendingTransfers + 1] = cleanReq
        result = {
            transferRequestId = transferId,
            status = "queued",
            deduplicated = false,
        }
    end

    if idemFull then
        cacheBounded(svc.transferIdempotency, svc.transferIdempotencyOrder, idemFull, shallowCopy(result), MAX_TRANSFER_IDEM_ENTRIES)
    end

    return okResponse(result)
end

function impl.ReserveResources(svc, request)
    if type(request) ~= "table" then
        return errResponse("invalid_argument", "request must be a table")
    end

    local rStore = getReservationStore(svc)
    local snap = getSnapshot(svc)
    local safetyFloors = resolveSafetyFloors(svc, snap)
    local now = getNow(svc)

    local existedBefore = false
    if type(request.sourceMod) == "string" and type(request.idempotencyKey) == "string"
        and request.idempotencyKey ~= "" and type(rStore.idempotency) == "table" then
        local existingId = rStore.idempotency[request.sourceMod .. "|" .. request.idempotencyKey]
        if existingId and type(rStore.byId) == "table" and rStore.byId[existingId] ~= nil then
            existedBefore = true
        end
    end

    local okCall, res, events, errCode = pcall(reservationMod.reserve, rStore, snap, request, now, safetyFloors)
    if not okCall then
        return errResponse("internal_error", tostring(res))
    end
    if not res then
        return errResponse(errCode or "reserve_failed", "failed to reserve resources: " .. tostring(errCode or "unknown"))
    end

    events = type(events) == "table" and events or {}
    for i = 1, #events do
        local ev = events[i]
        emitEvent(svc, eventsMod.TOPICS.RESERVATION_PREEMPTED, ev, {
            now = now,
            sourceMod = ev.sourceMod,
            demandId = ev.demandId,
        })
    end

    if not existedBefore then
        emitEvent(svc, eventsMod.TOPICS.RESERVATION_CREATED, res, {
            now = now,
            sourceMod = res.sourceMod,
            demandId = res.demandId,
        })
        notifyReservationMutated(svc, res, "reserve")
    end

    return okResponse({
        reservation = res,
        preempted = #events,
        deduplicated = existedBefore,
    })
end

function impl.ReleaseReservation(svc, arg1)
    local reservationId = extractStringField(arg1, "reservationId")
    if type(reservationId) ~= "string" or reservationId == "" then
        return errResponse("invalid_argument", "reservationId must be a non-empty string")
    end

    local rStore = getReservationStore(svc)
    local now = getNow(svc)
    local okCall, res, errCode = pcall(reservationMod.release, rStore, reservationId, now)
    if not okCall then
        return errResponse("internal_error", tostring(res))
    end
    if not res then
        return errResponse(errCode or "release_failed", "failed to release reservation: " .. tostring(errCode or "unknown"))
    end

    emitEvent(svc, eventsMod.TOPICS.RESERVATION_RELEASED, res, {
        now = now,
        sourceMod = res.sourceMod,
        demandId = res.demandId,
    })
    notifyReservationMutated(svc, res, "release")

    return okResponse({ reservation = res })
end

function impl.CommitReservation(svc, arg1, arg2)
    local reservationId, amount
    if type(arg1) == "table" and arg2 == nil then
        reservationId = arg1.reservationId
        amount = arg1.amount
    else
        reservationId = arg1
        amount = arg2
    end

    if type(reservationId) ~= "string" or reservationId == "" then
        return errResponse("invalid_argument", "reservationId must be a non-empty string")
    end
    if amount ~= nil and not parseStrictInt(amount, 1, MAX_TRANSFER_AMOUNT) then
        return errResponse("invalid_argument", "amount must be a positive integer")
    end

    local rStore = getReservationStore(svc)
    local now = getNow(svc)
    local okCall, res, errCode = pcall(reservationMod.commit, rStore, reservationId, amount, now)
    if not okCall then
        return errResponse("internal_error", tostring(res))
    end
    if not res then
        return errResponse(errCode or "commit_failed", "failed to commit reservation: " .. tostring(errCode or "unknown"))
    end

    emitEvent(svc, eventsMod.TOPICS.RESERVATION_COMMITTED, res, {
        now = now,
        sourceMod = res.sourceMod,
        demandId = res.demandId,
    })
    notifyReservationMutated(svc, res, "commit")

    return okResponse({ reservation = res })
end

function impl.SubscribeEvents(svc, eventTypeOrReq, callback)
    local bus = getEventBus(svc)
    local filter = eventTypeOrReq
    local subscriberId = nil
    local cb = callback

    if type(eventTypeOrReq) == "table" and callback == nil then
        if eventTypeOrReq.callback ~= nil then
            cb = eventTypeOrReq.callback
        end
        if eventTypeOrReq.subscriberId ~= nil then
            subscriberId = eventTypeOrReq.subscriberId
        end
        if eventTypeOrReq.eventType ~= nil then
            filter = eventTypeOrReq.eventType
        elseif eventTypeOrReq.filter ~= nil then
            filter = eventTypeOrReq.filter
        elseif eventTypeOrReq.topics ~= nil then
            filter = eventTypeOrReq.topics
        else
            filter = "*"
        end
    end

    if cb ~= nil and type(cb) ~= "function" then
        return errResponse("invalid_argument", "callback must be a function")
    end

    if type(cb) == "function" then
        local okSub, subId, errCode = pcall(eventsMod.subscribe, bus, subscriberId, filter, cb)
        if not okSub then
            return errResponse("internal_error", tostring(subId))
        end
        if not subId then
            return errResponse(errCode or "subscribe_failed", "failed to subscribe: " .. tostring(errCode or "unknown"))
        end
        return okResponse({
            subscriptionId = subId,
            mode = "callback",
            cursorSeq = bus.seq or 0,
            sessionToken = svc.sessionToken,
        })
    end

    if eventTypeOrReq ~= nil and type(eventTypeOrReq) ~= "string" and type(eventTypeOrReq) ~= "table" then
        return errResponse("invalid_argument", "eventTypeOrReq must be a string, table, or nil")
    end

    return okResponse({
        mode = "ring_buffer",
        cursorSeq = bus.seq or 0,
        ringSize = bus.ringSize or 64,
        sessionToken = svc.sessionToken,
        keyPrefix = "PIC_EVT_",
        seqKey = "PIC_EVT_SEQ",
    })
end

function impl.UnsubscribeEvents(svc, arg1)
    local subscriptionId = extractStringField(arg1, "subscriptionId")
    if type(subscriptionId) ~= "string" or subscriptionId == "" then
        return errResponse("invalid_argument", "subscriptionId must be a non-empty string")
    end

    local bus = getEventBus(svc)
    local okUnsub, removed = pcall(eventsMod.unsubscribe, bus, subscriptionId)
    if not okUnsub then
        return errResponse("internal_error", tostring(removed))
    end

    return okResponse({
        subscriptionId = subscriptionId,
        unsubscribed = (removed == true),
    })
end

-- ============================================================================
-- Method Invocation & GameThread Dispatch
-- ============================================================================

local function invokeMethod(svc, methodName, a, b)
    local fn = impl[methodName]
    if type(fn) ~= "function" then
        return errResponse("unknown_method", "unknown method: " .. tostring(methodName))
    end

    if MUTATING_METHODS[methodName] and svc.state == "transitioning" then
        return errResponse("service_unavailable", "world transition or initialization in progress")
    end

    if MUTATING_METHODS[methodName] and not isInGameThread(svc) then
        local mutationId = "mut_" .. tostring(svc.nextMutationSeq)
        svc.nextMutationSeq = svc.nextMutationSeq + 1
        svc.pendingMutations[#svc.pendingMutations + 1] = {
            mutationId = mutationId,
            method = methodName,
            a = a,
            b = b,
            queuedAt = getNow(svc),
        }
        return okResponse({
            queued = true,
            mutationId = mutationId,
            method = methodName,
        })
    end

    local okCall, res = pcall(fn, svc, a, b)
    if not okCall then
        safeLog(svc, "service method " .. methodName .. " error: " .. tostring(res))
        return errResponse("internal_error", tostring(res))
    end
    if type(res) ~= "table" then
        return errResponse("internal_error", "invalid service response")
    end
    return res
end

function M.pumpMutations(svc, maxItems)
    if type(svc) ~= "table" or type(svc.pendingMutations) ~= "table" then
        return 0, {}
    end
    local limit = parseStrictInt(maxItems, 1, 1000) or 32
    local prevFlag = svc.inGameThread
    svc.inGameThread = true
    local results = {}
    local processed = 0
    local okLoop = pcall(function()
        while processed < limit and #svc.pendingMutations > 0 do
            local entry = table.remove(svc.pendingMutations, 1)
            local res = invokeMethod(svc, entry.method, entry.a, entry.b)
            results[#results + 1] = {
                mutationId = entry.mutationId,
                method = entry.method,
                response = res,
            }
            processed = processed + 1
        end
    end)
    svc.inGameThread = prevFlag
    if not okLoop then
        return processed, results
    end
    return processed, results
end

local function attachMethods(target, svc)
    for i = 1, #M.METHODS do
        local name = M.METHODS[i]
        target[name] = function(a, b, c)
            -- Support both target:Method(...) and target.Method(...) seamlessly.
            if a == target or a == svc then
                return invokeMethod(svc, name, b, c)
            end
            return invokeMethod(svc, name, a, b)
        end
    end
    return target
end

function M.createFacade(svc)
    if type(svc) ~= "table" then
        return nil
    end
    local facade = {
        API_VERSION = M.API_VERSION,
        MOD_VERSION = M.MOD_VERSION,
        PROTOCOL = M.PROTOCOL,
    }
    return attachMethods(facade, svc)
end

function M.new(deps)
    deps = type(deps) == "table" and deps or {}
    local sessionToken = "session_1"
    if type(deps.sessionToken) == "string" and deps.sessionToken ~= "" then
        sessionToken = deps.sessionToken
    end
    local initialState
    if type(deps.initialState) == "string" and deps.initialState ~= "" then
        initialState = deps.initialState
    elseif type(deps.state) == "string" and deps.state ~= "" then
        initialState = deps.state
    elseif deps.modRef == nil and deps.requireProfileBootstrap ~= true then
        initialState = "ready"
    else
        initialState = "transitioning"
    end

    local svc = {
        deps = deps,
        state = initialState,
        sessionToken = sessionToken,
        modRef = deps.modRef,
        inGameThread = (deps.inGameThread == nil) and true or deps.inGameThread,
        lastRpcReqSeq = 0,
        rpcResSeq = 0,
        seenRpcReqIds = {},
        seenRpcReqOrder = {},
        transferIdempotency = {},
        transferIdempotencyOrder = {},
        pendingTransfers = {},
        nextTransferSeq = 1,
        pendingMutations = {},
        nextMutationSeq = 1,
        lastInventorySummaryAt = 0,
        _demandStore = nil,
        _reservationStore = nil,
        _eventBus = nil,
    }

    attachMethods(svc, svc)
    return svc
end

-- ============================================================================
-- Cross-MOD ModRef Discovery, Summary & JSON-RPC Bridge
-- ============================================================================

function M.publishDiscovery(svc, modRef)
    if type(svc) ~= "table" then
        return false
    end
    local m = modRef or svc.modRef
    if not canUseModRef(m) then
        return false
    end

    local bus = getEventBus(svc)
    local capEnv = impl.GetCapabilities(svc)
    local capJson, err = json.encode(capEnv.data, {
        sanitize = true,
        sortKeys = true,
        maxBytes = M.MAX_RPC_BYTES,
    })
    if not capJson then
        safeLog(svc, "publishDiscovery capabilities encode failed: " .. tostring(err))
        capJson = "{}"
    end

    local ok = true
    ok = safeSetSharedVar(m, "PIC_API_VERSION", M.API_VERSION) and ok
    ok = safeSetSharedVar(m, "PIC_MOD_VERSION", M.MOD_VERSION) and ok
    ok = safeSetSharedVar(m, "PIC_PROTOCOL", M.PROTOCOL) and ok
    ok = safeSetSharedVar(m, "PIC_SESSION_TOKEN", svc.sessionToken) and ok
    ok = safeSetSharedVar(m, "PIC_STATE", svc.state) and ok
    ok = safeSetSharedVar(m, "PIC_RPC_SLOTS", M.RPC_SLOTS) and ok
    ok = safeSetSharedVar(m, "PIC_EVT_RING_SIZE", (bus and bus.ringSize) or 64) and ok
    ok = safeSetSharedVar(m, "PIC_CAPABILITIES", capJson) and ok
    return ok
end

function M.publishInventorySummary(svc, modRef, snapshot)
    if type(svc) ~= "table" then
        return false, "invalid_service"
    end
    local m = modRef or svc.modRef
    if not canUseModRef(m) then
        return false, "invalid_modref"
    end

    local snap = type(snapshot) == "table" and snapshot or getSnapshot(svc)
    local rStore = getReservationStore(svc)
    local safetyFloors = resolveSafetyFloors(svc, snap)
    local now = getNow(svc)

    local campsOut = {}
    local campList = campListFromSnapshot(snap)
    for i = 1, #campList do
        local c = campList[i]
        if c.id then
            campsOut[c.id] = {
                name = tostring(c.name or c.id),
                availability = resolveCampAvailability(snap, c),
                chestCount = tonumber(c.chestCount) or 0,
                stationCount = tonumber(c.stationCount) or 0,
            }
        end
    end

    local itemSet = {}
    if type(snap) == "table" and type(snap.stock) == "table" then
        for itemId, qty in pairs(snap.stock) do
            if type(itemId) == "string" and isFiniteNumber(qty) and qty > 0 then
                itemSet[itemId] = true
            end
        end
    end
    for i = 1, #campList do
        local c = campList[i]
        if type(c.stock) == "table" then
            for itemId, qty in pairs(c.stock) do
                if type(itemId) == "string" and isFiniteNumber(qty) and qty > 0 then
                    itemSet[itemId] = true
                end
            end
        end
    end

    local itemKeys = {}
    for itemId in pairs(itemSet) do
        itemKeys[#itemKeys + 1] = itemId
    end
    table.sort(itemKeys)

    local stockOut = {}
    for i = 1, #itemKeys do
        local itemId = itemKeys[i]
        local bd = reservationMod.getStockBreakdown(rStore, snap, itemId, "*", safetyFloors)
        stockOut[itemId] = {
            actual = bd.actual,
            reserved = bd.reserved,
            available = bd.available,
        }
    end

    local payload = {
        apiVersion = M.API_VERSION,
        sessionToken = svc.sessionToken,
        at = now,
        incomplete = (type(snap) ~= "table") or (snap.incomplete == true),
        camps = campsOut,
        stock = stockOut,
        truncated = false,
    }

    local encoded = json.encode(payload, {
        sanitize = true,
        sortKeys = true,
        maxBytes = MAX_INVENTORY_SUMMARY_BYTES,
    })

    -- If payload exceeds 32KB budget, deterministically trim stock entries until it fits.
    if not encoded then
        payload.truncated = true
        local lo, hi = 0, #itemKeys
        local bestEncoded = nil
        while lo <= hi do
            local mid = math.floor((lo + hi) / 2)
            local trimmed = {}
            for i = 1, mid do
                local itemId = itemKeys[i]
                trimmed[itemId] = stockOut[itemId]
            end
            payload.stock = trimmed
            local cand = json.encode(payload, {
                sanitize = true,
                sortKeys = true,
                maxBytes = MAX_INVENTORY_SUMMARY_BYTES,
            })
            if cand then
                bestEncoded = cand
                lo = mid + 1
            else
                hi = mid - 1
            end
        end
        encoded = bestEncoded
    end

    if not encoded then
        payload.camps = {}
        payload.stock = {}
        payload.truncated = true
        encoded = json.encode(payload, {
            sanitize = true,
            sortKeys = true,
            maxBytes = MAX_INVENTORY_SUMMARY_BYTES,
        })
    end

    if not encoded then
        return false, "encode_failed"
    end

    local ok = safeSetSharedVar(m, "PIC_INVENTORY_SUMMARY", encoded)
    if ok then
        svc.lastInventorySummaryAt = now
        return true, #encoded
    end
    return false, "set_shared_var_failed"
end

local function writeRpcResponse(svc, modRef, slot, encodedResponse)
    local resKey = "PIC_RPC_RES_" .. tostring(slot)
    -- Write response payload FIRST, then increment sequence number LAST to prevent torn reads.
    local okBody = safeSetSharedVar(modRef, resKey, encodedResponse)
    if not okBody then
        return false
    end
    local existingSeq = tonumber(safeGetSharedVar(modRef, "PIC_RPC_RES_SEQ")) or 0
    local nextSeq = math.max(svc.rpcResSeq or 0, math.floor(existingSeq)) + 1
    svc.rpcResSeq = nextSeq
    return safeSetSharedVar(modRef, "PIC_RPC_RES_SEQ", nextSeq)
end

local function encodeRpcResponse(reqId, sessionToken, env)
    local rpcObj = {
        reqId = reqId,
        sessionToken = sessionToken,
        ok = (env.ok == true),
        apiVersion = M.API_VERSION,
        data = env.data,
        error = env.error,
    }
    local encoded, err = json.encode(rpcObj, {
        sanitize = true,
        sortKeys = true,
        maxBytes = M.MAX_RPC_BYTES,
    })
    if encoded then
        return encoded
    end
    local fallback = {
        reqId = reqId,
        sessionToken = sessionToken,
        ok = false,
        apiVersion = M.API_VERSION,
        error = {
            code = "response_too_large",
            message = tostring(err or "encoded response exceeded limit"),
        },
    }
    return json.encode(fallback, {
        sanitize = true,
        sortKeys = true,
        maxBytes = 4096,
    }) or '{"ok":false,"error":{"code":"encode_failed","message":"encode failed"}}'
end

local function processSingleRpcSlot(svc, modRef, slot, raw)
    local reqObj, decodeErr = json.decode(raw, { maxBytes = M.MAX_RPC_BYTES })
    if type(reqObj) ~= "table" then
        local enc = encodeRpcResponse(nil, svc.sessionToken,
            errResponse("invalid_json", tostring(decodeErr or "malformed JSON request")))
        writeRpcResponse(svc, modRef, slot, enc)
        return
    end

    local reqId = reqObj.reqId
    local validReqId = (type(reqId) == "string" and reqId ~= "") or isFiniteNumber(reqId)
    if not validReqId then
        local enc = encodeRpcResponse(nil, svc.sessionToken,
            errResponse("invalid_argument", "missing or invalid reqId"))
        writeRpcResponse(svc, modRef, slot, enc)
        return
    end

    if reqObj.sessionToken ~= svc.sessionToken then
        local enc = encodeRpcResponse(reqId, svc.sessionToken,
            errResponse("session_mismatch", "session token mismatch"))
        writeRpcResponse(svc, modRef, slot, enc)
        return
    end

    local method = reqObj.method
    if type(method) ~= "string" or not METHOD_SET[method] then
        local enc = encodeRpcResponse(reqId, svc.sessionToken,
            errResponse("unknown_method", "unknown or invalid method: " .. tostring(method)))
        writeRpcResponse(svc, modRef, slot, enc)
        return
    end

    local params = reqObj.params
    if params ~= nil and type(params) ~= "table" then
        local enc = encodeRpcResponse(reqId, svc.sessionToken,
            errResponse("invalid_argument", "params must be a table or null"))
        writeRpcResponse(svc, modRef, slot, enc)
        return
    end

    local reqKey = tostring(reqId)
    local cached = svc.seenRpcReqIds[reqKey]
    if cached ~= nil then
        writeRpcResponse(svc, modRef, slot, cached)
        return
    end

    -- Propagate envelope sourceMod if omitted inside params for convenience.
    if type(params) == "table" and params.sourceMod == nil
        and type(reqObj.sourceMod) == "string" and reqObj.sourceMod ~= "" then
        params = shallowCopy(params)
        params.sourceMod = reqObj.sourceMod
    end

    local env = invokeMethod(svc, method, params, nil)
    local encoded = encodeRpcResponse(reqId, svc.sessionToken, env)
    cacheBounded(svc.seenRpcReqIds, svc.seenRpcReqOrder, reqKey, encoded, MAX_RPC_DEDUP_ENTRIES)
    writeRpcResponse(svc, modRef, slot, encoded)
end

function M.pumpRpc(svc, modRef, now)
    if type(svc) ~= "table" then
        return 0
    end
    local m = modRef or svc.modRef
    if not canUseModRef(m) then
        return 0
    end

    -- Ultra-fast idle path: single integer read when no requests have arrived.
    local reqSeq = safeGetSharedVar(m, "PIC_RPC_REQ_SEQ")
    if reqSeq == nil or reqSeq == svc.lastRpcReqSeq then
        return 0
    end

    local processed = 0
    local remainingFound = false
    local prevInGameThread = svc.inGameThread
    svc.inGameThread = true

    local okScan = pcall(function()
        for slot = 0, M.RPC_SLOTS - 1 do
            local reqKey = "PIC_RPC_REQ_" .. tostring(slot)
            local raw = safeGetSharedVar(m, reqKey)
            if type(raw) == "string" and raw ~= "" then
                if processed >= M.MAX_RPC_PER_TICK then
                    remainingFound = true
                    break
                end
                safeSetSharedVar(m, reqKey, "")
                processSingleRpcSlot(svc, m, slot, raw)
                processed = processed + 1
            end
        end
    end)

    svc.inGameThread = prevInGameThread

    if okScan and not remainingFound then
        svc.lastRpcReqSeq = reqSeq
    end
    return processed
end

function M.resetSession(svc, newSessionToken, modRef)
    if type(svc) ~= "table" then
        return false
    end
    local m = modRef or svc.modRef

    svc.state = "transitioning"
    if type(newSessionToken) == "string" and newSessionToken ~= "" then
        svc.sessionToken = newSessionToken
    elseif newSessionToken ~= nil then
        svc.sessionToken = tostring(newSessionToken)
    else
        svc.sessionToken = "session_" .. tostring(getNow(svc))
    end

    svc.seenRpcReqIds = {}
    svc.seenRpcReqOrder = {}
    svc.pendingTransfers = {}
    svc.transferIdempotency = {}
    svc.transferIdempotencyOrder = {}
    svc.pendingMutations = {}

    local bus = getEventBus(svc)
    if bus then
        pcall(eventsMod.reset, bus, svc.sessionToken, m)
    end

    if canUseModRef(m) then
        for slot = 0, M.RPC_SLOTS - 1 do
            local reqKey = "PIC_RPC_REQ_" .. tostring(slot)
            local raw = safeGetSharedVar(m, reqKey)
            if type(raw) == "string" and raw ~= "" then
                safeSetSharedVar(m, reqKey, "")
                local reqId = nil
                local okDec, decoded = pcall(json.decode, raw, { maxBytes = M.MAX_RPC_BYTES })
                if okDec and type(decoded) == "table" then
                    reqId = decoded.reqId
                end
                local enc = encodeRpcResponse(reqId, svc.sessionToken,
                    errResponse("world_transition", "world transition in progress; retry after session ready"))
                writeRpcResponse(svc, m, slot, enc)
            end
        end
        local curReqSeq = safeGetSharedVar(m, "PIC_RPC_REQ_SEQ")
        if curReqSeq ~= nil then
            svc.lastRpcReqSeq = curReqSeq
        end
        M.publishDiscovery(svc, m)
    end

    return true
end

function M.setReady(svc, isReady, modRef)
    if type(svc) ~= "table" then
        return nil
    end
    svc.state = (isReady == true) and "ready" or "paused"
    local m = modRef or svc.modRef
    if canUseModRef(m) then
        safeSetSharedVar(m, "PIC_STATE", svc.state)
    end
    return svc.state
end

-- ============================================================================
-- Reference External MOD ModRef Client Helper
-- ============================================================================

function M.createModRefClient(modRef, sourceMod, opts)
    opts = type(opts) == "table" and opts or {}
    local src = (type(sourceMod) == "string" and sourceMod ~= "") and sourceMod or "external_mod"
    local client = {
        modRef = modRef,
        sourceMod = src,
        sessionToken = nil,
        apiVersion = nil,
        modVersion = nil,
        protocol = nil,
        state = nil,
        rpcSlots = M.RPC_SLOTS,
        evtRingSize = 64,
        capabilities = nil,
        cursorSeq = 0,
        nextReqSeq = 1,
        preferredSlot = parseStrictInt(opts.slot, 0, M.RPC_SLOTS - 1),
    }

    function client:discover()
        if not canUseModRef(self.modRef) then
            return nil, "invalid_modref"
        end
        self.apiVersion = safeGetSharedVar(self.modRef, "PIC_API_VERSION")
        self.modVersion = safeGetSharedVar(self.modRef, "PIC_MOD_VERSION")
        self.protocol = safeGetSharedVar(self.modRef, "PIC_PROTOCOL")
        self.sessionToken = safeGetSharedVar(self.modRef, "PIC_SESSION_TOKEN")
        self.state = safeGetSharedVar(self.modRef, "PIC_STATE")
        local slots = tonumber(safeGetSharedVar(self.modRef, "PIC_RPC_SLOTS"))
        if slots and slots >= 1 then
            self.rpcSlots = math.floor(slots)
        end
        local ringSize = tonumber(safeGetSharedVar(self.modRef, "PIC_EVT_RING_SIZE"))
        if ringSize and ringSize >= 1 then
            self.evtRingSize = math.floor(ringSize)
        end
        local capRaw = safeGetSharedVar(self.modRef, "PIC_CAPABILITIES")
        if type(capRaw) == "string" and capRaw ~= "" then
            local cap = json.decode(capRaw, { maxBytes = M.MAX_RPC_BYTES })
            if type(cap) == "table" then
                self.capabilities = cap
            end
        end
        return {
            apiVersion = self.apiVersion,
            modVersion = self.modVersion,
            protocol = self.protocol,
            sessionToken = self.sessionToken,
            state = self.state,
            rpcSlots = self.rpcSlots,
            evtRingSize = self.evtRingSize,
            capabilities = self.capabilities,
        }, nil
    end

    function client:refreshSession()
        if not canUseModRef(self.modRef) then
            return nil
        end
        self.sessionToken = safeGetSharedVar(self.modRef, "PIC_SESSION_TOKEN")
        self.state = safeGetSharedVar(self.modRef, "PIC_STATE")
        return self.sessionToken, self.state
    end

    function client:readInventorySummary()
        if not canUseModRef(self.modRef) then
            return nil, "invalid_modref"
        end
        local raw = safeGetSharedVar(self.modRef, "PIC_INVENTORY_SUMMARY")
        if type(raw) ~= "string" or raw == "" then
            return nil, "empty_summary"
        end
        return json.decode(raw, { maxBytes = M.MAX_RPC_BYTES })
    end

    function client:sendRequest(method, params, reqOpts)
        if not canUseModRef(self.modRef) then
            return nil, "invalid_modref"
        end
        reqOpts = type(reqOpts) == "table" and reqOpts or {}
        if self.sessionToken == nil and reqOpts.sessionToken == nil then
            self:refreshSession()
        end

        local reqId = reqOpts.reqId
        if reqId == nil then
            reqId = self.sourceMod .. "_" .. tostring(self.nextReqSeq)
            self.nextReqSeq = self.nextReqSeq + 1
        end

        local token = reqOpts.sessionToken ~= nil and reqOpts.sessionToken or self.sessionToken
        local payload = {
            reqId = reqId,
            sessionToken = token,
            sourceMod = self.sourceMod,
            method = method,
            params = params,
        }

        local encoded, err = json.encode(payload, {
            sanitize = true,
            sortKeys = true,
            maxBytes = M.MAX_RPC_BYTES,
        })
        if not encoded then
            return nil, err or "encode_failed"
        end

        local chosenSlot = nil
        local preferred = parseStrictInt(reqOpts.slot, 0, self.rpcSlots - 1) or self.preferredSlot
        if preferred ~= nil then
            local existing = safeGetSharedVar(self.modRef, "PIC_RPC_REQ_" .. tostring(preferred))
            if existing == nil or existing == "" then
                chosenSlot = preferred
            end
        end
        if chosenSlot == nil then
            for s = 0, self.rpcSlots - 1 do
                local existing = safeGetSharedVar(self.modRef, "PIC_RPC_REQ_" .. tostring(s))
                if existing == nil or existing == "" then
                    chosenSlot = s
                    break
                end
            end
        end
        if chosenSlot == nil then
            return nil, "rpc_slots_full"
        end

        -- Write slot payload FIRST, then increment request seq LAST to prevent torn reads.
        local okReq = safeSetSharedVar(self.modRef, "PIC_RPC_REQ_" .. tostring(chosenSlot), encoded)
        if not okReq then
            return nil, "set_shared_var_failed"
        end
        local curSeq = tonumber(safeGetSharedVar(self.modRef, "PIC_RPC_REQ_SEQ")) or 0
        local okSeq = safeSetSharedVar(self.modRef, "PIC_RPC_REQ_SEQ", math.floor(curSeq) + 1)
        if not okSeq then
            return nil, "set_seq_failed"
        end

        return {
            slot = chosenSlot,
            reqId = reqId,
        }, nil
    end

    function client:pollResponse(slot, expectedReqId, consume)
        if not canUseModRef(self.modRef) then
            return nil, "invalid_modref"
        end
        local resKey = "PIC_RPC_RES_" .. tostring(slot)
        local raw = safeGetSharedVar(self.modRef, resKey)
        if type(raw) ~= "string" or raw == "" then
            return nil, "pending"
        end
        local resp, err = json.decode(raw, { maxBytes = M.MAX_RPC_BYTES })
        if type(resp) ~= "table" then
            return nil, err or "invalid_json"
        end
        if expectedReqId ~= nil and resp.reqId ~= expectedReqId then
            return nil, "req_id_mismatch"
        end
        if consume ~= false then
            safeSetSharedVar(self.modRef, resKey, "")
        end
        return resp, nil
    end

    function client:callSync(method, params, pumpFn, reqOpts)
        local ticket, err = self:sendRequest(method, params, reqOpts)
        if not ticket then
            return nil, err
        end
        if type(pumpFn) == "function" then
            pcall(pumpFn)
        end
        return self:pollResponse(ticket.slot, ticket.reqId, true)
    end

    function client:pollEvents(sinceSeq)
        if not canUseModRef(self.modRef) then
            return {}, 0
        end
        local latestSeq = tonumber(safeGetSharedVar(self.modRef, "PIC_EVT_SEQ")) or 0
        latestSeq = math.floor(latestSeq)
        local ringSize = tonumber(safeGetSharedVar(self.modRef, "PIC_EVT_RING_SIZE")) or self.evtRingSize or 64
        ringSize = math.max(1, math.floor(ringSize))
        self.evtRingSize = ringSize

        local afterSeq = sinceSeq ~= nil and math.floor(tonumber(sinceSeq) or 0) or (self.cursorSeq or 0)
        if afterSeq < 0 then afterSeq = 0 end
        -- Handle session reset where sequence wrapped back to 0.
        if latestSeq < afterSeq then
            afterSeq = 0
        end
        if latestSeq <= afterSeq then
            return {}, latestSeq
        end

        local oldest = math.max(1, latestSeq - ringSize + 1)
        local startSeq = math.max(afterSeq + 1, oldest)
        local events = {}

        for s = startSeq, latestSeq do
            local slot = (s - 1) % ringSize
            local raw = safeGetSharedVar(self.modRef, "PIC_EVT_" .. tostring(slot))
            if type(raw) == "string" and raw ~= "" then
                local env = json.decode(raw, { maxBytes = M.MAX_RPC_BYTES })
                if type(env) == "table" and env.seq == s then
                    events[#events + 1] = env
                end
            end
        end

        self.cursorSeq = latestSeq
        return events, latestSeq
    end

    return client
end

return M
