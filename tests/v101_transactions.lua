package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path
local game = require("industrial_game")
local journal = require("industrial_journal")
local passed, failed = 0, 0
local function test(name, f)
    local ok, err = xpcall(f, debug.traceback)
    if ok then passed = passed + 1; print("PASS " .. name)
    else failed = failed + 1; print("FAIL " .. name .. "\n" .. err) end
end
local function eq(a, b)
    assert(a == b, ("expected %s, got %s"):format(tostring(b), tostring(a)))
end
local function valid() return true end
local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
local function id(n) return game.guid(guid(n)) end
local function withFile(fn)
    local p = assert(os.getenv("TEMP") or os.getenv("TMP")) .. "\\pic_orders_" .. os.time() .. "_" .. math.random(10000000)
    local ok, err = xpcall(function() fn(p) end, debug.traceback)
    for _, s in ipairs({"", ".tmp", ".previous"}) do os.remove(p .. s) end
    assert(ok, err)
end
local function order()
    local record = { orderId = "Ingot", txnId = "P_123_4", kind = "P", item = "Ingot", count = 50, delivered = 0,
        first = id(3), second = id(1), startedAt = 100, storageKey = id(11), baseline = 100,
        seen = true, recipe = "recipe", demandIds = {"d1"}, collected = 0 }
    local st = { id = id(3), camp = id(1), activeRecipe = "recipe", queueItem = "Ingot", queueCount = 50,
        idle = false, outputCount = 0, outputKnown = true, outputContainerId = id(44), outputSlotIndex = 0 }
    local camp = { id = id(1), stock = { Ingot = 100 }, storageKey = id(11) }
    local snap = { campById = { [id(1)] = camp }, stationIds = { [id(3)] = st }, storage = {
        [id(11)] = { camp = id(1), stock = { Ingot = 100 } } } }
    return record, snap, st, camp
end
test("O02 seen queue cancelled and unrelated same-item deposit cannot settle", function()
    local rec, snap, st, camp = order()
    journal.observe(rec, snap, 100)
    st.activeRecipe, st.queueCount, st.idle = nil, 0, true
    camp.stock.Ingot = 150
    local state, _, delta = journal.observe(rec, snap, 105)
    assert(state ~= "received", "a matching stock increment alone is not a receipt")
    eq(delta, 0)
    eq(rec.delivered, 0)
end)
test("O01 O03 O04 verified station receipts survive immediate consumption and do not count twice", function()
    local rec, snap, st, camp = order()
    rec.seen = false
    st.activeRecipe, st.queueCount, st.idle = nil, 0, true
    rec.collected = 20
    local _, _, delta = journal.observe(rec, snap, 102)
    eq(delta, 20)
    eq(select(3, journal.observe(rec, snap, 105)), 0)
    rec.collected, camp.stock.Ingot = 50, 80
    local state, _, final = journal.observe(rec, snap, 107)
    eq(state, "received"); eq(final, 30); eq(rec.delivered, 50)
end)
test("O04 native buffered pickups match positive deltas across intervening consumption", function()
    local rec, snap, st, camp = order()
    st.queueCount, st.outputItem, st.outputCount = 0, "Ingot", 50
    journal.observe(rec, snap, 100)
    st.outputCount, camp.stock.Ingot = 30, 120
    eq(select(3, journal.observe(rec, snap, 105)), 20)
    camp.stock.Ingot = 100
    eq(select(3, journal.observe(rec, snap, 106)), 0)
    st.idle, st.activeRecipe, st.outputCount, camp.stock.Ingot = true, nil, 0, 130
    local status, _, delta = journal.observe(rec, snap, 110)
    eq(status, "received"); eq(delta, 30)
end)
test("O04 verified active pickup and passive haul do not overlap or lose distinct units", function()
    local rec, snap, st, camp = order()
    rec.count, st.queueCount, st.outputItem, st.outputCount = 6, 0, "Ingot", 6
    journal.observe(rec, snap, 100)
    st.outputCount, camp.stock.Ingot = 4, 102
    eq(select(3, journal.observe(rec, snap, 105)), 2)
    assert(journal.recordCollection(rec, 3))
    st.outputCount, camp.stock.Ingot = 1, 105
    eq(select(3, journal.observe(rec, snap, 110)), 3)
    eq(rec.delivered, 5)
    eq(select(3, journal.observe(rec, snap, 111)), 0)
    st.outputCount, camp.stock.Ingot = 0, 106
    local status, _, qty = journal.observe(rec, snap, 113)
    eq(status, "received"); eq(qty, 1); eq(rec.delivered, 6)
end)
test("O10 empty native slot after manual removal is not phantom production or stock credit", function()
    local rec, snap, st, camp = order()
    rec.count, st.queueCount, st.outputItem, st.outputCount = 10, 1, "Ingot", 9
    journal.observe(rec, snap, 100)
    st.idle, st.queueCount, st.activeRecipe, st.outputItem, st.outputCount = true, 0, nil, nil, 0
    local first, pending, delta = journal.observe(rec, snap, 105)
    eq(first, "checking_native_end"); eq(pending, nil); eq(delta, 0)
    local next, pending2, delta2 = journal.observe(rec, snap, 108)
    eq(next, "native_ended"); eq(pending2, nil); eq(delta2, 0)
    eq(rec.manual, true); eq(rec.delivered, 0)
    eq(camp.stock.Ingot, 100)
end)

