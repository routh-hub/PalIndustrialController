local M = {}

local okJournal, journal = pcall(require, "industrial_journal")
if not okJournal or type(journal) ~= "table" then
    journal = nil
end

local okGoal, goalMod = pcall(require, "industrial_goal")
if not okGoal or type(goalMod) ~= "table" then
    goalMod = nil
end

local HEADER = "PalIndustrialDemands\t1"
local CORRUPT_MSG = "需求配置文件损坏"
local MAX_QUANTITY = 1000000
local MAX_META_KEYS = 8

local VALID_MODE = {
    batch = true,
    maintain = true,
}

local VALID_STATUS = {
    pending = true,
    running = true,
    paused = true,
    blocked = true,
    completed = true,
    cancelled = true,
    expired = true,
}

local TERMINAL_STATUS = {
    completed = true,
    cancelled = true,
    expired = true,
}

local ACTIVE_STATUS = {
    pending = true,
    running = true,
    blocked = true,
}

local HEALTHY_DIAG_CODES = {
    ready = true,
    queue = true,
    delivery = true,
    prerequisite = true,
    covered = true,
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

local function makeGoalId(campId, itemId)
    if goalMod and type(goalMod.makeId) == "function" then
        return goalMod.makeId(campId, itemId)
    end
    return normalizeCampId(campId) .. ":" .. tostring(itemId)
end

local function campStock(snapshot, campId, itemId)
    if not snapshot or not itemId then return 0 end
    if goalMod and type(goalMod.campStock) == "function" then
        local normCamp = normalizeCampId(campId)
        if normCamp ~= "*" or snapshot.stock ~= nil then
            return goalMod.campStock(snapshot, normCamp, itemId)
        end
    end
    local normCamp = normalizeCampId(campId)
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
    local camp = snapshot.campById and snapshot.campById[normCamp]
    return (camp and camp.stock and camp.stock[itemId]) or 0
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

local function sanitizeMeta(rawMeta)
    if type(rawMeta) ~= "table" then return nil end
    local keys = {}
    for k, v in pairs(rawMeta) do
        local kt = type(k)
        local vt = type(v)
        if (kt == "string" or (kt == "number" and isFiniteNumber(k)))
            and (vt == "string" or (vt == "number" and isFiniteNumber(v)) or vt == "boolean") then
            if kt ~= "string" or (#k > 0 and #k <= 64 and not hasControlOrTab(k)) then
                keys[#keys + 1] = k
            end
        end
    end
    if #keys == 0 then return nil end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local out = {}
    local count = 0
    for i = 1, #keys do
        if count >= MAX_META_KEYS then break end
        local k = keys[i]
        local v = rawMeta[k]
        if type(v) == "string" then
            v = v:gsub("[\r\n\t%z]", " ")
            if #v > 128 then v = v:sub(1, 128) end
        end
        out[k] = v
        count = count + 1
    end
    return count > 0 and out or nil
end

local function copyBlockReason(diag)
    if type(diag) ~= "table" then return nil end
    return {
        code = diag.code,
        message = diag.message,
        item = diag.item,
        camp = diag.camp,
        station = diag.station,
    }
end

local function copyDemand(d)
    if type(d) ~= "table" then return nil end
    local metaCopy = nil
    if type(d.meta) == "table" then
        metaCopy = {}
        for k, v in pairs(d.meta) do
            metaCopy[k] = v
        end
    end
    return {
        demandId = d.demandId,
        sourceMod = d.sourceMod,
        owner = d.owner,
        itemId = d.itemId,
        quantity = d.quantity,
        mode = d.mode,
        priority = d.priority,
        deliveryCamp = d.deliveryCamp,
        completedQty = d.completedQty,
        reservedQty = d.reservedQty,
        hysteresisPct = d.hysteresisPct,
        baseStock = d.baseStock,
        status = d.status,
        createdAt = d.createdAt,
        updatedAt = d.updatedAt,
        deadlineAt = d.deadlineAt,
        blockReason = copyBlockReason(d.blockReason),
        idempotencyKey = d.idempotencyKey,
        meta = metaCopy,
    }
end

local function compareDemands(a, b)
    local pa, pb = a.priority or 0, b.priority or 0
    if pa ~= pb then return pa > pb end
    local da, db = a.deadlineAt or math.huge, b.deadlineAt or math.huge
    if da ~= db then return da < db end
    local ca, cb = a.createdAt or 0, b.createdAt or 0
    if ca ~= cb then return ca < cb end
    return tostring(a.demandId or "") < tostring(b.demandId or "")
end

local function ensureStore(store)
    if type(store) ~= "table" then return nil end
    store.byId = type(store.byId) == "table" and store.byId or {}
    store.order = type(store.order) == "table" and store.order or {}
    store.idempotency = type(store.idempotency) == "table" and store.idempotency or {}
    if type(store.nextSeq) ~= "number" or store.nextSeq < 1 then
        store.nextSeq = 1
    end
    if type(store.maxDemands) ~= "number" or store.maxDemands < 1 then
        store.maxDemands = 500
    end
    return store
end

local function removeFromOrder(store, demandId)
    local order = store.order
    for i = #order, 1, -1 do
        if order[i] == demandId then
            table.remove(order, i)
        end
    end
end

local function countLiveExternalDemands(store)
    local count = 0
    for _, d in pairs(store.byId) do
        if type(d) == "table" and d.sourceMod ~= "player" and not TERMINAL_STATUS[d.status] then
            count = count + 1
        end
    end
    return count
end

function M.newStore(opts)
    opts = type(opts) == "table" and opts or {}
    return {
        byId = {},
        order = {},
        idempotency = {},
        nextSeq = 1,
        maxDemands = parseStrictInt(opts.maxDemands, 1, 100000) or 500,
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
            if #cols ~= 15 then
                file:close()
                return M.newStore(), CORRUPT_MSG
            end
            local demandId = cols[1]
            local sourceMod = cols[2]
            local owner = cols[3]
            local itemId = cols[4]
            local quantity = parseStrictInt(cols[5], 1, MAX_QUANTITY)
            local mode = cols[6]
            local priority = parseStrictInt(cols[7], -1, 2)
            local deliveryCamp = cols[8]
            local completedQty = parseStrictInt(cols[9], 0, MAX_QUANTITY)
            local reservedQty = parseStrictInt(cols[10], 0, MAX_QUANTITY)
            local hysteresisPct = parseStrictInt(cols[11], 0, 50)
            local status = cols[12]
            local createdAt = parseStrictInt(cols[13], 0, 999999999999)
            local deadlineRaw = parseStrictInt(cols[14], 0, 999999999999)
            local idemRaw = cols[15]

            local valid = demandId ~= "" and demandId:match("^[%w_%-%.:]+$") ~= nil
                and store.byId[demandId] == nil
                and sourceMod ~= "" and #sourceMod <= 48 and sourceMod:match("^[%w_%-]+$") ~= nil
                and owner ~= "" and #owner <= 64 and not hasControlOrTab(owner)
                and itemId ~= "" and #itemId <= 96 and itemId:match("^[%w_%-]+$") ~= nil
                and quantity ~= nil
                and VALID_MODE[mode] == true
                and priority ~= nil
                and deliveryCamp ~= "" and #deliveryCamp <= 64 and deliveryCamp:match("^[%w_%-%*]+$") ~= nil
                and completedQty ~= nil
                and reservedQty ~= nil
                and hysteresisPct ~= nil
                and VALID_STATUS[status] == true
                and createdAt ~= nil
                and deadlineRaw ~= nil
                and idemRaw ~= "" and #idemRaw <= 128 and not hasControlOrTab(idemRaw)

            if not valid then
                file:close()
                return M.newStore(), CORRUPT_MSG
            end

            local deadlineAt = deadlineRaw > 0 and deadlineRaw or nil
            local idempotencyKey = idemRaw ~= "-" and idemRaw or nil
            local normCamp = normalizeCampId(deliveryCamp)

            local rec = {
                demandId = demandId,
                sourceMod = sourceMod,
                owner = owner,
                itemId = itemId,
                quantity = quantity,
                mode = mode,
                priority = priority,
                deliveryCamp = normCamp,
                completedQty = completedQty,
                reservedQty = reservedQty,
                hysteresisPct = hysteresisPct,
                baseStock = nil,
                status = status,
                createdAt = createdAt,
                updatedAt = createdAt,
                deadlineAt = deadlineAt,
                blockReason = nil,
                idempotencyKey = idempotencyKey,
                meta = nil,
            }

            store.byId[demandId] = rec
            store.order[#store.order + 1] = demandId

            local seqStr = demandId:match("^dem_(%d+)_")
            if seqStr then
                local seqNum = tonumber(seqStr)
                if seqNum and seqNum >= store.nextSeq then
                    store.nextSeq = seqNum + 1
                end
            end

            if idempotencyKey then
                store.idempotency[sourceMod .. "|" .. idempotencyKey] = demandId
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

    local externals = {}
    for _, d in pairs(store.byId) do
        if type(d) == "table" and d.sourceMod ~= "player" then
            externals[#externals + 1] = d
        end
    end
    table.sort(externals, function(a, b)
        return tostring(a.demandId or "") < tostring(b.demandId or "")
    end)

    local lines = { HEADER }
    for i = 1, #externals do
        local d = externals[i]
        local owner = (type(d.owner) == "string" and d.owner ~= "") and d.owner or d.sourceMod
        local camp = normalizeCampId(d.deliveryCamp)
        local idem = (type(d.idempotencyKey) == "string" and d.idempotencyKey ~= "") and d.idempotencyKey or "-"
        if type(d.demandId) ~= "string" or hasControlOrTab(d.demandId)
            or type(d.sourceMod) ~= "string" or not d.sourceMod:match("^[%w_%-]+$")
            or hasControlOrTab(owner)
            or type(d.itemId) ~= "string" or not d.itemId:match("^[%w_%-]+$")
            or not camp:match("^[%w_%-%*]+$")
            or hasControlOrTab(idem) then
            return nil, "invalid_demand_record"
        end
        lines[#lines + 1] = table.concat({
            d.demandId,
            d.sourceMod,
            owner,
            d.itemId,
            tostring(clampInt(d.quantity, 1, MAX_QUANTITY, 1)),
            VALID_MODE[d.mode] and d.mode or "batch",
            tostring(clampInt(d.priority, -1, 2, 0)),
            camp,
            tostring(clampInt(d.completedQty, 0, MAX_QUANTITY, 0)),
            tostring(clampInt(d.reservedQty, 0, MAX_QUANTITY, 0)),
            tostring(clampInt(d.hysteresisPct, 0, 50, 10)),
            VALID_STATUS[d.status] and d.status or "pending",
            tostring(clampInt(d.createdAt, 0, 999999999999, 0)),
            tostring(d.deadlineAt and clampInt(d.deadlineAt, 1, 999999999999, 0) or 0),
            idem,
        }, "\t")
    end

    local ok, err = replaceFile(path, lines, replaceFn)
    if ok then
        store.dirty = false
    end
    return ok, err
end

function M.syncFromPlayerGoals(store, goalList, snapshot, now)
    store = ensureStore(store)
    if not store then return false end
    now = parseTimestamp(now)

    local seen = {}
    local changed = false

    for _, g in ipairs(goalList or {}) do
        if type(g) == "table" and type(g.itemId) == "string" and g.itemId ~= "" then
            local campId = normalizeCampId(g.campId)
            local goalId = g.id or makeGoalId(campId, g.itemId)
            local demandId = "plr:" .. goalId
            seen[demandId] = true

            local existing = store.byId[demandId]
            local isBatch = g.batchCount ~= nil
            local mode = isBatch and "batch" or "maintain"
            local quantity = isBatch
                and clampInt(g.batchCount, 1, MAX_QUANTITY, 1)
                or clampInt(g.target, 1, MAX_QUANTITY, 1)
            local baseStock = isBatch and clampInt(g.baseStock or 0, 0, MAX_QUANTITY, 0) or nil
            local priority = clampInt(g.priority or 0, -1, 2, 0)
            local hyst = clampInt(g.hysteresisPct or 0, 0, 50, 0)

            local completedQty = 0
            if isBatch then
                if g.completed == true then
                    completedQty = quantity
                elseif existing and existing.mode == "batch" then
                    completedQty = clampInt(existing.completedQty or 0, 0, quantity, 0)
                end
            end

            local status
            if g.enabled == false then
                status = "paused"
            elseif isBatch and g.completed == true then
                status = "completed"
            elseif existing and ACTIVE_STATUS[existing.status] then
                status = existing.status
            else
                status = "pending"
            end

            if not existing then
                store.byId[demandId] = {
                    demandId = demandId,
                    sourceMod = "player",
                    owner = "player",
                    itemId = g.itemId,
                    quantity = quantity,
                    mode = mode,
                    priority = priority,
                    deliveryCamp = campId,
                    completedQty = completedQty,
                    reservedQty = 0,
                    hysteresisPct = hyst,
                    baseStock = baseStock,
                    status = status,
                    createdAt = now,
                    updatedAt = now,
                    deadlineAt = nil,
                    blockReason = nil,
                    idempotencyKey = nil,
                    meta = nil,
                }
                store.order[#store.order + 1] = demandId
                changed = true
            else
                local same = existing.itemId == g.itemId
                    and existing.quantity == quantity
                    and existing.mode == mode
                    and existing.priority == priority
                    and existing.deliveryCamp == campId
                    and existing.completedQty == completedQty
                    and existing.hysteresisPct == hyst
                    and existing.baseStock == baseStock
                    and existing.status == status
                if not same then
                    existing.itemId = g.itemId
                    existing.quantity = quantity
                    existing.mode = mode
                    existing.priority = priority
                    existing.deliveryCamp = campId
                    existing.completedQty = completedQty
                    existing.hysteresisPct = hyst
                    existing.baseStock = baseStock
                    existing.status = status
                    existing.updatedAt = now
                    changed = true
                end
            end
        end
    end

    local toRemove = {}
    for id in pairs(store.byId) do
        if type(id) == "string" and id:sub(1, 4) == "plr:" and not seen[id] then
            toRemove[#toRemove + 1] = id
        end
    end
    for i = 1, #toRemove do
        local id = toRemove[i]
        store.byId[id] = nil
        removeFromOrder(store, id)
        changed = true
    end

    return changed
end

function M.submit(store, req, now)
    store = ensureStore(store)
    if not store then return nil, false, "invalid_store" end
    if type(req) ~= "table" then return nil, false, "invalid_request" end

    local sourceMod = req.sourceMod
    if type(sourceMod) ~= "string" or #sourceMod == 0 or #sourceMod > 48
        or not sourceMod:match("^[%w_%-]+$") then
        return nil, false, "invalid_source_mod"
    end

    local owner = req.owner == nil and sourceMod or req.owner
    if type(owner) ~= "string" or #owner == 0 or #owner > 64 or hasControlOrTab(owner) then
        return nil, false, "invalid_owner"
    end

    local itemId = req.itemId
    if type(itemId) ~= "string" or #itemId == 0 or #itemId > 96
        or not itemId:match("^[%w_%-]+$") then
        return nil, false, "invalid_item_id"
    end

    local quantity = parseStrictInt(req.quantity, 1, MAX_QUANTITY)
    if not quantity then
        return nil, false, "invalid_quantity"
    end

    local mode = req.mode == nil and "batch" or req.mode
    if not VALID_MODE[mode] then
        return nil, false, "invalid_mode"
    end

    local priority = req.priority == nil and 0 or parseStrictInt(req.priority, -1, 2)
    if priority == nil then
        return nil, false, "invalid_priority"
    end
    if sourceMod ~= "player" and priority > 1 and req.allowCritical ~= true then
        priority = 1
    end

    local deliveryCamp = normalizeCampId(req.deliveryCamp)
    if #deliveryCamp == 0 or #deliveryCamp > 64 or not deliveryCamp:match("^[%w_%-%*]+$") then
        return nil, false, "invalid_delivery_camp"
    end

    local deadlineAt = nil
    if req.deadlineAt ~= nil then
        deadlineAt = parseStrictInt(req.deadlineAt, 1, 999999999999)
        if not deadlineAt then
            return nil, false, "invalid_deadline"
        end
    end

    local hysteresisPct = req.hysteresisPct == nil and 10 or parseStrictInt(req.hysteresisPct, 0, 50)
    if hysteresisPct == nil then
        return nil, false, "invalid_hysteresis"
    end

    local idempotencyKey = nil
    if req.idempotencyKey ~= nil and req.idempotencyKey ~= "" then
        if type(req.idempotencyKey) ~= "string" or #req.idempotencyKey > 128
            or req.idempotencyKey == "-" or hasControlOrTab(req.idempotencyKey) then
            return nil, false, "invalid_idempotency_key"
        end
        idempotencyKey = req.idempotencyKey
        local idemFull = sourceMod .. "|" .. idempotencyKey
        local existingId = store.idempotency[idemFull]
        if existingId and store.byId[existingId] then
            return copyDemand(store.byId[existingId]), true, nil
        end
    end

    if sourceMod ~= "player" and countLiveExternalDemands(store) >= store.maxDemands then
        return nil, false, "max_demands_exceeded"
    end

    now = parseTimestamp(now)
    local seq = store.nextSeq
    local demandId = "dem_" .. seq .. "_" .. sourceMod
    while store.byId[demandId] do
        seq = seq + 1
        demandId = "dem_" .. seq .. "_" .. sourceMod
    end
    store.nextSeq = seq + 1

    local rec = {
        demandId = demandId,
        sourceMod = sourceMod,
        owner = owner,
        itemId = itemId,
        quantity = quantity,
        mode = mode,
        priority = priority,
        deliveryCamp = deliveryCamp,
        completedQty = 0,
        reservedQty = 0,
        hysteresisPct = hysteresisPct,
        baseStock = nil,
        status = "pending",
        createdAt = now,
        updatedAt = now,
        deadlineAt = deadlineAt,
        blockReason = nil,
        idempotencyKey = idempotencyKey,
        meta = sanitizeMeta(req.meta),
    }

    store.byId[demandId] = rec
    store.order[#store.order + 1] = demandId
    if idempotencyKey then
        store.idempotency[sourceMod .. "|" .. idempotencyKey] = demandId
    end
    if sourceMod ~= "player" then
        store.dirty = true
    end

    return copyDemand(rec), false, nil
end

function M.update(store, demandId, changes, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local d = store.byId[demandId]
    if not d then return nil, "demand_not_found" end
    if TERMINAL_STATUS[d.status] then return nil, "demand_terminal" end
    if type(changes) ~= "table" then return nil, "invalid_changes" end

    local newQuantity = d.quantity
    if changes.quantity ~= nil then
        newQuantity = parseStrictInt(changes.quantity, 1, MAX_QUANTITY)
        if not newQuantity then return nil, "invalid_quantity" end
        if d.mode == "batch" and newQuantity < (d.completedQty or 0) then
            return nil, "quantity_below_completed"
        end
    end

    local newPriority = d.priority
    if changes.priority ~= nil then
        newPriority = parseStrictInt(changes.priority, -1, 2)
        if newPriority == nil then return nil, "invalid_priority" end
        if d.sourceMod ~= "player" and newPriority > 1 and changes.allowCritical ~= true then
            newPriority = 1
        end
    end

    local newCamp = d.deliveryCamp
    if changes.deliveryCamp ~= nil then
        newCamp = normalizeCampId(changes.deliveryCamp)
        if #newCamp == 0 or #newCamp > 64 or not newCamp:match("^[%w_%-%*]+$") then
            return nil, "invalid_delivery_camp"
        end
    end

    local newDeadline = d.deadlineAt
    if changes.deadlineAt == false then
        newDeadline = nil
    elseif changes.deadlineAt ~= nil then
        newDeadline = parseStrictInt(changes.deadlineAt, 1, 999999999999)
        if not newDeadline then return nil, "invalid_deadline" end
    end

    local newHyst = d.hysteresisPct
    if changes.hysteresisPct ~= nil then
        newHyst = parseStrictInt(changes.hysteresisPct, 0, 50)
        if newHyst == nil then return nil, "invalid_hysteresis" end
    end

    local newReserved = d.reservedQty
    if changes.reservedQty ~= nil then
        newReserved = parseStrictInt(changes.reservedQty, 0, MAX_QUANTITY)
        if newReserved == nil then return nil, "invalid_reserved_qty" end
    end

    d.quantity = newQuantity
    d.priority = newPriority
    d.deliveryCamp = newCamp
    d.deadlineAt = newDeadline
    d.hysteresisPct = newHyst
    d.reservedQty = newReserved
    if changes.meta ~= nil then
        d.meta = sanitizeMeta(changes.meta)
    end
    d.updatedAt = parseTimestamp(now)

    if d.mode == "batch" and (d.completedQty or 0) >= d.quantity then
        d.completedQty = d.quantity
        d.status = "completed"
        d.blockReason = nil
    end

    if d.sourceMod ~= "player" then
        store.dirty = true
    end
    return copyDemand(d), nil
end

function M.pause(store, demandId, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local d = store.byId[demandId]
    if not d then return nil, "demand_not_found" end
    if TERMINAL_STATUS[d.status] then return nil, "demand_terminal" end
    d.status = "paused"
    d.updatedAt = parseTimestamp(now)
    if d.sourceMod ~= "player" then
        store.dirty = true
    end
    return copyDemand(d), nil
end

function M.resume(store, demandId, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local d = store.byId[demandId]
    if not d then return nil, "demand_not_found" end
    if TERMINAL_STATUS[d.status] then return nil, "demand_terminal" end
    if d.status == "paused" then
        d.status = "pending"
        d.blockReason = nil
        d.updatedAt = parseTimestamp(now)
        if d.sourceMod ~= "player" then
            store.dirty = true
        end
    end
    return copyDemand(d), nil
end

function M.cancel(store, demandId, now)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local d = store.byId[demandId]
    if not d then return nil, "demand_not_found" end
    if TERMINAL_STATUS[d.status] then return nil, "demand_terminal" end
    d.status = "cancelled"
    d.reservedQty = 0
    d.blockReason = nil
    d.updatedAt = parseTimestamp(now)
    if d.sourceMod ~= "player" then
        store.dirty = true
    end
    return copyDemand(d), nil
end

function M.setBlockReason(store, demandId, diag, now)
    store = ensureStore(store)
    if not store then return nil end
    local d = store.byId[demandId]
    if not d or TERMINAL_STATUS[d.status] or d.status == "paused" then
        return nil
    end
    if diag == nil then
        d.blockReason = nil
        if d.status == "blocked" then
            d.status = "running"
        end
    elseif type(diag) == "table" then
        d.blockReason = copyBlockReason(diag)
        if HEALTHY_DIAG_CODES[diag.code] then
            d.status = "running"
        else
            d.status = "blocked"
        end
    end
    d.updatedAt = parseTimestamp(now)
    return copyDemand(d)
end

function M.getStatus(store, demandId)
    store = ensureStore(store)
    if not store then return nil end
    return copyDemand(store.byId[demandId])
end

function M.list(store, filter)
    store = ensureStore(store)
    if not store then return {} end
    filter = type(filter) == "table" and filter or {}
    local filterCamp = filter.deliveryCamp ~= nil and normalizeCampId(filter.deliveryCamp) or nil

    local matched = {}
    for _, d in pairs(store.byId) do
        if type(d) == "table" then
            local ok = true
            if filter.sourceMod ~= nil and d.sourceMod ~= filter.sourceMod then ok = false end
            if ok and filter.owner ~= nil and d.owner ~= filter.owner then ok = false end
            if ok and filter.status ~= nil and d.status ~= filter.status then ok = false end
            if ok and filter.itemId ~= nil and d.itemId ~= filter.itemId then ok = false end
            if ok and filterCamp ~= nil and d.deliveryCamp ~= filterCamp then ok = false end
            if ok and filter.externalOnly == true and d.sourceMod == "player" then ok = false end
            if ok and filter.activeOnly == true and not ACTIVE_STATUS[d.status] then ok = false end
            if ok then
                matched[#matched + 1] = d
            end
        end
    end

    table.sort(matched, compareDemands)
    local out = {}
    for i = 1, #matched do
        out[i] = copyDemand(matched[i])
    end
    return out
end

function M.expireDeadlines(store, now)
    store = ensureStore(store)
    if not store then return {} end
    now = parseTimestamp(now)

    local expired = {}
    for _, d in pairs(store.byId) do
        if type(d) == "table" and ACTIVE_STATUS[d.status]
            and d.deadlineAt ~= nil and now >= d.deadlineAt then
            d.status = "expired"
            d.blockReason = nil
            d.updatedAt = now
            if d.sourceMod ~= "player" then
                store.dirty = true
            end
            expired[#expired + 1] = d
        end
    end

    table.sort(expired, compareDemands)
    local out = {}
    for i = 1, #expired do
        out[i] = copyDemand(expired[i])
    end
    return out
end

local function clonePlayerGoal(g)
    local campId = normalizeCampId(g.campId)
    local goalId = g.id or makeGoalId(campId, g.itemId)
    local demandId = "plr:" .. goalId
    return {
        id = goalId,
        campId = campId,
        itemId = g.itemId,
        target = g.target,
        enabled = g.enabled ~= false,
        priority = g.priority or 0,
        hysteresisPct = g.hysteresisPct,
        baseStock = g.baseStock,
        batchCount = g.batchCount,
        completed = g.completed,
        demandIds = { demandId },
    }, goalId, demandId
end

function M.compilePlannerGoals(store, playerGoalList, snapshot, now)
    store = ensureStore(store)
    local compiled = {}
    local demandByGoalId = {}

    local hasActiveExternal = false
    if store then
        for _, d in pairs(store.byId) do
            if type(d) == "table" and d.sourceMod ~= "player" and ACTIVE_STATUS[d.status] then
                hasActiveExternal = true
                break
            end
        end
    end

    -- Backwards-compatible fast path: zero active external demands -> exact v0.8.0 solo-player behavior.
    if not hasActiveExternal then
        for _, g in ipairs(playerGoalList or {}) do
            if type(g) == "table" and g.itemId then
                local cloned, goalId, demandId = clonePlayerGoal(g)
                compiled[#compiled + 1] = cloned
                demandByGoalId[goalId] = { demandId }
            end
        end
        return compiled, demandByGoalId
    end

    local playerGoalById = {}
    for _, g in ipairs(playerGoalList or {}) do
        if type(g) == "table" and g.itemId then
            local campId = normalizeCampId(g.campId)
            local goalId = g.id or makeGoalId(campId, g.itemId)
            playerGoalById[goalId] = g
        end
    end

    local groups = {}
    local seenPlayerDemand = {}

    for _, d in pairs(store.byId) do
        if type(d) == "table" and ACTIVE_STATUS[d.status] then
            if d.sourceMod == "player" then
                seenPlayerDemand[d.demandId] = true
            end
            local campId = normalizeCampId(d.deliveryCamp)
            local goalId = makeGoalId(campId, d.itemId)
            local group = groups[goalId]
            if not group then
                group = {
                    goalId = goalId,
                    campId = campId,
                    itemId = d.itemId,
                    demands = {},
                }
                groups[goalId] = group
            end
            group.demands[#group.demands + 1] = d
        end
    end

    -- Also include any active playerGoalList entries not yet mirrored via syncFromPlayerGoals.
    for goalId, g in pairs(playerGoalById) do
        local plrDemandId = "plr:" .. goalId
        local alreadyInStore = store.byId[plrDemandId] ~= nil
        local isCompletedBatch = g.batchCount ~= nil and g.completed == true
        if not seenPlayerDemand[plrDemandId] and not alreadyInStore and g.enabled ~= false and not isCompletedBatch then
            local campId = normalizeCampId(g.campId)
            local group = groups[goalId]
            if not group then
                group = {
                    goalId = goalId,
                    campId = campId,
                    itemId = g.itemId,
                    demands = {},
                }
                groups[goalId] = group
            end
            local isBatch = g.batchCount ~= nil
            group.demands[#group.demands + 1] = {
                demandId = plrDemandId,
                sourceMod = "player",
                owner = "player",
                itemId = g.itemId,
                quantity = isBatch and g.batchCount or g.target,
                mode = isBatch and "batch" or "maintain",
                priority = g.priority or 0,
                deliveryCamp = campId,
                completedQty = 0,
                hysteresisPct = g.hysteresisPct or 0,
                baseStock = g.baseStock,
                status = "pending",
                deadlineAt = nil,
            }
        end
    end

    local groupKeys = {}
    for goalId in pairs(groups) do
        groupKeys[#groupKeys + 1] = goalId
    end
    table.sort(groupKeys)

    for i = 1, #groupKeys do
        local group = groups[groupKeys[i]]
        local demands = group.demands
        local pg = playerGoalById[group.goalId]

        -- Preserve standalone player goals cleanly when no external demand shares (camp, item).
        if #demands == 1 and demands[1].sourceMod == "player" and pg ~= nil then
            local cloned, goalId, demandId = clonePlayerGoal(pg)
            compiled[#compiled + 1] = cloned
            demandByGoalId[goalId] = { demandId }
        else
            local currentStock = campStock(snapshot, group.campId, group.itemId)
            local maintainFloor = 0
            local totalBatchRem = 0
            local hasBatch = false
            local hasExternal = false
            local maxPriority = -1
            local minDeadline = nil
            local minHyst = nil
            local demandIds = {}

            for j = 1, #demands do
                local d = demands[j]
                demandIds[#demandIds + 1] = d.demandId
                if d.sourceMod ~= "player" then
                    hasExternal = true
                end
                local p = d.priority or 0
                if j == 1 or p > maxPriority then
                    maxPriority = p
                end
                if d.deadlineAt ~= nil and (minDeadline == nil or d.deadlineAt < minDeadline) then
                    minDeadline = d.deadlineAt
                end
                if d.mode == "maintain" then
                    if d.quantity > maintainFloor then
                        maintainFloor = d.quantity
                    end
                    local h = d.hysteresisPct or 0
                    if minHyst == nil or h < minHyst then
                        minHyst = h
                    end
                else
                    hasBatch = true
                    local rem = math.max(0, (d.quantity or 0) - (d.completedQty or 0))
                    totalBatchRem = totalBatchRem + rem
                end
            end

            table.sort(demandIds)

            local target, batchCount, baseStock, completed
            if not hasBatch then
                target = maintainFloor
                batchCount = nil
                baseStock = nil
                completed = nil
            else
                target = math.max(maintainFloor, currentStock + totalBatchRem)
                batchCount = totalBatchRem > 0 and totalBatchRem or nil
                baseStock = batchCount and currentStock or nil
                completed = batchCount and false or nil
            end

            if target > 0 then
                compiled[#compiled + 1] = {
                    id = group.goalId,
                    campId = group.campId,
                    itemId = group.itemId,
                    target = target,
                    enabled = true,
                    priority = maxPriority,
                    hysteresisPct = minHyst or 0,
                    baseStock = baseStock,
                    batchCount = batchCount,
                    completed = completed,
                    deadlineAt = minDeadline,
                    demandIds = demandIds,
                    hasExternal = hasExternal or nil,
                }
                demandByGoalId[group.goalId] = demandIds
            end
        end
    end

    table.sort(compiled, function(a, b)
        if a.campId ~= b.campId then return a.campId < b.campId end
        return a.itemId < b.itemId
    end)

    return compiled, demandByGoalId
end

function M.allocateDelivery(store, itemId, campId, deltaDelivered, linkedDemandIds, now)
    store = ensureStore(store)
    if not store or type(itemId) ~= "string" or itemId == "" then
        return {}
    end
    local delta = tonumber(deltaDelivered)
    if not isFiniteNumber(delta) or delta <= 0 then
        return {}
    end
    local remaining = math.floor(delta)
    if remaining <= 0 then return {} end

    local normCamp = normalizeCampId(campId)
    now = parseTimestamp(now)

    local linkedSet = {}
    if type(linkedDemandIds) == "table" then
        for k, v in pairs(linkedDemandIds) do
            if type(v) == "string" then
                linkedSet[v] = true
            elseif v == true and type(k) == "string" then
                linkedSet[k] = true
            end
        end
    end

    local pass1, pass2 = {}, {}
    for _, d in pairs(store.byId) do
        if type(d) == "table"
            and d.mode == "batch"
            and ACTIVE_STATUS[d.status]
            and d.itemId == itemId
            and (d.deliveryCamp == normCamp or d.deliveryCamp == "*" or normCamp == "*")
            and (d.quantity - (d.completedQty or 0)) > 0 then
            if linkedSet[d.demandId] then
                pass1[#pass1 + 1] = d
            else
                pass2[#pass2 + 1] = d
            end
        end
    end

    table.sort(pass1, compareDemands)
    table.sort(pass2, compareDemands)

    local allocations = {}
    local function processPass(list)
        for i = 1, #list do
            if remaining <= 0 then break end
            local d = list[i]
            local need = math.max(0, d.quantity - (d.completedQty or 0))
            local grant = math.min(remaining, need)
            if grant > 0 then
                d.completedQty = (d.completedQty or 0) + grant
                remaining = remaining - grant
                d.updatedAt = now
                if d.completedQty >= d.quantity then
                    d.completedQty = d.quantity
                    d.status = "completed"
                    d.blockReason = nil
                elseif d.status == "pending" then
                    d.status = "running"
                end
                if d.sourceMod ~= "player" then
                    store.dirty = true
                end
                allocations[#allocations + 1] = {
                    demandId = d.demandId,
                    sourceMod = d.sourceMod,
                    owner = d.owner,
                    itemId = d.itemId,
                    campId = normCamp,
                    granted = grant,
                    completedQty = d.completedQty,
                    quantity = d.quantity,
                    completed = (d.status == "completed"),
                }
            end
        end
    end

    processPass(pass1)
    if remaining > 0 then
        processPass(pass2)
    end

    return allocations
end

return M
