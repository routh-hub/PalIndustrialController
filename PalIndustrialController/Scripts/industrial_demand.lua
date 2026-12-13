local M = {}

local util = require("industrial_util")
local json = require("industrial_json")

local okJournal, journal = pcall(require, "industrial_journal")
if not okJournal or type(journal) ~= "table" then journal = nil end

local okGoal, goalMod = pcall(require, "industrial_goal")
if not okGoal or type(goalMod) ~= "table" then goalMod = nil end

local HEADER_V1 = "PalIndustrialDemands\t1"
local HEADER = "PalIndustrialDemands\t2"
local CORRUPT_MSG = "需求配置文件损坏"
local MAX_QUANTITY = 1000000
local MAX_TS = 999999999999
local MAX_META_KEYS = 8
local RECEIPT_JSON = { maxBytes = 2 * 1024 * 1024 }
local EMPTY_META = "{}"

local VALID_MODE = { batch = true, maintain = true }
local VALID_STATUS = {
    pending = true, running = true, paused = true, blocked = true,
    completed = true, cancelled = true, expired = true,
}
local TERMINAL_STATUS = { completed = true, cancelled = true, expired = true }
local ACTIVE_STATUS = { pending = true, running = true, blocked = true }
local HEALTHY_DIAG_CODES = {
    ready = true, queue = true, delivery = true, prerequisite = true, covered = true,
}

