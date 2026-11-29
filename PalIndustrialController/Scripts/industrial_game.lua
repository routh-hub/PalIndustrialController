local M = {}

local ueHelpersOk, UEHelpers = pcall(require, "UEHelpers")
local scriptCache = {}
local recipeCache = {}
local recipeEligibilityCache = { at = 0, byPlayer = nil, map = {} }
local stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
local expeditionMissionsCache = { at = 0, byCamp = {} }
local recipeEligibilityTtlSec = 60
local expeditionMissionsTtlSec = 180
local playerCache = nil

function M.valid(object)
    if not object then return false end
    local ok, valid = pcall(function() return object:IsValid() end)
    return ok and valid == true
end

function M.resetCaches()
    scriptCache = {}
    recipeCache = {}
    recipeEligibilityCache = { at = 0, byPlayer = nil, map = {} }
    stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
    expeditionMissionsCache = { at = 0, byCamp = {} }
    playerCache = nil
end

local function findScript(path)
    local cached = scriptCache[path]
    if cached and M.valid(cached) then return cached end
    local found = StaticFindObject(path)
    if M.valid(found) then
        scriptCache[path] = found
    else
        scriptCache[path] = nil
    end
    return found
end

local function fullNameOf(object)
    if not object then return nil end
    local ok, name = pcall(function() return object.GetFullName and object:GetFullName() end)
    return ok and type(name) == "string" and name ~= "" and name or nil
end

function M.localPlayerController()
    if ueHelpersOk and UEHelpers and UEHelpers.GetEngine then
        local ok, pc = pcall(function()
            local engine = UEHelpers.GetEngine()
            if not M.valid(engine) then return nil end
            local vp = engine.GameViewport
            if not M.valid(vp) then return nil end
            local gi = (M.valid(vp.World) and vp.World.OwningGameInstance) or vp.GameInstance
            if not M.valid(gi) then return nil end
            local locals = gi.LocalPlayers
            if not locals or #locals < 1 then return nil end
            local lp = locals[1]
            if not M.valid(lp) then return nil end
            return lp.PlayerController
        end)
        if ok and M.valid(pc) then
            local pcPath = fullNameOf(pc)
            if playerCache and pcPath and playerCache.pcPath == pcPath then
                return pc
            end
            local okPal = pcall(function() return pc:GetPlayerUId() end)
            if okPal then return pc end
        end
    end
    if ueHelpersOk and UEHelpers and UEHelpers.GetPlayerController then
        local ok, pc = pcall(UEHelpers.GetPlayerController)
        if ok and M.valid(pc) then
            local okPal = pcall(function() return pc:GetPlayerUId() end)
            if okPal then return pc end
        end
    end
    if FindFirstOf then
        local pc = FindFirstOf("PalPlayerController")
        if M.valid(pc) then return pc end
    end
    return nil
end

function M.guid(value)
    if not value then return nil end
    local ok, a, b, c, d = pcall(function() return value.A, value.B, value.C, value.D end)
    if not ok or not (a and b and c and d) or (a == 0 and b == 0 and c == 0 and d == 0) then return nil end
    return ("%08x%08x%08x%08x"):format(a & 0xffffffff, b & 0xffffffff, c & 0xffffffff, d & 0xffffffff)
end

local function copyGuid(value)
    if not value then return nil end
    local ok, a, b, c, d = pcall(function() return value.A, value.B, value.C, value.D end)
    if not ok or not (a and b and c and d) or (a == 0 and b == 0 and c == 0 and d == 0) then return nil end
    return { A = a, B = b, C = c, D = d }
end

M.copyGuid = copyGuid

function M.name(value)
    local name = value and value:ToString()
    if name and name ~= "" and name ~= "None" then return name end
end

function M.player()
    local pc = M.localPlayerController()
    if not M.valid(pc) or not pc:IsLocalController() then return nil, "请先进入本地世界" end
    local pawn = pc:K2_GetPawn()
    if not M.valid(pawn) then return nil, "正在加载角色" end
    if not pc:HasAuthority() then return nil, "请在单人或房主模式下使用" end
    local utility = findScript("/Script/Pal.Default__PalUtility")
    local playerState = utility:GetLocalPlayerState(pc)
    if not M.valid(playerState) or not M.valid(playerState.GuildBelongTo) then return nil, "正在加载公会" end
    local guild = M.guid(playerState.GuildBelongTo:GetId())
    if not guild then return nil, "正在加载公会" end
    local pcPath = fullNameOf(pc)
    local world, playerId
    if playerCache and pcPath and playerCache.pcPath == pcPath then
        world, playerId = playerCache.world, playerCache.playerId
    else
        local gameState = FindFirstOf("PalGameStateInGame")
        if not M.valid(gameState) then return nil, "世界尚未就绪" end
        world = gameState:GetWorldSaveDirectoryName():ToString():upper()
        if not world:match("^[%w_%-]+$") then return nil, "无法识别存档目录" end
        playerId = M.guid(pc:GetPlayerUId())
        if not playerId then return nil, "玩家尚未就绪" end
        if pcPath then
            playerCache = { pcPath = pcPath, world = world, playerId = playerId }
        end
    end
    local manager = utility:GetBaseCampManager(pc)
    local mapManager = utility:GetMapObjectManager(pc)
    if not M.valid(manager) or not M.valid(mapManager) then return nil, "据点正在加载" end
    local currentCamp
    local camp = manager:GetInRangedBaseCamp(pawn:K2_GetActorLocation(), 0)
    if M.valid(camp) and camp:IsAvailable() and M.guid(camp:GetGroupIdBelongTo()) == guild then
        currentCamp = M.guid(camp:GetId())
    end
    return { pc = pc, pawn = pawn, playerState = playerState, playerId = playerId, guild = guild, world = world,
        currentCamp = currentCamp, baseManager = manager, mapManager = mapManager }
