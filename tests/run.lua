package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local game = require("industrial_game")
local planner = require("industrial_planner")
local journal = require("industrial_journal")
local workforce = require("industrial_workforce")
local dashboard = require("industrial_dashboard")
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

test("Recipe catalog retains locked and unbuilt recipes without making their stations runnable", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    FName = function(value) return { ToString = function() return value end } end
    local camp, guild, stationId = guid(11), guid(12), guid(13)
    local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }
    local station = {
        IsValid = valid, GetBaseCampIdBelongTo = function() return camp end,
        GetInstanceId = function() return stationId end, GetModelInstanceId = function() return stationId end,
        RecipeIds = { FName("built"), FName("locked") }, GetCurrentRecipeId = function() return FName("None") end,
        GetRemainCreateNum = function() return 0 end, GetProductSlot = function() return nil end,
    }
    local unlocked = { built = true, unbuilt = true, invalid = true }
    local tableReads = 0
    local access = {
        IsValid = valid,
        GetRowNames = function()
            tableReads = tableReads + 1
            return { FName("built"), FName("locked"), FName("unbuilt"), FName("invalid") }
        end,
        BP_FindRow = function(_, id)
            local name = id:ToString()
            return {
                Product_Id = FName(name .. "Item"), Product_Count = name == "invalid" and 0 or 2,
                Material1_Id = FName(ore), Material1_Count = 3,
            }
        end,
    }
    local technology = {
        IsValid = valid, IsUnlockCraftRecipe = function(_, id) return unlocked[id:ToString()] == true end,
        IsDeniedRecipe = function() return false end,
    }
    local context = {
        guild = game.guid(guild),
        playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return technology end },
        baseManager = { TryGetModel = function(_, _, result) result.OutModel = base; return true end },
        mapManager = { FindConcreteModel = function() return station end, FindModel = function() return base end },
    }
    FindAllOf = function(class) return class == "PalMapObjectConvertItemModel" and { station } or {} end
    StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end

    local snapshot = game.snapshot(context)
    equal(snapshot.recipes.built.materials[ore], 3)
    equal(snapshot.stations[1].recipes.built, true)
    equal(snapshot.stations[1].recipes.locked, nil)
    equal(snapshot.recipes.unbuilt, nil)
    equal(snapshot.recipeCatalogByOutput.lockedItem[1].count, 2)
    equal(snapshot.recipeAvailability.lockedItem.unlocked, false)
    equal(snapshot.recipeCatalogByOutput.unbuiltItem[1].materials[ore], 3)
    equal(snapshot.recipeAvailability.unbuiltItem.unlocked, true)
    equal(snapshot.recipeAvailability.unbuiltItem.hasFacility, false)
    equal(snapshot.recipeAvailability.builtItem.hasFacility, true)
    equal(snapshot.recipeCatalogByOutput.invalidItem, nil)
    equal(snapshot.stock[ore], nil)

    unlocked.locked = true
    snapshot = game.snapshot(context)
    equal(snapshot.stations[1].recipes.locked, true)
    equal(snapshot.recipeAvailability.lockedItem.unlocked, true)
    equal(tableReads, 1)
    game.resetCaches()
    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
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

test("A saved goal transfers partial supplies, waits for upstream work, and resumes after synchronization", function()
    local state = chain()
    local final = "FinalAssembly"
    local oven, bench = state.stations[1], state.stations[2]
    local assembly = { id = "assembly", camp = "c", recipes = { assemble = true }, idle = true, outputCount = 0 }
    state.stations[3] = assembly
    state.stationIds = { oven = oven, bench = bench, assembly = assembly }
    state.recipes.refine.count, state.recipes.refine.materials[ore] = 1, 4
    state.recipes.craft.materials[ingot] = 1
    state.recipes.assemble = { id = "assemble", output = final, count = 1, materials = { [product] = 2 } }
    local goals = { { id = "c:" .. final, campId = "c", itemId = final, target = 1, enabled = true } }
    local diagnostics = {}
    local options = { goalDiagnostics = diagnostics }
    local function changeStock(item, a, b, c)
        state.campById.a.stock[item], state.campById.b.stock[item], state.campById.c.stock[item] = a, b, c
        state.stock[item] = a + b + c
    end
    local function plan(camp)
        return planner.nextForGoals(state, goals, nil, camp, options)
    end

    changeStock(ore, 2, 1, 0)
    local transfer = assert(plan("b"))
    equal(transfer.kind, "transfer")
    equal(transfer.item, ore)
    equal(transfer.source, "a")
    equal(transfer.destination, "b")
    equal(transfer.amount, 2)
    changeStock(ore, 0, 3, 0)
    local action, why = plan("b")
    equal(action, nil)
    equal(why.code, "material")
    equal(why.item, ore)
    equal(planner.collectMissingMaterials(state, goals)[ore], 1)

    changeStock(ore, 0, 4, 0)
    action = assert(plan("b"))
    equal(action.kind, "produce")
    equal(action.recipe.id, "refine")
    equal(action.batches, 1)
    equal(diagnostics[goals[1].id].phase, "prerequisite")

    changeStock(ore, 0, 0, 0)
    state.pending[ingot], state.awaiting[ingot] = 1, oven.id
    oven.idle, oven.queueItem, oven.queueCount = false, ingot, 1
    action, why = plan("b")
    equal(action, nil)
    equal(why.code, "queue")

    state.incomplete = true
    equal(plan("b"), nil)
    state.incomplete = false
    state.pending[ingot], state.awaiting[ingot] = nil, nil
    oven.idle, oven.queueItem, oven.queueCount = true, nil, 0
    changeStock(ingot, 0, 1, 0)
    transfer = assert(plan("c"))
    equal(transfer.kind, "transfer")
    equal(transfer.item, ingot)
    equal(transfer.source, "b")
    equal(transfer.destination, "c")
    equal(transfer.amount, 1)
    changeStock(ingot, 0, 0, 1)

    action = assert(plan("c"))
    equal(action.recipe.id, "craft")
    equal(action.batches, 1)
    changeStock(ingot, 0, 0, 0)
    changeStock(product, 0, 0, 2)
    action = assert(plan("c"))
    equal(action.recipe.id, "assemble")
    equal(action.batches, 1)
    state.pending[final] = 1
    assembly.idle, assembly.queueItem, assembly.queueCount = false, final, 1
    equal(plan("c"), nil)
    changeStock(final, 0, 0, 1)
    state.pending[final] = nil
    assembly.idle, assembly.queueItem, assembly.queueCount = true, nil, 0
    action, why = plan("c")
    equal(action, nil)
    equal(why.code, "covered")
    equal(goals[1].target, 1)
end)

test("Dependency shortage counts shared inputs once across branches and across goals", function()
    local state = chain()
    local partA, partB, final, spare = "SharedPartA", "SharedPartB", "SharedFinal", "SharedSpare"
    state.stations[2].recipes = { partA = true, partB = true, final = true, spare = true }
    state.recipes = {
        partA = { id = "partA", output = partA, count = 1, materials = { [ore] = 3 } },
        partB = { id = "partB", output = partB, count = 1, materials = { [ore] = 2 } },
        final = { id = "final", output = final, count = 1, materials = { [partA] = 2, [partB] = 2 } },
        spare = { id = "spare", output = spare, count = 1, materials = { [ore] = 2 } },
    }
    state.campById.a.stock[ore], state.campById.c.stock[ore], state.stock[ore] = 2, 4, 6
    local goals = { { campId = "c", itemId = final, target = 1 } }
    local missing = planner.collectMissingMaterials(state, goals)
    equal(missing[ore], 4)
    goals[2] = { campId = "c", itemId = spare, target = 1 }
    missing = planner.collectMissingMaterials(state, goals)
    equal(missing[ore], 6)
    equal(missing[partA], nil)
    equal(missing[partB], nil)
    equal(state.stock[ore], 6)
    equal(state.campById.a.stock[ore], 2)
    equal(state.campById.c.stock[ore], 4)
end)

