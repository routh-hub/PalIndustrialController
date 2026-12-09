-- Versioned Industrial Service API & Cross-MOD ModRef JSON-RPC Bridge for PalIndustrialController.
-- Pure Lua 5.4, single-threaded GameThread, zero coroutines, zero global mutations, zero UObjects exposed.
-- UE4SS ModRef constraint: SetSharedVariable / GetSharedVariable strictly receive primitives only.

local util = require("industrial_util")
local json = require("industrial_json")
local eventsMod = require("industrial_events")
local demandMod = require("industrial_demand")
local reservationMod = require("industrial_reservation")
local journal = require("industrial_journal")

local okPlanner, planner = pcall(require, "industrial_planner")
if not okPlanner or type(planner) ~= "table" then planner = nil end

local okWorkforce, workforceMod = pcall(require, "industrial_workforce")
if not okWorkforce or type(workforceMod) ~= "table" then workforceMod = nil end

local isFiniteNumber, normalizeCampId = util.isFiniteNumber, util.normalizeCampId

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

local RPC_ENCODE_OPTS = { sortKeys = true, maxBytes = M.MAX_RPC_BYTES }
local RPC_FALLBACK_ENCODE_OPTS = { sanitize = true, sortKeys = true, maxBytes = 4096 }
local SUMMARY_ENCODE_OPTS = { sortKeys = true, maxBytes = MAX_INVENTORY_SUMMARY_BYTES }
local RPC_DECODE_OPTS = { maxBytes = M.MAX_RPC_BYTES }
local CLIENT_ENCODE_OPTS = { sanitize = true, sortKeys = true, maxBytes = M.MAX_RPC_BYTES }

local RPC_REQ_KEYS, RPC_RES_KEYS = {}, {}
for slot = 0, M.RPC_SLOTS - 1 do
    RPC_REQ_KEYS[slot] = "PIC_RPC_REQ_" .. tostring(slot)
    RPC_RES_KEYS[slot] = "PIC_RPC_RES_" .. tostring(slot)
end

M.METHODS = {
    "GetVersion", "GetCapabilities",
    "SubmitDemand", "UpdateDemand", "CancelDemand", "PauseDemand", "ResumeDemand", "GetDemandStatus",
    "GetInventory", "GetCapacity", "EstimateProduction", "RequestTransfer",
    "ReserveResources", "ReleaseReservation", "CommitReservation",
    "SubscribeEvents", "UnsubscribeEvents",
}

local METHOD_SET = {}
for i = 1, #M.METHODS do METHOD_SET[M.METHODS[i]] = true end

local MUTATING_METHODS = {
    SubmitDemand = true, UpdateDemand = true, CancelDemand = true, PauseDemand = true,
    ResumeDemand = true, RequestTransfer = true, ReserveResources = true,
    ReleaseReservation = true, CommitReservation = true,
}

-- ============================================================================
-- Internal Utilities & Dependency Resolution
-- ============================================================================

local function parseStrictNumInt(value, minVal, maxVal)
    return type(value) == "number" and util.parseStrictInt(value, minVal, maxVal) or nil
end

local function copyArray(arr)
    local out = {}
    for i = 1, #arr do out[i] = arr[i] end
    return out
end

local function shallowCopy(tbl)
    if type(tbl) ~= "table" then return nil end
    local out = {}
    for k, v in pairs(tbl) do out[k] = v end
    return out
end

-- Zero-closure ModRef capability check + single-value wrappers around industrial_util.
local function getSharedGetFn(m) return m.GetSharedVariable end
local function getSharedSetFn(m) return m.SetSharedVariable end

local function hasModRef(m)
    if m == nil then return false end
    local okG, g = pcall(getSharedGetFn, m)
    if not okG or type(g) ~= "function" then return false end
    local okS, s = pcall(getSharedSetFn, m)
    return okS and type(s) == "function"
end

local function mrGet(m, key) return (util.modRefGet(m, key)) end
local function mrSet(m, key, val) return (util.modRefSet(m, key, val)) end

local function okResponse(data)
    return { ok = true, apiVersion = M.API_VERSION, data = json.sanitize(data) }
end

local function errResponse(code, message)
    return {
        ok = false, apiVersion = M.API_VERSION,
        error = { code = tostring(code or "internal_error"), message = tostring(message or code or "internal error") },
    }
end

local function getNow(svc)
    local fn = svc and svc.deps and svc.deps.nowFn
    if type(fn) == "function" then
        local ok, ts = pcall(fn)
        if ok and isFiniteNumber(ts) and ts >= 0 then return math.floor(ts) end
    end
    if type(os) == "table" and type(os.time) == "function" then
        local ok, ts = pcall(os.time)
        if ok and isFiniteNumber(ts) then return math.floor(ts) end
    end
    return 0
end

local function safeLog(svc, msg)
    local logFn = svc and svc.deps and svc.deps.log
    if type(logFn) == "function" then pcall(logFn, tostring(msg)) end
end

local function resolveDep(deps, fnKey, valKey, fallback, arg)
    local fn = deps[fnKey]
    if type(fn) == "function" then
        local ok, res
        if arg ~= nil then ok, res = pcall(fn, arg) else ok, res = pcall(fn) end
        if ok and type(res) == "table" then return res end
    end
    if valKey and type(deps[valKey]) == "table" then return deps[valKey] end
    return fallback
end

local function getDepTable(svc, fnKey, valKey, cacheKey, factoryFn)
    local tbl = resolveDep(svc.deps, fnKey, valKey)
    if tbl then return tbl end
    if not svc[cacheKey] then svc[cacheKey] = factoryFn(svc) end
    return svc[cacheKey]
end

local function newDefaultDemandStore() return demandMod.newStore() end
local function newDefaultReservationStore() return reservationMod.newStore() end
local function newDefaultEventBus(svc) return eventsMod.newBus({ sessionToken = svc.sessionToken }) end
local function getDemandStore(svc) return getDepTable(svc, "getDemandStore", "demandStore", "_demandStore", newDefaultDemandStore) end
local function getReservationStore(svc) return getDepTable(svc, "getReservationStore", "reservationStore", "_reservationStore", newDefaultReservationStore) end
local function getEventBus(svc) return getDepTable(svc, "getEventBus", "eventBus", "_eventBus", newDefaultEventBus) end

local function resolveSafetyFloors(svc, snap)
    local floors = resolveDep(svc.deps, "getSafetyFloors", nil, nil, snap)
    if floors then return floors end
    local goals = resolveDep(svc.deps, "getPlayerGoals", nil, nil)
    if not goals or #goals == 0 then return nil end
    local globalFloors, byCamp, hasAny = {}, {}, false
    for i = 1, #goals do
        local g = goals[i]
        if type(g) == "table" and g.enabled ~= false and type(g.itemId) == "string" and g.itemId ~= ""
            and g.batchCount == nil and isFiniteNumber(g.target) and g.target > 0 then
            local target, cid = math.floor(g.target), normalizeCampId(g.campId)
            if cid == "*" then
                globalFloors[g.itemId] = math.max(globalFloors[g.itemId] or 0, target)
            else
                byCamp[cid] = byCamp[cid] or {}
                byCamp[cid][g.itemId] = math.max(byCamp[cid][g.itemId] or 0, target)
            end
            hasAny = true
        end
    end
    return hasAny and { global = globalFloors, byCamp = byCamp } or nil
