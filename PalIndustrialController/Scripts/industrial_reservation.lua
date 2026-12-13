local M = {}

local util = require("industrial_util")
local json = require("industrial_json")

local HEADER_V1 = "PalIndustrialReservations\t1"
local HEADER = "PalIndustrialReservations\t2"
local CORRUPT_MSG = "预留配置文件损坏"
local MAX_QUANTITY = 1000000
local MAX_TS = 999999999999
local MIN_TTL_SEC, MAX_TTL_SEC, DEFAULT_TTL_SEC = 30, 3600, 300

local VALID_STATUS = {
    active = true, partial = true, committed = true,
    released = true, expired = true, preempted = true, conflict = true,
}
local LIVE_STATUS = { active = true, partial = true }

function M.playerSafetyFloors(goals)
    if type(goals) ~= "table" or #goals == 0 then return nil end
    local global, byCamp, hasAny = {}, {}, false
    for _, g in ipairs(goals) do
        if type(g) == "table" and g.enabled ~= false and type(g.itemId) == "string" and g.itemId ~= ""
            and g.batchCount == nil and util.isFiniteNumber(g.target) and g.target > 0 then
            local camp = util.normalizeCampId(g.campId)
            if camp ~= "*" then byCamp[camp] = byCamp[camp] or {} end
            local floors = byCamp[camp] or global
            floors[g.itemId] = math.max(floors[g.itemId] or 0, math.floor(g.target))
            hasAny = true
        end
    end
    return hasAny and { global = global, byCamp = byCamp } or nil
end

local function nowTs(now)
    local n = tonumber(now)
    return (util.isFiniteNumber(n) and n >= 0) and math.floor(n) or os.time()
end

local function isValidIdent(s, maxLen, pattern)
    return type(s) == "string" and #s > 0 and #s <= maxLen and s:match(pattern) ~= nil
end

local function isValidSafeStr(s, maxLen)
    return type(s) == "string" and #s > 0 and #s <= maxLen and not util.hasControlOrTab(s)
end

local function iterSnapshotCamps(snapshot, fn)
    if type(snapshot) ~= "table" then return end
    if type(snapshot.campById) == "table" and next(snapshot.campById) ~= nil then
        for cid, camp in pairs(snapshot.campById) do
            if type(camp) == "table" then fn(cid, camp) end
        end
    elseif type(snapshot.camps) == "table" then
        for i = 1, #snapshot.camps do
            local camp = snapshot.camps[i]
            if type(camp) == "table" and camp.id then fn(camp.id, camp) end
        end
    end
end

