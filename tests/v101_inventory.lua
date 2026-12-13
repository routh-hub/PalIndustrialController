package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local game = require("industrial_game")
local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        passed = passed + 1
        print("PASS " .. name)
    else
        failed = failed + 1
        print("FAIL " .. name .. "\n" .. err)
    end
end
local function equal(actual, expected)
    assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
end
local function guid(n) return { A = n, B = 0, C = 0, D = 0 } end
local function valid() return true end
local function name(s) return { ToString = function() return s end } end
local function slot(item, amount, key, index)
    return { IsValid = valid, StackCount = amount, ItemId = { StaticId = name(item) },
        ContainerId = { ID = guid(key or 300) }, SlotIndex = index or 0 }
end
local function fixture()
    game.resetCaches()
    local lists, models = {}, {}
    local camps = { guid(1), guid(2) }
    local guild = guid(9)
    local context = {
        guild = game.guid(guild),
        playerState = {
            GuildBelongTo = { BaseCampIds = camps },
            GetTechnologyData = function() return { IsValid = valid } end,
        },
        baseManager = {
            TryGetModel = function(_, key, result)
                result.OutModel = {
                    IsValid = valid, IsAvailable = function() return key.A ~= 3 end,
                    GetGroupIdBelongTo = function() return guild end,
                }
                return true
            end,
        },
        mapManager = {
            FindConcreteModel = function(_, key) return models[key.A] end,
            FindModel = function() return { IsValid = valid } end,
        },
    }
    FindAllOf = function(class) return lists[class] or {} end
    StaticFindObject = function()
        return { GetItemRecipeDataTableAccess = function() return { IsValid = valid } end }
    end
    local function container(key, slots)
        return { IsValid = valid, GetId = function() return { ID = guid(key) } end, ItemSlotArray = slots }
    end
    local function model(class, camp, key, fields)
        local obj = fields or {}
        obj.IsValid = valid
        obj.GetBaseCampIdBelongTo = function() return camps[camp] end
        obj.GetInstanceId = function() return guid(key) end
        obj.GetModelInstanceId = obj.GetInstanceId
        models[key] = obj
        lists[class] = lists[class] or {}
        lists[class][#lists[class] + 1] = obj
        return obj
    end
    local function chest(camp, key, cont)
        return model("PalMapObjectItemChestModel", camp, key, {
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return cont end }
            end,
        })
    end
    return context, lists, camps, model, container, chest
end

test("I01 reads one trusted shared inventory without counting it as camp stock or bypassing permission", function()
    local ctx, _, _, _, container, chest = fixture()
    local uid, allowed = guid(47), true
    ctx.playerId = game.guid(uid)
    ctx.pc = { IsValid = valid, HasAuthority = valid, GetPlayerUId = function() return uid end }
    ctx.playerState.IsValid = valid
    local shared = container(440, { slot("Ore", 6), slot("Ore", 2) })
    shared.bIsGuildChestContainer = true
    local guild = ctx.playerState.GuildBelongTo
    guild.IsValid = valid
    guild.GetId = function() return guid(9) end
    guild.CheckGuildChestAccess = function(_, player)
        equal(game.guid(player), game.guid(guid(47)))
        return allowed
    end
    local visits = 0
    setmetatable(guild, { __index = function(_, key)
        if key == "ItemStorage" then visits = visits + 1; return { IsValid = valid, ItemContainer = shared } end
    end })
    chest(1, 51, container(51, { slot("Ore", 3) }))
    local snap = game.snapshot(ctx)
    equal(snap.guildStorage.status, "known")
    equal(snap.guildStorage.stock.Ore, 8)
    equal(snap.stock.Ore, 3)
    equal(snap.camps[1].stock.Ore, 3)
    equal(visits, 1)
    allowed = false
    local hidden = game.snapshot(ctx).guildStorage
    equal(hidden.status, "denied"); equal(hidden.stock, nil); equal(visits, 1)
    allowed = true
    ctx.pc.GetPlayerUId = function() return guid(99) end
    equal(game.snapshot(ctx).guildStorage.status, "unavailable"); equal(visits, 1)
    ctx.pc.GetPlayerUId = function() return guid(47) end
    chest(1, 52, container(440, { slot("Ore", 8) })) -- unflagged object reporting the same ID
    local duplicate = game.snapshot(ctx).guildStorage
    equal(duplicate.status, "already_counted")
    equal(duplicate.stock, nil)
end)

