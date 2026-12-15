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

local function arbitrationScenario()
    local state = chain()
    state.stock[ore], state.campById.b.stock[ore], state.campById.c.stock[ore] = 36, 28, 8
    state.recipes.craft.materials = { [ore] = 2 }
    local goals = {
        { id = "b:Ingot", campId = "b", itemId = ingot, target = 12 },
        { id = "c:Product", campId = "c", itemId = product, target = 11 },
        { id = "b:Ore", campId = "b", itemId = ore, target = 24 },
    }
    local goalMod = require("industrial_goal")
    local runtime = goalMod.newRuntimeState()
    local options = { runtime = runtime, goalDiagnostics = {}, priorityBonus = { [ingot] = 1 } }
    local function plan()
        return assert(planner.nextForGoals(state, goals, nil, nil, options))
    end
    local function schedule()
        local action = plan()
        goalMod.recordArbitration(runtime, action.goalId, options.goalDiagnostics)
        return action
    end
    return {
        state = state, goals = goals, runtime = runtime, diagnostics = options.goalDiagnostics,
        plan = plan, schedule = schedule,
    }
end

test("Arbitration serves a ready goal after four skipped opportunities without changing reserves or batch amounts", function()
    local scenario = arbitrationScenario()
    local state, goals, runtime = scenario.state, scenario.goals, scenario.runtime
    local plan, schedule = scenario.plan, scenario.schedule
    for _ = 1, 6 do
        equal(plan().goalId, "b:Ingot")
    end
    equal(next(runtime.readySkips), nil)

    for skipped = 1, 4 do
        local action = schedule()
        equal(action.goalId, "b:Ingot")
        equal(action.batches, 2)
        equal(runtime.readySkips["c:Product"], skipped)
        -- An occupied facility doesn't create a runnable opportunity.
        state.stations[2].idle = false
        equal(schedule().goalId, "b:Ingot")
        equal(runtime.readySkips["c:Product"], skipped)
        state.stations[2].idle = true
    end
    for _ = 1, 2 do equal(plan().goalId, "c:Product") end
    equal(runtime.readySkips["c:Product"], 4)
    local action = schedule()
    equal(action.goalId, "c:Product")
    equal(action.batches, 4)
    equal(runtime.readySkips["c:Product"] or 0, 0)
    equal(runtime.readySkips["b:Ingot"], 1)
    equal(plan().goalId, "b:Ingot")

    local available = planner.materialStock(state, goals, { runtime = runtime })
    equal(available("b", ore), 4)
    equal(state.campById.b.stock[ore], 28)
    equal(state.campById.c.stock[ore], 8)
    equal(goals[2].target, 11)

    runtime.readySkips["b:Ingot"], runtime.readySkips["c:Product"] = 4, 6
    equal(plan().goalId, "c:Product")
end)

test("Arbitration discards skips when a goal becomes blocked or complete and starts fresh on re-entry", function()
    local scenario = arbitrationScenario()
    local runtime, diagnostics, schedule = scenario.runtime, scenario.diagnostics, scenario.schedule
    for _ = 1, 3 do equal(schedule().goalId, "b:Ingot") end
    equal(runtime.readySkips["c:Product"], 3)

    local station = scenario.state.stations[2]
    station.energyRequired, station.energyWaiting = true, true
    equal(schedule().goalId, "b:Ingot")
    equal(diagnostics["c:Product"].code, "energy")
    equal(runtime.readySkips["c:Product"], nil)
    station.energyWaiting = false
    equal(schedule().goalId, "b:Ingot")
    equal(runtime.readySkips["c:Product"], 1)

    local batch = scenario.goals[2]
    batch.baseStock, batch.batchCount, batch.completed = 0, batch.target, true
    equal(schedule().goalId, "b:Ingot")
    equal(diagnostics["c:Product"], nil)
    equal(runtime.readySkips["c:Product"], nil)
    batch.completed = false
    equal(schedule().goalId, "b:Ingot")
    equal(runtime.readySkips["c:Product"], 1)

    require("industrial_goal").recordArbitration(runtime, "b:Ingot", {
        ["b:Ingot"] = { code = "ready" },
        ["c:Product"] = { code = "prerequisite" },
    })
    equal(runtime.readySkips["c:Product"], 2)
end)

test("Goal priority precedes shortage urgency and item bonuses among runnable goals", function()
    local state = chain()
    state.stations[1].camp = "c"
    state.stations[2].recipes.craft_low = true
    state.recipes.craft.materials = { [ore] = 2 }
    state.recipes.craft_low = { id = "craft_low", output = "LowProduct", count = 1, materials = { [ore] = 2 } }
    local stock = state.campById.c.stock
    state.stock[ore], stock[ore] = 100, 100
    state.stock[ingot], stock[ingot] = 9, 9
    state.stock[product], stock[product] = 4, 4
    local goals = {
        { id = "c:Ingot", campId = "c", itemId = ingot, target = 10, priority = 1 },
        { id = "c:Product", campId = "c", itemId = product, target = 10, priority = 0 },
        { id = "c:LowProduct", campId = "c", itemId = "LowProduct", target = 10, priority = -1 },
    }
    local function choose()
        local options = { priorityBonus = { [product] = 5, LowProduct = 10 } }
        return assert(planner.nextForGoals(state, goals, nil, nil, options)).goalId
    end
    equal(choose(), goals[1].id)
    goals[1].enabled = false
    equal(choose(), goals[2].id)
    goals[2].priority = nil
    equal(choose(), goals[2].id)
    goals[2].enabled = false
    equal(choose(), goals[3].id)
end)

test("Goal priority is scoped by destination and yields to an overdue ready goal", function()
    local state = chain()
    state.stations[3] = { id = "second_oven", camp = "c", recipes = { refine = true }, idle = true }
    state.stock[ore], state.campById.b.stock[ore], state.campById.c.stock[ore] = 100, 50, 50
    local low, high = "b:Ingot", "c:Ingot"
    local goals = {
        { id = low, campId = "b", itemId = ingot, target = 9, priority = -1 },
        { id = high, campId = "c", itemId = ingot, target = 9, priority = 1 },
    }
    local goalMod = require("industrial_goal")
    local runtime, diagnostics = goalMod.newRuntimeState(), {}
    local function choose()
        return assert(planner.nextForGoals(state, goals, nil, nil, { runtime = runtime, goalDiagnostics = diagnostics }))
    end
    for skipped = 1, 4 do
        local action = choose()
        equal(action.goalId, high)
        equal(action.targetCamp, "c")
        equal(action.station.camp, "c")
        goalMod.recordArbitration(runtime, action.goalId, diagnostics)
        equal(runtime.readySkips[low], skipped)
    end
    local action = choose()
    equal(action.goalId, low)
    equal(action.targetCamp, "b")
    equal(action.station.camp, "b")
    runtime.readySkips[high] = 4
    equal(choose().goalId, high)
    runtime.readySkips[low] = 5
    equal(choose().goalId, low)
end)

local function sharedIntermediateScenario()
    local state = chain()
    state.stations[1].camp = "c"
    local secondBench = { id = "second_bench", camp = "c", recipes = { craft_second = true }, idle = true }
    state.stations[3] = secondBench
    state.recipes.craft.count = 1
    state.recipes.craft_second = { id = "craft_second", output = "SecondProduct", count = 1, materials = { [ingot] = 2 } }
    state.stock[ore], state.campById.c.stock[ore] = 40, 40
    local goals = {
        { id = "c:Product", campId = "c", itemId = product, target = 2 },
        { id = "c:SecondProduct", campId = "c", itemId = "SecondProduct", target = 2 },
    }
    return state, goals
end

test("Shared prerequisite batches sum deficits before rounding and retain the primary goal", function()
    local state, goals = sharedIntermediateScenario()
    local options = { priorityBonus = { [product] = 1 }, goalDiagnostics = {} }
    local individual = assert(planner.nextForGoals(state, { goals[1] }, nil, nil, options))
    equal(individual.batches, 2)
    local action = assert(planner.nextForGoals(state, goals, nil, nil, options))
    equal(action.goalId, individual.goalId)
    equal(action.targetCamp, "c")
    equal(action.kind, "produce")
    equal(action.item, ingot)
    equal(action.station.id, "oven")
    equal(action.recipe.id, "refine")
    equal(action.batches, 3)
    equal(options.goalDiagnostics[goals[1].id].code, "prerequisite")
    equal(options.goalDiagnostics[goals[2].id].code, "prerequisite")
    options.goalDiagnostics = nil
    equal(assert(planner.nextForGoals(state, goals, nil, nil, options)).batches, 3)
    equal(state.campById.c.stock[ore], 40)
end)

test("Shared prerequisite production subtracts available intermediate stock once after honoring reserves", function()
    local state, goals = sharedIntermediateScenario()
    local stock = state.campById.c.stock
    state.stock[ingot], stock[ingot] = 1, 1
    for _, goal in ipairs(goals) do
        local individual = assert(planner.nextForGoals(state, { goal }))
        equal(individual.item, ingot)
        equal(individual.batches, 1)
    end
    local action = assert(planner.nextForGoals(state, goals))
    equal(action.item, ingot)
    equal(action.batches, 3)
    equal(stock[ingot], 1)
    equal(state.stock[ingot], 1)
    equal(stock[ore], 40)

    state.stock[ingot], stock[ingot] = 2, 2
    equal(assert(planner.nextForGoals(state, goals)).item, product)
    for _, scope in ipairs({ "c", "*" }) do
        goals[3] = { id = scope .. ":Ingot", campId = scope, itemId = ingot, target = 1 }
        local available = planner.materialStock(state, goals)
        equal(available("c", ingot), 1)
        action = assert(planner.nextForGoals(state, goals))
        equal(action.item, ingot)
        equal(action.batches, 3)
        equal(state.stock[ingot], 2)
        equal(stock[ingot], 2)
    end
end)

test("Shared prerequisite batches obey configured and adaptive limits and protect local and guild reserves", function()
    local state, goals = sharedIntermediateScenario()
    local function batches(options)
        return assert(planner.nextForGoals(state, goals, nil, nil, options)).batches
    end
    equal(batches({ maxBatch = 2 }), 2)
    equal(batches({ adaptiveBatches = { [ingot] = 2 } }), 2)

    state.stock[ore], state.campById.c.stock[ore] = 6, 6
    goals[3] = { id = "c:Ore", campId = "c", itemId = ore, target = 2 }
    equal(batches({}), 2)
    equal(planner.materialStock(state, goals)("c", ore), 4)

    state.stock[ore], state.campById.a.stock[ore] = 100, 94
    goals[3] = { id = "*:Ore", campId = "*", itemId = ore, target = 96 }
    equal(batches({}), 2)
    equal(planner.materialStock(state, goals)("c", ore), 4)
end)

test("Shared prerequisite merging preserves distinct destinations, consumer camps, and incompatible branches", function()
    local options = { priorityBonus = { [product] = 1 } }
    local function verifyPrimaryOnly(state, goals)
        local action = assert(planner.nextForGoals(state, goals, nil, nil, options))
        equal(action.goalId, goals[1].id)
        equal(action.item, ingot)
        equal(action.batches, 2)
        return action
    end

    local state, goals = sharedIntermediateScenario()
    goals[2].campId, goals[2].id = "b", "b:SecondProduct"
    verifyPrimaryOnly(state, goals)

    state, goals = sharedIntermediateScenario()
    state.stations[3].camp = "b"
    verifyPrimaryOnly(state, goals)

    state, goals = sharedIntermediateScenario()
    state.recipes.craft_second.materials[ore] = 1
    verifyPrimaryOnly(state, goals)

    state, goals = sharedIntermediateScenario()
    state.recipes.craft_second.materials.Wood = 1
    state.stock.Wood, state.campById.c.stock.Wood = 1, 1
    verifyPrimaryOnly(state, goals)
    state.stock.Wood, state.campById.c.stock.Wood = 2, 2
    equal(assert(planner.nextForGoals(state, goals, nil, nil, options)).batches, 3)

    state, goals = sharedIntermediateScenario()
    state.stations[1].recipes.a_alt_refine = true
    state.recipes.a_alt_refine = { id = "a_alt_refine", output = ingot, count = 3, materials = { RareOre = 2 } }
    state.stock.RareOre, state.campById.c.stock.RareOre = 4, 4
    goals[2].target = 4
    equal(verifyPrimaryOnly(state, goals).recipe.id, "a_alt_refine")
    equal(assert(planner.nextForGoals(state, { goals[2] }, nil, nil, options)).recipe.id, "refine")
end)

test("An already queued or buffered intermediate keeps its remaining order separate", function()
    for _, queued in ipairs({ true, false }) do
        local state, goals = sharedIntermediateScenario()
        goals[1].target, goals[2].target = 3, 3
        local running = { id = "native_order", camp = "c", recipes = {}, idle = false }
        if queued then
            running.queueItem, running.queueCount = ingot, 1
        else
            running.outputItem, running.outputCount = ingot, 1
        end
        state.stations[4], state.pending[ingot] = running, 1
        local individual = assert(planner.nextForGoals(state, { goals[1] }))
        local action = assert(planner.nextForGoals(state, goals))
        equal(action.item, ingot)
        equal(action.batches, 2)
        equal(action.batches, individual.batches)

        state.stationIds[running.id], state.awaiting[ingot] = running, running.id
        local blocked, why = planner.nextForGoals(state, goals)
        equal(blocked, nil)
        equal(why.code, queued and "queue" or "delivery")
    end
end)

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
    state.campById[idB].stock[product] = 29
    state.stationIds[idA] = nil
    equal(journal.observe(record, state, 201), "manual")
    record.manual = false
    equal(journal.observe(record, state, 201), "uncertain")
    equal(record.manual, true)
    state.campById[idB].stock[product] = 30
    equal(journal.observe(record, state, 201), "manual")
    record.manual = false
    local missingStationStatus, missingStationRem = journal.observe(record, state, 201)
    equal(missingStationStatus, "received")
    equal(missingStationRem, 0)
    state.stationIds[idA] = station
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
    local src = { ID = { A = 1902, B = 0, C = 0, D = 0 } }
    local dst = { ID = { A = 1903, B = 0, C = 0, D = 0 } }
    local ticketId = { A = 1904, B = 0, C = 0, D = 0 }
    local function mockSlot(item, count, containerId)
        return { ItemId = { StaticId = { ToString = function() return item end } }, StackCount = count,
            IsValid = function() return true end, IsMaxStack = function() return false end,
            GetSlotId = function(self) return { ContainerId = self.mockContainer or containerId, SlotIndex = 0 } end }
    end
    local from, into = mockSlot(ingot, 5, src), mockSlot(ingot, 0, dst)
    local function mockContainer(slot, id)
        return { IsValid = function() return true end, ItemSlotArray = { slot }, GetId = function() return id end,
            GetItemStackCount64 = function() return slot.StackCount end }
    end
    local mode = "partial"
    local network = { IsValid = function() return true end, RequestMoveToContainer_ToServer = function(_, ticket, id, slots)
        equal(observations[#observations], 4)
        equal(ticket, ticketId)
        equal(id, dst)
        equal(slots[1].Num, 4)
        if mode ~= "async" then from.StackCount = from.StackCount - 2 end
        if mode == "partial" then into.StackCount = into.StackCount + 2 end
    end }
    FName = function(value) return value end
    StaticFindObject = function(path)
        if path:find("KismetGuidLibrary", 1, true) then return { NewGuid = function() return ticketId end } end
        return { GetNetworkTransmitter = function()
            return { IsValid = function() return true end, GetItem = function() return network end }
        end }
    end
    local state = { campById = {
        a = { id = "a", containers = { mockContainer(from, src) } },
        b = { id = "b", containers = { mockContainer(into, dst) } },
    } }
    local action = { source = "a", destination = "b", item = ingot, amount = 4 }
    local context = { currentCamp = "b" }
    local function persist(count) observations[#observations + 1] = count end
    equal(game.move({ currentCamp = "a" }, state, action, persist), nil)
    equal(#observations, 0)
    from.mockContainer = dst
    equal(game.move(context, state, action, persist), nil)
    equal(#observations, 0)
    from.mockContainer = nil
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

    local remote = { currentCamp = "a" }
    local options = { experimentalRemoteDispatch = true }
    local recorded = #observations
    local function expectRemoteDeclined()
        local result, _, code = game.move(remote, state, action, persist, options)
        equal(result, nil)
        equal(code, "access")
        equal(#observations, recorded)
        equal(from.StackCount, 5)
        equal(into.StackCount, 0)
    end
    expectRemoteDeclined()
    remote.pc = { IsValid = function() return true end }
    expectRemoteDeclined()
    remote.pc.HasAuthority = function() return false end
    expectRemoteDeclined()
    remote.pc.HasAuthority = function() return true end
    equal(game.move(remote, state, action, persist, options), 2)
    equal(#observations, recorded + 1)
    equal(from.StackCount + into.StackCount, 5)
end)

test("Native production guards remote access and records intent before submitting locally and remotely", function()
    local calls = {}
    local function name(value) return { ToString = function() return value end } end
    local stationGuid = { A = 2, B = 0, C = 0, D = 0 }
    local factory = {
        IsValid = function() return true end, GetBaseCampIdBelongTo = function() return { A = 1, B = 0, C = 0, D = 0 } end,
        GetInstanceId = function() return stationGuid end,
        GetModelInstanceId = function() return stationGuid end,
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
    local check, preflights = 0, 0
    FName = function(value) return value end
    StaticFindObject = function() return {} end
    StaticConstructObject = function()
        return { ProductSettingModel = settings, CanStartProduction = function() return check end,
            IsValid = function() return true end, Initialize = function() preflights = preflights + 1 end,
            UpdateProductSetting_TransportToStorage = function() calls[#calls + 1] = "transport" end,
            StartProduction = function() calls[#calls + 1] = "submit" end,
        }
    end
    local camp = game.guid(factory:GetBaseCampIdBelongTo())
    local stationId = game.guid(stationGuid)
    local station = { id = stationId, camp = camp, idle = true, recipes = { craft = true }, model = factory }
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

    calls, preflights = {}, 0
    local options = { experimentalRemoteDispatch = true }
    local registered, parent
    local remote = { currentCamp = "other", mapManager = {
        FindConcreteModel = function() return registered end,
        FindModel = function() return parent end,
    } }
    local function expectRemoteDeclined(expectedReason)
        local result, reason, code = game.startOrder(remote, station, recipe, 2, persist, options)
        equal(result, nil)
        equal(code, "access")
        if expectedReason then equal(reason, expectedReason) end
        equal(#calls, 0)
    end
    expectRemoteDeclined()
    remote.pc = { IsValid = function() return true end }
    expectRemoteDeclined()
    remote.pc.HasAuthority = function() return false end
    expectRemoteDeclined()
    remote.pc.HasAuthority = function() return true end
    expectRemoteDeclined() -- concrete model absent
    registered = factory
    expectRemoteDeclined() -- parent absent
    parent = { IsValid = function() return true end }
    registered = setmetatable({ GetInstanceId = function() return factory:GetBaseCampIdBelongTo() end },
        { __index = factory })
    expectRemoteDeclined() -- native lookup returned a different station
    registered = factory
    station.id = camp
    expectRemoteDeclined() -- stale station identity
    station.id = stationId
    equal(preflights, 0)
    check = 2
    expectRemoteDeclined("原版找不到生产设备实体")
    equal(preflights, 1)
    check = 0
    equal(game.startOrder(remote, station, recipe, 2, persist, options), true)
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
                if (s.x == 28 and s.w == 1664 and s.h == 122)
                    or (s.x == 28 and s.w == 1040 and s.h == 680)
                    or (s.x == 1092 and s.w == 600 and (s.h == 368 or s.h == 296)) then
                    zoneCards[#zoneCards + 1] = s
                elseif s.x == 1112 and s.w == 560 and s.h == 36 then
                    palCards[#palCards + 1] = s
                elseif s.x == 48 and s.w == 1000 and s.h == 76 then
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
    for _, kind in ipairs({ "start", "reward" }) do
        local view = dashboard.goalConsole(snap, {}, {
            lang = "zh-CN", automation = true, campId = "c1", campLabel = "主基地",
            palPlanNote = "已调配 2 只帕鲁",
            expeditionSummary = kind == "reward" and "远征：1 等待奖励入库" or "远征：1 空闲",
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

test("Goal priorities round-trip with legacy rows and reject malformed priority suffixes", function()
    local goalMod = require("industrial_goal")
    local path = temporaryPath()
    local function writeRows(lines)
        local file = assert(io.open(path, "wb"))
        assert(file:write("PalIndustrialGoals\t1\n", table.concat(lines, "\n"), "\n"))
        assert(file:close())
    end
    local function readByItem()
        local loaded, reason = goalMod.read(path)
        equal(reason, nil)
        local byItem = {}
        for _, goal in ipairs(loaded) do byItem[goal.itemId] = goal end
        return loaded, byItem
    end
    local ok, err = xpcall(function()
        local short = "*\tLegacyFive\t12\t1\t10"
        local legacyBatch = "a\tLegacySeven\t13\t1\t10\t10\t3"
        local batch = "a\tLegacyEight\t14\t0\t10\t10\t4\t1"
        local high = "a\tShortHigh\t5\t1\t10\tp1"
        local low = "b\tBatchLow\t7\t1\t10\t4\t3\t0\tp-1"
        writeRows({ short, legacyBatch, batch, high, low })
        local goals, byItem = readByItem()
        equal(#goals, 5)
        equal(byItem.LegacyFive.priority or 0, 0)
        equal(byItem.LegacySeven.priority or 0, 0)
        equal(byItem.LegacyEight.priority or 0, 0)
        equal(byItem.ShortHigh.priority, 1)
        equal(byItem.BatchLow.priority, -1)
        equal(byItem.LegacyFive.batchCount, nil)
        equal(byItem.LegacySeven.completed, false)
        equal(byItem.LegacyEight.completed, true)
        equal(byItem.BatchLow.batchCount, 3)

        assert(goalMod.write(path, goals))
        local file = assert(io.open(path, "rb"))
        local saved = file:read("*a")
        file:close()
        for _, row in ipairs({ short, legacyBatch .. "\t0", batch, high, low }) do
            assert(saved:find(row .. "\n", 1, true), "expected canonical goal row " .. row)
        end
        local _, reloaded = readByItem()
        equal(reloaded.ShortHigh.priority, 1)
        equal(reloaded.BatchLow.priority, -1)

        local corruptRows = { legacyBatch .. "\tp1" }
        for _, suffix in ipairs({ "p0", "p01", "p-01", "p2", "p-2", "phigh", "p+1", "p1\tp-1" }) do
            corruptRows[#corruptRows + 1] = short .. "\t" .. suffix
        end
        for _, row in ipairs(corruptRows) do
            writeRows({ high, row })
            local corrupt, reason = goalMod.read(path, function() error("corrupt goal file must not fall back") end)
            equal(#corrupt, 0)
            assert(reason, "expected fail-closed priority row " .. row)
        end
    end, debug.traceback)
    os.remove(path)
    os.remove(path .. ".previous")
    if not ok then error(err, 0) end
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
            local facilityActions = {}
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
                            if hit.action == "cycleFarmCrop" or hit.action == "cycleFacilityMode" then
                                facilityActions[hit.id] = hit.action
                            end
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
                facilityActions = facilityActions,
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

        -- Facility controls use the same seven-row pages, outside the goal summary.
        local mode = {
            id = "configurable", kind = "multi_product", camp = "c1", masterId = "Mill",
            productItem = "Ore", currentProductId = "mode2",
            availableModes = {
                { productId = "mode1", itemId = "Ore", label = "Ore A" },
                { productId = "mode2", itemId = "Ore", label = "Ore B" },
                { productId = "mode3", itemId = "Stone", label = "Stone" },
            },
        }
        local farm = {
            id = "farm", kind = "farm", camp = "c1", masterId = "Garden",
            availableCrops = { { cropId = "a", itemId = "Berry" }, { cropId = "b", itemId = "Wheat" } },
        }
        snap.gatherers = {
            { id = "single", kind = "farm", availableCrops = { { cropId = "a" } } },
            { id = "bad", kind = "multi_product", availableModes = { {}, { productId = "p" }, { productId = "p" } } },
        }
        local function renderFacilities(rows, page)
            local lookups = 0
            local view = dashboard.goalConsole(snap, rows, {
                lang = lang, page = page, facilityLabel = function(id)
                    lookups = lookups + 1
                    return "Label " .. id
                end,
            })
            equal(view.summary.total, #rows)
            return inspectLayout({ lang = lang, content = view }), view, lookups
        end
        local empty, v = renderFacilities({}, 1)
        equal(#v.rows, 0)
        equal(countExactText(empty.texts, i18n.t(lang, "goal_empty")), 1)
        snap.gatherers[3], snap.gatherers[4] = mode, farm
        local mixed = { table.unpack(goalRows) }
        mixed[5] = { isBuildSite = true, siteId = "site1", state = "running" }
        mixed[6] = { isBuildSite = true, siteId = "site2", state = "running" }
        local first, pageOne, n = renderFacilities(mixed, 1)
        equal(pageOne.summary.facilities, 2)
        equal(pageOne.pages, 2)
        equal(n, 1)
        equal(first.actions.goalRemove, 4)
        equal(first.actions.cancelBuildSite, 2)
        equal(first.actions.nextPage, 1)
        equal(first.facilityActions.configurable, "cycleFacilityMode")
        equal(first.actions.cycleFarmCrop, nil)
        equal(countExactText(first.texts, "Label Mill"), 1)
        equal(countExactText(first.texts, i18n.t(lang, "build_facility_current_fmt"):format("Ore B")), 1)
        equal(countExactText(first.texts, i18n.t(lang, "build_facility_next_fmt"):format("Stone")), 1)
        local second = renderFacilities(mixed, 2)
        equal(second.facilityActions.farm, "cycleFarmCrop")
        equal(second.actions.goalRemove, nil)
        equal(second.actions.goalToggle, nil)
        equal(second.actions.cycleFacilityMode, nil)
        equal(countExactText(second.texts, i18n.t(lang, "build_facility_next_fmt"):format("Berry")), 1)
        farm.pendingSwitch = "Wheat"
        local pending = renderFacilities({}, 2)
        equal(pending.actions.cycleFarmCrop, nil)
        equal(pending.facilityActions.configurable, "cycleFacilityMode")
        equal(countExactText(pending.texts, i18n.t(lang, "goal_empty")), 1)
        equal(countExactText(pending.texts, i18n.t(lang, "build_facility_pending")), 1)
        equal(countExactText(pending.texts, i18n.t(lang, "build_facility_requested_fmt"):format("Wheat")), 1)
        h.resetCounts()
        renderFacilities({}, 1)
        equal(h.counts.clearChildren, 0)
        equal(h.counts.staticConstruct, 0)
        local search
        for _, slot in ipairs(pending.interactives) do
            if slot.x == 48 and slot._widget._cls:find("EditableTextBox", 1, true) then search = slot._widget end
        end
        equal(search._hint, lang == "en-US" and "Search items or buildings" or "搜物品或建筑")
        search:SetKeyboardFocus()
        search:SetText(FText("正在选词"))
        for i = 1, 49 do
            snap.gatherers[i] = { id = "mill" .. i, kind = mode.kind, camp = mode.camp,
                masterId = mode.masterId, availableModes = mode.availableModes }
        end
        for page = 1, 7 do
            local grid, data, lookups = renderFacilities({}, page)
            equal(data.pages, 7)
            equal(lookups, 7)
            equal(grid.actions.cycleFacilityMode, 7)
            for i = data.first, data.last do equal(grid.facilityActions["mill" .. i], "cycleFacilityMode") end
            equal(search._text, "正在选词")
            equal(search:HasKeyboardFocus(), true)
        end
        snap.baseAvailability = { c1 = "unloaded_or_inaccessible" }
        local unloaded = renderFacilities({}, 7)
        equal(next(unloaded.facilityActions), nil)
        snap.baseAvailability = nil
        snap.incomplete = true
        local syncing = renderFacilities({}, 1)
        equal(next(syncing.facilityActions), nil)
        panel.close(ctx)
    end
end)

test("Multiplayer F10 separates one-time orders, transfers and two-step unlock without exposing host controls", function()
    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local en = lang == "en-US"
        local h = newPanelHarness()
        local panel, pawn = h.panel, h.makePawn("GuestPawn")
        local ctx = { pc = h.makePC("GuestPC", pawn, false), pawn = pawn, currentCamp = "c1" }
        local snap = { gatherers = {} }
        for i = 1, 7 do
            snap.gatherers[i] = { id = "mill" .. i, kind = "multi_product", camp = "c1",
                availableModes = { { productId = "a" }, { productId = "b" } } }
        end
        local rows = { { id = "goal", target = 9 }, { isBuildSite = true, siteId = "site" } }
        local state = {
            lang = lang, serverGuest = true, candPages = 2, itemId = "Ore", selectedStock = 8,
            targetDraft = "10", targetError = "Stale host input", guestCanOrder = true,
            candidates = { { id = "Ore", stock = 8 }, { id = "build:Mill", kind = "build", unlocked = true } },
            selectedBuildCanQueueMissing = true, stageBeforePlacement = true, expeditionActionKind = "start",
            pendingBuild = {}, needsReview = true, reviewModal = {}, inspectorOpen = true, inspector = {},
            exceptionDetail = {}, exceptions = { { canReview = true } }, externalDemandCount = 1,
            buildFeedback = "Guest feedback", buildFeedbackTone = "warn",
        }
        local allowed = { close=true, toggleLanguage=true, goalCycleCamp=true, manualRefresh=true,
            goalSearchItem=true, goalCycleSearchScope=true, goalPickItem=true, goalCandPrev=true,
            goalCandNext=true, prevPage=true, nextPage=true }
        local function render(expected, label)
            local content = dashboard.goalConsole(snap, rows, state)
            content.guestCanOrder = state.guestCanOrder
            content.guestPending, content.guestConfirm = state.guestPending, state.guestConfirm
            panel.show(ctx, { lang = lang, content = content })
            local actions, captions, controls = {}, {}, {}
            local search, target, notice, feedback
            for _, s in ipairs(h.activeWidgets()) do
                local w = s._widget
                if w._cls:find("Button", 1, true) or w._cls:find("EditableTextBox", 1, true) then
                    for _, o in ipairs(controls) do
                        assert(s.x >= o.x + o.w or o.x >= s.x + s.w or s.y >= o.y + o.h or o.y >= s.y + s.h,
                            "overlapping guest controls")
                    end
                    controls[#controls + 1] = s
                end
                if w._cls:find("Button", 1, true) then
                    w._pressed = true
                    local hit = assert(panel.hitTest(ctx))
                    w._pressed = false
                    assert(allowed[hit.action] or hit.action == expected, "unexpected guest action " .. tostring(hit.action))
                    if hit.action == "guestAcknowledge" then assert(s.x >= 1092 and s.y >= 620) end
                    actions[hit.action] = hit
                elseif w._cls:find("EditableTextBox", 1, true) then
                    if s.x == 48 then search = w else assert(not target); target = w end
                elseif w._text == "Guest feedback" then
                    assert(s.x >= 1092 and s.y >= 620 and not feedback)
                    feedback = true
                elseif w._text:find(en and "Synced stock only" or "仅已同步库存", 1, true) then
                    notice = true
                else
                    captions[w._text] = true
                end
            end
            for action in pairs(allowed) do assert(actions[action], action) end
            assert(search and notice and (feedback or not state.buildFeedback))
            assert(not captions["Stale host input"])
            equal(target ~= nil, state.selectedKind ~= "build")
            if expected then assert(actions[expected], expected) end
            if label then assert(captions[label], label) end
            return search, actions, target
        end
        local submit = en and "Submit to server" or "提交到服务器"
        local unlock = en and "I've checked · Unlock" or "我已核对 · 解除锁定"
        local search, global, target = render("guestOrder", submit)
        equal(global.guestOrder.itemId, "Ore")
        equal(global.guestOrder.campId, "*")
        equal(global.guestOrder.currentCamp, "c1")
        equal(panel.readTargetText(ctx), "10")
        assert(panel.focusTarget(ctx))
        target:SetText(FText("23"))
        state.campId = "c1"
        local _, here = render("guestOrder", submit)
        equal(here.guestOrder.campId, "c1")
        equal(panel.focusedInput(ctx), "target")
        equal(panel.readTargetText(ctx), "23")
        state.guestCanOrder = false
        render()
        state.campId = "c2"
        local _, remote = render("guestTransfer", en and "Transfer to current base" or "调入当前据点")
        equal(remote.guestTransfer.itemId, "Ore")
        equal(remote.guestTransfer.campId, "c2")
        equal(remote.guestTransfer.currentCamp, "c1")
        equal(panel.readTargetText(ctx), "23")
        state.guestPending = true
        local _, pending = render("guestAcknowledge", unlock)
        equal(pending.guestAcknowledge.confirm, false)
        state.campId, state.guestCanOrder = "*", true
        render("guestAcknowledge", unlock)
        state.itemId, ctx.currentCamp, state.guestConfirm, state.buildFeedback = nil, nil, true, nil
        local _, confirm = render("guestAcknowledge", en and "Confirm unlock without resending" or "确认解锁，不重发")
        equal(confirm.guestAcknowledge.confirm, true)
        state.guestPending, state.guestConfirm, state.buildFeedback = false, false, "Guest feedback"
        state.itemId = "Ore"
        render() -- no current base
        ctx.currentCamp, state.itemId = "c1", nil
        render() -- no selection
        search:SetKeyboardFocus()
        search:SetText(FText("正在选词"))
        state.page, state.candPage = 2, 2
        state.itemId, state.selectedKind, state.selectedBuildId = "build:Mill", "build", "Mill"
        render() -- missing unlock evidence
        state.selectedBuildUnlocked = false
        render()
        state.selectedBuildUnlocked, allowed.manualBuild = true, true
        local sameSearch, actions = render()
        equal(actions.manualBuild.buildId, "Mill")
        equal(sameSearch, search)
        equal(search._text, "正在选词")
        equal(search:HasKeyboardFocus(), true)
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
            remoteDispatch = true,
            sharedBaseStorage = true,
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

        -- Selection, not mere presence of an ended order, determines the safe actions.
        local records = {
            native = { kind = "P", orderId = "native", manual = true, item = "Ingot", first = "s1",
                second = "c1", count = 10, baseline = 3, reasonCode = "native_order_ended" },
            other = { kind = "P", orderId = "other", manual = true, item = "Nail", first = "s2",
                second = "c1", count = 2, baseline = 0, reasonCode = "prev_session" },
        }
        local function inspectSelected(id, deps)
            local modal = require("industrial_diagnostics").buildReviewModal(deps, ctx, snap, records, lang)
            modal.selectedId = id
            local result = inspectModal(dashboard.goalConsole(snap, {}, {
                lang = lang, automation = false, campId = "c1", needsReview = true, reviewModal = modal,
            }), "selected:" .. id .. ":" .. lang)
            return result, modal.items[1].pauseHint
        end
        local native = inspectSelected("native", {})
        equal(native.actions.acknowledge, 1)
        equal(native.actions.acknowledgeAndResume, nil)
        assert(hasText(native.texts, i18n.t(lang, "review_ack_pause_btn")))
        assert(not hasText(native.texts, i18n.t(lang, "review_ack_resume_btn")))
        assert(hasText(native.texts, en and "Queue ?" or "队列 ?"))
        local ordinary = inspectSelected("other", { nativeAckBlocked = true })
        equal(ordinary.actions.acknowledge, 1)
        equal(ordinary.actions.acknowledgeAndResume, 1)
        for _, deps in ipairs({ { nativeAckBlocked = true }, { rt = { goalError = "corrupt goals" } } }) do
            local unsafe, hint = inspectSelected("native", deps)
            equal(unsafe.actions.acknowledge, nil)
            equal(unsafe.actions.acknowledgeAndResume, nil)
            assert(hint and hint ~= "" and hasText(unsafe.texts, hint))
        end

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
        equal(headerActions.openBuildModal, nil)
        equal(headerActions.toggleInspector, nil)
        for k in pairs(headerActions) do
            assert(k == "toggleLanguage" or k == "close",
                ("header:%s unexpected button action: %s"):format(lang, k))
        end
        equal(allActions.toggleInspector, nil)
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
                    if w._cls:find("Border", 1, true) and s.x == 1112 and s.w == 3 and s.h == 36 then
                        if s.y == 380 then
                            approxColor(w._brushColor, 82, 174, 232) -- palette.accent (slate-cyan)
                            foundExp2Stripe = true
                        elseif s.y == 420 then
                            approxColor(w._brushColor, 236, 182, 76) -- palette.warning (amber)
                            foundExp3Stripe = true
                        end
                    elseif w._cls:find("TextBlock", 1, true) then
                        local txt = tostring(w._text or "")
                        for _, o in ipairs(card1Labels) do
                            assert(not boxesOverlap(s, o),
                                ("card1:%s overlapping labels '%s' / '%s'"):format(lang, txt, tostring(o._widget._text)))
                        end
                        card1Labels[#card1Labels + 1] = s
                        if s.y >= 380 and s.y < 420 then
                            assert(not txt:find("SAN", 1, true), "expState=2 row must NOT render fake SAN: " .. txt)
                            if s.x == 1502 then
                                approxColor(w._color.SpecifiedColor, 82, 174, 232)
                                foundExp2Status = true
                            end
                        elseif s.y >= 420 and s.y < 460 then
                            assert(not txt:find("SAN", 1, true), "expState=3 row must NOT render fake SAN: " .. txt)
                            if s.x == 1502 then
                                approxColor(w._color.SpecifiedColor, 236, 182, 76)
                                foundExp3Status = true
                            end
                        elseif s.y >= 460 and s.y < 500 and s.x == 1502 then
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
                        approxColor(w._brushColor, 236, 182, 76) -- palette.warning (amber)
                        foundAmberCardBorder = true
                    elseif s.x == 1112 and s.y == 680 and s.w == 3 and s.h == 40 then
                        approxColor(w._brushColor, 236, 182, 76)
                        foundAmberStripe = true
                    end
                elseif w._cls:find("Button", 1, true) then
                    for _, o in ipairs(warnInteractives) do
                        assert(not boxesOverlap(s, o), "card2_warn:" .. lang .. " overlapping buttons")
                    end
                    warnInteractives[#warnInteractives + 1] = s
                    if s.x == 1112 and s.y == 680 and s.w == 560 and s.h == 40 then
                        approxColor(w._bgColor, 62, 48, 22) -- palette.warnBg
                        foundWarnBgBtn = true
                    end
                elseif w._cls:find("TextBlock", 1, true) then
                    for _, o in ipairs(warnLabels) do
                        assert(not boxesOverlap(s, o), "card2_warn:" .. lang .. " overlapping labels")
                    end
                    warnLabels[#warnLabels + 1] = s
                    if s.x == 1112 and s.y == 634 then
                        approxColor(w._color.SpecifiedColor, 236, 182, 76)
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
                        approxColor(w._brushColor, 232, 84, 92) -- palette.danger (muted crimson)
                        foundRedCardBorder = true
                    elseif s.x == 1112 and s.y == 680 and s.w == 3 and s.h == 40 then
                        approxColor(w._brushColor, 232, 84, 92) -- error stripe muted crimson
                        foundErrRowStripe = true
                    elseif s.x == 1112 and s.y == 726 and s.w == 3 and s.h == 40 then
                        approxColor(w._brushColor, 236, 182, 76) -- warn stripe amber
                        foundWarnRowStripe = true
                    end
                elseif w._cls:find("Button", 1, true) then
                    for _, o in ipairs(mixInteractives) do
                        assert(not boxesOverlap(s, o), "card2_mixed:" .. lang .. " overlapping buttons")
                    end
                    mixInteractives[#mixInteractives + 1] = s
                    if s.x == 1112 and s.y == 680 and s.w == 560 and s.h == 40 then
                        approxColor(w._bgColor, 64, 24, 30) -- palette.dangerBg
                        foundErrRowBtn = true
                    elseif s.x == 1112 and s.y == 726 and s.w == 560 and s.h == 40 then
                        approxColor(w._bgColor, 62, 48, 22) -- palette.warnBg
                        foundWarnRowBtn = true
                    end
                elseif w._cls:find("TextBlock", 1, true) then
                    for _, o in ipairs(mixLabels) do
                        assert(not boxesOverlap(s, o),
                            ("card2_mixed:%s overlapping labels '%s' / '%s'"):format(lang, tostring(w._text), tostring(o._widget._text)))
                    end
                    mixLabels[#mixLabels + 1] = s
                    if s.x == 1112 and s.y == 634 then
                        approxColor(w._color.SpecifiedColor, 232, 84, 92)
                        foundRedTitle = true
                    elseif s.x == 1126 and s.y == 689 then
                        approxColor(w._color.SpecifiedColor, 232, 84, 92)
                        foundErrRowTitle = true
                    elseif s.x == 1126 and s.y == 735 then
                        approxColor(w._color.SpecifiedColor, 236, 182, 76)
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
local mockSlotSeq = 20000
local function mockStationSlotId(label)
    mockSlotSeq = mockSlotSeq + 1
    local id = { ID = { A = mockSlotSeq, B = 0, C = 0, D = 0 } }
    return function() return { ContainerId = id, SlotIndex = 0, testLabel = label } end
end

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
        time = os.time,
        gameSnapshot = game.snapshot,
        gameCreatePreviewStepper = game.createPreviewStepper,
        gameCollectStationOutput = game.collectStationOutput,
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
        farms = {},
        ranches = {},
        generators = {},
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
                    local index = #slots
                    slots[index + 1] = {
                        IsValid = valid,
                        StackCount = count,
                        ItemId = { StaticId = asName(item) },
                        IsMaxStack = function() return false end,
                        GetSlotId = function() return { ContainerId = { ID = containerGuid }, SlotIndex = index,
                            testLabel = "slot_" .. item } end,
                    }
                end
            end
            if #slots == 0 or controls.freeChestSlot then
                slots[#slots + 1] = {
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
            Cancel_ServerInternal = function(self, pid)
                self._cancelledBy = pid
                self._cancelCalls = (self._cancelCalls or 0) + 1
                self._currentRecipe = "None"
                self._remain = 0
            end,
        }
        world.stations[#world.stations + 1] = stModel
        return stModel
    end

    local initialCamps = opts.camps or { { name = "Alpha", stock = { Ore = 20, Ingot = 10 } } }
    for idx, c in ipairs(initialCamps) do
        makeWorldCamp(idx, c.name, c.stock)
    end
    if opts.stations ~= false then
        addWorldStation(world.camps[opts.stationCamp or 1], 301, { "refine_ingot", "craft_nail" })
    end

    local pawn = ph.makePawn("MainTestPawn")
    pawn.K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 0 } end
    local initCamp = world.camps[world.currentCampIndex]
    local insideCampGuid = (initCamp and initCamp.active)
        and { A = initCamp.guid.A, B = initCamp.guid.B, C = initCamp.guid.C, D = initCamp.guid.D }
        or { A = 0, B = 0, C = 0, D = 0 }
    pawn.InsideBaseCampCheckComponent = {
        IsValid = valid,
        NowInsideBaseCampID = insideCampGuid,
        GetInsideBaseCampID = function(self) return self.NowInsideBaseCampID end,
    }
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
        GetPlayerId = function() return 101 end,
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
            for _, g in ipairs(world.gatherers) do
                if g._idA == id.A and g._valid then return g end
            end
            for _, f in ipairs(world.farms) do
                if f._idA == id.A and f._valid then return f end
            end
            for _, r in ipairs(world.ranches) do
                if r._idA == id.A and r._valid then return r end
            end
            for _, g in ipairs(world.generators) do
                if g._idA == id.A and g._valid then return g end
            end
            for _, e in ipairs(world.expeditions) do
                if e._idA == id.A and e._valid then return e end
            end
            return nil
        end,
        FindModel = function() return { IsValid = valid, GroupIdBelongTo = world.guildGuid } end,
    }
    local itemNetwork = { IsValid = valid, RequestMoveToContainer_ToServer = function(self, ticket, dest, moves)
        assert(controls.moveRequest, "unexpected transfer request")
        local slot = moves and moves[1] and moves[1].SlotId
        if type(slot) == "table" and slot.testLabel then
            moves[1].SlotId = slot.testLabel
        end
        return controls.moveRequest(self, ticket, dest, moves)
    end }
    local itemTransmitter = { IsValid = valid, GetItem = function() return itemNetwork end }
    local palUtil = {
        IsValid = valid,
        GetLocalPlayerState = function() return playerState end,
        GetBaseCampManager = function() return baseManager end,
        GetMapObjectManager = function() return mapManager end,
        GetNetworkTransmitter = function()
            if controls.moveRequest then return itemTransmitter end
        end,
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
            bCanTransportOut = true,
            Initialize = function(_, factory) boundFactory = factory end,
            CanStartProduction = function()
                return controls.productionCheck and controls.productionCheck() or 0
            end,
            UpdateProductSetting_TransportToStorage = function(self, enabled) self.bCanTransportOut = enabled end,
            StartProduction = function()
                if controls.productionRequest then controls.productionRequest(boundFactory, settings._n) end
                if boundFactory then
                    boundFactory._currentRecipe = settings._id
                    boundFactory._remain = settings._n
                end
            end,
        }
    end

    os.clock = function() return fakeClock end
    if type(opts.fixedTime) == "function" then
        os.time = opts.fixedTime
    elseif opts.fixedTime then
        os.time = function() return opts.fixedTime end
    end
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
        elseif cls == "PalMapObjectFarmBlockV2Model" then
            return world.farms
        elseif cls == "PalMapObjectMonsterFarmModel" then
            return world.ranches
        elseif cls == "PalMapObjectGenerateEnergyModel" then
            return world.generators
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
    local configPath = tempBase .. "\\config-" .. profile .. ".tsv"
    if opts.preSeed then
        opts.preSeed({
            profile = profile,
            tempBase = tempBase,
            goalsPath = goalsPath,
            ordersPath = ordersPath,
            configPath = configPath,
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
            if s._widget._cls:find("EditableTextBox", 1, true) and s.x == 694 then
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
        game.collectStationOutput = saved.gameCollectStationOutput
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
        os.time = saved.time
        os.execute('rmdir /S /Q "' .. tempBase .. '" >NUL 2>&1')
    end

    return {
        panel = panel,
        ph = ph,
        pc = pc,
        hud = hud,
        addStation = addWorldStation,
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

local function seedRemoteConfig(paths)
    local config = require("industrial_config")
    local cfg = config.defaults()
    cfg.experimentalRemoteDispatch = true
    cfg.palAutoDispatch = false
    assert(config.write(paths.configPath, cfg))
end

local function submitMainBatch(h, item)
    h.clickButtonByText(item)
    h.setTargetInput("2")
    h.clickButtonByText("设定并执行")
    h.runAllDelays()
end

test("Main retries a declined remote production route on arrival during its cooldown", function()
    local h = newMainHarness({
        camps = { { name = "Alpha" }, { name = "Beta", stock = { Ore = 50 } } },
        stationCamp = 2,
        preSeed = seedRemoteConfig,
        fixedTime = 1700000000,
    })
    local ok, err = xpcall(function()
        local checked, requested = 0, 0
        h.controls.productionCheck = function()
            checked = checked + 1
            return h.world.currentCampIndex == 1 and 2 or 0
        end
        h.controls.productionRequest = function(factory, count)
            local record = assert(journal.read(h.ordersPath))[ingot]
            equal(record.second, h.world.camps[2].hex)
            equal(record.count, count)
            requested = requested + 1
            equal(factory, h.world.stations[1])
        end
        h.pressKey("F10")
        h.runAllDelays()
        submitMainBatch(h, "金属锭")
        equal(checked, 1)
        equal(requested, 0)
        equal(next(assert(journal.read(h.ordersPath))), nil)

        h.advanceClock(8)
        h.fireLoop()
        h.runAllDelays()
        equal(checked, 1)

        h.world.currentCampIndex = 2
        h.advanceClock(8)
        h.fireLoop()
        h.runAllDelays()
        equal(checked, 2)
        equal(requested, 1)
        equal(h.world.stations[1]._remain, 2)
        local record = assert(journal.read(h.ordersPath))[ingot]
        equal(record.seen, true)
        equal(record.manual, false)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

local function verifyUncertainMainRequest(kind)
    local producing = kind == "P"
    local h = newMainHarness({
        camps = {
            { name = "Alpha", stock = not producing and { Ingot = 12 } or nil },
            { name = "Beta", stock = producing and { Ore = 50 } or nil },
        },
        stations = producing,
        stationCamp = 2,
        preSeed = seedRemoteConfig,
    })
    local ok, err = xpcall(function()
        local key = producing and ingot or false
        local requested = 0
        local beforeRequest = function()
            local intent = assert(journal.read(h.ordersPath))[key]
            equal(intent.kind, kind)
            equal(intent.manual, false)
            equal(intent.count, 2)
            requested = requested + 1
            error("native outcome unknown")
        end
        if producing then
            h.controls.productionRequest = beforeRequest
        else
            h.controls.moveRequest = beforeRequest
        end
        local function requestGoal()
            h.pressKey("F10")
            h.runAllDelays()
            if not producing then h.clickButtonByText("Alpha") end
            submitMainBatch(h, "金属锭")
            h.advanceClock(8)
            h.fireLoop()
            h.runAllDelays()
        end
        requestGoal()
        equal(requested, 1)
        local record = assert(journal.read(h.ordersPath))[key]
        equal(record.manual, true)
        equal(record.seen, false)
        equal(record.second, h.world.camps[2].hex)
        if not producing then equal(record.first, h.world.camps[1].hex) end

        -- Re-read the durable state through the normal map/session-reset entry point.
        h.fireLoadMapPre()
        h.advanceClock(1)
        requestGoal()
        h.advanceClock(30)
        h.fireLoop()
        h.runAllDelays()
        equal(requested, 1)
        equal(assert(journal.read(h.ordersPath))[key].manual, true)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end

test("Main durably blocks duplicate production when the native call throws after intent", function()
    verifyUncertainMainRequest("P")
end)

test("Main durably blocks duplicate transfer when the native call throws after intent", function()
    verifyUncertainMainRequest("T")
end)

test("Main records scheduled opportunities, preserves credit during queue waits, and clears it on a persisted target edit", function()
    local goalMod = require("industrial_goal")
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 200, Ingot = 5 } } },
        recipes = {
            refine_ingot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 2 },
            craft_nail = { Product_Id = "Nail", Product_Count = 2, Material1_Id = "Ore", Material1_Count = 1 },
        },
        preSeed = function(paths)
            local camp, goals = paths.world.camps[1].hex, {}
            assert(goalMod.upsert(goals, camp, ingot, 10))
            assert(goalMod.upsert(goals, camp, "Nail", 8))
            assert(goalMod.write(paths.goalsPath, goals))
        end,
    })
    local originalPlan, originalRecord = planner.nextForGoals, goalMod.recordArbitration
    local plans, selections = 0, {}
    local ok, err = xpcall(function()
        planner.nextForGoals = function(...)
            plans = plans + 1
            return originalPlan(...)
        end
        goalMod.recordArbitration = function(runtime, selected, diagnostics)
            originalRecord(runtime, selected, diagnostics)
            selections[#selections + 1] = { selected = selected, runtime = runtime }
        end
        h.pressKey("F10")
        h.runAllDelays()
        equal(#selections, 0)
        h.clickButtonByText("金属锭")
        h.setTargetInput("5")
        h.clickButtonByText("设定并执行")
        assert(plans > 0, "expected a display plan before the scheduled tick")
        equal(#selections, 0)

        h.runAllDelays()
        equal(#selections, 1)
        local camp = h.world.camps[1].hex
        local ingotGoal = goalMod.makeId(camp, ingot)
        equal(selections[1].selected, goalMod.makeId(camp, "Nail"))
        local runtime = selections[1].runtime
        equal(runtime.readySkips[ingotGoal], 1)
        equal(h.world.stations[1]._remain, 4)

        h.advanceClock(8)
        h.fireLoop()
        h.runAllDelays()
        equal(#selections, 2)
        equal(selections[2].selected, nil)
        equal(runtime.readySkips[ingotGoal], 1)

        h.setTargetInput("5")
        h.clickButtonByText("设定并执行")
        equal(runtime.readySkips[ingotGoal], 1)
        h.setTargetInput("6")
        h.clickButtonByText("设定并执行")
        local savedGoals = assert(goalMod.read(h.goalsPath))
        equal(savedGoals[1].id, ingotGoal)
        equal(savedGoals[1].target, 11)
        equal(runtime.readySkips[ingotGoal], nil)
        equal(#selections, 2)
    end, debug.traceback)
    planner.nextForGoals, goalMod.recordArbitration = originalPlan, originalRecord
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Main priority button persists while paused, rolls back on write failure, and survives a quantity edit", function()
    local goalMod = require("industrial_goal")
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 5 } } },
        preSeed = function(paths)
            local camp, goals = paths.world.camps[1].hex, {}
            assert(goalMod.upsert(goals, camp, ingot, 10, { baseStock = 5, batchCount = 5 }))
            assert(goalMod.write(paths.goalsPath, goals))
        end,
    })
    local originalWrite = goalMod.write
    local ok, err = xpcall(function()
        local nativeCalls = 0
        h.controls.productionRequest = function() nativeCalls = nativeCalls + 1 end
        local goalId = goalMod.makeId(h.world.camps[1].hex, ingot)
        local function checkPriority(expected, target)
            local goals = assert(goalMod.read(h.goalsPath))
            equal(#goals, 1)
            equal(goals[1].id, goalId)
            equal(goals[1].priority or 0, expected)
            equal(goals[1].target, target)
        end

        h.pressKey("F10")
        h.runAllDelays()
        assert(h.findButtonByText("暂停"))
        assert(h.findButtonByText("删除"))
        h.clickButtonByText("普通优先级")
        checkPriority(1, 10)
        assert(h.findButtonByText("高优先级"))
        h.clickButtonByText("中 / EN")
        assert(h.findButtonByText("Pause"))
        assert(h.findButtonByText("Del"))
        h.clickButtonByText("High priority")
        checkPriority(-1, 10)
        h.clickButtonByText("Low priority")
        checkPriority(0, 10)

        goalMod.write = function() return nil, "simulated priority save failure" end
        h.clickButtonByText("Normal priority")
        goalMod.write = originalWrite
        checkPriority(0, 10)
        assert(h.findButtonByText("Normal priority"))
        equal(h.hasActiveText("simulated priority save failure"), true)

        h.clickButtonByText("Normal priority")
        checkPriority(1, 10)
        h.clickButtonByText("中 / EN")
        assert(h.findButtonByText("高优先级"))
        h.advanceClock(16)
        h.fireLoop()
        h.runAllDelays()
        equal(nativeCalls, 0)
        equal(h.hasActiveText("继续运行"), true)
        local legacyPath = h.tempBase .. "\\targets-" .. h.profile .. ".tsv"
        local legacyFile = io.open(legacyPath, "rb")
        if legacyFile then legacyFile:close() end
        equal(legacyFile, nil)

        h.clickButtonByText("金属锭")
        h.setTargetInput("7")
        h.clickButtonByText("设定并执行")
        checkPriority(1, 12)
        equal(nativeCalls, 0)
    end, debug.traceback)
    goalMod.write = originalWrite
    h.cleanup()
    if not ok then error(err, 0) end
end)

-- Allow staged output to wait or move partially. The real pickup adapter still
-- records a pre-RPC ticket, reads both inventories and verifies conservation.
local function managedOutput(h, campIndex)
    local camp, station = h.world.camps[campIndex], h.world.stations[1]
    local stock = h.world.stockByCamp[camp.hex]
    local output = {
        IsValid = function() return true end, StackCount = 0, ItemId = { StaticId = FName(ingot) },
        GetSlotId = mockStationSlotId("managed_output"), limit = 0,
    }
    station.GetProductSlot = function() return output end
    h.controls.freeChestSlot = true
    local collect = game.collectStationOutput
    game.collectStationOutput = function(ctx, snap, st, opts)
        if st.model == station and output.limit == 0 then return nil, "pickup deferred", "delivery" end
        return collect(ctx, snap, st, opts)
    end
    h.controls.moveRequest = function(_, ticket, dest, moves)
        local item = output.ItemId.StaticId:ToString()
        local records = assert(journal.read(h.ordersPath))
        local pending = assert(records[false])
        assert(records[item].managedPickup and journal.validMoveEvidence(pending.move))
        equal(pending.item, item)
        equal(pending.move.ticket, game.guid(ticket))
        equal(pending.move.source, game.guid(output:GetSlotId().ContainerId.ID))
        equal(pending.move.destination, game.guid(camp.container:GetId().ID))
        equal(pending.move.destination, game.guid(dest.ID))
        equal(pending.move.beforeSource, output.StackCount)
        equal(pending.move.beforeDestination, stock[item] or 0)
        equal(moves[1].SlotId, "managed_output")
        equal(moves[1].Num, pending.count)
        local n = math.min(output.limit, moves[1].Num)
        output.StackCount, output.limit = output.StackCount - n, output.limit - n
        stock[item] = (stock[item] or 0) + n
    end
    return output
end

test("Main journals one shared prerequisite order before asking the native station and waits for chest delivery", function()
    local goalMod = require("industrial_goal")
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 40 } } },
        recipes = {
            refine_ingot = { Product_Id = "Ingot", Product_Count = 3, Material1_Id = "Ore", Material1_Count = 2 },
            craft_nail = { Product_Id = "Nail", Product_Count = 1, Material1_Id = "Ingot", Material1_Count = 2 },
            craft_tile = { Product_Id = "Tile", Product_Count = 1, Material1_Id = "Ingot", Material1_Count = 2 },
        },
        unlocked = { refine_ingot = true, craft_nail = true, craft_tile = true },
        fixedTime = 1700000000,
        preSeed = function(paths)
            local camp, goals = paths.world.camps[1].hex, {}
            assert(goalMod.upsert(goals, camp, "Nail", 2))
            assert(goalMod.upsert(goals, camp, "Tile", 2))
            assert(goalMod.write(paths.goalsPath, goals))
        end,
    })
    local ok, err = xpcall(function()
        local station, camp = h.world.stations[1], h.world.camps[1].hex
        station.RecipeIds[#station.RecipeIds + 1] = FName("craft_tile")
        local output = managedOutput(h, 1)
        local requests = {}
        h.controls.productionRequest = function(factory, batches)
            local records = assert(journal.read(h.ordersPath))
            local item, intent = next(records)
            equal(next(records, item), nil)
            equal(intent.seen, false)
            equal(intent.second, camp)
            equal(intent.managedPickup, true)
            equal(factory, station)
            requests[#requests + 1] = { item = item, count = intent.count, recipe = intent.recipe, batches = batches }
        end
        local function heartbeat()
            h.advanceClock(8)
            h.fireLoop()
            h.runAllDelays()
        end

        h.pressKey("F10")
        h.runAllDelays()
        h.clickButtonByText("继续运行")
        heartbeat()
        equal(#requests, 1)
        equal(requests[1].item, ingot)
        equal(requests[1].recipe, "refine_ingot")
        equal(requests[1].count, 9)
        equal(requests[1].batches, 3)
        equal(station._remain, 3)
        heartbeat()
        equal(#requests, 1)

        station._currentRecipe, station._remain, output.StackCount = "None", 0, 9
        heartbeat()
        equal(#requests, 1)
        equal(assert(journal.read(h.ordersPath))[ingot].seen, true)

        output.limit = 9
        heartbeat()
        equal(output.StackCount, 0)
        equal(h.world.stockByCamp[camp][ingot], 9)
        equal(#requests, 2)
        equal(requests[2].item, "Nail")
        equal(requests[2].count, 2)
        equal(assert(journal.read(h.ordersPath))[ingot], nil)

        station._currentRecipe, station._remain = "None", 0
        local stock = h.world.stockByCamp[camp]
        stock[ingot] = stock[ingot] - 4
        output.ItemId.StaticId, output.StackCount, output.limit = FName("Nail"), 2, 2
        heartbeat()
        equal(output.StackCount, 0)
        equal(stock.Nail, 2)
        equal(#requests, 3)
        equal(requests[3].item, "Tile")
        equal(requests[3].recipe, "craft_tile")
        equal(requests[3].count, 2)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Main alerts on unchanged staged output at 90 seconds and clears it after verified storage delivery", function()
    local wallTime = 1700000000
    local h = newMainHarness({
        camps = { { name = "Alpha" }, { name = "Beta", stock = { Ore = 50 } } },
        stationCamp = 2,
        preSeed = seedRemoteConfig,
        fixedTime = function() return wallTime end,
    })
    local ok, err = xpcall(function()
        local notice = "成品超 90 秒未入箱"
        local station, destination = h.world.stations[1], h.world.camps[2].hex
        local output = managedOutput(h, 2)
        local function refreshAfter(seconds)
            wallTime = wallTime + seconds
            h.advanceClock(8)
            h.fireLoop()
            h.runAllDelays()
        end

        h.pressKey("F10")
        h.runAllDelays()
        h.clickButtonByText("Alpha")
        submitMainBatch(h, "金属锭")
        equal(station._remain, 2)
        equal(assert(journal.read(h.ordersPath))[ingot].second, destination)
        refreshAfter(8)
        equal(h.hasActiveText(notice), false)

        station._currentRecipe, station._remain, output.StackCount = "None", 0, 2
        refreshAfter(80)
        equal(h.hasActiveText(notice), false)
        refreshAfter(89)
        equal(h.hasActiveText(notice), false)
        refreshAfter(1)
        equal(h.hasActiveText(notice), true)
        equal(h.hasActiveText("无需人工干预"), false)
        local errorTitle
        for _, slot in ipairs(h.ph.activeWidgets()) do
            if slot._widget._text == "待搬运 · 金属锭" then errorTitle = slot._widget break end
        end
        assert(errorTitle, "expected pickup stall alert title")
        local tone = errorTitle._color.SpecifiedColor
        assert(tone.R > 0.85 and tone.G < 0.4 and tone.B < 0.4, "expected red pickup stall alert")
        equal(assert(journal.read(h.ordersPath))[ingot].manual, false)

        output.limit = 1
        refreshAfter(8)
        equal(output.StackCount, 1)
        equal(h.world.stockByCamp[destination][ingot], 1)
        equal(assert(journal.read(h.ordersPath))[ingot].delivered, 1)
        equal(h.hasActiveText(notice), false)
        assert(assert(journal.read(h.ordersPath))[ingot], "expected undelivered remainder")
        refreshAfter(90)
        equal(h.hasActiveText(notice), true)

        output.limit = 1
        refreshAfter(8)
        equal(output.StackCount, 0)
        equal(h.world.stockByCamp[destination][ingot], 2)
        equal(h.hasActiveText(notice), false)
        equal(h.hasActiveText("暂无异常提醒"), true)
        equal(assert(journal.read(h.ordersPath))[ingot], nil)
        equal(assert(require("industrial_goal").read(h.goalsPath))[1].completed, true)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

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
        --    (All unmet goals were blocked in step 4, so adaptive 20s idle backoff applies.)
        h.world.stockByCamp[campHex].Ingot = 10
        h.world.stockByCamp[campHex].Ore = 10
        h.advanceClock(20.5)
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

        -- Explicitly retire the batch before opening a fresh one. Unrelated
        -- stock changes alone no longer complete a receipt-tracked batch.
        h.clickButtonByText("单次制造")
        h.setTargetInput("42")
        h.clickButtonByText("设定并执行"); h.runAllDelays()
        h.clickButtonByText("维持库存"); h.runAllDelays()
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
        assert(oreGoal2.batchId and oreGoal2.batchId ~= oreGoal.batchId)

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
        local output = managedOutput(h, 1)
        equal(h.world.stations[1]._remain, 5)
        h.world.stations[1]._remain = 0
        h.world.stations[1]._currentRecipe = "None"
        output.StackCount, output.limit = 5, 5
        h.tickHud(8.5) -- reconciles delivery and completes batch goal (completed=true)
        equal(output.StackCount, 0)
        equal(h.world.stockByCamp[alphaHex].Ingot, 5)
        equal(assert(journal.read(h.ordersPath))[ingot], nil)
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

test("P0.1 startOrder forces UpdateProductSetting_TransportToStorage(true) when view.bCanTransportOut is false and finalizeStation records canTransportOut", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind, oldStaticConstruct = FName, FindAllOf, StaticFindObject, StaticConstructObject
    local ok, err = xpcall(function()
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        FName = function(value) return { ToString = function() return tostring(value) end } end
        local camp, guild = guid(11), guid(99)
        local campHex = game.guid(camp)
        local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }
        local function makeStationModel(idNum, transportSetting)
            local stId = guid(idNum)
            local m = {
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return camp end,
                GetInstanceId = function() return stId end,
                GetModelInstanceId = function() return stId end,
                RecipeIds = { FName("refine") },
                GetCurrentRecipeId = function() return FName("None") end,
                GetRemainCreateNum = function() return 0 end,
                GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
            }
            if transportSetting ~= nil then
                m.IsTransportToStorage = function() return transportSetting end
            end
            return m
        end
        local stTrue = makeStationModel(201, true)
        local stFalse = makeStationModel(202, false)
        local stAbsent = makeStationModel(203, nil)
        local models = { stTrue, stFalse, stAbsent }
        local byId = { [201] = stTrue, [202] = stFalse, [203] = stAbsent }
        local access = {
            IsValid = valid,
            BP_FindRow = function()
                return { Product_Id = FName(ingot), Product_Count = 1, Material1_Id = FName(ore), Material1_Count = 2 }
            end,
        }
        local technology = { IsValid = valid, IsUnlockCraftRecipe = valid, IsDeniedRecipe = function() return false end }
        local context = {
            guild = game.guid(guild),
            currentCamp = campHex,
            pc = { IsValid = valid, HasAuthority = valid },
            playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return technology end },
            baseManager = { TryGetModel = function(_, _, res) res.OutModel = base; return true end },
            mapManager = {
                FindConcreteModel = function(_, id) return byId[id.A] end,
                FindModel = function() return { IsValid = valid } end,
            },
        }
        FindAllOf = function(cls) return cls == "PalMapObjectConvertItemModel" and models or {} end
        local convertClass = { IsValid = valid }
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then
                return { GetItemRecipeDataTableAccess = function() return access end }
            end
            if path == "/Script/Pal.PalUIConvertItemModel" then return convertClass end
            return nil
        end

        local snap = game.snapshot(context)
        equal(#snap.stations, 3)
        equal(snap.stationIds[game.guid(guid(201))].canTransportOut, true)
        equal(snap.stationIds[game.guid(guid(202))].canTransportOut, false)
        equal(snap.stationIds[game.guid(guid(203))].canTransportOut, false)

        local transportUpdates = {}
        local viewCanTransportOut, retainTransportFlag = false, false
        StaticConstructObject = function()
            local selectedRecipe, selectedNum = "None", 0
            return {
                IsValid = valid,
                bCanTransportOut = viewCanTransportOut,
                ProductSettingModel = {
                    IsValid = valid,
                    SelectRecipe = function(_, r) selectedRecipe = r:ToString() end,
                    SetProductNumByInput = function(_, n) selectedNum = n end,
                    GetRecipeId = function() return FName(selectedRecipe) end,
                    GetProductNum = function() return selectedNum end,
                },
                Initialize = function() end,
                CanStartProduction = function() return 0 end,
                UpdateProductSetting_TransportToStorage = function(self, enabled)
                    transportUpdates[#transportUpdates + 1] = enabled
                    if not retainTransportFlag then self.bCanTransportOut = enabled end
                end,
                StartProduction = function() end,
            }
        end

        -- Case A: factory:IsTransportToStorage() == true, but view.bCanTransportOut == false -> MUST call UpdateProductSetting_TransportToStorage(true)
        local recipe = snap.recipes.refine
        viewCanTransportOut = false
        local startedA = game.startOrder(context, snap.stationIds[game.guid(guid(201))], recipe, 2, function() end)
        equal(startedA, false)
        equal(#transportUpdates, 1)
        equal(transportUpdates[1], true)

        -- Case B: factory:IsTransportToStorage() == true and view.bCanTransportOut == true -> skip redundant update
        viewCanTransportOut = true
        local startedB = game.startOrder(context, snap.stationIds[game.guid(guid(201))], recipe, 2, function() end)
        equal(startedB, false)
        equal(#transportUpdates, 1)

        -- Case C: factory:IsTransportToStorage() == false and view.bCanTransportOut == true -> MUST call UpdateProductSetting_TransportToStorage(true)
        viewCanTransportOut = true
        local startedC = game.startOrder(context, snap.stationIds[game.guid(guid(202))], recipe, 2, function() end)
        equal(startedC, false)
        equal(#transportUpdates, 2)
        equal(transportUpdates[2], true)

        -- Managed orders keep the output in the native machine until a
        -- two-container pickup can be recorded; ordinary callers are unchanged.
        local recorded = 0
        game.startOrder(context, snap.stationIds[game.guid(guid(201))], recipe, 2, function()
            recorded = recorded + 1
        end, { managedPickup = true })
        equal(recorded, 1)
        equal(transportUpdates[3], false)
        retainTransportFlag = true
        local rejected, _, why = game.startOrder(context, snap.stationIds[game.guid(guid(201))], recipe, 2, function()
            recorded = recorded + 1
        end, { managedPickup = true })
        equal(rejected, nil)
        equal(why, "delivery")
        equal(recorded, 1) -- failed flag verification does not persist/send an order
    end, debug.traceback)
    game.resetCaches()
    FName, FindAllOf, StaticFindObject, StaticConstructObject = oldName, oldFindAll, oldStaticFind, oldStaticConstruct
    if not ok then error(err, 0) end
end)

test("P0.1 collectStationOutput and containerAcceptRank rank chests (stacking > unfiltered > filtered), stop after an unconfirmed RPC, and throw on conservation mismatch", function()
    local oldName, oldStaticFind = FName, StaticFindObject
    local ok, err = xpcall(function()
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        FName = function(value) return { ToString = function() return tostring(value) end } end

        local campGuid = guid(50)
        local campHex = game.guid(campGuid)
        local stGuid = guid(501)
        local stHex = game.guid(stGuid)
        local gathGuid = guid(502)
        local gathHex = game.guid(gathGuid)

        local function makeChest(cid, slots, filterOffList)
            local counts = {}
            for _, s in ipairs(slots) do
                if s.StackCount > 0 and s.ItemId then
                    local id = s.ItemId.StaticId:ToString()
                    counts[id] = (counts[id] or 0) + s.StackCount
                end
            end
            return {
                _cid = cid,
                _counts = counts,
                IsValid = valid,
                GetId = function() return { ID = cid } end,
                ItemSlotArray = slots,
                GetFilterOffList = filterOffList and function() return filterOffList end or nil,
                GetItemStackCount64 = function(self, itemName)
                    return self._counts[itemName:ToString()] or 0
                end,
            }
        end
        local function makeSlot(itemId, count, maxStack)
            return {
                IsValid = valid,
                StackCount = count,
                ItemId = { StaticId = FName(itemId or "None") },
                IsMaxStack = function() return maxStack == true end,
                GetSlotId = function() return "slot_" .. tostring(itemId or "empty") end,
            }
        end

        local chestFull = makeChest("chest_full", { makeSlot("Stone", 9999, true) })
        local chestFiltered = makeChest("chest_filtered", { makeSlot("None", 0, false) }, { "Wood" })
        local chestUnfiltered = makeChest("chest_unfiltered", { makeSlot("None", 0, false) }, {})
        local chestStacking = makeChest("chest_stacking", { makeSlot(ingot, 5, false) }, { "Wood" })
        local chestById = {
            chest_full = chestFull,
            chest_filtered = chestFiltered,
            chest_unfiltered = chestUnfiltered,
            chest_stacking = chestStacking,
        }

        local prodSlot = makeSlot(ingot, 3, false)
        local remainNum = 0
        local stModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return stGuid end,
            GetModelInstanceId = function() return stGuid end,
            GetRemainCreateNum = function() return remainNum end,
            GetProductSlot = function() return prodSlot end,
        }
        local gathSlot = makeSlot(ore, 4, false)
        local gathModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return gathGuid end,
            GetModelInstanceId = function() return gathGuid end,
            GetItemContainer = function() return { IsValid = valid, ItemSlotArray = { gathSlot } } end,
        }
        local regModels = { [501] = stModel, [502] = gathModel }

        local moveAttempts = {}
        local moveHandler = nil
        local network = {
            IsValid = valid,
            RequestMoveToContainer_ToServer = function(_, _, targetContainerId, list)
                local cid = targetContainerId.ID
                moveAttempts[#moveAttempts + 1] = cid
                if moveHandler then moveHandler(cid, list[1].Num, list[1].SlotId) end
            end,
        }
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalUtility" then
                return {
                    GetNetworkTransmitter = function()
                        return { IsValid = valid, GetItem = function() return network end }
                    end,
                }
            end
            if path == "/Script/Engine.Default__KismetGuidLibrary" then
                return { IsValid = valid, NewGuid = function() return guid(999) end }
            end
            return nil
        end

        local context = {
            currentCamp = campHex,
            pc = { IsValid = valid, HasAuthority = valid },
            mapManager = {
                FindConcreteModel = function(_, id) return regModels[id.A] end,
                FindModel = function() return { IsValid = valid } end,
            },
        }
        local snapshot = {
            campById = {
                [campHex] = {
                    id = campHex,
                    containers = { chestFull, chestFiltered, chestUnfiltered, chestStacking },
                },
            },
        }
        local station = { id = stHex, camp = campHex, model = stModel }

        -- 1. Busy station (remain > 0) returns queue error before touching chests
        remainNum = 2
        local qRes, _, qCode = game.collectStationOutput(context, snapshot, station)
        equal(qRes, nil)
        equal(qCode, "queue")
        equal(#moveAttempts, 0)
        remainNum = 0

        -- 2. Prefers rank 3 (already stacking Ingot) over rank 2 (unfiltered empty) and rank 1 (filtered empty), skipping rank 0 (full)
        moveHandler = function(cid, num)
            prodSlot.StackCount = prodSlot.StackCount - num
            chestById[cid]._counts[ingot] = (chestById[cid]._counts[ingot] or 0) + num
        end
        local moved, movedItem = game.collectStationOutput(context, snapshot, station)
        equal(moved, 3)
        equal(movedItem, ingot)
        equal(#moveAttempts, 1)
        equal(moveAttempts[1], "chest_stacking")

        -- An unconfirmed reply can still arrive. Do not send the same slot to the next chest.
        chestStacking.ItemSlotArray[1].IsMaxStack = function() return true end
        prodSlot.StackCount = 2
        moveAttempts = {}
        moveHandler = function() end
        local delayed, _, delayedCode = game.collectStationOutput(context, snapshot, station)
        equal(delayed, false)
        equal(delayedCode, "collect_unconfirmed")
        equal(#moveAttempts, 1)
        equal(moveAttempts[1], "chest_unfiltered")
        equal(prodSlot.StackCount, 2)

        -- 5. Conservation mismatch (removed ~= received) throws fail-closed error!
        prodSlot.StackCount = 3
        moveHandler = function(cid)
            prodSlot.StackCount = 1 -- removed 2
            chestById[cid]._counts[ingot] = (chestById[cid]._counts[ingot] or 0) + 1 -- received 1
        end
        local okCons, consErr = pcall(game.collectStationOutput, context, snapshot, station)
        equal(okCons, false)
        assert(tostring(consErr):find("数量不一致", 1, true), "expected conservation error, got: " .. tostring(consErr))

        -- 6. Gatherer (kind == "gatherer") collects from GetItemContainer() using ranked chests (unfiltered > filtered)
        moveAttempts = {}
        moveHandler = function(cid, num)
            gathSlot.StackCount = gathSlot.StackCount - num
            chestById[cid]._counts[ore] = (chestById[cid]._counts[ore] or 0) + num
        end
        local gMoved, gItem = game.collectStationOutput(context, snapshot, {
            id = gathHex, camp = campHex, kind = "gatherer", model = gathModel,
        })
        equal(gMoved, 4)
        equal(gItem, ore)
        equal(moveAttempts[1], "chest_unfiltered")

        -- 7. game.move also prefers rank 3 > rank 2 > rank 1
        local srcCampHex = game.guid(guid(51))
        local srcSlot = makeSlot(ore, 5, false)
        local srcChest = makeChest("src_chest", { srcSlot })
        local srcId, stackingId = { ID = guid(551) }, { ID = guid(552) }
        srcSlot.GetSlotId = function() return { ContainerId = srcId, SlotIndex = 0 } end
        srcChest.GetId = function() return srcId end
        chestStacking.GetId = function() return stackingId end
        chestById[stackingId.ID] = chestStacking
        chestStacking.ItemSlotArray = { makeSlot(ore, 1, false) }
        chestStacking._counts[ore] = 1
        snapshot.campById[srcCampHex] = { id = srcCampHex, containers = { srcChest } }
        moveAttempts = {}
        moveHandler = function(cid, num)
            srcChest._counts[ore] = srcChest._counts[ore] - num
            chestById[cid]._counts[ore] = (chestById[cid]._counts[ore] or 0) + num
        end
        local transferMoved = game.move(context, snapshot, {
            source = srcCampHex, destination = campHex, item = ore, amount = 3,
        }, function() end)
        equal(transferMoved, 3)
        equal(moveAttempts[1], stackingId.ID)
    end, debug.traceback)
    FName, StaticFindObject = oldName, oldStaticFind
    if not ok then error(err, 0) end
end)

test("P0.1 Main collectReadyOutputs collects finished output and reconciles in same tick, and persists a manual hold without retry for both delayed and one-sided results", function()
    for _, failureMode in ipairs({ "zero", "mismatch" }) do
    local wallTime = 1700001000
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 1 } } },
        preSeed = function(paths)
            local config = require("industrial_config")
            local cfg = config.defaults()
            cfg.palAutoDispatch = false
            assert(config.write(paths.configPath, cfg))
        end,
        fixedTime = function() return wallTime end,
    })
    local ok, err = xpcall(function()
        local goalMod = require("industrial_goal")
        local alphaHex = h.world.camps[1].hex
        local station = h.world.stations[1]
        local output = {
            IsValid = function() return true end,
            StackCount = 0,
            ItemId = { StaticId = { ToString = function() return ingot end } },
            GetSlotId = mockStationSlotId("prod_slot_ingot"),
        }
        station.GetProductSlot = function() return output end

        local moveMode = "normal"
        local moveCalls = 0
        h.controls.moveRequest = function(_, _, _, moveList)
            moveCalls = moveCalls + 1
            local num = moveList[1].Num
            if moveMode == "normal" then
                output.StackCount = output.StackCount - num
                h.world.stockByCamp[alphaHex][ingot] = (h.world.stockByCamp[alphaHex][ingot] or 0) + num
            elseif moveMode == "zero" then
                -- 0/0 fallback: neither source nor destination changes
            elseif moveMode == "mismatch" then
                output.StackCount = output.StackCount - num
                h.world.stockByCamp[alphaHex][ingot] = (h.world.stockByCamp[alphaHex][ingot] or 0) + math.max(0, num - 1)
            end
        end

        local function scheduledTick(sec)
            wallTime = wallTime + sec
            h.advanceClock(math.max(8, sec))
            h.fireLoop()
            h.runAllDelays()
        end

        -- Open panel & submit batch of 2 Ingot (baseline=1, target=3)
        h.pressKey("F10")
        h.runAllDelays()
        submitMainBatch(h, "金属锭")
        equal(station._remain, 2)
        assert(assert(journal.read(h.ordersPath))[ingot], "expected active production delivery record")

        -- Subcase A: station finishes with 2 buffered Ingot -> single scheduled tick collects AND reconciles delivery + completes batch goal!
        station._currentRecipe, station._remain, output.StackCount = "None", 0, 2
        moveMode, moveCalls = "normal", 0
        scheduledTick(10)
        equal(moveCalls, 1)
        equal(output.StackCount, 0)
        equal(h.world.stockByCamp[alphaHex][ingot], 3)
        equal(assert(journal.read(h.ordersPath))[ingot], nil)
        equal(assert(goalMod.read(h.goalsPath))[1].completed, true)
        equal(h.hasActiveText("暂停运行"), true) -- automation still running
        equal(h.hasActiveText("点击核验接管"), false)

        -- Each uncertain case starts with a fresh world and prior verified delivery.
        submitMainBatch(h, "金属锭")
        equal(station._remain, 2)
        station._currentRecipe, station._remain, output.StackCount = "None", 0, 2
        moveMode, moveCalls = failureMode, 0
        scheduledTick(10)
        equal(moveCalls, 1)
        local pending = assert(journal.read(h.ordersPath))[false]
        assert(pending and pending.item == ingot and journal.validMoveEvidence(pending.move),
            "expected the exact persisted manual review ticket")
        equal(pending.manual, true)
        equal(h.hasActiveText("继续运行"), true)
        equal(h.hasActiveText("点击核验接管"), true)
        moveMode = "normal"
        scheduledTick(125)
        equal(moveCalls, 1)
        equal(assert(journal.read(h.ordersPath))[false].manual, true)
        h.clickButtonByText("点击核验接管")
        equal(h.hasActiveText("设备成品入箱数量异常"), true) -- collect_unconfirmed reason copy
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
    end
end)

test("P0.2 snapshot and createPreviewStepper parity for ProductItem, MultiProduct, FarmBlockV2 (Potato guard & crop table), and MonsterFarm ranches", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind = FName, FindAllOf, StaticFindObject
    local ok, err = xpcall(function()
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        FName = function(value) return { ToString = function() return tostring(value) end } end

        local campGuid, guildGuid = guid(1), guid(99)
        local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guildGuid end }
        local parentById = {}
        local concreteById = {}

        local function regObj(idNum, masterId, extra)
            local g = guid(idNum)
            local parent = { IsValid = valid, MapObjectMasterDataId = FName(masterId) }
            local m = {
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return campGuid end,
                GetInstanceId = function() return g end,
                GetModelInstanceId = function() return g end,
            }
            for k, v in pairs(extra or {}) do m[k] = v end
            parentById[idNum] = parent
            concreteById[idNum] = m
            return m, game.guid(g)
        end

        local pitModel, pitId = regObj(601, "MiningPit", {
            bIsWorkable = true,
            GetProductItemId = function() return FName("Ore") end,
            GetItemContainer = function()
                return {
                    IsValid = valid,
                    ItemSlotArray = {
                        { IsValid = valid, StackCount = 10, ItemId = { StaticId = FName("Ore") } },
                        { IsValid = valid, StackCount = 5, ItemId = { StaticId = FName("Ore") } },
                    },
                }
            end,
        })
        local multiModel, multiId = regObj(602, "StonePitV2", {
            bIsWorkable = true,
            GetCurrentProductId = function() return FName("Stone") end,
            GetItemContainerModule = function()
                return {
                    IsValid = valid,
                    GetContainer = function()
                        return {
                            IsValid = valid,
                            ItemSlotArray = {
                                { IsValid = valid, StackCount = 8, ItemId = { StaticId = FName("Stone") } },
                            },
                        }
                    end,
                }
            end,
        })
        -- FarmBlockV2_Potato deliberately contains "pot" which must NOT match EmitFlame (1)!
        local potatoFarm, potatoId = regObj(603, "FarmBlockV2_Potato", {
            GetCurrentCropDataId = function() return FName("CropRow_Potato") end,
            GetCurrentState = function() return 5 end, -- Seeding -> suit 3
        })
        local wheatFarm, wheatId = regObj(604, "FarmBlockV2_Wheat", {
            CurrentCropDataId = FName("CropRow_Wheat"),
            CurrentState = 3, -- Growup -> workSuitability nil, isWorkable true
        })
        local emptyFarm, emptyId = regObj(605, "FarmBlockV2_Empty", {
            GetCurrentCropDataId = function() return FName("None") end,
            GetCurrentState = function() return 1 end, -- NoSelect -> isWorkable false
        })
        local ranchModel, ranchId = regObj(606, "MonsterFarm", {
            GetWorkeeModule = function()
                return {
                    IsValid = valid,
                    CannotApproachByWork = function() return false end,
                    GetWork = function()
                        return {
                            IsValid = valid,
                            CurrentState = 1,
                            AssignableFixedType = 0,
                            AssignLocations = { 1, 2, 3, 4 },
                            AssignRepInfoArray = {
                                Items = {
                                    { WorkAssign = { IsValid = valid, IsAssigned = valid, SpawnItemInfoPerAction = { StaticItemId = FName("Milk") } } },
                                    { WorkAssign = { IsValid = valid, IsAssigned = valid, SpawnItemInfoPerAction = { StaticItemId = FName("Egg") } } },
                                },
                            },
                        }
                    end,
                }
            end,
        })

        local farmRows = {
            CropRow_Potato = { CropItemId = FName("Potato") },
            CropRow_Wheat = { CropItemId = FName("Wheat") },
        }
        local farmAccess = {
            IsValid = valid,
            BP_FindRow = function(_, fn, out)
                local row = farmRows[fn:ToString()]
                if not row then
                    if type(out) == "table" then out.bResult = false end
                    return nil
                end
                return row
            end,
        }
        local context = {
            guild = game.guid(guildGuid),
            pc = { IsValid = valid },
            playerState = { GuildBelongTo = { BaseCampIds = { campGuid } }, GetTechnologyData = function() return { IsValid = valid } end },
            baseManager = { TryGetModel = function(_, _, res) res.OutModel = base; return true end },
            mapManager = {
                FindConcreteModel = function(_, id) return concreteById[id.A] end,
                FindModel = function(_, id) return parentById[id.A] end,
            },
        }
        FindAllOf = function(cls)
            if cls == "PalMapObjectProductItemModel" then return { pitModel } end
            if cls == "PalMapObjectMultiProductModel" then return { multiModel } end
            if cls == "PalMapObjectFarmBlockV2Model" then return { potatoFarm, wheatFarm, emptyFarm } end
            if cls == "PalMapObjectMonsterFarmModel" then return { ranchModel } end
            return {}
        end
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then
                return {
                    GetItemRecipeDataTableAccess = function() return { IsValid = valid } end,
                    GetFarmCropDataTableAccess = function() return farmAccess end,
                }
            end
            return nil
        end

        local syncSnap = game.snapshot(context)
        local stepper = game.createPreviewStepper(context)
        local done, prevSnap, slices = false, nil, 0
        while not done do
            done, prevSnap = stepper:step(context, 0)
            slices = slices + 1
            assert(slices < 64, "preview stepper did not finish")
        end

        local function indexById(list)
            local map = {}
            for _, v in ipairs(list or {}) do map[v.id] = v end
            return map
        end

        equal(#syncSnap.gatherers, 5)
        equal(#prevSnap.gatherers, 5)
        equal(#syncSnap.ranches, 1)
        equal(#prevSnap.ranches, 1)

        local sg, pg = indexById(syncSnap.gatherers), indexById(prevSnap.gatherers)
        -- ProductItemModel
        equal(sg[pitId].kind, "gatherer")
        equal(sg[pitId].productItem, "Ore")
        equal(sg[pitId].outputItem, "Ore")
        equal(sg[pitId].outputCount, 15)
        assert(sg[pitId].model ~= nil, "sync snapshot keeps gatherer model for collectStationOutput")
        equal(pg[pitId].model, nil)
        equal(pg[pitId].outputCount, 15)

        -- MultiProductModel
        equal(sg[multiId].kind, "multi_product")
        equal(sg[multiId].productItem, "Stone")
        equal(sg[multiId].outputItem, "Stone")
        equal(sg[multiId].outputCount, 8)
        assert(sg[multiId].model ~= nil)
        equal(pg[multiId].model, nil)
        equal(pg[multiId].outputCount, 8)

        -- FarmBlockV2_Potato: CropItemId resolved & EmitFlame guard holds!
        equal(sg[potatoId].kind, "farm")
        equal(sg[potatoId].productItem, "Potato")
        equal(sg[potatoId].cropState, 5)
        equal(sg[potatoId].workSuitability, 3)
        equal(sg[potatoId].isWorkable, true)
        equal(pg[potatoId].productItem, "Potato")
        equal(pg[potatoId].workSuitability, 3)

        -- FarmBlockV2_Wheat: Growup (state 3)
        equal(sg[wheatId].kind, "farm")
        equal(sg[wheatId].productItem, "Wheat")
        equal(sg[wheatId].cropState, 3)
        equal(sg[wheatId].workSuitability, nil)
        equal(sg[wheatId].isWorkable, true)
        equal(pg[wheatId].cropState, 3)

        -- FarmBlockV2_Empty: NoSelect (state 1)
        equal(sg[emptyId].kind, "farm")
        equal(sg[emptyId].cropState, 1)
        equal(sg[emptyId].isWorkable, false)
        equal(pg[emptyId].isWorkable, false)

        -- MonsterFarm ranch
        local sr, pr = syncSnap.ranches[1], prevSnap.ranches[1]
        equal(sr.id, ranchId)
        equal(sr.kind, "ranch")
        equal(sr.workSuitability, 13)
        equal(sr.producedItems.Milk, true)
        equal(sr.producedItems.Egg, true)
        equal(sr.producedList[1], "Egg")
        equal(sr.producedList[2], "Milk")
        equal(sr.model, nil)
        equal(pr.id, ranchId)
        equal(pr.workSuitability, 13)
        equal(pr.producedItems.Milk, true)
        equal(pr.producedItems.Egg, true)
    end, debug.traceback)
    game.resetCaches()
    FName, FindAllOf, StaticFindObject = oldName, oldFindAll, oldStaticFind
    if not ok then error(err, 0) end
end)

test("P0.2 Planner treats active farms (including Growup), active/staffable ranches, and auto-expeditions as healthy materials phase while NoSelect farm stays blocked", function()
    -- 1. workforce.ranchDropsFor prefix/case handling
    equal(workforce.ranchDropsFor("CowPal")[1], "Milk")
    equal(workforce.ranchDropsFor("BOSS_CowPal")[1], "Milk")
    equal(workforce.ranchDropsFor("PREDATOR_BeeKnight")[1], "Honey")
    equal(workforce.ranchDropsFor("GYM_SheepBall")[1], "Wool")
    equal(workforce.ranchDropsFor("boss_kelpie_fire")[1], "FlameOrgan")
    equal(workforce.ranchDropsFor("UnknownSpecies"), nil)

    -- 2. workforce.ranchSupplyItems combines active ranch producedItems and eligible idle suit-13 Pals
    local ranchSnap = {
        ranches = {
            { id = "r1", camp = "a", isWorkable = true, workState = 1, maxWorkers = 4, assignedWorkers = 1, fixedWorkers = 0, producedItems = { Egg = true } },
            { id = "r2", camp = "b", isWorkable = true, workState = 1, maxWorkers = 1, assignedWorkers = 1, fixedWorkers = 0, producedItems = {} }, -- full
            { id = "r3", camp = "c", isWorkable = true, workState = 1, maxWorkers = 4, assignedWorkers = 0, fixedWorkers = 0, producedItems = { Bone = true } }, -- disabled
        },
    }
    local ranchWf = {
        readable = true,
        camps = {
            a = {
                { characterId = "BOSS_CowPal", suitabilities = { [13] = 1 }, isFixed = false, sleeping = false },
                { characterId = "BeeKnight", suitabilities = { [13] = 1 }, isFixed = false, sleeping = true, nocturnal = true },
                { characterId = "SheepBall", suitabilities = { [13] = 1 }, isFixed = false, sleeping = true, nocturnal = false }, -- sleeping non-nocturnal
                { characterId = "Kelpie", suitabilities = { [13] = 1 }, isFixed = true }, -- player-fixed
                { characterId = "BerryGoat", suitabilities = { [13] = 1 }, sick = true }, -- unhealthy
                { characterId = "LazyCatfish", suitabilities = { [13] = 1 }, disabled = { [13] = true } }, -- suit 13 disabled
            },
            b = {
                { characterId = "WoolFox", suitabilities = { [13] = 1 }, isFixed = false }, -- ranch r2 is full
            },
        },
    }
    local supplyMap = workforce.ranchSupplyItems(ranchSnap, ranchWf, { r3 = true })
    equal(supplyMap.Egg, "a")
    equal(supplyMap.Milk, "a")
    equal(supplyMap.Honey, "a")
    equal(supplyMap.Wool, nil)
    equal(supplyMap.PalFluid, nil)
    equal(supplyMap.Berries, nil)
    equal(supplyMap.HighQualityPalOil, nil)
    equal(supplyMap.Bone, nil)

    -- 3. Planner healthy materials phase vs NoSelect block
    local function makeBakeState(matItem, matQty)
        local state = chain()
        state.stations = { { id = "cook", camp = "c", recipes = { bake = true }, idle = true, outputCount = 0 } }
        state.recipes = { bake = { id = "bake", output = "Cake", count = 1, materials = { [matItem] = matQty or 2 } } }
        return state
    end
    local goals = { { id = "c:Cake", campId = "c", itemId = "Cake", target = 1 } }

    -- Farm in Growup (cropState == 3, even with isWorkable = false) -> healthy phase = "materials"
    local state = makeBakeState("Wheat", 2)
    state.gatherers = { { id = "f1", camp = "a", kind = "farm", productItem = "Wheat", cropState = 3, isWorkable = false } }
    local act, why = planner.nextForGoals(state, goals, nil, "c")
    equal(act, nil)
    equal(why.code, "material")
    equal(why.phase, "materials")
    equal(why.item, "Wheat")
    equal(why.message, "等待农田种植产出材料")

    -- Farm in NoSelect (cropState == 1) -> hard blocked (phase == nil, code == "station")
    state = makeBakeState("Wheat", 2)
    state.gatherers = { { id = "f1", camp = "a", kind = "farm", productItem = "Wheat", cropState = 1, isWorkable = false } }
    act, why = planner.nextForGoals(state, goals, nil, "c")
    equal(act, nil)
    equal(why.code, "station")
    equal(why.phase, nil)

    -- Active ranch in snapshot.ranches -> healthy phase = "materials"
    state = makeBakeState("Egg", 2)
    state.ranches = { { id = "r1", camp = "a", isWorkable = true, producedItems = { Egg = true } } }
    act, why = planner.nextForGoals(state, goals, nil, "c")
    equal(act, nil)
    equal(why.code, "material")
    equal(why.phase, "materials")
    equal(why.item, "Egg")
    equal(why.message, "等待牧场产出补充材料")

    -- Staffable ranch via options.ranchSupplyItems -> healthy phase = "materials"
    state = makeBakeState("Milk", 2)
    act, why = planner.nextForGoals(state, goals, nil, "c", { ranchSupplyItems = supplyMap })
    equal(act, nil)
    equal(why.code, "material")
    equal(why.phase, "materials")
    equal(why.item, "Milk")
    equal(why.message, "等待牧场产出补充材料")

    -- Enabled auto-expedition via options.expeditionSupplyItems -> healthy phase = "materials"
    state = makeBakeState("AncientCore", 1)
    act, why = planner.nextForGoals(state, goals, nil, "c", { expeditionSupplyItems = { AncientCore = true } })
    equal(act, nil)
    equal(why.code, "material")
    equal(why.phase, "materials")
    equal(why.item, "AncientCore")
    equal(why.message, "等待远征获取补充材料")

    -- collectMissingMaterials still surfaces missing raw material backed by ranch/expedition even if recipeAvailability lists a recipe
    state = makeBakeState("Milk", 3)
    state.recipeAvailability = { Milk = { hasRecipe = true, unlocked = false, hasFacility = false } }
    local miss = planner.collectMissingMaterials(state, goals, { ranchSupplyItems = supplyMap })
    equal(miss.Milk, 3)
end)

test("P0.2 workforce_opt staffs farms on Seeding/Watered/Harvestable, releases on Growup, and staffs/releases ranches via ranchDropsFor", function()
    local wfOpt = require("industrial_workforce_opt")
    local function makeFarm(cropState, suit)
        return {
            id = "farm1", camp = "c", campGuid = { A = 1 }, kind = "farm",
            productItem = "Potato", cropState = cropState, workSuitability = suit,
            isWorkable = cropState ~= 1, workState = 1, workGuid = { A = 10 }, workId = "w_farm1",
            assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
        }
    end

    equal(wfOpt.canStaffGatherer(makeFarm(5, 3)), true)
    equal(wfOpt.canStaffGatherer(makeFarm(2, 2)), true)
    equal(wfOpt.canStaffGatherer(makeFarm(4, 6)), true)
    equal(wfOpt.canStaffGatherer(makeFarm(3, nil)), false)
    equal(wfOpt.canStaffGatherer(makeFarm(1, nil)), false)

    local campC = { id = "c", guid = { A = 1 }, stock = {} }
    local wf = {
        readable = true,
        camps = {
            c = {
                { instKey = "p_seed", name = "Lyleen", characterId = "LilyQueen", suitabilities = { [3] = 4, [6] = 2 }, craftSpeeds = { [3] = 100 }, palIdTable = { A = 1 } },
                { instKey = "p_water", name = "Jormuntide", characterId = "Umihebi", suitabilities = { [2] = 4 }, craftSpeeds = { [2] = 100 }, palIdTable = { A = 2 } },
                { instKey = "p_harv", name = "FrostallionNoct", characterId = "IceHorse_Dark", suitabilities = { [6] = 4 }, craftSpeeds = { [6] = 100 }, palIdTable = { A = 3 } },
                { instKey = "p_cow", name = "Mozzarina", characterId = "BOSS_CowPal", suitabilities = { [13] = 1 }, craftSpeeds = { [13] = 70 }, palIdTable = { A = 4 } },
            },
        },
    }

    -- 1. Staffs farm across Seeding (5 -> suit 3), Watered (2 -> suit 2), Harvestable (4 -> suit 6)
    for _, tc in ipairs({
        { state = 5, suit = 3, expectedPal = "p_seed" },
        { state = 2, suit = 2, expectedPal = "p_water" },
        { state = 4, suit = 6, expectedPal = "p_harv" },
    }) do
        local snap = { camps = { campC }, campById = { c = campC }, stations = {}, gatherers = { makeFarm(tc.state, tc.suit) }, ranches = {} }
        local plan = wfOpt.dispatchPlan(snap, wf, {}, {}, {
            missingMaterials = { Potato = 10 }, now = 1000,
        })
        equal(#plan.assigns, 1)
        equal(plan.assigns[1].kind, "farm")
        equal(plan.assigns[1].instKey, tc.expectedPal)
        equal(plan.assigns[1].suit, tc.suit)
        equal(plan.assigns[1].productItem, "Potato")
    end

    -- 2. Releases MOD-managed farm Pal cleanly on Growup (cropState == 3 -> "farm_growing") and NoSelect (1 -> "gatherer_unworkable")
    local managedFarm = {
        p_seed = { kind = "farm", productItem = "Potato", campKey = "c", stationId = "farm1", workId = "w_farm1", assignedAt = 900, suit = 3 },
    }
    local growSnap = { camps = { campC }, campById = { c = campC }, stations = {}, gatherers = { makeFarm(3, nil) }, ranches = {} }
    local growPlan = wfOpt.dispatchPlan(growSnap, wf, managedFarm, {}, {
        missingMaterials = { Potato = 10 }, now = 1000,
    })
    equal(#growPlan.unassigns, 1)
    equal(growPlan.unassigns[1].instKey, "p_seed")
    equal(growPlan.unassigns[1].reason, "farm_growing")
    equal(#growPlan.assigns, 0)

    local noSelSnap = { camps = { campC }, campById = { c = campC }, stations = {}, gatherers = { makeFarm(1, nil) }, ranches = {} }
    local noSelPlan = wfOpt.dispatchPlan(noSelSnap, wf, managedFarm, {}, {
        missingMaterials = { Potato = 10 }, now = 1000,
    })
    equal(#noSelPlan.unassigns, 1)
    equal(noSelPlan.unassigns[1].reason, "gatherer_unworkable")

    -- 3. Staffs open workable ranch with matching idle suit-13 Pal (BOSS_CowPal -> Milk) and releases on material_satisfied
    local ranch = {
        id = "ranch1", camp = "c", campGuid = { A = 1 }, kind = "ranch",
        workSuitability = 13, isWorkable = true, workState = 1, workGuid = { A = 20 }, workId = "w_ranch1",
        assignableFixedType = 0, maxWorkers = 4, assignedWorkers = 0, fixedWorkers = 0, producedItems = {},
    }
    local ranchSnap = { camps = { campC }, campById = { c = campC }, stations = {}, gatherers = {}, ranches = { ranch } }
    local ranchAssignPlan = wfOpt.dispatchPlan(ranchSnap, wf, {}, {}, {
        missingMaterials = { Milk = 5 }, now = 1000,
    })
    equal(#ranchAssignPlan.assigns, 1)
    equal(ranchAssignPlan.assigns[1].kind, "ranch")
    equal(ranchAssignPlan.assigns[1].instKey, "p_cow")
    equal(ranchAssignPlan.assigns[1].suit, 13)
    equal(ranchAssignPlan.assigns[1].productItem, "Milk")

    local managedRanch = {
        p_cow = { kind = "ranch", productItem = "Milk", campKey = "c", stationId = "ranch1", workId = "w_ranch1", assignedAt = 900, suit = 13 },
    }
    local ranchReleasePlan = wfOpt.dispatchPlan(ranchSnap, wf, managedRanch, {}, {
        missingMaterials = {}, now = 1000,
    })
    equal(#ranchReleasePlan.unassigns, 1)
    equal(ranchReleasePlan.unassigns[1].instKey, "p_cow")
    equal(ranchReleasePlan.unassigns[1].reason, "material_satisfied")
end)

test("P0.1/P0.3 Multi-camp 3+ camp chain (B->D->A) with remote dispatch, campSuitabilityPower tie-breaking, and fewer-transfers minimization", function()
    -- Part A: 4-camp chain: raw Ore at Camp B, crafting at Camp D, delivery to Camp A (onlyCamp = nil / remote dispatch)
    local a, b, c, d = { id = "a", stock = {} }, { id = "b", stock = { [ore] = 10 } }, { id = "c", stock = {} }, { id = "d", stock = {} }
    local state = {
        camps = { a, b, c, d },
        campById = { a = a, b = b, c = c, d = d },
        stock = { [ore] = 10 },
        pending = {},
        storage = {},
        stations = {
            { id = "oven_d", camp = "d", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 },
            { id = "bench_d", camp = "d", recipes = { craft = true }, idle = true, outputCount = 0, workSuitability = 5 },
        },
        recipes = {
            refine = { id = "refine", output = ingot, count = 2, materials = { [ore] = 2 } },
            craft = { id = "craft", output = product, count = 1, materials = { [ingot] = 2 } },
        },
        awaiting = {}, unknownPending = {}, stationIds = {},
    }
    local goals = { { id = "a:" .. product, campId = "a", itemId = product, target = 1 } }

    -- Step 1: transfer Ore from Camp B -> Camp D
    local act = assert(planner.nextForGoals(state, goals, nil, nil))
    equal(act.kind, "transfer")
    equal(act.item, ore)
    equal(act.source, "b")
    equal(act.destination, "d")
    equal(act.amount, 2)
    b.stock[ore], d.stock[ore] = 8, 2

    -- Step 2: refine Ingot at Camp D
    act = assert(planner.nextForGoals(state, goals, nil, nil))
    equal(act.kind, "produce")
    equal(act.item, ingot)
    equal(act.station.id, "oven_d")
    equal(act.batches, 1)
    d.stock[ore], state.stock[ore] = 0, 8
    d.stock[ingot], state.stock[ingot] = 2, 2

    -- Step 3: craft Product at Camp D
    act = assert(planner.nextForGoals(state, goals, nil, nil))
    equal(act.kind, "produce")
    equal(act.item, product)
    equal(act.station.id, "bench_d")
    equal(act.batches, 1)
    d.stock[ingot], state.stock[ingot] = 0, 0
    d.stock[product], state.stock[product] = 1, 1

    -- Step 4: deliver finished Product from Camp D -> Camp A
    act = assert(planner.nextForGoals(state, goals, nil, nil))
    equal(act.kind, "transfer")
    equal(act.item, product)
    equal(act.source, "d")
    equal(act.destination, "a")
    equal(act.amount, 1)
    d.stock[product], a.stock[product] = 0, 1

    -- Step 5: goal covered!
    local doneAct, doneWhy = planner.nextForGoals(state, goals, nil, nil)
    equal(doneAct, nil)
    equal(doneWhy.code, "covered")

    -- Part B: workforce.campSuitabilityPower + planner campSuitabilityPower tie-breaking
    local wf = {
        readable = true,
        camps = {
            c = {
                { suitabilities = { [1] = 2 }, craftSpeeds = { [1] = 70 } }, -- 270
                { suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 100 }, sleeping = true, nocturnal = false }, -- excluded
                { suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 100 }, sick = true }, -- excluded
            },
            d = {
                { suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 100 }, sleeping = true, nocturnal = true }, -- 500
                { suitabilities = { [1] = 3 }, craftSpeeds = { [1] = 80 }, disabled = { [1] = true } }, -- excluded
            },
        },
    }
    local pow = workforce.campSuitabilityPower(wf)
    equal(pow.c[1], 270)
    equal(pow.d[1], 500)

    local tieState = chain()
    tieState.camps[4] = { id = "d", stock = { [ore] = 10 } }
    tieState.campById.d = tieState.camps[4]
    tieState.campById.c.stock[ore] = 10
    tieState.stock[ore] = 20
    tieState.stations = {
        { id = "oven_c", camp = "c", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 },
        { id = "oven_d", camp = "d", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 },
    }
    local tieGoals = { { id = "a:" .. ingot, campId = "a", itemId = ingot, target = 3 } }
    local pickD = assert(planner.nextForGoals(tieState, tieGoals, nil, nil, { campSuitabilityPower = pow }))
    equal(pickD.station.id, "oven_d")
    local swappedPow = { c = { [1] = 600 }, d = { [1] = 200 } }
    local pickC = assert(planner.nextForGoals(tieState, tieGoals, nil, nil, { campSuitabilityPower = swappedPow }))
    equal(pickC.station.id, "oven_c")

    -- Part C: Fewer-transfers minimization (effDeps & effMissingQty)
    local minState = chain()
    minState.camps[4] = { id = "d", stock = { [ore] = 10, Coal = 10 } }
    minState.campById.d = minState.camps[4]
    minState.campById.b.stock = {}
    minState.campById.c.stock = { Coal = 2 } -- Camp C already has Coal locally -> only 1 missing dep (Ore) vs 2 at Camp B
    minState.stock = { [ore] = 10, Coal = 12 }
    minState.stations = {
        { id = "furnace_b", camp = "b", recipes = { alloy = true }, idle = true, outputCount = 0 },
        { id = "furnace_c", camp = "c", recipes = { alloy = true }, idle = true, outputCount = 0 },
    }
    minState.recipes = { alloy = { id = "alloy", output = "RefinedIngot", count = 1, materials = { [ore] = 2, Coal = 2 } } }
    local minGoals = { { id = "a:RefinedIngot", campId = "a", itemId = "RefinedIngot", target = 1 } }
    local minAct = assert(planner.nextForGoals(minState, minGoals, nil, nil))
    equal(minAct.kind, "transfer")
    equal(minAct.item, ore)
    equal(minAct.destination, "c")

    -- When both have 1 missing dep (Ore), Camp C has smaller effMissingQty (1 vs 2) -> still picks Camp C!
    minState.campById.b.stock = { Coal = 2 }
    minState.campById.c.stock = { Coal = 2, [ore] = 1 }
    minState.stock = { [ore] = 11, Coal = 14 }
    local qtyAct = assert(planner.nextForGoals(minState, minGoals, nil, nil))
    equal(qtyAct.kind, "transfer")
    equal(qtyAct.item, ore)
    equal(qtyAct.destination, "c")
    equal(qtyAct.amount, 1)
end)

test("P0.4 Multi-layer and cross-scope prerequisite batching with sharedGoalIds arbitration clearing", function()
    local goalMod = require("industrial_goal")

    -- Part A: 2-layer prerequisite chain (FinalA -> MidA -> Base, FinalB -> MidB -> Base) sharing Base on oven
    local state = chain()
    state.stations = {
        { id = "oven", camp = "c", recipes = { make_base = true }, idle = true, outputCount = 0 },
        { id = "bench1", camp = "c", recipes = { make_mid_a = true, make_final_a = true }, idle = true, outputCount = 0 },
        { id = "bench2", camp = "c", recipes = { make_mid_b = true, make_final_b = true }, idle = true, outputCount = 0 },
        { id = "bench3", camp = "c", recipes = { make_other = true }, idle = true, outputCount = 0 },
    }
    state.recipes = {
        make_base = { id = "make_base", output = "BaseMat", count = 3, materials = { [ore] = 2 } },
        make_mid_a = { id = "make_mid_a", output = "MidA", count = 1, materials = { BaseMat = 2 } },
        make_mid_b = { id = "make_mid_b", output = "MidB", count = 1, materials = { BaseMat = 2 } },
        make_final_a = { id = "make_final_a", output = "FinalA", count = 1, materials = { MidA = 1 } },
        make_final_b = { id = "make_final_b", output = "FinalB", count = 1, materials = { MidB = 1 } },
        make_other = { id = "make_other", output = "OtherItem", count = 1, materials = { Wood = 1 } },
    }
    state.campById.c.stock = { [ore] = 50, Wood = 5 }
    state.stock = { [ore] = 50, Wood = 5 }
    local goals = {
        { id = "c:FinalA", campId = "c", itemId = "FinalA", target = 2, priority = 1 },
        { id = "c:FinalB", campId = "c", itemId = "FinalB", target = 2, priority = 1 },
        { id = "c:OtherItem", campId = "c", itemId = "OtherItem", target = 1, priority = 0 },
    }
    -- Individual FinalA needs 4 BaseMat -> ceil(4/3) = 2 batches
    local indiv = assert(planner.nextForGoals(state, { goals[1] }))
    equal(indiv.item, "BaseMat")
    equal(indiv.batches, 2)

    -- Combined FinalA + FinalB needs 4 + 4 = 8 BaseMat -> ceil(8/3) = 3 batches (not 2+2=4), with both in sharedGoalIds!
    local runtime = goalMod.newRuntimeState()
    runtime.readySkips["c:FinalA"] = 2
    runtime.readySkips["c:FinalB"] = 3
    runtime.readySkips["c:OtherItem"] = 1
    local diags = {}
    local merged = assert(planner.nextForGoals(state, goals, nil, nil, { runtime = runtime, goalDiagnostics = diags }))
    equal(merged.item, "BaseMat")
    equal(merged.station.id, "oven")
    equal(merged.batches, 3)
    equal(merged.sharedDemand, 8)
    equal(merged.sharedGoalIds["c:FinalA"], true)
    equal(merged.sharedGoalIds["c:FinalB"], true)
    equal(merged.sharedGoalIds["c:OtherItem"], nil)

    -- recordArbitration clears readySkips for ALL participating sharedGoalIds and increments skipped unrelated ready goal
    goalMod.recordArbitration(runtime, merged.goalId, diags, merged.sharedGoalIds)
    equal(runtime.readySkips["c:FinalA"], nil)
    equal(runtime.readySkips["c:FinalB"], nil)
    equal(runtime.readySkips["c:OtherItem"], 2)

    -- Part B: Cross-scope batching (global "*" + camp goal by default; concrete camps only when crossScopeBatch = true)
    local csState, csGoals = sharedIntermediateScenario()
    -- Global "*" + concrete camp "c" (distinct items Product & SecondProduct) merges by default!
    csGoals[2].id, csGoals[2].campId = "*:SecondProduct", "*"
    local globalMerge = assert(planner.nextForGoals(csState, csGoals, nil, nil, { priorityBonus = { [product] = 1 } }))
    equal(globalMerge.item, ingot)
    equal(globalMerge.batches, 3)
    equal(globalMerge.sharedGoalIds["c:Product"], true)
    equal(globalMerge.sharedGoalIds["*:SecondProduct"], true)

    -- Global "*" + concrete camp "c" for the SAME item must NOT double-count!
    local dupState, dupGoals = sharedIntermediateScenario()
    dupGoals = {
        { id = "c:Product", campId = "c", itemId = product, target = 2 },
        { id = "*:Product", campId = "*", itemId = product, target = 2 },
    }
    local noDup = assert(planner.nextForGoals(dupState, dupGoals))
    equal(noDup.item, ingot)
    equal(noDup.batches, 2)

    -- Two distinct concrete camps ("c:Product" + "b:SecondProduct", both crafted at camp "c"):
    local ccState, ccGoals = sharedIntermediateScenario()
    ccGoals[2].id, ccGoals[2].campId = "b:SecondProduct", "b"
    local noCross = assert(planner.nextForGoals(ccState, ccGoals, nil, nil, { priorityBonus = { [product] = 1 } }))
    equal(noCross.batches, 2)
    local withCross = assert(planner.nextForGoals(ccState, ccGoals, nil, nil, {
        priorityBonus = { [product] = 1 }, crossScopeBatch = true,
    }))
    equal(withCross.batches, 3)
    equal(withCross.sharedGoalIds["c:Product"], true)
    equal(withCross.sharedGoalIds["b:SecondProduct"], true)
end)

test("P0.4 Downstream soft-reservation protects ready inputs of waiting higher-priority goals without blocking on hard blocks or overdue anti-starvation", function()
    local goalMod = require("industrial_goal")
    local function makeSoftReserveState()
        local state = chain()
        local oven = { id = "oven", camp = "c", recipes = { refine = true }, idle = false, queueItem = ingot, queueCount = 2, outputCount = 0 }
        local bench = { id = "bench", camp = "c", recipes = { make_high = true, make_low = true }, idle = true, outputCount = 0 }
        state.stations = { oven, bench }
        state.stationIds = { oven = oven, bench = bench }
        state.recipes = {
            refine = { id = "refine", output = ingot, count = 2, materials = { [ore] = 2 } },
            make_high = { id = "make_high", output = "HighProduct", count = 1, materials = { [ingot] = 2, Wood = 4 } },
            make_low = { id = "make_low", output = "LowChair", count = 1, materials = { Wood = 4 } },
        }
        state.campById.c.stock = { Wood = 4 }
        state.stock = { Wood = 4 }
        state.pending = { [ingot] = 2 }
        state.awaiting = { [ingot] = "oven" }
        local goals = {
            { id = "c:HighProduct", campId = "c", itemId = "HighProduct", target = 1, priority = 1 },
            { id = "c:LowChair", campId = "c", itemId = "LowChair", target = 1, priority = 0 },
        }
        return state, goals
    end

    -- 1. Higher-priority goal waiting on in-flight prerequisite Ingot soft-reserves ready Wood = 4 -> LowChair cannot steal it!
    local state, goals = makeSoftReserveState()
    local diags = {}
    local act, why = planner.nextForGoals(state, goals, nil, "c", { goalDiagnostics = diags })
    equal(act, nil)
    equal(diags["c:HighProduct"].code, "queue")
    equal(diags["c:HighProduct"].phase, "prerequisite")
    equal(diags["c:LowChair"].code, "material")
    equal(diags["c:LowChair"].item, "Wood")
    assert(why ~= nil)

    -- 2. Surplus Wood above the soft-reserved 4 (e.g. Wood = 8) IS usable by LowChair!
    state.campById.c.stock.Wood, state.stock.Wood = 8, 8
    local surplusAct = assert(planner.nextForGoals(state, goals, nil, "c"))
    equal(surplusAct.goalId, "c:LowChair")
    equal(surplusAct.batches, 1)

    -- 3. Hard-blocked higher-priority goal holds ZERO soft-reservation -> LowChair immediately uses Wood = 4!
    local hardState, hardGoals = makeSoftReserveState()
    hardState.pending = {}
    hardState.awaiting = {}
    hardState.stations[1].idle, hardState.stations[1].queueItem, hardState.stations[1].queueCount = true, nil, 0
    hardState.stations[1].recipes = {} -- no station can refine Ingot
    hardState.recipeAvailability = { [ingot] = { hasRecipe = true, unlocked = false, hasFacility = false } }
    local hardDiags = {}
    local hardAct = assert(planner.nextForGoals(hardState, hardGoals, nil, "c", { goalDiagnostics = hardDiags }))
    equal(hardDiags["c:HighProduct"].code, "technology")
    equal(hardAct.goalId, "c:LowChair")
    equal(hardAct.batches, 1)

    -- 4. Overdue anti-starvation (readySkips >= 4) overrides soft-reservation and gives LowChair its turn!
    local starvState, starvGoals = makeSoftReserveState()
    local runtime = goalMod.newRuntimeState()
    runtime.readySkips["c:LowChair"] = 4
    local starvAct = assert(planner.nextForGoals(starvState, starvGoals, nil, "c", { runtime = runtime }))
    equal(starvAct.goalId, "c:LowChair")
    equal(starvAct.batches, 1)
end)

test("P0.5 Priority-ordered global dispatch, Transport Pal protection on buffered output, and dwell-guarded bottleneck reallocation", function()
    local wfOpt = require("industrial_workforce_opt")
    local campA = { id = "a", guid = { A = 1 }, stock = {} }
    local campZ = { id = "z", guid = { A = 2 }, stock = {} }

    -- Part A: stationPriorities & materialPriorities override alphabetical camp/id and raw shortage ordering
    local stA = {
        id = "st_a", camp = "a", campGuid = campA.guid, idle = false, queueCount = 5, outputCount = 0,
        workSuitability = 5, workState = 1, workGuid = { A = 11 }, workId = "w_sta",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local stZ = {
        id = "st_z", camp = "z", campGuid = campZ.guid, idle = false, queueCount = 5, outputCount = 0,
        workSuitability = 5, workState = 1, workGuid = { A = 12 }, workId = "w_stz",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local wfAZ = {
        readable = true,
        camps = {
            a = { { instKey = "pal_a", name = "AnubisA", suitabilities = { [5] = 4, [8] = 3 }, craftSpeeds = { [5] = 100 }, palIdTable = { A = 1 } } },
            z = { { instKey = "pal_z", name = "AnubisZ", suitabilities = { [5] = 4, [8] = 3 }, craftSpeeds = { [5] = 100 }, palIdTable = { A = 2 } } },
        },
    }
    local prioSnap = { camps = { campA, campZ }, campById = { a = campA, z = campZ }, stations = { stA, stZ }, gatherers = {} }
    -- Without stationPriorities, alphabetical camp "a" wins
    local defaultOrder = wfOpt.dispatchPlan(prioSnap, wfAZ, {}, {}, { maxPerTick = 1, now = 1000 })
    equal(#defaultOrder.assigns, 1)
    equal(defaultOrder.assigns[1].stationId, "st_a")
    -- With stationPriorities, st_z (250) beats st_a (10)
    local prioOrder = wfOpt.dispatchPlan(prioSnap, wfAZ, {}, {}, {
        maxPerTick = 1, now = 1000, stationPriorities = { st_z = 250, st_a = 10 },
    })
    equal(#prioOrder.assigns, 1)
    equal(prioOrder.assigns[1].stationId, "st_z")

    -- materialPriorities orders gathering ahead of raw shortage and alphabetical camp
    local gA = {
        id = "g_a", camp = "a", campGuid = campA.guid, kind = "gatherer", productItem = "Stone",
        isWorkable = true, workSuitability = 8, workState = 1, workGuid = { A = 21 }, workId = "w_ga",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local gZ = {
        id = "g_z", camp = "z", campGuid = campZ.guid, kind = "gatherer", productItem = "Ore",
        isWorkable = true, workSuitability = 8, workState = 1, workGuid = { A = 22 }, workId = "w_gz",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local gSnap = { camps = { campA, campZ }, campById = { a = campA, z = campZ }, stations = {}, gatherers = { gA, gZ } }
    local matOrder = wfOpt.dispatchPlan(gSnap, wfAZ, {}, {}, {
        maxPerTick = 1, now = 1000,
        missingMaterials = { Stone = 50, Ore = 5 },
        materialPriorities = { Ore = 250, Stone = 10 },
    })
    equal(#matOrder.assigns, 1)
    equal(matOrder.assigns[1].stationId, "g_z")
    equal(matOrder.assigns[1].productItem, "Ore")

    -- Part B: Transport Pal protection when camp has outputCount > 0 on station OR gatherer
    local stCraft1 = {
        id = "st_c1", camp = "a", campGuid = campA.guid, idle = false, queueCount = 3, outputCount = 0,
        workSuitability = 5, workState = 1, workGuid = { A = 31 }, workId = "w_c1",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local stCraft2 = {
        id = "st_c2", camp = "a", campGuid = campA.guid, idle = false, queueCount = 3, outputCount = 2,
        workSuitability = 5, workState = 1, workGuid = { A = 32 }, workId = "w_c2",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local oneTransportWf = {
        readable = true,
        camps = {
            a = { { instKey = "t1", name = "Anubis1", suitabilities = { [5] = 4, [8] = 3, [12] = 2 }, craftSpeeds = { [5] = 100 }, palIdTable = { A = 1 } } },
        },
    }
    -- Only 1 free Transport Pal + buffered output on station -> refuses to assign to crafting or gathering
    local bufSnap = { camps = { campA }, campById = { a = campA }, stations = { stCraft1, stCraft2 }, gatherers = { gA } }
    local protPlan = wfOpt.dispatchPlan(bufSnap, oneTransportWf, {}, {}, {
        maxPerTick = 2, now = 1000, missingMaterials = { Stone = 10 },
    })
    equal(#protPlan.assigns, 0)

    -- Buffered output on gatherer (while stations have outputCount == 0) also protects last Transport Pal!
    stCraft2.outputCount = 0
    gA.outputCount = 5
    local protGathPlan = wfOpt.dispatchPlan(bufSnap, oneTransportWf, {}, {}, {
        maxPerTick = 2, now = 1000, missingMaterials = { Stone = 10 },
    })
    equal(#protGathPlan.assigns, 0)

    -- Clear all buffered output -> single Transport Pal IS assigned to crafting
    gA.outputCount = 0
    local freePlan = wfOpt.dispatchPlan(bufSnap, oneTransportWf, {}, {}, { maxPerTick = 2, now = 1000 })
    equal(#freePlan.assigns, 1)
    equal(freePlan.assigns[1].instKey, "t1")

    -- With 2 free Transport Pals + buffered output -> uses 1 for crafting and preserves the 2nd (last) Transport Pal!
    stCraft2.outputCount = 2
    local twoTransportWf = {
        readable = true,
        camps = {
            a = {
                { instKey = "t1", name = "Anubis1", suitabilities = { [5] = 4, [12] = 2 }, craftSpeeds = { [5] = 100 }, palIdTable = { A = 1 } },
                { instKey = "t2", name = "Anubis2", suitabilities = { [5] = 3, [12] = 2 }, craftSpeeds = { [5] = 90 }, palIdTable = { A = 2 } },
            },
        },
    }
    local twoTransPlan = wfOpt.dispatchPlan(bufSnap, twoTransportWf, {}, {}, { maxPerTick = 2, now = 1000 })
    equal(#twoTransPlan.assigns, 1)
    equal(twoTransPlan.assigns[1].instKey, "t1")

    -- Part C: Bottleneck reallocation (dwell-elapsed MOD-managed gatherer released; respects dwellSeconds & never touches player-fixed Pals)
    local stUrgent = {
        id = "st_urgent", camp = "a", campGuid = campA.guid, idle = false, queueCount = 5, outputCount = 0,
        workSuitability = 5, workState = 1, workGuid = { A = 41 }, workId = "w_urg",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local gStone = {
        id = "g_stone", camp = "a", campGuid = campA.guid, kind = "gatherer", productItem = "Stone",
        isWorkable = true, workSuitability = 8, workState = 1, workGuid = { A = 42 }, workId = "w_gs",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 1, fixedWorkers = 1,
    }
    local gOre = {
        id = "g_ore", camp = "a", campGuid = campA.guid, kind = "gatherer", productItem = "Ore",
        isWorkable = true, workSuitability = 8, workState = 1, workGuid = { A = 43 }, workId = "w_go",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 1, fixedWorkers = 1,
    }
    local reallocSnap = { camps = { campA }, campById = { a = campA }, stations = { stUrgent }, gatherers = { gStone, gOre } }
    local reallocWf = {
        readable = true,
        camps = {
            a = {
                { instKey = "p_fixed", name = "PlayerAnubis", suitabilities = { [5] = 4 }, isFixed = true, palIdTable = { A = 1 } },
                { instKey = "p_stone", name = "ModStone", suitabilities = { [5] = 3, [8] = 3 }, isFixed = true, fixedWorkId = "w_gs", palIdTable = { A = 2 } },
                { instKey = "p_ore", name = "ModOre", suitabilities = { [5] = 4, [8] = 3 }, isFixed = true, fixedWorkId = "w_go", palIdTable = { A = 3 } },
            },
        },
    }

    -- 1. Only player-fixed Pal (not in modManaged) -> NEVER touched!
    local playerOnlyPlan = wfOpt.dispatchPlan(reallocSnap, { readable = true, camps = { a = { reallocWf.camps.a[1] } } }, {}, {}, {
        now = 2000, dwellSeconds = 120, missingMaterials = { Stone = 10, Ore = 10 },
    })
    equal(#playerOnlyPlan.unassigns, 0)
    equal(#playerOnlyPlan.assigns, 0)

    -- 2. MOD-managed gatherers still within dwellSeconds (now - assignedAt = 60 < 120) -> NOT reallocated!
    local youngManaged = {
        p_stone = { kind = "gather", productItem = "Stone", campKey = "a", stationId = "g_stone", workId = "w_gs", assignedAt = 1940, suit = 8 },
        p_ore = { kind = "gather", productItem = "Ore", campKey = "a", stationId = "g_ore", workId = "w_go", assignedAt = 1940, suit = 8 },
    }
    local youngPlan = wfOpt.dispatchPlan(reallocSnap, reallocWf, youngManaged, {}, {
        now = 2000, dwellSeconds = 120, missingMaterials = { Stone = 10, Ore = 10 },
    })
    equal(#youngPlan.unassigns, 0)

    -- 3. Dwell elapsed (now - assignedAt = 200 >= 120) -> cleanly releases lower materialPriorities gatherer ("Stone" < "Ore") with reason = "reallocated_to_bottleneck"!
    local oldManaged = {
        p_stone = { kind = "gather", productItem = "Stone", campKey = "a", stationId = "g_stone", workId = "w_gs", assignedAt = 1800, suit = 8 },
        p_ore = { kind = "gather", productItem = "Ore", campKey = "a", stationId = "g_ore", workId = "w_go", assignedAt = 1800, suit = 8 },
    }
    local reallocPlan = wfOpt.dispatchPlan(reallocSnap, reallocWf, oldManaged, {}, {
        now = 2000, dwellSeconds = 120,
        missingMaterials = { Stone = 10, Ore = 10 },
        materialPriorities = { Ore = 200, Stone = 10 },
    })
    equal(#reallocPlan.unassigns, 1)
    equal(reallocPlan.unassigns[1].instKey, "p_stone")
    equal(reallocPlan.unassigns[1].reason, "reallocated_to_bottleneck")
    equal(reallocPlan.unassigns[1].targetStationId, "st_urgent")
    equal(reallocPlan.unassigns[1].targetSuit, 5)
    equal(reallocPlan.unassigns[1].skipRpc, false)
end)

test("P0.5 Main buildDispatchPriorities passes goal-weighted stationPriorities and materialPriorities into workforceOpt.dispatchPlan", function()
    local wfMod = require("industrial_workforce")
    local wfOpt = require("industrial_workforce_opt")
    local origScan = wfMod.scanLiveWorkers
    local origDispatchPlan = wfOpt.dispatchPlan
    local capturedOpts = nil

    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 0, Ingot = 0 } } },
        preSeed = function(paths)
            local config = require("industrial_config")
            local cfg = config.defaults()
            cfg.palAutoDispatch = true
            assert(config.write(paths.configPath, cfg))
            assert(require("industrial_goal").write(paths.goalsPath, {
                { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 10, enabled = true, priority = 1 },
            }))
        end,
        fixedTime = 1700002000,
    })
    local ok, err = xpcall(function()
        local alphaHex = h.world.camps[1].hex
        local st = h.world.stations[1]
        st._currentRecipe = "refine_ingot"
        st._remain = 4
        local stId = game.guid(st:GetInstanceId())

        wfMod.scanLiveWorkers = function()
            return {
                readable = true,
                camps = {
                    [alphaHex] = {
                        { instKey = "p1", name = "Ignis", suitabilities = { [1] = 3 }, craftSpeeds = { [1] = 100 }, palIdTable = { A = 1 } },
                    },
                },
            }
        end
        wfOpt.dispatchPlan = function(snap, wf, managed, optState, opts)
            capturedOpts = opts
            return { mode = "active", assigns = {}, unassigns = {}, summary = "ok" }
        end

        h.pressKey("F10")
        h.runAllDelays()
        h.clickButtonByText("继续运行")
        h.runAllDelays()
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()

        assert(capturedOpts, "expected main.lua to invoke workforceOpt.dispatchPlan")
        assert(type(capturedOpts.stationPriorities) == "table", "expected stationPriorities table")
        assert(type(capturedOpts.materialPriorities) == "table", "expected materialPriorities table")
        assert((capturedOpts.stationPriorities[stId] or 0) >= 110,
            "expected high-priority goal station weight >= 110, got: " .. tostring(capturedOpts.stationPriorities[stId]))
        assert((capturedOpts.materialPriorities.Ore or 0) > 0,
            "expected missing Ore materialPriority > 0, got: " .. tostring(capturedOpts.materialPriorities.Ore))
    end, debug.traceback)
    wfMod.scanLiveWorkers = origScan
    wfOpt.dispatchPlan = origDispatchPlan
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Review fixes P0-1/P1-2/P1-3/P2-1: Main collectReadyOutputs preserves post-RPC manual lock across multi-attempt tick, defers pre-RPC throws without lock, isolates gatherer buffered count, and respects canTransportOut & disabledStations", function()
    local function mkGuid(a) return { A = a, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function asName(v) return { ToString = function() return tostring(v) end } end

    local function makeExtraStation(campGuid, idNum, recipes, outputSlot, transportFlag)
        local g = mkGuid(idNum)
        local rNames = {}
        for _, r in ipairs(recipes or {}) do rNames[#rNames + 1] = asName(r) end
        return {
            _valid = true,
            _idA = idNum,
            _campGuid = campGuid,
            _currentRecipe = "None",
            _remain = 0,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return g end,
            GetModelInstanceId = function() return g end,
            RecipeIds = rNames,
            GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
            GetRemainCreateNum = function(self) return self._remain end,
            GetProductSlot = function() return outputSlot end,
            IsTransportToStorage = function() return transportFlag ~= false end,
        }
    end

    -- Subcase A (P0-1): Attempt #1 succeeds + Attempt #2 throws after RPC -> blocked & manualReview MUST stay set (NOT wiped by second reconcileDeliveries)
    do
        local wallTime = 1700010000
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 1, Nail = 1 } } },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = false
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 20, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local alpha = h.world.camps[1]
            local slot1 = {
                IsValid = valid, StackCount = 2,
                ItemId = { StaticId = asName("Nail") },
                GetSlotId = mockStationSlotId("slot_st1_nail"),
            }
            local slot2 = {
                IsValid = valid, StackCount = 2,
                ItemId = { StaticId = asName("Ingot") },
                GetSlotId = mockStationSlotId("slot_st2_ingot"),
            }
            h.world.stations[1].GetProductSlot = function() return slot1 end
            h.world.stations[2] = makeExtraStation(alpha.guid, 302, { "refine_ingot" }, slot2, true)

            local rpcCount = 0
            h.controls.moveRequest = function(_, _, _, moveList)
                rpcCount = rpcCount + 1
                local sid = moveList[1].SlotId
                local num = moveList[1].Num
                local intent = assert(journal.read(h.ordersPath))[false]
                assert(intent and journal.validMoveEvidence(intent.move), "station move has no durable pre-RPC ticket")
                equal(intent.count, num)
                if sid == "slot_st1_nail" then
                    slot1.StackCount = slot1.StackCount - num
                    h.world.stockByCamp[alpha.hex].Nail = (h.world.stockByCamp[alpha.hex].Nail or 0) + num
                elseif sid == "slot_st2_ingot" then
                    -- Conservation mismatch after RPC: removed 2, received 1!
                    slot2.StackCount = slot2.StackCount - num
                    h.world.stockByCamp[alpha.hex].Ingot = (h.world.stockByCamp[alpha.hex].Ingot or 0) + 1
                end
            end

            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()

            equal(rpcCount, 2)
            equal(h.world.stockByCamp[alpha.hex].Nail, 3) -- attempt #1 succeeded
            equal(h.hasActiveText("继续运行"), true) -- automation PAUSED by attempt #2 failure
            equal(h.hasActiveText("点击核验接管"), true) -- manual review NOT wiped!
            h.clickButtonByText("点击核验接管")
            equal(h.hasActiveText("设备成品入箱数量异常"), true)
            local persisted = assert(journal.read(h.ordersPath))
            assert(persisted[false] and persisted[false].manual == true, "expected persisted manual review transfer guard")
        end, debug.traceback)
        h.cleanup()
        if not ok then error(err, 0) end
    end

    -- Subcase B (P1-2): Pre-RPC throw (rpcAttempted == false) cools down 60s WITHOUT locking automation into manual review
    do
        local wallTime = 1700011000
        local origCollect = game.collectStationOutput
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 1, Nail = 1 } } },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = false
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 20, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local alpha = h.world.camps[1]
            local slot1 = {
                IsValid = valid, StackCount = 2,
                ItemId = { StaticId = asName("Nail") },
                GetSlotId = mockStationSlotId("slot_pre_rpc"),
            }
            h.world.stations[1].GetProductSlot = function() return slot1 end
            h.controls.moveRequest = function(_, _, _, moveList)
                local num = moveList[1].Num
                slot1.StackCount = slot1.StackCount - num
                h.world.stockByCamp[alpha.hex].Nail = (h.world.stockByCamp[alpha.hex].Nail or 0) + num
            end

            local calls = 0
            game.collectStationOutput = function(ctx, snap, st, opts)
                calls = calls + 1
                if calls == 1 then
                    error("simulated pre-RPC transient error") -- before opts.onBeforeRpc()!
                end
                return origCollect(ctx, snap, st, opts)
            end

            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()

            -- Tick 1: pre-RPC throw -> NO manual lock, automation stays ON
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(calls, 1)
            equal(h.hasActiveText("暂停运行"), true)
            equal(h.hasActiveText("点击核验接管"), false)
            equal(next(assert(journal.read(h.ordersPath))), nil)

            -- Tick 2 at +30s (< 60s pre-RPC cooldown): NOT retried yet
            wallTime = wallTime + 30
            h.advanceClock(30)
            h.fireLoop()
            h.runAllDelays()
            equal(calls, 1)

            -- Tick 3 at +35s (total +65s >= 60s): retries and succeeds!
            wallTime = wallTime + 35
            h.advanceClock(35)
            h.fireLoop()
            h.runAllDelays()
            equal(calls, 2)
            equal(slot1.StackCount, 0)
            equal(h.world.stockByCamp[alpha.hex].Nail, 3)
        end, debug.traceback)
        game.collectStationOutput = origCollect
        h.cleanup()
        if not ok then error(err, 0) end
    end

    -- Subcase C (P1-3) + Subcase D (P2-1): Gatherer collection does NOT decrement crafting station's snapshot.buffered[item];
    -- untracked stations with canTransportOut == false or cfg.disabledStations[id] are skipped!
    do
        local wallTime = 1700012000
        local origNextForGoals = planner.nextForGoals
        local observedBufferedOre = nil
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 1, Ingot = 1, Nail = 1 } } },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = false
                cfg.disabledStations = { [game.guid(mkGuid(302))] = true }
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 20, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local alpha = h.world.camps[1]
            -- Station 1 (untracked, unneeded by Ingot goal, canTransportOut == false): holds buffered Ore x 4 -> MUST NOT be collected (P2-1)
            local st1Slot = {
                IsValid = valid, StackCount = 4,
                ItemId = { StaticId = asName("Ore") },
                GetSlotId = mockStationSlotId("slot_st1_ore"),
            }
            h.world.stations[1].RecipeIds = { asName("craft_nail") }
            h.world.stations[1].GetProductSlot = function() return st1Slot end
            h.world.stations[1].IsTransportToStorage = function() return false end

            -- Station 2 (untracked, disabledStations[id] == true): holds buffered Nail x 2 -> MUST NOT be collected (P2-1)
            local st2Slot = {
                IsValid = valid, StackCount = 2,
                ItemId = { StaticId = asName("Nail") },
                GetSlotId = mockStationSlotId("slot_st2_nail"),
            }
            h.world.stations[2] = makeExtraStation(alpha.guid, 302, { "craft_nail" }, st2Slot, true)

            -- Gatherer (PalMapObjectProductItemModel): holds buffered Ore x 3 -> SHOULD be collected without decrementing snapshot.buffered.Ore (P1-3)
            local gSlot = {
                IsValid = valid, StackCount = 3,
                ItemId = { StaticId = asName("Ore") },
                GetSlotId = mockStationSlotId("slot_gath_ore"),
            }
            local gGuid = mkGuid(401)
            h.world.gatherers[1] = {
                _valid = true,
                _idA = 401,
                bIsWorkable = true,
                IsValid = function(self) return self._valid end,
                GetBaseCampIdBelongTo = function() return alpha.guid end,
                GetInstanceId = function() return gGuid end,
                GetModelInstanceId = function() return gGuid end,
                GetProductItemId = function() return asName("Ore") end,
                GetItemContainer = function() return { IsValid = valid, ItemSlotArray = { gSlot } } end,
            }

            local movedSlots = {}
            h.controls.moveRequest = function(_, _, _, moveList)
                local sid = moveList[1].SlotId
                local num = moveList[1].Num
                movedSlots[#movedSlots + 1] = sid
                if sid == "slot_gath_ore" then
                    gSlot.StackCount = gSlot.StackCount - num
                    h.world.stockByCamp[alpha.hex].Ore = (h.world.stockByCamp[alpha.hex].Ore or 0) + num
                end
            end

            planner.nextForGoals = function(snap, ...)
                observedBufferedOre = snap.buffered and snap.buffered.Ore or 0
                return origNextForGoals(snap, ...)
            end

            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()

            equal(#movedSlots, 1)
            equal(movedSlots[1], "slot_gath_ore")
            equal(st1Slot.StackCount, 4) -- skipped because canTransportOut == false
            equal(st2Slot.StackCount, 2) -- skipped because disabledStations[st2] == true
            equal(gSlot.StackCount, 0) -- gatherer collected
            equal(h.world.stockByCamp[alpha.hex].Ore, 4) -- 1 + 3
            equal(observedBufferedOre, 4) -- crafting station's buffered Ore NOT decremented by gatherer!
        end, debug.traceback)
        planner.nextForGoals = origNextForGoals
        h.cleanup()
        if not ok then error(err, 0) end
    end
end)

test("Review fixes P1-1/P1-4/P2-2: collectStationOutput enforces holdsStock isolation, startOrder pcalls UpdateProductSetting_TransportToStorage, and readRanches ignores unassigned WorkAssign", function()
    game.resetCaches()
    local oldName, oldFindAll, oldStaticFind, oldStaticConstruct = FName, FindAllOf, StaticFindObject, StaticConstructObject
    local ok, err = xpcall(function()
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        FName = function(value) return { ToString = function() return tostring(value) end } end

        local campGuid, guildGuid = guid(71), guid(99)
        local campHex = game.guid(campGuid)
        local trackedGuid, siblingGuid, gathGuid, ranchGuid = guid(701), guid(702), guid(703), guid(704)
        local trackedId, siblingId, gathId = game.guid(trackedGuid), game.guid(siblingGuid), game.guid(gathGuid)

        local function makeSlot(itemId, count)
            return {
                IsValid = valid, StackCount = count,
                ItemId = { StaticId = FName(itemId) },
                IsMaxStack = function() return false end,
                GetSlotId = function() return "slot_" .. itemId end,
            }
        end
        local trackedSlot = makeSlot(ingot, 2)
        local siblingSlot = makeSlot(ingot, 2)
        local gathSlot = makeSlot(ingot, 2)

        local function makeStModel(g, slot)
            return {
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return campGuid end,
                GetInstanceId = function() return g end,
                GetModelInstanceId = function() return g end,
                GetRemainCreateNum = function() return 0 end,
                GetCurrentRecipeId = function() return FName("None") end,
                GetProductSlot = function() return slot end,
                IsTransportToStorage = function() return false end,
            }
        end
        local trackedModel = makeStModel(trackedGuid, trackedSlot)
        local siblingModel = makeStModel(siblingGuid, siblingSlot)
        local gathModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return gathGuid end,
            GetModelInstanceId = function() return gathGuid end,
            GetItemContainer = function() return { IsValid = valid, ItemSlotArray = { gathSlot } } end,
        }
        local ranchModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return ranchGuid end,
            GetModelInstanceId = function() return ranchGuid end,
            GetWorkeeModule = function()
                return {
                    IsValid = valid,
                    CannotApproachByWork = function() return false end,
                    GetWork = function()
                        return {
                            IsValid = valid,
                            CurrentState = 1,
                            AssignableFixedType = 0,
                            AssignLocations = { 1, 2 },
                            AssignRepInfoArray = {
                                Items = {
                                    { WorkAssign = { IsValid = valid, IsAssigned = function() return true end, SpawnItemInfoPerAction = { StaticItemId = FName("Milk") } } },
                                    { WorkAssign = { IsValid = valid, IsAssigned = function() return false end, SpawnItemInfoPerAction = { StaticItemId = FName("Egg") } } },
                                },
                            },
                        }
                    end,
                }
            end,
        }
        local byId = { [701] = trackedModel, [702] = siblingModel, [703] = gathModel, [704] = ranchModel }

        local chestCounts = { [ingot] = 1 }
        local chest = {
            IsValid = valid,
            GetId = function() return { ID = "c71" } end,
            ItemSlotArray = { makeSlot(ingot, 1) },
            GetItemStackCount64 = function(_, itemName) return chestCounts[itemName:ToString()] or 0 end,
        }
        local rpcCalls = 0
        local network = {
            IsValid = valid,
            RequestMoveToContainer_ToServer = function(_, _, _, list)
                rpcCalls = rpcCalls + 1
                trackedSlot.StackCount = trackedSlot.StackCount - list[1].Num
                chestCounts[ingot] = chestCounts[ingot] + list[1].Num
            end,
        }
        local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guildGuid end }
        local context = {
            guild = game.guid(guildGuid),
            currentCamp = campHex,
            pc = { IsValid = valid, HasAuthority = valid },
            playerState = { GuildBelongTo = { BaseCampIds = { campGuid } }, GetTechnologyData = function() return { IsValid = valid } end },
            baseManager = { TryGetModel = function(_, _, res) res.OutModel = base; return true end },
            mapManager = {
                FindConcreteModel = function(_, id) return byId[id.A] end,
                FindModel = function() return { IsValid = valid, MapObjectMasterDataId = FName("MonsterFarm") } end,
            },
        }
        local convertClass = { IsValid = valid }
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalUtility" then
                return { GetNetworkTransmitter = function() return { IsValid = valid, GetItem = function() return network end } end }
            end
            if path == "/Script/Engine.Default__KismetGuidLibrary" then
                return { IsValid = valid, NewGuid = function() return guid(999) end }
            end
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then
                return { GetItemRecipeDataTableAccess = function() return { IsValid = valid } end }
            end
            if path == "/Script/Pal.PalUIConvertItemModel" then return convertClass end
            return nil
        end

        -- P1-1: holdsStock isolation blocks sibling station & gatherer while permitting the tracked station itself
        local snap = {
            campById = { [campHex] = { id = campHex, containers = { chest } } },
            awaiting = { [ingot] = trackedId },
            awaitingCampByItem = { [ingot] = campHex },
            stationIds = { [trackedId] = { id = trackedId, camp = campHex } },
        }
        local sibRes, _, sibCode = game.collectStationOutput(context, snap, { id = siblingId, camp = campHex, model = siblingModel })
        equal(sibRes, nil)
        equal(sibCode, "delivery")
        local gathRes, _, gathCode = game.collectStationOutput(context, snap, { id = gathId, camp = campHex, kind = "gatherer", model = gathModel })
        equal(gathRes, nil)
        equal(gathCode, "delivery")
        equal(rpcCalls, 0)

        local selfMoved, selfItem = game.collectStationOutput(context, snap, { id = trackedId, camp = campHex, model = trackedModel })
        equal(selfMoved, 2)
        equal(selfItem, ingot)
        equal(rpcCalls, 1)

        -- P1-4: startOrder protects UpdateProductSetting_TransportToStorage with pcall and preserves persist -> transport -> submit order
        local events = {}
        local stRemain, stRecipe = 0, "None"
        trackedModel.GetRemainCreateNum = function() return stRemain end
        trackedModel.GetCurrentRecipeId = function() return FName(stRecipe) end
        StaticConstructObject = function()
            local selR, selN = "None", 0
            return {
                IsValid = valid,
                bCanTransportOut = false,
                ProductSettingModel = {
                    IsValid = valid,
                    SelectRecipe = function(_, r) selR = r:ToString() end,
                    SetProductNumByInput = function(_, n) selN = n end,
                    GetRecipeId = function() return FName(selR) end,
                    GetProductNum = function() return selN end,
                },
                Initialize = function() end,
                CanStartProduction = function() return 0 end,
                UpdateProductSetting_TransportToStorage = function()
                    events[#events + 1] = "transport"
                    error("simulated transport RPC failure")
                end,
                StartProduction = function()
                    events[#events + 1] = "submit"
                    stRecipe, stRemain = selR, selN
                end,
            }
        end
        local started = game.startOrder(context, { id = trackedId, camp = campHex, idle = true, recipes = { refine = true }, model = trackedModel },
            { id = "refine", output = ingot, count = 1 }, 2, function()
                events[#events + 1] = "persist"
            end)
        equal(started, true)
        equal(#events, 3)
        equal(events[1], "persist")
        equal(events[2], "transport")
        equal(events[3], "submit")

        -- P2-2: readRanches ignores SpawnItemInfoPerAction on unassigned WorkAssign (IsAssigned() == false)
        FindAllOf = function(cls)
            if cls == "PalMapObjectMonsterFarmModel" then return { ranchModel } end
            return {}
        end
        local ranchSnap = game.snapshot(context)
        equal(#ranchSnap.ranches, 1)
        equal(ranchSnap.ranches[1].producedItems.Milk, true)
        equal(ranchSnap.ranches[1].producedItems.Egg, nil)
        equal(#ranchSnap.ranches[1].producedList, 1)
        equal(ranchSnap.ranches[1].producedList[1], "Milk")
    end, debug.traceback)
    game.resetCaches()
    FName, FindAllOf, StaticFindObject, StaticConstructObject = oldName, oldFindAll, oldStaticFind, oldStaticConstruct
    if not ok then error(err, 0) end
end)

test("Review fixes P1-5/P1-6/P1-7: workforce_opt excludes critical-infra Transport Pals from freeTransportCount, blocks unsafe bottleneck reallocation, and releases farms on suit_changed", function()
    local wfOpt = require("industrial_workforce_opt")
    local campA = { id = "a", guid = { A = 1 }, stock = {} }

    -- P1-5: Transport-capable Pal on Generator (currentSuitability == 4) is excluded from freeTransportCount
    local stBuf = {
        id = "st1", camp = "a", campGuid = campA.guid, idle = false, queueCount = 3, outputCount = 2,
        workSuitability = 5, workState = 1, workGuid = { A = 11 }, workId = "w_st1",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local pGen = { instKey = "p_gen", name = "Orserk", suitabilities = { [4] = 4, [12] = 3 }, currentSuitability = 4, palIdTable = { A = 1 } }
    local pIdle = { instKey = "p_idle", name = "Anubis", suitabilities = { [5] = 4, [12] = 2 }, currentSuitability = 0, craftSpeeds = { [5] = 100 }, palIdTable = { A = 2 } }
    local snapBuf = { camps = { campA }, campById = { a = campA }, stations = { stBuf }, gatherers = {}, ranches = {} }
    local wfGen = { readable = true, camps = { a = { pGen, pIdle } } }

    -- p_gen is on Generator (4), so only 1 free Transport Pal (p_idle) -> MUST be protected!
    local planProtected = wfOpt.dispatchPlan(snapBuf, wfGen, {}, {}, { now = 1000 })
    equal(#planProtected.assigns, 0)

    -- Once p_gen is idle (currentSuitability = 0), freeTransportCount == 2 -> p_idle IS assigned!
    pGen.currentSuitability = 0
    local planAllowed = wfOpt.dispatchPlan(snapBuf, wfGen, {}, {}, { now = 1000 })
    equal(#planAllowed.assigns, 1)
    equal(planAllowed.assigns[1].instKey, "p_idle")

    -- P1-6: reallocated_to_bottleneck refuses gatherer Pal that would be blocked by protectTransport or criticalInfraSuits
    local gPit = {
        id = "g1", camp = "a", campGuid = campA.guid, kind = "gatherer", productItem = "Stone",
        isWorkable = true, workSuitability = 8, workState = 1, workGuid = { A = 12 }, workId = "w_g1",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 1, fixedWorkers = 1,
    }
    local stNeed = {
        id = "st_need", camp = "a", campGuid = campA.guid, idle = false, queueCount = 5, outputCount = 2,
        workSuitability = 5, workState = 1, workGuid = { A = 13 }, workId = "w_need",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local pGathTrans = {
        instKey = "p_gt", name = "AnubisPit", suitabilities = { [5] = 4, [8] = 3, [12] = 2 },
        currentSuitability = 8, isFixed = true, fixedWorkId = "w_g1", palIdTable = { A = 3 },
    }
    local managedG = {
        p_gt = { kind = "gather", productItem = "Stone", campKey = "a", stationId = "g1", workId = "w_g1", assignedAt = 1800, suit = 8 },
    }
    local reallocSnap = { camps = { campA }, campById = { a = campA }, stations = { stNeed }, gatherers = { gPit }, ranches = {} }
    -- Camp has outputCount = 2 and freeTransportCount == 0 -> releasing Transport-capable p_gt would be blocked on next tick -> refuse!
    local blockedByTrans = wfOpt.dispatchPlan(reallocSnap, { readable = true, camps = { a = { pGathTrans } } }, managedG, {}, {
        now = 2000, dwellSeconds = 120, missingMaterials = { Stone = 10 },
    })
    equal(#blockedByTrans.unassigns, 0)

    -- Camp has outputCount = 0, but p_gt is currently on Generator (criticalInfraSuits[4]) -> refuse!
    stNeed.outputCount = 0
    pGathTrans.currentSuitability = 4
    local blockedByInfra = wfOpt.dispatchPlan(reallocSnap, { readable = true, camps = { a = { pGathTrans } } }, managedG, {}, {
        now = 2000, dwellSeconds = 120, missingMaterials = { Stone = 10 },
    })
    equal(#blockedByInfra.unassigns, 0)

    -- Safe (outputCount = 0, currentSuitability = 8) -> cleanly reallocates!
    pGathTrans.currentSuitability = 8
    local safeRealloc = wfOpt.dispatchPlan(reallocSnap, { readable = true, camps = { a = { pGathTrans } } }, managedG, {}, {
        now = 2000, dwellSeconds = 120, missingMaterials = { Stone = 10 },
    })
    equal(#safeRealloc.unassigns, 1)
    equal(safeRealloc.unassigns[1].reason, "reallocated_to_bottleneck")

    -- P1-7: Farm Step 1 cleanup releases with "suit_changed" when workSuitability ~= entry.suit even with unchanged or nil workId
    local farmWatered = {
        id = "farm1", camp = "a", campGuid = campA.guid, kind = "farm", productItem = "Potato",
        cropState = 2, workSuitability = 2, isWorkable = true, workState = 1, workGuid = { A = 20 }, workId = "w_same",
        assignableFixedType = 0, maxWorkers = 1, assignedWorkers = 1, fixedWorkers = 1,
    }
    local pSeed = { instKey = "p_seed", name = "Lyleen", suitabilities = { [3] = 4 }, palIdTable = { A = 4 } }
    local farmSnap = { camps = { campA }, campById = { a = campA }, stations = {}, gatherers = { farmWatered }, ranches = {} }
    for _, wid in ipairs({ "w_same", nil }) do
        local managedFarm = {
            p_seed = { kind = "farm", productItem = "Potato", campKey = "a", stationId = "farm1", workId = wid, assignedAt = 1900, suit = 3 },
        }
        local suitPlan = wfOpt.dispatchPlan(farmSnap, { readable = true, camps = { a = { pSeed } } }, managedFarm, {}, {
            now = 2000, missingMaterials = { Potato = 10 },
        })
        equal(#suitPlan.unassigns, 1)
        equal(suitPlan.unassigns[1].instKey, "p_seed")
        equal(suitPlan.unassigns[1].reason, "suit_changed")
        equal(suitPlan.unassigns[1].skipRpc, false)
    end
end)

test("Review fixes P2-3/P2-4/P2-5: remote inaccessible waiting station holds zero softReserve, ranchSupplyItems clamps maxWorkers==0 to 1, and runExpeditionCycle treats growing farm & ranch as local gatherableSet", function()
    -- P2-3: Remote inaccessible waiting station (onlyCamp mismatch) does NOT place softReserve
    local state = chain()
    local benchB = { id = "bench_b", camp = "b", recipes = { make_high = true }, idle = false, queueItem = "Other", queueCount = 1, outputCount = 0 }
    local benchC = { id = "bench_c", camp = "c", recipes = { make_low = true }, idle = true, outputCount = 0 }
    state.stations = { benchB, benchC }
    state.stationIds = { bench_b = benchB, bench_c = benchC }
    state.recipes = {
        make_high = { id = "make_high", output = "HighProduct", count = 1, materials = { [ingot] = 2, Wood = 4 } },
        make_low = { id = "make_low", output = "LowChair", count = 1, materials = { Wood = 4 } },
    }
    state.campById.b.stock = { [ingot] = 2, Wood = 4 }
    state.stock = { [ingot] = 2, Wood = 4 }
    local goals = {
        { id = "b:HighProduct", campId = "b", itemId = "HighProduct", target = 1, priority = 1 },
        { id = "c:LowChair", campId = "c", itemId = "LowChair", target = 1, priority = 0 },
    }
    -- With onlyCamp == "c", bench_b is inaccessible -> MUST NOT soft-reserve Camp B's Wood -> LowChair transfers Wood from b to c!
    local remoteAct = assert(planner.nextForGoals(state, goals, nil, "c"))
    equal(remoteAct.kind, "transfer")
    equal(remoteAct.goalId, "c:LowChair")
    equal(remoteAct.item, "Wood")
    equal(remoteAct.source, "b")
    equal(remoteAct.destination, "c")
    -- Contrast: with onlyCamp == nil (bench_b IS accessible), bench_b DOES soft-reserve Camp B's Wood -> LowChair cannot steal it!
    local localAct = planner.nextForGoals(state, goals, nil, nil)
    equal(localAct, nil)

    -- P2-4: ranchSupplyItems treats maxWorkers == 0 as 1
    local wfCow = { readable = true, camps = { a = { { characterId = "CowPal", suitabilities = { [13] = 1 }, isFixed = false } } } }
    local openZeroSnap = { ranches = { { id = "r0", camp = "a", isWorkable = true, workState = 1, maxWorkers = 0, assignedWorkers = 0, fixedWorkers = 0 } } }
    equal(workforce.ranchSupplyItems(openZeroSnap, wfCow).Milk, "a")
    local fullZeroSnap = { ranches = { { id = "r0", camp = "a", isWorkable = true, workState = 1, maxWorkers = 0, assignedWorkers = 1, fixedWorkers = 0 } } }
    equal(workforce.ranchSupplyItems(fullZeroSnap, wfCow).Milk, nil)

    -- P2-5: runExpeditionCycle treats growing farm (cropState == 3) and active ranch as local gatherableSet (skips unnecessary auto-expedition)
    local function mkGuid(a) return { A = a, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function asName(v) return { ToString = function() return tostring(v) end } end
    local origResolveExp = game.resolveExpeditionDetails
    local origStartExp = game.startExpedition

    local wallTime = 1700020000
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = {} } },
        recipes = {
            bake_cake = { Product_Id = "Cake", Product_Count = 1, Material1_Id = "Wheat", Material1_Count = 2, Material2_Id = "Milk", Material2_Count = 2 },
        },
        unlocked = { bake_cake = true },
        itemNames = { Cake = "蛋糕", Wheat = "小麦", Milk = "牛奶" },
        preSeed = function(paths)
            local config = require("industrial_config")
            local cfg = config.defaults()
            cfg.palAutoDispatch = false
            cfg.experimentalAutoExpedition = true
            assert(config.write(paths.configPath, cfg))
            assert(require("industrial_goal").write(paths.goalsPath, {
                { campId = paths.world.camps[1].hex, itemId = "Cake", target = 1, enabled = true },
            }))
        end,
        fixedTime = function() return wallTime end,
    })
    local ok, err = xpcall(function()
        local alpha = h.world.camps[1]
        h.world.stations[1].RecipeIds = { asName("bake_cake") }
        local expGuid = mkGuid(501)
        h.world.expeditions[1] = {
            _valid = true, _idA = 501, State = 1, TargetMissionId = asName("m_wheat"),
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function() return alpha.guid end,
            GetInstanceId = function() return expGuid end,
            GetModelInstanceId = function() return expGuid end,
        }
        local farmGuid = mkGuid(502)
        h.world.farms[1] = {
            _valid = true, _idA = 502,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function() return alpha.guid end,
            GetInstanceId = function() return farmGuid end,
            GetModelInstanceId = function() return farmGuid end,
            GetCurrentCropDataId = function() return asName("Wheat") end,
            GetCurrentState = function() return 3 end, -- Growup!
        }
        local ranchGuid = mkGuid(503)
        h.world.ranches[1] = {
            _valid = true, _idA = 503,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function() return alpha.guid end,
            GetInstanceId = function() return ranchGuid end,
            GetModelInstanceId = function() return ranchGuid end,
            GetWorkeeModule = function()
                return {
                    IsValid = valid,
                    CannotApproachByWork = function() return false end,
                    GetWork = function()
                        return {
                            IsValid = valid, CurrentState = 1, AssignableFixedType = 0, AssignLocations = { 1 },
                            AssignRepInfoArray = {
                                Items = {
                                    { WorkAssign = { IsValid = valid, IsAssigned = valid, SpawnItemInfoPerAction = { StaticItemId = asName("Milk") } } },
                                },
                            },
                        }
                    end,
                }
            end,
        }

        local expStarts = 0
        game.resolveExpeditionDetails = function(_, exp)
            exp.missions = {
                { id = "m_wheat", enabled = true, rewardList = { "Wheat", "Milk" } },
            }
            return true
        end
        game.startExpedition = function()
            expStarts = expStarts + 1
            return true, "started"
        end

        h.pressKey("F10")
        h.runAllDelays()
        h.clickButtonByText("继续运行")
        h.runAllDelays()

        -- Tick 1: both Wheat (growing farm cropState==3) and Milk (active ranch) are in local gatherableSet -> 0 expeditions launched!
        wallTime = wallTime + 10
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(expStarts, 0)

        -- Tick 2 (control): remove growing farm -> Wheat is no longer locally gatherable -> auto-expedition launches!
        h.world.farms = {}
        wallTime = wallTime + 10
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(expStarts, 1)
    end, debug.traceback)
    game.resolveExpeditionDetails = origResolveExp
    game.startExpedition = origStartExp
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("v0.7.1 game.cancelOrder enforces authority and recipe match, handles already_finished cleanly, and cancels active station orders via Cancel_ServerInternal", function()
    local oldName, oldFindAll = FName, FindAllOf
    local ok, err = xpcall(function()
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        FName = function(v) return { ToString = function() return tostring(v) end } end

        local campGuid, stGuid = guid(81), guid(801)
        local campHex, stHex = game.guid(campGuid), game.guid(stGuid)
        local curRecipe, remain = "refine_ingot", 4
        local cancelCalls, lastPlayerId = 0, nil
        local confirmClear = true
        local stModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return stGuid end,
            GetModelInstanceId = function() return stGuid end,
            GetCurrentRecipeId = function() return FName(curRecipe) end,
            GetRemainCreateNum = function() return remain end,
            Cancel_ServerInternal = function(_, pid)
                cancelCalls = cancelCalls + 1
                lastPlayerId = pid
                if confirmClear then
                    curRecipe, remain = "None", 0
                end
            end,
        }
        FindAllOf = function(cls)
            return cls == "PalMapObjectConvertItemModel" and { stModel } or {}
        end

        local hasAuth = true
        local context = {
            currentCamp = game.guid(guid(82)), -- remote camp!
            pc = { IsValid = valid, HasAuthority = function() return hasAuth end },
            playerState = { IsValid = valid, GetPlayerId = function() return 42 end },
            mapManager = {
                FindConcreteModel = function(_, id) return id.A == 801 and stModel or nil end,
                FindModel = function() return { IsValid = valid } end,
            },
        }

        -- 1. Rejects non-authority
        hasAuth = false
        local okAuth, msgAuth = game.cancelOrder(context, stHex, "refine_ingot", campHex)
        equal(okAuth, false)
        assert(tostring(msgAuth):find("权威端", 1, true))
        equal(cancelCalls, 0)
        hasAuth = true

        -- 2. Rejects mismatched expectedRecipeId (never cancels player's different recipe!)
        local okMis, msgMis = game.cancelOrder(context, stHex, "craft_nail", campHex)
        equal(okMis, false)
        assert(tostring(msgMis):find("配方已变化", 1, true))
        equal(cancelCalls, 0)

        -- 3. Succeeds cleanly on already_finished without calling Cancel_ServerInternal
        curRecipe, remain = "None", 0
        local okDone, noteDone = game.cancelOrder(context, stHex, "refine_ingot", campHex)
        equal(okDone, true)
        equal(noteDone, "already_finished")
        equal(cancelCalls, 0)

        -- 4. Calls Cancel_ServerInternal(playerId) and returns false when station refuses to clear
        curRecipe, remain, confirmClear = "refine_ingot", 4, false
        local okUnconf, msgUnconf = game.cancelOrder(context, stHex, "refine_ingot", campHex)
        equal(okUnconf, false)
        assert(tostring(msgUnconf):find("未确认取消", 1, true))
        equal(cancelCalls, 1)
        equal(lastPlayerId, 42)

        -- 5. Calls Cancel_ServerInternal(playerId) and returns true, "cancelled" when station confirms clear
        confirmClear = true
        local okCancel, noteCancel = game.cancelOrder(context, stHex, "refine_ingot", campHex)
        equal(okCancel, true)
        equal(noteCancel, "cancelled")
        equal(cancelCalls, 2)
        equal(lastPlayerId, 42)
        equal(curRecipe, "None")
        equal(remain, 0)
    end, debug.traceback)
    FName, FindAllOf = oldName, oldFindAll
    if not ok then error(err, 0) end
end)

test("v0.7.1 Main goalRemove cancels direct and orphaned upstream orders, releases managed crafting and gatherer Pals, preserves shared prerequisites, and never auto-cancels manual review orders", function()
    local function mkGuid(a) return { A = a, B = 0, C = 0, D = 0 } end
    local function valid() return true end
    local function asName(v) return { ToString = function() return tostring(v) end } end

    local function makeStation(campGuid, idNum, recipeList, workSuit, workIdNum)
        local g = mkGuid(idNum)
        local wg = mkGuid(workIdNum or (idNum + 500))
        local fns = {}
        for _, r in ipairs(recipeList) do fns[#fns + 1] = asName(r) end
        return {
            _valid = true, _idA = idNum, _campGuid = campGuid,
            _currentRecipe = "None", _remain = 0, _cancelCalls = 0,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return g end,
            GetModelInstanceId = function() return g end,
            RecipeIds = fns,
            GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
            GetRemainCreateNum = function(self) return self._remain end,
            GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
            IsTransportToStorage = function() return true end,
            Cancel_ServerInternal = function(self, pid)
                self._cancelledBy = pid
                self._cancelCalls = self._cancelCalls + 1
                self._currentRecipe = "None"
                self._remain = 0
            end,
            GetWorkeeModule = workSuit and function()
                return {
                    IsValid = valid,
                    CannotApproachByWork = function() return false end,
                    GetWork = function()
                        return {
                            IsValid = valid, GetId = function() return wg end,
                            CurrentState = 1, AssignableFixedType = 0, AssignLocations = { 1 },
                            AssignRepInfoArray = {
                                Items = {
                                    { WorkAssign = { IsValid = valid, GetWorkSuitability = function() return workSuit end, IsAssigned = function() return false end } },
                                },
                            },
                        }
                    end,
                }
            end or nil,
        }
    end

    local function clickDeleteForRowLabel(h, itemText)
        local rowY = nil
        for _, s in ipairs(h.ph.activeWidgets()) do
            if s._widget._text and s._widget._text:find(itemText, 1, true) and s.x < 500 and s.y >= 260 then
                rowY = s.y
                break
            end
        end
        assert(rowY, "goal row not found for: " .. tostring(itemText))
        local bestBtn, bestDist = nil, 9999
        for _, t in ipairs(h.ph.activeWidgets()) do
            if t._widget._text == "删除" then
                local cx, cy = t.x + t.w / 2, t.y + t.h / 2
                local dy = math.abs(cy - rowY)
                if dy < bestDist then
                    for _, s in ipairs(h.ph.activeWidgets()) do
                        if s._widget._cls:find("Button", 1, true)
                            and cx >= s.x and cx <= s.x + s.w and cy >= s.y and cy <= s.y + s.h then
                            bestDist, bestBtn = dy, s._widget
                            break
                        end
                    end
                end
            end
        end
        assert(bestBtn and bestDist < 80, "delete button not found near row: " .. tostring(itemText))
        bestBtn._pressed = true
        h.pressKey("LEFT_MOUSE_BUTTON")
        bestBtn._pressed = false
    end

    -- Subcase A: Removing Nail cancels active direct Nail order + orphaned upstream Ingot order AND releases MOD-managed crafting & gatherer Pals
    do
        local wfMod = require("industrial_workforce")
        local origScan = wfMod.scanLiveWorkers
        local origAssign = game.assignWorker
        local origUnassign = game.unassignWorker
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = {} } },
            stations = false,
            recipes = {
                refine_ingot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 2 },
                craft_nail = { Product_Id = "Nail", Product_Count = 1, Material1_Id = "Ingot", Material1_Count = 1 },
            },
            unlocked = { refine_ingot = true, craft_nail = true },
            itemNames = { Ore = "金属矿石", Ingot = "金属锭", Nail = "钉子" },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = true
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = "*", itemId = "Nail", target = 5, enabled = true },
                }))
                local alphaHex = paths.world.camps[1].hex
                assert(journal.write(paths.ordersPath, {
                    Ingot = { kind = "P", item = "Ingot", first = game.guid(mkGuid(301)), second = alphaHex, count = 2, baseline = 0, seen = true, recipe = "refine_ingot", storageKey = "" },
                    Nail = { kind = "P", item = "Nail", first = game.guid(mkGuid(302)), second = alphaHex, count = 2, baseline = 0, seen = true, recipe = "craft_nail", storageKey = "" },
                }))
            end,
            fixedTime = 1700030000,
        })
        local ok, err = xpcall(function()
            local alpha = h.world.camps[1]
            local stOven = makeStation(alpha.guid, 301, { "refine_ingot" }, 1, 801)
            stOven._currentRecipe, stOven._remain = "refine_ingot", 2
            local stBench = makeStation(alpha.guid, 302, { "craft_nail" }, 5, 802)
            stBench._currentRecipe, stBench._remain = "craft_nail", 2
            h.world.stations = { stOven, stBench }

            local gGuid, gWorkGuid = mkGuid(401), mkGuid(901)
            h.world.gatherers[1] = {
                _valid = true, _idA = 401, bIsWorkable = true,
                IsValid = function(self) return self._valid end,
                GetBaseCampIdBelongTo = function() return alpha.guid end,
                GetInstanceId = function() return gGuid end,
                GetModelInstanceId = function() return gGuid end,
                GetProductItemId = function() return asName("Ore") end,
                GetWorkeeModule = function()
                    return {
                        IsValid = valid, CannotApproachByWork = function() return false end,
                        GetWork = function()
                            return {
                                IsValid = valid, GetId = function() return gWorkGuid end,
                                CurrentState = 1, AssignableFixedType = 0, AssignLocations = { 1 },
                                AssignRepInfoArray = {
                                    Items = { { WorkAssign = { IsValid = valid, GetWorkSuitability = function() return 8 end, IsAssigned = function() return false end } } },
                                },
                            }
                        end,
                    }
                end,
            }

            -- Re-stamp storageKey in ordersPath after snapshot so reconcileDeliveries treats orders as live & healthy
            local snap0 = game.snapshot({
                guild = h.world.guildHex, pc = h.pc,
                playerState = StaticFindObject("/Script/Pal.Default__PalUtility"):GetLocalPlayerState(),
                baseManager = StaticFindObject("/Script/Pal.Default__PalUtility"):GetBaseCampManager(),
                mapManager = StaticFindObject("/Script/Pal.Default__PalUtility"):GetMapObjectManager(),
            })
            local sKey = snap0.campById[alpha.hex].storageKey
            assert(journal.write(h.ordersPath, {
                Ingot = { kind = "P", item = "Ingot", first = game.guid(mkGuid(301)), second = alpha.hex, count = 2, baseline = 0, seen = true, recipe = "refine_ingot", storageKey = sKey },
                Nail = { kind = "P", item = "Nail", first = game.guid(mkGuid(302)), second = alpha.hex, count = 2, baseline = 0, seen = true, recipe = "craft_nail", storageKey = sKey },
            }))

            local assignedPals, unassignedPals = {}, {}
            wfMod.scanLiveWorkers = function()
                return {
                    readable = true,
                    camps = {
                        [alpha.hex] = {
                            { instKey = "p_fire", name = "Ignis", suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 100 }, palIdTable = { InstanceId = mkGuid(11) } },
                            { instKey = "p_mine", name = "Astegon", suitabilities = { [8] = 4 }, craftSpeeds = { [8] = 100 }, palIdTable = { InstanceId = mkGuid(12) } },
                        },
                    },
                }
            end
            game.assignWorker = function(_, _, _, palId)
                assignedPals[#assignedPals + 1] = palId.InstanceId.A
                return true
            end
            game.unassignWorker = function(_, _, _, palId)
                unassignedPals[palId.InstanceId.A] = true
                return true
            end

            -- Open panel, turn automation ON, run 1 tick so palAutoDispatch assigns both p_fire (stOven) and p_mine (g_ore)
            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()
            h.advanceClock(20)
            h.fireLoop()
            h.runAllDelays()
            assert(#assignedPals >= 2, "expected crafting + gatherer Pals to be MOD-managed before goalRemove")

            -- Now delete the Nail goal!
            clickDeleteForRowLabel(h, "钉子")
            h.runAllDelays()

            equal(stBench._cancelCalls, 1)
            equal(stBench._cancelledBy, 101)
            equal(stBench._remain, 0)
            equal(stOven._cancelCalls, 1)
            equal(stOven._cancelledBy, 101)
            equal(stOven._remain, 0)
            equal(unassignedPals[11], true) -- crafting Pal released
            equal(unassignedPals[12], true) -- gatherer Pal released
            equal(next(assert(journal.read(h.ordersPath))), nil) -- deliveries cleared on disk!
        end, debug.traceback)
        wfMod.scanLiveWorkers = origScan
        game.assignWorker = origAssign
        game.unassignWorker = origUnassign
        h.cleanup()
        if not ok then error(err, 0) end
    end

    -- Subcase B: Two goals (Nail + Brick) share active prerequisite Ingot -> removing ONLY Nail cancels Nail but PRESERVES Ingot!
    do
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = {} } },
            stations = false,
            recipes = {
                refine_ingot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 2 },
                craft_nail = { Product_Id = "Nail", Product_Count = 1, Material1_Id = "Ingot", Material1_Count = 1 },
                craft_brick = { Product_Id = "Brick", Product_Count = 1, Material1_Id = "Ingot", Material1_Count = 1 },
            },
            unlocked = { refine_ingot = true, craft_nail = true, craft_brick = true },
            itemNames = { Ore = "金属矿石", Ingot = "金属锭", Nail = "钉子", Brick = "砖块" },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = false
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = "*", itemId = "Brick", target = 2, enabled = true },
                    { campId = "*", itemId = "Nail", target = 2, enabled = true },
                }))
            end,
            fixedTime = 1700031000,
        })
        local ok, err = xpcall(function()
            local alpha = h.world.camps[1]
            local stOven = makeStation(alpha.guid, 301, { "refine_ingot" })
            stOven._currentRecipe, stOven._remain = "refine_ingot", 4
            local stBench = makeStation(alpha.guid, 302, { "craft_nail", "craft_brick" })
            stBench._currentRecipe, stBench._remain = "craft_nail", 2
            h.world.stations = { stOven, stBench }

            local snap0 = game.snapshot({
                guild = h.world.guildHex, pc = h.pc,
                playerState = StaticFindObject("/Script/Pal.Default__PalUtility"):GetLocalPlayerState(),
                baseManager = StaticFindObject("/Script/Pal.Default__PalUtility"):GetBaseCampManager(),
                mapManager = StaticFindObject("/Script/Pal.Default__PalUtility"):GetMapObjectManager(),
            })
            local sKey = snap0.campById[alpha.hex].storageKey
            assert(journal.write(h.ordersPath, {
                Ingot = { kind = "P", item = "Ingot", first = game.guid(mkGuid(301)), second = alpha.hex, count = 4, baseline = 0, seen = true, recipe = "refine_ingot", storageKey = sKey },
                Nail = { kind = "P", item = "Nail", first = game.guid(mkGuid(302)), second = alpha.hex, count = 2, baseline = 0, seen = true, recipe = "craft_nail", storageKey = sKey },
            }))

            h.pressKey("F10")
            h.runAllDelays()
            clickDeleteForRowLabel(h, "钉子")
            h.runAllDelays()

            equal(stBench._cancelCalls, 1)
            equal(stBench._remain, 0)
            equal(stOven._cancelCalls, 0) -- shared prerequisite Ingot MUST NOT be cancelled!
            equal(stOven._remain, 4)
            local orders = assert(journal.read(h.ordersPath))
            equal(orders.Nail, nil)
            assert(orders.Ingot ~= nil, "shared Ingot delivery must remain tracked for Brick")
        end, debug.traceback)
        h.cleanup()
        if not ok then error(err, 0) end
    end

    -- Subcase C: Removing a goal with a manual == true order does NOT auto-cancel or wipe the manual review lock!
    do
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = {} } },
            stations = false,
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = false
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = "*", itemId = "Ingot", target = 2, enabled = true },
                }))
                assert(journal.write(paths.ordersPath, {
                    Ingot = { kind = "P", item = "Ingot", first = game.guid(mkGuid(301)), second = paths.world.camps[1].hex, count = 2, baseline = 0, seen = true, recipe = "refine_ingot", manual = true },
                }))
            end,
            fixedTime = 1700032000,
        })
        local ok, err = xpcall(function()
            local alpha = h.world.camps[1]
            local stOven = makeStation(alpha.guid, 301, { "refine_ingot" })
            stOven._currentRecipe, stOven._remain = "refine_ingot", 2
            h.world.stations = { stOven }

            h.pressKey("F10")
            h.runAllDelays()
            equal(h.hasActiveText("点击核验接管"), true)
            clickDeleteForRowLabel(h, "金属锭")
            h.runAllDelays()

            equal(stOven._cancelCalls, 0)
            equal(stOven._remain, 2)
            local orders = assert(journal.read(h.ordersPath))
            assert(orders.Ingot and orders.Ingot.manual == true, "manual review order must stay locked on disk")
            equal(h.hasActiveText("点击核验接管"), true)
        end, debug.traceback)
        h.cleanup()
        if not ok then error(err, 0) end
    end
end)

test("v0.7.1 remoteDispatch defaults true (upgrading v0.7.0 config cleanly with opt-out) and allows empty-base and wild Global * production across camps", function()
    local config = require("industrial_config")

    -- Part A: Config defaults, v0.7.0 migration, and explicit opt-out
    local def = config.defaults()
    equal(def.remoteDispatch, true)
    equal(def.experimentalRemoteDispatch, false)

    local cfgPath = temporaryPath()
    local okCfg, errCfg = xpcall(function()
        -- Legacy v0.7.0 config file with experimentalRemoteDispatch=0 and NO remoteDispatch key -> upgrades to remoteDispatch=true!
        assert(journal.replace(cfgPath, {
            "PalIndustrialConfig\t1",
            "language\tzh-CN",
            "goalHysteresisPct\t10",
            "palAutoDispatch\t1",
            "experimentalRemoteDispatch\t0",
        }))
        local migrated = config.read(cfgPath)
        equal(migrated.remoteDispatch, true)
        equal(migrated.experimentalRemoteDispatch, false)

        -- Explicit opt-out remoteDispatch=0 persists and reads back as false
        migrated.remoteDispatch = false
        assert(config.write(cfgPath, migrated))
        local optedOut = config.read(cfgPath)
        equal(optedOut.remoteDispatch, false)
    end, debug.traceback)
    os.remove(cfgPath)
    os.remove(cfgPath .. ".previous")
    if not okCfg then error(errCfg, 0) end

    -- Part B & C: Default config (NO preSeed override!) in empty Camp A (idx=1) AND out in the wild (idx=0 -> currentCamp == nil)
    for _, scenario in ipairs({
        { label = "empty-base", campIdx = 1 },
        { label = "wild", campIdx = 0 },
    }) do
        local h = newMainHarness({
            camps = {
                { name = "Alpha", stock = {} }, -- empty base (no materials, no workbench)
                { name = "Beta", stock = { Ore = 20 } }, -- raw materials only
                { name = "Gamma", stock = {} }, -- workbench only
            },
            stationCamp = 3, -- workbench is at Gamma (Camp 3)
            fixedTime = 1700040000,
        })
        local okRun, errRun = xpcall(function()
            h.world.currentCampIndex = scenario.campIdx
            local betaHex = h.world.camps[2].hex
            local gammaHex = h.world.camps[3].hex
            local gammaStation = h.world.stations[1]

            local transferLog = {}
            h.controls.moveRequest = function(_, ticket, targetContainerId, moveList)
                local num = moveList[1].Num
                local intent = assert(journal.read(h.ordersPath))[false]
                assert(intent and journal.validMoveEvidence(intent.move), "planner transfer must persist its native proof before sending")
                equal(intent.move.ticket, game.guid(ticket))
                equal(intent.move.destination, game.guid(targetContainerId.ID))
                equal(intent.count, num)
                transferLog[#transferLog + 1] = { target = targetContainerId.ID.A, num = num }
                h.world.stockByCamp[betaHex].Ore = (h.world.stockByCamp[betaHex].Ore or 0) - num
                h.world.stockByCamp[gammaHex].Ore = (h.world.stockByCamp[gammaHex].Ore or 0) + num
            end

            h.pressKey("F10")
            h.runAllDelays()

            -- Cycle camp selector until Global "*" ("据点：全局")
            for _ = 1, 5 do
                if h.hasActiveText("据点：全局") then break end
                h.clickButtonByText("据点：")
                h.runAllDelays()
            end
            equal(h.hasActiveText("据点：全局"), true)

            -- Pick Ingot, target 2, click "设定并执行" -> immediate refresh transfers Ore from Beta -> Gamma!
            submitMainBatch(h, "金属锭")
            equal(#transferLog, 1)
            equal(transferLog[1].target, 203) -- Gamma container (200 + 3)
            equal(h.world.stockByCamp[gammaHex].Ore, 4)
            equal(h.world.stockByCamp[betaHex].Ore, 16)

            -- Next scheduled tick remotely starts refine_ingot on Gamma's workbench without leaving empty base / wild!
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(gammaStation._currentRecipe, "refine_ingot")
            equal(gammaStation._remain, 2)
            assert(assert(journal.read(h.ordersPath)).Ingot, "expected persisted remote Ingot order (" .. scenario.label .. ")")
        end, debug.traceback)
        h.cleanup()
        if not okRun then error(scenario.label .. ": " .. errRun, 0) end
    end
end)

test("Remote startOrder scopes NowInsideBaseCampID to target factory camp and unconditionally restores", function()
    local campAGuid = { A = 101, B = 202, C = 303, D = 404 }
    local campBGuid = { A = 505, B = 606, C = 707, D = 808 }
    local zeroGuid = { A = 0, B = 0, C = 0, D = 0 }
    local stationGuid = { A = 909, B = 1, C = 2, D = 3 }
    local parentGuid = { A = 910, B = 1, C = 2, D = 3 }
    local campAHex = game.guid(campAGuid)
    local campBHex = game.guid(campBGuid)
    local stationHex = game.guid(stationGuid)
    local valid = function() return true end

    local savedFind, savedConstruct = StaticFindObject, StaticConstructObject
    local okTest, errTest = xpcall(function()
        local insideComp = {
            IsValid = valid,
            NowInsideBaseCampID = { A = 0, B = 0, C = 0, D = 0 },
            GetInsideBaseCampID = function(self) return self.NowInsideBaseCampID end,
        }
        -- Simulate Palworld's vanilla stock lookup: CalcMaxProductableNum / CanStartProduction
        -- read the player's InsideBaseCampCheckComponent::NowInsideBaseCampID (0 in wild, 1 in Camp B, 10 in Camp A).
        local stockByCampHex = { [campAHex] = 10, [campBHex] = 1 }
        local seenScopeDuringStart = nil
        local throwOnStart = false
        local curRecipe, remain = "None", 0
        local factory = {
            IsValid = valid,
            bDisposed = false,
            GetInstanceId = function() return stationGuid end,
            GetModelInstanceId = function() return parentGuid end,
            GetBaseCampIdBelongTo = function() return campAGuid end,
            GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
            GetCurrentRecipeId = function() return FName(curRecipe) end,
            GetRemainCreateNum = function() return remain end,
            IsTransportToStorage = function() return true end,
        }
        local parentModel = { IsValid = valid }
        local mapManager = {
            IsValid = valid,
            FindConcreteModel = function() return factory end,
            FindModel = function() return parentModel end,
        }
        local mountedChar = nil
        local palUtility = {
            IsValid = valid,
            GetPlayerCharacter = function() return mountedChar end,
        }
        StaticFindObject = function(path)
            if path == "/Script/Pal.PalUIConvertItemModel" then
                return { IsValid = valid }
            elseif path == "/Script/Pal.Default__PalUtility" then
                return palUtility
            end
            return nil
        end
        StaticConstructObject = function()
            local selR, selN = "None", 0
            local settings = {
                IsValid = valid,
                SelectRecipe = function(_, r) selR = r:ToString() end,
                CalcMaxProductableNum = function()
                    local activeHex = game.guid(insideComp:GetInsideBaseCampID())
                    return activeHex and (stockByCampHex[activeHex] or 0) or 0
                end,
                SetProductNumByInput = function(_, n) selN = n end,
                GetRecipeId = function() return FName(selR) end,
                GetProductNum = function() return selN end,
            }
            return {
                IsValid = valid,
                bCanTransportOut = true,
                ProductSettingModel = settings,
                Initialize = function() end,
                CanStartProduction = function()
                    local activeHex = game.guid(insideComp:GetInsideBaseCampID())
                    local avail = activeHex and (stockByCampHex[activeHex] or 0) or 0
                    return avail >= selN and 0 or 4
                end,
                UpdateProductSetting_TransportToStorage = function() end,
                StartProduction = function()
                    seenScopeDuringStart = game.guid(insideComp:GetInsideBaseCampID())
                    if throwOnStart then error("simulated native StartProduction error") end
                    curRecipe, remain = selR, selN
                end,
            }
        end
        game.resetCaches()

        local pc = { IsValid = valid, HasAuthority = function() return true end }
        local station = { id = stationHex, camp = campAHex, idle = true, recipes = { craft = true }, model = factory }
        local recipe = { id = "craft", output = "MachineParts2", count = 1 }

        -- Case 1: Wild (playerCamp == nil, NowInsideBaseCampID == {0,0,0,0}) -> full 9 batches accepted & restored to {0,0,0,0}
        local acceptedWild = nil
        local ctxWild = {
            currentCamp = nil,
            pc = pc,
            pawn = { IsValid = valid, InsideBaseCampCheckComponent = insideComp },
            mapManager = mapManager,
        }
        local okWild = game.startOrder(ctxWild, station, recipe, 9, function(n) acceptedWild = n end, { remoteDispatch = true })
        equal(okWild, true)
        equal(acceptedWild, 9)
        equal(remain, 9)
        equal(seenScopeDuringStart, campAHex)
        equal(insideComp.NowInsideBaseCampID.A, zeroGuid.A)
        equal(insideComp.NowInsideBaseCampID.B, zeroGuid.B)
        equal(insideComp.NowInsideBaseCampID.C, zeroGuid.C)
        equal(insideComp.NowInsideBaseCampID.D, zeroGuid.D)

        -- Case 2: Standing in Camp B (which only has 1 batch!) -> NOT clamped to 1, gets full 9 batches from Camp A & restores Camp B
        curRecipe, remain, seenScopeDuringStart = "None", 0, nil
        insideComp.NowInsideBaseCampID = { A = campBGuid.A, B = campBGuid.B, C = campBGuid.C, D = campBGuid.D }
        local acceptedCampB = nil
        local ctxCampB = {
            currentCamp = campBHex,
            pc = pc,
            pawn = { IsValid = valid, InsideBaseCampCheckComponent = insideComp },
            mapManager = mapManager,
        }
        local okCampB = game.startOrder(ctxCampB, station, recipe, 9, function(n) acceptedCampB = n end, { remoteDispatch = true })
        equal(okCampB, true)
        equal(acceptedCampB, 9)
        equal(remain, 9)
        equal(seenScopeDuringStart, campAHex)
        equal(game.guid(insideComp.NowInsideBaseCampID), campBHex)

        -- Case 3: Mounted player (pawn lacks InsideBaseCampCheckComponent -> falls back to UPalUtility:GetPlayerCharacter)
        curRecipe, remain, seenScopeDuringStart = "None", 0, nil
        insideComp.NowInsideBaseCampID = { A = 0, B = 0, C = 0, D = 0 }
        mountedChar = { IsValid = valid, InsideBaseCampCheckComponent = insideComp }
        local ctxMounted = {
            currentCamp = nil,
            pc = pc,
            pawn = { IsValid = valid },
            mapManager = mapManager,
        }
        local okMounted = game.startOrder(ctxMounted, station, recipe, 5, function() end, { remoteDispatch = true })
        equal(okMounted, true)
        equal(remain, 5)
        equal(seenScopeDuringStart, campAHex)
        equal(insideComp.NowInsideBaseCampID.A, 0)
        equal(insideComp.NowInsideBaseCampID.B, 0)
        equal(insideComp.NowInsideBaseCampID.C, 0)
        equal(insideComp.NowInsideBaseCampID.D, 0)
        mountedChar = nil

        -- Case 4: Error thrown during StartProduction OR beforeRequest STILL restores NowInsideBaseCampID and propagates error
        curRecipe, remain, seenScopeDuringStart = "None", 0, nil
        insideComp.NowInsideBaseCampID = { A = campBGuid.A, B = campBGuid.B, C = campBGuid.C, D = campBGuid.D }
        throwOnStart = true
        local okErr, errMsg = pcall(game.startOrder, ctxCampB, station, recipe, 3, function() end, { remoteDispatch = true })
        throwOnStart = false
        equal(okErr, false)
        assert(tostring(errMsg):find("simulated native StartProduction error", 1, true), "expected propagated error")
        equal(game.guid(insideComp.NowInsideBaseCampID), campBHex)

        local okBeforeErr, beforeErrMsg = pcall(game.startOrder, ctxCampB, station, recipe, 3, function()
            error("simulated saveJournal error")
        end, { remoteDispatch = true })
        equal(okBeforeErr, false)
        assert(tostring(beforeErrMsg):find("simulated saveJournal error", 1, true), "expected propagated beforeRequest error")
        equal(game.guid(insideComp.NowInsideBaseCampID), campBHex)

        -- Case 4b: prepareOrder decline (zero stock in Camp A) STILL restores NowInsideBaseCampID
        stockByCampHex[campAHex] = 0
        local resDecl, _, codeDecl = game.startOrder(ctxCampB, station, recipe, 3, function() end, { remoteDispatch = true })
        stockByCampHex[campAHex] = 10
        equal(resDecl, nil)
        equal(codeDecl, "material")
        equal(game.guid(insideComp.NowInsideBaseCampID), campBHex)

        -- Case 5: Valid pawn with missing or unwritable InsideBaseCampCheckComponent fails closed before beforeRequest
        local persistCalled = 0
        local ctxMissing = {
            currentCamp = campBHex,
            pc = pc,
            pawn = { IsValid = valid },
            mapManager = mapManager,
        }
        local resMiss, _, codeMiss = game.startOrder(ctxMissing, station, recipe, 3, function() persistCalled = persistCalled + 1 end, { remoteDispatch = true })
        equal(resMiss, nil)
        equal(codeMiss, "access")
        equal(persistCalled, 0)

        local readOnlyComp = {
            IsValid = valid,
            NowInsideBaseCampID = { A = campBGuid.A, B = campBGuid.B, C = campBGuid.C, D = campBGuid.D },
            GetInsideBaseCampID = function() return campBGuid end, -- refuses mutation
        }
        local ctxReadOnly = {
            currentCamp = campBHex,
            pc = pc,
            pawn = { IsValid = valid, InsideBaseCampCheckComponent = readOnlyComp },
            mapManager = mapManager,
        }
        local resRO, _, codeRO = game.startOrder(ctxReadOnly, station, recipe, 3, function() persistCalled = persistCalled + 1 end, { remoteDispatch = true })
        equal(resRO, nil)
        equal(codeRO, "access")
        equal(persistCalled, 0)
        equal(game.guid(readOnlyComp.NowInsideBaseCampID), campBHex)
    end, debug.traceback)
    StaticFindObject, StaticConstructObject = savedFind, savedConstruct
    game.resetCaches()
    if not okTest then error(errTest, 0) end
end)

test("Needed-station manual output (canTransportOut=false) auto-collects on active goal, protects idle stations, and surfaces delivery_stall when chests full", function()
    -- Part A: Planner & goalMod surface delivery_stall (NOT hidden healthy delivery) when blocked or canTransportOut=false
    local state = chain()
    state.stock[ingot], state.campById.c.stock[ingot] = 20, 20
    local bench = state.stations[2]
    bench.idle = false
    bench.outputItem, bench.outputCount = product, 3
    bench.queueCount = 0
    bench.canTransportOut = false
    local action, why = planner.next(state, { [product] = 10 }, nil, "c")
    equal(action, nil)
    equal(why.code, "delivery_stall")
    -- With explicit collectBlockedReason (e.g., full chests), surfaces clear reason & goalMod flags exception
    bench.collectBlockedReason = "据点无可用仓库格"
    local goalList = { { id = "*:" .. product, campId = "*", itemId = product, target = 10, enabled = true, hysteresisPct = 10 } }
    local runtime = { met = {}, failures = {}, goalDiagnostics = {}, stallDiagnostics = {}, lastExceptions = {} }
    local act2, why2 = planner.nextForGoals(state, goalList, nil, "c", { runtime = runtime, goalDiagnostics = runtime.goalDiagnostics })
    equal(act2, nil)
    equal(why2.code, "delivery_stall")
    assert(why2.message:find("据点无可用仓库格", 1, true), "expected full-chest reason in delivery_stall")
    local goalMod = require("industrial_goal")
    local evalRes = goalMod.evaluate(state, goalList, runtime, { automation = true })
    assert(evalRes.rows[1] and evalRes.rows[1].exception, "delivery_stall must surface as visible exception, not hidden healthy delivery")
    equal(evalRes.rows[1].exception.code, "delivery_stall")
    equal(evalRes.rows[1].state, "blocked")

    -- Part A2 (P1-1): Same-item manual output covering remaining shortage (outputCount >= target - current) + tracked MOD order full-chest
    local sameState = chain()
    sameState.stock[product] = 5
    sameState.campById.c.stock[product] = 5
    local sameBench = sameState.stations[2]
    sameBench.idle = false
    sameBench.outputItem, sameBench.outputCount = product, 6 -- 5 + 6 >= target 10 -> needed <= 0
    sameBench.queueCount = 0
    sameBench.canTransportOut = false
    sameBench.collectBlockedReason = "据点无可用仓库格"
    sameState.buffered = sameState.buffered or {}
    sameState.buffered[product] = 6
    sameState.pending[product] = 6
    local rtSame = { met = {}, failures = {}, goalDiagnostics = {}, stallDiagnostics = {}, lastExceptions = {} }
    local actSame, whySame = planner.nextForGoals(sameState, goalList, nil, "c", { runtime = rtSame, goalDiagnostics = rtSame.goalDiagnostics })
    equal(actSame, nil)
    equal(whySame.code, "delivery_stall")
    assert(rtSame.goalDiagnostics["*:" .. product] and rtSame.goalDiagnostics["*:" .. product].code == "delivery_stall",
        "same-item stalled output must populate goalDiagnostics with delivery_stall")
    local evalSame = goalMod.evaluate(sameState, goalList, rtSame, { automation = true })
    assert(evalSame.rows[1] and evalSame.rows[1].exception and evalSame.rows[1].exception.code == "delivery_stall",
        "same-item stalled output must surface visible exception")
    local _, whyLegacy = planner.next(sameState, { [product] = 10 }, nil, "c")
    equal(whyLegacy.code, "delivery_stall")
    -- Tracked MOD order hitting full chests surfaces delivery_stall immediately via orderStatus
    sameBench.canTransportOut = true
    sameState.awaiting[product] = sameBench.id
    sameState.stationIds[sameBench.id] = sameBench
    local _, whyTracked = planner.nextForGoals(sameState, goalList, nil, "c", { runtime = { met = {}, failures = {}, goalDiagnostics = {} } })
    equal(whyTracked.code, "delivery_stall")
    assert(whyTracked.message:find("据点无可用仓库格", 1, true), "tracked order full-chest must surface delivery_stall")

    -- Part B: Main harness — idle station with canTransportOut=false stays untouched when NO goal needs it,
    --         surfaces delivery_stall when chests full & recovers on retryException, and auto-collects when goal needs it!
    local hFull = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 20 } } }, -- no empty slot and no Nail slot -> full for Nail!
        stationCamp = 1,
        fixedTime = 1700050100,
    })
    local okFull, errFull = xpcall(function()
        local alphaHex = hFull.world.camps[1].hex
        local st = hFull.world.stations[1]
        local valid = function() return true end
        local asName = function(s) return { ToString = function() return s end } end
        local prodSlot = {
            IsValid = valid, StackCount = 4,
            ItemId = { StaticId = asName("Nail") },
            GetSlotId = mockStationSlotId("slot_full_nail"),
        }
        st.GetProductSlot = function() return prodSlot end
        st.IsTransportToStorage = function() return false end
        local moves = 0
        hFull.controls.moveRequest = function(_, _, _, moveList)
            moves = moves + 1
            prodSlot.StackCount = prodSlot.StackCount - moveList[1].Num
            hFull.world.stockByCamp[alphaHex].Nail = (hFull.world.stockByCamp[alphaHex].Nail or 0) + moveList[1].Num
        end
        hFull.pressKey("F10")
        hFull.runAllDelays()
        submitMainBatch(hFull, "金属锭")
        -- Chests had no slot for Nail -> collect blocked, visible exception chip with full-chest reason, order did not start
        equal(moves, 0)
        equal(prodSlot.StackCount, 4)
        equal(st._remain, 0)
        assert(hFull.hasActiveText("据点无可用仓库格"), "expected visible full-chest delivery_stall text on panel")
        -- Now free a slot for Nail (add Nail=1 stack), click exception chip, and click Re-plan & Retry -> clears stationCollectBlocked, collects & starts!
        hFull.world.stockByCamp[alphaHex].Nail = 1
        hFull.advanceClock(2)
        hFull.clickButtonByText("据点无可用仓库格")
        hFull.runAllDelays()
        hFull.clickButtonByText("重试")
        hFull.runAllDelays()
        equal(moves, 1)
        equal(prodSlot.StackCount, 0)
        equal(hFull.world.stockByCamp[alphaHex].Nail, 5)
        equal(st._currentRecipe, "refine_ingot")
        equal(st._remain, 2)
    end, debug.traceback)
    hFull.cleanup()
    if not okFull then error("full-chest recovery: " .. errFull, 0) end

    -- Part C (P1-2): Goal met between ticks does NOT trigger stale goalDiagnostics collection;
    --                plentiful prerequisite stock does NOT sweep unrelated prerequisite station!
    local hScope = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 20, Ingot = 20, Nail = 1 } } },
        stationCamp = 1,
        fixedTime = 1700050200,
    })
    local okScope, errScope = xpcall(function()
        local alphaHex = hScope.world.camps[1].hex
        local valid = function() return true end
        local asName = function(s) return { ToString = function() return s end } end
        -- Station 1 crafts ONLY refine_ingot (prerequisite), holds unrelated manual Ore x4 with canTransportOut=false
        local furnaceSlot = {
            IsValid = valid, StackCount = 4,
            ItemId = { StaticId = asName("Ore") },
            GetSlotId = mockStationSlotId("slot_furnace_ore"),
        }
        hScope.world.stations[1].RecipeIds = { asName("refine_ingot") }
        hScope.world.stations[1].GetProductSlot = function() return furnaceSlot end
        hScope.world.stations[1].IsTransportToStorage = function() return false end
        -- Station 2 crafts ONLY craft_nail (direct goal station), idle
        local st2Guid = { A = 302, B = 0, C = 0, D = 0 }
        local st2 = {
            _valid = true, _idA = 302, _campGuid = hScope.world.camps[1].guid,
            _currentRecipe = "None", _remain = 0,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return st2Guid end,
            GetModelInstanceId = function() return st2Guid end,
            RecipeIds = { asName("craft_nail") },
            GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
            GetRemainCreateNum = function(self) return self._remain end,
            GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
            IsTransportToStorage = function() return true end,
        }
        hScope.world.stations[2] = st2
        local furnaceMoves = 0
        hScope.controls.moveRequest = function(_, _, _, moveList)
            if moveList[1].SlotId == "slot_furnace_ore" then
                furnaceMoves = furnaceMoves + 1
                furnaceSlot.StackCount = furnaceSlot.StackCount - moveList[1].Num
                hScope.world.stockByCamp[alphaHex].Ore = (hScope.world.stockByCamp[alphaHex].Ore or 0) + moveList[1].Num
            end
        end
        hScope.pressKey("F10")
        hScope.runAllDelays()
        -- Ingot stock is plentiful (20 >= 1), so ordering Nail x2 must NOT sweep the Furnace's manual output!
        submitMainBatch(hScope, "钉子")
        equal(furnaceMoves, 0)
        equal(furnaceSlot.StackCount, 4)
        equal(st2._currentRecipe, "craft_nail")
        equal(st2._remain, 1)
    end, debug.traceback)
    hScope.cleanup()
    if not okScope then error("plentiful-prereq isolation: " .. errScope, 0) end

    local h = newMainHarness({
        camps = {
            { name = "Alpha", stock = { Ore = 20, Nail = 1 } },
        },
        stationCamp = 1,
        fixedTime = 1700050000,
    })
    local okRun, errRun = xpcall(function()
        local alphaHex = h.world.camps[1].hex
        local st = h.world.stations[1]
        local valid = function() return true end
        local asName = function(s) return { ToString = function() return s end } end
        local prodSlot = {
            IsValid = valid,
            StackCount = 4,
            ItemId = { StaticId = asName("Nail") },
            GetSlotId = mockStationSlotId("slot_st1_manual_nail"),
        }
        st.GetProductSlot = function() return prodSlot end
        st.IsTransportToStorage = function() return false end

        local collectMoves = 0
        h.controls.moveRequest = function(_, _, _, moveList)
            local num = moveList[1].Num
            collectMoves = collectMoves + 1
            prodSlot.StackCount = prodSlot.StackCount - num
            h.world.stockByCamp[alphaHex].Nail = (h.world.stockByCamp[alphaHex].Nail or 0) + num
        end

        -- 1. Open panel and run tick with NO active goal needing this station -> manual output stays untouched!
        h.pressKey("F10")
        h.runAllDelays()
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(collectMoves, 0)
        equal(prodSlot.StackCount, 4)

        -- 2. Add an active goal (Ingot x2) needing this station ->
        --    collectReadyOutputs safely clears the manual Nail x4 into Alpha's chest and starts Ingot x2 on the same tick!
        submitMainBatch(h, "金属锭")
        equal(collectMoves, 1)
        equal(prodSlot.StackCount, 0)
        equal(h.world.stockByCamp[alphaHex].Nail, 5)
        equal(st._currentRecipe, "refine_ingot")
        equal(st._remain, 2)
    end, debug.traceback)
    h.cleanup()
    if not okRun then error(errRun, 0) end
end)

-- =========================================================================
-- P1 Wave 3 Regression Suite (P1.1 - P1.4 + Hitch Smoothing)
-- =========================================================================

test("P1.1 Sustained goal semantics: isSustained, batch <-> maintain switching via upsert(batchCount=false), and 5-col vs 8-col TSV round-trip", function()
    local goalMod = require("industrial_goal")
    local list = {}

    -- isSustained basic checks
    equal(goalMod.isSustained({ target = 50 }), true)
    equal(goalMod.isSustained({ target = 50, baseStock = 10, batchCount = 40 }), false)
    equal(goalMod.isSustained(nil), false)
    equal(goalMod.isSustained("bad"), false)

    -- Create batch goal -> switch to maintain -> switch back to batch
    local ok1, gBatch = goalMod.upsert(list, "*", "Ingot", 100, {
        baseStock = 20, batchCount = 80, completed = false, hysteresisPct = 10,
    })
    assert(ok1)
    equal(goalMod.isSustained(gBatch), false)
    equal(gBatch.target, 100)
    equal(gBatch.baseStock, 20)
    equal(gBatch.batchCount, 80)

    local snap = {
        camps = { { id = "c1", stock = { Ingot = 35, Ore = 10, Wood = 5 } } },
        campById = { c1 = { id = "c1", stock = { Ingot = 35, Ore = 10, Wood = 5 } } },
        stock = { Ingot = 35, Ore = 10, Wood = 5 },
        stations = { { camp = "c1", queueItem = "Ingot", queueCount = 10, outputCount = 0 } },
        pending = { Ingot = 10 },
        queued = { Ingot = 10 }, buffered = {}, inTransit = {}, awaiting = {},
    }
    local rt = goalMod.newRuntimeState()
    local evBatch = goalMod.evaluate(snap, list, rt)
    equal(evBatch.rows[1].mode, "batch")
    equal(evBatch.rows[1].netNeed, 55) -- 100 - 35 - 10

    -- Switch batch -> maintain via batchCount = false
    local ok2, gMaint = goalMod.upsert(list, "*", "Ingot", 50, {
        batchCount = false, hysteresisPct = 15, enabled = true,
    })
    assert(ok2)
    equal(goalMod.isSustained(gMaint), true)
    equal(gMaint.target, 50)
    equal(gMaint.baseStock, nil)
    equal(gMaint.batchCount, nil)
    equal(gMaint.completed, nil)
    equal(gMaint.hysteresisPct, 15)

    local evMaint = goalMod.evaluate(snap, list, goalMod.newRuntimeState())
    equal(evMaint.rows[1].mode, "maintain")
    equal(evMaint.rows[1].netNeed, 5) -- 50 - 35 - 10

    -- Switch maintain -> batch again
    local ok3, gBatch2 = goalMod.upsert(list, "*", "Ingot", 80, {
        baseStock = 35, batchCount = 45, completed = false,
    })
    assert(ok3)
    equal(goalMod.isSustained(gBatch2), false)
    equal(gBatch2.batchCount, 45)
    equal(gBatch2.baseStock, 35)

    -- Add a sustained goal (5-col) + prioritized sustained goal (5-col + p1) alongside batch goal (8-col)
    assert(goalMod.upsert(list, "*", "Ore", 60, { batchCount = false, hysteresisPct = 10 }))
    assert(goalMod.upsert(list, "*", "Wood", 40, { batchCount = false, hysteresisPct = 5, priority = 1 }))

    local path = temporaryPath()
    assert(goalMod.write(path, list, journal.replace))

    -- Verify raw TSV columns: 8-col for batch Ingot, 5-col for sustained Ore, 5-col + p1 for sustained Wood
    local f = assert(io.open(path, "rb"))
    local rawLines = {}
    for line in f:lines() do rawLines[#rawLines + 1] = line end
    f:close()
    equal(#rawLines, 4) -- header + 3 goals
    local function colCount(s)
        local n = 1
        for _ in s:gmatch("\t") do n = n + 1 end
        return n
    end
    local seenCols = {}
    for i = 2, #rawLines do
        local item = rawLines[i]:match("^[^\t]+\t([^\t]+)\t")
        seenCols[item] = colCount(rawLines[i])
    end
    equal(seenCols.Ingot, 8)
    equal(seenCols.Ore, 5)
    equal(seenCols.Wood, 6) -- 5 base columns + p1 suffix

    -- Round-trip read back
    local reloaded, readErr = goalMod.read(path)
    equal(readErr, nil)
    equal(#reloaded, 3)
    local byItem = {}
    for _, g in ipairs(reloaded) do byItem[g.itemId] = g end
    equal(goalMod.isSustained(byItem.Ingot), false)
    equal(byItem.Ingot.baseStock, 35)
    equal(byItem.Ingot.batchCount, 45)
    equal(byItem.Ingot.completed, false)
    equal(goalMod.isSustained(byItem.Ore), true)
    equal(byItem.Ore.target, 60)
    equal(byItem.Ore.batchCount, nil)
    equal(byItem.Ore.hysteresisPct, 10)
    equal(goalMod.isSustained(byItem.Wood), true)
    equal(byItem.Wood.priority, 1)
    equal(byItem.Wood.target, 40)

    os.remove(path)
    os.remove(path .. ".previous")
end)

test("P1.1 Anti-overproduction: planner.clampBatches on recipe.count > 1 and concurrent pending covering target queue diagnostic", function()
    -- Unit tests on planner.clampBatches
    equal(planner.clampBatches(0, 2, 10, { sustained = true }), 0)
    equal(planner.clampBatches(5, 2, 10, { sustained = true }), 2) -- floor(5/2)=2 (4 units, avoids overshooting to 6)
    equal(planner.clampBatches(5, 2, 10, { sustained = false }), 3) -- ceil(5/2)=3 for one-shot batch
    equal(planner.clampBatches(5, 2, 10, nil), 3)
    equal(planner.clampBatches(1, 2, 10, { sustained = true }), 1) -- floor=0 without resumeThreshold allows 1 batch
    -- Multi-output sustained follow-up overshoot guard: floor=0 and current+pending > resumeThreshold -> 0 batches!
    equal(planner.clampBatches(1, 2, 10, { sustained = true, current = 99, pending = 0, resumeThreshold = 90 }), 0)
    -- Hysteresis resumeThreshold guard: don't clamp if floor leaves us at/below resumeThreshold
    equal(planner.clampBatches(5, 2, 10, { sustained = true, current = 95, pending = 0, resumeThreshold = 99 }), 3)
    equal(planner.clampBatches(5, 2, 10, { sustained = true, current = 95, pending = 0, resumeThreshold = 98 }), 2)
    -- Respects batchCap
    equal(planner.clampBatches(20, 2, 4, { sustained = true }), 4)

    -- End-to-end planner.nextForGoals anti-overproduction
    local function mkSnap(nailStock, nailQueued)
        local c = { id = "a", stock = { Ingot = 50, Nail = nailStock } }
        local stations = {
            { id = "bench1", camp = "a", recipes = { craft_nail = true }, idle = true, outputCount = 0, workSuitability = 5 },
        }
        if nailQueued and nailQueued > 0 then
            stations[2] = {
                id = "bench2", camp = "a", recipes = { craft_nail = true }, idle = false,
                queueItem = "Nail", queueCount = nailQueued, outputCount = 0, workSuitability = 5,
            }
        end
        return {
            camps = { c }, campById = { a = c },
            stock = { Ingot = 50, Nail = nailStock },
            storage = {},
            stations = stations,
            stationIds = { bench1 = stations[1], bench2 = stations[2] },
            recipes = {
                craft_nail = { id = "craft_nail", output = "Nail", count = 2, materials = { Ingot = 1 } },
            },
            pending = { Nail = nailQueued or 0 },
            queued = { Nail = nailQueued or 0 }, buffered = {}, inTransit = {},
            awaiting = {}, unknownPending = {},
        }
    end

    -- Sustained goal: target=100, hyst=10 (resumeThreshold=90), current=95, needed=5, count=2 -> clamps to 2 batches!
    local sustainedGoal = {
        { id = "*:Nail", campId = "*", itemId = "Nail", target = 100, enabled = true, hysteresisPct = 10 },
    }
    local rt = require("industrial_goal").newRuntimeState()
    local actSust = assert(planner.nextForGoals(mkSnap(95, 0), sustainedGoal, nil, nil, { runtime = rt, maxBatch = 20 }))
    equal(actSust.kind, "produce")
    equal(actSust.batches, 2)

    -- Sustained goal at 99/100 (needed=1 < recipe.count=2, 99 > resumeThreshold=90): must NOT overshoot to 101; marks met!
    local rtFollow = require("industrial_goal").newRuntimeState()
    local actFollow = planner.nextForGoals(mkSnap(99, 0), sustainedGoal, nil, nil, { runtime = rtFollow, maxBatch = 20 })
    equal(actFollow, nil)
    equal(rtFollow.met["*:Nail"], true)

    -- Edge case: current=89 (<= resumeThreshold=90) with in-flight pending=10 -> needed=1 (< count=2), current+pending=99 > 90:
    -- clampBatches returns 0 (avoids overshoot), AND runtime.met MUST NOT flip prematurely while pending hasn't landed!
    local rtPending = require("industrial_goal").newRuntimeState()
    local actPendCov = planner.nextForGoals(mkSnap(89, 10), sustainedGoal, nil, nil, { runtime = rtPending, maxBatch = 20 })
    equal(actPendCov, nil)
    equal(rtPending.met["*:Nail"], nil)

    -- Same deficit as one-shot batch: ceil(5/2) = 3 batches
    local batchGoal = {
        { id = "*:Nail", campId = "*", itemId = "Nail", target = 100, enabled = true, hysteresisPct = 10, baseStock = 0, batchCount = 100, completed = false },
    }
    local actBatch = assert(planner.nextForGoals(mkSnap(95, 0), batchGoal, nil, nil, { runtime = rt, maxBatch = 20 }))
    equal(actBatch.kind, "produce")
    equal(actBatch.batches, 3)

    -- Concurrent pending covering target (current=60, pending=40, target=100) -> nil action + anti-overproduction queue diagnostic
    local diags = {}
    local actCovered, whyCovered = planner.nextForGoals(mkSnap(60, 40), sustainedGoal, nil, nil, {
        runtime = rt, maxBatch = 20, goalDiagnostics = diags,
    })
    equal(actCovered, nil)
    assert(whyCovered ~= nil, "expected anti-overproduction queue diagnostic")
    equal(whyCovered.code, "queue")
    equal(whyCovered.phase, "queue")
    assert(whyCovered.message:find("防超产", 1, true), "expected anti-overproduction message, got: " .. tostring(whyCovered.message))
    assert(diags["*:Nail"] ~= nil and diags["*:Nail"].code == "queue", "expected goalDiagnostics anti-overproduction entry")
end)

test("P1.1 Main harness: goalToggleMode button, sustained goal submission (target=qty), Row 1 + Goal Row zero-overlap, [维持]/[Keep] badge & 0 steady-state rebuilds (zh-CN & en-US)", function()
    local goalMod = require("industrial_goal")
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ingot = 30, Ore = 50 } } },
        fixedTime = 1700100000,
    })
    local ok, err = xpcall(function()
        local function rectsOverlap(a, b)
            return a.x < (b.x + b.w) and (a.x + a.w) > b.x
                and a.y < (b.y + b.h) and (a.y + a.h) > b.y
        end

        h.pressKey("F10")
        h.runAllDelays()
        equal(h.panel.isOpen(), true)

        -- Initially in batch mode ("单次制造")
        equal(h.hasActiveText("单次制造"), true)
        equal(h.hasActiveText("本次生产"), true)

        -- Click goalToggleMode button -> switches to maintain mode ("维持库存")
        h.clickButtonByText("单次制造")
        h.runAllDelays()
        equal(h.hasActiveText("维持库存"), true)
        equal(h.hasActiveText("目标库存"), true)

        -- Verify findTargetBox() resolves at x=694 and submit sustained goal target=50 (stock is 30; must NOT become 80!)
        h.setSearchInput("金属锭")
        h.clickButtonByText("搜索")
        h.runAllDelays()
        h.setTargetInput("50")
        h.clickButtonByText("设定并执行")
        h.runAllDelays()

        local persisted = assert(goalMod.read(h.goalsPath))
        equal(#persisted, 1)
        equal(persisted[1].itemId, "Ingot")
        equal(persisted[1].target, 50) -- NOT baseStock(30) + 50 = 80!
        equal(persisted[1].batchCount, nil)
        equal(persisted[1].baseStock, nil)
        equal(goalMod.isSustained(persisted[1]), true)

        -- Verify [维持] badge rendered in zh-CN
        equal(h.hasActiveText("维持"), true)

        -- Verify Row 1 zero-overlap among interactive controls + qty label
        local function verifyRow1AndGoalRowNoOverlap(tag)
            local row1Controls = {}
            local goalRowEls = {}
            for _, s in ipairs(h.ph.activeWidgets()) do
                local cls = s._widget._cls
                if s.y >= 96 and s.y <= 140 then
                    if cls:find("EditableTextBox", 1, true) or cls:find("Button", 1, true)
                        or (cls:find("TextBlock", 1, true) and s.x == 604) then
                        row1Controls[#row1Controls + 1] = s
                    end
                elseif s.y >= 260 and s.y <= 360 then
                    if cls:find("Button", 1, true) or (cls:find("TextBlock", 1, true) and s.x >= 64 and s.x < 900) then
                        goalRowEls[#goalRowEls + 1] = s
                    end
                end
            end
            assert(#row1Controls >= 7, tag .. ": expected >= 7 Row 1 controls, got " .. tostring(#row1Controls))
            for i = 1, #row1Controls do
                for j = i + 1, #row1Controls do
                    assert(not rectsOverlap(row1Controls[i], row1Controls[j]),
                        ("%s: Row 1 overlap between (%d,%d,%d,%d) and (%d,%d,%d,%d)"):format(
                            tag, row1Controls[i].x, row1Controls[i].y, row1Controls[i].w, row1Controls[i].h,
                            row1Controls[j].x, row1Controls[j].y, row1Controls[j].w, row1Controls[j].h))
                end
            end
            assert(#goalRowEls >= 4, tag .. ": expected >= 4 Goal Row elements, got " .. tostring(#goalRowEls))
            for i = 1, #goalRowEls do
                for j = i + 1, #goalRowEls do
                    -- Skip text centered inside its own button
                    local a, b = goalRowEls[i], goalRowEls[j]
                    local aBtn = a._widget._cls:find("Button", 1, true) ~= nil
                    local bBtn = b._widget._cls:find("Button", 1, true) ~= nil
                    if aBtn == bBtn then
                        assert(not rectsOverlap(a, b),
                            ("%s: Goal Row overlap between (%d,%d,%d,%d) and (%d,%d,%d,%d)"):format(
                                tag, a.x, a.y, a.w, a.h, b.x, b.y, b.w, b.h))
                    end
                end
            end
        end

        verifyRow1AndGoalRowNoOverlap("zh-CN")

        -- Steady-state redraw in zh-CN: 0 ClearChildren, 0 widget rebuilds
        h.ph.resetCounts()
        h.clickButtonByText("维持库存") -- toggle back to batch
        h.clickButtonByText("单次制造") -- toggle back to maintain (steady pool!)
        equal(h.ph.counts.clearChildren, 0)
        equal(h.ph.counts.staticConstruct, 0)

        -- Switch to en-US and verify "Maintain" mode button, "Keep" badge, zero-overlap & 0 steady-state rebuilds
        h.clickButtonByText("EN")
        h.runAllDelays()
        equal(h.hasActiveText("Maintain"), true)
        equal(h.hasActiveText("Keep"), true)
        verifyRow1AndGoalRowNoOverlap("en-US")

        h.ph.resetCounts()
        h.clickButtonByText("Maintain")
        h.clickButtonByText("One-shot")
        equal(h.ph.counts.clearChildren, 0)
        equal(h.ph.counts.staticConstruct, 0)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("P1.2 workforce.inferCampRoles: facilities-only, facilities + live suitability power, deterministic tie-breaking, disabled-facility exclusion, and cfg.campRoles override precedence", function()
    local snap = {
        camps = {
            { id = "camp_smelt" },
            { id = "camp_mfg" },
            { id = "camp_mine" },
            { id = "camp_farm" },
            { id = "camp_tie" },
            { id = "camp_empty" },
        },
        disabledStations = { st_disabled = true },
        stations = {
            { id = "s1", camp = "camp_smelt", workSuitability = 1 },
            { id = "s2", camp = "camp_smelt", workSuitability = 1 },
            { id = "m1", camp = "camp_mfg", workSuitability = 5 },
            { id = "m2", camp = "camp_mfg", workSuitability = 10 },
            { id = "t1", camp = "camp_tie", workSuitability = 1 },
            { id = "t2", camp = "camp_tie", workSuitability = 5 },
            -- Disabled facilities must be excluded
            { id = "st_disabled", camp = "camp_empty", workSuitability = 1 },
            { id = "st_off", camp = "camp_empty", workSuitability = 5, disabled = true },
            { id = "st_unwork", camp = "camp_empty", workSuitability = 1, isWorkable = false },
        },
        gatherers = {
            { id = "g1", camp = "camp_mine", kind = "gatherer", workSuitability = 8 },
            { id = "g2", camp = "camp_mine", kind = "gatherer", workSuitability = 7 },
            { id = "gf1", camp = "camp_farm", kind = "farm", workSuitability = 3 },
        },
        farms = {
            { id = "gf1", camp = "camp_farm" }, -- duplicate id must not double-count
        },
        ranches = {
            { id = "r1", camp = "camp_farm" },
        },
    }

    -- 1. Facilities only (nil workforce)
    local roles1, details1 = workforce.inferCampRoles(snap, nil, nil)
    equal(roles1.camp_smelt, "smelting")
    equal(roles1.camp_mfg, "manufacturing")
    equal(roles1.camp_mine, "mining")
    equal(roles1.camp_farm, "farming")
    equal(roles1.camp_tie, "general") -- 300 smelting vs 300 manufacturing fails 1.15x margin
    equal(roles1.camp_empty, "general") -- disabled stations ignored -> score 0
    equal(details1.camp_farm.scores.farming, 600) -- 300 farm (deduped) + 300 ranch

    -- 2. Facilities + live suitability power tips camp_tie into smelting
    local wf = {
        readable = true,
        camps = {
            camp_tie = {
                { instKey = "ignis1", suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 150 } },
                { instKey = "ignis2", suitabilities = { [1] = 3 }, craftSpeeds = { [1] = 100 } },
            },
        },
    }
    local roles2, details2 = workforce.inferCampRoles(snap, wf, nil)
    equal(roles2.camp_tie, "smelting")
    assert(details2.camp_tie.scores.smelting >= details2.camp_tie.scores.manufacturing * 1.15)

    -- 3. Determinism across repeated runs
    local roles2b = workforce.inferCampRoles(snap, wf, nil)
    for k, v in pairs(roles2) do
        equal(roles2b[k], v)
    end

    -- 4. Explicit cfg.campRoles override precedence (non-"general" overrides; "general"/invalid falls back to inferred)
    --    and disabledStationsArg parameter exclusion
    local roles3, details3 = workforce.inferCampRoles(snap, wf, {
        camp_smelt = "manufacturing",
        camp_empty = "mining",
        camp_mfg = "general",
        camp_mine = "bogus_role",
    }, { m1 = true, m2 = true })
    equal(roles3.camp_smelt, "manufacturing")
    equal(details3.camp_smelt.source, "explicit")
    equal(roles3.camp_empty, "mining")
    equal(details3.camp_empty.source, "explicit")
    equal(roles3.camp_mfg, "general") -- m1 & m2 disabled via disabledStationsArg -> falls back to general!
    equal(details3.camp_mfg.source, "inferred")
    equal(roles3.camp_mine, "mining")
    equal(details3.camp_mine.source, "inferred")
end)

test("P1.2 Planner camp specialization preference (smelting vs manufacturing) & cross-camp transfer routing to role-matched camp", function()
    -- Both camp_smelt (smelting) and camp_mfg (manufacturing) have identical stations & local stock
    local cSmelt = { id = "camp_smelt", stock = { Ore = 20, Ingot = 20 } }
    local cMfg = { id = "camp_mfg", stock = { Ore = 20, Ingot = 20 } }
    local snap = {
        camps = { cSmelt, cMfg },
        campById = { camp_smelt = cSmelt, camp_mfg = cMfg },
        stock = { Ore = 40, Ingot = 40 },
        storage = {},
        stations = {
            { id = "oven_mfg", camp = "camp_mfg", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 },
            { id = "oven_smelt", camp = "camp_smelt", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 },
            { id = "bench_smelt", camp = "camp_smelt", recipes = { craft_nail = true }, idle = true, outputCount = 0, workSuitability = 5 },
            { id = "bench_mfg", camp = "camp_mfg", recipes = { craft_nail = true }, idle = true, outputCount = 0, workSuitability = 5 },
            { id = "med_smelt", camp = "camp_smelt", recipes = { craft_med = true }, idle = true, outputCount = 0, workSuitability = 10 },
            { id = "med_mfg", camp = "camp_mfg", recipes = { craft_med = true }, idle = true, outputCount = 0, workSuitability = 10 },
        },
        recipes = {
            refine = { id = "refine", output = "Ingot", count = 1, materials = { Ore = 2 } },
            craft_nail = { id = "craft_nail", output = "Nail", count = 2, materials = { Ingot = 1 } },
            craft_med = { id = "craft_med", output = "Medicine", count = 1, materials = { Ingot = 1 } },
        },
        awaiting = {}, unknownPending = {}, stationIds = {},
    }
    local opts = { campRoles = { camp_smelt = "smelting", camp_mfg = "manufacturing" }, maxBatch = 10 }

    -- Global Ingot goal (suit=1) prefers smelting camp even though oven_mfg appears earlier
    local actSmelt = assert(planner.nextForGoals(snap, {
        { id = "*:Ingot", campId = "*", itemId = "Ingot", target = 45, enabled = true },
    }, nil, nil, opts))
    equal(actSmelt.kind, "produce")
    equal(actSmelt.station.camp, "camp_smelt")

    -- Global Nail goal (suit=5) prefers manufacturing camp even though bench_smelt appears earlier
    local actMfg = assert(planner.nextForGoals(snap, {
        { id = "*:Nail", campId = "*", itemId = "Nail", target = 4, enabled = true },
    }, nil, nil, opts))
    equal(actMfg.kind, "produce")
    equal(actMfg.station.camp, "camp_mfg")

    -- Global Medicine goal (suit=10) aligns with manufacturing camp
    local actMed = assert(planner.nextForGoals(snap, {
        { id = "*:Medicine", campId = "*", itemId = "Medicine", target = 2, enabled = true },
    }, nil, nil, opts))
    equal(actMed.kind, "produce")
    equal(actMed.station.camp, "camp_mfg")

    -- Cross-camp transfer routing: Ore is only at camp_mine; both camp_mfg and camp_smelt have idle furnaces.
    -- Planner must transfer Ore from camp_mine -> camp_smelt (role-matched smelting camp)!
    local cMine = { id = "camp_mine", stock = { Ore = 20 }, storage = { Ore = 20 } }
    local cSmeltEmpty = { id = "camp_smelt", stock = { Ore = 0 }, storage = {} }
    local cMfgEmpty = { id = "camp_mfg", stock = { Ore = 0 }, storage = {} }
    local xferSnap = {
        camps = { cMine, cMfgEmpty, cSmeltEmpty },
        campById = { camp_mine = cMine, camp_mfg = cMfgEmpty, camp_smelt = cSmeltEmpty },
        stock = { Ore = 20 },
        storage = { Ore = { { camp = "camp_mine", count = 20 } } },
        stations = {
            { id = "oven_mfg", camp = "camp_mfg", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 },
            { id = "oven_smelt", camp = "camp_smelt", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 },
        },
        recipes = {
            refine = { id = "refine", output = "Ingot", count = 1, materials = { Ore = 2 } },
        },
        awaiting = {}, unknownPending = {}, stationIds = {},
    }
    local actXfer = assert(planner.nextForGoals(xferSnap, {
        { id = "*:Ingot", campId = "*", itemId = "Ingot", target = 5, enabled = true },
    }, nil, nil, { campRoles = { camp_mine = "mining", camp_mfg = "manufacturing", camp_smelt = "smelting" }, maxBatch = 10 }))
    equal(actXfer.kind, "transfer")
    equal(actXfer.source, "camp_mine")
    equal(actXfer.destination, "camp_smelt")
    equal(actXfer.item, "Ore")
end)

test("P1.3 dashboard.addSelfHealEvent 30-entry ring buffer cap & dashboard.recentSelfHealSummary filtering (zh-CN & en-US)", function()
    local logList = {}
    for i = 1, 35 do
        dashboard.addSelfHealEvent(logList, {
            at = 1000 + i,
            kind = (i % 2 == 0) and "stall_redispatch" or "chest_probe",
            camp = (i % 3 == 0) and "c2" or "c1",
            station = "st" .. tostring(i % 4),
            item = (i % 5 == 0) and "Ingot" or "Ore",
            pal = (i % 2 == 0) and ("Pal" .. i) or nil,
            outcome = (i == 30) and "escalated" or "recovered",
            detail = (i == 35) and "chest_space_available" or ((i == 30) and "max_stall_retries_reached" or ("ev" .. i)),
        })
    end
    equal(#logList, 30)
    equal(logList[1].at, 1006) -- oldest 5 evicted
    equal(logList[30].at, 1035)

    -- Filtering by item + camp + maxItems (newest-first) + localized kind/outcome/detail
    local zhSum = dashboard.recentSelfHealSummary(logList, { item = "Ingot", camp = "c1" }, 2, "zh-CN")
    assert(type(zhSum) == "string" and zhSum ~= "", "expected zh-CN self-heal summary")
    assert(zhSum:find("成品回收", 1, true), "expected localized kind in zh-CN: " .. zhSum)
    assert(zhSum:find("箱格恢复并完成入箱", 1, true), "expected localized detail in zh-CN: " .. zhSum)
    assert(zhSum:find("成功", 1, true), "expected localized outcome in zh-CN: " .. zhSum)

    local enSum = dashboard.recentSelfHealSummary(logList, { item = "Ingot", camp = "c1" }, 1, "en-US")
    assert(type(enSum) == "string" and enSum:find("Output collect", 1, true), "expected localized kind in en-US: " .. tostring(enSum))
    assert(enSum:find("chest space recovered", 1, true), "expected localized detail in en-US: " .. tostring(enSum))
    assert(enSum:find("ok", 1, true), "expected 'ok' outcome in en-US: " .. tostring(enSum))

    -- Escalated outcome localization (event #30 is at c2)
    local escZh = dashboard.recentSelfHealSummary(logList, { item = "Ingot", camp = "c2" }, 1, "zh-CN")
    assert(escZh and escZh:find("已升级人工", 1, true) and escZh:find("卡单重派", 1, true), "expected escalated zh: " .. tostring(escZh))
    local escEn = dashboard.recentSelfHealSummary(logList, { item = "Ingot", camp = "c2" }, 1, "en-US")
    assert(escEn and escEn:find("escalated", 1, true) and escEn:find("max retries reached", 1, true), "expected escalated en: " .. tostring(escEn))

    -- Non-matching filter returns nil
    equal(dashboard.recentSelfHealSummary(logList, { item = "NonExistent" }, 2, "zh-CN"), nil)
    equal(dashboard.recentSelfHealSummary({}, {}, 2, "zh-CN"), nil)
end)

test("P1.3 workforceOpt.dispatchPlan Step 2-power emergency suit=4 dispatch, 15s dwell, reallocated_to_power, disabled[4]/isFixed protection, power_restored release & stallExcludedPals", function()
    local wfOpt = require("industrial_workforce_opt")
    local campId = "c_power"
    local campGuid = { A = 1, B = 0, C = 0, D = 0 }
    local genWorkGuid = { A = 40, B = 0, C = 0, D = 0 }
    local gathWorkGuid = { A = 41, B = 0, C = 0, D = 0 }
    local stWorkGuid = { A = 42, B = 0, C = 0, D = 0 }

    local function mkSnap(energyRatio, energyWaiting, genAssigned)
        return {
            campById = { [campId] = { id = campId, guid = campGuid, stock = {} } },
            stations = {
                {
                    id = "st_craft", camp = campId, campGuid = campGuid,
                    idle = false, queueItem = "Ingot", queueCount = 5,
                    workSuitability = 1, workId = "w_st", workGuid = stWorkGuid, workState = 1,
                    assignableFixedType = 0,
                    energyRequired = true, energyWaiting = energyWaiting == true,
                    assignedWorkers = 0, maxWorkers = 1, assignedPalIds = {},
                },
            },
            gatherers = {
                {
                    id = "g_ore", camp = campId, campGuid = campGuid, kind = "gatherer",
                    productItem = "Ore", workSuitability = 8, workId = "w_gath", workGuid = gathWorkGuid,
                    isWorkable = true, workState = 1, assignedWorkers = 1, maxWorkers = 2,
                    assignedPalIds = { p_gath = true },
                },
            },
            generators = {
                {
                    id = "gen_1", camp = campId, campGuid = campGuid, kind = "generator",
                    workSuitability = 4, workId = "w_gen", workGuid = genWorkGuid, workState = 1,
                    energyRatio = energyRatio, assignedWorkers = genAssigned or 0, maxWorkers = 1,
                    assignedPalIds = genAssigned and genAssigned > 0 and { p_elec = true } or {},
                },
            },
        }
    end

    -- 1. Emergency suit=4 dispatch respects 15s powerDwell, disabled[4], and isFixed
    local wf1 = {
        readable = true,
        camps = {
            [campId] = {
                { instKey = "p_dis", name = "DisabledElec", suitabilities = { [4] = 4 }, disabled = { [4] = true }, craftSpeeds = { [4] = 200 }, palIdTable = { A = 1 } },
                { instKey = "p_fix", name = "FixedElec", suitabilities = { [4] = 4 }, isFixed = true, fixedWorkId = "other_work", craftSpeeds = { [4] = 200 }, palIdTable = { A = 2 } },
                { instKey = "p_elec", name = "Orserk", suitabilities = { [4] = 3 }, craftSpeeds = { [4] = 100 }, palIdTable = { A = 3 } },
            },
        },
    }
    local function newOptState()
        return { lastChangeAt = {}, stationFailCount = {}, stationFailUntil = {} }
    end
    local state1 = newOptState()
    state1.lastChangeAt[campId .. "/p_elec"] = 990 -- 10s ago < 15s powerDwell
    local pBlocked = wfOpt.dispatchPlan(mkSnap(0.15, false, 0), wf1, {}, state1, {
        palAutoDispatch = true, now = 1000, requirePalIdTable = true,
    })
    equal(#pBlocked.assigns, 0) -- dwell holds at 10s

    -- At 1005 (15s elapsed): dispatches p_elec (skips disabled[4] and isFixed)
    local pOk = wfOpt.dispatchPlan(mkSnap(0.15, false, 0), wf1, {}, state1, {
        palAutoDispatch = true, now = 1005, requirePalIdTable = true,
    })
    equal(#pOk.assigns, 1)
    equal(pOk.assigns[1].kind, "power")
    equal(pOk.assigns[1].suit, 4)
    equal(pOk.assigns[1].instKey, "p_elec")
    equal(pOk.assigns[1].stationId, "gen_1")

    -- 2. Reallocation from MOD-managed gatherer when no idle suit=4 Pal exists
    local wfRealloc = {
        readable = true,
        camps = {
            [campId] = {
                { instKey = "p_gath", name = "DualPal", suitabilities = { [8] = 3, [4] = 3 }, craftSpeeds = { [4] = 100 }, palIdTable = { A = 4 } },
            },
        },
    }
    local managedGather = {
        p_gath = {
            kind = "gather", productItem = "Ore", instKey = "p_gath", campKey = campId, campGuid = campGuid,
            stationId = "g_ore", workId = "w_gath", workGuid = gathWorkGuid,
            palIdTable = { A = 4 }, palName = "DualPal", suit = 8, assignedAt = 980,
        },
    }
    local pRealloc = wfOpt.dispatchPlan(mkSnap(0.10, true, 0), wfRealloc, managedGather, newOptState(), {
        palAutoDispatch = true, now = 1000, missingMaterials = { Ore = 20 }, requirePalIdTable = true,
    })
    equal(#pRealloc.unassigns, 1)
    equal(pRealloc.unassigns[1].instKey, "p_gath")
    equal(pRealloc.unassigns[1].reason, "reallocated_to_power")
    equal(pRealloc.unassigns[1].targetStationId, "gen_1")
    equal(pRealloc.unassigns[1].targetSuit, 4)
    equal(pRealloc.unassigns[1].skipRpc, false)

    -- 3. Power release: holds while energyWaiting=true even if energyRatio >= 0.90; releases 'power_restored' once >= 0.90 and no energyWaiting
    local managedPower = {
        p_elec = {
            kind = "power", instKey = "p_elec", campKey = campId, campGuid = campGuid,
            stationId = "gen_1", workId = "w_gen", workGuid = genWorkGuid,
            palIdTable = { A = 3 }, palName = "Orserk", suit = 4, assignedAt = 950,
        },
    }
    local pStillWait = wfOpt.dispatchPlan(mkSnap(0.95, true, 1), wf1, managedPower, newOptState(), {
        palAutoDispatch = true, now = 1000, requirePalIdTable = true,
    })
    equal(#pStillWait.unassigns, 0) -- camp still energyWaiting -> keep powering!

    local pRestored = wfOpt.dispatchPlan(mkSnap(0.92, false, 1), wf1, managedPower, newOptState(), {
        palAutoDispatch = true, now = 1000, requirePalIdTable = true,
    })
    equal(#pRestored.unassigns, 1)
    equal(pRestored.unassigns[1].reason, "power_restored")

    -- 4. stallExcludedPals skips excluded Pal cleanly and picks non-excluded backup
    local wfStall = {
        readable = true,
        camps = {
            [campId] = {
                { instKey = "p_best", name = "BestFire", suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 200 }, palIdTable = { A = 10 } },
                { instKey = "p_backup", name = "BackupFire", suitabilities = { [1] = 2 }, craftSpeeds = { [1] = 80 }, palIdTable = { A = 11 } },
            },
        },
    }
    local pExcl = wfOpt.dispatchPlan(mkSnap(0.95, false, 0), wfStall, {}, newOptState(), {
        palAutoDispatch = true, now = 1000, requirePalIdTable = true,
        stallExcludedPals = { st_craft = { p_best = 1180 } },
    })
    equal(#pExcl.assigns, 1)
    equal(pExcl.assigns[1].instKey, "p_backup")

    -- Once exclusion expires (now >= 1180), p_best is eligible again
    local pExpired = wfOpt.dispatchPlan(mkSnap(0.95, false, 0), wfStall, {}, newOptState(), {
        palAutoDispatch = true, now = 1180, requirePalIdTable = true,
        stallExcludedPals = { st_craft = { p_best = 1180 } },
    })
    equal(#pExpired.assigns, 1)
    equal(pExpired.assigns[1].instKey, "p_best")
end)

test("P1.3 journal.observe missing station: confirmed received >= count returns 'received', 0; unconfirmed received < count stays fail-closed manual = true", function()
    local campId = string.rep("a", 32)
    local stId = string.rep("b", 32)
    local storageKey = string.rep("c", 32)

    -- 1. Missing station + seen=true + matching storageKey + received >= count -> 'received', 0
    local recConfirmed = {
        kind = "P", item = "Ingot", first = stId, second = campId,
        count = 10, baseline = 5, seen = true, recipe = "refine_ingot",
        storageKey = storageKey, manual = false,
    }
    local snapConfirmed = {
        stationIds = {}, -- station dismantled/missing
        campById = { [campId] = { stock = { Ingot = 15 }, storageKey = storageKey } },
    }
    local st1, rem1 = journal.observe(recConfirmed, snapConfirmed, 500)
    equal(st1, "received")
    equal(rem1, 0)
    equal(recConfirmed.manual, false)

    -- 2. Missing station + seen=true + received < count -> waiting, then uncertain + fail-closed manual=true at >=90s
    local recShort = {
        kind = "P", item = "Ingot", first = stId, second = campId,
        count = 10, baseline = 5, seen = true, recipe = "refine_ingot",
        storageKey = storageKey, manual = false,
    }
    local snapShort = {
        stationIds = {},
        campById = { [campId] = { stock = { Ingot = 12 }, storageKey = storageKey } }, -- received=7 < 10
    }
    local st2a, rem2a = journal.observe(recShort, snapShort, 500)
    equal(st2a, "waiting")
    equal(rem2a, 3)
    equal(recShort.manual, false)
    local st2b = journal.observe(recShort, snapShort, 590)
    equal(st2b, "uncertain")
    equal(recShort.manual, true)

    -- 3. Missing station + seen=false + received >= count -> MUST NOT claim received (fail-closed!)
    local recUnseen = {
        kind = "P", item = "Ingot", first = stId, second = campId,
        count = 10, baseline = 5, seen = false, recipe = "refine_ingot",
        storageKey = storageKey, manual = false,
    }
    local st3a = journal.observe(recUnseen, snapConfirmed, 500)
    equal(st3a, "waiting")
    local st3b = journal.observe(recUnseen, snapConfirmed, 590)
    equal(st3b, "uncertain")
    equal(recUnseen.manual, true)

    -- 4. Missing station + storageKey mismatch -> topology + manual=true
    local recTopo = {
        kind = "P", item = "Ingot", first = stId, second = campId,
        count = 10, baseline = 5, seen = true, recipe = "refine_ingot",
        storageKey = storageKey, manual = false,
    }
    local snapTopo = {
        stationIds = {},
        campById = { [campId] = { stock = { Ingot = 20 }, storageKey = string.rep("d", 32) } },
    }
    equal(journal.observe(recTopo, snapTopo, 500), "topology")
    equal(recTopo.manual, true)
end)

test("P1.3 game.snapshot & createPreviewStepper read PalMapObjectGenerateEnergyModel into snapshot.generators", function()
    local oldFindAll, oldStaticFind, oldName = FindAllOf, StaticFindObject, FName
    local ok, err = xpcall(function()
        local function mkG(a) return { A = a, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        local function asN(v) return { ToString = function() return tostring(v) end } end
        FName = asN

        local campGuid = mkG(501)
        local genGuid = mkG(502)
        local workGuid = mkG(503)
        local chestGuid = mkG(504)
        local containerGuid = mkG(505)
        local guildGuid = mkG(500)

        local baseModel = {
            IsValid = valid, IsAvailable = valid,
            GetGroupIdBelongTo = function() return guildGuid end,
            GetId = function() return campGuid end,
            GetBaseCampName = function() return asN("PowerBase") end,
        }
        local container = {
            IsValid = valid,
            GetId = function() return { ID = containerGuid } end,
            ItemSlotArray = { { IsValid = valid, StackCount = 0, ItemId = { StaticId = asN("None") } } },
        }
        local chestModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return chestGuid end,
            GetModelInstanceId = function() return chestGuid end,
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return container end }
            end,
        }
        local genModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return genGuid end,
            GetModelInstanceId = function() return genGuid end,
            GetStoredEnergyAmount = function() return 150 end,
            GetMaxEnergyStorage = function() return 1000 end,
            GetWorkeeModule = function()
                return {
                    IsValid = valid,
                    CannotApproachByWork = function() return false end,
                    GetWork = function()
                        return {
                            IsValid = valid,
                            GetId = function() return workGuid end,
                            CurrentState = 1,
                            AssignableFixedType = 0,
                            AssignLocations = { 1, 2 },
                            AssignRepInfoArray = {
                                Items = {
                                    { WorkAssign = { IsValid = valid, GetWorkSuitability = function() return 4 end, IsAssigned = function() return true end } },
                                    { WorkAssign = { IsValid = valid, GetWorkSuitability = function() return 4 end, IsAssigned = function() return false end } },
                                },
                            },
                        }
                    end,
                }
            end,
        }
        local parentModel = {
            IsValid = valid,
            GetMapObjectMasterDataId = function() return asN("ElectricGenerator") end,
        }
        local baseManager = {
            IsValid = valid,
            TryGetModel = function(_, g, out)
                if g.A == campGuid.A then out.OutModel = baseModel; return true end
                return false
            end,
            GetInRangedBaseCamp = function() return baseModel end,
        }
        local mapManager = {
            IsValid = valid,
            FindConcreteModel = function(_, id)
                if id.A == chestGuid.A then return chestModel end
                if id.A == genGuid.A then return genModel end
                return nil
            end,
            FindModel = function(_, id)
                if id.A == genGuid.A then return parentModel end
                return { IsValid = valid }
            end,
        }
        local palUtil = {
            IsValid = valid,
            GetBaseCampManager = function() return baseManager end,
            GetMapObjectManager = function() return mapManager end,
        }
        local guildObj = { IsValid = valid, BaseCampIds = { campGuid }, GetId = function() return guildGuid end }
        local ctx = {
            world = { IsValid = valid },
            pc = { IsValid = valid },
            playerState = {
                IsValid = valid,
                GuildBelongTo = guildObj,
                GetTechnologyData = function() return { IsValid = valid, IsUnlocked = function() return true end } end,
            },
            guild = game.guid(guildGuid),
            baseManager = baseManager,
            mapManager = mapManager,
            currentCamp = game.guid(campGuid),
        }
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalUtility" then return palUtil end
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then
                return {
                    IsValid = valid,
                    GetItemRecipeDataTableAccess = function()
                        return { IsValid = valid, GetRowNames = function() return {} end, FindRow = function() return nil end }
                    end,
                }
            end
            return nil
        end
        FindAllOf = function(cls)
            if cls == "PalMapObjectItemChestModel" then return { chestModel } end
            if cls == "PalMapObjectGenerateEnergyModel" then return { genModel } end
            return {}
        end
        game.resetCaches()

        -- 1. Sync game.snapshot reads generator with live model reference
        local snap = game.snapshot(ctx)
        equal(#snap.generators, 1)
        local gSync = snap.generators[1]
        equal(gSync.id, game.guid(genGuid))
        equal(gSync.camp, game.guid(campGuid))
        equal(gSync.kind, "generator")
        equal(gSync.storedEnergy, 150)
        equal(gSync.maxEnergy, 1000)
        assert(math.abs(gSync.energyRatio - 0.15) < 0.0001)
        equal(gSync.workSuitability, 4)
        assert(gSync.model == genModel, "expected sync snapshot to keep native generator model")

        -- 2. Sliced createPreviewStepper parity (with model omitted!)
        local stepper = game.createPreviewStepper(ctx)
        local done, previewSnap = false, nil
        for _ = 1, 20 do
            done, previewSnap = stepper:step(ctx, 0)
            if done then break end
        end
        equal(done, true)
        equal(#previewSnap.generators, 1)
        local gPrev = previewSnap.generators[1]
        equal(gPrev.id, gSync.id)
        equal(gPrev.camp, gSync.camp)
        equal(gPrev.kind, "generator")
        equal(gPrev.storedEnergy, 150)
        equal(gPrev.maxEnergy, 1000)
        assert(math.abs(gPrev.energyRatio - 0.15) < 0.0001)
        equal(gPrev.workSuitability, 4)
        equal(gPrev.model, nil)
    end, debug.traceback)
    FindAllOf, StaticFindObject, FName = oldFindAll, oldStaticFind, oldName
    game.resetCaches()
    if not ok then error(err, 0) end
end)

test("P1.3 Main harness: 90s stall self-healing (unassign + 180s exclusion + max-2-attempt escalation), full-chest recovery probe, and hitch smoothing (gatherer 32s/100-unit throttle, expedition exponential backoff, adaptive 20s idle backoff)", function()
    local wfMod = require("industrial_workforce")
    local origScan = wfMod.scanLiveWorkers
    local origAssign = game.assignWorker
    local origUnassign = game.unassignWorker
    local origResolveExp = game.resolveExpeditionDetails
    local origStartExp = game.startExpedition

    -- Part A: 90s stall self-healing (unassign + exclusion + max-2-attempt escalation)
    do
        local wallTime = 1700200000
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 40, Ingot = 0 } } },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = true
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 10, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local alphaHex = h.world.camps[1].hex
            local st = h.world.stations[1]
            local workGuid = { A = 701, B = 0, C = 0, D = 0 }
            local currentAssignedId = nil
            st.GetWorkeeModule = function()
                return {
                    IsValid = function() return true end,
                    CannotApproachByWork = function() return false end,
                    GetWork = function()
                        return {
                            IsValid = function() return true end,
                            GetId = function() return workGuid end,
                            CurrentState = 1,
                            AssignableFixedType = 0,
                            AssignLocations = { 1 },
                            AssignRepInfoArray = {
                                Items = {
                                    {
                                        WorkAssign = {
                                            IsValid = function() return true end,
                                            GetWorkSuitability = function() return 1 end,
                                            IsAssigned = function() return currentAssignedId ~= nil end,
                                            GetAssignedIndividualId = function() return currentAssignedId end,
                                        },
                                    },
                                },
                            },
                        }
                    end,
                }
            end
            local assignSeq, unassignSeq = {}, {}
            local idA1 = { A = 1, B = 0, C = 0, D = 0 }
            local idA2 = { A = 2, B = 0, C = 0, D = 0 }
            local instKey1 = game.guid(idA1)
            local instKey2 = game.guid(idA2)
            wfMod.scanLiveWorkers = function()
                return {
                    readable = true,
                    camps = {
                        [alphaHex] = {
                            { instKey = instKey1, name = "AlphaFire", suitabilities = { [1] = 4, [5] = 4 }, craftSpeeds = { [1] = 200, [5] = 200 }, palIdTable = { InstanceId = idA1 } },
                            { instKey = instKey2, name = "BetaFire", suitabilities = { [1] = 3, [5] = 3 }, craftSpeeds = { [1] = 100, [5] = 100 }, palIdTable = { InstanceId = idA2 } },
                        },
                    },
                }
            end
            game.assignWorker = function(_, _, _, palId)
                assignSeq[#assignSeq + 1] = palId.InstanceId.A
                currentAssignedId = { InstanceId = palId.InstanceId }
                return true
            end
            game.unassignWorker = function(_, _, _, palId)
                unassignSeq[#unassignSeq + 1] = palId.InstanceId.A
                currentAssignedId = nil
                return true
            end

            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()

            -- Tick 1: starts Ingot order on st and dispatches p_alpha (id=1)
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(st._currentRecipe, "refine_ingot")
            equal(assignSeq[1], 1)

            -- Tick 2 (+10s): updateOrderStalls records baseline progress timestamp for active order
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(#unassignSeq, 0)

            -- Tick 3 (+95s with ZERO progress): 90s stall triggers attempt 1/2 -> unassigns p_alpha(1), excludes it, assigns p_beta(2)!
            wallTime = wallTime + 95
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(unassignSeq[1], 1)
            equal(assignSeq[2], 2) -- p_alpha was excluded for 180s, so p_beta was picked!

            -- Tick 4 (+65s more with ZERO progress): attempt 2/2 -> unassigns p_beta(2)
            wallTime = wallTime + 65
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(unassignSeq[2], 2)

            -- Tick 5 (+65s more with ZERO progress): max 2 attempts + 60s gate reached -> escalates, NO 3rd unassign!
            local unassignCountBeforeEscalation = #unassignSeq
            wallTime = wallTime + 65
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(#unassignSeq, unassignCountBeforeEscalation)
            local sawEscalated = false
            for _, line in ipairs(h.logs) do
                if line:find("Self-heal stall escalated after 2 attempts", 1, true) then
                    sawEscalated = true
                    break
                end
            end
            assert(sawEscalated, "expected stall escalation log after 2 attempts")
        end, debug.traceback)
        wfMod.scanLiveWorkers = origScan
        game.assignWorker = origAssign
        game.unassignWorker = origUnassign
        h.cleanup()
        if not ok then error("Part A (stall self-heal): " .. err, 0) end
    end

    -- Part B: Full-chest recovery probe on storage change (clears 120s cooldown early & logs recovery)
    do
        local wallTime = 1700210000
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 20, Ingot = 0 } } },
            preSeed = function(paths)
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 10, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local alphaHex = h.world.camps[1].hex
            local st = h.world.stations[1]
            local valid = function() return true end
            local asName = function(s) return { ToString = function() return s end } end
            local prodSlot = {
                IsValid = valid, StackCount = 4,
                ItemId = { StaticId = asName("Ingot") },
                GetSlotId = mockStationSlotId("slot_probe_ingot"),
            }
            st.GetProductSlot = function() return prodSlot end
            st.IsTransportToStorage = function() return false end

            -- First attempt fails (simulate full chest: chest slots all full -> 120s block)
            local chestFull = true
            local moveCalls = 0
            local origChestMod = h.world.camps[1].chest.GetItemContainerModule
            local fullContainer = {
                IsValid = valid,
                GetId = function() return { ID = { A = 201, B = 0, C = 0, D = 0 } } end,
                GetItemStackCount64 = function(_, itemName)
                    local id = type(itemName) == "table" and itemName:ToString() or tostring(itemName)
                    return h.world.stockByCamp[alphaHex][id] or 0
                end,
            }
            setmetatable(fullContainer, {
                __index = function(_, k)
                    if k == "ItemSlotArray" then
                        if chestFull then
                            return {
                                {
                                    IsValid = valid, StackCount = 9999,
                                    ItemId = { StaticId = asName("Wood") },
                                    IsMaxStack = function() return true end,
                                    GetSlotId = function() return "slot_full_wood" end,
                                },
                            }
                        end
                        return {
                            {
                                IsValid = valid, StackCount = h.world.stockByCamp[alphaHex].Ore or 18,
                                ItemId = { StaticId = asName("Ore") },
                                IsMaxStack = function() return false end,
                                GetSlotId = function() return "slot_ore" end,
                            },
                            {
                                IsValid = valid, StackCount = 0,
                                ItemId = { StaticId = asName("None") },
                                IsMaxStack = function() return false end,
                                GetSlotId = function() return "slot_free" end,
                            },
                        }
                    end
                end,
            })
            h.world.camps[1].chest.GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return fullContainer end }
            end
            h.controls.moveRequest = function(_, _, _, moveList)
                moveCalls = moveCalls + 1
                if not chestFull then
                    local n = moveList[1].Num
                    prodSlot.StackCount = prodSlot.StackCount - n
                    h.world.stockByCamp[alphaHex].Ingot = (h.world.stockByCamp[alphaHex].Ingot or 0) + n
                end
            end

            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()

            -- Tick 1: full chest blocks collection -> enters 120s cooldown & stationCollectBlocked
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(moveCalls, 0)
            equal(prodSlot.StackCount, 4)

            -- Player frees chest space & camp stock changes at ONLY +16s (well before 120s cooldown & 45s periodic probe!):
            -- probeBlockedStationChests runs BEFORE collectReadyOutputs -> collects on the SAME tick!
            chestFull = false
            h.world.stockByCamp[alphaHex].Ore = 18 -- changes camp chest signature
            wallTime = wallTime + 16
            h.advanceClock(16)
            h.fireLoop()
            h.runAllDelays()
            equal(moveCalls, 1)
            equal(prodSlot.StackCount, 0)
            equal(h.world.stockByCamp[alphaHex].Ingot, 4)
            local sawProbeRecovered = false
            for _, line in ipairs(h.logs) do
                if line:find("Self-heal chest probe recovered", 1, true) then
                    sawProbeRecovered = true
                    break
                end
            end
            assert(sawProbeRecovered, "expected full-chest probe recovery log")
            h.world.camps[1].chest.GetItemContainerModule = origChestMod
        end, debug.traceback)
        h.cleanup()
        if not ok then error("Part B (full-chest probe): " .. err, 0) end
    end

    -- Part C: Hitch smoothing (gatherer 32s/100-unit throttle, expedition exponential backoff, adaptive 20s idle backoff)
    do
        local wallTime = 1700220000
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 0, Ingot = 0 } } },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = false
                cfg.experimentalAutoExpedition = true
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 10, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local alpha = h.world.camps[1]
            local valid = function() return true end
            local asName = function(s) return { ToString = function() return s end } end

            -- 1. Non-needed gatherer (Wood, unrelated to Ingot goal) for 32s/100-unit throttle
            local gSlot = {
                IsValid = valid, StackCount = 20,
                ItemId = { StaticId = asName("Wood") },
                GetSlotId = mockStationSlotId("slot_g_wood"),
            }
            local gContainer = {
                IsValid = valid,
                GetId = function() return gSlot:GetSlotId().ContainerId end,
                ItemSlotArray = { gSlot },
            }
            local gGuid = { A = 801, B = 0, C = 0, D = 0 }
            h.world.gatherers[1] = {
                _valid = true, _idA = 801,
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return alpha.guid end,
                GetInstanceId = function() return gGuid end,
                GetModelInstanceId = function() return gGuid end,
                GetProductItemId = function() return asName("Wood") end,
                GetProductSlot = function() return gSlot end,
                GetItemContainerModule = function()
                    return { IsValid = valid, GetContainer = function() return gContainer end }
                end,
            }
            -- Ready expedition whose mission rewards only Wood (unrelated to missing Ore -> skipped, triggers exponential backoff)
            local expGuid = { A = 802, B = 0, C = 0, D = 0 }
            h.world.expeditions[1] = {
                _valid = true, _idA = 802, State = 1, TargetMissionId = asName("m_wood"),
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return alpha.guid end,
                GetInstanceId = function() return expGuid end,
                GetModelInstanceId = function() return expGuid end,
            }
            local expResolveCalls = 0
            game.resolveExpeditionDetails = function(_, exp)
                expResolveCalls = expResolveCalls + 1
                exp.missions = { { id = "m_wood", enabled = true, rewardList = { "Wood" } } }
                return true
            end
            game.startExpedition = function() return false, "no_match" end

            local gCollects = 0
            h.controls.moveRequest = function(_, _, _, moveList)
                gCollects = gCollects + 1
                gSlot.StackCount = gSlot.StackCount - moveList[1].Num
                h.world.stockByCamp[alpha.hex].Wood = (h.world.stockByCamp[alpha.hex].Wood or 0) + moveList[1].Num
            end

            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()
            h.pressKey("F10") -- close panel so adaptive 20s idle backoff is isolated

            -- Tick 1 (+10s): first gatherer collect succeeds (lastCollect=0 -> now-0>=32),
            -- expedition resolves once & skips -> sets 60s expBackoffUntil; Ingot is blocked (no station) -> adaptive 20s idle backoff!
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(gCollects, 1)
            equal(expResolveCalls, 1)

            -- Adaptive 20s idle backoff check: at +10s (10 < 20), fireLoop() MUST NOT trigger sync snapshot!
            h.resetStats()
            gSlot.StackCount = 20
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            equal(h.stats.syncSnapshots, 0)

            -- At +20.5s total (+10.5s more): fireLoop() triggers sync snapshot!
            -- Gatherer has outputCount=20 (<100) and elapsed=20.5s (<32s) -> THROTTLED (gCollects still 1)!
            -- Expedition is inside 60s backoff (elapsed=20.5s < 60s) -> SKIPPED (expResolveCalls still 1)!
            wallTime = wallTime + 11
            h.advanceClock(10.5)
            h.fireLoop()
            h.runAllDelays()
            equal(h.stats.syncSnapshots, 1)
            equal(gCollects, 1)
            equal(expResolveCalls, 1)

            -- Gatherer outputCount reaches 100 (>=100 threshold) at +10s (31s < 32s? wait: advance clock 20.5s -> keep wallTime delta < 32s from Tick 1!)
            -- Reset wallTime delta: since Tick 1 was at +10, currently at +31 (+21s elapsed). Bump wallTime +5 -> +26s (<32s), clock +20.5s -> triggers scan!
            gSlot.StackCount = 100
            wallTime = wallTime + 5 -- 26s since Tick 1 (<32s), but outputCount=100 >= 100 -> MUST collect!
            h.advanceClock(20.5)
            h.fireLoop()
            h.runAllDelays()
            equal(gCollects, 2)
            equal(expResolveCalls, 1) -- still inside 60s expedition backoff (26s < 60s)

            -- Now advance wallTime by +35s (61s since Tick 1 >= 60s backoff, and 35s since Tick 3 >= 32s gatherer throttle):
            -- Gatherer collects even with outputCount=10 (<100), AND expedition retries (expResolveCalls==2) & backs off 120s!
            gSlot.StackCount = 10
            wallTime = wallTime + 35
            h.advanceClock(20.5)
            h.fireLoop()
            h.runAllDelays()
            equal(gCollects, 3)
            equal(expResolveCalls, 2)

            -- Verify exponential backoff doubled to 120s: at +70s (< 120s), expedition does NOT re-resolve!
            wallTime = wallTime + 70
            h.advanceClock(20.5)
            h.fireLoop()
            h.runAllDelays()
            equal(expResolveCalls, 2)

            -- At +60s more (130s >= 120s), expedition retries again!
            wallTime = wallTime + 60
            h.advanceClock(20.5)
            h.fireLoop()
            h.runAllDelays()
            equal(expResolveCalls, 3)
        end, debug.traceback)
        game.resolveExpeditionDetails = origResolveExp
        game.startExpedition = origStartExp
        h.cleanup()
        if not ok then error("Part C (hitch smoothing): " .. err, 0) end
    end
end)

test("P1.4 workforce.buildCapacityRecommendations: ranch drop, missing generator / Electricity Pal, disabled suit warning, full chest/transport, and strict <= 2-line cap (zh-CN & en-US)", function()
    -- 1. Ranch drop: unbuilt ranch vs built ranch + owned tag + GhostBeast/GhostCandle + ctx.itemLabel
    local snapNoRanch = { camps = { { id = "c1", chestCount = 2 } }, campById = { c1 = { id = "c1", chestCount = 2 } }, ranches = {}, generators = {} }
    local wfOwnedCow = {
        readable = true,
        camps = { c1 = {} },
        boxPals = { { characterId = "CowPal" }, { characterId = "GhostBeast" } },
    }
    local r1Zh = workforce.buildCapacityRecommendations(snapNoRanch, wfOwnedCow, { itemId = "Milk", itemLabel = "牛奶", campId = "c1", lang = "zh-CN" })
    equal(#r1Zh.lines, 1)
    equal(r1Zh.summary, r1Zh.lines[1])
    assert(r1Zh.lines[1]:find("建造牧场", 1, true) and r1Zh.lines[1]:find("波霸牛(已拥有)", 1, true) and r1Zh.lines[1]:find("牛奶", 1, true), "unexpected zh ranch rec: " .. tostring(r1Zh.lines[1]))

    local rBoneZh = workforce.buildCapacityRecommendations(snapNoRanch, wfOwnedCow, { itemId = "Bone", itemLabel = "骨头", campId = "c1", lang = "zh-CN" })
    assert(rBoneZh.lines[1] and rBoneZh.lines[1]:find("噬魂兽(已拥有)", 1, true), "expected GhostBeast zh name for Bone: " .. tostring(rBoneZh.lines[1]))

    local snapWithRanch = { camps = { { id = "c1" } }, ranches = { { id = "r1", camp = "c1" } }, generators = {} }
    local r1En = workforce.buildCapacityRecommendations(snapWithRanch, wfOwnedCow, { itemId = "Milk", campId = "c1", lang = "en-US" })
    equal(#r1En.lines, 1)
    assert(r1En.lines[1]:find("Assign CowPal (owned) to a Ranch", 1, true), "unexpected en ranch rec: " .. tostring(r1En.lines[1]))

    -- 2. Missing generator vs unstaffed generator (Electricity Pal)
    local rGenNoneZh = workforce.buildCapacityRecommendations(snapNoRanch, { camps = { c1 = {} } }, { code = "energy", campId = "c1", suitId = 4, lang = "zh-CN" })
    assert(#rGenNoneZh.lines >= 1 and #rGenNoneZh.lines <= 2)
    assert(rGenNoneZh.lines[1]:find("尚未建造发电机", 1, true), "unexpected missing generator zh: " .. tostring(rGenNoneZh.lines[1]))

    local rGenNoneEn = workforce.buildCapacityRecommendations(snapNoRanch, { camps = { c1 = {} } }, { code = "energy", campId = "c1", suitId = 4, lang = "en-US" })
    assert(#rGenNoneEn.lines >= 1 and #rGenNoneEn.lines <= 2)
    assert(rGenNoneEn.lines[1]:find("No Power Generator built", 1, true), "unexpected missing generator en: " .. tostring(rGenNoneEn.lines[1]))

    local snapUnstaffedGen = { camps = { { id = "c1" } }, generators = { { id = "g1", camp = "c1", assignedWorkers = 0 } } }
    local rGenUnstaffedEn = workforce.buildCapacityRecommendations(snapUnstaffedGen, { camps = { c1 = {} } }, { code = "energy", campId = "c1", suitId = 4, lang = "en-US" })
    equal(#rGenUnstaffedEn.lines, 1) -- does not duplicate suit=4 recommendation
    assert(rGenUnstaffedEn.lines[1]:find("Power Generator has 0 workers", 1, true), "unexpected unstaffed gen en: " .. tostring(rGenUnstaffedEn.lines[1]))

    -- 3. Disabled suit warning (Monitoring Stand)
    local wfDisabled = {
        readable = true,
        camps = {
            c1 = {
                { instKey = "p1", suitabilities = { [1] = 4 }, disabled = { [1] = true } },
            },
        },
    }
    local rDisZh = workforce.buildCapacityRecommendations(snapNoRanch, wfDisabled, { campId = "c1", suitId = 1, lang = "zh-CN" })
    equal(#rDisZh.lines, 1)
    assert(rDisZh.lines[1]:find("禁用", 1, true) and rDisZh.lines[1]:find("监控台", 1, true), "unexpected disabled suit zh: " .. tostring(rDisZh.lines[1]))

    local rDisEn = workforce.buildCapacityRecommendations(snapNoRanch, wfDisabled, { campId = "c1", suitId = 1, lang = "en-US" })
    equal(#rDisEn.lines, 1)
    assert(rDisEn.lines[1]:find("disabled", 1, true) and rDisEn.lines[1]:find("Monitoring Stand", 1, true), "unexpected disabled suit en: " .. tostring(rDisEn.lines[1]))

    -- 4. Full chest / delivery stall (0 chests vs 0 transport Pals vs overloaded transport)
    local snapZeroChest = { campById = { c1 = { id = "c1", chestCount = 0 } } }
    local rChest0 = workforce.buildCapacityRecommendations(snapZeroChest, { camps = { c1 = {} } }, { code = "delivery_stall", campId = "c1", lang = "zh-CN" })
    equal(#rChest0.lines, 1)
    assert(rChest0.lines[1]:find("缺少储物箱", 1, true))

    local rNoTransport = workforce.buildCapacityRecommendations(snapNoRanch, { camps = { c1 = {} } }, { code = "delivery_stall", campId = "c1", lang = "en-US" })
    equal(#rNoTransport.lines, 1)
    assert(rNoTransport.lines[1]:find("No active Transport Pal", 1, true))

    local wfWithTransport = { camps = { c1 = { { instKey = "t1", suitabilities = { [12] = 3 } } } } }
    local rStallFull = workforce.buildCapacityRecommendations(snapNoRanch, wfWithTransport, { code = "delivery_stall", campId = "c1", lang = "zh-CN" })
    equal(#rStallFull.lines, 1)
    assert(rStallFull.lines[1]:find("成品搬运受阻", 1, true))

    -- 5. Strict <= 2-line cap when 3+ conditions trigger simultaneously (ranch + energy + disabled suit)
    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local rCap = workforce.buildCapacityRecommendations(snapNoRanch, wfDisabled, {
            itemId = "Milk", code = "energy", campId = "c1", suitId = 1, lang = lang,
        })
        assert(#rCap.lines == 2, ("expected strictly 2 lines in %s, got %d"):format(lang, #rCap.lines))
        equal(rCap.summary, rCap.lines[1])
    end
end)

-- =============================================================================
-- P2 Regression Tests (P2.1 Telemetry, P2.2 Simulation & ETA, P2.3 Mod Resilience, P2.4 Ownership Conflict)
-- =============================================================================

local function deepCopyVal(v, seen)
    if type(v) ~= "table" then return v end
    seen = seen or {}
    if seen[v] then return seen[v] end
    local copy = {}
    seen[v] = copy
    for k, val in pairs(v) do
        copy[deepCopyVal(k, seen)] = deepCopyVal(val, seen)
    end
    return copy
end

local function deepEqualVal(a, b, path)
    path = path or "root"
    if a == b then return true end
    if type(a) ~= type(b) then
        return false, ("%s: type %s vs %s"):format(path, type(a), type(b))
    end
    if type(a) ~= "table" then
        if a ~= a and b ~= b then return true end -- NaN == NaN
        return false, ("%s: %s ~= %s"):format(path, tostring(a), tostring(b))
    end
    for k, v in pairs(a) do
        local ok, reason = deepEqualVal(v, b[k], path .. "." .. tostring(k))
        if not ok then return false, reason end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false, ("%s: extra key %s"):format(path, tostring(k))
        end
    end
    return true
end

test("P2.1 dashboard telemetry: EMA convergence, outlier clamping, 256-entry oldest-lastAt eviction, hierarchical getThroughput & stationThroughputScore bounds [-50, +60]", function()
    local tel = dashboard.newTelemetryState()
    assert(type(tel.byStationRecipe) == "table" and type(tel.byRecipe) == "table" and type(tel.byItem) == "table")
    equal(dashboard.getThroughput(tel, "st1", "r1", "Ingot"), nil)
    equal(dashboard.stationThroughputScore(tel, "st1", "r1"), 0)

    -- 1. EMA convergence (alpha = 0.3)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, 20, 1000) -- secPerUnit = 2.0
    local e1 = assert(dashboard.getThroughput(tel, "st1", "r1", "Ingot"))
    equal(e1.samples, 1)
    equal(e1.completeCount, 1)
    assert(math.abs(e1.emaSecPerUnit - 2.0) < 1e-9)
    assert(math.abs(e1.unitsPerMin - 30.0) < 1e-9)
    equal(e1.failRate, 0)

    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, 40, 1040) -- secPerUnit = 4.0 -> 0.3*4 + 0.7*2 = 2.6
    equal(e1.samples, 2)
    equal(e1.completeCount, 2)
    assert(math.abs(e1.emaSecPerUnit - 2.6) < 1e-9)
    assert(math.abs(e1.unitsPerMin - (60 / 2.6)) < 1e-6)
    equal(e1.lastAt, 1040)

    -- Converge toward 4.0 sec/unit over repeated samples
    for i = 1, 20 do
        dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, 40, 1040 + i * 10)
    end
    assert(math.abs(e1.emaSecPerUnit - 4.0) < 0.01, "EMA should converge toward 4.0, got " .. tostring(e1.emaSecPerUnit))

    -- 2. Outlier durations & invalid units: increment completeCount & lastAt, NEVER touch samples or emaSecPerUnit
    local prevSamples, prevEma, prevComplete = e1.samples, e1.emaSecPerUnit, e1.completeCount
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, 0, 2000)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, -5, 2001)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, 0.5, 2002)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, 7201, 2003)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, 0 / 0, 2004)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 10, math.huge, 2005)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 0, 30, 2006)
    dashboard.recordOrderComplete(tel, "st1", "r1", "Ingot", 0 / 0, 30, 2007)
    equal(e1.samples, prevSamples)
    equal(e1.emaSecPerUnit, prevEma)
    equal(e1.completeCount, prevComplete + 8)
    equal(e1.lastAt, 2007)

    -- Boundary valid durations [1, 7200] MUST be accepted for EMA
    dashboard.recordOrderComplete(tel, "stBound", "rBound1", "BoundItem", 1, 1, 2010)
    local b1 = assert(dashboard.getThroughput(tel, "stBound", "rBound1", "BoundItem"))
    equal(b1.samples, 1)
    equal(b1.emaSecPerUnit, 1)
    dashboard.recordOrderComplete(tel, "stBound", "rBound2", "BoundItem", 1, 7200, 2011)
    local b2 = assert(dashboard.getThroughput(tel, "stBound", "rBound2", "BoundItem"))
    equal(b2.samples, 1)
    equal(b2.emaSecPerUnit, 7200)

    -- Station with ONLY outlier completeCount (samples=0, stall=0, decline=0) -> score 0
    dashboard.recordOrderComplete(tel, "stOutlier", "rOutlier", "OutlierItem", 5, 0, 2012)
    equal(dashboard.getThroughput(tel, "stOutlier", "rOutlier", "OutlierItem"), nil)
    equal(dashboard.stationThroughputScore(tel, "stOutlier", "rOutlier"), 0)

    -- 3. Hierarchical getThroughput: station|recipe -> recipe -> item (requiring samples > 0)
    dashboard.recordOrderComplete(tel, "stFast", "rShared", "SharedItem", 10, 10, 2100) -- spu=1.0
    dashboard.recordOrderComplete(tel, "stSlow", "rShared", "SharedItem", 10, 50, 2101) -- spu=5.0
    -- Station-specific hit
    local tpFast = assert(dashboard.getThroughput(tel, "stFast", "rShared", "SharedItem"))
    assert(math.abs(tpFast.emaSecPerUnit - 1.0) < 1e-9)
    -- Station with only stalls (samples=0) falls back to byRecipe
    dashboard.recordOrderStall(tel, "stStallOnly", "rShared", "SharedItem", 2102)
    local tpRecFallback = assert(dashboard.getThroughput(tel, "stStallOnly", "rShared", "SharedItem"))
    equal(tpRecFallback, tel.byRecipe["rShared"])
    -- Unknown recipe falls back to byItem
    local tpItemFallback = assert(dashboard.getThroughput(tel, "stUnknown", "rUnknown", "SharedItem"))
    equal(tpItemFallback, tel.byItem["SharedItem"])
    -- Unknown everything returns nil
    equal(dashboard.getThroughput(tel, "stX", "rX", "ItemX"), nil)

    -- 4. stationThroughputScore bounds [-50, +60] and penalty computation
    -- Very fast station -> capped at +60
    dashboard.recordOrderComplete(tel, "stTurbo", "rTurbo", "Turbo", 100, 1, 2200) -- 6000/min -> cap +60
    equal(dashboard.stationThroughputScore(tel, "stTurbo", "rTurbo"), 60)
    -- Heavy stall + decline -> clamped at -50
    for i = 1, 10 do
        dashboard.recordOrderStall(tel, "stBad", "rBad", "Bad", 2200 + i)
        dashboard.recordOrderDecline(tel, "stBad", "rBad", "Bad", 2250 + i)
    end
    equal(dashboard.stationThroughputScore(tel, "stBad", "rBad"), -50)
    -- Mixed score check: 1 complete (10 units / 60s = 10/min -> speedBonus=20), 1 stall -> failRate=0.5 -> failPenalty=25, stallPenalty=5 => 20-25-5 = -10
    dashboard.recordOrderComplete(tel, "stMix", "rMix", "Mix", 10, 60, 2300)
    dashboard.recordOrderStall(tel, "stMix", "rMix", "Mix", 2310)
    equal(dashboard.stationThroughputScore(tel, "stMix", "rMix"), -10)

    -- 5. 256-entry oldest-lastAt eviction cap
    local telCap = dashboard.newTelemetryState()
    for i = 1, 256 do
        dashboard.recordOrderComplete(telCap, "s" .. i, "r" .. i, "i" .. i, 2, 10, 1000 + i)
    end
    -- Refresh entry #1 to newest lastAt=9000 so #2..#5 are the oldest!
    dashboard.recordOrderComplete(telCap, "s1", "r1", "i1", 2, 10, 9000)
    for i = 257, 260 do
        dashboard.recordOrderComplete(telCap, "s" .. i, "r" .. i, "i" .. i, 2, 10, 1000 + i)
    end
    local function mapCount(m)
        local n = 0
        for _ in pairs(m) do n = n + 1 end
        return n
    end
    equal(mapCount(telCap.byStationRecipe), 256)
    equal(mapCount(telCap.byRecipe), 256)
    equal(mapCount(telCap.byItem), 256)
    assert(telCap.byStationRecipe["s1|r1"] ~= nil, "refreshed s1|r1 must survive eviction")
    assert(telCap.byStationRecipe["s260|r260"] ~= nil, "newest s260|r260 must exist")
    for evicted = 2, 5 do
        equal(telCap.byStationRecipe["s" .. evicted .. "|r" .. evicted], nil)
        equal(telCap.byRecipe["r" .. evicted], nil)
        equal(telCap.byItem["i" .. evicted], nil)
    end
end)

test("P2.1 Planner tie-break: stationPerfScoreFn flaky avoidance (< -20), perfScore preference, & locScore/runnable/suitPower precedence", function()
    local function mkTwoStationSnap(campA, campB)
        local ca = { id = campA, stock = { Ore = 40 } }
        local cb = campB ~= campA and { id = campB, stock = { Ore = 40 } } or ca
        local camps = campB ~= campA and { ca, cb } or { ca }
        local campById = campB ~= campA and { [campA] = ca, [campB] = cb } or { [campA] = ca }
        local stA = { id = "stA", camp = campA, recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 }
        local stB = { id = "stB", camp = campB, recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 }
        return {
            camps = camps, campById = campById,
            stock = { Ore = campB ~= campA and 80 or 40 },
            storage = {},
            stations = { stA, stB },
            stationIds = { stA = stA, stB = stB },
            recipes = { refine = { id = "refine", output = "Ingot", count = 1, materials = { Ore = 2 } } },
            pending = {}, queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {},
        }
    end

    local goalList = { { id = "a:Ingot", campId = "a", itemId = "Ingot", target = 5, enabled = true } }
    local goalsMap = { Ingot = 5 }

    -- 1. Non-flaky (-20) beats flaky (-25) on same camp
    local scores1 = { stA = -25, stB = -20 }
    local act1 = assert(planner.nextForGoals(mkTwoStationSnap("a", "a"), goalList, nil, nil, {
        stationPerfScoreFn = function(stId) return scores1[stId] or 0 end,
    }))
    equal(act1.station.id, "stB")
    local act1Next = assert(planner.next(mkTwoStationSnap("a", "a"), goalsMap, nil, nil, {
        stationPerfScoreFn = function(stId) return scores1[stId] or 0 end,
    }))
    equal(act1Next.station.id, "stB")

    -- 2. Non-flaky beats higher suitPower (flaky check precedes suitPower!)
    local scores2 = { stA = -21, stB = 0 }
    local act2 = assert(planner.nextForGoals(mkTwoStationSnap("a", "b"), { { id = "*:Ingot", campId = "*", itemId = "Ingot", target = 5, enabled = true } }, nil, nil, {
        campSuitabilityPower = { a = { [1] = 600 }, b = { [1] = 100 } },
        stationPerfScoreFn = function(stId) return scores2[stId] or 0 end,
    }))
    equal(act2.station.id, "stB")

    -- 3. Higher suitPower beats higher perfScore when BOTH are non-flaky
    local scores3 = { stA = 5, stB = 55 }
    local act3 = assert(planner.nextForGoals(mkTwoStationSnap("a", "b"), { { id = "*:Ingot", campId = "*", itemId = "Ingot", target = 5, enabled = true } }, nil, nil, {
        campSuitabilityPower = { a = { [1] = 400 }, b = { [1] = 200 } },
        stationPerfScoreFn = function(stId) return scores3[stId] or 0 end,
    }))
    equal(act3.station.id, "stA")

    -- 4. Equal locScore, runnable, non-flaky, suitPower -> higher perfScore wins
    local scores4 = { stA = 10, stB = 45 }
    local act4 = assert(planner.nextForGoals(mkTwoStationSnap("a", "a"), goalList, nil, nil, {
        campSuitabilityPower = { a = { [1] = 200 } },
        stationPerfScoreFn = function(stId) return scores4[stId] or 0 end,
    }))
    equal(act4.station.id, "stB")

    -- 5. locScore beats non-flaky (local camp station wins over remote camp even if flaky)
    local scores5 = { stA = -40, stB = 60 }
    local act5 = assert(planner.nextForGoals(mkTwoStationSnap("a", "b"), goalList, nil, nil, {
        stationPerfScoreFn = function(stId) return scores5[stId] or 0 end,
    }))
    equal(act5.station.id, "stA")

    -- 6. Throwing / NaN-returning stationPerfScoreFn degrades safely to 0 and falls back to station.id
    local actErr = assert(planner.nextForGoals(mkTwoStationSnap("a", "a"), goalList, nil, nil, {
        stationPerfScoreFn = function(stId)
            if stId == "stA" then error("boom") end
            return 0 / 0
        end,
    }))
    equal(actErr.station.id, "stA") -- "stA" < "stB"
end)

test("P2.1 Main harness: order completion, single-episode stall, decline telemetry recording & profile/LoadMapPreHook reset", function()
    local origComplete = dashboard.recordOrderComplete
    local origStall = dashboard.recordOrderStall
    local origDecline = dashboard.recordOrderDecline
    local origNewTel = dashboard.newTelemetryState
    local origStartOrder = game.startOrder

    local calls = { complete = {}, stall = {}, decline = {}, newTel = 0 }
    dashboard.newTelemetryState = function(...)
        calls.newTel = calls.newTel + 1
        return origNewTel(...)
    end
    dashboard.recordOrderComplete = function(tel, stId, recId, itemId, units, dur, now)
        calls.complete[#calls.complete + 1] = { stId = stId, recId = recId, itemId = itemId, units = units, dur = dur, now = now }
        return origComplete(tel, stId, recId, itemId, units, dur, now)
    end
    dashboard.recordOrderStall = function(tel, stId, recId, itemId, now)
        calls.stall[#calls.stall + 1] = { stId = stId, recId = recId, itemId = itemId, now = now }
        return origStall(tel, stId, recId, itemId, now)
    end
    dashboard.recordOrderDecline = function(tel, stId, recId, itemId, now)
        calls.decline[#calls.decline + 1] = { stId = stId, recId = recId, itemId = itemId, now = now }
        return origDecline(tel, stId, recId, itemId, now)
    end

    local wallTime = 1700300000
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 80, Ingot = 0 } } },
        preSeed = function(paths)
            local config = require("industrial_config")
            local cfg = config.defaults()
            cfg.palAutoDispatch = false
            assert(config.write(paths.configPath, cfg))
            assert(require("industrial_goal").write(paths.goalsPath, {
                { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 20, enabled = true },
            }))
        end,
        fixedTime = function() return wallTime end,
    })

    local ok, err = xpcall(function()
        local alphaHex = h.world.camps[1].hex
        local st = h.world.stations[1]

        h.pressKey("F10")
        h.runAllDelays()
        h.clickButtonByText("继续运行")
        h.runAllDelays()

        -- 1. Order decline recording (non-external_conflict) vs external_conflict exclusion
        local declineMode = "busy"
        game.startOrder = function()
            if declineMode == "busy" then
                return nil, "station rejected", "busy"
            elseif declineMode == "external_conflict" then
                return nil, "external conflict", "external_conflict"
            end
            return origStartOrder
        end

        wallTime = wallTime + 10
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(#calls.decline, 1)
        equal(calls.decline[1].recId, "refine_ingot")
        equal(calls.decline[1].itemId, "Ingot")

        -- Decline with code == "external_conflict" must NOT record decline telemetry
        declineMode = "external_conflict"
        wallTime = wallTime + 125 -- wait past rejection expiry
        h.advanceClock(125)
        h.fireLoop()
        h.runAllDelays()
        equal(#calls.decline, 1)

        -- 2. Restore real startOrder -> submit order, trigger 90s stall (recorded ONCE per episode), then complete (records complete)
        game.startOrder = origStartOrder
        wallTime = wallTime + 125
        h.advanceClock(125)
        h.fireLoop()
        h.runAllDelays()
        equal(st._currentRecipe, "refine_ingot")
        local orderedQty = st._remain
        assert(orderedQty > 0, "expected active Ingot order")

        -- Tick +10s: baseline progress tracking established
        wallTime = wallTime + 10
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(#calls.stall, 0)

        -- Tick +95s (zero progress): stall triggers and records ONCE, and etaHint is suppressed on stalled row
        wallTime = wallTime + 95
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(#calls.stall, 1)
        equal(calls.stall[1].recId, "refine_ingot")
        equal(calls.stall[1].itemId, "Ingot")
        equal(h.hasActiveText("预计 ~"), false)

        -- Tick +15s (still stalled in same episode): must NOT double-record stall!
        wallTime = wallTime + 15
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(#calls.stall, 1)

        -- Complete order: station becomes idle and Ingot arrives in camp stock
        local output = managedOutput(h, 1)
        st._currentRecipe = "None"
        st._remain = 0
        output.StackCount, output.limit = orderedQty, orderedQty
        wallTime = wallTime + 20
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        equal(output.StackCount, 0)
        equal(h.world.stockByCamp[alphaHex].Ingot, orderedQty)
        equal(#calls.complete, 1)
        equal(calls.complete[1].recId, "refine_ingot")
        equal(calls.complete[1].itemId, "Ingot")
        equal(calls.complete[1].units, orderedQty)
        assert(calls.complete[1].dur and calls.complete[1].dur >= 100 and calls.complete[1].dur <= 200,
            "expected measured duration, got " .. tostring(calls.complete[1].dur))

        -- 3. Reset on profile switch (guild changes -> profile changes -> handle calls resetP2State!)
        local telBeforeSwitch = calls.newTel
        h.world.guildGuid = { A = 901, B = 0, C = 0, D = 0 }
        wallTime = wallTime + 25
        h.advanceClock(25)
        h.fireLoop()
        h.runAllDelays()
        assert(calls.newTel > telBeforeSwitch, "expected telemetry reset on profile switch")

        -- 4. Reset on LoadMapPreHook
        local telBeforeLoad = calls.newTel
        h.fireLoadMapPre()
        equal(calls.newTel, telBeforeLoad + 1)
    end, debug.traceback)

    dashboard.recordOrderComplete = origComplete
    dashboard.recordOrderStall = origStall
    dashboard.recordOrderDecline = origDecline
    dashboard.newTelemetryState = origNewTel
    game.startOrder = origStartOrder
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("One recipe index shared by forecasts and dispatch only within the prepared snapshot", function()
    local snap, scans = chain(), 0
    local goals = { { id = "b:Ingot", campId = "b", itemId = ingot, target = 6 } }
    local oven = snap.stations[1]
    setmetatable(oven.recipes, { __pairs = function(t)
        scans = scans + 1
        return next, t, nil
    end })
    snap.stock[ore], snap.campById.b.stock[ore] = 2, 2
    planner.prepareRecipeIndex(snap)
    equal(planner.collectMissingMaterials(snap, goals)[ore], 2)
    equal(planner.simulateGoal(snap, goals[1]).craftableNow, 3)
    local action = assert(planner.nextForGoals(snap, goals))
    equal(action.station, oven)
    equal(action.batches, 1)
    snap.stock[ore], snap.campById.b.stock[ore] = 4, 4
    planner.prepareRecipeIndex(snap)
    equal(planner.collectMissingMaterials(snap, goals)[ore], nil)
    equal(planner.simulateGoal(snap, goals[1]).craftableNow, 6)
    equal(planner.nextForGoals(snap, goals).batches, 2)
    equal(scans, 1)

    snap.recipesByOutput = nil
    planner.prepareRecipeIndex(snap)
    equal(scans, 2)
    local fresh = chain()
    fresh.stock[ore], fresh.campById.b.stock[ore] = 4, 4
    planner.prepareRecipeIndex(fresh)
    equal(planner.nextForGoals(fresh, goals).station, fresh.stations[1])
    equal(fresh.recipesByOutput[ingot][1].station, fresh.stations[1])
end)

test("P2.2 planner.simulateGoal: strict zero-mutation deep-equality, cycle/budget termination, multi-hop transfers, surplus crediting, confidence levels & in-flight pending ETA", function()
    -- 1. Multi-camp 3-camp chain (C has Ore -> B smelts Ingot x3 -> A crafts Product x2) + strict zero-mutation check
    local function mkChainSnap()
        local a = { id = "a", stock = {} }
        local b = { id = "b", stock = {} }
        local c = { id = "c", stock = { Ore = 40 } }
        local stB = { id = "oven", camp = "b", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1 }
        local stA = { id = "bench", camp = "a", recipes = { craft = true }, idle = true, outputCount = 0, workSuitability = 5 }
        return {
            camps = { a, b, c }, campById = { a = a, b = b, c = c },
            stock = { Ore = 40 },
            storage = {},
            stations = { stB, stA },
            stationIds = { oven = stB, bench = stA },
            recipes = {
                refine = { id = "refine", output = "Ingot", count = 3, materials = { Ore = 2 } },
                craft = { id = "craft", output = "Product", count = 2, materials = { Ingot = 2 } },
            },
            pending = {}, queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {},
        }
    end

    local snap = mkChainSnap()
    local goal = { id = "a:Product", campId = "a", itemId = "Product", target = 4 }
    local opts = {
        campSuitabilityPower = { a = { [5] = 400 }, b = { [1] = 200 } },
        defaultBatchSec = 10,
    }
    local snapBefore = deepCopyVal(snap)
    local goalBefore = deepCopyVal(goal)
    local optsBefore = deepCopyVal(opts)

    local simEst = planner.simulateGoal(snap, goal, opts)

    -- Strict zero-mutation checks on snapshot, goal, opts
    local okSnap, errSnap = deepEqualVal(snap, snapBefore, "snapshot")
    assert(okSnap, "simulateGoal mutated snapshot: " .. tostring(errSnap))
    local okGoal, errGoal = deepEqualVal(goal, goalBefore, "goal")
    assert(okGoal, "simulateGoal mutated goal: " .. tostring(errGoal))
    local okOpts, errOpts = deepEqualVal(opts, optsBefore, "opts")
    assert(okOpts, "simulateGoal mutated opts: " .. tostring(errOpts))

    equal(simEst.totalDeficit, 4)
    equal(#simEst.steps, 2) -- refine Ingot (2 batches = 6 units), craft Product (2 batches = 4 units)
    equal(simEst.steps[1].item, "Ingot")
    equal(simEst.steps[1].batches, 2)
    equal(simEst.steps[1].units, 6)
    equal(simEst.steps[2].item, "Product")
    equal(simEst.steps[2].batches, 2)
    equal(simEst.steps[2].units, 4)
    -- Multi-hop transfers: Ore c->b (4 units), Ingot b->a (4 units)
    equal(#simEst.transfers, 2)
    equal(simEst.transfers[1].item, "Ore")
    equal(simEst.transfers[1].source, "c")
    equal(simEst.transfers[1].destination, "b")
    equal(simEst.transfers[1].amount, 4)
    equal(simEst.transfers[2].item, "Ingot")
    equal(simEst.transfers[2].source, "b")
    equal(simEst.transfers[2].destination, "a")
    equal(simEst.transfers[2].amount, 4)
    equal(#simEst.bottlenecks, 0)
    equal(simEst.etaConfidence, "estimated")
    -- Step 1 (power=200 -> factor=0.8): ceil(2*10*0.8)=16; Step 2 (power=400 -> factor=0.6): ceil(2*10*0.6)=12 => 28s
    equal(simEst.etaSec, 28)

    -- 2. Confidence levels: partial vs measured vs unknown
    local simPartial = planner.simulateGoal(snap, goal, {
        defaultBatchSec = 10,
        campSuitabilityPower = { a = { [5] = 400 }, b = { [1] = 200 } },
        getThroughputFn = function(stId)
            if stId == "oven" then return { emaSecPerUnit = 2.0, samples = 3 } end
            return nil
        end,
    })
    equal(simPartial.etaConfidence, "partial")
    equal(simPartial.steps[1].etaSource, "measured") -- 6 * 2.0 = 12s
    equal(simPartial.steps[2].etaSource, "estimated") -- 12s
    equal(simPartial.etaSec, 24)

    local simMeasured = planner.simulateGoal(snap, goal, {
        getThroughputFn = function(stId)
            if stId == "oven" then return { emaSecPerUnit = 2.0, samples = 3 } end
            if stId == "bench" then return { emaSecPerUnit = 3.0, samples = 2 } end
            return nil
        end,
    })
    equal(simMeasured.etaConfidence, "measured")
    equal(simMeasured.etaSec, 24) -- 6*2 + 4*3

    -- 3. Surplus crediting across sibling sub-trees:
    -- Final item "Widget" needs 1 PartA + 1 PartB; both PartA and PartB need 2 Ingot each (4 total).
    -- Refine makes 3 Ingot per batch: PartA crafts 1 batch (3 Ingot, uses 2, credits 1 surplus);
    -- PartB consumes the 1 surplus and only needs 1 more Ingot (1 batch instead of 2)! Total Ingot batches = 2 (6 units), not 3!
    local aS = { id = "a", stock = { Ore = 20 } }
    local stS = { id = "st1", camp = "a", recipes = { r_ing = true, r_pa = true, r_pb = true, r_w = true }, idle = true, outputCount = 0 }
    local snapSurplus = {
        camps = { aS }, campById = { a = aS }, stock = { Ore = 20 }, storage = {},
        stations = { stS }, stationIds = { st1 = stS },
        recipes = {
            r_ing = { id = "r_ing", output = "Ingot", count = 3, materials = { Ore = 1 } },
            r_pa = { id = "r_pa", output = "PartA", count = 1, materials = { Ingot = 2 } },
            r_pb = { id = "r_pb", output = "PartB", count = 1, materials = { Ingot = 2 } },
            r_w = { id = "r_w", output = "Widget", count = 1, materials = { PartA = 1, PartB = 1 } },
        },
        pending = {}, queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {},
    }
    local simSurplus = planner.simulateGoal(snapSurplus, { campId = "a", itemId = "Widget", target = 1 })
    local ingotBatchesTotal = 0
    for _, step in ipairs(simSurplus.steps) do
        if step.item == "Ingot" then ingotBatchesTotal = ingotBatchesTotal + step.batches end
    end
    equal(ingotBatchesTotal, 2) -- 1 batch for PartA (credits 1 surplus) + 1 batch for PartB (needs 2-1=1)

    -- 4. In-flight pending ETA (totalDeficit == 0, current < target) & met goal (current >= target)
    local snapPending = mkChainSnap()
    snapPending.campById.a.stock.Product = 4
    snapPending.stock.Product = 4
    snapPending.queued.Product = 6
    snapPending.pending.Product = 6
    snapPending.stations[2].queueItem = "Product"
    snapPending.stations[2].queueCount = 6
    snapPending.stations[2].idle = false
    local simInFlightMeas = planner.simulateGoal(snapPending, { campId = "a", itemId = "Product", target = 10 }, {
        getThroughputFn = function(_, _, itemId)
            if itemId == "Product" then return { emaSecPerUnit = 2.5, samples = 2 } end
        end,
    })
    equal(simInFlightMeas.totalDeficit, 0)
    equal(simInFlightMeas.etaConfidence, "measured")
    equal(simInFlightMeas.etaSec, 15) -- ceil(6 * 2.5)
    local simInFlightEst = planner.simulateGoal(snapPending, { campId = "a", itemId = "Product", target = 10 }, { defaultBatchSec = 10 })
    equal(simInFlightEst.etaConfidence, "estimated")
    equal(simInFlightEst.etaSec, 30) -- ceil(6 * (10 / 2))
    local simMet = planner.simulateGoal(snapPending, { campId = "a", itemId = "Product", target = 4 })
    equal(simMet.etaSec, 0)
    equal(simMet.etaConfidence, "measured")

    -- 5. Cyclic recipe termination (A -> B -> A)
    local cCyc = { id = "a", stock = {} }
    local stCyc = { id = "st1", camp = "a", recipes = { rA = true, rB = true }, idle = true, outputCount = 0 }
    local snapCyc = {
        camps = { cCyc }, campById = { a = cCyc }, stock = {}, storage = {},
        stations = { stCyc }, stationIds = { st1 = stCyc },
        recipes = {
            rA = { id = "rA", output = "ItemA", count = 1, materials = { ItemB = 1 } },
            rB = { id = "rB", output = "ItemB", count = 1, materials = { ItemA = 1 } },
        },
        pending = {}, queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {},
    }
    local simCyc = planner.simulateGoal(snapCyc, { campId = "a", itemId = "ItemA", target = 1 })
    equal(simCyc.etaSec, nil)
    equal(simCyc.etaConfidence, "unknown")
    assert(#simCyc.bottlenecks >= 1 and simCyc.bottlenecks[1].kind == "cycle",
        "expected cycle bottleneck, got " .. tostring(simCyc.bottlenecks[1] and simCyc.bottlenecks[1].kind))

    -- 6. nodeBudget termination
    local simBudget = planner.simulateGoal(snap, goal, { nodeBudget = 2 })
    equal(simBudget.etaSec, nil)
    equal(simBudget.etaConfidence, "unknown")
    assert(#simBudget.bottlenecks >= 1 and simBudget.bottlenecks[1].kind == "budget",
        "expected budget bottleneck, got " .. tostring(simBudget.bottlenecks[1] and simBudget.bottlenecks[1].kind))

    -- 7. Blocking bottlenecks (external_conflict, energy, raw_material, syncing)
    local simExt = planner.simulateGoal(snap, goal, { externalOccupied = { bench = true } })
    equal(simExt.etaSec, nil)
    equal(simExt.etaConfidence, "unknown")
    equal(simExt.bottlenecks[1].kind, "external_conflict")

    local snapNoOre = mkChainSnap()
    snapNoOre.campById.c.stock.Ore = 0
    snapNoOre.stock.Ore = 0
    local simRaw = planner.simulateGoal(snapNoOre, goal)
    equal(simRaw.etaSec, nil)
    equal(simRaw.etaConfidence, "unknown")
    equal(simRaw.bottlenecks[1].kind, "raw_material")
    equal(simRaw.bottlenecks[1].item, "Ore")
end)

test("P2.2 dashboard.formatEtaHint (zh-CN & en-US) & Main harness draw(): visible-page-only simulation (<=7 rows), etaHint zero-overlap, 0 steady-state rebuilds, & trace top bottleneck", function()
    -- 1. Unit tests for formatEtaHint
    equal(dashboard.formatEtaHint({ etaSec = 45, etaConfidence = "measured" }, { unitsPerMin = 12.4 }, "zh-CN"), "预计 ~45s · 12/分")
    equal(dashboard.formatEtaHint({ etaSec = 45, etaConfidence = "measured" }, { unitsPerMin = 12.4 }, "en-US"), "ETA ~45s · 12/min")
    equal(dashboard.formatEtaHint({ etaSec = 125, etaConfidence = "estimated" }, { unitsPerMin = 3.5 }, "zh-CN"), "预计 ~2m · 3.5/分 (估)")
    equal(dashboard.formatEtaHint({ etaSec = 125, etaConfidence = "estimated" }, { unitsPerMin = 3.5 }, "en-US"), "ETA ~2m · 3.5/min (est)")
    equal(dashboard.formatEtaHint({ etaSec = 5400, etaConfidence = "partial" }, nil, "zh-CN"), "预计 ~1.5h")
    equal(dashboard.formatEtaHint({ etaSec = 5400, etaConfidence = "partial" }, nil, "en-US"), "ETA ~1.5h")
    equal(dashboard.formatEtaHint({ etaSec = 0, etaConfidence = "measured" }, nil, "zh-CN"), "")
    equal(dashboard.formatEtaHint({ etaSec = nil, etaConfidence = "unknown", bottlenecks = { { kind = "raw_material" } } }, nil, "zh-CN"), "缺基础原料")
    equal(dashboard.formatEtaHint({ etaSec = nil, etaConfidence = "unknown", bottlenecks = { { kind = "raw_material" } } }, nil, "en-US"), "Raw material short")
    equal(dashboard.formatEtaHint({ etaSec = nil, etaConfidence = "unknown", bottlenecks = { { kind = "external_conflict" } } }, nil, "zh-CN"), "设备外部占用中")
    equal(dashboard.formatEtaHint({ etaSec = nil, etaConfidence = "unknown", bottlenecks = { { kind = "external_conflict" } } }, nil, "en-US"), "Station in external use")
    equal(dashboard.formatEtaHint({ etaSec = nil, etaConfidence = "unknown", bottlenecks = { { kind = "energy" } } }, nil, "zh-CN"), "等待供电")
    equal(dashboard.formatEtaHint({ etaSec = nil, etaConfidence = "unknown", bottlenecks = { { kind = "missing_station" } } }, nil, "en-US"), "No compatible station")

    -- 2. Main harness integration: 9 goals (> 7 per page), simulateGoal bounded to visible page rows,
    --    etaHint slot at x=66, y=ry+35, w=668, h=16 with zero overlap & 0 steady-state rebuilds, plus trace top bottleneck
    local origSim = planner.simulateGoal
    local simCallsInDraw = 0
    local simGoalItems = {}
    local firstPreviewIndex, sharedPreviewIndex = nil, true
    planner.simulateGoal = function(snap, g, o)
        if snap.displayOnly then
            firstPreviewIndex = firstPreviewIndex or snap.recipesByOutput
            sharedPreviewIndex = sharedPreviewIndex and firstPreviewIndex ~= nil and firstPreviewIndex == snap.recipesByOutput
        end
        simCallsInDraw = simCallsInDraw + 1
        simGoalItems[#simGoalItems + 1] = g and (g.itemId or g.item) or "?"
        return origSim(snap, g, o)
    end

    local nineRecipes = {}
    local nineUnlocked = {}
    local nineNames = { Ore = "金属矿石", MissingOre = "稀有矿石" }
    local nineStationRecs = {}
    for i = 1, 9 do
        local item = "Item" .. i
        local rec = "rec_" .. i
        -- Item1 needs MissingOre (blocked -> bottleneck trace), Item2..Item9 need Ore (craftable -> ETA!)
        nineRecipes[rec] = {
            Product_Id = item, Product_Count = 1,
            Material1_Id = (i == 1) and "MissingOre" or "Ore", Material1_Count = 2,
        }
        nineUnlocked[rec] = true
        nineNames[item] = "制品" .. i
        nineStationRecs[#nineStationRecs + 1] = rec
    end

    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 500 } } },
        recipes = nineRecipes,
        unlocked = nineUnlocked,
        itemNames = nineNames,
        stations = false,
        preSeed = function(paths)
            local gs = {}
            for i = 1, 9 do
                gs[#gs + 1] = { campId = "*", itemId = "Item" .. i, target = 10, enabled = true }
            end
            assert(require("industrial_goal").write(paths.goalsPath, gs))
        end,
        fixedTime = 1700310000,
    })

    local ok, err = xpcall(function()
        -- Add station 1 capable of rec_2..rec_9 and dedicated station 2 for rec_1 (so rec_1 stays material-blocked even while st1 crafts!)
        local valid = function() return true end
        local asName = function(v) return { ToString = function() return tostring(v) end } end
        local stGuid = { A = 351, B = 0, C = 0, D = 0 }
        local stGuid2 = { A = 352, B = 0, C = 0, D = 0 }
        local rFNames = {}
        for i = 2, #nineStationRecs do rFNames[#rFNames + 1] = asName(nineStationRecs[i]) end
        h.world.stations[1] = {
            _valid = true, _idA = 351, _campGuid = h.world.camps[1].guid,
            _currentRecipe = "None", _remain = 0,
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return h.world.camps[1].guid end,
            GetInstanceId = function() return stGuid end,
            GetModelInstanceId = function() return stGuid end,
            RecipeIds = rFNames,
            GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
            GetRemainCreateNum = function(self) return self._remain end,
            GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
            IsTransportToStorage = function() return true end,
        }
        h.world.stations[2] = {
            _valid = true, _idA = 352, _campGuid = h.world.camps[1].guid,
            _currentRecipe = "None", _remain = 0,
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return h.world.camps[1].guid end,
            GetInstanceId = function() return stGuid2 end,
            GetModelInstanceId = function() return stGuid2 end,
            RecipeIds = { asName(nineStationRecs[1]) },
            GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
            GetRemainCreateNum = function(self) return self._remain end,
            GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
            IsTransportToStorage = function() return true end,
        }

        -- Open panel -> initial preview + draw
        h.pressKey("F10")
        h.runAllDelays()
        equal(h.panel.isOpen(), true)
        assert(simCallsInDraw > 1 and firstPreviewIndex and sharedPreviewIndex,
            "first preview must share one recipe index across visible rows")

        -- Reset counter & trigger a single steady draw via page/mode toggle or click
        simCallsInDraw = 0
        simGoalItems = {}
        h.ph.resetCounts()
        h.clickButtonByText("单次制造") -- redraws current page without changing goals (only 1 draw!)
        -- Must simulate ONLY the 7 visible rows on page 1 (plus at most 1 for the 1 blocked exception trace, NEVER all 9 rows!)
        local uniqueItems = {}
        for _, it in ipairs(simGoalItems) do uniqueItems[it] = true end
        local uniqueCount = 0
        for _ in pairs(uniqueItems) do uniqueCount = uniqueCount + 1 end
        assert(uniqueCount <= 7, "draw() must simulate only visible page rows (<=7), simulated " .. tostring(uniqueCount) .. " distinct items")
        equal(h.ph.counts.clearChildren, 0)
        equal(h.ph.counts.staticConstruct, 0)

        -- Verify etaHint rendered in zh-CN at exact slot geometry (x=66, w=668, h=16) and zero overlap
        local function rectsOverlap(a, b)
            return a.x < (b.x + b.w) and (a.x + a.w) > b.x
                and a.y < (b.y + b.h) and (a.y + a.h) > b.y
        end
        local etaSlots = {}
        local rowTextEls = {}
        for _, s in ipairs(h.ph.activeWidgets()) do
            local cls = s._widget._cls
            if cls:find("TextBlock", 1, true) and s.x == 64 and s.w == 698 and s.h == 16 then
                etaSlots[#etaSlots + 1] = s
            end
            if cls:find("TextBlock", 1, true) and s.y >= 260 and s.y <= 900 and s.x >= 64 and s.x < 900 then
                rowTextEls[#rowTextEls + 1] = s
            end
        end
        assert(#etaSlots >= 6, "expected >= 6 active etaHint slots on page 1, got " .. tostring(#etaSlots))
        equal(h.hasActiveText("预计 ~"), true)
        equal(h.hasActiveText("缺基础原料"), true)
        for i = 1, #rowTextEls do
            for j = i + 1, #rowTextEls do
                assert(not rectsOverlap(rowTextEls[i], rowTextEls[j]),
                    ("Goal row text overlap: (%d,%d,%d,%d '%s') vs (%d,%d,%d,%d '%s')"):format(
                        rowTextEls[i].x, rowTextEls[i].y, rowTextEls[i].w, rowTextEls[i].h, tostring(rowTextEls[i]._widget._text),
                        rowTextEls[j].x, rowTextEls[j].y, rowTextEls[j].w, rowTextEls[j].h, tostring(rowTextEls[j]._widget._text)))
            end
        end

        -- Switch to en-US and verify ETA ~ & Raw material short & 0 steady-state rebuilds
        h.ph.resetCounts()
        h.clickButtonByText("EN")
        h.runAllDelays()
        equal(h.hasActiveText("ETA ~"), true)
        equal(h.hasActiveText("Raw material short"), true)
        equal(h.ph.counts.clearChildren, 0)
        equal(h.ph.counts.staticConstruct, 0)

        -- Verify transition from non-empty etaHint to empty (when a visible goal becomes met) stays 0 rebuilds!
        h.world.stockByCamp[h.world.camps[1].hex].Item2 = 10
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        h.ph.resetCounts()
        h.clickButtonByText("Maintain")
        h.clickButtonByText("One-shot")
        equal(h.ph.counts.clearChildren, 0)
        equal(h.ph.counts.staticConstruct, 0)

        -- Verify exception detail trace surfaces Top bottleneck for blocked Item1
        -- Ensure automation tick produced material diagnostic for Item1, then open exception detail
        h.clickButtonByText("Resume")
        h.runAllDelays()
        h.advanceClock(10)
        h.fireLoop()
        h.runAllDelays()
        assert(h.hasActiveText("Material · "), "expected Material · alert for blocked Item1")
        h.clickButtonByText("Material · ")
        h.runAllDelays()
        equal(h.hasActiveText("Top bottleneck:"), true)
        equal(h.hasActiveText("Raw material short"), true)
    end, debug.traceback)

    planner.simulateGoal = origSim
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("P2.3 game.snapshot & createPreviewStepper: modded recipe validation, BP_FindRow throw retry, throwing station/generator isolation (skippedStations), unknown suitability 99, & label sanitization/cache cap", function()
    game.resetCaches()
    local oldFindAll, oldStaticFind, oldName, oldTime = FindAllOf, StaticFindObject, FName, os.time
    local fakeNow = 1700400000
    os.time = function() return fakeNow end

    local ok, err = xpcall(function()
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        FName = function(s) return { ToString = function() return tostring(s) end } end

        local camp, guild = guid(1), guid(2)
        local base = { IsValid = valid, IsAvailable = valid, GetGroupIdBelongTo = function() return guild end }

        -- 1. Modded recipe rows: fractional valid, NaN/0/neg/Inf invalid, and transient BP_FindRow throw
        local transientFail = true
        local rows = {
            r_frac = { Product_Id = FName("FracOut"), Product_Count = 2.9, Material1_Id = FName("Ore"), Material1_Count = 3.7 },
            r_zero = { Product_Id = FName("ZeroOut"), Product_Count = 0, Material1_Id = FName("Ore"), Material1_Count = 1 },
            r_neg = { Product_Id = FName("NegOut"), Product_Count = -2, Material1_Id = FName("Ore"), Material1_Count = 1 },
            r_nan = { Product_Id = FName("NanOut"), Product_Count = 0 / 0, Material1_Id = FName("Ore"), Material1_Count = 1 },
            r_inf = { Product_Id = FName("InfOut"), Product_Count = math.huge, Material1_Id = FName("Ore"), Material1_Count = 1 },
            r_badmat = { Product_Id = FName("BadMatOut"), Product_Count = 1, Material1_Id = FName("Ore"), Material1_Count = -3 },
            r_nanmat = { Product_Id = FName("NanMatOut"), Product_Count = 1, Material1_Id = FName("Ore"), Material1_Count = 0 / 0 },
            r_trans = { Product_Id = FName("TransOut"), Product_Count = 2, Material1_Id = FName("Ore"), Material1_Count = 1 },
        }
        local rowOrder = { FName("r_frac"), FName("r_zero"), FName("r_neg"), FName("r_nan"), FName("r_inf"), FName("r_badmat"), FName("r_nanmat"), FName("r_trans") }
        local access = {
            IsValid = valid,
            GetRowNames = function() return rowOrder end,
            BP_FindRow = function(_, fn)
                local key = fn:ToString()
                if key == "r_trans" and transientFail then
                    error("transient datatable fault")
                end
                return rows[key]
            end,
        }
        local technology = {
            IsValid = valid,
            IsUnlockCraftRecipe = function() return true end,
            IsDeniedRecipe = function() return false end,
        }

        -- 2. Stations: one throwing custom station, one valid station with unknown suitability enum 99
        local stThrowId, stGoodId = guid(301), guid(302)
        local stThrow = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return camp end,
            GetInstanceId = function() return stThrowId end,
            GetModelInstanceId = function() return stThrowId end,
            RecipeIds = { FName("r_frac") },
            GetCurrentRecipeId = function() error("modded station crash") end,
            GetRemainCreateNum = function() return 0 end,
            GetProductSlot = function() return nil end,
        }
        local stGood = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return camp end,
            GetInstanceId = function() return stGoodId end,
            GetModelInstanceId = function() return stGoodId end,
            RecipeIds = { FName("r_frac"), FName("r_zero"), FName("r_nan"), FName("r_badmat"), FName("r_trans") },
            GetCurrentRecipeId = function() return FName("None") end,
            GetRemainCreateNum = function() return 0 end,
            GetProductSlot = function() return nil end,
            GetWorkeeModule = function()
                return {
                    IsValid = valid,
                    GetWork = function()
                        return {
                            IsValid = valid,
                            GetWorkSuitability = function() return 99 end, -- unknown modded enum
                            AssignLocations = { 1 },
                            AssignRepInfoArray = {
                                Items = {
                                    {
                                        WorkAssign = {
                                            IsValid = valid,
                                            GetWorkSuitability = function() return 99 end,
                                            IsAssigned = function() return false end,
                                        },
                                    },
                                },
                            },
                        }
                    end,
                }
            end,
        }

        -- 3. Generators: one throwing custom generator, one valid generator with negative energy clamped to 0
        local genThrowId, genGoodId = guid(401), guid(402)
        local genThrow = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return camp end,
            GetInstanceId = function() return genThrowId end,
            GetModelInstanceId = function() return genThrowId end,
            GetStoredEnergyAmount = function() error("modded generator crash") end,
        }
        local genGood = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return camp end,
            GetInstanceId = function() return genGoodId end,
            GetModelInstanceId = function() return genGoodId end,
            GetStoredEnergyAmount = function() return -50 end,
            GetMaxEnergyStorage = function() return 500 end,
        }

        local reg = { [301] = stThrow, [302] = stGood, [401] = genThrow, [402] = genGood }
        local context = {
            guild = game.guid(guild),
            pc = { IsValid = valid },
            playerState = { GuildBelongTo = { BaseCampIds = { camp } }, GetTechnologyData = function() return technology end },
            baseManager = { TryGetModel = function(_, _, res) res.OutModel = base; return true end },
            mapManager = {
                FindConcreteModel = function(_, id) return reg[id.A] end,
                FindModel = function() return base end,
            },
        }
        FindAllOf = function(cls)
            if cls == "PalMapObjectConvertItemModel" then return { stThrow, stGood } end
            if cls == "PalMapObjectGenerateEnergyModel" then return { genThrow, genGood } end
            return {}
        end
        local uiLabels = {
            CtrlItem = "Iron\r\n\tIngot",
            PlaceNone = "None",
            PlaceNameNone = "NAME_None",
            PlaceEmpty = "Empty",
            PlaceInvalid = "invalid",
        }
        local uiUtil = {
            IsValid = valid,
            GetItemName = function(_, _, fn, out)
                local k = fn:ToString()
                out.outName = { ToString = function() return uiLabels[k] or ("Item:" .. k) end }
            end,
            GetDisplayNickName = function(_, _, fn, _, out)
                local k = fn:ToString()
                out.OutNickName = { ToString = function() return uiLabels[k] or ("Pal:" .. k) end }
            end,
            GetMapObjectName = function(_, _, fn, out)
                local k = fn:ToString()
                out.outName = { ToString = function() return uiLabels[k] or ("Station:" .. k) end }
            end,
            GetTeamMissionName = function(_, _, fn, out)
                local k = fn:ToString()
                out.OutMissionName = { ToString = function() return uiLabels[k] or ("Mission:" .. k) end }
            end,
        }
        StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then
                return { IsValid = valid, GetItemRecipeDataTableAccess = function() return access end }
            end
            if path == "/Script/Pal.Default__PalUIUtility" then
                return uiUtil
            end
        end

        -- Sync snapshot check
        local snap = game.snapshot(context)
        equal(#snap.stations, 1)
        equal(snap.stations[1].id, game.guid(stGoodId))
        equal(snap.stations[1].workSuitability, nil) -- 99 sanitized to nil!
        equal(snap.recipes.r_frac.count, 2) -- 2.9 floored to 2
        equal(snap.recipes.r_frac.materials.Ore, 3) -- 3.7 floored to 3
        equal(snap.recipes.r_zero, nil)
        equal(snap.recipes.r_neg, nil)
        equal(snap.recipes.r_nan, nil)
        equal(snap.recipes.r_inf, nil)
        equal(snap.recipes.r_badmat, nil)
        equal(snap.recipes.r_nanmat, nil)
        equal(snap.recipeCatalogByOutput.FracOut[1].count, 2)
        equal(snap.recipeCatalogByOutput.ZeroOut, nil)
        equal(snap.recipeCatalogByOutput.NanOut, nil)
        equal(snap.recipeCatalogByOutput.TransOut, nil) -- failed transiently, catalog did NOT abort!
        equal(#snap.generators, 1)
        equal(snap.generators[1].storedEnergy, 0) -- -50 clamped to 0
        equal(snap.generators[1].energyRatio, 0)
        assert((snap.skippedStations or 0) >= 2, "expected skippedStations >= 2 (station + generator), got " .. tostring(snap.skippedStations))

        -- Transient BP_FindRow retry succeeds after retry TTL without resetCaches!
        transientFail = false
        fakeNow = fakeNow + 60
        local snapRetry = game.snapshot(context)
        assert(snapRetry.recipeCatalogByOutput and snapRetry.recipeCatalogByOutput.TransOut ~= nil,
            "expected transient BP_FindRow recipe to load on retry")
        equal(snapRetry.recipeCatalogByOutput.TransOut[1].count, 2)

        -- Preview stepper parity check
        game.resetCaches()
        local stepper = game.createPreviewStepper(context)
        local done, pSnap = false, nil
        for _ = 1, 30 do
            done, pSnap = stepper:step(context, 0)
            if done then break end
        end
        equal(done, true)
        equal(#pSnap.stations, 1)
        equal(pSnap.stations[1].workSuitability, nil)
        equal(#pSnap.generators, 1)
        assert((pSnap.skippedStations or 0) >= 2, "preview skippedStations >= 2, got " .. tostring(pSnap.skippedStations))

        -- 4. Label sanitization (control chars, placeholders) & 2048 cache cap safety
        equal(game.itemLabel(context, "CtrlItem"), "Iron Ingot")
        equal(game.itemLabel(context, "PlaceNone"), "PlaceNone")
        equal(game.itemLabel(context, "PlaceNameNone"), "PlaceNameNone")
        equal(game.itemLabel(context, "PlaceEmpty"), "PlaceEmpty")
        equal(game.itemLabel(context, "PlaceInvalid"), "PlaceInvalid")
        equal(game.itemLabel(context, nil), "")
        equal(game.palLabel(context, "CtrlItem"), "Iron Ingot")
        equal(game.palLabel(context, "PlaceNameNone"), "PlaceNameNone")
        equal(game.stationLabel(context, "CtrlItem"), "Iron Ingot")
        equal(game.stationLabel(context, "PlaceEmpty"), "PlaceEmpty")
        equal(game.missionLabel(context, "CtrlItem"), "Iron Ingot")
        equal(game.missionLabel(context, "PlaceInvalid"), "PlaceInvalid")

        -- Exceed MAX_LABEL_CACHE (2048) safely
        for i = 1, 2100 do
            local key = "ModStation_" .. i
            equal(game.stationLabel(context, key), "Station:" .. key)
        end
        equal(game.stationLabel(context, "ModStation_2100"), "Station:ModStation_2100")
    end, debug.traceback)

    FindAllOf, StaticFindObject, FName, os.time = oldFindAll, oldStaticFind, oldName, oldTime
    game.resetCaches()
    if not ok then error(err, 0) end
end)

test("P2.3 workforce: suitabilityName safe fallback & scanLiveWorkers modded ranks (1..10), clamped craftSpeeds/sanity/stomachRate, currentSuitability 0..13, OffWorkSuitabilityList filtering & name control-char stripping", function()
    -- 1. suitabilityName known + unknown safe fallback
    equal(workforce.suitabilityName(1, "zh-CN"), "生火")
    equal(workforce.suitabilityName(1, "en-US"), "Kindling")
    equal(workforce.suitabilityName(13, "zh-CN"), "牧场")
    equal(workforce.suitabilityName(13, "en-US"), "Farming")
    equal(workforce.suitabilityName(99, "zh-CN"), "工种#99")
    equal(workforce.suitabilityName(99, "en-US"), "Suit #99")
    equal(workforce.suitabilityName(0, "en-US"), "Suit #0")
    equal(workforce.suitabilityName(-3, "zh-CN"), "工种#-3")
    equal(workforce.suitabilityName(1.5, "en-US"), "Suit #1.5")
    assert(type(workforce.suitabilityName(nil, "zh-CN")) == "string")

    -- 2. scanLiveWorkers modded Pal resilience
    local oldFindAll = FindAllOf
    local ok, err = xpcall(function()
        local function valid() return true end
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local campGuid = guid(1)
        local campHex = game.guid(campGuid)
        local contGuid = guid(601)

        local pal1 = {
            IsValid = valid,
            IndividualId = { InstanceId = guid(501) },
            SaveParameter = {
                SlotId = { ContainerId = { ID = contGuid } },
                CharacterID = { ToString = function() return "Mod\tFlame\nPal" end },
                NickName = { ToString = function() return "Flame\r\n\tBoss" end },
                WorkSuitabilityOptionInfo = {
                    OffWorkSuitabilityList = { 1, 99, -2, 0 / 0, 5.5, 13 },
                },
            },
            GetWorkSuitabilityRankWithCharacterRank = function(_, s)
                if s == 1 then return 8 end -- modded Lv.8 preserved
                if s == 5 then return 15 end -- clamped to 10
                if s == 2 then return 0 / 0 end -- NaN ignored
                return 0
            end,
            GetCraftSpeed_withBuff_WorkSuitability = function(_, s)
                if s == 1 then return 250000 end -- clamped to 100000
                if s == 5 then return -50 end -- clamped to 0
                return 100
            end,
            GetSanityValue = function() return 140 end, -- clamped to 100
            GetFullStomachRate = function() return 2.5 end, -- clamped to 1.0
            GetWorkerSick = function() return 0 end,
            GetCurrentWorkSuitability = function() return 99 end, -- out-of-range -> 0
        }
        local pal2 = {
            IsValid = valid,
            IndividualId = { InstanceId = guid(502) },
            SaveParameter = {
                SlotId = { ContainerId = { ID = contGuid } },
                CharacterID = { ToString = function() return "NAME_None" end },
                NickName = { ToString = function() return "Low\nPal" end },
            },
            GetWorkSuitabilityRankWithCharacterRank = function(_, s) return s == 4 and 3 or 0 end,
            GetCraftSpeed_withBuff_WorkSuitability = function() return 100 end,
            GetSanityValue = function() return -10 end, -- clamped to 0
            GetFullStomachRate = function() return -0.5 end, -- clamped to 0
            GetWorkerSick = function() return 0 end,
            GetCurrentWorkSuitability = function() return 4 end,
        }
        local director = {
            IsValid = valid,
            BaseCampId = campGuid,
            CharacterContainer = { IsValid = valid, ID = { ID = contGuid } },
        }
        local campObj = { id = campHex, guid = campGuid, name = "Alpha" }
        local snapshot = {
            camps = { campObj },
            campById = { [campHex] = campObj },
            stations = {},
        }
        FindAllOf = function(cls)
            if cls == "PalBaseCampWorkerDirector" then return { director } end
            if cls == "PalIndividualCharacterParameter" then return { pal1, pal2 } end
            return {}
        end

        local wf = workforce.scanLiveWorkers({}, snapshot)
        equal(wf.readable, true)
        local list = assert(wf.camps[campHex])
        equal(#list, 2)

        local p1, p2w
        for _, w in ipairs(list) do
            if w.instKey == game.guid(guid(501)) then p1 = w
            elseif w.instKey == game.guid(guid(502)) then p2w = w end
        end
        assert(p1 and p2w)
        equal(p1.name, "Flame Boss")
        equal(p1.characterId, "Mod Flame Pal")
        equal(p1.suitabilities[1], 8)
        equal(p1.suitabilities[5], 10)
        equal(p1.suitabilities[2], nil)
        equal(p1.craftSpeeds[1], 100000)
        equal(p1.craftSpeeds[5], 0)
        equal(p1.sanity, 100)
        equal(p1.stomachRate, 1)
        equal(p1.currentSuitability, 0)
        equal(p1.disabled[1], true)
        equal(p1.disabled[13], true)
        equal(p1.disabled[99], nil)
        equal(p1.disabled[5], nil)

        equal(p2w.name, "Low Pal")
        equal(p2w.characterId, "Unknown") -- NAME_None rejected -> safe Unknown fallback
        equal(p2w.sanity, 0)
        equal(p2w.stomachRate, 0)
        equal(p2w.currentSuitability, 4)
    end, debug.traceback)

    FindAllOf = oldFindAll
    if not ok then error(err, 0) end
end)

test("P2.4 journal.observeStationOwnership: recipe_changed (180s), count_jumped (180s), external_takeover (busy + 60s), immutability, cooldown expiry & removed-station pruning", function()
    local own = journal.newOwnershipState()

    -- Tick 1 (t=1000): st1 has tracked seen order (refine_ingot, count=5), st2 has tracked order (count=4), st3 is idle untracked
    local snap1 = {
        stations = {
            { id = "st1", camp = "c1", idle = false, activeRecipe = "refine_ingot", queueCount = 5, outputCount = 0 },
            { id = "st2", camp = "c1", idle = false, activeRecipe = "refine_ingot", queueCount = 4, outputCount = 0 },
            { id = "st3", camp = "c1", idle = true, activeRecipe = nil, queueCount = 0, outputCount = 0 },
            { id = "stUnseen", camp = "c1", idle = false, activeRecipe = "other_rec", queueCount = 2, outputCount = 0 },
        },
        awaiting = {},
    }
    snap1.stationIds = { st1 = snap1.stations[1], st2 = snap1.stations[2], st3 = snap1.stations[3], stUnseen = snap1.stations[4] }
    local deliveries1 = {
        Ingot = { kind = "P", item = "Ingot", first = "st1", second = "c1", recipe = "refine_ingot", count = 5, seen = true },
        Ingot2 = { kind = "P", item = "Ingot2", first = "st2", second = "c1", recipe = "refine_ingot", count = 4, seen = true },
        PendingItem = { kind = "P", item = "PendingItem", first = "stUnseen", second = "c1", recipe = "refine_ingot", count = 2, seen = false },
    }
    local snap1Copy = deepCopyVal(snap1)
    local deliv1Copy = deepCopyVal(deliveries1)

    local ext1, conf1, inter1 = journal.observeStationOwnership(own, snap1, deliveries1, 1000, 180)
    assert(deepEqualVal(snap1, snap1Copy))
    assert(deepEqualVal(deliveries1, deliv1Copy))
    equal(#conf1, 0)
    equal(next(ext1), nil) -- unseen delivery does NOT trigger false recipe_changed!
    equal(next(inter1), nil)

    -- Tick 2 (t=1010): st1 recipe changed externally, st2 queue jumped 4->9, st3 externally taken over!
    local snap2 = {
        stations = {
            { id = "st1", camp = "c1", idle = false, activeRecipe = "craft_nail", queueCount = 3, outputCount = 0 },
            { id = "st2", camp = "c1", idle = false, activeRecipe = "refine_ingot", queueCount = 9, outputCount = 0 },
            { id = "st3", camp = "c1", idle = false, activeRecipe = "craft_sphere", queueCount = 6, outputCount = 0 },
        },
        awaiting = {},
    }
    snap2.stationIds = { st1 = snap2.stations[1], st2 = snap2.stations[2], st3 = snap2.stations[3] }
    local snap2Copy = deepCopyVal(snap2)
    local ext2, conf2, inter2 = journal.observeStationOwnership(own, snap2, deliveries1, 1010, 180)
    assert(deepEqualVal(snap2, snap2Copy))
    assert(deepEqualVal(deliveries1, deliv1Copy))

    equal(#conf2, 3)
    equal(ext2.st1.untilAt, 1010 + 180)
    equal(ext2.st1.conflict.kind, "recipe_changed")
    equal(inter2.Ingot.kind, "recipe_changed")
    equal(inter2.Ingot.expectedRecipe, "refine_ingot")
    equal(inter2.Ingot.actualRecipe, "craft_nail")

    equal(ext2.st2.untilAt, 1010 + 180)
    equal(ext2.st2.conflict.kind, "count_jumped")
    equal(inter2.Ingot2.kind, "count_jumped")

    equal(ext2.st3.untilAt, 1010 + 60)
    equal(ext2.st3.conflict.kind, "external_takeover")
    -- Removed stUnseen pruned from prevStations immediately
    equal(own.prevStations.stUnseen, nil)

    -- Tick 2b (t=1020): Episode deduplication check:
    --   st1 still has same (expectedRecipe="refine_ingot", actualRecipe="craft_nail") -> NO duplicate conflict in newConflicts!
    --   st2 queue drains 9 -> 7 (still > rec.count=4, but NOT > prevQCount=9) -> NO duplicate conflict in newConflicts!
    local snap2b = {
        stations = {
            { id = "st1", camp = "c1", idle = false, activeRecipe = "craft_nail", queueCount = 2, outputCount = 0 },
            { id = "st2", camp = "c1", idle = false, activeRecipe = "refine_ingot", queueCount = 7, outputCount = 0 },
            { id = "st3", camp = "c1", idle = false, activeRecipe = "craft_sphere", queueCount = 5, outputCount = 0 },
        },
        awaiting = {},
    }
    snap2b.stationIds = { st1 = snap2b.stations[1], st2 = snap2b.stations[2], st3 = snap2b.stations[3] }
    local ext2b, conf2b, inter2b = journal.observeStationOwnership(own, snap2b, deliveries1, 1020, 180)
    equal(#conf2b, 0) -- deduplicated! no log spam on steady/draining ticks
    assert(ext2b.st1 ~= nil and ext2b.st2 ~= nil and ext2b.st3 ~= nil, "all 3 stations stay protected")
    equal(inter2b.Ingot.kind, "recipe_changed")
    equal(inter2b.Ingot2.kind, "count_jumped")

    -- Tick 2c (t=1030): Player jumps st2 queue AGAIN (7 -> 11) -> NEW count_jumped conflict emitted!
    local snap2c = {
        stations = {
            { id = "st1", camp = "c1", idle = false, activeRecipe = "craft_nail", queueCount = 2, outputCount = 0 },
            { id = "st2", camp = "c1", idle = false, activeRecipe = "refine_ingot", queueCount = 11, outputCount = 0 },
            { id = "st3", camp = "c1", idle = false, activeRecipe = "craft_sphere", queueCount = 4, outputCount = 0 },
        },
        awaiting = {},
    }
    snap2c.stationIds = { st1 = snap2c.stations[1], st2 = snap2c.stations[2], st3 = snap2c.stations[3] }
    local ext2c, conf2c = journal.observeStationOwnership(own, snap2c, deliveries1, 1030, 180)
    equal(#conf2c, 1)
    equal(conf2c[1].kind, "count_jumped")
    equal(conf2c[1].station, "st2")
    equal(ext2c.st2.untilAt, 1030 + 180)

    -- Tick 3 (t=1100): st3 is STILL busy (past 1070 takeover cooldown) -> stays in extMap while busy;
    -- st1 is removed/dismantled (still inside 180s cooldown until 1190) -> prevStations.st1 pruned
    local snap3 = {
        stations = {
            { id = "st2", camp = "c1", idle = true, activeRecipe = nil, queueCount = 0, outputCount = 0 },
            { id = "st3", camp = "c1", idle = false, activeRecipe = "craft_sphere", queueCount = 2, outputCount = 0 },
        },
        awaiting = {},
    }
    snap3.stationIds = { st2 = snap3.stations[1], st3 = snap3.stations[2] }
    local ext3, conf3 = journal.observeStationOwnership(own, snap3, {}, 1100, 180)
    equal(#conf3, 0) -- no duplicate conflict while same external recipe continues
    assert(ext3.st3 ~= nil, "st3 must remain externally occupied while still busy")
    equal(ext3.st3.untilAt, 1100 + 60)
    equal(own.prevStations.st1, nil) -- removed station pruned from prevStations

    -- Tick 4 (t=1120): st3 becomes idle -> remains in cooldown until 1160
    local snap4 = {
        stations = {
            { id = "st2", camp = "c1", idle = true, activeRecipe = nil, queueCount = 0, outputCount = 0 },
            { id = "st3", camp = "c1", idle = true, activeRecipe = nil, queueCount = 0, outputCount = 0 },
        },
        awaiting = {},
    }
    snap4.stationIds = { st2 = snap4.stations[1], st3 = snap4.stations[2] }
    local ext4 = journal.observeStationOwnership(own, snap4, {}, 1120, 180)
    assert(ext4.st3 ~= nil, "st3 must stay protected during 60s post-idle cooldown")

    -- Tick 5 (t=1220): all cooldowns expired (1160, 1190, 1210 <= 1220) -> cleanly pruned!
    local ext5 = journal.observeStationOwnership(own, snap4, {}, 1220, 180)
    equal(next(ext5), nil)
    equal(next(own.externalUntil), nil)
    equal(next(own.conflicts), nil)

    -- 6. Review fix: journal.observe confirmed-stock reconciliation when player starts a different recipe immediately
    local recConfirmed = {
        kind = "P", item = "Ingot", first = "st1", second = "c1",
        recipe = "refine_ingot", count = 5, baseline = 10, seen = true,
        storageKey = "chest_sig_1",
    }
    local stSwitched = {
        id = "st1", camp = "c1", idle = false, activeRecipe = "craft_nail",
        queueItem = "Nail", queueCount = 3, outputItem = nil, outputCount = 0,
    }
    local snapConfirmed = {
        campById = { c1 = { id = "c1", storageKey = "chest_sig_1", stock = { Ingot = 15 } } },
        stationIds = { st1 = stSwitched },
        stations = { stSwitched },
    }
    local obsState, obsMissing = journal.observe(recConfirmed, snapConfirmed, 1300)
    equal(obsState, "received")
    equal(obsMissing, 0)

    -- Unconfirmed stock (received=2 < count=5) with switched recipe MUST NOT falsely reconcile as received!
    local recUnconfirmed = {
        kind = "P", item = "Ingot", first = "st1", second = "c1",
        recipe = "refine_ingot", count = 5, baseline = 10, seen = true,
        storageKey = "chest_sig_1",
    }
    local snapUnconfirmed = {
        campById = { c1 = { id = "c1", storageKey = "chest_sig_1", stock = { Ingot = 12 } } },
        stationIds = { st1 = stSwitched },
        stations = { stSwitched },
    }
    local obsState2, obsMissing2 = journal.observe(recUnconfirmed, snapUnconfirmed, 1300)
    assert(obsState2 ~= "received", "unconfirmed stock with switched recipe must not reconcile as received")
    equal(obsMissing2, 3)
end)

test("P2.4 planner & workforceOpt externalOccupied handling: alternate idle routing, external_conflict diagnostic, collectMissingMaterials raw demand preservation, & skipRpc = true", function()
    local c1 = { id = "c1", stock = { Ore = 40 } }
    local st1 = { id = "st1", camp = "c1", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1, maxWorkers = 1 }
    local st2 = { id = "st2", camp = "c1", recipes = { refine = true }, idle = true, outputCount = 0, workSuitability = 1, maxWorkers = 1 }
    local snap = {
        camps = { c1 }, campById = { c1 = c1 }, stock = { Ore = 40 }, storage = {},
        stations = { st1, st2 }, stationIds = { st1 = st1, st2 = st2 },
        recipes = { refine = { id = "refine", output = "Ingot", count = 1, materials = { Ore = 2 } } },
        pending = {}, queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {},
    }
    local goalList = { { id = "c1:Ingot", campId = "c1", itemId = "Ingot", target = 5, enabled = true } }

    -- 1. Planner routes to alternate idle station st2 when st1 is externally occupied
    local actAlt = assert(planner.nextForGoals(snap, goalList, nil, nil, {
        externalOccupied = { st1 = { untilAt = 9999 } },
    }))
    equal(actAlt.kind, "produce")
    equal(actAlt.station.id, "st2")

    -- 2. Planner returns nil + external_conflict diagnostic when ALL stations are externally occupied
    local actAll, whyAll = planner.nextForGoals(snap, goalList, nil, nil, {
        externalOccupied = { st1 = true, st2 = true },
    })
    equal(actAll, nil)
    assert(whyAll ~= nil and whyAll.code == "external_conflict", "expected external_conflict, got " .. tostring(whyAll and whyAll.code))

    -- 3. collectMissingMaterials preserves raw material demand even when station is externally occupied
    c1.stock.Ore = 0
    snap.stock.Ore = 0
    local missing = planner.collectMissingMaterials(snap, goalList, {
        externalOccupied = { st1 = true, st2 = true },
    })
    assert((missing.Ore or 0) > 0, "expected Ore raw material demand preserved while stations externally occupied")

    -- 4. workforceOpt.dispatchPlan drops modManaged with skipRpc=true, reason="external_conflict" and skips external stations/generators/gatherers/ranches
    local wfOpt = require("industrial_workforce_opt")
    local stActive = {
        id = "st1", camp = "c1", campGuid = { A = 1 }, workGuid = { A = 701 },
        idle = false, queueCount = 5, workSuitability = 1, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local genExt = {
        id = "gen1", camp = "c1", campGuid = { A = 1 }, workGuid = { A = 702 },
        energyRatio = 0.1, workSuitability = 4, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local gathExt = {
        id = "g1", camp = "c1", campGuid = { A = 1 }, workGuid = { A = 703 },
        kind = "gatherer", productItem = "Ore", isWorkable = true, workSuitability = 8, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local ranchExt = {
        id = "r1", camp = "c1", campGuid = { A = 1 }, workGuid = { A = 704 },
        kind = "ranch", workSuitability = 13, maxWorkers = 1, assignedWorkers = 0, fixedWorkers = 0,
    }
    local snapWf = {
        camps = { { id = "c1", guid = { A = 1 } } },
        stations = { stActive },
        generators = { genExt },
        gatherers = { gathExt },
        ranches = { ranchExt },
    }
    local wfLive = {
        readable = true,
        camps = {
            c1 = {
                { instKey = "pal1", name = "FirePal", suitabilities = { [1] = 4, [4] = 4, [8] = 4, [13] = 4 }, craftSpeeds = { [1] = 200 }, palIdTable = { InstanceId = { A = 1 } }, characterId = "CowPal" },
                { instKey = "pal2", name = "SparePal", suitabilities = { [1] = 3, [4] = 3, [8] = 3, [13] = 3 }, craftSpeeds = { [1] = 150 }, palIdTable = { InstanceId = { A = 2 } }, characterId = "CowPal" },
            },
        },
    }
    local modManaged = {
        pal1 = {
            instKey = "pal1", palName = "FirePal", stationId = "st1",
            campGuid = { A = 1 }, workGuid = { A = 701 }, palIdTable = { InstanceId = { A = 1 } },
            assignedAt = 1000,
        },
    }
    local dPlan = wfOpt.dispatchPlan(snapWf, wfLive, modManaged, {}, {
        now = 1005, -- even inside dwell window, external_conflict immediately drops tracking with skipRpc=true!
        palAutoDispatch = true,
        missingMaterials = { Ore = 10, Milk = 5 },
        externalOccupied = { st1 = true, gen1 = true, g1 = true, r1 = true },
    })
    equal(#dPlan.unassigns, 1)
    equal(dPlan.unassigns[1].instKey, "pal1")
    equal(dPlan.unassigns[1].skipRpc, true)
    equal(dPlan.unassigns[1].reason, "external_conflict")
    equal(#dPlan.assigns, 0) -- NEVER assigns to externally occupied station/generator/gatherer/ranch!
end)

test("P2.4 Main harness E2E: external recipe_changed fail-closed (manual=true, reasonCode='external_conflict'), ZERO cancelOrder/unassignWorker calls, alternate routing & warn severity + 避让/Yield + palPlanNote", function()
    local wfMod = require("industrial_workforce")
    local origScan = wfMod.scanLiveWorkers
    local origAssign = game.assignWorker
    local origUnassign = game.unassignWorker
    local origCancel = game.cancelOrder

    -- Part A: External recipe_changed on tracked order -> manual=true, reasonCode="external_conflict", 0 cancelOrder, 0 unassignWorker, palPlanNote yield count
    do
        local wallTime = 1700500000
        local cancelCalls, unassignCalls, assignCalls = 0, 0, 0
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 40, Ingot = 0 } } },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = true
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 10, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local alphaHex = h.world.camps[1].hex
            local st1 = h.world.stations[1]
            local workGuid = { A = 711, B = 0, C = 0, D = 0 }
            local currentAssignedId = nil
            st1.GetWorkeeModule = function()
                return {
                    IsValid = function() return true end,
                    CannotApproachByWork = function() return false end,
                    GetWork = function()
                        return {
                            IsValid = function() return true end,
                            GetId = function() return workGuid end,
                            CurrentState = 1,
                            AssignableFixedType = 0,
                            AssignLocations = { 1 },
                            AssignRepInfoArray = {
                                Items = {
                                    {
                                        WorkAssign = {
                                            IsValid = function() return true end,
                                            GetWorkSuitability = function() return 1 end,
                                            IsAssigned = function() return currentAssignedId ~= nil end,
                                            GetAssignedIndividualId = function() return currentAssignedId end,
                                        },
                                    },
                                },
                            },
                        }
                    end,
                }
            end

            local palId1 = { A = 11, B = 0, C = 0, D = 0 }
            wfMod.scanLiveWorkers = function()
                return {
                    readable = true,
                    camps = {
                        [alphaHex] = {
                            { instKey = game.guid(palId1), name = "FirePal", suitabilities = { [1] = 4 }, craftSpeeds = { [1] = 200 }, palIdTable = { InstanceId = palId1 } },
                        },
                    },
                }
            end
            game.assignWorker = function(_, _, _, palId)
                assignCalls = assignCalls + 1
                currentAssignedId = { InstanceId = palId.InstanceId }
                return true
            end
            game.unassignWorker = function()
                unassignCalls = unassignCalls + 1
                return true
            end
            game.cancelOrder = function(...)
                cancelCalls = cancelCalls + 1
                return origCancel(...)
            end

            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()

            -- Tick 1: starts refine_ingot on st1 and dispatches FirePal
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(st1._currentRecipe, "refine_ingot")
            equal(assignCalls, 1)

            -- Tick 2: order is observed (rec.seen = true)
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()
            equal(unassignCalls, 0)
            equal(cancelCalls, 0)

            -- External player overwrites st1's queue with craft_nail (Ingot stock still 0 < ordered count!)
            st1._currentRecipe = "craft_nail"
            st1._remain = 4

            -- Tick 3: observeStationOwnership detects recipe_changed -> marks manual=true, reasonCode="external_conflict",
            -- drops modManaged tracking with skipRpc=true (0 unassignWorker RPCs!), NEVER cancels foreign order!
            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()

            equal(cancelCalls, 0)
            equal(st1._cancelCalls or 0, 0)
            equal(unassignCalls, 0)
            equal(st1._currentRecipe, "craft_nail") -- untouched!

            -- Verify persisted journal has manual = true (fail-closed)
            local persistedOrders = assert(journal.read(h.ordersPath))
            assert(persistedOrders.Ingot ~= nil, "expected persisted Ingot order in journal")
            equal(persistedOrders.Ingot.manual, true)

            -- Verify UI review modal displays external_conflict reason copy & palPlanNote displays yield count (zh-CN & en-US)
            equal(h.hasActiveText("避让 1 台外部设备"), true)
            h.clickButtonByText("待核验")
            h.runAllDelays()
            equal(h.hasActiveText("外部占用避让"), true)
            equal(h.hasActiveText("设备订单被外部改写"), true)

            -- Close review modal via Escape, switch to EN, verify EN palPlanNote yield count
            h.pressKey("ESCAPE")
            h.runAllDelays()
            h.clickButtonByText("EN")
            h.runAllDelays()
            equal(h.hasActiveText("Yielding 1 ext station(s)"), true)

            -- Verify deleting the goal ALSO never cancels or unassigns the externally occupied station!
            h.clickButtonByText("Del")
            h.runAllDelays()
            equal(cancelCalls, 0)
            equal(st1._cancelCalls or 0, 0)
            equal(unassignCalls, 0)
        end, debug.traceback)
        wfMod.scanLiveWorkers = origScan
        game.assignWorker = origAssign
        game.unassignWorker = origUnassign
        game.cancelOrder = origCancel
        h.cleanup()
        if not ok then error("Part A (external recipe_changed): " .. err, 0) end
    end

    -- Part B: External takeover -> automatic routing to alternate idle station, vs all-occupied warn severity + 避让 · / Yield ·
    do
        local wallTime = 1700510000
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 40, Ingot = 0 } } },
            preSeed = function(paths)
                local config = require("industrial_config")
                local cfg = config.defaults()
                cfg.palAutoDispatch = false
                assert(config.write(paths.configPath, cfg))
                assert(require("industrial_goal").write(paths.goalsPath, {
                    { campId = paths.world.camps[1].hex, itemId = "Ingot", target = 5, enabled = true },
                }))
            end,
            fixedTime = function() return wallTime end,
        })
        local ok, err = xpcall(function()
            local valid = function() return true end
            local asName = function(v) return { ToString = function() return tostring(v) end } end
            local st1 = h.world.stations[1]
            -- External player occupies st1 BEFORE mod starts!
            st1._currentRecipe = "craft_nail"
            st1._remain = 5

            -- Case B1: ONLY st1 exists (all stations externally occupied) -> warn severity + "避让 · " / "Yield · "
            h.pressKey("F10")
            h.runAllDelays()
            h.clickButtonByText("继续运行")
            h.runAllDelays()

            wallTime = wallTime + 10
            h.advanceClock(10)
            h.fireLoop()
            h.runAllDelays()

            equal(st1._currentRecipe, "craft_nail") -- never touched!
            equal(h.hasActiveText("避让 · "), true)
            equal(h.hasActiveText("避让 1 台外部设备"), true)
            -- Verify warn severity color (amber palette.warning {0.95, 0.72, 0.25}, NOT danger red {0.95, 0.35, 0.35}) on alert title!
            local foundWarnTitle = false
            for _, s in ipairs(h.ph.activeWidgets()) do
                local w = s._widget
                if w._cls:find("TextBlock", 1, true) and tostring(w._text or ""):find("避让 · ", 1, true) then
                    local c = w._color and (w._color.SpecifiedColor or w._color)
                    assert(c and c.G and c.G > 0.6, "expected amber warn color for external_conflict alert, got G=" .. tostring(c and c.G))
                    foundWarnTitle = true
                    break
                end
            end
            assert(foundWarnTitle, "expected warn-colored 避让 · alert title")

            -- Switch to EN and verify "Yield · " & "Yielding 1 ext station(s)"
            h.clickButtonByText("EN")
            h.runAllDelays()
            equal(h.hasActiveText("Yield · "), true)
            equal(h.hasActiveText("Yielding 1 ext station(s)"), true)

            -- Case B2: Add alternate idle station st2 -> mod automatically routes Ingot order to st2 while yielding st1!
            local st2Guid = { A = 302, B = 0, C = 0, D = 0 }
            local st2 = {
                _valid = true, _idA = 302, _campGuid = h.world.camps[1].guid,
                _currentRecipe = "None", _remain = 0,
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return h.world.camps[1].guid end,
                GetInstanceId = function() return st2Guid end,
                GetModelInstanceId = function() return st2Guid end,
                RecipeIds = { asName("refine_ingot"), asName("craft_nail") },
                GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
                GetRemainCreateNum = function(self) return self._remain end,
                GetProductSlot = function() return { IsValid = valid, StackCount = 0 } end,
                IsTransportToStorage = function() return true end,
            }
            h.world.stations[2] = st2
            wallTime = wallTime + 25
            h.advanceClock(25)
            h.fireLoop()
            h.runAllDelays()
            equal(st1._currentRecipe, "craft_nail") -- st1 still untouched!
            equal(st2._currentRecipe, "refine_ingot") -- routed automatically to idle st2!
        end, debug.traceback)
        h.cleanup()
        if not ok then error("Part B (external takeover & alternate routing): " .. err, 0) end
    end
end)

test("Candidate ranking invalidates when stock presence or a gatherer product changes", function()
    local h = newMainHarness({
        camps = {
            { name = "Alpha", stock = { AxZ = 1 } },
            { name = "Beta", stock = { AxZ = 1, AyZ = 1 } },
        },
        recipes = {}, stations = false,
    })
    local originalShow = h.panel.show
    local candidates
    h.panel.show = function(context, data)
        if data.content then candidates = data.content.candidates end
        return originalShow(context, data)
    end
    local ok, err = xpcall(function()
        local alpha = h.world.camps[1]
        local product = "OldGather"
        local id = { A = 801, B = 0, C = 0, D = 0 }
        h.world.gatherers[1] = {
            _valid = true, _idA = id.A,
            IsValid = function() return true end,
            GetBaseCampIdBelongTo = function() return alpha.guid end,
            GetInstanceId = function() return id end,
            GetModelInstanceId = function() return id end,
            GetProductItemId = function()
                local current = product
                return { ToString = function() return current end }
            end,
        }
        h.pressKey("F10")
        h.runAllDelays()
        equal(candidates[1].id, "AxZ")
        equal(candidates[1].stock, 1)
        equal(candidates[3].id, "OldGather")

        h.world.stockByCamp[alpha.hex] = { AyZ = 2 }
        h.advanceClock(16)
        h.fireLoop()
        h.runAllDelays()
        equal(candidates[1].id, "AyZ")
        equal(candidates[1].stock, 2)

        product = "NewGather"
        h.advanceClock(16)
        h.fireLoop()
        h.runAllDelays()
        equal(candidates[3].id, "NewGather")
    end, debug.traceback)
    h.panel.show = originalShow
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("ETA re-simulates on the same snapshot when the local-only production scope changes", function()
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 20 } }, { name = "Beta" } },
        preSeed = function(paths)
            local config = require("industrial_config")
            local cfg = config.defaults()
            cfg.remoteDispatch = false
            assert(config.write(paths.configPath, cfg))
            assert(paths.goalMod.write(paths.goalsPath, { { campId = "*", itemId = "Ingot", target = 1 } }))
        end,
    })
    local originalSim = planner.simulateGoal
    local lastSimSnapshot, lastSimCamp, simCalls
    simCalls = 0
    planner.simulateGoal = function(snap, goal, opts)
        lastSimSnapshot, lastSimCamp = snap, opts.onlyCamp
        simCalls = simCalls + 1
        return originalSim(snap, goal, opts)
    end
    local ok, err = xpcall(function()
        h.pressKey("F10")
        h.runAllDelays()
        equal(lastSimCamp, h.world.camps[1].hex)
        local firstSnapshot, firstCalls = lastSimSnapshot, simCalls

        h.clickButtonByText("单次制造")
        h.runAllDelays()
        equal(simCalls, firstCalls)

        h.world.currentCampIndex = 2
        h.clickButtonByText("维持库存")
        h.runAllDelays()
        equal(lastSimCamp, h.world.camps[2].hex)
        equal(lastSimSnapshot, firstSnapshot)
    end, debug.traceback)
    planner.simulateGoal = originalSim
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Gatherer collects a newly missing ingredient before the idle throttle expires", function()
    local wallTime = 1700450000
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 2 } } },
        preSeed = function(paths)
            assert(paths.goalMod.write(paths.goalsPath, { { campId = "*", itemId = "Ingot", target = 1 } }))
        end,
        fixedTime = function() return wallTime end,
    })
    local originalSnapshot = game.snapshot
    local originalCollect = game.collectStationOutput
    local originalNext = planner.nextForGoals
    local collects = 0
    game.snapshot = function(context)
        local snap = originalSnapshot(context)
        snap.gatherers = { {
            id = "gatherer", camp = h.world.camps[1].hex, kind = "gatherer", model = {},
            outputCount = 10, outputItem = "Ore", productItem = "Ore",
        } }
        return snap
    end
    game.collectStationOutput = function(_, _, station, opts)
        equal(station.outputItem, "Ore")
        local function id(n) return game.guid({ A = n, B = 0, C = 0, D = 0 }) end
        opts.onBeforeRpc("Ore", 10, { source = id(799), destination = id(798), ticket = id(797),
            slot = 0, beforeSource = 10, beforeDestination = 0 })
        collects = collects + 1
        return 10, "Ore"
    end
    planner.nextForGoals = function() return nil, { message = "Waiting" } end
    local ok, err = xpcall(function()
        local function tick()
            wallTime = wallTime + 8
            h.advanceClock(8)
            h.fireLoop()
            h.runAllDelays()
        end
        h.pressKey("F10")
        h.runAllDelays()
        h.clickButtonByText("继续运行")
        h.runAllDelays()
        tick()
        equal(collects, 1)
        tick()
        equal(collects, 1)

        h.world.stockByCamp[h.world.camps[1].hex].Ore = 0
        tick()
        equal(collects, 2)
    end, debug.traceback)
    planner.nextForGoals = originalNext
    game.collectStationOutput = originalCollect
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("Expedition auto-claims in the background, verifies both inventories and reads native Ready without F", function()
    local journal = require("industrial_journal")
    local now = 1700550100
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = {} } },
        fixedTime = function() return now end,
        preSeed = function(paths)
            local config = require("industrial_config")
            local cfg = config.defaults()
            cfg.palAutoDispatch = false
            assert(config.write(paths.configPath, cfg))
        end,
    })
    local ok, err = xpcall(function()
        local camp = h.world.camps[1]
        local function valid() return true end
        local stationId = { A = 803, B = 0, C = 0, D = 0 }
        local sourceId = { ID = { A = 804, B = 0, C = 0, D = 0 } }
        local reward = {
            IsValid = valid, StackCount = 4, ItemId = { StaticId = FName("Ore") },
            GetSlotId = function() return { ContainerId = sourceId, SlotIndex = 0 } end,
        }
        local source = {
            IsValid = valid, ItemSlotArray = { reward },
            GetId = function() return sourceId end,
            GetItemStackCount64 = function() return reward.StackCount end,
        }
        local model = {
            _idA = stationId.A, _valid = true, IsValid = valid, State = 2,
            GetBaseCampIdBelongTo = function() return camp.guid end,
            GetInstanceId = function() return stationId end,
            GetModelInstanceId = function() return stationId end,
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return source end }
            end,
        }
        h.world.expeditions[1] = model
        local moves, resultMode = 0, "partial"
        h.controls.moveRequest = function(_, _, _, slots)
            moves = moves + 1
            local records = assert(journal.read(h.ordersPath))
            assert(records[false] and records[false].manual, "intent must exist on disk before native movement")
            equal(records[false].item, "Ore")
            equal(records[false].first, camp.hex)
            equal(records[false].second, camp.hex)
            equal(records[false].count, slots[1].Num)
            equal(records[false].baseline, h.world.stockByCamp[camp.hex].Ore or 0)
            local proof = assert(records[false].move, "the expedition move must persist its original ticket")
            assert(journal.validMoveEvidence(proof))
            equal(proof.source, game.guid(sourceId.ID))
            equal(proof.slot, 0)
            equal(proof.beforeSource, reward.StackCount)
            equal(proof.beforeDestination, h.world.stockByCamp[camp.hex].Ore or 0)
            assert(records[false].storageKey:find(game.guid(sourceId.ID), 1, true))
            equal(slots[1].SlotId.ContainerId, sourceId)
            if resultMode == "uncertain" then return end
            local moved = resultMode == "partial" and 2 or slots[1].Num
            reward.StackCount = reward.StackCount - moved
            local stock = h.world.stockByCamp[camp.hex]
            stock.Ore = (stock.Ore or 0) + moved
            if reward.StackCount == 0 then model.State = 1 end
        end
        local function tick(sec)
            now = now + sec
            h.advanceClock(sec)
            h.fireLoop()
            h.runAllDelays()
        end
        h.pressKey("F10")
        h.runAllDelays()
        h.clickButtonByText("继续运行")
        model.State = 3
        tick(25)
        equal(moves, 0)
        h.clickButtonByText("远征自动：关")
        h.pressKey("F10")
        assert(not h.panel.isOpen())
        tick(8)
        equal(moves, 1)
        equal(reward.StackCount, 2)
        equal(assert(journal.read(h.ordersPath))[false], nil)

        resultMode = "finish"
        tick(8)
        equal(moves, 2)
        equal(h.world.stockByCamp[camp.hex].Ore, 4)
        tick(8)
        h.pressKey("F10")
        h.runAllDelays()
        assert(h.hasActiveText("1 空闲"), "station should become Ready without a native panel interaction")

        resultMode = "uncertain"
        model.State, reward.StackCount = 3, 3
        tick(25)
        equal(moves, 3)
        assert(assert(journal.read(h.ordersPath))[false], "uncertain requests must leave the durable intent")
        assert(h.hasActiveText("远征奖励待核验"), "the pending transfer must be visible immediately")
        h.fireLoadMapPre()
        tick(25)
        h.pressKey("F10")
        h.runAllDelays()
        tick(25)
        equal(moves, 3)
        assert(h.hasActiveText("远征奖励待核验"), "the pending transfer must be visible after reloading")
        equal(h.world.stockByCamp[camp.hex].Ore, 4)
        equal(reward.StackCount, 3)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)


test("v1.0.1 external transfer queued on disk before acceptance, restores after reload and never repeats a sent ticket", function()
    local wall = 1700059000
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50 } }, { name = "Beta", stock = { Ore = 1 } } },
        fixedTime = function() return wall end,
    })
    local originalMove = game.move
    local ok, err = xpcall(function()
        local alpha, beta = h.world.camps[1], h.world.camps[2]
        local function tick()
            wall = wall + 25
            h.advanceClock(25); h.fireLoop(); h.runAllDelays()
        end
        local function atStart()
            h.pressKey("F10"); h.runAllDelays()
        end
        atStart()
        local req = { sourceMod = "test_transport", idempotencyKey = "split-1",
            sourceCamp = alpha.hex, destCamp = beta.hex, itemId = "Ore", amount = 10 }
        local env = _G.PalIndustrialService.RequestTransfer(req)
        assert(env.ok, env.error and env.error.code)
        local id = env.data.transferRequestId
        local _, _, onDisk = journal.read(h.ordersPath)
        equal(onDisk.requests[id].status, "queued")
        local calls = 0
        game.move = function(_, _, action, before)
            equal(action.amount, 10)
            before(4, { source = game.guid({ A = 91, B = 0, C = 0, D = 0 }),
                destination = game.guid({ A = 92, B = 0, C = 0, D = 0 }),
                ticket = game.guid({ A = 93, B = 0, C = 0, D = 0 }), slot = 0,
                beforeSource = 50, beforeDestination = 1 })
            local orders, _, inFlight = journal.read(h.ordersPath)
            equal(inFlight.requests[id].status, "moving")
            equal(orders[false].transferRequestId, id)
            assert(journal.validMoveEvidence(orders[false].move))
            calls = calls + 1
            return false, "delayed native result"
        end
        h.fireLoadMapPre()
        atStart()
        tick()
        equal(calls, 1)
        local orders, _, delayed = journal.read(h.ordersPath)
        equal(delayed.requests[id].status, "unconfirmed")
        equal(orders[false].manual, true)
        h.fireLoadMapPre()
        atStart()
        tick()
        equal(calls, 1)
        local replay = _G.PalIndustrialService.RequestTransfer(req)
        assert(replay.ok, replay.error and replay.error.code)
        equal(replay.data.transferRequestId, id)
        equal(replay.data.deduplicated, true)
        equal(replay.data.status, "unconfirmed")
    end, debug.traceback)
    game.move = originalMove
    h.cleanup()
    if not ok then error(err, 0) end
end)


test("v1.0.1 a missing result after a durable send does not overwrite the first hold with the next dispatch", function()
    local h = newMainHarness({ camps = {
        { name = "Alpha", stock = { Ore = 50 } }, { name = "Beta", stock = { Ore = 1 } },
    } })
    local original = game.move
    local ok, err = xpcall(function()
        h.pressKey("F10"); h.runAllDelays()
        local api = _G.PalIndustrialService
        local function request(key)
            local res = api.RequestTransfer({ sourceMod = "test_nil_reply", sourceCamp = h.world.camps[1].hex,
                destCamp = h.world.camps[2].hex, itemId = "Ore", amount = 2, idempotencyKey = key })
            assert(res.ok, res.error and res.error.code)
            return res.data.transferRequestId
        end
        local first, second = request("first"), request("second")
        local calls = 0
        game.move = function(_, _, _, before)
            calls = calls + 1
            local function guid(n) return game.guid({ A = n, B = 0, C = 0, D = 0 }) end
            before(2, { source = guid(71), destination = guid(72), slot = 0, ticket = guid(73),
                beforeSource = 50, beforeDestination = 1 })
            return nil, "missing acknowledgement"
        end
        h.advanceClock(25); h.fireLoop(); h.runAllDelays()
        equal(calls, 1)
        local records, _, state = journal.read(h.ordersPath)
        equal(records[false].transferRequestId, first)
        equal(state.requests[first].status, "unconfirmed")
        equal(state.requests[second].status, "queued")
    end, debug.traceback)
    game.move = original
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("v1.0.1 corrupt demand or reservation files block all production service mutations after profile bootstrap", function()
    for _, stem in ipairs({ "demands", "reservations" }) do
        local corruptPath
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 50 } }, { name = "Beta", stock = {} } },
            preSeed = function(paths)
                corruptPath = paths.tempBase .. "\\" .. stem .. "-" .. paths.profile .. ".tsv"
                local f = assert(io.open(corruptPath, "wb")); assert(f:write("corrupt\n")); assert(f:close())
            end,
        })
        local ok, err = xpcall(function()
            h.pressKey("F10"); h.runAllDelays()
            local api = _G.PalIndustrialService
            local denied = api.SubmitDemand({ sourceMod = "test_corruption", itemId = "Ore", quantity = 2 })
            equal(denied.ok, false); equal(denied.error.code, "persistence_failed")
            local transfer = api.RequestTransfer({ sourceMod = "test_corruption", sourceCamp = h.world.camps[1].hex,
                destCamp = h.world.camps[2].hex, itemId = "Ore", amount = 1 })
            equal(transfer.ok, false); equal(transfer.error.code, "persistence_failed")
            h.advanceClock(25); h.fireLoop(); h.runAllDelays()
            local f = assert(io.open(corruptPath, "rb")); equal(f:read("*a"), "corrupt\n"); f:close()
        end, debug.traceback)
        h.cleanup()
        if not ok then error(err, 0) end
    end
end)


test("v1.0.1 a verified partial transfer recovers after its demand write without repeating credit or the RPC", function()
    local wall = 1700062000
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50 } }, { name = "Beta", stock = { Ore = 1 } } },
        fixedTime = function() return wall end,
    })
    local originalMove, originalWrite = game.move, journal.write
    local ok, err = xpcall(function()
        local alpha, beta = h.world.camps[1].hex, h.world.camps[2].hex
        local function open() h.pressKey("F10"); h.runAllDelays() end
        local function tick() wall = wall + 25; h.advanceClock(25); h.fireLoop(); h.runAllDelays() end
        open()
        local api = _G.PalIndustrialService
        local function demandFrom(src)
            local result = api.SubmitDemand({ sourceMod = src, itemId = "Ore", quantity = 10,
                mode = "batch", deliveryCamp = beta })
            assert(result.ok, result.error and result.error.code)
            return result.data.demandId
        end
        local other, linked = demandFrom("test_other"), demandFrom("test_linked")
        local calls = 0
        game.move = function(_, _, action, before)
            local function guid(i) return game.guid({ A = i, B = 0, C = 0, D = 0 }) end
            calls = calls + 1
            equal(action.amount, calls == 1 and 10 or 6)
            local qty = calls == 1 and 4 or 6
            before(qty, { source = guid(91), destination = guid(92), ticket = guid(92 + calls),
                slot = calls - 1, beforeSource = calls == 1 and 50 or 46, beforeDestination = calls == 1 and 1 or 5 })
            return qty
        end
        local req = { sourceMod = "test_linked", sourceCamp = alpha, destCamp = beta,
            itemId = "Ore", demandId = linked, amount = 10, idempotencyKey = "partial-proof" }
        local result = api.RequestTransfer(req)
        assert(result.ok, result.error and result.error.code)
        local failed = false
        journal.write = function(path, records, state)
            local reqState = state and state.requests[result.data.transferRequestId]
            if not failed and not records[false] and reqState and reqState.status == "partial" then
                failed = true
                return nil, "simulated interruption after demand receipt"
            end
            return originalWrite(path, records, state)
        end
        tick()
        assert(failed, "need to observe the final write failure")
        equal(calls, 1)
        equal(api.GetDemandStatus(linked).data.demand.completedQty, 4)
        equal(api.GetDemandStatus(other).data.demand.completedQty, 0)
        local incomplete, _, saved = journal.read(h.ordersPath)
        equal(incomplete[false].delivered, 4)
        equal(saved.requests[result.data.transferRequestId].status, "moving")
        h.fireLoadMapPre(); open(); tick()
        api = _G.PalIndustrialService
        local replay = api.RequestTransfer(req)
        assert(replay.ok, replay.error and replay.error.code)
        equal(replay.data.deduplicated, true)
        equal(replay.data.status, "completed")
        equal(replay.data.moved, 10)
        equal(api.GetDemandStatus(linked).data.demand.completedQty, 10)
        equal(api.GetDemandStatus(other).data.demand.completedQty, 0)
        equal(calls, 2)
        tick()
        equal(calls, 2)
    end, debug.traceback)
    game.move, journal.write = originalMove, originalWrite
    h.cleanup()
    if not ok then error(err, 0) end
end)


test("v1.0.1 observed production resumes after interrupted demand, reservation, or final journal write", function()
    for _, boundary in ipairs({ "demand", "reservation", "journal" }) do
        local station = game.guid({ A = 97, B = 0, C = 0, D = 0 })
        local h = newMainHarness({ camps = { { name = "Alpha", stock = { Ore = 50 } } } })
        local demand = require("industrial_demand")
        local reservation = require("industrial_reservation")
        local originalObserve, originalWrite, originalDemandWrite = journal.observe, journal.write, demand.write
        local originalReservationWrite = reservation.write
        local failed, observed, reservationPath = false, false, nil
        local ok, err = xpcall(function()
            local function open() h.pressKey("F10"); h.runAllDelays() end
            local function tick() h.advanceClock(25); h.fireLoop(); h.runAllDelays() end
            open()
            local camp = h.world.camps[1].hex
            local env = _G.PalIndustrialService.SubmitDemand({ sourceMod = "test_production", itemId = "Ore",
                quantity = 4, mode = "batch", deliveryCamp = camp })
            assert(env.ok, env.error and env.error.code)
            local id = env.data.demandId
            local function reserve(sourceMod)
                local res = _G.PalIndustrialService.ReserveResources({ sourceMod = sourceMod, demandId = id,
                    itemId = "Ore", campId = camp, quantity = 2 })
                assert(res.ok, res.error and res.error.code)
                return res.data.reservation.reservationId
            end
            local owned = reserve("test_production")
            local unrelated = reserve("other_mod")
            reservationPath = h.ordersPath:gsub("orders%-", "reservations-")
            equal(assert(reservation.read(reservationPath)).byId[owned].reservedQty, 2)
            assert(originalWrite(h.ordersPath, { Ore = { orderId = "P_proof", kind = "P", item = "Ore",
                first = station, second = camp, count = 4, baseline = 50, storageKey = "", recipe = "test",
                startedAt = 1700000000, demandIds = { id }, seen = true } }))
            journal.observe = function(record, snapshot, now)
                if record.orderId ~= "P_proof" then return originalObserve(record, snapshot, now) end
                if not observed then
                    observed, record.delivered = true, 4
                    return "received", 0, 4
                end
                -- The historical change cannot be observed again once the world has reloaded.
                return "unobservable", nil, 0
            end
            demand.write = function(...)
                if boundary == "demand" and observed and not failed then
                    failed = true
                    return nil, "simulated demand write failure"
                end
                return originalDemandWrite(...)
            end
            reservation.write = function(...)
                if boundary == "reservation" and observed and not failed then
                    failed = true
                    return nil, "simulated reservation write failure"
                end
                return originalReservationWrite(...)
            end
            journal.write = function(path, records, state)
                if boundary == "journal" and observed and not failed and not records.P_proof then
                    failed = true
                    return nil, "simulated order retirement failure"
                end
                return originalWrite(path, records, state)
            end
            h.fireLoadMapPre(); open(); tick()
            assert(failed, "need to reach the injected boundary " .. boundary)
            local rows = assert(journal.read(h.ordersPath))
            local pending = assert(rows.P_proof, "the proven delivery must remain recoverable")
            equal(pending.delivered, 4)
            equal(pending.pendingAllocation, 4)
            h.fireLoadMapPre(); open(); tick()
            local status = _G.PalIndustrialService.GetDemandStatus(id)
            assert(status.ok, status.error and status.error.code)
            equal(status.data.demand.completedQty, 4)
            equal(assert(journal.read(h.ordersPath)).P_proof, nil)
            local reservations = assert(reservation.read(reservationPath)).byId
            equal(reservations[owned].status, "released")
            equal(reservations[unrelated].reservedQty, 2)
            tick()
            equal(_G.PalIndustrialService.GetDemandStatus(id).data.demand.completedQty, 4)
        end, debug.traceback)
        journal.observe, journal.write, demand.write, reservation.write =
            originalObserve, originalWrite, originalDemandWrite, originalReservationWrite
        h.cleanup()
        if not ok then error(err, 0) end
    end
end)
test("v1.0.1 world unload rejects late service mutations and stale game-thread UI callbacks", function()
    local h = newMainHarness({ camps = { { name = "Alpha", stock = { Ore = 50 } } } })
    local originalExec = _G.ExecuteInGameThread
    local ok, err = xpcall(function()
        h.pressKey("F10"); h.runAllDelays()
        assert(h.panel.isOpen())
        local api, oldToken, late = _G.PalIndustrialService
        oldToken = api.GetVersion().data.sessionToken
        local event = require("industrial_events").TOPICS.SYSTEM_WORLD_UNLOADING
        assert(api.SubscribeEvents(event, function()
            late = api.SubmitDemand({ sourceMod = "test_unload", itemId = "Ore", quantity = 2 })
        end).ok)
        local delayedToggle
        _G.ExecuteInGameThread = function(fn) delayedToggle = fn end
        h.pressKey("F10")
        _G.ExecuteInGameThread = originalExec
        assert(delayedToggle, "old game-thread callback must be queued")
        h.fireLoadMapPre()
        assert(late and not late.ok, "an unloading listener cannot submit against the old world")
        equal(late.error.code, "service_unavailable")
        assert(api.GetVersion().data.sessionToken ~= oldToken)
        delayedToggle(); h.runAllDelays()
        equal(h.panel.isOpen(), false)
        h.pressKey("F10"); h.runAllDelays()
        assert(h.panel.isOpen(), "new callbacks still work after world transition")
    end, debug.traceback)
    _G.ExecuteInGameThread = originalExec
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("v1.0.1 restart removes an orphan production receipt before reusing a legacy order key", function()
    local path, requestId
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50 } } },
        preSeed = function(paths)
            local demand = require("industrial_demand")
            local store, camp = demand.newStore(), paths.world.camps[1].hex
            local old = assert(demand.submit(store, { sourceMod = "test_orphan", itemId = "Ore", quantity = 4,
                deliveryCamp = camp, mode = "batch" }, 1700000000))
            requestId = old.demandId
            assert(demand.allocateDelivery(store, "Ore", camp, 4, { old.demandId }, 1700000001, "prod:Ore:4"))
            assert(demand.allocateDelivery(store, "Ore", camp, 1, {}, 1700000001, "move:leave"))
            path = paths.tempBase .. "\\demands-" .. paths.profile .. ".tsv"
            assert(demand.write(path, store))
            assert(journal.write(paths.ordersPath, {}))
        end,
    })
    local ok, err = xpcall(function()
        h.pressKey("F10"); h.runAllDelays()
        local store = assert(require("industrial_demand").read(path))
        equal(store.byId[requestId].completedQty, 4)
        equal(store.receipts["prod:Ore:4"], nil)
        assert(store.receipts["move:leave"], "do not garbage collect another receipt class")
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("v1.0.1 profile read exceptions fail closed without rewriting the old journal", function()
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50 } } },
        preSeed = function(paths) assert(journal.write(paths.ordersPath, {})) end,
    })
    local originalRead = journal.read
    local ok, err = xpcall(function()
        local function readBytes()
            local f = assert(io.open(h.ordersPath, "rb")); local data = f:read("*a"); f:close(); return data
        end
        local before = readBytes()
        journal.read = function(path)
            if type(path) == "string" and path:find("orders-" .. h.profile .. ".tsv", 1, true) then
                error("simulated interrupted file read after open")
            end
            return originalRead(path)
        end
        h.pressKey("F10"); h.runAllDelays()
        local result = _G.PalIndustrialService.SubmitDemand({ sourceMod = "test_unreadable", itemId = "Ore", quantity = 2 })
        equal(result.ok, false)
        equal(result.error.code, "persistence_failed")
        equal(readBytes(), before)
    end, debug.traceback)
    journal.read = originalRead
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("v1.0.1 manual review acknowledges only the explicitly selected order", function()
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50 } } },
        preSeed = function(paths)
            local camp = paths.world.camps[1].hex
            local function record(id, item, key)
                local station = game.guid({ A = key, B = 0, C = 0, D = 0 })
                return { orderId = id, kind = "P", item = item, first = station, second = camp,
                    count = 2, baseline = 0, storageKey = "", recipe = "test", manual = true }
            end
            assert(journal.write(paths.ordersPath, { A = record("A", "Ingot", 55), B = record("B", "Nail", 56) }))
        end,
    })
    local ok, err = xpcall(function()
        h.pressKey("F10"); h.runAllDelays()
        h.clickButtonByText("点击核验接管"); h.runAllDelays()
        assert(not h.findButtonByText("仅解锁（保持暂停）"), "multiple records require an explicit selection")
        assert(h.findButtonByText("核对本笔"), "missing selectable review rows")
        h.clickButtonByText("核对本笔"); h.runAllDelays()
        h.clickButtonByText("仅解锁（保持暂停）"); h.runAllDelays()
        local orders = assert(journal.read(h.ordersPath))
        equal(orders.A, nil)
        assert(orders.B and orders.B.manual, "second order must stay under review")
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)


test("v1.0.1 reviewing an ended native order pauses only its batch before unlocking", function()
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50 } } },
        preSeed = function(paths)
            local camp = paths.world.camps[1].hex
            assert(paths.goalMod.write(paths.goalsPath, {
                { campId = camp, itemId = "Ingot", target = 4, enabled = true, batchCount = 4, baseStock = 0 },
                { campId = camp, itemId = "Nail", target = 4, enabled = true, batchCount = 4, baseStock = 0 },
            }))
            assert(journal.write(paths.ordersPath, { Ingot = {
                orderId = "Ingot", kind = "P", item = "Ingot", first = game.guid({ A = 97, B = 0, C = 0, D = 0 }),
                second = camp, count = 4, baseline = 0, storageKey = "", recipe = "refine_ingot",
                manual = true, reasonCode = "native_order_ended", demandIds = {},
            }, Wood = {
                orderId = "Wood", kind = "P", item = "Wood", first = game.guid({ A = 98, B = 0, C = 0, D = 0 }),
                second = camp, count = 1, baseline = 0, recipe = "craft_wood",
                storageKey = game.guid(paths.world.camps[1].container:GetId().ID),
            } }))
        end,
    })
    local ok, err = xpcall(function()
        h.pressKey("F10"); h.runAllDelays()
        -- Another tracked order triggers a full scan while the ended order's
        -- original device is no longer visible. The end reason must survive.
        local scans = h.stats.syncSnapshots
        h.advanceClock(10); h.fireLoop(); h.runAllDelays()
        assert(h.stats.syncSnapshots > scans, "fixture must make a full scan")
        h.clickButtonByText("点击核验接管"); h.runAllDelays()
        h.clickButtonByText("仅解锁（保持暂停）"); h.runAllDelays()
        local rows = assert(require("industrial_goal").read(h.goalsPath))
        local byItem = {}
        for _, g in ipairs(rows) do byItem[g.itemId] = g end
        equal(byItem.Ingot.enabled, false)
        equal(byItem.Nail.enabled, true)
        local orders = assert(journal.read(h.ordersPath))
        equal(orders.Ingot, nil)
        assert(orders.Wood and not orders.Wood.manual, "unrelated order must remain tracked")
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

local function withEndedOrder(seed, check)
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50 } }, { name = "Beta", stock = { Ore = 10 } } },
        preSeed = function(paths)
            local a, b = paths.world.camps[1].hex, paths.world.camps[2].hex
            local ids = seed(paths, a, b)
            assert(journal.write(paths.ordersPath, { Ingot = {
                orderId = "Ingot", kind = "P", item = "Ingot", first = game.guid({ A = 97, B = 0, C = 0, D = 0 }),
                second = a, count = 4, baseline = 0, storageKey = "", recipe = "refine_ingot",
                manual = true, reasonCode = "native_order_ended", demandIds = ids,
            } }))
        end,
    })
    local ok, err = xpcall(function()
        h.pressKey("F10"); h.runAllDelays()
        assert(assert(journal.read(h.ordersPath)).Ingot.manual)
        check(h, h.world.camps[1].hex, h.world.camps[2].hex)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end

test("v1.0.2 native review pauses linked parent and remote batches, not a replacement batch or maintain goal", function()
    withEndedOrder(function(paths, a, b)
        assert(paths.goalMod.write(paths.goalsPath, {
            { campId = a, itemId = "Nail", target = 8, batchCount = 8, batchId = "aa", deliveredQty = 2 },
            { campId = b, itemId = "Ingot", target = 4, batchCount = 4 },
            { campId = a, itemId = "Ingot", target = 4, batchCount = 4, batchId = "bb" },
            { campId = "*", itemId = "Nail", target = 20 },
        }))
        return { "plr:" .. a .. ":Nail:aa", "plr:" .. b .. ":Ingot", "plr:" .. a .. ":Ingot:cc", "plr:*:Nail" }
    end, function(h, a, b)
        h.pressKey("R"); h.runAllDelays()
        local rows = {}
        for _, g in ipairs(assert(require("industrial_goal").read(h.goalsPath))) do rows[g.id] = g end
        equal(rows[a .. ":Nail"].enabled, false)
        equal(rows[a .. ":Nail"].deliveredQty, 2)
        equal(rows[b .. ":Ingot"].enabled, false)
        equal(rows[a .. ":Ingot"].enabled, true)
        equal(rows["*:Nail"].enabled, true)
        equal(assert(journal.read(h.ordersPath)).Ingot, nil)
    end)
end)

test("v1.0.2 native review retries a failed pause without losing batch identity or delivery progress", function()
    withEndedOrder(function(paths, a)
        assert(paths.goalMod.write(paths.goalsPath, {
            { campId = a, itemId = "Ingot", target = 7, batchCount = 7, batchId = "aa", deliveredQty = 3 },
        }))
        return { "plr:" .. a .. ":Ingot:aa" }
    end, function(h)
        local goal = require("industrial_goal")
        local original, attempts = goal.write, 0
        goal.write = function() attempts = attempts + 1; return nil, "simulated write failure" end
        local ok, err = pcall(function() h.pressKey("R"); h.runAllDelays() end)
        goal.write = original
        assert(ok, err)
        equal(attempts, 1)
        assert(assert(journal.read(h.ordersPath)).Ingot.manual)
        equal(assert(goal.read(h.goalsPath))[1].enabled, true)
        h.pressKey("R"); h.runAllDelays()
        local row = assert(goal.read(h.goalsPath))[1]
        equal(row.enabled, false)
        equal(row.batchId, "aa")
        equal(row.deliveredQty, 3)
        equal(assert(journal.read(h.ordersPath)).Ingot, nil)
    end)
end)

test("v1.0.2 native review shortcut cannot clear a pending order when goals are unreadable", function()
    withEndedOrder(function(paths, a)
        assert(journal.replace(paths.goalsPath, { "PalIndustrialGoals\t2", "truncated" }))
        return { "plr:" .. a .. ":Ingot:aa" }
    end, function(h)
        h.pressKey("R"); h.runAllDelays()
        local row = assert(journal.read(h.ordersPath)).Ingot
        assert(row and row.manual and row.reasonCode == "native_order_ended", "unreadable goals must keep the native order pending")
        local _, err = require("industrial_goal").read(h.goalsPath)
        assert(err, "broken goals must not be replaced with an empty list")
    end)
end)

local function withLivePlayerBatch(check)
    local now, goal = 1700200000, require("industrial_goal")
    local originalWrite = goal.write
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 0 } } },
        fixedTime = function() return now end,
    })
    local ok, err = xpcall(function()
        local output = managedOutput(h, 1)
        local slot = output:GetSlotId()
        output.ContainerId, output.SlotIndex = slot.ContainerId, slot.SlotIndex
        local station = h.world.stations[1]
        local function read()
            return assert(goal.read(h.goalsPath))[1], assert(journal.read(h.ordersPath)).Ingot
        end
        local function tick()
            now = now + 10
            h.advanceClock(10); h.fireLoop(); h.runAllDelays()
        end
        local function set(qty)
            h.setTargetInput(tostring(qty))
            h.clickButtonByText("设定并执行"); h.runAllDelays()
        end
        h.pressKey("F10"); h.runAllDelays()
        submitMainBatch(h, "金属锭"); tick()
        local first, order = read()
        assert(first.batchId and order.seen and order.managedPickup)
        equal(order.demandIds[1], goal.playerDemandId(first))
        check(h, station, output, h.world.stockByCamp[h.world.camps[1].hex], read, tick, set)
    end, debug.traceback)
    goal.write = originalWrite
    h.cleanup()
    if not ok then error(err, 0) end
end

test("v1.0.2 F10 first empty output sample blocks remote production and transfer until native end", function()
    local goal = require("industrial_goal")
    -- With ore Beta can submit immediately; without it the planner can request ore from Alpha.
    for _, remoteOre in ipairs({ 50, 0 }) do
        local wall, observe = 1700200800, journal.observe
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 0 } },
                { name = "Beta", stock = { Ore = remoteOre } } },
            fixedTime = function() return wall end, preSeed = seedRemoteConfig,
        })
        local ok, err = xpcall(function()
            local alpha, beta = h.world.camps[1], h.world.camps[2]
            local furnace = h.world.stations[1]
            local remote = h.addStation(beta, 302, { "refine_ingot" })
            local output = managedOutput(h, 1)
            local slot = output:GetSlotId()
            output.ContainerId, output.SlotIndex = slot.ContainerId, slot.SlotIndex
            local requests, moves, checks = {}, 0, 0
            h.controls.productionRequest = function(factory, count)
                requests[#requests + 1] = { factory = factory, count = count }
            end
            h.controls.moveRequest = function() moves = moves + 1 end
            journal.observe = function(record, snapshot, now)
                local state, missing, delta = observe(record, snapshot, now)
                if state == "checking_native_end" then checks = checks + 1 end
                return state, missing, delta
            end
            local function tick()
                wall = wall + 10
                h.advanceClock(10); h.fireLoop(); h.runAllDelays()
            end
            h.pressKey("F10"); h.runAllDelays()
            h.clickButtonByText("金属锭"); h.setTargetInput("10")
            h.clickButtonByText("设定并执行"); h.runAllDelays(); tick()
            local first = assert(goal.read(h.goalsPath))[1]
            local order = assert(journal.read(h.ordersPath)).Ingot
            assert(first.batchId and order.seen and order.managedPickup and order.bufferKey)
            equal(order.demandIds[1], goal.playerDemandId(first))
            equal(order.second, alpha.hex)
            equal(#requests, 1); equal(requests[1].factory, furnace); equal(requests[1].count, 10)
            furnace._currentRecipe, furnace._remain, output.StackCount = "None", 0, 10
            tick()
            h.clickButtonByText("暂停运行"); h.runAllDelays()
            output.StackCount = 0 -- taken by hand, no deposit at Alpha
            h.clickButtonByText("继续运行"); h.runAllDelays(); tick()
            assert(checks > 0, "resume must sample the same empty output before the timer expires")
            equal(#requests, 1); equal(moves, 0); equal(remote._remain, 0)
            local held = assert(journal.read(h.ordersPath))
            equal(held.Ingot.orderId, order.orderId); equal(held.Ingot.manual, false)
            for key in pairs(held) do equal(key, "Ingot") end
            tick()
            local records = assert(journal.read(h.ordersPath))
            local ended = records.Ingot
            equal(ended.orderId, order.orderId); equal(ended.reasonCode, "native_order_ended")
            equal(ended.manual, true); equal(ended.demandIds[1], goal.playerDemandId(first))
            for key in pairs(records) do equal(key, "Ingot") end
            equal(#requests, 1); equal(moves, 0); equal(remote._remain, 0)
            equal(h.world.stockByCamp[alpha.hex].Ingot, 0)
            equal(assert(goal.read(h.goalsPath))[1].deliveredQty, 0)
        end, debug.traceback)
        journal.observe = observe
        h.cleanup()
        if not ok then error(err, 0) end
    end
end)

local function checkUnreadableBatch(owner, remoteOre, failure)
    local goal, observe, wall = require("industrial_goal"), journal.observe, 1700200900
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 50, Ingot = 0 } },
            { name = "Beta", stock = { Ore = remoteOre } } },
        fixedTime = function() return wall end, preSeed = seedRemoteConfig,
    })
    local ok, err = xpcall(function()
        local alpha, beta = h.world.camps[1], h.world.camps[2]
        local furnace, remote = h.world.stations[1], h.addStation(beta, 302, { "refine_ingot" })
        local output = managedOutput(h, 1)
        local slot = output:GetSlotId()
        output.ContainerId, output.SlotIndex = slot.ContainerId, slot.SlotIndex
        local requests, moves, unreadable, empty = {}, 0, 0, 0
        h.controls.productionRequest = function(factory, count)
            local request = { factory = factory, count = count }
            requests[#requests + 1] = request
            local records = assert(journal.read(h.ordersPath))
            local row = assert(journal.findByStation(records, game.guid(factory:GetInstanceId())))
            request.id = row.demandIds[1]
        end
        h.controls.moveRequest = function() moves = moves + 1 end
        journal.observe = function(record, snap, now)
            local state, missing, delta = observe(record, snap, now)
            if state == "unobservable" and record.second == alpha.hex then unreadable = unreadable + 1 end
            if state == "checking_native_end" then empty = empty + 1 end
            return state, missing, delta
        end
        local function tick()
            wall = wall + 10
            h.advanceClock(10); h.fireLoop(); h.runAllDelays()
        end
        h.pressKey("F10"); h.runAllDelays()
        local api = _G.PalIndustrialService
        local function submit(source, camp, quantity)
            local env = api.SubmitDemand({ sourceMod = source, deliveryCamp = camp,
                mode = "batch", quantity = quantity, itemId = "Ingot" })
            assert(env.ok, env.error and env.error.code)
            return env.data.demandId
        end
        local id
        if owner == "player" then
            h.clickButtonByText("金属锭"); h.setTargetInput("10")
            h.clickButtonByText("设定并执行"); h.runAllDelays(); tick()
            id = goal.playerDemandId(assert(goal.read(h.goalsPath))[1])
        else
            id = submit("Primary", "*", 10)
            h.clickButtonByText("继续运行"); h.runAllDelays(); tick(); tick()
        end
        local initial = assert(journal.read(h.ordersPath)).Ingot
        assert(initial.seen and initial.managedPickup and initial.bufferKey)
        equal(initial.demandIds[1], id); equal(initial.second, alpha.hex)
        equal(#requests, 1); equal(requests[1].factory, furnace); equal(requests[1].count, 10)
        equal(requests[1].id, id)
        local getter = furnace[failure]
        if failure == "camp" then
            alpha.active, h.world.currentCampIndex = false, 2
        else
            furnace[failure] = function() error("simulated native read failure") end
        end
        tick(); tick()
        assert(unreadable > 0 and empty == 0, "must lose visibility without a prior empty-slot sample")
        equal(#requests, 1); equal(moves, 0); equal(remote._remain, 0)
        local held = assert(journal.read(h.ordersPath)).Ingot
        equal(held.orderId, initial.orderId); equal(held.demandIds[1], id)
        equal(held.delivered, 0); equal(held.manual, false)
        if remoteOre > 0 and owner == "player" then
            -- Another base's independent batch of the same item is not a replacement.
            local other = submit("Independent", beta.hex, 3)
            tick()
            equal(#requests, 2); equal(requests[2].id, other)
            equal(requests[2].factory, remote); equal(requests[2].count, 3)
        elseif remoteOre > 0 and failure ~= "camp" then
            -- Once the original queue is readable, three newly requested units are legitimate.
            furnace[failure] = getter
            assert(api.UpdateDemand({ sourceMod = "Primary", demandId = id, quantity = 13 }).ok)
            tick()
            equal(#requests, 2); equal(requests[2].id, id)
            equal(requests[2].factory, remote); equal(requests[2].count, 3)
        end
    end, debug.traceback)
    journal.observe = observe
    h.cleanup()
    if not ok then error(owner .. "/" .. failure .. ": " .. err, 0) end
end

test("v1.0.2 unreadable managed production neither duplicates a batch nor stalls independent work", function()
    checkUnreadableBatch("player", 50, "GetProductSlot")
    checkUnreadableBatch("external", 50, "GetProductSlot")
    checkUnreadableBatch("external", 50, "camp")
end)

test("v1.0.2 an unreadable accepted queue must not trigger remote replacement material transfers", function()
    checkUnreadableBatch("player", 0, "GetRemainCreateNum")
    checkUnreadableBatch("external", 0, "GetRemainCreateNum")
end)

test("v1.0.2 F10 edits keep the active batch, but acknowledging a deleted batch cannot pause its replacement", function()
    withLivePlayerBatch(function(h, station, output, stock, read, tick, set)
        local first, order = read()
        stock.Ingot = 3 -- unrelated inventory must not close the active generation
        tick()
        set(7)
        equal(read().batchId, first.batchId)
        stock.Ingot = 0
        station._currentRecipe, station._remain, output.StackCount = "None", 0, 2
        tick()
        output.StackCount = 0 -- taken by hand, never entered camp stock
        tick(); tick()
        equal(stock.Ingot, 0)
        local _, pending = read()
        equal(pending.reasonCode, "native_order_ended")
        h.clickButtonByText("删除"); h.runAllDelays()
        equal(read(), nil)
        equal(station._cancelCalls, nil)
        set(7)
        local replacement, retained = read()
        assert(replacement.enabled and replacement.batchId ~= first.batchId)
        equal(retained.demandIds[1], order.demandIds[1])
        h.clickButtonByText("点击核验接管"); h.runAllDelays()
        h.clickButtonByText("仅解锁（保持暂停）"); h.runAllDelays()
        local current, cleared = read()
        equal(cleared, nil)
        equal(current.enabled, true)
        equal(current.batchId, replacement.batchId)
    end)
end)

test("v1.0.2 F10 replacement rejects an old pickup after failed cancellation even at the stock threshold", function()
    for _, baseline in ipairs({ 3, 0 }) do
        withLivePlayerBatch(function(h, station, output, stock, read, tick, set)
            local first, order = read()
            local calls = 0
            station.Cancel_ServerInternal = function() calls = calls + 1 end -- no native confirmation
            h.clickButtonByText("删除"); h.runAllDelays()
            equal(calls, 1)
            equal(read(), nil)
            stock.Ingot = baseline
            set(2)
            local replacement, retained = read()
            assert(replacement.batchId ~= first.batchId and not replacement.completed)
            equal(replacement.target, baseline + 2)
            equal(retained.demandIds[1], order.demandIds[1])
            stock.Ingot = 0 -- consume the baseline before the old order arrives
            station._currentRecipe, station._remain = "None", 0
            output.StackCount, output.limit = 2, 2
            tick()
            local current, fresh = read()
            equal(stock.Ingot, 2)
            equal(current.completed, false)
            equal(current.deliveredQty, 0)
            equal(fresh.demandIds[1], require("industrial_goal").playerDemandId(current))
            equal(fresh.count, 2)
        end)
    end
end)

test("v1.0.2 F10 partial player credit survives a failed goal save and replay after reload", function()
    withLivePlayerBatch(function(h, station, output, stock, read, tick)
        local goal = require("industrial_goal")
        local originalWrite, failures = goal.write, 0
        local first = read()
        goal.write = function() failures = failures + 1; return nil, "interrupted player credit" end
        station._currentRecipe, station._remain = "None", 0
        output.StackCount, output.limit = 2, 1
        tick()
        goal.write = originalWrite
        equal(failures, 1)
        local unchanged, pending = read()
        equal(unchanged.deliveredQty, 0)
        equal(pending.pendingAllocation, 1)
        equal(output.StackCount, 1)
        equal(stock.Ingot, 1)
        stock.Ingot = 0
        h.fireLoadMapPre(); h.pressKey("F10"); h.runAllDelays()
        tick(); tick()
        local restored, partial = read()
        equal(restored.batchId, first.batchId)
        equal(restored.deliveredQty, 1)
        equal(restored.completed, false)
        equal(partial.pendingAllocation, nil)
        equal(partial.delivered, 1)
        output.limit = 1
        h.clickButtonByText("继续运行"); h.runAllDelays()
        tick()
        local done, cleared = read()
        equal(stock.Ingot, 1)
        equal(done.deliveredQty, 2)
        equal(done.completed, true)
        equal(cleared, nil)
    end)
end)

test("v1.0.2 F10 versioned progress uses linked receipts even when stock is replaced or consumed", function()
    local goal = require("industrial_goal")
    local snap = { stock = { Ingot = 20 }, pending = { Ingot = 2 }, stations = {}, recipes = {} }
    local g = { campId = "*", itemId = "Ingot", target = 10, baseStock = 0, batchCount = 10,
        batchId = "aa", deliveredQty = 4 }
    local runtime = goal.newRuntimeState()
    local function row() return goal.evaluate(snap, { g }, runtime).rows[1] end
    local partial = row()
    equal(partial.batchProduced, 4); equal(partial.completed, false)
    equal(partial.need, 6); equal(partial.netNeed, 4)
    snap.stock.Ingot = 0
    equal(row().batchProduced, 4); equal(row().netNeed, 4)
    g.batchCount, g.target = 4, 4
    assert(row().justCompleted and row().completed)
    g.completed, g.batchId, g.deliveredQty = false, "bb", 0
    equal(row().completed, false)
    g.batchId, g.deliveredQty = nil, nil -- v1.0.1 goals still count camp stock
    snap.stock.Ingot = 4
    assert(row().completed)
end)

local function checkPlayerTransferBatch(pauseBeforeCredit)
    local demand = require("industrial_demand")
    local write = demand.write
    local goal = require("industrial_goal")
    local wall = 1700062300
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ingot = 0 } }, { name = "Beta", stock = { Ingot = 20 } } },
        fixedTime = function() return wall end, preSeed = seedRemoteConfig,
    })
    local ok, err = xpcall(function()
        local dest, src = h.world.stockByCamp[h.world.camps[1].hex], h.world.stockByCamp[h.world.camps[2].hex]
        local function read() return assert(goal.read(h.goalsPath))[1] end
        local function open() h.pressKey("F10"); h.runAllDelays() end
        local function tick() wall = wall + 25; h.advanceClock(25); h.fireLoop(); h.runAllDelays() end
        local calls = {}
        h.controls.moveRequest = function(_, _, _, moves)
            local order = assert(journal.read(h.ordersPath))[false]
            equal(order.demandIds[1], goal.playerDemandId(read()))
            calls[#calls + 1] = moves[1].Num
            local amount = #calls == 1 and 4 or moves[1].Num
            src.Ingot, dest.Ingot = src.Ingot - amount, dest.Ingot + amount
        end
        open()
        if pauseBeforeCredit then
            demand.write = function(path, store, ...)
                if #calls > 0 and next(store.receipts) then return nil, "interrupted player receipt" end
                return write(path, store, ...)
            end
        end
        h.clickButtonByText("金属锭"); h.setTargetInput("10")
        h.clickButtonByText("设定并执行"); h.runAllDelays()
        local first = read()
        equal(calls[1], 10); equal(first.deliveredQty, pauseBeforeCredit and 0 or 4)
        equal(src.Ingot, 16); equal(dest.Ingot, 4)
        dest.Ingot = 0
        h.fireLoadMapPre()
        demand.write = write
        open()
        if pauseBeforeCredit then
            local function pending() return assert(journal.read(h.ordersPath))[false] end
            equal(pending().delivered, 4)
            h.clickButtonByText("暂停"); h.runAllDelays()
            equal(read().enabled, false)
            tick(); tick()
            local paused = read()
            equal(paused.batchId, first.batchId); equal(paused.enabled, false)
            equal(paused.deliveredQty, 4); equal(paused.completed, false)
            equal(pending(), nil); equal(#calls, 1)
            h.clickButtonByText("启用"); h.runAllDelays()
        end
        h.clickButtonByText("继续运行"); h.runAllDelays()
        tick(); tick()
        local done = read()
        equal(#calls, 2); equal(calls[2], 6)
        equal(src.Ingot, 10); equal(dest.Ingot, 6)
        equal(done.batchId, first.batchId); equal(done.deliveredQty, 10); equal(done.completed, true)
    end, debug.traceback)
    demand.write = write
    h.cleanup()
    if not ok then error(err, 0) end
end

test("v1.0.2 F10 partial transfer consumed before reload does not increase the batch", function()
    checkPlayerTransferBatch(false)
end)

test("v1.0.2 F10 paused batch recovers its exact verified receipt without resuming work", function()
    checkPlayerTransferBatch(true)
end)

test("v1.0.1 reservation TTL expires on the profile clock without inventory scans", function()
    local wall, path, reservationId = 1700069000, nil, nil
    local h = newMainHarness({
        hookMode = true,
        camps = { { name = "Alpha", stock = { Ore = 50 } } },
        fixedTime = function() return wall end,
        preSeed = function(paths)
            local reservation = require("industrial_reservation")
            local store, camp = reservation.newStore(), paths.world.camps[1].hex
            local mockCamp = { id = camp, stock = { Ore = 50 } }
            local r = assert(reservation.reserve(store, { stock = { Ore = 50 }, campById = { [camp] = mockCamp } },
                { sourceMod = "ttl_test", campId = camp, itemId = "Ore", quantity = 2, ttlSec = 30 }, wall))
            reservationId = r.reservationId
            path = paths.tempBase .. "\\reservations-" .. paths.profile .. ".tsv"
            assert(reservation.write(path, store, journal.replace))
        end,
    })
    local ok, err = xpcall(function()
        h.tickHud(3); h.runAllDelays()
        equal(require("industrial_reservation").read(path).byId[reservationId].status, "active")
        wall = wall + 35
        h.tickHud(35); h.runAllDelays()
        equal(require("industrial_reservation").read(path).byId[reservationId].status, "expired")
        equal(h.stats.syncSnapshots, 0)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("v1.0.2 manual review durably pauses linked external batches, not maintain or unrelated demands", function()
    local demand = require("industrial_demand")
    for _, failWrite in ipairs({ true, false }) do
        local path, linked, maintain, unrelated
        local h = newMainHarness({
            camps = { { name = "Alpha", stock = { Ore = 50 } }, { name = "Beta", stock = { Nail = 4 } } },
            preSeed = function(paths)
                local one, two = paths.world.camps[1].hex, paths.world.camps[2].hex
                local store = demand.newStore()
                local function submit(mode, camp)
                    return assert(demand.submit(store, { sourceMod = "ReplayTest", itemId = "Nail",
                        deliveryCamp = camp, quantity = 10, mode = mode })).demandId
                end
                linked, maintain, unrelated = submit("batch", two), submit("maintain", two), submit("batch", one)
                equal(#demand.allocateDelivery(store, "Nail", two, 4, {linked}, os.time()), 1)
                path = paths.tempBase .. "\\demands-" .. paths.profile .. ".tsv"
                assert(demand.write(path, store))
                assert(journal.write(paths.ordersPath, { Ingot = {
                    orderId = "Ingot", kind = "P", item = "Ingot", count = 2, baseline = 0,
                    first = game.guid({ A = 97, B = 0, C = 0, D = 0 }), second = one,
                    recipe = "refine_ingot", storageKey = "", seen = true, manual = true,
                    reasonCode = "native_order_ended", demandIds = { linked, maintain },
                } }))
            end,
        })
        local originalWrite = demand.write
        local ok, err = xpcall(function()
            h.pressKey("F10"); h.runAllDelays()
            h.clickButtonByText("点击核验接管"); h.runAllDelays()
            if failWrite then
                demand.write = function(target, ...)
                    if target:find("demands-" .. h.profile .. ".tsv", 1, true) then
                        return nil, "synthetic service demand write failure"
                    end
                    return originalWrite(target, ...)
                end
            end
            h.clickButtonByText("仅解锁（保持暂停）"); h.runAllDelays()
            local store = assert(demand.read(path))
            local rec = assert(store.byId[linked])
            equal(rec.status, failWrite and "running" or "paused")
            equal(rec.completedQty, 4)
            equal(store.byId[maintain].status, "pending")
            equal(store.byId[unrelated].status, "pending")
            local row = assert(journal.read(h.ordersPath)).Ingot
            if failWrite then
                assert(row and row.reasonCode == "native_order_ended", "failed pause must retain the original order")
            else
                equal(row, nil)
                local resumed = _G.PalIndustrialService.ResumeDemand({ demandId = linked, sourceMod = "ReplayTest" })
                equal(resumed.ok, true)
                equal(resumed.data.demand.completedQty, 4)
                equal(resumed.data.demand.status, "pending")
            end
        end, debug.traceback)
        demand.write = originalWrite
        h.cleanup()
        if not ok then error(err, 0) end
    end
end)

local function checkAutoTransferBatch(scenario)
    local demand = require("industrial_demand")
    local originalDemandWrite, originalJournalWrite = demand.write, journal.write
    local goal = require("industrial_goal")
    local readDemand, readGoal, allocate = demand.read, goal.read, demand.allocateDelivery
    local wall = 1700062000
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ingot = 0 } }, { name = "Beta", stock = { Ingot = 20 } } },
        fixedTime = function() return wall end, preSeed = seedRemoteConfig,
    })
    local ok, err = xpcall(function()
        local alpha, beta = h.world.camps[1].hex, h.world.camps[2].hex
        local dest, src = h.world.stockByCamp[alpha], h.world.stockByCamp[beta]
        local path = h.ordersPath:gsub("orders%-", "demands-")
        local function open() h.pressKey("F10"); h.runAllDelays() end
        local function run() h.clickButtonByText("继续运行"); h.runAllDelays() end
        local function tick() wall = wall + 25; h.advanceClock(25); h.fireLoop(); h.runAllDelays() end
        open()
        local env = _G.PalIndustrialService.SubmitDemand({
            sourceMod = "AutoSupply", itemId = scenario == "prerequisite" and "Nail" or "Ingot",
            deliveryCamp = alpha, quantity = 10, mode = scenario == "maintain" and "maintain" or "batch",
            deadlineAt = scenario == "deadline" and wall + 40 or nil,
        })
        assert(env.ok, env.error and env.error.code)
        local id = env.data.demandId
        local function persisted() return assert(demand.read(path)).byId[id] end
        local function hasPlannerReceipt()
            for key in pairs(assert(demand.read(path)).receipts) do
                if key:match("^plan:") then return true end
            end
            return false
        end
        local function transfer() return assert(journal.read(h.ordersPath))[false] end
        local calls, interrupted = 0, false
        local beforeCredit = scenario == "demand" or scenario == "missing" or scenario == "deadline"
        local partial = beforeCredit or scenario == "journal"
        h.controls.moveRequest = function(_, _, _, moves)
            calls = calls + 1
            local row = assert(transfer(), "automatic transfer must be journaled before the RPC")
            equal(row.first, beta); equal(row.second, alpha); equal(row.item, "Ingot")
            equal(row.demandIds[1], id)
            assert(journal.validMoveEvidence(row.move))
            equal(row.move.beforeSource, src.Ingot); equal(row.move.beforeDestination, dest.Ingot)
            local amount = moves[1].Num
            equal(amount, scenario == "prerequisite" and 5 or (calls == 1 and 10 or 6))
            if scenario == "unconfirmed" then return end -- Both endpoint deltas remain zero.
            if partial and calls == 1 then amount = 4 end
            src.Ingot, dest.Ingot = src.Ingot - amount, dest.Ingot + amount
        end
        if beforeCredit then
            demand.write = function(target, store, ...)
                if calls > 0 and store.byId[id].completedQty > 0 then
                    interrupted = true
                    return nil, "interrupted before automatic transfer credit"
                end
                return originalDemandWrite(target, store, ...)
            end
        elseif scenario == "journal" then
            journal.write = function(target, rows, ...)
                if calls > 0 and not rows[false] and persisted().completedQty == 4 then
                    interrupted = true
                    return nil, "interrupted after automatic transfer credit"
                end
                return originalJournalWrite(target, rows, ...)
            end
        end
        run(); tick()
        equal(calls, 1)
        if scenario == "unconfirmed" then
            equal(transfer().delivered, 0); equal(transfer().manual, true)
            equal(dest.Ingot, 0); equal(src.Ingot, 20)
            -- Even a later matching stock change is not a receipt for this RPC.
            dest.Ingot, src.Ingot = 10, 10
            h.fireLoadMapPre(); open(); tick()
            equal(transfer().delivered, 0); equal(persisted().completedQty, 0)
            h.clickButtonByText("点击核验接管"); h.runAllDelays()
            assert(not h.findButtonByText("解锁并继续运行"), "uncertain transfer cannot auto-resume")
            h.clickButtonByText("仅解锁（保持暂停）"); h.runAllDelays()
            equal(transfer(), nil); equal(persisted().status, "paused")
            h.fireLoadMapPre(); open(); run(); tick(); tick()
            equal(calls, 1); equal(persisted().status, "paused")
            equal(persisted().completedQty, 0); equal(hasPlannerReceipt(), false)
            return
        end
        if scenario == "prerequisite" or scenario == "maintain" then
            if scenario == "maintain" then tick() end
            equal(calls, 1); equal(dest.Ingot, scenario == "prerequisite" and 5 or 10)
            equal(persisted().completedQty, 0); equal(transfer(), nil)
            return
        end
        if partial then
            assert(interrupted, "expected an interrupted settlement of four verified units")
            equal(transfer().delivered, 4)
            h.clickButtonByText("点击核验接管"); h.runAllDelays()
            assert(not h.findButtonByText("仅解锁（保持暂停）"), "verified delivery still needs settlement")
            assert(not h.findButtonByText("解锁并继续运行"), "verified delivery cannot be dismissed")
            h.fireLoadMapPre()
            equal(persisted().completedQty, beforeCredit and 0 or 4)
            equal(hasPlannerReceipt(), scenario == "journal")
            demand.write, journal.write = originalDemandWrite, originalJournalWrite
            if scenario == "missing" then
                demand.read = function() return readDemand(path .. ".missing") end
                open(); tick(); tick()
                demand.read = readDemand
                equal(transfer().delivered, 4)
                local replacement = _G.PalIndustrialService.SubmitDemand({
                    sourceMod = "AutoSupply", itemId = "Ingot", deliveryCamp = alpha, quantity = 4, mode = "batch",
                })
                equal(replacement.ok, false)
                equal(replacement.error.code, "persistence_failed")
                equal(calls, 1); equal(dest.Ingot, 4); equal(src.Ingot, 16)
                h.fireLoadMapPre()
            elseif scenario == "deadline" then
                -- The transfer happened before the deadline, but goals could not
                -- be loaded until later. Never expire its owner ahead of replay.
                goal.read = function() return {}, "unreadable goals" end
                open(); tick(); tick()
                goal.read = readGoal
                equal(transfer().delivered, 4)
                equal(persisted().status, "pending")
                h.fireLoadMapPre()
                demand.allocateDelivery = function() return nil, false, "deferred settlement" end
                open(); tick()
                demand.allocateDelivery = allocate
                equal(transfer().delivered, 4)
                equal(persisted().status, "pending")
                tick(); tick()
                equal(calls, 1); equal(dest.Ingot, 4); equal(src.Ingot, 16)
                equal(transfer(), nil); equal(persisted().completedQty, 4)
                equal(persisted().status, "expired")
                return
            end
            open(); tick(); tick()
            equal(calls, 1); equal(dest.Ingot, 4); equal(src.Ingot, 16)
            equal(persisted().completedQty, 4); equal(transfer(), nil); equal(hasPlannerReceipt(), false)
            run(); tick() -- Only the remaining six may be requested after explicit resume.
        end
        tick(); tick()
        equal(calls, partial and 2 or 1)
        equal(dest.Ingot, 10); equal(src.Ingot, 10); equal(transfer(), nil)
        equal(persisted().completedQty, 10); equal(persisted().status, "completed")
        equal(hasPlannerReceipt(), false)
        equal(_G.PalIndustrialService.GetDemandStatus(id).data.demand.completedQty, 10)
    end, debug.traceback)
    demand.write, journal.write = originalDemandWrite, originalJournalWrite
    demand.read, goal.read, demand.allocateDelivery = readDemand, readGoal, allocate
    h.cleanup()
    if not ok then error(err, 0) end
end

test("v1.0.2 automatic transfer of an external batch settles exactly once", function()
    checkAutoTransferBatch("batch")
end)

test("v1.0.2 partial automatic transfer survives interruption before or after demand credit", function()
    checkAutoTransferBatch("demand")
    checkAutoTransferBatch("journal")
end)

test("v1.0.2 a missing external ledger cannot recycle an ID while a verified transfer needs credit", function()
    checkAutoTransferBatch("missing")
end)

test("v1.0.2 a blocked pre-deadline transfer is credited before expiring its remainder", function()
    checkAutoTransferBatch("deadline")
end)

test("v1.0.2 automatic transfers of prerequisites and maintain stock do not complete a batch", function()
    checkAutoTransferBatch("prerequisite")
    checkAutoTransferBatch("maintain")
end)

test("v1.0.2 an unconfirmed automatic transfer cannot auto-resume or credit a later stock change", function()
    checkAutoTransferBatch("unconfirmed")
end)

-- Use the real collection adapters; only the two native container mutations are simulated.
local function checkRawReceipt(kind, owner, scope)
    local wall = 1700070000
    local goalMod = require("industrial_goal")
    local h = newMainHarness({
        camps = { { name = "Alpha", stock = { Ore = 0 } } },
        fixedTime = function() return wall end,
        preSeed = function(paths)
            local config = require("industrial_config")
            local cfg = config.defaults()
            cfg.palAutoDispatch, cfg.experimentalAutoExpedition = false, kind == "expedition"
            assert(config.write(paths.configPath, cfg))
            if owner == "player" then
                local goals = {}
                assert(goalMod.upsert(goals, scope or paths.world.camps[1].hex, "Ore", 10,
                    { enabled = true, baseStock = 0, batchCount = 10, newBatch = true }))
                assert(goals[1].batchId and goalMod.write(paths.goalsPath, goals))
            end
        end,
    })
    local ok, err = xpcall(function()
        local camp = h.world.camps[1]
        local stock = h.world.stockByCamp[camp.hex]
        local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
        local function valid() return true end
        local sourceId = { ID = guid(804) }
        local slot = {
            IsValid = valid, StackCount = 10, ItemId = { StaticId = FName("Ore") },
            GetSlotId = function() return { ContainerId = sourceId, SlotIndex = 0 } end,
        }
        local source = {
            IsValid = valid, ItemSlotArray = { slot },
            GetId = function() return sourceId end,
            GetItemStackCount64 = function() return slot.StackCount end,
        }
        local model = {
            _idA = 803, _valid = true, IsValid = valid, bIsWorkable = true, State = 3,
            GetBaseCampIdBelongTo = function() return camp.guid end,
            GetInstanceId = function() return guid(803) end,
            GetModelInstanceId = function() return guid(803) end,
            GetProductItemId = function() return FName("Ore") end,
            GetItemContainer = function() return source end,
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return source end }
            end,
        }
        if kind == "expedition" then h.world.expeditions[1] = model else h.world.gatherers[1] = model end
        local function open() h.pressKey("F10"); h.runAllDelays() end
        local function run() h.clickButtonByText("继续运行"); h.runAllDelays() end
        local function tick() wall = wall + 25; h.advanceClock(25); h.fireLoop(); h.runAllDelays() end
        open()
        local function submit(item)
            local env = _G.PalIndustrialService.SubmitDemand({ sourceMod = "RawSupply", itemId = item,
                deliveryCamp = scope or camp.hex, quantity = 10, mode = "batch" })
            assert(env.ok, env.error and env.error.code)
            return env.data.demandId
        end
        local id = owner == "player" and goalMod.playerDemandId(assert(goalMod.read(h.goalsPath))[1]) or submit("Ore")
        local unrelated, paused = submit("Wood"), submit("Ore")
        assert(_G.PalIndustrialService.PauseDemand({ sourceMod = "RawSupply", demandId = paused }).ok)
        local function status(key) return _G.PalIndustrialService.GetDemandStatus(key).data.demand end
        local moves = {}
        h.controls.moveRequest = function(_, _, _, slots)
            local row = assert(journal.read(h.ordersPath))[false]
            assert(row and row.first == camp.hex and row.second == camp.hex and row.item == "Ore")
            assert(journal.validMoveEvidence(row.move))
            equal(row.move.source, game.guid(sourceId.ID))
            equal(row.move.destination, game.guid(camp.container:GetId().ID))
            equal(row.move.beforeSource, slot.StackCount); equal(row.move.beforeDestination, stock.Ore)
            equal(slots[1].Num, slot.StackCount)
            moves[#moves + 1] = row
            local qty = #moves == 1 and 4 or slots[1].Num
            slot.StackCount, stock.Ore = slot.StackCount - qty, stock.Ore + qty
            if slot.StackCount == 0 then model.State = 1 end
        end
        local function check(n, delivered)
            equal(#moves, n)
            equal(slot.StackCount, 10 - delivered)
            equal(status(id).completedQty, delivered)
            equal(status(unrelated).completedQty, 0); equal(status(paused).completedQty, 0)
            equal(status(paused).status, "paused")
            equal(#moves[n].demandIds, 1); equal(moves[n].demandIds[1], id)
            equal(assert(journal.read(h.ordersPath))[false], nil)
            if owner == "player" then
                local g = assert(goalMod.read(h.goalsPath))[1]
                equal(goalMod.playerDemandId(g), id)
                equal(g.deliveredQty, delivered); equal(g.completed, delivered == 10)
            end
        end
        run(); tick(); equal(stock.Ore, 4); check(1, 4)
        stock.Ore = 0 -- The first four are consumed before a world reload.
        h.fireLoadMapPre(); open(); tick(); check(1, 4)
        run(); tick(); tick(); equal(stock.Ore, 6); check(2, 10)
        h.fireLoadMapPre(); open(); run(); tick(); check(2, 10)
        equal(status(id).status, "completed")
    end, debug.traceback)
    h.cleanup()
    if not ok then error(kind .. "/" .. owner .. "/" .. (scope or "local") .. ": " .. err, 0) end
end

for _, kind in ipairs({ "gatherer", "expedition" }) do
    for _, owner in ipairs({ "player", "external" }) do
        test("v1.0.2 " .. kind .. " exact receipts survive consumption and reload for local and global " .. owner .. " batches", function()
            checkRawReceipt(kind, owner)
            checkRawReceipt(kind, owner, "*")
        end)
    end
end

test("Unmatched live and button searches clear the old selection; paging preserves a deliberate pick", function()
    local h = newMainHarness({
        hookMode = true, recipes = {}, stations = false,
        camps = { { name = "Alpha", stock = { Ore = 3, B = 2, C = 2, D = 2, E = 2 } } },
        itemNames = { Ore = "A_Ore", B = "Bravo", C = "Charlie", D = "Delta", E = "Echo" },
    })
    local ok, err = xpcall(function()
        local function click(label)
            local button = assert(h.findButtonByText(label), label)
            button._pressed = true; h.tickHud(0.016)
            button._pressed = false; h.tickHud(0.016)
        end
        h.tickHud(0.016)
        h.setKey("F10", true); h.tickHud(0.016); h.setKey("F10", false)
        for _ = 1, 32 do h.tickHud(0.016) end
        local goal = require("industrial_goal")
        for _, live in ipairs({ false, true }) do
            h.setSearchInput("Ore"); click("搜索")
            assert(h.hasActiveText("✓ A_Ore"))
            if live then h.panel.focusSearch({ pc = h.pc }) end
            h.setSearchInput("ZzzzNoMatch")
            if live then h.tickHud(0.25) else click("搜索") end
            equal(h.hasActiveText("A_Ore"), false)
            h.setTargetInput("12"); click("设定并执行")
            assert(h.hasActiveText("请先搜索或点选目标物品"))
            equal(#assert(goal.read(h.goalsPath)), 0)
        end
        h.setSearchInput(""); click("搜索"); click("Bravo"); click("›")
        assert(h.hasActiveText("已选：Bravo"))
        h.setTargetInput("12"); click("设定并执行")
        local rows = assert(goal.read(h.goalsPath))
        equal(#rows, 1)
        equal(rows[1].itemId, "B")
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end)

test("v1.0.2 a throwing ledger reader on HUD reentry cannot reuse IDs or accept writes before recovery", function()
    local demand, reservation = require("industrial_demand"), require("industrial_reservation")
    for _, ledger in ipairs({ demand, reservation }) do
        local read, attempts = ledger.read, 0
        local h = newMainHarness({
            hookMode = true, fixedTime = 1700020011,
            camps = { { name = "Alpha", stock = { Ore = 30 } } },
        })
        local ok, err = xpcall(function()
            local function submit(qty)
                return _G.PalIndustrialService.SubmitDemand({
                    sourceMod = "read_fault", itemId = "Ore", quantity = qty, mode = "batch",
                })
            end
            local path = h.ordersPath:gsub("orders%-", "demands-")
            local function bytes()
                local f = assert(io.open(path, "rb"))
                local data = f:read("*a"); f:close()
                return data
            end
            h.tickHud(3)
            local first = submit(7)
            assert(first.ok, first.error and first.error.code)
            local before = bytes()
            h.fireLoadMapPre()
            ledger.read = function()
                attempts = attempts + 1
                error("interrupted ledger read")
            end
            h.tickHud(3); h.tickHud(2)
            assert(attempts > 0)
            local denied = submit(2)
            equal(denied.ok, false)
            assert(denied.error.code == "persistence_failed" or denied.error.code == "service_unavailable")
            equal(bytes(), before)
            h.fireLoadMapPre()
            equal(bytes(), before)
            ledger.read = read
            h.tickHud(3)
            local recovered = submit(2)
            assert(recovered.ok, recovered.error and recovered.error.code)
            assert(recovered.data.demandId ~= first.data.demandId)
            local rows = assert(demand.read(path)).byId
            equal(rows[first.data.demandId].quantity, 7)
            equal(rows[recovered.data.demandId].quantity, 2)
        end, debug.traceback)
        ledger.read = read
        h.cleanup()
        if not ok then error(err, 0) end
    end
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