end

local function unpackRecipe(access, id)
    local result = {}
    local row = access:BP_FindRow(FName(id), result)
    local output = M.name(row.Product_Id)
    local count = row.Product_Count
    if not output or type(count) ~= "number" or count < 1 then return nil end
    local materials = {}
    for i = 1, 5 do
        local material = M.name(row["Material" .. i .. "_Id"])
        local units = row["Material" .. i .. "_Count"]
        if material and units > 0 then
            materials[material] = (materials[material] or 0) + units
        end
    end
    return { id = id, output = output, count = count, materials = materials }
end

local function readSlot(slot)
    if not M.valid(slot) then error("仓库有未同步的物品格") end
    local amount = slot.StackCount
    if amount < 0 then error("无效的物品数量") end
    if amount == 0 then return nil, 0 end
    local item = M.name(slot.ItemId.StaticId)
    if not item then error("库存内存在无法识别的物品") end
    return item, amount
end

local function addStock(stock, item, amount)
    if item then stock[item] = (stock[item] or 0) + amount end
end

local function registeredCamp(context, model, camps)
    if not M.valid(model) or model.bDisposed then return end
    local camp = camps[M.guid(model:GetBaseCampIdBelongTo())]
    if not camp then return end
    local id = model:GetInstanceId()
    local key = M.guid(id)
    if not key or not M.valid(context.mapManager:FindConcreteModel(id)) then return end
    local parent = context.mapManager:FindModel(model:GetModelInstanceId())
    if not M.valid(parent) then return end
    local process = parent.BuildProcess
    if M.valid(process) and not process:IsCompleted() then return end
    return camp, key, parent
end

