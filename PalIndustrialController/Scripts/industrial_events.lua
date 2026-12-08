-- Pure Lua 5.4 EventBus & ModRef shared-variable ring publisher for PalIndustrialController.
-- Zero coroutines, zero external libraries, zero global mutations.
-- All values passed to ModRef:SetSharedVariable are strictly primitives (string/number/boolean/nil).

local json = require("industrial_json")

local M = {}

M.TOPICS = {
    DEMAND_CREATED = "demand.created",
    DEMAND_UPDATED = "demand.updated",
    DEMAND_PROGRESS = "demand.progress",
    DEMAND_BLOCKED = "demand.blocked",
    DEMAND_COMPLETED = "demand.completed",
    DEMAND_CANCELLED = "demand.cancelled",
    DEMAND_EXPIRED = "demand.expired",

    ORDER_STARTED = "order.started",
    ORDER_DELIVERED = "order.delivered",
    ORDER_MANUAL_REVIEW = "order.manual_review",

    TRANSFER_COMPLETED = "transfer.completed",
    TRANSFER_FAILED = "transfer.failed",

    RESERVATION_CREATED = "reservation.created",
    RESERVATION_COMMITTED = "reservation.committed",
    RESERVATION_RELEASED = "reservation.released",
    RESERVATION_PREEMPTED = "reservation.preempted",
    RESERVATION_CONFLICT = "reservation.conflict",
    RESERVATION_EXPIRED = "reservation.expired",

    CONFLICT_EXTERNAL_ORDER = "conflict.external_order",
    FACILITY_UNAVAILABLE = "facility.unavailable",
    SYSTEM_SESSION_READY = "system.session_ready",
    SYSTEM_WORLD_UNLOADING = "system.world_unloading",
    SYSTEM_SERVICE_UNAVAILABLE = "system.service_unavailable",
}

M.TERMINAL_TOPICS = {
    ["demand.completed"] = true,
    ["demand.cancelled"] = true,
    ["demand.expired"] = true,
    ["order.delivered"] = true,
    ["order.manual_review"] = true,
    ["transfer.completed"] = true,
    ["transfer.failed"] = true,
    ["reservation.committed"] = true,
    ["reservation.released"] = true,
    ["reservation.preempted"] = true,
    ["reservation.conflict"] = true,
    ["reservation.expired"] = true,
    ["system.session_ready"] = true,
    ["system.world_unloading"] = true,
    ["system.service_unavailable"] = true,
}

local DEFAULT_RING_SIZE = 64
local DEFAULT_MAX_PENDING = 256
local DEFAULT_MAX_FLUSH_PER_TICK = 32
local DEFAULT_DEDUP_COOLDOWN_SEC = 2
local DEFAULT_SESSION_TOKEN = "init"
local DEDUP_PRUNE_THRESHOLD = 512

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function positiveInt(v, fallback)
    if not isFiniteNumber(v) then
        return fallback
    end
    local n = math.floor(v)
    if n < 1 then
        return fallback
    end
    return n
end

local function nonNegativeNumber(v, fallback)
    if not isFiniteNumber(v) or v < 0 then
        return fallback
    end
    return v
end

local function fallbackNow()
    if type(os) == "table" and type(os.time) == "function" then
        local ok, ts = pcall(os.time)
        if ok and isFiniteNumber(ts) then
            return ts
        end
    end
    return 0
end

local function canSetSharedVar(modRef)
    if modRef == nil then
        return false
    end
    local ok, fn = pcall(function()
        return modRef.SetSharedVariable
    end)
    return ok and type(fn) == "function"
end

local function safeSetSharedVar(modRef, key, val)
    -- Defensive guard: UE4SS rejects Lua tables/functions/threads in SetSharedVariable.
    local vt = type(val)
    if vt ~= "string" and vt ~= "number" and vt ~= "boolean" and vt ~= "nil" then
        return false
    end
    local ok = pcall(modRef.SetSharedVariable, modRef, key, val)
    return ok
end

