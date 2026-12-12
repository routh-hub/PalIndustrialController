-- Run with Lua 5.4: tests/v101_migration.lua <module dir> <scratch dir> <phase>
-- Files used here are synthetic and must not be real profiles.
local moduleDir, scratch, phase = ...
assert(moduleDir and scratch and phase, "supply module path, isolated scratch directory and phase")
package.path = moduleDir .. "/?.lua;" .. package.path

local demand = require("industrial_demand")
local reservation = require("industrial_reservation")
local journal = require("industrial_journal")
local config = require("industrial_config")
local goal = require("industrial_goal")
local a, b = ("a"):rep(32), ("b"):rep(32)
local prefix = scratch .. "/synthetic-"
local oid = "Ingot"
local stamp = 1700400000
local ctx = { stock = { Ore = 30 }, campById = { [a] = { id = a, stock = { Ore = 30 } } } }
local profile = { sourceMod = "compat_test", itemId = "Ingot", deliveryCamp = a,
    quantity = 6, mode = "batch", idempotencyKey = "migration-demand" }
local material = { sourceMod = "compat_test", itemId = "Ore", campId = a,
    quantity = 10, idempotencyKey = "migration-reserve" }

local function equal(actual, expected)
    assert(actual == expected, ("expected %s, got %s in %s"):format(tostring(expected), tostring(actual), phase))
end
local function onlyEntry(store)
    local id, record = next(store.byId)
    assert(id and record and not next(store.byId, id))
    return record
end

if phase == "seed-v100" then
    local cfg = config.defaults()
    cfg.palAutoDispatch = false
    assert(config.write(prefix .. "config.tsv", cfg))
    assert(goal.write(prefix .. "goals.tsv", { { campId = a, itemId = "Ingot", target = 8, enabled = true } }))
    local ds, rs = demand.newStore(), reservation.newStore()
    local req = assert(demand.submit(ds, profile, stamp))
    material.demandId = req.demandId
    assert(reservation.reserve(rs, ctx, material, stamp))
    assert(demand.write(prefix .. "demands.tsv", ds))
    assert(reservation.write(prefix .. "reservations.tsv", rs))
    assert(journal.write(prefix .. "orders.tsv", { [oid] = {
        orderId = oid, kind = "P", item = oid, first = b, second = a, count = 3,
        delivered = 0, baseline = 0, seen = true, storageKey = "", recipe = "refine_ingot",
        startedAt = stamp, demandIds = { req.demandId },
    } }))
elseif phase == "upgrade" or phase == "verify-v100" or phase == "verify-candidate" then
    local orders = assert(journal.read(prefix .. "orders.tsv"))
    local order = assert(orders[oid])
    local ds = assert(demand.read(prefix .. "demands.tsv"))
    local rs = assert(reservation.read(prefix .. "reservations.tsv"))
    local d, res = onlyEntry(ds), onlyEntry(rs)
    equal(d.quantity, 6); equal(res.reservedQty, 10); equal(res.demandId, d.demandId)
    equal(order.count, 3); equal(order.demandIds[1], d.demandId)
    equal(config.read(prefix .. "config.tsv").palAutoDispatch, false)
    equal(assert(goal.read(prefix .. "goals.tsv"))[1].target, 8)
    if phase == "verify-candidate" then
        equal(d.completedQty, 3)
        equal(order.pendingAllocation, 3)
        local allocations, replay = demand.allocateDelivery(ds, oid, a, 3, { d.demandId }, stamp + 10, "prod:Ingot:3")
        assert(replay and #allocations == 1)
        equal(onlyEntry(ds).completedQty, 3)
    else
        equal(d.completedQty, 0)
        equal(order.delivered or 0, 0)
        if phase == "upgrade" then
            order.delivered, order.pendingAllocation, order.allocationAt = 3, 3, stamp + 5
            assert(journal.write(prefix .. "orders.tsv", orders))
            local allocations = demand.allocateDelivery(ds, oid, a, 3, { d.demandId }, order.allocationAt, "prod:Ingot:3")
            equal(#allocations, 1)
            assert(demand.write(prefix .. "demands.tsv", ds))
            assert(reservation.write(prefix .. "reservations.tsv", rs))
        end
    end
elseif phase == "v100-denies-v4" then
    local row, errorText = journal.read(prefix .. "orders.tsv")
    equal(row, nil)
    assert(errorText)
else
    error("unknown test phase")
end

print("PASS " .. phase)