end

local function notifyCallback(svc, depKey, record, op)
    local fn = svc.deps[depKey]
    if type(fn) == "function" then
        local ok, err = pcall(fn, record, op)
        if not ok then safeLog(svc, depKey .. " error: " .. tostring(err)) end
    end
end

local function emitEvent(svc, topic, payload, opts)
    local bus = getEventBus(svc)
    if bus then eventsMod.emit(bus, topic, payload, opts) end
end

local function emitForRecord(svc, topic, rec, now)
    emitEvent(svc, topic, rec, { now = now, sourceMod = rec.sourceMod, demandId = rec.demandId })
end

local function validateScope(scope, allowItemId)
    if scope ~= nil and type(scope) ~= "table" then
        return nil, errResponse("invalid_argument", "scope must be a table or nil")
    end
    scope = scope or {}
    if allowItemId and scope.itemId ~= nil and (type(scope.itemId) ~= "string" or scope.itemId == "") then
        return nil, errResponse("invalid_argument", "scope.itemId must be a non-empty string")
    end
    if scope.campId ~= nil and type(scope.campId) ~= "string" then
        return nil, errResponse("invalid_argument", "scope.campId must be a string")
    end
    if scope.includeAbstract ~= nil and type(scope.includeAbstract) ~= "boolean" then
        return nil, errResponse("invalid_argument", "scope.includeAbstract must be a boolean")
    end
    return scope, nil
end

local function optionalSafeStr(val, maxLen, fieldName)
    if val == nil or val == "" then return nil, nil end
    if type(val) ~= "string" or #val > maxLen or util.hasControlOrTab(val) then
        return nil, errResponse("invalid_argument", "invalid " .. fieldName)
    end
    return val, nil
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
    if type(snap.camps) == "table" and #snap.camps > 0 then return snap.camps end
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

local function resolveCampAvailability(snap, camp, campId)
    local cid = (type(camp) == "table" and type(camp.id) == "string" and camp.id ~= "" and camp.id)
        or (type(campId) == "string" and campId ~= "" and campId) or nil
    if type(snap) == "table" and type(snap.baseAvailability) == "table" and cid then
        local state = snap.baseAvailability[cid]
        if type(state) == "string" and state ~= "" then return state end
    end
    if type(camp) ~= "table" then return "unloaded_or_inaccessible" end
    if type(camp.availability) == "string" and camp.availability ~= "" then return camp.availability end
    if camp.unloaded == true or camp.inaccessible == true or camp.available == false then
        return "unloaded_or_inaccessible"
    end
    return (type(snap) == "table" and snap.incomplete == true) and "degraded" or "loaded"
end

local function callAbstractSim(svc, campId, availabilityState, meta)
    local fn = svc.deps.evaluateAbstractSim
    if type(fn) ~= "function" then return nil end
    local ok, result = pcall(fn, campId, availabilityState, meta)
    if not ok or result == nil then return nil end
    return json.sanitize(result)
end

