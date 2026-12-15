-- Shared pure-Lua 5.4 primitives for PalIndustrialController.
-- Single source of truth for numeric/string validation, atomic TSV I/O,
-- camp/snapshot stock & awaiting queries, species name cleanup, and
-- strict primitive-only UE4SS ModRef shared-variable helpers.

local M = {}

-- ---------------------------------------------------------------------------
-- 1. Numeric & String Helpers
-- ---------------------------------------------------------------------------

function M.isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function M.clampInt(value, minVal, maxVal, fallback)
    local n = tonumber(value)
    if not M.isFiniteNumber(n) then return fallback end
    n = math.floor(n)
    if minVal ~= nil and n < minVal then return minVal end
    if maxVal ~= nil and n > maxVal then return maxVal end
    return n
end

function M.parseStrictInt(value, minVal, maxVal)
    local n = tonumber(value)
    if not M.isFiniteNumber(n) or n ~= math.floor(n) then return nil end
    n = math.floor(n)
    if minVal ~= nil and n < minVal then return nil end
    if maxVal ~= nil and n > maxVal then return nil end
    return n
end

function M.hasControlOrTab(s)
    return type(s) ~= "string" or s:find("[\t\r\n%z]") ~= nil
end

function M.splitTabs(line)
    local cols = {}
    if type(line) ~= "string" then return cols end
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

function M.sortedKeys(map)
    local keys = {}
    if type(map) ~= "table" then return keys end
    for k in pairs(map) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys
end

function M.stripSpeciesPrefix(id)
    if type(id) ~= "string" then return "" end
    return (id:gsub("^BOSS_", ""):gsub("^PREDATOR_", ""):gsub("^GYM_", ""))
end

-- ---------------------------------------------------------------------------
-- 2. Atomic TSV File Persistence (shared by journal/goal/demand/reservation/config)
-- ---------------------------------------------------------------------------

local function writeAll(path, text)
    local file, err = io.open(path, "wb")
    if not file then return false, err end
    local ok, writeErr = file:write(text)
    local closed, closeErr = file:close()
    if not ok or not closed then return false, writeErr or closeErr end
    return true
end

function M.atomicReplace(path, linesOrText, keepBackup)
    if type(path) ~= "string" or path == "" then return false, "invalid_path" end
    local text = type(linesOrText) == "table" and table.concat(linesOrText, "\n") or tostring(linesOrText or "")
    local temp, backup = path .. ".tmp", path .. ".previous"
    local existing, openErr, openCode = io.open(path, "rb")
    if not existing and openCode ~= 2 then return false, openErr or "open_failed" end
    if existing then existing:close() end
    local ok, err = writeAll(temp, text)
    if not ok then return false, err end
    if existing then
        local removed, removeErr, removeCode = os.remove(backup)
        if not removed and removeCode ~= 2 then
            os.remove(temp)
            return false, removeErr
        end
        local backedUp, backupErr = os.rename(path, backup)
        if not backedUp then
            os.remove(temp)
            return false, backupErr
        end
    end
    local moved, moveErr = os.rename(temp, path)
    if not moved then
        -- Leave both candidates for recovery if the committed file cannot be restored.
        if not existing or os.rename(backup, path) then os.remove(temp) end
        return false, moveErr
    end
    if keepBackup == false then
        os.remove(backup)
    end
    return true
end

