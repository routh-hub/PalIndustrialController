package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local config = require("industrial_config")
local demand = require("industrial_demand")
local goal = require("industrial_goal")
local reservation = require("industrial_reservation")
local util = require("industrial_util")
local journal = require("industrial_journal")
local passed, failed = 0, 0
local function equal(actual, expected)
    assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
end
local function test(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then passed = passed + 1; print("PASS " .. name)
    else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function put(path, contents)
    local file = assert(io.open(path, "wb"))
    assert(file:write(contents))
    assert(file:close())
end
local function withFile(fn)
    local path = os.tmpname()
    if package.config:sub(1, 1) == "\\" and path:sub(1, 1) == "\\" then
        path = (os.getenv("TEMP") or ".") .. path
    end
    os.remove(path)
    local ok, err = xpcall(function() fn(path) end, debug.traceback)
    os.remove(path)
    os.remove(path .. ".previous")
    os.remove(path .. ".tmp")
    assert(ok, err)
end
local a, b = ("a"):rep(32), ("b"):rep(32)
local function snapshot(qtyA, qtyB)
    local ca = qtyA and { id = a, stock = { Ingot = qtyA } } or nil
    local cb = qtyB and { id = b, stock = { Ingot = qtyB } } or nil
    return { stock = { Ingot = (qtyA or 0) + (qtyB or 0) }, campById = { [a] = ca, [b] = cb } }
end
local function request(key)
    return { sourceMod = "pal_economy", itemId = "Ingot", quantity = 5, idempotencyKey = key }
end

test("Corrupt, orphaned and ambiguous external ledgers refuse mutation and preserve candidate files", function()
    for _, module in ipairs({ demand, reservation }) do
        withFile(function(path)
            local original = module.newStore()
            assert(module.write(path .. ".previous", original))
            for _, scenario in ipairs({ "corrupt", "orphan" }) do
                if scenario == "corrupt" then put(path, "bad\n")
                else
                    os.remove(path)
                    put(path .. ".tmp", "interrupted write")
                end
                local blocked, err, recovery = module.read(path)
                assert(blocked and err and blocked.loadError)
                equal(recovery.backupAvailable, true)
                equal(module.write(path, blocked), nil)
                local rec
                if module == demand then rec = module.submit(blocked, request("unsafe"), 1001)
                else rec = module.reserve(blocked, snapshot(50, 50), request("unsafe"), 1001) end
                equal(rec, nil)
                assert(next(blocked.byId) == nil)
            end
        end)
    end
end)

test("A demand retry conflicts on explicit changed parameters and preserves the original contract across edits and reload", function()
    withFile(function(path)
        local store = demand.newStore()
        local req = request("same")
        req.owner, req.deliveryCamp, req.meta = "test", a, { [2] = "numeric", ["2"] = "string", ready = false }
        local original = assert(demand.submit(store, req, 1000))
        assert(demand.update(store, original.demandId, { quantity = 8, meta = { stage = "updated" } }, 1001))
        assert(demand.write(path, store))
        local loaded, err = demand.read(path)
        assert(loaded and not err, err)
        local same, dup = demand.submit(loaded, req, 1002)
        assert(same and dup)
        equal(same.demandId, original.demandId)
        equal(same.meta.stage, "updated")
        equal(same.updatedAt, 1001)
        req.deliveryCamp = b
        equal(select(3, demand.submit(loaded, req, 1003)), "idempotency_conflict")
        req.deliveryCamp, req.meta[2] = a, "changed"
        equal(select(3, demand.submit(loaded, req, 1004)), "idempotency_conflict")
        local other = request("sparse")
        other.quantity, other.owner, other.deadlineAt = 9, "buyer", 2000
        assert(demand.submit(store, other, 1005))
        local sparse = request("sparse")
        sparse.quantity = 9
        equal(select(2, demand.submit(store, sparse, 1006)), true)
    end)
end)

test("A reservation retry is available without a live snapshot and rejects conflicting intent after reload", function()
    withFile(function(path)
        local store = reservation.newStore()
        local req = request("reserve")
        req.allowPreempt, req.ttlSec, req.campId = false, 90, a
        local original = assert(reservation.reserve(store, snapshot(20, 0), req, 1000))
        assert(reservation.write(path, store))
        local loaded, err = reservation.read(path)
        assert(loaded and not err, err)
        local retry, _, retryErr = reservation.reserve(loaded, nil, req, 1001)
        assert(retry, retryErr)
        equal(retry.reservationId, original.reservationId)
        req.allowPreempt = true
        equal(select(3, reservation.reserve(loaded, nil, req, 1002)), "idempotency_conflict")
    end)
end)

test("Unknown camp freezes scoped and global holds, while known shortages and elapsed TTL still apply", function()
    withFile(function(path)
        local store = reservation.newStore()
        local full = snapshot(50, 50)
        local qa, qb, qg = request(), request(), request()
        qa.campId, qb.campId, qg.campId = a, b, "*"
        local ra = assert(reservation.reserve(store, full, qa, 1000))
        local rb = assert(reservation.reserve(store, full, qb, 1000))
        local rg = assert(reservation.reserve(store, full, qg, 1000))
        local incomplete = snapshot(nil, 3)
        incomplete.unavailableCamps = { [a] = "streamed_out" }
        local conflicts = reservation.reconcile(store, incomplete, 1001)
        equal(#conflicts, 1)
        equal(conflicts[1].reservationId, rb.reservationId)
        equal(conflicts[1].lostQty, 2)
        assert(reservation.write(path, store))
        local loaded, err = reservation.read(path)
        assert(loaded and not err, err)
        local all = reservation.list(loaded)
        local byId = {}
        for _, r in ipairs(all) do byId[r.reservationId] = r end
        equal(byId[ra.reservationId].reservedQty, 5)
        equal(byId[rb.reservationId].conflictQty, 2)
        equal(byId[rb.reservationId].updatedAt, 1001)
        equal(byId[rg.reservationId].reservedQty, 5)
        equal(#reservation.expire(loaded, 1300), 3)
    end)
end)

test("Demand delivery receipt survives each save boundary and stale links cannot credit new or redirected demand", function()
    withFile(function(path)
        local store = demand.newStore()
        local old = assert(demand.submit(store, request(nil), 1000))
        local nextOrder = assert(demand.submit(store, request(nil), 1001))
        local allocs, replay, err = demand.allocateDelivery(store, "Ingot", a, 7, { old.demandId }, 1002, "P_1002:7")
        assert(not replay and not err)
        equal(#allocs, 1)
        equal(allocs[1].granted, 5)
        assert(allocs[1].completed)
        equal(demand.getStatus(store, nextOrder.demandId).completedQty, 0)
        assert(demand.write(path, store))
        local loaded, loadErr = demand.read(path)
        assert(loaded and not loadErr, loadErr)
        local retry, didReplay = demand.allocateDelivery(loaded, "Ingot", a, 7, { old.demandId }, 1003, "P_1002:7")
        assert(didReplay)
        equal(retry[1].demandId, old.demandId)
        equal(select(3, demand.allocateDelivery(loaded, "Ingot", a, 8, { old.demandId }, 1003, "P_1002:7")),
            "receipt_conflict")
        assert(demand.update(loaded, nextOrder.demandId, { deliveryCamp = b }, 1004))
        equal(#demand.allocateDelivery(loaded, "Ingot", a, 5, { nextOrder.demandId }, 1005, "P_1005:5"), 0)
        equal(demand.getStatus(loaded, nextOrder.demandId).completedQty, 0)
    end)
end)

test("Paused batches reject ambient, untrusted, stale and out-of-scope delivery", function()
    local store, req = demand.newStore(), request()
    req.deliveryCamp, req.deadlineAt = a, 1010
    local id = assert(demand.submit(store, req, 1000)).demandId
    assert(demand.pause(store, id, 1001))
    equal(#demand.allocateDelivery(store, "Ingot", a, 1, { id }, 1002, "default"), 0)
    equal(#demand.allocateDelivery(store, "Ingot", a, 1, { id }, 1002, "truthy", 1), 0)
    equal(#demand.allocateDelivery(store, "Ingot", a, 1, { id }, 1002, nil, true), 0)
    equal(#demand.allocateDelivery(store, "Ingot", a, 1, nil, 1002, "ambient", true), 0)
    equal(#demand.allocateDelivery(store, "Ingot", a, 1, {}, 1002, "empty", true), 0)
    equal(#demand.allocateDelivery(store, "Ingot", a, 1, { id .. "0" }, 1002, "stale", true), 0)
    equal(#demand.allocateDelivery(store, "Ore", a, 1, { id }, 1002, "item", true), 0)
    equal(#demand.allocateDelivery(store, "Ingot", b, 1, { id }, 1002, "camp", true), 0)
    equal(#demand.allocateDelivery(store, "Ingot", a, 1, { id }, 1010, "late", true), 0)
    equal(demand.getStatus(store, id).completedQty, 0)

    local cancelled = assert(demand.submit(store, request(), 1011)).demandId
    assert(demand.cancel(store, cancelled, 1011))
    local player, maintain = request(), request()
    player.sourceMod, maintain.mode = "player", "maintain"
    local playerId = assert(demand.submit(store, player, 1011)).demandId
    local maintainId = assert(demand.submit(store, maintain, 1011)).demandId
    assert(demand.pause(store, playerId, 1012))
    assert(demand.pause(store, maintainId, 1012))
    equal(#demand.allocateDelivery(store, "Ingot", a, 15, { cancelled, playerId, maintainId }, 1013, "other", true), 0)
end)

test("Verified linked receipts advance a paused external batch once without restarting it", function()
    withFile(function(path)
        local store = demand.newStore()
        local id = assert(demand.submit(store, request(), 1000)).demandId
        local other = assert(demand.submit(store, request(), 1000)).demandId
        assert(demand.pause(store, id, 1001))
        assert(demand.pause(store, other, 1001))
        equal(#demand.allocateDelivery(store, "Ingot", a, 2, { id }, 1002, "old"), 0)
        local partial, replay = demand.allocateDelivery(store, "Ingot", a, 2, { [id] = true }, 1003, "move:1", true)
        equal(#partial, 1)
        assert(not replay and not partial[1].completed)
        equal(partial[1].granted, 2)
        equal(demand.getStatus(store, id).status, "paused")
        assert(demand.write(path, store))
        local loaded, err = demand.read(path)
        assert(loaded and not err, err)
        local empty, oldReplay = demand.allocateDelivery(loaded, "Ingot", a, 2, { id }, 1004, "old", true)
        assert(oldReplay and #empty == 0)
        local retry, didReplay = demand.allocateDelivery(loaded, "Ingot", a, 2, { id }, 1004, "move:1")
        assert(didReplay and retry[1].granted == 2)
        equal(demand.getStatus(loaded, id).completedQty, 2)
        equal(demand.getStatus(loaded, id).status, "paused")
        equal(#demand.compilePlannerGoals(loaded, {}, snapshot(2, 0), 1004), 0)
        local final = demand.allocateDelivery(loaded, "Ingot", a, 5, { id }, 1005, "prod:P_1:5", true)
        equal(#final, 1)
        equal(final[1].granted, 3)
        assert(final[1].completed)
        equal(demand.getStatus(loaded, id).status, "completed")
        equal(demand.getStatus(loaded, other).completedQty, 0)
    end)
end)

test("Reservation settlement cannot commit twice across restart and reconciles partial success", function()
    withFile(function(path)
        local store = reservation.newStore()
        local held = assert(reservation.reserve(store, snapshot(12, 0), request(nil), 1000))
        local result = assert(reservation.commit(store, held.reservationId, 2, 1001, "T_1001:2"))
        equal(result.reservedQty, 3)
        equal(result.committedQty, 2)
        assert(reservation.write(path, store))
        local loaded, err = reservation.read(path)
        assert(loaded and not err, err)
        local replay, commitErr, didReplay = reservation.commit(loaded, held.reservationId, 2, 1002, "T_1001:2")
        assert(didReplay and not commitErr)
        equal(replay.reservedQty, 3)
        equal(replay.committedQty, 2)
        equal(select(2, reservation.commit(loaded, held.reservationId, 3, 1003, "T_1001:2")), "receipt_conflict")
        equal(assert(reservation.commit(loaded, held.reservationId, 3, 1003, "T_1001:5")).committedQty, 5)
    end)
end)

test("A newly started same-item player batch rejects delivery linked to the previous batch after reload", function()
    withFile(function(path)
        local goals, store = {}, demand.newStore()
        local demandId = goal.playerDemandId or function(g) return "plr:" .. g.id end
        local _, first = goal.upsert(goals, a, "Ingot", 100, { batchCount = 100, baseStock = 0, newBatch = true })
        demand.syncFromPlayerGoals(store, goals, snapshot(0, 0), 1000)
        local firstId = demandId(first)
        equal(#demand.allocateDelivery(store, "Ingot", a, 100, { firstId }, 1001), 1)
        first.completed = true
        demand.syncFromPlayerGoals(store, goals, snapshot(100, 0), 1001)
        local _, second = goal.upsert(goals, a, "Ingot", 150, { batchCount = 50, baseStock = 100, completed = false, newBatch = true })
        local secondId = demandId(second)
        assert(firstId ~= secondId)
        demand.syncFromPlayerGoals(store, goals, snapshot(100, 0), 1002)
        equal(demand.getStatus(store, secondId).completedQty, 0)
        assert(goal.write(path, goals))
        local saved = assert(goal.read(path))
        equal(demandId(saved[1]), secondId)
        equal(#demand.allocateDelivery(store, "Ingot", a, 10, { firstId }, 1003), 0)
        equal(demand.getStatus(store, secondId).completedQty, 0)
    end)
end)

test("Journal distinguishes unreadable primary or recovery file from a genuinely new profile", function()
    withFile(function(path)
        local open = io.open
        local inaccessible = path
        local ok, err = xpcall(function()
            io.open = function(name, ...)
                if name == inaccessible then return nil, "permission denied", 13 end
                return open(name, ...)
            end
            equal(journal.read(path), nil)
            inaccessible = path .. ".previous"
            equal(journal.read(path), nil)
            inaccessible = nil
            assert(journal.read(path))
        end, debug.traceback)
        io.open = open
        assert(ok, err)
    end)
end)

test("V4 round-trips a production receipt and rejects corrupt numeric metadata without throwing", function()
    withFile(function(path)
        local record = { orderId = "P_replay", kind = "P", item = "Ingot", recipe = "Recipe", first = a, second = b,
            count = 8, delivered = 3, baseline = 5, seen = true, startedAt = 20, pendingAllocation = 3, allocationAt = 21 }
        assert(journal.write(path, { P_replay = record }))
        local loaded = assert(journal.read(path)).P_replay
        equal(loaded.pendingAllocation, 3)
        equal(loaded.allocationAt, 21)
        equal(loaded.delivered, 3)
        local file = assert(io.open(path, "rb")); local valid = file:read("*a"); file:close()
        local wrong = valid:gsub('"pendingAllocation":3', '"pendingAllocation":"3"')
        assert(wrong ~= valid)
        put(path, wrong)
        local bad, reason = journal.read(path)
        equal(bad, nil)
        assert(reason, "invalid V4 must report a recovery error")
    end)
end)

test("A failed file replacement preserves the last committed bytes", function()
    withFile(function(path)
        assert(util.atomicReplace(path, "old"))
        assert(util.atomicReplace(path, "current"))
        local rename = os.rename
        os.rename = function(from, to)
            if from == path .. ".tmp" and to == path then return nil, "fault at commit" end
            return rename(from, to)
        end
        local callOk, wrote, reason = pcall(util.atomicReplace, path, "uncommitted")
        os.rename = rename
        assert(callOk and not wrote and tostring(reason):find("fault at commit", 1, true), reason)
        local content, state = util.readTsvLines(path)
        equal(state, "ok")
        equal(content[1], "current")
        local open = io.open
        local tempWrite = false
        io.open = function(name, mode)
            if name == path and mode == "rb" then return nil, "sharing violation", 13 end
            if name == path .. ".tmp" and mode == "wb" then tempWrite = true end
            return open(name, mode)
        end
        callOk, wrote = pcall(util.atomicReplace, path, "locked")
        io.open = open
        assert(callOk and not wrote)
        equal(tempWrite, false)
    end)
end)

test("A known pending receipt defers only its own deadline transition", function()
    local store = demand.newStore()
    local camp = ("1"):rep(32)
    local pending = assert(demand.submit(store,
        { sourceMod = "deadline_test", itemId = "Ingot", deliveryCamp = camp, quantity = 10, deadlineAt = 110 }, 100))
    local unrelated = assert(demand.submit(store,
        { sourceMod = "deadline_test", itemId = "Ore", deliveryCamp = camp, quantity = 10, deadlineAt = 110 }, 100))
    local expired = demand.expireDeadlines(store, 112, { [pending.demandId] = true })
    equal(#expired, 1)
    equal(expired[1].demandId, unrelated.demandId)
    equal(store.byId[pending.demandId].status, "pending")
    local allocs = demand.allocateDelivery(store, "Ingot", camp, 4, { pending.demandId }, 109, "plan:T_before_end")
    equal(#allocs, 1)
    equal(allocs[1].completedQty, 4)
    local remaining = demand.expireDeadlines(store, 113)
    equal(#remaining, 1)
    equal(remaining[1].completedQty, 4)
end)

test("New player batches plan only their undelivered quantity; legacy stock targets stay unchanged", function()
    local store = demand.newStore()
    local camp = ("1"):rep(32)
    local g = { campId = camp, itemId = "Ingot", target = 10, baseStock = 0,
        batchId = "1-00000001", batchCount = 10, deliveredQty = 4 }
    local current = { Ingot = 0 }
    local snap = { campById = { [camp] = { id = camp, stock = current } } }
    equal(demand.compilePlannerGoals(store, { g }, snap, 100)[1].target, 6)
    current.Ingot = 100
    equal(demand.compilePlannerGoals(store, { g }, snap, 100)[1].target, 106)
    equal(g.target, 10)
    g.batchId, g.deliveredQty = nil, nil
    equal(demand.compilePlannerGoals(store, { g }, snap, 100)[1].target, 10)
end)

test("An expired clock never plans new work even while a known receipt defers expiration", function()
    local store = demand.newStore()
    local camp = ("2"):rep(32)
    local req = assert(demand.submit(store,
        { sourceMod = "deadline_test", itemId = "Ingot", deliveryCamp = camp, quantity = 10, deadlineAt = 110 }, 100))
    equal(#demand.compilePlannerGoals(store, {}, {}, 109), 1)
    equal(#demand.expireDeadlines(store, 110, { [req.demandId] = true }), 0)
    equal(#demand.compilePlannerGoals(store, {}, {}, 110), 0)
    equal(store.byId[req.demandId].status, "pending")
end)

test("Native collection freezes only matching, schedulable final batches", function()
    local store = demand.newStore()
    local a, b = ("1"):rep(32), ("2"):rep(32)
    local function submit(item, camp, mode, priority, deadline)
        return assert(demand.submit(store, {
            sourceMod = "collector", itemId = item, deliveryCamp = camp, quantity = 5,
            mode = mode, priority = priority, deadlineAt = deadline,
        }, 100)).demandId
    end
    local covered = submit("Ore", a, "batch", 1)
    local localBatch = submit("Ore", a, "batch", 0)
    local wildcard = submit("Ore", "*", "batch", -1)
    local paused = submit("Ore", a, "batch", 1)
    assert(demand.pause(store, paused, 102))
    submit("Ore", b, "batch", 1)
    submit("Ore", a, "maintain", 1)
    submit("Ingot", a, "batch", 1)
    submit("Ore", a, "batch", 1, 110)
    local links = demand.collectableBatchIds(store, "Ore", a, 5, 111, { [covered] = true })
    equal(#links, 1); equal(links[1], localBatch)
    local more = demand.collectableBatchIds(store, "Ore", a, 9, 111, { [covered] = true })
    equal(#more, 2); equal(more[1], localBatch); equal(more[2], wildcard)
end)

test("Exact already-moved cargo can settle a paused versioned player batch without resuming it", function()
    local store = demand.newStore()
    local camp = ("3"):rep(32)
    local locked = { campId = camp, itemId = "Ore", batchId = "8-00000001",
        baseStock = 0, target = 10, batchCount = 10, enabled = false }
    local legacy = { campId = "*", itemId = "Ore", baseStock = 0, target = 10, batchCount = 10, enabled = false }
    local linked, old = goal.playerDemandId(locked), goal.playerDemandId(legacy)
    demand.syncFromPlayerGoals(store, { locked, legacy }, {}, 100)
    local receipts = demand.allocateDelivery(store, "Ore", camp, 4, {linked, old}, 101, "plan:T_paused", true)
    equal(#receipts, 1)
    equal(receipts[1].demandId, linked)
    equal(store.byId[linked].completedQty, 4)
    equal(store.byId[linked].status, "paused")
    equal(store.byId[old].completedQty, 0)
    equal(#demand.allocateDelivery(store, "Ore", camp, 1, nil, 101, "plan:T_unlinked", true), 0)
end)

test("A temporarily unobservable station holds only its linked demands", function()
    local store = demand.newStore()
    local a, b = ("1"):rep(32), ("2"):rep(32)
    local goals = {
        { campId = a, itemId = "Ingot", target = 10, batchCount = 10, batchId = "a1" },
        { campId = b, itemId = "Ingot", target = 10, batchCount = 10, batchId = "b1" },
    }
    demand.syncFromPlayerGoals(store, goals, {}, 100)
    local snap = { heldNativeDemandIds = { [goal.playerDemandId(goals[1])] = true } }
    local planned = demand.compilePlannerGoals(store, goals, snap, 101)
    equal(#planned, 1); equal(planned[1].campId, b)
    local ext = assert(demand.submit(store,
        { sourceMod = "collector", itemId = "Ingot", deliveryCamp = "*", quantity = 10 }, 100))
    snap.heldNativeDemandIds[ext.demandId] = true
    planned = demand.compilePlannerGoals(store, goals, snap, 101)
    equal(#planned, 1); equal(planned[1].campId, b)
    snap.heldNativeDemandIds = nil
    equal(#demand.compilePlannerGoals(store, goals, snap, 102), 3)
end)

test("Chinese metadata keeps complete UTF-8 characters at the 128-byte limit", function()
    local store = demand.newStore()
    local rec = assert(demand.submit(store, {
        sourceMod = "utf8_test", itemId = "Ore", quantity = 1, meta = { label = ("铁"):rep(43) },
    }, 100))
    equal(#rec.meta.label, 126)
    equal(utf8.len(rec.meta.label), 42)
end)

if failed ~= 0 then error(("%d passed, %d failed"):format(passed, failed), 0) end
print(("%d ledger regression cases passed (Lua 5.4)"):format(passed))