local function cacheBounded(map, order, key, val, limit)
    if map[key] == nil then
        order[#order + 1] = key
        while #order > limit do
            local oldest = table.remove(order, 1)
            if oldest ~= nil then map[oldest] = nil end
        end
    end
    map[key] = val
end

local function extractStringField(arg, fieldName)
    if type(arg) == "string" then return arg end
    if type(arg) == "table" and type(arg[fieldName]) == "string" then return arg[fieldName] end
    return nil
end

local function addPositiveStockKeys(itemSet, stockMap)
    if type(stockMap) ~= "table" then return end
    for itemId, qty in pairs(stockMap) do
        if type(itemId) == "string" and isFiniteNumber(qty) and qty > 0 then
            itemSet[itemId] = true
        end
    end
end

local function collectItemKeys(snap, camps, campScope, rStore)
    local itemSet = {}
    if type(snap) == "table" then
        if campScope == "*" then addPositiveStockKeys(itemSet, snap.stock) end
        for i = 1, #camps do
            local c = camps[i]
            if c.id and (campScope == "*" or c.id == campScope) then
                addPositiveStockKeys(itemSet, c.stock)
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
    return util.sortedKeys(itemSet)
end

local function releaseDemandReservations(svc, demandId, now)
    local released = reservationMod.releaseByDemand(getReservationStore(svc), demandId, now)
    if type(released) ~= "table" then return 0 end
    for i = 1, #released do
        local res = released[i]
        emitForRecord(svc, eventsMod.TOPICS.RESERVATION_RELEASED, res, now)
        notifyCallback(svc, "onReservationMutated", res, "release")
    end
    return #released
end

local function mutateExternalDemand(svc, rawId, opName, opFn)
    local demandId = extractStringField(rawId, "demandId")
    if type(demandId) ~= "string" or demandId == "" then
        return errResponse("invalid_argument", "demandId must be a non-empty string")
    end
    local store = getDemandStore(svc)
    local existing = type(store) == "table" and type(store.byId) == "table" and store.byId[demandId] or nil
    if type(existing) == "table" and existing.sourceMod == "player" then
        return errResponse("forbidden_player_demand", "external service cannot mutate player-owned demands")
    end
    local now = getNow(svc)
    local demand, errCode = opFn(store, demandId, now)
    if not demand then
        return errResponse(errCode or (opName .. "_failed"), "failed to " .. opName .. " demand: " .. tostring(errCode or "unknown"))
    end

    local releasedCount
    if opName == "cancel" then
        releasedCount = releaseDemandReservations(svc, demandId, now)
        emitForRecord(svc, eventsMod.TOPICS.DEMAND_CANCELLED, demand, now)
    else
        emitForRecord(svc, eventsMod.TOPICS.DEMAND_UPDATED, demand, now)
        if opName == "update" and demand.status == "completed" then
            local n = releaseDemandReservations(svc, demandId, now)
            if n > 0 then releasedCount = n end
            emitForRecord(svc, eventsMod.TOPICS.DEMAND_COMPLETED, demand, now)
        end
    end
    notifyCallback(svc, "onDemandMutated", demand, opName)
    return okResponse({ demand = demand, releasedReservations = releasedCount })
end

-- ============================================================================
-- Core 17 Service Method Implementations
-- ============================================================================

local impl = {}

function impl.GetVersion(svc)
    return okResponse({
        apiVersion = M.API_VERSION, modVersion = M.MOD_VERSION,
        protocol = M.PROTOCOL, sessionToken = svc.sessionToken, state = svc.state,
    })
end

function impl.GetCapabilities(svc)
    local dStore, rStore, bus = getDemandStore(svc), getReservationStore(svc), getEventBus(svc)
    return okResponse({
        apiVersion = M.API_VERSION, modVersion = M.MOD_VERSION,
        methods = copyArray(M.METHODS),
        transports = { "lua_direct", "modref_json_rpc" },
        limits = {
            maxDemands = (dStore and dStore.maxDemands) or 500,
            maxReservations = (rStore and rStore.maxReservations) or 500,
            maxRpcBytes = M.MAX_RPC_BYTES, rpcSlots = M.RPC_SLOTS,
            eventRingSize = (bus and bus.ringSize) or 64,
        },
        features = {
            multiOrder = true, reservations = true, partialDelivery = true,
            unloadedBaseClassification = true, abstractSimHook = true, externalConflictYield = true,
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
    local now = getNow(svc)
    local demand, deduplicated, errCode = demandMod.submit(getDemandStore(svc), request, now)
    if not demand then
        return errResponse(errCode or "invalid_argument", "failed to submit demand: " .. tostring(errCode or "unknown"))
    end
    if not deduplicated then
        emitForRecord(svc, eventsMod.TOPICS.DEMAND_CREATED, demand, now)
        notifyCallback(svc, "onDemandMutated", demand, "submit")
    end
    return okResponse({
        demandId = demand.demandId, status = demand.status,
        deduplicated = (deduplicated == true), demand = demand,
    })
end

function impl.UpdateDemand(svc, arg1, arg2)
    local demandId, changes = arg1, arg2
    if type(arg1) == "table" and arg2 == nil then
        demandId = arg1.demandId
        if type(arg1.changes) == "table" then
            changes = arg1.changes
        else
            changes = {}
            for k, v in pairs(arg1) do if k ~= "demandId" then changes[k] = v end end
        end
    end
    if type(demandId) ~= "string" or demandId == "" then
        return errResponse("invalid_argument", "demandId must be a non-empty string")
    end
    if type(changes) ~= "table" then
        return errResponse("invalid_argument", "changes must be a table")
    end
    return mutateExternalDemand(svc, demandId, "update", function(store, id, now)
        return demandMod.update(store, id, changes, now)
    end)
end

function impl.CancelDemand(svc, arg1) return mutateExternalDemand(svc, arg1, "cancel", demandMod.cancel) end
function impl.PauseDemand(svc, arg1) return mutateExternalDemand(svc, arg1, "pause", demandMod.pause) end
function impl.ResumeDemand(svc, arg1) return mutateExternalDemand(svc, arg1, "resume", demandMod.resume) end

function impl.GetDemandStatus(svc, arg1)
    local store = getDemandStore(svc)
    if type(arg1) == "string" or (type(arg1) == "table" and arg1.demandId ~= nil) then
        local demandId = type(arg1) == "string" and arg1 or arg1.demandId
        if type(demandId) ~= "string" or demandId == "" then
            return errResponse("invalid_argument", "demandId must be a non-empty string")
        end
        local demand = demandMod.getStatus(store, demandId)
        if not demand then
            return errResponse("demand_not_found", "demand not found: " .. demandId)
        end
        return okResponse({ demand = demand })
    elseif arg1 == nil or type(arg1) == "table" then
        local list = demandMod.list(store, arg1)
        list = type(list) == "table" and list or {}
        return okResponse({ demands = list, count = #list })
    end
    return errResponse("invalid_argument", "expected demandId string, filter table, or nil")
end

function impl.GetInventory(svc, scope)
    local errResp
    scope, errResp = validateScope(scope, true)
    if errResp then return errResp end

    local snap = resolveDep(svc.deps, "getSnapshot")
    local rStore = getReservationStore(svc)
    local safetyFloors = resolveSafetyFloors(svc, snap)
    local campScope = normalizeCampId(scope.campId)
    local incomplete = (type(snap) ~= "table") or (snap.incomplete == true)
    local camps = campListFromSnapshot(snap)
    local stockCtx = reservationMod.buildStockContext(rStore, snap, safetyFloors)

    local abstractOut
    if scope.includeAbstract == true then
        local absMap, hasAbs = {}, false
        for i = 1, #camps do
            local c = camps[i]
            if c.id and (campScope == "*" or c.id == campScope) then
                local simVal = callAbstractSim(svc, c.id, resolveCampAvailability(snap, c), {
                    scope = "inventory", itemId = scope.itemId,
                })
                if simVal ~= nil then absMap[c.id], hasAbs = simVal, true end
            end
        end
        if hasAbs then abstractOut = absMap end
    end

    if scope.itemId ~= nil then
        local itemId = scope.itemId
        local breakdown = reservationMod.getStockBreakdown(rStore, snap, itemId, campScope, safetyFloors, stockCtx)
        local byCamp = {}
        for i = 1, #camps do
            local c = camps[i]
            if c.id and (campScope == "*" or c.id == campScope) then
                local cb = reservationMod.getStockBreakdown(rStore, snap, itemId, c.id, safetyFloors, stockCtx)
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

    local itemKeys = collectItemKeys(snap, camps, campScope, rStore)
    local items = {}
    for i = 1, #itemKeys do
        local itemId = itemKeys[i]
        items[itemId] = reservationMod.getStockBreakdown(rStore, snap, itemId, campScope, safetyFloors, stockCtx)
    end

    local byCamp = {}
    for i = 1, #camps do
        local c = camps[i]
        if c.id and (campScope == "*" or c.id == campScope) then
            local campItems = {}
            if type(c.stock) == "table" then
                for itemId, qty in pairs(c.stock) do
                    if type(itemId) == "string" and isFiniteNumber(qty) and qty > 0 then
                        campItems[itemId] = reservationMod.getStockBreakdown(rStore, snap, itemId, c.id, safetyFloors, stockCtx)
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
    local errResp
    scope, errResp = validateScope(scope, false)
    if errResp then return errResp end

    local snap = resolveDep(svc.deps, "getSnapshot")
    local incomplete = (type(snap) ~= "table") or (snap.incomplete == true)
    local campScope = normalizeCampId(scope.campId)
    local workforce = resolveDep(svc.deps, "getWorkforce")
    local planOpts = resolveDep(svc.deps, "getPlanOptions", nil, {}, snap)
    local deliveries = resolveDep(svc.deps, "getDeliveries", nil, {})

    local suitPowerByCamp = {}
    if type(planOpts.campSuitabilityPower) == "table" then
        suitPowerByCamp = planOpts.campSuitabilityPower
    elseif workforceMod and type(workforceMod.campSuitabilityPower) == "function" and workforce then
        local okSp, sp = pcall(workforceMod.campSuitabilityPower, workforce)
        if okSp and type(sp) == "table" then suitPowerByCamp = sp end
    end

    local campRoles = type(planOpts.campRoles) == "table" and planOpts.campRoles or {}
    local stationStats, genStats, activeOrdersByCamp = {}, {}, {}

    if type(snap) == "table" and type(snap.stations) == "table" then
        for _, st in ipairs(snap.stations) do
            if type(st) == "table" and type(st.camp) == "string" then
                local stat = stationStats[st.camp]
                if not stat then stat = { total = 0, idle = 0, busy = 0 }; stationStats[st.camp] = stat end
                stat.total = stat.total + 1
                if st.idle == true then stat.idle = stat.idle + 1 else stat.busy = stat.busy + 1 end
            end
        end
    end

    if type(snap) == "table" and type(snap.generators) == "table" then
        for _, gen in ipairs(snap.generators) do
            if type(gen) == "table" and type(gen.camp) == "string" then
                local gs = genStats[gen.camp]
                if not gs then gs = { count = 0, minRatio = nil }; genStats[gen.camp] = gs end
                gs.count = gs.count + 1
                local ratio = isFiniteNumber(gen.energyRatio) and gen.energyRatio
                    or (isFiniteNumber(gen.storedRatio) and gen.storedRatio)
                    or (isFiniteNumber(gen.storedEnergy) and isFiniteNumber(gen.maxEnergy) and gen.maxEnergy > 0
                        and (gen.storedEnergy / gen.maxEnergy) or nil)
                if ratio ~= nil and (gs.minRatio == nil or ratio < gs.minRatio) then
                    gs.minRatio = ratio
                end
            end
        end
    end

    local orderList = journal.listOrders(deliveries)
    if type(orderList) == "table" then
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

    local campsOut, campList = {}, campListFromSnapshot(snap)
    for i = 1, #campList do
        local c = campList[i]
        if c.id and (campScope == "*" or c.id == campScope) then
            local cid = c.id
            local stStat, gStat = stationStats[cid], genStats[cid]
            local availability = resolveCampAvailability(snap, c)
            campsOut[cid] = {
                campId = cid,
                name = tostring(c.name or cid),
                availability = availability,
                chestCount = tonumber(c.chestCount) or 0,
                stationCount = stStat and stStat.total or (tonumber(c.stationCount) or 0),
                idleStations = stStat and stStat.idle or 0,
                busyStations = stStat and stStat.busy or 0,
                generatorCount = gStat and gStat.count or 0,
                minEnergyRatio = gStat and gStat.minRatio or nil,
                suitabilityPower = suitPowerByCamp[cid] or {},
                activeOrderCount = activeOrdersByCamp[cid] or 0,
                role = campRoles[cid] or c.role or "general",
                abstract = scope.includeAbstract == true and callAbstractSim(svc, cid, availability, { scope = "capacity" }) or nil,
            }
        end
    end

    return okResponse({ camps = campsOut, incomplete = incomplete })
end

function impl.EstimateProduction(svc, request)
    if type(request) ~= "table" then return errResponse("invalid_argument", "request must be a table") end
    if type(request.itemId) ~= "string" or request.itemId == "" then
        return errResponse("invalid_argument", "request.itemId must be a non-empty string")
    end
    local quantity = parseStrictNumInt(request.quantity, 1, MAX_TRANSFER_AMOUNT)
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

    local snap = resolveDep(svc.deps, "getSnapshot")
    if type(snap) ~= "table" then return errResponse("snapshot_unavailable", "snapshot is not available") end

    local campId = normalizeCampId(request.campId)
    local simOpts = resolveDep(svc.deps, "getPlanOptions", nil, {}, snap)
    local okSim, sim = pcall(planner.simulateGoal, snap, { itemId = request.itemId, target = quantity, campId = campId }, simOpts)
    if not okSim or type(sim) ~= "table" then return errResponse("simulation_failed", tostring(sim)) end

    local abstractHint
    if request.includeAbstract == true then
        local camp = campId ~= "*" and util.findCamp(snap, campId) or nil
        local avail = camp and resolveCampAvailability(snap, camp) or (snap.incomplete and "degraded" or "loaded")
        abstractHint = callAbstractSim(svc, campId, avail, { scope = "estimate", itemId = request.itemId, quantity = quantity })
    end

    return okResponse({
        craftableNow = sim.craftableNow or 0, totalDeficit = sim.totalDeficit or 0,
        steps = sim.steps or {}, transfers = sim.transfers or {}, bottlenecks = sim.bottlenecks or {},
        etaSec = sim.etaSec, etaConfidence = sim.etaConfidence or "unknown", abstractHint = abstractHint,
    })
end

function impl.RequestTransfer(svc, request)
    if type(request) ~= "table" then return errResponse("invalid_argument", "request must be a table") end

    local sourceCamp, destCamp, itemId = request.sourceCamp, request.destCamp, request.itemId
    local amount = parseStrictNumInt(request.amount, 1, MAX_TRANSFER_AMOUNT)
    local sourceMod = request.sourceMod == nil and "external" or request.sourceMod

    if type(sourceCamp) ~= "string" or sourceCamp == "" or sourceCamp == "*" then
        return errResponse("invalid_argument", "sourceCamp must be a specific camp ID")
    end
    if type(destCamp) ~= "string" or destCamp == "" or destCamp == "*" then
        return errResponse("invalid_argument", "destCamp must be a specific camp ID")
    end
    if sourceCamp == destCamp then return errResponse("invalid_argument", "sourceCamp and destCamp must differ") end
    if type(itemId) ~= "string" or #itemId == 0 or #itemId > 96 or not itemId:match("^[%w_%-]+$") then
        return errResponse("invalid_argument", "invalid itemId")
    end
    if not amount then
        return errResponse("invalid_argument", "amount must be an integer between 1 and " .. MAX_TRANSFER_AMOUNT)
    end
    if type(sourceMod) ~= "string" or #sourceMod == 0 or #sourceMod > 48 or not sourceMod:match("^[%w_%-]+$") then
        return errResponse("invalid_argument", "invalid sourceMod")
    end

    local reservationId, optErr = optionalSafeStr(request.reservationId, 96, "reservationId")
    if optErr then return optErr end
    local demandId
    demandId, optErr = optionalSafeStr(request.demandId, 96, "demandId")
    if optErr then return optErr end
    local idempotencyKey, idemFull
    idempotencyKey, optErr = optionalSafeStr(request.idempotencyKey, 128, "idempotencyKey")
    if optErr then return optErr end
    if idempotencyKey then
        idemFull = sourceMod .. "|" .. idempotencyKey
        local cached = svc.transferIdempotency[idemFull]
        if cached then
            local dup = shallowCopy(cached)
            dup.deduplicated = true
            return okResponse(dup)
        end
    end

    local snap = resolveDep(svc.deps, "getSnapshot")
    if type(snap) ~= "table" or snap.incomplete == true then
        return errResponse("snapshot_incomplete", "snapshot is missing or incomplete")
    end

    local srcObj, dstObj = util.findCamp(snap, sourceCamp), util.findCamp(snap, destCamp)
    if not srcObj or resolveCampAvailability(snap, srcObj, sourceCamp) == "unloaded_or_inaccessible" then
        return errResponse("unloaded_base", "source camp is unloaded or inaccessible: " .. sourceCamp)
    end
    if not dstObj or resolveCampAvailability(snap, dstObj, destCamp) == "unloaded_or_inaccessible" then
        return errResponse("unloaded_base", "destination camp is unloaded or inaccessible: " .. destCamp)
    end
    if journal.holdsStock(snap, itemId, sourceCamp) or journal.holdsStock(snap, itemId, destCamp) then
        return errResponse("stock_held_by_order", "stock is currently held by an active delivery order")
    end

    local avail, resErr, resMsg = reservationMod.getTransferableWithReservation(
        getReservationStore(svc), snap, sourceCamp, itemId, sourceMod, reservationId, resolveSafetyFloors(svc, snap)
    )
    if not avail then return errResponse(resErr, resMsg) end
    if avail < amount then
        return errResponse("insufficient_stock", "insufficient available stock at source camp " .. sourceCamp)
    end

    local now = getNow(svc)
    local cleanReq = {
        sourceCamp = sourceCamp, destCamp = destCamp, itemId = itemId, amount = amount,
        reservationId = reservationId, demandId = demandId, idempotencyKey = idempotencyKey,
        sourceMod = sourceMod, queuedAt = now,
    }

    local result
    if type(svc.deps.enqueueTransfer) == "function" then
        local okEnq, resOrNil, errCode, errMsg = pcall(svc.deps.enqueueTransfer, cleanReq)
        if not okEnq then return errResponse("internal_error", tostring(resOrNil)) end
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
        result = { transferRequestId = transferId, status = "queued", deduplicated = false }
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
    local snap = resolveDep(svc.deps, "getSnapshot")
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

    local res, events, errCode = reservationMod.reserve(rStore, snap, request, now, safetyFloors)
    if not res then
        return errResponse(errCode or "reserve_failed", "failed to reserve resources: " .. tostring(errCode or "unknown"))
    end

    events = type(events) == "table" and events or {}
    for i = 1, #events do emitForRecord(svc, eventsMod.TOPICS.RESERVATION_PREEMPTED, events[i], now) end
    if not existedBefore then
        emitForRecord(svc, eventsMod.TOPICS.RESERVATION_CREATED, res, now)
        notifyCallback(svc, "onReservationMutated", res, "reserve")
    end

    return okResponse({ reservation = res, preempted = #events, deduplicated = existedBefore })
end

local function finalizeReservationOp(svc, res, errCode, opName, topic, now)
    if not res then
        return errResponse(errCode or (opName .. "_failed"), "failed to " .. opName .. " reservation: " .. tostring(errCode or "unknown"))
    end
    emitForRecord(svc, topic, res, now)
    notifyCallback(svc, "onReservationMutated", res, opName)
    return okResponse({ reservation = res })
end

function impl.ReleaseReservation(svc, arg1)
    local reservationId = extractStringField(arg1, "reservationId")
    if type(reservationId) ~= "string" or reservationId == "" then
        return errResponse("invalid_argument", "reservationId must be a non-empty string")
    end
    local now = getNow(svc)
    local res, errCode = reservationMod.release(getReservationStore(svc), reservationId, now)
    return finalizeReservationOp(svc, res, errCode, "release", eventsMod.TOPICS.RESERVATION_RELEASED, now)
end

function impl.CommitReservation(svc, arg1, arg2)
    local reservationId, amount = arg1, arg2
    if type(arg1) == "table" and arg2 == nil then reservationId, amount = arg1.reservationId, arg1.amount end
    if type(reservationId) ~= "string" or reservationId == "" then
        return errResponse("invalid_argument", "reservationId must be a non-empty string")
    end
    if amount ~= nil and not parseStrictNumInt(amount, 1, MAX_TRANSFER_AMOUNT) then
        return errResponse("invalid_argument", "amount must be a positive integer")
    end
    local now = getNow(svc)
    local res, errCode = reservationMod.commit(getReservationStore(svc), reservationId, amount, now)
    return finalizeReservationOp(svc, res, errCode, "commit", eventsMod.TOPICS.RESERVATION_COMMITTED, now)
end

function impl.SubscribeEvents(svc, eventTypeOrReq, callback)
    local bus = getEventBus(svc)
    local filter, subscriberId, cb = eventTypeOrReq, nil, callback
    if type(eventTypeOrReq) == "table" and callback == nil then
        cb, subscriberId = eventTypeOrReq.callback, eventTypeOrReq.subscriberId
        filter = eventTypeOrReq.eventType or eventTypeOrReq.filter or eventTypeOrReq.topics or "*"
    end
    if cb ~= nil and type(cb) ~= "function" then return errResponse("invalid_argument", "callback must be a function") end
    if type(cb) == "function" then
        local subId, errCode = eventsMod.subscribe(bus, subscriberId, filter, cb)
        if not subId then return errResponse(errCode or "subscribe_failed", "failed to subscribe: " .. tostring(errCode or "unknown")) end
        return okResponse({ subscriptionId = subId, mode = "callback", cursorSeq = bus.seq or 0, sessionToken = svc.sessionToken })
    end
    if eventTypeOrReq ~= nil and type(eventTypeOrReq) ~= "string" and type(eventTypeOrReq) ~= "table" then
        return errResponse("invalid_argument", "eventTypeOrReq must be a string, table, or nil")
    end
    return okResponse({
        mode = "ring_buffer", cursorSeq = bus.seq or 0, ringSize = bus.ringSize or 64,
        sessionToken = svc.sessionToken, keyPrefix = "PIC_EVT_", seqKey = "PIC_EVT_SEQ",
    })
end

function impl.UnsubscribeEvents(svc, arg1)
    local subscriptionId = extractStringField(arg1, "subscriptionId")
    if type(subscriptionId) ~= "string" or subscriptionId == "" then
        return errResponse("invalid_argument", "subscriptionId must be a non-empty string")
    end
    local removed = eventsMod.unsubscribe(getEventBus(svc), subscriptionId)
    return okResponse({ subscriptionId = subscriptionId, unsubscribed = (removed == true) })
end

-- ============================================================================
-- Method Invocation & GameThread Dispatch
-- ============================================================================

local function invokeMethod(svc, methodName, a, b)
    local fn = impl[methodName]
    if type(fn) ~= "function" then
        return errResponse("unknown_method", "unknown method: " .. tostring(methodName))
    end
    if MUTATING_METHODS[methodName] then
        if svc.state == "transitioning" then
            return errResponse("service_unavailable", "world transition or initialization in progress")
        end
        if not isInGameThread(svc) then
            local mutationId = "mut_" .. tostring(svc.nextMutationSeq)
            svc.nextMutationSeq = svc.nextMutationSeq + 1
            svc.pendingMutations[#svc.pendingMutations + 1] = {
                mutationId = mutationId, method = methodName, a = a, b = b, queuedAt = getNow(svc),
            }
            return okResponse({ queued = true, mutationId = mutationId, method = methodName })
        end
    end

    local okCall, res = pcall(fn, svc, a, b)
    if not okCall then
        safeLog(svc, "service method " .. methodName .. " error: " .. tostring(res))
        return errResponse("internal_error", tostring(res))
    end
    return type(res) == "table" and res or errResponse("internal_error", "invalid service response")
end

local function drainMutationsLoop(svc, limit, results)
    local processed = 0
    while processed < limit and #svc.pendingMutations > 0 do
        local entry = table.remove(svc.pendingMutations, 1)
        results[#results + 1] = {
            mutationId = entry.mutationId,
            method = entry.method,
            response = invokeMethod(svc, entry.method, entry.a, entry.b),
        }
        processed = processed + 1
    end
    return processed
end

function M.pumpMutations(svc, maxItems)
    if type(svc) ~= "table" or type(svc.pendingMutations) ~= "table" then return 0, {} end
    local limit = parseStrictNumInt(maxItems, 1, 1000) or 32
    local prevFlag, results = svc.inGameThread, {}
    svc.inGameThread = true
    pcall(drainMutationsLoop, svc, limit, results)
    svc.inGameThread = prevFlag
    return #results, results
end

local function attachMethods(target, svc)
    for i = 1, #M.METHODS do
        local name = M.METHODS[i]
        target[name] = function(a, b, c)
            if a == target or a == svc then return invokeMethod(svc, name, b, c) end
            return invokeMethod(svc, name, a, b)
        end
    end
    return target
end

function M.createFacade(svc)
    if type(svc) ~= "table" then return nil end
    return attachMethods({
        API_VERSION = M.API_VERSION,
        MOD_VERSION = M.MOD_VERSION,
        PROTOCOL = M.PROTOCOL,
    }, svc)
end

function M.new(deps)
    deps = type(deps) == "table" and deps or {}
    local sessionToken = (type(deps.sessionToken) == "string" and deps.sessionToken ~= "") and deps.sessionToken or "session_1"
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
        deps = deps, state = initialState, sessionToken = sessionToken, modRef = deps.modRef,
        inGameThread = (deps.inGameThread == nil) and true or deps.inGameThread,
        lastRpcReqSeq = 0, rpcResSeq = 0, rpcCursor = 0,
        seenRpcReqIds = {}, seenRpcReqOrder = {},
        transferIdempotency = {}, transferIdempotencyOrder = {},
        pendingTransfers = {}, nextTransferSeq = 1,
        pendingMutations = {}, nextMutationSeq = 1,
        lastInventorySummaryAt = 0,
        _demandStore = nil, _reservationStore = nil, _eventBus = nil,
    }
    return attachMethods(svc, svc)
end

-- ============================================================================
-- Cross-MOD ModRef Discovery, Summary & JSON-RPC Bridge
-- ============================================================================

function M.publishDiscovery(svc, modRef)
    if type(svc) ~= "table" then return false end
    local m = modRef or svc.modRef
    if not hasModRef(m) then return false end

    local bus = getEventBus(svc)
    local capEnv = impl.GetCapabilities(svc)
    local capJson, err = json.encode(capEnv.data, RPC_ENCODE_OPTS)
    if not capJson then
        safeLog(svc, "publishDiscovery capabilities encode failed: " .. tostring(err))
        capJson = "{}"
    end

    local ok = mrSet(m, "PIC_API_VERSION", M.API_VERSION)
    ok = mrSet(m, "PIC_MOD_VERSION", M.MOD_VERSION) and ok
    ok = mrSet(m, "PIC_PROTOCOL", M.PROTOCOL) and ok
    ok = mrSet(m, "PIC_SESSION_TOKEN", svc.sessionToken) and ok
    ok = mrSet(m, "PIC_STATE", svc.state) and ok
    ok = mrSet(m, "PIC_RPC_SLOTS", M.RPC_SLOTS) and ok
    ok = mrSet(m, "PIC_EVT_RING_SIZE", (bus and bus.ringSize) or 64) and ok
    ok = mrSet(m, "PIC_CAPABILITIES", capJson) and ok
    return ok
end

function M.publishInventorySummary(svc, modRef, snapshot)
    if type(svc) ~= "table" then return false, "invalid_service" end
    local m = modRef or svc.modRef
    if not hasModRef(m) then return false, "invalid_modref" end

    local snap = type(snapshot) == "table" and snapshot or resolveDep(svc.deps, "getSnapshot")
    local rStore = getReservationStore(svc)
    local safetyFloors = resolveSafetyFloors(svc, snap)
    local now = getNow(svc)

    local campsOut, campList = {}, campListFromSnapshot(snap)
    for i = 1, #campList do
        local c = campList[i]
        if c.id then
            local cc, sc = tonumber(c.chestCount), tonumber(c.stationCount)
            campsOut[c.id] = {
                name = tostring(c.name or c.id),
                availability = resolveCampAvailability(snap, c),
                chestCount = isFiniteNumber(cc) and cc or 0,
                stationCount = isFiniteNumber(sc) and sc or 0,
            }
        end
    end

    local stockCtx = reservationMod.buildStockContext(rStore, snap, safetyFloors)
    local itemKeys = collectItemKeys(snap, campList, "*", nil)
    local stockOut = {}
    for i = 1, #itemKeys do
        local itemId = itemKeys[i]
        local bd = reservationMod.getStockBreakdown(rStore, snap, itemId, "*", safetyFloors, stockCtx)
        stockOut[itemId] = { actual = bd.actual, reserved = bd.reserved, available = bd.available }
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

    -- Payload is already pure JSON primitives; encode directly without redundant sanitize pass.
    local encoded = json.encode(payload, SUMMARY_ENCODE_OPTS)
    if not encoded then
        payload.truncated, payload.stock = true, {}
        local baseEnc = json.encode(payload, SUMMARY_ENCODE_OPTS)
        if not baseEnc then
            payload.camps = {}
            encoded = json.encode(payload, SUMMARY_ENCODE_OPTS)
        else
            local budget, trimmed = MAX_INVENTORY_SUMMARY_BYTES - #baseEnc, {}
            for i = 1, #itemKeys do
                local k = itemKeys[i]
                local piece = json.encode({ [k] = stockOut[k] }, SUMMARY_ENCODE_OPTS)
                local cost = piece and (#piece - 2 + (i > 1 and 1 or 0)) or (budget + 1)
                if cost > budget then break end
                budget = budget - cost
                trimmed[k] = stockOut[k]
            end
            payload.stock = trimmed
            encoded = json.encode(payload, SUMMARY_ENCODE_OPTS) or baseEnc
        end
    end
    if not encoded then return false, "encode_failed" end

    if mrSet(m, "PIC_INVENTORY_SUMMARY", encoded) then
        svc.lastInventorySummaryAt = now
        return true, #encoded
    end
    return false, "set_shared_var_failed"
end

local function writeRpcResponse(svc, modRef, slot, encodedResponse)
    -- Write response payload FIRST, then increment sequence number LAST to prevent torn reads.
    if not mrSet(modRef, RPC_RES_KEYS[slot] or ("PIC_RPC_RES_" .. tostring(slot)), encodedResponse) then
        return false
    end
    local existingSeq = tonumber(mrGet(modRef, "PIC_RPC_RES_SEQ")) or 0
    local nextSeq = math.max(svc.rpcResSeq or 0, math.floor(existingSeq)) + 1
    svc.rpcResSeq = nextSeq
    return mrSet(modRef, "PIC_RPC_RES_SEQ", nextSeq)
end

local function encodeRpcResponse(reqId, sessionToken, env)
    local rpcObj = {
        reqId = reqId, sessionToken = sessionToken, ok = (env.ok == true),
        apiVersion = M.API_VERSION, data = env.data, error = env.error,
    }
    -- env.data is already sanitized by okResponse; encode directly without double-sanitizing.
    local encoded, err = json.encode(rpcObj, RPC_ENCODE_OPTS)
    if encoded then return encoded end
    return json.encode({
        reqId = reqId, sessionToken = sessionToken, ok = false, apiVersion = M.API_VERSION,
        error = { code = "response_too_large", message = tostring(err or "encoded response exceeded limit") },
    }, RPC_FALLBACK_ENCODE_OPTS) or '{"ok":false,"error":{"code":"encode_failed","message":"encode failed"}}'
end

local function replyRpcErr(svc, modRef, slot, reqId, code, message)
    writeRpcResponse(svc, modRef, slot, encodeRpcResponse(reqId, svc.sessionToken, errResponse(code, message)))
end

local function processSingleRpcSlot(svc, modRef, slot, raw)
    local reqObj, decodeErr = json.decode(raw, RPC_DECODE_OPTS)
    if type(reqObj) ~= "table" then
        return replyRpcErr(svc, modRef, slot, nil, "invalid_json", tostring(decodeErr or "malformed JSON request"))
    end

    local reqId = reqObj.reqId
    if not ((type(reqId) == "string" and reqId ~= "") or isFiniteNumber(reqId)) then
        return replyRpcErr(svc, modRef, slot, nil, "invalid_argument", "missing or invalid reqId")
    end
    if reqObj.sessionToken ~= svc.sessionToken then
        return replyRpcErr(svc, modRef, slot, reqId, "session_mismatch", "session token mismatch")
    end

    local method = reqObj.method
    if type(method) ~= "string" or not METHOD_SET[method] then
        return replyRpcErr(svc, modRef, slot, reqId, "unknown_method", "unknown or invalid method: " .. tostring(method))
    end

    local params = reqObj.params
    if params ~= nil and type(params) ~= "table" then
        return replyRpcErr(svc, modRef, slot, reqId, "invalid_argument", "params must be a table or null")
    end

    local reqKey = tostring(reqId)
    local cached = svc.seenRpcReqIds[reqKey]
    if cached ~= nil then
        writeRpcResponse(svc, modRef, slot, cached)
        return
    end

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

local function scanRpcSlots(svc, m, startCursor)
    local processed, remainingFound, nextCursor = 0, false, startCursor
    for offset = 0, M.RPC_SLOTS - 1 do
        local slot = (startCursor + offset) % M.RPC_SLOTS
        local reqKey = RPC_REQ_KEYS[slot]
        local raw = mrGet(m, reqKey)
        if type(raw) == "string" and raw ~= "" then
            if processed >= M.MAX_RPC_PER_TICK then
                remainingFound = true
                nextCursor = slot
                break
            end
            mrSet(m, reqKey, "")
            processSingleRpcSlot(svc, m, slot, raw)
            processed = processed + 1
            nextCursor = (slot + 1) % M.RPC_SLOTS
        end
    end
    return processed, remainingFound, nextCursor
end

function M.pumpRpc(svc, modRef, now)
    if type(svc) ~= "table" then return 0 end
    local m = modRef or svc.modRef
    if m == nil then return 0 end

    -- Ultra-fast idle path: single integer read, zero closures when no requests have arrived.
    local reqSeq, okSeq = util.modRefGet(m, "PIC_RPC_REQ_SEQ")
    if not okSeq or reqSeq == nil or reqSeq == svc.lastRpcReqSeq then return 0 end
    if not hasModRef(m) then return 0 end

    local startCursor = (svc.rpcCursor or 0) % M.RPC_SLOTS
    local prevInGameThread = svc.inGameThread
    svc.inGameThread = true
    local okScan, processed, remainingFound, nextCursor = pcall(scanRpcSlots, svc, m, startCursor)
    svc.inGameThread = prevInGameThread

    if okScan then
        svc.rpcCursor = nextCursor
        if not remainingFound then svc.lastRpcReqSeq = reqSeq end
        return processed
    end
    return 0
end

function M.resetSession(svc, newSessionToken, modRef)
    if type(svc) ~= "table" then return false end
    local m = modRef or svc.modRef

    svc.state = "transitioning"
    if type(newSessionToken) == "string" and newSessionToken ~= "" then
        svc.sessionToken = newSessionToken
    elseif newSessionToken ~= nil then
        svc.sessionToken = tostring(newSessionToken)
    else
        svc.sessionToken = "session_" .. tostring(getNow(svc))
    end

    svc.seenRpcReqIds, svc.seenRpcReqOrder = {}, {}
    svc.pendingTransfers = {}
    svc.transferIdempotency, svc.transferIdempotencyOrder = {}, {}
    svc.pendingMutations = {}
    svc.rpcCursor = 0

    local bus = getEventBus(svc)
    if bus then eventsMod.reset(bus, svc.sessionToken, m) end

    if hasModRef(m) then
        for slot = 0, M.RPC_SLOTS - 1 do
            local reqKey = RPC_REQ_KEYS[slot]
            local raw = mrGet(m, reqKey)
            if type(raw) == "string" and raw ~= "" then
                mrSet(m, reqKey, "")
                local decoded = json.decode(raw, RPC_DECODE_OPTS)
                local reqId = type(decoded) == "table" and decoded.reqId or nil
                local enc = encodeRpcResponse(reqId, svc.sessionToken,
                    errResponse("world_transition", "world transition in progress; retry after session ready"))
                writeRpcResponse(svc, m, slot, enc)
            end
        end
        local curReqSeq = mrGet(m, "PIC_RPC_REQ_SEQ")
        if curReqSeq ~= nil then svc.lastRpcReqSeq = curReqSeq end
        M.publishDiscovery(svc, m)
    end
    return true
end

function M.setReady(svc, isReady, modRef)
    if type(svc) ~= "table" then return nil end
    svc.state = (isReady == true) and "ready" or "paused"
    local m = modRef or svc.modRef
    if hasModRef(m) then mrSet(m, "PIC_STATE", svc.state) end
    return svc.state
end

-- ============================================================================
-- Reference External MOD ModRef Client Helper
-- ============================================================================

function M.createModRefClient(modRef, sourceMod, opts)
    opts = type(opts) == "table" and opts or {}
    local client = {
        modRef = modRef,
        sourceMod = (type(sourceMod) == "string" and sourceMod ~= "") and sourceMod or "external_mod",
        sessionToken = nil, apiVersion = nil, modVersion = nil, protocol = nil, state = nil,
        rpcSlots = M.RPC_SLOTS, evtRingSize = 64, capabilities = nil,
        cursorSeq = 0, nextReqSeq = 1,
        preferredSlot = parseStrictNumInt(opts.slot, 0, M.RPC_SLOTS - 1),
    }

    function client:discover()
        if not hasModRef(self.modRef) then return nil, "invalid_modref" end
        local m = self.modRef
        self.apiVersion = mrGet(m, "PIC_API_VERSION")
        self.modVersion = mrGet(m, "PIC_MOD_VERSION")
        self.protocol = mrGet(m, "PIC_PROTOCOL")
        self.sessionToken = mrGet(m, "PIC_SESSION_TOKEN")
        self.state = mrGet(m, "PIC_STATE")
        local slots = tonumber(mrGet(m, "PIC_RPC_SLOTS"))
        if slots and slots >= 1 then self.rpcSlots = math.floor(slots) end
        local ringSize = tonumber(mrGet(m, "PIC_EVT_RING_SIZE"))
        if ringSize and ringSize >= 1 then self.evtRingSize = math.floor(ringSize) end
        local capRaw = mrGet(m, "PIC_CAPABILITIES")
        if type(capRaw) == "string" and capRaw ~= "" then
            local cap = json.decode(capRaw, RPC_DECODE_OPTS)
            if type(cap) == "table" then self.capabilities = cap end
        end
        return {
            apiVersion = self.apiVersion, modVersion = self.modVersion, protocol = self.protocol,
            sessionToken = self.sessionToken, state = self.state, rpcSlots = self.rpcSlots,
            evtRingSize = self.evtRingSize, capabilities = self.capabilities,
        }, nil
    end

    function client:refreshSession()
        if not hasModRef(self.modRef) then return nil end
        self.sessionToken = mrGet(self.modRef, "PIC_SESSION_TOKEN")
        self.state = mrGet(self.modRef, "PIC_STATE")
        return self.sessionToken, self.state
    end

    function client:readInventorySummary()
        if not hasModRef(self.modRef) then return nil, "invalid_modref" end
        local raw = mrGet(self.modRef, "PIC_INVENTORY_SUMMARY")
        if type(raw) ~= "string" or raw == "" then return nil, "empty_summary" end
        return json.decode(raw, RPC_DECODE_OPTS)
    end

    function client:sendRequest(method, params, reqOpts)
        if not hasModRef(self.modRef) then return nil, "invalid_modref" end
        local m = self.modRef
        reqOpts = type(reqOpts) == "table" and reqOpts or {}
        if self.sessionToken == nil and reqOpts.sessionToken == nil then self:refreshSession() end

        local reqId = reqOpts.reqId
        if reqId == nil then
            reqId = self.sourceMod .. "_" .. tostring(self.nextReqSeq)
            self.nextReqSeq = self.nextReqSeq + 1
        end

        local encoded, err = json.encode({
            reqId = reqId,
            sessionToken = reqOpts.sessionToken ~= nil and reqOpts.sessionToken or self.sessionToken,
            sourceMod = self.sourceMod,
            method = method,
            params = params,
        }, CLIENT_ENCODE_OPTS)
        if not encoded then return nil, err or "encode_failed" end

        local chosenSlot
        local preferred = parseStrictNumInt(reqOpts.slot, 0, self.rpcSlots - 1) or self.preferredSlot
        if preferred ~= nil then
            local existing = mrGet(m, RPC_REQ_KEYS[preferred] or ("PIC_RPC_REQ_" .. tostring(preferred)))
            if existing == nil or existing == "" then chosenSlot = preferred end
        end
        if chosenSlot == nil then
            for s = 0, self.rpcSlots - 1 do
                local existing = mrGet(m, RPC_REQ_KEYS[s] or ("PIC_RPC_REQ_" .. tostring(s)))
                if existing == nil or existing == "" then chosenSlot = s; break end
            end
        end
        if chosenSlot == nil then return nil, "rpc_slots_full" end

        -- Write slot payload FIRST, then increment request seq LAST to prevent torn reads.
        if not mrSet(m, RPC_REQ_KEYS[chosenSlot] or ("PIC_RPC_REQ_" .. tostring(chosenSlot)), encoded) then
            return nil, "set_shared_var_failed"
        end
        local curSeq = tonumber(mrGet(m, "PIC_RPC_REQ_SEQ")) or 0
        if not mrSet(m, "PIC_RPC_REQ_SEQ", math.floor(curSeq) + 1) then
            return nil, "set_seq_failed"
        end
        return { slot = chosenSlot, reqId = reqId }, nil
    end

    function client:pollResponse(slot, expectedReqId, consume)
        if not hasModRef(self.modRef) then return nil, "invalid_modref" end
        local resKey = RPC_RES_KEYS[slot] or ("PIC_RPC_RES_" .. tostring(slot))
        local raw = mrGet(self.modRef, resKey)
        if type(raw) ~= "string" or raw == "" then return nil, "pending" end
        local resp, err = json.decode(raw, RPC_DECODE_OPTS)
        if type(resp) ~= "table" then return nil, err or "invalid_json" end
        if expectedReqId ~= nil and resp.reqId ~= expectedReqId then return nil, "req_id_mismatch" end
        if consume ~= false then mrSet(self.modRef, resKey, "") end
        return resp, nil
    end

    function client:callSync(method, params, pumpFn, reqOpts)
        local ticket, err = self:sendRequest(method, params, reqOpts)
        if not ticket then return nil, err end
        if type(pumpFn) == "function" then pcall(pumpFn) end
        return self:pollResponse(ticket.slot, ticket.reqId, true)
    end

    function client:pollEvents(sinceSeq)
        if not hasModRef(self.modRef) then return {}, 0 end
        local m = self.modRef
        local latestSeq = math.floor(tonumber(mrGet(m, "PIC_EVT_SEQ")) or 0)
        local ringSize = math.max(1, math.floor(tonumber(mrGet(m, "PIC_EVT_RING_SIZE")) or self.evtRingSize or 64))
        self.evtRingSize = ringSize

        local afterSeq = math.max(0, sinceSeq ~= nil and math.floor(tonumber(sinceSeq) or 0) or (self.cursorSeq or 0))
        if latestSeq < afterSeq then afterSeq = 0 end
        if latestSeq <= afterSeq then return {}, latestSeq end

        local startSeq, events = math.max(afterSeq + 1, math.max(1, latestSeq - ringSize + 1)), {}
        for s = startSeq, latestSeq do
            local raw = mrGet(m, "PIC_EVT_" .. tostring((s - 1) % ringSize))
            if type(raw) == "string" and raw ~= "" then
                local env = json.decode(raw, RPC_DECODE_OPTS)
                if type(env) == "table" and env.seq == s then events[#events + 1] = env end
            end
        end
        self.cursorSeq = latestSeq
        return events, latestSeq
    end

    return client
end

return M
