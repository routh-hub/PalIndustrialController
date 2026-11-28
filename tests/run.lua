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

assert(loadfile("PalIndustrialController/Scripts/main.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_config.lua"))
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