local function campStock(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    local normCamp = util.normalizeCampId(campId)
    if normCamp ~= "*" or snapshot.stock ~= nil then return util.campStock(snapshot, normCamp, itemId) end
    local total = 0
    iterSnapshotCamps(snapshot, function(_, camp)
        if type(camp.stock) == "table" then total = total + (camp.stock[itemId] or 0) end
    end)
    return total
end

local function localStockKnown(snapshot, campId, camp)
    camp = camp or util.findCamp(snapshot, campId)
    return type(camp) == "table" and type(camp.stock) == "table"
        and not (camp.unavailable == true or camp.available == false or camp.loaded == false
            or camp.storageError or camp.storageTopologyError
            or (snapshot.unavailableCamps and snapshot.unavailableCamps[campId])
            or (snapshot.storageErrors and snapshot.storageErrors[campId])
            or (snapshot.baseAvailability and snapshot.baseAvailability[campId] == "unloaded_or_inaccessible"))
end

local function stockKnown(snapshot, campId)
    if type(snapshot) ~= "table" or snapshot.incomplete == true then return false end
    if campId ~= "*" then return localStockKnown(snapshot, campId) end
    if snapshot.unavailableCamps and next(snapshot.unavailableCamps) then return false end
    for _, state in pairs(snapshot.baseAvailability or {}) do
        if state == "unloaded_or_inaccessible" then return false end
    end
    local known, any = true, type(snapshot.stock) == "table"
    iterSnapshotCamps(snapshot, function(id, camp)
        any, known = true, known and localStockKnown(snapshot, id, camp)
    end)
    return known and any
end

local function isLiveReservation(r)
    return type(r) == "table" and LIVE_STATUS[r.status] == true and (r.reservedQty or 0) > 0
end

local function copyReservation(r)
    if type(r) ~= "table" then return nil end
    local copy = {
        reservationId = r.reservationId, demandId = r.demandId, sourceMod = r.sourceMod,
        owner = r.owner, itemId = r.itemId, campId = r.campId,
        requestedQty = r.requestedQty, reservedQty = r.reservedQty, committedQty = r.committedQty,
        priority = r.priority, status = r.status, createdAt = r.createdAt,
        expiresAt = r.expiresAt, updatedAt = r.updatedAt,
        idempotencyKey = r.idempotencyKey, conflictQty = r.conflictQty or 0,
    }
    if r.status == "partial" then
        copy.shortfall = math.max(0, (r.requestedQty or 0) - (r.reservedQty or 0) - (r.committedQty or 0))
    end
    return copy
end

local function ensureStore(store)
    if type(store) ~= "table" or store.loadError then return nil end
    store.byId = type(store.byId) == "table" and store.byId or {}
    store.idempotency = type(store.idempotency) == "table" and store.idempotency or {}
    store.receipts = type(store.receipts) == "table" and store.receipts or {}
    store.inFlight = type(store.inFlight) == "table" and store.inFlight or {}
    if type(store.nextSeq) ~= "number" or store.nextSeq < 1 then store.nextSeq = 1 end
    if type(store.maxReservations) ~= "number" or store.maxReservations < 1 then store.maxReservations = 500 end
    if type(store.defaultTtlSec) ~= "number" or store.defaultTtlSec < MIN_TTL_SEC then
        store.defaultTtlSec = DEFAULT_TTL_SEC
    end
    return store
end

local function countLiveReservations(store)
    local count = 0
    for _, r in pairs(store.byId) do
        if isLiveReservation(r) then count = count + 1 end
    end
    return count
end

local function compareListOrder(a, b)
    local pa, pb = a.priority or 0, b.priority or 0
    if pa ~= pb then return pa > pb end
    local ea, eb = a.expiresAt or math.huge, b.expiresAt or math.huge
    if ea ~= eb then return ea < eb end
    local ca, cb = a.createdAt or 0, b.createdAt or 0
    if ca ~= cb then return ca < cb end
    return tostring(a.reservationId or "") < tostring(b.reservationId or "")
end

local function compareReductionOrder(a, b)
    local pa, pb = a.priority or 0, b.priority or 0
    if pa ~= pb then return pa < pb end
    local ca, cb = a.createdAt or 0, b.createdAt or 0
    if ca ~= cb then return ca > cb end
    return tostring(a.reservationId or "") > tostring(b.reservationId or "")
end

local function campSpecificSafetyFloor(safetyFloors, campId, itemId)
    local byCamp = type(safetyFloors) == "table" and safetyFloors.byCamp
    local val = type(byCamp) == "table" and type(byCamp[campId]) == "table" and byCamp[campId][itemId]
    return util.isFiniteNumber(val) and math.max(0, math.floor(val)) or 0
end

local function resolveSafetyFloor(safetyFloors, campId, itemId)
    if type(safetyFloors) ~= "table" or not itemId then return 0 end
    local floor = util.isFiniteNumber(safetyFloors[itemId]) and math.max(0, math.floor(safetyFloors[itemId])) or 0
    if type(safetyFloors.global) == "table" and util.isFiniteNumber(safetyFloors.global[itemId]) then
        floor = math.max(floor, math.max(0, math.floor(safetyFloors.global[itemId])))
    end
    if campId == "*" then
        if type(safetyFloors.byCamp) == "table" then
            local campSum = 0
            for _, items in pairs(safetyFloors.byCamp) do
                if type(items) == "table" and util.isFiniteNumber(items[itemId]) then
                    campSum = campSum + math.max(0, math.floor(items[itemId]))
                end
            end
            floor = math.max(floor, campSum)
        end
    else
        floor = math.max(floor, campSpecificSafetyFloor(safetyFloors, campId, itemId))
    end
    return floor
end

local function resolveScopedMetric(snapshot, campId, itemId, byCampField, globalField, fallbackIfUnmapped)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    local byCamp, global = snapshot[byCampField], snapshot[globalField]
    if campId == "*" then
        if type(global) == "table" and util.isFiniteNumber(global[itemId]) then
            return math.max(0, math.floor(global[itemId]))
        end
        if type(byCamp) == "table" then
            local sum = 0
            for _, items in pairs(byCamp) do
                if type(items) == "table" and util.isFiniteNumber(items[itemId]) then
                    sum = sum + math.max(0, math.floor(items[itemId]))
                end
            end
            return sum
        end
        return 0
    end
    if type(byCamp) == "table" and type(byCamp[campId]) == "table" and util.isFiniteNumber(byCamp[campId][itemId]) then
        return math.max(0, math.floor(byCamp[campId][itemId]))
    end
    if type(global) == "table" then
        if type(global[campId]) == "table" and util.isFiniteNumber(global[campId][itemId]) then
            return math.max(0, math.floor(global[campId][itemId]))
        end
        if util.isFiniteNumber(global[itemId]) and global[itemId] > 0 then
            local awaitingCamp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[itemId]
            if not awaitingCamp and not fallbackIfUnmapped and snapshot.awaiting and snapshot.stationIds then
                local st = snapshot.awaiting[itemId] and snapshot.stationIds[snapshot.awaiting[itemId]]
                awaitingCamp = st and st.camp
            end
            if awaitingCamp == campId or (fallbackIfUnmapped and awaitingCamp == nil) then
                return math.max(0, math.floor(global[itemId]))
            end
        end
    end
    return 0
end

local function resolveUnconfirmedDelivery(snapshot, campId, itemId)
    return resolveScopedMetric(snapshot, campId, itemId, "unconfirmedDeliveryByCamp", "unconfirmedDelivery", true)
end

local function resolveInTransit(snapshot, campId, itemId)
    return resolveScopedMetric(snapshot, campId, itemId, "inTransitByCamp", "inTransit", false)
end

local function resolveStationBuffered(snapshot, campId, itemId)
    local stations = type(snapshot) == "table" and itemId and snapshot.stations
    if type(stations) ~= "table" then return 0 end
    local total = 0
    for i = 1, #stations do
        local st = stations[i]
        if type(st) == "table" and (campId == "*" or st.camp == campId) then
            if st.queueItem == itemId and util.isFiniteNumber(st.queueCount) and st.queueCount > 0 then
                total = total + math.floor(st.queueCount)
            end
            if st.outputItem == itemId and util.isFiniteNumber(st.outputCount) and st.outputCount > 0 then
                total = total + math.floor(st.outputCount)
            end
        end
    end
    return total
end

function M.newStore(opts)
    opts = type(opts) == "table" and opts or {}
    return {
        byId = {}, idempotency = {}, receipts = {}, inFlight = {}, nextSeq = 1, dirty = false,
        maxReservations = util.parseStrictInt(opts.maxReservations, 1, 100000) or 500,
        defaultTtlSec = util.parseStrictInt(opts.defaultTtlSec, MIN_TTL_SEC, MAX_TTL_SEC) or DEFAULT_TTL_SEC,
    }
end

local function validReceiptId(id)
    return isValidSafeStr(id, 192) and id ~= "-"
end

local function decodeLedger(lines)
    local store = M.newStore()
    local v2, last = lines[1] == HEADER, #lines
    if v2 then
        if lines[last] ~= ("END\t" .. (last - 2)) then return nil end
        last = last - 1
    elseif lines[1] ~= HEADER_V1 then return nil end

    local previousOptionsRaw, previousOptions
    for i = 2, last do
        local line = lines[i]
        local cols = util.splitTabs(line)
        if v2 and #cols == 4 and cols[1] == "COMMIT" then
            local id, resId, amount = cols[2], cols[3], util.parseStrictInt(cols[4], 1, MAX_QUANTITY)
            if cols[4] == "-" then amount = false end
            if not validReceiptId(id) or store.receipts[id] or not store.byId[resId] or amount == nil then return nil end
            store.receipts[id] = { reservationId = resId, amount = amount }
        elseif v2 or line ~= "" then
            if #cols ~= (v2 and 17 or 14) then return nil end
            local resId, demandRaw, sourceMod, owner, itemId, campId =
                cols[1], cols[2], cols[3], cols[4], cols[5], cols[6]
            local reqQty = util.parseStrictInt(cols[7], 1, MAX_QUANTITY)
            local resQty = util.parseStrictInt(cols[8], 0, MAX_QUANTITY)
            local comQty = util.parseStrictInt(cols[9], 0, MAX_QUANTITY)
            local prio, st = util.parseStrictInt(cols[10], -1, 2), cols[11]
            local createdAt = util.parseStrictInt(cols[12], 0, MAX_TS)
            local expiresRaw = util.parseStrictInt(cols[13], 0, MAX_TS)
            local idemRaw = cols[14]
            local updatedAt = not v2 and createdAt or util.parseStrictInt(cols[15], 0, MAX_TS)
            local conflictQty = not v2 and 0 or util.parseStrictInt(cols[16], 0, MAX_QUANTITY)
            local requestOptions
            if v2 and cols[17] ~= "-" then
                if idemRaw == "-" then return nil end
                local rawOptions = cols[17]
                if rawOptions ~= previousOptionsRaw then
                    local opts = json.decode(rawOptions)
                    if type(opts) ~= "table" or type(opts.allowPartial) ~= "boolean"
                        or type(opts.allowPreempt) ~= "boolean" then return nil end
                    previousOptionsRaw, previousOptions = rawOptions, opts
                end
                requestOptions = { allowPartial = previousOptions.allowPartial, allowPreempt = previousOptions.allowPreempt }
            end

            local valid = isValidIdent(resId, 128, "^[%w_%-%.:]+$") and store.byId[resId] == nil
                and isValidSafeStr(demandRaw, 96) and isValidIdent(sourceMod, 48, "^[%w_%-]+$")
                and isValidSafeStr(owner, 64) and isValidIdent(itemId, 96, "^[%w_%-]+$")
                and isValidIdent(campId, 64, "^[%w_%-%*]+$")
                and reqQty ~= nil and resQty ~= nil and comQty ~= nil and prio ~= nil
                and VALID_STATUS[st] == true and createdAt ~= nil and expiresRaw ~= nil
                and isValidSafeStr(idemRaw, 128) and updatedAt ~= nil and conflictQty ~= nil
                and resQty + comQty + conflictQty <= reqQty
                and (LIVE_STATUS[st] == true) == (resQty > 0)
            if not valid then return nil end

            local idempotencyKey = idemRaw ~= "-" and idemRaw or nil
            local idemIndex = idempotencyKey and (sourceMod .. "|" .. idempotencyKey)
            if idemIndex and store.idempotency[idemIndex] then return nil end
            store.byId[resId] = {
                reservationId = resId, demandId = demandRaw ~= "-" and demandRaw or nil,
                sourceMod = sourceMod, owner = owner, itemId = itemId,
                campId = util.normalizeCampId(campId),
                requestedQty = reqQty, reservedQty = resQty, committedQty = comQty,
                priority = prio, status = st, createdAt = createdAt, updatedAt = updatedAt,
                expiresAt = expiresRaw > 0 and expiresRaw or nil,
                idempotencyKey = idempotencyKey, conflictQty = conflictQty, requestOptions = requestOptions,
            }
            -- Terminal rows preserve idempotency receipts and the sequence used to issue new IDs.
            local seqNum = tonumber(resId:match("^res_(%d+)_"))
            if seqNum and seqNum >= store.nextSeq then store.nextSeq = seqNum + 1 end
            if idemIndex then store.idempotency[idemIndex] = resId end
        end
    end

    store.dirty = false
    return store, nil
end

function M.read(path)
    return util.loadLedger(path, M.newStore, decodeLedger, CORRUPT_MSG)
end

-- Only these two immutable booleans are part of the reservation request contract.
-- Keep the JSON field compatible without encoding every closed row again on each save.
local OPTION_JSON = {
    [false] = { [false] = '{"allowPartial":false,"allowPreempt":false}', [true] = '{"allowPartial":false,"allowPreempt":true}' },
    [true] = { [false] = '{"allowPartial":true,"allowPreempt":false}', [true] = '{"allowPartial":true,"allowPreempt":true}' },
}

function M.write(path, store, replaceFn)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    if type(path) ~= "string" or path == "" then return nil, "invalid_path" end

    local rows = {}
    for _, r in pairs(store.byId) do if type(r) == "table" then rows[#rows + 1] = r end end
    table.sort(rows, function(a, b) return tostring(a.reservationId or "") < tostring(b.reservationId or "") end)

    local lines = { HEADER }
    for i = 1, #rows do
        local r = rows[i]
        local owner = (type(r.owner) == "string" and r.owner ~= "") and r.owner or r.sourceMod
        local camp = util.normalizeCampId(r.campId)
        local dem = (type(r.demandId) == "string" and r.demandId ~= "") and r.demandId or "-"
        local idem = (type(r.idempotencyKey) == "string" and r.idempotencyKey ~= "") and r.idempotencyKey or "-"
        if util.hasControlOrTab(r.reservationId) or util.hasControlOrTab(dem)
            or not isValidIdent(r.sourceMod, 48, "^[%w_%-]+$") or util.hasControlOrTab(owner)
            or not isValidIdent(r.itemId, 96, "^[%w_%-]+$") or not camp:match("^[%w_%-%*]+$")
            or util.hasControlOrTab(idem) then
            return nil, "invalid_reservation_record"
        end
        local requestOptions, flags = "-", r.requestOptions
        if flags ~= nil then
            if type(flags) ~= "table" or type(flags.allowPartial) ~= "boolean" or type(flags.allowPreempt) ~= "boolean" then
                return nil, "invalid_reservation_request"
            end
            requestOptions = OPTION_JSON[flags.allowPartial][flags.allowPreempt]
        end
        lines[#lines + 1] = table.concat({
            r.reservationId, dem, r.sourceMod, owner, r.itemId, camp,
            tostring(util.clampInt(r.requestedQty, 1, MAX_QUANTITY, 1)),
            tostring(util.clampInt(r.reservedQty, 0, MAX_QUANTITY, 0)),
            tostring(util.clampInt(r.committedQty, 0, MAX_QUANTITY, 0)),
            tostring(util.clampInt(r.priority, -1, 2, 0)),
            VALID_STATUS[r.status] and r.status or "released",
            tostring(util.clampInt(r.createdAt, 0, MAX_TS, 0)),
            tostring(r.expiresAt and util.clampInt(r.expiresAt, 1, MAX_TS, 0) or 0), idem,
            tostring(util.clampInt(r.updatedAt, 0, MAX_TS, r.createdAt or 0)),
            tostring(util.clampInt(r.conflictQty, 0, MAX_QUANTITY, 0)), requestOptions,
        }, "\t")
    end
    for _, id in ipairs(util.sortedKeys(store.receipts)) do
        local receipt = store.receipts[id]
        if not validReceiptId(id) or not store.byId[receipt.reservationId] then return nil, "invalid_commit_receipt" end
        lines[#lines + 1] = table.concat({
            "COMMIT", id, receipt.reservationId, receipt.amount and tostring(receipt.amount) or "-",
        }, "\t")
    end
    lines[#lines + 1] = "END\t" .. (#lines - 1)

    local ok, err = util.writeLedger(path, lines, replaceFn)
    if ok then store.dirty = false end
    return ok, err
end

-- Pre-aggregates live reservations by (itemId, campId), station buffers, and camps in ONE O(R + S + K) pass.
function M.buildStockContext(store, snapshot, safetyFloors)
    store = ensureStore(store)
    local resByItem, camps = {}, {}
    if store then
        for _, r in pairs(store.byId) do
            if isLiveReservation(r) and r.itemId then
                local b = resByItem[r.itemId]
                if not b then b = { total = 0, global = 0, byCamp = {} }; resByItem[r.itemId] = b end
                local qty = r.reservedQty or 0
                b.total = b.total + qty
                if r.campId == "*" then b.global = b.global + qty
                else b.byCamp[r.campId] = (b.byCamp[r.campId] or 0) + qty end
            end
        end
    end
    iterSnapshotCamps(snapshot, function(cid, camp) camps[#camps + 1] = { id = cid, camp = camp } end)
    return {
        resByItem = resByItem,
        stationBuffered = util.buildStationBufferedIndex(snapshot),
        camps = camps,
        safetyFloors = safetyFloors,
        itemCache = {},
    }
end

local function computeBreakdown(store, snapshot, itemId, campId, safetyFloors, stockCtx)
    store = ensureStore(store)
    local normCamp = util.normalizeCampId(campId)
    local actual = campStock(snapshot, normCamp, itemId)
    local safetyReserve = resolveSafetyFloor(safetyFloors, normCamp, itemId)
    local unconfirmedDelivery = resolveUnconfirmedDelivery(snapshot, normCamp, itemId)
    local inTransit = resolveInTransit(snapshot, normCamp, itemId)

    local stationBuffered
    if type(stockCtx) == "table" and type(stockCtx.stationBuffered) == "table" then
        local sb = stockCtx.stationBuffered
        stationBuffered = math.floor(normCamp == "*"
            and ((sb.global and sb.global[itemId]) or 0)
            or ((sb.byCamp and sb.byCamp[normCamp] and sb.byCamp[normCamp][itemId]) or 0))
    else
        stationBuffered = resolveStationBuffered(snapshot, normCamp, itemId)
    end

    local campRes, globalRes, totalAllRes
    if type(stockCtx) == "table" and type(stockCtx.resByItem) == "table" then
        local b = itemId and stockCtx.resByItem[itemId]
        campRes, globalRes, totalAllRes = (b and b.byCamp) or {}, (b and b.global) or 0, (b and b.total) or 0
    else
        campRes, globalRes, totalAllRes = {}, 0, 0
        if store and itemId then
            for _, r in pairs(store.byId) do
                if isLiveReservation(r) and r.itemId == itemId then
                    local qty = r.reservedQty or 0
                    totalAllRes = totalAllRes + qty
                    if r.campId == "*" then globalRes = globalRes + qty
                    else campRes[r.campId] = (campRes[r.campId] or 0) + qty end
                end
            end
        end
    end

    local localRes = normCamp ~= "*" and (campRes[normCamp] or 0) or 0
    local otherFree, globalActual, globalSafety, globalUnconfirmed = 0, actual, safetyReserve, unconfirmedDelivery
    local reserved, available

    if normCamp == "*" then
        reserved = totalAllRes
        available = math.max(0, actual - safetyReserve - reserved - unconfirmedDelivery)
    else
        local useCache = type(stockCtx) == "table" and type(stockCtx.itemCache) == "table"
            and stockCtx.safetyFloors == safetyFloors and itemId ~= nil
        if useCache then
            local ic = stockCtx.itemCache[itemId]
            if not ic then
                local sumStock, sumFree, freeByCamp = 0, 0, {}
                for i = 1, #(stockCtx.camps or {}) do
                    local entry = stockCtx.camps[i]
                    local cid, st = entry.id, (entry.camp.stock and entry.camp.stock[itemId]) or 0
                    local f = math.max(0, st - campSpecificSafetyFloor(safetyFloors, cid, itemId)
                        - (campRes[cid] or 0) - resolveUnconfirmedDelivery(snapshot, cid, itemId))
                    sumStock, sumFree, freeByCamp[cid] = sumStock + st, sumFree + f, (freeByCamp[cid] or 0) + f
                end
                ic = {
                    sumFree = sumFree, freeByCamp = freeByCamp,
                    globalActual = math.max(campStock(snapshot, "*", itemId), sumStock),
                    globalSafety = resolveSafetyFloor(safetyFloors, "*", itemId),
                    globalUnconfirmed = resolveUnconfirmedDelivery(snapshot, "*", itemId),
                }
                stockCtx.itemCache[itemId] = ic
            end
            otherFree = ic.sumFree - (ic.freeByCamp[normCamp] or 0)
            globalActual, globalSafety, globalUnconfirmed = ic.globalActual, ic.globalSafety, ic.globalUnconfirmed
        else
            local campStockSum = actual
            iterSnapshotCamps(snapshot, function(cid, camp)
                if cid ~= normCamp then
                    local st = (camp.stock and camp.stock[itemId]) or 0
                    campStockSum = campStockSum + st
                    otherFree = otherFree + math.max(0, st - campSpecificSafetyFloor(safetyFloors, cid, itemId)
                        - (campRes[cid] or 0) - resolveUnconfirmedDelivery(snapshot, cid, itemId))
                end
            end)
            globalActual = math.max(campStock(snapshot, "*", itemId), campStockSum)
            globalSafety = resolveSafetyFloor(safetyFloors, "*", itemId)
            globalUnconfirmed = resolveUnconfirmedDelivery(snapshot, "*", itemId)
        end

        reserved = localRes + math.max(0, globalRes - otherFree)
        local localAvail = math.max(0, actual - safetyReserve - reserved - unconfirmedDelivery)
        local globalAvail = math.max(0, globalActual - globalSafety - totalAllRes - globalUnconfirmed)
        available = math.min(localAvail, globalAvail)
    end

    local known = stockKnown(snapshot, normCamp)
    return {
        itemId = itemId, campId = normCamp, actual = actual, safetyReserve = safetyReserve,
        reserved = reserved, unconfirmedDelivery = unconfirmedDelivery,
        available = known and available or 0, stockKnown = known, inTransit = inTransit, stationBuffered = stationBuffered,
    }, {
        localRes = localRes, globalRes = globalRes, totalAllRes = totalAllRes,
        otherFree = otherFree, globalActual = globalActual,
        globalSafety = globalSafety, globalUnconfirmed = globalUnconfirmed,
    }
end

function M.getStockBreakdown(store, snapshot, itemId, campId, safetyFloors, stockCtx)
    local breakdown = computeBreakdown(store, snapshot, itemId, campId, safetyFloors, stockCtx)
    return breakdown
end

-- Single source of truth for transferable stock with optional caller-owned reservation.
function M.getTransferableWithReservation(store, snapshot, sourceCamp, itemId, sourceMod, reservationId, safetyFloors, stockCtx, demandId, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store", "reservation ledger unavailable" end
    local normSource = util.normalizeCampId(sourceCamp)
    local bd, sc = computeBreakdown(store, snapshot, itemId, normSource, safetyFloors, stockCtx)
    if not bd.stockKnown then return nil, "snapshot_incomplete", "source stock is unknown" end
    if reservationId == nil or reservationId == "" then return bd.available or 0, nil, nil end

    local r = store and store.byId[reservationId] or nil
    if type(r) ~= "table" then return nil, "reservation_not_found", "reservation not found: " .. tostring(reservationId) end
    if r.sourceMod ~= sourceMod then return nil, "forbidden_reservation", "reservation does not belong to sourceMod: " .. tostring(sourceMod) end
    if not isLiveReservation(r) or (r.expiresAt and r.expiresAt <= nowTs(now)) then
        return nil, "reservation_not_active", "reservation is not active: " .. tostring(reservationId)
    end
    if r.demandId ~= demandId then return nil, "reservation_mismatch", "reservation demand mismatch" end
    if store.inFlight[reservationId] then return nil, "reservation_in_flight", "reservation already has an unsettled transfer" end
    if r.itemId ~= itemId then return nil, "reservation_mismatch", "reservation item mismatch" end
    if r.campId ~= normSource and r.campId ~= "*" then return nil, "reservation_mismatch", "reservation camp mismatch" end

    local ownQty = r.reservedQty or 0
    local otherCampReservedAtSource = math.max(0, sc.localRes - (r.campId == normSource and ownQty or 0))
    local actualAtSource, safetyAtSource = bd.actual or 0, bd.safetyReserve or 0
    local reservedAtSource, unconfAtSource = bd.reserved or 0, bd.unconfirmedDelivery or 0
    local maxPhysicalAtSource = math.max(0, actualAtSource - safetyAtSource - otherCampReservedAtSource - unconfAtSource)
    local ownContrib = r.campId == normSource
        and math.min(ownQty, reservedAtSource)
        or math.min(ownQty, math.max(0, reservedAtSource - otherCampReservedAtSource), maxPhysicalAtSource)
    local usableAtSource = math.max(0, actualAtSource - safetyAtSource - math.max(0, reservedAtSource - ownContrib) - unconfAtSource)
    return math.min(usableAtSource, maxPhysicalAtSource, ownQty), nil, nil
end

function M.reserve(store, snapshot, req, now, safetyFloors)
    store = ensureStore(store)
    if not store then return nil, {}, "invalid_store" end
    if type(req) ~= "table" then return nil, {}, "invalid_request" end

    local sourceMod = req.sourceMod
    if not isValidIdent(sourceMod, 48, "^[%w_%-]+$") then return nil, {}, "invalid_source_mod" end
    local owner = req.owner == nil and sourceMod or req.owner
    if not isValidSafeStr(owner, 64) then return nil, {}, "invalid_owner" end
    local itemId = req.itemId
    if not isValidIdent(itemId, 96, "^[%w_%-]+$") then return nil, {}, "invalid_item_id" end
    local quantity = util.parseStrictInt(req.quantity, 1, MAX_QUANTITY)
    if not quantity then return nil, {}, "invalid_quantity" end
    local campId = util.normalizeCampId(req.campId)
    if not isValidIdent(campId, 64, "^[%w_%-%*]+$") then return nil, {}, "invalid_camp_id" end
    local priority = req.priority == nil and 0 or util.parseStrictInt(req.priority, -1, 2)
    if priority == nil then return nil, {}, "invalid_priority" end
    if sourceMod ~= "player" and priority > 1 and req.allowCritical ~= true then priority = 1 end
    local ttlSec = req.ttlSec == nil and store.defaultTtlSec or util.parseStrictInt(req.ttlSec, MIN_TTL_SEC, MAX_TTL_SEC)
    if ttlSec == nil then return nil, {}, "invalid_ttl" end

    local demandId
    if req.demandId ~= nil and req.demandId ~= "" then
        if not isValidSafeStr(req.demandId, 96) or req.demandId == "-" then return nil, {}, "invalid_demand_id" end
        demandId = req.demandId
    end
    local allowPartial, allowPreempt = req.allowPartial == true, req.allowPreempt == true
    local idempotencyKey
    if req.idempotencyKey ~= nil and req.idempotencyKey ~= "" then
        if not isValidSafeStr(req.idempotencyKey, 128) or req.idempotencyKey == "-" then
            return nil, {}, "invalid_idempotency_key"
        end
        idempotencyKey = req.idempotencyKey
        local existingId = store.idempotency[sourceMod .. "|" .. idempotencyKey]
        local existing = existingId and store.byId[existingId]
        if existing then
            local opts = existing.requestOptions
            if existing.itemId ~= itemId or existing.requestedQty ~= quantity
                or (req.owner ~= nil and existing.owner ~= owner)
                or (req.campId ~= nil and existing.campId ~= campId)
                or (req.priority ~= nil and existing.priority ~= priority)
                or (req.demandId ~= nil and existing.demandId ~= demandId)
                or (req.ttlSec ~= nil and existing.expiresAt and existing.expiresAt - existing.createdAt ~= ttlSec)
                or (opts and req.allowPartial ~= nil and opts.allowPartial ~= allowPartial)
                or (opts and req.allowPreempt ~= nil and opts.allowPreempt ~= allowPreempt) then
                return nil, {}, "idempotency_conflict"
            end
            return copyReservation(existing), {}, nil
        end
    end
    if not stockKnown(snapshot, campId) then return nil, {}, "snapshot_incomplete" end
    if countLiveReservations(store) >= store.maxReservations then return nil, {}, "max_reservations_exceeded" end

    now = nowTs(now)
    local breakdown, sc = computeBreakdown(store, snapshot, itemId, campId, safetyFloors)
    local events, grantedQty, status = {}, 0, nil

    if breakdown.available >= quantity then
        grantedQty, status = quantity, "active"
    elseif allowPreempt then
        local candidates = {}
        for _, r in pairs(store.byId) do
            if isLiveReservation(r) and not store.inFlight[r.reservationId]
                and r.itemId == itemId and (r.priority or 0) < priority
                and (campId == "*" or r.campId == campId or r.campId == "*") then
                candidates[#candidates + 1] = r
            end
        end
        table.sort(candidates, compareReductionOrder)

        -- O(1) closed-form preemption per candidate (0 temporary mutations, 0 breakdown re-scans).
        local capLocal = breakdown.actual - breakdown.safetyReserve - breakdown.unconfirmedDelivery
        local capGlobal = sc.globalActual - sc.globalSafety - sc.globalUnconfirmed
        local localRes, globalRes, totalAllRes, otherFree = sc.localRes, sc.globalRes, sc.totalAllRes, sc.otherFree
        local curAvail, plans = breakdown.available, {}

        for i = 1, #candidates do
            if curAvail >= quantity then break end
            local r = candidates[i]
            local probeMax = r.reservedQty
            if probeMax > 0 then
                local baseVal, ceilVal
                if campId == "*" then
                    baseVal, ceilVal = capGlobal - totalAllRes, math.huge
                elseif r.campId == campId then
                    baseVal = math.min(capLocal - localRes - math.max(0, globalRes - otherFree), capGlobal - totalAllRes)
                    ceilVal = math.huge
                else
                    ceilVal = capLocal - localRes
                    baseVal = math.min(capLocal - localRes - globalRes + otherFree, capGlobal - totalAllRes)
                end
                local targetAvail = math.min(math.max(0, math.min(ceilVal, baseVal + probeMax)), quantity)
                if targetAvail > curAvail then
                    local actualTake = targetAvail - baseVal
                    totalAllRes = totalAllRes - actualTake
                    if campId ~= "*" then
                        if r.campId == campId then localRes = localRes - actualTake
                        else globalRes = globalRes - actualTake end
                    end
                    curAvail = targetAvail
                    plans[#plans + 1] = { rec = r, take = actualTake }
                end
            end
        end

        if curAvail >= quantity then grantedQty, status = quantity, "active"
        elseif allowPartial and curAvail > 0 then grantedQty, status = curAvail, "partial"
        else return nil, {}, "insufficient_stock" end

        for i = 1, #plans do
            local r, take = plans[i].rec, plans[i].take
            r.reservedQty, r.updatedAt = r.reservedQty - take, now
            if r.reservedQty <= 0 then
                r.reservedQty, r.status = 0, "preempted"
            end
            events[#events + 1] = {
                kind = "preempted", reservationId = r.reservationId, demandId = r.demandId,
                sourceMod = r.sourceMod, owner = r.owner, itemId = r.itemId, campId = r.campId,
                preemptedQty = take, remainingQty = r.reservedQty, status = r.status, preemptedBy = sourceMod,
            }
        end
    elseif allowPartial and breakdown.available > 0 then
        grantedQty, status = breakdown.available, "partial"
    else
        return nil, {}, "insufficient_stock"
    end

    local seq = store.nextSeq
    local reservationId = "res_" .. seq .. "_" .. sourceMod
    while store.byId[reservationId] do seq = seq + 1; reservationId = "res_" .. seq .. "_" .. sourceMod end
    store.nextSeq = seq + 1

    local rec = {
        reservationId = reservationId, demandId = demandId, sourceMod = sourceMod, owner = owner,
        itemId = itemId, campId = campId, requestedQty = quantity, reservedQty = grantedQty,
        committedQty = 0, priority = priority, status = status, createdAt = now,
        expiresAt = now + ttlSec, updatedAt = now, idempotencyKey = idempotencyKey, conflictQty = 0,
        requestOptions = idempotencyKey and { allowPartial = allowPartial, allowPreempt = allowPreempt },
    }
    store.byId[reservationId] = rec
    if idempotencyKey then store.idempotency[sourceMod .. "|" .. idempotencyKey] = reservationId end
    store.dirty = true
    return copyReservation(rec), events, nil
end

function M.release(store, reservationId, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local r = store.byId[reservationId]
    if not r then return nil, "reservation_not_found" end
    if not LIVE_STATUS[r.status] then return nil, "reservation_not_active" end
    if store.inFlight[reservationId] then return nil, "reservation_in_flight" end
    r.reservedQty, r.status, r.updatedAt = 0, "released", nowTs(now)
    store.dirty = true
    local out = copyReservation(r)
    return out, nil
end

local function bulkTransition(store, now, targetStatus, predicate)
    store = ensureStore(store)
    if not store then return {} end
    now = nowTs(now)
    local targets = {}
    for _, r in pairs(store.byId) do
        if LIVE_STATUS[r.status] and not store.inFlight[r.reservationId] and predicate(r) then targets[#targets + 1] = r end
    end
    table.sort(targets, function(a, b) return tostring(a.reservationId or "") < tostring(b.reservationId or "") end)
    local out = {}
    for i = 1, #targets do
        local r = targets[i]
        r.reservedQty, r.status, r.updatedAt = 0, targetStatus, now
        store.dirty = true
        out[i] = copyReservation(r)
    end
    return out
end

function M.releaseByDemand(store, demandId, now, sourceMod)
    if type(demandId) ~= "string" or demandId == "" then return {} end
    return bulkTransition(store, now, "released", function(r)
        return r.demandId == demandId and (sourceMod == nil or r.sourceMod == sourceMod)
    end)
end

function M.releaseTerminalDemands(store, demands, now)
    if type(demands) ~= "table" then return {} end
    return bulkTransition(store, now, "released", function(r)
        local d = r.demandId and demands[r.demandId]
        return d and d.sourceMod == r.sourceMod
            and (d.status == "completed" or d.status == "cancelled" or d.status == "expired")
    end)
end

function M.commit(store, reservationId, amount, now, receiptId)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local r = store.byId[reservationId]
    if not r then return nil, "reservation_not_found" end
    local requested = false
    if amount ~= nil then
        requested = util.parseStrictInt(amount, 1, MAX_QUANTITY)
        if requested == nil then return nil, "invalid_amount" end
    end
    if receiptId then
        if not validReceiptId(receiptId) then return nil, "invalid_receipt_id" end
        local receipt = store.receipts[receiptId]
        if receipt then
            if receipt.reservationId ~= reservationId or receipt.amount ~= requested then return nil, "receipt_conflict" end
            return copyReservation(r), nil, true
        end
    elseif store.inFlight[reservationId] then return nil, "reservation_in_flight" end
    -- Expiry blocks new commitments, not settlement of a verified move.
    now = nowTs(now)
    if not LIVE_STATUS[r.status] or (not receiptId and r.expiresAt and now >= r.expiresAt) then
        return nil, "reservation_not_active"
    end
    if (r.reservedQty or 0) <= 0 then return nil, "reservation_empty" end

    if receiptId and requested and requested > r.reservedQty then return nil, "reservation_amount_exceeded" end
    local commitAmt = requested and math.min(r.reservedQty, requested) or r.reservedQty

    r.committedQty, r.reservedQty, r.updatedAt = (r.committedQty or 0) + commitAmt, r.reservedQty - commitAmt, now
    if r.reservedQty <= 0 then r.reservedQty, r.status = 0, "committed" end
    if receiptId then store.receipts[receiptId] = { reservationId = reservationId, amount = requested } end
    store.dirty = true
    local out = copyReservation(r)
    return out, nil
end

function M.forgetReceipt(store, receiptId)
    store = ensureStore(store)
    if store and store.receipts[receiptId] then store.receipts[receiptId], store.dirty = nil, true end
end

function M.expire(store, now)
    local ts = nowTs(now)
    return bulkTransition(store, ts, "expired", function(r) return r.expiresAt ~= nil and ts >= r.expiresAt end)
end

function M.reconcile(store, snapshot, now)
    store = ensureStore(store)
    if not store or type(snapshot) ~= "table" or snapshot.incomplete == true then return {} end
    now = nowTs(now)

    local byItem, itemOrder, protectedItems = {}, {}, {}
    for _, r in pairs(store.byId) do
        if isLiveReservation(r) then
            if store.inFlight[r.reservationId] then protectedItems[r.itemId] = true end
            local list = byItem[r.itemId]
            if not list then list = {}; byItem[r.itemId] = list; itemOrder[#itemOrder + 1] = r.itemId end
            list[#list + 1] = r
        end
    end
    table.sort(itemOrder)
    local globalKnown = stockKnown(snapshot, "*")

    local conflicts, conflictById = {}, {}
    local function trimList(list, actualStock)
        local sum = 0
        for j = 1, #list do sum = sum + (list[j].reservedQty or 0) end
        local excess = sum - actualStock
        if excess <= 0 then return end
        table.sort(list, compareReductionOrder)
        for j = 1, #list do
            if excess <= 0 then break end
            local r = list[j]
            local lost = math.min(r.reservedQty or 0, excess)
            if lost > 0 then
                r.reservedQty, r.conflictQty, r.updatedAt = r.reservedQty - lost, (r.conflictQty or 0) + lost, now
                if r.reservedQty <= 0 then r.reservedQty, r.status = 0, "conflict" end
                store.dirty = true
                local existing = conflictById[r.reservationId]
                if existing then
                    existing.lostQty, existing.remainingQty, existing.actualStock = existing.lostQty + lost, r.reservedQty, actualStock
                else
                    local entry = {
                        reservationId = r.reservationId, demandId = r.demandId, sourceMod = r.sourceMod,
                        itemId = r.itemId, campId = r.campId, lostQty = lost,
                        remainingQty = r.reservedQty, actualStock = actualStock,
                    }
                    conflictById[r.reservationId] = entry
                    conflicts[#conflicts + 1] = entry
                end
                excess = excess - lost
            end
        end
    end

    for i = 1, #itemOrder do
        local itemId, list = itemOrder[i], byItem[itemOrder[i]]
        if not protectedItems[itemId] then
        local byCamp, campOrder = {}, {}
        for j = 1, #list do
            local r = list[j]
            if r.campId ~= "*" then
                local cList = byCamp[r.campId]
                if not cList then cList = {}; byCamp[r.campId] = cList; campOrder[#campOrder + 1] = r.campId end
                cList[#cList + 1] = r
            end
        end
        table.sort(campOrder)
        local allKnown = globalKnown
        for _, campId in ipairs(campOrder) do
            if localStockKnown(snapshot, campId) then trimList(byCamp[campId], campStock(snapshot, campId, itemId))
            else allKnown = false end
        end

        if allKnown then
            local liveAll = {}
            for j = 1, #list do if isLiveReservation(list[j]) then liveAll[#liveAll + 1] = list[j] end end
            trimList(liveAll, campStock(snapshot, "*", itemId))
        end
        end
    end

    return conflicts
end

function M.getEffectiveReserves(store, excludeDemandIds)
    store = ensureStore(store)
    local byCamp, global = {}, {}
    if not store then return { byCamp = byCamp, global = global } end
    local excludeSet = {}
    if type(excludeDemandIds) == "table" then
        for k, v in pairs(excludeDemandIds) do
            if type(v) == "string" then excludeSet[v] = true
            elseif v == true and type(k) == "string" then excludeSet[k] = true end
        end
    end
    for _, r in pairs(store.byId) do
        if isLiveReservation(r) and not (r.demandId and excludeSet[r.demandId]) then
            local qty = r.reservedQty or 0
            if r.campId == "*" then
                global[r.itemId] = (global[r.itemId] or 0) + qty
            else
                local campMap = byCamp[r.campId]
                if not campMap then campMap = {}; byCamp[r.campId] = campMap end
                campMap[r.itemId] = (campMap[r.itemId] or 0) + qty
            end
        end
    end
    return { byCamp = byCamp, global = global }
end

function M.list(store, filter)
    store = ensureStore(store)
    if not store then return {} end
    filter = type(filter) == "table" and filter or {}
    local filterCamp = filter.campId ~= nil and util.normalizeCampId(filter.campId) or nil
    local matched = {}
    for _, r in pairs(store.byId) do
        if type(r) == "table"
            and (filter.sourceMod == nil or r.sourceMod == filter.sourceMod)
            and (filter.owner == nil or r.owner == filter.owner)
            and (filter.status == nil or r.status == filter.status)
            and (filter.itemId == nil or r.itemId == filter.itemId)
            and (filterCamp == nil or r.campId == filterCamp)
            and (filter.demandId == nil or r.demandId == filter.demandId)
            and (filter.activeOnly ~= true or LIVE_STATUS[r.status]) then
            matched[#matched + 1] = r
        end
    end
    table.sort(matched, compareListOrder)
    local out = {}
    for i = 1, #matched do out[i] = copyReservation(matched[i]) end
    return out
end

return M