test("O10 a missing or unreadable station cannot pre-age native end confirmation", function()
    local rec, snap, st = order()
    journal.observe(rec, snap, 100)
    snap.stationIds[st.id] = nil
    eq(journal.observe(rec, snap, 103), "waiting")
    snap.stationIds[st.id] = st
    st.idle, st.queueCount, st.activeRecipe = true, 0, nil
    eq(journal.observe(rec, snap, 110), "checking_native_end")
    st.outputKnown = false
    assert(journal.observe(rec, snap, 111) ~= "native_ended")
    st.outputKnown = true
    eq(journal.observe(rec, snap, 115), "checking_native_end")
    eq(journal.observe(rec, snap, 116), "checking_native_end")
    eq(journal.observe(rec, snap, 117), "native_ended")
    eq(rec.delivered, 0)
end)

test("O10 reload preserves partial receipts but restarts native end confirmation", function()
    withFile(function(p)
        local rec, snap, st = order()
        journal.observe(rec, snap, 100)
        assert(journal.recordCollection(rec, 20))
        st.idle, st.queueCount, st.activeRecipe = true, 0, nil
        local status, _, delta = journal.observe(rec, snap, 105)
        eq(status, "checking_native_end"); eq(delta, 20)
        assert(journal.write(p, { Ingot = rec }))
        local restored = assert(journal.read(p)).Ingot
        eq(restored.bufferKey, rec.bufferKey); eq(restored.delivered, 20)
        eq(journal.observe(restored, snap, 110), "checking_native_end")
        eq(journal.observe(restored, snap, 111), "checking_native_end")
        local final, pending, extra = journal.observe(restored, snap, 112)
        eq(final, "native_ended"); eq(pending, nil); eq(extra, 0)
        eq(restored.delivered, 20); eq(restored.manual, true)
    end)
end)

test("O10 an empty sibling slot cannot confirm or age the original slot's end", function()
    local rec, snap, st, camp = order()
    journal.observe(rec, snap, 100)
    st.idle, st.queueCount, st.activeRecipe = true, 0, nil
    eq(journal.observe(rec, snap, 105), "checking_native_end")
    st.outputSlotIndex, camp.stock.Ingot = 1, 150
    eq(journal.observe(rec, snap, 108), "waiting")
    st.outputSlotIndex = 0
    eq(journal.observe(rec, snap, 110), "checking_native_end")
    eq(journal.observe(rec, snap, 111), "checking_native_end")
    eq(journal.observe(rec, snap, 112), "native_ended")
    eq(rec.delivered, 0)
end)