test("Pending materials reserved for one camp do not satisfy an unrelated production goal", function()
    local state = chain()
    state.campById.b.stock[ore], state.stock[ore] = 2, 2
    local reservedQueue = {
        id = "reserved-queue", camp = "a", idle = false, recipes = { refine = true }, queueItem = ingot, queueCount = 3,
    }
    state.stations[#state.stations + 1] = reservedQueue
    state.stationIds[reservedQueue.id] = reservedQueue
    state.pending[ingot] = 3
    local goals = {
        { campId = "a", itemId = ingot, target = 3 },
        { campId = "c", itemId = product, target = 2 },
    }
    local action = assert(planner.nextForGoals(state, goals, nil, "b"))
    equal(action.kind, "produce")
    equal(action.station.id, "oven")
    equal(action.item, ingot)
    equal(action.batches, 1)
    equal(action.goalId, "c:" .. product)
end)

test("Prerequisite blockers distinguish technology, facilities, and an available gathering source", function()
    local state = chain()
    state.stations = { state.stations[2] }
    local goals = { { campId = "c", itemId = product, target = 2 } }
    state.recipeAvailability = { [ingot] = { hasRecipe = true, unlocked = false, hasFacility = false } }
    local action, why = planner.nextForGoals(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "technology")
    equal(why.item, ingot)

    state.recipeAvailability[ingot].unlocked = true
    action, why = planner.nextForGoals(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "station")
    equal(why.item, ingot)

    state.recipeAvailability[ingot] = nil
    state.gatherers = { { id = "ingot-pit", camp = "a", productItem = ingot, isWorkable = true } }
    action, why = planner.nextForGoals(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "material")
    equal(why.item, ingot)
    equal(why.phase, "materials")
    equal(why.station, "ingot-pit")

    state.gatherers = {}
    action, why = planner.nextForGoals(state, goals, nil, "c")
    equal(action, nil)
    equal(why.code, "material")
    equal(why.phase, nil)
    equal(goals[1].target, 2)
end)

test("Alternate recipes share raw stock across prerequisite branches", function()
    local state = chain()
    local camp, bench = state.campById.c, state.stations[2]
    camp.stock[ore], state.stock[ore] = 1, 1
    bench.recipes = { routeA = true, routeB = true, makeX = true, makeY = true, makeZ = true }
    state.recipes = {
        routeA = { id = "routeA", output = product, count = 1, materials = { X = 1, Z = 1 } },
        routeB = { id = "routeB", output = product, count = 1, materials = { Y = 1 } },
        makeX = { id = "makeX", output = "X", count = 1, materials = { [ore] = 1 } },
        makeY = { id = "makeY", output = "Y", count = 1, materials = { [ore] = 1 } },
        makeZ = { id = "makeZ", output = "Z", count = 1, materials = { [ore] = 1 } },
    }
    local goals = { { campId = "c", itemId = product, target = 1 } }
    local action = assert(planner.nextForGoals(state, goals, nil, "c"))
    equal(action.recipe.id, "makeY")
    equal(planner.collectMissingMaterials(state, goals)[ore], nil)
    camp.stock[ore], state.stock[ore] = 0, 0
    camp.stock.Y, state.stock.Y = 1, 1
    action = assert(planner.nextForGoals(state, goals, nil, "c"))
    equal(action.recipe.id, "routeB")
end)

test("Hard blocker for a full target still allows a feasible partial batch", function()
    local state = chain()
    local camp, bench = state.campById.c, state.stations[2]
    bench.recipes = { assemble = true, refine = true }
    state.stations = { bench }
    state.recipes = {
        assemble = { id = "assemble", output = product, count = 1, materials = { Locked = 1, [ingot] = 1 } },
        refine = { id = "refine", output = ingot, count = 1, materials = { [ore] = 1 } },
    }
    state.recipeAvailability = { Locked = { hasRecipe = true, unlocked = false } }
    camp.stock.Locked, state.stock.Locked = 1, 1
    camp.stock[ore], state.stock[ore] = 1, 1
    local goals = { { campId = "c", itemId = product, target = 2 } }
    local action = assert(planner.nextForGoals(state, goals, nil, "c"))
    equal(action.recipe.id, "refine")
    equal(action.batches, 1)

    camp.stock[ore], state.stock[ore] = 0, 0
    state.gatherers = { { id = "pit", camp = "c", productItem = ore, isWorkable = true } }
    equal(planner.collectMissingMaterials(state, goals)[ore], 1)
    camp.stock[ingot], state.stock[ingot] = 1, 1
    action = assert(planner.nextForGoals(state, goals, nil, "c"))
    equal(action.recipe.id, "assemble")
    equal(action.batches, 1)
end)

test("A local recipe takes precedence over an equally viable remote alternative", function()
    local state = chain()
    local camp, near, far = state.campById.c, state.stations[2], state.stations[1]
    camp.stock[ore], state.stock[ore] = 1, 1
    far.recipes = { far = true }
    near.recipes = { near = true, makeX = true, makeY = true }
    state.recipes = {
        far = { id = "far", output = product, count = 1, materials = { X = 1 } },
        near = { id = "near", output = product, count = 1, materials = { Y = 1 } },
        makeX = { id = "makeX", output = "X", count = 1, materials = { [ore] = 1 } },
        makeY = { id = "makeY", output = "Y", count = 1, materials = { [ore] = 1 } },
    }
    local action = assert(planner.nextForGoals(state, { { itemId = product, target = 1 } }, nil, camp.id))
    equal(action.recipe.id, "makeY")
end)

test("Nested alternatives preserve inventory allocated to rigid sibling inputs", function()
    local state = chain()
    local camp, bench = state.campById.c, state.stations[2]
    camp.stock[ore], state.stock[ore] = 1, 1
    camp.stock.Wood, state.stock.Wood = 1, 1
    bench.recipes = { make = true, fromOre = true, fromWood = true }
    state.recipes = {
        make = { id = "make", output = product, count = 1, materials = { X = 1, [ore] = 1 } },
        fromOre = { id = "fromOre", output = "X", count = 1, materials = { [ore] = 1 } },
        fromWood = { id = "fromWood", output = "X", count = 1, materials = { Wood = 1 } },
    }
    local goals = { { itemId = product, target = 1 } }
    local action = assert(planner.nextForGoals(state, goals, nil, camp.id))
    equal(action.recipe.id, "fromWood")
    equal(planner.collectMissingMaterials(state, goals)[ore], nil)
    camp.stock.X, state.stock.X = 1, 1
    action = assert(planner.nextForGoals(state, goals, nil, camp.id))
    equal(action.recipe.id, "make")
end)

test("Transfers cannot alter the receipt baseline of a pending production order", function()
    local state = chain()
    local source, destination, station = state.campById.a, state.campById.b, state.stations[1]
    source.stock[ingot], state.stock[ingot] = 10, 10
    destination.storageKey = "same-storage"
    station.idle, station.activeRecipe, station.queueItem, station.queueCount = false, "refine", ingot, 4
    state.stationIds[station.id] = station
    state.awaiting[ingot], state.pending[ingot] = station.id, 4
    state.awaitingCampByItem = { [ingot] = destination.id }
    local goals = { { campId = destination.id, itemId = ingot, target = 10 } }
    local action, why = planner.nextForGoals(state, goals, nil, destination.id)
    equal(action, nil)
    equal(why.code, "queue")
    local persist = function() error("a held transfer must never reach the journal write") end
    local moved, _, code = game.move({ currentCamp = destination.id }, state, {
        source = source.id, destination = destination.id, item = ingot, amount = 6,
    }, persist)
    equal(moved, nil)
    equal(code, "delivery")
    station.idle, station.activeRecipe, station.queueItem, station.queueCount = true, nil, nil, nil
    local record = { first = station.id, second = destination.id, item = ingot, recipe = "refine",
        baseline = 0, count = 4, seen = true, storageKey = destination.storageKey }
    local outcome, missing = journal.observe(record, state, 100)
    equal(outcome, "waiting")
    equal(missing, 4)
    state.awaiting[ingot], state.pending[ingot], state.awaitingCampByItem[ingot] = nil, nil, nil
    action = assert(planner.nextForGoals(state, goals, nil, destination.id))
    equal(action.kind, "transfer")
    equal(action.amount, 10)
end)

test("A usable prerequisite recipe replaces an alternative in native cooldown", function()
    local state = chain()
    local camp, bench = state.campById.c, state.stations[2]
    camp.stock[ore], state.stock[ore] = 1, 1
    camp.stock.Wood, state.stock.Wood = 1, 1
    bench.recipes = { make = true, fromOre = true, fromWood = true }
    state.recipes = {
        make = { id = "make", output = product, count = 1, materials = { X = 1 } },
        fromOre = { id = "fromOre", output = "X", count = 1, materials = { [ore] = 1 } },
        fromWood = { id = "fromWood", output = "X", count = 1, materials = { Wood = 1 } },
    }
    local goals = { { itemId = product, target = 1 } }
    local rejected = { [bench.id .. "/fromOre"] = { diagnostic = { code = "energy", message = "cooldown" } } }
    local action = assert(planner.nextForGoals(state, goals, rejected, camp.id))
    equal(action.recipe.id, "fromWood")
end)

local idA, idB = string.rep("a", 32), string.rep("b", 32)
local function temporaryPath()
    local path = os.tmpname()
    if package.config:sub(1, 1) == "\\" and path:sub(1, 1) == "\\" then
        return (os.getenv("TEMP") or ".") .. path
    end
    return path
end

test("Resubmitting the same saved goal during a native order neither duplicates the goal nor opens a second order", function()
    local goalMod = require("industrial_goal")
    local state = chain()
    local goalList = {}
    local path = temporaryPath()
    os.remove(path)
    assert(goalMod.upsert(goalList, "*", product, 4))
    assert(goalMod.write(path, goalList))
    local bench = state.stations[2]
    state.campById.c.stock[ingot], state.stock[ingot] = 8, 8
    local order = assert(planner.nextForGoals(state, goalList, nil, "c"))
    equal(order.recipe.id, "craft")
    equal(order.batches, 2)

    state.campById.c.stock[ingot], state.stock[ingot] = 4, 4
    state.pending[product], state.awaiting[product] = 4, bench.id
    state.stationIds[bench.id] = bench
    bench.idle, bench.queueItem, bench.queueCount = false, product, 4
    goalList = assert(goalMod.read(path))
    assert(goalMod.upsert(goalList, "*", product, 4))
    assert(goalMod.write(path, goalList))
    goalList = assert(goalMod.read(path))
    equal(#goalList, 1)
    local noDuplicate, why = planner.nextForGoals(state, goalList, nil, "c")
    equal(noDuplicate, nil)
    equal(why.code, "queue")

    state.campById.c.stock[product], state.stock[product] = 4, 4
    state.pending[product], state.awaiting[product] = nil, nil
    bench.idle, bench.queueItem, bench.queueCount = true, nil, 0
    noDuplicate, why = planner.nextForGoals(state, goalList, nil, "c")
    equal(noDuplicate, nil)
    equal(why.code, "covered")
    os.remove(path)
    os.remove(path .. ".previous")
end)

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

test("P2 dashboard campLabel sanitization and 20-entry transfer ring buffer work cleanly", function()
    local snap = {
        campById = {
            abcdef123456 = { id = "abcdef123456", name = "据点甲" },
            fedcba654321 = { id = "fedcba654321", name = "テンプレート名_01" },
        },
    }
    equal(dashboard.campLabel(snap, nil), "未知据点")
    equal(dashboard.campLabel(snap, "abcdef123456"), "据点甲 · abcdef")
    equal(dashboard.campLabel(snap, "fedcba654321"), "据点 fedcba")
    equal(dashboard.campLabel(snap, "999999888888"), "据点 999999")
    local logBuf = {}
    for i = 1, 25 do
        dashboard.addTransfer(logBuf, { at = 100 + i, item = ingot, source = "abcdef123456", destination = "abcdef123456", amount = i })
    end
    equal(#logBuf, 20)
    equal(logBuf[1].amount, 6)
    equal(logBuf[20].amount, 25)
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
        setPosition = 0,
        setSize = 0,
        setZOrder = 0,
        setVisibility = 0,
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
            SetVisibility = function(self, v) counts.setVisibility = counts.setVisibility + 1; self._vis = v end,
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
                slot.SetPosition = function(s, p) counts.setPosition = counts.setPosition + 1; s.x = p.X + 860; s.y = p.Y + 470 end
                slot.SetSize = function(s, sz) counts.setSize = counts.setSize + 1; s.w = sz.X; s.h = sz.Y end
                slot.SetZOrder = function(s, z) counts.setZOrder = counts.setZOrder + 1; s.z = z end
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
            SetInputMode_GameAndUIEx = function(_, _, focusWidget, _, _, flush)
                log[#log + 1] = "GameAndUI:" .. tostring(flush == true)
                if focusWidget and focusWidget.SetKeyboardFocus then focusWidget:SetKeyboardFocus() end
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

test("P2 UMG panel enforces clipping, explicit wrap, real UButton hit targets, and non-overlapping layout on Goal Console", function()
    local h = newPanelHarness()
    local panel = h.panel

    local campId = "abcdef1234567890abcdef1234567890"
    local snap = {
        at = 1000, chests = 4, stock = { [product] = 10 },
        camps = { { id = campId, name = "据点甲", chestCount = 4, stationCount = 2 } },
        campById = { [campId] = { id = campId, name = "据点甲" } },
        stations = { { id = "11111122222233333344444455555566", camp = campId, queueItem = product, queueCount = 5, outputCount = 0 } },
    }
    local pawn = h.makePawn("TestPawn")
    local pc = h.makePC("TestPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn, currentCamp = campId }
    local longAction = "这是一条足够长的运行状态说明文本，用来验证在 UE5.1 环境下禁用自动换行后依然可以通过显式换行符正确折行显示而不会裁切丢失内容；在大屏 1720x940 布局下即使单行超过六十个中文字符也能稳定自动折行。"
    local consoleView = dashboard.goalConsole(snap, {
        { id = campId .. ":" .. product, itemId = product, itemLabel = "精炼产品", campLabel = "据点甲",
          current = 10, target = 50, pending = 5, enabled = true, state = "running", productionStatus = "producing" },
    }, {
        lang = "zh-CN",
        automation = true,
        campId = campId,
        itemId = product,
        itemLabel = "精炼产品",
        searchQuery = "精炼",
        targetDraft = "50",
        candidates = {
            { id = product, label = "精炼产品", stock = 10, status = "producing" },
            { id = ingot, label = "金属铸块", stock = 40, status = "ready" },
        },
        currentAction = longAction,
        palPlanNote = "帕鲁自动派工已就绪，正在维持精炼产品生产线稳定运行。",
        exceptions = {
            { code = "energy", title = "据点缺电", detail = "熔炉等待发电帕鲁", severity = "error", canReview = true },
        },
        needsReview = true,
        reviewCount = 2,
        page = 1,
    })

    panel.show(ctx, { lang = "zh-CN", content = consoleView })
    equal(pc.bShowMouseCursor, true)
    local labels, wrappedCount, multilineWrapped, buttons, textBoxes = {}, 0, 0, 0, 0
    for _, s in ipairs(h.widgets()) do
        local w = s._widget
        if w._vis ~= 1 then -- inspect active visible widgets only (skip collapsed pool slots)
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940, "out of bounds in goal_console")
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
                    assert(not (overlapX and overlapY), "goal_console: overlapping labels " .. w._text .. " / " .. other._widget._text)
                end
                labels[#labels + 1] = s
                if w._overflow == 0 then
                    wrappedCount = wrappedCount + 1
                    if w._text:find("\n", 1, true) then multilineWrapped = multilineWrapped + 1 end
                end
            end
        end
    end
    assert(buttons >= 10, "goal_console: expected real clickable UButtons")
    equal(textBoxes, 2)
    assert(wrappedCount >= 2, "goal_console must render wrapped Clip labels with WrapTextAt == 0")
    assert(multilineWrapped >= 1, "goal_console must wrap long lines with explicit newline breaks")
    equal(h.counts.clearChildren, 0)

    panel.close(ctx)
    equal(pc.bShowMouseCursor, false)
    local joined = table.concat(h.log, ",")
    assert(joined:find("TestPCDisable", 1, true) and joined:find("TestPawnDisable", 1, true) and joined:find("GameAndUI:true", 1, true))
    assert(joined:find("CommonUI:false", 1, true) and joined:find("TestPCDisableFlag:true", 1, true))
    assert(joined:find("TestPCEnable", 1, true) and joined:find("TestPawnEnable", 1, true) and joined:find("GameOnly:true", 1, true) and joined:find("FocusViewport", 1, true))
    assert(joined:find("CommonUI:true", 1, true) and joined:find("TestPCDisableFlag:false", 1, true))
end)

test("P0 config persistence, hysteresis, camp roles, disabled stations, and inventory summary", function()
    local configMod = require("industrial_config")
    local path = temporaryPath()
    os.remove(path)
    local cfg = configMod.defaults()
    cfg.language = "en-US"
    cfg.goalHysteresisPct = 20
    cfg.palAutoDispatch = false
    cfg.experimentalAutoExpedition = true
    cfg.campRoles[idA] = "smelting"
    cfg.disabledStations[idB] = true
    assert(configMod.write(path, cfg))
    local loaded, loadErr = configMod.read(path)
    os.remove(path)
    os.remove(path .. ".previous")
    equal(loadErr, nil)
    equal(loaded.language, "en-US")
    equal(loaded.goalHysteresisPct, 20)
    equal(loaded.palAutoDispatch, false)
    equal(loaded.experimentalAutoExpedition, true)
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

test("P2 i18n localization and workforce optimizer locks, conflicts, and dwell cooldown", function()
    local wfOpt = require("industrial_workforce_opt")
    local i18n = require("industrial_i18n")

    equal(i18n.t("en-US", "goal_console_title"), "Pal Industrial Controller")
    equal(i18n.t("zh-CN", "goal_console_title"), "帕鲁工业总控")
    equal(i18n.nextLanguage("zh-CN"), "en-US")
    equal(i18n.nextLanguage("en-US"), "zh-CN")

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

test("Panel releaseInput and suppressGameplay recover across nil game.player(), invalid PC, and pawn switches", function()
    local h = newPanelHarness()
    local panel = h.panel
    local prevFindFirstOf = FindFirstOf

    -- 1. Pawn switch while panel is open must unlock BOTH old and new pawns
    local pawn1 = h.makePawn("Pawn1")
    local pawn2 = h.makePawn("Pawn2")
    local pc1 = h.makePC("PC1", pawn1, false)
    panel.show({ pc = pc1, pawn = pawn1 }, { lang = "zh-CN", content = {} })
    pc1._pawn = pawn2
    h.clearLog()
    panel.close({ pc = pc1, pawn = pawn2 })
    local joined = table.concat(h.log, ",")
    assert(joined:find("PC1Enable", 1, true) and joined:find("PC1IgnoreMove:false", 1, true) and joined:find("PC1IgnoreLook:false", 1, true))
    assert(joined:find("Pawn1Enable", 1, true) and joined:find("Pawn1Flag:false", 1, true), "old pawn must be unlocked on close")
    assert(joined:find("Pawn2Enable", 1, true) and joined:find("Pawn2Flag:false", 1, true), "new pawn must be unlocked on close")

    -- 2. game.player() returning nil while cached PC/Pawn are still valid must still recover input
    pc1._pawn = pawn1
    panel.show({ pc = pc1, pawn = pawn1 }, { lang = "zh-CN", content = {} })
    FindFirstOf = function() return nil end
    h.clearLog()
    panel.close(nil)
    joined = table.concat(h.log, ",")
    assert(joined:find("PC1Enable", 1, true) and joined:find("Pawn1Enable", 1, true) and joined:find("Pawn1Flag:false", 1, true))
    equal(pc1.bShowMouseCursor, false)

    -- 3. game.player() returning nil AND old PC/Pawn invalidated (map unload) must reset gameplaySuppressed
    panel.show({ pc = pc1, pawn = pawn1 }, { lang = "zh-CN", content = {} })
    pc1._valid = false
    pawn1._valid = false
    FindFirstOf = function() return nil end
    h.clearLog()
    panel.close(nil)

    local pawn3 = h.makePawn("Pawn3")
    local pc3 = h.makePC("PC3", pawn3, false)
    h.clearLog()
    panel.show({ pc = pc3, pawn = pawn3 }, { lang = "zh-CN", content = {} })
    joined = table.concat(h.log, ",")
    assert(joined:find("PC3Disable", 1, true) and joined:find("Pawn3Disable", 1, true),
        "gameplaySuppressed must reset after nil/invalid close so subsequent open suppresses normally")
    panel.close({ pc = pc3, pawn = pawn3 })

    -- Close on a replacement controller must balance only the original controller's hold.
    panel.show({ pc = pc3, pawn = pawn3 }, { lang = "zh-CN", content = {} })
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
    panel.show({ pc = pc, pawn = pawn }, { lang = "zh-CN", content = {} })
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
    panel.show(ctx, {
        lang = "zh-CN",
        content = dashboard.goalConsole(nil, {}, { lang = "zh-CN", searchQuery = "old", searchDraft = "铁矿" }),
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

    -- Empty string searchDraft must take precedence over non-empty committed searchQuery
    panel.show(ctx, {
        lang = "zh-CN",
        content = dashboard.goalConsole(nil, {}, { lang = "zh-CN", searchQuery = "old", searchDraft = "" }),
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

test("Panel wrapText tolerates invalid UTF-8 bytes and Goal Console clamps out-of-range page", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("UtfPawn")
    local pc = h.makePC("UtfPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn }

    local badUtf = "非法字节\255\254\128截断\228\184测试 " .. string.char(0xC0, 0xAF, 0xFE, 0xFF) .. " invalid utf8 sequence"
    local rows = {}
    for i = 1, 10 do
        rows[i] = { id = "*:Item" .. i, itemId = "Item" .. i, itemLabel = "产物" .. i, current = i, target = 20, enabled = true, state = "running" }
    end
    local consoleView = dashboard.goalConsole(nil, rows, {
        lang = "zh-CN",
        automation = true,
        currentAction = badUtf,
        page = 99,
        exceptionDetail = {
            title = "编码异常测试",
            orderSummary = badUtf,
            cause = "正常中文说明\n" .. badUtf,
            steps = { badUtf },
        },
    })
    equal(consoleView.page, 2)
    equal(consoleView.pages, 2)
    local ok = pcall(panel.show, ctx, { lang = "zh-CN", content = consoleView })
    equal(ok, true)
    equal(h.counts.clearChildren, 0)
    panel.close(ctx)
end)

test("Panel reuses pooled widgets with zero ClearChildren/rebuild/StaticFindObject in steady state and protects IME text", function()
    local h = newPanelHarness()
    local panel = h.panel
    local pawn = h.makePawn("PoolPawn")
    local pc = h.makePC("PoolPC", pawn, false)
    local campId = "abcdef1234567890abcdef1234567890"
    local ctx = { pc = pc, pawn = pawn, currentCamp = campId }

    local snap = {
        at = 1000, chests = 2, stock = { [product] = 10 },
        camps = { { id = campId, name = "主基地", chestCount = 2, stationCount = 1 } },
        campById = { [campId] = { id = campId, name = "主基地" } },
        stations = { { id = "11111122222233333344444455555566", camp = campId, queueItem = product, queueCount = 5, outputCount = 0 } },
    }
    local goalRows = {
        { id = "*:Ore", itemId = ore, itemLabel = "铁矿石", campLabel = "主基地", current = 10, target = 50, pending = 3, enabled = true, state = "running" },
        { id = "*:Ingot", itemId = ingot, itemLabel = "金属铸块", campLabel = "主基地", current = 20, target = 40, pending = 2, enabled = true, state = "running" },
    }
    local baseView = dashboard.goalConsole(snap, goalRows, {
        lang = "zh-CN",
        automation = false,
        campId = campId,
        itemId = ore,
        itemLabel = "铁矿石",
        searchQuery = "铁",
        searchDraft = "铁",
        targetDraft = "50",
        candidates = {
            { id = ore, label = "铁矿石", stock = 10, status = "ready" },
            { id = ingot, label = "金属铸块", stock = 20, status = "producing" },
        },
        exceptions = {
            { code = "energy", title = "据点缺电", detail = "发电机待命", severity = "error", canReview = true },
        },
        needsReview = true,
        reviewCount = 1,
        page = 1,
    })
    local excView = dashboard.goalConsole(snap, goalRows, {
        lang = "zh-CN",
        automation = false,
        campId = campId,
        searchQuery = "铁",
        searchDraft = "铁",
        targetDraft = "50",
        exceptionDetail = {
            title = "据点缺电",
            orderSummary = "目标：金属铸块",
            cause = "发电机无帕鲁供电",
            steps = { "分配发电帕鲁", "点击重试" },
        },
    })
    local reviewView = dashboard.goalConsole(snap, goalRows, {
        lang = "zh-CN",
        automation = false,
        campId = campId,
        searchQuery = "铁",
        searchDraft = "铁",
        targetDraft = "50",
        needsReview = true,
        reviewModal = {
            canAcknowledge = true,
            items = {
                { kind = "order", item = "金属铸块", camp = "主基地", status = "待核验", detail = "数量 5" },
            },
        },
    })
    local states = { baseView, excView, reviewView, baseView }

    -- Pass 1: warm up widget pools across Goal Console + Exception Modal + Review Modal
    for _, view in ipairs(states) do
        panel.show(ctx, { lang = "zh-CN", content = view })
    end
    equal(h.counts.clearChildren, 0)
    assert(h.counts.staticConstruct > 0, "pass 1 should construct initial pooled widgets")

    -- Pass 2: cycling across all console & modal states again must cause ZERO ClearChildren, ZERO rebuilds, ZERO StaticFindObject
    h.resetCounts()
    for _, view in ipairs(states) do
        panel.show(ctx, { lang = "zh-CN", content = view })
    end
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)

    -- Inspect persistent searchBox & targetBox UObject identity across redraws and modal round-trips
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

    -- Steady-state redraws keep exact EditableTextBox UObject identity and update forced target text
    h.resetCounts()
    baseView.targetDraft = "50"
    baseView.forceTargetText = true
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    baseView.targetDraft = "75"
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)
    local boxes2 = findActiveTextBoxes()
    equal(#boxes2, 2)
    equal(boxes2[1], initialSearchBox)
    equal(boxes2[2], initialTargetBox)
    equal(initialTargetBox._text, "75")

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
    baseView.searchQuery = "old"
    baseView.searchDraft = "old"
    baseView.forceSearchText = false
    baseView.forceTargetText = false
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    equal(initialSearchBox._text, "正在输入铁矿")
    equal(panel.focusedInput(ctx), "search")

    -- Explicit forceSearchText == true overwrites focused searchBox (e.g. Clear button)
    baseView.searchQuery = ""
    baseView.searchDraft = nil
    baseView.forceSearchText = true
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    equal(initialSearchBox._text, "")

    -- IME focus protection on targetBox as well
    assert(panel.focusTarget(ctx))
    initialTargetBox._text = "128"
    baseView.forceSearchText = false
    baseView.forceTargetText = false
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    equal(initialTargetBox._text, "128")
    baseView.targetDraft = "50"
    baseView.forceTargetText = true
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    equal(initialTargetBox._text, "50")

    -- Modal round-trip (base -> reviewModal -> base) preserves persistent text box UObject identity
    h.resetCounts()
    panel.show(ctx, { lang = "zh-CN", content = reviewView })
    equal(panel.focusedInput(ctx), nil)
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)
    local boxes3 = findActiveTextBoxes()
    equal(boxes3[1], initialSearchBox)
    equal(boxes3[2], initialTargetBox)

    -- P1-4: SlotAsCanvasSlot fallback works cleanly when widget.Slot is nil, invalid UE4SS stub, or missing SetPosition
    h.resetCounts()
    initialSearchBox.Slot = nil
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    assert(h.counts.slotAsCanvasSlot >= 1, "expected SlotAsCanvasSlot fallback when widget.Slot is nil")

    h.resetCounts()
    initialSearchBox.Slot = { IsValid = function() return false end }
    initialTargetBox.Slot = {}
    panel.show(ctx, { lang = "zh-CN", content = baseView })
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

    panel.show(ctx, { lang = "zh-CN", content = {} })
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
    panel.show(ctx, { lang = "zh-CN", content = {} })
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

    panel.show(ctx, {
        lang = "zh-CN",
        content = dashboard.goalConsole(nil, {}, { lang = "zh-CN", searchQuery = "" }),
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
        panel.show(ctx, { lang = "zh-CN", content = {} })
        panel.close(nil, { skipDeferred = true })
        equal(#timers, 0)

        -- 3. Normal close schedules deferred timers, and resetCaches() cancels all pending timers cleanly
        panel.show(ctx, { lang = "zh-CN", content = {} })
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
        panel.show({ pc = fastPc, pawn = pawn }, { lang = "zh-CN", content = {} })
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
        local invView = {
            lang = "zh-CN",
            content = dashboard.goalConsole(nil, {}, { lang = "zh-CN", searchQuery = "" }),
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
    local retry = goalMod.recordFailure(rt, "campA:Ingot", diag, 1190, r4.attempts)
    equal(retry.attempts, 5)
    equal(retry.untilTime, 1250)
    goalMod.clearFailure(rt, "campA:Ingot")
    equal(goalMod.recordFailure(rt, "campA:Ingot", diag, 1250).attempts, 1)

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

test("v0.5 Goal Console UI enforces zero overlap, pooling, and IME protection", function()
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
        palPlanNote = "帕鲁调度：已匹配最佳手工作业帕鲁",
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
    panel.show(ctx, { lang = "zh-CN", content = consoleView })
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
    panel.show(ctx, { lang = "zh-CN", content = consoleView })
    equal(h.counts.clearChildren, 0)
    equal(h.counts.staticConstruct, 0)
    equal(h.counts.staticFind, 0)

    -- 3. Focus & IME protection in goal_console for both searchBox and targetBox
    assert(panel.focusSearch(ctx))
    equal(panel.isTextFocused(ctx), true)
    equal(panel.focusedInput(ctx), "search")
    searchBox._text = "正在输入精炼"
    consoleView.forceSearchText = false
    panel.show(ctx, { lang = "zh-CN", content = consoleView })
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
    panel.show(ctx, { lang = "zh-CN", content = consoleView })
    equal(searchBox._text, "")

    assert(panel.focusTarget(ctx))
    equal(panel.focusedInput(ctx), "target")
    targetBox._text = "250"
    consoleView.forceTargetText = false
    panel.show(ctx, { lang = "zh-CN", content = consoleView })
    equal(targetBox._text, "250")
    consoleView.targetDraft = "150"
    consoleView.forceTargetText = true
    panel.show(ctx, { lang = "zh-CN", content = consoleView })
    equal(targetBox._text, "150")
    assert(panel.clearTextFocus(ctx))
    equal(panel.isTextFocused(ctx), false)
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

test("v0.5.0-rc.2 inferSuitabilityFromMaster and game.assignWorker/unassignWorker RPC guards", function()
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

            panel.show(ctx, { lang = lang, content = consoleView })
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

test("v0.6.0-rc.1 uncapped batching (unlimitedBatch), 99/100 non-stalling hysteresis, and per-goal goalDiagnostics persistence", function()
    local goalMod = require("industrial_goal")

    -- 1. Goal for 500 items submits full available batch > 20 when unlimitedBatch = true (ignoring adaptiveBatches cap)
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
    assert(diagRuntime.goalDiagnostics["*:ItemB"] ~= nil, "ready goal diagnostic must record ready phase")
    equal(diagRuntime.goalDiagnostics["*:ItemB"].code, "ready")
    equal(diagRuntime.goalDiagnostics["*:ItemB"].phase, "ready")
    equal(diagRuntime.goalDiagnostics["*:ItemB"].item, "ItemB")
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

test("Goal Console shows production status and keeps candidates selectable without overlap or widget rebuilds", function()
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
          itemId = product, itemLabel = "精炼金属锭", current = 40, target = 200, pending = 10, enabled = true, state = "running",
          productionStatus = "producing" },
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
            selectedStatus = "prerequisite",
            selectedPending = 0,
            candidates = {
                { id = product, label = en and "Refined Ingot" or "精炼金属锭", stock = 40, status = "prerequisite" },
                { id = ingot, label = en and "Metal Ingot" or "金属锭", stock = 200, status = "ready" },
                { id = "ShortAlloy", label = en and "Alloy" or "合金", stock = 0, status = "materials" },
                { id = "LockedAlloy", label = en and "New Alloy" or "新合金", stock = 0, status = "blocked" },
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

        panel.show(ctx, { lang = lang, content = consoleView })

        local labels, interactives = {}, {}
        local redTextCount, redBorderCount = 0, 0
        local foundSelectedText, foundProducingText = false, false
        local foundExpeditionText = false
        local foundPals = {}
        local zoneCards = {}
        local palCards = {}
        local excCards = {}
        local goalRowCards = {}

        local expectedSelectedToken = en and "40 · Preparing" or "存40 · 前置生产中"
        local expectedProducingToken = en and "Producing" or "生产中"
        local candidateTokens = {
            [en and "Ready" or "材料充足"] = false,
            [en and "Need materials" or "待补充材料"] = false,
            [en and "Blocked" or "生产受阻"] = false,
        }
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
                if w._text:find(expectedSelectedToken, 1, true) then foundSelectedText = true end
                if w._text == expectedProducingToken then foundProducingText = true end
                if s.y >= 154 and s.y < 194 then
                    for token in pairs(candidateTokens) do
                        if w._text:find(token, 1, true) then candidateTokens[token] = true end
                    end
                end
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

        local foundReviewHit, foundAddRunHit, picked = false, false, {}
        for _, s in ipairs(interactives) do
            local w = s._widget
            if w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action == "reviewOrders" then foundReviewHit = true end
                if hit and hit.action == "goalAddAndStart" then foundAddRunHit = true end
                if hit and hit.action == "goalPickItem" then picked[hit.id] = true end
            end
        end
        assert(foundReviewHit, tag .. ": missing reviewOrders hit target")
        assert(foundAddRunHit, tag .. ": missing goalAddAndStart hit target")
        assert(foundSelectedText, tag .. ": missing selected status " .. expectedSelectedToken)
        assert(foundProducingText, tag .. ": missing goal status " .. expectedProducingToken)
        assert(picked.ShortAlloy, tag .. ": missing-material recipe must be clickable")
        assert(picked.LockedAlloy, tag .. ": blocked recipe must still allow a goal")
        for token, seen in pairs(candidateTokens) do
            assert(seen, tag .. ": missing candidate status " .. token)
        end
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
    panel.show(ctx, { lang = "zh-CN", content = view1 })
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

    -- 2. Open Exception Trace Modal: ONLY retryException + closeExceptionDetail, background clicks isolated, 0 ClearChildren
    view1.selectedException = excObj
    panel.show(ctx, { lang = "zh-CN", content = view1 })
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
    equal(modalActions.openAdvisorFromException, nil)
    equal(modalActions.viewReview, nil)
    equal(modalActions.goalAddAndStart, nil) -- background buttons MUST NOT fire while trace modal is open!
    equal(panel.focusedInput(ctx), nil) -- underlying text inputs isolated while trace modal is open!
    equal(h.counts.clearChildren, 0)
    panel.close(ctx)
end)

test("Automatic expeditions require an external shortage and confirmation of the exact native mission", function()
    local wfOpt = require("industrial_workforce_opt")
    local missions = {
        targetMissionId = "Grass",
        missions = {
            { id = "Grass", enabled = true, rewardList = { "Wood" } },
            { id = "Mine", enabled = true, rewardList = { "Ore" } },
        },
    }
    local opts = { externalOnly = true }
    equal(wfOpt.selectExpeditionMission(missions, {}, {}, opts), nil)
    equal(wfOpt.selectExpeditionMission(missions, { Wood = 100 }, { Wood = true }, opts), nil)
    equal(wfOpt.selectExpeditionMission(missions, { Stone = 1 }, {}, opts), nil)
    equal(wfOpt.selectExpeditionMission(missions, { Wood = 100, Ore = 1 }, { Wood = true }, opts).missionId, "Mine")
    equal(wfOpt.selectExpeditionMission(missions, {}, {}, { allowFallback = true }).missionId, "Grass")

    local function valid() return true end
    local function name(value) return { ToString = function() return value end } end
    local prevFName = FName
    FName = name
    local ok, err = pcall(function()
        local selected, teams, launches = 0, 0, 0
        local ctx = { pc = { IsValid = valid, HasAuthority = valid }, playerState = { IsValid = valid } }
        local model = { IsValid = valid, State = 1, TargetMissionId = name("Grass") }
        local expedition = { state = 1, model = model, targetMissionId = "Grass" }
        local request = { autoExpedition = true, missionId = "Mine", requireMissionMatch = true }
        equal(game.startExpedition(ctx, expedition, request), false)

        local ui = {
            IsValid = valid,
            RequestSelectMission = function() selected = selected + 1 end,
            RequestSelectAuto = function() teams = teams + 1 end,
            RequestStartMission = function() launches = launches + 1; model.State = 2 end,
        }
        expedition.uiModel = ui
        equal(game.startExpedition(ctx, expedition, request), false)
        equal(selected, 1)
        equal(teams, 0)
        equal(launches, 0)
        model.TargetMissionId = name("Mine")
        equal(game.startExpedition(ctx, expedition, request), true)
        equal(teams, 1)
        equal(launches, 1)
    end)
    FName = prevFName
    if not ok then error(err, 0) end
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
        panel.show(pctx, { lang = "zh-CN", content = view })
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

test("v0.7.0 UE4SS readRecipeCatalog resilience: RemoteUnrealParam wrappers, invalid rows, bResult=false, and caching", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local oldTime, now = os.time, os.time()
    os.time = function() return now end
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function wrapParam(val)
        return { get = function() return val end }
    end
    FName = function(value) return { ToString = function() return value end } end

    local camp, guild, stationId = guid(81), guid(82), guid(83)
    local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }
    local station = {
        IsValid = valid,
        GetBaseCampIdBelongTo = function() return camp end,
        GetInstanceId = function() return stationId end,
        GetModelInstanceId = function() return stationId end,
        RecipeIds = { FName("r_built"), FName("r_locked") },
        GetCurrentRecipeId = function() return FName("None") end,
        GetRemainCreateNum = function() return 0 end,
        GetProductSlot = function() return nil end,
    }
    local unlocked = { r_built = true, r_unbuilt = true, r_locked = false }
    local getRowNamesCalls = 0
    local access = {
        IsValid = valid,
        GetRowNames = function()
            getRowNamesCalls = getRowNamesCalls + 1
            return {
                wrapParam(FName("r_built")),
                wrapParam(FName("r_locked")),
                wrapParam("r_unbuilt"),
                wrapParam("r_temporarily_unreadable"),
                wrapParam(FName("r_bresult_false")),
                wrapParam(FName("r_zero_count")),
                wrapParam(FName("r_none_output")),
                wrapParam(FName("r_missing_material")),
                wrapParam(FName("r_nil_row")),
                wrapParam(FName("None")),
                wrapParam(""),
                { get = function() error("simulated RemoteUnrealParam get failure") end },
            }
        end,
        BP_FindRow = function(_, fname, outResult)
            local id = fname:ToString()
            if id == "r_bresult_false" then
                if outResult then outResult.bResult = false end
                return { Product_Id = FName("GhostItem"), Product_Count = 1, Material1_Id = FName(ore), Material1_Count = 1 }
            elseif id == "r_nil_row" then
                if outResult then outResult.bResult = false end
                return nil
            elseif id == "r_zero_count" then
                if outResult then outResult.bResult = true end
                return { Product_Id = FName("ZeroCountOut"), Product_Count = 0 }
            elseif id == "r_none_output" then
                if outResult then outResult.bResult = true end
                return { Product_Id = FName("None"), Product_Count = 2 }
            elseif id == "r_missing_material" then
                if outResult then outResult.bResult = true end
                return { Product_Id = FName("MissingMaterialOut"), Product_Count = 1,
                    Material1_Id = FName("None"), Material1_Count = 2 }
            elseif id == "r_built" then
                if outResult then outResult.bResult = true end
                return { Product_Id = FName("BuiltOut"), Product_Count = 1, Material1_Id = FName(ore), Material1_Count = 2 }
            elseif id == "r_locked" then
                if outResult then outResult.bResult = true end
                return { Product_Id = FName("LockedOut"), Product_Count = 2, Material1_Id = FName(ore), Material1_Count = 4 }
            elseif id == "r_unbuilt" then
                if outResult then outResult.bResult = true end
                return { Product_Id = FName("UnbuiltOut"), Product_Count = 3, Material1_Id = FName(ingot), Material1_Count = 1 }
            elseif id == "r_temporarily_unreadable" then
                if getRowNamesCalls == 1 then error("simulated transient recipe row failure") end
                return { Product_Id = FName("RecoveredOut"), Product_Count = 1 }
            end
            if outResult then outResult.bResult = false end
            return nil
        end,
    }
    local technology = {
        IsValid = valid,
        IsUnlockCraftRecipe = function(_, fname) return unlocked[fname:ToString()] == true end,
        IsDeniedRecipe = function() return false end,
    }
    local context = {
        guild = game.guid(guild),
        playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return technology end },
        baseManager = { TryGetModel = function(_, _, result) result.OutModel = base; return true end },
        mapManager = { FindConcreteModel = function() return station end, FindModel = function() return base end },
    }
    FindAllOf = function(class) return class == "PalMapObjectConvertItemModel" and { station } or {} end
    StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end

    local okRun, errRun = pcall(function()
        local snap1 = game.snapshot(context)
        equal(getRowNamesCalls, 1)
        assert(snap1.recipeCatalogByOutput.BuiltOut ~= nil)
        equal(snap1.recipeCatalogByOutput.BuiltOut[1].id, "r_built")
        assert(snap1.recipeCatalogByOutput.LockedOut ~= nil)
        equal(snap1.recipeCatalogByOutput.LockedOut[1].count, 2)
        assert(snap1.recipeCatalogByOutput.UnbuiltOut ~= nil)
        equal(snap1.recipeCatalogByOutput.UnbuiltOut[1].materials[ingot], 1)
        -- Rejected rows must never pollute catalog or availability
        equal(snap1.recipeCatalogByOutput.GhostItem, nil)
        equal(snap1.recipeCatalogByOutput.ZeroCountOut, nil)
        equal(snap1.recipeCatalogByOutput.MissingMaterialOut, nil)
        equal(snap1.recipeCatalogByOutput.None, nil)
        equal(snap1.recipeAvailability.GhostItem, nil)
        equal(snap1.recipeAvailability.ZeroCountOut, nil)
        -- Availability flags match unlock + built facility state
        equal(snap1.recipeAvailability.BuiltOut.hasRecipe, true)
        equal(snap1.recipeAvailability.BuiltOut.unlocked, true)
        equal(snap1.recipeAvailability.BuiltOut.hasFacility, true)
        equal(snap1.recipeAvailability.LockedOut.hasRecipe, true)
        equal(snap1.recipeAvailability.LockedOut.unlocked, false)
        equal(snap1.recipeAvailability.LockedOut.hasFacility, false)
        equal(snap1.recipeAvailability.UnbuiltOut.hasRecipe, true)
        equal(snap1.recipeAvailability.UnbuiltOut.unlocked, true)
        equal(snap1.recipeAvailability.UnbuiltOut.hasFacility, false)

        -- Second snapshot reuses cached catalog (GetRowNames not called again) while reflecting fresh unlock state
        unlocked.r_locked = true
        local snap2 = game.snapshot(context)
        equal(getRowNamesCalls, 1)
        assert(snap2.recipeCatalogByOutput == snap1.recipeCatalogByOutput, "recipeCatalogByOutput should be cached across snapshots")
        equal(snap2.recipeAvailability.LockedOut.unlocked, true)
        equal(snap2.recipeAvailability.LockedOut.hasFacility, true)
        equal(snap2.recipeCatalogByOutput.RecoveredOut, nil)
        now = now + 60
        local snap3 = game.snapshot(context)
        equal(getRowNamesCalls, 2)
        equal(snap3.recipeCatalogByOutput.RecoveredOut[1].id, "r_temporarily_unreadable")
    end)

    game.resetCaches()
    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
    os.time = oldTime
    if not okRun then error(errRun, 0) end
end)

test("v0.7.0 Multi-goal ready/prerequisite/blocked diagnostics and non-blocking goalMod.evaluate", function()
    local goalMod = require("industrial_goal")
    local camp = { id = "camp1", name = "主工业基地", stock = { Wood = 100, Ore = 100 } }
    local furnace = {
        id = "st_furnace", camp = "camp1", idle = true, outputCount = 0,
        workSuitability = 1, recipes = { r_ingot = true },
    }
    local bench = {
        id = "st_bench", camp = "camp1", idle = true, outputCount = 0,
        workSuitability = 5, recipes = { r_blocked = true, r_ready = true, r_prereq = true },
    }
    local snap = {
        camps = { camp },
        campById = { camp1 = camp },
        stock = { Wood = 100, Ore = 100 },
        pending = {}, queued = {}, buffered = {}, inTransit = {},
        awaiting = {}, unknownPending = {},
        stations = { furnace, bench },
        stationIds = { st_furnace = furnace, st_bench = bench },
        gatherers = {},
        recipes = {
            r_blocked = { id = "r_blocked", output = "GoalBlocked", count = 1, materials = { UnobtainableMat = 2 } },
            r_ready = { id = "r_ready", output = "GoalReady", count = 1, materials = { Wood = 2 } },
            r_ingot = { id = "r_ingot", output = "Ingot", count = 1, materials = { Ore = 2 } },
            r_prereq = { id = "r_prereq", output = "GoalPrereq", count = 1, materials = { Ingot = 2 } },
        },
    }
    local goals = {
        { id = "*:GoalBlocked", campId = "*", itemId = "GoalBlocked", target = 10, enabled = true, hysteresisPct = 0 },
        { id = "*:GoalReady", campId = "*", itemId = "GoalReady", target = 10, enabled = true, hysteresisPct = 0 },
        { id = "*:GoalPrereq", campId = "*", itemId = "GoalPrereq", target = 10, enabled = true, hysteresisPct = 0 },
    }

    -- 1. GoalPrereq chosen first -> all three diagnostics accurately populated (blocked / ready / prerequisite)
    local runtime = goalMod.newRuntimeState()
    goalMod.evaluate(snap, goals, runtime)
    local action1 = planner.nextForGoals(snap, goals, nil, "camp1", {
        runtime = runtime,
        unlimitedBatch = true,
        priorityBonus = { GoalPrereq = 10, GoalReady = 5 },
        goalDiagnostics = runtime.goalDiagnostics,
    })
    assert(action1 ~= nil)
    equal(action1.kind, "produce")
    equal(action1.item, "Ingot")
    equal(action1.goalId, "*:GoalPrereq")

    equal(runtime.goalDiagnostics["*:GoalBlocked"].code, "material")
    equal(runtime.goalDiagnostics["*:GoalBlocked"].phase, nil)
    equal(runtime.goalDiagnostics["*:GoalBlocked"].item, "UnobtainableMat")
    equal(runtime.goalDiagnostics["*:GoalReady"].code, "ready")
    equal(runtime.goalDiagnostics["*:GoalReady"].phase, "ready")
    equal(runtime.goalDiagnostics["*:GoalReady"].item, "GoalReady")
    equal(runtime.goalDiagnostics["*:GoalPrereq"].code, "prerequisite")
    equal(runtime.goalDiagnostics["*:GoalPrereq"].phase, "prerequisite")
    equal(runtime.goalDiagnostics["*:GoalPrereq"].item, "Ingot")

    local eval1 = goalMod.evaluate(snap, goals, runtime)
    local byId1 = {}
    for _, r in ipairs(eval1.rows) do byId1[r.id] = r end
    equal(byId1["*:GoalBlocked"].state, "blocked")
    equal(byId1["*:GoalReady"].state, "running")
    equal(byId1["*:GoalPrereq"].state, "running")

    -- 2. While prerequisite Ingot is queued on furnace, GoalReady runs first and GoalPrereq reports queued prerequisite
    furnace.idle = false
    furnace.queueItem = "Ingot"
    furnace.queueCount = 20
    snap.awaiting.Ingot = "st_furnace"
    snap.queued.Ingot = 20
    snap.pending.Ingot = 20
    local action2 = planner.nextForGoals(snap, goals, nil, "camp1", {
        runtime = runtime,
        unlimitedBatch = true,
        priorityBonus = { GoalPrereq = 10, GoalReady = 5 },
        goalDiagnostics = runtime.goalDiagnostics,
    })
    assert(action2 ~= nil)
    equal(action2.kind, "produce")
    equal(action2.item, "GoalReady")
    equal(action2.goalId, "*:GoalReady")
    equal(runtime.goalDiagnostics["*:GoalBlocked"].code, "material")
    equal(runtime.goalDiagnostics["*:GoalReady"].code, "ready")
    equal(runtime.goalDiagnostics["*:GoalReady"].phase, "ready")
    equal(runtime.goalDiagnostics["*:GoalPrereq"].code, "queue")
    equal(runtime.goalDiagnostics["*:GoalPrereq"].phase, "prerequisite")
    equal(runtime.goalDiagnostics["*:GoalPrereq"].item, "Ingot")

    local eval2 = goalMod.evaluate(snap, goals, runtime)
    local byId2 = {}
    for _, r in ipairs(eval2.rows) do byId2[r.id] = r end
    equal(byId2["*:GoalBlocked"].state, "blocked")
    equal(byId2["*:GoalReady"].state, "running")
    equal(byId2["*:GoalPrereq"].state, "running")
end)

test("v0.7.0 Gatherer blocker precision (energy/path/access/station) vs healthy fallback gatherer", function()
    local goalMod = require("industrial_goal")
    local function makeSnap(gatherers)
        local camp = { id = "camp_oil", name = "原油基地", stock = {} }
        local bench = {
            id = "st_bench", camp = "camp_oil", idle = true, outputCount = 0,
            workSuitability = 5, recipes = { r_plastic = true },
        }
        return {
            camps = { camp },
            campById = { camp_oil = camp },
            stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
            awaiting = {}, unknownPending = {},
            stations = { bench },
            stationIds = { st_bench = bench },
            gatherers = gatherers,
            recipes = {
                r_plastic = { id = "r_plastic", output = "Plastic", count = 1, materials = { CrudeOil = 2 } },
            },
        }
    end
    local goals = { { id = "*:Plastic", campId = "*", itemId = "Plastic", target = 10, enabled = true, hysteresisPct = 0 } }

    -- 1. Crude Oil Extractor waiting for power -> energy blocker (NOT phase="materials")
    local rt1 = goalMod.newRuntimeState()
    local snapEnergy = makeSnap({
        { id = "oil_ext_1", camp = "camp_oil", productItem = "CrudeOil", isWorkable = true,
          energyRequired = true, energyWaiting = true, cannotApproach = false, workSuitability = 9 },
    })
    local act1, why1 = planner.nextForGoals(snapEnergy, goals, nil, "camp_oil", { runtime = rt1, goalDiagnostics = rt1.goalDiagnostics })
    equal(act1, nil)
    equal(why1.code, "energy")
    equal(why1.phase, nil)
    equal(why1.station, "oil_ext_1")
    equal(why1.suitability, 4)
    equal(goalMod.evaluate(snapEnergy, goals, rt1).rows[1].state, "blocked")

    -- 2. Gatherer with cannotApproach=true -> path blocker
    local rt2 = goalMod.newRuntimeState()
    local snapPath = makeSnap({
        { id = "oil_ext_1", camp = "camp_oil", productItem = "CrudeOil", isWorkable = true,
          energyRequired = true, energyWaiting = false, cannotApproach = true, workSuitability = 9 },
    })
    local act2, why2 = planner.nextForGoals(snapPath, goals, nil, "camp_oil", { runtime = rt2, goalDiagnostics = rt2.goalDiagnostics })
    equal(act2, nil)
    equal(why2.code, "path")
    equal(why2.phase, nil)
    equal(why2.station, "oil_ext_1")
    equal(goalMod.evaluate(snapPath, goals, rt2).rows[1].state, "blocked")

    -- 3. Manually disabled gatherer -> access blocker
    local rt3 = goalMod.newRuntimeState()
    local snapDis = makeSnap({
        { id = "oil_ext_1", camp = "camp_oil", productItem = "CrudeOil", isWorkable = true,
          energyRequired = true, energyWaiting = false, cannotApproach = false, workSuitability = 9 },
    })
    local act3, why3 = planner.nextForGoals(snapDis, goals, nil, "camp_oil", {
        runtime = rt3, goalDiagnostics = rt3.goalDiagnostics, disabledStations = { oil_ext_1 = true },
    })
    equal(act3, nil)
    equal(why3.code, "access")
    equal(why3.phase, nil)
    equal(why3.station, "oil_ext_1")
    equal(goalMod.evaluate(snapDis, goals, rt3).rows[1].state, "blocked")

    -- 4. Unworkable gatherer (isWorkable=false) -> station blocker
    local rt4 = goalMod.newRuntimeState()
    local snapUnwork = makeSnap({
        { id = "oil_ext_1", camp = "camp_oil", productItem = "CrudeOil", isWorkable = false,
          energyRequired = true, energyWaiting = false, cannotApproach = false, workSuitability = 9 },
    })
    local act4, why4 = planner.nextForGoals(snapUnwork, goals, nil, "camp_oil", { runtime = rt4, goalDiagnostics = rt4.goalDiagnostics })
    equal(act4, nil)
    equal(why4.code, "station")
    equal(why4.phase, nil)
    equal(why4.station, "oil_ext_1")
    equal(goalMod.evaluate(snapUnwork, goals, rt4).rows[1].state, "blocked")

    -- 5. Multiple broken gatherers prioritize higher-severity blocker (energy rank 1 > unworkable rank 4)
    local snapMultiBad = makeSnap({
        { id = "oil_ext_unwork", camp = "camp_oil", productItem = "CrudeOil", isWorkable = false, workSuitability = 9 },
        { id = "oil_ext_nopower", camp = "camp_oil", productItem = "CrudeOil", isWorkable = true,
          energyRequired = true, energyWaiting = true, workSuitability = 9 },
    })
    local act5, why5 = planner.nextForGoals(snapMultiBad, goals, nil, "camp_oil")
    equal(act5, nil)
    equal(why5.code, "energy")
    equal(why5.phase, nil)
    equal(why5.station, "oil_ext_nopower")

    -- 6. Adding a second healthy gatherer resolves cleanly to phase="materials" and non-blocking running state
    local rt6 = goalMod.newRuntimeState()
    local snapHealthy = makeSnap({
        { id = "oil_ext_1", camp = "camp_oil", productItem = "CrudeOil", isWorkable = true,
          energyRequired = true, energyWaiting = true, cannotApproach = false, workSuitability = 9 },
        { id = "oil_ext_healthy", camp = "camp_oil", productItem = "CrudeOil", isWorkable = true,
          energyRequired = true, energyWaiting = false, cannotApproach = false, workSuitability = 9 },
    })
    local act6, why6 = planner.nextForGoals(snapHealthy, goals, nil, "camp_oil", { runtime = rt6, goalDiagnostics = rt6.goalDiagnostics })
    equal(act6, nil)
    equal(why6.code, "material")
    equal(why6.phase, "materials")
    equal(why6.station, "oil_ext_healthy")
    equal(goalMod.evaluate(snapHealthy, goals, rt6).rows[1].state, "running")
end)

test("v0.7.0 E2E production workflow: direct order, multi-layer pit->furnace->bench, Pal suitability handoff & interruption recovery", function()
    local goalMod = require("industrial_goal")
    local wfOpt = require("industrial_workforce_opt")

    local campId = string.rep("1", 32)
    local furnaceId = string.rep("2", 32)
    local benchId = string.rep("3", 32)
    local storageKey = string.rep("9", 32)
    local campGuid = { A = 101, B = 0, C = 0, D = 0 }
    local pitWorkGuid = { A = 201, B = 0, C = 0, D = 0 }
    local furnaceWorkGuid = { A = 202, B = 0, C = 0, D = 0 }
    local benchWorkGuid = { A = 203, B = 0, C = 0, D = 0 }
    local function palId(n)
        return { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = n, B = 0, C = 0, D = 0 }, DebugName = "" }
    end

    local goalPath = temporaryPath()
    local journalPath = temporaryPath()
    os.remove(goalPath)
    os.remove(journalPath)

    local okRun, errRun = pcall(function()
        local camp = { id = campId, name = "全自动工厂", guid = campGuid, storageKey = storageKey, stock = { DirectMat = 20 } }
        local copperPit = {
            id = "pit_copper", camp = campId, campGuid = campGuid, masterId = "CopperPit",
            productItem = "CopperOre", isWorkable = true, workState = 1,
            workId = "w_pit", workGuid = pitWorkGuid, assignableFixedType = 0,
            assignedWorkers = 0, fixedWorkers = 0, maxWorkers = 2, workSuitability = 8,
            energyWaiting = false, cannotApproach = false, assignedPalIds = {},
        }
        local furnace = {
            id = furnaceId, camp = campId, campGuid = campGuid, masterId = "BlastFurnace",
            idle = true, queueCount = 0, outputCount = 0, workState = 1,
            workId = "w_furnace", workGuid = furnaceWorkGuid, assignableFixedType = 0,
            assignedWorkers = 0, fixedWorkers = 0, maxWorkers = 2, workSuitability = 1,
            energyWaiting = false, cannotApproach = false, assignedPalIds = {},
            recipes = { r_ingot = true },
        }
        local bench = {
            id = benchId, camp = campId, campGuid = campGuid, masterId = "Workbench",
            idle = true, queueCount = 0, outputCount = 0, workState = 1,
            workId = "w_bench", workGuid = benchWorkGuid, assignableFixedType = 0,
            assignedWorkers = 0, fixedWorkers = 0, maxWorkers = 2, workSuitability = 5,
            energyWaiting = false, cannotApproach = false, assignedPalIds = {},
            recipes = { r_direct = true, r_circuit = true },
        }
        local snap = {
            camps = { camp },
            campById = { [campId] = camp },
            stock = { DirectMat = 20 },
            pending = {}, queued = {}, buffered = {}, inTransit = {},
            awaiting = {}, unknownPending = {},
            stations = { furnace, bench },
            stationIds = { [furnaceId] = furnace, [benchId] = bench },
            gatherers = { copperPit },
            recipes = {
                r_direct = { id = "r_direct", output = "DirectItem", count = 1, materials = { DirectMat = 2 } },
                r_ingot = { id = "r_ingot", output = "Ingot", count = 1, materials = { CopperOre = 2 } },
                r_circuit = { id = "r_circuit", output = "CircuitBoard", count = 1, materials = { Ingot = 2 } },
            },
        }
        local wf = {
            readable = true,
            camps = {
                [campId] = {
                    { instKey = "p_miner", name = "碎岩龟", palIdTable = palId(1), isFixed = false,
                      suitabilities = { [8] = 4 }, craftSpeeds = { [8] = 160 }, sanity = 95, stomachRate = 0.9 },
                    { instKey = "p_smelter", name = "腾炎龙", palIdTable = palId(2), isFixed = false,
                      suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 200 }, sanity = 95, stomachRate = 0.9 },
                    { instKey = "p_crafter", name = "阿努比斯", palIdTable = palId(3), isFixed = false,
                      suitabilities = { [5] = 4 }, craftSpeeds = { [5] = 220 }, sanity = 95, stomachRate = 0.9 },
                },
            },
        }

        -- Sub-flow 1: Materials sufficient -> direct native order for final product
        local directGoals = { { id = "*:DirectItem", campId = "*", itemId = "DirectItem", target = 5, enabled = true, hysteresisPct = 0 } }
        local directAct = planner.nextForGoals(snap, directGoals, nil, campId, { unlimitedBatch = true })
        assert(directAct ~= nil)
        equal(directAct.kind, "produce")
        equal(directAct.item, "DirectItem")
        equal(directAct.station.id, benchId)
        equal(directAct.batches, 5)

        -- Sub-flow 2: Multi-layer chain (CopperOre -> Ingot -> CircuitBoard) with Pal matching & interruption recovery
        local goalList = {}
        assert(goalMod.upsert(goalList, "*", "CircuitBoard", 4, { enabled = true, hysteresisPct = 0 }))
        assert(goalMod.write(goalPath, goalList))

        local runtime = goalMod.newRuntimeState()
        local optState = {}
        local managed = {}

        -- Stage 1: Ore missing -> planner waits for gathering pit & workforceOpt assigns Mining Pal
        local act1, why1 = planner.nextForGoals(snap, goalList, nil, campId, {
            runtime = runtime, unlimitedBatch = true, goalDiagnostics = runtime.goalDiagnostics,
        })
        equal(act1, nil)
        equal(why1.code, "material")
        equal(why1.phase, "materials")
        equal(why1.item, "CopperOre")

        local missing1 = planner.collectMissingMaterials(snap, goalList)
        equal(missing1.CopperOre, 16)
        local dp1 = wfOpt.dispatchPlan(snap, wf, managed, optState, {
            now = 1000, missingMaterials = missing1, requirePalIdTable = true,
        })
        equal(#dp1.unassigns, 0)
        equal(#dp1.assigns, 1)
        equal(dp1.assigns[1].kind, "gather")
        equal(dp1.assigns[1].instKey, "p_miner")
        equal(dp1.assigns[1].suit, 8)
        equal(dp1.assigns[1].stationId, "pit_copper")
        managed.p_miner = {
            kind = "gather", productItem = "CopperOre", instKey = "p_miner", campKey = campId, campGuid = campGuid,
            stationId = "pit_copper", workId = "w_pit", workGuid = pitWorkGuid,
            palIdTable = palId(1), suit = 8, assignedAt = 1000,
        }
        copperPit.assignedWorkers = 1
        copperPit.assignedPalIds = { p_miner = true }

        -- Stage 2: Ore arrives -> Furnace smelts Ingot, Mining Pal unassigned, Kindling Pal assigned
        camp.stock.CopperOre, snap.stock.CopperOre = 16, 16
        local missing2 = planner.collectMissingMaterials(snap, goalList)
        equal(missing2.CopperOre, nil)

        local act2 = planner.nextForGoals(snap, goalList, nil, campId, {
            runtime = runtime, unlimitedBatch = true, goalDiagnostics = runtime.goalDiagnostics,
        })
        assert(act2 ~= nil)
        equal(act2.kind, "produce")
        equal(act2.item, "Ingot")
        equal(act2.station.id, furnaceId)
        equal(act2.batches, 8)
        equal(runtime.goalDiagnostics["*:CircuitBoard"].phase, "prerequisite")

        -- Persist Ingot native order to journal before execution, then simulate engine accepting queue
        local orders = {
            Ingot = {
                kind = "P", item = "Ingot", first = furnaceId, second = campId,
                count = 8, baseline = 0, seen = false, recipe = "r_ingot",
                missingSince = 1010, storageKey = storageKey, manual = false,
            },
        }
        assert(journal.write(journalPath, orders))
        camp.stock.CopperOre, snap.stock.CopperOre = 0, 0
        furnace.idle, furnace.activeRecipe, furnace.queueItem, furnace.queueCount = false, "r_ingot", "Ingot", 8
        snap.awaiting.Ingot, snap.queued.Ingot, snap.pending.Ingot = furnaceId, 8, 8

        local obsSeen, missSeen = journal.observe(orders.Ingot, snap, 1012)
        equal(obsSeen, "seen")
        equal(missSeen, 0)
        orders.Ingot.seen = true
        assert(journal.write(journalPath, orders))

        local dp2 = wfOpt.dispatchPlan(snap, wf, managed, optState, {
            now = 1015, missingMaterials = missing2, requirePalIdTable = true,
        })
        equal(#dp2.unassigns, 1)
        equal(dp2.unassigns[1].instKey, "p_miner")
        equal(dp2.unassigns[1].reason, "material_satisfied")
        equal(#dp2.assigns, 1)
        equal(dp2.assigns[1].instKey, "p_smelter")
        equal(dp2.assigns[1].stationId, furnaceId)
        equal(dp2.assigns[1].suit, 1)
        managed.p_miner = nil
        copperPit.assignedWorkers, copperPit.assignedPalIds = 0, {}
        managed.p_smelter = {
            instKey = "p_smelter", campKey = campId, campGuid = campGuid,
            stationId = furnaceId, workId = "w_furnace", workGuid = furnaceWorkGuid,
            palIdTable = palId(2), suit = 1, assignedAt = 1015,
        }
        furnace.assignedWorkers = 1
        furnace.assignedPalIds = { p_smelter = true }

        -- Stage 3: Interruption mid-production -> reload goals + journal from disk, verify NO duplicate Ingot order!
        local reloadedGoals, goalReadErr = goalMod.read(goalPath)
        equal(goalReadErr, nil)
        equal(#reloadedGoals, 1)
        equal(reloadedGoals[1].itemId, "CircuitBoard")
        local reloadedOrders, journalReadErr = journal.read(journalPath)
        equal(journalReadErr, nil)
        assert(reloadedOrders.Ingot ~= nil)
        equal(reloadedOrders.Ingot.seen, true)
        equal(reloadedOrders.Ingot.count, 8)

        local obsWait, missWait = journal.observe(reloadedOrders.Ingot, snap, 1025)
        equal(obsWait, "waiting")
        equal(missWait, 0)
        snap.awaiting = { Ingot = reloadedOrders.Ingot.first }
        snap.queued = { Ingot = furnace.queueCount }
        snap.pending = { Ingot = furnace.queueCount + missWait }

        local reloadedRuntime = goalMod.newRuntimeState()
        local dupAct, dupWhy = planner.nextForGoals(snap, reloadedGoals, nil, campId, {
            runtime = reloadedRuntime, unlimitedBatch = true, goalDiagnostics = reloadedRuntime.goalDiagnostics,
        })
        equal(dupAct, nil)
        equal(dupWhy.code, "queue")
        equal(dupWhy.phase, "prerequisite")
        equal(dupWhy.item, "Ingot")
        equal(goalMod.evaluate(snap, reloadedGoals, reloadedRuntime).rows[1].state, "running")

        -- Stage 4: Ingot finishes & received -> Workbench crafts CircuitBoard, Kindling Pal unassigned, Handcraft Pal assigned
        furnace.idle, furnace.activeRecipe, furnace.queueItem, furnace.queueCount = true, nil, nil, 0
        camp.stock.Ingot, snap.stock.Ingot = 8, 8
        local obsIngotDone, missIngotDone = journal.observe(reloadedOrders.Ingot, snap, 1040)
        equal(obsIngotDone, "received")
        equal(missIngotDone, 0)
        reloadedOrders.Ingot = nil
        assert(journal.write(journalPath, reloadedOrders))
        snap.awaiting, snap.queued, snap.pending = {}, {}, {}

        local act4 = planner.nextForGoals(snap, reloadedGoals, nil, campId, {
            runtime = reloadedRuntime, unlimitedBatch = true, goalDiagnostics = reloadedRuntime.goalDiagnostics,
        })
        assert(act4 ~= nil)
        equal(act4.kind, "produce")
        equal(act4.item, "CircuitBoard")
        equal(act4.station.id, benchId)
        equal(act4.batches, 4)
        equal(reloadedRuntime.goalDiagnostics["*:CircuitBoard"].phase, "ready")

        reloadedOrders.CircuitBoard = {
            kind = "P", item = "CircuitBoard", first = benchId, second = campId,
            count = 4, baseline = 0, seen = true, recipe = "r_circuit",
            missingSince = 1041, storageKey = storageKey, manual = false,
        }
        assert(journal.write(journalPath, reloadedOrders))
        camp.stock.Ingot, snap.stock.Ingot = 0, 0
        bench.idle, bench.activeRecipe, bench.queueItem, bench.queueCount = false, "r_circuit", "CircuitBoard", 4
        snap.awaiting.CircuitBoard, snap.queued.CircuitBoard, snap.pending.CircuitBoard = benchId, 4, 4

        local dp4 = wfOpt.dispatchPlan(snap, wf, managed, optState, {
            now = 1045, missingMaterials = {}, requirePalIdTable = true,
        })
        equal(#dp4.unassigns, 1)
        equal(dp4.unassigns[1].instKey, "p_smelter")
        equal(dp4.unassigns[1].reason, "station_idle")
        equal(#dp4.assigns, 1)
        equal(dp4.assigns[1].instKey, "p_crafter")
        equal(dp4.assigns[1].stationId, benchId)
        equal(dp4.assigns[1].suit, 5)
        managed.p_smelter = nil
        furnace.assignedWorkers, furnace.assignedPalIds = 0, {}
        managed.p_crafter = {
            instKey = "p_crafter", campKey = campId, campGuid = campGuid,
            stationId = benchId, workId = "w_bench", workGuid = benchWorkGuid,
            palIdTable = palId(3), suit = 5, assignedAt = 1045,
        }
        bench.assignedWorkers = 1
        bench.assignedPalIds = { p_crafter = true }

        -- Stage 5: CircuitBoard finishes & received -> Handcraft Pal unassigned, Goal met!
        bench.idle, bench.activeRecipe, bench.queueItem, bench.queueCount = true, nil, nil, 0
        camp.stock.CircuitBoard, snap.stock.CircuitBoard = 4, 4
        local obsFinal, missFinal = journal.observe(reloadedOrders.CircuitBoard, snap, 1080)
        equal(obsFinal, "received")
        equal(missFinal, 0)
        reloadedOrders.CircuitBoard = nil
        assert(journal.write(journalPath, reloadedOrders))
        snap.awaiting, snap.queued, snap.pending = {}, {}, {}

        local dp5 = wfOpt.dispatchPlan(snap, wf, managed, optState, {
            now = 1085, missingMaterials = {}, requirePalIdTable = true,
        })
        equal(#dp5.unassigns, 1)
        equal(dp5.unassigns[1].instKey, "p_crafter")
        equal(dp5.unassigns[1].reason, "station_idle")
        equal(#dp5.assigns, 0)

        local finalEval = goalMod.evaluate(snap, reloadedGoals, reloadedRuntime)
        equal(finalEval.rows[1].state, "met")
        equal(reloadedRuntime.met["*:CircuitBoard"], true)
        local finalAct, finalWhy = planner.nextForGoals(snap, reloadedGoals, nil, campId, {
            runtime = reloadedRuntime, unlimitedBatch = true, goalDiagnostics = reloadedRuntime.goalDiagnostics,
        })
        equal(finalAct, nil)
        equal(finalWhy.code, "covered")
    end)

    os.remove(goalPath)
    os.remove(goalPath .. ".previous")
    os.remove(journalPath)
    os.remove(journalPath .. ".previous")
    if not okRun then error(errRun, 0) end
end)

test("v0.7.0 UI Goal Console: all 5 production statuses (zh-CN & en-US), clickable blocked chip, blocked reason, and 0 steady-state rebuilds", function()
    local panel = require("industrial_panel")
    local i18n = require("industrial_i18n")
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end

    local expectedByLang = {
        ["zh-CN"] = {
            statuses = { "材料充足", "待补充材料", "前置生产中", "生产中", "生产受阻" },
            reason = "缺少原料 · 六棱晶矿（无可用采集点）",
            campLabel = "工业总控基地",
            itemLabel = "六棱晶锭",
        },
        ["en-US"] = {
            statuses = { "Ready", "Need materials", "Preparing", "Producing", "Blocked" },
            reason = "Missing raw material: Hexolite Ore (no gatherer)",
            campLabel = "Main Factory",
            itemLabel = "Hexolite Ingot",
        },
    }

    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local exp = expectedByLang[lang]
        local h = newPanelHarness()
        local pawn = h.makePawn("GoalConsolePawn_" .. lang)
        local pc = h.makePC("GoalConsolePC_" .. lang, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }
        local snap = {
            camps = { { id = "c1", name = exp.campLabel, stock = {} } },
            campById = { c1 = { id = "c1", name = exp.campLabel, stock = {} } },
            stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
            unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
        }
        local rows = {
            { id = "*:ItemReady", itemId = "ItemReady", itemLabel = "ItemReady", campLabel = exp.campLabel,
              current = 5, target = 20, pending = 0, state = "running", productionStatus = "ready", enabled = true },
            { id = "*:ItemMat", itemId = "ItemMat", itemLabel = "ItemMat", campLabel = exp.campLabel,
              current = 2, target = 20, pending = 0, state = "running", productionStatus = "materials", enabled = true },
            { id = "*:ItemPre", itemId = "ItemPre", itemLabel = "ItemPre", campLabel = exp.campLabel,
              current = 0, target = 20, pending = 0, state = "running", productionStatus = "prerequisite", enabled = true },
            { id = "*:ItemProd", itemId = "ItemProd", itemLabel = "ItemProd", campLabel = exp.campLabel,
              current = 10, target = 20, pending = 10, state = "running", productionStatus = "producing", enabled = true },
            { id = "*:HexoliteIngot", itemId = "HexoliteIngot", itemLabel = exp.itemLabel, campLabel = exp.campLabel,
              current = 0, target = 20, pending = 0, state = "blocked", productionStatus = "blocked", enabled = true },
        }
        local view = dashboard.goalConsole(snap, rows, {
            lang = lang,
            automation = true,
            campId = "c1",
            campLabel = exp.campLabel,
            itemId = "HexoliteIngot",
            itemLabel = exp.itemLabel,
            selectedStock = 0,
            selectedPending = 0,
            selectedStatus = "blocked",
            selectedReason = exp.reason,
            candidates = {
                { id = "ItemReady", label = "ItemReady", stock = 5, status = "ready" },
                { id = "ItemMat", label = "ItemMat", stock = 2, status = "materials" },
                { id = "ItemPre", label = "ItemPre", stock = 0, status = "prerequisite" },
                { id = "HexoliteIngot", label = exp.itemLabel, stock = 0, status = "blocked" },
            },
            candPage = 1,
            candPages = 1,
            totalCandidates = 4,
            page = 1,
        })
        local payload = {
            lang = lang,
            content = view,
        }
        panel.show(ctx, payload)

        local labels, interactives = {}, {}
        local renderedTexts = {}
        local blockedChipHit = nil
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940,
                ("out of bounds in %s: %s"):format(lang, tostring(w._text)))
            if w._cls:find("TextBlock", 1, true) then
                for _, o in ipairs(labels) do
                    assert(not boxesOverlap(s, o),
                        ("label overlap in %s: %s / %s"):format(lang, tostring(w._text), tostring(o._widget._text)))
                end
                labels[#labels + 1] = s
                renderedTexts[#renderedTexts + 1] = tostring(w._text or "")
            elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                for _, o in ipairs(interactives) do
                    assert(not boxesOverlap(s, o), "interactive overlap in " .. lang)
                end
                interactives[#interactives + 1] = s
                if w._cls:find("Button", 1, true) then
                    w._pressed = true
                    local hit = panel.hitTest(ctx)
                    w._pressed = false
                    if hit and hit.action == "goalPickItem" and hit.id == "HexoliteIngot" then
                        blockedChipHit = hit
                    end
                end
            end
        end

        -- Verify all 5 i18n production statuses and the blocked reason are actually rendered
        local function hasText(needle)
            for _, t in ipairs(renderedTexts) do
                if t == needle or t:find(needle, 1, true) then return true end
            end
            return false
        end
        for idx, statusKey in ipairs({ "ready", "materials", "prerequisite", "producing", "blocked" }) do
            local expectedLabel = exp.statuses[idx]
            equal(i18n.t(lang, "goal_production_" .. statusKey), expectedLabel)
            assert(hasText(expectedLabel), ("missing status %s (%s) in %s"):format(statusKey, expectedLabel, lang))
        end
        assert(hasText(exp.reason), ("missing blocked selectedReason in %s"):format(lang))
        assert(blockedChipHit ~= nil, ("blocked candidate chip must remain clickable via goalPickItem in %s"):format(lang))

        -- Steady-state redraw: 0 ClearChildren, 0 widget rebuilds, 0 StaticFindObject
        h.resetCounts()
        panel.show(ctx, payload)
        equal(h.counts.clearChildren, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.staticFind, 0)
        panel.close(ctx)
    end
end)

test("v0.7.0-rc.2 Review fix #1: partial in-flight prerequisite keeps remaining raw deficit and Mining Pal assigned", function()
    local wfOpt = require("industrial_workforce_opt")
    local campId = string.rep("4", 32)
    local furnaceId = string.rep("5", 32)
    local benchId = string.rep("6", 32)
    local campGuid = { A = 301, B = 0, C = 0, D = 0 }
    local pitWorkGuid = { A = 302, B = 0, C = 0, D = 0 }
    local furnaceWorkGuid = { A = 303, B = 0, C = 0, D = 0 }
    local palId = { PlayerUId = { A = 0, B = 0, C = 0, D = 0 }, InstanceId = { A = 41, B = 0, C = 0, D = 0 }, DebugName = "" }

    local camp = { id = campId, name = "精炼厂", guid = campGuid, stock = {} }
    local copperPit = {
        id = "pit_copper", camp = campId, campGuid = campGuid, masterId = "CopperPit",
        productItem = "CopperOre", isWorkable = true, workState = 1,
        workId = "w_pit", workGuid = pitWorkGuid, assignableFixedType = 0,
        assignedWorkers = 1, fixedWorkers = 1, maxWorkers = 2, workSuitability = 8,
        energyWaiting = false, cannotApproach = false, assignedPalIds = { p_miner = true },
    }
    local furnace = {
        id = furnaceId, camp = campId, campGuid = campGuid, masterId = "BlastFurnace",
        idle = false, activeRecipe = "r_ingot", queueItem = "Ingot", queueCount = 2, outputCount = 0,
        workState = 1, workId = "w_furnace", workGuid = furnaceWorkGuid, assignableFixedType = 0,
        assignedWorkers = 0, fixedWorkers = 0, maxWorkers = 2, workSuitability = 1,
        energyWaiting = false, cannotApproach = false, assignedPalIds = {},
        recipes = { r_ingot = true },
    }
    local bench = {
        id = benchId, camp = campId, campGuid = campGuid, masterId = "Workbench",
        idle = true, queueCount = 0, outputCount = 0, workSuitability = 5,
        recipes = { r_circuit = true },
    }
    -- Goal: 4 CircuitBoard -> needs 8 Ingot. 2 Ingot are in-flight (awaiting + pending=2) -> 6 Ingot short -> 12 CopperOre short.
    local snap = {
        camps = { camp },
        campById = { [campId] = camp },
        stock = {},
        pending = { Ingot = 2 },
        queued = { Ingot = 2 },
        buffered = {},
        inTransit = {},
        awaiting = { Ingot = furnaceId },
        unknownPending = {},
        stations = { furnace, bench },
        stationIds = { [furnaceId] = furnace, [benchId] = bench },
        gatherers = { copperPit },
        recipes = {
            r_ingot = { id = "r_ingot", output = "Ingot", count = 1, materials = { CopperOre = 2 } },
            r_circuit = { id = "r_circuit", output = "CircuitBoard", count = 1, materials = { Ingot = 2 } },
        },
    }
    local goals = { { id = "*:CircuitBoard", campId = "*", itemId = "CircuitBoard", target = 4, enabled = true, hysteresisPct = 0 } }
    local missing = planner.collectMissingMaterials(snap, goals, { onlyCamp = campId })
    equal(missing.CopperOre, 12)

    -- workforceOpt must keep the Mining Pal assigned (NO material_satisfied unassign)
    local wf = {
        readable = true,
        camps = {
            [campId] = {
                { instKey = "p_miner", name = "碎岩龟", palIdTable = palId, isFixed = true,
                  suitabilities = { [8] = 4 }, craftSpeeds = { [8] = 160 }, sanity = 95, stomachRate = 0.9 },
            },
        },
    }
    local managed = {
        p_miner = {
            kind = "gather", productItem = "CopperOre", instKey = "p_miner", campKey = campId, campGuid = campGuid,
            stationId = "pit_copper", workId = "w_pit", workGuid = pitWorkGuid,
            palIdTable = palId, suit = 8, assignedAt = 1000,
        },
    }
    local dp = wfOpt.dispatchPlan(snap, wf, managed, {}, {
        now = 1010, missingMaterials = missing, requirePalIdTable = true,
    })
    equal(#dp.unassigns, 0)

    -- Once pending covers the full 8 Ingots, remaining deficit drops to 0 (nil)
    furnace.queueCount = 8
    snap.pending.Ingot, snap.queued.Ingot = 8, 8
    local missingCovered = planner.collectMissingMaterials(snap, goals, { onlyCamp = campId })
    equal(missingCovered.CopperOre, nil)

    -- Unknown native pending count still fails closed and aborts traversal
    furnace.queueCount = 2
    snap.pending.Ingot, snap.queued.Ingot = 2, 2
    snap.unknownPending.Ingot = true
    local missingUnknown = planner.collectMissingMaterials(snap, goals, { onlyCamp = campId })
    equal(missingUnknown.CopperOre, nil)
end)

test("v0.7.0-rc.2 Review fix #2: busy/remote ready recipe strictly beats ungatherable no-pit alternate in planner and missing-material forecast", function()
    local goalMod = require("industrial_goal")

    -- Case A: Direct goal has busy ready furnace (Ore=2 in stock) vs idle bench needing ungatherable RareDrop
    local campA = { id = "campA", name = "主基地", stock = { Ore = 2 } }
    local campB = { id = "campB", name = "分基地", stock = { Ore = 2 } }
    local busyFurnace = {
        id = "st_busy", camp = "campA", idle = false, queueItem = "OtherItem", queueCount = 3, outputCount = 0,
        workSuitability = 1, recipes = { r_ready = true },
    }
    local idleRareBench = {
        id = "st_rare", camp = "campA", idle = true, outputCount = 0,
        workSuitability = 5, recipes = { r_rare = true },
    }
    local snapDirect = {
        camps = { campA },
        campById = { campA = campA },
        stock = { Ore = 2 }, pending = {}, queued = {}, buffered = {}, inTransit = {},
        awaiting = {}, unknownPending = {},
        stations = { busyFurnace, idleRareBench },
        stationIds = { st_busy = busyFurnace, st_rare = idleRareBench },
        gatherers = {},
        recipes = {
            r_ready = { id = "r_ready", output = "Alloy", count = 1, materials = { Ore = 2 } },
            r_rare = { id = "r_rare", output = "Alloy", count = 1, materials = { RareDrop = 1 } },
        },
    }
    local goalsA = { { id = "*:Alloy", campId = "*", itemId = "Alloy", target = 1, enabled = true, hysteresisPct = 0 } }
    local rtA = goalMod.newRuntimeState()
    local actA, whyA = planner.nextForGoals(snapDirect, goalsA, nil, "campA", {
        runtime = rtA, goalDiagnostics = rtA.goalDiagnostics,
    })
    equal(actA, nil)
    equal(whyA.code, "queue")
    equal(whyA.station, "st_busy")
    equal(goalMod.evaluate(snapDirect, goalsA, rtA).rows[1].state, "running")
    local missA = planner.collectMissingMaterials(snapDirect, goalsA, { onlyCamp = "campA" })
    equal(missA.RareDrop, nil)
    equal(missA.Ore, nil)

    -- Case B: Prerequisite X has busy ready furnace vs idle ungatherable RareDrop alternate
    local benchMain = {
        id = "st_main", camp = "campA", idle = true, outputCount = 0,
        workSuitability = 5, recipes = { r_final = true },
    }
    local snapPrereq = {
        camps = { campA },
        campById = { campA = campA },
        stock = { Ore = 2 }, pending = {}, queued = {}, buffered = {}, inTransit = {},
        awaiting = {}, unknownPending = {},
        stations = { busyFurnace, idleRareBench, benchMain },
        stationIds = { st_busy = busyFurnace, st_rare = idleRareBench, st_main = benchMain },
        gatherers = {},
        recipes = {
            r_final = { id = "r_final", output = "FinalGadget", count = 1, materials = { Alloy = 1 } },
            r_ready = { id = "r_ready", output = "Alloy", count = 1, materials = { Ore = 2 } },
            r_rare = { id = "r_rare", output = "Alloy", count = 1, materials = { RareDrop = 1 } },
        },
    }
    local goalsB = { { id = "*:FinalGadget", campId = "*", itemId = "FinalGadget", target = 1, enabled = true, hysteresisPct = 0 } }
    local rtB = goalMod.newRuntimeState()
    local actB, whyB = planner.nextForGoals(snapPrereq, goalsB, nil, "campA", {
        runtime = rtB, goalDiagnostics = rtB.goalDiagnostics,
    })
    equal(actB, nil)
    equal(whyB.code, "queue")
    equal(whyB.phase, "prerequisite")
    equal(whyB.item, "Alloy")
    equal(goalMod.evaluate(snapPrereq, goalsB, rtB).rows[1].state, "running")
    local missB = planner.collectMissingMaterials(snapPrereq, goalsB, { onlyCamp = "campA" })
    equal(missB.RareDrop, nil)

    -- Case C: Remote ready station strictly beats local idle ungatherable RareDrop alternate
    local remoteReady = {
        id = "st_remote", camp = "campB", idle = true, outputCount = 0,
        workSuitability = 1, recipes = { r_ready = true },
    }
    local snapRemote = {
        camps = { campA, campB },
        campById = { campA = campA, campB = campB },
        stock = { Ore = 4 }, pending = {}, queued = {}, buffered = {}, inTransit = {},
        awaiting = {}, unknownPending = {},
        stations = { idleRareBench, remoteReady },
        stationIds = { st_rare = idleRareBench, st_remote = remoteReady },
        gatherers = {},
        recipes = {
            r_ready = { id = "r_ready", output = "Alloy", count = 1, materials = { Ore = 2 } },
            r_rare = { id = "r_rare", output = "Alloy", count = 1, materials = { RareDrop = 1 } },
        },
    }
    local actC, whyC = planner.nextForGoals(snapRemote, goalsA, nil, "campA")
    equal(actC, nil)
    equal(whyC.code, "access")
    equal(whyC.camp, "campB")
    local missC = planner.collectMissingMaterials(snapRemote, goalsA, { onlyCamp = "campA" })
    equal(missC.RareDrop, nil)
end)

test("v0.7.0-rc.2 Review fix #3: depth-2+ multi-hop alternate recipe preserves rigid sibling input via propagated route", function()
    local state = chain()
    local camp, bench = state.campById.c, state.stations[2]
    camp.stock[ore], state.stock[ore] = 1, 1
    camp.stock.Wood, state.stock.Wood = 1, 1
    bench.recipes = { makeProduct = true, makeA = true, fromOre = true, fromWood = true }
    state.stations = { bench }
    state.stationIds = { [bench.id] = bench }
    state.recipes = {
        makeProduct = { id = "makeProduct", output = product, count = 1, materials = { A = 1, [ore] = 1 } },
        makeA = { id = "makeA", output = "A", count = 1, materials = { B = 1 } },
        fromOre = { id = "fromOre", output = "B", count = 1, materials = { [ore] = 1 } },
        fromWood = { id = "fromWood", output = "B", count = 1, materials = { Wood = 1 } },
    }
    local goals = { { itemId = product, target = 1 } }

    -- Step 1: Must pick fromWood at depth 3 so Ore=1 remains intact for Product
    local act1 = assert(planner.nextForGoals(state, goals, nil, camp.id))
    equal(act1.kind, "produce")
    equal(act1.item, "B")
    equal(act1.recipe.id, "fromWood")
    equal(planner.collectMissingMaterials(state, goals, { onlyCamp = camp.id })[ore], nil)
    equal(planner.collectMissingMaterials(state, goals, { onlyCamp = camp.id }).Wood, nil)

    -- Step 2: B crafted from Wood -> A crafted from B -> Product crafted from A + preserved Ore
    camp.stock.Wood, state.stock.Wood = 0, 0
    camp.stock.B, state.stock.B = 1, 1
    local act2 = assert(planner.nextForGoals(state, goals, nil, camp.id))
    equal(act2.recipe.id, "makeA")

    camp.stock.B, state.stock.B = 0, 0
    camp.stock.A, state.stock.A = 1, 1
    local act3 = assert(planner.nextForGoals(state, goals, nil, camp.id))
    equal(act3.recipe.id, "makeProduct")
end)

test("v0.7.0-rc.2 Review fix #4: collectMissingMaterials prefers local station over earlier-sorted remote station sharing recipe.id", function()
    local campLocal = { id = "camp_local", name = "本地基地", stock = {} }
    local campRemote = { id = "camp_remote", name = "异地基地", stock = {} }
    -- st_1_remote sorts BEFORE st_2_local and shares recipe id "a_shared".
    -- Without local/remote key separation, st_1_remote hides st_2_local and causes b_alt (Coal) to beat a_shared (Wood).
    local stRemote = {
        id = "st_1_remote", camp = "camp_remote", idle = true, outputCount = 0,
        workSuitability = 5, recipes = { a_shared = true },
    }
    local stLocalShared = {
        id = "st_2_local", camp = "camp_local", idle = true, outputCount = 0,
        workSuitability = 5, recipes = { a_shared = true },
    }
    local stLocalAlt = {
        id = "st_3_local", camp = "camp_local", idle = true, outputCount = 0,
        workSuitability = 5, recipes = { b_alt = true },
    }
    local snap = {
        camps = { campLocal, campRemote },
        campById = { camp_local = campLocal, camp_remote = campRemote },
        stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
        awaiting = {}, unknownPending = {},
        stations = { stRemote, stLocalShared, stLocalAlt },
        stationIds = { st_1_remote = stRemote, st_2_local = stLocalShared, st_3_local = stLocalAlt },
        gatherers = {
            { id = "pit_wood", camp = "camp_local", productItem = "Wood", isWorkable = true, workSuitability = 7 },
            { id = "pit_coal", camp = "camp_local", productItem = "Coal", isWorkable = true, workSuitability = 8 },
        },
        recipes = {
            a_shared = { id = "a_shared", output = "Carbon", count = 1, materials = { Wood = 2 } },
            b_alt = { id = "b_alt", output = "Carbon", count = 1, materials = { Coal = 2 } },
        },
    }
    local goals = { { id = "*:Carbon", campId = "*", itemId = "Carbon", target = 3, enabled = true, hysteresisPct = 0 } }
    local missing = planner.collectMissingMaterials(snap, goals, { onlyCamp = "camp_local" })
    equal(missing.Wood, 6)
    equal(missing.Coal, nil)
end)

test("v0.7.0-rc.2 Review fix #5: journal latches seen on buffered output and invalidateRecipeEligibility resets catalog retry timer", function()
    -- 1. Fast async craft already moved to output buffer before first observe tick -> latches seen and never false-timeouts as uncertain
    local record = {
        kind = "P", item = product, first = idA, second = idB, count = 4, baseline = 10,
        seen = false, recipe = "craft", storageKey = idA, manual = false,
    }
    local station = {
        camp = idB, idle = false, activeRecipe = nil, queueItem = nil, queueCount = 0,
        outputItem = product, outputCount = 4,
    }
    local state = {
        stationIds = { [idA] = station },
        campById = { [idB] = { stock = { [product] = 10 }, storageKey = idA } },
        stock = { [product] = 10 },
    }
    local status1, missing1 = journal.observe(record, state, 100)
    equal(status1, "seen")
    equal(missing1, 0)
    record.seen = true

    -- After output is hauled into storage, station becomes idle and stock rises by 4 -> cleanly "received"
    station.outputItem, station.outputCount, station.idle = nil, 0, true
    state.campById[idB].stock[product] = 14
    local status2, missing2 = journal.observe(record, state, 250)
    equal(status2, "received")
    equal(missing2, 0)

    -- 2. invalidateRecipeEligibility resets recipeCatalogRetryAt so failed cold-start catalog read retries immediately
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local oldTime, now = os.time, os.time()
    os.time = function() return now end
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    FName = function(value) return { ToString = function() return value end } end
    local camp, guild = guid(91), guid(92)
    local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }
    local rowCalls = 0
    local access = {
        IsValid = valid,
        GetRowNames = function()
            rowCalls = rowCalls + 1
            if rowCalls == 1 then error("cold-start catalog not ready") end
            return { FName("r_late") }
        end,
        BP_FindRow = function(_, fname, outResult)
            if fname:ToString() == "r_late" then
                if outResult then outResult.bResult = true end
                return { Product_Id = FName("LateItem"), Product_Count = 1 }
            end
            if outResult then outResult.bResult = false end
            return nil
        end,
    }
    local technology = {
        IsValid = valid,
        IsUnlockCraftRecipe = function() return true end,
        IsDeniedRecipe = function() return false end,
    }
    local context = {
        guild = game.guid(guild),
        playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return technology end },
        baseManager = { TryGetModel = function(_, _, result) result.OutModel = base; return true end },
        mapManager = { FindConcreteModel = function() return nil end, FindModel = function() return base end },
    }
    FindAllOf = function() return {} end
    StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end

    local okRun, errRun = pcall(function()
        local snap1 = game.snapshot(context)
        equal(rowCalls, 1)
        equal(snap1.recipeCatalogByOutput, nil)

        -- Within 60s retry window, snapshot does not spam GetRowNames
        now = now + 5
        local snap2 = game.snapshot(context)
        equal(rowCalls, 1)
        equal(snap2.recipeCatalogByOutput, nil)

        -- Manual Re-plan & Retry calls invalidateRecipeEligibility -> retries immediately without waiting 60s
        game.invalidateRecipeEligibility()
        local snap3 = game.snapshot(context)
        equal(rowCalls, 2)
        assert(snap3.recipeCatalogByOutput and snap3.recipeCatalogByOutput.LateItem ~= nil)
    end)

    os.time = oldTime
    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
    game.resetCaches()
    if not okRun then error(errRun, 0) end
end)

test("Batch goal persistence (8-column + legacy 5/7-column + fail-closed 6-column) and one-shot evaluation semantics", function()
    local goalMod = require("industrial_goal")
    local path = temporaryPath()
    os.remove(path)
    os.remove(path .. ".previous")

    local okRun, errRun = pcall(function()
        local goals = {}
        assert(goalMod.upsert(goals, "*", "Ingot", 313, { enabled = true, hysteresisPct = 10, baseStock = 303, batchCount = 10 }))
        assert(goalMod.upsert(goals, "*", "CopperOre", 100, { enabled = true, hysteresisPct = 10 }))
        assert(goalMod.write(path, goals))

        -- Verify persisted file has header + 5-column legacy row + 8-column batch row
        local fh = assert(io.open(path, "rb"))
        local content = fh:read("*a")
        fh:close()
        local lines = {}
        for line in content:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
        equal(lines[1], "PalIndustrialGoals\t1")
        equal(#lines, 3)
        local saw5, saw8 = false, false
        for i = 2, #lines do
            local cols = 1
            for _ in lines[i]:gmatch("\t") do cols = cols + 1 end
            if cols == 5 then saw5 = true end
            if cols == 8 then saw8 = true end
        end
        equal(saw5, true)
        equal(saw8, true)

        -- Round-trip read preserves both 8-column batch goal and 5-column legacy goal
        local loaded, readErr = goalMod.read(path)
        equal(readErr, nil)
        equal(#loaded, 2)
        local byItem = {}
        for _, g in ipairs(loaded) do byItem[g.itemId] = g end
        equal(byItem.Ingot.target, 313)
        equal(byItem.Ingot.baseStock, 303)
        equal(byItem.Ingot.batchCount, 10)
        equal(byItem.Ingot.completed, false)
        equal(byItem.Ingot.hysteresisPct, 10)
        equal(byItem.CopperOre.target, 100)
        equal(byItem.CopperOre.baseStock, nil)
        equal(byItem.CopperOre.batchCount, nil)
        equal(byItem.CopperOre.completed, nil)
        equal(byItem.CopperOre.hysteresisPct, 10)

        -- Evaluate progress clamping, one-shot completion, and NO hysteresis auto-resume for batch goals
        -- while legacy 5-column goals still hysteresis-resume when stock drops below threshold
        local rt = goalMod.newRuntimeState()
        local function makeSnap(ingotStock, oreStock)
            return {
                camps = { { id = "c1", name = "Main", stock = { Ingot = ingotStock, CopperOre = oreStock } } },
                campById = { c1 = { id = "c1", name = "Main", stock = { Ingot = ingotStock, CopperOre = oreStock } } },
                stock = { Ingot = ingotStock, CopperOre = oreStock },
                pending = {}, stations = {}, recipes = {},
            }
        end
        local function rowsByItem(evalRes)
            local m = {}
            for _, r in ipairs(evalRes.rows) do m[r.itemId] = r end
            return m
        end

        -- Below baseStock -> batchProduced clamps to 0, progress = 0
        local rLow = rowsByItem(goalMod.evaluate(makeSnap(290, 50), loaded, rt))
        equal(rLow.Ingot.isBatch, true)
        equal(rLow.Ingot.batchProduced, 0)
        equal(rLow.Ingot.progress, 0)
        equal(rLow.Ingot.state, "running")
        equal(rLow.Ingot.need, 23)

        -- Mid-batch: 307 - 303 = 4 / 10
        local rMid = rowsByItem(goalMod.evaluate(makeSnap(307, 100), loaded, rt))
        equal(rMid.Ingot.batchProduced, 4)
        equal(rMid.Ingot.progress, 0.4)
        equal(rMid.Ingot.state, "running")
        equal(rMid.Ingot.need, 6)
        equal(rMid.CopperOre.state, "met")
        equal(rMid.CopperOre.need, 0)

        -- Batch reaches target (313) -> one-shot met, need == 0, clamped at 10/10 even if stock exceeds target
        local evalMet = goalMod.evaluate(makeSnap(318, 100), loaded, rt)
        local rMet = rowsByItem(evalMet)
        equal(rMet.Ingot.batchProduced, 10)
        equal(rMet.Ingot.progress, 1)
        equal(rMet.Ingot.state, "met")
        equal(rMet.Ingot.need, 0)
        equal(rt.met["*:Ingot"], true)
        equal(#evalMet.activeGoals, 0)

        -- Stock later drops sharply for both goals:
        -- Batch goal MUST stay met (one-shot, no hysteresis auto-resume, need == 0)
        -- Legacy 5-column goal MUST hysteresis-resume at/below 100 - 10 = 90
        local evalDrop = goalMod.evaluate(makeSnap(100, 89), loaded, rt)
        local rDrop = rowsByItem(evalDrop)
        equal(rDrop.Ingot.state, "met")
        equal(rDrop.Ingot.need, 0)
        equal(rt.met["*:Ingot"], true)
        equal(rDrop.CopperOre.state, "running")
        equal(rDrop.CopperOre.need, 11)
        equal(rt.met["*:CopperOre"], false)
        equal(#evalDrop.activeGoals, 1)
        equal(evalDrop.activeGoals[1].itemId, "CopperOre")

        -- Fail-closed rejection on malformed 6-column row
        local badFile = assert(io.open(path, "wb"))
        assert(badFile:write("PalIndustrialGoals\t1\n*\tIngot\t313\t1\t0\t303\n"))
        badFile:close()
        local badLoaded, badErr = goalMod.read(path)
        equal(#badLoaded, 0)
        assert(type(badErr) == "string" and badErr ~= "", "malformed 6-column row must fail closed")

        -- Fail-closed rejection on 7-column row with invalid batchCount == 0
        local badBatchFile = assert(io.open(path, "wb"))
        assert(badBatchFile:write("PalIndustrialGoals\t1\n*\tIngot\t313\t1\t0\t303\t0\n"))
        badBatchFile:close()
        local badBatchLoaded, badBatchErr = goalMod.read(path)
        equal(#badBatchLoaded, 0)
        assert(type(badBatchErr) == "string" and badBatchErr ~= "", "7-column row with batchCount=0 must fail closed")
    end)

    os.remove(path)
    os.remove(path .. ".previous")
    if not okRun then error(errRun, 0) end
end)

test("Chinese Pal & Station localization (palLabel prefix strip, DB fallback, stationLabel, caching) and PalWorkBase foreign-camp scan safety", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local function valid() return true end
    local function asName(v) return { ToString = function() return v end } end
    local function guid(a, b, c, d) return { A = a, B = b or 0, C = c or 0, D = d or 0 } end
    local function remoteParam(v) return { get = function() return v end } end

    local okRun, errRun = pcall(function()
        FName = asName
        local displayCalls, dbCalls, mapObjCalls = 0, 0, 0
        local nickMap = {
            Anubis = "阿努比斯",
            FoxMage = "焰巫狐",
            ElecPanda = "暴电熊",
        }
        local dbMap = {
            DarkScorpion = "冥铠蝎",
            Umihebi_Fire = "腾炎龙",
        }
        local stationMap = {
            BlastFurnace = "电气炉",
            Workbench = "作业流水线工厂",
        }

        local uiUtil = {
            IsValid = valid,
            GetDisplayNickName = function(_, _, fname, _, out)
                displayCalls = displayCalls + 1
                local key = fname:ToString()
                if nickMap[key] then
                    out.OutNickName = asName(nickMap[key])
                elseif key == "BOSS_Anubis" then
                    -- Simulate raw prefixed ID returning itself unchanged -> triggers prefix strip
                    out.OutNickName = asName(key)
                elseif key == "PREDATOR_FoxMage" or key == "GYM_ElecPanda" then
                    -- Simulate raw prefixed ID returning empty -> triggers prefix strip
                    out.OutNickName = asName("")
                end
            end,
            GetMapObjectName = function(_, _, fname, out)
                mapObjCalls = mapObjCalls + 1
                local key = fname:ToString()
                if stationMap[key] then
                    out.outName = asName(stationMap[key])
                end
            end,
        }
        local dbParam = {
            IsValid = valid,
            GetLocalizedCharacterName = function(_, fname, out)
                dbCalls = dbCalls + 1
                local key = fname:ToString()
                if dbMap[key] then
                    out.OutText = asName(dbMap[key])
                end
            end,
        }
        local palUtil = {
            IsValid = valid,
            GetDatabaseCharacterParameter = function() return dbParam end,
        }
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalUIUtility" then return uiUtil end
            if path == "/Script/Pal.Default__PalUtility" then return palUtil end
            return nil
        end

        local ctx = { pc = { IsValid = valid } }

        -- 1. Direct GetDisplayNickName resolution + caching
        equal(game.palLabel(ctx, "Anubis"), "阿努比斯")
        local callsAfterAnubis = displayCalls
        equal(game.palLabel(ctx, "Anubis"), "阿努比斯")
        equal(displayCalls, callsAfterAnubis)

        -- 2. Prefix stripping: BOSS_, PREDATOR_, GYM_ when raw ID returns unchanged/empty
        equal(game.palLabel(ctx, "BOSS_Anubis"), "阿努比斯")
        equal(game.palLabel(ctx, "PREDATOR_FoxMage"), "焰巫狐")
        equal(game.palLabel(ctx, "GYM_ElecPanda"), "暴电熊")

        -- 3. Fallback to GetDatabaseCharacterParameter:GetLocalizedCharacterName (with prefix strip & caching)
        equal(game.palLabel(ctx, "BOSS_DarkScorpion"), "冥铠蝎")
        local dbCallsAfterScorp = dbCalls
        equal(game.palLabel(ctx, "BOSS_DarkScorpion"), "冥铠蝎")
        equal(dbCalls, dbCallsAfterScorp)
        equal(game.palLabel(ctx, "Umihebi_Fire"), "腾炎龙")

        -- 4. stationLabel via GetMapObjectName + caching
        equal(game.stationLabel(ctx, "BlastFurnace"), "电气炉")
        local mapCallsAfterFurnace = mapObjCalls
        equal(game.stationLabel(ctx, "BlastFurnace"), "电气炉")
        equal(mapObjCalls, mapCallsAfterFurnace)
        equal(game.stationLabel(ctx, "UnknownFacility"), "UnknownFacility")

        -- 5. resetCaches() clears both palLabelCache and stationLabelCache
        nickMap.Anubis = "阿努比斯(更新)"
        stationMap.BlastFurnace = "超级电气炉"
        game.resetCaches()
        equal(game.palLabel(ctx, "Anubis"), "阿努比斯(更新)")
        equal(game.stationLabel(ctx, "BlastFurnace"), "超级电气炉")

        -- 6. workforce.scanLiveWorkers: hasCustomNick true/false, skips foreign BaseCampIdBelongTo works
        --    without calling GetId(), and still never triggers GetDatabaseCharacterParameter trap
        local ownCampGuid = guid(71, 0, 0, 0)
        local foreignCampGuid = guid(72, 0, 0, 0)
        local ownCampKey = game.guid(ownCampGuid)
        local ownContainerGuid = guid(73, 0, 0, 0)
        local ownWorkGuid = guid(74, 0, 0, 0)
        local ownWorkKey = game.guid(ownWorkGuid)
        local nickPalGuid = guid(75, 0, 0, 0)
        local plainPalGuid = guid(76, 0, 0, 0)
        local zeroGuid = guid(0, 0, 0, 0)

        local foreignGetIdCalls, trapCalls = 0, 0
        StaticFindObject = function()
            return {
                IsValid = valid,
                GetDatabaseCharacterParameter = function()
                    trapCalls = trapCalls + 1
                    return { IsValid = valid, MonsterParameterDataTable = { IsValid = valid, ForEachRow = function() trapCalls = trapCalls + 1 end } }
                end,
            }
        end

        local foreignWork = {
            IsValid = valid,
            BaseCampIdBelongTo = foreignCampGuid,
            GetId = function()
                foreignGetIdCalls = foreignGetIdCalls + 1
                return guid(999, 0, 0, 0)
            end,
            AssignRepInfoArray = {
                Items = {
                    remoteParam({
                        WorkAssign = {
                            IsValid = valid,
                            IsAssigned = function() return true end,
                            IsFixed = function() return true end,
                            GetAssignedIndividualId = function() return { PlayerUId = zeroGuid, InstanceId = nickPalGuid } end,
                        },
                    }),
                },
            },
        }
        local ownWork = {
            IsValid = valid,
            BaseCampIdBelongTo = ownCampGuid,
            GetId = function() return ownWorkGuid end,
            AssignRepInfoArray = {
                Items = {
                    remoteParam({
                        WorkAssign = {
                            IsValid = valid,
                            IsAssigned = function() return true end,
                            IsFixed = function() return true end,
                            GetAssignedIndividualId = function() return { PlayerUId = zeroGuid, InstanceId = plainPalGuid } end,
                        },
                    }),
                },
            },
        }
        local function makeWorker(instGuid, charId, nick)
            return {
                IsValid = valid,
                IndividualId = { PlayerUId = zeroGuid, InstanceId = instGuid },
                SaveParameter = {
                    IsPlayer = false,
                    SlotId = { ContainerId = { ID = ownContainerGuid } },
                    CharacterID = asName(charId),
                    NickName = asName(nick),
                    PassiveSkillList = {},
                    WorkSuitabilityOptionInfo = { OffWorkSuitabilityList = {} },
                },
                GetWorkSuitabilityRankWithCharacterRank = function(_, s) return s == 5 and 4 or 0 end,
                GetCraftSpeed_withBuff_WorkSuitability = function(_, s) return s == 5 and 200 or 0 end,
                GetSanityValue = function() return 100 end,
                GetFullStomachRate = function() return 1.0 end,
                GetWorkerSick = function() return 0 end,
                IsSleeping = function() return false end,
                IsDead = function() return false end,
                IsNocturnal = function() return false end,
                GetCurrentWorkSuitability = function() return 5 end,
            }
        end
        local dir = {
            IsValid = valid,
            BaseCampId = ownCampGuid,
            CharacterContainer = { IsValid = valid, ID = { ID = ownContainerGuid } },
        }
        FindAllOf = function(cls)
            if cls == "PalBaseCampWorkerDirector" then return { dir } end
            if cls == "PalWorkBase" then return { foreignWork, ownWork } end
            if cls == "PalIndividualCharacterParameter" then
                return {
                    makeWorker(nickPalGuid, "Anubis", "专属工匠"),
                    makeWorker(plainPalGuid, "FoxMage", ""),
                }
            end
            return {}
        end

        local wf = workforce.scanLiveWorkers({}, { campById = { [ownCampKey] = { id = ownCampKey, name = "主基地" } } })
        equal(foreignGetIdCalls, 0)
        equal(trapCalls, 0)
        equal(wf.totalWorkers, 2)
        local byKey = {}
        for _, p in ipairs(wf.camps[ownCampKey]) do byKey[p.instKey] = p end
        local nickPal = byKey[game.guid(nickPalGuid)]
        local plainPal = byKey[game.guid(plainPalGuid)]
        assert(nickPal and plainPal)
        equal(nickPal.name, "专属工匠")
        equal(nickPal.hasCustomNick, true)
        equal(nickPal.isFixed, false)
        equal(plainPal.name, "FoxMage")
        equal(plainPal.hasCustomNick, false)
        equal(plainPal.isFixed, true)
        equal(plainPal.fixedWorkId, ownWorkKey)
    end)

    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
    game.resetCaches()
    if not okRun then error(errRun, 0) end
end)

test("Recipe availability cache reuses availMap within 300s TTL when facilitiesSig is unchanged and invalidates cleanly", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local oldTime, now = os.time, 10000
    os.time = function() return now end
    local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
    local function valid() return true end

    local okRun, errRun = pcall(function()
        FName = function(v) return { ToString = function() return v end } end
        local camp, guild, st1Id, st2Id = guid(81), guid(82), guid(83), guid(84)
        local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }
        local st1 = {
            IsValid = valid, GetBaseCampIdBelongTo = function() return camp end,
            GetInstanceId = function() return st1Id end, GetModelInstanceId = function() return st1Id end,
            RecipeIds = { FName("r_built") }, GetCurrentRecipeId = function() return FName("None") end,
            GetRemainCreateNum = function() return 0 end, GetProductSlot = function() return nil end,
        }
        local st2 = {
            IsValid = valid, GetBaseCampIdBelongTo = function() return camp end,
            GetInstanceId = function() return st2Id end, GetModelInstanceId = function() return st2Id end,
            RecipeIds = { FName("r_second") }, GetCurrentRecipeId = function() return FName("None") end,
            GetRemainCreateNum = function() return 0 end, GetProductSlot = function() return nil end,
        }
        local activeStations = { st1 }
        local unlocked = { r_built = true, r_second = false }
        local unlockCalls = 0
        local technology = {
            IsValid = valid,
            IsUnlockCraftRecipe = function(_, id)
                unlockCalls = unlockCalls + 1
                return unlocked[id:ToString()] == true
            end,
            IsDeniedRecipe = function() return false end,
        }
        local access = {
            IsValid = valid,
            GetRowNames = function() return { FName("r_built"), FName("r_second") } end,
            BP_FindRow = function(_, id, out)
                local key = id:ToString()
                if out then out.bResult = true end
                if key == "r_built" then return { Product_Id = FName("BuiltItem"), Product_Count = 1 } end
                if key == "r_second" then return { Product_Id = FName("SecondItem"), Product_Count = 1 } end
                return nil
            end,
        }
        local context = {
            world = "WORLD_CACHE_TEST",
            playerId = game.guid(guid(85)),
            guild = game.guid(guild),
            playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return technology end },
            baseManager = { TryGetModel = function(_, _, result) result.OutModel = base; return true end },
            mapManager = {
                FindConcreteModel = function(_, id) return id.A == 83 and st1 or (id.A == 84 and st2 or nil) end,
                FindModel = function() return base end,
            },
        }
        FindAllOf = function(cls) return cls == "PalMapObjectConvertItemModel" and activeStations or {} end
        StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end

        -- Snapshot 1 populates recipeAvailability cache
        local snap1 = game.snapshot(context)
        equal(snap1.recipeAvailability.BuiltItem.hasFacility, true)
        equal(snap1.recipeAvailability.SecondItem.unlocked, false)
        equal(snap1.recipeAvailability.SecondItem.hasFacility, false)
        local callsAfter1 = unlockCalls
        assert(callsAfter1 >= 2)

        -- Snapshot 2 within 300s TTL with unchanged facilitiesSig reuses exact availMap with 0 unlock checks
        now = now + 299
        local snap2 = game.snapshot(context)
        assert(snap2.recipeAvailability == snap1.recipeAvailability, "recipeAvailability table must be reused within 300s window")
        equal(unlockCalls, callsAfter1)

        -- invalidateRecipeEligibility() forces immediate rebuild even within TTL
        unlocked.r_second = true
        game.invalidateRecipeEligibility()
        local snap3 = game.snapshot(context)
        assert(snap3.recipeAvailability ~= snap1.recipeAvailability, "invalidateRecipeEligibility must drop cached recipeAvailability")
        assert(unlockCalls > callsAfter1)
        equal(snap3.recipeAvailability.SecondItem.unlocked, true)
        equal(snap3.recipeAvailability.SecondItem.hasFacility, false)

        -- Adding a new facility changes facilitiesSig -> rebuilds recipeAvailability even within TTL
        activeStations = { st1, st2 }
        local snap4 = game.snapshot(context)
        assert(snap4.recipeAvailability ~= snap3.recipeAvailability, "changed facilitiesSig must invalidate cached recipeAvailability")
        equal(snap4.recipeAvailability.SecondItem.hasFacility, true)

        -- resetCaches() invalidates recipeAvailability and forces fresh recomputation
        local callsBeforeReset = unlockCalls
        game.resetCaches()
        local snap5 = game.snapshot(context)
        assert(snap5.recipeAvailability ~= snap4.recipeAvailability, "resetCaches must clear cached recipeAvailability")
        assert(unlockCalls > callsBeforeReset)
    end)

    os.time = oldTime
    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
    game.resetCaches()
    if not okRun then error(errRun, 0) end
end)

test("Goal Console UI overhaul: top bar, Row 1 qty label, Row 2 deduplication, batch goal rows & 0 steady-state rebuilds (zh-CN & en-US)", function()
    local panel = require("industrial_panel")
    local i18n = require("industrial_i18n")
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end

    local expectations = {
        ["zh-CN"] = {
            langBtn = "中 / EN",
            closeBtn = "✕ 关闭",
            qtyLabel = "本次生产：",
            pickedPrefix = "已选：",
            doneBadge = "已完成",
            metBadge = "已达标",
            midBatchText = "4/10 · 存307→313",
            pendingBatchText = "0/10 (+10) · 存303",
            campLabel = "全局",
            selectedLabel = "金属铸块",
            offPageLabel = "精炼金属铸块",
        },
        ["en-US"] = {
            langBtn = "中 / EN",
            closeBtn = "✕ Close",
            qtyLabel = "Produce:",
            pickedPrefix = "Picked: ",
            doneBadge = "Done",
            metBadge = "Met",
            midBatchText = "4/10 · 307->313",
            pendingBatchText = "0/10 (+10) · 303",
            campLabel = "Global",
            selectedLabel = "Ingot",
            offPageLabel = "Refined Ingot",
        },
    }

    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local exp = expectations[lang]
        equal(i18n.t(lang, "goal_lang_btn"), exp.langBtn)
        equal(i18n.t(lang, "goal_qty_label"), exp.qtyLabel)
        equal(i18n.t(lang, "goal_selected_prefix"), exp.pickedPrefix)
        equal(i18n.t(lang, "goal_state_done"), exp.doneBadge)

        local h = newPanelHarness()
        local pawn = h.makePawn("OverhaulPawn_" .. lang)
        local pc = h.makePC("OverhaulPC_" .. lang, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }
        local snap = {
            camps = { { id = "c1", name = exp.campLabel, stock = {} } },
            campById = { c1 = { id = "c1", name = exp.campLabel, stock = {} } },
            stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
            unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
        }

        local function inspectLayout(payload)
            panel.show(ctx, payload)
            local labels, interactives, actions, texts = {}, {}, {}, {}
            local row1Controls = {}
            local qtySlot, targetSlot = nil, nil
            for _, s in ipairs(h.activeWidgets()) do
                local w = s._widget
                assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940,
                    ("widget out of bounds in %s: %s"):format(lang, tostring(w._text)))
                if w._cls:find("TextBlock", 1, true) then
                    for _, o in ipairs(labels) do
                        assert(not boxesOverlap(s, o),
                            ("label overlap in %s: %s / %s"):format(lang, tostring(w._text), tostring(o._widget._text)))
                    end
                    labels[#labels + 1] = s
                    local txt = tostring(w._text or "")
                    texts[#texts + 1] = txt
                    if txt == exp.qtyLabel then
                        qtySlot = s
                        row1Controls[#row1Controls + 1] = s
                    end
                elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                    for _, o in ipairs(interactives) do
                        assert(not boxesOverlap(s, o), "interactive overlap in " .. lang)
                    end
                    interactives[#interactives + 1] = s
                    if s.y >= 90 and s.y <= 145 then
                        row1Controls[#row1Controls + 1] = s
                    end
                    if w._cls:find("EditableTextBox", 1, true) and s.x > 500 then
                        targetSlot = s
                    end
                    if w._cls:find("Button", 1, true) then
                        w._pressed = true
                        local hit = panel.hitTest(ctx)
                        w._pressed = false
                        if hit and hit.action then
                            actions[hit.action] = (actions[hit.action] or 0) + 1
                        end
                    end
                end
            end
            for i = 1, #row1Controls do
                for j = i + 1, #row1Controls do
                    assert(not boxesOverlap(row1Controls[i], row1Controls[j]),
                        ("Row 1 control overlap in %s"):format(lang))
                end
            end
            return {
                labels = labels, interactives = interactives, actions = actions, texts = texts,
                qtySlot = qtySlot, targetSlot = targetSlot,
            }
        end

        local function countExactText(texts, needle)
            local n = 0
            for _, t in ipairs(texts) do
                if t == needle then n = n + 1 end
            end
            return n
        end

        -- Case A: Selected item IS in visible candidates -> displayed exactly once (no left Picked card)
        -- Also tests batch goal rows: mid-batch, pending batch, met batch (Done), and met legacy (Met)
        local goalRows = {
            { id = "*:Ingot", itemId = "Ingot", itemLabel = exp.selectedLabel, campLabel = exp.campLabel,
              isBatch = true, baseStock = 303, batchCount = 10, batchProduced = 4,
              current = 307, target = 313, pending = 0, state = "running", productionStatus = "ready", enabled = true },
            { id = "*:Polymer", itemId = "Polymer", itemLabel = "Polymer", campLabel = exp.campLabel,
              isBatch = true, baseStock = 303, batchCount = 10, batchProduced = 0,
              current = 303, target = 313, pending = 10, state = "running", productionStatus = "producing", enabled = true },
            { id = "*:Circuit", itemId = "Circuit", itemLabel = "Circuit", campLabel = exp.campLabel,
              isBatch = true, baseStock = 50, batchCount = 10, batchProduced = 10,
              current = 60, target = 60, pending = 0, state = "met", enabled = true },
            { id = "*:LegacyWood", itemId = "LegacyWood", itemLabel = "LegacyWood", campLabel = exp.campLabel,
              current = 200, target = 200, pending = 0, state = "met", enabled = true },
        }
        local viewInPage = dashboard.goalConsole(snap, goalRows, {
            lang = lang,
            automation = true,
            campId = "*",
            campLabel = exp.campLabel,
            itemId = "Ingot",
            itemLabel = exp.selectedLabel,
            selectedStock = 307,
            selectedPending = 0,
            selectedStatus = "ready",
            candidates = {
                { id = "Ingot", label = exp.selectedLabel, stock = 307, status = "ready" },
                { id = "Polymer", label = "Polymer", stock = 303, status = "producing" },
                { id = "Circuit", label = "Circuit", stock = 60, status = "materials" },
            },
            candPage = 1,
            candPages = 2,
            totalCandidates = 6,
            page = 1,
        })
        local payloadInPage = {
            lang = lang,
            content = viewInPage,
        }
        local resA = inspectLayout(payloadInPage)

        -- Top bar assertions on single-screen Goal Console: ONLY toggleLanguage & close
        equal(resA.actions.toggleLanguage, 1)
        equal(resA.actions.close, 1)
        equal(resA.actions.manualRefresh, nil)
        equal(resA.actions.enterAdvanced, nil)
        equal(resA.actions.enterConsole, nil)
        equal(countExactText(resA.texts, exp.langBtn), 1)
        equal(countExactText(resA.texts, exp.closeBtn), 1)

        -- Row 1 explicit qty label directly before targetBox
        assert(resA.qtySlot ~= nil, "Row 1 must render explicit qty label in " .. lang)
        assert(resA.targetSlot ~= nil, "Row 1 must render targetBox in " .. lang)
        assert(resA.qtySlot.x + resA.qtySlot.w <= resA.targetSlot.x,
            ("qty label must sit before targetBox in %s"):format(lang))

        -- Row 2 deduplication: selected searched item appears exactly once in Row 2 (no left Picked card)
        local row2SelectedCount = 0
        local row2PickedPrefixCount = 0
        for _, s in ipairs(resA.labels) do
            if s.y >= 150 and s.y <= 198 then
                local txt = tostring(s._widget._text or "")
                if txt:find(exp.selectedLabel, 1, true) then
                    row2SelectedCount = row2SelectedCount + 1
                end
                if txt:find(exp.pickedPrefix, 1, true) then
                    row2PickedPrefixCount = row2PickedPrefixCount + 1
                end
            end
        end
        equal(row2SelectedCount, 1)
        equal(row2PickedPrefixCount, 0)

        -- Batch goal rows formatting and Done vs Met badges
        equal(countExactText(resA.texts, exp.midBatchText), 1)
        equal(countExactText(resA.texts, exp.pendingBatchText), 1)
        equal(countExactText(resA.texts, exp.doneBadge), 1)
        equal(countExactText(resA.texts, exp.metBadge), 1)

        -- 0 steady-state widget constructions on redraw
        h.resetCounts()
        panel.show(ctx, payloadInPage)
        equal(h.counts.clearChildren, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.staticFind, 0)

        -- Case B: Selected item is OFF-PAGE -> left Picked card IS shown, zero overlap
        local viewOffPage = dashboard.goalConsole(snap, goalRows, {
            lang = lang,
            automation = true,
            campId = "*",
            campLabel = exp.campLabel,
            itemId = "RefinedIngot",
            itemLabel = exp.offPageLabel,
            selectedStock = 42,
            selectedPending = 5,
            selectedStatus = "producing",
            candidates = {
                { id = "Ingot", label = exp.selectedLabel, stock = 307, status = "ready" },
                { id = "Polymer", label = "Polymer", stock = 303, status = "producing" },
            },
            candPage = 2,
            candPages = 2,
            totalCandidates = 6,
            page = 1,
        })
        local resB = inspectLayout({
            lang = lang,
            content = viewOffPage,
        })
        local row2OffPagePicked = 0
        for _, s in ipairs(resB.labels) do
            if s.y >= 150 and s.y <= 198 then
                local txt = tostring(s._widget._text or "")
                if txt:find(exp.pickedPrefix, 1, true) and txt:find(exp.offPageLabel, 1, true) then
                    row2OffPagePicked = row2OffPagePicked + 1
                end
            end
        end
        equal(row2OffPagePicked, 1)

        panel.close(ctx)
    end
end)

test("Review fixes: completed batch releases stock reserves, persists completed=1 across restart, and palLabel/stationLabel guard invalid PC", function()
    local goalMod = require("industrial_goal")
    local path = temporaryPath()
    os.remove(path)
    os.remove(path .. ".previous")

    local okRun, errRun = pcall(function()
        -- P1-1: Completed batch goal (303 -> 313, completed = true) must NOT reserve 313 Ingots
        -- in planner.materialStock, planner.nextForGoals, or planner.collectMissingMaterials,
        -- and must be excluded from goalMod.toLegacyTargets; legacy maintenance goals still reserve.
        local camp = { id = "campA", name = "主据点", stock = { Ingot = 313, Stone = 40 } }
        local bench = {
            id = "st_bench", camp = "campA", idle = true, outputCount = 0, workSuitability = 5,
            recipes = { r_nails = true, r_sphere = true },
        }
        local snap = {
            camps = { camp },
            campById = { campA = camp },
            stock = { Ingot = 313, Stone = 40 },
            pending = {}, queued = {}, buffered = {}, inTransit = {},
            awaiting = {}, unknownPending = {},
            stations = { bench },
            stationIds = { st_bench = bench },
            gatherers = {},
            recipes = {
                r_nails = { id = "r_nails", output = "Nail", count = 1, materials = { Ingot = 100 } },
                r_sphere = { id = "r_sphere", output = "PalSphere", count = 1, materials = { Stone = 50 } },
            },
        }

        local goalList = {}
        assert(goalMod.upsert(goalList, "*", "Ingot", 313, { enabled = true, baseStock = 303, batchCount = 10, completed = true }))
        assert(goalMod.upsert(goalList, "*", "Nail", 3, { enabled = true, baseStock = 0, batchCount = 3, completed = false }))
        assert(goalMod.upsert(goalList, "*", "Stone", 40, { enabled = true })) -- legacy maintenance goal still reserves 40

        -- toLegacyTargets excludes completed batch goal (Ingot) but keeps active batch (Nail) and legacy (Stone)
        local legacy = goalMod.toLegacyTargets(goalList)
        equal(legacy.Ingot, nil)
        equal(legacy.Nail, 3)
        equal(legacy.Stone, 40)

        -- materialStock exposes all 313 Ingots (0 reserved) while keeping 40 Stone reserved (0 available)
        local matStock = planner.materialStock(snap, goalList)
        equal(matStock("campA", "Ingot"), 313)
        equal(matStock("campA", "Stone"), 0)

        -- nextForGoals immediately schedules Nail ×3 using the released 313 Ingots
        local rtPlan = goalMod.newRuntimeState()
        local act, why = planner.nextForGoals(snap, goalList, {}, "campA", { runtime = rtPlan })
        assert(act ~= nil, "expected Nail production action, got: " .. tostring(why and why.message))
        equal(act.kind, "produce")
        equal(act.item, "Nail")
        equal(act.batches, 3)

        -- collectMissingMaterials sees 0 missing Ingot when 313 Ingot covers Nail ×3 (300 needed)
        local miss = planner.collectMissingMaterials(snap, goalList, { runtime = rtPlan, onlyCamp = "campA" })
        equal(miss.Ingot, nil)

        -- P1-2 & P3-1: 8-column completed=1 round-trip + 7-column backwards compatibility
        assert(goalMod.write(path, goalList))
        local reloaded, reloadErr = goalMod.read(path)
        equal(reloadErr, nil)
        local byItem = {}
        for _, g in ipairs(reloaded) do byItem[g.itemId] = g end
        equal(byItem.Ingot.baseStock, 303)
        equal(byItem.Ingot.batchCount, 10)
        equal(byItem.Ingot.completed, true)
        equal(byItem.Nail.completed, false)
        equal(byItem.Stone.completed, nil)

        -- Fresh runtime (simulating restart) + stock dropped far below baseStock (313 -> 50):
        -- Completed batch goal MUST stay "met" with batchProduced == batchCount (10) & progress == 1 & need == 0
        local freshRt = goalMod.newRuntimeState()
        local lowSnap = {
            camps = { { id = "campA", name = "主据点", stock = { Ingot = 50, Stone = 40 } } },
            campById = { campA = { id = "campA", name = "主据点", stock = { Ingot = 50, Stone = 40 } } },
            stock = { Ingot = 50, Stone = 40 },
            pending = {}, stations = {}, recipes = {},
        }
        local evRestart = goalMod.evaluate(lowSnap, { byItem.Ingot }, freshRt)
        equal(evRestart.rows[1].state, "met")
        equal(evRestart.rows[1].completed, true)
        equal(evRestart.rows[1].justCompleted, false)
        equal(evRestart.rows[1].batchProduced, 10)
        equal(evRestart.rows[1].progress, 1)
        equal(evRestart.rows[1].need, 0)
        equal(freshRt.met["*:Ingot"], true)
        equal(#evRestart.activeGoals, 0)

        -- First completion sets justCompleted = true once, then false on subsequent evaluations
        local activeBatch = { id = "*:Polymer", campId = "*", itemId = "Polymer", target = 20, enabled = true, hysteresisPct = 10, baseStock = 10, batchCount = 10, completed = false }
        local rtOnce = goalMod.newRuntimeState()
        local polySnap = { camps = {}, campById = {}, stock = { Polymer = 20 }, pending = {}, stations = {}, recipes = {} }
        local evFirst = goalMod.evaluate(polySnap, { activeBatch }, rtOnce)
        equal(evFirst.rows[1].justCompleted, true)
        equal(evFirst.rows[1].completed, true)
        equal(activeBatch.completed, true)
        local evSecond = goalMod.evaluate(polySnap, { activeBatch }, rtOnce)
        equal(evSecond.rows[1].justCompleted, false)

        -- Backwards-compatible 7-column batch row reads with completed == false
        local fh7 = assert(io.open(path, "wb"))
        assert(fh7:write("PalIndustrialGoals\t1\n*\tIngot\t313\t1\t10\t303\t10\n"))
        fh7:close()
        local loaded7, err7 = goalMod.read(path)
        equal(err7, nil)
        equal(#loaded7, 1)
        equal(loaded7[1].baseStock, 303)
        equal(loaded7[1].batchCount, 10)
        equal(loaded7[1].completed, false)

        -- Invalid 8th column (not 0/1) fails closed
        local fhBad8 = assert(io.open(path, "wb"))
        assert(fhBad8:write("PalIndustrialGoals\t1\n*\tIngot\t313\t1\t10\t303\t10\t2\n"))
        fhBad8:close()
        local bad8, errBad8 = goalMod.read(path)
        equal(#bad8, 0)
        assert(type(errBad8) == "string" and errBad8 ~= "", "invalid col8 must fail closed")

        -- P2-3 & P3-4: palLabel and stationLabel skip ALL native calls when context.pc fails IsValid(),
        -- and English locale BOSS_Anubis -> Anubis is preserved rather than rejected.
        game.resetCaches()
        local oldName, oldStaticFind = FName, StaticFindObject
        local nativeCalls = 0
        FName = function(v) return { ToString = function() return v end } end
        StaticFindObject = function(objPath)
            nativeCalls = nativeCalls + 1
            if objPath == "/Script/Pal.Default__PalUIUtility" then
                return {
                    IsValid = function() return true end,
                    GetDisplayNickName = function(_, _, fn, _, out)
                        if fn:ToString() == "BOSS_Anubis" then
                            out.OutNickName = { ToString = function() return "Anubis" end }
                        end
                    end,
                    GetMapObjectName = function(_, _, fn, out)
                        out.outName = { ToString = function() return "Workbench" end }
                    end,
                }
            end
            return nil
        end

        local okLbl, errLbl = pcall(function()
            local invalidCtx = { pc = { IsValid = function() return false end } }
            equal(game.palLabel(invalidCtx, "BOSS_Anubis"), "BOSS_Anubis")
            equal(game.palLabel({}, "BOSS_Anubis"), "BOSS_Anubis")
            equal(game.stationLabel(invalidCtx, "WorkBench"), "WorkBench")
            equal(game.stationLabel(nil, "WorkBench"), "WorkBench")
            equal(nativeCalls, 0)

            -- Valid PC resolves English BOSS_Anubis -> Anubis without rejecting cleanId
            local validCtx = { pc = { IsValid = function() return true end } }
            equal(game.palLabel(validCtx, "BOSS_Anubis"), "Anubis")
            assert(nativeCalls >= 1)
        end)

        FName, StaticFindObject = oldName, oldStaticFind
        game.resetCaches()
        if not okLbl then error(errLbl, 0) end
    end)

    os.remove(path)
    os.remove(path .. ".previous")
    if not okRun then error(errRun, 0) end
end)

test("Streamlined config: legacy config-*.tsv backwards-compatibility, lean write, and fail-closed corruption", function()
    local configMod = require("industrial_config")
    local path = temporaryPath()
    os.remove(path)
    os.remove(path .. ".previous")

    local campHex = "abcdef1234567890abcdef1234567890"
    local stationHex = "11223344556677889900aabbccddeeff"
    local legacyKeys = {
        "mode", "advisorEnabled", "advisorStrategy", "advisorAdvanced",
        "spoilerHide", "forecastMode", "workforceOptEnabled", "adaptiveEnabled",
    }

    local okRun, errRun = pcall(function()
        -- 1. Reading a real-world legacy config-*.tsv succeeds cleanly with core keys preserved
        local fh = assert(io.open(path, "wb"))
        assert(fh:write(table.concat({
            "PalIndustrialConfig\t1",
            "mode\tvanilla_balanced",
            "language\ten-US",
            "goalHysteresisPct\t15",
            "advisorEnabled\t1",
            "advisorStrategy\tmax_throughput",
            "advisorAdvanced\t1",
            "spoilerHide\t1",
            "forecastMode\tadvisory",
            "workforceOptEnabled\t1",
            "adaptiveEnabled\t1",
            "palAutoDispatch\t0",
            "experimentalRemoteDispatch\t1",
            "experimentalPalAutoAssign\t1",
            "experimentalAutoExpedition\t1",
            "role." .. campHex .. "\tsmelting",
            "disable." .. stationHex .. "\t1",
        }, "\n") .. "\n"))
        fh:close()

        local loaded, err = configMod.read(path)
        equal(err, nil)
        equal(loaded.language, "en-US")
        equal(loaded.goalHysteresisPct, 15)
        equal(loaded.palAutoDispatch, false)
        equal(loaded.experimentalRemoteDispatch, true)
        equal(loaded.experimentalPalAutoAssign, true)
        equal(loaded.experimentalAutoExpedition, true)
        equal(loaded.campRoles[campHex], "smelting")
        equal(loaded.disabledStations[stationHex], true)
        for _, legacyKey in ipairs(legacyKeys) do
            equal(loaded[legacyKey], nil)
        end

        -- 2. Re-writing produces ONLY lean core keys (0 legacy keys serialized)
        assert(configMod.write(path, loaded))
        local rawFh = assert(io.open(path, "rb"))
        local rawText = rawFh:read("*a")
        rawFh:close()
        for _, legacyKey in ipairs(legacyKeys) do
            assert(not rawText:find(legacyKey .. "\t", 1, true),
                "lean config write must not emit legacy key: " .. legacyKey)
        end
        local writtenKeys = {}
        local lineIdx = 0
        for line in rawText:gmatch("[^\r\n]+") do
            lineIdx = lineIdx + 1
            if lineIdx == 1 then
                equal(line, "PalIndustrialConfig\t1")
            else
                local k = line:match("^([^\t]+)\t")
                assert(k, "expected key\\tvalue line")
                writtenKeys[k] = true
            end
        end
        local allowedCore = {
            language = true,
            goalHysteresisPct = true,
            palAutoDispatch = true,
            experimentalRemoteDispatch = true,
            experimentalPalAutoAssign = true,
            experimentalAutoExpedition = true,
            ["role." .. campHex] = true,
            ["disable." .. stationHex] = true,
        }
        for k in pairs(writtenKeys) do
            assert(allowedCore[k], "unexpected key written by lean config: " .. k)
        end
        for k in pairs(allowedCore) do
            assert(writtenKeys[k], "missing expected core key in lean config: " .. k)
        end

        -- 3. Fail-closed on bad header -> returns defaults + error message
        local fhBadHdr = assert(io.open(path, "wb"))
        assert(fhBadHdr:write("PalIndustrialConfig\t99\nlanguage\ten-US\n"))
        fhBadHdr:close()
        local badHdrCfg, badHdrErr = configMod.read(path)
        assert(type(badHdrErr) == "string" and badHdrErr ~= "", "bad header must return error")
        equal(badHdrCfg.language, "zh-CN")
        equal(badHdrCfg.palAutoDispatch, true)

        -- 4. Fail-closed on corrupt line (missing tab) -> returns defaults + error message
        local fhCorrupt = assert(io.open(path, "wb"))
        assert(fhCorrupt:write("PalIndustrialConfig\t1\nlanguage\ten-US\ncorrupt_line_no_tab\n"))
        fhCorrupt:close()
        local corruptCfg, corruptErr = configMod.read(path)
        assert(type(corruptErr) == "string" and corruptErr ~= "", "corrupt line must fail closed")
        equal(corruptCfg.language, "zh-CN")
        equal(corruptCfg.palAutoDispatch, true)
    end)

    os.remove(path)
    os.remove(path .. ".previous")
    if not okRun then error(errRun, 0) end
end)

test("In-place Review & Takeover Modal (drawReviewModal) in zh-CN & en-US: 4-card 3-line layout (+4 more), 1-click acknowledgeAndResume, zero overlap & pooling", function()
    local panel = require("industrial_panel")
    local i18n = require("industrial_i18n")
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end

    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local en = lang == "en-US"
        local h = newPanelHarness()
        local pawn = h.makePawn("ReviewPawn_" .. lang)
        local pc = h.makePC("ReviewPC_" .. lang, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }
        local snap = {
            camps = { { id = "c1", name = en and "Main Base" or "主基地", stock = {} } },
            campById = { c1 = { id = "c1", name = en and "Main Base" or "主基地", stock = {} } },
            stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
            unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
        }

        local items8 = {}
        for i = 1, 8 do
            items8[i] = {
                kind = (i % 2 == 0) and "transfer" or "order",
                item = (en and "Item_" or "工业品_") .. i,
                camp = en and "Main Base (120, -340)" or "主基地 (120, -340)",
                status = en and "Pending" or "待核验",
                reasonLabel = (en and "Reason_" or "原因标签_") .. i,
                evidence = (en and "Evidence: baseline 10 -> now 14 (#" or "现场证据：基线 10 -> 当前 14 (#") .. i .. ")",
                checkHint = (en and "Hint: check chest & furnace #" or "核查建议：检查箱子与熔炉 #") .. i,
                detail = (en and "Verify queue/chest #" or "核对队列/仓库 #") .. i,
            }
        end

        local function inspectModal(viewData, tag)
            panel.show(ctx, { lang = lang, content = viewData })
            local active = h.activeWidgets()
            local backdropZ = -1
            for _, s in ipairs(active) do
                local w = s._widget
                assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940,
                    tag .. ": widget out of bounds")
                if w._cls:find("Border", 1, true) and s.x == 0 and s.y == 0 and s.w == 1720 and s.h == 940 and s.z > backdropZ then
                    backdropZ = s.z
                end
            end
            assert(backdropZ > 1, tag .. ": expected modal backdrop above background shell")

            local modalLabels, modalInteractives, texts, actions = {}, {}, {}, {}
            for _, s in ipairs(active) do
                local w = s._widget
                if w._cls:find("Button", 1, true) then
                    w._pressed = true
                    local hit = panel.hitTest(ctx)
                    w._pressed = false
                    if hit and hit.action then
                        actions[hit.action] = (actions[hit.action] or 0) + 1
                    end
                end
                if s.z > backdropZ then
                    if w._cls:find("TextBlock", 1, true) then
                        for _, o in ipairs(modalLabels) do
                            assert(not boxesOverlap(s, o),
                                ("%s: overlapping modal labels %s / %s"):format(tag, tostring(w._text), tostring(o._widget._text)))
                        end
                        modalLabels[#modalLabels + 1] = s
                        texts[#texts + 1] = tostring(w._text or "")
                    elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                        for _, o in ipairs(modalInteractives) do
                            assert(not boxesOverlap(s, o), tag .. ": overlapping modal interactive widgets")
                        end
                        modalInteractives[#modalInteractives + 1] = s
                    end
                end
            end
            equal(panel.focusedInput(ctx), nil)
            return { texts = texts, actions = actions }
        end

        local function hasText(texts, needle)
            for _, t in ipairs(texts) do
                if t == needle or t:find(needle, 1, true) then return true end
            end
            return false
        end

        -- 0. Banner button on Goal Console when needsReview = true & reviewCount = 8 (modal closed)
        local bannerView = dashboard.goalConsole(snap, {}, {
            lang = lang, automation = false, campId = "c1",
            needsReview = true, reviewCount = 8,
            exceptions = { { code = "review", title = "Review", detail = "Check", canReview = true } },
        })
        panel.show(ctx, { lang = lang, content = bannerView })
        local bannerActions = {}
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            if w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action then bannerActions[hit.action] = (bannerActions[hit.action] or 0) + 1 end
            end
        end
        equal(bannerActions.reviewOrders, 1)

        -- 1. canAcknowledge = true with 8 items -> renders 4 spacious 3-line cards + "+4 more",
        --    renders reasonLabel/evidence/checkHint, emits acknowledgeAndResume, acknowledge & closeReviewModal
        local viewAck = dashboard.goalConsole(snap, {}, {
            lang = lang, automation = false, campId = "c1",
            needsReview = true, reviewCount = 8,
            reviewModal = {
                canAcknowledge = true,
                items = items8,
            },
        })
        local resAck = inspectModal(viewAck, "review_ack:" .. lang)
        equal(resAck.actions.acknowledgeAndResume, 1)
        equal(resAck.actions.acknowledge, 1)
        equal(resAck.actions.closeReviewModal, 2) -- top-right X + footer Close
        equal(resAck.actions.automation, nil)
        equal(resAck.actions.goalAddAndStart, nil)
        equal(resAck.actions.toggleLanguage, nil)
        equal(resAck.actions.close, nil)
        for k in pairs(resAck.actions) do
            assert(k == "acknowledgeAndResume" or k == "acknowledge" or k == "closeReviewModal",
                ("review_ack:%s unexpected action: %s"):format(lang, k))
        end
        for idx = 1, 4 do
            assert(hasText(resAck.texts, items8[idx].item), ("item %d must render"):format(idx))
            assert(hasText(resAck.texts, items8[idx].reasonLabel), ("item %d reasonLabel must render"):format(idx))
            assert(hasText(resAck.texts, items8[idx].evidence), ("item %d evidence must render"):format(idx))
            assert(hasText(resAck.texts, items8[idx].checkHint), ("item %d checkHint must render"):format(idx))
        end
        for idx = 5, 8 do
            assert(not hasText(resAck.texts, items8[idx].item), ("item %d must not render individually"):format(idx))
        end
        assert(hasText(resAck.texts, i18n.t(lang, "review_more"):format(4)), "must show +4 more overflow text")

        -- Steady-state redraw for canAcknowledge = true: 0 ClearChildren, 0 StaticConstructObject, 0 StaticFindObject
        h.resetCounts()
        panel.show(ctx, { lang = lang, content = viewAck })
        equal(h.counts.clearChildren, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.staticFind, 0)

        -- 2. canAcknowledge = false + needsPause = true -> emits automation ("Pause first") & closeReviewModal,
        --    ZERO acknowledge & ZERO acknowledgeAndResume
        local pauseHintText = i18n.t(lang, "review_pause_hint")
        local viewPause = dashboard.goalConsole(snap, {}, {
            lang = lang, automation = true, campId = "c1",
            needsReview = true, reviewCount = 8,
            reviewModal = {
                canAcknowledge = false,
                needsPause = true,
                pauseHint = pauseHintText,
                items = items8,
            },
        })
        local resPause = inspectModal(viewPause, "review_pause:" .. lang)
        equal(resPause.actions.acknowledge, nil)
        equal(resPause.actions.acknowledgeAndResume, nil)
        equal(resPause.actions.automation, 1)
        equal(resPause.actions.closeReviewModal, 2)
        for k in pairs(resPause.actions) do
            assert(k == "automation" or k == "closeReviewModal",
                ("review_pause:%s unexpected action: %s"):format(lang, k))
        end
        assert(hasText(resPause.texts, pauseHintText), "pauseHint text must render")
        assert(hasText(resPause.texts, i18n.t(lang, "review_pause_first")), "Pause first button label must render")

        -- 3. canAcknowledge = false + needsPause = false (journalError while paused) ->
        --    ZERO automation, ZERO acknowledge, ZERO acknowledgeAndResume
        local viewErr = dashboard.goalConsole(snap, {}, {
            lang = lang, automation = false, campId = "c1",
            needsReview = true, reviewCount = 8,
            reviewModal = {
                canAcknowledge = false,
                needsPause = false,
                pauseHint = "Journal write error",
                items = items8,
            },
        })
        local resErr = inspectModal(viewErr, "review_err:" .. lang)
        equal(resErr.actions.acknowledge, nil)
        equal(resErr.actions.acknowledgeAndResume, nil)
        equal(resErr.actions.automation, nil)
        equal(resErr.actions.closeReviewModal, 2)
        assert(hasText(resErr.texts, "Journal write error"), "journalError pauseHint must render")

        -- Steady-state redraw for canAcknowledge = false: 0 ClearChildren, 0 StaticConstructObject, 0 StaticFindObject
        h.resetCounts()
        panel.show(ctx, { lang = lang, content = viewPause })
        equal(h.counts.clearChildren, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.staticFind, 0)

        panel.close(ctx)
    end
end)

test("Cleaned Exception Detail Modal (drawExceptionDetail) in zh-CN & en-US: ONLY retryException & closeExceptionDetail, zero overlap", function()
    local panel = require("industrial_panel")
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end

    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local en = lang == "en-US"
        local h = newPanelHarness()
        local pawn = h.makePawn("ExcPawn_" .. lang)
        local pc = h.makePC("ExcPC_" .. lang, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }
        local snap = {
            camps = { { id = "c1", name = en and "Main Base" or "主基地", stock = {} } },
            campById = { c1 = { id = "c1", name = en and "Main Base" or "主基地", stock = {} } },
            stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
            unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
        }
        local excObj = {
            code = "energy",
            title = en and "No Power (Main Base)" or "设备缺电（主基地）",
            detail = en and "Electric Furnace waiting for power" or "电气炉等待发电帕鲁供电",
            orderSummary = en and "Goal: Refined Ingot | Camp: Main Base | Stock: 0 / 50" or "异常目标：精炼金属锭 ｜ 据点：主基地 ｜ 库存：0 / 50",
            cause = en and "Power generator has no active Electricity Pal assigned." or "发电设备当前无在岗发电帕鲁。",
            steps = en and { "Assign an Electricity Pal to the generator", "Click Re-plan & Retry" }
                or { "为发电机分配发电适应性帕鲁", "点击立即重规划并重试" },
            canReview = true,
        }
        local view = dashboard.goalConsole(snap, {}, {
            lang = lang,
            automation = true,
            campId = "c1",
            needsReview = true,
            exceptions = { excObj },
            exceptionDetail = excObj,
        })
        panel.show(ctx, { lang = lang, content = view })

        local active = h.activeWidgets()
        local backdropZ = -1
        for _, s in ipairs(active) do
            assert(s.x >= 0 and s.y >= 0 and s.x + s.w <= 1720 and s.y + s.h <= 940,
                "exc_detail:" .. lang .. " out of bounds")
            if s._widget._cls:find("Border", 1, true) and s.x == 0 and s.y == 0 and s.w == 1720 and s.h == 940 and s.z > backdropZ then
                backdropZ = s.z
            end
        end
        assert(backdropZ > 1, "exc_detail must draw modal backdrop")

        local modalLabels, modalInteractives, actions = {}, {}, {}
        for _, s in ipairs(active) do
            local w = s._widget
            if w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action then
                    actions[hit.action] = (actions[hit.action] or 0) + 1
                end
            end
            if s.z > backdropZ then
                if w._cls:find("TextBlock", 1, true) then
                    for _, o in ipairs(modalLabels) do
                        assert(not boxesOverlap(s, o),
                            ("exc_detail:%s overlapping labels %s / %s"):format(lang, tostring(w._text), tostring(o._widget._text)))
                    end
                    modalLabels[#modalLabels + 1] = s
                elseif w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                    for _, o in ipairs(modalInteractives) do
                        assert(not boxesOverlap(s, o), "exc_detail:" .. lang .. " overlapping interactives")
                    end
                    modalInteractives[#modalInteractives + 1] = s
                end
            end
        end

        equal(actions.retryException, 1)
        equal(actions.closeExceptionDetail, 2) -- top-right X + footer Close
        equal(actions.viewReview, nil)
        equal(actions.openAdvisorFromException, nil)
        equal(actions.goalAddAndStart, nil)
        equal(actions.reviewOrders, nil)
        for k in pairs(actions) do
            assert(k == "retryException" or k == "closeExceptionDetail",
                ("exc_detail:%s unexpected action: %s"):format(lang, k))
        end
        equal(panel.focusedInput(ctx), nil)

        -- Steady-state redraw: 0 ClearChildren, 0 StaticConstructObject, 0 StaticFindObject
        h.resetCounts()
        panel.show(ctx, { lang = lang, content = view })
        equal(h.counts.clearChildren, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.staticFind, 0)

        panel.close(ctx)
    end
end)

test("Single-screen Goal Console header exposes ONLY toggleLanguage & close (ZERO enterAdvanced/enterConsole/manualRefresh)", function()
    local panel = require("industrial_panel")
    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local h = newPanelHarness()
        local pawn = h.makePawn("HeaderPawn_" .. lang)
        local pc = h.makePC("HeaderPC_" .. lang, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }
        local view = dashboard.goalConsole(nil, {}, { lang = lang, automation = false, campId = "c1" })
        panel.show(ctx, { lang = lang, content = view })

        local headerActions, allActions = {}, {}
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            if w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action then
                    allActions[hit.action] = (allActions[hit.action] or 0) + 1
                    if s.y < 68 then
                        headerActions[hit.action] = (headerActions[hit.action] or 0) + 1
                    end
                end
            end
        end

        equal(headerActions.toggleLanguage, 1)
        equal(headerActions.close, 1)
        for k in pairs(headerActions) do
            assert(k == "toggleLanguage" or k == "close",
                ("header:%s unexpected button action: %s"):format(lang, k))
        end
        equal(allActions.enterAdvanced, nil)
        equal(allActions.enterConsole, nil)
        equal(allActions.manualRefresh, nil)

        panel.close(ctx)
    end
end)

test("Map coordinates (worldToMapCoords), campLabel formatting/fallbacks, and Goal Console top bar no doubled prefix", function()
    local panel = require("industrial_panel")

    -- 1. worldToMapCoords verified calibration points + invalid inputs
    local mx1, my1 = game.worldToMapCoords(-167230, 96430)
    equal(mx1, -134)
    equal(my1, -94)
    local mx2, my2 = game.worldToMapCoords(-288669, 329207)
    equal(mx2, 373)
    equal(my2, -359)
    local badX, badY = game.worldToMapCoords(nil, 100)
    equal(badX, nil)
    equal(badY, nil)
    local nanX, nanY = game.worldToMapCoords(0 / 0, 100)
    equal(nanX, nil)
    equal(nanY, nil)

    -- 2. dashboard.campLabel formatting: generic/template names, custom names, nil coords fallback
    local snap = {
        campById = {
            cGenericZh = { id = "cGenericZh", name = "据点", mapX = 120, mapY = -340 },
            cGenericTpl = { id = "cGenericTpl", name = "テンプレート名", mapX = 120, mapY = -340 },
            cGenericEn = { id = "cGenericEn", name = "BaseCamp", mapX = 120, mapY = -340 },
            cCustom = { id = "cCustom", name = "铁矿基地", mapX = 120, mapY = -340 },
            abcdef123456 = { id = "abcdef123456", name = "铁矿基地" },
            fedcba654321 = { id = "fedcba654321", name = "テンプレート名" },
        },
    }
    equal(dashboard.campLabel(snap, "cGenericZh", "zh-CN"), "据点 (120, -340)")
    equal(dashboard.campLabel(snap, "cGenericTpl", "zh-CN"), "据点 (120, -340)")
    equal(dashboard.campLabel(snap, "cGenericEn", "zh-CN"), "据点 (120, -340)")
    equal(dashboard.campLabel(snap, "cGenericZh", "en-US"), "Base (120, -340)")
    equal(dashboard.campLabel(snap, "cGenericTpl", "en-US"), "Base (120, -340)")
    equal(dashboard.campLabel(snap, "cGenericEn", "en-US"), "Base (120, -340)")
    equal(dashboard.campLabel(snap, "cCustom", "zh-CN"), "铁矿基地 (120, -340)")
    equal(dashboard.campLabel(snap, "cCustom", "en-US"), "铁矿基地 (120, -340)")
    -- Fallback to short GUID when mapX/mapY are nil
    equal(dashboard.campLabel(snap, "abcdef123456", "zh-CN"), "铁矿基地 · abcdef")
    equal(dashboard.campLabel(snap, "fedcba654321", "zh-CN"), "据点 fedcba")

    -- 3. Goal Console top bar avoids doubled "据点：据点" (zh-CN) and "Camp: Base" (en-US)
    for _, case in ipairs({
        { lang = "zh-CN", campId = "cGenericTpl", expectText = "据点 (120, -340) >", forbid = "据点：据点" },
        { lang = "en-US", campId = "cGenericTpl", expectText = "Base (120, -340) >", forbid = "Camp: Base" },
        { lang = "zh-CN", campId = "cCustom", expectText = "据点：铁矿基地 (120, -340) >", forbid = "据点：据点" },
        { lang = "en-US", campId = "cCustom", expectText = "Camp: 铁矿基地 (120, -340) >", forbid = "Camp: Base" },
    }) do
        local h = newPanelHarness()
        local pawn = h.makePawn("CampBarPawn_" .. case.lang .. "_" .. case.campId)
        local pc = h.makePC("CampBarPC_" .. case.lang .. "_" .. case.campId, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = case.campId }
        local view = dashboard.goalConsole(snap, {}, {
            lang = case.lang,
            automation = true,
            campId = case.campId,
        })
        panel.show(ctx, { lang = case.lang, content = view })
        local foundExpected = false
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            if w._cls:find("TextBlock", 1, true) then
                local txt = tostring(w._text or "")
                assert(not txt:find(case.forbid, 1, true),
                    ("top bar doubled prefix '%s' in '%s'"):format(case.forbid, txt))
                if txt == case.expectText then
                    foundExpected = true
                end
            end
        end
        assert(foundExpected, ("expected top bar camp pill '%s' in %s"):format(case.expectText, case.lang))
        panel.close(ctx)
    end
end)

test("Expedition Pal visibility, missionLabel (GetTeamMissionName + guard/cache/reset), readExpeditions & Card 1 rendering", function()
    game.resetCaches()
    local panel = require("industrial_panel")
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local function valid() return true end
    local function asName(v) return { ToString = function() return v end } end
    local function guid(a, b, c, d) return { A = a, B = b or 0, C = c or 0, D = d or 0 } end
    local function remoteParam(v) return { get = function() return v end } end
    local function approxColor(actual, r, g, b)
        assert(actual ~= nil, "expected color table")
        assert(math.abs(actual.R - r / 255) < 0.01 and math.abs(actual.G - g / 255) < 0.01 and math.abs(actual.B - b / 255) < 0.01,
            ("color mismatch: got (%.3f,%.3f,%.3f) expected (%.3f,%.3f,%.3f)"):format(
                actual.R or -1, actual.G or -1, actual.B or -1, r / 255, g / 255, b / 255))
    end
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end

    local okRun, errRun = pcall(function()
        FName = asName
        local missionCalls = 0
        local missionNames = {
            Mission_ForestCave = "森林洞穴远征",
        }
        local palNames = {
            Anubis = "阿努比斯",
            JetDragon = "空涡龙",
        }
        local tribeMap = {
            [42] = "Anubis",
            [99] = "JetDragon",
        }
        local nowTicks = (os.time() + 62135596800) * 10000000
        local startTicks = nowTicks - 300 * 10000000
        local completeTicks = nowTicks + 900 * 10000000

        local uiUtil = {
            IsValid = valid,
            GetTeamMissionName = function(_, _, fname, out)
                missionCalls = missionCalls + 1
                local key = fname:ToString()
                if missionNames[key] then
                    out.OutMissionName = asName(missionNames[key])
                end
            end,
            GetDisplayNickName = function(_, _, fname, _, out)
                local key = fname:ToString()
                if palNames[key] then
                    out.OutNickName = asName(palNames[key])
                end
            end,
        }
        local palUtil = {
            IsValid = valid,
            GetCharacterIDFromTribeID = function(_, tid)
                return asName(tribeMap[tid] or "None")
            end,
            GetItemRecipeDataTableAccess = function() return { IsValid = valid } end,
        }
        local mathLib = {
            IsValid = valid,
            UtcNow = function() return { Ticks = nowTicks } end,
        }
        local masterDataUtil = {
            IsValid = valid,
            GetItemRecipeDataTableAccess = function() return { IsValid = valid } end,
        }
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalUIUtility" then return uiUtil end
            if path == "/Script/Pal.Default__PalUtility" then return palUtil end
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterDataUtil end
            if path == "/Script/Engine.Default__KismetMathLibrary" then return mathLib end
            return nil
        end

        -- 1. game.missionLabel: invalid-PC guard, GetTeamMissionName, cache, and resetCaches
        local invalidCtx = { pc = { IsValid = function() return false end } }
        equal(game.missionLabel(invalidCtx, "Mission_ForestCave"), "Mission_ForestCave")
        equal(game.missionLabel({}, "Mission_ForestCave"), "Mission_ForestCave")
        equal(missionCalls, 0)

        local validCtx = { pc = { IsValid = valid } }
        equal(game.missionLabel(validCtx, "Mission_ForestCave"), "森林洞穴远征")
        equal(missionCalls, 1)
        equal(game.missionLabel(validCtx, "Mission_ForestCave"), "森林洞穴远征")
        equal(missionCalls, 1) -- served from missionLabelCache

        missionNames.Mission_ForestCave = "森林洞穴远征(刷新)"
        game.resetCaches()
        equal(game.missionLabel(validCtx, "Mission_ForestCave"), "森林洞穴远征(刷新)")
        equal(missionCalls, 2)

        -- 2. readExpeditions via game.snapshot: AssignedInfo.RepInfoArray.Items, NickName + GetCharacterIDFromTribeID fallback,
        --    MissionStartDateTime/MissionCompleteDateTime -> remainSeconds/progress, zero raw UObjects retained
        local guildGuid = guid(910)
        local campGuid = guid(11)
        local expGuid = guid(201)
        local baseModel = {
            IsValid = valid,
            IsAvailable = valid,
            GetGroupIdBelongTo = function() return guildGuid end,
            GetBaseCampName = function() return asName("矿场据点") end,
            GetTransform = function() return { Translation = { X = -167230, Y = 96430, Z = 100 } } end,
        }
        local repItems = {
            remoteParam({ IndividualInfo = { NickName = asName(" 小火狐 "), Strength = 1200, TribeId = 42 } }),
            { IndividualInfo = { NickName = asName(""), Strength = 2500, TribeId = 42 } },
            { IndividualInfo = { NickName = asName("None"), Strength = 3300, TribeId = 99 } },
        }
        local expModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return expGuid end,
            GetModelInstanceId = function() return expGuid end,
            State = 2,
            TargetMissionId = asName("Mission_ForestCave"),
            AssignedInfo = {
                IsValid = valid,
                RepInfoArray = { Items = repItems },
            },
            MissionStartDateTime = { Ticks = startTicks },
            MissionCompleteDateTime = { Ticks = completeTicks },
        }
        local snapCtx = {
            pc = { IsValid = valid },
            guild = game.guid(guildGuid),
            playerState = {
                GuildBelongTo = { BaseCampIds = { campGuid } },
                GetTechnologyData = function() return { IsValid = valid } end,
            },
            baseManager = {
                TryGetModel = function(_, _, res) res.OutModel = baseModel; return true end,
            },
            mapManager = {
                FindConcreteModel = function(_, id) return id.A == 201 and expModel or nil end,
                FindModel = function() return { IsValid = valid } end,
            },
        }
        FindAllOf = function(cls)
            if cls == "PalMapObjectCharacterTeamMissionModel" then return { expModel } end
            return {}
        end

        local snap = game.snapshot(snapCtx)
        equal(#snap.camps, 1)
        equal(snap.camps[1].mapX, -134)
        equal(snap.camps[1].mapY, -94)
        equal(#snap.expeditions, 1)
        local exp = snap.expeditions[1]
        equal(exp.state, 2)
        equal(exp.targetMissionId, "Mission_ForestCave")
        equal(exp.assignedCount, 3)
        equal(exp.totalStrength, 7000)
        equal(#exp.assignedPals, 3)
        equal(exp.assignedPals[1], "小火狐")
        equal(exp.assignedPals[2], "阿努比斯")
        equal(exp.assignedPals[3], "空涡龙")
        for _, palName in ipairs(exp.assignedPals) do
            equal(type(palName), "string") -- zero raw UObjects retained in assignedPals
        end
        equal(exp.totalSeconds, 1200)
        equal(exp.remainSeconds, 900)
        assert(type(exp.progress) == "number" and math.abs(exp.progress - 0.25) < 0.001,
            "expected progress ~0.25, got " .. tostring(exp.progress))
        equal(exp.AssignedInfo, nil)
        equal(exp.MissionStartDateTime, nil)
        equal(exp.MissionCompleteDateTime, nil)

        -- 3. Card 1 renders kind == "expedition" rows: expState == 2 cyan, expState == 3 amber, NO fake SAN
        for _, lang in ipairs({ "zh-CN", "en-US" }) do
            local en = lang == "en-US"
            local h = newPanelHarness()
            local pawn = h.makePawn("ExpCardPawn_" .. lang)
            local pc = h.makePC("ExpCardPC_" .. lang, pawn, false)
            local uiCtx = { pc = pc, pawn = pawn, currentCamp = "c1" }
            local uiSnap = {
                camps = { { id = "c1", name = en and "Mine Base" or "矿场据点", mapX = -134, mapY = -94, stock = {} } },
                campById = { c1 = { id = "c1", name = en and "Mine Base" or "矿场据点", mapX = -134, mapY = -94, stock = {} } },
                stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
                unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
            }
            local view = dashboard.goalConsole(uiSnap, {}, {
                lang = lang,
                automation = true,
                campId = "c1",
                dispatchedPals = {
                    {
                        kind = "expedition",
                        expState = 2,
                        name = en and "Fox +2" or "小火狐 等3只",
                        target = en and "Forest Cave" or "森林洞穴远征",
                        stateLabel = en and "15m left" or "剩余15分",
                        sanity = 99, -- must NEVER display fake SAN for expedition rows
                    },
                    {
                        kind = "expedition",
                        expState = 3,
                        name = en and "Anubis +1" or "阿努比斯 等2只",
                        target = en and "Volcano Cavern" or "火山洞窟远征",
                        stateLabel = en and "Claim Rewards" or "待领奖",
                        sanity = 80, -- must NEVER display fake SAN for expedition rows
                    },
                    {
                        kind = "work",
                        name = en and "Jormuntide" or "腾炎龙",
                        target = en and "Furnace" or "电气炉",
                        suitLabel = en and "Kindling" or "生火",
                        rank = 4,
                        sanity = 88,
                        stateLabel = en and "Working" or "作业中",
                    },
                },
            })
            panel.show(uiCtx, { lang = lang, content = view })
            local card1Labels = {}
            local foundExp2Stripe, foundExp3Stripe = false, false
            local foundExp2Status, foundExp3Status = false, false
            local foundWorkSan = false
            for _, s in ipairs(h.activeWidgets()) do
                local w = s._widget
                if s.x >= 1110 and s.x + s.w <= 1680 and s.y >= 370 and s.y <= 500 then
                    if w._cls:find("Border", 1, true) and s.x == 1112 and s.w == 4 and s.h == 38 then
                        if s.y == 374 then
                            approxColor(w._brushColor, 76, 224, 246) -- palette.accent (cyan)
                            foundExp2Stripe = true
                        elseif s.y == 415 then
                            approxColor(w._brushColor, 255, 204, 108) -- palette.warning (amber)
                            foundExp3Stripe = true
                        end
                    elseif w._cls:find("TextBlock", 1, true) then
                        local txt = tostring(w._text or "")
                        for _, o in ipairs(card1Labels) do
                            assert(not boxesOverlap(s, o),
                                ("card1:%s overlapping labels '%s' / '%s'"):format(lang, txt, tostring(o._widget._text)))
                        end
                        card1Labels[#card1Labels + 1] = s
                        if s.y >= 374 and s.y < 415 then
                            assert(not txt:find("SAN", 1, true), "expState=2 row must NOT render fake SAN: " .. txt)
                            if s.x == 1502 then
                                approxColor(w._color.SpecifiedColor, 76, 224, 246)
                                foundExp2Status = true
                            end
                        elseif s.y >= 415 and s.y < 456 then
                            assert(not txt:find("SAN", 1, true), "expState=3 row must NOT render fake SAN: " .. txt)
                            if s.x == 1502 then
                                approxColor(w._color.SpecifiedColor, 255, 204, 108)
                                foundExp3Status = true
                            end
                        elseif s.y >= 456 and s.y < 497 and s.x == 1502 then
                            assert(txt:find("SAN 88%%", 1) ~= nil, "normal work row should still render SAN 88%")
                            foundWorkSan = true
                        end
                    end
                end
            end
            assert(foundExp2Stripe and foundExp2Status, "expState=2 cyan stripe & status must render in " .. lang)
            assert(foundExp3Stripe and foundExp3Status, "expState=3 amber stripe & status must render in " .. lang)
            assert(foundWorkSan, "normal worker SAN must render in " .. lang)
            panel.close(uiCtx)
        end
    end)

    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
    game.resetCaches()
    if not okRun then error(errRun, 0) end
end)

test("Healthy-vs-blocked goalMod.evaluate and Card 2 Red (error) vs Amber (warn) rendering in zh-CN & en-US", function()
    local goalMod = require("industrial_goal")
    local panel = require("industrial_panel")
    local function approxColor(actual, r, g, b)
        assert(actual ~= nil, "expected color table")
        assert(math.abs(actual.R - r / 255) < 0.01 and math.abs(actual.G - g / 255) < 0.01 and math.abs(actual.B - b / 255) < 0.01,
            ("color mismatch: got (%.3f,%.3f,%.3f) expected (%.3f,%.3f,%.3f)"):format(
                actual.R or -1, actual.G or -1, actual.B or -1, r / 255, g / 255, b / 255))
    end
    local function boxesOverlap(a, b)
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
    end

    -- 1. goalMod.evaluate keeps prerequisite, pending > 0 (non-hard-fault), and paused access as "running" (never "blocked")
    local snap = {
        camps = { { id = "c1", name = "Main", stock = { Ingot = 0, Nail = 0, Cement = 0, Circuit = 0 } } },
        campById = { c1 = { id = "c1", name = "Main", stock = { Ingot = 0, Nail = 0, Cement = 0, Circuit = 0 } } },
        stock = { Ingot = 0, Nail = 0, Cement = 0, Circuit = 0 },
        pending = { Ingot = 0, Nail = 10, Cement = 0, Circuit = 5 },
        stations = {},
        recipes = {},
    }
    local goals = {
        { id = "*:Ingot", campId = "*", itemId = "Ingot", target = 20, enabled = true },
        { id = "*:Nail", campId = "*", itemId = "Nail", target = 20, enabled = true },
        { id = "*:Cement", campId = "*", itemId = "Cement", target = 20, enabled = true },
        { id = "*:Circuit", campId = "*", itemId = "Circuit", target = 20, enabled = true },
    }
    local runtime = goalMod.newRuntimeState()
    runtime.goalDiagnostics = {
        ["*:Ingot"] = { code = "prerequisite", detail = "Mining Ore" },
        ["*:Nail"] = { code = "materials", detail = "Short of Ingot while 10 already queued" },
        ["*:Cement"] = { code = "access", detail = "Automation paused" },
        ["*:Circuit"] = { code = "energy", detail = "Furnace has no power" },
    }

    local pausedRes = goalMod.evaluate(snap, goals, runtime, { automation = false })
    equal(pausedRes.rows[1].state, "running") -- prerequisite -> never blocked
    equal(pausedRes.rows[2].state, "running") -- pending > 0 + non-hard-fault -> never blocked
    equal(pausedRes.rows[3].state, "running") -- paused access -> never blocked
    equal(pausedRes.rows[4].state, "blocked") -- pending > 0 + hard runtime fault (energy) -> blocked

    -- With automation = true, access with pending == 0 becomes blocked; prerequisite & pending non-hard-fault stay running
    local activeRes = goalMod.evaluate(snap, goals, runtime, { automation = true })
    equal(activeRes.rows[1].state, "running")
    equal(activeRes.rows[2].state, "running")
    equal(activeRes.rows[3].state, "blocked")
    equal(activeRes.rows[4].state, "blocked")

    -- 2. Card 2 renders severity == "warn" in amber and severity == "error" in red with zero overlap in zh-CN & en-US
    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local en = lang == "en-US"
        local h = newPanelHarness()
        local pawn = h.makePawn("Card2Pawn_" .. lang)
        local pc = h.makePC("Card2PC_" .. lang, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }

        -- 2a. Warn-only Card 2 -> amber frame, amber title, amber stripe & warnBg button
        local warnView = dashboard.goalConsole(snap, {}, {
            lang = lang,
            automation = false,
            campId = "c1",
            needsReview = false,
            exceptions = {
                {
                    code = "access",
                    severity = "warn",
                    title = en and "Paused" or "自动运行已暂停",
                    detail = en and "Resume auto-run to continue" or "恢复自动运行后继续派单",
                },
            },
        })
        panel.show(ctx, { lang = lang, content = warnView })
        local foundAmberCardBorder, foundAmberTitle, foundAmberStripe, foundWarnBgBtn = false, false, false, false
        local warnLabels, warnInteractives = {}, {}
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            if s.x >= 1090 and s.x + s.w <= 1695 and s.y >= 618 and s.y <= 920 then
                if w._cls:find("Border", 1, true) then
                    if s.x == 1092 and s.y == 620 and s.w == 600 and s.h == 296 then
                        approxColor(w._brushColor, 255, 204, 108) -- palette.warning (amber)
                        foundAmberCardBorder = true
                    elseif s.x == 1112 and s.y == 680 and s.w == 4 and s.h == 40 then
                        approxColor(w._brushColor, 255, 204, 108)
                        foundAmberStripe = true
                    end
                elseif w._cls:find("Button", 1, true) then
                    for _, o in ipairs(warnInteractives) do
                        assert(not boxesOverlap(s, o), "card2_warn:" .. lang .. " overlapping buttons")
                    end
                    warnInteractives[#warnInteractives + 1] = s
                    if s.x == 1112 and s.y == 680 and s.w == 560 and s.h == 40 then
                        approxColor(w._bgColor, 62, 46, 30) -- palette.warnBg
                        foundWarnBgBtn = true
                    end
                elseif w._cls:find("TextBlock", 1, true) then
                    for _, o in ipairs(warnLabels) do
                        assert(not boxesOverlap(s, o), "card2_warn:" .. lang .. " overlapping labels")
                    end
                    warnLabels[#warnLabels + 1] = s
                    if s.x == 1112 and s.y == 634 then
                        approxColor(w._color.SpecifiedColor, 255, 204, 108)
                        foundAmberTitle = true
                    end
                end
            end
        end
        assert(foundAmberCardBorder and foundAmberTitle and foundAmberStripe and foundWarnBgBtn,
            "card2_warn:" .. lang .. " must render amber card/title/stripe/warnBg")

        -- 2b. Mixed error + warn Card 2 -> red card frame & title; row 1 red (error), row 2 amber (warn), zero overlap
        local mixedView = dashboard.goalConsole(snap, {}, {
            lang = lang,
            automation = true,
            campId = "c1",
            needsReview = false,
            exceptions = {
                {
                    code = "energy",
                    severity = "error",
                    title = en and "No Power" or "设备缺电",
                    detail = en and "Electric Furnace waiting for generator" or "电气炉等待发电帕鲁供电",
                },
                {
                    code = "busy",
                    severity = "warn",
                    title = en and "Station Busy" or "工位繁忙",
                    detail = en and "Waiting for current batch to finish" or "等待当前批次完成后自动续单",
                },
            },
        })
        panel.show(ctx, { lang = lang, content = mixedView })
        local foundRedCardBorder, foundRedTitle = false, false
        local foundErrRowStripe, foundErrRowBtn, foundErrRowTitle = false, false, false
        local foundWarnRowStripe, foundWarnRowBtn, foundWarnRowTitle = false, false, false
        local mixLabels, mixInteractives = {}, {}
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            if s.x >= 1090 and s.x + s.w <= 1695 and s.y >= 618 and s.y <= 920 then
                if w._cls:find("Border", 1, true) then
                    if s.x == 1092 and s.y == 620 and s.w == 600 and s.h == 296 then
                        approxColor(w._brushColor, 250, 71, 82) -- palette.danger (red)
                        foundRedCardBorder = true
                    elseif s.x == 1112 and s.y == 680 and s.w == 4 and s.h == 40 then
                        approxColor(w._brushColor, 250, 71, 82) -- error stripe red
                        foundErrRowStripe = true
                    elseif s.x == 1112 and s.y == 726 and s.w == 4 and s.h == 40 then
                        approxColor(w._brushColor, 255, 204, 108) -- warn stripe amber
                        foundWarnRowStripe = true
                    end
                elseif w._cls:find("Button", 1, true) then
                    for _, o in ipairs(mixInteractives) do
                        assert(not boxesOverlap(s, o), "card2_mixed:" .. lang .. " overlapping buttons")
                    end
                    mixInteractives[#mixInteractives + 1] = s
                    if s.x == 1112 and s.y == 680 and s.w == 560 and s.h == 40 then
                        approxColor(w._bgColor, 61, 13, 20) -- palette.dangerBg
                        foundErrRowBtn = true
                    elseif s.x == 1112 and s.y == 726 and s.w == 560 and s.h == 40 then
                        approxColor(w._bgColor, 62, 46, 30) -- palette.warnBg
                        foundWarnRowBtn = true
                    end
                elseif w._cls:find("TextBlock", 1, true) then
                    for _, o in ipairs(mixLabels) do
                        assert(not boxesOverlap(s, o),
                            ("card2_mixed:%s overlapping labels '%s' / '%s'"):format(lang, tostring(w._text), tostring(o._widget._text)))
                    end
                    mixLabels[#mixLabels + 1] = s
                    if s.x == 1112 and s.y == 634 then
                        approxColor(w._color.SpecifiedColor, 250, 71, 82)
                        foundRedTitle = true
                    elseif s.x == 1126 and s.y == 689 then
                        approxColor(w._color.SpecifiedColor, 250, 71, 82)
                        foundErrRowTitle = true
                    elseif s.x == 1126 and s.y == 735 then
                        approxColor(w._color.SpecifiedColor, 255, 204, 108)
                        foundWarnRowTitle = true
                    end
                end
            end
        end
        assert(foundRedCardBorder and foundRedTitle, "card2_mixed:" .. lang .. " must render red frame & title")
        assert(foundErrRowStripe and foundErrRowBtn and foundErrRowTitle, "card2_mixed:" .. lang .. " error row must be red")
        assert(foundWarnRowStripe and foundWarnRowBtn and foundWarnRowTitle, "card2_mixed:" .. lang .. " warn row must be amber")

        -- Steady-state redraw: 0 ClearChildren, 0 StaticConstructObject, 0 StaticFindObject
        h.resetCounts()
        panel.show(ctx, { lang = lang, content = mixedView })
        equal(h.counts.clearChildren, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.staticFind, 0)

        panel.close(ctx)
    end
end)

test("6-tier UTF-8 tolerant search (goalMod.normalizeSearchQuery & goalMod.scoreSearchMatch)", function()
    local goalMod = require("industrial_goal")

    -- normalizeSearchQuery checks
    local qPunct = goalMod.normalizeSearchQuery("钉子'")
    equal(qPunct.rawEmpty, false)
    equal(qPunct.compact, "钉子")
    equal(qPunct.cjkCore, "钉子")

    local qSpaced = goalMod.normalizeSearchQuery("金属 锭")
    equal(qSpaced.compact, "金属锭")
    equal(#qSpaced.tokens, 2)

    local qMixed = goalMod.normalizeSearchQuery("钉子abc")
    equal(qMixed.compact, "钉子abc")
    equal(qMixed.cjkCore, "钉子")

    local qEmpty = goalMod.normalizeSearchQuery("   ")
    equal(qEmpty.rawEmpty, true)
    equal(goalMod.scoreSearchMatch(qEmpty, "钉子", "Nail"), 1)

    -- Tier 1: Exact (100) after punctuation/space normalization
    equal(goalMod.scoreSearchMatch("钉子'", "钉子", "Nail"), 100)
    equal(goalMod.scoreSearchMatch("金属 锭", "金属锭", "CopperIngot"), 100)
    equal(goalMod.scoreSearchMatch(qPunct, "钉子", "Nail"), 100) -- pre-normalized query table

    -- Tier 2: Prefix (80) & Tier 3: Substring (60) & Tier 4: Multi-token AND (50)
    equal(goalMod.scoreSearchMatch("金属", "金属锭", "CopperIngot"), 80)
    equal(goalMod.scoreSearchMatch("属锭", "金属锭", "CopperIngot"), 60)
    equal(goalMod.scoreSearchMatch("锭 金属", "金属锭", "CopperIngot"), 50)

    -- Tier 5a: CJK-core exact (48) / substring (45) with IME/ASCII noise
    equal(goalMod.scoreSearchMatch("钉子abc", "钉子", "Nail"), 48)
    equal(goalMod.scoreSearchMatch("金属abc", "金属锭", "CopperIngot"), 45)

    -- Tier 5b: Ordered UTF-8 subsequence (35)
    equal(goalMod.scoreSearchMatch("金锭", "金属锭", "CopperIngot"), 35)

    -- Tier 6: CJK bigram / >=50% char overlap fallback (>0, in 10..29)
    local t6Score = goalMod.scoreSearchMatch("钉子啊", "钉子", "Nail")
    assert(t6Score > 0 and t6Score >= 10 and t6Score <= 29,
        "expected Tier 6 score in 10..29 for '钉子啊' on '钉子', got " .. tostring(t6Score))

    -- Unrelated query -> 0
    equal(goalMod.scoreSearchMatch("水泥", "钉子", "Nail"), 0)

    -- Invalid UTF-8 bytes -> never crashes, degrades cleanly to ASCII fallback
    local okBad1, normBad = pcall(goalMod.normalizeSearchQuery, "\255\254\128")
    assert(okBad1 and type(normBad) == "table", "invalid UTF-8 bytes must not crash normalizeSearchQuery")
    local okBad2, scoreBad = pcall(goalMod.scoreSearchMatch, "\255\254\128", "钉子", "Nail")
    assert(okBad2 and scoreBad == 1, "invalid UTF-8 bytes with empty normalized query must fall back to default candidates (score 1)")
    local okBad3, scoreAsciiFallback = pcall(goalMod.scoreSearchMatch, "ingot\255", "金属锭", "CopperIngot")
    assert(okBad3 and scoreAsciiFallback == 60, "ASCII fallback on malformed UTF-8 should match CopperIngot substring")
end)

test("Pure-Lua panel.isSearchBoxActive() transitions cleanly across focus/blur/modal/close with 0 UObject / StaticFindObject calls", function()
    local panel = require("industrial_panel")
    local h = newPanelHarness()
    local pawn = h.makePawn("SearchFocusPawn")
    local pc = h.makePC("SearchFocusPC", pawn, false)
    local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }
    local snap = {
        camps = { { id = "c1", name = "主基地", stock = {} } },
        campById = { c1 = { id = "c1", name = "主基地", stock = {} } },
        stock = {}, pending = {}, queued = {}, buffered = {}, inTransit = {},
        unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
    }
    local baseView = dashboard.goalConsole(snap, {}, { lang = "zh-CN", automation = true, campId = "c1" })

    local uobjCalls = 0
    local function assertPureLuaQuery(expected, label)
        h.resetCounts()
        uobjCalls = 0
        local oldSF, oldFA, oldFF, oldSC = StaticFindObject, FindAllOf, FindFirstOf, StaticConstructObject
        StaticFindObject = function() error("StaticFindObject called inside isSearchBoxActive (" .. label .. ")") end
        FindAllOf = function() error("FindAllOf called inside isSearchBoxActive (" .. label .. ")") end
        FindFirstOf = function() error("FindFirstOf called inside isSearchBoxActive (" .. label .. ")") end
        StaticConstructObject = function() error("StaticConstructObject called inside isSearchBoxActive (" .. label .. ")") end
        local ok, got = pcall(panel.isSearchBoxActive)
        StaticFindObject, FindAllOf, FindFirstOf, StaticConstructObject = oldSF, oldFA, oldFF, oldSC
        assert(ok, "isSearchBoxActive threw during " .. label .. ": " .. tostring(got))
        equal(got, expected)
        equal(h.counts.staticFind, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.getAllWidgetsOfClass, 0)
        equal(h.counts.slotAsCanvasSlot, 0)
        equal(uobjCalls, 0)
    end

    -- 1. Panel closed -> false
    assertPureLuaQuery(false, "closed_initial")

    -- 2. Panel opened (search box not focused) -> false
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    -- Instrument all EditableTextBox HasKeyboardFocus methods to catch any stray UObject call
    for _, s in ipairs(h.activeWidgets()) do
        local w = s._widget
        if w._cls:find("EditableTextBox", 1, true) then
            local origHasFocus = w.HasKeyboardFocus
            w.HasKeyboardFocus = function(self)
                uobjCalls = uobjCalls + 1
                return origHasFocus(self)
            end
        end
    end
    assertPureLuaQuery(false, "open_unfocused")

    -- 3. focusSearch -> true
    equal(panel.focusSearch(ctx), true)
    assertPureLuaQuery(true, "after_focusSearch")

    -- 4. focusTarget -> false
    equal(panel.focusTarget(ctx), true)
    assertPureLuaQuery(false, "after_focusTarget")

    -- 5. focusSearch -> true, then clearTextFocus -> false
    equal(panel.focusSearch(ctx), true)
    assertPureLuaQuery(true, "refocus_before_clear")
    panel.clearTextFocus(ctx)
    assertPureLuaQuery(false, "after_clearTextFocus")

    -- 6. focusSearch -> true, then modalOverlayActive via reviewModal -> false (even if focusSearch is called while modal is up)
    equal(panel.focusSearch(ctx), true)
    assertPureLuaQuery(true, "refocus_before_modal")
    local modalView = dashboard.goalConsole(snap, {}, {
        lang = "zh-CN",
        automation = false,
        campId = "c1",
        needsReview = true,
        reviewModal = { canAcknowledge = true, items = {} },
    })
    panel.show(ctx, { lang = "zh-CN", content = modalView })
    assertPureLuaQuery(false, "during_modalOverlayActive")
    panel.focusSearch(ctx)
    assertPureLuaQuery(false, "focusSearch_during_modalOverlayActive")

    -- 7. Dismiss modal -> resyncs live Slate focus (true), clearTextFocus -> false, refocus -> true, close -> false
    panel.show(ctx, { lang = "zh-CN", content = baseView })
    assertPureLuaQuery(true, "after_modal_closed_resyncs_focus")
    panel.clearTextFocus(ctx)
    assertPureLuaQuery(false, "after_modal_closed_and_cleared")
    equal(panel.focusSearch(ctx), true)
    assertPureLuaQuery(true, "refocus_before_close")
    panel.close(ctx)
    assertPureLuaQuery(false, "after_close")
end)

test("Review fixes: live FDateTime Subtract_DateTimeDateTime countdown, punctuation-only query fallback, and infinity coord guard", function()
    local goalMod = require("industrial_goal")
    -- 1. Punctuation-only queries return score 1 (default candidates) instead of empty list
    equal(goalMod.scoreSearchMatch("'", "钉子", "MachineParts"), 1)
    equal(goalMod.scoreSearchMatch("，。", "钉子", "MachineParts"), 1)
    equal(goalMod.scoreSearchMatch(" - ", "金属锭", "CopperIngot"), 1)

    -- 2. worldToMapCoords rejects +/-infinity cleanly
    local ix, iy = game.worldToMapCoords(math.huge, 0)
    equal(ix, nil)
    equal(iy, nil)
    local nx, ny = game.worldToMapCoords(0, -math.huge)
    equal(nx, nil)
    equal(ny, nil)

    -- 3. Live UE5 FDateTime (opaque struct with NO .Ticks field) via UKismetMathLibrary::Subtract_DateTimeDateTime + GetTotalSeconds
    local savedFindAll, savedStaticFind = _G.FindAllOf, _G.StaticFindObject
    local savedFName = _G.FName
    local okRun, errRun = pcall(function()
        game.resetCaches()
        local valid = function() return true end
        local campGuid = { A = 0x11111111, B = 0x22222222, C = 0x33333333, D = 0x44444444 }
        local expGuid = { A = 0x55555555, B = 0x66666666, C = 0x77777777, D = 0x88888888 }
        local guildGuid = { A = 1, B = 1, C = 1, D = 1 }
        local startOpaque = { _sec = 1000 } -- intentionally NO .Ticks field!
        local completeOpaque = { _sec = 2200 } -- 1200s total
        local utcNowBad = { _sec = 1000 + 28800 } -- simulate timezone offset (+8h) out of window -> triggers Now() fallback
        local localNowGood = { _sec = 1480 } -- 480s elapsed, 720s remaining -> 40% progress
        local mathLib = {
            IsValid = valid,
            UtcNow = function() return utcNowBad end,
            Now = function() return localNowGood end,
            Subtract_DateTimeDateTime = function(_, a, b) return { _diff = (a._sec or 0) - (b._sec or 0) } end,
            GetTotalSeconds = function(_, span) return span._diff end,
        }
        local campModel = {
            IsValid = valid,
            IsAvailable = valid,
            GetGroupIdBelongTo = function() return guildGuid end,
            GetId = function() return campGuid end,
            GetBaseCampName = function() return { ToString = function() return "BaseCamp" end } end,
            GetTransform = function() return { Translation = { X = -167230, Y = 96430, Z = 100 } } end,
            ModuleMap = {},
        }
        local expModel = {
            IsValid = valid,
            bDisposed = false,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return expGuid end,
            GetModelInstanceId = function() return expGuid end,
            State = 2,
            TargetMissionId = { ToString = function() return "DUNGEON_GRASS" end },
            MissionStartDateTime = startOpaque,
            MissionCompleteDateTime = completeOpaque,
            AssignedInfo = {
                IsValid = valid,
                RepInfoArray = { Items = {} },
            },
        }
        local palUtil = {
            IsValid = valid,
            GetItemIDManager = function() return { IsValid = valid } end,
            GetMasterDataTableAccess_ItemRecipe = function() return nil end,
        }
        local masterUtil = {
            IsValid = valid,
            GetItemRecipeDataTableAccess = function()
                return { IsValid = valid, GetRowNames = function() return {} end }
            end,
        }
        _G.FName = function(s) return { ToString = function() return tostring(s) end } end
        _G.StaticFindObject = function(path)
            if path == "/Script/Engine.Default__KismetMathLibrary" then return mathLib end
            if path == "/Script/Pal.Default__PalUtility" then return palUtil end
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterUtil end
            return nil
        end
        _G.FindAllOf = function(cls)
            if cls == "PalMapObjectCharacterTeamMissionModel" then return { expModel } end
            return {}
        end
        local snap = game.snapshot({
            pc = { IsValid = valid },
            guild = game.guid(guildGuid),
            playerState = {
                GuildBelongTo = { BaseCampIds = { campGuid } },
                GetTechnologyData = function() return { IsValid = valid } end,
            },
            baseManager = {
                TryGetModel = function(_, _, res) res.OutModel = campModel; return true end,
            },
            mapManager = {
                FindConcreteModel = function(_, id) return id.A == 0x55555555 and expModel or nil end,
                FindModel = function() return { IsValid = valid } end,
            },
        })
        equal(#snap.expeditions, 1)
        local e = snap.expeditions[1]
        equal(e.totalSeconds, 1200)
        equal(e.remainSeconds, 720)
        assert(math.abs((e.progress or 0) - 0.4) < 1e-6, "expected 0.4 progress via Subtract_DateTimeDateTime + Now() fallback")
    end)
    _G.FindAllOf, _G.StaticFindObject, _G.FName = savedFindAll, savedStaticFind, savedFName
    game.resetCaches()
    assert(okRun, errRun)
end)

-- Shared mocked UE4SS runtime harness for end-to-end PalIndustrialController/Scripts/main.lua tests
local function newMainHarness(opts)
    opts = opts or {}
    local panel = require("industrial_panel")
    local goalMod = require("industrial_goal")
    game.resetCaches()
    if panel.resetCaches then panel.resetCaches() end

    local saved = {
        Key = _G.Key,
        ModifierKey = _G.ModifierKey,
        RegisterHook = _G.RegisterHook,
        RegisterKeyBind = _G.RegisterKeyBind,
        RegisterLoadMapPreHook = _G.RegisterLoadMapPreHook,
        LoopAsync = _G.LoopAsync,
        ExecuteInGameThread = _G.ExecuteInGameThread,
        ExecuteWithDelay = _G.ExecuteWithDelay,
        FindAllOf = _G.FindAllOf,
        FindFirstOf = _G.FindFirstOf,
        StaticFindObject = _G.StaticFindObject,
        StaticConstructObject = _G.StaticConstructObject,
        FName = _G.FName,
        FText = _G.FText,
        print = _G.print,
        clock = os.clock,
        gameSnapshot = game.snapshot,
        gameCreatePreviewStepper = game.createPreviewStepper,
    }

    local tempBase = temporaryPath()
    os.remove(tempBase)
    local scriptsDir = tempBase .. "\\Scripts"
    assert(os.execute('mkdir "' .. scriptsDir .. '" >NUL 2>&1'), "failed to create temp dir: " .. scriptsDir)

    local ph = newPanelHarness()
    local panelStaticFind = _G.StaticFindObject
    local panelStaticConstruct = _G.StaticConstructObject

    local function valid() return true end
    local function asName(v) return { ToString = function() return tostring(v) end } end
    local function mkGuid(a, b, c, d) return { A = a, B = b or 0, C = c or 0, D = d or 0 } end

    local fakeClock = 100.0
    local logs = {}
    local keyBinds = {}
    local keyDown = {}
    local hookMode = opts.hookMode == true
    local hudTickHook = nil
    local loadMapHook = nil
    local loopCb = nil
    local delayedQueue = {}
    local offThreadCalls = {
        registerKeyBind = 0,
        loopAsync = 0,
        executeWithDelay = 0,
        executeInGameThread = 0,
    }
    local stats = {
        syncSnapshots = 0,
        slicedSnapshots = 0,
        delayCalls = 0,
        gameThreadCalls = 0,
        registerHookCalls = 0,
    }
    local controls = {
        failNextDelay = false,
        failDelayAlways = false,
        failNextGameThread = false,
        autoYieldOnFind = opts.autoYieldOnFind ~= false,
        yieldStep = 0.006,
    }

    local guildGuid = mkGuid(900)
    local playerGuid = mkGuid(777)
    local world = {
        name = opts.worldName or "TESTWORLD_A",
        guildGuid = guildGuid,
        guildHex = game.guid(guildGuid),
        playerGuid = playerGuid,
        currentCampIndex = 1,
        camps = {},
        chests = {},
        stations = {},
        gatherers = {},
        expeditions = {},
        recipes = opts.recipes or {
            refine_ingot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 2 },
            craft_nail = { Product_Id = "Nail", Product_Count = 2, Material1_Id = "Ingot", Material1_Count = 1 },
        },
        unlocked = opts.unlocked or { refine_ingot = true, craft_nail = true },
        itemNames = opts.itemNames or { Ore = "金属矿石", Ingot = "金属锭", Nail = "钉子", Wood = "木材" },
        stockByCamp = {},
    }

    local function makeWorldCamp(idx, name, stockMap)
        local campGuid = mkGuid(idx)
        local campHex = game.guid(campGuid)
        local baseModel = {
            _valid = true,
            IsValid = function(self) return self._valid end,
            IsAvailable = function(self) return self._valid end,
            GetGroupIdBelongTo = function() return world.guildGuid end,
            GetId = function() return campGuid end,
            GetBaseCampName = function() return asName(name or ("Base" .. idx)) end,
        }
        world.stockByCamp[campHex] = stockMap or {}
        local chestGuid = mkGuid(100 + idx)
        local containerGuid = mkGuid(200 + idx)
        local function buildSlots()
            local slots = {}
            local keys = {}
            for item in pairs(world.stockByCamp[campHex]) do keys[#keys + 1] = item end
            table.sort(keys)
            for _, item in ipairs(keys) do
                local count = world.stockByCamp[campHex][item] or 0
                if count > 0 then
                    slots[#slots + 1] = {
                        IsValid = valid,
                        StackCount = count,
                        ItemId = { StaticId = asName(item) },
                        IsMaxStack = function() return false end,
                        GetSlotId = function() return "slot_" .. item end,
                    }
                end
            end
            if #slots == 0 then
                slots[1] = {
                    IsValid = valid, StackCount = 0, ItemId = { StaticId = asName("None") },
                    IsMaxStack = function() return false end, GetSlotId = function() return "slot_empty" end,
                }
            end
            return slots
        end
        local container = {
            IsValid = valid,
            GetId = function() return { ID = containerGuid } end,
            GetItemStackCount64 = function(_, itemName)
                local id = type(itemName) == "table" and itemName:ToString() or tostring(itemName)
                return world.stockByCamp[campHex][id] or 0
            end,
        }
        setmetatable(container, {
            __index = function(_, k)
                if k == "ItemSlotArray" then return buildSlots() end
            end,
        })
        local chestModel = {
            _valid = true,
            _idA = 100 + idx,
            _campGuid = campGuid,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return chestGuid end,
            GetModelInstanceId = function() return chestGuid end,
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return container end }
            end,
        }
        local entry = {
            idx = idx,
            guid = campGuid,
            hex = campHex,
            name = name or ("Base" .. idx),
            base = baseModel,
            chest = chestModel,
            container = container,
            active = true,
        }
        world.camps[#world.camps + 1] = entry
        world.chests[#world.chests + 1] = chestModel
        return entry
    end

    local function addWorldStation(campEntry, idNum, recipeNames)
        local stGuid = mkGuid(idNum)
        local recipeFNames = {}
        for _, r in ipairs(recipeNames or {}) do recipeFNames[#recipeFNames + 1] = asName(r) end
        local stModel = {
            _valid = true,
            _idA = idNum,
            _campGuid = campEntry.guid,
            _currentRecipe = "None",
            _remain = 0,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return stGuid end,
            GetModelInstanceId = function() return stGuid end,
            RecipeIds = recipeFNames,
            GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
            GetRemainCreateNum = function(self) return self._remain end,
            GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
            IsTransportToStorage = function() return true end,
        }
        world.stations[#world.stations + 1] = stModel
        return stModel
    end

    local initialCamps = opts.camps or { { name = "Alpha", stock = { Ore = 20, Ingot = 10 } } }
    for idx, c in ipairs(initialCamps) do
        makeWorldCamp(idx, c.name, c.stock)
    end
    if opts.stations ~= false then
        addWorldStation(world.camps[1], 301, { "refine_ingot", "craft_nail" })
    end

    local pawn = ph.makePawn("MainTestPawn")
    pawn.K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 0 } end
    local pc = ph.makePC("MainTestPC", pawn, false)
    pc.IsLocalController = valid
    pc.HasAuthority = valid
    pc.GetPlayerUId = function() return world.playerGuid end
    pc.IsInputKeyDown = function(_, fkey)
        local keyName = fkey and fkey.KeyName and fkey.KeyName.ToString and fkey.KeyName:ToString() or nil
        return keyName ~= nil and keyDown[keyName] == true
    end
    local hud = {
        _valid = true,
        IsValid = function(self) return self._valid end,
        PlayerOwner = { get = function() return pc end },
    }
    local hudParam = { get = function() return hud end }

    local gameState = {
        IsValid = valid,
        GetWorldSaveDirectoryName = function() return asName(world.name) end,
    }
    local technology = {
        IsValid = valid,
        IsUnlockCraftRecipe = function(_, fn) return world.unlocked[fn:ToString()] == true end,
        IsDeniedRecipe = function() return false end,
    }
    local guildObj = {
        IsValid = valid,
        GetId = function() return world.guildGuid end,
    }
    setmetatable(guildObj, {
        __index = function(_, k)
            if k == "BaseCampIds" then
                local ids = {}
                for _, c in ipairs(world.camps) do
                    if c.active then ids[#ids + 1] = c.guid end
                end
                return ids
            end
        end,
    })
    local playerState = {
        IsValid = valid,
        GuildBelongTo = guildObj,
        GetTechnologyData = function() return technology end,
    }
    local baseManager = {
        IsValid = valid,
        TryGetModel = function(_, g, out)
            for _, c in ipairs(world.camps) do
                if c.active and c.guid.A == g.A then
                    out.OutModel = c.base
                    return true
                end
            end
            out.OutModel = nil
            return false
        end,
        GetInRangedBaseCamp = function()
            local c = world.camps[world.currentCampIndex]
            return (c and c.active) and c.base or nil
        end,
    }
    local mapManager = {
        IsValid = valid,
        FindConcreteModel = function(_, id)
            for _, c in ipairs(world.camps) do
                if c.active and c.chest._idA == id.A and c.chest._valid then return c.chest end
            end
            for _, s in ipairs(world.stations) do
                if s._idA == id.A and s._valid then return s end
            end
            return nil
        end,
        FindModel = function() return { IsValid = valid } end,
    }
    local palUtil = {
        IsValid = valid,
        GetLocalPlayerState = function() return playerState end,
        GetBaseCampManager = function() return baseManager end,
        GetMapObjectManager = function() return mapManager end,
    }
    local recipeAccess = {
        IsValid = valid,
        GetRowNames = function()
            local names = {}
            for k in pairs(world.recipes) do names[#names + 1] = asName(k) end
            table.sort(names, function(a, b) return a:ToString() < b:ToString() end)
            return names
        end,
        BP_FindRow = function(_, fn, res)
            local row = world.recipes[fn:ToString()]
            if not row then
                if type(res) == "table" then res.bResult = false end
                return nil
            end
            local outRow = { Product_Id = asName(row.Product_Id), Product_Count = row.Product_Count }
            for i = 1, 5 do
                if row["Material" .. i .. "_Id"] then
                    outRow["Material" .. i .. "_Id"] = asName(row["Material" .. i .. "_Id"])
                    outRow["Material" .. i .. "_Count"] = row["Material" .. i .. "_Count"]
                end
            end
            return outRow
        end,
    }
    local masterDataUtil = {
        IsValid = valid,
        GetItemRecipeDataTableAccess = function() return recipeAccess end,
    }
    local uiUtil = {
        IsValid = valid,
        SetEnableCommonUIInput = function(_, _, _, enabled)
            ph.log[#ph.log + 1] = "CommonUI:" .. tostring(enabled)
        end,
        IsControlDown_ForUI = function()
            return keyDown.LeftControl == true or keyDown.RightControl == true
        end,
        IsShiftDown_ForUI = function()
            return keyDown.LeftShift == true or keyDown.RightShift == true
        end,
        GetItemName = function(_, _, fn, out)
            local id = fn:ToString()
            out.outName = asName(world.itemNames[id] or id)
        end,
        GetMapObjectName = function(_, _, fn, out) out.outName = asName(fn:ToString()) end,
        GetDisplayNickName = function(_, _, fn, _, out) out.OutNickName = asName(fn:ToString()) end,
        GetTeamMissionName = function(_, _, fn, out) out.OutMissionName = asName(fn:ToString()) end,
    }
    local convertClass = { _cls = "PalUIConvertItemModel", IsValid = valid }

    local function makeConvertView()
        local boundFactory
        local settings = {
            IsValid = valid,
            SelectRecipe = function(self, id) self._id = type(id) == "table" and id:ToString() or tostring(id) end,
            SetProductNumByInput = function(self, n) self._n = n end,
            GetRecipeId = function(self) return asName(self._id or "None") end,
            GetProductNum = function(self) return self._n or 0 end,
        }
        return {
            IsValid = valid,
            ProductSettingModel = settings,
            Initialize = function(_, factory) boundFactory = factory end,
            CanStartProduction = function() return 0 end,
            UpdateProductSetting_TransportToStorage = function() end,
            StartProduction = function()
                if boundFactory then
                    boundFactory._currentRecipe = settings._id
                    boundFactory._remain = settings._n
                end
            end,
        }
    end

    os.clock = function() return fakeClock end
    _G.print = function(msg) logs[#logs + 1] = tostring(msg) end
    _G.Key = {
        LEFT_MOUSE_BUTTON = 1, F10 = 10, F = 20, G = 21,
        F4 = 22, R = 23, ESCAPE = 24, SPACE_BAR = 25,
    }
    _G.ModifierKey = { CONTROL = 1, SHIFT = 2 }
    local function defaultExecuteWithDelay(ms, fn)
        stats.delayCalls = stats.delayCalls + 1
        offThreadCalls.executeWithDelay = offThreadCalls.executeWithDelay + 1
        if controls.failDelayAlways or controls.failNextDelay then
            controls.failNextDelay = false
            error("simulated ExecuteWithDelay failure")
        end
        delayedQueue[#delayedQueue + 1] = { ms = ms, fn = fn }
    end
    if hookMode then
        _G.RegisterHook = function(sig, cb)
            stats.registerHookCalls = stats.registerHookCalls + 1
            if sig == "/Script/Pal.PalHUDInGame:TickWorldHUDs" then
                hudTickHook = cb
            end
        end
        _G.RegisterKeyBind = function()
            offThreadCalls.registerKeyBind = offThreadCalls.registerKeyBind + 1
            error("RegisterKeyBind must NOT be called in GameThread hookMode")
        end
        _G.LoopAsync = function()
            offThreadCalls.loopAsync = offThreadCalls.loopAsync + 1
            error("LoopAsync must NOT be called in GameThread hookMode")
        end
        _G.ExecuteWithDelay = function()
            stats.delayCalls = stats.delayCalls + 1
            offThreadCalls.executeWithDelay = offThreadCalls.executeWithDelay + 1
            error("ExecuteWithDelay must NOT be called in GameThread hookMode")
        end
        _G.ExecuteInGameThread = function()
            stats.gameThreadCalls = stats.gameThreadCalls + 1
            offThreadCalls.executeInGameThread = offThreadCalls.executeInGameThread + 1
            error("ExecuteInGameThread must NOT be called in GameThread hookMode")
        end
    else
        _G.RegisterHook = nil
        _G.RegisterKeyBind = function(key, modsOrCb, maybeCb)
            offThreadCalls.registerKeyBind = offThreadCalls.registerKeyBind + 1
            keyBinds[key] = type(modsOrCb) == "function" and modsOrCb or maybeCb
        end
        _G.LoopAsync = function(_, cb)
            offThreadCalls.loopAsync = offThreadCalls.loopAsync + 1
            loopCb = cb
        end
        _G.ExecuteInGameThread = function(fn)
            stats.gameThreadCalls = stats.gameThreadCalls + 1
            offThreadCalls.executeInGameThread = offThreadCalls.executeInGameThread + 1
            if controls.failNextGameThread then
                controls.failNextGameThread = false
                error("simulated ExecuteInGameThread failure")
            end
            fn()
        end
        _G.ExecuteWithDelay = defaultExecuteWithDelay
    end
    _G.RegisterLoadMapPreHook = function(cb) loadMapHook = cb end
    _G.FindFirstOf = function(cls)
        if cls == "PalPlayerController" then return pc end
        if cls == "PalGameStateInGame" then return gameState end
        return nil
    end
    _G.FindAllOf = function(cls)
        if controls.autoYieldOnFind then
            fakeClock = fakeClock + controls.yieldStep
        end
        if cls == "PalMapObjectItemChestModel" then
            local list = {}
            for _, c in ipairs(world.camps) do
                if c.active then list[#list + 1] = c.chest end
            end
            return list
        elseif cls == "PalMapObjectConvertItemModel" then
            return world.stations
        elseif cls == "PalMapObjectProductItemModel" then
            return world.gatherers
        elseif cls == "PalMapObjectCharacterTeamMissionModel" then
            return world.expeditions
        end
        return {}
    end
    _G.StaticFindObject = function(path)
        if path == "/Script/Pal.Default__PalUtility" then return palUtil end
        if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterDataUtil end
        if path == "/Script/Pal.Default__PalUIUtility" then return uiUtil end
        if path == "/Script/Engine.Default__KismetGuidLibrary" then
            return { IsValid = valid, NewGuid = function() return mkGuid(888) end }
        end
        if path == "/Script/Pal.PalUIConvertItemModel" then return convertClass end
        return panelStaticFind(path)
    end
    _G.StaticConstructObject = function(cls, outer)
        if cls == convertClass then return makeConvertView() end
        return panelStaticConstruct(cls, outer)
    end
    game.snapshot = function(ctx)
        stats.syncSnapshots = stats.syncSnapshots + 1
        return saved.gameSnapshot(ctx)
    end
    game.createPreviewStepper = function(ctx)
        stats.slicedSnapshots = stats.slicedSnapshots + 1
        return saved.gameCreatePreviewStepper(ctx)
    end

    local profile = world.name:upper() .. "-" .. world.guildHex
    local goalsPath = tempBase .. "\\goals-" .. profile .. ".tsv"
    local ordersPath = tempBase .. "\\orders-" .. profile .. ".tsv"
    if opts.preSeed then
        opts.preSeed({
            profile = profile,
            tempBase = tempBase,
            goalsPath = goalsPath,
            ordersPath = ordersPath,
            world = world,
            goalMod = goalMod,
            journal = journal,
        })
    end

    local f = assert(io.open("PalIndustrialController/Scripts/main.lua", "rb"))
    local src = f:read("*a")
    f:close()
    local mainChunk = assert(load(src, "@" .. scriptsDir .. "\\main.lua", "t"))
    mainChunk()

    local function findActiveTexts()
        local out = {}
        for _, s in ipairs(ph.activeWidgets()) do
            local w = s._widget
            if w._cls:find("TextBlock", 1, true) then
                out[#out + 1] = { text = tostring(w._text or ""), slot = s }
            end
        end
        return out
    end

    local function hasActiveText(needle)
        for _, entry in ipairs(findActiveTexts()) do
            if entry.text:find(needle, 1, true) then return true, entry.text end
        end
        return false, nil
    end

    local function findButtonByText(needle)
        local bestSlot = nil
        for _, entry in ipairs(findActiveTexts()) do
            if entry.text:find(needle, 1, true) then
                local cx = entry.slot.x + entry.slot.w / 2
                local cy = entry.slot.y + entry.slot.h / 2
                for _, s in ipairs(ph.activeWidgets()) do
                    if s._widget._cls:find("Button", 1, true)
                        and cx >= s.x and cx <= s.x + s.w and cy >= s.y and cy <= s.y + s.h then
                        if not bestSlot or (s.z or 0) > (bestSlot.z or 0) then
                            bestSlot = s
                        end
                    end
                end
            end
        end
        return bestSlot and bestSlot._widget or nil
    end

    local function clickButtonByText(needle)
        local targetSlot = nil
        for _, entry in ipairs(findActiveTexts()) do
            if entry.text:find(needle, 1, true) then
                local cx = entry.slot.x + entry.slot.w / 2
                local cy = entry.slot.y + entry.slot.h / 2
                for _, s in ipairs(ph.activeWidgets()) do
                    if s._widget._cls:find("Button", 1, true)
                        and cx >= s.x and cx <= s.x + s.w and cy >= s.y and cy <= s.y + s.h then
                        targetSlot = s
                        break
                    end
                end
                if targetSlot then break end
            end
        end
        assert(targetSlot, "button not found containing text: " .. tostring(needle))
        targetSlot._widget._pressed = true
        keyBinds[_G.Key.LEFT_MOUSE_BUTTON]()
        targetSlot._widget._pressed = false
    end

    local function findSearchBox()
        for _, s in ipairs(ph.activeWidgets()) do
            if s._widget._cls:find("EditableTextBox", 1, true) and s.x == 48 then
                return s._widget
            end
        end
        return nil
    end

    local function findTargetBox()
        for _, s in ipairs(ph.activeWidgets()) do
            if s._widget._cls:find("EditableTextBox", 1, true) and s.x == 678 then
                return s._widget
            end
        end
        return nil
    end

    local function setSearchInput(val)
        local box = findSearchBox()
        assert(box, "search EditableTextBox not found")
        box:SetText(FText(tostring(val)))
    end

    local function setTargetInput(val)
        local box = findTargetBox()
        assert(box, "target EditableTextBox not found")
        box:SetText(FText(tostring(val)))
    end

    local function pendingPreviewSlices()
        local n = 0
        for _, item in ipairs(delayedQueue) do
            if item.ms == 12 then n = n + 1 end
        end
        return n
    end

    local function runNextPreviewSlice()
        for i, item in ipairs(delayedQueue) do
            if item.ms == 12 then
                table.remove(delayedQueue, i)
                item.fn()
                return true
            end
        end
        return false
    end

    local function runNextDelay()
        local item = table.remove(delayedQueue, 1)
        if not item then return false end
        item.fn()
        return true, item.ms
    end

    local function runAllDelays(limit)
        local ran = 0
        local maxSteps = limit or 64
        while #delayedQueue > 0 and ran < maxSteps do
            runNextDelay()
            ran = ran + 1
        end
        return ran
    end

    local function cleanup()
        pcall(panel.close, nil, { skipDeferred = true })
        if panel.setTimerScheduler then pcall(panel.setTimerScheduler, nil) end
        if panel.resetCaches then pcall(panel.resetCaches) end
        game.snapshot = saved.gameSnapshot
        game.createPreviewStepper = saved.gameCreatePreviewStepper
        game.resetCaches()
        _G.Key = saved.Key
        _G.ModifierKey = saved.ModifierKey
        _G.RegisterHook = saved.RegisterHook
        _G.RegisterKeyBind = saved.RegisterKeyBind
        _G.RegisterLoadMapPreHook = saved.RegisterLoadMapPreHook
        _G.LoopAsync = saved.LoopAsync
        _G.ExecuteInGameThread = saved.ExecuteInGameThread
        _G.ExecuteWithDelay = saved.ExecuteWithDelay
        _G.FindAllOf = saved.FindAllOf
        _G.FindFirstOf = saved.FindFirstOf
        _G.StaticFindObject = saved.StaticFindObject
        _G.StaticConstructObject = saved.StaticConstructObject
        _G.FName = saved.FName
        _G.FText = saved.FText
        _G.print = saved.print
        os.clock = saved.clock
        os.execute('rmdir /S /Q "' .. tempBase .. '" >NUL 2>&1')
    end

    return {
        panel = panel,
        ph = ph,
        pc = pc,
        hud = hud,
        world = world,
        profile = profile,
        goalsPath = goalsPath,
        ordersPath = ordersPath,
        tempBase = tempBase,
        stats = stats,
        offThreadCalls = offThreadCalls,
        controls = controls,
        logs = logs,
        delayedQueue = delayedQueue,
        defaultExecuteWithDelay = defaultExecuteWithDelay,
        advanceClock = function(sec) fakeClock = fakeClock + sec end,
        setClock = function(v) fakeClock = v end,
        clock = function() return fakeClock end,
        setKey = function(name, isDown) keyDown[name] = (isDown == true) end,
        tickHud = function(dt)
            assert(hudTickHook, "TickWorldHUDs hook not registered")
            if dt then fakeClock = fakeClock + dt end
            hudTickHook(hudParam)
        end,
        tickHudRaw = function(customHudParam)
            assert(hudTickHook, "TickWorldHUDs hook not registered")
            hudTickHook(customHudParam or hudParam)
        end,
        pressKey = function(name)
            local code = _G.Key[name]
            assert(code and keyBinds[code], "missing keybind: " .. tostring(name))
            keyBinds[code]()
        end,
        fireLoadMapPre = function()
            assert(loadMapHook, "LoadMapPreHook not registered")
            loadMapHook()
        end,
        fireLoop = function()
            assert(loopCb, "LoopAsync callback not registered")
            return loopCb()
        end,
        hasActiveText = hasActiveText,
        findButtonByText = findButtonByText,
        clickButtonByText = clickButtonByText,
        findSearchBox = findSearchBox,
        findTargetBox = findTargetBox,
        setSearchInput = setSearchInput,
        setTargetInput = setTargetInput,
        runNextDelay = runNextDelay,
        runAllDelays = runAllDelays,
        pendingPreviewSlices = pendingPreviewSlices,
        runNextPreviewSlice = runNextPreviewSlice,
        resetStats = function()
            stats.syncSnapshots = 0
            stats.slicedSnapshots = 0
            stats.delayCalls = 0
            stats.gameThreadCalls = 0
        end,
        cleanup = cleanup,
    }
end

test("Main first open shows loading placeholder, completes sliced preview without closing, and displayOnly does not persist completed=1 or pollute goalRuntime.met", function()
    local goalMod = require("industrial_goal")
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ingot = 10, Ore = 10 } } },
        preSeed = function(env)
            local seeded = {
                {
                    id = "*:Ingot", campId = "*", itemId = "Ingot",
                    target = 10, enabled = true, hysteresisPct = 10,
                    baseStock = 0, batchCount = 10, completed = false,
                },
                {
                    id = "*:Ore", campId = "*", itemId = "Ore",
                    target = 10, enabled = true, hysteresisPct = 20, -- hold band 9..10, resume at 8
                },
            }
            assert(env.goalMod.write(env.goalsPath, seeded, env.journal.replace))
        end,
    })
    local ok, err = xpcall(function()
        -- 1. First open displays loading placeholder + Close button and queues sliced preview
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)
        equal(h.hasActiveText("关闭"), true)
        assert(#h.delayedQueue >= 1, "expected initial preview slice queued")

        -- 2. Step through sliced preview across multiple slices; panel stays open throughout
        local slices = 0
        while #h.delayedQueue > 0 do
            h.runNextDelay()
            slices = slices + 1
            equal(h.panel.isOpen(), true)
        end
        assert(slices >= 2, "expected sliced preview to yield across multiple slices, got " .. tostring(slices))
        equal(h.stats.slicedSnapshots, 1)
        equal(h.stats.syncSnapshots, 0)
        equal(h.hasActiveText("正在读取据点库存"), false)
        equal(h.hasActiveText("金属锭"), true)

        -- 3. displayOnly preview hitting target stock (10/10) MUST NOT persist completed=1 on disk
        local persisted = assert(goalMod.read(h.goalsPath))
        local ingotGoal = nil
        for _, g in ipairs(persisted) do
            if g.itemId == "Ingot" then ingotGoal = g end
        end
        assert(ingotGoal ~= nil, "expected persisted Ingot goal")
        equal(ingotGoal.completed, false)

        -- 4. Verify goalRuntime.met was NOT polluted: drop Ore into hysteresis band (9/10, resumeAt=8) and Ingot to 5/10,
        --    enable automation, close panel, and verify 8s LoopAsync triggers (hasActiveUnmetGoal() == true) and Ore stays active (NOT met)
        local campHex = h.world.camps[1].hex
        h.world.stockByCamp[campHex].Ingot = 5
        h.world.stockByCamp[campHex].Ore = 9
        h.pressKey("F4") -- toggle automation ON (no text box focused)
        h.advanceClock(0.2)
        h.pressKey("F10") -- close panel
        equal(h.panel.isOpen(), false)

        h.resetStats()
        h.advanceClock(8.5)
        h.fireLoop()
        -- If goalRuntime.met had been overwritten to true for both goals during displayOnly preview,
        -- backgroundScanInterval() would be 25s (idle+closed), NOT 8s!
        equal(h.stats.syncSnapshots, 1)

        -- Reopen panel: Ingot still completed=false on disk; Ore at 9/10 is NOT stuck in "已达标" hysteresis hold
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("已达标 0"), true)
        equal(h.hasActiveText("已完成"), false)
        local afterDrop = assert(goalMod.read(h.goalsPath))
        local ingotAfterDrop = nil
        for _, g in ipairs(afterDrop) do
            if g.itemId == "Ingot" then ingotAfterDrop = g end
        end
        assert(ingotAfterDrop ~= nil)
        equal(ingotAfterDrop.completed, false)

        -- 5. Positive check: authoritative refresh when stock genuinely reaches 10/10 DOES persist completed=1
        h.world.stockByCamp[campHex].Ingot = 10
        h.world.stockByCamp[campHex].Ore = 10
        h.advanceClock(8.5)
        h.fireLoop()
        local afterDone = assert(goalMod.read(h.goalsPath))
        local ingotAfterDone = nil
        for _, g in ipairs(afterDone) do
            if g.itemId == "Ingot" then ingotAfterDone = g end
        end
        assert(ingotAfterDone ~= nil)
        equal(ingotAfterDone.completed, true)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Main quick reopen + goalAddAndStart forces authoritative refresh for live baseStock and fails closed if selected camp was dismantled", function()
    local goalMod = require("industrial_goal")
    local h = newMainHarness({
        camps = {
            { name = "Alpha", stock = { Ingot = 10, Ore = 20 } },
            { name = "Beta", stock = { Ingot = 3, Ore = 5 } },
        },
    })
    local ok, err = xpcall(function()
        local alphaHex = h.world.camps[1].hex
        local betaHex = h.world.camps[2].hex

        -- First open & finish preview
        h.pressKey("F10")
        h.runAllDelays()
        equal(h.panel.isOpen(), true)

        -- Submit initial goal to obtain an authoritative (non-displayOnly) snapshot with Ingot=10
        h.clickButtonByText("金属锭")
        h.setTargetInput("4")
        h.clickButtonByText("设定并执行")
        h.runAllDelays()
        local list1 = assert(goalMod.read(h.goalsPath))
        equal(#list1, 1)
        equal(list1[1].baseStock, 10) -- currentCamp is Alpha (stock 10)
        equal(list1[1].target, 14)

        -- Pause automation, close panel, advance >2s so reopen uses cached non-displayOnly snapshot + starts previewScan
        h.clickButtonByText("暂停运行")
        h.advanceClock(0.2)
        h.pressKey("F10")
        equal(h.panel.isOpen(), false)
        h.advanceClock(3.0)
        -- Live stock in Alpha jumps from 20 -> 42 while closed!
        h.world.stockByCamp[alphaHex].Ore = 42

        h.resetStats()
        h.pressKey("F10") -- reopen: draws cached snapshot + queues previewScan
        equal(h.panel.isOpen(), true)
        equal(h.pendingPreviewSlices(), 1)
        -- Immediately submit goalAddAndStart BEFORE previewScan completes
        h.clickButtonByText("金属矿石")
        h.setTargetInput("5")
        h.clickButtonByText("设定并执行")
        equal(h.stats.syncSnapshots, 1) -- unconditionally ran authoritative refresh()!
        local list2 = assert(goalMod.read(h.goalsPath))
        local oreGoal = nil
        for _, g in ipairs(list2) do
            if g.itemId == "Ore" then oreGoal = g end
        end
        assert(oreGoal ~= nil, "expected Ore goal persisted")
        equal(oreGoal.baseStock, 42)
        equal(oreGoal.batchCount, 5)
        equal(oreGoal.target, 47)
        -- Flushing cancelled preview slices must not run any extra preview snapshot
        local prevSliced = h.stats.slicedSnapshots
        h.runAllDelays()
        equal(h.stats.slicedSnapshots, prevSliced)

        -- Quick reopen (<2s freshAuth=true, non-displayOnly, NO previewScan): live stock changes 42 -> 70
        h.clickButtonByText("暂停运行")
        h.advanceClock(0.2)
        h.pressKey("F10")
        h.advanceClock(0.5)
        h.world.stockByCamp[alphaHex].Ore = 70
        h.resetStats()
        h.pressKey("F10") -- freshAuth == true -> no previewScan queued
        equal(h.pendingPreviewSlices(), 0)
        h.clickButtonByText("金属矿石")
        h.setTargetInput("3")
        h.clickButtonByText("设定并执行")
        equal(h.stats.syncSnapshots, 1)
        local list3 = assert(goalMod.read(h.goalsPath))
        local oreGoal2 = nil
        for _, g in ipairs(list3) do
            if g.itemId == "Ore" then oreGoal2 = g end
        end
        equal(oreGoal2.baseStock, 70)
        equal(oreGoal2.target, 73)

        -- Now cycle camp to Beta, then dismantle Beta BEFORE submitting goalAddAndStart -> MUST fail closed!
        h.clickButtonByText("暂停运行")
        h.clickButtonByText("Alpha") -- cycles Alpha -> Beta
        equal(h.hasActiveText("Beta"), true)
        h.world.camps[2].active = false -- dismantle Beta in live world!
        h.clickButtonByText("钉子")
        h.setTargetInput("6")
        h.clickButtonByText("设定并执行")

        -- Expect error shown, goalCampId reset to "*" ("全局"), and NO Beta goal persisted
        equal(h.hasActiveText("所选据点已不存在"), true)
        equal(h.hasActiveText("据点：全局"), true)
        local list4 = assert(goalMod.read(h.goalsPath))
        for _, g in ipairs(list4) do
            assert(g.campId ~= betaHex, "dangling dismantled camp goal must NEVER be persisted")
            assert(g.itemId ~= "Nail", "failed-closed Nail goal must not be persisted")
        end
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Main hasInFlightDelivery ignores kind=='T' manual-review transfers for 8s sync background scans and allows open+idle sliced preview", function()
    local h = newMainHarness({
        camps = {
            { name = "Alpha", stock = { Ingot = 10 } },
            { name = "Beta", stock = { Ingot = 0 } },
        },
        preSeed = function(env)
            local alphaHex = env.world.camps[1].hex
            local betaHex = env.world.camps[2].hex
            assert(env.journal.write(env.ordersPath, {
                [false] = {
                    kind = "T", item = "Ingot",
                    first = alphaHex, second = betaHex,
                    count = 4, baseline = 0,
                },
            }))
        end,
    })
    local ok, err = xpcall(function()
        -- Load profile via first open + complete preview, then close panel (paused + closed with persisted kind=="T")
        h.pressKey("F10")
        h.runAllDelays()
        equal(h.panel.isOpen(), true)
        h.advanceClock(0.2)
        h.pressKey("F10")
        equal(h.panel.isOpen(), false)

        -- Paused & closed with kind=="T": 8s/20s/60s LoopAsync ticks MUST trigger 0 sync refreshes
        h.resetStats()
        for _, dt in ipairs({ 10, 20, 60 }) do
            h.advanceClock(dt)
            h.fireLoop()
        end
        equal(h.stats.syncSnapshots, 0)
        equal(h.stats.slicedSnapshots, 0)

        -- Open & idle with kind=="T": LoopAsync after 15s uses sliced preview (checkpoint ~= nil), 0 sync refresh()
        h.pressKey("F10")
        h.runAllDelays()
        h.resetStats()
        h.advanceClock(15.5)
        h.fireLoop()
        equal(h.stats.syncSnapshots, 0)
        assert(#h.delayedQueue >= 1, "expected open+idle refresh with kind=='T' to queue sliced preview")
        h.runAllDelays()
        equal(h.stats.slicedSnapshots, 1)
        equal(h.stats.syncSnapshots, 0)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end

    -- Contrast check: non-manual kind=="P" in-flight delivery DOES trigger 8s sync background refresh while paused & closed
    local h2 = newMainHarness({
        camps = { { name = "Alpha", stock = { Ingot = 5 } } },
        preSeed = function(env)
            local alphaHex = env.world.camps[1].hex
            local stHex = game.guid({ A = 301, B = 0, C = 0, D = 0 })
            assert(env.journal.write(env.ordersPath, {
                Ingot = {
                    kind = "P", item = "Ingot",
                    first = stHex, second = alphaHex,
                    count = 4, baseline = 5, seen = true,
                    recipe = "refine_ingot", missingSince = os.time(),
                    manual = false,
                },
            }))
        end,
    })
    local ok2, err2 = xpcall(function()
        h2.pressKey("F10")
        h2.runAllDelays()
        h2.advanceClock(0.2)
        h2.pressKey("F10")
        equal(h2.panel.isOpen(), false)

        h2.resetStats()
        h2.advanceClock(8.5)
        h2.fireLoop()
        equal(h2.stats.syncSnapshots, 1)
    end, debug.traceback)
    h2.cleanup()
    if not ok2 then error(err2, 0) end
end)

test("Main failure recovery clears previewScan on ExecuteWithDelay missing/throw and resets refreshing lock when ExecuteInGameThread throws", function()
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 12, Ingot = 4 } } },
    })
    local ok, err = xpcall(function()
        -- 1. ExecuteWithDelay missing (nil) during beginPreview with snapshot == nil -> clears previewScan & closes loading panel
        _G.ExecuteWithDelay = nil
        h.pressKey("F10")
        equal(h.panel.isOpen(), false)
        _G.ExecuteWithDelay = h.defaultExecuteWithDelay

        -- 2. ExecuteWithDelay throws during beginPreview with snapshot == nil -> clears previewScan & closes loading panel
        h.advanceClock(0.2)
        h.controls.failNextDelay = true
        h.pressKey("F10")
        equal(h.panel.isOpen(), false)

        -- 3. ExecuteWithDelay throws during advancePreview (between slice 1 and slice 2) with snapshot == nil -> closes cleanly & no deadlock
        h.advanceClock(0.2)
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)
        equal(h.pendingPreviewSlices(), 1)
        h.controls.failNextDelay = true -- fail queueing slice 2 inside advancePreview!
        equal(h.runNextPreviewSlice(), true)
        equal(h.panel.isOpen(), false)

        -- Verify NO deadlock: reopening now succeeds cleanly and completes preview!
        h.advanceClock(0.2)
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        h.runAllDelays()
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("金属矿石"), true)

        -- 4. ExecuteWithDelay throws during advancePreview when snapshot ~= nil -> clears previewScan, keeps panel open, next refresh starts new preview
        h.advanceClock(0.2)
        h.pressKey("F10") -- close
        h.advanceClock(3.0)
        h.pressKey("F10") -- reopen with cached snapshot -> queues slice 1
        equal(h.panel.isOpen(), true)
        equal(h.pendingPreviewSlices(), 1)
        h.controls.failNextDelay = true -- fail queueing slice 2
        equal(h.runNextPreviewSlice(), true)
        equal(h.panel.isOpen(), true) -- stays open because cached snapshot exists
        -- Next open+idle LoopAsync tick starts a fresh preview (proves previewScan was cleared!)
        h.resetStats()
        h.advanceClock(15.5)
        h.fireLoop()
        equal(h.pendingPreviewSlices(), 1)
        h.runAllDelays()
        equal(h.stats.slicedSnapshots, 1)

        -- 5. ExecuteInGameThread throws inside schedule("refresh") -> refreshing is reset to false (no permanent lock!)
        h.clickButtonByText("金属锭")
        h.setTargetInput("5")
        h.clickButtonByText("设定并执行")
        h.runAllDelays()
        h.resetStats()
        h.advanceClock(8.5)
        h.controls.failNextGameThread = true
        h.fireLoop() -- calls schedule("refresh") -> ExecuteInGameThread throws
        equal(h.stats.syncSnapshots, 0)
        -- Subsequent refresh MUST execute (refreshing was reset to false!)
        h.advanceClock(8.5)
        h.fireLoop()
        equal(h.stats.syncSnapshots, 1)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Game cross-frame preview stepper safety: forced multi-slice step(ctx, 0) matches sync snapshot, omits native refs, skips vanished/moved stations and invalid preview chests atomically", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local okRun, errRun = xpcall(function()
        local function valid() return true end
        local function asName(v) return { ToString = function() return tostring(v) end } end
        local function guid(a, b) return { A = a, B = b or 0, C = 0, D = 0 } end
        FName = asName

        local guild = guid(950)
        local campAGuid, campBGuid = guid(1), guid(2)
        local baseA = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end,
            GetBaseCampName = function() return asName("CampA") end }
        local baseB = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end,
            GetBaseCampName = function() return asName("CampB") end }
        local bases = { [1] = baseA, [2] = baseB }

        local function makeChest(idA, campG, contIdA, slots)
            local cont = { IsValid = valid, GetId = function() return { ID = guid(contIdA) } end, ItemSlotArray = slots }
            return {
                _idA = idA, _valid = true,
                IsValid = function(self) return self._valid end,
                GetBaseCampIdBelongTo = function() return campG end,
                GetInstanceId = function() return guid(idA) end,
                GetModelInstanceId = function() return guid(idA) end,
                GetItemContainerModule = function() return { IsValid = valid, GetContainer = function() return cont end } end,
            }
        end
        local function makeSlot(item, count, isValidFlag)
            return {
                _valid = isValidFlag ~= false,
                IsValid = function(self) return self._valid end,
                StackCount = count,
                ItemId = { StaticId = asName(item) },
            }
        end
        local function makeStation(idA, campG, recIds, curRec, remain, outItem, outCount)
            local rList = {}
            for _, r in ipairs(recIds) do rList[#rList + 1] = asName(r) end
            return {
                _idA = idA, _valid = true, _campG = campG,
                IsValid = function(self) return self._valid end,
                GetBaseCampIdBelongTo = function(self) return self._campG end,
                GetInstanceId = function() return guid(idA) end,
                GetModelInstanceId = function() return guid(idA) end,
                RecipeIds = rList,
                GetCurrentRecipeId = function() return asName(curRec or "None") end,
                GetRemainCreateNum = function() return remain or 0 end,
                GetProductSlot = function()
                    return outItem and makeSlot(outItem, outCount or 1, true) or nil
                end,
            }
        end

        local chest1 = makeChest(101, campAGuid, 201, { makeSlot("Ore", 12), makeSlot("None", 0) })
        local chest2 = makeChest(102, campBGuid, 202, { makeSlot("Ingot", 7), makeSlot("Ore", 5) })
        local st1 = makeStation(301, campAGuid, { "r_ingot", "r_locked" }, "r_ingot", 2, "Ingot", 1)
        local st2 = makeStation(302, campBGuid, { "r_nail" }, "None", 0, nil, 0)
        local gath1 = {
            _idA = 401, IsValid = valid, GetBaseCampIdBelongTo = function() return campAGuid end,
            GetInstanceId = function() return guid(401) end, GetModelInstanceId = function() return guid(401) end,
            GetProductItemId = function() return asName("Ore") end, bIsWorkable = true,
        }
        local exp1 = {
            _idA = 501, IsValid = valid, GetBaseCampIdBelongTo = function() return campAGuid end,
            GetInstanceId = function() return guid(501) end, GetModelInstanceId = function() return guid(501) end,
            State = 1, TargetMissionId = asName("M_Forest"),
        }

        local activeChests = { chest1, chest2 }
        local activeStations = { st1, st2 }
        local activeGatherers = { gath1 }
        local activeExps = { exp1 }
        local registered = { [101] = chest1, [102] = chest2, [301] = st1, [302] = st2, [401] = gath1, [501] = exp1 }

        local recipeRows = {
            r_ingot = { Product_Id = asName("Ingot"), Product_Count = 1, Material1_Id = asName("Ore"), Material1_Count = 2 },
            r_nail = { Product_Id = asName("Nail"), Product_Count = 2, Material1_Id = asName("Ingot"), Material1_Count = 1 },
            r_locked = { Product_Id = asName("LockedOut"), Product_Count = 1, Material1_Id = asName("Ore"), Material1_Count = 1 },
            r_unique = { Product_Id = asName("UniqueVanished"), Product_Count = 1, Material1_Id = asName("Ore"), Material1_Count = 1 },
        }
        local unlockedMap = { r_ingot = true, r_nail = true, r_unique = true, r_locked = false }
        local access = {
            IsValid = valid,
            GetRowNames = function() return { asName("r_ingot"), asName("r_nail"), asName("r_locked"), asName("r_unique") } end,
            BP_FindRow = function(_, fn) return recipeRows[fn:ToString()] end,
        }
        local tech = {
            IsValid = valid,
            IsUnlockCraftRecipe = function(_, fn) return unlockedMap[fn:ToString()] == true end,
            IsDeniedRecipe = function() return false end,
        }
        local ctx = {
            pc = { IsValid = valid },
            world = "COROWORLD",
            playerId = game.guid(guid(888)),
            guild = game.guid(guild),
            playerState = { GuildBelongTo = { BaseCampIds = { campAGuid, campBGuid } }, GetTechnologyData = function() return tech end },
            baseManager = { TryGetModel = function(_, g, out) out.OutModel = bases[g.A]; return out.OutModel ~= nil end },
            mapManager = {
                FindConcreteModel = function(_, id) return registered[id.A] end,
                FindModel = function() return { IsValid = valid } end,
            },
        }
        StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end
        FindAllOf = function(cls)
            if cls == "PalMapObjectItemChestModel" then return activeChests end
            if cls == "PalMapObjectConvertItemModel" then return activeStations end
            if cls == "PalMapObjectProductItemModel" then return activeGatherers end
            if cls == "PalMapObjectCharacterTeamMissionModel" then return activeExps end
            return {}
        end

        -- 1. Forced multi-slice stepping (budgetSec = 0) on the main thread matches sync snapshot, omits native refs, records non-negative timings
        local syncSnap = game.snapshot(ctx)
        assert(#syncSnap.camps[1].containers == 1, "sync snapshot must keep camp.containers")
        assert(syncSnap.stations[1].model ~= nil, "sync snapshot must keep station.model")
        assert(syncSnap.expeditions[1].model ~= nil, "sync snapshot must keep exp.model")

        game.resetCaches()
        local stepper = game.createPreviewStepper(ctx)
        local stepCount = 0
        local done, previewSnap = false, nil
        while not done do
            stepCount = stepCount + 1
            assert(stepCount <= 64, "preview stepper failed to converge within 64 slices")
            done, previewSnap = stepper:step(ctx, 0)
            if not done then equal(previewSnap, nil) end
        end
        assert(stepCount >= 12, "expected multi-slice stepping across storage/stations/catalog/gatherers/expeditions, got " .. tostring(stepCount))
        local doneAgain, snapAgain = stepper:step(ctx, 0)
        equal(doneAgain, true)
        equal(snapAgain, previewSnap)
        equal(previewSnap.incomplete, nil)
        equal(#previewSnap.camps, #syncSnap.camps)
        equal(previewSnap.chests, syncSnap.chests)
        equal(previewSnap.stock.Ore, syncSnap.stock.Ore)
        equal(previewSnap.stock.Ingot, syncSnap.stock.Ingot)
        equal(#previewSnap.stations, #syncSnap.stations)
        equal(previewSnap.stations[1].queueCount, syncSnap.stations[1].queueCount)
        equal(previewSnap.stations[1].outputCount, syncSnap.stations[1].outputCount)
        equal(previewSnap.recipes.r_ingot ~= nil, syncSnap.recipes.r_ingot ~= nil)
        equal(previewSnap.recipes.r_nail ~= nil, syncSnap.recipes.r_nail ~= nil)
        equal(previewSnap.recipes.r_ingot.output, syncSnap.recipes.r_ingot.output)
        equal(previewSnap.recipes.r_nail.output, syncSnap.recipes.r_nail.output)
        equal(#previewSnap.gatherers, #syncSnap.gatherers)
        equal(#previewSnap.expeditions, #syncSnap.expeditions)
        equal(#previewSnap.camps[1].containers, 0) -- omitted during preview!
        equal(#previewSnap.camps[2].containers, 0)
        equal(previewSnap.stations[1].model, nil) -- omitted during preview!
        equal(previewSnap.stations[2].model, nil)
        equal(previewSnap.expeditions[1].model, nil) -- omitted during preview!
        for _, field in ipairs({
            "campsMs", "storageFindMs", "storageScanMs", "stationsFindMs", "stationsScanMs",
            "catalogMs", "availMs", "gatherersMs", "expeditionsMs",
            "rawChests", "campChests", "totalSlots", "nonEmptySlots",
        }) do
            assert(type(previewSnap.timings[field]) == "number" and previewSnap.timings[field] >= 0,
                "expected non-negative timing field " .. field)
        end
        equal(previewSnap.timings.campChests, syncSnap.timings.campChests)
        equal(previewSnap.timings.totalSlots, syncSnap.timings.totalSlots)
        equal(previewSnap.timings.nonEmptySlots, syncSnap.timings.nonEmptySlots)

        -- 2. Mid-station vanish and camp reassignment across stepper slices set incomplete=true,
        --    skip gracefully without throwing, and do NOT pollute recipeAvailability or stationRecMap!
        game.resetCaches()
        -- Use 2 recipes per station so step(ctx, 0) yields mid-station (stWork.yielded = true) after recipe 1
        local stVanish = makeStation(303, campAGuid, { "r_unique", "r_locked" }, "None", 0, nil, 0)
        local stMoved = makeStation(304, campAGuid, { "r_unique", "r_locked" }, "None", 0, nil, 0)
        activeStations = { stVanish, stMoved, st2 }
        registered[303], registered[304] = stVanish, stMoved
        local findConcreteCounts = {}
        local origFindConcrete = ctx.mapManager.FindConcreteModel
        ctx.mapManager.FindConcreteModel = function(self, id)
            findConcreteCounts[id.A] = (findConcreteCounts[id.A] or 0) + 1
            return origFindConcrete(self, id)
        end
        local stepper2 = game.createPreviewStepper(ctx)
        local done2, snap2, steps2 = false, nil, 0
        while not done2 do
            steps2 = steps2 + 1
            assert(steps2 <= 64, "stepper2 failed to converge")
            done2, snap2 = stepper2:step(ctx, 0)
            if not done2 then
                -- After stVanish enters its recipe loop and yields after recipe 1, vanish it
                if findConcreteCounts[303] == 1 and stVanish._valid then
                    stVanish._valid = false
                    registered[303] = nil
                end
                -- After stMoved enters its recipe loop and yields after recipe 1, reassign its camp to campB
                if findConcreteCounts[304] == 1 and stMoved._campG == campAGuid then
                    stMoved._campG = campBGuid
                end
            end
        end
        ctx.mapManager.FindConcreteModel = origFindConcrete
        equal(findConcreteCounts[303], 1) -- entered registeredCamp once before yield, then _valid==false failed fast on re-validation
        equal(findConcreteCounts[304], 2) -- entered registeredCamp once before yield + once after yield (liveCamp ~= camp)
        equal(snap2.incomplete, true)
        equal(#snap2.stations, 1)
        equal(snap2.stations[1].id, game.guid(guid(302))) -- only healthy st2 remains
        equal(snap2.stationIds[game.guid(guid(303))], nil)
        equal(snap2.stationIds[game.guid(guid(304))], nil)
        equal(snap2.recipeAvailability.UniqueVanished.hasFacility, false) -- NOT polluted!
        equal(snap2.recipeAvailability.Nail.hasFacility, true)

        -- Verify stationRecMap was NOT polluted by the skipped mid-station stMoved:
        -- without resetting caches, change stMoved's RecipeIds to { "r_nail" } and run sync snapshot.
        -- If stationRecMap[304] had been polluted with r_unique, sync snapshot would return cached r_unique!
        stMoved.RecipeIds = { asName("r_nail") }
        activeStations = { stMoved }
        local verifyNoPolluteSnap = game.snapshot(ctx)
        equal(#verifyNoPolluteSnap.stations, 1)
        equal(verifyNoPolluteSnap.stations[1].recipes.r_nail, true)
        equal(verifyNoPolluteSnap.stations[1].recipes.r_unique, nil)
        equal(verifyNoPolluteSnap.recipeAvailability.UniqueVanished.hasFacility, false)

        -- 3. Mid-frame invalid slot in storage_scan: preview skips chest atomically with incomplete=true; sync fails closed!
        game.resetCaches()
        local badChest = makeChest(103, campAGuid, 203, {
            makeSlot("PartialLeakItem", 99, true),
            makeSlot("BrokenItem", 1, false), -- mid-frame invalid slot!
        })
        local chest3 = makeChest(104, campBGuid, 204, { makeSlot("Ore", 8, true) })
        activeChests = { chest1, badChest, chest3 }
        activeStations = { st2 }
        registered[103], registered[104] = badChest, chest3

        local stepper3 = game.createPreviewStepper(ctx)
        local done3, snap3, steps3 = false, nil, 0
        while not done3 do
            steps3 = steps3 + 1
            assert(steps3 <= 64, "stepper3 failed to converge")
            done3, snap3 = stepper3:step(ctx, 0)
        end
        equal(snap3.incomplete, true)
        equal(snap3.chests, 2) -- chest1 + chest3
        equal(snap3.stock.Ore, 20) -- 12 + 8
        equal(snap3.stock.PartialLeakItem, nil) -- atomic skip: zero partial stock from slot 1!
        equal(snap3.storage[game.guid(guid(203))], nil)

        -- Sync game.snapshot(ctx) MUST still fail closed with error!
        local okSyncBad, errSyncBad = pcall(game.snapshot, ctx)
        equal(okSyncBad, false)
        assert(tostring(errSyncBad):find("仓库有未同步的物品格", 1, true),
            "expected sync readStorage invalid slot error, got: " .. tostring(errSyncBad))

        -- Duplicate container across two camps: preview sets incomplete=true, sync throws!
        local dupChest = makeChest(105, campBGuid, 201, { makeSlot("Ore", 12, true) }) -- same container guid 201 as chest1 in campA!
        activeChests = { chest1, dupChest }
        registered[105] = dupChest
        local stepper4 = game.createPreviewStepper(ctx)
        local done4, snap4, steps4 = false, nil, 0
        while not done4 do
            steps4 = steps4 + 1
            assert(steps4 <= 64, "stepper4 failed to converge")
            done4, snap4 = stepper4:step(ctx, 0)
        end
        equal(snap4.incomplete, true)
        local okSyncDup, errSyncDup = pcall(game.snapshot, ctx)
        equal(okSyncDup, false)
        assert(tostring(errSyncDup):find("同一个仓库属于多个据点", 1, true),
            "expected sync duplicate container error, got: " .. tostring(errSyncDup))
    end, debug.traceback)
    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
    game.resetCaches()
    if not okRun then error(errRun, 0) end
end)

test("Main cancellation & session hygiene: closePanel and LoadMapPreHook cancel queued preview slices, and active automation refresh preempts in-flight previewScan", function()
    local h = newMainHarness({
        worldName = "WORLD_A",
        camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 0 } } },
    })
    local ok, err = xpcall(function()
        local function countPreviewFinishLogs()
            local n = 0
            for _, line in ipairs(h.logs) do
                if line:find("Inventory preview elapsed=", 1, true) then n = n + 1 end
            end
            return n
        end

        -- 1. Closing panel mid-preview cancels queued preview slices (panel never reopens or publishes snapshot)
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)
        equal(h.runNextPreviewSlice(), true) -- runs slice 1, yields mid-snapshot, queues slice 2
        equal(h.pendingPreviewSlices(), 1)
        h.advanceClock(0.2)
        h.pressKey("F10") -- closePanel cancels previewScan
        equal(h.panel.isOpen(), false)

        local finishesBeforeCloseFlush = countPreviewFinishLogs()
        h.runAllDelays() -- flush stale slice 2
        equal(h.panel.isOpen(), false)
        equal(countPreviewFinishLogs(), finishesBeforeCloseFlush)
        -- Reopening MUST still show loading placeholder (proving cancelled slice 2 never published snapshot!)
        h.advanceClock(0.2)
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)

        -- 2. RegisterLoadMapPreHook cancels queued preview slices from WORLD_A so old world snapshot NEVER publishes into WORLD_B
        equal(h.runNextPreviewSlice(), true) -- slice 1 of WORLD_A yields, queues stale WORLD_A slice 2
        equal(h.pendingPreviewSlices(), 1)
        local staleWorldASlice = nil
        for i, item in ipairs(h.delayedQueue) do
            if item.ms == 12 then
                staleWorldASlice = table.remove(h.delayedQueue, i)
                break
            end
        end
        assert(staleWorldASlice ~= nil, "expected stale WORLD_A slice 2")

        h.fireLoadMapPre()
        equal(h.panel.isOpen(), false)

        -- Switch to WORLD_B (Wood = 99, Ore = 0) and open panel
        h.world.name = "WORLD_B"
        h.world.stockByCamp[h.world.camps[1].hex] = { Wood = 99 }
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        -- Fire stale WORLD_A callback BEFORE WORLD_B finishes!
        staleWorldASlice.fn()
        equal(h.hasActiveText("正在读取据点库存"), true) -- WORLD_A slice ignored!
        h.runAllDelays() -- complete WORLD_B preview
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("木材"), true)
        equal(h.hasActiveText("50"), false) -- WORLD_A's Ore=50 never leaked!

        -- 3. Active automation == true refresh tick is NEVER dropped by an in-flight previewScan
        h.world.stockByCamp[h.world.camps[1].hex] = { Ore = 20, Ingot = 0 }
        h.clickButtonByText("金属锭")
        h.setTargetInput("5")
        h.clickButtonByText("设定并执行") -- sets automation = true, runs authoritative refresh()
        h.runAllDelays()

        -- Close and reopen after 3s -> freshAuth == false -> starts an in-flight previewScan!
        h.advanceClock(0.2)
        h.pressKey("F10")
        h.advanceClock(3.0)
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.pendingPreviewSlices(), 1)
        -- Run slice 1 so previewScan stepper is suspended mid-flight
        equal(h.runNextPreviewSlice(), true)
        equal(h.pendingPreviewSlices(), 1)

        -- At +5s (total 8s since lastAutoScanAt, <10s stale preview limit), fire active automation LoopAsync tick!
        h.resetStats()
        h.advanceClock(5.0)
        h.fireLoop()
        equal(h.stats.syncSnapshots, 1) -- active automation refresh was NOT dropped!

        -- Flushing the preempted previewScan slice 2 MUST be a no-op (previewScan was cancelled by refresh())
        local slicesBefore = h.stats.slicedSnapshots
        local finishesBefore = countPreviewFinishLogs()
        h.runAllDelays()
        equal(h.stats.slicedSnapshots, slicesBefore)
        equal(countPreviewFinishLogs(), finishesBefore)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Panel showLoading (zh-CN/en-US), root reuse into full console, zero steady-state layout/vis/lookup calls, and beginHandleFrame close reuse", function()
    local panel = require("industrial_panel")
    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local en = lang == "en-US"
        local h = newPanelHarness()
        local pawn = h.makePawn("LoadingPerfPawn_" .. lang)
        local pc = h.makePC("LoadingPerfPC_" .. lang, pawn, false)
        local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }

        -- 1. showLoading renders localized loading text + Close button (and hides language button)
        equal(panel.showLoading(ctx, lang), true)
        equal(panel.isOpen(), true)
        local loadingRoot = h.root()
        assert(loadingRoot ~= nil, "expected root widget on showLoading")

        local expectedLoadingText = en and "Reading base inventory…" or "正在读取据点库存…"
        local expectedCloseText = en and "✕ Close" or "✕ 关闭"
        local foundLoading, foundClose, foundLangBtn = false, false, false
        local closeBtnWidget = nil
        for _, s in ipairs(h.activeWidgets()) do
            local w = s._widget
            if w._cls:find("TextBlock", 1, true) then
                if w._text == expectedLoadingText then foundLoading = true end
                if w._text == expectedCloseText then foundClose = true end
                if w._text == "中 / EN" or w._text == "EN / 中文" or w._text == "中文 / EN" then foundLangBtn = true end
            elseif w._cls:find("Button", 1, true) then
                closeBtnWidget = w
            end
        end
        equal(foundLoading, true)
        equal(foundClose, true)
        equal(foundLangBtn, false)
        assert(closeBtnWidget ~= nil, "expected Close UButton on loading screen")
        closeBtnWidget._pressed = true
        local hit = panel.hitTest(ctx)
        closeBtnWidget._pressed = false
        assert(hit and hit.action == "close", "loading screen Close button must hit-test to action=='close'")

        -- 2. Transition from showLoading -> full console reuses exact same root UserWidget
        local snap = {
            camps = { { id = "c1", name = en and "Alpha" or "甲号据点", stock = { Ingot = 10, Nail = 5 } } },
            campById = { c1 = { id = "c1", name = en and "Alpha" or "甲号据点", stock = { Ingot = 10, Nail = 5 } } },
            stock = { Ingot = 10, Nail = 5 }, pending = {}, queued = {}, buffered = {}, inTransit = {},
            unknownPending = {}, manualReview = {}, stations = {}, stationIds = {}, recipes = {},
        }
        local rowsLarge = {
            { id = "c1:Ingot", campId = "c1", itemId = "Ingot", itemLabel = "Ingot", current = 10, target = 20, pending = 0, state = "running", productionStatus = "ready" },
            { id = "c1:Nail", campId = "c1", itemId = "Nail", itemLabel = "Nail", current = 5, target = 50, pending = 0, state = "running", productionStatus = "materials" },
        }
        local rowsSmall = { rowsLarge[1] }
        local fullViewLarge = dashboard.goalConsole(snap, rowsLarge, { lang = lang, automation = true, campId = "c1" })
        local fullViewSmall = dashboard.goalConsole(snap, rowsSmall, { lang = lang, automation = true, campId = "c1" })

        panel.show(ctx, { lang = lang, content = fullViewLarge })
        equal(h.root(), loadingRoot) -- root reused!
        -- Shrink to 1 row so pooled widgets include collapsed unused slots as well
        panel.show(ctx, { lang = lang, content = fullViewSmall })
        equal(h.root(), loadingRoot)

        -- 3. Steady-state full redraw triggers 0 SetPosition / SetSize / SetZOrder / SetVisibility / SlotAsCanvasSlot / StaticFindObject
        h.resetCounts()
        panel.show(ctx, { lang = lang, content = fullViewSmall })
        equal(h.counts.setPosition, 0)
        equal(h.counts.setSize, 0)
        equal(h.counts.setZOrder, 0)
        equal(h.counts.setVisibility, 0)
        equal(h.counts.slotAsCanvasSlot, 0)
        equal(h.counts.staticFind, 0)
        equal(h.counts.staticConstruct, 0)
        equal(h.counts.clearChildren, 0)

        -- 4. M.close() inside beginHandleFrame() reuses frameCanvas.root with 0 extra GetAllWidgetsOfClass
        panel.beginHandleFrame()
        panel.isTextFocused(ctx) -- populates frameCanvas.root
        h.resetCounts()
        panel.close(ctx, { skipDeferred = true })
        equal(h.counts.getAllWidgetsOfClass, 0)
        equal(panel.isOpen(), false)
        equal(h.root(), nil)
        panel.endHandleFrame()
    end
end)

test("Main rapid F10 toggle debounce (< 0.15s ignored without leaking previewScan) and zero-coroutine runtime guard", function()
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 30, Ingot = 10 } } },
    })
    local savedCoroCreate = coroutine.create
    local savedCoroWrap = coroutine.wrap
    local coroCalls = 0
    coroutine.create = function(...)
        coroCalls = coroCalls + 1
        return savedCoroCreate(...)
    end
    coroutine.wrap = function(...)
        coroCalls = coroCalls + 1
        return savedCoroWrap(...)
    end
    local ok, err = xpcall(function()
        -- 1. First F10 opens loading panel and queues exactly 1 previewScan
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)
        equal(h.stats.slicedSnapshots, 1)
        equal(h.pendingPreviewSlices(), 1)

        -- 2. Rapid consecutive F10 presses within < 0.15s are ignored:
        --    panel stays open, previewScan is not cancelled/restarted, no duplicate slices leaked
        h.pressKey("F10") -- +0.00s
        equal(h.panel.isOpen(), true)
        equal(h.stats.slicedSnapshots, 1)
        equal(h.pendingPreviewSlices(), 1)

        h.advanceClock(0.05)
        h.pressKey("F10") -- +0.05s
        equal(h.panel.isOpen(), true)
        equal(h.stats.slicedSnapshots, 1)
        equal(h.pendingPreviewSlices(), 1)

        h.advanceClock(0.05)
        h.pressKey("F10") -- +0.10s
        equal(h.panel.isOpen(), true)
        equal(h.stats.slicedSnapshots, 1)
        equal(h.pendingPreviewSlices(), 1)

        -- Stepping the active previewScan finishes cleanly on the main thread with 0 coroutines
        local ran = h.runAllDelays()
        assert(ran >= 2, "expected multi-slice preview to complete, got " .. tostring(ran))
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("金属矿石"), true)
        equal(h.stats.slicedSnapshots, 1)
        equal(h.stats.syncSnapshots, 0)
        equal(h.pendingPreviewSlices(), 0)

        -- 3. Once >= 0.15s has elapsed since the opening toggle, F10 closes cleanly
        h.advanceClock(0.15)
        h.pressKey("F10")
        equal(h.panel.isOpen(), false)
        equal(h.pendingPreviewSlices(), 0)

        -- 4. Rapid F10 within < 0.15s after closing is also ignored (no reopen, no leaked previewScan)
        h.advanceClock(0.05)
        h.pressKey("F10")
        equal(h.panel.isOpen(), false)
        equal(h.stats.slicedSnapshots, 1)
        equal(h.pendingPreviewSlices(), 0)

        -- 5. After >= 0.15s, F10 reopens cleanly and starts a single fresh previewScan
        h.advanceClock(0.15)
        h.pressKey("F10")
        equal(h.panel.isOpen(), true)
        equal(h.stats.slicedSnapshots, 2)
        equal(h.pendingPreviewSlices(), 1)

        -- 6. Closing mid-preview after >= 0.15s cancels previewScan cleanly without reopening on flush
        equal(h.runNextPreviewSlice(), true)
        equal(h.pendingPreviewSlices(), 1)
        h.advanceClock(0.16)
        h.pressKey("F10")
        equal(h.panel.isOpen(), false)
        h.runAllDelays()
        equal(h.panel.isOpen(), false)
        equal(h.stats.slicedSnapshots, 2)

        -- 7. Zero-coroutine guard: entire lifecycle never created a child lua_State
        equal(coroCalls, 0)
    end, debug.traceback)
    coroutine.create = savedCoroCreate
    coroutine.wrap = savedCoroWrap
    h.cleanup()
    if not ok then error(err, 0) end
end)

local function assertZeroOffGameThreadCalls(h)
    equal(h.offThreadCalls.registerKeyBind, 0)
    equal(h.offThreadCalls.loopAsync, 0)
    equal(h.offThreadCalls.executeWithDelay, 0)
    equal(h.offThreadCalls.executeInGameThread, 0)
end

local function countLogOccurrences(list, needle)
    local n = 0
    for _, entry in ipairs(list) do
        if entry == needle then n = n + 1 end
    end
    return n
end

test("GameThread hook mode: startup F10 edge-detection, per-frame preview slices, debounce, UButton:IsPressed() hold-latch, IME focus click & modal anti-click-through", function()
    local h = newMainHarness({
        hookMode = true,
        camps = {
            { name = "Alpha", stock = { Ore = 30, Ingot = 10 } },
            { name = "Beta", stock = { Wood = 15 } },
        },
        preSeed = function(env)
            local alphaHex = env.world.camps[1].hex
            local betaHex = env.world.camps[2].hex
            assert(env.journal.write(env.ordersPath, {
                [false] = {
                    kind = "T", item = "Ingot",
                    first = alphaHex, second = betaHex,
                    count = 4, baseline = 0,
                },
            }))
        end,
    })
    local ok, err = xpcall(function()
        equal(h.stats.registerHookCalls, 1)
        assertZeroOffGameThreadCalls(h)
        local joinedLogs = table.concat(h.logs, "\n")
        assert(joinedLogs:find("GameThread TickWorldHUDs hook", 1, true), "expected GameThread hook mode startup log")

        -- 1a. Startup with F10 already held arms keyStates.F10 without phantom-firing
        h.setKey("F10", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), false)
        equal(h.stats.slicedSnapshots, 0)
        equal(h.stats.syncSnapshots, 0)
        h.tickHud(0.016) -- still held -> still does not fire
        equal(h.panel.isOpen(), false)

        -- 1b. false -> true opens showLoading; holding F10=true does NOT repeat; 1 preview slice advances per TickWorldHUDs frame
        h.setKey("F10", false)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), false)

        h.setKey("F10", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)
        equal(h.stats.slicedSnapshots, 1)
        equal(h.stats.syncSnapshots, 0)

        -- Holding F10=true across next frame must NOT close/repeat, and advances exactly 1 preview slice
        h.tickHud(0.016)
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)

        local sliceFrames = 1
        while h.hasActiveText("正在读取据点库存") and sliceFrames < 64 do
            h.tickHud(0.016)
            sliceFrames = sliceFrames + 1
        end
        assert(sliceFrames >= 2, "expected multi-frame preview stepping in TickWorldHUDs, got " .. tostring(sliceFrames))
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), false)
        equal(h.hasActiveText("金属矿石"), true)
        equal(h.stats.syncSnapshots, 0)

        -- 1c. >= 0.15s F10 closes cleanly; rapid < 0.15s F10 presses are debounced cleanly (both closed & open)
        h.setKey("F10", false)
        h.tickHud(0.20)
        h.setKey("F10", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), false)

        -- Rapid < 0.15s press while closed -> ignored
        h.setKey("F10", false)
        h.tickHud(0.03)
        h.setKey("F10", true)
        h.tickHud(0.03)
        equal(h.panel.isOpen(), false)

        -- >= 0.15s elapsed since close -> reopens cleanly
        h.setKey("F10", false)
        h.tickHud(0.12)
        h.setKey("F10", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), true)

        -- Rapid < 0.15s press right after reopen -> debounced (stays open!)
        h.setKey("F10", false)
        h.tickHud(0.03)
        h.setKey("F10", true)
        h.tickHud(0.03)
        equal(h.panel.isOpen(), true)

        -- Release F10 and finish any reopen preview slices
        h.setKey("F10", false)
        for _ = 1, 16 do
            h.tickHud(0.016)
        end
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("据点：Alpha"), true)

        -- 2a. UButton:IsPressed() direct click fires once; holding across multiple frames does NOT double-fire; release unlatches
        local campBtn = h.findButtonByText("据点：Alpha")
        assert(campBtn, "expected camp cycle button")
        campBtn._pressed = true
        h.tickHud(0.016)
        equal(h.hasActiveText("据点：Beta"), true)

        -- Holding _pressed=true for 3 more frames must NOT cycle again
        h.tickHud(0.016)
        h.tickHud(0.016)
        h.tickHud(0.016)
        equal(h.hasActiveText("据点：Beta"), true)

        -- Releasing unlatches; next press fires again (Beta -> 全局)
        campBtn._pressed = false
        h.tickHud(0.016)
        campBtn._pressed = true
        h.tickHud(0.016)
        equal(h.hasActiveText("据点：全局"), true)
        campBtn._pressed = false
        h.tickHud(0.016)

        -- 2b. Clicking a UButton while search box is focused still fires directClick without IME interference
        assert(h.panel.focusSearch({ pc = h.pc }))
        equal(h.panel.isTextFocused({ pc = h.pc }), true)
        local campBtnWhileFocused = h.findButtonByText("据点：全局")
        assert(campBtnWhileFocused, "expected camp cycle button while search focused")
        campBtnWhileFocused._pressed = true
        h.tickHud(0.016)
        equal(h.hasActiveText("据点：Alpha"), true)
        campBtnWhileFocused._pressed = false
        h.tickHud(0.016)

        -- 2c. Modal open prevents click-through to background buttons
        local bgCampBtn = h.findButtonByText("据点：Alpha")
        local reviewBannerBtn = h.findButtonByText("点击核验接管")
        assert(bgCampBtn and reviewBannerBtn, "expected background camp button and review banner button")
        reviewBannerBtn._pressed = true
        h.tickHud(0.016)
        reviewBannerBtn._pressed = false
        h.tickHud(0.016)
        equal(h.hasActiveText("待核验订单与调拨"), true)

        -- Pressing background button while review modal is open MUST NOT click through
        bgCampBtn._pressed = true
        h.tickHud(0.016)
        h.tickHud(0.016)
        equal(h.hasActiveText("待核验订单与调拨"), true)
        equal(h.hasActiveText("据点：Alpha"), true)
        equal(h.hasActiveText("据点：Beta"), false)
        bgCampBtn._pressed = false
        h.tickHud(0.016)

        assertZeroOffGameThreadCalls(h)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("GameThread hook mode: Escape 3-stage close + frameTimers (120ms/200ms), open-only hotkeys (F4/Ctrl+F/Ctrl+G/Ctrl+Shift+R) & 200ms live search polling", function()
    local h = newMainHarness({
        hookMode = true,
        camps = {
            { name = "Alpha", stock = { Ore = 30, Ingot = 10, Nail = 5, Wood = 20 } },
            { name = "Beta", stock = { Ingot = 0 } },
        },
        preSeed = function(env)
            local alphaHex = env.world.camps[1].hex
            local betaHex = env.world.camps[2].hex
            assert(env.journal.write(env.ordersPath, {
                [false] = {
                    kind = "T", item = "Ingot",
                    first = alphaHex, second = betaHex,
                    count = 4, baseline = 0,
                },
            }))
        end,
    })
    local ok, err = xpcall(function()
        equal(h.stats.registerHookCalls, 1)
        assertZeroOffGameThreadCalls(h)

        local function tapKey(name, dt)
            h.setKey(name, false)
            h.tickHud(dt or 0.016)
            h.setKey(name, true)
            h.tickHud(0.016)
            h.setKey(name, false)
            h.tickHud(0.016)
        end

        local function tapCombo(mods, name)
            for _, m in ipairs(mods) do h.setKey(m, true) end
            h.setKey(name, false)
            h.tickHud(0.016)
            h.setKey(name, true)
            h.tickHud(0.016)
            h.setKey(name, false)
            for _, m in ipairs(mods) do h.setKey(m, false) end
            h.tickHud(0.016)
        end

        -- 4a. Open-only hotkeys (F4, Ctrl+F, Ctrl+G, Ctrl+Shift+R) MUST NOT fire while panel is closed
        h.tickHud(0.016) -- arm F10=false
        tapKey("F4")
        tapCombo({ "LeftControl" }, "F")
        tapCombo({ "RightControl" }, "G")
        tapCombo({ "LeftControl", "LeftShift" }, "R")
        tapKey("Escape")
        equal(h.panel.isOpen(), false)
        equal(h.stats.syncSnapshots, 0)
        equal(h.stats.slicedSnapshots, 0)

        -- Open panel via F10 & complete preview slices
        tapKey("F10")
        equal(h.panel.isOpen(), true)
        for _ = 1, 32 do
            if not h.hasActiveText("正在读取据点库存") then break end
            h.tickHud(0.016)
        end
        equal(h.hasActiveText("正在读取据点库存"), false)
        equal(h.hasActiveText("点击核验接管"), true) -- proves Ctrl+Shift+R did NOT fire while closed!

        -- 3a. Escape Stage 1: closes open modal without closing panel
        local reviewBtn = h.findButtonByText("点击核验接管")
        assert(reviewBtn, "expected review banner button")
        reviewBtn._pressed = true
        h.tickHud(0.016)
        reviewBtn._pressed = false
        h.tickHud(0.016)
        equal(h.hasActiveText("待核验订单与调拨"), true)

        tapKey("Escape")
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("待核验订单与调拨"), false)

        -- 4b. Ctrl+F focuses search box + 200ms pollSearchTextIfFocused triggers liveSearch on text change
        tapCombo({ "LeftControl" }, "F")
        equal(h.panel.focusedInput({ pc = h.pc }), "search")

        -- Stamp lastLiveSearchPollAt on an initial tick with unchanged empty text
        h.tickHud(0.25)
        equal(h.hasActiveText("金属矿石"), true)

        -- Change search box text to "木": before 200ms elapses, liveSearch must NOT fire yet
        h.setSearchInput("木")
        h.tickHud(0.10)
        equal(h.hasActiveText("金属矿石"), true)
        equal(h.hasActiveText("✓ 木材"), false)

        -- Once >= 200ms elapses, pollSearchTextIfFocused fires liveSearch and filters candidates
        h.tickHud(0.12)
        equal(h.hasActiveText("✓ 木材"), true)
        equal(h.hasActiveText("金属矿石"), false)

        -- F4 while search box is focused confirms goalSearchItem (switch query to "钉子")
        h.setSearchInput("钉子")
        tapKey("F4")
        equal(h.hasActiveText("✓ 钉子"), true)
        equal(h.hasActiveText("✓ 木材"), false)

        -- 3b. Escape Stage 2: blurs focused search box without closing panel
        equal(h.panel.isTextFocused({ pc = h.pc }), true)
        tapKey("Escape")
        equal(h.panel.isOpen(), true)
        equal(h.panel.isTextFocused({ pc = h.pc }), false)

        -- 4c. Ctrl+G focuses target box, then Escape blurs it
        tapCombo({ "RightControl" }, "G")
        equal(h.panel.focusedInput({ pc = h.pc }), "target")
        tapKey("Escape")
        equal(h.panel.isOpen(), true)
        equal(h.panel.isTextFocused({ pc = h.pc }), false)

        -- 4d. Ctrl+Shift+R acknowledges manual-review transfer while panel is open
        equal(h.hasActiveText("点击核验接管"), true)
        h.resetStats()
        tapCombo({ "LeftControl", "LeftShift" }, "R")
        equal(h.hasActiveText("点击核验接管"), false)
        equal(h.stats.syncSnapshots, 1)

        -- 4e. F4 with no text box focused toggles automation ON then OFF
        equal(h.hasActiveText("继续运行"), true)
        tapKey("F4")
        equal(h.hasActiveText("暂停运行"), true)
        tapKey("F4")
        equal(h.hasActiveText("继续运行"), true)

        -- 3c. Escape Stage 3: closes panel & schedules 120ms / 200ms CommonUI re-enable via frameTimers (ZERO ExecuteWithDelay!)
        h.setKey("Escape", false)
        h.tickHud(0.016)
        h.ph.clearLog()
        h.setKey("Escape", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), false)
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 0)

        -- At +60ms (< 120ms): still deferred
        h.setKey("Escape", false)
        h.tickHud(0.060)
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 0)

        -- At +130ms (>= 120ms, < 200ms): 1st frameTimer fires CommonUI:true
        h.tickHud(0.070)
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 1)

        -- At +210ms (>= 200ms): 2nd frameTimer fires CommonUI:true
        h.tickHud(0.080)
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 2)

        -- Further ticks do not re-fire drained timers
        h.tickHud(0.500)
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 2)

        assertZeroOffGameThreadCalls(h)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("GameThread hook mode: adaptive background refresh (8s/15s/25s/nil), LoadMapPreHook cleanup preserving customTimerScheduler, and inTick re-entrancy guard", function()
    local h = newMainHarness({
        hookMode = true,
        camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 0 } } },
    })
    local ok, err = xpcall(function()
        equal(h.stats.registerHookCalls, 1)
        assertZeroOffGameThreadCalls(h)

        local function tapKey(name, dt)
            h.setKey(name, false)
            h.tickHud(dt or 0.016)
            h.setKey(name, true)
            h.tickHud(0.016)
            h.setKey(name, false)
            h.tickHud(0.016)
        end

        local function finishPreview()
            for _ = 1, 32 do
                if not h.hasActiveText("正在读取据点库存") then break end
                h.tickHud(0.016)
            end
            equal(h.hasActiveText("正在读取据点库存"), false)
        end

        -- Open once to load profile & finish preview, then close
        tapKey("F10")
        finishPreview()
        equal(h.panel.isOpen(), true)
        tapKey("F10", 0.20)
        equal(h.panel.isOpen(), false)

        -- 5a. nil interval (paused & closed): 0 background scans even after 60s
        h.resetStats()
        h.tickHud(30.0)
        h.tickHud(30.0)
        equal(h.stats.syncSnapshots, 0)
        equal(h.stats.slicedSnapshots, 0)

        -- 5b. 15s interval (open & idle): triggers sliced preview in TickWorldHUDs at >= 14.5s (ZERO LoopAsync!)
        tapKey("F10", 0.20)
        for _ = 1, 24 do h.tickHud(0.016) end -- finish silent cached-reopen previewScan so lastAutoScanAt is stamped
        h.resetStats()
        h.tickHud(10.0) -- < 14.5s -> no scan
        equal(h.stats.slicedSnapshots, 0)
        equal(h.stats.syncSnapshots, 0)
        h.tickHud(5.0) -- 15.0s >= 14.5s -> starts sliced preview
        equal(h.stats.slicedSnapshots, 1)
        equal(h.stats.syncSnapshots, 0)
        for _ = 1, 24 do h.tickHud(0.016) end

        -- 5c. 8s interval (active automation with unmet goal): runs sync refresh directly in TickWorldHUDs
        local ingotBtn = h.findButtonByText("金属锭")
        assert(ingotBtn, "expected Ingot candidate button")
        ingotBtn._pressed = true
        h.tickHud(0.016)
        ingotBtn._pressed = false
        h.tickHud(0.016)
        h.setTargetInput("5")
        local startBtn = h.findButtonByText("设定并执行")
        assert(startBtn, "expected Set & Run button")
        startBtn._pressed = true
        h.tickHud(0.016)
        startBtn._pressed = false
        -- Drain the 60ms immediate refresh frameTimer scheduled by upsertGoalAndStart (ZERO ExecuteWithDelay!)
        h.tickHud(0.080)

        h.resetStats()
        h.tickHud(5.0) -- < 7.5s -> no scan
        equal(h.stats.syncSnapshots, 0)
        h.tickHud(3.5) -- 8.5s >= 7.5s -> 8s active refresh
        equal(h.stats.syncSnapshots, 1)

        -- 5d. 25s interval (automation ON, goal completed & no in-flight delivery, panel CLOSED)
        local alphaHex = h.world.camps[1].hex
        h.world.stations[1]._remain = 0
        h.world.stations[1]._currentRecipe = "None"
        h.world.stockByCamp[alphaHex].Ingot = 10
        h.tickHud(8.5) -- reconciles delivery and completes batch goal (completed=true)
        tapKey("F10", 0.20) -- close panel while automation stays ON
        equal(h.panel.isOpen(), false)

        h.resetStats()
        h.tickHud(16.0) -- > 8s and > 15s, but < 24.5s -> must NOT scan yet!
        equal(h.stats.syncSnapshots, 0)
        h.tickHud(9.5) -- 25.5s >= 24.5s -> 25s idle-automation refresh fires!
        equal(h.stats.syncSnapshots, 1)

        -- 5e. inTick re-entrancy guard: nested TickWorldHUDs invocation is dropped immediately
        local origIsKeyDown = h.pc.IsInputKeyDown
        local probeArmed = true
        local insideProbe = false
        local probeRan = false
        local reentrantCalls = 0
        h.pc.IsInputKeyDown = function(selfPc, fkey)
            if insideProbe then
                reentrantCalls = reentrantCalls + 1
            elseif probeArmed then
                probeArmed = false
                probeRan = true
                insideProbe = true
                h.tickHudRaw() -- nested re-entrant TickWorldHUDs call!
                insideProbe = false
            end
            return origIsKeyDown(selfPc, fkey)
        end
        h.tickHud(0.016)
        h.pc.IsInputKeyDown = origIsKeyDown
        equal(probeRan, true)
        equal(reentrantCalls, 0)

        -- 5f. LoadMapPreHook cleanup: cancels pending frameTimers, resets key states, cancels previewScan,
        --     AND preserves customTimerScheduler across panel.resetCaches()!
        -- Sub-check 1: pending Escape frameTimers (120ms/200ms) are cancelled by LoadMapPreHook
        tapKey("F10", 0.20)
        finishPreview()
        equal(h.panel.isOpen(), true)
        h.setKey("Escape", false)
        h.tickHud(0.016)
        h.ph.clearLog()
        h.setKey("Escape", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), false)
        h.setKey("Escape", false)
        h.tickHud(0.030) -- 30ms: still pending
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 0)
        h.fireLoadMapPre()
        h.ph.clearLog() -- ignore synchronous releaseInput from LoadMapPreHook's panel.close(skipDeferred=true)

        -- Sub-check 2: LoadMapPreHook cancels frameTimers AND resets keyStates (F10=true on 1st tick after map load arms without phantom-firing)
        h.world.name = "WORLD_AFTER_LOADMAP"
        h.world.stockByCamp[alphaHex] = { Wood = 99 }
        h.setKey("F10", true)
        h.tickHud(0.300) -- 1st tick after LoadMapPreHook, past 200ms!
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 0)
        equal(h.panel.isOpen(), false)

        -- Sub-check 3: LoadMapPreHook cancels in-flight previewScan cleanly
        h.setKey("F10", false)
        h.tickHud(0.016)
        h.setKey("F10", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("正在读取据点库存"), true)
        h.setKey("F10", false)
        h.tickHud(0.016) -- advance slice 1, still loading
        equal(h.hasActiveText("正在读取据点库存"), true)
        h.fireLoadMapPre()
        equal(h.panel.isOpen(), false)
        local slicesAfterCancel = h.stats.slicedSnapshots
        for _ = 1, 10 do h.tickHud(0.016) end
        equal(h.panel.isOpen(), false)
        equal(h.stats.slicedSnapshots, slicesAfterCancel)

        -- Sub-check 4: customTimerScheduler is preserved across panel.resetCaches() called inside LoadMapPreHook
        tapKey("F10", 0.20)
        finishPreview()
        equal(h.panel.isOpen(), true)
        equal(h.hasActiveText("木材"), true)
        h.setKey("Escape", false)
        h.tickHud(0.016)
        h.ph.clearLog()
        h.setKey("Escape", true)
        h.tickHud(0.016)
        equal(h.panel.isOpen(), false)
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 0)
        h.setKey("Escape", false)
        h.tickHud(0.050)
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 0)
        h.tickHud(0.080) -- 130ms >= 120ms
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 1)
        h.tickHud(0.080) -- 210ms >= 200ms
        equal(countLogOccurrences(h.ph.log, "CommonUI:true"), 2)

        assertZeroOffGameThreadCalls(h)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

assert(loadfile("PalIndustrialController/Scripts/main.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_config.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_dashboard.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_game.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_goal.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_i18n.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_journal.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_panel.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_planner.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_workforce.lua"))
assert(loadfile("PalIndustrialController/Scripts/industrial_workforce_opt.lua"))
print(("%d regression cases passed (%s)"):format(passed, _VERSION))