test("I01 a flagged guild alias never enters ordinary scans or bypasses denied slot access", function()
    local ctx, _, _, _, container, chest = fixture()
    local uid, allowed, reads = guid(47), false, 0
    ctx.playerId = game.guid(uid)
    ctx.pc = { IsValid = valid, HasAuthority = valid, GetPlayerUId = function() return uid end }
    ctx.playerState.IsValid = valid
    local shared = container(440, nil)
    shared.bIsGuildChestContainer = true
    setmetatable(shared, { __index = function(_, key)
        if key == "ItemSlotArray" then reads = reads + 1; return { slot("Ore", 8, 440) } end
    end })
    local guild = ctx.playerState.GuildBelongTo
    guild.IsValid, guild.GetId = valid, function() return guid(9) end
    guild.CheckGuildChestAccess = function() return allowed end
    guild.ItemStorage = { IsValid = valid, ItemContainer = shared }
    local a, b = container(51, { slot("Ore", 3) }), container(52, { slot("Ore", 5) })
    chest(1, 51, a); chest(2, 52, b); chest(2, 53, b)
    chest(1, 54, shared)
    local function check(snap, sync)
        equal(snap.incomplete, nil)
        equal(snap.chests, 2); equal(snap.stock.Ore, 8)
        equal(snap.camps[1].stock.Ore, 3); equal(snap.camps[2].stock.Ore, 5)
        equal(snap.storage[game.guid(guid(440))], nil)
        for i, ordinary in ipairs({ a, b }) do
            equal(snap.camps[i].storageKey, game.guid(ordinary:GetId().ID))
            equal(#snap.camps[i].containers, sync and 1 or 0)
            if sync then equal(snap.camps[i].containers[1], ordinary) end
        end
        equal(snap.guildStorage.status, allowed and "known" or "denied")
        equal(snap.guildStorage.stock and snap.guildStorage.stock.Ore, allowed and 8 or nil)
    end
    local function scanBoth()
        check(game.snapshot(ctx), true)
        local stepper = game.createPreviewStepper(ctx)
        for i = 1, 64 do
            local done, snap = stepper:step(ctx, 0)
            if done then check(snap, false); return end
        end
        error("sliced storage scan did not finish")
    end
    scanBoth(); equal(reads, 0)
    allowed = true
    chest(2, 55, shared)
    scanBoth(); equal(reads, 2)
end)

test("W native multi-role stations expose each role and its own progress", function()
    local progress = {
        IsValid = valid,
        GetRegisteredWorkTypes = function() return { 1, 11 } end,
        GetRequiredRankForWorkType = function(_, s) assert(s == 1 or s == 11); return 6 end,
        GetProgressRateForWorkType = function(_, s) return s == 1 and 1 or 0.35 end,
        IsWorkTypeAtCapacity = function(_, s) return s == 1 end,
    }
    local workee = { GetWorkProgressMultiType = function() return progress end }
    local roles = assert(game.readNativeWorkRoles(workee))
    equal(roles[1].requiredRank, 6); equal(roles[1].atCapacity, true)
    equal(roles[11].progress, 0.35); equal(roles[11].atCapacity, false)
    equal(game.readNativeWorkRoles({}), nil)
end)

test("I03 collects all gatherer outputs, apart from usable chest stock", function()
    local ctx, _, _, model, container, chest = fixture()
    local output = container(300, { slot("Coal", 2), slot("Ore", 6), slot("Coal", 3) })
    model("PalMapObjectMultiProductModel", 1, 100, {
        GetCurrentProductId = function() return name("Ore") end,
        GetItemContainer = function() return output end,
        bIsWorkable = true,
    })
    local localChest = container(301, { slot("Ore", 2), slot("Oil", 1) })
    chest(1, 101, localChest)
    chest(1, 102, localChest)
    local snap = game.snapshot(ctx)
    local g = assert(snap.gatherers[1])
    equal(g.outputKnown, true)
    equal(g.outputContainerId, game.guid(guid(300)))
    equal(g.outputStock.Coal, 5)
    equal(g.outputStock.Ore, 6)
    equal(g.outputItem, "Coal")
    equal(g.outputCount, 5)
    equal(g.productItem, "Ore")
    equal(snap.stock.Ore, 2)
    equal(snap.stock.Coal, nil)
    equal(snap.camps[2].stock.Ore, nil)
    equal(snap.chests, 1)
end)

test("I03 exposes unsynchronized gatherer output as unreadable", function()
    local ctx, _, _, model, container = fixture()
    local output = container(300, { slot("Ore", 6), slot("Coal", -3) })
    model("PalMapObjectMultiProductModel", 1, 100, {
        GetItemContainer = function() return output end,
    })
    local g = game.snapshot(ctx).gatherers[1]
    equal(g.hasContainer, true)
    equal(g.outputContainerId, game.guid(guid(300)))
    equal(g.outputKnown, false)
    equal(g.outputStock, nil)
    equal(g.outputCount, 0)
    output.ItemSlotArray = nil
    g = game.snapshot(ctx).gatherers[1]
    equal(g.outputKnown, false)
    output.ItemSlotArray = {}
    g = game.snapshot(ctx).gatherers[1]
    equal(g.outputKnown, true)
    equal(next(g.outputStock), nil)
end)

test("I03 collection selects a requested non-first output and never falls back to another item", function()
    local ctx, _, _, model, container, chest = fixture()
    ctx.currentCamp = game.guid(guid(1))
    ctx.pc = { IsValid = valid, HasAuthority = valid }
    FName = name
    local coal, ore = slot("Coal", 2, 300, 0), slot("Ore", 6, 300, 1)
    local source = container(300, { coal, ore })
    for _, s in ipairs(source.ItemSlotArray) do
        s.GetSlotId = function() return { ContainerId = s.ContainerId, SlotIndex = s.SlotIndex } end
    end
    local destSlot = slot("None", 0, 301, 0)
    local dest = container(301, { destSlot })
    dest.GetItemStackCount64 = function(_, item)
        return destSlot.ItemId.StaticId:ToString() == item:ToString() and destSlot.StackCount or 0
    end
    chest(1, 101, dest)
    model("PalMapObjectMultiProductModel", 1, 100, {
        GetCurrentProductId = function() return name("Ore") end,
        GetItemContainer = function() return source end,
    })
    local recipeUtility = StaticFindObject()
    local calls = 0
    local network = {
        IsValid = valid,
        RequestMoveToContainer_ToServer = function(_, _, target, moves)
            calls = calls + 1
            equal(target.ID.A, 301)
            local move = moves[1]
            equal(move.SlotId.ContainerId.ID.A, 300)
            local src = source.ItemSlotArray[move.SlotId.SlotIndex + 1]
            equal(src, ore)
            src.StackCount = src.StackCount - move.Num
            destSlot.StackCount = destSlot.StackCount + move.Num
            destSlot.ItemId = src.ItemId
        end,
    }
    StaticFindObject = function(path)
        if path == "/Script/Pal.Default__PalUtility" then
            return { GetNetworkTransmitter = function()
                return { IsValid = valid, GetItem = function() return network end }
            end }
        elseif path == "/Script/Engine.Default__KismetGuidLibrary" then
            return { IsValid = valid, NewGuid = function() return guid(999) end }
        end
        return recipeUtility
    end
    local snap = game.snapshot(ctx)
    local g = snap.gatherers[1]
    local options = { preferredItem = "Oil", onBeforeRpc = function() end }
    local moved = game.collectStationOutput(ctx, snap, g, options)
    equal(moved, nil)
    equal(calls, 0)
    options.preferredItem = "Ore"
    local item
    moved, item = game.collectStationOutput(ctx, snap, g, options)
    equal(calls, 1)
    equal(moved, 6)
    equal(item, "Ore")
    equal(coal.StackCount, 2)
    equal(ore.StackCount, 0)
    equal(destSlot.StackCount, 6)
end)

test("I04 identifies an unavailable guild camp without assigning it an empty inventory", function()
    local ctx, _, camps, _, container, chest = fixture()
    chest(1, 101, container(301, { slot("Ore", 5) }))
    camps[3] = guid(3)
    local snap = game.snapshot(ctx)
    local missing = game.guid(guid(3))
    equal(snap.incomplete, true)
    equal(snap.campById[missing], nil)
    equal(snap.unavailableCamps[missing], "camp_unavailable")
    equal(snap.camps[1].stock.Ore, 5)
    equal(snap.camps[1].storageError, nil)
    table.remove(camps, 3)
    snap = game.snapshot(ctx)
    equal(snap.unavailableCamps[missing], nil)
    equal(snap.incomplete, nil)
end)

test("I04 the preview identifies an unreadable warehouse without publishing a partial stack count", function()
    local ctx, _, _, _, container, chest = fixture()
    local unreadable = container(301, { slot("Ore", 5), slot("Oil", -4) })
    chest(1, 101, unreadable)
    chest(2, 102, container(302, { slot("Ore", 4) }))
    local stepper = game.createPreviewStepper(ctx)
    local done, snap = stepper:step(ctx, math.huge)
    equal(done, true)
    equal(snap.incomplete, true)
    equal(snap.camps[1].storageError, "storage_contents_unreadable")
    equal(snap.camps[1].stock.Ore, nil)
    equal(snap.storage[game.guid(guid(301))], nil)
    equal(snap.camps[2].storageError, nil)
    equal(snap.camps[2].stock.Ore, 4)
    local ok = pcall(game.snapshot, ctx)
    equal(ok, false)
    unreadable.ItemSlotArray[2].StackCount = 4
    snap = game.snapshot(ctx)
    equal(snap.camps[1].stock.Ore, 5)
    equal(snap.camps[1].stock.Oil, 4)
    equal(snap.incomplete, nil)
end)

test("I05 reports object scans beyond 4096 and clears the signal on recovery", function()
    local ctx, lists, _, model, container, chest = fixture()
    local cont = container(301, { slot("Ore", 5) })
    local ordinary = chest(1, 101, cont)
    local function disposed() return { IsValid = valid, bDisposed = true } end
    local chestList = lists.PalMapObjectItemChestModel
    for i = 2, 4095 do chestList[i] = disposed() end
    local snap = game.snapshot(ctx)
    equal(snap.incomplete, nil)
    chestList[4096] = disposed()
    snap = game.snapshot(ctx)
    equal(snap.incomplete, nil)
    chestList[4097] = ordinary
    snap = game.snapshot(ctx)
    equal(snap.incomplete, true)
    equal(snap.scanTruncated.PalMapObjectItemChestModel, 4097)
    chestList[4097] = nil
    local production = model("PalMapObjectConvertItemModel", 1, 102, {
        GetCurrentRecipeId = function() return name("None") end,
        GetRemainCreateNum = function() return 0 end,
        GetProductSlot = function() return nil end,
    })
    local stations = lists.PalMapObjectConvertItemModel
    for i = 2, 4096 do stations[i] = disposed() end
    stations[4097] = production
    snap = game.snapshot(ctx)
    equal(snap.incomplete, true)
    equal(snap.scanTruncated.PalMapObjectConvertItemModel, 4097)
    equal(snap.scanTruncated.PalMapObjectItemChestModel, nil)
    stations[4097] = nil
    snap = game.snapshot(ctx)
    equal(snap.incomplete, nil)
end)

test("I06 a temporarily unreadable station has an attributable identity and recovers", function()
    local ctx, _, _, model = fixture()
    local station = model("PalMapObjectConvertItemModel", 1, 102, {
        GetCurrentRecipeId = function() return name("None") end,
        GetRemainCreateNum = function() error("temporarily unreadable") end,
        GetProductSlot = function() return slot("Ore", 5, 281, 4) end,
    })
    local stationId, campId = game.guid(guid(102)), game.guid(guid(1))
    local snap = game.snapshot(ctx)
    equal(snap.stationIds[stationId], nil)
    equal(snap.unavailableDevices[stationId].camp, campId)
    equal(snap.unavailableDevices[stationId].reason, "station_state_unreadable")
    equal(snap.campById[campId].stationError, "station_state_unreadable")
    equal(snap.camps[2].stationError, nil)
    station.GetRemainCreateNum = function() return 0 end
    snap = game.snapshot(ctx)
    equal(snap.unavailableDevices[stationId], nil)
    local loaded = snap.stationIds[stationId]
    equal(loaded.outputKnown, true)
    equal(loaded.outputContainerId, game.guid(guid(281)))
    equal(loaded.outputSlotIndex, 4)
    equal(loaded.outputCount, 5)
end)

test("I06 only a native zero marks a station queue empty, independently of pickup", function()
    local ctx, _, _, model = fixture()
    local remaining, recipe, output = 1, "smelt", slot("Ingot", 9, 281, 4)
    FName = name
    local access = { IsValid = valid, BP_FindRow = function()
        return { Product_Id = name("Ingot"), Product_Count = 1 }
    end }
    StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end
    model("PalMapObjectConvertItemModel", 1, 102, {
        GetCurrentRecipeId = function() return name(recipe) end,
        GetRemainCreateNum = function() return remaining end,
        GetProductSlot = function() return output end,
    })
    local id = game.guid(guid(102))
    local st = game.snapshot(ctx).stationIds[id]
    equal(st.queueCount, 1); equal(st.idle, false)
    remaining = -1
    st = game.snapshot(ctx).stationIds[id]
    equal(st.queueUnknown, true); equal(st.queueCount, nil); equal(st.idle, false)
    remaining = nil
    local unreadable = game.snapshot(ctx)
    equal(unreadable.stationIds[id], nil)
    equal(unreadable.unavailableDevices[id].reason, "station_state_unreadable")
    remaining, recipe, output.StackCount = 0, "None", 10
    st = game.snapshot(ctx).stationIds[id]
    equal(st.queueCount, 0); equal(st.outputCount, 10); equal(st.idle, false)
    output.StackCount = 0
    st = game.snapshot(ctx).stationIds[id]
    equal(st.queueCount, 0); equal(st.outputKnown, true); equal(st.outputCount, 0); equal(st.idle, true)
end)

test("O10 original zero-queue slot stops a managed order without crediting unrelated stock", function()
    local journal = require("industrial_journal")
    local ctx, _, _, model, container, chest = fixture()
    local ingot = slot("Ingot", 0, 551)
    chest(1, 51, container(551, { ingot }))
    local output = slot("Ingot", 10, 281, 4)
    model("PalMapObjectConvertItemModel", 1, 102, {
        GetCurrentRecipeId = function() return name("None") end,
        GetRemainCreateNum = function() return 0 end,
        GetProductSlot = function() return output end,
    })
    local stationId, campId = game.guid(guid(102)), game.guid(guid(1))
    local record = {
        orderId = "Ingot", item = "Ingot", kind = "P", count = 10, baseline = 0, delivered = 0,
        first = stationId, second = campId, recipe = "smelt", seen = true, managedPickup = true,
    }
    local snap = game.snapshot(ctx)
    record.storageKey = snap.campById[campId].storageKey
    equal(journal.observe(record, snap, 100), "waiting")
    equal(record.bufferKey, game.guid(guid(281)) .. ":4")
    -- One stack went to a backpack, while an unrelated stack arrived in a chest.
    output.StackCount, ingot.StackCount = 0, 10
    local first, pending, delta = journal.observe(record, game.snapshot(ctx), 102)
    equal(first, "checking_native_end"); equal(pending, nil); equal(delta, 0)
    local last, _, credited = journal.observe(record, game.snapshot(ctx), 104)
    equal(last, "native_ended"); equal(credited, 0); equal(record.delivered, 0)
end)

test("I07 manual invalidation refreshes unlock eligibility and world reset reloads the catalog", function()
    local ctx, _, _, model = fixture()
    ctx.playerId, ctx.world = game.guid(guid(500)), "WORLD1"
    local unlocked, count, rawOutput = false, 0, "AIcore"
    local tech = { IsValid = valid,
        IsUnlockCraftRecipe = function() count = count + 1; return unlocked end,
        IsDeniedRecipe = function() return false end }
    ctx.playerState.GetTechnologyData = function() return tech end
    local access = {
        IsValid = valid,
        BP_FindRow = function() return { Product_Id = name(rawOutput), Product_Count = 1 } end,
        GetRowNames = function() return { name("craft_core") } end,
    }
    StaticFindObject = function() return { GetItemRecipeDataTableAccess = function() return access end } end
    FName = name
    model("PalMapObjectConvertItemModel", 1, 102, {
        RecipeIds = { name("craft_core") },
        GetCurrentRecipeId = function() return name("None") end,
        GetRemainCreateNum = function() return 0 end,
        GetProductSlot = function() return nil end,
    })
    local snap = game.snapshot(ctx)
    equal(snap.recipeAvailability.AIcore.unlocked, false)
    local lockedChecks = count
    unlocked = true
    snap = game.snapshot(ctx)
    equal(snap.recipeAvailability.AIcore.unlocked, false)
    equal(count, lockedChecks)
    game.invalidateRecipeEligibility()
    snap = game.snapshot(ctx)
    equal(snap.recipeAvailability.AIcore.unlocked, true)
    assert(count > lockedChecks)
    rawOutput, ctx.world = "ChangedCore", "WORLD2"
    game.resetCaches()
    snap = game.snapshot(ctx)
    equal(snap.recipeAvailability.AIcore, nil)
    equal(snap.recipeAvailability.ChangedCore.unlocked, true)
end)

local function expeditionAttempt(path, state, onCall, retarget)
    local calls = {}
    local ctx = { pc = { IsValid = valid, HasAuthority = valid }, playerState = { IsValid = valid, PlayerId = 42 } }
    local model = { IsValid = valid, State = state, TargetMissionId = name(retarget and "Other" or "Mine") }
    local function callback(action)
        return function()
            calls[#calls + 1] = action
            if action == "mission" then model.TargetMissionId = name("Mine") end
            if onCall then onCall(model, action) end
        end
    end
    model.RequestSelectAuto_ServerInternal = callback("team")
    model.RequestStartMission_ServerInternal = callback("start")
    model.RequestUnselectAll_ServerInternal = callback("release")
    local ui = { IsValid = valid, CanStartMission = valid, RequestSelectMission = callback("mission"),
        RequestSelectAuto = callback("team"), RequestStartMission = callback("start"),
        RequestUnselectAll = callback("release"), GetCurrentState = function() return model.State end }
    local exp = { state = 1, targetMissionId = "Mine", model = model, uiModel = path == "ui" and ui or nil }
    local priorName = FName
    FName = name
    local ok, started, detail = pcall(game.startExpedition, ctx, exp,
        { autoExpedition = true, missionId = "Mine", requireMissionMatch = true })
    FName = priorName
    assert(ok, started)
    return started, table.concat(calls, ","), detail
end

test("Expedition rejects a stale Ready snapshot before choosing a mission or a team", function()
    for _, path in ipairs({ "ui", "direct" }) do
        for _, state in ipairs({ 2, 3, 0, false }) do
            local started, calls = expeditionAttempt(path, state or nil)
            equal(calls, "")
            equal(started, false)
        end
    end
    local started, calls = expeditionAttempt("ui", 3, nil, true)
    equal(calls, "")
    equal(started, false)
end)

test("Expedition rechecks native readiness after mission and team selection", function()
    local started, calls = expeditionAttempt("ui", 1, function(model, action)
        if action == "mission" then model.State = 3 end
    end, true)
    equal(calls, "mission")
    equal(started, false)
    for _, path in ipairs({ "ui", "direct" }) do
        started, calls = expeditionAttempt(path, 1, function(model, action)
            if action == "team" then model.State = 2 end
        end)
        equal(calls, "team")
        equal(started, false)
    end
end)

test("Expedition rollback requires confirmed Ready even on a launch exception", function()
    for _, path in ipairs({ "ui", "direct" }) do
        for _, state in ipairs({ 1, 2, 3, 0, false }) do
            local started, calls = expeditionAttempt(path, 1, function(model, action)
                if action == "start" then model.State = state or nil; error("launch failed") end
            end)
            equal(started, false)
            equal(calls, state == 1 and "team,start,release" or "team,start")
        end
    end
    local started, calls = expeditionAttempt("ui", 1, function(model, action)
        if action == "release" then model.State = 3; error("UI closed") end
    end)
    equal(started, false)
    equal(calls, "team,start,release")
end)

test("Explicit expedition cleanup also checks the live station", function()
    local calls = 0
    local ctx = { pc = { IsValid = valid, HasAuthority = valid } }
    local exp = { state = 1, model = { IsValid = valid, State = 3 },
        uiModel = { IsValid = valid, RequestUnselectAll = function() calls = calls + 1 end } }
    equal(game.unselectExpeditionPals(ctx, exp), false)
    equal(calls, 0)
    exp.model.State = 1
    equal(game.unselectExpeditionPals(ctx, exp), true)
    equal(calls, 1)
end)

test("Goal panel receives separately authorized shared stock without changing normal stock", function()
    local dashboard = require("industrial_dashboard")
    local content = dashboard.goalConsole({ camps = {}, stock = { Ore = 3 } }, {},
        { itemId = "Ore", selectedStock = 3, selectedPending = 2, selectedGuildShared = 8 })
    equal(content.selectedStock, 3)
    equal(content.selectedPending, 2)
    equal(content.selectedGuildShared, 8)
    local hidden = dashboard.goalConsole({ camps = {}, stock = { Ore = 3 } }, {}, { itemId = "Ore", selectedStock = 3 })
    equal(hidden.selectedGuildShared, nil)
end)

print(("%d inventory cases passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
