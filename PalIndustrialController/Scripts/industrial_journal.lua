local M = {}
local entryPattern = "^([PT])\t([%w_%-]+)\t(%x+)\t(%x+)\t(%d+)\t(%d+)\t([01])\t([%w_%-]+)\t(%d+)\t([%x,]*)"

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
    return #value == 32 and value:match("^%x+$")
end

function M.read(path)
    local file = io.open(path, "rb")
    if not file then
        if exists(path .. ".tmp") or exists(path .. ".previous") then return nil, "任务记录写入中断" end
        -- A missing file is normal on first launch. Writes still require the
        -- file to be created successfully before any native request is issued.
        return {}
    end
    local records = {}
    local header = file:read("*l")
    local legacy = header == "PalIndustrialJournal\t1"
    local formatOk = legacy or header == "PalIndustrialJournal\t2"
    local pattern = entryPattern .. (legacy and "$" or "\t([01])$")
    for line in file:lines() do
        local kind, item, first, second, count, baseline, seen, recipe, since, storageKey, manual = line:match(pattern)
        local key = item
        if kind == "T" then key = false end
        count, baseline, since = tonumber(count), tonumber(baseline), tonumber(since)
        if not kind or not guid(first) or not guid(second) or not count or count < 1
            or math.type(count) ~= "integer" or math.type(baseline) ~= "integer" or records[key]
            or (recipe == "-") ~= (kind == "T") or math.type(since) ~= "integer" then
            formatOk = false
            break
        end
        records[key] = {
            kind = kind, item = item, first = first, second = second,
            count = count, baseline = baseline, seen = seen == "1", recipe = kind == "P" and recipe or nil,
            missingSince = since > 0 and since or nil, storageKey = storageKey, manual = manual == "1",
        }
    end
    file:close()
    if not formatOk then return nil, "任务记录损坏或版本不兼容" end
    return records
end

function M.write(path, records)
    local lines = {}
    for _, record in pairs(records) do
        if not record.item:match("^[%w_%-]+$")
            or (record.kind == "P" and not record.recipe:match("^[%w_%-]+$")) then
            return nil, "无法记录原版物品或配方 ID"
        end
        lines[#lines + 1] = table.concat({
            record.kind, record.item, record.first, record.second,
            record.count, record.baseline, record.seen and "1" or "0", record.recipe or "-", record.missingSince or 0,
            record.storageKey or "", record.manual and "1" or "0",
        }, "\t")
    end
    table.sort(lines)
    table.insert(lines, 1, "PalIndustrialJournal\t2")
    return M.replace(path, lines)
end

-- Keep the native queue, device output, and inferred unobserved quantity
-- disjoint. A delivery is only inferred after seeing work at the same station
-- and finding the matching quantity in the same camp with no station backlog.
function M.holdsStock(snapshot, item, campId)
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
    if record.manual then return "manual" end
    local camp = snapshot.campById[record.second]
    if not camp or camp.storageKey ~= record.storageKey then
        record.manual = true
        return "topology"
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
    local received = math.max(0, (camp.stock[record.item] or 0) - record.baseline)
    local stationSwitchedRecipe = station ~= nil
        and type(station.activeRecipe) == "string"
        and station.activeRecipe ~= ""
        and station.activeRecipe ~= record.recipe
        and outstanding == 0
    if station and station.camp == record.second and (station.idle or stationSwitchedRecipe) and record.seen and received >= record.count then
        return "received", 0
    end
    if station == nil and record.seen == true and camp ~= nil and camp.storageKey == record.storageKey and received >= record.count then
        return "received", 0
    end
    if outstanding == 0 then
        if not record.missingSince or record.missingSince > now then record.missingSince = now end
    else
        record.missingSince = nil
    end
    local missing = math.max(0, record.count - received - outstanding)
    if record.missingSince and now - record.missingSince >= 90 then
        record.manual = true
        return "uncertain"
    end
    return progressed and "seen" or "waiting", missing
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