function M.readTsvFile(path)
    if type(path) ~= "string" or path == "" then return nil, "missing", nil end
    local file, openErr, openCode = io.open(path, "rb")
    if not file then
        if openCode == 2 then return nil, "missing", nil end
        return nil, "open_error", tostring(openErr or "open_failed")
    end
    local content = file:read("*a")
    file:close()
    if type(content) ~= "string" then return nil, "open_error", "read_failed" end
    local lines = {}
    for rawLine in (content .. "\n"):gmatch("(.-)\n") do
        lines[#lines + 1] = rawLine:gsub("\r$", "")
    end
    if #lines > 0 and lines[#lines] == "" then
        lines[#lines] = nil
    end
    return lines, "ok", nil
end

-- Settings and legacy goals historically fall back to the previous file.
function M.readTsvLines(path, fallbackOnOpenError)
    local lines, status, err = M.readTsvFile(path)
    if type(path) == "string" and path ~= "" and (status == "missing" or (status == "open_error" and fallbackOnOpenError)) then
        local backup, backupStatus, backupErr = M.readTsvFile(path .. ".previous")
        if backupStatus ~= "missing" then return backup, backupStatus, backupErr, "previous" end
    end
    return lines, status, err
end

function M.readCommittedTsvLines(path)
    local lines, status, err = M.readTsvFile(path)
    if status == "missing" and type(path) == "string" and path ~= "" then
        for _, suffix in ipairs({ ".tmp", ".previous" }) do
            local candidate, _, code = io.open(path .. suffix, "rb")
            if candidate then candidate:close() end
            if candidate or code ~= 2 then return nil, "interrupted", "replacement_interrupted" end
        end
    end
    return lines, status, err
end

function M.loadLedger(path, makeStore, decode, corruptMessage)
    local lines, status, reason = M.readCommittedTsvLines(path)
    if status == "missing" then return makeStore() end
    if status == "ok" then
        local ok, store = pcall(decode, lines)
        if ok and store then return store end
        status = "corrupt"
    end
    local store = makeStore()
    store.loadError = corruptMessage
    local backupLines, backupStatus = M.readTsvFile(path .. ".previous")
    local backupAvailable = false
    if backupStatus == "ok" then
        local ok, backup = pcall(decode, backupLines)
        backupAvailable = ok and backup ~= nil
    end
    return store, store.loadError, { status = status, reason = reason, backupAvailable = backupAvailable }
end

-- ---------------------------------------------------------------------------
-- 3. Snapshot Camp, Stock, Pending & Awaiting Helpers
-- ---------------------------------------------------------------------------

function M.normalizeCampId(campId)
    if campId == nil or campId == "" or campId == "*" then return "*" end
    return tostring(campId)
end

function M.findCamp(snapshot, campId)
    if type(snapshot) ~= "table" or type(campId) ~= "string" or campId == "" or campId == "*" then
        return nil
    end
    if type(snapshot.campById) == "table" and type(snapshot.campById[campId]) == "table" then
        return snapshot.campById[campId]
    end
    if type(snapshot.camps) == "table" then
        for _, camp in ipairs(snapshot.camps) do
            if type(camp) == "table" and camp.id == campId then return camp end
        end
    end
    return nil
end

function M.campStock(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    if campId == nil or campId == "" or campId == "*" then
        return (snapshot.stock and snapshot.stock[itemId]) or 0
    end
    local camp = M.findCamp(snapshot, campId)
    return (camp and camp.stock and camp.stock[itemId]) or 0
end

-- Pure read-only (campId, itemId) -> station queued+output total index.
-- Never mutates snapshot (safe for deep-equality immutability checks).
function M.buildStationBufferedIndex(snapshot)
    local byCamp, global = {}, {}
    local stations = type(snapshot) == "table" and snapshot.stations
    if type(stations) ~= "table" then return { byCamp = byCamp, global = global } end
    for i = 1, #stations do
        local st = stations[i]
        if type(st) == "table" and st.camp then
            local cMap = byCamp[st.camp]
            local qItem, qCnt = st.queueItem, st.queueCount
            if qItem and type(qCnt) == "number" and qCnt > 0 then
                if not cMap then cMap = {}; byCamp[st.camp] = cMap end
                cMap[qItem] = (cMap[qItem] or 0) + qCnt
                global[qItem] = (global[qItem] or 0) + qCnt
            end
            local oItem, oCnt = st.outputItem, st.outputCount
            if oItem and type(oCnt) == "number" and oCnt > 0 then
                if not cMap then cMap = {}; byCamp[st.camp] = cMap end
                cMap[oItem] = (cMap[oItem] or 0) + oCnt
                global[oItem] = (global[oItem] or 0) + oCnt
            end
        end
    end
    return { byCamp = byCamp, global = global }
end

function M.campPending(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    if campId == nil or campId == "" or campId == "*" then
        return (snapshot.pending and snapshot.pending[itemId]) or 0
    end
    local total = 0
    local stations = snapshot.stations
    if type(stations) == "table" then
        for i = 1, #stations do
            local st = stations[i]
            if type(st) == "table" and st.camp == campId then
                if st.queueItem == itemId and (st.queueCount or 0) > 0 then
                    total = total + st.queueCount
                end
                if st.outputItem == itemId and (st.outputCount or 0) > 0 then
                    total = total + st.outputCount
                end
            end
        end
    end
    return total + M.campInTransit(snapshot, campId, itemId)
end

function M.campInTransit(snapshot, campId, itemId)
    -- A missing camp in a scoped snapshot has no in-transit quantity.
    if type(snapshot.inTransitByCamp) == "table" then
        local camp = snapshot.inTransitByCamp[campId]
        return (camp and camp[itemId]) or 0
    end
    local legacyTotal = (snapshot.inTransit and snapshot.inTransit[itemId]) or 0
    if legacyTotal > 0 and M.awaitingStationFor(snapshot, itemId, campId) then
        return legacyTotal
    end
    return 0
end

function M.awaitingEntryStationId(entry)
    if type(entry) == "string" and entry ~= "" then return entry end
    if type(entry) == "table" and type(entry.stationId) == "string" and entry.stationId ~= "" then
        return entry.stationId
    end
    return nil
end

local function extractAwaitingStationId(entry)
    local stId = M.awaitingEntryStationId(entry)
    if stId then return stId end
    if type(entry) == "table" then
        local alt = entry.station or entry.first
        if type(alt) == "string" and alt ~= "" then return alt end
    end
    return nil
end

function M.awaitingEntryForStation(snapshot, stationId)
    if type(snapshot) ~= "table" or type(stationId) ~= "string" or stationId == "" then return nil end
    if type(snapshot.awaitingStations) == "table" then
        local entry = snapshot.awaitingStations[stationId]
        if entry then return entry end
    end
    if type(snapshot.awaitingByCamp) == "table" then
        for campId, cm in pairs(snapshot.awaitingByCamp) do
            if type(cm) == "table" then
                for itemId, val in pairs(cm) do
                    if extractAwaitingStationId(val) == stationId then
                        return type(val) == "table" and val or { stationId = stationId, camp = campId, item = itemId }
                    end
                end
            end
        end
    end
    if type(snapshot.awaiting) == "table" then
        for itemId, val in pairs(snapshot.awaiting) do
            if extractAwaitingStationId(val) == stationId then
                local campId = (snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[itemId])
                    or (snapshot.stationIds and snapshot.stationIds[stationId] and snapshot.stationIds[stationId].camp)
                return type(val) == "table" and val or { stationId = stationId, camp = campId, item = itemId }
            end
        end
    end
    return nil
end

function M.isStationAwaiting(snapshot, stationId)
    return M.awaitingEntryForStation(snapshot, stationId) ~= nil
end

function M.awaitingStationFor(snapshot, itemId, campId)
    if type(snapshot) ~= "table" or not itemId then return nil end
    if type(snapshot.awaitingByCamp) == "table" then
        if campId ~= nil then
            local cm = snapshot.awaitingByCamp[campId]
            local stId = type(cm) == "table" and M.awaitingEntryStationId(cm[itemId]) or nil
            if stId then return stId end
        else
            for _, cm in pairs(snapshot.awaitingByCamp) do
                if type(cm) == "table" then
                    local stId = M.awaitingEntryStationId(cm[itemId])
                    if stId then return stId end
                end
            end
        end
    end
    if type(snapshot.awaiting) == "table" then
        local stId = M.awaitingEntryStationId(snapshot.awaiting[itemId])
        if stId then
            if campId == nil then return stId end
            local mappedCamp = snapshot.awaitingCampByItem and snapshot.awaitingCampByItem[itemId]
            if mappedCamp then return mappedCamp == campId and stId or nil end
            local st = snapshot.stationIds and snapshot.stationIds[stId]
            if st and st.camp then return st.camp == campId and stId or nil end
            return stId
        end
    end
    return nil
end

function M.isAwaitingAtCamp(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return false end
    if type(snapshot.awaitingByCamp) == "table" then
        if campId ~= nil then
            local cm = snapshot.awaitingByCamp[campId]
            return type(cm) == "table" and M.awaitingEntryStationId(cm[itemId]) ~= nil
        end
        for _, cm in pairs(snapshot.awaitingByCamp) do
            if type(cm) == "table" and M.awaitingEntryStationId(cm[itemId]) ~= nil then
                return true
            end
        end
        return false
    end
    return M.awaitingStationFor(snapshot, itemId, campId) ~= nil
end

-- ---------------------------------------------------------------------------
-- 4. Strict Primitive-Only UE4SS ModRef Shared-Variable Helpers (Zero-Closure)
-- ---------------------------------------------------------------------------

function M.isPrimitive(value)
    local tv = type(value)
    return tv == "nil" or tv == "string" or tv == "number" or tv == "boolean"
end

local function rawGetShared(modRef, key)
    return modRef:GetSharedVariable(key)
end

local function rawSetShared(modRef, key, value)
    return modRef:SetSharedVariable(key, value)
end

function M.modRefGet(modRef, key)
    if modRef == nil or type(key) ~= "string" or key == "" then return nil, false end
    local ok, val = pcall(rawGetShared, modRef, key)
    if not ok then return nil, false end
    return val, true
end

function M.modRefSet(modRef, key, value)
    if modRef == nil or type(key) ~= "string" or key == "" then return false, "invalid_modref" end
    if not M.isPrimitive(value) then return false, "non_primitive_shared_variable" end
    if type(value) == "number" and not M.isFiniteNumber(value) then return false, "non_finite_number" end
    local ok, err = pcall(rawSetShared, modRef, key, value)
    if not ok then return false, tostring(err) end
    return true
end

function M.truncateUtf8Bytes(value, limit)
    local valid, firstInvalid = utf8.len(value)
    if not valid then value = value:sub(1, firstInvalid - 1) end
    if #value <= limit then return value end
    return value:sub(1, utf8.offset(value, 0, limit + 1) - 1)
end

function M.writeLedger(path, lines, customWriter)
    if type(customWriter) == "function" then return customWriter(path, lines) end
    if type(lines) == "table" then lines = table.concat(lines, "\n") .. (#lines > 0 and "\n" or "") end
    return M.atomicReplace(path, lines, true)
end

return M
