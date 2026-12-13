local util = require("industrial_util")
local json = require("industrial_json")

local M = {}
local entryPattern = "^([PT])\t([%w_%-]+)\t(%x+)\t(%x+)\t(%d+)\t(%d+)\t([01])\t([%w_%-]+)\t(%d+)\t([%x,]*)"
local orderSeq = 0

-- A missing primary with a temporary or previous journal is ambiguous. Never
-- replay work from an older version of the file after an interrupted replacement.
local function mayExist(path)
    local file, _, code = io.open(path, "rb")
    if file then file:close(); return true end
    return code ~= 2
end

-- Share the checked temporary-write/backup/replace implementation with the subsidiary ledgers.
function M.replace(path, lines)
    if type(lines) == "table" then
        lines = table.concat(lines, "\n") .. (#lines > 0 and "\n" or "")
    end
    return util.atomicReplace(path, lines, true)
end

local function guid(v) return type(v) == "string" and #v == 32 and v:match("^%x+$") ~= nil end
local function validToken(v) return type(v) == "string" and v ~= "" and v:match("^[%w_%-]+$") ~= nil end
local function parseNonNegInt(raw) return type(raw) == "string" and raw:match("^%d+$") and util.parseStrictInt(raw, 0) or nil end
local function validDemandId(t) return type(t) == "string" and t ~= "" and t ~= "-" and t:match("^[%w_%-%.:%*]+$") ~= nil end

local function parseDemandIds(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    if raw == "-" then return {} end
    local list, pos, len = {}, 1, #raw
    while true do
        local comma = raw:find(",", pos, true)
        local token = comma and raw:sub(pos, comma - 1) or raw:sub(pos)
        if not validDemandId(token) then return nil end
        list[#list + 1] = token
        if not comma then break end
        pos = comma + 1
        if pos > len then return nil end
    end
    return list
end

local function allocateOrderId(used, baseId)
    if not used[baseId] then used[baseId] = true; return baseId end
    local idx = 2
    while used[baseId .. "_" .. tostring(idx)] do idx = idx + 1 end
    local id = baseId .. "_" .. tostring(idx)
    used[id] = true
    return id
end

local function synthesizeLegacyOrderId(kind, item, first)
    local prefix = kind == "T" and "legacyT_" or "legacyP_"
    local suffix = type(first) == "string" and first:sub(1, 8) or "00000000"
    if suffix == "" or not suffix:match("^[%w_%-]+$") then suffix = "00000000" end
    return prefix .. tostring(item or "unknown") .. "_" .. suffix
end

local function makeRecord(orderId, kind, item, first, second, count, delivered, baseline, seen, recipe, since, storageKey, manual, startedAt, demandIds)
    return {
        orderId = orderId, kind = kind, item = item, first = first, second = second,
        count = count, delivered = delivered, baseline = baseline, seen = seen,
        recipe = kind == "P" and recipe or nil, missingSince = since > 0 and since or nil,
        storageKey = storageKey, manual = manual, startedAt = startedAt, demandIds = demandIds,
    }
end

function M.makeOrderId(kind, seqOrRand, now)
    local prefix = kind == "T" and "T" or "P"
    local ts = math.max(0, math.floor(tonumber(now) or 0))
    local seqStr = seqOrRand ~= nil and tostring(seqOrRand):gsub("[^%w_%-]", "_") or nil
    if not seqStr or seqStr == "" then
        orderSeq = orderSeq + 1
        seqStr = tostring(orderSeq)
    end
    return prefix .. "_" .. tostring(ts) .. "_" .. seqStr
end

local function findLegacyRawKey(t, k)
    if k ~= false and type(k) ~= "string" then return nil, nil end
    local bestRawKey, bestSortKey, bestRec
    if type(k) == "string" then
        for rk, rec in pairs(t) do
            if type(rec) == "table" and rec.orderId == k then return rk, rec end
        end
    end
    for rk, rec in pairs(t) do
        if type(rec) == "table" and ((k == false and rec.kind == "T") or (k ~= false and rec.kind == "P" and rec.item == k)) then
            local sortKey = type(rec.orderId) == "string" and rec.orderId or tostring(rk)
            if not bestSortKey or sortKey < bestSortKey then
                bestRawKey, bestSortKey, bestRec = rk, sortKey, rec
            end
        end
    end
    return bestRawKey, bestRec
end

local recordsMt = {
    __index = function(t, k)
        local _, rec = findLegacyRawKey(t, k)
        return rec
    end,
    __newindex = function(t, k, v)
        if v == nil then
            local rk = findLegacyRawKey(t, k)
            if rk ~= nil then rawset(t, rk, nil) end
            return
        end
        if k == false and type(v) == "table" and v.kind == "T" then
            local rk = findLegacyRawKey(t, false)
            if rk ~= nil then rawset(t, rk, nil) end
        end
        rawset(t, k, v)
    end,
}

function M.wrapRecords(records)
    records = type(records) == "table" and records or {}
    if getmetatable(records) ~= recordsMt then setmetatable(records, recordsMt) end
    return records
end

local META_LIMIT = { maxBytes = 2 * 1024 * 1024, sortKeys = true, maxDepth = 9 }
local REQUEST_STATES = { queued = true, moving = true, partial = true, completed = true, failed = true, unconfirmed = true }
local function jsonInt(n, min, max)
    return type(n) == "number" and util.parseStrictInt(n, min, max or math.maxinteger)
end

local function validMove(m)
    return type(m) == "table" and guid(m.source) and guid(m.destination) and m.source ~= m.destination
        and guid(m.ticket) and jsonInt(m.slot, 0)
        and jsonInt(m.beforeSource, 0) and jsonInt(m.beforeDestination, 0) and true or false
end

M.validMoveEvidence = validMove

-- Compare the exact source/destination captured before the RPC. This is an
-- observation, not native acknowledgement or permission to resend a move.
function M.observeMove(record, snapshot)
    local m = type(record) == "table" and record.move
    if not validMove(m) or type(snapshot) ~= "table" or snapshot.incomplete then return "unobservable" end
    local source = snapshot.storage and snapshot.storage[m.source]
    local dest = snapshot.storage and snapshot.storage[m.destination]
    if type(source) ~= "table" or type(dest) ~= "table"
        or source.camp ~= record.first or dest.camp ~= record.second
        or type(source.stock) ~= "table" or type(dest.stock) ~= "table" then return "unobservable" end
    if not snapshot.campById or not snapshot.campById[record.first] or not snapshot.campById[record.second]
        or (snapshot.unavailableCamps and (snapshot.unavailableCamps[record.first] or snapshot.unavailableCamps[record.second])) then
        return "unobservable"
    end
    local fromNow = util.parseStrictInt(source.stock[record.item] or 0, 0)
    local toNow = util.parseStrictInt(dest.stock[record.item] or 0, 0)
    local limit = util.parseStrictInt(record.count, 1)
    if not fromNow or not toNow or not limit then return "unobservable" end
    local sent, got = m.beforeSource - fromNow, toNow - m.beforeDestination
    if sent < 0 or got < 0 or sent > limit or got > limit then return "conflict" end
    if sent == 0 or got == 0 then return "waiting" end
    if sent ~= got then return "conflict" end
    return sent == limit and "received" or "partial", sent
end

local function validMeta(meta, ids)
    if type(meta) ~= "table" or not jsonInt(meta.seq, 1)
        or type(meta.requests) ~= "table" or type(meta.orders) ~= "table" then return false end
    local keys, count = {}, 0
    for id, r in pairs(meta.requests) do
        count = count + 1
        if count > 1024 or type(r) ~= "table" or not validToken(id) or r.transferRequestId ~= id
            or not validToken(r.sourceMod) or not validToken(r.itemId) or not guid(r.sourceCamp)
            or not guid(r.destCamp) or r.sourceCamp == r.destCamp or not jsonInt(r.amount, 1, 1000000)
            or not jsonInt(r.moved, 0, r.amount) or type(r.status) ~= "string" or not REQUEST_STATES[r.status]
            or (r.reservationId ~= nil and not validToken(r.reservationId))
            or (r.demandId ~= nil and not validDemandId(r.demandId)) then return false end
        if r.idempotencyKey ~= nil then
            if type(r.idempotencyKey) ~= "string" or r.idempotencyKey == "" or #r.idempotencyKey > 128
                or util.hasControlOrTab(r.idempotencyKey) then return false end
            local key = r.sourceMod .. "|" .. r.idempotencyKey
            if keys[key] then return false end
            keys[key] = true
        end
    end
    for id, e in pairs(meta.orders) do
        if not ids[id] or type(e) ~= "table"
            or (e.reasonCode ~= nil and not validToken(e.reasonCode))
            or (e.txnId ~= nil and not validToken(e.txnId))
            or (e.collected ~= nil and not jsonInt(e.collected, 0))
            or (e.managedPickup ~= nil and e.managedPickup ~= true)
            or (e.pendingAllocation ~= nil and (not jsonInt(e.pendingAllocation, 1)
                or not jsonInt(e.allocationAt, 1)))
            or (e.pendingAllocation == nil and e.allocationAt ~= nil)
            or (e.bufferKey ~= nil and (type(e.bufferKey) ~= "string" or not e.bufferKey:match("^%x+:%d+$")))
            or (e.bufferedConfirmed ~= nil and not jsonInt(e.bufferedConfirmed, 0))
            or (e.transferRequestId ~= nil and not meta.requests[e.transferRequestId])
            or (e.move ~= nil and not validMove(e.move)) then return false end
    end
    return true
end

function M.read(path)
    if type(path) ~= "string" or path == "" then return nil, "任务记录路径无效" end
    local file, _, code = io.open(path, "rb")
    if not file then
        if code ~= 2 then return nil, "任务记录无法读取 · 已暂停补货" end
        if mayExist(path .. ".tmp") or mayExist(path .. ".previous") then return nil, "任务记录写入中断" end
        return M.wrapRecords({})
    end
    local records = {}
    local header = file:read("*l")
    if header then header = header:gsub("\r$", "") end
    local isV1, isV2, isV3 = header == "PalIndustrialJournal\t1", header == "PalIndustrialJournal\t2", header == "PalIndustrialJournal\t3"
    local isV4 = header == "PalIndustrialJournal\t4"
    local formatOk = isV1 or isV2 or isV3 or isV4
    local meta, ordersById
    if isV1 or isV2 then
        local pattern = entryPattern .. (isV1 and "$" or "\t([01])$")
        local seenLegacy, usedIds = {}, {}
        for rawLine in file:lines() do
            local kind, item, first, second, count, baseline, seen, recipe, since, storageKey, manual = rawLine:gsub("\r$", ""):match(pattern)
            local legacyKey = item
            if kind == "T" then legacyKey = false end
            count = count and util.parseStrictInt(count, 1) or nil
            baseline = baseline and util.parseStrictInt(baseline, 0) or nil
            since = since and util.parseStrictInt(since, 0) or nil
            if not kind or not guid(first) or not guid(second) or not count or not baseline or not since
                or seenLegacy[legacyKey] or (recipe == "-") ~= (kind == "T") then
                formatOk = false; break
            end
            seenLegacy[legacyKey] = true
            local orderId = allocateOrderId(usedIds, synthesizeLegacyOrderId(kind, item, first))
            records[orderId] = makeRecord(orderId, kind, item, first, second, count, 0, baseline,
                seen == "1", recipe, since, storageKey, manual == "1", 0, {})
        end
    elseif isV3 or isV4 then
        local seenOrderIds = {}
        ordersById = {}
        for rawLine in file:lines() do
            local line = rawLine:gsub("\r$", "")
            if isV4 and line:sub(1, 5) == "META\t" then
                meta = json.decode(line:sub(6), META_LIMIT)
                formatOk = validMeta(meta, seenOrderIds) and file:read(1) == nil
                break
            end
            local cols = util.splitTabs(line)
            if #cols ~= 15 then formatOk = false; break end
            local orderId, kind, item, first, second = cols[1], cols[2], cols[3], cols[4], cols[5]
            local count, delivered, baseline = parseNonNegInt(cols[6]), parseNonNegInt(cols[7]), parseNonNegInt(cols[8])
            local seen, recipe, since, storageKey, manual = cols[9], cols[10], parseNonNegInt(cols[11]), cols[12], cols[13]
            local startedAt, demandIds = parseNonNegInt(cols[14]), parseDemandIds(cols[15])
            if not validToken(orderId) or seenOrderIds[orderId] or (kind ~= "P" and kind ~= "T")
                or not validToken(item) or not guid(first) or not guid(second)
                or not count or count < 1 or not delivered or delivered > count or not baseline
                or (seen ~= "0" and seen ~= "1") or not validToken(recipe) or (recipe == "-") ~= (kind == "T")
                or not since or not storageKey:match("^[%x,]*$")
                or (manual ~= "0" and manual ~= "1") or not startedAt or not demandIds then
                formatOk = false; break
            end
            seenOrderIds[orderId] = true
            local storeKey = orderId
            if kind == "T" and orderId:sub(1, 8) == "legacyT_" and records[false] == nil then
                storeKey = false
            end
            local r = makeRecord(orderId, kind, item, first, second, count, delivered, baseline,
                seen == "1", recipe, since, storageKey, manual == "1", startedAt, demandIds)
            records[storeKey], ordersById[orderId] = r, r
        end
    end
    file:close()
    if not formatOk or (isV4 and not meta) then return nil, "账本文件损坏，请先人工核验" end
    if meta then
        for id, e in pairs(meta.orders) do
            local r = ordersById[id]
            r.reasonCode, r.txnId, r.move, r.transferRequestId = e.reasonCode, e.txnId, e.move, e.transferRequestId
            r.collected = e.collected and math.min(e.collected, r.count) or nil
            if e.managedPickup and r.kind ~= "P" then return nil, "账本生产收运标记无效" end
            r.managedPickup = e.managedPickup
            if e.pendingAllocation ~= nil and (r.kind ~= "P" or e.pendingAllocation > r.delivered) then
                return nil, "账本生产结算记录损坏，请先人工核验"
            end
            r.pendingAllocation, r.allocationAt = e.pendingAllocation, e.allocationAt
            r.bufferKey = e.bufferKey
            r.bufferedConfirmed = e.bufferedConfirmed and math.min(e.bufferedConfirmed, r.count) or nil
        end
        return M.wrapRecords(records), nil, { seq = meta.seq, requests = meta.requests }
    end
    return M.wrapRecords(records)
end

function M.write(path, records, state)
    local items, seenRec = {}, {}
    for key, record in pairs(records or {}) do
        if type(record) == "table" and not seenRec[record] then
            seenRec[record] = true
            if (record.kind ~= "P" and record.kind ~= "T") or not validToken(record.item)
                or (record.kind == "P" and (not validToken(record.recipe) or record.recipe == "-")) then
                return nil, "无法记录原版物品或配方 ID"
            end
            local count = util.parseStrictInt(record.count, 1)
            local baseline = util.parseStrictInt(record.baseline, 0)
            local storageKey = record.storageKey or ""
            if not guid(record.first) or not guid(record.second) or not count or not baseline
                or type(storageKey) ~= "string" or not storageKey:match("^[%x,]*$") then
                return nil, "账本记录字段无效"
            end
            local demandIdsStr = "-"
            if type(record.demandIds) == "table" and #record.demandIds > 0 then
                local cleanIds = {}
                for i = 1, #record.demandIds do
                    local dId = record.demandIds[i]
                    if not validDemandId(dId) then return nil, "账本记录需求 ID 无效" end
                    cleanIds[i] = dId
                end
                demandIdsStr = table.concat(cleanIds, ",")
            end
            local baseId = validToken(record.orderId) and record.orderId
                or (validToken(key) and key or synthesizeLegacyOrderId(record.kind, record.item, record.first))
            items[#items + 1] = {
                key = tostring(key), baseId = baseId, record = record,
                count = count, baseline = baseline, storageKey = storageKey, demandIdsStr = demandIdsStr,
            }
        end
    end
    table.sort(items, function(a, b)
        if a.baseId ~= b.baseId then return a.baseId < b.baseId end
        local ra, rb = a.record, b.record
        if ra.kind ~= rb.kind then return ra.kind < rb.kind end
        if ra.item ~= rb.item then return ra.item < rb.item end
        if ra.first ~= rb.first then return ra.first < rb.first end
        if ra.second ~= rb.second then return ra.second < rb.second end
        return a.key < b.key
    end)

    local usedIds, collided, rows, extra = {}, false, {}, {}
    for i = 1, #items do
        local e = items[i]
        local r = e.record
        local orderId = allocateOrderId(usedIds, e.baseId)
        if orderId ~= e.baseId then collided = true end
        if r.pendingAllocation ~= nil and (r.kind ~= "P" or type(r.pendingAllocation) ~= "number"
            or r.pendingAllocation > math.min(e.count, tonumber(r.delivered) or 0)) then
            return nil, "无效的生产结算记录"
        end
        if r.managedPickup ~= nil and (r.kind ~= "P" or r.managedPickup ~= true) then
            return nil, "账本生产收运标记无效"
        end
        if r.reasonCode or r.txnId or r.move or r.transferRequestId or r.collected ~= nil or r.bufferKey
            or r.pendingAllocation ~= nil or r.allocationAt ~= nil or r.managedPickup then
            extra[orderId] = { reasonCode = r.reasonCode, txnId = r.txnId, move = r.move,
                transferRequestId = r.transferRequestId, collected = r.collected, managedPickup = r.managedPickup,
                bufferKey = r.bufferKey, bufferedConfirmed = r.bufferedConfirmed,
                pendingAllocation = r.pendingAllocation, allocationAt = r.allocationAt }
        end
        rows[i] = {
            orderId = orderId,
            line = table.concat({
                orderId, r.kind, r.item, r.first, r.second, e.count,
                math.min(e.count, math.max(0, math.floor(tonumber(r.delivered) or 0))), e.baseline,
                r.seen and "1" or "0", r.kind == "P" and r.recipe or "-",
                math.max(0, math.floor(tonumber(r.missingSince) or 0)), e.storageKey,
                r.manual and "1" or "0", math.max(0, math.floor(tonumber(r.startedAt) or 0)), e.demandIdsStr,
            }, "\t"),
        }
    end
    if collided then table.sort(rows, function(a, b) return a.orderId < b.orderId end) end
    local writeMeta = state ~= nil or next(extra) ~= nil
    local lines = { writeMeta and "PalIndustrialJournal\t4" or "PalIndustrialJournal\t3" }
    for i = 1, #rows do lines[i + 1] = rows[i].line end
    if writeMeta then
        local meta = { seq = state and state.seq or 1, requests = state and state.requests or {}, orders = extra }
        if not validMeta(meta, usedIds) then return nil, "账本附加字段无效" end
        local encoded, reason = json.encode(meta, META_LIMIT)
        if not encoded then return nil, reason end
        lines[#lines + 1] = "META\t" .. encoded
    end
    return M.replace(path, lines)
end

local function recordHasDemandId(rec, demandId)
    if type(rec.demandIds) ~= "table" then return false end
    for i = 1, #rec.demandIds do if rec.demandIds[i] == demandId then return true end end
    return false
end

local function recordMatchesCamp(rec, campId)
    if rec.kind == "T" then return rec.first == campId or rec.second == campId or rec.fromCamp == campId or rec.toCamp == campId end
    return rec.second == campId
end

local function recordSortLess(recA, keyA, recB, keyB)
    local sa = type(recA.orderId) == "string" and recA.orderId or tostring(keyA)
    local sb = type(recB.orderId) == "string" and recB.orderId or tostring(keyB)
    if sa ~= sb then return sa < sb end
    local ia, ib = tostring(recA.item or ""), tostring(recB.item or "")
    if ia ~= ib then return ia < ib end
    return tostring(recA.first or "") < tostring(recB.first or "")
end

function M.listOrders(records, filter)
    if type(records) ~= "table" then return {} end
    filter = type(filter) == "table" and filter or nil
    local entries, seenRec = {}, {}
    for key, rec in pairs(records) do
        if type(rec) == "table" and not seenRec[rec] then
            seenRec[rec] = true
            local match = true
            if filter then
                if filter.kind ~= nil and rec.kind ~= filter.kind then match = false end
                if match and filter.item ~= nil and rec.item ~= filter.item then match = false end
                if match and filter.camp ~= nil and not recordMatchesCamp(rec, filter.camp) then match = false end
                if match and filter.station ~= nil and (rec.kind == "T" or (rec.station or rec.first) ~= filter.station) then match = false end
                if match and filter.demandId ~= nil and not recordHasDemandId(rec, filter.demandId) then match = false end
                if match and filter.manual ~= nil and (rec.manual == true) ~= (filter.manual == true) then match = false end
            end
            if match then entries[#entries + 1] = { key = key, rec = rec } end
        end
    end
    table.sort(entries, function(a, b) return recordSortLess(a.rec, a.key, b.rec, b.key) end)
    local result = {}
    for i = 1, #entries do result[i] = entries[i].rec end
    return result
end

function M.findByStation(records, stationId)
    if type(records) ~= "table" or type(stationId) ~= "string" or stationId == "" then return nil end
    local bestRec, bestKey
    for key, rec in pairs(records) do
        if type(rec) == "table" and rec.kind == "P" and (rec.station or rec.first) == stationId then
            if not bestRec or recordSortLess(rec, key, bestRec, bestKey) then bestRec, bestKey = rec, key end
        end
    end
    return bestRec
end

function M.findByCampAndItem(records, campId, itemId)
    if type(records) ~= "table" or type(campId) ~= "string" or campId == "" or type(itemId) ~= "string" or itemId == "" then
        return nil
    end
    local bestRec, bestKey
    for key, rec in pairs(records) do
        if type(rec) == "table" and rec.kind == "P" and rec.item == itemId and rec.second == campId then
            if not bestRec or recordSortLess(rec, key, bestRec, bestKey) then bestRec, bestKey = rec, key end
        end
    end
    return bestRec
end

-- Old linked transfer intents still need review, even without the new
-- transaction marker. Only marked, previously verified moves can settle.
function M.isLinkedPlannerTransfer(record)
    if not record or record.kind ~= "T" or record.transferRequestId or type(record.orderId) ~= "string"
        or type(record.demandIds) ~= "table" or #record.demandIds == 0 then return false end
    if record.first ~= record.second then return true end
    return record.txnId == record.orderId and (record.reasonCode == "collect_unconfirmed"
        or record.reasonCode == "expedition_reward_unconfirmed")
end

function M.plannerTransferReceiptId(record)
    if M.isLinkedPlannerTransfer(record) and record.txnId == record.orderId and M.validMoveEvidence(record.move)
        and math.type(record.count) == "integer" and math.type(record.delivered) == "integer"
        and record.delivered > 0 and record.delivered <= record.count then
        return "plan:" .. record.orderId
    end
end

function M.hasTransferForCampItem(records, campId, itemId)
    if type(records) ~= "table" or type(campId) ~= "string" or campId == "" or type(itemId) ~= "string" or itemId == "" then
        return false
    end
    for _, rec in pairs(records) do
        if type(rec) == "table" and rec.kind == "T" and rec.item == itemId and recordMatchesCamp(rec, campId) then
            return true
        end
    end
    return false
end

local function extractAwaitingStationId(val)
    local stId = util.awaitingEntryStationId(val)
    if stId then return stId end
    if type(val) == "table" then
        stId = val.station or val.first
        if type(stId) == "string" and stId ~= "" then return stId end
    end
    return nil
end

function M.canStartOrder(records, snapshot, campId, itemId, stationId)
    local hasStation = type(stationId) == "string" and stationId ~= ""
    local hasCampItem = type(campId) == "string" and campId ~= "" and type(itemId) == "string" and itemId ~= ""
    if type(records) == "table" and (hasStation or hasCampItem) then
        local campItemBusy, transferInFlight = false, false
        for _, rec in pairs(records) do
            if type(rec) == "table" then
                if rec.kind == "P" then
                    if hasStation and (rec.station or rec.first) == stationId then return false, "station_busy" end
                    if hasCampItem and rec.item == itemId and rec.second == campId then campItemBusy = true end
                elseif rec.kind == "T" and hasCampItem and rec.item == itemId and recordMatchesCamp(rec, campId) then
                    transferInFlight = true
                end
            end
        end
        if campItemBusy then return false, "camp_item_serialized" end
        if transferInFlight then return false, "transfer_in_flight" end
    end
    if type(snapshot) == "table" then
        local byCamp = snapshot.awaitingByCamp
        if type(byCamp) == "table" then
            if hasStation then
                for _, campMap in pairs(byCamp) do
                    if type(campMap) == "table" then
                        for _, val in pairs(campMap) do
                            if extractAwaitingStationId(val) == stationId then return false, "station_busy" end
                        end
                    end
                end
            end
            if hasCampItem and type(byCamp[campId]) == "table" and byCamp[campId][itemId] ~= nil then
                return false, "camp_item_serialized"
            end
        end
        if type(snapshot.awaiting) == "table" then
            if hasStation then
                for _, stId in pairs(snapshot.awaiting) do
                    if stId == stationId then return false, "station_busy" end
                end
            end
            if hasCampItem then
                local awaitingSt = snapshot.awaiting[itemId]
                if awaitingSt ~= nil then
                    local awaitingCamp = (snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[itemId])
                        or (type(awaitingSt) == "string" and snapshot.stationIds and snapshot.stationIds[awaitingSt] and snapshot.stationIds[awaitingSt].camp)
                    if awaitingCamp == campId then return false, "camp_item_serialized" end
                end
            end
        end
    end
    return true
end

-- Keep the native queue, device output, and inferred unobserved quantity
-- disjoint. A delivery is only inferred after seeing work at the same station
-- and finding the matching quantity in the same camp with no station backlog.
function M.holdsStock(snapshot, item, campId)
    if type(snapshot) ~= "table" or item == nil then return false end
    local byCamp = snapshot.awaitingByCamp
    if type(byCamp) == "table" then
        if util.isAwaitingAtCamp(snapshot, campId, item) then return true end
        if campId ~= nil then
            if type(byCamp[campId]) == "table" and byCamp[campId][item] ~= nil then return true end
        else
            for _, cm in pairs(byCamp) do
                if type(cm) == "table" and cm[item] ~= nil then return true end
            end
        end
    end
    local stationId = snapshot.awaiting and snapshot.awaiting[item]
    local camp = (snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[item])
        or (stationId and snapshot.stationIds and snapshot.stationIds[stationId] and snapshot.stationIds[stationId].camp)
    if camp then return camp == campId end
    return stationId ~= nil
end

local function onlyEmptyChestsAdded(oldKey, newKey, storage, campId, item)
    if type(oldKey) ~= "string" or type(newKey) ~= "string" or type(storage) ~= "table" then return false end
    local remaining, count = {}, 0
    for id in oldKey:gmatch("[^,]+") do
        if not guid(id) or remaining[id] then return false end
        remaining[id], count = true, count + 1
    end
    if count == 0 then return false end
    local seen, added = {}, false
    for id in newKey:gmatch("[^,]+") do
        local chest = storage[id]
        if not guid(id) or seen[id] or type(chest) ~= "table" or chest.camp ~= campId
            or type(chest.stock) ~= "table" then return false end
        seen[id] = true
        if remaining[id] then
            remaining[id], count = nil, count - 1
        else
            if chest.stock[item] ~= nil and chest.stock[item] ~= 0 then return false end
            added = true
        end
    end
    return count == 0 and added
end

function M.recordCollection(record, received)
    if not record or record.kind ~= "P" or math.type(received) ~= "integer" or received < 1 then return false end
    -- The earlier sample was observed before this live, verified pickup.
    -- Close that interval so the post-RPC scan cannot count the pickup again.
    local previous = record.collected or 0
    if not record.managedPickup then previous = math.max(previous, record.bufferedConfirmed or 0) end
    local confirmed = math.min(record.count, previous + received)
    record.collected, record.bufferedConfirmed, record.bufferSample = confirmed, not record.managedPickup and confirmed or nil, nil
    return true
end

function M.observe(record, snapshot, now)
    if record.manual then return "manual", nil, 0 end
    local camp = snapshot.campById and snapshot.campById[record.second]
    local station = snapshot.stationIds and snapshot.stationIds[record.first]
    local unavailable = snapshot.incomplete or not camp or type(camp.stock) ~= "table"
        or camp.unavailable == true or camp.storageError or camp.storageTopologyError == true
        or (snapshot.baseAvailability and snapshot.baseAvailability[record.second] == "unloaded_or_inaccessible")
        or (snapshot.unavailableCamps and snapshot.unavailableCamps[record.second])
        or (snapshot.unavailableDevices and snapshot.unavailableDevices[record.first])
        or (station and station.queueUnknown)
    if unavailable then
        record.missingSince, record.bufferSample, record.nativeEmptySince = nil, nil, nil
        return "unobservable", nil, 0
    end
    if camp.storageKey ~= record.storageKey then
        if not onlyEmptyChestsAdded(record.storageKey, camp.storageKey, snapshot.storage, record.second, record.item) then
            record.manual = true
            return "topology", nil, 0
        end
        record.storageKey = camp.storageKey
    end
    local outstanding, progressed, buffered = 0, false, 0
    if station and station.camp == record.second then
        local queued = station.activeRecipe == record.recipe and station.queueItem == record.item and station.queueCount or 0
        buffered = station.outputItem == record.item and station.outputCount or 0
        outstanding = queued + buffered
        progressed = (queued > 0 or buffered > 0) and not record.seen
    end
    local stock = camp.stock[record.item] or 0
    local campDelta = math.max(0, stock - record.baseline)
    if station and station.camp == record.second and station.outputKnown == true
        and guid(station.outputContainerId) and util.parseStrictInt(station.outputSlotIndex, 0) then
        local key = station.outputContainerId .. ":" .. station.outputSlotIndex
        local previous = record.bufferSample
        if not record.bufferKey then record.bufferKey = key end
        if record.managedPickup or key ~= record.bufferKey or (station.outputItem ~= nil and station.outputItem ~= record.item)
            or (station.activeRecipe and station.activeRecipe ~= record.recipe) then
            record.bufferSample = nil
        else
            if previous then
                local observed = math.max(0, math.min(previous.quantity - buffered, stock - previous.stock))
                if observed > 0 then
                    record.bufferedConfirmed = math.min(record.count, (record.bufferedConfirmed or 0) + observed)
                end
            end
            record.bufferSample = { quantity = buffered, stock = stock }
        end
    else
        record.bufferSample = nil
    end
    local prevDelivered = math.max(0, tonumber(record.delivered) or 0)
    -- The active pickup and observed buffer can describe the same movement.
    -- A managed order can only settle through a verified pickup, not a
    -- coincidental increase of identical items in another chest.
    local legacyBuffer = not record.managedPickup and record.bufferedConfirmed or 0
    local verified = math.min(record.count, math.max(0, record.collected or 0, legacyBuffer or 0))
    local verifiedDelta = math.max(0, verified - prevDelivered)
    if verifiedDelta > 0 then record.delivered = verified end
    if verified >= record.count then return "received", 0, verifiedDelta end
    local stationSwitchedRecipe = station ~= nil and type(station.activeRecipe) == "string"
        and station.activeRecipe ~= "" and station.activeRecipe ~= record.recipe and outstanding == 0
    local legacyStockOnly = not record.managedPickup and not record.bufferKey
    if legacyStockOnly and record.seen and campDelta >= record.count
        and ((station and station.camp == record.second and (station.idle or stationSwitchedRecipe)) or station == nil) then
        local finalDelta = math.max(0, record.count - prevDelivered)
        record.delivered = record.count
        return "received", 0, finalDelta
    end
    local nativeSlotEmpty = record.seen and station and station.camp == record.second and station.idle == true
        and station.queueCount == 0 and station.outputKnown == true and station.outputCount == 0 and not station.activeRecipe
        and record.bufferKey and guid(station.outputContainerId) and util.parseStrictInt(station.outputSlotIndex, 0)
        and (station.outputContainerId .. ":" .. station.outputSlotIndex) == record.bufferKey
    if nativeSlotEmpty then
        -- An idle native station has no quantity in transit. A manual pickup
        -- may have gone to a backpack, so do not credit it to the camp or retry.
        -- Absence and unreadable slots cannot count as an observation of this slot.
        if record.nativeEmptySince and now - record.nativeEmptySince >= 2 then
            record.manual = true
            return "native_ended", nil, verifiedDelta
        end
        if not record.nativeEmptySince or record.nativeEmptySince > now then record.nativeEmptySince = now end
        return "checking_native_end", nil, verifiedDelta
    end
    record.nativeEmptySince = nil
    if outstanding == 0 then
        if not record.missingSince or record.missingSince > now then record.missingSince = now end
    else
        record.missingSince = nil
    end
    if record.missingSince and now - record.missingSince >= 90 then
        record.manual = true
        return "uncertain", nil, verifiedDelta
    end
    local producedBound = legacyStockOnly and record.seen and math.max(0, record.count - outstanding) or 0
    local inferredDelta = math.max(0, math.min(producedBound, campDelta) - math.max(prevDelivered, verified))
    if inferredDelta > 0 then record.delivered = math.max(prevDelivered, verified) + inferredDelta end
    local deltaDelivered = verifiedDelta + inferredDelta
    local effectiveReceived = math.max(legacyStockOnly and campDelta or 0, tonumber(record.delivered) or 0)
    local missing = math.max(0, record.count - effectiveReceived - outstanding)
    return progressed and "seen" or "waiting", missing, deltaDelivered
end

-- Runtime-only shared station & order ownership conflict detection.
-- Never mutates snapshot or deliveries and never cancels any order.
function M.newOwnershipState() return { prevStations = {}, externalUntil = {}, conflicts = {} } end

local function recordOwnershipConflict(ownershipState, newConflicts, interferedItems,
    stId, stCamp, recItem, kind, isNewEpisode, now, cooldownSec, takeoverCooldown,
    expKey, expVal, actKey, actVal)
    local extUntil = ownershipState.externalUntil
    if isNewEpisode then
        extUntil[stId] = math.max(extUntil[stId] or 0, now + cooldownSec)
        local conflict = { at = now, kind = kind, station = stId, camp = stCamp, item = recItem, [expKey] = expVal, [actKey] = actVal }
        ownershipState.conflicts[stId] = conflict
        newConflicts[#newConflicts + 1] = conflict
    else
        extUntil[stId] = math.max(extUntil[stId] or 0, now + takeoverCooldown)
    end
    if recItem then interferedItems[recItem] = { kind = kind, station = stId, camp = stCamp, [expKey] = expVal, [actKey] = actVal } end
end

function M.observeStationOwnership(ownershipState, snapshot, deliveries, now, cooldownSec)
    if type(ownershipState) ~= "table" then ownershipState = M.newOwnershipState() end
    ownershipState.prevStations = type(ownershipState.prevStations) == "table" and ownershipState.prevStations or {}
    ownershipState.externalUntil = type(ownershipState.externalUntil) == "table" and ownershipState.externalUntil or {}
    ownershipState.conflicts = type(ownershipState.conflicts) == "table" and ownershipState.conflicts or {}
    now, cooldownSec = tonumber(now) or 0, tonumber(cooldownSec) or 180
    local takeoverCooldown = math.min(60, cooldownSec)
    snapshot, deliveries = type(snapshot) == "table" and snapshot or {}, type(deliveries) == "table" and deliveries or {}

    local trackedByStation, trackedItemByStation, awaitingStations = {}, {}, {}
    for itemKey, rec in pairs(deliveries) do
        if type(rec) == "table" and rec.kind ~= "T" then
            local stId = rec.station or rec.first
            if type(stId) == "string" and stId ~= "" and not trackedByStation[stId] then
                trackedByStation[stId] = rec
                trackedItemByStation[stId] = rec.item or (type(itemKey) == "string" and itemKey or nil)
            end
        end
    end
    if type(snapshot.awaiting) == "table" then
        for _, stId in pairs(snapshot.awaiting) do
            if type(stId) == "string" and stId ~= "" then awaitingStations[stId] = true end
        end
    end
    if type(snapshot.awaitingByCamp) == "table" then
        for _, campMap in pairs(snapshot.awaitingByCamp) do
            if type(campMap) == "table" then
                for _, val in pairs(campMap) do
                    local stId = extractAwaitingStationId(val)
                    if stId then awaitingStations[stId] = true end
                end
            end
        end
    end

    local newConflicts, interferedItems, liveStations = {}, {}, {}
    for _, st in ipairs(snapshot.stations or {}) do
        if type(st) == "table" and type(st.id) == "string" and st.id ~= "" then
            local stId = st.id
            liveStations[stId] = st
            local prev, rec, recItem = ownershipState.prevStations[stId], trackedByStation[stId], trackedItemByStation[stId]
            local hasActiveRecipe = type(st.activeRecipe) == "string" and st.activeRecipe ~= ""
            local qCount = type(st.queueCount) == "number" and st.queueCount or 0
            local prevQCount = prev and type(prev.queueCount) == "number" and prev.queueCount or 0

            if rec ~= nil and rec.seen == true and hasActiveRecipe and st.activeRecipe ~= rec.recipe then
                local prevConflict = ownershipState.conflicts[stId]
                local isNewEpisode = not (prevConflict and prevConflict.kind == "recipe_changed"
                    and prevConflict.expectedRecipe == rec.recipe and prevConflict.actualRecipe == st.activeRecipe)
                recordOwnershipConflict(ownershipState, newConflicts, interferedItems,
                    stId, st.camp, recItem, "recipe_changed", isNewEpisode, now, cooldownSec, takeoverCooldown,
                    "expectedRecipe", rec.recipe, "actualRecipe", st.activeRecipe)
            elseif rec ~= nil and hasActiveRecipe and st.activeRecipe == rec.recipe
                and ((prev and prev.activeRecipe == rec.recipe and qCount > prevQCount)
                    or (type(rec.count) == "number" and qCount > rec.count)) then
                local prevConflict = ownershipState.conflicts[stId]
                local isNewEpisode = (prev ~= nil and prev.activeRecipe == rec.recipe and qCount > prevQCount)
                    or not (prevConflict and prevConflict.kind == "count_jumped" and prevConflict.item == recItem)
                recordOwnershipConflict(ownershipState, newConflicts, interferedItems,
                    stId, st.camp, recItem, "count_jumped", isNewEpisode, now, cooldownSec, takeoverCooldown,
                    "expectedCount", rec.count, "actualCount", st.queueCount)
            elseif rec == nil and not awaitingStations[stId] and hasActiveRecipe and not st.idle then
                if prev == nil or prev.idle == true or prev.activeRecipe ~= st.activeRecipe then
                    local conflict = { at = now, kind = "external_takeover", station = stId, camp = st.camp, actualRecipe = st.activeRecipe }
                    ownershipState.conflicts[stId] = conflict
                    newConflicts[#newConflicts + 1] = conflict
                end
                ownershipState.externalUntil[stId] = math.max(ownershipState.externalUntil[stId] or 0, now + takeoverCooldown)
            end

            ownershipState.prevStations[stId] = {
                idle = st.idle == true, activeRecipe = st.activeRecipe,
                queueCount = qCount, outputCount = type(st.outputCount) == "number" and st.outputCount or 0,
            }
        end
    end

    for stId in pairs(ownershipState.prevStations) do
        if not liveStations[stId] then ownershipState.prevStations[stId] = nil end
    end

    local externalOccupiedMap = {}
    for stId, untilAt in pairs(ownershipState.externalUntil) do
        local st = (type(snapshot.stationIds) == "table" and snapshot.stationIds[stId]) or liveStations[stId]
        local stillExternallyBusy = st ~= nil and not st.idle and trackedByStation[stId] == nil and not awaitingStations[stId]
        if stillExternallyBusy or now < untilAt then
            externalOccupiedMap[stId] = { untilAt = untilAt, conflict = ownershipState.conflicts[stId] }
        else
            ownershipState.externalUntil[stId] = nil
            ownershipState.conflicts[stId] = nil
        end
    end

    return externalOccupiedMap, newConflicts, interferedItems
end

return M
