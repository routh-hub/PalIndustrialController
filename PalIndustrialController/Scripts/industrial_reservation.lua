local M = {}

local okJournal, journal = pcall(require, "industrial_journal")
if not okJournal or type(journal) ~= "table" then
    journal = nil
end

local okGoal, goalMod = pcall(require, "industrial_goal")
if not okGoal or type(goalMod) ~= "table" then
    goalMod = nil
end

local HEADER = "PalIndustrialReservations\t1"
local CORRUPT_MSG = "预留配置文件损坏"
local MAX_QUANTITY = 1000000
local MIN_TTL_SEC = 30
local MAX_TTL_SEC = 3600
local DEFAULT_TTL_SEC = 300

local VALID_STATUS = {
    active = true,
    partial = true,
    committed = true,
    released = true,
    expired = true,
    preempted = true,
    conflict = true,
}

local LIVE_STATUS = {
    active = true,
    partial = true,
}

local function exists(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

local function fallbackReplace(path, lines)
    local temp, backup = path .. ".tmp", path .. ".previous"
    local file, reason = io.open(temp, "wb")
    if not file then return nil, reason end
    local written, writeError = file:write(table.concat(lines, "\n"), #lines > 0 and "\n" or "")
    local closed, closeError = file:close()
    if not written or not closed then return nil, writeError or closeError end
    if os.rename(temp, path) then return true end
    if not exists(path) then return nil, "无法写入 " .. path end
    os.remove(backup)
    local backedUp, backupError = os.rename(path, backup)
    if not backedUp then return nil, backupError end
    local moved, moveError = os.rename(temp, path)
    if not moved then os.rename(backup, path) end
    return moved, moveError
end

local function replaceFile(path, lines, replaceFn)
    if type(replaceFn) == "function" then
        return replaceFn(path, lines)
    end
    if journal and type(journal.replace) == "function" then
        return journal.replace(path, lines)
    end
    return fallbackReplace(path, lines)
end

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function parseStrictInt(value, minVal, maxVal)
    local n = tonumber(value)
    if not isFiniteNumber(n) or n ~= math.floor(n) then return nil end
    n = math.floor(n)
    if minVal ~= nil and n < minVal then return nil end
    if maxVal ~= nil and n > maxVal then return nil end
    return n
end

local function clampInt(value, minVal, maxVal, fallback)
    local n = tonumber(value)
    if not isFiniteNumber(n) then return fallback end
    n = math.floor(n)
    if n < minVal then return minVal end
    if n > maxVal then return maxVal end
    return n
end

local function parseTimestamp(now)
    local n = tonumber(now)
    if isFiniteNumber(n) and n >= 0 then
        return math.floor(n)
    end
    return os.time()
end

local function normalizeCampId(campId)
    if goalMod and type(goalMod.normalizeCampId) == "function" then
        return goalMod.normalizeCampId(campId)
    end
    if campId == nil or campId == "" or campId == "*" then
        return "*"
    end
    return tostring(campId)
end

local function campStock(snapshot, campId, itemId)
    if not snapshot or not itemId then return 0 end
    local normCamp = normalizeCampId(campId)
    if goalMod and type(goalMod.campStock) == "function" then
        if normCamp ~= "*" or snapshot.stock ~= nil then
            return goalMod.campStock(snapshot, normCamp, itemId)
        end
    end
    if normCamp == "*" then
        if snapshot.stock and snapshot.stock[itemId] ~= nil then
            return snapshot.stock[itemId] or 0
        end
        local total = 0
        if type(snapshot.campById) == "table" then
            for _, camp in pairs(snapshot.campById) do
                if type(camp) == "table" and type(camp.stock) == "table" then
                    total = total + (camp.stock[itemId] or 0)
                end
            end
        elseif type(snapshot.camps) == "table" then
            for _, camp in ipairs(snapshot.camps) do
                if type(camp) == "table" and type(camp.stock) == "table" then
                    total = total + (camp.stock[itemId] or 0)
                end
            end
        end
        return total
    end
    if snapshot.campById and snapshot.campById[normCamp] then
        local camp = snapshot.campById[normCamp]
        return (camp and camp.stock and camp.stock[itemId]) or 0
    end
    if type(snapshot.camps) == "table" then
        for _, camp in ipairs(snapshot.camps) do
            if type(camp) == "table" and camp.id == normCamp then
                return (camp.stock and camp.stock[itemId]) or 0
            end
        end
    end
    return 0
end

local function hasControlOrTab(s)
    return s:find("[\t\r\n%z]") ~= nil
end

local function splitTabs(line)
    local cols = {}
    local start = 1
    while true do
        local pos = line:find("\t", start, true)
        if not pos then
            cols[#cols + 1] = line:sub(start)
            break
        end
        cols[#cols + 1] = line:sub(start, pos - 1)
        start = pos + 1
    end
    return cols
end

local function isLiveReservation(r)
    return type(r) == "table" and LIVE_STATUS[r.status] == true and (r.reservedQty or 0) > 0
end

local function copyReservation(r)
    if type(r) ~= "table" then return nil end
    local copy = {
        reservationId = r.reservationId,
        demandId = r.demandId,
        sourceMod = r.sourceMod,
        owner = r.owner,
        itemId = r.itemId,
        campId = r.campId,
        requestedQty = r.requestedQty,
        reservedQty = r.reservedQty,
        committedQty = r.committedQty,
        priority = r.priority,
        status = r.status,
        createdAt = r.createdAt,
        expiresAt = r.expiresAt,
        updatedAt = r.updatedAt,
        idempotencyKey = r.idempotencyKey,
        conflictQty = r.conflictQty or 0,
    }
    if r.status == "partial" then
        copy.shortfall = math.max(0, (r.requestedQty or 0) - (r.reservedQty or 0) - (r.committedQty or 0))
    end
    return copy
end

local function ensureStore(store)
    if type(store) ~= "table" then return nil end
    store.byId = type(store.byId) == "table" and store.byId or {}
    store.idempotency = type(store.idempotency) == "table" and store.idempotency or {}
    if type(store.nextSeq) ~= "number" or store.nextSeq < 1 then
        store.nextSeq = 1
    end
    if type(store.maxReservations) ~= "number" or store.maxReservations < 1 then
        store.maxReservations = 500
    end
    if type(store.defaultTtlSec) ~= "number" or store.defaultTtlSec < MIN_TTL_SEC then
        store.defaultTtlSec = DEFAULT_TTL_SEC
    end
    return store
end

local function countLiveReservations(store)
    local count = 0
    for _, r in pairs(store.byId) do
        if isLiveReservation(r) then
            count = count + 1
        end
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

local function resolveSafetyFloor(safetyFloors, campId, itemId)
    if type(safetyFloors) ~= "table" or not itemId then return 0 end
    local floor = 0
    if isFiniteNumber(safetyFloors[itemId]) then
        floor = math.max(floor, math.max(0, math.floor(safetyFloors[itemId])))
    end
    if campId == "*" then
        if type(safetyFloors.global) == "table" and isFiniteNumber(safetyFloors.global[itemId]) then
            floor = math.max(floor, math.max(0, math.floor(safetyFloors.global[itemId])))
        end
        if type(safetyFloors.byCamp) == "table" then
            local campSum = 0
            for _, items in pairs(safetyFloors.byCamp) do
                if type(items) == "table" and isFiniteNumber(items[itemId]) then
                    campSum = campSum + math.max(0, math.floor(items[itemId]))
                end
            end
            floor = math.max(floor, campSum)
        end
    else
        if type(safetyFloors.byCamp) == "table"
            and type(safetyFloors.byCamp[campId]) == "table"
            and isFiniteNumber(safetyFloors.byCamp[campId][itemId]) then
            floor = math.max(floor, math.max(0, math.floor(safetyFloors.byCamp[campId][itemId])))
        end
        if type(safetyFloors.global) == "table" and isFiniteNumber(safetyFloors.global[itemId]) then
            floor = math.max(floor, math.max(0, math.floor(safetyFloors.global[itemId])))
        end
    end
    return floor
end

local function resolveUnconfirmedDelivery(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    if campId == "*" then
        if type(snapshot.unconfirmedDelivery) == "table" and isFiniteNumber(snapshot.unconfirmedDelivery[itemId]) then
            return math.max(0, math.floor(snapshot.unconfirmedDelivery[itemId]))
        end
        if type(snapshot.unconfirmedDeliveryByCamp) == "table" then
            local sum = 0
            for _, items in pairs(snapshot.unconfirmedDeliveryByCamp) do
                if type(items) == "table" and isFiniteNumber(items[itemId]) then
                    sum = sum + math.max(0, math.floor(items[itemId]))
                end
            end
            return sum
        end
        return 0
    end
    if type(snapshot.unconfirmedDeliveryByCamp) == "table"
        and type(snapshot.unconfirmedDeliveryByCamp[campId]) == "table"
        and isFiniteNumber(snapshot.unconfirmedDeliveryByCamp[campId][itemId]) then
        return math.max(0, math.floor(snapshot.unconfirmedDeliveryByCamp[campId][itemId]))
    end
    if type(snapshot.unconfirmedDelivery) == "table" then
        if type(snapshot.unconfirmedDelivery[campId]) == "table"
            and isFiniteNumber(snapshot.unconfirmedDelivery[campId][itemId]) then
            return math.max(0, math.floor(snapshot.unconfirmedDelivery[campId][itemId]))
        end
        if isFiniteNumber(snapshot.unconfirmedDelivery[itemId]) then
            local awaitingCamp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[itemId]
            if awaitingCamp == nil or awaitingCamp == campId then
                return math.max(0, math.floor(snapshot.unconfirmedDelivery[itemId]))
            end
        end
    end
    return 0
end

local function resolveInTransit(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    if campId == "*" then
        if type(snapshot.inTransit) == "table" and isFiniteNumber(snapshot.inTransit[itemId]) then
            return math.max(0, math.floor(snapshot.inTransit[itemId]))
        end
        if type(snapshot.inTransitByCamp) == "table" then
            local sum = 0
            for _, items in pairs(snapshot.inTransitByCamp) do
                if type(items) == "table" and isFiniteNumber(items[itemId]) then
                    sum = sum + math.max(0, math.floor(items[itemId]))
                end
            end
            return sum
        end
        return 0
    end
    if type(snapshot.inTransitByCamp) == "table"
        and type(snapshot.inTransitByCamp[campId]) == "table"
        and isFiniteNumber(snapshot.inTransitByCamp[campId][itemId]) then
        return math.max(0, math.floor(snapshot.inTransitByCamp[campId][itemId]))
    end
    if type(snapshot.inTransit) == "table" and isFiniteNumber(snapshot.inTransit[itemId])
        and snapshot.inTransit[itemId] > 0 then
        local awaitingCamp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[itemId]
        if not awaitingCamp and snapshot.awaiting and snapshot.stationIds then
            local stId = snapshot.awaiting[itemId]
            local st = stId and snapshot.stationIds[stId]
            awaitingCamp = st and st.camp
        end
        if awaitingCamp == campId then
            return math.max(0, math.floor(snapshot.inTransit[itemId]))
        end
    end
    return 0
end

local function resolveStationBuffered(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    local total = 0
    for _, st in ipairs(snapshot.stations or {}) do
        if type(st) == "table" and (campId == "*" or st.camp == campId) then
            if st.queueItem == itemId and isFiniteNumber(st.queueCount) and st.queueCount > 0 then
                total = total + math.floor(st.queueCount)
            end
            if st.outputItem == itemId and isFiniteNumber(st.outputCount) and st.outputCount > 0 then
                total = total + math.floor(st.outputCount)
            end
        end
    end
    return total
end

function M.newStore(opts)
    opts = type(opts) == "table" and opts or {}
    return {
        byId = {},
        idempotency = {},
        nextSeq = 1,
        maxReservations = parseStrictInt(opts.maxReservations, 1, 100000) or 500,
        defaultTtlSec = parseStrictInt(opts.defaultTtlSec, MIN_TTL_SEC, MAX_TTL_SEC) or DEFAULT_TTL_SEC,
        dirty = false,
    }
end

function M.read(path)
    local store = M.newStore()
    if type(path) ~= "string" or path == "" then
        return store, nil
    end
    local file, _, openCode = io.open(path, "rb")
    if not file and openCode == 2 then
        file, _, openCode = io.open(path .. ".previous", "rb")
    end
    if not file then
        if openCode == 2 then
            return store, nil
        end
        return M.newStore(), CORRUPT_MSG
    end

    local header = file:read("*l")
    if header then header = header:gsub("\r$", "") end
    if header ~= HEADER then
        file:close()
        return M.newStore(), CORRUPT_MSG
    end

    for rawLine in file:lines() do
        local line = rawLine:gsub("\r$", "")
        if line ~= "" then
            local cols = splitTabs(line)
            if #cols ~= 14 then
                file:close()
                return M.newStore(), CORRUPT_MSG
            end
            local reservationId = cols[1]
            local demandRaw = cols[2]
            local sourceMod = cols[3]
            local owner = cols[4]
            local itemId = cols[5]
            local campId = cols[6]
            local requestedQty = parseStrictInt(cols[7], 1, MAX_QUANTITY)
            local reservedQty = parseStrictInt(cols[8], 0, MAX_QUANTITY)
            local committedQty = parseStrictInt(cols[9], 0, MAX_QUANTITY)
            local priority = parseStrictInt(cols[10], -1, 2)
            local status = cols[11]
            local createdAt = parseStrictInt(cols[12], 0, 999999999999)
            local expiresRaw = parseStrictInt(cols[13], 0, 999999999999)
            local idemRaw = cols[14]

            local valid = reservationId ~= "" and reservationId:match("^[%w_%-%.:]+$") ~= nil
                and store.byId[reservationId] == nil
                and demandRaw ~= "" and #demandRaw <= 96 and not hasControlOrTab(demandRaw)
                and sourceMod ~= "" and #sourceMod <= 48 and sourceMod:match("^[%w_%-]+$") ~= nil
                and owner ~= "" and #owner <= 64 and not hasControlOrTab(owner)
                and itemId ~= "" and #itemId <= 96 and itemId:match("^[%w_%-]+$") ~= nil
                and campId ~= "" and #campId <= 64 and campId:match("^[%w_%-%*]+$") ~= nil
                and requestedQty ~= nil
                and reservedQty ~= nil
                and committedQty ~= nil
                and priority ~= nil
                and VALID_STATUS[status] == true
                and createdAt ~= nil
                and expiresRaw ~= nil
                and idemRaw ~= "" and #idemRaw <= 128 and not hasControlOrTab(idemRaw)

            if not valid then
                file:close()
                return M.newStore(), CORRUPT_MSG
            end

            local demandId = demandRaw ~= "-" and demandRaw or nil
            local expiresAt = expiresRaw > 0 and expiresRaw or nil
            local idempotencyKey = idemRaw ~= "-" and idemRaw or nil
            local normCamp = normalizeCampId(campId)

            local rec = {
                reservationId = reservationId,
                demandId = demandId,
                sourceMod = sourceMod,
                owner = owner,
                itemId = itemId,
                campId = normCamp,
                requestedQty = requestedQty,
                reservedQty = reservedQty,
                committedQty = committedQty,
                priority = priority,
                status = status,
                createdAt = createdAt,
                expiresAt = expiresAt,
                updatedAt = createdAt,
                idempotencyKey = idempotencyKey,
                conflictQty = 0,
            }

            store.byId[reservationId] = rec

            local seqStr = reservationId:match("^res_(%d+)_")
            if seqStr then
                local seqNum = tonumber(seqStr)
                if seqNum and seqNum >= store.nextSeq then
                    store.nextSeq = seqNum + 1
                end
            end

            if idempotencyKey then
                store.idempotency[sourceMod .. "|" .. idempotencyKey] = reservationId
            end
        end
    end

    file:close()
    store.dirty = false
    return store, nil
end

function M.write(path, store, replaceFn)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    if type(path) ~= "string" or path == "" then
        return nil, "invalid_path"
    end

    local rows = {}
    for _, r in pairs(store.byId) do
        if type(r) == "table" then
            rows[#rows + 1] = r
        end
    end
    table.sort(rows, function(a, b)
        return tostring(a.reservationId or "") < tostring(b.reservationId or "")
    end)

    local lines = { HEADER }
    for i = 1, #rows do
        local r = rows[i]
        local owner = (type(r.owner) == "string" and r.owner ~= "") and r.owner or r.sourceMod
        local camp = normalizeCampId(r.campId)
        local dem = (type(r.demandId) == "string" and r.demandId ~= "") and r.demandId or "-"
        local idem = (type(r.idempotencyKey) == "string" and r.idempotencyKey ~= "") and r.idempotencyKey or "-"
        if type(r.reservationId) ~= "string" or hasControlOrTab(r.reservationId)
            or hasControlOrTab(dem)
            or type(r.sourceMod) ~= "string" or not r.sourceMod:match("^[%w_%-]+$")
            or hasControlOrTab(owner)
            or type(r.itemId) ~= "string" or not r.itemId:match("^[%w_%-]+$")
            or not camp:match("^[%w_%-%*]+$")
            or hasControlOrTab(idem) then
            return nil, "invalid_reservation_record"
        end
        lines[#lines + 1] = table.concat({
            r.reservationId,
            dem,
            r.sourceMod,
            owner,
            r.itemId,
            camp,
            tostring(clampInt(r.requestedQty, 1, MAX_QUANTITY, 1)),
            tostring(clampInt(r.reservedQty, 0, MAX_QUANTITY, 0)),
            tostring(clampInt(r.committedQty, 0, MAX_QUANTITY, 0)),
            tostring(clampInt(r.priority, -1, 2, 0)),
            VALID_STATUS[r.status] and r.status or "released",
            tostring(clampInt(r.createdAt, 0, 999999999999, 0)),
            tostring(r.expiresAt and clampInt(r.expiresAt, 1, 999999999999, 0) or 0),
            idem,
        }, "\t")
    end

    local ok, err = replaceFile(path, lines, replaceFn)
    if ok then
        store.dirty = false
    end
    return ok, err
end

local function campSpecificSafetyFloor(safetyFloors, campId, itemId)
    if type(safetyFloors) ~= "table" or not itemId or not campId then return 0 end
    if type(safetyFloors.byCamp) == "table"
        and type(safetyFloors.byCamp[campId]) == "table"
        and isFiniteNumber(safetyFloors.byCamp[campId][itemId]) then
        return math.max(0, math.floor(safetyFloors.byCamp[campId][itemId]))
    end
    return 0
end

function M.getStockBreakdown(store, snapshot, itemId, campId, safetyFloors)
    store = ensureStore(store)
    local normCamp = normalizeCampId(campId)
    local actual = campStock(snapshot, normCamp, itemId)
    local safetyReserve = resolveSafetyFloor(safetyFloors, normCamp, itemId)
    local unconfirmedDelivery = resolveUnconfirmedDelivery(snapshot, normCamp, itemId)
    local inTransit = resolveInTransit(snapshot, normCamp, itemId)
    local stationBuffered = resolveStationBuffered(snapshot, normCamp, itemId)

    local campRes = {}
    local globalRes = 0
    local totalAllRes = 0

    if store and itemId then
        for _, r in pairs(store.byId) do
            if isLiveReservation(r) and r.itemId == itemId then
                local qty = r.reservedQty or 0
                totalAllRes = totalAllRes + qty
                if r.campId == "*" then
                    globalRes = globalRes + qty
                else
                    campRes[r.campId] = (campRes[r.campId] or 0) + qty
                end
            end
        end
    end

    local reserved
    local available
    if normCamp == "*" then
        reserved = totalAllRes
        available = math.max(0, actual - safetyReserve - reserved - unconfirmedDelivery)
    else
        local localRes = campRes[normCamp] or 0
        local otherFree = 0
        local campStockSum = actual
        if type(snapshot) == "table" then
            if type(snapshot.campById) == "table" and next(snapshot.campById) ~= nil then
                for cid, camp in pairs(snapshot.campById) do
                    if cid ~= normCamp and type(camp) == "table" then
                        local st = (camp.stock and camp.stock[itemId]) or 0
                        campStockSum = campStockSum + st
                        local otherSafety = campSpecificSafetyFloor(safetyFloors, cid, itemId)
                        local otherUnconf = resolveUnconfirmedDelivery(snapshot, cid, itemId)
                        otherFree = otherFree + math.max(0, st - otherSafety - (campRes[cid] or 0) - otherUnconf)
                    end
                end
            elseif type(snapshot.camps) == "table" and #snapshot.camps > 0 then
                for _, camp in ipairs(snapshot.camps) do
                    if type(camp) == "table" and camp.id and camp.id ~= normCamp then
                        local st = (camp.stock and camp.stock[itemId]) or 0
                        campStockSum = campStockSum + st
                        local otherSafety = campSpecificSafetyFloor(safetyFloors, camp.id, itemId)
                        local otherUnconf = resolveUnconfirmedDelivery(snapshot, camp.id, itemId)
                        otherFree = otherFree + math.max(0, st - otherSafety - (campRes[camp.id] or 0) - otherUnconf)
                    end
                end
            end
        end
        local globalSpill = math.max(0, globalRes - otherFree)
        reserved = localRes + globalSpill
        local localAvail = math.max(0, actual - safetyReserve - reserved - unconfirmedDelivery)
        local globalActual = math.max(campStock(snapshot, "*", itemId), campStockSum)
        local globalSafety = resolveSafetyFloor(safetyFloors, "*", itemId)
        local globalUnconfirmed = resolveUnconfirmedDelivery(snapshot, "*", itemId)
        local globalAvailable = math.max(0, globalActual - globalSafety - totalAllRes - globalUnconfirmed)
        available = math.min(localAvail, globalAvailable)
    end

    return {
        itemId = itemId,
        campId = normCamp,
        actual = actual,
        safetyReserve = safetyReserve,
        reserved = reserved,
        unconfirmedDelivery = unconfirmedDelivery,
        available = available,
        inTransit = inTransit,
        stationBuffered = stationBuffered,
    }
end

function M.reserve(store, snapshot, req, now, safetyFloors)
    store = ensureStore(store)
    if not store then return nil, {}, "invalid_store" end
    if type(snapshot) ~= "table" or snapshot.incomplete == true then
        return nil, {}, "snapshot_incomplete"
    end
    if type(req) ~= "table" then return nil, {}, "invalid_request" end

    local sourceMod = req.sourceMod
    if type(sourceMod) ~= "string" or #sourceMod == 0 or #sourceMod > 48
        or not sourceMod:match("^[%w_%-]+$") then
        return nil, {}, "invalid_source_mod"
    end

    local owner = req.owner == nil and sourceMod or req.owner
    if type(owner) ~= "string" or #owner == 0 or #owner > 64 or hasControlOrTab(owner) then
        return nil, {}, "invalid_owner"
    end

    local itemId = req.itemId
    if type(itemId) ~= "string" or #itemId == 0 or #itemId > 96
        or not itemId:match("^[%w_%-]+$") then
        return nil, {}, "invalid_item_id"
    end

    local quantity = parseStrictInt(req.quantity, 1, MAX_QUANTITY)
    if not quantity then
        return nil, {}, "invalid_quantity"
    end

    local campId = normalizeCampId(req.campId)
    if #campId == 0 or #campId > 64 or not campId:match("^[%w_%-%*]+$") then
        return nil, {}, "invalid_camp_id"
    end

    local priority = req.priority == nil and 0 or parseStrictInt(req.priority, -1, 2)
    if priority == nil then
        return nil, {}, "invalid_priority"
    end
    if sourceMod ~= "player" and priority > 1 and req.allowCritical ~= true then
        priority = 1
    end

    local ttlSec = req.ttlSec == nil and store.defaultTtlSec or parseStrictInt(req.ttlSec, MIN_TTL_SEC, MAX_TTL_SEC)
    if ttlSec == nil then
        return nil, {}, "invalid_ttl"
    end

    local allowPartial = req.allowPartial == true
    local allowPreempt = req.allowPreempt == true

    local demandId = nil
    if req.demandId ~= nil and req.demandId ~= "" then
        if type(req.demandId) ~= "string" or #req.demandId > 96
            or req.demandId == "-" or hasControlOrTab(req.demandId) then
            return nil, {}, "invalid_demand_id"
        end
        demandId = req.demandId
    end

    local idempotencyKey = nil
    if req.idempotencyKey ~= nil and req.idempotencyKey ~= "" then
        if type(req.idempotencyKey) ~= "string" or #req.idempotencyKey > 128
            or req.idempotencyKey == "-" or hasControlOrTab(req.idempotencyKey) then
            return nil, {}, "invalid_idempotency_key"
        end
        idempotencyKey = req.idempotencyKey
        local existingId = store.idempotency[sourceMod .. "|" .. idempotencyKey]
        if existingId and store.byId[existingId] then
            return copyReservation(store.byId[existingId]), {}, nil
        end
    end

    if countLiveReservations(store) >= store.maxReservations then
        return nil, {}, "max_reservations_exceeded"
    end

    now = parseTimestamp(now)
    local breakdown = M.getStockBreakdown(store, snapshot, itemId, campId, safetyFloors)
    local events = {}
    local grantedQty = 0
    local status = nil

    if breakdown.available >= quantity then
        grantedQty = quantity
        status = "active"
    elseif allowPreempt then
        local candidates = {}
        for _, r in pairs(store.byId) do
            if isLiveReservation(r)
                and r.itemId == itemId
                and (r.priority or 0) < priority
                and (campId == "*" or r.campId == campId or r.campId == "*") then
                candidates[#candidates + 1] = r
            end
        end
        table.sort(candidates, compareReductionOrder)

        local rollbacks = {}
        local function rollbackAll()
            for i = #rollbacks, 1, -1 do
                local rb = rollbacks[i]
                rb.rec.reservedQty = rb.reservedQty
                rb.rec.status = rb.status
                rb.rec.updatedAt = rb.updatedAt
            end
            events = {}
        end

        for i = 1, #candidates do
            local curAvail = M.getStockBreakdown(store, snapshot, itemId, campId, safetyFloors).available
            local deficit = quantity - curAvail
            if deficit <= 0 then break end

            local r = candidates[i]
            local probeMax = r.reservedQty
            if probeMax > 0 then
                local oldReserved = r.reservedQty
                local oldStatus = r.status
                local oldUpdatedAt = r.updatedAt

                -- Verify how much availability reducing r can unlock in target scope.
                r.reservedQty = 0
                local probeAvail = M.getStockBreakdown(store, snapshot, itemId, campId, safetyFloors).available
                r.reservedQty = oldReserved

                local targetAvail = math.min(probeAvail, quantity)
                if targetAvail > curAvail then
                    local lo, hi = 1, probeMax
                    while lo < hi do
                        local mid = math.floor((lo + hi) / 2)
                        r.reservedQty = oldReserved - mid
                        local midAvail = M.getStockBreakdown(store, snapshot, itemId, campId, safetyFloors).available
                        if midAvail >= targetAvail then
                            hi = mid
                        else
                            lo = mid + 1
                        end
                    end
                    r.reservedQty = oldReserved
                    local actualTake = lo
                    rollbacks[#rollbacks + 1] = {
                        rec = r,
                        reservedQty = oldReserved,
                        status = oldStatus,
                        updatedAt = oldUpdatedAt,
                    }
                    r.reservedQty = oldReserved - actualTake
                    r.updatedAt = now
                    if r.reservedQty <= 0 then
                        r.reservedQty = 0
                        r.status = "preempted"
                    end
                    events[#events + 1] = {
                        kind = "preempted",
                        reservationId = r.reservationId,
                        demandId = r.demandId,
                        sourceMod = r.sourceMod,
                        owner = r.owner,
                        itemId = r.itemId,
                        campId = r.campId,
                        preemptedQty = actualTake,
                        remainingQty = r.reservedQty,
                        status = r.status,
                        preemptedBy = sourceMod,
                    }
                end
            end
        end

        local finalAvail = M.getStockBreakdown(store, snapshot, itemId, campId, safetyFloors).available
        if finalAvail >= quantity then
            grantedQty = quantity
            status = "active"
        elseif allowPartial and finalAvail > 0 then
            grantedQty = finalAvail
            status = "partial"
        else
            rollbackAll()
            return nil, {}, "insufficient_stock"
        end
    elseif allowPartial and breakdown.available > 0 then
        grantedQty = breakdown.available
        status = "partial"
    else
        return nil, {}, "insufficient_stock"
    end

    local seq = store.nextSeq
    local reservationId = "res_" .. seq .. "_" .. sourceMod
    while store.byId[reservationId] do
        seq = seq + 1
        reservationId = "res_" .. seq .. "_" .. sourceMod
    end
    store.nextSeq = seq + 1

    local rec = {
        reservationId = reservationId,
        demandId = demandId,
        sourceMod = sourceMod,
        owner = owner,
        itemId = itemId,
        campId = campId,
        requestedQty = quantity,
        reservedQty = grantedQty,
        committedQty = 0,
        priority = priority,
        status = status,
        createdAt = now,
        expiresAt = now + ttlSec,
        updatedAt = now,
        idempotencyKey = idempotencyKey,
        conflictQty = 0,
    }

    store.byId[reservationId] = rec
    if idempotencyKey then
        store.idempotency[sourceMod .. "|" .. idempotencyKey] = reservationId
    end
    store.dirty = true

    return copyReservation(rec), events, nil
end

function M.release(store, reservationId, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local r = store.byId[reservationId]
    if not r then return nil, "reservation_not_found" end
    if not LIVE_STATUS[r.status] then
        return nil, "reservation_not_active"
    end
    r.reservedQty = 0
    r.status = "released"
    r.updatedAt = parseTimestamp(now)
    store.dirty = true
    return copyReservation(r), nil
end

function M.releaseByDemand(store, demandId, now)
    store = ensureStore(store)
    if not store or type(demandId) ~= "string" or demandId == "" then
        return {}
    end
    now = parseTimestamp(now)
    local targets = {}
    for _, r in pairs(store.byId) do
        if LIVE_STATUS[r.status] and r.demandId == demandId then
            targets[#targets + 1] = r
        end
    end
    table.sort(targets, function(a, b)
        return tostring(a.reservationId or "") < tostring(b.reservationId or "")
    end)
    local released = {}
    for i = 1, #targets do
        local r = targets[i]
        r.reservedQty = 0
        r.status = "released"
        r.updatedAt = now
        store.dirty = true
        released[#released + 1] = copyReservation(r)
    end
    return released
end

function M.commit(store, reservationId, amount, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local r = store.byId[reservationId]
    if not r then return nil, "reservation_not_found" end
    if not LIVE_STATUS[r.status] then
        return nil, "reservation_not_active"
    end
    if (r.reservedQty or 0) <= 0 then
        return nil, "reservation_empty"
    end

    local commitAmt
    if amount ~= nil then
        local n = tonumber(amount)
        if not isFiniteNumber(n) or n <= 0 then
            return nil, "invalid_amount"
        end
        commitAmt = math.min(r.reservedQty, math.floor(n))
        if commitAmt <= 0 then
            return nil, "invalid_amount"
        end
    else
        commitAmt = r.reservedQty
    end

    r.committedQty = (r.committedQty or 0) + commitAmt
    r.reservedQty = r.reservedQty - commitAmt
    r.updatedAt = parseTimestamp(now)
    if r.reservedQty <= 0 then
        r.reservedQty = 0
        r.status = "committed"
    end
    store.dirty = true
    return copyReservation(r), nil
end

function M.expire(store, now)
    store = ensureStore(store)
    if not store then return {} end
    now = parseTimestamp(now)
    local targets = {}
    for _, r in pairs(store.byId) do
        if LIVE_STATUS[r.status] and r.expiresAt ~= nil and now >= r.expiresAt then
            targets[#targets + 1] = r
        end
    end
    table.sort(targets, function(a, b)
        return tostring(a.reservationId or "") < tostring(b.reservationId or "")
    end)
    local expired = {}
    for i = 1, #targets do
        local r = targets[i]
        r.reservedQty = 0
        r.status = "expired"
        r.updatedAt = now
        store.dirty = true
        expired[#expired + 1] = copyReservation(r)
    end
    return expired
end

function M.reconcile(store, snapshot, now)
    store = ensureStore(store)
    if not store or type(snapshot) ~= "table" or snapshot.incomplete == true then
        return {}
    end
    now = parseTimestamp(now)

    local byItem = {}
    local itemOrder = {}
    for _, r in pairs(store.byId) do
        if isLiveReservation(r) then
            local list = byItem[r.itemId]
            if not list then
                list = {}
                byItem[r.itemId] = list
                itemOrder[#itemOrder + 1] = r.itemId
            end
            list[#list + 1] = r
        end
    end
    table.sort(itemOrder)

    local conflicts = {}
    local conflictById = {}

    local function recordLoss(r, lost, actualStock)
        r.reservedQty = r.reservedQty - lost
        r.conflictQty = (r.conflictQty or 0) + lost
        r.updatedAt = now
        if r.reservedQty <= 0 then
            r.reservedQty = 0
            r.status = "conflict"
        end
        store.dirty = true
        local existing = conflictById[r.reservationId]
        if existing then
            existing.lostQty = existing.lostQty + lost
            existing.remainingQty = r.reservedQty
            existing.actualStock = actualStock
        else
            local entry = {
                reservationId = r.reservationId,
                demandId = r.demandId,
                sourceMod = r.sourceMod,
                itemId = r.itemId,
                campId = r.campId,
                lostQty = lost,
                remainingQty = r.reservedQty,
                actualStock = actualStock,
            }
            conflictById[r.reservationId] = entry
            conflicts[#conflicts + 1] = entry
        end
    end

    for i = 1, #itemOrder do
        local itemId = itemOrder[i]
        local list = byItem[itemId]

        -- Step 1: enforce per-camp conservation for camp-specific reservations.
        local byCamp = {}
        local campOrder = {}
        for j = 1, #list do
            local r = list[j]
            if r.campId ~= "*" then
                local cList = byCamp[r.campId]
                if not cList then
                    cList = {}
                    byCamp[r.campId] = cList
                    campOrder[#campOrder + 1] = r.campId
                end
                cList[#cList + 1] = r
            end
        end
        table.sort(campOrder)

        for cIdx = 1, #campOrder do
            local cid = campOrder[cIdx]
            local cList = byCamp[cid]
            local actualCamp = campStock(snapshot, cid, itemId)
            local sumCamp = 0
            for j = 1, #cList do
                sumCamp = sumCamp + (cList[j].reservedQty or 0)
            end
            if sumCamp > actualCamp then
                local excess = sumCamp - actualCamp
                table.sort(cList, compareReductionOrder)
                for j = 1, #cList do
                    if excess <= 0 then break end
                    local r = cList[j]
                    local lost = math.min(r.reservedQty or 0, excess)
                    if lost > 0 then
                        recordLoss(r, lost, actualCamp)
                        excess = excess - lost
                    end
                end
            end
        end

        -- Step 2: enforce global conservation across all remaining live reservations for itemId.
        local actualGlobal = campStock(snapshot, "*", itemId)
        local liveAll = {}
        local totalReserved = 0
        for j = 1, #list do
            local r = list[j]
            if isLiveReservation(r) then
                liveAll[#liveAll + 1] = r
                totalReserved = totalReserved + (r.reservedQty or 0)
            end
        end
        if totalReserved > actualGlobal then
            local excess = totalReserved - actualGlobal
            table.sort(liveAll, compareReductionOrder)
            for j = 1, #liveAll do
                if excess <= 0 then break end
                local r = liveAll[j]
                local lost = math.min(r.reservedQty or 0, excess)
                if lost > 0 then
                    recordLoss(r, lost, actualGlobal)
                    excess = excess - lost
                end
            end
        end
    end

    return conflicts
end

function M.getEffectiveReserves(store, excludeDemandIds)
    store = ensureStore(store)
    local byCamp = {}
    local global = {}
    if not store then
        return { byCamp = byCamp, global = global }
    end

    local excludeSet = {}
    if type(excludeDemandIds) == "table" then
        for k, v in pairs(excludeDemandIds) do
            if type(v) == "string" then
                excludeSet[v] = true
            elseif v == true and type(k) == "string" then
                excludeSet[k] = true
            end
        end
    end

    for _, r in pairs(store.byId) do
        if isLiveReservation(r) and not (r.demandId and excludeSet[r.demandId]) then
            local qty = r.reservedQty or 0
            if r.campId == "*" then
                global[r.itemId] = (global[r.itemId] or 0) + qty
            else
                local campMap = byCamp[r.campId]
                if not campMap then
                    campMap = {}
                    byCamp[r.campId] = campMap
                end
                campMap[r.itemId] = (campMap[r.itemId] or 0) + qty
            end
        end
    end

    return {
        byCamp = byCamp,
        global = global,
    }
end

function M.list(store, filter)
    store = ensureStore(store)
    if not store then return {} end
    filter = type(filter) == "table" and filter or {}
    local filterCamp = filter.campId ~= nil and normalizeCampId(filter.campId) or nil

    local matched = {}
    for _, r in pairs(store.byId) do
        if type(r) == "table" then
            local ok = true
            if filter.sourceMod ~= nil and r.sourceMod ~= filter.sourceMod then ok = false end
            if ok and filter.owner ~= nil and r.owner ~= filter.owner then ok = false end
            if ok and filter.status ~= nil and r.status ~= filter.status then ok = false end
            if ok and filter.itemId ~= nil and r.itemId ~= filter.itemId then ok = false end
            if ok and filterCamp ~= nil and r.campId ~= filterCamp then ok = false end
            if ok and filter.demandId ~= nil and r.demandId ~= filter.demandId then ok = false end
            if ok and filter.activeOnly == true and not LIVE_STATUS[r.status] then ok = false end
            if ok then
                matched[#matched + 1] = r
            end
        end
    end

    table.sort(matched, compareListOrder)
    local out = {}
    for i = 1, #matched do
        out[i] = copyReservation(matched[i])
    end
    return out
end

return M
