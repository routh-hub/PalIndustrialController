local M = {}
local entryPattern = "^([PT])\t([%w_%-]+)\t(%x+)\t(%x+)\t(%d+)\t(%d+)\t([01])\t([%w_%-]+)\t(%d+)\t([%x,]*)"
local orderSeq = 0

-- A missing primary with a temporary or previous journal is ambiguous. Never
-- replay work from an older version of the file after an interrupted replacement.
local function exists(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

function M.replace(path, lines)
    local temp, backup = path .. ".tmp", path .. ".previous"
    local file, reason = io.open(temp, "wb")
    if not file then return nil, reason end
    local written, writeError = file:write(table.concat(lines, "\n"), #lines > 0 and "\n" or "")
    local closed, closeError = file:close()
    if not written or not closed then return nil, writeError or closeError end
    if os.rename(temp, path) then return true end
    -- Lua's Windows rename cannot replace an existing file.
    if not exists(path) then return nil, "无法写入 " .. path end
    os.remove(backup)
    local backedUp, backupError = os.rename(path, backup)
    if not backedUp then return nil, backupError end
    local moved, moveError = os.rename(temp, path)
    if not moved then os.rename(backup, path) end
    return moved, moveError
end

local function guid(value)
    return type(value) == "string" and #value == 32 and value:match("^%x+$") ~= nil
end

local function validToken(value)
    return type(value) == "string" and value ~= "" and value:match("^[%w_%-]+$") ~= nil
end

local function parseNonNegInt(raw)
    if type(raw) ~= "string" or not raw:match("^%d+$") then return nil end
    local n = tonumber(raw)
    if not n or math.type(n) ~= "integer" or n < 0 then return nil end
    return n
end

local function splitTabs(line)
    local cols = {}
    local pos = 1
    while true do
        local tab = line:find("\t", pos, true)
        if not tab then
            cols[#cols + 1] = line:sub(pos)
            break
        end
        cols[#cols + 1] = line:sub(pos, tab - 1)
        pos = tab + 1
    end
    return cols
end

local function validDemandId(token)
    return type(token) == "string" and token ~= "" and token ~= "-" and token:match("^[%w_%-%.:%*]+$") ~= nil
end

local function parseDemandIds(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    if raw == "-" then return {} end
    local list = {}
    local pos = 1
    local len = #raw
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
    if not used[baseId] then
        used[baseId] = true
        return baseId
    end
    local idx = 2
    while used[baseId .. "_" .. tostring(idx)] do
        idx = idx + 1
    end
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

function M.makeOrderId(kind, seqOrRand, now)
    local prefix = kind == "T" and "T" or "P"
    local ts = math.max(0, math.floor(tonumber(now) or 0))
    local seqStr
    if seqOrRand ~= nil then
        seqStr = tostring(seqOrRand):gsub("[^%w_%-]", "_")
    end
    if not seqStr or seqStr == "" then
        orderSeq = orderSeq + 1
        seqStr = tostring(orderSeq)
    end
    return prefix .. "_" .. tostring(ts) .. "_" .. seqStr
end

local function findLegacyRawKey(t, k)
    local bestRawKey, bestSortKey, bestRec
    if k == false then
        for rk, rec in pairs(t) do
            if type(rec) == "table" and rec.kind == "T" then
                local sortKey = type(rec.orderId) == "string" and rec.orderId or tostring(rk)
                if not bestSortKey or sortKey < bestSortKey then
                    bestRawKey, bestSortKey, bestRec = rk, sortKey, rec
                end
            end
        end
        return bestRawKey, bestRec
    end
    if type(k) == "string" then
        for rk, rec in pairs(t) do
            if type(rec) == "table" and rec.orderId == k then
                return rk, rec
            end
        end
        for rk, rec in pairs(t) do
            if type(rec) == "table" and rec.kind == "P" and rec.item == k then
                local sortKey = type(rec.orderId) == "string" and rec.orderId or tostring(rk)
                if not bestSortKey or sortKey < bestSortKey then
                    bestRawKey, bestSortKey, bestRec = rk, sortKey, rec
                end
            end
        end
        return bestRawKey, bestRec
    end
    return nil, nil
end

local recordsMt = {
    __index = function(t, k)
        local _, rec = findLegacyRawKey(t, k)
        return rec
    end,
    __newindex = function(t, k, v)
        if v == nil then
            local rk = findLegacyRawKey(t, k)
            if rk ~= nil then
                rawset(t, rk, nil)
            end
            return
        end
        if k == false and type(v) == "table" and v.kind == "T" then
            local rk = findLegacyRawKey(t, false)
            if rk ~= nil then
                rawset(t, rk, nil)
            end
        end
        rawset(t, k, v)
    end,
}

function M.wrapRecords(records)
    records = type(records) == "table" and records or {}
    if getmetatable(records) ~= recordsMt then
        setmetatable(records, recordsMt)
    end
    return records
end

function M.read(path)
    local file = io.open(path, "rb")
    if not file then
        if exists(path .. ".tmp") or exists(path .. ".previous") then return nil, "任务记录写入中断" end
        -- A missing file is normal on first launch. Writes still require the
        -- file to be created successfully before any native request is issued.
        return M.wrapRecords({})
    end
    local records = {}
    local header = file:read("*l")
    local isV1 = header == "PalIndustrialJournal\t1"
    local isV2 = header == "PalIndustrialJournal\t2"
    local isV3 = header == "PalIndustrialJournal\t3"
    local formatOk = isV1 or isV2 or isV3
    if isV1 or isV2 then
        local pattern = entryPattern .. (isV1 and "$" or "\t([01])$")
        local seenLegacy = {}
        local usedIds = {}
        for line in file:lines() do
            local kind, item, first, second, count, baseline, seen, recipe, since, storageKey, manual = line:match(pattern)
            local legacyKey = kind == "T" and false or item
            count, baseline, since = tonumber(count), tonumber(baseline), tonumber(since)
            if not kind or not guid(first) or not guid(second) or not count or count < 1
                or math.type(count) ~= "integer" or math.type(baseline) ~= "integer" or seenLegacy[legacyKey]
                or (recipe == "-") ~= (kind == "T") or math.type(since) ~= "integer" then
                formatOk = false
                break
            end
            seenLegacy[legacyKey] = true
            local orderId = allocateOrderId(usedIds, synthesizeLegacyOrderId(kind, item, first))
            records[orderId] = {
                orderId = orderId,
                kind = kind,
                item = item,
                first = first,
                second = second,
                count = count,
                delivered = 0,
                baseline = baseline,
                seen = seen == "1",
                recipe = kind == "P" and recipe or nil,
                missingSince = since > 0 and since or nil,
                storageKey = storageKey,
                manual = manual == "1",
                startedAt = 0,
                demandIds = {},
            }
        end
    elseif isV3 then
        local seenOrderIds = {}
        for line in file:lines() do
            local cols = splitTabs(line)
            if #cols ~= 15 then
                formatOk = false
                break
            end
            local orderId, kind, item, first, second = cols[1], cols[2], cols[3], cols[4], cols[5]
            local count = parseNonNegInt(cols[6])
            local delivered = parseNonNegInt(cols[7])
            local baseline = parseNonNegInt(cols[8])
            local seen = cols[9]
            local recipe = cols[10]
            local since = parseNonNegInt(cols[11])
            local storageKey = cols[12]
            local manual = cols[13]
            local startedAt = parseNonNegInt(cols[14])
            local demandIds = parseDemandIds(cols[15])
            if not validToken(orderId) or seenOrderIds[orderId]
                or (kind ~= "P" and kind ~= "T")
                or not validToken(item)
                or not guid(first) or not guid(second)
                or not count or count < 1
                or not delivered or delivered > count
                or not baseline
                or (seen ~= "0" and seen ~= "1")
                or not validToken(recipe) or (recipe == "-") ~= (kind == "T")
                or not since
                or not storageKey:match("^[%x,]*$")
                or (manual ~= "0" and manual ~= "1")
                or not startedAt
                or not demandIds then
                formatOk = false
                break
            end
            seenOrderIds[orderId] = true
            local storeKey = orderId
            if kind == "T" and orderId:sub(1, 8) == "legacyT_" and records[false] == nil then
                storeKey = false
            end
            records[storeKey] = {
                orderId = orderId,
                kind = kind,
                item = item,
                first = first,
                second = second,
                count = count,
                delivered = delivered,
                baseline = baseline,
                seen = seen == "1",
                recipe = kind == "P" and recipe or nil,
                missingSince = since > 0 and since or nil,
                storageKey = storageKey,
                manual = manual == "1",
                startedAt = startedAt,
                demandIds = demandIds,
            }
        end
    end
    file:close()
    if not formatOk then return nil, "账本文件损坏，请先人工核验" end
    return M.wrapRecords(records)
end

function M.write(path, records)
    local items = {}
    local seenRec = {}
    for key, record in pairs(records or {}) do
        if type(record) == "table" and not seenRec[record] then
            seenRec[record] = true
            items[#items + 1] = { key = key, record = record }
        end
    end
    table.sort(items, function(a, b)
        local ra, rb = a.record, b.record
        local oa = type(ra.orderId) == "string" and ra.orderId or ""
        local ob = type(rb.orderId) == "string" and rb.orderId or ""
        if oa ~= ob then return oa < ob end
        local ka, kb = tostring(ra.kind or ""), tostring(rb.kind or "")
        if ka ~= kb then return ka < kb end
        local ia, ib = tostring(ra.item or ""), tostring(rb.item or "")
        if ia ~= ib then return ia < ib end
        local fa, fb = tostring(ra.first or ""), tostring(rb.first or "")
        if fa ~= fb then return fa < fb end
        local sa, sb = tostring(ra.second or ""), tostring(rb.second or "")
        if sa ~= sb then return sa < sb end
        return tostring(a.key) < tostring(b.key)
    end)

    local usedIds = {}
    local rows = {}
    for _, entry in ipairs(items) do
        local record = entry.record
        if (record.kind ~= "P" and record.kind ~= "T")
            or not validToken(record.item)
            or (record.kind == "P" and (not validToken(record.recipe) or record.recipe == "-")) then
            return nil, "无法记录原版物品或配方 ID"
        end
        local count = tonumber(record.count)
        local baseline = tonumber(record.baseline)
        if not guid(record.first) or not guid(record.second)
            or not count or math.type(count) ~= "integer" or count < 1
            or not baseline or math.type(baseline) ~= "integer" or baseline < 0 then
            return nil, "账本记录字段无效"
        end
        local storageKey = record.storageKey or ""
        if type(storageKey) ~= "string" or not storageKey:match("^[%x,]*$") then
            return nil, "账本记录字段无效"
        end
        local baseId
        if validToken(record.orderId) then
            baseId = record.orderId
        elseif validToken(entry.key) then
            baseId = entry.key
        else
            baseId = synthesizeLegacyOrderId(record.kind, record.item, record.first)
        end
        local orderId = allocateOrderId(usedIds, baseId)
        local delivered = math.min(count, math.max(0, math.floor(tonumber(record.delivered) or 0)))
        local missingSince = math.max(0, math.floor(tonumber(record.missingSince) or 0))
        local startedAt = math.max(0, math.floor(tonumber(record.startedAt) or 0))
        local demandIdsStr = "-"
        if type(record.demandIds) == "table" and #record.demandIds > 0 then
            local cleanIds = {}
            for i = 1, #record.demandIds do
                local dId = record.demandIds[i]
                if not validDemandId(dId) then
                    return nil, "账本记录需求 ID 无效"
                end
                cleanIds[i] = dId
            end
            demandIdsStr = table.concat(cleanIds, ",")
        end
        rows[#rows + 1] = {
            orderId = orderId,
            line = table.concat({
                orderId,
                record.kind,
                record.item,
                record.first,
                record.second,
                count,
                delivered,
                baseline,
                record.seen and "1" or "0",
                record.kind == "P" and record.recipe or "-",
                missingSince,
                storageKey,
                record.manual and "1" or "0",
                startedAt,
                demandIdsStr,
            }, "\t"),
        }
    end
    table.sort(rows, function(a, b)
        return a.orderId < b.orderId
    end)
    local lines = { "PalIndustrialJournal\t3" }
    for i = 1, #rows do
        lines[#lines + 1] = rows[i].line
    end
    return M.replace(path, lines)
end

local function recordHasDemandId(rec, demandId)
    if type(rec.demandIds) ~= "table" then return false end
    for i = 1, #rec.demandIds do
        if rec.demandIds[i] == demandId then return true end
    end
    return false
end

local function recordMatchesCamp(rec, campId)
    if rec.kind == "T" then
        return rec.first == campId or rec.second == campId or rec.fromCamp == campId or rec.toCamp == campId
    end
    return rec.second == campId
end

function M.listOrders(records, filter)
    if type(records) ~= "table" then return {} end
    filter = type(filter) == "table" and filter or nil
    local entries = {}
    local seenRec = {}
    for key, rec in pairs(records) do
        if type(rec) == "table" and not seenRec[rec] then
            seenRec[rec] = true
            local match = true
            if filter then
                if filter.kind ~= nil and rec.kind ~= filter.kind then match = false end
                if match and filter.item ~= nil and rec.item ~= filter.item then match = false end
                if match and filter.camp ~= nil and not recordMatchesCamp(rec, filter.camp) then match = false end
                if match and filter.station ~= nil then
                    if rec.kind == "T" or (rec.station or rec.first) ~= filter.station then match = false end
                end
                if match and filter.demandId ~= nil and not recordHasDemandId(rec, filter.demandId) then match = false end
                if match and filter.manual ~= nil and (rec.manual == true) ~= (filter.manual == true) then match = false end
            end
            if match then
                local sortId = type(rec.orderId) == "string" and rec.orderId or tostring(key)
                entries[#entries + 1] = { sortId = sortId, rec = rec }
            end
        end
    end
    table.sort(entries, function(a, b)
        if a.sortId ~= b.sortId then return a.sortId < b.sortId end
        local ra, rb = a.rec, b.rec
        local ia, ib = tostring(ra.item or ""), tostring(rb.item or "")
        if ia ~= ib then return ia < ib end
        return tostring(ra.first or "") < tostring(rb.first or "")
    end)
    local result = {}
    for i = 1, #entries do
        result[i] = entries[i].rec
    end
    return result
end

function M.findByStation(records, stationId)
    if type(records) ~= "table" or type(stationId) ~= "string" or stationId == "" then return nil end
    local found = M.listOrders(records, { kind = "P", station = stationId })
    return found[1]
end

function M.findByCampAndItem(records, campId, itemId)
    if type(records) ~= "table" or type(campId) ~= "string" or campId == ""
        or type(itemId) ~= "string" or itemId == "" then
        return nil
    end
    local found = M.listOrders(records, { kind = "P", camp = campId, item = itemId })
    return found[1]
end

function M.hasTransferForCampItem(records, campId, itemId)
    if type(records) ~= "table" or type(campId) ~= "string" or campId == ""
        or type(itemId) ~= "string" or itemId == "" then
        return false
    end
    local found = M.listOrders(records, { kind = "T", camp = campId, item = itemId })
    return #found > 0
end

local function extractAwaitingStationId(val)
    if type(val) == "string" and val ~= "" then return val end
    if type(val) == "table" then
        local stId = val.station or val.first
        if type(stId) == "string" and stId ~= "" then return stId end
    end
    return nil
end

function M.canStartOrder(records, snapshot, campId, itemId, stationId)
    if type(stationId) == "string" and stationId ~= "" then
        if M.findByStation(records, stationId) ~= nil then
            return false, "station_busy"
        end
    end
    if type(campId) == "string" and campId ~= "" and type(itemId) == "string" and itemId ~= "" then
        if M.findByCampAndItem(records, campId, itemId) ~= nil then
            return false, "camp_item_serialized"
        end
        if M.hasTransferForCampItem(records, campId, itemId) then
            return false, "transfer_in_flight"
        end
    end
    if type(snapshot) == "table" then
        local byCamp = snapshot.awaitingByCamp
        if type(byCamp) == "table" then
            if type(stationId) == "string" and stationId ~= "" then
                for _, campMap in pairs(byCamp) do
                    if type(campMap) == "table" then
                        for _, val in pairs(campMap) do
                            if extractAwaitingStationId(val) == stationId then
                                return false, "station_busy"
                            end
                        end
                    end
                end
            end
            if type(campId) == "string" and campId ~= "" and type(itemId) == "string" and itemId ~= "" then
                local campMap = byCamp[campId]
                if type(campMap) == "table" and campMap[itemId] ~= nil then
                    return false, "camp_item_serialized"
                end
            end
        end
        if type(snapshot.awaiting) == "table" then
            if type(stationId) == "string" and stationId ~= "" then
                for _, stId in pairs(snapshot.awaiting) do
                    if stId == stationId then
                        return false, "station_busy"
                    end
                end
            end
            if type(campId) == "string" and campId ~= "" and type(itemId) == "string" and itemId ~= "" then
                local awaitingSt = snapshot.awaiting[itemId]
                if awaitingSt ~= nil then
                    local awaitingCamp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[itemId]
                    if not awaitingCamp and type(awaitingSt) == "string" and snapshot.stationIds then
                        local st = snapshot.stationIds[awaitingSt]
                        awaitingCamp = st and st.camp
                    end
                    if awaitingCamp == campId then
                        return false, "camp_item_serialized"
                    end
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
    if type(snapshot) ~= "table" then return false end
    local byCamp = snapshot.awaitingByCamp
    if type(byCamp) == "table" then
        if campId ~= nil then
            local campMap = byCamp[campId]
            if type(campMap) == "table" and campMap[item] ~= nil then
                return true
            end
        else
            for _, campMap in pairs(byCamp) do
                if type(campMap) == "table" and campMap[item] ~= nil then
                    return true
                end
            end
        end
    end
    local stationId = snapshot.awaiting and snapshot.awaiting[item]
    local camp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[item]
    if not camp and stationId and snapshot.stationIds then
        local station = snapshot.stationIds[stationId]
        camp = station and station.camp
    end
    -- Moving stock across the recorded baseline can hide delivery or look like a receipt.
    if camp then return camp == campId end
    return stationId ~= nil
end

function M.observe(record, snapshot, now)
    if record.manual then return "manual", nil, 0 end
    local camp = snapshot.campById[record.second]
    if not camp or camp.storageKey ~= record.storageKey then
        record.manual = true
        return "topology", nil, 0
    end
    local station = snapshot.stationIds and snapshot.stationIds[record.first]
    local outstanding = 0
    local progressed = false
    if station and station.camp == record.second then
        local queued = station.activeRecipe == record.recipe and station.queueItem == record.item
            and station.queueCount or 0
        local buffered = station.outputItem == record.item and station.outputCount or 0
        outstanding = queued + buffered
        progressed = (queued > 0 or buffered > 0) and not record.seen
    end
    local campDelta = math.max(0, (camp.stock[record.item] or 0) - record.baseline)
    local prevDelivered = math.max(0, tonumber(record.delivered) or 0)
    local stationSwitchedRecipe = station ~= nil
        and type(station.activeRecipe) == "string"
        and station.activeRecipe ~= ""
        and station.activeRecipe ~= record.recipe
        and outstanding == 0
    if station and station.camp == record.second and (station.idle or stationSwitchedRecipe) and record.seen and campDelta >= record.count then
        local finalDelta = math.max(0, record.count - prevDelivered)
        record.delivered = record.count
        return "received", 0, finalDelta
    end
    if station == nil and record.seen == true and camp ~= nil and camp.storageKey == record.storageKey and campDelta >= record.count then
        local finalDelta = math.max(0, record.count - prevDelivered)
        record.delivered = record.count
        return "received", 0, finalDelta
    end
    if outstanding == 0 then
        if not record.missingSince or record.missingSince > now then record.missingSince = now end
    else
        record.missingSince = nil
    end
    if record.missingSince and now - record.missingSince >= 90 then
        record.manual = true
        return "uncertain", nil, 0
    end
    local producedBound = record.seen and math.max(0, record.count - outstanding) or 0
    local observedDelivered = math.min(producedBound, campDelta)
    local deltaDelivered = math.max(0, observedDelivered - prevDelivered)
    if deltaDelivered > 0 then
        record.delivered = prevDelivered + deltaDelivered
    end
    local effectiveReceived = math.max(campDelta, tonumber(record.delivered) or 0)
    local missing = math.max(0, record.count - effectiveReceived - outstanding)
    return progressed and "seen" or "waiting", missing, deltaDelivered
end

-- Runtime-only shared station & order ownership conflict detection.
-- Never mutates snapshot or deliveries and never cancels any order.
function M.newOwnershipState()
    return {
        prevStations = {},
        externalUntil = {},
        conflicts = {},
    }
end

function M.observeStationOwnership(ownershipState, snapshot, deliveries, now, cooldownSec)
    if type(ownershipState) ~= "table" then
        ownershipState = M.newOwnershipState()
    end
    ownershipState.prevStations = type(ownershipState.prevStations) == "table" and ownershipState.prevStations or {}
    ownershipState.externalUntil = type(ownershipState.externalUntil) == "table" and ownershipState.externalUntil or {}
    ownershipState.conflicts = type(ownershipState.conflicts) == "table" and ownershipState.conflicts or {}

    now = tonumber(now) or 0
    cooldownSec = tonumber(cooldownSec) or 180
    local takeoverCooldown = math.min(60, cooldownSec)

    snapshot = type(snapshot) == "table" and snapshot or {}
    deliveries = type(deliveries) == "table" and deliveries or {}

    local trackedByStation = {}
    local trackedItemByStation = {}
    for itemKey, rec in pairs(deliveries) do
        if type(rec) == "table" and rec.kind ~= "T" then
            local stId = rec.station or rec.first
            if type(stId) == "string" and stId ~= "" and not trackedByStation[stId] then
                trackedByStation[stId] = rec
                trackedItemByStation[stId] = rec.item or (type(itemKey) == "string" and itemKey or nil)
            end
        end
    end

    local awaitingStations = {}
    if type(snapshot.awaiting) == "table" then
        for _, stId in pairs(snapshot.awaiting) do
            if type(stId) == "string" and stId ~= "" then
                awaitingStations[stId] = true
            end
        end
    end
    if type(snapshot.awaitingByCamp) == "table" then
        for _, campMap in pairs(snapshot.awaitingByCamp) do
            if type(campMap) == "table" then
                for _, val in pairs(campMap) do
                    local stId = extractAwaitingStationId(val)
                    if stId then
                        awaitingStations[stId] = true
                    end
                end
            end
        end
    end

    local newConflicts = {}
    local interferedItems = {}
    local liveStations = {}

    for _, st in ipairs(snapshot.stations or {}) do
        if type(st) == "table" and type(st.id) == "string" and st.id ~= "" then
            local stId = st.id
            liveStations[stId] = st
            local prev = ownershipState.prevStations[stId]
            local rec = trackedByStation[stId]
            local recItem = trackedItemByStation[stId]
            local hasActiveRecipe = type(st.activeRecipe) == "string" and st.activeRecipe ~= ""
            local qCount = (type(st.queueCount) == "number") and st.queueCount or 0
            local prevQCount = (prev and type(prev.queueCount) == "number") and prev.queueCount or 0

            if rec ~= nil and rec.seen == true and hasActiveRecipe and st.activeRecipe ~= rec.recipe then
                local prevConflict = ownershipState.conflicts[stId]
                local isNewEpisode = not (prevConflict and prevConflict.kind == "recipe_changed"
                    and prevConflict.expectedRecipe == rec.recipe
                    and prevConflict.actualRecipe == st.activeRecipe)
                if isNewEpisode then
                    ownershipState.externalUntil[stId] = math.max(ownershipState.externalUntil[stId] or 0, now + cooldownSec)
                    local conflict = {
                        at = now,
                        kind = "recipe_changed",
                        station = stId,
                        camp = st.camp,
                        item = recItem,
                        expectedRecipe = rec.recipe,
                        actualRecipe = st.activeRecipe,
                    }
                    ownershipState.conflicts[stId] = conflict
                    newConflicts[#newConflicts + 1] = conflict
                else
                    ownershipState.externalUntil[stId] = math.max(ownershipState.externalUntil[stId] or 0, now + takeoverCooldown)
                end
                if recItem then
                    interferedItems[recItem] = {
                        kind = "recipe_changed",
                        station = stId,
                        camp = st.camp,
                        expectedRecipe = rec.recipe,
                        actualRecipe = st.activeRecipe,
                    }
                end
            elseif rec ~= nil and hasActiveRecipe and st.activeRecipe == rec.recipe
                and ((prev and prev.activeRecipe == rec.recipe and qCount > prevQCount)
                    or (type(rec.count) == "number" and qCount > rec.count)) then
                local prevConflict = ownershipState.conflicts[stId]
                local isNewIncrease = prev ~= nil and prev.activeRecipe == rec.recipe and qCount > prevQCount
                local isNewEpisode = isNewIncrease
                    or not (prevConflict and prevConflict.kind == "count_jumped" and prevConflict.item == recItem)
                if isNewEpisode then
                    ownershipState.externalUntil[stId] = math.max(ownershipState.externalUntil[stId] or 0, now + cooldownSec)
                    local conflict = {
                        at = now,
                        kind = "count_jumped",
                        station = stId,
                        camp = st.camp,
                        item = recItem,
                        expectedCount = rec.count,
                        actualCount = st.queueCount,
                    }
                    ownershipState.conflicts[stId] = conflict
                    newConflicts[#newConflicts + 1] = conflict
                else
                    ownershipState.externalUntil[stId] = math.max(ownershipState.externalUntil[stId] or 0, now + takeoverCooldown)
                end
                if recItem then
                    interferedItems[recItem] = {
                        kind = "count_jumped",
                        station = stId,
                        camp = st.camp,
                        expectedCount = rec.count,
                        actualCount = st.queueCount,
                    }
                end
            elseif rec == nil and not awaitingStations[stId] and hasActiveRecipe and not st.idle then
                if prev == nil or prev.idle == true or prev.activeRecipe ~= st.activeRecipe then
                    local conflict = {
                        at = now,
                        kind = "external_takeover",
                        station = stId,
                        camp = st.camp,
                        actualRecipe = st.activeRecipe,
                    }
                    ownershipState.conflicts[stId] = conflict
                    newConflicts[#newConflicts + 1] = conflict
                end
                ownershipState.externalUntil[stId] = math.max(ownershipState.externalUntil[stId] or 0, now + takeoverCooldown)
            end

            ownershipState.prevStations[stId] = {
                idle = st.idle == true,
                activeRecipe = st.activeRecipe,
                queueCount = qCount,
                outputCount = (type(st.outputCount) == "number") and st.outputCount or 0,
            }
        end
    end

    for stId in pairs(ownershipState.prevStations) do
        if not liveStations[stId] then
            ownershipState.prevStations[stId] = nil
        end
    end

    local externalOccupiedMap = {}
    for stId, untilAt in pairs(ownershipState.externalUntil) do
        local st = (type(snapshot.stationIds) == "table" and snapshot.stationIds[stId]) or liveStations[stId]
        local stillExternallyBusy = st ~= nil and not st.idle and trackedByStation[stId] == nil and not awaitingStations[stId]
        if stillExternallyBusy or now < untilAt then
            externalOccupiedMap[stId] = {
                untilAt = untilAt,
                conflict = ownershipState.conflicts[stId],
            }
        else
            ownershipState.externalUntil[stId] = nil
            ownershipState.conflicts[stId] = nil
        end
    end

    return externalOccupiedMap, newConflicts, interferedItems
end

return M
