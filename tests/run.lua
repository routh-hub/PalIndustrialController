package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local game = require("industrial_game")
local planner = require("industrial_planner")
local journal = require("industrial_journal")
local advisor = require("industrial_advisor")
local workforce = require("industrial_workforce")
local dashboard = require("industrial_dashboard")
local history = require("industrial_history")
local passed = 0

local function test(name, run)
    local ok, message = xpcall(run, debug.traceback)
    if not ok then error(name .. "\n" .. message, 0) end
    passed = passed + 1
    print("PASS " .. name)
end

local function equal(actual, expected)
    assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
end

local ore, ingot, product = "Ore", "Ingot", "Product"

test("Snapshot adapter follows five mocked bases, additions, removal and temporarily missing models", function()
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function asName(name) return { ToString = function() return name end } end
    local guild = guid(900)
    local ids, bases, chests, registered = {}, {}, {}, {}
    for n = 1, 5 do
        local campId, chestId, containerId = guid(n), guid(100 + n), guid(200 + n)
        local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end,
            GetBaseCampName = function() return asName("Camp " .. n) end }
        local slot = { IsValid = valid, StackCount = n, ItemId = { StaticId = asName(ore) } }
        local container = { IsValid = valid, GetId = function() return { ID = containerId } end, ItemSlotArray = { slot } }
        local chest = { IsValid = valid, GetBaseCampIdBelongTo = function() return campId end,
            GetInstanceId = function() return chestId end, GetModelInstanceId = function() return chestId end,
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return container end }
            end,
        }
        bases[n], chests[n], registered[100 + n] = base, chest, chest
        if n < 5 then ids[n] = campId end
    end
    local context = {
        guild = game.guid(guild),
        playerState = { GuildBelongTo = { BaseCampIds = ids }, GetTechnologyData = function() return { IsValid = valid } end },
        baseManager = { TryGetModel = function(_, id, result)
            result.OutModel = bases[id.A]
            return result.OutModel ~= nil
        end },
        mapManager = { FindConcreteModel = function(_, id) return registered[id.A] end,
            FindModel = function() return { IsValid = valid } end },
    }
    FindAllOf = function(class) return class == "PalMapObjectItemChestModel" and chests or {} end
    StaticFindObject = function()
        return { GetItemRecipeDataTableAccess = function() return { IsValid = valid } end }
    end
    local snapshot = game.snapshot(context)
    equal(#snapshot.camps, 4)
    equal(snapshot.stock[ore], 10)
    ids[#ids + 1] = guid(5)
    snapshot = game.snapshot(context)
    equal(#snapshot.camps, 5)
    equal(snapshot.stock[ore], 15)
    equal(snapshot.campById[game.guid(guid(5))].stock[ore], 5)
    local missing = bases[2]
    bases[2] = nil
    snapshot = game.snapshot(context)
    equal(snapshot.incomplete, true)
    equal(planner.next(snapshot, { [ore] = 50 }), nil)
    table.remove(ids, 2)
    snapshot = game.snapshot(context)
    equal(snapshot.incomplete, nil)
    equal(#snapshot.camps, 4)
    equal(snapshot.stock[ore], 13)
    bases[2], ids[#ids + 1] = missing, guid(2)
    snapshot = game.snapshot(context)
    equal(#snapshot.camps, 5)
    equal(snapshot.stock[ore], 15)
    registered[104] = nil
    equal(game.snapshot(context).stock[ore], 11)
end)

test("Recipe eligibility is shared across stations and reread on the next snapshot", function()
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local camp, guild = guid(1), guid(2)
    local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }
    FName = function(value) return { ToString = function() return value end } end
    local models = {}
    for _, id in ipairs({ guid(3), guid(4) }) do
        models[#models + 1] = {
            IsValid = valid, GetBaseCampIdBelongTo = function() return camp end,
            GetInstanceId = function() return id end, GetModelInstanceId = function() return id end,
            RecipeIds = { FName("craft") }, GetCurrentRecipeId = function() return FName("None") end,
            GetRemainCreateNum = function() return 0 end, GetProductSlot = function() return nil end,
        }
    end
    local eligible, unlockChecks, denyChecks, rowChecks = true, 0, 0, 0
    local technology = {
        IsValid = valid,
        IsUnlockCraftRecipe = function() unlockChecks = unlockChecks + 1; return eligible end,
        IsDeniedRecipe = function() denyChecks = denyChecks + 1; return false end,
    }
    local access = { IsValid = valid, BP_FindRow = function()
        rowChecks = rowChecks + 1
        return { Product_Id = FName(product), Product_Count = 1 }
    end }
    local context = {
        guild = game.guid(guild),
        playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return technology end },
        baseManager = { TryGetModel = function(_, _, result) result.OutModel = base; return true end },
        mapManager = { FindConcreteModel = function() return base end, FindModel = function() return base end },
    }
    FindAllOf = function(class) return class == "PalMapObjectConvertItemModel" and models or {} end
    StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end

    local snapshot = game.snapshot(context)
    equal(#snapshot.stations, 2)
    equal(snapshot.stations[1].recipes.craft, true)
    equal(snapshot.stations[2].recipes.craft, true)
    equal(unlockChecks, 1)
    equal(denyChecks, 1)
    equal(rowChecks, 1)

    eligible = false
    snapshot = game.snapshot(context)
    equal(snapshot.stations[1].recipes.craft, nil)
    equal(snapshot.stations[2].recipes.craft, nil)
    equal(unlockChecks, 2)
    equal(denyChecks, 1)
    equal(rowChecks, 1)
end)

local function chain()
    local a, b, c = { id = "a", stock = {} }, { id = "b", stock = {} }, { id = "c", stock = {} }
    return {
        camps = { a, b, c }, campById = { a = a, b = b, c = c }, stock = {}, pending = {},
        storage = {}, stations = {
            { id = "oven", camp = "b", recipes = { refine = true }, idle = true, outputCount = 0 },
            { id = "bench", camp = "c", recipes = { craft = true }, idle = true, outputCount = 0 },
        },
        recipes = {
            refine = { id = "refine", output = ingot, count = 3, materials = { [ore] = 2 } },
            craft = { id = "craft", output = product, count = 2, materials = { [ingot] = 2 } },
        },
        awaiting = {}, unknownPending = {}, stationIds = {},
    }
end

test("Three-camp dependency produces locally for a goal at a different camp", function()
    local state = chain()
    local goals = { [product] = 9 }
    state.stock[ore], state.campById.a.stock[ore] = 20, 20
    local action = planner.next(state, goals, nil, "b")
    equal(action.kind, "transfer")
    equal(action.source, "a")
    equal(action.destination, "b")
    equal(action.amount, 8)
    state.campById.b.stock[ore], state.campById.a.stock[ore] = 8, 12
    action = planner.next(state, goals, nil, "b")
    equal(action.kind, "produce")
    equal(action.batches, 4)
    equal(action.goal, product)
    state.stock[ingot], state.campById.b.stock[ingot] = 12, 12
    local unavailable, why = planner.next(state, goals, nil, "b")
    equal(unavailable, nil)
    equal(why.code, "access")
    equal(why.camp, "c")
    action = planner.next(state, goals, nil, "c")
    equal(action.amount, 10)
    state.campById.c.stock[ingot] = 10
    action = planner.next(state, goals, nil, "c")
    equal(action.kind, "produce")
    equal(action.batches, 5)
end)

test("Shared ingredients respect aggregate stock targets and batch rounding", function()
    local state = chain()
    state.stock[ingot], state.campById.c.stock[ingot] = 14, 14
    local goals = { [product] = 15, [ingot] = 10 }
    local action = planner.next(state, goals, nil, "c")
    equal(action.batches, 2)
    state.stock[ingot], state.campById.c.stock[ingot], state.pending[product] = 10, 10, 4
    local unavailable, why = planner.next(state, goals, nil, "c")
    equal(unavailable, nil)
    equal(why.code, "material")
    equal(why.item, ore)
end)

test("A blocked transfer route allows another source", function()
    local state = chain()
    state.stock[ingot], state.campById.a.stock[ingot], state.campById.b.stock[ingot] = 7, 5, 2
    local rejected = { [planner.routeKey("a", "c", ingot)] = { diagnostic = { code = "transport" } } }
    local action = planner.next(state, { [product] = 6 }, rejected, "c")
    equal(action.source, "b")
    equal(action.amount, 2)
end)

test("Queue, transport, incomplete stocks, and unknown backlog prevent duplicate work", function()
    local state = chain()
    local goals = { [product] = 10 }
    state.stock[ingot], state.campById.c.stock[ingot] = 20, 20
    state.pending[product] = 10
    local action, why = planner.next(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "queue")
    state.pending[product], state.awaiting[product] = 0, "bench"
    action, why = planner.next(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "delivery")
    local bench = state.stations[2]
    state.stationIds.bench = bench
    bench.queueItem, bench.queueCount, state.pending[product] = product, 10, 10
    action, why = planner.next(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "queue")
    equal(why.station, "bench")
    bench.queueCount, bench.outputItem, bench.outputCount = 0, product, 10
    action, why = planner.next(state, goals, nil, "c")
    equal(action, nil)
    equal(why.message, "成品等待搬运")
    state.pending[product] = 0
    state.awaiting[product], state.unknownPending[product] = nil, true
    action, why = planner.next(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "queue")
    state.incomplete = true
    action, why = planner.next(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "access")
end)

test("Cyclic recipes stop within the planning budget", function()
    local state = chain()
    state.recipes.refine.materials = { [product] = 1 }
    local action, why = planner.next(state, { [product] = 10 })
    equal(action, nil)
    equal(why.message, "配方存在循环")
end)

local idA, idB = string.rep("a", 32), string.rep("b", 32)
local function temporaryPath()
    local path = os.tmpname()
    if package.config:sub(1, 1) == "\\" and path:sub(1, 1) == "\\" then
        return (os.getenv("TEMP") or ".") .. path
    end
    return path
end

test("Task journal round trips production and transfer and fails closed on partial data", function()
    local path = temporaryPath()
    os.remove(path)
    equal(next(assert(journal.read(path))), nil)
    local record = { kind = "P", item = product, first = idA, second = idB, count = 12, baseline = 24,
        seen = true, recipe = "craft", missingSince = 100, storageKey = idB }
    local file = assert(io.open(path, "wb"))
    assert(file:write("PalIndustrialJournal\t1\n", table.concat({
        "P", product, idA, idB, "12", "24", "1", "craft", "100", idB,
    }, "\t"), "\n"))
    file:close()
    local legacy = assert(journal.read(path))[product]
    equal(legacy.count, 12)
    equal(legacy.manual, false)
    local shipment = { kind = "T", item = ingot, first = idB, second = idA, count = 4, baseline = 0 }
    assert(journal.write(path, { [product] = record, [false] = shipment }))
    local current = assert(journal.read(path))
    equal(current[product].baseline, 24)
    equal(current[product].seen, true)
    equal(current[product].missingSince, 100)
    equal(current[product].storageKey, idB)
    equal(current[false].count, 4)
    assert(journal.write(path, {}))
    equal(next(assert(journal.read(path))), nil)
    file = assert(io.open(path, "ab"))
    assert(file:write("P\tbad\n"))
    file:close()
    equal(journal.read(path), nil)
    local interrupted = temporaryPath()
    os.remove(interrupted)
    file = assert(io.open(interrupted .. ".tmp", "wb"))
    file:close()
    equal(journal.read(interrupted), nil)
    os.remove(interrupted .. ".tmp")
    os.remove(path)
    os.remove(path .. ".previous")
end)

test("Receipt requires matching equipment, camp and no outstanding station work", function()
    local record = { item = product, first = idA, second = idB, count = 10, baseline = 20,
        recipe = "craft", storageKey = idA }
    local station = { camp = idB, queueItem = product, queueCount = 6, outputItem = product, outputCount = 2,
        activeRecipe = "craft" }
    local state = { stationIds = { [idA] = station },
        campById = { [idB] = { stock = { [product] = 20 }, storageKey = idA } },
        stock = { [product] = 500 } }
    local status, missing = journal.observe(record, state, 100)
    equal(status, "seen")
    equal(missing, 2)
    record.seen = true
    station.queueCount, station.outputCount, station.idle = 0, 0, true
    equal(journal.observe(record, state, 110), "waiting")
    equal(journal.observe(record, state, 200), "uncertain")
    state.campById[idB].stock[product] = 30
    state.stationIds[idA] = nil
    equal(journal.observe(record, state, 201), "manual")
    record.manual = false
    equal(journal.observe(record, state, 201), "uncertain")
    state.stationIds[idA] = station
    equal(journal.observe(record, state, 201), "manual")
    record.manual = false
    equal(journal.observe(record, state, 201), "received")
    state.campById[idB].storageKey = idB
    equal(journal.observe(record, state, 201), "topology")
    record.kind = "P"
    local path = temporaryPath()
    assert(journal.write(path, { [product] = record }))
    local restarted = assert(journal.read(path))[product]
    os.remove(path)
    equal(restarted.manual, true)
    state.campById[idB].storageKey = idA
    equal(journal.observe(restarted, state, 202), "manual")
    state.campById[idB] = nil
    equal(journal.observe(restarted, state, 203), "manual")
end)

test("Native transfer verifies both container deltas and persists intent first", function()
    local observations = {}
    local function mockSlot(item, count)
        return { ItemId = { StaticId = { ToString = function() return item end } }, StackCount = count,
            IsValid = function() return true end, IsMaxStack = function() return false end,
            GetSlotId = function() return "slot" end }
    end
    local from, into = mockSlot(ingot, 5), mockSlot(ingot, 0)
    local function mockContainer(slot, id)
        return { ItemSlotArray = { slot }, GetId = function() return id end,
            GetItemStackCount64 = function() return slot.StackCount end }
    end
    local mode = "partial"
    local network = { IsValid = function() return true end, RequestMoveToContainer_ToServer = function(_, ticket, id, slots)
        equal(observations[#observations], 4)
        equal(ticket, "ticket")
        equal(id, "destination")
        equal(slots[1].Num, 4)
        if mode ~= "async" then from.StackCount = from.StackCount - 2 end
        if mode == "partial" then into.StackCount = into.StackCount + 2 end
    end }
    FName = function(value) return value end
    StaticFindObject = function(path)
        if path:find("KismetGuidLibrary", 1, true) then return { NewGuid = function() return "ticket" end } end
        return { GetNetworkTransmitter = function()
            return { IsValid = function() return true end, GetItem = function() return network end }
        end }
    end
    local state = { campById = {
        a = { id = "a", containers = { mockContainer(from, "source") } },
        b = { id = "b", containers = { mockContainer(into, "destination") } },
    } }
    local action = { source = "a", destination = "b", item = ingot, amount = 4 }
    local context = { currentCamp = "b" }
    local function persist(count) observations[#observations + 1] = count end
    equal(game.move({ currentCamp = "a" }, state, action, persist), nil)
    equal(#observations, 0)
    equal(game.move(context, state, action, persist), 2)
    equal(from.StackCount + into.StackCount, 5)
    from.StackCount, into.StackCount, mode = 5, 0, "async"
    equal(game.move(context, state, action, persist), false)
    from.StackCount, into.StackCount, mode = 5, 0, "mismatch"
    equal(pcall(game.move, context, state, action, persist), false)
    from.StackCount, into.StackCount, mode = 5, 0, "partial"
    equal(pcall(game.move, context, state, action, function() error("disk full") end), false)
    equal(from.StackCount, 5)
    equal(into.StackCount, 0)
end)

test("Native production refuses remote execution and records intent before submitting", function()
    local calls = {}
    local function name(value) return { ToString = function() return value end } end
    local factory = {
        IsValid = function() return true end, GetBaseCampIdBelongTo = function() return { A = 1, B = 0, C = 0, D = 0 } end,
        GetProductSlot = function() return { IsValid = function() return true end, StackCount = 0 } end,
        GetCurrentRecipeId = function() return name(calls[3] and "craft" or "None") end,
        GetRemainCreateNum = function() return calls[3] and 2 or 0 end,
        IsTransportToStorage = function() return false end,
    }
    local settings = {
        IsValid = function() return true end, SelectRecipe = function(self, id) self.id = id end,
        SetProductNumByInput = function(self, batch) self.batch = batch end,
        GetRecipeId = function(self) return name(self.id) end,
        GetProductNum = function(self) return self.batch end,
    }
    local check = 0
    FName = function(value) return value end
    StaticFindObject = function() return {} end
    StaticConstructObject = function()
        return { ProductSettingModel = settings, CanStartProduction = function() return check end,
            IsValid = function() return true end, Initialize = function() end,
            UpdateProductSetting_TransportToStorage = function() calls[#calls + 1] = "transport" end,
            StartProduction = function() calls[#calls + 1] = "submit" end,
        }
    end
    local camp = game.guid(factory:GetBaseCampIdBelongTo())
    local station = { camp = camp, idle = true, recipes = { craft = true }, model = factory }
    local recipe = { id = "craft" }
    local function persist() calls[#calls + 1] = "persist" end
    equal(game.startOrder({}, station, recipe, 2, persist), nil)
    equal(#calls, 0)
    check = 5
    local started, _, code = game.startOrder({ currentCamp = camp }, station, recipe, 2, persist)
    equal(started, nil)
    equal(code, "energy")
    equal(#calls, 0)
    check = 0
    equal(game.startOrder({ currentCamp = camp }, station, recipe, 2, persist), true)
    equal(table.concat(calls, ","), "persist,transport,submit")
end)

test("Read-only diagnostics identify evidence and avoid attributing queue waits to Pal labor", function()
    local result = advisor.describe({ code = "queue", message = "等待设备空闲", goal = product,
        camp = "b" }, {}, { campById = { b = { name = "测试据点" } }, at = 200 }, function(_, item) return item end)
    equal(result[1], "等待设备空闲")
    local joined = table.concat(result, "\n")
    assert(joined:find("测试据点", 1, true))
    assert(joined:find("安全模式", 1, true))
    assert(joined:find("内置帕鲁基线数据", 1, true))
    assert(joined:find("无法判断帕鲁是否缺员", 1, true))
end)

test("P0 planner surfaces power outage, blocked path, and full destination chest cleanly", function()
    local state = chain()
    state.stock[ingot], state.campById.c.stock[ingot] = 20, 20
    local bench = state.stations[2]
    state.stationIds.bench = bench
    bench.energyRequired, bench.energyWaiting = true, true
    local action, why = planner.next(state, { [product] = 10 }, nil, "c")
    equal(action, nil)
    equal(why.code, "energy")
    equal(why.suitability, 4)
    bench.energyWaiting, bench.idle, bench.cannotApproach = false, false, true
    action, why = planner.next(state, { [product] = 10 }, nil, "c")
    equal(action, nil)
    equal(why.code, "path")

    -- Full destination warehouse refuses transfer without modifying stock
    local function mockSlot(item, count, full)
        return { ItemId = { StaticId = { ToString = function() return item end } }, StackCount = count,
            IsValid = function() return true end, IsMaxStack = function() return full end,
            GetSlotId = function() return "slot" end }
    end
    local fromSlot = mockSlot(ingot, 5, false)
    local fullSlot = mockSlot(ore, 9999, true)
    local moveCalls = 0
    FName = function(value) return value end
    StaticFindObject = function(path)
        if path:find("KismetGuidLibrary", 1, true) then return { NewGuid = function() return "t" end } end
        return { GetNetworkTransmitter = function()
            return { IsValid = function() return true end, GetItem = function()
                return { IsValid = function() return true end,
                    RequestMoveToContainer_ToServer = function() moveCalls = moveCalls + 1 end }
            end }
        end }
    end
    local moveState = { campById = {
        a = { id = "a", containers = { { ItemSlotArray = { fromSlot }, GetItemStackCount64 = function() return 5 end } } },
        b = { id = "b", containers = { { ItemSlotArray = { fullSlot }, GetItemStackCount64 = function() return 0 end } } },
    } }
    local moved, moveReason = game.move({ currentCamp = "b" }, moveState, { source = "a", destination = "b", item = ingot, amount = 2 }, function() end)
    equal(moved, nil)
    equal(moveReason, "目的地无可用仓库格")
    equal(moveCalls, 0)
end)

test("P1 workforce adapter safely degrades without traversing Pal containers or DataTable rows", function()
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function asName(v) return { ToString = function() return v end } end
    local campGuid, ownerGuid = guid(10), guid(77)
    local campId = game.guid(campGuid)
    local dangerousCalls = 0
    local function trapSlot()
        return {
            IsValid = valid,
            GetHandle = function()
                dangerousCalls = dangerousCalls + 1
                return {
                    IsValid = valid,
                    TryGetIndividualParameter = function()
                        dangerousCalls = dangerousCalls + 1
                        return nil
                    end,
                }
            end,
        }
    end
    local campModel = {
        IsValid = valid,
        WorkerDirector = {
            IsValid = valid,
            CharacterContainer = { IsValid = valid, SlotArray = { trapSlot(), trapSlot() } },
        },
    }
    local palbox = {
        IsValid = valid,
        OwnerPlayerUId = ownerGuid,
        TargetContainer = { IsValid = valid, SlotArray = { trapSlot() } },
    }
    local mockDb = {
        IsValid = valid,
        GetLocalizedCharacterName = function(_, name, out)
            dangerousCalls = dangerousCalls + 1
            out.OutText = name
        end,
        MonsterParameterDataTable = {
            IsValid = valid,
            ForEachRow = function()
                dangerousCalls = dangerousCalls + 1
            end,
        },
    }
    FName = asName
    FindAllOf = function(cls)
        if cls == "PalPlayerDataPalStorage" then
            dangerousCalls = dangerousCalls + 1
            return { palbox }
        end
        return {}
    end
    StaticFindObject = function()
        return {
            IsValid = valid,
            GetDatabaseCharacterParameter = function()
                dangerousCalls = dangerousCalls + 1
                return mockDb
            end,
        }
    end
    local ctx = {
        playerId = game.guid(ownerGuid),
        pawn = {
            IsValid = valid,
            GetCharacterParameterComponent = function()
                dangerousCalls = dangerousCalls + 1
                return { IsValid = valid, GetLevel = function() return 25 end }
            end,
        },
        playerState = { GuildBelongTo = { BaseCampIds = { campGuid } } },
        baseManager = {
            TryGetModel = function(_, _, out)
                dangerousCalls = dangerousCalls + 1
                out.OutModel = campModel
                return true
            end,
        },
    }
    local snap = { campById = { [campId] = { id = campId, name = "主基地" } } }
    local wf = workforce.scan(ctx, snap)
    equal(dangerousCalls, 0)
    equal(wf.readable, false)
    equal(wf.playerLevel, nil)
    equal(wf.totalWorkers, 0)
    equal(next(wf.camps), nil)
    equal(#wf.palbox, 0)
    equal(next(wf.ownedSpecies), nil)
    local byId = {}
    for _, sp in ipairs(wf.species) do byId[sp.id] = sp end
    equal(byId.Anubis_Alt, nil)
    assert(byId.LeafMonkey and byId.CatMage and byId.DarkScorpion and byId.HadesBird)
    equal(byId.DarkScorpion.suits[8], 3)
    equal(byId.DarkScorpion.suits[5], nil)
    equal(byId.HadesBird.suits[12], 3)

    local wfNil = workforce.scan(nil, nil)
    equal(wfNil.readable, false)
    equal(wfNil.totalWorkers, 0)
    equal(dangerousCalls, 0)
end)

test("P1 advisor separates non-labor blockers, prioritizes owned Palbox, respects locks and strategies", function()
    local snap = {
        at = 1000,
        campById = {
            campA = { id = "campA", name = "加工据点" },
            campB = { id = "campB", name = "矿场据点" },
        },
    }
    local wf = {
        readable = true,
        playerLevel = 18,
        camps = {
            campA = {
                { name = "薇莉塔", suitabilities = { [3] = 2, [5] = 2 }, disabled = { [5] = true }, sanity = 90, stomachRate = 0.7, sick = 0, currentSuitability = 3 },
            },
            campB = {
                { name = "阿努比斯-矿场", suitabilities = { [5] = 4, [8] = 3 }, disabled = {}, sanity = 95, stomachRate = 0.8, sick = 0, currentSuitability = 8 },
            },
        },
        palbox = {
            { name = "焰巫狐-终端", suitabilities = { [1] = 2, [5] = 3 }, disabled = {}, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
        },
    }

    -- Material blocker must NOT claim Pal labor solves it
    local mat = advisor.analyze({ code = "material", message = "缺料", item = ore, goal = product, camp = "campA" }, snap, wf)
    equal(mat.isLaborBottleneck, false)
    assert(mat.nonLaborAdvice:find("原料短缺", 1, true))
    equal(#mat.ownedCandidates, 0)

    -- Handcraft queue blocker with disabled worker in campA -> detects player lock, recommends Palbox first, then campB with opportunity cost
    local hc = advisor.analyze({ code = "queue", message = "原版生产排队中", item = product, goal = product, camp = "campA", suitability = 5 },
        snap, wf, { strategy = "low_cost", advanced = true })
    equal(hc.isLaborBottleneck, true)
    assert(hc.laborFinding:find("手动关闭", 1, true))
    equal(hc.ownedCandidates[1].source, "palbox")
    equal(hc.ownedCandidates[1].pal.name, "焰巫狐-终端")
    equal(hc.ownedCandidates[2].source, "other_camp")
    assert(hc.ownedCandidates[2].opportunityCost:find("采矿", 1, true))
    assert(#hc.cultivation >= 3)

    -- Strategy difference: low_cost vs max_throughput for kindling (1)
    local lowKind = advisor.analyze({ code = "queue", message = "排队", item = ingot, camp = "campA", suitability = 1 },
        snap, wf, { strategy = "low_cost" })
    local maxKind = advisor.analyze({ code = "queue", message = "排队", item = ingot, camp = "campA", suitability = 1 },
        snap, wf, { strategy = "max_throughput" })
    assert(lowKind.speciesCandidates[1].id ~= maxKind.speciesCandidates[1].id)
    equal(maxKind.speciesCandidates[1].id, "Umihebi_Fire")
    equal(maxKind.speciesCandidates[1].longTerm, true)
    equal(advisor.nextStrategy("low_cost"), "balanced")
    equal(advisor.nextStrategy("max_throughput"), "low_cost")
end)

test("P2 dashboard tabs, production alerts, transfer ring buffer, and history series work cleanly", function()
    equal(#dashboard.tabs, 7)
    equal(dashboard.step("overview", 1), "inventory")
    equal(dashboard.step("overview", -1), "settings")
    local snap = {
        camps = { { id = "abcdef123456", name = "据点甲", chestCount = 4, stationCount = 2 } },
        campById = { abcdef123456 = { id = "abcdef123456", name = "据点甲" } },
        chests = 4,
        stations = {
            { id = "111111222222", camp = "abcdef123456", queueItem = product, queueCount = 5, outputCount = 0, energyRequired = true, energyWaiting = true },
        },
        stock = { [product] = 10 },
    }
    local state = { currentCamp = "abcdef123456", itemLabel = function(id) return id end }
    local home = dashboard.home(snap, {}, state)
    equal(home.targetCount, 0)
    equal(home.blocked, false)
    snap.manualReview = { [product] = true }
    state.blocked, state.canAcknowledge = "订单待核验 · " .. product, true
    state.deliveries = { [product] = { kind = "P", item = product, first = "111111222222", second = "abcdef123456", count = 5, manual = true } }
    home = dashboard.home(snap, { [product] = 50, [ore] = 50 }, state)
    equal(home.shortages[1].item, product)
    equal(home.shortageCount, 2)
    equal(home.blocked, true)
    equal(home.reviewSection, "production")
    equal(#home.reviewOrders, 1)
    equal(home.canAcknowledge, true)
    state.canAcknowledge = false
    equal(dashboard.home(snap, { [product] = 50 }, state).canAcknowledge, false)
    snap.incomplete = true
    equal(dashboard.home(snap, { [product] = 50 }, state).shortageCount, 0)
    snap.incomplete = false
    local prod = dashboard.production(snap, {}, function(id) return id end)
    equal(#prod.rows, 1)
    equal(prod.rows[1].warning, true)
    assert(prod.rows[1].cells[6]:find("缺电", 1, true))
    local logBuf = {}
    for i = 1, 25 do
        dashboard.addTransfer(logBuf, { at = 100 + i, item = ingot, source = "abcdef123456", destination = "abcdef123456", amount = i })
    end
    equal(#logBuf, 20)
    equal(logBuf[1].amount, 6)
    local hist = {}
    for i = 1, 3 do
        history.record(hist, { at = 100 + i * 10, stock = { [product] = i * 5 }, storage = { s1 = true } }, { [product] = 50 })
    end
    local lines, series = history.describe(hist, product, "产品")
    equal(#series, 3)
    assert(lines[3]:find("+10", 1, true))
end)

test("Stock history has a fixed bound and resets after gaps, changes and incomplete reads", function()
    local samples = {}
    local state = { stock = { [ore] = 20 }, storage = { a = true } }
    for index = 1, 60 do
        state.at, state.stock[ore] = 100 + 8 * index, index
        history.record(samples, state, { [ore] = 10 })
    end
    equal(#samples, 30)
    equal(history.describe(samples, ore, ore)[3], "232 秒内库存净变化  +29")
    state.incomplete = true
    history.record(samples, state, { [ore] = 10 })
    assert(history.describe(samples, ore, ore)[2]:find("读取中断", 1, true))
    state.incomplete, state.at = false, state.at + 8
    history.record(samples, state, { [ore] = 10 })
    equal(#samples, 1)
    state.storage.b, state.at = true, state.at + 8
    history.record(samples, state, { [ore] = 10 })
    equal(#samples, 1)
    state.at = state.at + 60
    history.record(samples, state, { [ore] = 10 })
    equal(#samples, 1)
end)

local function newPanelHarness(harnessOpts)
    local panel = require("industrial_panel")
    if panel.resetCaches then panel.resetCaches() end
    local objs, nextId = {}, 1
    local viewportWidgets = {}
    local widgetSlots = {}
    local rootWidget = nil
    local log = {}
    local counts = {
        staticFind = 0,
        staticConstruct = 0,
        clearChildren = 0,
        getAllWidgetsOfClass = 0,
        slotAsCanvasSlot = 0,
    }
    local function resetCounts()
        for k in pairs(counts) do counts[k] = 0 end
    end
    local function clearFocus()
        for _, existing in pairs(objs) do existing._focused = false end
    end
    local function removeValue(list, target)
        for i = #list, 1, -1 do
            if list[i] == target then table.remove(list, i) end
        end
    end
    local function makeObj(cls, fixedPath)
        local id = cls .. "_" .. nextId
        nextId = nextId + 1
        local path = fixedPath or ("/Transient." .. id)
        local setFocusableMember = function(self, f) self._focusable = f end
        if harnessOpts and harnessOpts.stubSetIsFocusable and cls:find("UserWidget", 1, true) then
            -- Simulates UE4SS missing-member userdata: truthy, non-function value
            setFocusableMember = { IsValid = function() return false end }
        end
        local o = {
            _cls = cls, _full = cls .. " " .. path, _valid = true, Font = { Size = 14 },
            _hovered = false, _pressed = false, _focused = false, _text = "",
            _children = {}, _slots = {},
            IsValid = function(self) return self._valid end,
            GetFullName = function(self) return self._full end,
            SetVisibility = function(self, v) self._vis = v end,
            SetBrushColor = function(self, c) self._brushColor = c end,
            SetBackgroundColor = function(self, c) self._bgColor = c end,
            SetFont = function(self, f) self._fontSize = f.Size end,
            SetColorAndOpacity = function(self, c) self._color = c end,
            SetText = function(self, t) self._text = type(t) == "table" and t.v or tostring(t) end,
            GetText = function(self) return { ToString = function() return self._text end } end,
            SetHintText = function(self, t) self._hint = type(t) == "table" and t.v or tostring(t) end,
            SetIsReadOnly = function(self, ro) self._readOnly = ro end,
            SetForegroundColor = function(self, c) self._fgColor = c end,
            SetIsFocusable = setFocusableMember,
            SetUserFocus = function(self) clearFocus(); self._focused = true end,
            SetKeyboardFocus = function(self) clearFocus(); self._focused = true end,
            HasKeyboardFocus = function(self) return self._focused == true end,
            IsHovered = function(self) return self._hovered == true end,
            IsPressed = function(self) return self._pressed == true end,
            SetClipping = function(self, c) self._clip = c end,
            SetAutoWrapText = function(self, w) self._wrap = w end,
            SetTextOverflowPolicy = function(self, p) self._overflow = p end,
            AddToViewport = function(self, z)
                self._viewportZ = z
                rootWidget = self
                for _, existing in ipairs(viewportWidgets) do
                    if existing == self then return end
                end
                viewportWidgets[#viewportWidgets + 1] = self
            end,
            RemoveFromParent = function(self)
                removeValue(viewportWidgets, self)
                if rootWidget == self then rootWidget = nil end
                local parent = self._parentCanvas
                if parent then
                    removeValue(parent._children, self)
                    for i = #parent._slots, 1, -1 do
                        if parent._slots[i]._widget == self then table.remove(parent._slots, i) end
                    end
                    self._parentCanvas = nil
                end
            end,
            ClearChildren = function(self)
                counts.clearChildren = counts.clearChildren + 1
                for _, child in ipairs(self._children) do child._parentCanvas = nil end
                self._children = {}
                self._slots = {}
            end,
            GetChildrenCount = function(self) return #self._children end,
            GetChildAt = function(self, index) return self._children[index + 1] end,
            AddChildToCanvas = function(self, child)
                local slot = { _widget = child, _parent = self, x = 0, y = 0, w = 0, h = 0, z = 0 }
                slot.SetAnchors = function(s, a) s.anchors = a end
                slot.SetPosition = function(s, p) s.x = p.X + 860; s.y = p.Y + 470 end
                slot.SetSize = function(s, sz) s.w = sz.X; s.h = sz.Y end
                slot.SetZOrder = function(s, z) s.z = z end
                widgetSlots[child] = slot
                child._parentCanvas = self
                self._children[#self._children + 1] = child
                self._slots[#self._slots + 1] = slot
                return slot
            end,
            SlotAsCanvasSlot = function(_, widget)
                counts.slotAsCanvasSlot = counts.slotAsCanvasSlot + 1
                return widgetSlots[widget] or (widget and widget.Slot) or nil
            end,
            GetAllWidgetsOfClass = function(_, _, outTable)
                counts.getAllWidgetsOfClass = counts.getAllWidgetsOfClass + 1
                for _, w in ipairs(viewportWidgets) do
                    if w._valid then outTable[#outTable + 1] = w end
                end
            end,
            SetEnableCommonUIInput = function(_, _, _, enabled)
                log[#log + 1] = "CommonUI:" .. tostring(enabled)
            end,
            SetInputMode_UIOnlyEx = function(_, _, focusWidget, _, flush)
                log[#log + 1] = "UIOnly:" .. tostring(flush)
                if focusWidget and focusWidget.SetKeyboardFocus then focusWidget:SetKeyboardFocus() end
            end,
            SetInputMode_GameOnly = function(_, _, flush)
                log[#log + 1] = "GameOnly:" .. tostring(flush)
            end,
            SetInputMode_GameAndUIEx = function()
                log[#log + 1] = "GameAndUI"
            end,
            SetFocusToGameViewport = function()
                log[#log + 1] = "FocusViewport"
                clearFocus()
            end,
        }
        objs[path] = o
        return o
    end
    local function makePawn(tag)
        local path = "/Transient." .. tag
        local p = {
            _valid = true,
            IsValid = function(self) return self._valid end,
            GetFullName = function() return "PalPlayerCharacter " .. path end,
            DisableInput = function() log[#log + 1] = tag .. "Disable" end,
            EnableInput = function() log[#log + 1] = tag .. "Enable" end,
            SetDisablePlayerInput = function(_, _, on) log[#log + 1] = tag .. "Flag:" .. tostring(on) end,
        }
        objs[path] = p
        return p
    end
    local function makeHUD(overlayState)
        return {
            _valid = true,
            _overlayActive = overlayState,
            IsValid = function(self) return self._valid end,
            IsAnyOverlayUIActive = function(self)
                if type(self._overlayActive) == "function" then
                    return self._overlayActive(self)
                end
                return self._overlayActive == true
            end,
        }
    end
    local function makePC(tag, initialPawn, showCursor, opts)
        local path = "/Transient." .. tag
        local p = {
            _valid = true,
            _pawn = initialPawn,
            _defaultChar = opts and opts.defaultChar or nil,
            MyHUD = opts and opts.hud or nil,
            bShowMouseCursor = showCursor == true,
            IsValid = function(self) return self._valid end,
            GetFullName = function() return "PalPlayerController " .. path end,
            K2_GetPawn = function(self) return self._pawn end,
            GetDefaultPlayerCharacter = function(self) return self._defaultChar end,
            GetHUD = function(self) return self.MyHUD end,
            SetIgnoreMoveInput = function(_, on) log[#log + 1] = tag .. "IgnoreMove:" .. tostring(on) end,
            SetIgnoreLookInput = function(_, on) log[#log + 1] = tag .. "IgnoreLook:" .. tostring(on) end,
            ResetIgnoreMoveInput = function() log[#log + 1] = tag .. "ResetIgnoreMove" end,
            ResetIgnoreLookInput = function() log[#log + 1] = tag .. "ResetIgnoreLook" end,
            DisableInput = function() log[#log + 1] = tag .. "Disable" end,
            EnableInput = function() log[#log + 1] = tag .. "Enable" end,
            SetDisableInputFlag = function(_, _, on) log[#log + 1] = tag .. "DisableFlag:" .. tostring(on) end,
        }
        objs[path] = p
        return p
    end
    local function rootSlots()
        local canvas = rootWidget and rootWidget.WidgetTree and rootWidget.WidgetTree.RootWidget
        return canvas and canvas._slots or {}
    end
    local function activeSlots()
        local out = {}
        for _, s in ipairs(rootSlots()) do
            if s._widget and s._widget._vis ~= 1 then
                out[#out + 1] = s
            end
        end
        return out
    end
    FText = function(v) return { v = tostring(v) } end
    FName = function(v) return { ToString = function() return tostring(v) end } end
    StaticFindObject = function(path)
        counts.staticFind = counts.staticFind + 1
        if objs[path] ~= nil then return objs[path] end
        if type(path) == "string" and path:sub(1, 8) == "/Script/" then return makeObj(path, path) end
        return nil
    end
    StaticConstructObject = function(cls)
        counts.staticConstruct = counts.staticConstruct + 1
        return makeObj(cls._cls or "Widget")
    end
    return {
        panel = panel,
        root = function() return rootWidget end,
        widgets = rootSlots,
        activeWidgets = activeSlots,
        counts = counts,
        resetCounts = resetCounts,
        log = log,
        clearLog = function() for i = #log, 1, -1 do log[i] = nil end end,
        makePawn = makePawn,
        makeHUD = makeHUD,
        makePC = makePC,
    }
end

test("P2 UMG panel enforces clipping, explicit wrap, real UButton hit targets, and non-overlapping layout across all 7 tabs", function()
    local h = newPanelHarness()
    local panel = h.panel

    local snap = {
        at = 1000, chests = 4, stock = { [product] = 10 },
        camps = { { id = "abcdef1234567890abcdef1234567890", name = "据点甲", chestCount = 4, stationCount = 2 } },
        campById = { abcdef1234567890abcdef1234567890 = { id = "abcdef1234567890abcdef1234567890", name = "据点甲" } },
        stations = { { id = "11111122222233333344444455555566", camp = "abcdef1234567890abcdef1234567890", queueItem = product, queueCount = 5, outputCount = 0 } },
    }
    local pawn = h.makePawn("TestPawn")
    local pc = h.makePC("TestPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn, currentCamp = "abcdef1234567890abcdef1234567890" }
    local advDetails = advisor.describe(
        { code = "queue", message = "原版生产排队中", item = product, goal = product, camp = ctx.currentCamp, suitability = 5 },
        ctx, snap, function(_, id) return id end,
        { readable = true, playerLevel = 18, camps = { [ctx.currentCamp] = {} }, palbox = {} },
        { strategy = "balanced", advanced = true, currentCamp = ctx.currentCamp }
    )
    local obs = {}
    for i = 1, 4 do history.record(obs, { at = 100 + i * 10, stock = { [product] = i * 5 }, storage = { s1 = true } }, { [product] = 50 }) end
    local cfg = require("industrial_config").defaults()
    local settings = dashboard.settings(cfg, 7, {}, "Blueprint saved")
    settings.first, settings.last, settings.page, settings.pages = 1, #settings.rows, 1, 1
    local stockRow = { label = "产品", stock = 10, target = 50, queued = 5, buffered = 2, inTransit = "?" }
    local stockRows = {}
    for i = 1, 16 do stockRows[i] = stockRow end
    local transfers = {
        { item = product, amount = 3, source = ctx.currentCamp, destination = ctx.currentCamp, at = 1000 },
    }
    local manualDeliveries = {
        [product] = { kind = "P", item = product, first = "11111122222233333344444455555566", second = ctx.currentCamp, count = 5, manual = true },
    }
    local views = {
        overview = dashboard.home(snap, { [product] = 50 }, {
            currentCamp = ctx.currentCamp, itemLabel = function(id) return id end,
            deliveries = manualDeliveries, blocked = "订单待核验 · " .. product,
            canAcknowledge = true, reviewChecked = true,
        }),
        inventory = { heading = "库存与目标", scope = "goals", query = "产品", rows = stockRows, selection = 2 },
        production = dashboard.production(snap, manualDeliveries, function(id) return id end, "zh-CN", { canAcknowledge = true }),
        logistics = dashboard.logistics(snap, nil, transfers, nil, function(id) return id end),
        advisor = { heading = "帕鲁顾问", advisorEnabled = true, strategyButton = "策略：综合收益", details = advDetails },
        history = dashboard.stockTrend(stockRow, history.metrics(obs, product), nil, "zh-CN"),
        settings = settings,
    }
    views.history.itemCount = 2
    advDetails[#advDetails + 1] = "这是一条足够长的帕鲁顾问测试说明文本，用来验证在 UE5.1 环境下禁用自动换行后依然可以通过显式换行符正确折行显示而不会裁切丢失内容；在大屏 1720x940 布局下即使单行超过一百个中文字符也能稳定自动折行分页并保持卡片完整清晰不裁切。"
    for i = 1, 20 do advDetails[#advDetails + 1] = "Additional recommendation " .. tostring(i) end
    for _, tab in ipairs(dashboard.tabs) do
        panel.show(ctx, { tabs = dashboard.tabs, section = tab.id, automation = true, content = views[tab.id] })
        equal(pc.bShowMouseCursor, true)
        local labels, wrappedCount, multilineWrapped, buttons, textBoxes = {}, 0, 0, 0, 0
        for _, s in ipairs(h.widgets()) do
            local w = s._widget
            if w._vis ~= 1 then -- inspect active visible widgets only (skip collapsed pool slots)
                assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940, "out of bounds in " .. tab.id)
                if w._cls:find("Button", 1, true) then
                    buttons = buttons + 1
                    equal(w._vis, 0)
                elseif w._cls:find("EditableTextBox", 1, true) then
                    textBoxes = textBoxes + 1
                    equal(w._vis, 0)
                elseif w._cls:find("TextBlock", 1, true) then
                    equal(w._clip, 1)
                    equal(w._vis, 3) -- HitTestInvisible so clicks reach underlying UButton
                    equal(w._wrap, false) -- UE5.1 AutoWrapText stays false
                    equal(w.WrapTextAt, 0) -- Keep WrapTextAt=0 across pool reuse; explicit \n drives wrapping
                    for _, other in ipairs(labels) do
                        local overlapX = s.x < other.x + other.w and other.x < s.x + s.w
                        local overlapY = s.y < other.y + other.h and other.y < s.y + s.h
                        assert(not (overlapX and overlapY), tab.id .. ": overlapping labels " .. w._text .. " / " .. other._widget._text)
                    end
                    labels[#labels + 1] = s
                    if w._overflow == 0 then
                        wrappedCount = wrappedCount + 1
                        if w._text:find("\n", 1, true) then multilineWrapped = multilineWrapped + 1 end
                    end
                end
            end
        end
        assert(buttons >= 8, tab.id .. ": expected real clickable UButtons (7 nav + close + page controls)")
        if tab.id == "inventory" then
            equal(textBoxes, 2)
        else
            equal(textBoxes, 0)
        end
        if tab.id == "advisor" then
            assert(wrappedCount >= 2, "advisor must render wrapped Clip labels with WrapTextAt == 0")
            assert(multilineWrapped >= 1, "advisor must wrap long lines with explicit newline breaks")
        end
    end
    views.advisor.page = 100
    local lastPage = panel.show(ctx, { tabs = dashboard.tabs, section = "advisor", content = views.advisor })
    assert(lastPage > 1 and lastPage < 100)
    equal(h.counts.clearChildren, 0)
    panel.close(ctx)
    equal(pc.bShowMouseCursor, false)
    local joined = table.concat(h.log, ",")
    assert(joined:find("TestPCDisable", 1, true) and joined:find("TestPawnDisable", 1, true) and joined:find("UIOnly:true", 1, true))
    assert(joined:find("CommonUI:false", 1, true) and joined:find("TestPCDisableFlag:true", 1, true))
    assert(joined:find("TestPCEnable", 1, true) and joined:find("TestPawnEnable", 1, true) and joined:find("GameOnly:true", 1, true) and joined:find("FocusViewport", 1, true))
    assert(joined:find("CommonUI:true", 1, true) and joined:find("TestPCDisableFlag:false", 1, true))
end)

test("P0 config persistence, hysteresis, camp roles, disabled stations, and inventory summary", function()
    local configMod = require("industrial_config")
    local path = temporaryPath()
    os.remove(path)
    local cfg = configMod.defaults()
    cfg.mode = "vanilla_balanced"
    cfg.language = "en-US"
    cfg.forecastMode = "advisory"
    cfg.spoilerHide = true
    cfg.campRoles[idA] = "smelting"
    cfg.disabledStations[idB] = true
    assert(configMod.write(path, cfg))
    local loaded = configMod.read(path)
    os.remove(path)
    os.remove(path .. ".previous")
    equal(loaded.mode, "vanilla_balanced")
    equal(loaded.language, "en-US")
    equal(loaded.forecastMode, "advisory")
    equal(loaded.spoilerHide, true)
    equal(loaded.campRoles[idA], "smelting")
    equal(loaded.disabledStations[idB], true)

    -- Hysteresis skips micro-shortfall (<15%) when no order is in flight
    local state = chain()
    state.stock[ingot], state.campById.c.stock[ingot] = 20, 20
    state.stock[product] = 95
    local action, why = planner.next(state, { [product] = 100 }, nil, "c", { hysteresisPct = 15 })
    equal(action, nil)
    equal(why.code, "queue")
    -- Disabled station is skipped cleanly
    state.stock[product] = 50
    action, why = planner.next(state, { [product] = 100 }, nil, "c", { disabledStations = { bench = true } })
    equal(action, nil)
    equal(why.message, "设备已被手动禁用")
    -- Inventory summary breakdown & recipe dependency chain
    local sum = planner.inventorySummary(state, { [product] = 100 }, product)
    equal(sum.actual, 50)
    equal(sum.reserved, 50)
    equal(sum.available, 0)
    equal(sum.shortfall, 50)
    assert(planner.dependencyChain(state, product):find("Ingot×2", 1, true))
end)

test("P1 advisor uses owned species, body size, spoiler hide, and real breeding parent passives", function()
    local snap = { at = 1000, campById = { campA = { id = "campA", name = "主基地" } } }
    local wf = {
        readable = true, playerLevel = 15,
        ownedSpecies = { FoxMage = 1, Anubis = 1 },
        camps = { campA = {} },
        palbox = {
            { name = "焰巫狐", characterId = "FoxMage", suitabilities = { [1] = 2, [5] = 3 }, disabled = {}, sanity = 100, stomachRate = 0.9, sick = 0, passives = { "CraftSpeed_up2", "Nocturnal" } },
        },
    }
    local res = advisor.analyze({ code = "queue", message = "排队", item = ingot, camp = "campA", suitability = 1 },
        snap, wf, { strategy = "low_cost", advanced = true, spoilerHide = true })
    assert(#res.speciesCandidates >= 1)
    -- Umihebi_Fire (tier 3, unowned, longTerm for Lv15) must be hidden when spoilerHide=true
    for _, sp in ipairs(res.speciesCandidates) do
        assert(sp.id ~= "Umihebi_Fire", "spoilerHide should mask unowned high-tier species")
    end
    -- Dynamic cultivation must identify the real Palbox parent with CraftSpeed_up2 + Nocturnal
    local cultText = table.concat(res.cultivation, "\n")
    assert(cultText:find("焰巫狐", 1, true) and cultText:find("工匠精神", 1, true) and cultText:find("夜行性", 1, true))
end)

test("P2 real production/consumption/utilization metrics, demand forecasting, i18n, and workforce optimizer", function()
    local forecast = require("industrial_forecast")
    local wfOpt = require("industrial_workforce_opt")
    local i18n = require("industrial_i18n")

    equal(i18n.t("en-US", "tab_overview"), "Home")
    equal(i18n.t("zh-CN", "tab_overview"), "首页")

    -- Simulate 6 samples with 2 deliveries and steady consumption + 1 internal transfer (must not count as consumption!)
    local obs = {}
    local stBusy = { id = "s1", camp = "a", idle = false }
    local stIdle = { id = "s2", camp = "a", idle = true }
    for i = 1, 6 do
        local at = 1000 + i * 10
        local stock = 100 - (i - 1) * 4
        if i == 3 then history.recordDelivery(obs, product, 10, 45, at) end
        if i == 4 then history.recordTransfer(obs, product, 50, at) end
        history.record(obs, { at = at, stock = { [product] = stock }, storage = { s1 = true }, stations = { stBusy, stIdle } }, { [product] = 80 })
    end
    local m = history.metrics(obs, product)
    equal(m.produced, 10)
    equal(m.netDelta, -20)
    equal(m.consumed, 30) -- produced(10) - netDelta(-20) = 30; internal transfer(50) NOT counted!
    equal(m.utilizationPct, 50)
    equal(m.avgLeadSec, 45)

    local est = forecast.estimate(obs, product, 80)
    assert(est.confidence == "medium" or est.confidence == "high")
    assert(est.recommended > 80 and est.recommended <= est.cap)
    local effOff = forecast.effectiveGoals({ [product] = 80 }, obs, "off")
    equal(effOff[product], 80)
    local effOn = forecast.effectiveGoals({ [product] = 80 }, obs, "enabled")
    equal(effOn[product], est.recommended)

    -- Workforce optimizer respects locked jobs (disabled), enforces dwell cooldown, and honors mod conflicts
    local optState = {}
    local wfSnap = {
        readable = true,
        camps = {
            c = {
                { name = "锁定工", characterId = "LockedPal", suitabilities = { [5] = 4 }, disabled = { [5] = true }, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
                { name = "空闲工", characterId = "FreePal", suitabilities = { [5] = 3 }, disabled = {}, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
            },
        },
    }
    local snap = { stations = { { id = "b1", camp = "c", idle = false, workSuitability = 5, outputCount = 0 } } }
    local plan1 = wfOpt.plan(snap, wfSnap, nil, optState, { now = 1000, conflicts = { "PalWorkPriority" } })
    equal(plan1.advisoryOnly, true)
    assert(plan1.summary:find("PalWorkPriority", 1, true))
    equal(#plan1.actions, 1)
    equal(plan1.actions[1].palName, "空闲工") -- locked pal was NOT touched!
    -- Within 120s dwell cooldown, should NOT churn again
    local plan2 = wfOpt.plan(snap, wfSnap, nil, optState, { now = 1050 })
    equal(#plan2.actions, 0)
end)

test("P3 simulator, global planner, adaptive feedback, blueprints, and extension API", function()
    local sim = require("industrial_simulator")
    local bp = require("industrial_blueprint")
    local extApi = require("industrial_api")

    -- Upstream material block must NOT claim adding stations/Pals improves throughput
    local matSim = sim.simulate({}, {}, { code = "material", message = "缺料" })
    equal(matSim.feasible, false)
    equal(#matSim.scenarios, 0)

    -- Labor queue bottleneck yields actionable What-If scenarios
    local snap = {
        camps = {
            { id = idA, name = "A", stationCount = 4 },
            { id = idB, name = "B", stationCount = 1 },
        },
        stations = { { id = "s1", camp = idA, workSuitability = 5, recipes = { craft = true } } },
        recipes = { craft = { output = product } },
    }
    local wf = {
        readable = true,
        camps = {
            [idA] = {
                { name = "工1", suitabilities = { [5] = 2 }, disabled = {}, nocturnal = false },
                { name = "工2", suitabilities = { [5] = 2 }, disabled = {}, nocturnal = false },
            },
            [idB] = {},
        },
    }
    local labSim = sim.simulate(snap, wf, { code = "queue", camp = idA, suitability = 5 })
    equal(labSim.feasible, true)
    assert(#labSim.scenarios >= 2)

    local gPlan = sim.globalPlan(snap, { [product] = 50, MissingItem = 10 }, wf, { campRoles = {} })
    assert(#gPlan.recommendations >= 2)

    -- Blueprint export / import / fail-closed validation / merge
    local path = temporaryPath()
    os.remove(path)
    assert(bp.export(path, { [product] = 100, [ingot] = 40 }, { mode = "max_efficiency", forecastMode = "advisory", campRoles = { [idA] = "smelting" } }, "test-bp"))
    local imported = assert(bp.import(path))
    equal(imported.mode, "max_efficiency")
    equal(imported.targets[product], 100)
    equal(imported.campRoles[idA], "smelting")
    local merged = bp.mergeTargets({ [product] = 150, [ore] = 20 }, imported.targets, "merge")
    equal(merged[product], 150)
    equal(merged[ingot], 40)
    equal(merged[ore], 20)
    os.remove(path)
    os.remove(path .. ".previous")

    -- Extension API: fault-isolated subscribers & global handle
    extApi.resetForTests()
    local received = 0
    assert(extApi.subscribe("delivery", function() error("third-party crash") end))
    assert(extApi.subscribe("delivery", function(ev) received = ev.count end))
    extApi.emit("delivery", { count = 7 })
    equal(received, 7)
    extApi.bindProviders({ getStatus = function() return { version = "0.4.0-rc.1" } end })
    local pub = extApi.installGlobal()
    equal(pub.version, "1.0.0")
    equal(_G.PalIndustrialControllerAPI.getStatus().version, "0.4.0-rc.1")
end)

test("Panel releaseInput and suppressGameplay recover across nil game.player(), invalid PC, and pawn switches", function()
    local h = newPanelHarness()
    local panel = h.panel
    local prevFindFirstOf = FindFirstOf

    -- 1. Pawn switch while panel is open must unlock BOTH old and new pawns
    local pawn1 = h.makePawn("Pawn1")
    local pawn2 = h.makePawn("Pawn2")
    local pc1 = h.makePC("PC1", pawn1, false)
    panel.show({ pc = pc1, pawn = pawn1 }, { tabs = dashboard.tabs, section = "overview", content = {} })
    pc1._pawn = pawn2
    h.clearLog()
    panel.close({ pc = pc1, pawn = pawn2 })
    local joined = table.concat(h.log, ",")
    assert(joined:find("PC1Enable", 1, true) and joined:find("PC1IgnoreMove:false", 1, true) and joined:find("PC1IgnoreLook:false", 1, true))
    assert(joined:find("Pawn1Enable", 1, true) and joined:find("Pawn1Flag:false", 1, true), "old pawn must be unlocked on close")
    assert(joined:find("Pawn2Enable", 1, true) and joined:find("Pawn2Flag:false", 1, true), "new pawn must be unlocked on close")

    -- 2. game.player() returning nil while cached PC/Pawn are still valid must still recover input
    pc1._pawn = pawn1
    panel.show({ pc = pc1, pawn = pawn1 }, { tabs = dashboard.tabs, section = "overview", content = {} })
    FindFirstOf = function() return nil end
    h.clearLog()
    panel.close(nil)
    joined = table.concat(h.log, ",")
    assert(joined:find("PC1Enable", 1, true) and joined:find("Pawn1Enable", 1, true) and joined:find("Pawn1Flag:false", 1, true))
    equal(pc1.bShowMouseCursor, false)

    -- 3. game.player() returning nil AND old PC/Pawn invalidated (map unload) must reset gameplaySuppressed
    panel.show({ pc = pc1, pawn = pawn1 }, { tabs = dashboard.tabs, section = "overview", content = {} })
    pc1._valid = false
    pawn1._valid = false
    FindFirstOf = function() return nil end
    h.clearLog()
    panel.close(nil)

    local pawn3 = h.makePawn("Pawn3")
    local pc3 = h.makePC("PC3", pawn3, false)
    h.clearLog()
    panel.show({ pc = pc3, pawn = pawn3 }, { tabs = dashboard.tabs, section = "overview", content = {} })
    joined = table.concat(h.log, ",")
    assert(joined:find("PC3Disable", 1, true) and joined:find("Pawn3Disable", 1, true),
        "gameplaySuppressed must reset after nil/invalid close so subsequent open suppresses normally")
    panel.close({ pc = pc3, pawn = pawn3 })

    -- Close on a replacement controller must balance only the original controller's hold.
    panel.show({ pc = pc3, pawn = pawn3 }, { tabs = dashboard.tabs, section = "overview", content = {} })
    local pc4 = h.makePC("PC4", pawn3, false)
    h.clearLog()
    panel.close({ pc = pc4, pawn = pawn3 })
    joined = table.concat(h.log, ",")
    assert(joined:find("PC3IgnoreMove:false", 1, true) and joined:find("PC3IgnoreLook:false", 1, true))
    assert(joined:find("PC3DisableFlag:false", 1, true) and joined:find("PC3Enable", 1, true))
    assert(not joined:find("PC4Ignore", 1, true))
    FindFirstOf = prevFindFirstOf
end)

test("Panel preserves cursor and skips GameOnly when oldCursor was true", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("CursorPawn")
    local pc = h.makePC("CursorPC", pawn, true)
    panel.show({ pc = pc, pawn = pawn }, { tabs = dashboard.tabs, section = "overview", content = {} })
    equal(pc.bShowMouseCursor, true)
    h.clearLog()
    panel.close({ pc = pc, pawn = pawn })
    equal(pc.bShowMouseCursor, true)
    local joined = table.concat(h.log, ",")
    assert(not joined:find("GameOnly", 1, true), "must not force GameOnly when oldCursor was already true")
    assert(joined:find("GameAndUI", 1, true))
    assert(joined:find("CursorPCEnable", 1, true) and joined:find("CursorPawnEnable", 1, true))
end)

test("Panel IME anti-penetration requires pressed button while text focused, honors searchDraft, and supports clearTextFocus", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("ImePawn")
    local pc = h.makePC("ImePC", pawn, false)
    local ctx = { pc = pc, pawn = pawn }
    local stockRow = { label = "铁矿石", stock = 10, target = 50, queued = 0, buffered = 0, inTransit = 0 }
    panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "inventory",
        content = { heading = "库存与目标", scope = "goals", query = "old", searchDraft = "铁矿", rows = { stockRow }, selection = 1 },
    })

    local searchBox, someButton
    for _, slot in ipairs(h.activeWidgets()) do
        local w = slot._widget
        if not searchBox and w._cls:find("EditableTextBox", 1, true) then
            searchBox = w
        elseif not someButton and w._cls:find("Button", 1, true) then
            someButton = w
        end
    end
    assert(searchBox and someButton)
    equal(searchBox._text, "铁矿")

    -- Empty string searchDraft must take precedence over non-empty committed query
    panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "inventory",
        content = { heading = "库存与目标", scope = "goals", query = "old", searchDraft = "", rows = { stockRow }, selection = 1 },
    })
    searchBox, someButton = nil, nil
    for _, slot in ipairs(h.activeWidgets()) do
        local w = slot._widget
        if not searchBox and w._cls:find("EditableTextBox", 1, true) then
            searchBox = w
        elseif not someButton and w._cls:find("Button", 1, true) then
            someButton = w
        end
    end
    equal(searchBox._text, "")

    -- Focus search box: hover-only button beneath floating IME candidate window must NOT trigger hitTest
    assert(panel.focusSearch(ctx))
    equal(panel.isTextFocused(), true)
    equal(panel.focusedInput(), "search")
    someButton._hovered = true
    someButton._pressed = false
    equal(panel.hitTest(), nil)

    -- Real button press while text focused MUST register
    someButton._pressed = true
    assert(panel.hitTest() ~= nil)

    -- clearTextFocus blurs the search box cleanly; hover-only hitTest works again afterward
    assert(panel.clearTextFocus(ctx))
    equal(panel.isTextFocused(), false)
    someButton._pressed = false
    assert(panel.hitTest() ~= nil)

    panel.close(ctx)
end)

test("Panel advisor tolerates invalid UTF-8 bytes and clamps pages across advisor, production, and logistics", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("UtfPawn")
    local pc = h.makePC("UtfPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn }

    local badDetails = {
        "正常中文建议说明",
        "非法字节\255\254\128截断\228\184测试",
        string.char(0xC0, 0xAF, 0xFE, 0xFF) .. " invalid utf8 sequence",
    }
    local ok, advPage = pcall(panel.show, ctx, {
        tabs = dashboard.tabs,
        section = "advisor",
        content = { heading = "帕鲁顾问", advisorEnabled = true, details = badDetails, page = 99 },
    })
    equal(ok, true)
    equal(advPage, 1)

    -- Structured 3-zone First-Principles Advisor dashboard renders cleanly inside 1720x940 with zero overlap
    local vm = advisor.viewModel(
        { code = "covered", message = "库存已达目标" },
        ctx,
        { at = 1000, camps = { { id = "c1", name = "主基地" } }, campById = { c1 = { id = "c1", name = "主基地" } }, stations = { { id = "s1", camp = "c1", idle = true, workSuitability = 5 } }, chests = 4 },
        function(_, id) return id end,
        require("industrial_workforce").scan(ctx, {}),
        { strategy = "balanced", advanced = true }
    )
    assert(vm and vm.headline and #vm.suitGroups == 4 and #vm.passiveBuilds == 3 and #vm.actionSteps == 3)
    local vmPage = panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "advisor",
        content = { heading = "帕鲁顾问", advisorEnabled = true, structured = vm, details = badDetails, page = 1 },
    })
    equal(vmPage, 1)
    local vmLabels = {}
    for _, s in ipairs(h.widgets()) do
        local w = s._widget
        if w._vis ~= 1 then
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940, "structured advisor out of bounds")
            if w._cls:find("TextBlock", 1, true) then
                for _, other in ipairs(vmLabels) do
                    local ox = s.x < other.x + other.w and other.x < s.x + s.w
                    local oy = s.y < other.y + other.h and other.y < s.y + s.h
                    assert(not (ox and oy), "structured advisor overlapping labels: " .. w._text .. " / " .. other._widget._text)
                end
                vmLabels[#vmLabels + 1] = s
            end
        end
    end
    assert(#vmLabels >= 25, "structured advisor must render rich multi-zone cards on one page")

    local rows = {}
    for i = 1, 12 do
        rows[i] = { cells = { "物品" .. i, "据点A", "据点B", tostring(i), "0", "进行中" }, warning = false }
    end
    local prodPage = panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "production",
        content = { heading = "生产队列", rows = rows, page = 99, pages = 2, first = 11, last = 12 },
    })
    equal(prodPage, 2)

    local logPage = panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "logistics",
        content = { heading = "跨据点调拨", rows = rows, page = 99, pages = 2, first = 11, last = 12 },
    })
    equal(logPage, 2)

    panel.close(ctx)
end)

test("Panel reuses pooled widgets with zero ClearChildren/rebuild/StaticFindObject in steady state and protects IME text", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("PoolPawn")
    local pc = h.makePC("PoolPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn, currentCamp = "abcdef1234567890abcdef1234567890" }

    local snap = {
        at = 1000, chests = 2, stock = { [product] = 10 },
        camps = { { id = ctx.currentCamp, name = "主基地", chestCount = 2, stationCount = 1 } },
        campById = { [ctx.currentCamp] = { id = ctx.currentCamp, name = "主基地" } },
        stations = { { id = "11111122222233333344444455555566", camp = ctx.currentCamp, queueItem = product, queueCount = 5, outputCount = 0 } },
    }
    local row1 = { label = "铁矿石", stock = 10, target = 50, queued = 3, buffered = 1, inTransit = 0 }
    local row2 = { label = "金属铸块", stock = 20, target = 40, queued = 2, buffered = 1, inTransit = 0 }
    local invContent = {
        heading = "库存与目标", scope = "goals", query = "铁",
        searchDraft = "铁", rows = { row1, row2 }, selection = 1,
    }
    local cfg = require("industrial_config").defaults()
    local settings = dashboard.settings(cfg, 1, {}, nil)
    settings.first, settings.last, settings.page, settings.pages = 1, #settings.rows, 1, 1
    local obs = {}
    for i = 1, 3 do history.record(obs, { at = 100 + i * 10, stock = { [product] = i * 5 }, storage = { s1 = true } }, { [product] = 50 }) end
    local views = {
        overview = dashboard.home(snap, { [product] = 50 }, { currentCamp = ctx.currentCamp, itemLabel = function(id) return id end }),
        inventory = invContent,
        production = dashboard.production(snap, {}, function(id) return id end),
        logistics = dashboard.logistics(snap, nil, {}, nil, function(id) return id end),
        advisor = { heading = "帕鲁顾问", advisorEnabled = true, strategyButton = "策略：综合收益", details = { "建议一", "建议二" } },
        history = dashboard.stockTrend(row1, history.metrics(obs, product), nil, "zh-CN"),
        settings = settings,
    }

    -- Pass 1: warm up widget pools across all 7 tabs
    for _, tab in ipairs(dashboard.tabs) do
        panel.show(ctx, { tabs = dashboard.tabs, section = tab.id, automation = false, content = views[tab.id] })
    end
    equal(h.counts.clearChildren, 0)
    assert(h.counts.staticConstruct > 0, "pass 1 should construct initial pooled widgets")

    -- Pass 2: switching across all 7 tabs again must cause ZERO ClearChildren, ZERO rebuilds, ZERO StaticFindObject
    h.resetCounts()
    for _, tab in ipairs(dashboard.tabs) do
        panel.show(ctx, { tabs = dashboard.tabs, section = tab.id, automation = false, content = views[tab.id] })
    end
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)

    -- Inspect persistent searchBox & targetBox UObject identity across inventory clicks and tab switches
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    local function findActiveTextBoxes()
        local boxes = {}
        for _, slot in ipairs(h.activeWidgets()) do
            if slot._widget._cls:find("EditableTextBox", 1, true) then
                boxes[#boxes + 1] = slot._widget
            end
        end
        return boxes
    end
    local boxes1 = findActiveTextBoxes()
    equal(#boxes1, 2)
    local initialSearchBox, initialTargetBox = boxes1[1], boxes1[2]

    -- Simulate selectRow & stepTarget redraws in steady state
    h.resetCounts()
    invContent.selection = 2
    invContent.forceTargetText = true
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    row2.target = 50
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)
    local boxes2 = findActiveTextBoxes()
    equal(#boxes2, 2)
    equal(boxes2[1], initialSearchBox)
    equal(boxes2[2], initialTargetBox)
    equal(initialTargetBox._text, "50")

    -- Steady-state hitTest(ctx) must perform ZERO StaticFindObject calls
    local clickableButton
    for _, slot in ipairs(h.activeWidgets()) do
        if slot._widget._cls:find("Button", 1, true) then
            clickableButton = slot._widget
            break
        end
    end
    assert(clickableButton)
    clickableButton._pressed = true
    h.resetCounts()
    local hit = panel.hitTest(ctx)
    assert(hit ~= nil)
    equal(h.counts.staticFind, 0)
    clickableButton._pressed = false

    -- IME focus protection: focused searchBox keeps live text unless forceSearchText == true
    assert(panel.focusSearch(ctx))
    initialSearchBox._text = "正在输入铁矿"
    invContent.query = "old"
    invContent.searchDraft = "old"
    invContent.forceSearchText = false
    invContent.forceTargetText = false
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    equal(initialSearchBox._text, "正在输入铁矿")
    equal(panel.focusedInput(ctx), "search")

    -- Explicit forceSearchText == true overwrites focused searchBox (e.g. Clear button)
    invContent.query = ""
    invContent.searchDraft = nil
    invContent.forceSearchText = true
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    equal(initialSearchBox._text, "")

    -- IME focus protection on targetBox as well
    assert(panel.focusTarget(ctx))
    initialTargetBox._text = "128"
    invContent.forceSearchText = false
    invContent.forceTargetText = false
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    equal(initialTargetBox._text, "128")
    invContent.forceTargetText = true
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    equal(initialTargetBox._text, "50")

    -- Tab round-trip (inventory -> overview -> inventory) preserves persistent text box UObject identity
    h.resetCounts()
    panel.show(ctx, { tabs = dashboard.tabs, section = "overview", content = views.overview })
    equal(#findActiveTextBoxes(), 0)
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)
    local boxes3 = findActiveTextBoxes()
    equal(boxes3[1], initialSearchBox)
    equal(boxes3[2], initialTargetBox)

    -- P1-4: SlotAsCanvasSlot fallback works cleanly when widget.Slot is nil, invalid UE4SS stub, or missing SetPosition
    h.resetCounts()
    initialSearchBox.Slot = nil
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    assert(h.counts.slotAsCanvasSlot >= 1, "expected SlotAsCanvasSlot fallback when widget.Slot is nil")

    h.resetCounts()
    initialSearchBox.Slot = { IsValid = function() return false end }
    initialTargetBox.Slot = {}
    panel.show(ctx, { tabs = dashboard.tabs, section = "inventory", content = invContent })
    assert(h.counts.slotAsCanvasSlot >= 2, "expected validSlot to reject invalid/missing-SetPosition slots and fall through to SlotAsCanvasSlot")

    panel.close(ctx)
end)

test("Panel suppresses CommonUI and mounted default character, and uses live MyHUD:IsAnyOverlayUIActive anti-lock on close", function()
    local h = newPanelHarness()
    local panel = h.panel
    local mountPawn = h.makePawn("MountPawn")
    local defaultChar = h.makePawn("DefaultChar")
    local overlayOpen = false
    local hudQueries = 0
    local hud = h.makeHUD(function()
        hudQueries = hudQueries + 1
        equal(panel.isOpen(), false) -- rootPath must already be cleared so overlay hooks cannot self-pollute
        return overlayOpen
    end)
    -- Stale oldCursor == true when opening, while live MyHUD:IsAnyOverlayUIActive() reports false
    local pc = h.makePC("MountPC", mountPawn, true, { defaultChar = defaultChar, hud = hud })
    local ctx = { pc = pc, pawn = mountPawn }

    panel.show(ctx, { tabs = dashboard.tabs, section = "overview", content = {} })
    local openLog = table.concat(h.log, ",")
    assert(openLog:find("CommonUI:false", 1, true), "open must suppress CommonUI input")
    assert(openLog:find("MountPCDisableFlag:true", 1, true), "open must set PC disable input flag")
    assert(openLog:find("MountPawnDisable", 1, true) and openLog:find("MountPawnFlag:true", 1, true), "open must lock mounted pawn")
    assert(openLog:find("DefaultCharDisable", 1, true) and openLog:find("DefaultCharFlag:true", 1, true), "open must lock default player character")

    -- Case 1: Close when oldCursor was stale true BUT live MyHUD:IsAnyOverlayUIActive() returns false
    overlayOpen = false
    h.clearLog()
    panel.close(ctx)
    assert(hudQueries >= 1, "close must query live MyHUD:IsAnyOverlayUIActive()")
    equal(pc.bShowMouseCursor, false)
    local closeGameLog = table.concat(h.log, ",")
    assert(closeGameLog:find("GameOnly:true", 1, true), "close must call SetInputMode_GameOnly(pc, true)")
    assert(not closeGameLog:find("GameAndUI", 1, true), "close must not stay in GameAndUI when live overlay is false")
    assert(closeGameLog:find("FocusViewport", 1, true), "close must restore focus to game viewport")
    assert(closeGameLog:find("MountPCIgnoreMove:false", 1, true) and closeGameLog:find("MountPCIgnoreLook:false", 1, true))
    assert(not closeGameLog:find("MountPCResetIgnore", 1, true), "close must preserve other input holds")
    assert(closeGameLog:find("CommonUI:true", 1, true) and closeGameLog:find("MountPCDisableFlag:false", 1, true))
    assert(closeGameLog:find("MountPCEnable", 1, true))
    assert(closeGameLog:find("MountPawnEnable", 1, true) and closeGameLog:find("MountPawnFlag:false", 1, true))
    assert(closeGameLog:find("DefaultCharEnable", 1, true) and closeGameLog:find("DefaultCharFlag:false", 1, true))

    -- Case 2: Close when live MyHUD:IsAnyOverlayUIActive() returns true (vanilla inventory open)
    panel.show(ctx, { tabs = dashboard.tabs, section = "overview", content = {} })
    overlayOpen = true
    h.clearLog()
    panel.close(ctx)
    equal(pc.bShowMouseCursor, true)
    local closeUiLog = table.concat(h.log, ",")
    assert(closeUiLog:find("GameAndUI", 1, true), "close with active vanilla overlay must keep GameAndUI")
    assert(not closeUiLog:find("GameOnly", 1, true), "close with active vanilla overlay must not force GameOnly")
    assert(closeUiLog:find("CommonUI:true", 1, true) and closeUiLog:find("MountPCDisableFlag:false", 1, true))
    assert(closeUiLog:find("MountPCEnable", 1, true))
    assert(closeUiLog:find("MountPawnEnable", 1, true) and closeUiLog:find("MountPawnFlag:false", 1, true))
    assert(closeUiLog:find("DefaultCharEnable", 1, true) and closeUiLog:find("DefaultCharFlag:false", 1, true))
end)

test("Advisor safe-mode covered and queue responses are dense, non-empty, strategy-sensitive, and panel fallback renders enableAdvisor", function()
    local wf = workforce.scan()
    equal(wf.readable, false)
    local campId = "abcdef1234567890abcdef1234567890"
    local snap = {
        at = 1000, chests = 3,
        camps = { { id = campId, name = "主基地", chestCount = 3, stationCount = 2 } },
        campById = { [campId] = { id = campId, name = "主基地" } },
        stations = {
            { id = "s1", camp = campId, idle = false, workSuitability = 1 },
            { id = "s2", camp = campId, idle = true, workSuitability = 5 },
        },
        stationIds = {
            s1 = { id = "s1", camp = campId, idle = false, workSuitability = 1 },
            s2 = { id = "s2", camp = campId, idle = true, workSuitability = 5 },
        },
    }
    local function assertDenseNonEmpty(lines, tag)
        assert(type(lines) == "table" and #lines >= 1, tag .. ": expected non-empty array")
        local keyCount = 0
        for _ in pairs(lines) do keyCount = keyCount + 1 end
        equal(keyCount, #lines)
        for i = 1, #lines do
            assert(type(lines[i]) == "string" and lines[i] ~= "", tag .. ": empty entry at index " .. i)
        end
        local joined = table.concat(lines, "\n")
        assert(not joined:find("未检出合适的空余候补", 1, true),
            tag .. ": safe-mode (readable=false) must NOT falsely claim no owned reserve candidates")
        return joined
    end
    local function extractRecLines(lines)
        local picks = {}
        for _, line in ipairs(lines) do
            local body = line:match("图鉴推荐%[.-%]%s*·%s*(.+)$")
            if body then picks[#picks + 1] = body end
        end
        return table.concat(picks, "|")
    end

    -- 1. code = "covered" (plus empty message & nil diagnostic) with workforce.scan()
    local coveredByStrategy = {}
    for _, strat in ipairs(advisor.strategies) do
        local lines = advisor.describe({ code = "covered", message = "" }, {}, snap, function(_, id) return id end, wf, {
            strategy = strat, advanced = false, currentCamp = campId,
        })
        assertDenseNonEmpty(lines, "covered/" .. strat)
        coveredByStrategy[strat] = extractRecLines(lines)
        assert(coveredByStrategy[strat] ~= "", "covered must include strategy species recommendations")
    end
    assert(coveredByStrategy.low_cost ~= coveredByStrategy.balanced, "covered: low_cost and balanced recommendations must differ")
    assert(coveredByStrategy.balanced ~= coveredByStrategy.max_throughput, "covered: balanced and max_throughput recommendations must differ")
    assert(coveredByStrategy.low_cost ~= coveredByStrategy.max_throughput, "covered: low_cost and max_throughput recommendations must differ")

    local coveredNil = advisor.describe(nil, {}, snap, function(_, id) return id end, wf, { strategy = "balanced", currentCamp = campId })
    assertDenseNonEmpty(coveredNil, "covered/nil")

    local coveredBasic = advisor.describe({ code = "covered" }, {}, snap, function(_, id) return id end, wf, {
        strategy = "balanced", advanced = false, currentCamp = campId,
    })
    local coveredAdv = advisor.describe({ code = "covered" }, {}, snap, function(_, id) return id end, wf, {
        strategy = "balanced", advanced = true, currentCamp = campId,
    })
    local coveredAdvText = assertDenseNonEmpty(coveredAdv, "covered/advanced")
    assert(#coveredAdv > #coveredBasic, "advanced=true must expand cultivation tips in covered mode")
    assert(coveredAdvText:find("高级培养", 1, true) and coveredAdvText:find("词条方向", 1, true) and coveredAdvText:find("浓缩/强化", 1, true))

    -- 2. code = "queue" with workforce.scan() (readable = false)
    local queueByStrategy = {}
    for _, strat in ipairs(advisor.strategies) do
        local lines = advisor.describe(
            { code = "queue", message = "", item = ingot, goal = product, camp = campId, suitability = 1 },
            {}, snap, function(_, id) return id end, wf,
            { strategy = strat, advanced = false, currentCamp = campId }
        )
        assertDenseNonEmpty(lines, "queue/" .. strat)
        queueByStrategy[strat] = extractRecLines(lines)
        assert(queueByStrategy[strat] ~= "", "queue must include strategy species recommendations")
    end
    assert(queueByStrategy.low_cost ~= queueByStrategy.balanced, "queue: low_cost and balanced recommendations must differ")
    assert(queueByStrategy.balanced ~= queueByStrategy.max_throughput, "queue: balanced and max_throughput recommendations must differ")
    assert(queueByStrategy.low_cost ~= queueByStrategy.max_throughput, "queue: low_cost and max_throughput recommendations must differ")

    local queueBasic = advisor.describe(
        { code = "queue", message = "排队中", item = ingot, camp = campId, suitability = 1 },
        {}, snap, function(_, id) return id end, wf,
        { strategy = "balanced", advanced = false, currentCamp = campId }
    )
    local queueAdv = advisor.describe(
        { code = "queue", message = "排队中", item = ingot, camp = campId, suitability = 1 },
        {}, snap, function(_, id) return id end, wf,
        { strategy = "balanced", advanced = true, currentCamp = campId }
    )
    local queueAdvText = assertDenseNonEmpty(queueAdv, "queue/advanced")
    assert(#queueAdv > #queueBasic, "advanced=true must expand cultivation tips in queue mode")
    assert(queueAdvText:find("高级培养", 1, true) and queueAdvText:find("安全模式不扫描实时帕鲁词条", 1, true))

    -- 3. Panel advisor fallback: advisorEnabled == false exposes enableAdvisor button + non-empty fallback when details == {}
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("AdvPawn")
    local pc = h.makePC("AdvPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn }

    panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "advisor",
        content = { heading = "帕鲁顾问", advisorEnabled = false, details = {} },
    })
    local foundEnableBtn, foundFallbackLabel = false, false
    for _, slot in ipairs(h.activeWidgets()) do
        local w = slot._widget
        if w._cls:find("Button", 1, true) then
            w._pressed = true
            local hit = panel.hitTest(ctx)
            w._pressed = false
            if hit and hit.action == "enableAdvisor" then foundEnableBtn = true end
        elseif w._cls:find("TextBlock", 1, true) and w._text:find("正在汇总当前据点与设备状态", 1, true) then
            foundFallbackLabel = true
        end
    end
    assert(foundEnableBtn, "advisorEnabled=false must render an interactive enableAdvisor button")
    assert(foundFallbackLabel, "details={} must render non-empty fallback text")

    -- Enabled advisor with empty details {} or sparse details table still renders non-empty text
    panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "advisor",
        content = { heading = "帕鲁顾问", advisorEnabled = true, details = {} },
    })
    local enabledFallback = false
    for _, slot in ipairs(h.activeWidgets()) do
        local w = slot._widget
        if w._cls:find("TextBlock", 1, true) and w._text:find("正在汇总当前据点与设备状态", 1, true) then
            enabledFallback = true
        end
    end
    assert(enabledFallback, "advisorEnabled=true with details={} must render non-empty fallback text")

    panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "advisor",
        content = { heading = "帕鲁顾问", advisorEnabled = true, details = { [2] = "稀疏条目二", [5] = "稀疏条目五" } },
    })
    local seenSparse2, seenSparse5 = false, false
    for _, slot in ipairs(h.activeWidgets()) do
        local w = slot._widget
        if w._cls:find("TextBlock", 1, true) then
            if w._text:find("稀疏条目二", 1, true) then seenSparse2 = true end
            if w._text:find("稀疏条目五", 1, true) then seenSparse5 = true end
        end
    end
    assert(seenSparse2 and seenSparse5, "advisor must normalize sparse numeric details tables")

    panel.close(ctx)
end)

test("Game adapter caches CDO and recipes across calls and resetCaches clears caches cleanly", function()
    local prevFind, prevAll, prevName = StaticFindObject, FindAllOf, FName
    game.resetCaches()

    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local findCounts = {}
    local rowChecks = 0
    local recipeReady = true

    FName = function(value) return { ToString = function() return tostring(value) end } end
    local uiUtility = {
        IsValid = valid,
        GetItemName = function(_, _, name, out)
            out.outName = { ToString = function() return "物品:" .. name:ToString() end }
        end,
    }
    local access = {
        IsValid = valid,
        BP_FindRow = function()
            rowChecks = rowChecks + 1
            if not recipeReady then return { Product_Id = FName("None"), Product_Count = 0 } end
            return { Product_Id = FName(product), Product_Count = 2 }
        end,
    }
    local masterUtility = {
        IsValid = valid,
        GetItemRecipeDataTableAccess = function() return access end,
    }
    StaticFindObject = function(path)
        findCounts[path] = (findCounts[path] or 0) + 1
        if path == "/Script/Pal.Default__PalUIUtility" then return uiUtility end
        if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterUtility end
        return nil
    end

    -- 10 itemLabel calls must invoke StaticFindObject("/Script/Pal.Default__PalUIUtility") only once
    for i = 1, 10 do
        equal(game.itemLabel({ pc = {} }, "Item_" .. i), "物品:Item_" .. i)
    end
    equal(findCounts["/Script/Pal.Default__PalUIUtility"], 1)

    -- Repeated snapshots must reuse cached masterUtility CDO and recipeCache entries
    local camp, guild, stId = guid(11), guid(22), guid(33)
    local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }
    local model = {
        IsValid = valid, GetBaseCampIdBelongTo = function() return camp end,
        GetInstanceId = function() return stId end, GetModelInstanceId = function() return stId end,
        RecipeIds = { FName("cached_recipe") }, GetCurrentRecipeId = function() return FName("None") end,
        GetRemainCreateNum = function() return 0 end, GetProductSlot = function() return nil end,
    }
    local tech = { IsValid = valid, IsUnlockCraftRecipe = function() return true end, IsDeniedRecipe = function() return false end }
    local snapCtx = {
        pc = {},
        guild = game.guid(guild),
        playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return tech end },
        baseManager = { TryGetModel = function(_, _, out) out.OutModel = base; return true end },
        mapManager = { FindConcreteModel = function() return base end, FindModel = function() return base end },
    }
    FindAllOf = function(cls) return cls == "PalMapObjectConvertItemModel" and { model } or {} end

    local snap1 = game.snapshot(snapCtx)
    equal(snap1.recipes.cached_recipe.output, product)
    equal(findCounts["/Script/Pal.Default__PalMasterDataTablesUtility"], 1)
    equal(rowChecks, 1)

    local snap2 = game.snapshot(snapCtx)
    equal(snap2.recipes.cached_recipe.output, product)
    equal(findCounts["/Script/Pal.Default__PalMasterDataTablesUtility"], 1)
    equal(rowChecks, 1)

    -- resetCaches() must clear both CDO scriptCache and recipeCache cleanly
    game.resetCaches()
    equal(game.itemLabel({ pc = {} }, "Item_1"), "物品:Item_1")
    equal(findCounts["/Script/Pal.Default__PalUIUtility"], 2)

    local snap3 = game.snapshot(snapCtx)
    equal(snap3.recipes.cached_recipe.output, product)
    equal(findCounts["/Script/Pal.Default__PalMasterDataTablesUtility"], 2)
    equal(rowChecks, 2)

    -- A temporarily unavailable row gets retried on the next scan.
    game.resetCaches()
    recipeReady = false
    equal(game.snapshot(snapCtx).recipes.cached_recipe, nil)
    recipeReady = true
    equal(game.snapshot(snapCtx).recipes.cached_recipe.output, product)
    equal(rowChecks, 4)

    game.resetCaches()
    StaticFindObject, FindAllOf, FName = prevFind, prevAll, prevName
end)

test("P1-1 Panel sets bIsFocusable when SetIsFocusable is a non-function stub and clearTextFocus blurs cleanly", function()
    local h = newPanelHarness({ stubSetIsFocusable = true })
    local panel = h.panel
    local pawn = h.makePawn("FocusPawn")
    local pc = h.makePC("FocusPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn }
    local stockRow = { label = "铁矿石", stock = 10, target = 50, queued = 0, buffered = 0, inTransit = 0 }

    panel.show(ctx, {
        tabs = dashboard.tabs,
        section = "inventory",
        content = { heading = "库存与目标", scope = "goals", query = "", rows = { stockRow }, selection = 1 },
    })
    local root = h.root()
    assert(root and type(root.SetIsFocusable) ~= "function", "expected truthy non-function SetIsFocusable stub")
    equal(root.bIsFocusable, true)

    local searchBox
    for _, slot in ipairs(h.activeWidgets()) do
        if slot._widget._cls:find("EditableTextBox", 1, true) then
            searchBox = slot._widget
            break
        end
    end
    assert(searchBox)
    assert(panel.focusSearch(ctx))
    equal(panel.isTextFocused(ctx), true)
    equal(searchBox._focused, true)

    root.bIsFocusable = false
    assert(panel.clearTextFocus(ctx))
    equal(root.bIsFocusable, true)
    equal(panel.isTextFocused(ctx), false)
    equal(searchBox._focused, false)

    panel.close(ctx)
end)

test("P1-2 Panel LoadMapPreHook timer safety skips deferred timers and resetCaches cancels pending callbacks", function()
    local prevDelay, prevGameThread = ExecuteWithDelay, ExecuteInGameThread
    local timers = {}
    ExecuteWithDelay = function(ms, fn)
        timers[#timers + 1] = { ms = ms, fn = fn }
    end
    ExecuteInGameThread = function(fn) fn() end

    local ok, err = pcall(function()
        local h = newPanelHarness()
        local panel = h.panel
        local pawn = h.makePawn("TimerPawn")
        local pc = h.makePC("TimerPC", pawn, false)
        local ctx = { pc = pc, pawn = pawn }

        -- 1. Closing when panel was never opened must NOT schedule ExecuteWithDelay timers
        equal(panel.isOpen(), false)
        panel.close(ctx)
        equal(#timers, 0)

        -- 2. Closing with skipDeferred=true (LoadMapPreHook) must NOT schedule ExecuteWithDelay timers
        panel.show(ctx, { tabs = dashboard.tabs, section = "overview", content = {} })
        panel.close(nil, { skipDeferred = true })
        equal(#timers, 0)

        -- 3. Normal close schedules deferred timers, and resetCaches() cancels all pending timers cleanly
        panel.show(ctx, { tabs = dashboard.tabs, section = "overview", content = {} })
        panel.close(ctx)
        equal(#timers, 2)
        equal(timers[1].ms, 60)
        equal(timers[2].ms, 180)

        panel.resetCaches()
        h.clearLog()
        pc.bShowMouseCursor = true -- canary: cancelled timer must NOT touch PC or call input-mode APIs
        for _, t in ipairs(timers) do t.fn() end
        equal(#h.log, 0)
        equal(pc.bShowMouseCursor, true)
    end)

    ExecuteWithDelay, ExecuteInGameThread = prevDelay, prevGameThread
    if not ok then error(err, 0) end
end)

test("P1-3 game.localPlayerController resolves fast local PC and panel uses it without FindFirstOf", function()
    local prevFindFirst = FindFirstOf
    local prevUeHelpers = package.loaded["UEHelpers"]
    local prevLocalPcFn = game.localPlayerController

    local ok, err = pcall(function()
        local h = newPanelHarness()
        local panel = h.panel
        local pawn = h.makePawn("FastPawn")
        local fastPc = h.makePC("FastPC", pawn, false)
        fastPc.GetPlayerUId = function() return { A = 1, B = 2, C = 3, D = 4 } end

        local valid = function() return true end
        local engineAvailable = true
        local mockEngine = {
            IsValid = valid,
            GameViewport = {
                IsValid = valid,
                World = {
                    IsValid = valid,
                    OwningGameInstance = {
                        IsValid = valid,
                        LocalPlayers = { { IsValid = valid, PlayerController = fastPc } },
                    },
                },
            },
        }
        package.loaded["UEHelpers"] = {
            GetEngine = function() return engineAvailable and mockEngine or nil end,
            GetPlayerController = function() return fastPc end,
        }

        local findFirstCalls = 0
        FindFirstOf = function()
            findFirstCalls = findFirstCalls + 1
            return nil
        end

        local freshGame = assert(loadfile("PalIndustrialController/Scripts/industrial_game.lua"))()
        equal(freshGame.localPlayerController(), fastPc)
        equal(findFirstCalls, 0)

        -- Also verify GetPlayerController() fallback without FindFirstOf when GetEngine() returns nil
        engineAvailable = false
        equal(freshGame.localPlayerController(), fastPc)
        equal(findFirstCalls, 0)
        engineAvailable = true

        -- Verify panel routes nil-context calls through game.localPlayerController() without FindFirstOf
        local localPcCalls = 0
        game.localPlayerController = function()
            localPcCalls = localPcCalls + 1
            return freshGame.localPlayerController()
        end
        panel.show({ pc = fastPc, pawn = pawn }, { tabs = dashboard.tabs, section = "overview", content = {} })
        h.clearLog()
        h.resetCounts()
        equal(panel.isTextFocused(nil), false)
        equal(panel.hitTest(nil), nil)
        equal(findFirstCalls, 0)
        equal(h.counts.staticFind, 0)
        assert(localPcCalls >= 1, "panel must query game.localPlayerController()")

        panel.close(nil)
        equal(findFirstCalls, 0)
        equal(fastPc.bShowMouseCursor, false)
        local joined = table.concat(h.log, ",")
        assert(joined:find("FastPCEnable", 1, true) and joined:find("CommonUI:true", 1, true))
    end)

    game.localPlayerController = prevLocalPcFn
    FindFirstOf = prevFindFirst
    package.loaded["UEHelpers"] = prevUeHelpers
    if not ok then error(err, 0) end
end)

test("P1-5 Panel hitTest deferred quick-click recovery blocks IME clicks, recovers real clicks, and drops stale generations", function()
    local prevDelay, prevGameThread = ExecuteWithDelay, ExecuteInGameThread
    local timers = {}
    ExecuteWithDelay = function(ms, fn)
        timers[#timers + 1] = { ms = ms, fn = fn }
    end
    ExecuteInGameThread = function(fn) fn() end

    local ok, err = pcall(function()
        local h = newPanelHarness()
        local panel = h.panel
        local pawn = h.makePawn("HitPawn")
        local pc = h.makePC("HitPC", pawn, false)
        local ctx = { pc = pc, pawn = pawn }
        local stockRow = { label = "铁矿石", stock = 10, target = 50, queued = 0, buffered = 0, inTransit = 0 }
        local invView = {
            tabs = dashboard.tabs,
            section = "inventory",
            content = { heading = "库存与目标", scope = "goals", query = "", rows = { stockRow }, selection = 1 },
        }

        panel.show(ctx, invView)
        local searchBox, targetBtn
        for _, slot in ipairs(h.activeWidgets()) do
            local w = slot._widget
            if not searchBox and w._cls:find("EditableTextBox", 1, true) then
                searchBox = w
            elseif not targetBtn and w._cls:find("Button", 1, true) then
                targetBtn = w
            end
        end
        assert(searchBox and targetBtn)

        -- Determine targetBtn's expected action via normal unfocused hover
        targetBtn._hovered = true
        local expectedHit = panel.hitTest(ctx)
        assert(expectedHit and expectedHit.action, "expected valid action from active UButton")
        targetBtn._hovered = false

        local deferredHits = {}
        local function onDeferred(act) deferredHits[#deferredHits + 1] = act end

        -- Case A (IME candidate click): searchBox stays focused & btn.pressed == false at 25ms -> MUST NOT fire
        assert(panel.focusSearch(ctx))
        targetBtn._hovered = true
        targetBtn._pressed = false
        timers = {}
        deferredHits = {}
        equal(panel.hitTest(ctx, onDeferred), nil)
        equal(#timers, 1)
        equal(timers[1].ms, 25)
        equal(searchBox._focused, true)
        timers[1].fn()
        equal(#deferredHits, 0)

        -- Case B1 (real quick click): searchBox loses focus by 25ms while btn.hovered == true -> MUST fire
        timers = {}
        deferredHits = {}
        equal(panel.hitTest(ctx, onDeferred), nil)
        equal(#timers, 1)
        searchBox._focused = false
        targetBtn._hovered = true
        targetBtn._pressed = false
        timers[1].fn()
        equal(#deferredHits, 1)
        equal(deferredHits[1].action, expectedHit.action)

        -- Case B2 (real quick click): btn.pressed == true by 25ms -> MUST fire even if box still reports focused
        assert(panel.focusSearch(ctx))
        timers = {}
        deferredHits = {}
        targetBtn._hovered = true
        targetBtn._pressed = false
        equal(panel.hitTest(ctx, onDeferred), nil)
        equal(#timers, 1)
        targetBtn._pressed = true
        timers[1].fn()
        equal(#deferredHits, 1)
        equal(deferredHits[1].action, expectedHit.action)
        targetBtn._pressed = false

        -- Case C1 (stale generation via redraw): panel.show before 25ms callback -> MUST NOT fire
        assert(panel.focusSearch(ctx))
        timers = {}
        deferredHits = {}
        targetBtn._hovered = true
        targetBtn._pressed = false
        equal(panel.hitTest(ctx, onDeferred), nil)
        equal(#timers, 1)
        panel.show(ctx, invView)
        searchBox._focused = false
        timers[1].fn()
        equal(#deferredHits, 0)

        -- Case C2 (stale generation via close): panel.close before 25ms callback -> MUST NOT fire
        assert(panel.focusSearch(ctx))
        timers = {}
        deferredHits = {}
        targetBtn._hovered = true
        targetBtn._pressed = false
        equal(panel.hitTest(ctx, onDeferred), nil)
        equal(#timers, 1)
        local clickTimer = timers[1]
        panel.close(ctx, { skipDeferred = true })
        clickTimer.fn()
        equal(#deferredHits, 0)
    end)

    ExecuteWithDelay, ExecuteInGameThread = prevDelay, prevGameThread
    if not ok then error(err, 0) end
end)

test("v0.5 Goal persistence: atomic round-trip, .previous fallback, fail-closed corruption, and legacy migration without phantom goals", function()
    local goalMod = require("industrial_goal")
    local path = temporaryPath()
    os.remove(path)
    os.remove(path .. ".previous")
    os.remove(path .. ".tmp")

    -- Missing file returns empty list without error
    local empty, emptyErr = goalMod.read(path)
    equal(#empty, 0)
    equal(emptyErr, nil)

    -- Upsert validation, sorting, update-in-place, toggle, remove, and toLegacyTargets
    local list = {}
    local okBadCamp = goalMod.upsert(list, "bad camp!", "Ingot", 50)
    equal(okBadCamp, false)
    local okBadItem = goalMod.upsert(list, idA, "bad item!", 50)
    equal(okBadItem, false)
    local okBadZero = goalMod.upsert(list, idA, "Ingot", 0)
    equal(okBadZero, false)
    local okBadFloat = goalMod.upsert(list, idA, "Ingot", 12.5)
    equal(okBadFloat, false)
    local okBadHuge = goalMod.upsert(list, idA, "Ingot", 1000001)
    equal(okBadHuge, false)

    local ok1, g1 = goalMod.upsert(list, idA, "RefinedIngot", 100, { hysteresisPct = 15 })
    equal(ok1, true)
    equal(g1.id, idA .. ":RefinedIngot")
    equal(g1.hysteresisPct, 15)
    local ok2, g2 = goalMod.upsert(list, "*", "Ingot", 60, { enabled = false, hysteresisPct = 5 })
    equal(ok2, true)
    equal(g2.id, "*:Ingot")
    equal(g2.enabled, false)
    local ok3 = goalMod.upsert(list, idB, "RefinedIngot", 40, { hysteresisPct = 10 })
    equal(ok3, true)

    -- Update existing goal in-place
    local okUpd, gUpd = goalMod.upsert(list, idA, "RefinedIngot", 120, { hysteresisPct = 20 })
    equal(okUpd, true)
    equal(gUpd.target, 120)
    equal(gUpd.hysteresisPct, 20)
    equal(#list, 3)

    -- toLegacyTargets ignores disabled goals and keeps max target per item
    local legacy = goalMod.toLegacyTargets(list)
    equal(legacy.RefinedIngot, 120)
    equal(legacy.Ingot, nil)

    -- toggle flips enabled state
    local toggled = goalMod.toggle(list, "*:Ingot")
    equal(toggled.enabled, true)
    equal(goalMod.toLegacyTargets(list).Ingot, 60)
    equal(goalMod.toggle(list, "nonexistent:item"), nil)

    -- Atomic write + read round-trip with PalIndustrialGoals\t1 header
    assert(goalMod.write(path, list))
    local f = assert(io.open(path, "rb"))
    local firstLine = f:read("*l"):gsub("\r$", "")
    f:close()
    equal(firstLine, "PalIndustrialGoals\t1")

    local loaded, loadErr = goalMod.read(path)
    equal(loadErr, nil)
    equal(#loaded, 3)
    equal(loaded[1].id, "*:Ingot")
    equal(loaded[1].target, 60)
    equal(loaded[1].enabled, true)
    equal(loaded[1].hysteresisPct, 5)
    equal(loaded[2].id, idA .. ":RefinedIngot")
    equal(loaded[2].target, 120)
    equal(loaded[2].hysteresisPct, 20)

    -- Remove and second write creates .previous backup; removing primary falls back to .previous
    equal(goalMod.remove(list, idB .. ":RefinedIngot"), true)
    equal(goalMod.remove(list, idB .. ":RefinedIngot"), false)
    assert(goalMod.write(path, list))
    os.remove(path)
    local function unexpectedLegacy() error("valid canonical goals must not read the legacy mirror") end
    local recovered, recErr = goalMod.read(path, unexpectedLegacy)
    equal(recErr, nil)
    equal(#recovered, 3)

    -- A saved per-camp goal must not be re-imported as a global goal from its legacy mirror.
    assert(goalMod.write(path, list))
    local reloaded, reloadErr = goalMod.read(path, unexpectedLegacy)
    equal(reloadErr, nil)
    equal(#reloaded, 2)
    equal(reloaded[1].id, "*:Ingot")
    equal(reloaded[2].id, idA .. ":RefinedIngot")
    assert(goalMod.write(path, {}))
    equal(#goalMod.read(path, unexpectedLegacy), 0)

    -- Legacy-only profiles migrate to global goals.
    os.remove(path)
    os.remove(path .. ".previous")
    local migrated, migrationErr = goalMod.read(path, function() return { Ore = 80 } end)
    equal(migrationErr, nil)
    equal(#migrated, 1)
    equal(migrated[1].id, "*:Ore")
    equal(migrated[1].target, 80)
    local _, legacyError = goalMod.read(path, function() return {}, "legacy failure" end)
    equal(legacyError, "legacy failure")

    -- An inaccessible canonical file or backup must not activate the legacy mirror.
    local oldOpen = io.open
    for _, deniedPath in ipairs({ path, path .. ".previous" }) do
        io.open = function(name, mode)
            if name == deniedPath then return nil, "permission denied", 13 end
            return oldOpen(name, mode)
        end
        local ok, unreadable, readErr = pcall(goalMod.read, path, unexpectedLegacy)
        io.open = oldOpen
        assert(ok, unreadable)
        equal(#unreadable, 0)
        assert(type(readErr) == "string" and readErr ~= "")
    end

    -- Fail-closed on corrupt header, malformed row, duplicate id, and out-of-range hysteresis
    local function writeRaw(content)
        local fh = assert(io.open(path, "wb"))
        assert(fh:write(content))
        fh:close()
    end
    writeRaw("BadHeader\t99\n*\tOre\t10\t1\t0\n")
    local c1, err1 = goalMod.read(path)
    equal(#c1, 0)
    assert(type(err1) == "string" and err1 ~= "")

    writeRaw("PalIndustrialGoals\t1\n*\tOre\tnotanumber\t1\t0\n")
    local c2, err2 = goalMod.read(path)
    equal(#c2, 0)
    assert(type(err2) == "string" and err2 ~= "")

    writeRaw("PalIndustrialGoals\t1\n*\tOre\t10\t1\t0\n*\tOre\t20\t1\t0\n")
    local c3, err3 = goalMod.read(path)
    equal(#c3, 0)
    assert(type(err3) == "string" and err3 ~= "")

    writeRaw("PalIndustrialGoals\t1\n*\tOre\t10\t1\t99\n")
    local c4, err4 = goalMod.read(path)
    equal(#c4, 0)
    assert(type(err4) == "string" and err4 ~= "")

    os.remove(path)
    os.remove(path .. ".previous")
    os.remove(path .. ".tmp")
end)

test("v0.5 Goal maintenance & hysteresis stops at target, holds inside band, and auto-resumes at threshold", function()
    local goalMod = require("industrial_goal")
    local runtime = goalMod.newRuntimeState()
    local campA = { id = "campA", name = "加工据点", stock = { [ingot] = 200, [product] = 50 } }
    local snap = {
        camps = { campA },
        campById = { campA = campA },
        stock = { [ingot] = 200, [product] = 50 },
        pending = {},
        awaiting = {},
        unknownPending = {},
        stationIds = {},
        stations = {
            { id = "benchA", camp = "campA", recipes = { craft = true }, idle = true, outputCount = 0, workSuitability = 5 },
        },
        recipes = {
            craft = { id = "craft", output = product, count = 1, materials = { [ingot] = 1 } },
        },
    }
    snap.stationIds.benchA = snap.stations[1]
    local goals = {
        { id = "campA:" .. product, campId = "campA", itemId = product, target = 100, enabled = true, hysteresisPct = 15 },
    }

    -- Below target: running, produces at campA
    local ev1 = goalMod.evaluate(snap, goals, runtime)
    equal(ev1.rows[1].state, "running")
    equal(#ev1.activeGoals, 1)
    assert(ev1.suitabilityDemands[5] and ev1.suitabilityDemands[5] >= 1)
    local act1 = planner.nextForGoals(snap, goals, nil, "campA", { runtime = runtime })
    equal(act1.kind, "produce")
    equal(act1.item, product)
    equal(act1.goalId, "campA:" .. product)

    -- Reaches target (current == 100): flips to "met" and stops producing
    campA.stock[product], snap.stock[product] = 100, 100
    local ev2 = goalMod.evaluate(snap, goals, runtime)
    equal(ev2.rows[1].state, "met")
    equal(#ev2.activeGoals, 0)
    equal(runtime.met["campA:" .. product], true)
    local act2, why2 = planner.nextForGoals(snap, goals, nil, "campA", { runtime = runtime })
    equal(act2, nil)
    equal(why2.code, "covered")

    -- Inside hysteresis band (100 - ceil(100 * 15 / 100) = 85): current=86 stays "met"
    campA.stock[product], snap.stock[product] = 86, 86
    local ev3 = goalMod.evaluate(snap, goals, runtime)
    equal(ev3.rows[1].state, "met")
    local act3, why3 = planner.nextForGoals(snap, goals, nil, "campA", { runtime = runtime })
    equal(act3, nil)
    equal(why3.code, "covered")

    -- current=80 + pending=6 => 86 > 85, still stays "met"
    campA.stock[product], snap.stock[product] = 80, 80
    snap.stations[1].queueItem, snap.stations[1].queueCount = product, 6
    local ev4 = goalMod.evaluate(snap, goals, runtime)
    equal(ev4.rows[1].pending, 6)
    equal(ev4.rows[1].state, "met")
    snap.stations[1].queueItem, snap.stations[1].queueCount = nil, 0

    -- Drops to threshold: current + pending == 85 <= 85 -> auto-resumes!
    campA.stock[product], snap.stock[product] = 85, 85
    local ev5 = goalMod.evaluate(snap, goals, runtime)
    equal(ev5.rows[1].state, "running")
    equal(runtime.met["campA:" .. product], false)
    local act5 = planner.nextForGoals(snap, goals, nil, "campA", { runtime = runtime })
    equal(act5.kind, "produce")
    equal(act5.item, product)
    equal(act5.batches, 15)
end)

test("v0.5 Cross-camp surplus dispatch respects camp reserves, recursive upstream, onlyCamp guard, and duplicate prevention", function()
    local refined = "RefinedIngot"
    local campA = { id = "campA", name = "据点A", stock = { [ore] = 0, [ingot] = 0, [refined] = 0 } }
    local campB = { id = "campB", name = "据点B", stock = { [ore] = 100, [ingot] = 0, [refined] = 100 } }
    local furnaceB = { id = "furnaceB", camp = "campB", recipes = { smelt_ingot = true }, idle = true, outputCount = 0, workSuitability = 1 }
    local furnaceA = { id = "furnaceA", camp = "campA", recipes = { smelt_refined = true }, idle = true, outputCount = 0, workSuitability = 1 }
    local snap = {
        camps = { campA, campB },
        campById = { campA = campA, campB = campB },
        stock = { [ore] = 100, [ingot] = 0, [refined] = 100 },
        pending = {},
        awaiting = {},
        unknownPending = {},
        stations = { furnaceA, furnaceB },
        stationIds = { furnaceA = furnaceA, furnaceB = furnaceB },
        recipes = {
            smelt_ingot = { id = "smelt_ingot", output = ingot, count = 1, materials = { [ore] = 2 } },
            smelt_refined = { id = "smelt_refined", output = refined, count = 1, materials = { [ingot] = 2 } },
        },
    }
    -- Camp A wants 100 RefinedIngot; Camp B has 100 RefinedIngot with 40 reserved for Camp B's own goal -> 60 surplus
    local goals = {
        { id = "campA:" .. refined, campId = "campA", itemId = refined, target = 100, enabled = true, hysteresisPct = 0 },
        { id = "campB:" .. refined, campId = "campB", itemId = refined, target = 40, enabled = true, hysteresisPct = 0 },
    }

    -- 1. Surplus transfer moves at most 60 from campB -> campA, never stealing campB's 40 reserve
    local act1 = planner.nextForGoals(snap, goals, nil, "campA")
    equal(act1.kind, "transfer")
    equal(act1.item, refined)
    equal(act1.source, "campB")
    equal(act1.destination, "campA")
    equal(act1.amount, 60)
    equal(act1.goalId, "campA:" .. refined)

    -- 2. Apply transfer: campA=60, campB=40 (0 surplus left). Camp A still needs 40 RefinedIngot -> needs Ingot -> needs Ore
    campA.stock[refined], campB.stock[refined] = 60, 40

    -- With onlyCamp="campA", upstream smelt_ingot is at campB -> blocked by onlyCamp safety guard
    local actGuard, whyGuard = planner.nextForGoals(snap, goals, nil, "campA")
    equal(actGuard, nil)
    equal(whyGuard.code, "access")
    equal(whyGuard.camp, "campB")

    -- With onlyCamp="campB", recursively plans upstream Ingot production at furnaceB
    local actUp = planner.nextForGoals(snap, goals, nil, "campB")
    equal(actUp.kind, "produce")
    equal(actUp.item, ingot)
    equal(actUp.station.id, "furnaceB")
    equal(actUp.goal, refined)
    equal(actUp.goalId, "campA:" .. refined)

    -- Duplicate prevention: pending or awaiting upstream Ingot prevents duplicate production orders
    snap.pending[ingot] = 80
    local actDup1, whyDup1 = planner.nextForGoals(snap, goals, nil, "campB")
    equal(actDup1, nil)
    equal(whyDup1.code, "queue")
    snap.pending[ingot] = 0
    snap.awaiting[ingot] = "furnaceB"
    local actDup2, whyDup2 = planner.nextForGoals(snap, goals, nil, "campB")
    equal(actDup2, nil)
    equal(whyDup2.code, "delivery")
    snap.awaiting[ingot] = nil

    -- Once Ingot is ready at campB, entering campA transfers Ingot then produces RefinedIngot
    campB.stock[ingot], snap.stock[ingot] = 40, 40
    local actMoveIngot = planner.nextForGoals(snap, goals, nil, "campA")
    equal(actMoveIngot.kind, "transfer")
    equal(actMoveIngot.item, ingot)
    equal(actMoveIngot.source, "campB")
    equal(actMoveIngot.destination, "campA")
    equal(actMoveIngot.amount, 40)

    campB.stock[ingot], campA.stock[ingot] = 0, 40
    local actRefine = planner.nextForGoals(snap, goals, nil, "campA")
    equal(actRefine.kind, "produce")
    equal(actRefine.item, refined)
    equal(actRefine.station.id, "furnaceA")
    equal(actRefine.batches, 20)
end)

test("v0.5 Auto-recovery backoff applies 15s -> 30s -> 60s, escalates at attempt 3, prunes expired, and clears on success", function()
    local goalMod = require("industrial_goal")
    local rt = goalMod.newRuntimeState()
    local diag = { code = "energy", message = "缺电" }

    local r1 = goalMod.recordFailure(rt, "campA:Ingot", diag, 1000)
    equal(r1.attempts, 1)
    equal(r1.untilTime, 1015)
    equal(r1.escalated, false)
    equal(rt.lastExceptions["campA:Ingot"].code, "energy")

    local r2 = goalMod.recordFailure(rt, "campA:Ingot", diag, 1020)
    equal(r2.attempts, 2)
    equal(r2.untilTime, 1050)
    equal(r2.escalated, false)

    local r3 = goalMod.recordFailure(rt, "campA:Ingot", diag, 1060)
    equal(r3.attempts, 3)
    equal(r3.untilTime, 1120)
    equal(r3.escalated, true)

    local r4 = goalMod.recordFailure(rt, "campA:Ingot", diag, 1130)
    equal(r4.attempts, 4)
    equal(r4.untilTime, 1190)
    equal(r4.escalated, true)

    -- pruneFailures cleans only expired entries
    goalMod.recordFailure(rt, "campB:Ore", diag, 1185) -- expires at 1200
    goalMod.pruneFailures(rt, 1189)
    assert(rt.failures["campA:Ingot"] ~= nil)
    assert(rt.failures["campB:Ore"] ~= nil)
    goalMod.pruneFailures(rt, 1190)
    equal(rt.failures["campA:Ingot"], nil)
    assert(rt.failures["campB:Ore"] ~= nil)

    -- clearFailure resets both failures and lastExceptions on success
    goalMod.clearFailure(rt, "campB:Ore")
    equal(rt.failures["campB:Ore"], nil)
    equal(rt.lastExceptions["campB:Ore"], nil)
end)

test("v0.5 Deterministic Pal scheduling uses goalDemands + passives, skips unhealthy/locked/sleeping, and honors advisory guards", function()
    local wfOpt = require("industrial_workforce_opt")
    local wfSnap = {
        readable = true,
        camps = {
            campA = {
                { name = "锁定工", characterId = "LockedPal", suitabilities = { [5] = 4 }, disabled = { [5] = true }, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
                { name = "阵亡工", characterId = "DeadPal", suitabilities = { [5] = 4 }, disabled = {}, dead = true, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
                { name = "生病工", characterId = "SickPal", suitabilities = { [5] = 4 }, disabled = {}, sanity = 100, stomachRate = 0.9, sick = 2, currentSuitability = 0 },
                { name = "低SAN工", characterId = "LowSanPal", suitabilities = { [5] = 4 }, disabled = {}, sanity = 25, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
                { name = "沉睡工", characterId = "SleepDayPal", suitabilities = { [5] = 4 }, disabled = {}, sleeping = true, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
                { name = "夜行工匠", characterId = "NocturnalCrafter", suitabilities = { [5] = 2 }, disabled = {}, sleeping = true, passives = { "CraftSpeed_up2", "Nocturnal" }, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
                { name = "普通工", characterId = "PlainPal", suitabilities = { [5] = 3 }, disabled = {}, sleeping = false, passives = {}, sanity = 100, stomachRate = 0.9, sick = 0, currentSuitability = 0 },
            },
        },
    }
    local snap = { stations = {} }

    -- Default (experimentalPalAutoAssign == false): advisory mode, picks NocturnalCrafter (20 + 30 + 12 = 62 > PlainPal 30)
    local planAdv = wfOpt.plan(snap, wfSnap, nil, {}, {
        now = 2000,
        goalDemands = { [5] = 3 },
        experimentalPalAutoAssign = false,
    })
    equal(planAdv.mode, "advisory")
    equal(planAdv.advisoryOnly, true)
    equal(planAdv.suitDistribution[5].count, 2) -- only NocturnalCrafter & PlainPal are healthy and awake/nocturnal

    local reassigns, restNames = {}, {}
    for _, act in ipairs(planAdv.actions) do
        if act.kind == "reassign" then
            reassigns[#reassigns + 1] = act
        elseif act.kind == "rest" then
            restNames[act.palName] = true
        end
    end
    equal(#reassigns, 1)
    equal(reassigns[1].palName, "夜行工匠")
    equal(reassigns[1].toSuit, 5)
    assert(restNames["阵亡工"] and restNames["生病工"] and restNames["低SAN工"])
    equal(restNames["锁定工"], nil)
    equal(restNames["沉睡工"], nil)

    -- With experimentalPalAutoAssign == true and no conflicts -> mode == "active"
    local planActive = wfOpt.plan(snap, wfSnap, nil, {}, {
        now = 2000,
        goalDemands = { [5] = 3 },
        experimentalPalAutoAssign = true,
    })
    equal(planActive.mode, "active")
    equal(planActive.advisoryOnly, false)

    -- With conflicts present, stays "advisory" even when experimentalPalAutoAssign == true
    local planConflict = wfOpt.plan(snap, wfSnap, nil, {}, {
        now = 2000,
        goalDemands = { [5] = 3 },
        experimentalPalAutoAssign = true,
        conflicts = { "PalWorkPriority" },
    })
    equal(planConflict.mode, "advisory")
    equal(planConflict.advisoryOnly, true)
end)

test("v0.5 Default-OFF experimental safety guards in config and game adapter", function()
    local configMod = require("industrial_config")
    local cfg = configMod.defaults()
    equal(cfg.experimentalRemoteDispatch, false)
    equal(cfg.experimentalPalAutoAssign, false)
    equal(cfg.goalHysteresisPct, 10)

    -- Config round-trip for experimental flags + goalHysteresisPct
    local path = temporaryPath()
    os.remove(path)
    os.remove(path .. ".previous")
    cfg.experimentalRemoteDispatch = true
    cfg.experimentalPalAutoAssign = true
    cfg.goalHysteresisPct = 25
    assert(configMod.write(path, cfg))
    local loadedOn = configMod.read(path)
    equal(loadedOn.experimentalRemoteDispatch, true)
    equal(loadedOn.experimentalPalAutoAssign, true)
    equal(loadedOn.goalHysteresisPct, 25)

    cfg.experimentalRemoteDispatch = false
    cfg.experimentalPalAutoAssign = false
    assert(configMod.write(path, cfg))
    local loadedOff = configMod.read(path)
    equal(loadedOff.experimentalRemoteDispatch, false)
    equal(loadedOff.experimentalPalAutoAssign, false)
    os.remove(path)
    os.remove(path .. ".previous")

    -- game.experimentalAssignWorker refuses by default when disabled, executes only when explicitly enabled on authority
    local prevFind = StaticFindObject
    local assignCalls = 0
    local hasAuth = true
    local mockPc = {
        IsValid = function() return true end,
        HasAuthority = function() return hasAuth end,
    }
    local mockBaseCampNet = {
        IsValid = function() return true end,
        RequestFixedAssignWorkInBaseCamp_ToServer = function() assignCalls = assignCalls + 1 end,
    }
    local mockUtility = {
        IsValid = function() return true end,
        GetNetworkTransmitter = function()
            return {
                IsValid = function() return true end,
                GetBaseCamp = function() return mockBaseCampNet end,
            }
        end,
    }
    game.resetCaches()
    StaticFindObject = function(p)
        if p == "/Script/Pal.Default__PalUtility" then return mockUtility end
        return nil
    end
    local okDef, errDef = game.experimentalAssignWorker({ pc = mockPc }, "c1", "w1", "i1")
    equal(okDef, false)
    assert(type(errDef) == "string" and errDef:find("默认禁用", 1, true))
    equal(assignCalls, 0)

    local okOff = game.experimentalAssignWorker({ pc = mockPc }, "c1", "w1", "i1", { experimentalPalAutoAssign = false })
    equal(okOff, false)
    equal(assignCalls, 0)

    hasAuth = false
    local okClient = game.experimentalAssignWorker({ pc = mockPc }, "c1", "w1", "i1", { experimentalPalAutoAssign = true })
    equal(okClient, false)
    equal(assignCalls, 0)

    hasAuth = true
    local okOn = game.experimentalAssignWorker({ pc = mockPc }, "c1", "w1", "i1", { experimentalPalAutoAssign = true })
    equal(okOn, true)
    equal(assignCalls, 1)

    -- game.startOrder and game.move still refuse remote execution by default
    local factory = {
        IsValid = function() return true end,
        GetBaseCampIdBelongTo = function() return { A = 1, B = 0, C = 0, D = 0 } end,
    }
    local station = { camp = game.guid(factory:GetBaseCampIdBelongTo()), idle = true, recipes = { craft = true }, model = factory }
    local startRes, startMsg = game.startOrder({ currentCamp = "otherCamp" }, station, { id = "craft" }, 1, function() end)
    equal(startRes, nil)
    equal(startMsg, "等待进入生产据点")

    local moveState = { campById = { a = { id = "a", containers = {} }, b = { id = "b", containers = {} } } }
    local moveRes, moveMsg, moveCode = game.move({ currentCamp = "a" }, moveState, { source = "a", destination = "b", item = ingot, amount = 1 }, function() end)
    equal(moveRes, nil)
    equal(moveMsg, "等待进入调拨目标据点")
    equal(moveCode, "access")

    game.resetCaches()
    StaticFindObject = prevFind
end)

test("v0.5 Goal Console UI enforces zero overlap, pooling, IME protection, and clean switch to all 7 advanced tabs", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("GoalPawn")
    local pc = h.makePC("GoalPC", pawn, false)
    local campId = "abcdef1234567890abcdef1234567890"
    local ctx = { pc = pc, pawn = pawn, currentCamp = campId }

    local snap = {
        at = 1000, chests = 4, stock = { [product] = 10, [ingot] = 60, [ore] = 200 },
        camps = { { id = campId, name = "主基地", chestCount = 4, stationCount = 2 } },
        campById = { [campId] = { id = campId, name = "主基地" } },
        stations = { { id = "11111122222233333344444455555566", camp = campId, queueItem = product, queueCount = 5, outputCount = 0 } },
    }
    local states = { "running", "met", "blocked", "paused", "syncing", "running", "met", "running", "blocked" }
    local goalRows = {}
    for i = 1, 9 do
        goalRows[i] = {
            id = campId .. ":Item" .. i,
            campId = campId,
            campLabel = "主基地",
            itemId = "Item" .. i,
            itemLabel = "工业产物" .. i,
            current = i * 10,
            target = 100,
            pending = i % 2 == 0 and 5 or 0,
            enabled = states[i] ~= "paused",
            state = states[i],
        }
    end
    local consoleView = dashboard.goalConsole(snap, goalRows, {
        lang = "zh-CN",
        automation = true,
        campId = campId,
        itemId = product,
        itemLabel = "精炼产品",
        searchQuery = "精炼",
        searchDraft = "精炼",
        targetDraft = "100",
        targetError = "提示：输入 1..1000000 的整数",
        candidates = {
            { id = product, label = "精炼产品", stock = 10 },
            { id = ingot, label = "金属铸块", stock = 60 },
            { id = ore, label = "金属矿石", stock = 200 },
            { id = "Coal", label = "石炭", stock = 45 },
        },
        exceptions = {
            { code = "energy", title = "据点缺电", detail = "熔炉等待发电帕鲁", severity = "error" },
            { code = "material", title = "原料不足", detail = "缺少石炭 ×20", severity = "warn" },
            { code = "review", title = "订单待核验", detail = "请前往核验设备状态", severity = "error", canReview = true },
            { code = "path", title = "路径受阻", detail = "帕鲁无法接近工作台", severity = "warn" },
        },
        currentAction = "正在执行：主基地 生产 精炼产品 ×20",
        palPlanNote = "帕鲁建议：将夜行工匠分配至手工作业（只读建议模式）",
        page = 1,
    })
    equal(consoleView.summary.total, 9)
    equal(consoleView.needsReview, true)
    equal(consoleView.pages, 2)

    local function assertZeroOverlap(tag)
        local labels, interactives = {}, {}
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940,
                tag .. ": out of bounds (" .. s.x .. "," .. s.y .. "," .. s.w .. "," .. s.h .. ")")
            if w._cls:find("TextBlock", 1, true) then
                for _, other in ipairs(labels) do
                    local ox = s.x < other.x + other.w and other.x < s.x + s.w
                    local oy = s.y < other.y + other.h and other.y < s.y + s.h
                    assert(not (ox and oy), tag .. ": overlapping labels " .. w._text .. " / " .. other._widget._text)
                end
                labels[#labels + 1] = s
            elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                for _, other in ipairs(interactives) do
                    local ox = s.x < other.x + other.w and other.x < s.x + s.w
                    local oy = s.y < other.y + other.h and other.y < s.y + s.h
                    assert(not (ox and oy), tag .. ": overlapping interactive widgets " .. w._cls .. " / " .. other._widget._cls)
                end
                interactives[#interactives + 1] = s
            end
        end
        return labels, interactives
    end

    -- 1. Render goal_console and assert zero overlap & presence of both persistent text boxes
    panel.show(ctx, { tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })
    local _, gcInteractives = assertZeroOverlap("goal_console")
    local gcBoxes = {}
    for _, s in ipairs(gcInteractives) do
        if s._widget._cls:find("EditableTextBox", 1, true) then gcBoxes[#gcBoxes + 1] = s._widget end
    end
    equal(#gcBoxes, 2)
    local searchBox, targetBox = gcBoxes[1], gcBoxes[2]
    equal(searchBox._text, "精炼")
    equal(targetBox._text, "100")

    -- 2. Steady-state redraw in goal_console: 0 ClearChildren, 0 rebuilds, 0 StaticFindObject
    h.resetCounts()
    panel.show(ctx, { tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)

    -- 3. Focus & IME protection in goal_console for both searchBox and targetBox
    assert(panel.focusSearch(ctx))
    equal(panel.isTextFocused(ctx), true)
    equal(panel.focusedInput(ctx), "search")
    searchBox._text = "正在输入精炼"
    consoleView.forceSearchText = false
    panel.show(ctx, { tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })
    equal(searchBox._text, "正在输入精炼")
    -- Hover-only button beneath IME popup must NOT trigger hitTest while searchBox focused
    local someBtn
    for _, s in ipairs(gcInteractives) do
        if s._widget._cls:find("Button", 1, true) then someBtn = s._widget; break end
    end
    assert(someBtn)
    someBtn._hovered = true
    someBtn._pressed = false
    equal(panel.hitTest(ctx), nil)
    someBtn._hovered = false
    -- Explicit forceSearchText overwrites focused box
    consoleView.searchDraft = ""
    consoleView.searchQuery = ""
    consoleView.forceSearchText = true
    panel.show(ctx, { tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })
    equal(searchBox._text, "")

    assert(panel.focusTarget(ctx))
    equal(panel.focusedInput(ctx), "target")
    targetBox._text = "250"
    consoleView.forceTargetText = false
    panel.show(ctx, { tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })
    equal(targetBox._text, "250")
    consoleView.targetDraft = "150"
    consoleView.forceTargetText = true
    panel.show(ctx, { tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })
    equal(targetBox._text, "150")
    assert(panel.clearTextFocus(ctx))
    equal(panel.isTextFocused(ctx), false)

    -- 4. Switch to overview (and all 7 advanced tabs): text boxes collapse cleanly on overview,
    --    and [← 目标控制台] header button is present with zero overlap across all 7 tabs
    local cfg = require("industrial_config").defaults()
    local settings = dashboard.settings(cfg, 1, {}, nil)
    settings.first, settings.last, settings.page, settings.pages = 1, #settings.rows, 1, 1
    local obs = {}
    for i = 1, 3 do history.record(obs, { at = 100 + i * 10, stock = { [product] = i * 5 }, storage = { s1 = true } }, { [product] = 50 }) end
    local stockRow = { label = "产品", stock = 10, target = 50, queued = 5, buffered = 2, inTransit = 0 }
    local advViews = {
        overview = dashboard.home(snap, { [product] = 50 }, { currentCamp = campId, itemLabel = function(id) return id end }),
        inventory = { heading = "库存与目标", scope = "goals", query = "", rows = { stockRow }, selection = 1 },
        production = dashboard.production(snap, {}, function(id) return id end),
        logistics = dashboard.logistics(snap, nil, {}, nil, function(id) return id end),
        advisor = { heading = "帕鲁顾问", advisorEnabled = true, strategyButton = "策略：综合收益", details = { "建议一" } },
        history = dashboard.stockTrend(stockRow, history.metrics(obs, product), nil, "zh-CN"),
        settings = settings,
    }
    for _, tab in ipairs(dashboard.tabs) do
        panel.show(ctx, { tabs = dashboard.tabs, section = tab.id, automation = true, content = advViews[tab.id] })
        local _, tabInteractives = assertZeroOverlap("advanced:" .. tab.id)
        local activeBoxes, hasBackConsole = 0, false
        for _, s in ipairs(tabInteractives) do
            local w = s._widget
            if w._cls:find("EditableTextBox", 1, true) then
                activeBoxes = activeBoxes + 1
            elseif w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action == "enterConsole" then hasBackConsole = true end
            end
        end
        assert(hasBackConsole, tab.id .. ": missing [← 目标控制台] enterConsole header button")
        if tab.id == "inventory" then
            equal(activeBoxes, 2)
        else
            equal(activeBoxes, 0)
        end
    end
    equal(h.counts.clearChildren, 0)
    panel.close(ctx)
end)

test("v0.5 Review fixes: incomplete preserves met, camp surplus prevents overproduction, and previewOnly preserves dwell", function()
    local goalMod = require("industrial_goal")
    local wfOpt = require("industrial_workforce_opt")

    -- 1. P0 secondary: incomplete snapshot must NOT clobber runtime.met[id]
    local rt = goalMod.newRuntimeState()
    local campA = { id = "campA", name = "据点A", stock = { [ingot] = 200, [product] = 100 } }
    local campB = { id = "campB", name = "据点B", stock = { [ingot] = 0, [product] = 0 } }
    local snap = {
        camps = { campA, campB },
        campById = { campA = campA, campB = campB },
        stock = { [ingot] = 200, [product] = 100 },
        pending = {}, awaiting = {}, unknownPending = {},
        stationIds = {},
        stations = {
            { id = "benchA", camp = "campA", recipes = { craft = true }, idle = true, outputCount = 0, workSuitability = 5 },
        },
        recipes = {
            craft = { id = "craft", output = product, count = 1, materials = { [ingot] = 1 } },
        },
    }
    snap.stationIds.benchA = snap.stations[1]
    local gA = { { id = "campA:" .. product, campId = "campA", itemId = product, target = 100, enabled = true, hysteresisPct = 10 } }
    goalMod.evaluate(snap, gA, rt)
    equal(rt.met["campA:" .. product], true)

    -- Simulate incomplete chest read showing 0 stock
    campA.stock[product] = 0
    snap.stock[product] = 0
    snap.incomplete = true
    goalMod.evaluate(snap, gA, rt)
    equal(rt.met["campA:" .. product], true) -- must remain met during incomplete sync!

    -- 2. P1: CampA has 150 surplus product; CampB wants 100 product; player is in CampA (onlyCamp = "campA")
    -- Must NOT schedule overproduction in CampA; must surface "access" waiting to enter CampB!
    snap.incomplete = false
    campA.stock[product] = 150
    campB.stock[product] = 0
    snap.stock[product] = 150
    local gB = { { id = "campB:" .. product, campId = "campB", itemId = product, target = 100, enabled = true, hysteresisPct = 10 } }
    local act, why = planner.nextForGoals(snap, gB, {}, "campA", { runtime = goalMod.newRuntimeState() })
    equal(act, nil)
    equal(why.code, "access")
    equal(why.camp, "campB")

    -- 3. P2: workforceOpt.plan with previewOnly = true must NOT mutate state.lastChangeAt
    local optState = {}
    local wfSnap = {
        readable = true,
        camps = {
            campA = {
                { characterId = "p1", name = "帕鲁甲", sanity = 90, stomachRate = 0.9, dead = false, sick = false,
                  sleeping = false, currentSuitability = 0, suitabilities = { [5] = 3 }, disabled = {} },
            },
        },
    }
    local p1 = wfOpt.plan(snap, wfSnap, nil, optState, { now = 1000, goalDemands = { [5] = 2 }, previewOnly = true })
    equal(#p1.actions, 1)
    local p2 = wfOpt.plan(snap, wfSnap, nil, optState, { now = 1005, goalDemands = { [5] = 2 }, previewOnly = true })
    equal(#p2.actions, 1) -- still visible on subsequent UI redraws!
end)

test("v0.5.0-rc.2 workforce.scanLiveWorkers safely joins WorkerDirector containers and AssignRepInfoArray without dangerous APIs", function()
    local prevFindAll, prevStaticFind, prevFName = FindAllOf, StaticFindObject, FName
    local function guid(a, b, c, d) return { A = a, B = b or 0, C = c or 0, D = d or 0 } end
    local function valid() return true end
    local function asName(v) return { ToString = function() return v end } end
    local function remoteParam(v) return { get = function() return v end } end

    local dangerousCalls = 0
    local function tripDanger()
        dangerousCalls = dangerousCalls + 1
        return nil
    end

    local campGuid = guid(11, 22, 33, 44)
    local otherCampGuid = guid(99, 0, 0, 0)
    local campKey = game.guid(campGuid)
    local containerGuid = guid(501, 502, 503, 504)
    local otherContainerGuid = guid(901, 0, 0, 0)
    local workGuid = guid(701, 702, 703, 704)
    local workKey = game.guid(workGuid)

    local workerInstGuid = guid(1001, 1002, 1003, 1004)
    local fixedInstGuid = guid(2001, 2002, 2003, 2004)
    local playerInstGuid = guid(3001, 0, 0, 0)
    local otomoInstGuid = guid(4001, 0, 0, 0)
    local foreignInstGuid = guid(5001, 0, 0, 0)
    local zeroGuid = guid(0, 0, 0, 0)

    local trapSlotArray = setmetatable({}, {
        __index = function() return tripDanger() end,
        __len = function() tripDanger(); return 0 end,
    })
    local charContainer = setmetatable({
        IsValid = valid,
        ID = { ID = containerGuid },
    }, {
        __index = function(_, k)
            if k == "SlotArray" then
                tripDanger()
                return trapSlotArray
            end
            return nil
        end,
    })
    local director = {
        IsValid = valid,
        BaseCampId = campGuid,
        CharacterContainer = charContainer,
    }
    local foreignDirector = {
        IsValid = valid,
        BaseCampId = otherCampGuid,
        CharacterContainer = { IsValid = valid, ID = { ID = otherContainerGuid } },
    }

    local fixedAssign = {
        IsValid = valid,
        IsAssigned = function() return true end,
        IsFixed = function() return true end,
        GetAssignedIndividualId = function() return { PlayerUId = zeroGuid, InstanceId = fixedInstGuid } end,
    }
    local dynamicAssign = {
        IsValid = valid,
        IsAssigned = function() return true end,
        IsFixed = function() return false end,
        GetAssignedIndividualId = function() return { PlayerUId = zeroGuid, InstanceId = workerInstGuid } end,
    }
    local workObj = {
        IsValid = valid,
        GetId = function() return workGuid end,
        AssignRepInfoArray = {
            Items = {
                remoteParam({ WorkAssign = fixedAssign }),
                remoteParam({ WorkAssign = dynamicAssign }),
            },
        },
    }

    local function makeIndiv(opts)
        return {
            IsValid = valid,
            IndividualId = { PlayerUId = opts.playerUId or zeroGuid, InstanceId = opts.instanceId },
            BaseCampId = opts.baseCampId,
            IndividualActor = opts.isOtomo and {
                IsValid = valid,
                CharacterParameterComponent = { IsValid = valid, IsOtomo = function() return true end },
            } or nil,
            SaveParameter = {
                IsPlayer = opts.isPlayer == true,
                SlotId = opts.containerId and { ContainerId = { ID = opts.containerId } } or nil,
                CharacterID = asName(opts.characterId or "Anubis"),
                NickName = asName(opts.nickName or ""),
                PassiveSkillList = opts.passives or {},
                WorkSuitabilityOptionInfo = { OffWorkSuitabilityList = opts.offList or {} },
            },
            GetWorkSuitabilityRankWithCharacterRank = function(_, s)
                return (opts.ranks and opts.ranks[s]) or 0
            end,
            GetCraftSpeed_withBuff_WorkSuitability = function(_, s)
                return (opts.speeds and opts.speeds[s]) or 0
            end,
            GetSanityValue = function() return opts.sanity or 100 end,
            GetFullStomachRate = function() return opts.stomach or 1.0 end,
            GetWorkerSick = function() return opts.sickType or 0 end,
            IsSleeping = function() return opts.sleeping == true end,
            IsDead = function() return opts.dead == true end,
            IsNocturnal = function() return opts.nocturnal == true end,
            GetCurrentWorkSuitability = function() return opts.curSuit or 0 end,
            GetHandle = tripDanger,
            TryGetIndividualParameter = tripDanger,
        }
    end

    local workerIndiv = makeIndiv({
        instanceId = workerInstGuid,
        containerId = containerGuid,
        characterId = "Anubis",
        nickName = "工匠阿努比斯",
        passives = { remoteParam(asName("CraftSpeed_up2")), remoteParam(asName("Nocturnal")) },
        offList = { remoteParam(8) },
        ranks = { [5] = 4, [8] = 3, [12] = 2 },
        speeds = { [5] = 280, [8] = 190, [12] = 150 },
        sanity = 88,
        stomach = 0.85,
        sickType = 1,
        curSuit = 5,
    })
    local fixedIndiv = makeIndiv({
        instanceId = fixedInstGuid,
        containerId = containerGuid,
        characterId = "FoxMage",
        nickName = "",
        passives = { remoteParam(asName("PAL_CorporateSlave")) },
        ranks = { [1] = 2, [5] = 3 },
        speeds = { [1] = 160, [5] = 210 },
        sanity = 95,
        stomach = 0.9,
        sickType = 0,
        curSuit = 1,
    })
    local duplicateWorkerIndiv = makeIndiv({
        instanceId = workerInstGuid,
        containerId = containerGuid,
        characterId = "Anubis",
    })
    local playerIndiv = makeIndiv({
        instanceId = playerInstGuid,
        containerId = containerGuid,
        isPlayer = true,
        characterId = "Player",
    })
    local otomoIndiv = makeIndiv({
        instanceId = otomoInstGuid,
        containerId = containerGuid,
        isOtomo = true,
        characterId = "CatMage",
    })
    local foreignIndiv = makeIndiv({
        instanceId = foreignInstGuid,
        containerId = otherContainerGuid,
        characterId = "Horus",
    })

    FName = asName
    StaticFindObject = function()
        return {
            IsValid = valid,
            GetDatabaseCharacterParameter = function()
                tripDanger()
                return {
                    IsValid = valid,
                    MonsterParameterDataTable = { IsValid = valid, ForEachRow = tripDanger },
                }
            end,
        }
    end
    FindAllOf = function(cls)
        if cls == "PalBaseCampWorkerDirector" then return { director, foreignDirector } end
        if cls == "PalWorkBase" then return { workObj } end
        if cls == "PalIndividualCharacterParameter" then
            return { playerIndiv, otomoIndiv, foreignIndiv, workerIndiv, duplicateWorkerIndiv, fixedIndiv }
        end
        if cls == "PalPlayerDataPalStorage" then
            tripDanger()
            return {}
        end
        return {}
    end

    local snap = { campById = { [campKey] = { id = campKey, name = "工业主据点" } } }

    -- Safe-mode default scan stays empty & untouched
    local wfSafe = workforce.scan({}, snap)
    equal(wfSafe.readable, false)
    equal(wfSafe.totalWorkers, 0)
    equal(dangerousCalls, 0)

    -- Live scan via scanLiveWorkers (and delegated scan with liveActors = true)
    local wf = workforce.scan({}, snap, { liveActors = true })
    equal(dangerousCalls, 0)
    equal(wf.readable, true)
    equal(wf.totalWorkers, 2)
    equal(wf.ownedSpecies.Anubis, 1)
    equal(wf.ownedSpecies.FoxMage, 1)
    equal(wf.ownedSpecies.CatMage, nil)
    equal(wf.ownedSpecies.Horus, nil)

    local byInst = {}
    for _, pal in ipairs(wf.camps[campKey]) do byInst[pal.instKey] = pal end

    local workerKey = game.guid(workerInstGuid)
    local fixedKey = game.guid(fixedInstGuid)
    local wPal = byInst[workerKey]
    local fPal = byInst[fixedKey]
    assert(wPal and fPal)

    -- Exact extraction for worker Pal (including all-zero PlayerUId & RemoteUnrealParam unwrapping)
    equal(wPal.instKey, workerKey)
    equal(wPal.name, "工匠阿努比斯")
    equal(wPal.characterId, "Anubis")
    equal(wPal.palIdTable.PlayerUId.A, 0)
    equal(wPal.palIdTable.PlayerUId.B, 0)
    equal(wPal.palIdTable.PlayerUId.C, 0)
    equal(wPal.palIdTable.PlayerUId.D, 0)
    equal(wPal.palIdTable.InstanceId.A, 1001)
    equal(wPal.palIdTable.InstanceId.D, 1004)
    equal(wPal.palIdTable.DebugName, "")
    equal(wPal.suitabilities[5], 4)
    equal(wPal.suitabilities[8], 3)
    equal(wPal.suitabilities[12], 2)
    equal(wPal.craftSpeeds[5], 280)
    equal(wPal.craftSpeeds[8], 190)
    equal(wPal.craftSpeeds[12], 150)
    equal(#wPal.passives, 2)
    equal(wPal.passives[1], "CraftSpeed_up2")
    equal(wPal.passives[2], "Nocturnal")
    equal(wPal.disabled[8], true)
    equal(wPal.disabled[5], nil)
    equal(wPal.sick, true)
    equal(wPal.sickType, 1)
    equal(wPal.isFixed, false)
    equal(wPal.fixedWorkId, nil)

    -- Exact extraction for player-fixed Pal via AssignRepInfoArray.Items
    equal(fPal.instKey, fixedKey)
    equal(fPal.name, "FoxMage")
    equal(fPal.sick, false)
    equal(fPal.sickType, 0)
    equal(fPal.isFixed, true)
    equal(fPal.fixedWorkId, workKey)
    equal(fPal.passives[1], "PAL_CorporateSlave")

    FindAllOf, StaticFindObject, FName = prevFindAll, prevStaticFind, prevFName
end)

test("v0.5.0-rc.2 workforceOpt.dispatchPlan respects player-fixed/locks/health, picks fastest idle Pal, and cleans up modManaged", function()
    local wfOpt = require("industrial_workforce_opt")
    local campGuid = { A = 10, B = 0, C = 0, D = 0 }
    local workGuid = { A = 50, B = 0, C = 0, D = 0 }
    local function palId(n)
        return { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = n, B = 0, C = 0, D = 0 }, DebugName = "" }
    end

    local bench = {
        id = "st_bench",
        camp = "campA",
        idle = false,
        queueCount = 5,
        workState = 1,
        workId = "work_bench_1",
        workGuid = workGuid,
        assignableFixedType = 0,
        assignedWorkers = 0,
        fixedWorkers = 0,
        maxWorkers = 2,
        workSuitability = 5,
        energyWaiting = false,
        cannotApproach = false,
    }
    local snap = {
        campById = { campA = { id = "campA", name = "据点A", guid = campGuid } },
        stations = { bench },
        stationIds = { st_bench = bench },
    }

    local palFixed = { instKey = "p_fixed", palIdTable = palId(1), name = "玩家手固定", isFixed = true,
        suitabilities = { [5] = 4 }, craftSpeeds = { [5] = 900 }, disabled = {}, sanity = 100, stomachRate = 1.0, sick = false, sickType = 0, currentSuitability = 0 }
    local palDisabled = { instKey = "p_disabled", palIdTable = palId(2), name = "工种锁定", isFixed = false,
        suitabilities = { [5] = 4 }, craftSpeeds = { [5] = 900 }, disabled = { [5] = true }, sanity = 100, stomachRate = 1.0, sick = false, sickType = 0, currentSuitability = 0 }
    local palSick = { instKey = "p_sick", palIdTable = palId(3), name = "生病工", isFixed = false,
        suitabilities = { [5] = 4 }, craftSpeeds = { [5] = 900 }, disabled = {}, sanity = 100, stomachRate = 1.0, sick = true, sickType = 1, currentSuitability = 0 }
    local palLowSan = { instKey = "p_lowsan", palIdTable = palId(4), name = "低SAN工", isFixed = false,
        suitabilities = { [5] = 4 }, craftSpeeds = { [5] = 900 }, disabled = {}, sanity = 30, stomachRate = 1.0, sick = false, sickType = 0, currentSuitability = 0 }
    local palSleep = { instKey = "p_sleep", palIdTable = palId(5), name = "日行沉睡工", isFixed = false,
        suitabilities = { [5] = 4 }, craftSpeeds = { [5] = 900 }, disabled = {}, sanity = 100, stomachRate = 1.0, sick = false, sickType = 0, sleeping = true, nocturnal = false, currentSuitability = 0 }
    local palBusy = { instKey = "p_busy", palIdTable = palId(6), name = "忙碌工", isFixed = false,
        suitabilities = { [5] = 3 }, craftSpeeds = { [5] = 280 }, disabled = {}, sanity = 100, stomachRate = 1.0, sick = false, sickType = 0, currentSuitability = 8 }
    local palIdleSlower = { instKey = "p_idle_slow", palIdTable = palId(7), name = "空闲慢工", isFixed = false,
        suitabilities = { [5] = 3 }, craftSpeeds = { [5] = 120 }, disabled = {}, sanity = 100, stomachRate = 1.0, sick = false, sickType = 0, currentSuitability = 0 }
    local palIdleFast = { instKey = "p_idle_fast", palIdTable = palId(8), name = "空闲快工", isFixed = false,
        suitabilities = { [5] = 3 }, craftSpeeds = { [5] = 240 }, disabled = {}, sanity = 100, stomachRate = 1.0, sick = false, sickType = 0, currentSuitability = 0 }

    local wf = {
        readable = true,
        camps = {
            campA = { palFixed, palDisabled, palSick, palLowSan, palSleep, palBusy, palIdleSlower, palIdleFast },
        },
    }

    -- 1. Advisory guards: conflicts or palAutoDispatch == false block new assigns
    local advConflict = wfOpt.dispatchPlan(snap, wf, {}, {}, { now = 1000, palAutoDispatch = true, conflicts = { "PalWorkPriority" } })
    equal(advConflict.mode, "advisory")
    equal(#advConflict.assigns, 0)

    local advOff = wfOpt.dispatchPlan(snap, wf, {}, {}, { now = 1000, palAutoDispatch = false })
    equal(advOff.mode, "advisory")
    equal(#advOff.assigns, 0)

    -- 2. Active dispatch skips fixed/disabled/unhealthy/sleeping non-nocturnal and picks fastest idle Pal
    local optState = {}
    local plan1 = wfOpt.dispatchPlan(snap, wf, {}, optState, { now = 1000, palAutoDispatch = true })
    equal(plan1.mode, "active")
    equal(#plan1.unassigns, 0)
    equal(#plan1.assigns, 1)
    equal(plan1.assigns[1].instKey, "p_idle_fast")
    equal(plan1.assigns[1].stationId, "st_bench")
    equal(plan1.assigns[1].suit, 5)
    equal(plan1.assigns[1].campGuid.A, 10)
    equal(plan1.assigns[1].workGuid.A, 50)

    -- 3. Automatic unassign cleanup for modManaged entries
    local modManaged = { [plan1.assigns[1].instKey] = plan1.assigns[1] }

    -- While station is active and Pal healthy, keep assignment
    local keepPlan = wfOpt.dispatchPlan(snap, wf, modManaged, optState, { now = 1010, palAutoDispatch = true })
    equal(#keepPlan.unassigns, 0)
    equal(#keepPlan.assigns, 0)

    -- Station becomes idle -> unassigns even when conflicts exist!
    bench.idle = true
    local idleCleanup = wfOpt.dispatchPlan(snap, wf, modManaged, optState, {
        now = 1020, palAutoDispatch = true, conflicts = { "PalAutoAssign" },
    })
    equal(idleCleanup.mode, "advisory")
    equal(#idleCleanup.assigns, 0)
    equal(#idleCleanup.unassigns, 1)
    equal(idleCleanup.unassigns[1].instKey, "p_idle_fast")
    equal(idleCleanup.unassigns[1].reason, "station_idle")

    -- Queue becomes 0 -> unassigns even when palAutoDispatch == false!
    bench.idle, bench.queueCount = false, 0
    local queueCleanup = wfOpt.dispatchPlan(snap, wf, modManaged, optState, { now = 1030, palAutoDispatch = false })
    equal(queueCleanup.mode, "advisory")
    equal(#queueCleanup.assigns, 0)
    equal(#queueCleanup.unassigns, 1)
    equal(queueCleanup.unassigns[1].reason, "queue_empty")

    -- Station active again; Pal becomes low-SAN -> unassigns
    bench.queueCount = 5
    palIdleFast.sanity = 25
    local sanCleanup = wfOpt.dispatchPlan(snap, wf, modManaged, optState, { now = 1040, palAutoDispatch = true })
    equal(#sanCleanup.unassigns, 1)
    equal(sanCleanup.unassigns[1].reason, "pal_low_sanity")

    -- Pal becomes sick -> unassigns
    palIdleFast.sanity, palIdleFast.sick, palIdleFast.sickType = 90, true, 2
    local sickCleanup = wfOpt.dispatchPlan(snap, wf, modManaged, optState, { now = 1050, palAutoDispatch = true })
    equal(#sickCleanup.unassigns, 1)
    equal(sickCleanup.unassigns[1].reason, "pal_sick")

    -- Pal gets suitability 5 disabled by player -> unassigns
    palIdleFast.sick, palIdleFast.sickType, palIdleFast.disabled = false, 0, { [5] = true }
    local lockCleanup = wfOpt.dispatchPlan(snap, wf, modManaged, optState, { now = 1060, palAutoDispatch = true })
    equal(#lockCleanup.unassigns, 1)
    equal(lockCleanup.unassigns[1].reason, "suit_disabled")
end)

test("v0.5.0-rc.2 inferSuitabilityFromMaster, game.assignWorker/unassignWorker, and advisor boolean sick compatibility", function()
    local prevFindAll, prevStaticFind, prevFName = FindAllOf, StaticFindObject, FName
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function asName(v) return { ToString = function() return v end } end

    -- 1. inferSuitabilityFromMaster: ElectricCooler -> 11 (Cooling), ElectricFurnace -> 1 (Kindling), ElectricGenerator -> 4 (Electricity)
    local campGuid, guildGuid = guid(1), guid(2)
    local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guildGuid end }
    local coolerId, furnaceId, genId = guid(301), guid(302), guid(303)
    local parents = {
        [301] = { IsValid = valid, MapObjectMasterDataId = asName("ElectricCooler") },
        [302] = { IsValid = valid, MapObjectMasterDataId = asName("ElectricFurnace") },
        [303] = { IsValid = valid, MapObjectMasterDataId = asName("ElectricGenerator") },
    }
    local function makeStationModel(id)
        return {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return id end,
            GetModelInstanceId = function() return id end,
            RecipeIds = {},
            GetCurrentRecipeId = function() return asName("None") end,
            GetRemainCreateNum = function() return 0 end,
            GetProductSlot = function() return nil end,
        }
    end
    local models = { makeStationModel(coolerId), makeStationModel(furnaceId), makeStationModel(genId) }

    FName = asName
    game.resetCaches()
    FindAllOf = function(cls) return cls == "PalMapObjectConvertItemModel" and models or {} end
    StaticFindObject = function()
        return { GetItemRecipeDataTableAccess = function() return { IsValid = valid } end }
    end
    local snapCtx = {
        guild = game.guid(guildGuid),
        playerState = { GuildBelongTo = { BaseCampIds = { campGuid } }, GetTechnologyData = function() return { IsValid = valid } end },
        baseManager = { TryGetModel = function(_, _, out) out.OutModel = base; return true end },
        mapManager = {
            FindConcreteModel = function(_, id) return parents[id.A] end,
            FindModel = function(_, id) return parents[id.A] end,
        },
    }
    local snap = game.snapshot(snapCtx)
    local byMaster = {}
    for _, st in ipairs(snap.stations) do byMaster[st.masterId] = st end
    equal(byMaster.ElectricCooler.workSuitability, 11)
    equal(byMaster.ElectricFurnace.workSuitability, 1)
    equal(byMaster.ElectricGenerator.workSuitability, 4)

    -- 2. game.assignWorker / game.unassignWorker RPC guards and execution
    local assignCalls, unassignCalls = {}, {}
    local hasAuth = true
    local mockPc = { IsValid = valid, HasAuthority = function() return hasAuth end }
    local mockBaseCampNet = {
        IsValid = valid,
        RequestFixedAssignWorkInBaseCamp_ToServer = function(_, c, w, p)
            assignCalls[#assignCalls + 1] = { camp = c, work = w, pal = p }
        end,
        RequestUnassignWorkInBaseCamp_ToServer = function(_, c, w, p)
            unassignCalls[#unassignCalls + 1] = { camp = c, work = w, pal = p }
        end,
    }
    local mockUtility = {
        IsValid = valid,
        GetNetworkTransmitter = function()
            return { IsValid = valid, GetBaseCamp = function() return mockBaseCampNet end }
        end,
    }
    game.resetCaches()
    StaticFindObject = function(p)
        if p == "/Script/Pal.Default__PalUtility" then return mockUtility end
        return nil
    end

    local wg = guid(44)
    local palIdTable = { PlayerUId = guid(0), InstanceId = guid(88), DebugName = "" }

    -- assignWorker refuses when palAutoDispatch is false or omitted
    local okOff = game.assignWorker({ pc = mockPc }, campGuid, wg, palIdTable, { palAutoDispatch = false })
    equal(okOff, false)
    equal(#assignCalls, 0)
    local okNil = game.assignWorker({ pc = mockPc }, campGuid, wg, palIdTable)
    equal(okNil, false)
    equal(#assignCalls, 0)

    -- assignWorker refuses without authority or with zero GUID
    hasAuth = false
    equal(game.assignWorker({ pc = mockPc }, campGuid, wg, palIdTable, { palAutoDispatch = true }), false)
    equal(#assignCalls, 0)
    hasAuth = true
    equal(game.assignWorker({ pc = mockPc }, campGuid, guid(0), palIdTable, { palAutoDispatch = true }), false)
    equal(#assignCalls, 0)

    -- assignWorker succeeds when palAutoDispatch == true on authority
    local okAssign = game.assignWorker({ pc = mockPc }, campGuid, wg, palIdTable, { palAutoDispatch = true })
    equal(okAssign, true)
    equal(#assignCalls, 1)
    equal(assignCalls[1].camp, campGuid)
    equal(assignCalls[1].work, wg)
    equal(assignCalls[1].pal, palIdTable)

    -- unassignWorker works cleanly on authority even when palAutoDispatch == false
    local okUnassign = game.unassignWorker({ pc = mockPc }, campGuid, wg, palIdTable, { palAutoDispatch = false })
    equal(okUnassign, true)
    equal(#unassignCalls, 1)
    equal(unassignCalls[1].camp, campGuid)
    equal(unassignCalls[1].work, wg)
    equal(unassignCalls[1].pal, palIdTable)

    hasAuth = false
    equal(game.unassignWorker({ pc = mockPc }, campGuid, wg, palIdTable), false)
    equal(#unassignCalls, 1)

    -- 3. industrial_advisor.describe handles live Pal with boolean sick = true, sickType = 1 without comparison error
    local advSnap = {
        at = 2000,
        camps = { { id = "campA", name = "加工据点" }, { id = "campB", name = "副据点" } },
        campById = {
            campA = { id = "campA", name = "加工据点" },
            campB = { id = "campB", name = "副据点" },
        },
        stations = {},
    }
    local liveWf = {
        readable = true,
        camps = {
            campA = {
                { name = "感冒阿努比斯", characterId = "Anubis", suitabilities = { [5] = 4 }, disabled = {},
                  sanity = 85, stomachRate = 0.8, sick = true, sickType = 1, sleeping = false, dead = false, currentSuitability = 0 },
            },
            campB = {
                { name = "健康焰巫狐", characterId = "FoxMage", suitabilities = { [5] = 3 }, disabled = {},
                  sanity = 95, stomachRate = 0.9, sick = false, sickType = 0, sleeping = false, dead = false, currentSuitability = 0 },
            },
        },
        palbox = {},
        ownedSpecies = { Anubis = 1, FoxMage = 1 },
    }
    local linesQueue = advisor.describe(
        { code = "queue", message = "手工作业排队中", camp = "campA", suitability = 5, goal = product },
        {}, advSnap, function(_, id) return id end, liveWf, { strategy = "balanced", advanced = true }
    )
    assert(type(linesQueue) == "table" and #linesQueue > 0)
    local joinedQueue = table.concat(linesQueue, "\n")
    assert(joinedQueue:find("感冒", 1, true), "expected sickType=1 label 感冒 in advisor output")
    assert(joinedQueue:find("健康焰巫狐", 1, true), "expected healthy candidate in advisor output")

    local linesCovered = advisor.describe(
        { code = "covered" }, {}, advSnap, function(_, id) return id end, liveWf, { currentCamp = "campA" }
    )
    assert(type(linesCovered) == "table" and #linesCovered > 0)

    game.resetCaches()
    FindAllOf, StaticFindObject, FName = prevFindAll, prevStaticFind, prevFName
end)

test("v0.5.0-rc.2 Config palAutoDispatch round-trip and Goal Console togglePalAutoDispatch zero-overlap in zh-CN & en-US", function()
    local configMod = require("industrial_config")
    local i18n = require("industrial_i18n")

    -- 1. Config defaults and false/true persistence round-trip
    local cfg = configMod.defaults()
    equal(cfg.palAutoDispatch, true)
    equal(cfg.experimentalPalAutoAssign, false)
    equal(cfg.experimentalRemoteDispatch, false)

    local path = temporaryPath()
    os.remove(path)
    os.remove(path .. ".previous")

    cfg.palAutoDispatch = false
    assert(configMod.write(path, cfg))
    local loadedFalse = configMod.read(path)
    equal(loadedFalse.palAutoDispatch, false)
    equal(loadedFalse.experimentalPalAutoAssign, false)
    equal(loadedFalse.experimentalRemoteDispatch, false)

    cfg.palAutoDispatch = true
    assert(configMod.write(path, cfg))
    local loadedTrue = configMod.read(path)
    equal(loadedTrue.palAutoDispatch, true)
    equal(loadedTrue.experimentalPalAutoAssign, false)
    equal(loadedTrue.experimentalRemoteDispatch, false)

    os.remove(path)
    os.remove(path .. ".previous")

    -- 2. Goal Console renders togglePalAutoDispatch in both zh-CN and en-US with 0 overlaps & 0 out-of-bounds
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("Rc2Pawn")
    local pc = h.makePC("Rc2PC", pawn, false)
    local campId = "abcdef1234567890abcdef1234567890"
    local ctx = { pc = pc, pawn = pawn, currentCamp = campId }
    local snap = {
        at = 1000, chests = 2, stock = { [product] = 10, [ingot] = 40 },
        camps = { { id = campId, name = "MainCamp", chestCount = 2, stationCount = 1 } },
        campById = { [campId] = { id = campId, name = "MainCamp" } },
        stations = { { id = "11111122222233333344444455555566", camp = campId, queueItem = product, queueCount = 4, outputCount = 0 } },
    }
    local goalRows = {
        { id = campId .. ":" .. product, campId = campId, campLabel = "MainCamp",
          itemId = product, itemLabel = "Refined Product", current = 10, target = 100, pending = 4, enabled = true, state = "running" },
    }

    local function assertZeroOverlap(tag)
        local labels, interactives = {}, {}
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940,
                tag .. ": out of bounds (" .. s.x .. "," .. s.y .. "," .. s.w .. "," .. s.h .. ")")
            if w._cls:find("TextBlock", 1, true) then
                for _, other in ipairs(labels) do
                    local ox = s.x < other.x + other.w and other.x < s.x + s.w
                    local oy = s.y < other.y + other.h and other.y < s.y + s.h
                    assert(not (ox and oy), tag .. ": overlapping labels " .. w._text .. " / " .. other._widget._text)
                end
                labels[#labels + 1] = s
            elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                for _, other in ipairs(interactives) do
                    local ox = s.x < other.x + other.w and other.x < s.x + s.w
                    local oy = s.y < other.y + other.h and other.y < s.y + s.h
                    assert(not (ox and oy), tag .. ": overlapping interactive widgets " .. w._cls .. " / " .. other._widget._cls)
                end
                interactives[#interactives + 1] = s
            end
        end
        return labels, interactives
    end

    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        for _, autoFlag in ipairs({ true, false }) do
            local tag = ("goal_console:%s:%s"):format(lang, tostring(autoFlag))
            local consoleView = dashboard.goalConsole(snap, goalRows, {
                lang = lang,
                automation = true,
                palAutoDispatch = autoFlag,
                campId = campId,
                itemId = product,
                itemLabel = lang == "en-US" and "Refined Product" or "精炼产品",
                currentAction = lang == "en-US" and "Producing Refined Product x4" or "正在执行：生产 精炼产品 ×4",
                palPlanNote = lang == "en-US" and "Pal auto-dispatch: 1 assigned, 0 released" or "帕鲁自动派工：释放 0 项，分配 1 项。",
                candidates = { { id = product, label = "Product", stock = 10 } },
                exceptions = { { code = "energy", title = "Power", detail = "Generator idle", severity = "warn" } },
                page = 1,
            })
            equal(consoleView.palAutoDispatch, autoFlag)

            panel.show(ctx, { lang = lang, tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })
            local labels, interactives = assertZeroOverlap(tag)

            local foundToggle = false
            for _, s in ipairs(interactives) do
                local w = s._widget
                if w._cls:find("Button", 1, true) then
                    w._pressed = true
                    local hit = panel.hitTest(ctx)
                    w._pressed = false
                    if hit and hit.action == "togglePalAutoDispatch" then
                        foundToggle = true
                        break
                    end
                end
            end
            assert(foundToggle, tag .. ": missing { action = 'togglePalAutoDispatch' } button")

            local expectedLabel = i18n.t(lang, autoFlag and "goal_pal_auto_on" or "goal_pal_auto_off")
            local foundLabel = false
            for _, s in ipairs(labels) do
                if s._widget._text == expectedLabel then
                    foundLabel = true
                    break
                end
            end
            assert(foundLabel, tag .. ": missing expected toggle button label " .. expectedLabel)
        end
    end
    panel.close(ctx)
end)

test("v0.5.0-rc.2 Review fixes: active-station/infra protection, stale work/player takeover reconcile, empty GUID guard, and deferDwell", function()
    local wfOpt = require("industrial_workforce_opt")

    -- 1. Empty table GUID / IndividualId must be rejected by game.assignWorker
    local dummyCtx = { pc = { IsValid = function() return true end, HasAuthority = function() return true end } }
    local okBad1 = game.assignWorker(dummyCtx, {}, { A = 1, B = 2, C = 3, D = 4 }, { InstanceId = { A = 1, B = 0, C = 0, D = 0 } }, { palAutoDispatch = true })
    equal(okBad1, false)
    local okBad2 = game.assignWorker(dummyCtx, { A = 1, B = 2, C = 3, D = 4 }, { A = 1, B = 2, C = 3, D = 4 }, {}, { palAutoDispatch = true })
    equal(okBad2, false)

    -- 2. dispatchPlan never steals Pals on active stations (assignedPalIds) or critical infra (4=Elec, 11=Cool, 13=Ranch)
    local campGuid = { A = 10, B = 0, C = 0, D = 0 }
    local workGuid1 = { A = 101, B = 0, C = 0, D = 0 }
    local workGuid2 = { A = 102, B = 0, C = 0, D = 0 }
    local palBusyId = "aaaa0000000000000000000000000001"
    local palInfraId = "aaaa0000000000000000000000000002"
    local palIdleId = "aaaa0000000000000000000000000003"
    local snap = {
        campById = { campA = { id = "campA", name = "A", guid = campGuid } },
        stations = {
            {
                id = "st1", camp = "campA", idle = false, queueCount = 5, workState = 1,
                workId = game.guid(workGuid1), workGuid = workGuid1, assignableFixedType = 0,
                maxWorkers = 1, assignedWorkers = 1, fixedWorkers = 0, workSuitability = 5,
                assignedPalIds = { [palBusyId] = true },
            },
            {
                id = "st2", camp = "campA", idle = false, queueCount = 5, workState = 1,
                workId = game.guid(workGuid2), workGuid = workGuid2, assignableFixedType = 0,
                maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0, workSuitability = 5,
                assignedPalIds = {},
            },
        },
    }
    local wfSnap = {
        readable = true,
        camps = {
            campA = {
                { instKey = palBusyId, palIdTable = { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = 1, B = 0, C = 0, D = 0 }, DebugName = "" },
                  name = "忙工帕鲁", suitabilities = { [5] = 4 }, craftSpeeds = { [5] = 5000 }, disabled = {}, isFixed = false, currentSuitability = 5, sanity = 95, stomachRate = 0.9 },
                { instKey = palInfraId, palIdTable = { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = 2, B = 0, C = 0, D = 0 }, DebugName = "" },
                  name = "发电帕鲁", suitabilities = { [4] = 4, [5] = 4 }, craftSpeeds = { [5] = 4000 }, disabled = {}, isFixed = false, currentSuitability = 4, sanity = 95, stomachRate = 0.9 },
                { instKey = palIdleId, palIdTable = { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = 3, B = 0, C = 0, D = 0 }, DebugName = "" },
                  name = "空闲帕鲁", suitabilities = { [5] = 1 }, craftSpeeds = { [5] = 200 }, disabled = {}, isFixed = false, currentSuitability = 0, sanity = 95, stomachRate = 0.9 },
            },
        },
    }
    local stState = {}
    local plan = wfOpt.dispatchPlan(snap, wfSnap, {}, stState, {
        now = 2000, palAutoDispatch = true, requirePalIdTable = true, deferDwell = true,
    })
    equal(#plan.assigns, 1)
    equal(plan.assigns[1].instKey, palIdleId) -- neither palBusyId nor palInfraId was stolen!
    equal(plan.assigns[1].speed, 200)
    equal(type(plan.assigns[1].dwellKey), "string")
    equal(next(stState.lastChangeAt), nil) -- deferDwell did not stamp before RPC!

    -- 3. Reconcile stale workId (work_changed), player manual takeover (player_reassigned), and silent drop (assignment_lost)
    local managed = {
        [palIdleId] = { instKey = palIdleId, campKey = "campA", stationId = "st2", workId = "old_work_id", assignedAt = 1990 },
        [palBusyId] = { instKey = palBusyId, campKey = "campA", stationId = "st1", workId = game.guid(workGuid1), assignedAt = 1900 },
    }
    wfSnap.camps.campA[1].isFixed = true
    wfSnap.camps.campA[1].fixedWorkId = "other_player_work"
    local planRec = wfOpt.dispatchPlan(snap, wfSnap, managed, {}, { now = 2000, palAutoDispatch = false })
    equal(#planRec.unassigns, 2)
    local byReason = {}
    for _, u in ipairs(planRec.unassigns) do byReason[u.reason] = u end
    assert(byReason.work_changed and byReason.work_changed.skipRpc == true)
    assert(byReason.player_reassigned and byReason.player_reassigned.skipRpc == true)
end)

test("v0.6.0-rc.1 planner.maxCraftable handles multi-level shared raw materials without double-counting, mutation, or cycle hangs", function()
    local snap = {
        stock = { CopperOre = 22, Ingot = 3, RefinedIngot = 10, CycleA = 0, CycleB = 0 },
        pending = {},
        stations = {
            { id = "st_furnace", camp = "campA", idle = true, recipes = { r_ingot = true, r_refined = true } },
            { id = "st_cycle", camp = "campA", idle = true, recipes = { r_cyc_a = true, r_cyc_b = true } },
        },
        recipes = {
            r_ingot = { id = "r_ingot", output = "Ingot", count = 1, materials = { CopperOre = 2 } },
            r_refined = { id = "r_refined", output = "RefinedIngot", count = 1, materials = { Ingot = 2, CopperOre = 2 } },
            r_cyc_a = { id = "r_cyc_a", output = "CycleA", count = 1, materials = { CycleB = 1 } },
            r_cyc_b = { id = "r_cyc_b", output = "CycleB", count = 1, materials = { CycleA = 1 } },
        },
    }

    local stockBefore = {}
    for k, v in pairs(snap.stock) do stockBefore[k] = v end

    -- 22 CopperOre + 3 Ingot -> RefinedIngot needs 2 Ingot + 2 CopperOre each:
    -- N=4: 8 Ingot (use 3, craft 5 = 10 Ore) + 8 Ore = 18 Ore <= 22 (OK)
    -- N=5: 10 Ingot (use 3, craft 7 = 14 Ore) + 10 Ore = 24 Ore > 22 (FAIL)
    -- Double-counting CopperOre would falsely yield 7; exact shared-material result is 4.
    equal(planner.maxCraftable(snap, "RefinedIngot"), 4)
    equal(planner.maxCraftable(snap, "Ingot"), 11)
    equal(planner.maxCraftable(snap, "CopperOre"), 0)

    -- Cyclic recipes terminate safely with 0
    equal(planner.maxCraftable(snap, "CycleA"), 0)
    equal(planner.maxCraftable(snap, "CycleB"), 0)

    -- Zero mutation of snapshot.stock
    local keyCountBefore, keyCountAfter = 0, 0
    for k, v in pairs(stockBefore) do
        keyCountBefore = keyCountBefore + 1
        equal(snap.stock[k], v)
    end
    for _ in pairs(snap.stock) do keyCountAfter = keyCountAfter + 1 end
    equal(keyCountAfter, keyCountBefore)
end)

test("v0.6.0-rc.1 uncapped batching (9999/unlimitedBatch), 99/100 non-stalling hysteresis, and per-goal goalDiagnostics persistence", function()
    local configMod = require("industrial_config")
    local goalMod = require("industrial_goal")

    -- 1. All config mode presets have maxBatch == 9999
    for _, mode in ipairs(configMod.modes) do
        equal(configMod.modePresets[mode].maxBatch, 9999)
    end
    equal(configMod.preset(configMod.defaults()).maxBatch, 9999)

    -- 2. Goal for 500 items submits full available batch > 20 when unlimitedBatch = true (ignoring adaptiveBatches cap)
    local campA = { id = "campA", stock = { [ingot] = 600, [product] = 0, ItemB = 0 } }
    local snap = {
        camps = { campA },
        campById = { campA = campA },
        stock = { [ingot] = 600, [product] = 0, ItemB = 0 },
        pending = {},
        awaiting = {},
        unknownPending = {},
        stationIds = {},
        stations = {
            { id = "st1", camp = "campA", idle = true, outputCount = 0, recipes = { r_prod = true, r_b = true, r_blocked = true } },
        },
        recipes = {
            r_prod = { id = "r_prod", output = product, count = 1, materials = { [ingot] = 1 } },
            r_b = { id = "r_b", output = "ItemB", count = 1, materials = { [ingot] = 1 } },
            r_blocked = { id = "r_blocked", output = "ItemBlocked", count = 1, materials = { MissingRareOre = 2 } },
        },
    }
    snap.stationIds.st1 = snap.stations[1]

    local bigGoal = { { id = "*:" .. product, campId = "*", itemId = product, target = 500, enabled = true, hysteresisPct = 10 } }
    local uncappedAction = planner.nextForGoals(snap, bigGoal, nil, "campA", {
        unlimitedBatch = true,
        adaptiveBatches = { [product] = 12 },
    })
    assert(uncappedAction ~= nil)
    equal(uncappedAction.kind, "produce")
    equal(uncappedAction.batches, 500)
    assert(uncappedAction.batches > 20)

    local uncappedLegacy = planner.next(snap, { [product] = 500 }, nil, "campA", { unlimitedBatch = true })
    assert(uncappedLegacy ~= nil)
    equal(uncappedLegacy.batches, 500)

    -- 3. 99/100 with 15% hysteresis (not yet met) still submits the final 1 batch instead of stalling
    local runtime = goalMod.newRuntimeState()
    local hystGoals = { { id = "*:" .. product, campId = "*", itemId = product, target = 100, enabled = true, hysteresisPct = 15 } }
    snap.stock[product], campA.stock[product] = 99, 99
    goalMod.evaluate(snap, hystGoals, runtime, { defaultHysteresisPct = 15 })
    equal(runtime.met["*:" .. product], false)

    local finalBatchAction = planner.nextForGoals(snap, hystGoals, nil, "campA", {
        runtime = runtime,
        hysteresisPct = 15,
        unlimitedBatch = true,
    })
    assert(finalBatchAction ~= nil, "99/100 unmet goal must not stall under 15% hysteresis")
    equal(finalBatchAction.kind, "produce")
    equal(finalBatchAction.batches, 1)

    -- Once stock reaches 100, goal becomes met and holds inside the 15% hysteresis band (e.g. 90)
    snap.stock[product], campA.stock[product] = 100, 100
    goalMod.evaluate(snap, hystGoals, runtime, { defaultHysteresisPct = 15 })
    equal(runtime.met["*:" .. product], true)
    snap.stock[product], campA.stock[product] = 90, 90
    goalMod.evaluate(snap, hystGoals, runtime, { defaultHysteresisPct = 15 })
    equal(runtime.met["*:" .. product], true)
    local heldAction, heldWhy = planner.nextForGoals(snap, hystGoals, nil, "campA", {
        runtime = runtime,
        hysteresisPct = 15,
        unlimitedBatch = true,
    })
    equal(heldAction, nil)
    equal(heldWhy.code, "covered")

    -- 4. Per-goal goalDiagnostics persistence: Goal A blocked (missing material) + Goal B runs first
    local diagRuntime = goalMod.newRuntimeState()
    local twoGoals = {
        { id = "*:ItemBlocked", campId = "*", itemId = "ItemBlocked", target = 10, enabled = true, hysteresisPct = 0 },
        { id = "*:ItemB", campId = "*", itemId = "ItemB", target = 50, enabled = true, hysteresisPct = 0 },
    }
    goalMod.evaluate(snap, twoGoals, diagRuntime)
    local actionB = planner.nextForGoals(snap, twoGoals, nil, "campA", {
        runtime = diagRuntime,
        unlimitedBatch = true,
        priorityBonus = { ItemB = 5 },
        goalDiagnostics = diagRuntime.goalDiagnostics,
    })
    assert(actionB ~= nil)
    equal(actionB.kind, "produce")
    equal(actionB.goalId, "*:ItemB")
    equal(diagRuntime.goalDiagnostics["*:ItemB"], nil)
    assert(diagRuntime.goalDiagnostics["*:ItemBlocked"] ~= nil, "blocked goal diagnostic must persist even when Goal B runs first")
    equal(diagRuntime.goalDiagnostics["*:ItemBlocked"].code, "material")
    equal(diagRuntime.goalDiagnostics["*:ItemBlocked"].item, "MissingRareOre")

    local evalAfter = goalMod.evaluate(snap, twoGoals, diagRuntime)
    local rowById = {}
    for _, r in ipairs(evalAfter.rows) do rowById[r.id] = r end
    equal(rowById["*:ItemBlocked"].state, "blocked")
    equal(rowById["*:ItemB"].state, "running")
end)

test("v0.6.0-rc.1 Resource Gathering Pit auto-dispatch (collectMissingMaterials + gatherer unassign) and assignment_lost fix", function()
    local wfOpt = require("industrial_workforce_opt")
    local campGuid = { A = 11, B = 0, C = 0, D = 0 }
    local gatherWorkGuid = { A = 71, B = 0, C = 0, D = 0 }
    local stoneWorkGuid = { A = 72, B = 0, C = 0, D = 0 }
    local craftWorkGuid = { A = 73, B = 0, C = 0, D = 0 }
    local function palId(n)
        return { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = n, B = 0, C = 0, D = 0 }, DebugName = "" }
    end

    local copperPit = {
        id = "g_copper",
        camp = "campA",
        masterId = "CopperPit",
        productItem = "CopperOre",
        isWorkable = true,
        workState = 1,
        workId = "work_copper_pit",
        workGuid = gatherWorkGuid,
        assignableFixedType = 0,
        assignedWorkers = 0,
        fixedWorkers = 0,
        maxWorkers = 3,
        workSuitability = 8,
        energyWaiting = false,
        cannotApproach = false,
        assignedPalIds = {},
    }
    local stonePit = {
        id = "g_stone",
        camp = "campA",
        masterId = "StonePit",
        productItem = "Stone",
        isWorkable = true,
        workState = 1,
        workId = "work_stone_pit",
        workGuid = stoneWorkGuid,
        assignableFixedType = 0,
        assignedWorkers = 0,
        fixedWorkers = 0,
        maxWorkers = 3,
        workSuitability = 8,
        energyWaiting = false,
        cannotApproach = false,
        assignedPalIds = {},
    }
    local activeFurnace = {
        id = "st_furnace",
        camp = "campA",
        idle = false,
        queueCount = 10,
        workState = 1,
        workId = "work_furnace",
        workGuid = craftWorkGuid,
        assignableFixedType = 0,
        assignedWorkers = 1,
        fixedWorkers = 0,
        maxWorkers = 2,
        workSuitability = 1,
        energyWaiting = false,
        cannotApproach = false,
        assignedPalIds = { p_smelter = true },
        recipes = { r_ingot = true, r_refined = true },
    }
    local snap = {
        camps = { { id = "campA", name = "矿业据点", guid = campGuid, stock = { Ingot = 10, CopperOre = 20 } } },
        campById = { campA = { id = "campA", name = "矿业据点", guid = campGuid, stock = { Ingot = 10, CopperOre = 20 } } },
        stock = { Ingot = 10, CopperOre = 20 },
        pending = {},
        stations = { activeFurnace },
        stationIds = { st_furnace = activeFurnace },
        gatherers = { copperPit, stonePit },
        recipes = {
            r_ingot = { id = "r_ingot", output = "Ingot", count = 1, materials = { CopperOre = 2 } },
            r_refined = { id = "r_refined", output = "RefinedIngot", count = 1, materials = { Ingot = 2 } },
        },
    }

    -- 1. planner.collectMissingMaterials identifies missing raw CopperOre
    -- Goal: 50 RefinedIngot -> needs 100 Ingot (90 short) -> needs 180 CopperOre (160 short)
    local goals = { { id = "*:RefinedIngot", campId = "*", itemId = "RefinedIngot", target = 50, enabled = true } }
    local missing = planner.collectMissingMaterials(snap, goals)
    equal(missing.CopperOre, 160)
    equal(missing.Stone, nil)

    -- 2. workforceOpt.dispatchPlan picks fastest eligible idle Pal for matching CopperOre gatherer,
    --    while respecting locks, player-fixed, and critical infrastructure (Electricity=4)
    local wf = {
        readable = true,
        camps = {
            campA = {
                { instKey = "p_fixed", palIdTable = palId(1), name = "手固定矿工", isFixed = true,
                  suitabilities = { [8] = 4 }, craftSpeeds = { [8] = 950 }, disabled = {}, sanity = 100, stomachRate = 1.0, currentSuitability = 0 },
                { instKey = "p_locked", palIdTable = palId(2), name = "锁采矿工", isFixed = false,
                  suitabilities = { [8] = 4 }, craftSpeeds = { [8] = 950 }, disabled = { [8] = true }, sanity = 100, stomachRate = 1.0, currentSuitability = 0 },
                { instKey = "p_infra", palIdTable = palId(3), name = "发电兼矿工", isFixed = false,
                  suitabilities = { [4] = 4, [8] = 4 }, craftSpeeds = { [8] = 900 }, disabled = {}, sanity = 100, stomachRate = 1.0, currentSuitability = 4 },
                { instKey = "p_slow", palIdTable = palId(4), name = "慢速矿工", isFixed = false,
                  suitabilities = { [8] = 3 }, craftSpeeds = { [8] = 150 }, disabled = {}, sanity = 100, stomachRate = 1.0, currentSuitability = 0 },
                { instKey = "p_fast", palIdTable = palId(5), name = "极速矿工", isFixed = false,
                  suitabilities = { [8] = 3 }, craftSpeeds = { [8] = 320 }, disabled = {}, sanity = 100, stomachRate = 1.0, currentSuitability = 0 },
                { instKey = "p_smelter", palIdTable = palId(6), name = "生火工", isFixed = false,
                  suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 300 }, disabled = {}, sanity = 95, stomachRate = 0.9, currentSuitability = 1 },
            },
        },
    }

    local planGather = wfOpt.dispatchPlan(snap, wf, {}, {}, {
        now = 1000,
        palAutoDispatch = true,
        requirePalIdTable = true,
        missingMaterials = missing,
    })
    equal(planGather.mode, "active")
    equal(#planGather.assigns, 1)
    equal(planGather.assigns[1].kind, "gather")
    equal(planGather.assigns[1].productItem, "CopperOre")
    equal(planGather.assigns[1].stationId, "g_copper")
    equal(planGather.assigns[1].instKey, "p_fast")
    equal(planGather.assigns[1].suit, 8)

    -- 3. While CopperOre is still missing and Pal is on gatherer, keep assignment;
    --    once missingMaterials no longer needs CopperOre, emit unassign with reason == "material_satisfied"
    copperPit.assignedPalIds.p_fast = true
    local modManaged = {
        p_fast = planGather.assigns[1],
        p_smelter = {
            kind = "craft",
            instKey = "p_smelter",
            campKey = "campA",
            campGuid = campGuid,
            stationId = "st_furnace",
            workId = "work_furnace",
            workGuid = craftWorkGuid,
            palIdTable = palId(6),
            palName = "生火工",
            suit = 1,
            assignedAt = 1000,
        },
    }

    -- 4. assignment_lost fix: after 20s (>= 16s), active crafting station where st.assignedPalIds[instKey] == true
    --    and pal.isFixed == false does NOT trigger false-positive assignment_lost!
    local keepAfter20s = wfOpt.dispatchPlan(snap, wf, modManaged, {}, {
        now = 1020,
        palAutoDispatch = true,
        missingMaterials = { CopperOre = 80 },
    })
    equal(#keepAfter20s.unassigns, 0)

    -- Once CopperOre demand is satisfied, gatherer Pal is released with reason == "material_satisfied"
    -- while p_smelter on st_furnace (isFixed == false, assignedPalIds == true) STILL stays assigned!
    local satisfiedPlan = wfOpt.dispatchPlan(snap, wf, modManaged, {}, {
        now = 1025,
        palAutoDispatch = true,
        missingMaterials = {},
    })
    equal(#satisfiedPlan.unassigns, 1)
    equal(satisfiedPlan.unassigns[1].instKey, "p_fast")
    equal(satisfiedPlan.unassigns[1].kind, "gather")
    equal(satisfiedPlan.unassigns[1].productItem, "CopperOre")
    equal(satisfiedPlan.unassigns[1].reason, "material_satisfied")

    -- Contrast: if p_smelter actually leaves st_furnace.assignedPalIds while isFixed == false after 20s, assignment_lost fires
    activeFurnace.assignedPalIds.p_smelter = nil
    local lostPlan = wfOpt.dispatchPlan(snap, wf, { p_smelter = modManaged.p_smelter }, {}, {
        now = 1025,
        palAutoDispatch = true,
    })
    equal(#lostPlan.unassigns, 1)
    equal(lostPlan.unassigns[1].instKey, "p_smelter")
    equal(lostPlan.unassigns[1].reason, "assignment_lost")
    equal(lostPlan.unassigns[1].skipRpc, true)
end)

test("v0.7.0-rc.1 Minimal Goal Console UI: 2-Card Layout, Red Alerts, 存X/可造Y, Dispatched Pals, Zero Overlap & Zero ClearChildren", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("V07Pawn")
    local pc = h.makePC("V07PC", pawn, false)
    local campId = "abcdef1234567890abcdef1234567890"
    local ctx = { pc = pc, pawn = pawn, currentCamp = campId }
    local snap = {
        at = 2000, chests = 4, stock = { [product] = 40, [ingot] = 200 },
        camps = { { id = campId, name = "MainCamp", chestCount = 4, stationCount = 2 } },
        campById = { [campId] = { id = campId, name = "MainCamp" } },
        stations = { { id = "11111122222233333344444455555566", camp = campId, queueItem = product, queueCount = 10, outputCount = 0 } },
    }
    local goalRows = {
        { id = campId .. ":" .. product, campId = campId, campLabel = "MainCamp",
          itemId = product, itemLabel = "精炼金属锭", current = 40, target = 200, pending = 10, enabled = true, state = "running" },
        { id = "*:RareAlloy", campId = "*", campLabel = "全局",
          itemId = "RareAlloy", itemLabel = "稀有合金", current = 0, target = 50, pending = 0, enabled = true, state = "blocked" },
        { id = "*:Ingot", campId = "*", campLabel = "全局",
          itemId = ingot, itemLabel = "金属锭", current = 200, target = 100, pending = 0, enabled = true, state = "met" },
    }
    local dispatchedPals = {
        { name = "阿努比斯", kind = "craft", target = "作业流水线", suitLabel = "手工作业", rank = 4, sanity = 92, stateLabel = "工作中" },
        { name = "腾炎龙", kind = "craft", target = "电炉", suitLabel = "生火", rank = 4, sanity = 88, stateLabel = "工作中" },
        { name = "魔渊龙", kind = "gather", target = "铜矿采掘场", suitLabel = "采矿", rank = 4, sanity = 76, stateLabel = "采掘中" },
    }

    local function isAlertRed(c)
        return type(c) == "table" and (c.R or 0) > 0.85 and (c.G or 1) < 0.4 and (c.B or 1) < 0.4
    end

    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end

    local function verifyConsoleRender(lang)
        local en = lang == "en-US"
        local tag = ("v0.7:goal_console:%s"):format(lang)
        local consoleView = dashboard.goalConsole(snap, goalRows, {
            lang = lang,
            automation = true,
            palAutoDispatch = true,
            autoExpedition = false,
            campId = campId,
            itemId = product,
            itemLabel = en and "Refined Ingot" or "精炼金属锭",
            selectedStock = 40,
            selectedCraftable = 120,
            selectedPending = 0,
            candidates = {
                { id = product, label = en and "Refined Ingot" or "精炼金属锭", stock = 40, craftable = 120 },
                { id = ingot, label = en and "Metal Ingot" or "金属锭", stock = 200, craftable = 85 },
            },
            dispatchedPals = dispatchedPals,
            expeditionSummary = en and "Expedition: 1 idle" or "远征：1 空闲",
            expeditionActionKind = "start",
            currentAction = en and "Producing Refined Ingot x50" or "正在执行：生产 精炼金属锭 ×50",
            palPlanNote = en and "3 Pals dispatched" or "已主动派工 3 只帕鲁",
            exceptions = {
                { code = "material", title = en and "Missing Ore" or "原料短缺", detail = en and "CopperOre short 160" or "铜矿石不足 160", severity = "danger" },
                { code = "energy", title = en and "No Power" or "设备缺电", detail = en and "Generator stopped" or "发电机停止运行", severity = "danger", canReview = true },
            },
            needsReview = true,
            page = 1,
        })

        panel.show(ctx, { lang = lang, tabs = dashboard.tabs, section = "goal_console", automation = true, content = consoleView })

        local labels, interactives = {}, {}
        local redTextCount, redBorderCount = 0, 0
        local foundCraftableText = false
        local foundExpeditionText = false
        local foundPals = {}
        local zoneCards = {}
        local palCards = {}
        local excCards = {}
        local goalRowCards = {}

        local expectedCraftToken = en and "40/Mk120" or "存40/可造120"
        local expectedExpToken = en and "Expedition: 1 idle" or "远征：1 空闲"

        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940,
                tag .. ": out of bounds (" .. s.x .. "," .. s.y .. "," .. s.w .. "," .. s.h .. ")")

            if w._cls:find("TextBlock", 1, true) then
                for _, other in ipairs(labels) do
                    assert(not boxesOverlap(s, other),
                        tag .. ": overlapping labels " .. w._text .. " / " .. other._widget._text)
                end
                labels[#labels + 1] = s
                if w._text:find(expectedCraftToken, 1, true) then foundCraftableText = true end
                if w._text:find(expectedExpToken, 1, true) then foundExpeditionText = true end
                for _, p in ipairs(dispatchedPals) do
                    if w._text == p.name then foundPals[p.name] = true end
                end
                local c = w._color and w._color.SpecifiedColor
                if isAlertRed(c) then redTextCount = redTextCount + 1 end
            elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                for _, other in ipairs(interactives) do
                    assert(not boxesOverlap(s, other),
                        tag .. ": overlapping interactive widgets " .. w._cls .. " / " .. other._widget._cls)
                end
                interactives[#interactives + 1] = s
                if s.x == 1112 and s.w == 560 and s.h == 40 then
                    excCards[#excCards + 1] = s
                end
            elseif w._cls:find("Border", 1, true) then
                if isAlertRed(w._brushColor) then redBorderCount = redBorderCount + 1 end
                if (s.x == 28 and s.w == 1664 and s.h == 124)
                    or (s.x == 28 and s.w == 1040 and s.h == 684)
                    or (s.x == 1092 and s.w == 600 and (s.h == 368 or s.h == 296)) then
                    zoneCards[#zoneCards + 1] = s
                elseif s.x == 1112 and s.w == 560 and s.h == 38 then
                    palCards[#palCards + 1] = s
                elseif s.x == 48 and s.w == 1000 and s.h == 74 then
                    goalRowCards[#goalRowCards + 1] = s
                end
            end
        end

        local function assertDisjointList(list, listName)
            for i = 1, #list do
                for j = i + 1, #list do
                    assert(not boxesOverlap(list[i], list[j]), tag .. ": overlapping cards in " .. listName)
                end
            end
        end
        equal(#zoneCards, 4)
        equal(#palCards, 3)
        equal(#excCards, 2)
        equal(#goalRowCards, 3)
        assertDisjointList(zoneCards, "zoneCards")
        assertDisjointList(palCards, "palCards")
        assertDisjointList(excCards, "excCards")
        assertDisjointList(goalRowCards, "goalRowCards")

        local foundReviewHit, foundAddRunHit = false, false
        for _, s in ipairs(interactives) do
            local w = s._widget
            if w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action == "reviewOrders" then foundReviewHit = true end
                if hit and hit.action == "goalAddAndStart" then foundAddRunHit = true end
            end
        end
        assert(foundReviewHit, tag .. ": missing reviewOrders hit target")
        assert(foundAddRunHit, tag .. ": missing goalAddAndStart hit target")
        assert(foundCraftableText, tag .. ": missing craftable capacity text " .. expectedCraftToken)
        assert(foundExpeditionText, tag .. ": missing expedition summary " .. expectedExpToken)
        for _, p in ipairs(dispatchedPals) do
            assert(foundPals[p.name], tag .. ": missing dispatched Pal " .. p.name)
        end
        assert(redTextCount >= 3, tag .. ": expected Alert Red text on exceptions/alerts, got " .. redTextCount)
        assert(redBorderCount >= 4, tag .. ": expected Alert Red borders/bars on exceptions/alerts, got " .. redBorderCount)
    end

    verifyConsoleRender("zh-CN")
    verifyConsoleRender("en-US")
    equal(h.counts.clearChildren, 0)
    panel.close(ctx)
end)

test("v0.6.0-rc.1 Review fixes: goalDiagnostics prune, reserve-aware collectMissingMaterials, camp-scoped stall, and non-duplicated Pal Lv", function()
    local goalMod = require("industrial_goal")

    -- 1. goalDiagnostics prunes paused/removed goals and clears when #enabledGoals == 0
    local snap = {
        camps = { { id = "c1", name = "C1", stock = {} } },
        campById = { c1 = { id = "c1", name = "C1", stock = {} } },
        stock = {}, pending = {}, awaiting = {}, unknownPending = {},
        stationIds = {}, stations = {}, recipes = {},
    }
    local diags = { ["*:RemovedGoal"] = { code = "material", message = "old" }, ["*:PausedGoal"] = { code = "material", message = "old" } }
    planner.nextForGoals(snap, { { id = "*:PausedGoal", campId = "*", itemId = "PausedGoal", target = 10, enabled = false } }, {}, "c1", { goalDiagnostics = diags })
    equal(diags["*:RemovedGoal"], nil)
    equal(diags["*:PausedGoal"], nil)

    -- 2. collectMissingMaterials respects reserve floors on raw materials
    local campR = { id = "c1", name = "C1", stock = { CopperOre = 150, Ingot = 0 } }
    local snapR = {
        camps = { campR }, campById = { c1 = campR },
        stock = { CopperOre = 150, Ingot = 0 }, pending = {}, awaiting = {}, unknownPending = {},
        stationIds = {},
        stations = { { id = "f1", camp = "c1", idle = true, recipes = { r_ing = true } } },
        recipes = { r_ing = { id = "r_ing", output = "Ingot", count = 1, materials = { CopperOre = 2 } } },
    }
    snapR.stationIds.f1 = snapR.stations[1]
    local miss = planner.collectMissingMaterials(snapR, {
        { id = "*:CopperOre", campId = "*", itemId = "CopperOre", target = 100, enabled = true },
        { id = "*:Ingot", campId = "*", itemId = "Ingot", target = 50, enabled = true },
    })
    -- Need 100 CopperOre for 50 Ingot, surplus above 100 reserve is only 50 -> missing 50 CopperOre!
    equal(miss.CopperOre, 50)

    -- 3. Camp-scoped stallDiagnostics does not block other camps' goals for the same item
    local rt = goalMod.newRuntimeState()
    rt.stallDiagnostics.Ingot = { code = "stall", message = "stalled", item = "Ingot", camp = "c1" }
    local c1 = { id = "c1", name = "C1", stock = { Ingot = 0 } }
    local c2 = { id = "c2", name = "C2", stock = { Ingot = 0 } }
    local snapS = { camps = { c1, c2 }, campById = { c1 = c1, c2 = c2 }, stock = { Ingot = 0 }, pending = {}, stations = {}, recipes = {} }
    local ev = goalMod.evaluate(snapS, {
        { id = "c1:Ingot", campId = "c1", itemId = "Ingot", target = 10, enabled = true },
        { id = "c2:Ingot", campId = "c2", itemId = "Ingot", target = 10, enabled = true },
    }, rt)
    equal(ev.rows[1].state, "blocked")
    equal(ev.rows[2].state, "running")
end)

test("v0.7.0-rc.1 game.startExpedition default-OFF guard, authority/state checks & RequestUnselectAll rollback on failure", function()
    local calledAuto, calledStart, calledUnselect = 0, 0, 0
    local shouldStart = false
    local mockModel = {
        IsValid = function() return true end,
        bDisposed = false,
        State = 1,
        RequestSelectAuto_ServerInternal = function(_, pid) calledAuto = pid end,
        RequestStartMission_ServerInternal = function(self, pid)
            calledStart = pid
            if shouldStart then self.State = 2 end
        end,
        RequestUnselectAll_ServerInternal = function(_, pid) calledUnselect = pid end,
    }
    local ctx = {
        pc = { IsValid = function() return true end, HasAuthority = function() return true end },
        playerState = { IsValid = function() return true end, GetPlayerId = function() return 42 end },
    }
    local exp = { id = "exp1", camp = "c1", state = 1, targetMissionId = "Mission_Ore_01", model = mockModel }

    -- Default OFF blocks execution
    local ok1 = game.startExpedition(ctx, exp, {})
    equal(ok1, false)
    equal(calledAuto, 0)
    equal(calledStart, 0)

    -- Wrong state (InProgress=2) blocks execution even when enabled
    local ok2 = game.startExpedition(ctx, { id = "exp1", state = 2, targetMissionId = "Mission_Ore_01", model = mockModel },
        { experimentalAutoExpedition = true })
    equal(ok2, false)
    equal(calledStart, 0)

    -- If engine leaves State == 1 (insufficient Pals/firepower), must return false AND roll back Palbox selection!
    local okFail = game.startExpedition(ctx, exp, { experimentalAutoExpedition = true })
    equal(okFail, false)
    equal(calledStart, 42)
    equal(calledUnselect, 42)

    -- Enabled + authority + Ready + targetMissionId + engine transitions to State=2 -> succeeds without unselect
    shouldStart = true
    calledUnselect = 0
    local ok3 = game.startExpedition(ctx, exp, { experimentalAutoExpedition = true })
    equal(ok3, true)
    equal(calledAuto, 42)
    equal(calledStart, 42)
    equal(calledUnselect, 0)
end)

test("v0.6.0-rc.2 workforceOpt assignment_lost station backoff stops furnace thrashing and recovers after cooldown", function()
    local wfOpt = require("industrial_workforce_opt")
    local campGuid = { A = 1, B = 2, C = 3, D = 4 }
    local workGuid = { A = 5, B = 6, C = 7, D = 8 }
    local palId1 = { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = 11, B = 0, C = 0, D = 0 } }
    local palId2 = { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = 12, B = 0, C = 0, D = 0 } }
    local snap = {
        camps = { { id = "c1", guid = campGuid, name = "主基地", stock = {} } },
        campById = { c1 = { id = "c1", guid = campGuid, name = "主基地", stock = {} } },
        stations = {
            { id = "furnace1", camp = "c1", campGuid = campGuid, idle = false, queueCount = 10,
              workState = 1, workId = "w1", workGuid = workGuid, assignableFixedType = 2,
              maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0, assignedPalIds = {}, workSuitability = 1 },
        },
        stationIds = {},
        gatherers = {},
    }
    snap.stationIds.furnace1 = snap.stations[1]
    local wf = {
        readable = true,
        camps = {
            c1 = {
                { instKey = "p1", name = "炎魔羊", palIdTable = palId1, isFixed = false, suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 200 }, sanity = 95, stomachRate = 0.9 },
                { instKey = "p2", name = "腾炎龙", palIdTable = palId2, isFixed = false, suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 180 }, sanity = 95, stomachRate = 0.9 },
            },
        },
    }
    local state = {}
    -- First assignment lost on furnace1 -> count = 1 (still retries with p2)
    local managed1 = { p1 = { instKey = "p1", campKey = "c1", stationId = "furnace1", workId = "w1", suit = 1, assignedAt = 100 } }
    local r1 = wfOpt.dispatchPlan(snap, wf, managed1, state, { now = 120, stationFailBackoffSec = 180, requirePalIdTable = true })
    equal(#r1.unassigns, 1)
    equal(r1.unassigns[1].reason, "assignment_lost")
    equal(#r1.assigns, 1)
    equal(r1.assigns[1].instKey, "p2")

    -- Second consecutive assignment lost on furnace1 -> enters 180s station backoff, NO immediate re-assign!
    local managed2 = { p2 = { instKey = "p2", campKey = "c1", stationId = "furnace1", workId = "w1", suit = 1, assignedAt = 120 } }
    local r2 = wfOpt.dispatchPlan(snap, wf, managed2, state, { now = 140, stationFailBackoffSec = 180, requirePalIdTable = true })
    equal(#r2.unassigns, 1)
    equal(r2.unassigns[1].reason, "assignment_lost")
    equal(#r2.assigns, 0)

    -- Still suppressed at now = 250 (< 140 + 180)
    local r3 = wfOpt.dispatchPlan(snap, wf, {}, state, { now = 250, stationFailBackoffSec = 180, requirePalIdTable = true })
    equal(#r3.assigns, 0)

    -- Recovers cleanly after backoff expires (now = 330 >= 320)
    local r4 = wfOpt.dispatchPlan(snap, wf, {}, state, { now = 330, stationFailBackoffSec = 180, requirePalIdTable = true })
    equal(#r4.assigns, 1)
end)

test("v0.6.0-rc.2 Goal Console: 1-click goalAddAndStart, candidate pagination, clickable inspectException & Trace Modal", function()
    local panel = require("industrial_panel")
    local h = newPanelHarness()
    local ctx = { pc = h.pc }
    local campId = "camp_rc2"
    local snap = {
        camps = { { id = campId, name = "工业基地", stock = {} } },
        campById = { [campId] = { id = campId, name = "工业基地", stock = {} } },
        stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
        unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
    }
    local excObj = {
        code = "row:g1",
        title = "六棱晶锭 (工业基地)",
        detail = "缺少原料 · 六棱晶矿",
        orderSummary = "异常目标：六棱晶锭 ｜ 目标据点：工业基地 ｜ 当前库存：0 / 目标：50（在产：+0）",
        cause = "缺少上游原材料：六棱晶矿。\n基地未建造对应采集点。\n远征所：1 空闲",
        steps = { "在据点建造六棱晶矿场", "前往远征所派遣帕鲁", "点击立即重规划并重试" },
        severity = "error",
    }
    -- 1. Paginated candidates (page 2/3) + 1-click goalAddAndStart + clickable exception row
    local view1 = dashboard.goalConsole(snap, {}, {
        lang = "zh-CN",
        automation = true,
        campId = campId,
        campLabel = "工业基地",
        itemId = "IngotA",
        itemLabel = "金属锭A",
        selectedStock = 10,
        selectedCraftable = 50,
        candPage = 2,
        candPages = 3,
        totalCandidates = 10,
        candidates = {
            { id = "IngotA", label = "金属锭A", stock = 10, craftable = 50 },
            { id = "IngotB", label = "金属锭B", stock = 20, craftable = 80 },
            { id = "IngotC", label = "金属锭C", stock = 30, craftable = 90 },
            { id = "IngotD", label = "金属锭D", stock = 40, craftable = 120 },
        },
        exceptions = { excObj },
        page = 1,
    })
    panel.show(ctx, { lang = "zh-CN", tabs = dashboard.tabs, section = "goal_console", automation = true, content = view1 })
    local seenActions = {}
    local labels, interactives = {}, {}
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end
    for _, s in ipairs(h.activeWidgets()) do
        local w = s._widget
        assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940)
        if w._cls:find("TextBlock", 1, true) then
            for _, o in ipairs(labels) do assert(not boxesOverlap(s, o), "overlap label: " .. w._text .. " / " .. o._widget._text) end
            labels[#labels + 1] = s
        elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
            for _, o in ipairs(interactives) do assert(not boxesOverlap(s, o), "overlap interactive") end
            interactives[#interactives + 1] = s
            if w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action then seenActions[hit.action] = true end
            end
        end
    end
    assert(seenActions.goalAddAndStart, "missing 1-click goalAddAndStart button")
    assert(seenActions.goalCandPrev and seenActions.goalCandNext, "missing candidate pagination buttons")
    assert(seenActions.inspectException, "missing clickable inspectException button")

    -- 2. Open Exception Trace Modal: modal buttons active, background clicks isolated, 0 ClearChildren
    view1.selectedException = excObj
    panel.show(ctx, { lang = "zh-CN", tabs = dashboard.tabs, section = "goal_console", automation = true, content = view1 })
    local modalActions = {}
    for _, s in ipairs(h.activeWidgets()) do
        local w = s._widget
        if w._cls:find("Button", 1, true) then
            w._pressed = true
            local hit = panel.hitTest(ctx)
            w._pressed = false
            if hit and hit.action then modalActions[hit.action] = true end
        end
    end
    assert(modalActions.retryException, "missing retryException in trace modal")
    assert(modalActions.closeExceptionDetail, "missing closeExceptionDetail in trace modal")
    assert(modalActions.openAdvisorFromException, "missing openAdvisorFromException in trace modal")
    assert(modalActions.viewReview, "missing viewReview in trace modal")
    equal(modalActions.goalAddAndStart, nil) -- background buttons MUST NOT fire while trace modal is open!
    equal(panel.focusedInput(ctx), nil) -- underlying text inputs isolated while trace modal is open!
    equal(h.counts.clearChildren, 0)
    panel.close(ctx)
end)

test("v0.7.0-rc.1 Expedition mission picker, UIModel start & unselect rollback, and Goal Console Expedition buttons", function()
    -- 1. Expedition mission selector prefers non-local missing materials
    local wfOpt = require("industrial_workforce_opt")
    local expObj = {
        id = "exp_1",
        targetMissionId = "Mission_Grass",
        missions = {
            { id = "Mission_Grass", enabled = true, rewardList = { "Wood", "Stone" } },
            { id = "Mission_Oil", enabled = true, rewardList = { "CrudeOil", "CopperOre" } },
            { id = "Mission_Locked", enabled = false, rewardList = { "CrudeOil", "Hexolite" } },
        },
    }
    local pick = wfOpt.selectExpeditionMission(expObj, { Stone = 80, CrudeOil = 50 }, { Stone = true })
    assert(pick)
    equal(pick.missionId, "Mission_Oil")
    equal(pick.fallback, false)

    -- 2. game.startExpedition Path A via uiModel: rolls back via RequestUnselectAll when CanStartMission() is false!
    local prevFName = FName
    FName = function(s) return { ToString = function() return s end } end
    local selectedMission, autoCalled, startCalled, unselectCalled = nil, 0, 0, 0
    local canStart = false
    local mockConcrete = { IsValid = function() return true end, bDisposed = false, State = 1 }
    local mockUiModel = {
        IsValid = function() return true end,
        RequestSelectMission = function(_, fname) selectedMission = fname:ToString() end,
        RequestSelectAuto = function() autoCalled = autoCalled + 1 end,
        CanStartMission = function() return canStart end,
        RequestStartMission = function() startCalled = startCalled + 1; mockConcrete.State = 2 end,
        RequestUnselectAll = function() unselectCalled = unselectCalled + 1 end,
        GetCurrentState = function() return mockConcrete.State end,
    }
    local ctx = {
        pc = { IsValid = function() return true end, HasAuthority = function() return true end },
        playerState = { IsValid = function() return true end, GetPlayerId = function() return 7 end },
    }
    local okFail = game.startExpedition(ctx, { id = "exp_1", state = 1, targetMissionId = "Mission_Grass", model = mockConcrete, uiModel = mockUiModel },
        { autoExpedition = true, missionId = "Mission_Oil" })
    equal(okFail, false)
    equal(unselectCalled, 1)
    equal(startCalled, 0)

    canStart = true
    local okExp = game.startExpedition(ctx, { id = "exp_1", state = 1, targetMissionId = "Mission_Grass", model = mockConcrete, uiModel = mockUiModel },
        { autoExpedition = true, missionId = "Mission_Oil" })
    FName = prevFName
    equal(okExp, true)
    equal(selectedMission, "Mission_Oil")
    equal(autoCalled, 2)
    equal(startCalled, 1)
    equal(unselectCalled, 1)

    -- 3. Only a ready expedition has a dispatch button. Rewards stay in the native expedition station.
    local panel = require("industrial_panel")
    local h = newPanelHarness()
    local pctx = { pc = h.pc }
    local snap = {
        camps = { { id = "c1", name = "主基地", stock = {} } },
        campById = { c1 = { id = "c1", name = "主基地", stock = {} } },
        stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
        unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
    }
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end
    assert(game.collectExpeditionRewards == nil, "reward transfer must stay in the native UI")
    for _, kind in ipairs({ "start", "reward" }) do
        local view = dashboard.goalConsole(snap, {}, {
            lang = "zh-CN", automation = true, campId = "c1", campLabel = "主基地",
            palPlanNote = "已调配 2 只帕鲁",
            expeditionSummary = kind == "reward" and "远征：1 请到远征所领奖" or "远征：1 空闲",
            expeditionActionKind = kind == "start" and "start" or nil,
            autoExpedition = kind == "start",
            page = 1,
        })
        panel.show(pctx, { lang = "zh-CN", tabs = dashboard.tabs, section = "goal_console", automation = true, content = view })
        local labels, interactives, actions = {}, {}, {}
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940)
            if w._cls:find("TextBlock", 1, true) then
                for _, o in ipairs(labels) do assert(not boxesOverlap(s, o), "overlap label: " .. w._text .. " / " .. o._widget._text) end
                labels[#labels + 1] = s
            elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                for _, o in ipairs(interactives) do assert(not boxesOverlap(s, o), "overlap interactive") end
                interactives[#interactives + 1] = s
                if w._cls:find("Button", 1, true) then
                    w._pressed = true
                    local hit = panel.hitTest(pctx)
                    w._pressed = false
                    if hit and hit.action then actions[hit.action] = true end
                end
            end
        end
        assert(actions.toggleAutoExpedition, "missing toggleAutoExpedition button")
        equal(actions.runExpeditionNow == true, kind == "start")
    end
    equal(h.counts.clearChildren, 0)
    panel.close(pctx)
end)

assert(loadfile("PalIndustrialController/Scripts/main.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_config.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_goal.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_i18n.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_forecast.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_workforce_opt.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_simulator.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_blueprint.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_api.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_panel.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_workforce.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_dashboard.lua"))
print(("%d regression cases passed (%s)"):format(passed, _VERSION))
