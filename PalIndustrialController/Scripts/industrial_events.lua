-- Pure Lua 5.4 EventBus & ModRef shared-variable ring publisher for PalIndustrialController.
-- Zero coroutines, zero external libraries, zero global mutations.
-- All values passed to ModRef:SetSharedVariable are strictly primitives (string/number/boolean/nil).

local util = require("industrial_util")
local json = require("industrial_json")
local isFiniteNumber = util.isFiniteNumber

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
    ["demand.completed"] = true, ["demand.cancelled"] = true, ["demand.expired"] = true,
    ["order.delivered"] = true, ["order.manual_review"] = true,
    ["transfer.completed"] = true, ["transfer.failed"] = true,
    ["reservation.committed"] = true, ["reservation.released"] = true,
    ["reservation.preempted"] = true, ["reservation.conflict"] = true, ["reservation.expired"] = true,
    ["system.session_ready"] = true, ["system.world_unloading"] = true, ["system.service_unavailable"] = true,
}

local DEFAULT_RING_SIZE = 64
local DEFAULT_MAX_PENDING = 256
local DEFAULT_MAX_FLUSH_PER_TICK = 32
local DEFAULT_DEDUP_COOLDOWN_SEC = 2
local DEFAULT_SESSION_TOKEN = "init"
local DEDUP_PRUNE_THRESHOLD = 512

local ENCODE_OPTS = { maxDepth = 17, maxBytes = 65536, sortKeys = true }
local FALLBACK_ENCODE_OPTS = { sanitize = true, maxDepth = 8, maxBytes = 4096, sortKeys = true }

local function positiveInt(v, fallback)
    if not isFiniteNumber(v) then return fallback end
    local n = math.floor(v)
    return n >= 1 and n or fallback
end

local function nonNegativeNumber(v, fallback)
    return (isFiniteNumber(v) and v >= 0) and v or fallback
end

local function fallbackNow()
    if type(os) == "table" and type(os.time) == "function" then
        local ok, ts = pcall(os.time)
        if ok and isFiniteNumber(ts) then return ts end
    end
    return 0
end

local function getSetSharedFn(modRef) return modRef.SetSharedVariable end

local function canSetSharedVar(modRef)
    if modRef == nil then return false end
    local ok, fn = pcall(getSetSharedFn, modRef)
    return ok and type(fn) == "function"
end

local function extractPrimitiveId(val)
    local t = type(val)
    return (t == "string" or (t == "number" and isFiniteNumber(val))) and val or nil
end