local function readStorage(context, camps, snapshot)
    for _, chest in ipairs(FindAllOf("PalMapObjectItemChestModel") or {}) do
        local camp = registeredCamp(context, chest, camps)
        if camp then
            local privateOwner = M.guid(chest.PrivateLockPlayerUId)
            if not privateOwner or privateOwner == context.playerId then
                local module = chest:GetItemContainerModule()
                local container = M.valid(module) and module:GetContainer()
                if M.valid(container) then
                    local key = M.guid(container:GetId().ID)
                    local storage = key and snapshot.storage[key]
                    if not key then
                        snapshot.incomplete = true
                    elseif not storage then
                        storage = { camp = camp.id, stock = {} }
                        snapshot.storage[key] = storage
                        camp.storageIds[#camp.storageIds + 1] = key
                        local slots = container.ItemSlotArray
                        local size = #slots
                        if size > 4096 then error("仓库格数异常") end
                        for i = 1, size do
                            local item, amount = readSlot(slots[i])
                            addStock(storage.stock, item, amount)
                            addStock(camp.stock, item, amount)
                            addStock(snapshot.stock, item, amount)
                        end
                        camp.containers[#camp.containers + 1] = container
                        snapshot.chests = snapshot.chests + 1
                    elseif storage.camp ~= camp.id then
                        error("同一个仓库属于多个据点")
                    end
                else
                    snapshot.incomplete = true
                end
            end
        end
    end
end

local function inferSuitabilityFromMaster(masterId)
    if not masterId then return nil end
    local lower = masterId:lower()
    if lower:find("cool", 1, true) or lower:find("fridge", 1, true) or lower:find("icebox", 1, true)
        or lower:find("icecrusher", 1, true) then
        return 11 -- EPalWorkSuitability::Cool
    end
    if lower:find("blastfurnace", 1, true) or lower:find("furnace", 1, true) or lower:find("smelt", 1, true)
        or lower:find("cook", 1, true) or lower:find("campfire", 1, true) or lower:find("kitchen", 1, true)
        or lower:find("pot", 1, true) or lower:find("cauldron", 1, true) or lower:find("stove", 1, true)
        or lower:find("oven", 1, true) then
        return 1 -- EPalWorkSuitability::EmitFlame
    end
    if lower:find("medicine", 1, true) or lower:find("pharmacy", 1, true) or lower:find("alchemy", 1, true) then
        return 10 -- EPalWorkSuitability::ProductMedicine
    end
    if lower:find("crusher", 1, true) or lower:find("mill", 1, true) or lower:find("flour", 1, true) then
        return 2 -- EPalWorkSuitability::Watering
    end
    if lower:find("workbench", 1, true) or lower:find("factory", 1, true) or lower:find("weapon", 1, true)
        or lower:find("sphere", 1, true) or lower:find("gear", 1, true) or lower:find("anvil", 1, true)
        or lower:find("bench", 1, true) or lower:find("assembly", 1, true) or lower:find("conveyor", 1, true) then
        return 5 -- EPalWorkSuitability::Handcraft
    end
    if lower:find("electric", 1, true) or lower:find("generat", 1, true) then
        return 4 -- EPalWorkSuitability::GenerateElectricity
    end
    if lower:find("logging", 1, true) or lower:find("lumber", 1, true) or lower:find("deforest", 1, true)
        or lower:find("wood", 1, true) then
        return 7 -- EPalWorkSuitability::Deforest
    end
    if lower:find("oil", 1, true) or lower:find("extractor", 1, true) then
        return 9 -- EPalWorkSuitability::OilExtraction
    end
    if lower:find("mining", 1, true) or lower:find("mine", 1, true) or lower:find("stonepit", 1, true)
        or lower:find("quarry", 1, true) or lower:find("ore", 1, true) or lower:find("coal", 1, true)
        or lower:find("sulfur", 1, true) or lower:find("quartz", 1, true) or lower:find("hexolite", 1, true)
        or lower:find("chromite", 1, true) or lower:find("pit", 1, true) then
        return 8 -- EPalWorkSuitability::Mining
    end
    return nil
end

local function inferSuitabilityFromProduct(productItem)
    if not productItem then return nil end
    local lower = productItem:lower()
    if lower:find("wood", 1, true) or lower:find("log", 1, true) then
        return 7 -- Deforest
    end
    if lower:find("oil", 1, true) then
        return 9 -- OilExtraction
    end
    if lower:find("stone", 1, true) or lower:find("ore", 1, true) or lower:find("coal", 1, true)
        or lower:find("sulfur", 1, true) or lower:find("quartz", 1, true) or lower:find("hexolite", 1, true)
        or lower:find("chromite", 1, true) or lower:find("crystal", 1, true) or lower:find("paldium", 1, true) then
        return 8 -- Mining
    end
    return nil
end

local function unwrapWorkItem(elem)
    if elem == nil then return nil end
    if type(elem) == "userdata" or type(elem) == "table" then
        local ok, getter = pcall(function() return elem.get end)
        if ok and type(getter) == "function" then
            local okGet, val = pcall(getter, elem)
            if okGet then return val end
        end
    end
    return elem
end

local function readStationRuntime(model, parent, station)
    pcall(function()
        if M.valid(parent) and parent.MapObjectMasterDataId then
            station.masterId = M.name(parent.MapObjectMasterDataId)
        end
    end)
    pcall(function()
        if model.GetEnergyModule then
            local energy = model:GetEnergyModule()
            if M.valid(energy) then
                local required = energy:IsRequiredEnergy()
                station.energyRequired = required == true
                if station.energyRequired then
                    -- EPalMapObjectEnergyModuleStatusType: 0=Providable, 1=Waiting
                    station.energyWaiting = energy:GetCurrentState() == 1
                end
            end
        end
    end)
    pcall(function()
        if model.GetWorkeeModule then
            local workee = model:GetWorkeeModule()
            if M.valid(workee) then
                station.cannotApproach = workee:CannotApproachByWork() == true
                local work = workee:GetWork()
                if M.valid(work) then
                    local workGuidRaw = nil
                    pcall(function()
                        if work.GetId then workGuidRaw = work:GetId() end
                        if not M.guid(workGuidRaw) and work.GetWorkId then workGuidRaw = work:GetWorkId() end
                        if not M.guid(workGuidRaw) then workGuidRaw = work.ID end
                    end)
                    local wid = M.guid(workGuidRaw)
                    if wid then
                        station.workId = wid
                        station.workGuid = copyGuid(workGuidRaw)
                    end
                    pcall(function()
                        local st = work.CurrentState
                        if type(st) == "number" then station.workState = st end
                    end)
                    pcall(function()
                        local ft = work.GetAssignableFixedType and work:GetAssignableFixedType() or work.AssignableFixedType
                        if type(ft) == "number" then station.assignableFixedType = ft end
                    end)
                    pcall(function()
                        local locs = work.AssignLocations
                        station.maxWorkers = locs and #locs or 0
                    end)

                    local assignedCount, fixedCount = 0, 0
                    local assignedPalIds, fixedPalIds = {}, {}
                    local scannedAssignList = false

                    local function scanAssignItems(items)
                        if not items then return false end
                        local count = math.min(#items, 16)
                        if count <= 0 then return false end
                        local hadWorkAssign = false
                        for i = 1, count do
                            pcall(function()
                                local elem = unwrapWorkItem(items[i])
                                local wa = elem and elem.WorkAssign
                                if M.valid(wa) then
                                    hadWorkAssign = true
                                    if not station.workSuitability and wa.GetWorkSuitability then
                                        local okS, s = pcall(function() return wa:GetWorkSuitability() end)
                                        if okS and type(s) == "number" and s >= 1 and s <= 13 then
                                            station.workSuitability = s
                                        end
                                    end
                                    local isAssigned = wa.IsAssigned and wa:IsAssigned() == true
                                    if isAssigned then
                                        assignedCount = assignedCount + 1
                                        local idObj = (wa.GetAssignedIndividualId and wa:GetAssignedIndividualId()) or wa.AssignedIndividualId
                                        local instKey = idObj and M.guid(idObj.InstanceId)
                                        if instKey then assignedPalIds[instKey] = true end
                                        local isFixed = (wa.IsFixed and wa:IsFixed() == true) or wa.bFixed == true
                                        if isFixed then
                                            fixedCount = fixedCount + 1
                                            if instKey then fixedPalIds[instKey] = true end
                                        end
                                    end
                                end
                            end)
                        end
                        return hadWorkAssign
                    end

                    pcall(function()
                        local repArr = work.AssignRepInfoArray
                        local items = repArr and repArr.Items
                        if items and scanAssignItems(items) then
                            scannedAssignList = true
                        end
                    end)

                    if not scannedAssignList then
                        local okInfo, info = pcall(function()
                            if not work.GetWorkAssignInfo then return nil end
                            local out = {}
                            work:GetWorkAssignInfo(out)
                            return out
                        end)
                        if okInfo and type(info) == "table" then
                            local list = info.OutWorkAssignInfo or info
                            if type(list) == "table" or type(list) == "userdata" then
                                if not scanAssignItems(list) then
                                    local okLen, len = pcall(function() return #list end)
                                    if okLen and type(len) == "number" and len > 0 then
                                        assignedCount = len
                                    end
                                end
                            end
                        end
                    end

                    station.assignedWorkers = assignedCount
                    station.fixedWorkers = fixedCount
                    station.assignedPalIds = assignedPalIds
                    station.fixedPalIds = fixedPalIds

                    if not station.workSuitability then
                        local okSuit, suit = pcall(function()
                            if work.GetWorkSuitability then return work:GetWorkSuitability() end
                        end)
                        if okSuit and type(suit) == "number" and suit >= 1 and suit <= 13 then
                            station.workSuitability = suit
                        end
                    end
                end
                local progress = workee:GetWorkProgress()
                if M.valid(progress) then
                    local okRate, rate = pcall(function() return progress:GetProgressRate() end)
                    if okRate and type(rate) == "number" then station.workProgress = rate end
                end
            end
        end
    end)
    if not station.workSuitability then
        station.workSuitability = inferSuitabilityFromMaster(station.masterId)
    end
end

local function readStations(context, camps, snapshot)
    local utility = findScript("/Script/Pal.Default__PalMasterDataTablesUtility")
    local access = utility:GetItemRecipeDataTableAccess(context.pc)
    if not M.valid(access) then error("配方表还未就绪") end
    local technology = context.playerState:GetTechnologyData()
    if not M.valid(technology) then error("科技列表还未就绪") end
    local eligMap, stationRecMap = nil, nil
    if context and context.playerId ~= nil then
        local now = os.time()
        local eligKey = tostring(context.world or "") .. ":" .. tostring(context.playerId)
        if recipeEligibilityCache.byPlayer ~= eligKey
            or (now - (recipeEligibilityCache.at or 0)) >= recipeEligibilityTtlSec then
            recipeEligibilityCache = { at = now, byPlayer = eligKey, map = {} }
            stationRecipesCache = { at = now, byPlayer = eligKey, byStation = {} }
        end
        eligMap = recipeEligibilityCache.map
        stationRecMap = stationRecipesCache.byStation
    end
    local craftable = {}
    local missingRecipes = {}
    local function recipe(id)
        if not id or missingRecipes[id] then return nil end
        local cached = recipeCache[id]
        if cached == nil then
            cached = unpackRecipe(access, id)
            if not cached then
                missingRecipes[id] = true
                return nil
            end
            recipeCache[id] = cached
        end
        snapshot.recipes[id] = cached
        return cached
    end
    for _, model in ipairs(FindAllOf("PalMapObjectConvertItemModel") or {}) do
        local camp, id, parent = registeredCamp(context, model, camps)
        if camp and not snapshot.stationIds[id] then
            local station = { id = id, camp = camp.id, recipes = {}, model = model }
            local cachedIds = stationRecMap and stationRecMap[id] or nil
            if cachedIds then
                for i = 1, #cachedIds do
                    local recipeId = cachedIds[i]
                    if recipe(recipeId) ~= nil then
                        station.recipes[recipeId] = true
                    end
                end
            else
                local ids = model.RecipeIds
                local unlockedList = stationRecMap and {} or nil
                for i = 1, #ids do
                    local recipeId = M.name(ids[i])
                    if recipeId then
                        if craftable[recipeId] == nil then
                            local unlocked
                            if eligMap and eligMap[recipeId] ~= nil then
                                unlocked = eligMap[recipeId]
                            else
                                local name = FName(recipeId)
                                unlocked = technology:IsUnlockCraftRecipe(name) and not technology:IsDeniedRecipe(name)
                                if eligMap then eligMap[recipeId] = unlocked end
                            end
                            craftable[recipeId] = unlocked and recipe(recipeId) ~= nil
                        end
                        if craftable[recipeId] then
                            station.recipes[recipeId] = true
                            if unlockedList then unlockedList[#unlockedList + 1] = recipeId end
                        end
                    end
                end
                if stationRecMap and unlockedList then
                    stationRecMap[id] = unlockedList
                end
            end
            local current = recipe(M.name(model:GetCurrentRecipeId()))
            local remaining = model:GetRemainCreateNum()
            local outputSlot = model:GetProductSlot()
            local item, amount = nil, 0
            if M.valid(outputSlot) then
                item, amount = readSlot(outputSlot)
                addStock(snapshot.buffered, item, amount)
            end
            if current and remaining > 0 then
                station.queueItem, station.queueCount = current.output, remaining * current.count
                addStock(snapshot.queued, station.queueItem, station.queueCount)
            elseif current and remaining < 0 then
                snapshot.unknownPending[current.output] = true
                station.queueItem, station.queueUnknown = current.output, true
            elseif remaining ~= 0 then
                snapshot.incomplete = true
            end
            station.outputItem, station.outputCount = item, amount
            station.activeRecipe = current and current.id
            station.idle = remaining == 0 and amount == 0 and current == nil
            readStationRuntime(model, parent, station)
            snapshot.stations[#snapshot.stations + 1] = station
            snapshot.stationIds[id] = station
            camp.stationCount = (camp.stationCount or 0) + 1
        end
    end
    table.sort(snapshot.stations, function(a, b) return a.id < b.id end)
end

-- Reads registered resource gathering pits (PalMapObjectProductItemModel).
-- Verified in CXXHeaderDump/Pal.hpp: bIsWorkable, ProductItemId, GetProductItemId().
local function readGatherers(context, camps, snapshot)
    local okList, models = pcall(function()
        return FindAllOf and FindAllOf("PalMapObjectProductItemModel") or {}
    end)
    if not okList or type(models) ~= "table" then return end
    local seen = {}
    for _, model in ipairs(models) do
        local okReg, camp, id, parent = pcall(registeredCamp, context, model, camps)
        if okReg and camp and id and not seen[id] then
            seen[id] = true
            local productItem = nil
            pcall(function()
                if model.GetProductItemId then
                    productItem = M.name(model:GetProductItemId())
                end
                if not productItem and model.ProductItemId then
                    productItem = M.name(model.ProductItemId)
                end
            end)
            local isWorkable = false
            pcall(function()
                isWorkable = model.bIsWorkable == true
            end)
            local gatherer = {
                id = id,
                camp = camp.id,
                campGuid = camp.guid,
                productItem = productItem,
                isWorkable = isWorkable,
            }
            readStationRuntime(model, parent, gatherer)
            if not gatherer.workSuitability then
                gatherer.workSuitability = inferSuitabilityFromProduct(productItem)
            end
            gatherer.model = nil
            snapshot.gatherers[#snapshot.gatherers + 1] = gatherer
        end
    end
    table.sort(snapshot.gatherers, function(a, b) return a.id < b.id end)
end

-- Lightweight expedition station scan (PalMapObjectCharacterTeamMissionModel).
-- Avoids calling GetSelectableMissionInfos(out) on every refresh to prevent UE4SS TArray<UStruct> GC churn & lag.
-- Detailed UIModel + missions list are resolved lazily only when actually dispatching an expedition.
local function readExpeditions(context, camps, snapshot)
    local okList, models = pcall(function()
        return FindAllOf and FindAllOf("PalMapObjectCharacterTeamMissionModel") or {}
    end)
    if not okList or type(models) ~= "table" then return end

    local seen = {}
    for _, model in ipairs(models) do
        local okReg, camp, id = pcall(registeredCamp, context, model, camps)
        if okReg and camp and id and not seen[id] then
            seen[id] = true
            local stateVal, targetMissionId = 0, nil
            pcall(function()
                if type(model.State) == "number" then stateVal = model.State end
            end)
            pcall(function()
                if model.TargetMissionId then targetMissionId = M.name(model.TargetMissionId) end
            end)
            snapshot.expeditions[#snapshot.expeditions + 1] = {
                id = id,
                camp = camp.id,
                state = stateVal,
                targetMissionId = targetMissionId,
                model = model,
            }
        end
    end
    table.sort(snapshot.expeditions, function(a, b) return a.id < b.id end)
end

-- Lazily resolves an Expedition Station's UIModel and caches its selectable missions for 180s.
-- Only invoked when dispatching an expedition (never on normal inventory refreshes).
function M.resolveExpeditionDetails(context, expedition)
    if type(expedition) ~= "table" or not expedition.id then return end
    local uiModel = expedition.uiModel
    if not M.valid(uiModel) then
        local function matchUiModel(um)
            if not M.valid(um) then return false end
            local okId, outId = pcall(function()
                if not um.GetConcreteModelInstanceId then return nil end
                local out = {}
                local ok = um:GetConcreteModelInstanceId(out)
                if ok == false then return nil end
                return out.OutID or out.OutId or out
            end)
            return okId and M.guid(outId) == expedition.id
        end
        pcall(function()
            for _, um in ipairs(FindAllOf and FindAllOf("PalUIMapObjectCharacterTeamMissionModel") or {}) do
                if matchUiModel(um) then uiModel = um; return end
            end
        end)
        if not M.valid(uiModel) then
            pcall(function()
                for _, param in ipairs(FindAllOf and FindAllOf("PalUIMapObjectStatusIndicatorParameter_TeamMission") or {}) do
                    if M.valid(param) then
                        local um = (param.GetUIModel and param:GetUIModel()) or param.UIModel
                        if matchUiModel(um) then uiModel = um; return end
                    end
                end
            end)
        end
    end

    expedition.uiModel = M.valid(uiModel) and uiModel or nil
    expedition.hasUiModel = expedition.uiModel ~= nil
    if not expedition.uiModel then return end

    local now = os.time()
    local cacheKey = tostring(context and context.world or "") .. ":" .. tostring(expedition.id)
    local cached = expeditionMissionsCache.byCamp[cacheKey]
    if cached and (now - (cached.at or 0)) < expeditionMissionsTtlSec then
        expedition.missions = cached.missions
        return
    end

    local missions = {}
    pcall(function()
        if uiModel.GetSelectableMissionInfos then
            local out = {}
            uiModel:GetSelectableMissionInfos(out)
            local list = out.OutInfos or out
            if type(list) == "table" or type(list) == "userdata" then
                local count = math.min(#list, 64)
                for i = 1, count do
                    pcall(function()
                        local info = unwrapWorkItem(list[i])
                        local mid = info and info.MissionId and M.name(info.MissionId)
                        if mid then
                            local rMap, rList = {}, {}
                            local rArr = info.RewardStaticItemIds
                            if rArr then
                                for j = 1, math.min(#rArr, 32) do
                                    pcall(function()
                                        local rItem = M.name(unwrapWorkItem(rArr[j]))
                                        if rItem and not rMap[rItem] then
                                            rMap[rItem] = true
                                            rList[#rList + 1] = rItem
                                        end
                                    end)
                                end
                            end
                            local md = info.MasterData
                            missions[#missions + 1] = {
                                id = mid,
                                enabled = info.bEnableChallenge == true,
                                rewards = rMap,
                                rewardList = rList,
                                requiredSeconds = md and type(md.RequiredSeconds) == "number" and md.RequiredSeconds or 0,
                                recommendedStrength = md and type(md.RecommendedStrength) == "number" and md.RecommendedStrength or 0,
                            }
                        end
                    end)
                end
            end
        end
    end)
    expedition.missions = missions
    if #missions > 0 then
        expeditionMissionsCache.byCamp[cacheKey] = { at = now, missions = missions }
    end
end

function M.snapshot(context)
    local snapshot = {
        camps = {}, campById = {}, stock = {}, storage = {}, stations = {}, stationIds = {},
        gatherers = {}, expeditions = {}, recipes = {}, chests = 0,
        queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {}, manualReview = {},
    }
    local camps = snapshot.campById
    local baseIds = context.playerState.GuildBelongTo.BaseCampIds
    for i = 1, #baseIds do
        local guid = baseIds[i]
        local id = M.guid(guid)
        local result = {}
        local found = context.baseManager:TryGetModel(guid, result)
        local model = result.OutModel
        if not id or not found or not M.valid(model) or not model:IsAvailable()
            or M.guid(model:GetGroupIdBelongTo()) ~= context.guild then
            snapshot.incomplete = true
        elseif not camps[id] then
            local named, name = pcall(function() return model:GetBaseCampName():ToString() end)
            local camp = { id = id, guid = copyGuid(guid), name = named and name ~= "" and name or id, stationCount = 0, chestCount = 0,
                stock = {}, containers = {}, storageIds = {} }
            camps[id] = camp
            snapshot.camps[#snapshot.camps + 1] = camp
        end
    end
    table.sort(snapshot.camps, function(a, b) return a.id < b.id end)
    readStorage(context, camps, snapshot)
    for _, camp in ipairs(snapshot.camps) do
        table.sort(camp.storageIds)
        camp.chestCount = #camp.storageIds
        camp.storageKey = table.concat(camp.storageIds, ",")
        camp.storageIds = nil
    end
    readStations(context, camps, snapshot)
    readGatherers(context, camps, snapshot)
    readExpeditions(context, camps, snapshot)
    return snapshot
end

function M.itemLabel(context, id)
    local ok, label = pcall(function()
        local output = {}
        local utility = findScript("/Script/Pal.Default__PalUIUtility")
        utility:GetItemName(context.pc, FName(id), output)
        local value = output.outName or output.OutName
        if value then return value:ToString() end
    end)
    return ok and label and label ~= "" and label or id
end

function M.invalidateRecipeEligibility()
    recipeEligibilityCache = { at = 0, byPlayer = nil, map = {} }
    stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
end

local function prepareOrder(context, station, recipe, batches)
    local factory = station.model
    local convertClass = findScript("/Script/Pal.PalUIConvertItemModel")
    local view = StaticConstructObject(convertClass, context.pc)
    if not M.valid(view) then return nil, "无法创建生产请求" end
    view:Initialize(factory)
    local settings = view.ProductSettingModel
    if not M.valid(settings) then return nil, "设备生产设置未就绪" end
    settings:SelectRecipe(FName(recipe.id))
    local actualBatches = batches
    if settings.CalcMaxProductableNum then
        local okMax, maxProd = pcall(function() return settings:CalcMaxProductableNum() end)
        if okMax and type(maxProd) == "number" then
            if maxProd <= 0 then
                return nil, "原版判定缺少材料", "material"
            end
            actualBatches = math.min(actualBatches, math.floor(maxProd))
        end
    end
    settings:SetProductNumByInput(actualBatches)
    local accepted = settings:GetProductNum()
    if M.name(settings:GetRecipeId()) ~= recipe.id
        or type(accepted) ~= "number" or accepted < 1 or accepted > actualBatches or accepted ~= math.floor(accepted) then
        return nil, "原版面板无法接受该批量"
    end
    actualBatches = accepted
    local result = view:CanStartProduction()
    if result ~= 0 then
        local reasons = { [1] = { "配方不可用", "recipe" }, [2] = { "设备脱离加载范围", "access" },
            [3] = { "能源模块不可用", "energy" }, [4] = { "原版判定缺少材料", "material" },
            [5] = { "能源不足", "energy" } }
        local reason = reasons[result]
        if reason then return nil, reason[1], reason[2] end
        return nil, "原版生产校验返回 " .. tostring(result), "unknown"
    end
    return view, nil, nil, actualBatches
end

function M.startOrder(context, station, recipe, batches, beforeRequest, options)
    local factory = station.model
    if not station.idle or not station.recipes[recipe.id] or not M.valid(factory) or factory.bDisposed then
        return nil, "设备已变动"
    end
    local remote = context.currentCamp ~= station.camp
    if remote then
        if not (options and options.experimentalRemoteDispatch == true) then
            return nil, "等待进入生产据点"
        end
        if context.pc and context.pc.HasAuthority then
            local okAuth, hasAuth = pcall(function() return context.pc:HasAuthority() end)
            if not okAuth or hasAuth ~= true then
                return nil, "远程下单仅限单人或房主权威端", "access"
            end
        end
    end
    if M.guid(factory:GetBaseCampIdBelongTo()) ~= station.camp then return nil, "设备已移动" end
    local output = factory:GetProductSlot()
    if M.name(factory:GetCurrentRecipeId()) or factory:GetRemainCreateNum() ~= 0
        or (M.valid(output) and output.StackCount ~= 0) then return nil, "设备已接单", "queue" end
    local view, why, code, actualBatches
    if remote then
        local prepOk
        prepOk, view, why, code, actualBatches = pcall(prepareOrder, context, station, recipe, batches)
        if not prepOk then return nil, "远程设备校验失败: " .. tostring(view), "access" end
    else
        view, why, code, actualBatches = prepareOrder(context, station, recipe, batches)
    end
    if not view then return nil, why, code end
    beforeRequest(actualBatches or batches)
    if not factory:IsTransportToStorage() then
        view:UpdateProductSetting_TransportToStorage(true)
    end
    view:StartProduction()
    return M.name(factory:GetCurrentRecipeId()) == recipe.id and factory:GetRemainCreateNum() > 0,
        "已提交原版订单，等待设备确认"
end

local function destinationSlot(container, item)
    local slots = container.ItemSlotArray
    local empty
    for i = 1, #slots do
        local slot = slots[i]
        local existing, amount = readSlot(slot)
        if amount == 0 then empty = true end
        if existing == item and not slot:IsMaxStack() then return true end
    end
    return empty
end

function M.move(context, snapshot, request, beforeRequest, options)
    local source, destination = snapshot.campById[request.source], snapshot.campById[request.destination]
    if not source or not destination or source.id == destination.id then return nil, "调拨路径不可用" end
    local remote = context.currentCamp ~= destination.id
    if remote then
        if not (options and options.experimentalRemoteDispatch == true) then
            return nil, "等待进入调拨目标据点", "access"
        end
        if context.pc and context.pc.HasAuthority then
            local okAuth, hasAuth = pcall(function() return context.pc:HasAuthority() end)
            if not okAuth or hasAuth ~= true then
                return nil, "远程调拨仅限单人或房主权威端", "access"
            end
        end
    end
    local item = FName(request.item)
    local utility = findScript("/Script/Pal.Default__PalUtility")
    local transmitter = utility:GetNetworkTransmitter(context.pc)
    local network = M.valid(transmitter) and transmitter:GetItem()
    if not M.valid(network) then return nil, "物品移动接口尚未就绪" end
    local guidLibrary = findScript("/Script/Engine.Default__KismetGuidLibrary")
    for _, from in ipairs(source.containers) do
        if (not remote or M.valid(from)) and from:GetItemStackCount64(item) > 0 then
            local slots = from.ItemSlotArray
            for i = 1, #slots do
                local slot = slots[i]
                local id, available = readSlot(slot)
                if id == request.item then
                    for _, into in ipairs(destination.containers) do
                        if (not remote or M.valid(into)) and destinationSlot(into, request.item) then
                            local beforeSource = from:GetItemStackCount64(item)
                            local beforeDestination = into:GetItemStackCount64(item)
                            local amount = math.min(available, request.amount)
                            local ticket = guidLibrary:NewGuid()
                            beforeRequest(amount)
                            network:RequestMoveToContainer_ToServer(ticket, into:GetId(),
                                { { SlotId = slot:GetSlotId(), Num = amount } })
                            local removed = beforeSource - from:GetItemStackCount64(item)
                            local received = into:GetItemStackCount64(item) - beforeDestination
                            if removed == received and received > 0 and received <= amount then return received end
                            if removed ~= 0 or received ~= 0 then error("调拨前后物品数量不一致") end
                            return false, "原版尚未确认调拨"
                        end
                    end
                    return nil, "目的地无可用仓库格"
                end
            end
        end
    end
    return nil, "来源仓库缺料"
end

local function validGuidArg(g)
    if not g then return false end
    if type(g) == "string" then return g ~= "" end
    if type(g) == "table" or type(g) == "userdata" then
        local ok, hex = pcall(function() return M.guid(g) end)
        return ok and hex ~= nil
    end
    return false
end

local function validIndividualIdArg(id)
    if not id then return false end
    if type(id) == "string" then return id ~= "" end
    if type(id) == "table" or type(id) == "userdata" then
        local ok, hex = pcall(function()
            return id.InstanceId and M.guid(id.InstanceId) or nil
        end)
        return ok and hex ~= nil
    end
    return false
end

local function callBaseCampWorkerRpc(context, baseCampGuid, workGuid, individualId, methodName)
    if not context or not M.valid(context.pc) then
        return false, "玩家控制器未就绪"
    end
    if not validGuidArg(baseCampGuid) or not validGuidArg(workGuid) or not validIndividualIdArg(individualId) then
        return false, "分配参数不完整"
    end
    local ok, err = pcall(function()
        if not context.pc.HasAuthority or not context.pc:HasAuthority() then
            error("仅限单人或房主权威端执行")
        end
        local utility = findScript("/Script/Pal.Default__PalUtility")
        if not M.valid(utility) then error("PalUtility 未就绪") end
        local transmitter = utility:GetNetworkTransmitter(context.pc)
        local baseCampNet = M.valid(transmitter) and transmitter:GetBaseCamp()
        if not M.valid(baseCampNet) then error("据点网络组件未就绪") end
        baseCampNet[methodName](baseCampNet, baseCampGuid, workGuid, individualId)
    end)
    if not ok then
        return false, tostring(err)
    end
    return true
end

-- L4-verified Pal fixed work assignment in base camp.
-- Verified signature in CXXHeaderDump/Pal.hpp:
-- UPalNetworkBaseCampComponent::RequestFixedAssignWorkInBaseCamp_ToServer(
--     const FGuid& BaseCampId, const FGuid& WorkId, const FPalInstanceID& IndividualId)
function M.assignWorker(context, baseCampGuid, workGuid, individualId, options)
    if not (options and (options.palAutoDispatch == true or options.experimentalPalAutoAssign == true)) then
        return false, "帕鲁自动调度已禁用"
    end
    return callBaseCampWorkerRpc(context, baseCampGuid, workGuid, individualId, "RequestFixedAssignWorkInBaseCamp_ToServer")
end

-- L4-verified Pal work unassignment in base camp (always allowed for cleanup on authority).
-- Verified signature in CXXHeaderDump/Pal.hpp:
-- UPalNetworkBaseCampComponent::RequestUnassignWorkInBaseCamp_ToServer(
--     const FGuid& BaseCampId, const FGuid& WorkId, const FPalInstanceID& IndividualId)
function M.unassignWorker(context, baseCampGuid, workGuid, individualId, options)
    return callBaseCampWorkerRpc(context, baseCampGuid, workGuid, individualId, "RequestUnassignWorkInBaseCamp_ToServer")
end

-- Isolated, default-OFF experimental Pal fixed work assignment.
-- Verified signature in CXXHeaderDump/Pal.hpp:
-- UPalNetworkBaseCampComponent::RequestFixedAssignWorkInBaseCamp_ToServer(
--     const FGuid& BaseCampId, const FGuid& WorkId, const FPalInstanceID& IndividualId)
function M.experimentalAssignWorker(context, campId, workId, individualId, options)
    if not (options and options.experimentalPalAutoAssign == true) then
        return false, "实验性帕鲁自动分配默认禁用"
    end
    return callBaseCampWorkerRpc(context, campId, workId, individualId, "RequestFixedAssignWorkInBaseCamp_ToServer")
end

-- Expedition auto-dispatch supporting both UPalUIMapObjectCharacterTeamMissionModel (mission select +
-- auto-team + CanStartMission + start) and direct UPalMapObjectCharacterTeamMissionModel fallback.
-- Verified signatures in CXXHeaderDump/Pal.hpp:26694-26696 & 36531-36552.
function M.startExpedition(context, expedition, options)
    if not (options and (options.autoExpedition == true or options.experimentalAutoExpedition == true)) then
        return false, "远征自动派遣未启用"
    end
    if not context or not M.valid(context.pc) or not M.valid(context.playerState) then
        return false, "玩家控制器或状态未就绪"
    end
    if type(expedition) ~= "table" or not M.valid(expedition.model) then
        return false, "远征所实例未就绪"
    end
    if expedition.state ~= 1 then
        return false, "远征所未处于待命状态"
    end
    local missionId = (options and options.missionId) or expedition.targetMissionId
    local hasUi = M.valid(expedition.uiModel)
    if not hasUi and (not expedition.targetMissionId or expedition.targetMissionId == "") then
        return false, "远征所未选定目标任务（请先在远征所面板选一次任务）"
    end
    if hasUi and (not missionId or missionId == "") then
        return false, "未指定可执行远征任务"
    end
    local didSelect = false
    local ok, started, detail = pcall(function()
        if not context.pc.HasAuthority or not context.pc:HasAuthority() then
            error("仅限单人或房主权威端执行")
        end
        local model = expedition.model
        if model.bDisposed then error("远征所已移除") end

        if hasUi then
            local um = expedition.uiModel
            if missionId and missionId ~= "" and missionId ~= expedition.targetMissionId and um.RequestSelectMission then
                um:RequestSelectMission(FName(missionId))
            end
            if um.RequestSelectAuto then
                didSelect = true
                um:RequestSelectAuto()
            end
            if um.CanStartMission and um:CanStartMission() ~= true then
                return false, "帕鲁终端可用帕鲁或属性战力未满足远征要求（已自动释放选队）"
            end
            if um.RequestStartMission then
                um:RequestStartMission()
            end
            local st = (um.GetCurrentState and um:GetCurrentState()) or model.State
            if st == 2 or model.State == 2 then
                return true, missionId or expedition.targetMissionId
            end
            return false, "远征队条件未满足，未出发（已自动释放选队）"
        end

        local playerId = context.playerState.GetPlayerId and context.playerState:GetPlayerId() or context.playerState.PlayerId
        if type(playerId) ~= "number" then
            error("无法获取玩家网络 ID")
        end
        if not model.RequestStartMission_ServerInternal then
            error("远征所发车接口不可用")
        end
        if model.RequestSelectAuto_ServerInternal then
            didSelect = true
            model:RequestSelectAuto_ServerInternal(playerId)
        end
        model:RequestStartMission_ServerInternal(playerId)
        if model.State == 2 then
            return true, missionId
        end
        return false, "远征队条件未满足，未出发（已自动释放选队）"
    end)

    -- CRITICAL: Guarantee rollback even if an exception was thrown after RequestSelectAuto*!
    if didSelect and (not ok or started ~= true) and M.valid(expedition.model) then
        local stNow = nil
        pcall(function() stNow = expedition.model.State end)
        if stNow ~= 2 then
            local rolledBack = false
            if hasUi and M.valid(expedition.uiModel) and expedition.uiModel.RequestUnselectAll then
                rolledBack = pcall(function() expedition.uiModel:RequestUnselectAll() end)
            end
            if not rolledBack and expedition.model.RequestUnselectAll_ServerInternal then
                pcall(function()
                    local pid = context.playerState.GetPlayerId and context.playerState:GetPlayerId() or context.playerState.PlayerId
                    if type(pid) == "number" then
                        expedition.model:RequestUnselectAll_ServerInternal(pid)
                    end
                end)
            end
        end
    end

    if not ok then
        return false, tostring(started)
    end
    if started ~= true then
        return false, tostring(detail or "远征队条件未满足，未出发")
    end
    return true, ("已自动派遣远征：%s"):format(tostring(detail or ""))
end

-- Explicitly release any pre-selected Pals staged on an idle (State == 1) Expedition Station.
function M.unselectExpeditionPals(context, expedition)
    if not context or not M.valid(context.pc) or type(expedition) ~= "table" or not M.valid(expedition.model) then
        return false
    end
    if expedition.state ~= 1 then return false end
    local ok, done = pcall(function()
        if not context.pc.HasAuthority or not context.pc:HasAuthority() then return false end
        if M.valid(expedition.uiModel) and expedition.uiModel.RequestUnselectAll then
            expedition.uiModel:RequestUnselectAll()
            return true
        end
        local playerId = context.playerState and (context.playerState.GetPlayerId and context.playerState:GetPlayerId() or context.playerState.PlayerId)
        if type(playerId) == "number" and expedition.model.RequestUnselectAll_ServerInternal then
            expedition.model:RequestUnselectAll_ServerInternal(playerId)
            return true
        end
        return false
    end)
    return ok and done == true
end

return M