local function compileFilter(filter)
    if filter == nil or filter == "*" then
        return { all = true }
    end

    local ft = type(filter)
    if ft == "string" then
        if filter == "" then
            return nil, "invalid_filter"
        end
        if filter:sub(-2) == ".*" then
            return { all = false, prefixes = { filter:sub(1, #filter - 1) }, exact = {} }
        end
        return { all = false, prefixes = {}, exact = { [filter] = true } }
    end

    if ft == "table" then
        local matcher = { all = false, prefixes = {}, exact = {} }
        local seenPrefix = {}
        for k, v in next, filter do
            local pattern = nil
            if type(k) == "number" and type(v) == "string" then
                pattern = v
            elseif type(k) == "string" and v == true then
                pattern = k
            end
            if pattern ~= nil and pattern ~= "" then
                if pattern == "*" then
                    matcher.all = true
                elseif pattern:sub(-2) == ".*" then
                    local prefix = pattern:sub(1, #pattern - 1)
                    if not seenPrefix[prefix] then
                        seenPrefix[prefix] = true
                        matcher.prefixes[#matcher.prefixes + 1] = prefix
                    end
                else
                    matcher.exact[pattern] = true
                end
            end
        end
        return matcher
    end

    return nil, "invalid_filter"
end

local function matchesFilter(matcher, topic)
    if matcher.all then
        return true
    end
    if matcher.exact[topic] then
        return true
    end
    local prefixes = matcher.prefixes
    for i = 1, #prefixes do
        local prefix = prefixes[i]
        if topic:sub(1, #prefix) == prefix then
            return true
        end
    end
    return false
end

local function pruneDedupIfNeeded(bus, now)
    local count = bus._dedupCount or 0
    if count < DEDUP_PRUNE_THRESHOLD then
        return
    end
    local cooldown = bus.dedupCooldownSec
    local kept = 0
    for k, ts in next, bus.dedupAt do
        if (now - ts) >= cooldown then
            bus.dedupAt[k] = nil
        else
            kept = kept + 1
        end
    end
    bus._dedupCount = kept
end

function M.newBus(opts)
    opts = type(opts) == "table" and opts or {}
    local sessionToken = DEFAULT_SESSION_TOKEN
    if type(opts.sessionToken) == "string" and opts.sessionToken ~= "" then
        sessionToken = opts.sessionToken
    end

    return {
        seq = 0,
        sessionToken = sessionToken,
        ringSize = positiveInt(opts.ringSize, DEFAULT_RING_SIZE),
        maxPending = positiveInt(opts.maxPending, DEFAULT_MAX_PENDING),
        maxFlushPerTick = positiveInt(opts.maxFlushPerTick, DEFAULT_MAX_FLUSH_PER_TICK),
        dedupCooldownSec = nonNegativeNumber(opts.dedupCooldownSec, DEFAULT_DEDUP_COOLDOWN_SEC),
        subscribers = {},
        subscriberOrder = {},
        pending = {},
        ring = {},
        dedupAt = {},
        dispatching = false,
        droppedCount = 0,
        callbackErrors = 0,
        modRefSyncSeq = 0,
        _nextSubId = 0,
        _dedupCount = 0,
    }
end

function M.subscribe(bus, subscriberId, filter, callback)
    if type(bus) ~= "table" then
        return nil, "invalid_bus"
    end
    if type(callback) ~= "function" then
        return nil, "invalid_callback"
    end

    local matcher, filterErr = compileFilter(filter)
    if not matcher then
        return nil, filterErr
    end

    if subscriberId == nil or subscriberId == "" then
        local nextId = bus._nextSubId or 0
        repeat
            nextId = nextId + 1
            subscriberId = "sub_" .. tostring(nextId)
        until bus.subscribers[subscriberId] == nil
        bus._nextSubId = nextId
    elseif type(subscriberId) ~= "string" then
        return nil, "invalid_subscriber_id"
    end

    local isNew = (bus.subscribers[subscriberId] == nil)
    bus.subscribers[subscriberId] = {
        id = subscriberId,
        matcher = matcher,
        callback = callback,
    }
    if isNew then
        bus.subscriberOrder[#bus.subscriberOrder + 1] = subscriberId
    end
    return subscriberId, nil
end

function M.unsubscribe(bus, subscriberId)
    if type(bus) ~= "table" or subscriberId == nil then
        return false
    end
    if bus.subscribers[subscriberId] == nil then
        return false
    end
    bus.subscribers[subscriberId] = nil
    local order = bus.subscriberOrder
    for i = 1, #order do
        if order[i] == subscriberId then
            table.remove(order, i)
            break
        end
    end
    return true
end

local function extractPrimitiveId(val)
    local t = type(val)
    if t == "string" then
        return val
    elseif t == "number" and isFiniteNumber(val) then
        return val
    end
    return nil
end

function M.emit(bus, topic, payload, optsOrNow)
    if type(bus) ~= "table" then
        return nil, "invalid_bus"
    end
    if type(topic) ~= "string" or topic == "" then
        return nil, "invalid_topic"
    end

    local opts = nil
    local now = nil
    if type(optsOrNow) == "number" then
        now = optsOrNow
    elseif type(optsOrNow) == "table" then
        opts = optsOrNow
        now = opts.now
    end
    if not isFiniteNumber(now) then
        now = fallbackNow()
    end

    local sourceMod = nil
    local demandId = nil
    local orderId = nil
    local dedupKey = nil
    local immediate = false
    local modRef = nil

    if opts ~= nil then
        if type(opts.sourceMod) == "string" then
            sourceMod = opts.sourceMod
        end
        demandId = extractPrimitiveId(opts.demandId)
        orderId = extractPrimitiveId(opts.orderId)
        dedupKey = opts.dedupKey
        immediate = (opts.immediate == true)
        modRef = opts.modRef
    end

    -- Dedup cooldown for non-terminal topics only; terminal topics are never dropped by dedup.
    if not M.TERMINAL_TOPICS[topic] then
        local keySuffix = dedupKey
        if keySuffix == nil then
            keySuffix = demandId
        end
        if keySuffix == nil then
            keySuffix = orderId
        end
        local dk = topic .. "|" .. tostring(keySuffix or "")
        local lastAt = bus.dedupAt[dk]
        if lastAt ~= nil and (now - lastAt) < bus.dedupCooldownSec then
            return nil, "deduplicated"
        end
        if lastAt == nil then
            bus._dedupCount = (bus._dedupCount or 0) + 1
        end
        bus.dedupAt[dk] = now
        pruneDedupIfNeeded(bus, now)
    end

    local cleanPayload = json.sanitize(payload)

    bus.seq = bus.seq + 1
    local seq = bus.seq
    local envelope = {
        seq = seq,
        sessionToken = bus.sessionToken,
        topic = topic,
        at = now,
        sourceMod = sourceMod,
        demandId = demandId,
        orderId = orderId,
        payload = cleanPayload,
    }

    local ringIdx = ((seq - 1) % bus.ringSize) + 1
    bus.ring[ringIdx] = envelope

    local pending = bus.pending
    if #pending >= bus.maxPending then
        local dropIdx = 1
        for i = 1, #pending do
            local entry = pending[i]
            if not M.TERMINAL_TOPICS[entry.topic] then
                dropIdx = i
                break
            end
        end
        table.remove(pending, dropIdx)
        bus.droppedCount = bus.droppedCount + 1
    end
    pending[#pending + 1] = envelope

    -- Re-entrancy guard: never invoke subscribers synchronously while dispatching.
    if immediate and not bus.dispatching then
        M.flush(bus, modRef, now)
    end

    return envelope, nil
end

local function publishEnvelopeToModRef(bus, modRef, env)
    local encoded, err = json.encode(env, {
        sanitize = true,
        maxDepth = 16,
        maxBytes = 65536,
        sortKeys = true,
    })
    if not encoded then
        -- Fallback compact envelope so the ring slot stays valid JSON and monotonic.
        local fallbackEnv = {
            seq = env.seq,
            sessionToken = env.sessionToken,
            topic = env.topic,
            at = env.at,
            sourceMod = env.sourceMod,
            demandId = env.demandId,
            orderId = env.orderId,
            truncated = true,
            reason = tostring(err or "encode_failed"),
        }
        encoded = json.encode(fallbackEnv, {
            sanitize = true,
            maxDepth = 8,
            maxBytes = 4096,
            sortKeys = true,
        })
        if not encoded then
            return false
        end
    end

    -- Write ring slot payload FIRST, then publish ring size & seq LAST to prevent torn reads.
    local slot = (env.seq - 1) % bus.ringSize
    local okSlot = safeSetSharedVar(modRef, "PIC_EVT_" .. tostring(slot), encoded)
    if not okSlot then
        return false
    end
    local okSize = safeSetSharedVar(modRef, "PIC_EVT_RING_SIZE", bus.ringSize)
    local okSeq = safeSetSharedVar(modRef, "PIC_EVT_SEQ", env.seq)
    if okSize and okSeq then
        bus.modRefSyncSeq = env.seq
        return true
    end
    return false
end

function M.flush(bus, modRef, now)
    if type(bus) ~= "table" or bus.dispatching then
        return 0
    end

    bus.dispatching = true
    local dispatchedCount = 0
    local maxItems = positiveInt(bus.maxFlushPerTick, DEFAULT_MAX_FLUSH_PER_TICK)
    local hasModRef = canSetSharedVar(modRef)

    local okLoop = pcall(function()
        while dispatchedCount < maxItems and #bus.pending > 0 do
            local env = table.remove(bus.pending, 1)

            if hasModRef then
                publishEnvelopeToModRef(bus, modRef, env)
            end

            -- Snapshot subscriber order so subscribe/unsubscribe inside callbacks is safe.
            local order = bus.subscriberOrder
            local snapshot = {}
            for i = 1, #order do
                snapshot[i] = order[i]
            end

            for i = 1, #snapshot do
                local sub = bus.subscribers[snapshot[i]]
                if sub ~= nil and matchesFilter(sub.matcher, env.topic) then
                    local okCb = pcall(sub.callback, env)
                    if not okCb then
                        bus.callbackErrors = bus.callbackErrors + 1
                    end
                end
            end

            dispatchedCount = dispatchedCount + 1
        end
    end)

    bus.dispatching = false
    if not okLoop then
        return dispatchedCount
    end
    return dispatchedCount
end

function M.readRingSince(bus, sinceSeq, limit)
    if type(bus) ~= "table" then
        return {}, 0
    end

    local latestSeq = bus.seq or 0
    local afterSeq = 0
    if isFiniteNumber(sinceSeq) then
        afterSeq = math.floor(sinceSeq)
        if afterSeq < 0 then
            afterSeq = 0
        end
    end

    if latestSeq <= afterSeq then
        return {}, latestSeq
    end

    local ringSize = positiveInt(bus.ringSize, DEFAULT_RING_SIZE)
    local oldestInRing = latestSeq - ringSize + 1
    if oldestInRing < 1 then
        oldestInRing = 1
    end

    local startSeq = afterSeq + 1
    if startSeq < oldestInRing then
        startSeq = oldestInRing
    end

    local maxCount = ringSize
    if isFiniteNumber(limit) and limit >= 1 then
        maxCount = math.floor(limit)
    end

    local result = {}
    for s = startSeq, latestSeq do
        if #result >= maxCount then
            break
        end
        local env = bus.ring[((s - 1) % ringSize) + 1]
        if env ~= nil and env.seq == s then
            result[#result + 1] = env
        end
    end

    return result, latestSeq
end

function M.reset(bus, newSessionToken, modRef)
    if type(bus) ~= "table" then
        return false
    end

    local token = DEFAULT_SESSION_TOKEN
    if type(newSessionToken) == "string" and newSessionToken ~= "" then
        token = newSessionToken
    elseif newSessionToken ~= nil then
        token = tostring(newSessionToken)
    end

    bus.pending = {}
    bus.ring = {}
    bus.dedupAt = {}
    bus._dedupCount = 0
    bus.seq = 0
    bus.modRefSyncSeq = 0
    bus.sessionToken = token
    bus.dispatching = false

    if canSetSharedVar(modRef) then
        safeSetSharedVar(modRef, "PIC_SESSION_TOKEN", token)
        safeSetSharedVar(modRef, "PIC_EVT_SEQ", 0)
        safeSetSharedVar(modRef, "PIC_EVT_RING_SIZE", bus.ringSize)
    end

    return true
end

return M