local function compileFilter(filter)
    if filter == nil or filter == "*" then return { all = true } end
    local ft = type(filter)
    if ft == "string" then
        if filter == "" then return nil, "invalid_filter" end
        if filter:sub(-2) == ".*" then
            return { all = false, prefixes = { filter:sub(1, #filter - 1) }, exact = {} }
        end
        return { all = false, prefixes = {}, exact = { [filter] = true } }
    end
    if ft ~= "table" then return nil, "invalid_filter" end

    local matcher, seenPrefix = { all = false, prefixes = {}, exact = {} }, {}
    for k, v in next, filter do
        local pattern = (type(k) == "number" and type(v) == "string") and v or ((type(k) == "string" and v == true) and k or nil)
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

local function matchesFilter(matcher, topic)
    if matcher.all or matcher.exact[topic] then return true end
    local prefixes = matcher.prefixes
    for i = 1, #prefixes do
        local p = prefixes[i]
        if topic:sub(1, #p) == p then return true end
    end
    return false
end

local function pruneDedupIfNeeded(bus, now)
    if (bus._dedupCount or 0) < DEDUP_PRUNE_THRESHOLD then return end
    local cooldown, kept = bus.dedupCooldownSec, 0
    for k, ts in next, bus.dedupAt do
        if (now - ts) >= cooldown then bus.dedupAt[k] = nil else kept = kept + 1 end
    end
    bus._dedupCount = kept
end

local function compactPending(bus)
    local head, tail = bus.pendingHead, bus.pendingTail
    if head > tail then
        bus.pendingHead, bus.pendingTail = 1, 0
        return
    end
    if head > 1 then
        local pending, count = bus.pending, tail - head + 1
        for i = 1, count do pending[i] = pending[head + i - 1] end
        for i = count + 1, tail do pending[i] = nil end
        bus.pendingHead, bus.pendingTail = 1, count
    end
end

function M.newBus(opts)
    opts = type(opts) == "table" and opts or {}
    local sessionToken = (type(opts.sessionToken) == "string" and opts.sessionToken ~= "") and opts.sessionToken or DEFAULT_SESSION_TOKEN
    local emptyOrder = {}
    return {
        seq = 0,
        sessionToken = sessionToken,
        ringSize = positiveInt(opts.ringSize, DEFAULT_RING_SIZE),
        maxPending = positiveInt(opts.maxPending, DEFAULT_MAX_PENDING),
        maxFlushPerTick = positiveInt(opts.maxFlushPerTick, DEFAULT_MAX_FLUSH_PER_TICK),
        dedupCooldownSec = nonNegativeNumber(opts.dedupCooldownSec, DEFAULT_DEDUP_COOLDOWN_SEC),
        subscribers = {},
        subscriberOrder = emptyOrder,
        subscriberSnapshot = emptyOrder,
        pending = {},
        pendingHead = 1,
        pendingTail = 0,
        ring = {},
        dedupAt = {},
        dispatching = false,
        droppedCount = 0,
        callbackErrors = 0,
        modRefSyncSeq = 0,
        ringSizePublished = nil,
        _ringSizeModRef = nil,
        _nextSubId = 0,
        _dedupCount = 0,
    }
end

function M.subscribe(bus, subscriberId, filter, callback)
    if type(bus) ~= "table" then return nil, "invalid_bus" end
    if type(callback) ~= "function" then return nil, "invalid_callback" end
    local matcher, filterErr = compileFilter(filter)
    if not matcher then return nil, filterErr end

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
    bus.subscribers[subscriberId] = { id = subscriberId, matcher = matcher, callback = callback }
    if isNew then
        local old = bus.subscriberOrder
        local n, fresh = #old, {}
        for i = 1, n do fresh[i] = old[i] end
        fresh[n + 1] = subscriberId
        bus.subscriberOrder, bus.subscriberSnapshot = fresh, fresh
    end
    return subscriberId, nil
end

function M.unsubscribe(bus, subscriberId)
    if type(bus) ~= "table" or subscriberId == nil or bus.subscribers[subscriberId] == nil then
        return false
    end
    bus.subscribers[subscriberId] = nil
    local old, fresh = bus.subscriberOrder, {}
    for i = 1, #old do
        if old[i] ~= subscriberId then fresh[#fresh + 1] = old[i] end
    end
    bus.subscriberOrder, bus.subscriberSnapshot = fresh, fresh
    return true
end

function M.emit(bus, topic, payload, optsOrNow)
    if type(bus) ~= "table" then return nil, "invalid_bus" end
    if type(topic) ~= "string" or topic == "" then return nil, "invalid_topic" end

    local opts, now = nil, nil
    if type(optsOrNow) == "number" then
        now = optsOrNow
    elseif type(optsOrNow) == "table" then
        opts, now = optsOrNow, optsOrNow.now
    end
    if not isFiniteNumber(now) then now = fallbackNow() end

    local sourceMod, demandId, orderId, dedupKey, immediate, modRef = nil, nil, nil, nil, false, nil
    if opts ~= nil then
        if type(opts.sourceMod) == "string" then sourceMod = opts.sourceMod end
        demandId = extractPrimitiveId(opts.demandId)
        orderId = extractPrimitiveId(opts.orderId)
        dedupKey, immediate, modRef = opts.dedupKey, (opts.immediate == true), opts.modRef
    end

    -- Dedup cooldown for non-terminal topics only; terminal topics are never dropped by dedup.
    local dk
    if not M.TERMINAL_TOPICS[topic] then
        local keySuffix = dedupKey
        if keySuffix == nil then keySuffix = demandId end
        if keySuffix == nil then keySuffix = orderId end
        dk = topic .. "|" .. tostring(keySuffix or "")
        local lastAt = bus.dedupAt[dk]
        if lastAt ~= nil and (now - lastAt) < bus.dedupCooldownSec then return nil, "deduplicated" end
    end

    local pending = bus.pending
    local head, tail = bus.pendingHead, bus.pendingTail
    if not bus.dispatching then
        head, tail = 1, #pending
        bus.pendingHead = 1
    end
    if (tail - head + 1) >= bus.maxPending then
        local dropIdx
        for i = head, tail do
            local entry = pending[i]
            if entry ~= nil and not M.TERMINAL_TOPICS[entry.topic] then
                dropIdx = i
                break
            end
        end
        bus.droppedCount = bus.droppedCount + 1
        if not dropIdx and not M.TERMINAL_TOPICS[topic] then
            if immediate and not bus.dispatching then M.flush(bus, modRef, now) end
            return nil, "queue_full"
        end
        dropIdx = dropIdx or head
        if dropIdx == head and bus.dispatching then
            pending[head] = nil
            bus.pendingHead = head + 1
        else
            for i = dropIdx, tail - 1 do pending[i] = pending[i + 1] end
            pending[tail] = nil
            tail = tail - 1
        end
    end
    if dk then
        if bus.dedupAt[dk] == nil then bus._dedupCount = (bus._dedupCount or 0) + 1 end
        bus.dedupAt[dk] = now
        pruneDedupIfNeeded(bus, now)
    end
    local cleanPayload = json.sanitize(payload)
    bus.seq = bus.seq + 1
    local seq = bus.seq
    local envelope = {
        seq = seq, sessionToken = bus.sessionToken, topic = topic, at = now,
        sourceMod = sourceMod, demandId = demandId, orderId = orderId, payload = cleanPayload,
    }
    bus.ring[((seq - 1) % bus.ringSize) + 1] = envelope

    tail = tail + 1
    pending[tail] = envelope
    bus.pendingTail = tail

    -- Re-entrancy guard: never invoke subscribers synchronously while dispatching.
    if immediate and not bus.dispatching then M.flush(bus, modRef, now) end
    return envelope, nil
end

local function publishEnvelopeToModRef(bus, modRef, env)
    -- Envelope payload was already sanitized in emit(); encode directly without double-sanitizing.
    local encoded, err = json.encode(env, ENCODE_OPTS)
    if not encoded then
        encoded = json.encode({
            seq = env.seq, sessionToken = env.sessionToken, topic = env.topic, at = env.at,
            sourceMod = env.sourceMod, demandId = env.demandId, orderId = env.orderId,
            truncated = true, reason = tostring(err or "encode_failed"),
        }, FALLBACK_ENCODE_OPTS)
        if not encoded then return false end
    end

    -- Write ring slot payload FIRST, publish ring size once per session/modRef, bump seq LAST.
    local slot = (env.seq - 1) % bus.ringSize
    if not util.modRefSet(modRef, "PIC_EVT_" .. tostring(slot), encoded) then return false end
    if bus.ringSizePublished ~= bus.sessionToken or bus._ringSizeModRef ~= modRef then
        if not util.modRefSet(modRef, "PIC_EVT_RING_SIZE", bus.ringSize) then return false end
        bus.ringSizePublished, bus._ringSizeModRef = bus.sessionToken, modRef
    end
    if util.modRefSet(modRef, "PIC_EVT_SEQ", env.seq) then
        bus.modRefSyncSeq = env.seq
        return true
    end
    return false
end

local function dispatchLoop(bus, modRef, hasModRef, maxItems)
    local dispatched = 0
    while dispatched < maxItems and bus.pendingHead <= bus.pendingTail do
        local head, pending = bus.pendingHead, bus.pending
        local env = pending[head]
        pending[head] = nil
        bus.pendingHead = head + 1

        if env ~= nil then
            if hasModRef then publishEnvelopeToModRef(bus, modRef, env) end
            local snapshot, subs = bus.subscriberSnapshot, bus.subscribers
            for i = 1, #snapshot do
                local sub = subs[snapshot[i]]
                if sub ~= nil and matchesFilter(sub.matcher, env.topic) then
                    if not pcall(sub.callback, env) then bus.callbackErrors = bus.callbackErrors + 1 end
                end
            end
            dispatched = dispatched + 1
            bus._flushedInTick = dispatched
        end
    end
end

function M.flush(bus, modRef, now)
    if type(bus) ~= "table" or bus.dispatching then return 0 end
    local tail = #bus.pending
    if tail == 0 then
        bus.pendingHead, bus.pendingTail = 1, 0
        return 0
    end

    bus.pendingHead, bus.pendingTail = 1, tail
    bus.dispatching, bus._flushedInTick = true, 0
    local maxItems = positiveInt(bus.maxFlushPerTick, DEFAULT_MAX_FLUSH_PER_TICK)
    pcall(dispatchLoop, bus, modRef, canSetSharedVar(modRef), maxItems)
    compactPending(bus)
    bus.dispatching = false
    return bus._flushedInTick
end

function M.readRingSince(bus, sinceSeq, limit)
    if type(bus) ~= "table" then return {}, 0 end
    local latestSeq = bus.seq or 0
    local afterSeq = isFiniteNumber(sinceSeq) and math.max(0, math.floor(sinceSeq)) or 0
    if latestSeq <= afterSeq then return {}, latestSeq end

    local ringSize = positiveInt(bus.ringSize, DEFAULT_RING_SIZE)
    local startSeq = math.max(afterSeq + 1, math.max(1, latestSeq - ringSize + 1))
    local maxCount = (isFiniteNumber(limit) and limit >= 1) and math.floor(limit) or ringSize
    local result = {}
    for s = startSeq, latestSeq do
        if #result >= maxCount then break end
        local env = bus.ring[((s - 1) % ringSize) + 1]
        if env ~= nil and env.seq == s then result[#result + 1] = env end
    end
    return result, latestSeq
end

function M.reset(bus, newSessionToken, modRef)
    if type(bus) ~= "table" then return false end
    local token = DEFAULT_SESSION_TOKEN
    if type(newSessionToken) == "string" and newSessionToken ~= "" then
        token = newSessionToken
    elseif newSessionToken ~= nil then
        token = tostring(newSessionToken)
    end

    bus.pending, bus.pendingHead, bus.pendingTail = {}, 1, 0
    bus.ring, bus.dedupAt, bus._dedupCount = {}, {}, 0
    bus.seq, bus.modRefSyncSeq, bus.sessionToken, bus.dispatching = 0, 0, token, false
    bus.ringSizePublished, bus._ringSizeModRef = nil, nil

    if canSetSharedVar(modRef) then
        util.modRefSet(modRef, "PIC_SESSION_TOKEN", token)
        util.modRefSet(modRef, "PIC_EVT_SEQ", 0)
        if util.modRefSet(modRef, "PIC_EVT_RING_SIZE", bus.ringSize) then
            bus.ringSizePublished, bus._ringSizeModRef = token, modRef
        end
    end
    return true
end

return M