local function replaceFile(path, lines, replaceFn)
    if type(replaceFn) == "function" then return replaceFn(path, lines) end
    if journal and type(journal.replace) == "function" then return journal.replace(path, lines) end
    return util.atomicReplace(path, #lines > 0 and (table.concat(lines, "\n") .. "\n") or "")
end

local function nowTs(now)
    local n = tonumber(now)
    return (util.isFiniteNumber(n) and n >= 0) and math.floor(n) or os.time()
end

local function makeGoalId(campId, itemId)
    if goalMod and type(goalMod.makeId) == "function" then return goalMod.makeId(campId, itemId) end
    return util.normalizeCampId(campId) .. ":" .. tostring(itemId)
end

local function playerDemandId(g)
    if goalMod and goalMod.playerDemandId then return goalMod.playerDemandId(g) end
    return "plr:" .. (g.id or makeGoalId(g.campId, g.itemId))
end

local function campStock(snapshot, campId, itemId)
    if type(snapshot) ~= "table" or not itemId then return 0 end
    local normCamp = util.normalizeCampId(campId)
    if normCamp ~= "*" or snapshot.stock ~= nil then return util.campStock(snapshot, normCamp, itemId) end
    local total = 0
    local src = type(snapshot.campById) == "table" and snapshot.campById or snapshot.camps
    if type(src) == "table" then
        for _, camp in pairs(src) do
            if type(camp) == "table" and type(camp.stock) == "table" then
                total = total + (camp.stock[itemId] or 0)
            end
        end
    end
    return total
end

local function isValidIdent(s, maxLen, pattern)
    return type(s) == "string" and #s > 0 and #s <= maxLen and s:match(pattern) ~= nil
end

local function isValidSafeStr(s, maxLen)
    return type(s) == "string" and #s > 0 and #s <= maxLen and not util.hasControlOrTab(s)
end

local function sanitizeMeta(rawMeta)
    if type(rawMeta) ~= "table" then return nil end
    local keys = {}
    for k, v in pairs(rawMeta) do
        local kt, vt = type(k), type(v)
        if (kt == "string" or (kt == "number" and util.isFiniteNumber(k)))
            and (vt == "string" or (vt == "number" and util.isFiniteNumber(v)) or vt == "boolean")
            and (kt ~= "string" or isValidSafeStr(k, 64)) then
            keys[#keys + 1] = k
        end
    end
    if #keys == 0 then return nil end
    table.sort(keys, function(a, b)
        if type(a) ~= type(b) then return type(a) < type(b) end
        return a < b
    end)
    local out = {}
    for i = 1, math.min(#keys, MAX_META_KEYS) do
        local k = keys[i]
        local v = rawMeta[k]
        if type(v) == "string" then
            v = v:gsub("[\r\n\t%z]", " ")
            if #v > 128 then v = v:sub(1, 128) end
        end
        out[k] = v
    end
    return out
end

local function metaList(meta)
    local rows = {}
    for k, v in pairs(meta or {}) do rows[#rows + 1] = { k, v } end
    table.sort(rows, function(a, b)
        if type(a[1]) ~= type(b[1]) then return type(a[1]) < type(b[1]) end
        return a[1] < b[1]
    end)
    return rows
end

local function decodeMeta(raw)
    if type(raw) ~= "table" or #raw > MAX_META_KEYS then return nil, false end
    local out = {}
    for i, row in pairs(raw) do
        if not util.parseStrictInt(i, 1, #raw) or type(row) ~= "table" or #row ~= 2 then return nil, false end
        local k, v = row[1], row[2]
        if not (isValidSafeStr(k, 64) or util.isFiniteNumber(k)) or out[k] ~= nil
            or not (type(v) == "string" or type(v) == "boolean" or util.isFiniteNumber(v)) then return nil, false end
        out[k] = v
    end
    return sanitizeMeta(out), true
end

local function encodeMeta(meta)
    return meta and json.encode(metaList(meta)) or EMPTY_META
end

local function copyBlockReason(diag)
    if type(diag) ~= "table" then return nil end
    return { code = diag.code, message = diag.message, item = diag.item, camp = diag.camp, station = diag.station }
end

local function copyDemand(d)
    if type(d) ~= "table" then return nil end
    local metaCopy
    if type(d.meta) == "table" then
        metaCopy = {}
        for k, v in pairs(d.meta) do metaCopy[k] = v end
    end
    return {
        demandId = d.demandId, sourceMod = d.sourceMod, owner = d.owner,
        itemId = d.itemId, quantity = d.quantity, mode = d.mode,
        priority = d.priority, deliveryCamp = d.deliveryCamp,
        completedQty = d.completedQty, reservedQty = d.reservedQty,
        hysteresisPct = d.hysteresisPct, baseStock = d.baseStock,
        status = d.status, createdAt = d.createdAt, updatedAt = d.updatedAt,
        deadlineAt = d.deadlineAt, blockReason = copyBlockReason(d.blockReason),
        idempotencyKey = d.idempotencyKey, meta = metaCopy,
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
    if type(store) ~= "table" or store.loadError then return nil end
    store.byId = type(store.byId) == "table" and store.byId or {}
    store.idempotency = type(store.idempotency) == "table" and store.idempotency or {}
    store.receipts = type(store.receipts) == "table" and store.receipts or {}
    if type(store.nextSeq) ~= "number" or store.nextSeq < 1 then store.nextSeq = 1 end
    if type(store.maxDemands) ~= "number" or store.maxDemands < 1 then store.maxDemands = 500 end
    return store
end

local function validReceiptId(id)
    return isValidSafeStr(id, 192) and id ~= "-"
end

local function copyAllocations(allocations)
    local out = {}
    for i, alloc in ipairs(allocations) do
        out[i] = {
            demandId = alloc.demandId, sourceMod = alloc.sourceMod, owner = alloc.owner,
            itemId = alloc.itemId, campId = alloc.campId, granted = alloc.granted,
            completedQty = alloc.completedQty, quantity = alloc.quantity, completed = alloc.completed,
        }
    end
    return out
end

local function decodeReceipt(raw)
    local receipt = json.decode(raw, RECEIPT_JSON)
    if type(receipt) ~= "table" or not isValidIdent(receipt.itemId, 96, "^[%w_%-]+$")
        or not isValidIdent(receipt.campId, 64, "^[%w_%-%*]+$")
        or not util.parseStrictInt(receipt.amount, 1, math.maxinteger)
        or type(receipt.linkedKey) ~= "string" or type(receipt.allocations) ~= "table" then return nil end
    local total, seen = 0, {}
    for i, a in pairs(receipt.allocations) do
        if not util.parseStrictInt(i, 1, #receipt.allocations) or type(a) ~= "table"
            or not isValidIdent(a.demandId, 256, "^[%w_%-%.:%*]+$") or seen[a.demandId]
            or not isValidIdent(a.sourceMod, 48, "^[%w_%-]+$") or not isValidSafeStr(a.owner, 64)
            or a.itemId ~= receipt.itemId or a.campId ~= receipt.campId
            or not util.parseStrictInt(a.quantity, 1, MAX_QUANTITY)
            or not util.parseStrictInt(a.completedQty, 1, a.quantity)
            or not util.parseStrictInt(a.granted, 1, a.completedQty)
            or a.completed ~= (a.completedQty == a.quantity) then return nil end
        total, seen[a.demandId] = total + a.granted, true
    end
    if total > receipt.amount then return nil end
    return receipt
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

-- Shared field validator used by submit (isUpdate=false) and update (isUpdate=true, base=demand).
local function validateDemandFields(fields, isUpdate, base)
    if type(fields) ~= "table" then
        return nil, isUpdate and "invalid_changes" or "invalid_request"
    end
    local out = {}
    local sourceMod = isUpdate and base.sourceMod or fields.sourceMod

    if not isUpdate then
        if not isValidIdent(sourceMod, 48, "^[%w_%-]+$") then return nil, "invalid_source_mod" end
        local owner = fields.owner == nil and sourceMod or fields.owner
        if not isValidSafeStr(owner, 64) then return nil, "invalid_owner" end
        if not isValidIdent(fields.itemId, 96, "^[%w_%-]+$") then return nil, "invalid_item_id" end
        local mode = fields.mode == nil and "batch" or fields.mode
        if not VALID_MODE[mode] then return nil, "invalid_mode" end
        local idem
        if fields.idempotencyKey ~= nil and fields.idempotencyKey ~= "" then
            if not isValidSafeStr(fields.idempotencyKey, 128) or fields.idempotencyKey == "-" then
                return nil, "invalid_idempotency_key"
            end
            idem = fields.idempotencyKey
        end
        out.sourceMod, out.owner, out.itemId, out.mode, out.idempotencyKey = sourceMod, owner, fields.itemId, mode, idem
    end

    if not isUpdate or fields.quantity ~= nil then
        local qty = util.parseStrictInt(fields.quantity, 1, MAX_QUANTITY)
        if not qty then return nil, "invalid_quantity" end
        if isUpdate and base.mode == "batch" and qty < (base.completedQty or 0) then
            return nil, "quantity_below_completed"
        end
        out.quantity = qty
    else
        out.quantity = base.quantity
    end

    if not isUpdate or fields.priority ~= nil then
        local prio = (not isUpdate and fields.priority == nil) and 0 or util.parseStrictInt(fields.priority, -1, 2)
        if prio == nil then return nil, "invalid_priority" end
        if sourceMod ~= "player" and prio > 1 and fields.allowCritical ~= true then prio = 1 end
        out.priority = prio
    else
        out.priority = base.priority
    end

    if not isUpdate or fields.deliveryCamp ~= nil then
        local camp = util.normalizeCampId(fields.deliveryCamp)
        if not isValidIdent(camp, 64, "^[%w_%-%*]+$") then return nil, "invalid_delivery_camp" end
        out.deliveryCamp = camp
    else
        out.deliveryCamp = base.deliveryCamp
    end

    if isUpdate and fields.deadlineAt == false then
        out.deadlineAt = nil
    elseif fields.deadlineAt ~= nil then
        local dl = util.parseStrictInt(fields.deadlineAt, 1, MAX_TS)
        if not dl then return nil, "invalid_deadline" end
        out.deadlineAt = dl
    else
        out.deadlineAt = isUpdate and base.deadlineAt or nil
    end

    if not isUpdate or fields.hysteresisPct ~= nil then
        local hyst = (not isUpdate and fields.hysteresisPct == nil) and 10 or util.parseStrictInt(fields.hysteresisPct, 0, 50)
        if hyst == nil then return nil, "invalid_hysteresis" end
        out.hysteresisPct = hyst
    else
        out.hysteresisPct = base.hysteresisPct
    end

    if isUpdate then
        if fields.reservedQty ~= nil then
            local res = util.parseStrictInt(fields.reservedQty, 0, MAX_QUANTITY)
            if res == nil then return nil, "invalid_reserved_qty" end
            out.reservedQty = res
        else
            out.reservedQty = base.reservedQty
        end
    end
    return out, nil
end

local function originalRequest(v, meta)
    return {
        itemId = v.itemId, owner = v.owner, mode = v.mode, quantity = v.quantity,
        priority = v.priority, deliveryCamp = v.deliveryCamp, deadlineAt = v.deadlineAt or false,
        hysteresisPct = v.hysteresisPct, meta = meta,
    }
end

local function matchesRequest(existing, submitted, raw)
    local original = existing.requestSpec
    if not original then
        -- v1 retained the current demand, so only its immutable creation fields can be compared.
        return existing.itemId == submitted.itemId and (raw.owner == nil or existing.owner == submitted.owner)
            and (raw.mode == nil or existing.mode == submitted.mode)
    end
    if original.itemId ~= submitted.itemId or original.quantity ~= submitted.quantity then return false end
    for _, field in ipairs({ "owner", "mode", "priority", "deliveryCamp", "deadlineAt", "hysteresisPct", "meta" }) do
        if raw[field] ~= nil and original[field] ~= submitted[field] then return false end
    end
    return true
end

local function mutateDemand(store, demandId, now, fn)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    local d = store.byId[demandId]
    if not d then return nil, "demand_not_found" end
    if TERMINAL_STATUS[d.status] then return nil, "demand_terminal" end
    local ts = nowTs(now)
    local changed, err = fn(d, ts)
    if err then return nil, err end
    if changed ~= false then
        d.updatedAt = ts
        if d.sourceMod ~= "player" then store.dirty = true end
    end
    return copyDemand(d), nil
end

function M.newStore(opts)
    opts = type(opts) == "table" and opts or {}
    return {
        byId = {}, idempotency = {}, receipts = {}, nextSeq = 1, dirty = false,
        maxDemands = util.parseStrictInt(opts.maxDemands, 1, 100000) or 500,
    }
end

local function decodeLedger(lines)
    local store = M.newStore()
    local v2, last = lines[1] == HEADER, #lines
    if v2 then
        if lines[last] ~= ("END\t" .. (last - 2)) then return nil end
        last = last - 1
    elseif lines[1] ~= HEADER_V1 then return nil end

    -- At most one decoded immutable fingerprint is reused. Row identity is
    -- still checked against its own columns even when the bytes repeat.
    local previousSpecRaw, previousSpec
    for i = 2, last do
        local line = lines[i]
        local cols = util.splitTabs(line)
        if v2 and #cols == 3 and cols[1] == "DELIVERY" then
            local id, receipt = cols[2], decodeReceipt(cols[3])
            if not validReceiptId(id) or store.receipts[id] or not receipt then return nil end
            store.receipts[id] = receipt
        elseif v2 or line ~= "" then
            if #cols ~= (v2 and 18 or 15) then return nil end
            local demandId, sourceMod, owner, itemId = cols[1], cols[2], cols[3], cols[4]
            local quantity = util.parseStrictInt(cols[5], 1, MAX_QUANTITY)
            local mode, priority, deliveryCamp = cols[6], util.parseStrictInt(cols[7], -1, 2), cols[8]
            local completedQty = util.parseStrictInt(cols[9], 0, MAX_QUANTITY)
            local reservedQty = util.parseStrictInt(cols[10], 0, MAX_QUANTITY)
            local hysteresisPct = util.parseStrictInt(cols[11], 0, 50)
            local st = cols[12]
            local createdAt = util.parseStrictInt(cols[13], 0, MAX_TS)
            local deadlineRaw = util.parseStrictInt(cols[14], 0, MAX_TS)
            local idemRaw = cols[15]
            local updatedAt = not v2 and createdAt or util.parseStrictInt(cols[16], 0, MAX_TS)
            local meta, metaOk, requestSpec
            if v2 then
                if cols[17] == EMPTY_META then metaOk = true
                else meta, metaOk = decodeMeta(json.decode(cols[17])) end
                local rawSpec = cols[18]
                if rawSpec ~= "-" then
                    if rawSpec == previousSpecRaw then
                        requestSpec = previousSpec
                    else
                        requestSpec = json.decode(rawSpec)
                        if type(requestSpec) ~= "table"
                            or not util.parseStrictInt(requestSpec.quantity, 1, MAX_QUANTITY)
                            or not util.parseStrictInt(requestSpec.priority, -1, 2)
                            or not isValidIdent(requestSpec.deliveryCamp, 64, "^[%w_%-%*]+$")
                            or (requestSpec.deadlineAt ~= false and not util.parseStrictInt(requestSpec.deadlineAt, 1, MAX_TS))
                            or not util.parseStrictInt(requestSpec.hysteresisPct, 0, 50)
                            or (requestSpec.meta ~= EMPTY_META and not select(2, decodeMeta(json.decode(requestSpec.meta)))) then
                            return nil
                        end
                        previousSpecRaw, previousSpec = rawSpec, requestSpec
                    end
                    if idemRaw == "-" or requestSpec.itemId ~= itemId or requestSpec.owner ~= owner
                        or requestSpec.mode ~= mode then return nil end
                end
            else metaOk = true end

            local valid = isValidIdent(demandId, 128, "^[%w_%-%.:]+$") and store.byId[demandId] == nil
                and isValidIdent(sourceMod, 48, "^[%w_%-]+$") and isValidSafeStr(owner, 64)
                and isValidIdent(itemId, 96, "^[%w_%-]+$") and quantity ~= nil
                and VALID_MODE[mode] == true and priority ~= nil
                and isValidIdent(deliveryCamp, 64, "^[%w_%-%*]+$")
                and completedQty ~= nil and reservedQty ~= nil and hysteresisPct ~= nil
                and VALID_STATUS[st] == true and createdAt ~= nil and deadlineRaw ~= nil
                and isValidSafeStr(idemRaw, 128) and updatedAt ~= nil and metaOk
                and (mode ~= "batch" or completedQty <= quantity)
            if not valid then return nil end

            local idempotencyKey = idemRaw ~= "-" and idemRaw or nil
            local idemIndex = idempotencyKey and (sourceMod .. "|" .. idempotencyKey)
            if idemIndex and store.idempotency[idemIndex] then return nil end
            store.byId[demandId] = {
                demandId = demandId, sourceMod = sourceMod, owner = owner, itemId = itemId,
                quantity = quantity, mode = mode, priority = priority,
                deliveryCamp = util.normalizeCampId(deliveryCamp),
                completedQty = completedQty, reservedQty = reservedQty, hysteresisPct = hysteresisPct,
                baseStock = nil, status = st, createdAt = createdAt, updatedAt = updatedAt,
                deadlineAt = deadlineRaw > 0 and deadlineRaw or nil,
                blockReason = nil, idempotencyKey = idempotencyKey, meta = meta, requestSpec = requestSpec,
                metaRaw = v2 and cols[17] or nil, requestSpecRaw = requestSpec and cols[18] or nil,
            }
            -- Terminal rows preserve idempotency receipts and the sequence used to issue new IDs.
            local seqNum = tonumber(demandId:match("^dem_(%d+)_"))
            if seqNum and seqNum >= store.nextSeq then store.nextSeq = seqNum + 1 end
            if idemIndex then store.idempotency[idemIndex] = demandId end
        end
    end

    store.dirty = false
    return store, nil
end

function M.read(path)
    return util.loadLedger(path, M.newStore, decodeLedger, CORRUPT_MSG)
end

function M.write(path, store, replaceFn)
    store = ensureStore(store)
    if not store then return nil, "invalid_store" end
    if type(path) ~= "string" or path == "" then return nil, "invalid_path" end

    local externals = {}
    for _, d in pairs(store.byId) do
        if type(d) == "table" and d.sourceMod ~= "player" then externals[#externals + 1] = d end
    end
    table.sort(externals, function(a, b) return tostring(a.demandId or "") < tostring(b.demandId or "") end)

    local lines = { HEADER }
    for i = 1, #externals do
        local d = externals[i]
        local owner = (type(d.owner) == "string" and d.owner ~= "") and d.owner or d.sourceMod
        local camp = util.normalizeCampId(d.deliveryCamp)
        local idem = (type(d.idempotencyKey) == "string" and d.idempotencyKey ~= "") and d.idempotencyKey or "-"
        if util.hasControlOrTab(d.demandId) or not isValidIdent(d.sourceMod, 48, "^[%w_%-]+$")
            or util.hasControlOrTab(owner) or not isValidIdent(d.itemId, 96, "^[%w_%-]+$")
            or not camp:match("^[%w_%-%*]+$") or util.hasControlOrTab(idem) then
            return nil, "invalid_demand_record"
        end
        local meta = d.metaRaw or encodeMeta(d.meta)
        local requestSpec = d.requestSpecRaw or "-"
        lines[#lines + 1] = table.concat({
            d.demandId, d.sourceMod, owner, d.itemId,
            tostring(util.clampInt(d.quantity, 1, MAX_QUANTITY, 1)),
            VALID_MODE[d.mode] and d.mode or "batch",
            tostring(util.clampInt(d.priority, -1, 2, 0)), camp,
            tostring(util.clampInt(d.completedQty, 0, MAX_QUANTITY, 0)),
            tostring(util.clampInt(d.reservedQty, 0, MAX_QUANTITY, 0)),
            tostring(util.clampInt(d.hysteresisPct, 0, 50, 10)),
            VALID_STATUS[d.status] and d.status or "pending",
            tostring(util.clampInt(d.createdAt, 0, MAX_TS, 0)),
            tostring(d.deadlineAt and util.clampInt(d.deadlineAt, 1, MAX_TS, 0) or 0), idem,
            tostring(util.clampInt(d.updatedAt, 0, MAX_TS, d.createdAt or 0)), meta, requestSpec,
        }, "\t")
    end
    for _, id in ipairs(util.sortedKeys(store.receipts)) do
        local encoded = json.encode(store.receipts[id], RECEIPT_JSON)
        if not validReceiptId(id) or not encoded then return nil, "invalid_delivery_receipt" end
        lines[#lines + 1] = table.concat({ "DELIVERY", id, encoded }, "\t")
    end
    lines[#lines + 1] = "END\t" .. (#lines - 1)

    local ok, err = replaceFile(path, lines, replaceFn)
    if ok then store.dirty = false end
    return ok, err
end

function M.syncFromPlayerGoals(store, goalList, snapshot, now)
    store = ensureStore(store)
    if not store then return false end
    now = nowTs(now)

    local seen, changed = {}, false
    for _, g in ipairs(goalList or {}) do
        if type(g) == "table" and type(g.itemId) == "string" and g.itemId ~= "" then
            local campId = util.normalizeCampId(g.campId)
            local demandId = playerDemandId(g)
            seen[demandId] = true

            local existing = store.byId[demandId]
            local isBatch = g.batchCount ~= nil
            local mode = isBatch and "batch" or "maintain"
            local quantity = util.clampInt(isBatch and g.batchCount or g.target, 1, MAX_QUANTITY, 1)
            local baseStock = isBatch and util.clampInt(g.baseStock or 0, 0, MAX_QUANTITY, 0) or nil
            local priority = util.clampInt(g.priority or 0, -1, 2, 0)
            local hyst = util.clampInt(g.hysteresisPct or 0, 0, 50, 0)
            local completedQty = 0
            if isBatch then
                if g.completed == true then completedQty = quantity
                else
                    completedQty = util.clampInt(g.deliveredQty or 0, 0, quantity, 0)
                    if existing and existing.mode == "batch" and existing.baseStock == baseStock
                        and (g.batchId or existing.status ~= "completed") then
                        completedQty = math.max(completedQty, util.clampInt(existing.completedQty, 0, quantity, 0))
                    end
                end
            end
            local status = g.enabled == false and "paused"
                or (isBatch and g.completed == true and "completed")
                or (existing and ACTIVE_STATUS[existing.status] and existing.status)
                or "pending"

            if not existing then
                store.byId[demandId] = {
                    demandId = demandId, sourceMod = "player", owner = "player",
                    itemId = g.itemId, quantity = quantity, mode = mode, priority = priority,
                    deliveryCamp = campId, completedQty = completedQty, reservedQty = 0,
                    hysteresisPct = hyst, baseStock = baseStock, status = status, batchId = g.batchId,
                    createdAt = now, updatedAt = now, deadlineAt = nil,
                    blockReason = nil, idempotencyKey = nil, meta = nil,
                }
                changed = true
            elseif existing.itemId ~= g.itemId or existing.quantity ~= quantity or existing.mode ~= mode
                or existing.priority ~= priority or existing.deliveryCamp ~= campId
                or existing.completedQty ~= completedQty or existing.hysteresisPct ~= hyst
                or existing.baseStock ~= baseStock or existing.status ~= status or existing.batchId ~= g.batchId then
                existing.itemId, existing.quantity, existing.mode = g.itemId, quantity, mode
                existing.priority, existing.deliveryCamp = priority, campId
                existing.completedQty, existing.hysteresisPct = completedQty, hyst
                existing.baseStock, existing.status, existing.updatedAt = baseStock, status, now
                existing.batchId = g.batchId
                changed = true
            end
        end
    end

    local toRemove = {}
    for id in pairs(store.byId) do
        if type(id) == "string" and id:sub(1, 4) == "plr:" and not seen[id] then
            toRemove[#toRemove + 1] = id
        end
    end
    for i = 1, #toRemove do store.byId[toRemove[i]] = nil; changed = true end
    return changed
end

function M.submit(store, req, now)
    store = ensureStore(store)
    if not store then return nil, false, "invalid_store" end
    local v, err = validateDemandFields(req, false, nil)
    if not v then return nil, false, err end
    local meta = sanitizeMeta(req.meta)
    local metaRaw = encodeMeta(meta)
    local spec = v.idempotencyKey and originalRequest(v, metaRaw)

    if v.idempotencyKey then
        local existingId = store.idempotency[v.sourceMod .. "|" .. v.idempotencyKey]
        if existingId and store.byId[existingId] then
            if not matchesRequest(store.byId[existingId], spec, req) then return nil, false, "idempotency_conflict" end
            return copyDemand(store.byId[existingId]), true, nil
        end
    end
    if v.sourceMod ~= "player" and countLiveExternalDemands(store) >= store.maxDemands then
        return nil, false, "max_demands_exceeded"
    end

    now = nowTs(now)
    local seq = store.nextSeq
    local demandId = "dem_" .. seq .. "_" .. v.sourceMod
    while store.byId[demandId] do seq = seq + 1; demandId = "dem_" .. seq .. "_" .. v.sourceMod end
    store.nextSeq = seq + 1

    local rec = {
        demandId = demandId, sourceMod = v.sourceMod, owner = v.owner, itemId = v.itemId,
        quantity = v.quantity, mode = v.mode, priority = v.priority, deliveryCamp = v.deliveryCamp,
        completedQty = 0, reservedQty = 0, hysteresisPct = v.hysteresisPct, baseStock = nil,
        status = "pending", createdAt = now, updatedAt = now, deadlineAt = v.deadlineAt,
        blockReason = nil, idempotencyKey = v.idempotencyKey, meta = meta, requestSpec = spec,
        metaRaw = metaRaw, requestSpecRaw = spec and assert(json.encode(spec)),
    }
    store.byId[demandId] = rec
    if v.idempotencyKey then store.idempotency[v.sourceMod .. "|" .. v.idempotencyKey] = demandId end
    if v.sourceMod ~= "player" then store.dirty = true end
    return copyDemand(rec), false, nil
end

function M.update(store, demandId, changes, now)
    return mutateDemand(store, demandId, now, function(d)
        local v, err = validateDemandFields(changes, true, d)
        if not v then return false, err end
        if d.mode == "batch" and (d.completedQty or 0) > 0 and v.deliveryCamp ~= d.deliveryCamp then
            return false, "delivery_camp_has_progress"
        end
        d.quantity, d.priority, d.deliveryCamp = v.quantity, v.priority, v.deliveryCamp
        d.deadlineAt, d.hysteresisPct, d.reservedQty = v.deadlineAt, v.hysteresisPct, v.reservedQty
        if changes.meta ~= nil then
            d.meta = sanitizeMeta(changes.meta)
            d.metaRaw = encodeMeta(d.meta)
        end
        if d.mode == "batch" and (d.completedQty or 0) >= d.quantity then
            d.completedQty, d.reservedQty, d.status, d.blockReason = d.quantity, 0, "completed", nil
        end
        return true, nil
    end)
end

function M.pause(store, demandId, now)
    return mutateDemand(store, demandId, now, function(d) d.status = "paused"; return true, nil end)
end

function M.resume(store, demandId, now)
    return mutateDemand(store, demandId, now, function(d)
        if d.status ~= "paused" then return false, nil end
        d.status, d.blockReason = "pending", nil
        return true, nil
    end)
end

function M.cancel(store, demandId, now)
    return mutateDemand(store, demandId, now, function(d)
        d.status, d.reservedQty, d.blockReason = "cancelled", 0, nil
        return true, nil
    end)
end

function M.setBlockReason(store, demandId, diag, now)
    store = ensureStore(store)
    if not store then return nil end
    local d = store.byId[demandId]
    if not d or TERMINAL_STATUS[d.status] or d.status == "paused" then return nil end
    if diag == nil then
        d.blockReason = nil
        if d.status == "blocked" then d.status = "running" end
    elseif type(diag) == "table" then
        d.blockReason = copyBlockReason(diag)
        d.status = HEALTHY_DIAG_CODES[diag.code] and "running" or "blocked"
    end
    d.updatedAt = nowTs(now)
    return copyDemand(d)
end

function M.getStatus(store, demandId)
    store = ensureStore(store)
    return store and copyDemand(store.byId[demandId]) or nil
end

function M.list(store, filter)
    store = ensureStore(store)
    if not store then return {} end
    filter = type(filter) == "table" and filter or {}
    local filterCamp = filter.deliveryCamp ~= nil and util.normalizeCampId(filter.deliveryCamp) or nil
    local matched = {}
    for _, d in pairs(store.byId) do
        if type(d) == "table"
            and (filter.sourceMod == nil or d.sourceMod == filter.sourceMod)
            and (filter.owner == nil or d.owner == filter.owner)
            and (filter.status == nil or d.status == filter.status)
            and (filter.itemId == nil or d.itemId == filter.itemId)
            and (filterCamp == nil or d.deliveryCamp == filterCamp)
            and (filter.externalOnly ~= true or d.sourceMod ~= "player")
            and (filter.activeOnly ~= true or ACTIVE_STATUS[d.status]) then
            matched[#matched + 1] = d
        end
    end
    table.sort(matched, compareDemands)
    local out = {}
    for i = 1, #matched do out[i] = copyDemand(matched[i]) end
    return out
end

-- Freeze only direct final batches that may be filled by this native move.
function M.collectableBatchIds(store, itemId, campId, quantity, now, covered)
    local room = util.parseStrictInt(quantity, 1, MAX_QUANTITY)
    if not room then return {} end
    local camp, ids = util.normalizeCampId(campId), {}
    now = nowTs(now)
    for _, d in ipairs(M.list(store, { itemId = itemId, activeOnly = true })) do
        local remaining = d.quantity - (d.completedQty or 0)
        if d.mode == "batch" and remaining > 0 and not (covered and covered[d.demandId])
            and (d.deliveryCamp == camp or d.deliveryCamp == "*")
            and (d.deadlineAt == nil or now < d.deadlineAt) then
            ids[#ids + 1] = d.demandId
            room = room - remaining
            if room <= 0 then break end
        end
    end
    return ids
end

function M.expireDeadlines(store, now, pendingDemandIds)
    store = ensureStore(store)
    if not store then return {} end
    now = nowTs(now)
    local expired = {}
    local pending = type(pendingDemandIds) == "table" and pendingDemandIds or nil
    for id, d in pairs(store.byId) do
        -- Settle a verified pre-deadline receipt before expiring its demand.
        if not (pending and pending[id] == true) and type(d) == "table"
            and not TERMINAL_STATUS[d.status] and d.deadlineAt ~= nil and now >= d.deadlineAt then
            d.status, d.reservedQty, d.blockReason, d.updatedAt = "expired", 0, nil, now
            if d.sourceMod ~= "player" then store.dirty = true end
            expired[#expired + 1] = d
        end
    end
    table.sort(expired, compareDemands)
    local out = {}
    for i = 1, #expired do out[i] = copyDemand(expired[i]) end
    return out
end

local function clonePlayerGoal(g, snapshot)
    local campId = util.normalizeCampId(g.campId)
    local goalId = g.id or makeGoalId(campId, g.itemId)
    local demandId = playerDemandId(g)
    local target = g.target
    if g.batchId and g.batchCount then
        -- Use verified deliveries, not a consumable stock baseline, for the
        -- remaining amount. The planner subtracts current stock and pending.
        target = campStock(snapshot, campId, g.itemId) + math.max(0, g.batchCount - (g.deliveredQty or 0))
    end
    return {
        id = goalId, campId = campId, itemId = g.itemId, target = target,
        enabled = g.enabled ~= false, priority = g.priority or 0,
        hysteresisPct = g.hysteresisPct, baseStock = g.baseStock,
        batchCount = g.batchCount, completed = g.completed, demandIds = { demandId },
    }, goalId, demandId
end

local function addGroupDemand(groups, goalId, campId, itemId, d)
    local group = groups[goalId]
    if not group then
        group = { goalId = goalId, campId = campId, itemId = itemId, demands = {} }
        groups[goalId] = group
    end
    group.demands[#group.demands + 1] = d
end

function M.compilePlannerGoals(store, playerGoalList, snapshot, now)
    store = ensureStore(store)
    local compiled, demandByGoalId = {}, {}
    local groups, seenPlayerDemand, hasActiveExternal = {}, {}, false
    now = nowTs(now)

    -- Single pass over store.byId: detect active externals and group active demands simultaneously.
    if store then
        for _, d in pairs(store.byId) do
            if type(d) == "table" and ACTIVE_STATUS[d.status] and (d.deadlineAt == nil or now < d.deadlineAt) then
                if d.sourceMod == "player" then seenPlayerDemand[d.demandId] = true
                else hasActiveExternal = true end
                local campId = util.normalizeCampId(d.deliveryCamp)
                addGroupDemand(groups, makeGoalId(campId, d.itemId), campId, d.itemId, d)
            end
        end
    end

    -- Backwards-compatible fast path: zero active external demands -> exact v0.8.0 solo-player behavior.
    if not hasActiveExternal then
        for _, g in ipairs(playerGoalList or {}) do
            if type(g) == "table" and g.itemId then
                local cloned, goalId, demandId = clonePlayerGoal(g, snapshot)
                compiled[#compiled + 1] = cloned
                demandByGoalId[goalId] = { demandId }
            end
        end
        return compiled, demandByGoalId
    end

    local playerGoalById = {}
    for _, g in ipairs(playerGoalList or {}) do
        if type(g) == "table" and g.itemId then
            local campId = util.normalizeCampId(g.campId)
            local goalId = g.id or makeGoalId(campId, g.itemId)
            playerGoalById[goalId] = g
            local plrDemandId = playerDemandId(g)
            if not seenPlayerDemand[plrDemandId] and store.byId[plrDemandId] == nil
                and g.enabled ~= false and not (g.batchCount ~= nil and g.completed == true) then
                local isBatch = g.batchCount ~= nil
                addGroupDemand(groups, goalId, campId, g.itemId, {
                    demandId = plrDemandId, sourceMod = "player", owner = "player",
                    itemId = g.itemId, quantity = isBatch and g.batchCount or g.target,
                    mode = isBatch and "batch" or "maintain", priority = g.priority or 0,
                    deliveryCamp = campId, completedQty = g.deliveredQty or 0, hysteresisPct = g.hysteresisPct or 0,
                    baseStock = g.baseStock, status = "pending", deadlineAt = nil,
                })
            end
        end
    end

    for goalId, group in pairs(groups) do
        local demands, pg = group.demands, playerGoalById[goalId]
        if #demands == 1 and demands[1].sourceMod == "player" and pg ~= nil then
            local cloned, gId, demandId = clonePlayerGoal(pg, snapshot)
            compiled[#compiled + 1] = cloned
            demandByGoalId[gId] = { demandId }
        else
            local currentStock = campStock(snapshot, group.campId, group.itemId)
            local maintainFloor, totalBatchRem, hasBatch, hasExternal = 0, 0, false, false
            local maxPriority, minDeadline, minHyst, demandIds = -1, nil, nil, {}

            for j = 1, #demands do
                local d = demands[j]
                demandIds[j] = d.demandId
                if d.sourceMod ~= "player" then hasExternal = true end
                local p = d.priority or 0
                if j == 1 or p > maxPriority then maxPriority = p end
                if d.deadlineAt ~= nil and (minDeadline == nil or d.deadlineAt < minDeadline) then
                    minDeadline = d.deadlineAt
                end
                if d.mode == "maintain" then
                    if d.quantity > maintainFloor then maintainFloor = d.quantity end
                    local h = d.hysteresisPct or 0
                    if minHyst == nil or h < minHyst then minHyst = h end
                else
                    hasBatch = true
                    totalBatchRem = totalBatchRem + math.max(0, (d.quantity or 0) - (d.completedQty or 0))
                end
            end
            table.sort(demandIds)

            local target = hasBatch and math.max(maintainFloor, currentStock + totalBatchRem) or maintainFloor
            if target > 0 then
                local hasRem = hasBatch and totalBatchRem > 0
                compiled[#compiled + 1] = {
                    id = goalId, campId = group.campId, itemId = group.itemId,
                    target = target, enabled = true, priority = maxPriority,
                    hysteresisPct = minHyst or 0,
                    baseStock = hasRem and currentStock or nil,
                    batchCount = hasRem and totalBatchRem or nil,
                    completed = hasRem and false or nil,
                    deadlineAt = minDeadline, demandIds = demandIds,
                    hasExternal = hasExternal or nil,
                }
                demandByGoalId[goalId] = demandIds
            end
        end
    end

    table.sort(compiled, function(a, b)
        if a.campId ~= b.campId then return a.campId < b.campId end
        if a.itemId ~= b.itemId then return a.itemId < b.itemId end
        return tostring(a.id or "") < tostring(b.id or "")
    end)
    return compiled, demandByGoalId
end

function M.allocateDelivery(store, itemId, campId, deltaDelivered, linkedDemandIds, now, receiptId, allowPausedLinked)
    store = ensureStore(store)
    if not store then return nil, false, "invalid_store" end
    local remaining = util.parseStrictInt(deltaDelivered, 1, math.maxinteger)
    if not remaining or not isValidIdent(itemId, 96, "^[%w_%-]+$") then return {} end

    local normCamp = util.normalizeCampId(campId)
    now = nowTs(now)

    local linkedSet = {}
    if type(linkedDemandIds) == "table" then
        for k, v in pairs(linkedDemandIds) do
            if type(v) == "string" then linkedSet[v] = true
            elseif v == true and type(k) == "string" then linkedSet[k] = true end
        end
    end
    local linkedKey
    if receiptId then
        if not validReceiptId(receiptId) then return nil, false, "invalid_receipt_id" end
        linkedKey = linkedDemandIds == nil and "*" or table.concat(util.sortedKeys(linkedSet), ",")
        local receipt = store.receipts[receiptId]
        if receipt then
            if receipt.itemId ~= itemId or receipt.campId ~= normCamp or receipt.amount ~= remaining
                or receipt.linkedKey ~= linkedKey then return nil, false, "receipt_conflict" end
            return copyAllocations(receipt.allocations), true, nil
        end
    end

    -- A pause stops planning, not settlement of verified work already in flight.
    local settlePaused = allowPausedLinked == true and receiptId
    local eligible = {}
    for _, d in pairs(store.byId) do
        if type(d) == "table" and d.mode == "batch"
            and (ACTIVE_STATUS[d.status] or (settlePaused and d.status == "paused"
                and (d.sourceMod ~= "player" or d.batchId ~= nil) and linkedSet[d.demandId]))
            and d.itemId == itemId
            and (d.deliveryCamp == normCamp or d.deliveryCamp == "*" or (normCamp == "*" and not receiptId))
            and (d.deadlineAt == nil or now < d.deadlineAt)
            and (linkedDemandIds == nil or linkedSet[d.demandId])
            and (d.quantity - (d.completedQty or 0)) > 0 then
            eligible[#eligible + 1] = d
        end
    end
    table.sort(eligible, compareDemands)

    local allocations = {}
    for _, d in ipairs(eligible) do
        if remaining <= 0 then break end
        local grant = math.min(remaining, d.quantity - (d.completedQty or 0))
        d.completedQty, remaining, d.updatedAt = (d.completedQty or 0) + grant, remaining - grant, now
        if d.completedQty >= d.quantity then
            d.completedQty, d.reservedQty, d.status, d.blockReason = d.quantity, 0, "completed", nil
        elseif d.status == "pending" then
            d.status = "running"
        end
        if d.sourceMod ~= "player" then store.dirty = true end
        allocations[#allocations + 1] = {
            demandId = d.demandId, sourceMod = d.sourceMod, owner = d.owner,
            itemId = d.itemId, campId = normCamp, granted = grant,
            completedQty = d.completedQty, quantity = d.quantity, completed = (d.status == "completed"),
        }
    end
    if receiptId then
        store.receipts[receiptId] = {
            itemId = itemId, campId = normCamp, amount = tonumber(deltaDelivered),
            linkedKey = linkedKey, allocations = copyAllocations(allocations),
        }
        store.dirty = true
    end

    return allocations, false, nil
end

-- The caller may remove a receipt once the authoritative journal no longer references it.
function M.forgetReceipt(store, receiptId)
    store = ensureStore(store)
    if store and store.receipts[receiptId] then store.receipts[receiptId], store.dirty = nil, true end
end

return M