test("O10 managed order ignores hand pickup plus an unrelated deposit of the same item", function()
    withFile(function(path)
        local rec, snap, st, camp = order()
        rec.managedPickup, rec.count = true, 10
        st.queueCount, st.outputItem, st.outputCount = 0, "Ingot", 10
        journal.observe(rec, snap, 100)
        assert(journal.write(path, { Ingot = rec }))
        local restored = assert(journal.read(path)).Ingot
        eq(restored.managedPickup, true)
        journal.observe(restored, snap, 101)
        st.idle, st.queueCount, st.activeRecipe, st.outputItem, st.outputCount = true, 0, nil, nil, 0
        camp.stock.Ingot = 110
        local status, _, delta = journal.observe(restored, snap, 106)
        eq(status, "checking_native_end"); eq(delta, 0)
        eq(journal.observe(restored, snap, 108), "native_ended")
        eq(restored.delivered, 0)
    end)
end)

test("O04 managed order with no readable slot credits only direct collection", function()
    local rec, snap, st, camp = order()
    rec.managedPickup, rec.count = true, 10
    st.idle, st.outputKnown, st.queueCount, st.activeRecipe = true, false, 0, nil
    camp.stock.Ingot = 110
    local state, outstanding, delta = journal.observe(rec, snap, 105)
    eq(state, "waiting"); eq(outstanding, 10); eq(delta, 0)
    assert(journal.recordCollection(rec, 4))
    eq(select(3, journal.observe(rec, snap, 106)), 4)
    eq(select(3, journal.observe(rec, snap, 107)), 0)
    assert(journal.recordCollection(rec, 6))
    local final, _, lastDelta = journal.observe(rec, snap, 108)
    eq(final, "received"); eq(lastDelta, 6)
end)

test("O05 unrelated empty chest can rebase while a changed holding chest cannot", function()
    local rec, snap, st, camp = order()
    journal.observe(rec, snap, 100)
    camp.storageKey = id(11) .. "," .. id(12)
    snap.storage[id(12)] = { camp = id(1), stock = {} }
    eq(journal.observe(rec, snap, 110), "waiting"); eq(rec.storageKey, camp.storageKey)
    camp.storageKey = id(12)
    snap.storage[id(11)] = nil
    eq(journal.observe(rec, snap, 120), "topology")
    assert(rec.manual)
end)
test("O06 unloaded, unreadable and unknown queues freeze the missing timer", function()
    local rec, snap, st = order()
    st.queueCount, st.activeRecipe, st.idle = 0, nil, true
    eq(journal.observe(rec, snap, 110), "checking_native_end")
    snap.baseAvailability = { [id(1)] = "unloaded_or_inaccessible" }
    eq(journal.observe(rec, snap, 135), "unobservable")
    snap.baseAvailability = {}
    snap.unavailableDevices = { [st.id] = { reason = "device_state_unreadable" } }
    eq(journal.observe(rec, snap, 240), "unobservable")
    snap.unavailableDevices, st.queueUnknown = nil, true
    eq(journal.observe(rec, snap, 360), "unobservable")
    st.queueUnknown = nil
    eq(journal.observe(rec, snap, 500), "checking_native_end")
    assert(not rec.manual)
    eq(journal.observe(rec, snap, 501), "checking_native_end")
    eq(journal.observe(rec, snap, 503), "native_ended")
end)
test("P05 T07 transaction identities, reason and durable requests survive a round trip", function()
    withFile(function(p)
        local rec = order()
        rec.reasonCode, rec.manual = "external_conflict", true
        local req = { transferRequestId = "xfr_1_A", sourceMod = "A", itemId = "Ore", sourceCamp = id(1),
            destCamp = id(2), amount = 23, moved = 3, status = "partial", idempotencyKey = "r1" }
        assert(journal.write(p, { Ingot = rec }, { seq = 10, requests = { [req.transferRequestId] = req } }))
        local loaded, err, state = journal.read(p)
        assert(loaded, err); eq(loaded.Ingot.reasonCode, rec.reasonCode); eq(loaded.Ingot.txnId, rec.txnId)
        eq(state.seq, 10); eq(state.requests.xfr_1_A.moved, 3)
        local f = assert(io.open(p, "rb")); local content = f:read("*a"); f:close()
        local cut = assert(io.open(p, "wb")); cut:write(content:match("^[^\n]+\n")); cut:close()
        assert(not journal.read(p), "truncation must not unlock a profile")
    end)
end)
test("P07 v2 allows production plus one same-item transfer but rejects two T rows", function()
    withFile(function(p)
        local function line(kind, item)
            return table.concat({kind, item, id(1), id(2), 10, 0, 0, kind == "P" and "rec" or "-", 0, "", 0}, "\t")
        end
        assert(journal.replace(p, {"PalIndustrialJournal\t2", line("P", "Ore"), line("T", "Ore")}))
        local rec = assert(journal.read(p))
        eq(rec.Ore.kind, "P"); eq(rec[false].kind, "T")
        assert(journal.replace(p, {"PalIndustrialJournal\t2", line("T", "Ore"), line("T", "Ingot")}))
        assert(not journal.read(p))
    end)
end)
test("T legacy linked moves stay under review but never fabricate a receipt", function()
    withFile(function(path)
        local record = {
            orderId = "T_100_7", kind = "T", item = "Ingot", first = id(1), second = id(2),
            count = 10, delivered = 0, baseline = 0, startedAt = 100, manual = true,
            demandIds = { "dem_1_owner" },
            move = { source = id(11), destination = id(12), slot = 4, ticket = id(13),
                beforeSource = 20, beforeDestination = 0 },
        }
        assert(journal.write(path, { [false] = record }))
        local saved = assert(journal.read(path))[false]
        eq(journal.isLinkedPlannerTransfer(saved), true)
        eq(journal.plannerTransferReceiptId(saved), nil)

        local oldMove = saved.move
        saved.move = nil
        assert(journal.write(path, { [false] = saved }))
        local preTicket = assert(journal.read(path))[false]
        eq(journal.isLinkedPlannerTransfer(preTicket), true)
        eq(journal.plannerTransferReceiptId(preTicket), nil)
        preTicket.txnId, preTicket.delivered = preTicket.orderId, 4
        eq(journal.plannerTransferReceiptId(preTicket), nil)
        saved.move = oldMove

        saved.txnId, saved.delivered = saved.orderId, 4
        eq(journal.plannerTransferReceiptId(saved), "plan:T_100_7")
        saved.delivered = 11
        eq(journal.plannerTransferReceiptId(saved), nil)
    end)
end)

