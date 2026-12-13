package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local service = require("industrial_service")
local demand = require("industrial_demand")
local reservation = require("industrial_reservation")
local events = require("industrial_events")

local passed, failed = 0, 0
local function test(label, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        passed = passed + 1
        print("PASS " .. label)
    else
        failed = failed + 1
        print("FAIL " .. label .. "\n" .. err)
    end
end
local function equal(actual, expected)
    assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
end
local function code(resp, expected)
    equal(resp.ok, false)
    equal(resp.error.code, expected)
end
local function params(fields)
    local request = { sourceCamp = "A", destCamp = "B", itemId = "Ore", amount = 20, sourceMod = "one" }
    for key, value in pairs(fields or {}) do request[key] = value end
    return request
end
local function fixture()
    local a, b = { id = "A", stock = { Ore = 100 } }, { id = "B", stock = {} }
    local w = {
        d = demand.newStore(), r = reservation.newStore(), requests = {}, deliveries = {}, gt = true, now = 1000,
        snapshot = { camps = { a, b }, campById = { A = a, B = b }, stock = { Ore = 100 } },
    }
    local shared = {}
    w.modRef = {
        GetSharedVariable = function(_, k) return shared[k] end,
        SetSharedVariable = function(_, k, v) shared[k] = v end,
    }
    w.deps = {
        sessionToken = "sess_a", state = "ready", modRef = w.modRef,
        inGameThread = function() return w.gt end, nowFn = function() return w.now end,
        getDemandStore = function() return w.d end, getReservationStore = function() return w.r end,
        getSnapshot = function() return w.snapshot end, getDeliveries = function() return w.deliveries end,
        getTransferRequests = function() return w.requests end,
        getEventBus = function() return w.bus end,
        enqueueTransfer = function(request)
            local id = "xfr_" .. tostring(#w.requests + 1) .. "_one"
            if w.requests[id] then error("enqueued twice") end
            request.transferRequestId, request.status, request.moved = id, "queued", 0
            w.requests[id] = request
            return { transferRequestId = id, status = request.status }
        end,
    }
    w.bus = events.newBus({ sessionToken = "sess_a" })
    function w:restart(token)
        self.deps.sessionToken = token or self.deps.sessionToken
        self.svc = service.new(self.deps)
        assert(service.publishDiscovery(self.svc, self.modRef))
    end
    function w:rpc(source, method, args, reqId)
        local client = service.createModRefClient(self.modRef, source)
        return assert(client:callSync(method, args, function()
            service.pumpRpc(self.svc, self.modRef, self.now)
        end, { reqId = reqId }))
    end
    w:restart()
    return w
end

test("S03 snapshots nested mutation arguments and exposes their final result", function()
    local w = fixture()
    local d = assert(w.svc.SubmitDemand({ sourceMod = "one", itemId = "Ore", quantity = 20 }).data)
    local mutation = { demandId = d.demandId, sourceMod = "one", changes = { quantity = 30 } }
    w.gt = false
    local entry = assert(w.svc.UpdateDemand(mutation).data)
    equal(entry.queued, true)
    mutation.changes.quantity = 75
    local queued = assert(w.svc.GetDemandStatus({ mutationId = entry.mutationId }).data)
    equal(queued.status, "queued")
    equal(w.d.byId[d.demandId].quantity, 20)
    equal(service.pumpMutations(w.svc), 1)
    local result = assert(w.svc.GetDemandStatus({ mutationId = entry.mutationId }).data)
    equal(result.status, "completed")
    equal(result.response.ok, true)
    equal(result.response.data.demand.quantity, 30)
    result.response.data.demand.quantity = 88
    equal(w.svc.GetDemandStatus({ mutationId = entry.mutationId }).data.response.data.demand.quantity, 30)
end)

test("S04 RPC reqIds are isolated by source and reject changed requests", function()
    local w = fixture()
    local a = w:rpc("one", "SubmitDemand", { itemId = "Ore", quantity = 20 }, "same")
    equal(a.ok, true)
    local b = w:rpc("two", "SubmitDemand", { itemId = "Ore", quantity = 40 }, "same")
    equal(b.ok, true)
    assert(a.data.demandId ~= b.data.demandId)
    equal(b.data.demand.sourceMod, "two")
    local duplicate = w:rpc("one", "SubmitDemand", nil, "same")
    equal(duplicate.data.demandId, a.data.demandId)
    code(w:rpc("one", "SubmitDemand", { itemId = "Ore", quantity = 21 }, "same"), "idempotency_conflict")
    code(w:rpc("one", "CancelDemand", {}, "same"), "idempotency_conflict")
end)

test("S06 and S07 demand and reservation mutation checks enforce caller ownership", function()
    local w = fixture()
    local d = w.svc.SubmitDemand({ sourceMod = "one", itemId = "Ore", quantity = 20 }).data.demandId
    local r = w.svc.ReserveResources({ sourceMod = "one", itemId = "Ore", campId = "A", quantity = 10 }).data.reservation
    code(w.svc.CancelDemand({ sourceMod = "two", demandId = d }), "forbidden_demand")
    code(w.svc.UpdateDemand({ sourceMod = "two", demandId = d, changes = { quantity = 30 } }), "forbidden_demand")
    code(w:rpc("two", "UpdateDemand", { sourceMod = "one", demandId = d, changes = { quantity = 30 } }, "two_d"), "source_mod_mismatch")
    code(w:rpc("two", "CommitReservation", { reservationId = r.reservationId, amount = 3 }, "two_r"), "forbidden_reservation")
    code(w.svc.ReleaseReservation({ sourceMod = "player", reservationId = r.reservationId }), "forbidden_reservation")
    equal(w.d.byId[d].quantity, 20)
    equal(w.r.byId[r.reservationId].reservedQty, 10)
    code(w.svc.ReserveResources({ sourceMod = "player", itemId = "Ore", quantity = 5 }), "forbidden_reservation")
    equal(w:rpc("one", "CommitReservation", { reservationId = r.reservationId, amount = 3 }, "one_r").ok, true)
    equal(w.svc.ReleaseReservation(r.reservationId).ok, true)
end)

test("S02 S04 S05 durably accepted transfer keys survive reload and are checked before changing stock", function()
    local w = fixture()
    local request = params({ idempotencyKey = "one-transfer" })
    local original = assert(w.svc.RequestTransfer(request).data)
    local record = assert(w.requests[original.transferRequestId])
    record.moved, record.status = 8, "partial"
    w.snapshot.incomplete = true
    w:restart("sess_new")
    local replay = assert(w.svc.RequestTransfer(request).data)
    equal(replay.transferRequestId, original.transferRequestId)
    equal(replay.status, "partial")
    equal(replay.moved, 8)
    equal(replay.deduplicated, true)
    request.amount = 21
    code(w.svc.RequestTransfer(request), "idempotency_conflict")
    local view = assert(w.svc.GetDemandStatus({ transferRequestId = original.transferRequestId, sourceMod = "one" }).data)
    equal(view.transfer.status, "partial")
    equal(view.transfer.moved, 8)
    code(w.svc.GetDemandStatus({ transferRequestId = original.transferRequestId, sourceMod = "two" }), "forbidden_transfer")
end)

test("R02 and R04 a specified reservation constrains quantity, age, demand and in-flight release", function()
    local w = fixture()
    local d = w.svc.SubmitDemand({ sourceMod = "one", itemId = "Ore", quantity = 20, deliveryCamp = "B" }).data.demandId
    local r = w.svc.ReserveResources({ sourceMod = "one", itemId = "Ore", campId = "A", quantity = 10, demandId = d, ttlSec = 30 }).data.reservation
    local id = r.reservationId
    code(w.svc.RequestTransfer(params({ reservationId = id, demandId = d, amount = 11 })), "insufficient_reserved_stock")
    code(w.svc.RequestTransfer(params({ reservationId = id, amount = 1 })), "reservation_mismatch")
    code(w.svc.RequestTransfer(params({ demandId = d, destCamp = "C", amount = 1 })), "demand_mismatch")
    w.r.inFlight[id] = true
    code(w.svc.ReleaseReservation(id), "reservation_in_flight")
    code(w.svc.CommitReservation(id, 1), "reservation_in_flight")
    w.r.inFlight[id] = nil
    w.now = w.now + 30
    code(w.svc.RequestTransfer(params({ reservationId = id, demandId = d, amount = 1 })), "reservation_not_active")
    equal(next(w.requests), nil)
end)

test("Expired reservations reject fresh commits but still settle an in-flight receipt exactly once", function()
    local w = fixture()
    local r = w.svc.ReserveResources({ sourceMod = "one", itemId = "Ore", campId = "A", quantity = 10, ttlSec = 30 }).data.reservation
    local id = r.reservationId
    w.now = r.expiresAt
    local seq = w.bus.seq
    code(w.svc.CommitReservation(id, 4), "reservation_not_active")
    equal(w.r.byId[id].reservedQty, 10)
    equal(w.r.byId[id].committedQty, 0)
    equal(w.bus.seq, seq)
    w.r.inFlight[id] = true
    equal(assert(reservation.commit(w.r, id, 4, w.now, "T_1029:4")).committedQty, 4)
    w.r.inFlight[id] = nil
    reservation.expire(w.r, w.now)
    local replay, _, repeated = reservation.commit(w.r, id, 4, w.now + 1, "T_1029:4")
    equal(repeated, true)
    equal(replay.committedQty, 4)
end)

test("S09 and S10 preserve active deliveries and release reservations when changing destination before submission", function()
    local w = fixture()
    local d = w.svc.SubmitDemand({ sourceMod = "one", itemId = "Ore", quantity = 20, deliveryCamp = "B" }).data.demandId
    local r = w.svc.ReserveResources({ sourceMod = "one", itemId = "Ore", campId = "A", quantity = 10, demandId = d }).data.reservation
    w.deliveries[1] = { kind = "P", item = "Ore", demandIds = { d } }
    code(w.svc.UpdateDemand(d, { deliveryCamp = "A" }), "demand_in_flight")
    code(w.svc.PauseDemand(d), "demand_in_flight")
    code(w.svc.CancelDemand(d), "demand_in_flight")
    w.deliveries[1] = nil
    local result = assert(w.svc.UpdateDemand(d, { deliveryCamp = "A" }).data)
    equal(result.demand.deliveryCamp, "A")
    equal(result.releasedReservations, 1)
    equal(w.r.byId[r.reservationId].status, "released")
end)

test("P04 save failures suppress success and events and freeze further mutations", function()
    local w = fixture()
    w.deps.onDemandMutated = function() return false, "write failed" end
    local seq = w.bus.seq
    code(w.svc.SubmitDemand({ sourceMod = "one", itemId = "Ore", quantity = 20 }), "persistence_failed")
    equal(w.bus.seq, seq)
    w.deps.onDemandMutated = function() return true end
    code(w.svc.SubmitDemand({ sourceMod = "two", itemId = "Ore", quantity = 20 }), "persistence_failed")
    w:restart("sess_new")
    w.deps.onReservationMutated = function() error("write failed") end
    code(w.svc.ReserveResources({ sourceMod = "one", itemId = "Ore", campId = "A", quantity = 10 }), "persistence_failed")
    equal(w.bus.seq, seq)
end)

test("I03 and I04 inventory keeps readable buffers separate from usable stock", function()
    local w = fixture()
    w.snapshot.stations = {
        { camp = "A", outputItem = "Ore", outputCount = 4, outputKnown = true },
    }
    w.snapshot.gatherers = {
        { camp = "B", outputItem = "Coal", outputCount = 3, outputKnown = true, outputStock = { Coal = 3, Ore = 6 } },
    }
    w.snapshot.campById.B.storageError = "container unavailable"
    w.snapshot.unavailableCamps = { C = "camp_unavailable" }
    w.snapshot.guildStorage = { status = "known", stock = { Ore = 10, PrivateExample = 5 } }
    local view = assert(w.svc.GetInventory({ itemId = "Ore" }).data)
    equal(view.guildShared.status, "known")
    equal(view.guildShared.quantity, 10)
    equal(view.guildShared.stock, nil)
    equal(view.byCamp.A.actual, 100)
    equal(view.byCamp.A.known, true)
    equal(view.byCamp.A.stationBuffered, 4)
    equal(view.byCamp.B.gathererBuffered, 6)
    equal(view.byCamp.B.actual, 0)
    equal(view.byCamp.B.known, false)
    equal(view.byCamp.C.known, false)
    equal(view.item.known, false)
    local localView = assert(w.svc.GetInventory({ itemId = "Ore", campId = "A" }).data)
    equal(localView.guildShared, nil)
    local allView = assert(w.svc.GetInventory({}).data)
    equal(allView.guildShared.stock.Ore, 10)
end)

test("Shared player floors ignore batch and disabled goals without dropping per-base maxima", function()
    local a = ("1"):rep(32)
    local floors = reservation.playerSafetyFloors({
        { campId = "*", itemId = "Ore", target = 12 },
        { campId = a, itemId = "Ore", target = 7 },
        { campId = a, itemId = "Ore", target = 9.9 },
        { campId = a, itemId = "Ore", target = 200, batchCount = 10 },
        { campId = a, itemId = "Ore", target = 300, enabled = false },
    })
    equal(floors.global.Ore, 12)
    equal(floors.byCamp[a].Ore, 9)
    equal(reservation.playerSafetyFloors({}), nil)
end)

print(("%d service cases passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
