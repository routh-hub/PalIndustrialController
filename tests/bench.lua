package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local events = require("industrial_events")
local demand = require("industrial_demand")
local reservation = require("industrial_reservation")
local service = require("industrial_service")
local runtime = require("industrial_runtime")
local planner = require("industrial_planner")
local journal = require("industrial_journal")

local function makeGuid(n)
    return string.format("%032x", n)
end

local function newFastModRef()
    local vars = {}
    return {
        SetSharedVariable = function(_, k, v) vars[k] = v end,
        GetSharedVariable = function(_, k) return vars[k] end,
    }
end

local function percentile(sorted, p)
    local n = #sorted
    if n == 0 then return 0 end
    local idx = math.ceil((p / 100) * n)
    if idx < 1 then idx = 1 end
    if idx > n then idx = n end
    return sorted[idx]
end

local function summarizeSamples(samples, totalOps, totalSec)
    local copy = {}
    for i = 1, #samples do copy[i] = samples[i] end
    table.sort(copy)
    local opsSec = totalSec > 0 and (totalOps / totalSec) or 0
    return {
        p50 = percentile(copy, 50),
        p95 = percentile(copy, 95),
        p99 = percentile(copy, 99),
        max = copy[#copy] or 0,
        opsSec = opsSec,
        totalMs = totalSec * 1000,
    }
end

-- Adaptive batching for Windows os.clock() (1ms tick resolution) so sub-ms ops measure accurately.
local function measureOp(fn, sampleCount, minBatchMs)
    sampleCount = sampleCount or 25
    minBatchMs = minBatchMs or 5
    -- Warmup + calibrate batch size
    fn()
    local batch = 1
    while batch < 10000 do
        local t0 = os.clock()
        for _ = 1, batch do fn() end
        local dtMs = (os.clock() - t0) * 1000
        if dtMs >= minBatchMs then break end
        batch = batch * 4
    end

    local samples = {}
    local totalSec = 0
    local totalOps = 0
    for s = 1, sampleCount do
        local t0 = os.clock()
        for _ = 1, batch do fn() end
        local dt = os.clock() - t0
        totalSec = totalSec + dt
        totalOps = totalOps + batch
        samples[s] = (dt * 1000) / batch
    end
    return summarizeSamples(samples, totalOps, totalSec), batch
end

-- Synthetic world generator for scale matrix (bases x demands)
local ITEMS = { "Ingot", "RefinedIngot", "PalMetal", "Bullet", "Polymer", "Circuit", "Carbon", "Cement", "Nail", "Sphere" }
local RAW = { "Ore", "Coal", "Oil", "Quartz", "Sulfur" }

local function buildWorld(numBases, numDemands)
    local camps, campById = {}, {}
    local stations, stationIds = {}, {}
    local stock = {}
    local awaitingByCamp = {}

    local recipes = {}
    for idx, item in ipairs(ITEMS) do
        local rawItem = RAW[((idx - 1) % #RAW) + 1]
        recipes["rec_" .. item] = {
            id = "rec_" .. item,
            output = item,
            count = (idx % 3 == 0) and 5 or 1,
            materials = { [rawItem] = 2 },
            workAmount = 80 + idx * 10,
        }
    end

    local stSeq = 1000
    for b = 1, numBases do
        local cid = makeGuid(b)
        local cStock = {}
        for _, r in ipairs(RAW) do
            cStock[r] = 2000 + b * 50
            stock[r] = (stock[r] or 0) + cStock[r]
        end
        for _, it in ipairs(ITEMS) do
            local qty = 20 + ((b * 7) % 80)
            cStock[it] = qty
            stock[it] = (stock[it] or 0) + qty
        end
        local cObj = {
            id = cid,
            name = "Base_" .. b,
            chestCount = 4,
            stationCount = 2,
            storageKey = makeGuid(5000 + b),
            stock = cStock,
            availability = (b == 1) and "player_present" or "loaded_remote",
        }
        camps[b] = cObj
        campById[cid] = cObj

        -- 2 stations per base covering all 10 recipes
        for s = 1, 2 do
            stSeq = stSeq + 1
            local stId = makeGuid(stSeq)
            local recMap = {}
            for idx, it in ipairs(ITEMS) do
                if (idx % 2) == (s - 1) then
                    recMap["rec_" .. it] = true
                end
            end
            local st = {
                id = stId,
                camp = cid,
                idle = true,
                outputCount = 0,
                queueCount = 0,
                workSuitability = (s == 1) and 1 or 5,
                recipes = recMap,
            }
            stations[#stations + 1] = st
            stationIds[stId] = st
        end

        -- Simulate 1 active multi-order on every 5th base
        if b % 5 == 0 then
            local busyItem = ITEMS[((b - 1) % #ITEMS) + 1]
            awaitingByCamp[cid] = { [busyItem] = stations[#stations].id }
        end
    end

    local snap = {
        at = 10000,
        camps = camps,
        campById = campById,
        stock = stock,
        pending = {},
        stations = stations,
        stationIds = stationIds,
        generators = {},
        recipes = recipes,
        awaitingByCamp = awaitingByCamp,
        baseAvailability = {},
    }
    for b = 1, numBases do
        snap.baseAvailability[camps[b].id] = (b == 1) and "player_present" or "loaded_remote"
    end

    -- Build demand store (numDemands external demands across sources/items/camps) + matching v0.8.0 solo baseline goals
    local dStore = demand.newStore({ maxDemands = math.max(500, numDemands + 50) })
    local rStore = reservation.newStore({ maxReservations = math.max(500, numDemands + 50) })
    local sources = { "pal_war", "pal_economy", "pal_world" }
    local soloGoals = {}
    local seenSolo = {}

    for i = 1, numDemands do
        local item = ITEMS[((i - 1) % #ITEMS) + 1]
        local useGlobal = (i % 3 == 0)
        local campId = useGlobal and "*" or camps[((i - 1) % numBases) + 1].id
        demand.submit(dStore, {
            sourceMod = sources[((i - 1) % #sources) + 1],
            itemId = item,
            quantity = 100 + (i % 5) * 50,
            mode = (i % 4 == 0) and "maintain" or "batch",
            priority = (i % 3) - 1,
            deliveryCamp = campId,
            deadlineAt = 10000 + 300 + i * 5,
        }, 10000)

        local gKey = campId .. ":" .. item
        if not seenSolo[gKey] then
            seenSolo[gKey] = true
            soloGoals[#soloGoals + 1] = {
                id = gKey,
                campId = campId,
                itemId = item,
                target = 500,
                enabled = true,
                priority = (i % 3) - 1,
            }
        end

        -- Add reservations for 20% of demands (capped at 100 for realistic strategic reserve load)
        if i <= 100 and (i % 5 == 0) then
            local rawItem = RAW[((i - 1) % #RAW) + 1]
            reservation.reserve(rStore, snap, {
                sourceMod = sources[((i - 1) % #sources) + 1],
                itemId = rawItem,
                campId = camps[((i - 1) % numBases) + 1].id,
                quantity = 50,
                priority = (i % 2),
                ttlSec = 300,
                allowPartial = true,
            }, 10000)
        end
    end

    return snap, dStore, rStore, soloGoals
end

print("================================================================================")
print("PalIndustrialController v1.0.0 — P5.2 Scale & Performance Stress Benchmark")
print("Runtime: " .. tostring(_VERSION))
print("================================================================================")

-- ----------------------------------------------------------------------------
-- Benchmark 1: Idle onHudTick overhead (10,000 iterations)
-- ----------------------------------------------------------------------------
print("\n[1] Idle onHudTick Fast-Path Overhead (10,000 iterations: pumpRpc + events.flush + timerQueue:drain)")
do
    local modRef = newFastModRef()
    local bus = events.newBus({ sessionToken = "bench_idle" })
    local tq = runtime.newTimerQueue()
    local svc = service.new({
        sessionToken = "bench_idle",
        modRef = modRef,
        getEventBus = function() return bus end,
    })
    service.publishDiscovery(svc, modRef)
    modRef:SetSharedVariable("PIC_RPC_REQ_SEQ", 0)
    svc.lastRpcReqSeq = 0

    collectgarbage("collect")
    local memBefore = collectgarbage("count")

    local batches = 20
    local perBatch = 500 -- 20 * 500 = 10,000 iterations
    local samples = {}
    local totalSec = 0
    for b = 1, batches do
        local t0 = os.clock()
        for _ = 1, perBatch do
            service.pumpRpc(svc, modRef, 10000)
            events.flush(bus, modRef, 10000)
            tq:drain(10.0, 1)
        end
        local dt = os.clock() - t0
        totalSec = totalSec + dt
        samples[b] = (dt * 1000) / perBatch
    end

    collectgarbage("collect")
    local memAfter = collectgarbage("count")
    local stats = summarizeSamples(samples, batches * perBatch, totalSec)
    print(string.format(
        "  10,000 idle ticks | Total=%.2f ms | P50=%.5f ms | P95=%.5f ms | P99=%.5f ms | Max=%.5f ms | Ops/s=%.0f | MemDelta=%.2f KB",
        stats.totalMs, stats.p50, stats.p95, stats.p99, stats.max, stats.opsSec, memAfter - memBefore
    ))
end

-- ----------------------------------------------------------------------------
-- Benchmark 2: Scale Matrix (demands = 10, 50, 100, 500) x (bases = 3, 10, 20, 50)
-- ----------------------------------------------------------------------------
print("\n[2] Scale Matrix: v0.8.0 Baseline (planner.nextForGoals) vs v1.0.0 Full Pipeline (compile+reconcile+reserves+planner)")
print(string.format(
    "  %-8s %-6s | %-8s | %8s %8s %8s %8s %10s | %8s",
    "Demands", "Bases", "Mode", "P50(ms)", "P95(ms)", "P99(ms)", "Max(ms)", "Ops/sec", "Mem(KB)"
))
print("  " .. string.rep("-", 94))

local demandSizes = { 10, 50, 100, 500 }
local baseSizes = { 3, 10, 20, 50 }

for _, dCount in ipairs(demandSizes) do
    for _, bCount in ipairs(baseSizes) do
        local snap, dStore, rStore, soloGoals = buildWorld(bCount, dCount)

        -- v0.8.0 equivalent baseline
        collectgarbage("collect")
        local baseStats = measureOp(function()
            planner.nextForGoals(snap, soloGoals, {}, nil, {})
        end, 15, 4)
        local memBase = collectgarbage("count")

        -- v1.0.0 full pipeline (compilePlannerGoals + reconcile + getEffectiveReserves + nextForGoals)
        collectgarbage("collect")
        local v1Stats = measureOp(function()
            local compiled = demand.compilePlannerGoals(dStore, {}, snap, 10000)
            reservation.reconcile(rStore, snap, 10000)
            local extRes = reservation.getEffectiveReserves(rStore)
            planner.nextForGoals(snap, compiled, {}, nil, { externalReserves = extRes })
        end, 15, 4)
        local memV1 = collectgarbage("count")

        print(string.format(
            "  %-8d %-6d | %-8s | %8.3f %8.3f %8.3f %8.3f %10.1f | %8.1f",
            dCount, bCount, "v0.8.0", baseStats.p50, baseStats.p95, baseStats.p99, baseStats.max, baseStats.opsSec, memBase
        ))
        print(string.format(
            "  %-8d %-6d | %-8s | %8.3f %8.3f %8.3f %8.3f %10.1f | %8.1f",
            dCount, bCount, "v1.0.0", v1Stats.p50, v1Stats.p95, v1Stats.p99, v1Stats.max, v1Stats.opsSec, memV1
        ))
    end
end

-- ----------------------------------------------------------------------------
-- Benchmark 3: Continuous Submit/Cancel + 8-req/tick ModRef JSON-RPC Burst
-- ----------------------------------------------------------------------------
print("\n[3] Continuous Submit/Cancel + 8-req/tick ModRef JSON-RPC Burst (200 ticks = 1,600 RPCs)")
do
    local snap, dStore, rStore = buildWorld(10, 20)
    local modRef = newFastModRef()
    local bus = events.newBus({ sessionToken = "bench_rpc", dedupCooldownSec = 0 })
    local nowSec = 20000
    local svc = service.new({
        sessionToken = "bench_rpc",
        state = "ready",
        modRef = modRef,
        nowFn = function() return nowSec end,
        getDemandStore = function() return dStore end,
        getReservationStore = function() return rStore end,
        getEventBus = function() return bus end,
        getSnapshot = function() return snap end,
        getDeliveries = function() return journal.wrapRecords({}) end,
        getPlayerGoals = function() return {} end,
    })
    service.publishDiscovery(svc, modRef)
    local client = service.createModRefClient(modRef, "pal_war")
    client:discover()

    local camp1 = snap.camps[1].id
    local camp2 = snap.camps[2].id
    local tickSamples = {}
    local totalSec = 0
    local totalRpcs = 0
    local lastDemandId, lastResId = nil, nil

    collectgarbage("collect")
    local memBefore = collectgarbage("count")

    for tick = 1, 200 do
        nowSec = nowSec + 1
        local t0 = os.clock()

        local tickets = {}
        tickets[1] = client:sendRequest("SubmitDemand", { itemId = "Bullet", quantity = 100, priority = 1 })
        tickets[2] = client:sendRequest("ReserveResources", { itemId = "Ore", campId = camp1, quantity = 10, ttlSec = 120 })
        tickets[3] = client:sendRequest("GetInventory", { itemId = "Ingot", campId = camp1 })
        tickets[4] = client:sendRequest("GetCapacity", { campId = camp1 })
        tickets[5] = client:sendRequest("EstimateProduction", { itemId = "Bullet", quantity = 50, campId = camp1 })
        tickets[6] = client:sendRequest("GetVersion", nil)
        if lastDemandId then
            tickets[7] = client:sendRequest("CancelDemand", { demandId = lastDemandId })
        else
            tickets[7] = client:sendRequest("GetDemandStatus", { activeOnly = true })
        end
        if lastResId then
            tickets[8] = client:sendRequest("ReleaseReservation", { reservationId = lastResId })
        else
            tickets[8] = client:sendRequest("RequestTransfer", { sourceCamp = camp1, destCamp = camp2, itemId = "Ore", amount = 5 })
        end

        local pumped = service.pumpRpc(svc, modRef, nowSec)
        events.flush(bus, modRef, nowSec)

        for i = 1, #tickets do
            local tk = tickets[i]
            if tk then
                local resp = client:pollResponse(tk.slot, tk.reqId, true)
                if i == 1 and resp and resp.ok and resp.data then lastDemandId = resp.data.demandId end
                if i == 2 and resp and resp.ok and resp.data and resp.data.reservation then
                    lastResId = resp.data.reservation.reservationId
                end
            end
        end
        client:pollEvents()

        local dt = os.clock() - t0
        totalSec = totalSec + dt
        totalRpcs = totalRpcs + pumped
        tickSamples[tick] = dt * 1000
    end

    collectgarbage("collect")
    local memAfter = collectgarbage("count")
    local stats = summarizeSamples(tickSamples, totalRpcs, totalSec)
    print(string.format(
        "  200 ticks (1,600 RPCs) | Per-Tick P50=%.3f ms | P95=%.3f ms | P99=%.3f ms | Max=%.3f ms | RPC/s=%.0f | MemDelta=%.2f KB",
        stats.p50, stats.p95, stats.p99, stats.max, stats.opsSec, memAfter - memBefore
    ))
end

-- ----------------------------------------------------------------------------
-- Benchmark 4: 200-Iteration Long-Run Memory Stability Check
-- ----------------------------------------------------------------------------
print("\n[4] 200-Iteration Long-Run Memory Stability Check (submit/reserve/reconcile/expire/cancel + events + planner)")
do
    local snap, dStore, rStore = buildWorld(10, 20)
    local modRef = newFastModRef()
    local bus = events.newBus({ sessionToken = "bench_mem", ringSize = 64, dedupCooldownSec = 0 })
    local svc = service.new({
        sessionToken = "bench_mem",
        modRef = modRef,
        getDemandStore = function() return dStore end,
        getReservationStore = function() return rStore end,
        getEventBus = function() return bus end,
        getSnapshot = function() return snap end,
    })
    local camp1 = snap.camps[1].id

    -- Warmup 10 iterations to populate fixed-size ring buffers & dedup tables before measuring baseline
    for w = 1, 10 do
        local d = demand.submit(dStore, { sourceMod = "pal_war", itemId = "Bullet", quantity = 50 }, 30000 + w)
        if d then demand.cancel(dStore, d.demandId, 30000 + w) end
        local r = reservation.reserve(rStore, snap, { sourceMod = "pal_war", itemId = "Ore", campId = camp1, quantity = 10, ttlSec = 30 }, 30000 + w)
        if r then reservation.release(rStore, r.reservationId, 30000 + w) end
        events.emit(bus, events.TOPICS.DEMAND_CREATED, { w = w }, { now = 30000 + w })
        events.flush(bus, modRef, 30000 + w)
    end

    collectgarbage("collect")
    local startKB = collectgarbage("count")
    local peakKB = startKB

    local t0 = os.clock()
    for iter = 1, 200 do
        local now = 40000 + iter * 5
        local d = demand.submit(dStore, { sourceMod = "pal_economy", itemId = "Ingot", quantity = 40, priority = 0 }, now)
        local r = reservation.reserve(rStore, snap, { sourceMod = "pal_economy", itemId = "Ore", campId = camp1, quantity = 15, ttlSec = 30 }, now)
        reservation.reconcile(rStore, snap, now)
        local compiled = demand.compilePlannerGoals(dStore, {}, snap, now)
        planner.nextForGoals(snap, compiled, {}, nil, { externalReserves = reservation.getEffectiveReserves(rStore) })
        if d then demand.allocateDelivery(dStore, "Ingot", "*", 40, { d.demandId }, now) end
        if r then reservation.commit(rStore, r.reservationId, nil, now) end
        reservation.expire(rStore, now)
        events.emit(bus, events.TOPICS.ORDER_DELIVERED, { iter = iter }, { now = now })
        events.flush(bus, modRef, now)
        service.publishInventorySummary(svc, modRef, snap)

        if iter % 20 == 0 then
            local curKB = collectgarbage("count")
            if curKB > peakKB then peakKB = curKB end
        end
    end
    local totalMs = (os.clock() - t0) * 1000

    collectgarbage("collect")
    local endKB = collectgarbage("count")
    local deltaKB = endKB - startKB
    print(string.format(
        "  200 full cycles | Total=%.2f ms (%.3f ms/iter) | Start=%.2f KB | Peak=%.2f KB | End=%.2f KB | NetDelta=%+.2f KB (%.3f KB/iter)",
        totalMs, totalMs / 200, startKB, peakKB, endKB, deltaKB, deltaKB / 200
    ))
end

print("\nBenchmark complete.")