test("Only tagged, linked same-camp collection can be recovered as batch delivery", function()
    withFile(function(path)
        local record = {
            orderId = "T_100_collect_9", kind = "T", item = "Ore", first = id(1), second = id(1),
            txnId = "T_100_collect_9", count = 10, delivered = 4, baseline = 0, startedAt = 100, manual = true,
            demandIds = { "dem_1_owner" },
            move = { source = id(11), destination = id(12), slot = 4, ticket = id(13),
                beforeSource = 10, beforeDestination = 0 },
        }
        eq(journal.plannerTransferReceiptId(record), nil)
        record.reasonCode = "collect_unconfirmed"
        assert(journal.write(path, { [false] = record }))
        local restored = assert(journal.read(path))[false]
        eq(journal.plannerTransferReceiptId(restored), "plan:T_100_collect_9")
        restored.delivered = 0
        eq(journal.isLinkedPlannerTransfer(restored), true)
        eq(journal.plannerTransferReceiptId(restored), nil)
        restored.demandIds = {}
        eq(journal.isLinkedPlannerTransfer(restored), false)
    end)
end)

local function native()
    game.resetCaches()
    FName = function(s) return { ToString = function() return s end } end
    local function slot(c, index, n, item)
        return { IsValid = valid, IsMaxStack = function() return false end, StackCount = n,
            ItemId = { StaticId = FName(item or "Ore") },
            GetSlotId = function() return { ContainerId = { ID = guid(c) }, SlotIndex = index } end }
    end
    local function chest(c, slots)
        return { IsValid = valid, ItemSlotArray = slots, GetId = function() return { ID = guid(c) } end,
            GetItemStackCount64 = function(_, item)
                local sum = 0
                for _, s in ipairs(slots) do
                    if s.ItemId.StaticId:ToString() == item:ToString() then sum = sum + s.StackCount end
                end
                return sum
            end }
    end
    local from, into, spare = chest(11, {slot(11, 0, 4), slot(11, 1, 3)}), chest(12, {slot(12, 0, 1), slot(12, 1, 1, "Stone")}), chest(13, {slot(13, 0, 0)})
    local output = chest(44, {slot(44, 0, 2, "Stone"), slot(44, 1, 8)})
    local model = { IsValid = valid, GetInstanceId = function() return guid(3) end,
        GetBaseCampIdBelongTo = function() return guid(2) end, GetModelInstanceId = function() return guid(3) end,
        GetItemContainer = function() return output end }
    local ctx = { currentCamp = id(2), pc = {IsValid = valid, HasAuthority = valid},
        mapManager = { FindConcreteModel = function() return model end, FindModel = function() return { IsValid = valid } end } }
    local camp1, camp2 = { id = id(1), containers = {from} }, { id = id(2), containers = {into, spare} }
    local snap = { campById = {[id(1)] = camp1, [id(2)] = camp2} }
    local station = { id = id(3), camp = id(2), kind = "multi_product", model = model }
    local calls = {}
    local network = { IsValid = valid, RequestMoveToContainer_ToServer = function(_, ticket, dest, list)
        calls[#calls + 1] = { ticket = game.guid(ticket), dest = game.guid(dest.ID), slot = list[1].SlotId.SlotIndex, n = list[1].Num }
    end }
    StaticFindObject = function(path)
        if path:find("KismetGuidLibrary") then return { NewGuid = function() return guid(500 + #calls) end } end
        return { GetNetworkTransmitter = function() return { IsValid = valid, GetItem = function() return network end } end }
    end
    return ctx, snap, station, calls, from, into, spare
end
test("T04 I03 delayed multi-output collection submits the needed slot only once", function()
    local ctx, snap, station, calls = native()
    local evidence, item, count
    local result = game.collectStationOutput(ctx, snap, station, {
        preferredItem = "Ore",
        onBeforeRpc = function(i, n, e) item, count, evidence = i, n, e end,
    })
    eq(#calls, 1); eq(result, false); eq(item, "Ore"); eq(count, 8)
    eq(calls[1].slot, 1); eq(evidence.source, id(44)); eq(evidence.destination, id(12))
    eq(evidence.ticket, calls[1].ticket)
end)
test("T01 T03 T05 T07 capture one bounded slot, skip full destination before sending and do not retry 0/0", function()
    local ctx, snap, _, calls, _, into = native()
    into.ItemSlotArray[1].IsMaxStack = valid
    local request = { source = id(1), destination = id(2), item = "Ore", amount = 7 }
    local evidence
    local result = game.move(ctx, snap, request, function(n, e) eq(n, 4); eq(#calls, 0); evidence = e end)
    eq(result, false); eq(#calls, 1); eq(calls[1].dest, id(13))
    eq(evidence.source, id(11)); eq(evidence.destination, id(13)); eq(evidence.slot, 0)
    eq(evidence.beforeSource, 7); eq(evidence.beforeDestination, 0); eq(evidence.ticket, calls[1].ticket)
end)
test("T02 T08 delayed two-sided proof, zero, one-sided and missing container are distinguishable", function()
    local record = { kind = "T", item = "Ore", first = id(1), second = id(2), count = 4, startedAt = 100,
        move = { source = id(11), destination = id(12), slot = 0, ticket = id(500), beforeSource = 7, beforeDestination = 1 } }
    local source, dest = { camp = id(1), stock = {Ore = 7} }, { camp = id(2), stock = {Ore = 1} }
    local snap = { storage = {[id(11)] = source, [id(12)] = dest}, campById = { [id(1)] = {}, [id(2)] = {} } }
    eq(journal.observeMove(record, snap, 101), "waiting")
    source.stock.Ore = 4
    eq(journal.observeMove(record, snap, 105), "waiting")
    snap.storage[id(12)] = nil
    eq(journal.observeMove(record, snap, 200), "unobservable")
    snap.storage[id(12)] = dest
    dest.stock.Ore = 4
    local status, moved = journal.observeMove(record, snap, 220)
    eq(status, "partial"); eq(moved, 3)
    source.stock.Ore, dest.stock.Ore = 3, 5
    eq(journal.observeMove(record, snap, 225), "received")
    source.stock.Ore, dest.stock.Ore = 1, 7
    eq(journal.observeMove(record, snap, 227), "conflict")
end)
print(("%d transaction cases passed, %d failed"):format(passed, failed))
assert(failed == 0)
