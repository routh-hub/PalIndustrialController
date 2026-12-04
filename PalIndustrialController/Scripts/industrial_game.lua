local M = {}
local journal = require("industrial_journal")

local ueHelpersOk, UEHelpers = pcall(require, "UEHelpers")
local scriptCache = {}
local recipeCache = {}
local palLabelCache = {}
local stationLabelCache = {}
local missionLabelCache = {}
local recipeCatalogByOutput
local recipeCatalogRetryAt
local recipeEligibilityCache = { at = 0, byPlayer = nil, map = {}, availSig = nil, availCatalog = nil, availMap = nil }
local stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
local expeditionMissionsCache = { at = 0, byCamp = {} }
local recipeCatalogRetryTtlSec = 60
local recipeEligibilityTtlSec = 300
local expeditionMissionsTtlSec = 180
local playerCache = nil

local function callIsValid(object)
    return object:IsValid()
end

local function callGetFullName(object)
    return object.GetFullName and object:GetFullName()
end

local function callGetPlayerUId(pc)
    return pc:GetPlayerUId()
end

local function readGuidFields(value)
    return value.A, value.B, value.C, value.D
end

local function callToString(val)
    return val:ToString()
end

local function getElemGetter(elem)
    return elem.get
end

local function callGetRowNames(access)
    return access:GetRowNames()
end

local function readLength(list)
    return #list
end

local function callGetWorkSuitability(obj)
    if obj.GetWorkSuitability then return obj:GetWorkSuitability() end
end

local function callGetProgressRate(progress)
    return progress:GetProgressRate()
end

local function callGetBaseCampName(model)
    return model:GetBaseCampName():ToString()
end

local function readInstanceIdGuid(id)
    return id.InstanceId and M.guid(id.InstanceId) or nil
end

function M.valid(object)
    if not object then return false end
    local ok, valid = pcall(callIsValid, object)
    return ok and valid == true
end

function M.resetCaches()
    scriptCache = {}
    recipeCache = {}
    palLabelCache = {}
    stationLabelCache = {}
    missionLabelCache = {}
    recipeCatalogByOutput = nil
    recipeCatalogRetryAt = nil
    recipeEligibilityCache = { at = 0, byPlayer = nil, map = {}, availSig = nil, availCatalog = nil, availMap = nil }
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
    local ok, name = pcall(callGetFullName, object)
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
            local okPal = pcall(callGetPlayerUId, pc)
            if okPal then return pc end
        end
    end
    if ueHelpersOk and UEHelpers and UEHelpers.GetPlayerController then
        local ok, pc = pcall(UEHelpers.GetPlayerController)
        if ok and M.valid(pc) then
            local okPal = pcall(callGetPlayerUId, pc)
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
    local ok, a, b, c, d = pcall(readGuidFields, value)
    if not ok or not (a and b and c and d) or (a == 0 and b == 0 and c == 0 and d == 0) then return nil end
    return ("%08x%08x%08x%08x"):format(a & 0xffffffff, b & 0xffffffff, c & 0xffffffff, d & 0xffffffff)
end

local function copyGuid(value)
    if not value then return nil end
    local ok, a, b, c, d = pcall(readGuidFields, value)
    if not ok or not (a and b and c and d) or (a == 0 and b == 0 and c == 0 and d == 0) then return nil end
    return { A = a, B = b, C = c, D = d }
end

M.copyGuid = copyGuid

function M.name(value)
    local name = value and value:ToString()
    if name and name ~= "" and name ~= "None" then return name end
end

local function toText(val)
    if val == nil then return nil end
    if type(val) == "string" then
        return val ~= "" and val or nil
    end
    local ok, s = pcall(callToString, val)
    if ok and type(s) == "string" and s ~= "" then
        return s
    end
    return nil
end

function M.worldToMapCoords(worldX, worldY)
    if type(worldX) ~= "number" or type(worldY) ~= "number"
        or worldX ~= worldX or worldY ~= worldY
        or worldX == math.huge or worldX == -math.huge
        or worldY == math.huge or worldY == -math.huge then
        return nil, nil
    end
    return math.floor((worldY - 158000) / 459 + 0.5),
           math.floor((worldX + 123888) / 459 + 0.5)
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
    if not row or result.bResult == false then return nil end
    local output = M.name(row.Product_Id)
    local count = row.Product_Count
    if not output or type(count) ~= "number" or count < 1 then return nil end
    local materials = {}
    for i = 1, 5 do
        local material = M.name(row["Material" .. i .. "_Id"])
        local units = row["Material" .. i .. "_Count"]
        if type(units) == "number" and units > 0 then
            if not material then return nil end
            materials[material] = (materials[material] or 0) + units
        end
    end
    return { id = id, output = output, count = count, materials = materials }
end

local function unwrapWorkItem(elem)
    if elem == nil then return nil end
    if type(elem) == "userdata" or type(elem) == "table" then
        local ok, getter = pcall(getElemGetter, elem)
        if ok and type(getter) == "function" then
            local okGet, val = pcall(getter, elem)
            if okGet then return val end
        end
    end
    return elem
end

local function recipeRowId(raw)
    raw = unwrapWorkItem(raw)
    local id = type(raw) == "string" and raw or M.name(raw)
    if id and id ~= "" and id ~= "None" then return id end
end

local function readRecipeRowAt(names, i)
    return recipeRowId(names[i])
end

local function readRecipeCatalog(access, readRecipe)
    local now = os.time()
    if (recipeCatalogRetryAt and now < recipeCatalogRetryAt)
        or (recipeCatalogByOutput and not recipeCatalogRetryAt) then
        return recipeCatalogByOutput
    end
    if not access.GetRowNames then return recipeCatalogByOutput end
    local ok, names = pcall(callGetRowNames, access)
    local okLen, count
    if ok and names then okLen, count = pcall(readLength, names) end
    local retryAt = now + recipeCatalogRetryTtlSec
    if not okLen or type(count) ~= "number" or count <= 0 then
        recipeCatalogRetryAt = retryAt
        return recipeCatalogByOutput
    end
    local catalog = {}
    local retry = false
    for i = 1, count do
        local okId, id = pcall(readRecipeRowAt, names, i)
        if not okId then
            retry = true
        elseif id then
            local okRow, recipe = pcall(readRecipe, id)
            if not okRow then
                retry = true
            elseif recipe then
                local output = recipe.output
                catalog[output] = catalog[output] or {}
                catalog[output][#catalog[output] + 1] = recipe
            end
        end
    end
    recipeCatalogRetryAt = retryAt
    if next(catalog) then
        recipeCatalogByOutput = catalog
        if not retry then recipeCatalogRetryAt = nil end
    end
    return recipeCatalogByOutput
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

local function readContainerPreview(container)
    local slots = container.ItemSlotArray
    local size = #slots
    if size > 4096 then error("仓库格数异常") end
    local chestStock = {}
    local nonEmpty = 0
    for i = 1, size do
        local item, amount = readSlot(slots[i])
        if item then
            nonEmpty = nonEmpty + 1
            chestStock[item] = (chestStock[item] or 0) + amount
        end
    end
    return chestStock, size, nonEmpty
end

local function readStorage(context, camps, snapshot, timings)
    local tFind = os.clock()
    local chests = FindAllOf("PalMapObjectItemChestModel") or {}
    timings.storageFindMs = math.max(0, (os.clock() - tFind) * 1000)
    local tScan = os.clock()
    local rawChests, campChests, totalSlots, nonEmptySlots = 0, 0, 0, 0
    for _, chest in ipairs(chests) do
        rawChests = rawChests + 1
        local camp = registeredCamp(context, chest, camps)
        if camp then
            campChests = campChests + 1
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
                        totalSlots = totalSlots + size
                        for i = 1, size do
                            local item, amount = readSlot(slots[i])
                            if item then
                                nonEmptySlots = nonEmptySlots + 1
                                addStock(storage.stock, item, amount)
                                addStock(camp.stock, item, amount)
                                addStock(snapshot.stock, item, amount)
                            end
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
    timings.storageScanMs = math.max(0, (os.clock() - tScan) * 1000)
    timings.rawChests = rawChests
    timings.campChests = campChests
    timings.totalSlots = totalSlots
    timings.nonEmptySlots = nonEmptySlots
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
                                        local okS, s = pcall(callGetWorkSuitability, wa)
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
                        if items then
                            if scanAssignItems(items) then
                                scannedAssignList = true
                            elseif station.idle == true then
                                local okLen, len = pcall(readLength, items)
                                if okLen and len == 0 then
                                    scannedAssignList = true
                                end
                            end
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
                                    local okLen, len = pcall(readLength, list)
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
                        local okSuit, suit = pcall(callGetWorkSuitability, work)
                        if okSuit and type(suit) == "number" and suit >= 1 and suit <= 13 then
                            station.workSuitability = suit
                        end
                    end
                end
                local progress = workee:GetWorkProgress()
                if M.valid(progress) then
                    local okRate, rate = pcall(callGetProgressRate, progress)
                    if okRate and type(rate) == "number" then station.workProgress = rate end
                end
            end
        end
    end)
    if not station.workSuitability then
        station.workSuitability = inferSuitabilityFromMaster(station.masterId)
    end
end

local function getRecipeAccess(context)
    local utility = findScript("/Script/Pal.Default__PalMasterDataTablesUtility")
    local access = utility:GetItemRecipeDataTableAccess(context.pc)
    if not M.valid(access) then error("配方表还未就绪") end
    return access
end

local function getRecipeAccessAndTech(context)
    local access = getRecipeAccess(context)
    local technology = context.playerState:GetTechnologyData()
    if not M.valid(technology) then error("科技列表还未就绪") end
    return access, technology
end

local function ensureRecipeEligibilityCache(context)
    if context and context.playerId ~= nil then
        local now = os.time()
        local eligKey = tostring(context.world or "") .. ":" .. tostring(context.playerId)
        if recipeEligibilityCache.byPlayer ~= eligKey
            or (now - (recipeEligibilityCache.at or 0)) >= recipeEligibilityTtlSec then
            recipeEligibilityCache = { at = now, byPlayer = eligKey, map = {}, availSig = nil, availCatalog = nil, availMap = nil }
            stationRecipesCache = { at = now, byPlayer = eligKey, byStation = {} }
        end
        return recipeEligibilityCache.map, stationRecipesCache.byStation
    end
    return nil, nil
end

local function readRecipeWith(access, missingRecipes, id)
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
    return cached
end

local function isRecipeUnlockedWith(technology, eligMap, id)
    if eligMap and eligMap[id] ~= nil then return eligMap[id] end
    local name = FName(id)
    local allowed = technology:IsUnlockCraftRecipe(name) and not technology:IsDeniedRecipe(name)
    if eligMap then eligMap[id] = allowed end
    return allowed
end

local function buildFacilitiesSignature(facilities)
    local facKeys = {}
    for id in pairs(facilities) do facKeys[#facKeys + 1] = id end
    table.sort(facKeys)
    return table.concat(facKeys, ",")
end

local function finalizeStation(model, parent, station, camp, snapshot, facilities, stationRecMap, unlockedList, storeRecipe, previewMode)
    for recipeId in pairs(station.recipes) do
        facilities[recipeId] = true
    end
    if unlockedList and stationRecMap then
        stationRecMap[station.id] = unlockedList
    end
    local current = storeRecipe(M.name(model:GetCurrentRecipeId()))
    local remaining = model:GetRemainCreateNum()
    local outputSlot = model:GetProductSlot()
    local item, amount = nil, 0
    if M.valid(outputSlot) then
        if previewMode then
            local okSlot, sItem, sAmount = pcall(readSlot, outputSlot)
            if okSlot then
                item, amount = sItem, sAmount
                addStock(snapshot.buffered, item, amount)
            else
                snapshot.incomplete = true
            end
        else
            item, amount = readSlot(outputSlot)
            addStock(snapshot.buffered, item, amount)
        end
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
    snapshot.stationIds[station.id] = station
    camp.stationCount = (camp.stationCount or 0) + 1
end

local function readStations(context, camps, snapshot, timings)
    local access, technology = getRecipeAccessAndTech(context)
    local eligMap, stationRecMap = ensureRecipeEligibilityCache(context)
    local craftable = {}
    local missingRecipes = {}
    local function readRecipe(id)
        return readRecipeWith(access, missingRecipes, id)
    end
    local function storeRecipe(id)
        local cached = readRecipe(id)
        if cached then snapshot.recipes[id] = cached end
        return cached
    end
    local facilities = {}
    local tFind = os.clock()
    local models = FindAllOf("PalMapObjectConvertItemModel") or {}
    timings.stationsFindMs = math.max(0, (os.clock() - tFind) * 1000)
    local tScan = os.clock()
    for _, model in ipairs(models) do
        local camp, id, parent = registeredCamp(context, model, camps)
        if camp and not snapshot.stationIds[id] then
            local station = { id = id, camp = camp.id, recipes = {}, model = model }
            local cachedIds = stationRecMap and stationRecMap[id] or nil
            local unlockedList
            if cachedIds then
                for i = 1, #cachedIds do
                    local recipeId = cachedIds[i]
                    if storeRecipe(recipeId) ~= nil then
                        station.recipes[recipeId] = true
                    end
                end
            else
                local ids = model.RecipeIds
                if ids then
                    unlockedList = stationRecMap and {} or nil
                    for i = 1, #ids do
                        local recipeId = M.name(ids[i])
                        if recipeId then
                            if craftable[recipeId] == nil then
                                craftable[recipeId] = isRecipeUnlockedWith(technology, eligMap, recipeId)
                                    and storeRecipe(recipeId) ~= nil
                            end
                            if craftable[recipeId] then
                                station.recipes[recipeId] = true
                                if unlockedList then unlockedList[#unlockedList + 1] = recipeId end
                            end
                        end
                    end
                end
            end
            finalizeStation(model, parent, station, camp, snapshot, facilities, stationRecMap, unlockedList, storeRecipe, false)
        end
    end
    table.sort(snapshot.stations, function(a, b) return a.id < b.id end)
    timings.stationsScanMs = math.max(0, (os.clock() - tScan) * 1000)
    local tCat = os.clock()
    snapshot.recipeCatalogByOutput = readRecipeCatalog(access, readRecipe)
    timings.catalogMs = math.max(0, (os.clock() - tCat) * 1000)
    local tAvail = os.clock()
    local facilitiesSig = nil
    if eligMap then
        facilitiesSig = buildFacilitiesSignature(facilities)
        if recipeEligibilityCache.availMap ~= nil
            and recipeEligibilityCache.availSig == facilitiesSig
            and recipeEligibilityCache.availCatalog == snapshot.recipeCatalogByOutput then
            snapshot.recipeAvailability = recipeEligibilityCache.availMap
            timings.availMs = math.max(0, (os.clock() - tAvail) * 1000)
            return
        end
    end
    local availMap = {}
    for output, recipes in pairs(snapshot.recipeCatalogByOutput or {}) do
        local info = { hasRecipe = true, unlocked = false, hasFacility = false }
        for _, candidate in ipairs(recipes) do
            if facilities[candidate.id] then info.hasFacility = true end
            if isRecipeUnlockedWith(technology, eligMap, candidate.id) then info.unlocked = true end
            if info.hasFacility and info.unlocked then break end
        end
        availMap[output] = info
    end
    -- Keep recipe discovery available while the catalog is unavailable or syncing.
    for id in pairs(facilities) do
        local rec = snapshot.recipes[id]
        if rec and rec.output then
            availMap[rec.output] =
                { hasRecipe = true, unlocked = true, hasFacility = true }
        end
    end
    snapshot.recipeAvailability = availMap
    if eligMap then
        recipeEligibilityCache.availSig = facilitiesSig
        recipeEligibilityCache.availCatalog = snapshot.recipeCatalogByOutput
        recipeEligibilityCache.availMap = availMap
    end
    timings.availMs = math.max(0, (os.clock() - tAvail) * 1000)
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
local function readExpeditions(context, camps, snapshot, omitModel)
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
            local assignedCount, totalStrength, assignedPals = 0, 0, {}
            pcall(function()
                local assignedInfo = model.AssignedInfo
                if not M.valid(assignedInfo) then return end
                local repArr = assignedInfo.RepInfoArray
                local items = repArr and repArr.Items
                if not items then return end
                local count = math.min(#items, 20)
                local palUtil = nil
                for i = 1, count do
                    pcall(function()
                        local entry = unwrapWorkItem(items[i])
                        local info = entry and entry.IndividualInfo
                        if not info then return end
                        assignedCount = assignedCount + 1
                        local strVal = tonumber(info.Strength) or 0
                        if strVal > 0 then totalStrength = totalStrength + strVal end
                        if #assignedPals < 5 then
                            local nick = toText(info.NickName)
                            if nick then nick = nick:match("^%s*(.-)%s*$") end
                            if nick and nick ~= "" and nick ~= "None" and nick ~= "NAME_None" then
                                assignedPals[#assignedPals + 1] = nick
                            else
                                local tribeId = info.TribeId
                                if tribeId ~= nil then
                                    if palUtil == nil then
                                        local okU, u = pcall(findScript, "/Script/Pal.Default__PalUtility")
                                        palUtil = (okU and M.valid(u)) and u or false
                                    end
                                    if palUtil and palUtil.GetCharacterIDFromTribeID then
                                        local charId = M.name(palUtil:GetCharacterIDFromTribeID(tribeId))
                                        if charId then
                                            local label = M.palLabel(context, charId)
                                            if type(label) == "string" and label ~= "" then
                                                assignedPals[#assignedPals + 1] = label
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end)
                end
            end)
            local remainSeconds, totalSeconds, progress = nil, nil, nil
            if stateVal == 2 then
                pcall(function()
                    local startDt = model.MissionStartDateTime
                    local completeDt = model.MissionCompleteDateTime
                    if not startDt or not completeDt then return end
                    local mathLib = findScript("/Script/Engine.Default__KismetMathLibrary")
                    -- Primary live UE5 path: FDateTime has no reflected .Ticks UPROPERTY; use UKismetMathLibrary
                    if M.valid(mathLib) and mathLib.Subtract_DateTimeDateTime and mathLib.GetTotalSeconds then
                        local okSpan, totalRaw = pcall(function()
                            return mathLib:GetTotalSeconds(mathLib:Subtract_DateTimeDateTime(completeDt, startDt))
                        end)
                        if okSpan and type(totalRaw) == "number" and totalRaw > 0 and totalRaw == totalRaw
                            and totalRaw ~= math.huge then
                            local function computeWith(nowDt)
                                if not nowDt then return nil, nil end
                                local okR, remRaw = pcall(function()
                                    return mathLib:GetTotalSeconds(mathLib:Subtract_DateTimeDateTime(completeDt, nowDt))
                                end)
                                local okE, elapRaw = pcall(function()
                                    return mathLib:GetTotalSeconds(mathLib:Subtract_DateTimeDateTime(nowDt, startDt))
                                end)
                                if okR and okE and type(remRaw) == "number" and type(elapRaw) == "number"
                                    and remRaw == remRaw and elapRaw == elapRaw then
                                    return remRaw, elapRaw
                                end
                                return nil, nil
                            end
                            local remRaw, elapRaw
                            if mathLib.UtcNow then
                                local okU, dtU = pcall(function() return mathLib:UtcNow() end)
                                if okU and dtU then remRaw, elapRaw = computeWith(dtU) end
                            end
                            local inActiveSpan = elapRaw and elapRaw >= -60 and elapRaw <= totalRaw + 60
                            if not inActiveSpan and mathLib.Now then
                                local okL, dtL = pcall(function() return mathLib:Now() end)
                                if okL and dtL then
                                    local rL, eL = computeWith(dtL)
                                    if eL and ((eL >= -60 and eL <= totalRaw + 60)
                                        or (not elapRaw and eL >= -3600 and eL <= totalRaw + 86400)) then
                                        remRaw, elapRaw = rL, eL
                                    end
                                end
                            end
                            if remRaw and elapRaw and elapRaw >= -3600 and elapRaw <= totalRaw + 86400 then
                                local totalSec = math.max(1, math.floor(totalRaw + 0.5))
                                totalSeconds = totalSec
                                remainSeconds = math.max(0, math.ceil(remRaw))
                                progress = math.max(0, math.min(1, math.max(0, elapRaw) / totalSec))
                                return
                            end
                        end
                    end
                    -- Fallback path for pure-Lua mocks exposing numeric .Ticks
                    local startTicks = startDt.Ticks
                    local completeTicks = completeDt.Ticks
                    if type(startTicks) ~= "number" or type(completeTicks) ~= "number"
                        or startTicks <= 0 or completeTicks <= startTicks then
                        return
                    end
                    local ticksPerSec = 10000000
                    local nowTicks = nil
                    local okNow, dtNow = pcall(function()
                        if M.valid(mathLib) and mathLib.UtcNow then
                            return mathLib:UtcNow()
                        end
                        return nil
                    end)
                    if okNow and dtNow and type(dtNow.Ticks) == "number" and dtNow.Ticks > 0 then
                        nowTicks = dtNow.Ticks
                    else
                        nowTicks = (os.time() + 62135596800) * ticksPerSec
                    end
                    if type(nowTicks) == "number"
                        and nowTicks >= startTicks - 3600 * ticksPerSec
                        and nowTicks <= completeTicks + 86400 * ticksPerSec then
                        local totalSec = math.max(1, math.floor((completeTicks - startTicks) / ticksPerSec + 0.5))
                        local remainSec = math.max(0, math.ceil((completeTicks - nowTicks) / ticksPerSec))
                        local elapsedSec = math.max(0, (nowTicks - startTicks) / ticksPerSec)
                        totalSeconds = totalSec
                        remainSeconds = remainSec
                        progress = math.max(0, math.min(1, elapsedSec / totalSec))
                    end
                end)
            end
            snapshot.expeditions[#snapshot.expeditions + 1] = {
                id = id,
                camp = camp.id,
                state = stateVal,
                targetMissionId = targetMissionId,
                assignedCount = assignedCount,
                totalStrength = totalStrength,
                assignedPals = assignedPals,
                remainSeconds = remainSeconds,
                totalSeconds = totalSeconds,
                progress = progress,
                model = (not omitModel) and model or nil,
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

local function newEmptySnapshot()
    local timings = {
        campsMs = 0, storageFindMs = 0, storageScanMs = 0,
        rawChests = 0, campChests = 0, totalSlots = 0, nonEmptySlots = 0,
        stationsFindMs = 0, stationsScanMs = 0,
        catalogMs = 0, availMs = 0, gatherersMs = 0, expeditionsMs = 0,
    }
    local snapshot = {
        camps = {}, campById = {}, stock = {}, storage = {}, stations = {}, stationIds = {},
        gatherers = {}, expeditions = {}, recipes = {}, chests = 0,
        queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {}, manualReview = {},
        timings = timings,
    }
    return snapshot, timings
end

local function readCamps(context, snapshot)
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
            local named, name = pcall(callGetBaseCampName, model)
            local camp = { id = id, guid = copyGuid(guid), name = named and name ~= "" and name or id, stationCount = 0, chestCount = 0,
                stock = {}, containers = {}, storageIds = {} }
            pcall(function()
                local tf = (model.GetTransform and model:GetTransform()) or model.Transform
                local loc = tf and (tf.Translation or tf.Location)
                if loc and type(loc.X) == "number" and type(loc.Y) == "number"
                    and not (loc.X == 0 and loc.Y == 0 and (loc.Z or 0) == 0) then
                    camp.mapX, camp.mapY = M.worldToMapCoords(loc.X, loc.Y)
                end
            end)
            camps[id] = camp
            snapshot.camps[#snapshot.camps + 1] = camp
        end
    end
    table.sort(snapshot.camps, function(a, b) return a.id < b.id end)
end

local function finalizeCampStorage(snapshot)
    for _, camp in ipairs(snapshot.camps) do
        table.sort(camp.storageIds)
        camp.chestCount = #camp.storageIds
        camp.storageKey = table.concat(camp.storageIds, ",")
        camp.storageIds = nil
    end
end

function M.snapshot(context)
    local snapshot, timings = newEmptySnapshot()
    local camps = snapshot.campById
    local tCamps = os.clock()
    readCamps(context, snapshot)
    timings.campsMs = math.max(0, (os.clock() - tCamps) * 1000)
    readStorage(context, camps, snapshot, timings)
    finalizeCampStorage(snapshot)
    readStations(context, camps, snapshot, timings)
    local tGath = os.clock()
    readGatherers(context, camps, snapshot)
    timings.gatherersMs = math.max(0, (os.clock() - tGath) * 1000)
    local tExp = os.clock()
    readExpeditions(context, camps, snapshot, false)
    timings.expeditionsMs = math.max(0, (os.clock() - tExp) * 1000)
    return snapshot
end

-- Stateful display-only preview stepper that runs 100% on the main lua_State*
-- without child Lua states (required by UE4SS Experimental UObject metamethods).
function M.createPreviewStepper(context)
    local initContext = context
    local snapshot, timings = newEmptySnapshot()
    local camps = snapshot.campById
    local phase = "camps"
    local chestList, chestIdx = nil, 1
    local rawChests, campChests, totalSlots, nonEmptySlots = 0, 0, 0, 0
    local access, technology = nil, nil
    local eligMap, stationRecMap = nil, nil
    local stationList, stationIdx = nil, 1
    local facilities, craftable, missingRecipes = nil, nil, nil
    local stWork = nil
    local catNames, catIdx, catMap, catRetry, catRetryAt = nil, 1, nil, false, nil
    local facilitiesSig, availKeys, availIdx, availMap = nil, nil, 1, nil

    local function storeRecipe(id)
        local cached = readRecipeWith(access, missingRecipes, id)
        if cached then snapshot.recipes[id] = cached end
        return cached
    end

    local function clearState()
        initContext = nil
        access = nil
        technology = nil
        chestList = nil
        stationList = nil
        stWork = nil
        catNames = nil
        catMap = nil
        availKeys = nil
        availMap = nil
    end

    local stepper = {}

    function stepper:cancel()
        clearState()
        phase = "cancelled"
    end

    local function stepImpl(liveContext, budgetSec)
        if phase == "done" then
            return true, snapshot
        end
        if phase == "cancelled" then
            return true, nil
        end
        liveContext = liveContext or initContext
        if budgetSec == nil then budgetSec = 0.006 end
        local stepEach = budgetSec <= 0
        local sliceStart = os.clock()

        while phase ~= "done" do
            if phase == "camps" then
                local t0 = os.clock()
                readCamps(liveContext, snapshot)
                timings.campsMs = math.max(0, (os.clock() - t0) * 1000)
                phase = "storage_find"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "storage_find" then
                local t0 = os.clock()
                chestList = FindAllOf("PalMapObjectItemChestModel") or {}
                chestIdx = 1
                timings.storageFindMs = math.max(0, (os.clock() - t0) * 1000)
                phase = "storage_scan"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "storage_scan" then
                local t0 = os.clock()
                local count = #chestList
                while chestIdx <= count do
                    local chest = chestList[chestIdx]
                    chestIdx = chestIdx + 1
                    rawChests = rawChests + 1
                    local camp = registeredCamp(liveContext, chest, camps)
                    if camp then
                        campChests = campChests + 1
                        local privateOwner = M.guid(chest.PrivateLockPlayerUId)
                        if not privateOwner or privateOwner == liveContext.playerId then
                            local module = chest:GetItemContainerModule()
                            local container = M.valid(module) and module:GetContainer()
                            if M.valid(container) then
                                local key = M.guid(container:GetId().ID)
                                local storage = key and snapshot.storage[key]
                                if not key then
                                    snapshot.incomplete = true
                                elseif not storage then
                                    local okChest, chestStock, size, nonEmpty = pcall(readContainerPreview, container)
                                    if okChest then
                                        totalSlots = totalSlots + size
                                        nonEmptySlots = nonEmptySlots + nonEmpty
                                        storage = { camp = camp.id, stock = chestStock }
                                        snapshot.storage[key] = storage
                                        camp.storageIds[#camp.storageIds + 1] = key
                                        for item, amount in pairs(chestStock) do
                                            addStock(camp.stock, item, amount)
                                            addStock(snapshot.stock, item, amount)
                                        end
                                        snapshot.chests = snapshot.chests + 1
                                    else
                                        snapshot.incomplete = true
                                    end
                                elseif storage.camp ~= camp.id then
                                    snapshot.incomplete = true
                                end
                            else
                                snapshot.incomplete = true
                            end
                        end
                    end
                    if chestIdx <= count and (os.clock() - sliceStart) >= budgetSec then
                        timings.storageScanMs = timings.storageScanMs + math.max(0, (os.clock() - t0) * 1000)
                        return false, nil
                    end
                end
                timings.storageScanMs = timings.storageScanMs + math.max(0, (os.clock() - t0) * 1000)
                timings.rawChests = rawChests
                timings.campChests = campChests
                timings.totalSlots = totalSlots
                timings.nonEmptySlots = nonEmptySlots
                finalizeCampStorage(snapshot)
                chestList = nil
                phase = "stations_find"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "stations_find" then
                access, technology = getRecipeAccessAndTech(liveContext)
                eligMap, stationRecMap = ensureRecipeEligibilityCache(liveContext)
                local t0 = os.clock()
                stationList = FindAllOf("PalMapObjectConvertItemModel") or {}
                timings.stationsFindMs = math.max(0, (os.clock() - t0) * 1000)
                stationIdx = 1
                facilities = {}
                craftable = {}
                missingRecipes = {}
                stWork = nil
                phase = "stations_scan"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "stations_scan" then
                local t0 = os.clock()
                if not M.valid(access) then
                    access = getRecipeAccess(liveContext)
                end
                if not M.valid(technology) then
                    technology = liveContext.playerState:GetTechnologyData()
                    if not M.valid(technology) then error("科技列表还未就绪") end
                end
                local stCount = #stationList
                while stWork ~= nil or stationIdx <= stCount do
                    if stWork == nil then
                        local model = stationList[stationIdx]
                        stationIdx = stationIdx + 1
                        local camp, id, parent = registeredCamp(liveContext, model, camps)
                        if camp and not snapshot.stationIds[id] then
                            local station = { id = id, camp = camp.id, recipes = {} }
                            local cachedIds = stationRecMap and stationRecMap[id] or nil
                            if cachedIds then
                                stWork = {
                                    model = model, camp = camp, id = id, parent = parent,
                                    station = station, cachedIds = cachedIds,
                                    recipeIdx = 1, yielded = false,
                                }
                            else
                                local rawIds = model.RecipeIds
                                local copiedIds, unlockedList = nil, nil
                                if rawIds then
                                    copiedIds = {}
                                    for i = 1, #rawIds do
                                        copiedIds[i] = M.name(rawIds[i]) or false
                                    end
                                    unlockedList = stationRecMap and {} or nil
                                end
                                stWork = {
                                    model = model, camp = camp, id = id, parent = parent,
                                    station = station, cachedIds = nil, ids = copiedIds,
                                    unlockedList = unlockedList, recipeIdx = 1, yielded = false,
                                }
                            end
                        end
                    end
                    if stWork ~= nil then
                        local processed = 0
                        if stWork.cachedIds then
                            local cids = stWork.cachedIds
                            local clen = #cids
                            while stWork.recipeIdx <= clen do
                                local rid = cids[stWork.recipeIdx]
                                stWork.recipeIdx = stWork.recipeIdx + 1
                                processed = processed + 1
                                if storeRecipe(rid) ~= nil then
                                    stWork.station.recipes[rid] = true
                                end
                                if stWork.recipeIdx <= clen and (stepEach or (processed % 12) == 0)
                                    and (os.clock() - sliceStart) >= budgetSec then
                                    stWork.yielded = true
                                    stWork.parent = nil
                                    timings.stationsScanMs = timings.stationsScanMs + math.max(0, (os.clock() - t0) * 1000)
                                    return false, nil
                                end
                            end
                        elseif stWork.ids then
                            local ids = stWork.ids
                            local ilen = #ids
                            while stWork.recipeIdx <= ilen do
                                local rid = ids[stWork.recipeIdx]
                                stWork.recipeIdx = stWork.recipeIdx + 1
                                processed = processed + 1
                                if rid then
                                    if craftable[rid] == nil then
                                        craftable[rid] = isRecipeUnlockedWith(technology, eligMap, rid)
                                            and storeRecipe(rid) ~= nil
                                    end
                                    if craftable[rid] then
                                        stWork.station.recipes[rid] = true
                                        if stWork.unlockedList then
                                            stWork.unlockedList[#stWork.unlockedList + 1] = rid
                                        end
                                    end
                                end
                                if stWork.recipeIdx <= ilen and (stepEach or (processed % 12) == 0)
                                    and (os.clock() - sliceStart) >= budgetSec then
                                    stWork.yielded = true
                                    stWork.parent = nil
                                    timings.stationsScanMs = timings.stationsScanMs + math.max(0, (os.clock() - t0) * 1000)
                                    return false, nil
                                end
                            end
                        end
                        local liveParent = stWork.parent
                        local stationValid = true
                        if stWork.yielded then
                            local liveCamp, liveId, reParent = registeredCamp(liveContext, stWork.model, camps)
                            if liveCamp ~= stWork.camp or liveId ~= stWork.id then
                                snapshot.incomplete = true
                                stationValid = false
                            else
                                liveParent = reParent
                            end
                        end
                        if stationValid then
                            finalizeStation(stWork.model, liveParent, stWork.station, stWork.camp,
                                snapshot, facilities, stationRecMap, stWork.unlockedList, storeRecipe, true)
                        end
                        stWork = nil
                    end
                    if (stWork ~= nil or stationIdx <= stCount) and (os.clock() - sliceStart) >= budgetSec then
                        timings.stationsScanMs = timings.stationsScanMs + math.max(0, (os.clock() - t0) * 1000)
                        return false, nil
                    end
                end
                table.sort(snapshot.stations, function(a, b) return a.id < b.id end)
                stationList = nil
                timings.stationsScanMs = timings.stationsScanMs + math.max(0, (os.clock() - t0) * 1000)
                phase = "catalog_init"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "catalog_init" then
                local t0 = os.clock()
                if not M.valid(access) then
                    access = getRecipeAccess(liveContext)
                end
                local now = os.time()
                if (recipeCatalogRetryAt and now < recipeCatalogRetryAt)
                    or (recipeCatalogByOutput and not recipeCatalogRetryAt) then
                    snapshot.recipeCatalogByOutput = recipeCatalogByOutput
                    timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                    phase = "avail_init"
                elseif not access.GetRowNames then
                    snapshot.recipeCatalogByOutput = recipeCatalogByOutput
                    timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                    phase = "avail_init"
                else
                    local ok, names = pcall(callGetRowNames, access)
                    local okLen, count
                    if ok and names then okLen, count = pcall(readLength, names) end
                    catRetryAt = now + recipeCatalogRetryTtlSec
                    if not okLen or type(count) ~= "number" or count <= 0 then
                        recipeCatalogRetryAt = catRetryAt
                        snapshot.recipeCatalogByOutput = recipeCatalogByOutput
                        timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                        phase = "avail_init"
                    else
                        catNames = {}
                        catRetry = false
                        for i = 1, count do
                            local okId, id = pcall(readRecipeRowAt, names, i)
                            if not okId then catRetry = true end
                            catNames[i] = id or false
                        end
                        catIdx = 1
                        catMap = {}
                        timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                        phase = "catalog_scan"
                    end
                end
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "catalog_scan" then
                local t0 = os.clock()
                if not M.valid(access) then
                    access = getRecipeAccess(liveContext)
                end
                local count = #catNames
                local processed = 0
                while catIdx <= count do
                    local id = catNames[catIdx]
                    catIdx = catIdx + 1
                    processed = processed + 1
                    if id then
                        local okRow, rec = pcall(readRecipeWith, access, missingRecipes, id)
                        if not okRow then
                            catRetry = true
                        elseif rec then
                            local output = rec.output
                            local bucket = catMap[output]
                            if not bucket then
                                bucket = {}
                                catMap[output] = bucket
                            end
                            bucket[#bucket + 1] = rec
                        end
                    end
                    if catIdx <= count and (stepEach or (processed % 16) == 0)
                        and (os.clock() - sliceStart) >= budgetSec then
                        timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                        return false, nil
                    end
                end
                recipeCatalogRetryAt = catRetryAt
                if next(catMap) then
                    recipeCatalogByOutput = catMap
                    if not catRetry then recipeCatalogRetryAt = nil end
                end
                snapshot.recipeCatalogByOutput = recipeCatalogByOutput
                catNames = nil
                catMap = nil
                timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                phase = "avail_init"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "avail_init" then
                local t0 = os.clock()
                facilitiesSig = nil
                if eligMap then
                    facilitiesSig = buildFacilitiesSignature(facilities)
                    if recipeEligibilityCache.availMap ~= nil
                        and recipeEligibilityCache.availSig == facilitiesSig
                        and recipeEligibilityCache.availCatalog == snapshot.recipeCatalogByOutput then
                        snapshot.recipeAvailability = recipeEligibilityCache.availMap
                        timings.availMs = timings.availMs + math.max(0, (os.clock() - t0) * 1000)
                        phase = "gatherers"
                    end
                end
                if phase == "avail_init" then
                    availKeys = {}
                    for output in pairs(snapshot.recipeCatalogByOutput or {}) do
                        availKeys[#availKeys + 1] = output
                    end
                    availIdx = 1
                    availMap = {}
                    timings.availMs = timings.availMs + math.max(0, (os.clock() - t0) * 1000)
                    phase = "avail_scan"
                end
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "avail_scan" then
                local t0 = os.clock()
                if not M.valid(technology) then
                    technology = liveContext.playerState:GetTechnologyData()
                    if not M.valid(technology) then error("科技列表还未就绪") end
                end
                local catalog = snapshot.recipeCatalogByOutput or {}
                local count = #availKeys
                local processed = 0
                while availIdx <= count do
                    local output = availKeys[availIdx]
                    availIdx = availIdx + 1
                    processed = processed + 1
                    local recipes = catalog[output]
                    if recipes then
                        local info = { hasRecipe = true, unlocked = false, hasFacility = false }
                        for _, candidate in ipairs(recipes) do
                            if facilities[candidate.id] then info.hasFacility = true end
                            if isRecipeUnlockedWith(technology, eligMap, candidate.id) then info.unlocked = true end
                            if info.hasFacility and info.unlocked then break end
                        end
                        availMap[output] = info
                    end
                    if availIdx <= count and (stepEach or (processed % 32) == 0)
                        and (os.clock() - sliceStart) >= budgetSec then
                        timings.availMs = timings.availMs + math.max(0, (os.clock() - t0) * 1000)
                        return false, nil
                    end
                end
                for id in pairs(facilities) do
                    local rec = snapshot.recipes[id]
                    if rec and rec.output then
                        availMap[rec.output] = { hasRecipe = true, unlocked = true, hasFacility = true }
                    end
                end
                snapshot.recipeAvailability = availMap
                if eligMap then
                    recipeEligibilityCache.availSig = facilitiesSig
                    recipeEligibilityCache.availCatalog = snapshot.recipeCatalogByOutput
                    recipeEligibilityCache.availMap = availMap
                end
                availKeys = nil
                availMap = nil
                timings.availMs = timings.availMs + math.max(0, (os.clock() - t0) * 1000)
                phase = "gatherers"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "gatherers" then
                local t0 = os.clock()
                readGatherers(liveContext, camps, snapshot)
                timings.gatherersMs = math.max(0, (os.clock() - t0) * 1000)
                phase = "expeditions"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "expeditions" then
                local t0 = os.clock()
                readExpeditions(liveContext, camps, snapshot, true)
                timings.expeditionsMs = math.max(0, (os.clock() - t0) * 1000)
                clearState()
                phase = "done"
                return true, snapshot
            end
        end

        return true, snapshot
    end

    function stepper:step(liveContext, budgetSec)
        local ok, done, res = pcall(stepImpl, liveContext, budgetSec)
        if not ok then
            clearState()
            phase = "cancelled"
            error(done, 0)
        end
        return done, res
    end

    return stepper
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

-- Safe Pal species display name localization (all calls guarded by pcall).
-- Verified signatures in CXXHeaderDump/Pal.hpp:
--   UPalUIUtility::GetDisplayNickName (Pal.hpp:37454)
--   UPalUtility::GetDatabaseCharacterParameter (Pal.hpp:38211)
--   UPalDatabaseCharacterParameter::GetLocalizedCharacterName (Pal.hpp:20375)
function M.palLabel(context, characterId)
    if type(characterId) ~= "string" or characterId == "" then
        return characterId
    end
    local cached = palLabelCache[characterId]
    if cached ~= nil then
        return cached
    end

    local worldCtx = context and context.pc
    if not M.valid(worldCtx) then
        return characterId
    end
    local okUi, uiUtil = pcall(findScript, "/Script/Pal.Default__PalUIUtility")
    if not okUi then uiUtil = nil end

    local cleanId = characterId:gsub("^[Bb][Oo][Ss][Ss]_", "")
        :gsub("^[Pp][Rr][Ee][Dd][Aa][Tt][Oo][Rr]_", "")
        :gsub("^[Gg][Yy][Mm]_", "")
    if cleanId == "" then cleanId = characterId end

    local function isLocalized(s, rawId)
        if type(s) ~= "string" or s == "" or s == "None" or s == "NAME_None" then
            return false
        end
        if rawId ~= cleanId then
            return s ~= rawId
        end
        return s ~= rawId and s ~= characterId and s ~= cleanId
    end

    local function queryDisplayNickName(id)
        if not M.valid(uiUtil) or not uiUtil.GetDisplayNickName then return nil end
        local ok, val = pcall(function()
            local out = {}
            local ret = uiUtil:GetDisplayNickName(worldCtx, FName(id), FName("None"), out)
            return toText(out.OutNickName or out.outNickName or ret)
        end)
        if ok and isLocalized(val, id) then
            return val
        end
        return nil
    end

    local resolved = queryDisplayNickName(characterId)
    if not resolved and cleanId ~= characterId then
        resolved = queryDisplayNickName(cleanId)
    end

    if not resolved then
        local okDb, val = pcall(function()
            local palUtil = findScript("/Script/Pal.Default__PalUtility")
            if not M.valid(palUtil) or not palUtil.GetDatabaseCharacterParameter then return nil end
            local db = palUtil:GetDatabaseCharacterParameter(worldCtx)
            if not M.valid(db) or not db.GetLocalizedCharacterName then return nil end
            local out = {}
            local ret = db:GetLocalizedCharacterName(FName(cleanId), out)
            return toText(out.OutText or out.outText or ret)
        end)
        if okDb and isLocalized(val, cleanId) then
            resolved = val
        end
    end

    if resolved then
        palLabelCache[characterId] = resolved
        return resolved
    end
    if M.valid(uiUtil) then
        palLabelCache[characterId] = characterId
    end
    return characterId
end

-- Safe station / map object localized display name.
-- Verified signature in CXXHeaderDump/Pal.hpp:37439:
--   UPalUIUtility::GetMapObjectName(const UObject* WorldContextObject, const FName& MapObjectName, FText& outName)
function M.stationLabel(context, masterId)
    if type(masterId) ~= "string" or masterId == "" then
        return masterId
    end
    local cached = stationLabelCache[masterId]
    if cached ~= nil then
        return cached
    end

    local worldCtx = context and context.pc
    if not M.valid(worldCtx) then
        return masterId
    end
    local okUi, uiUtil = pcall(findScript, "/Script/Pal.Default__PalUIUtility")
    if not okUi then uiUtil = nil end

    local resolved = nil
    if M.valid(uiUtil) and uiUtil.GetMapObjectName then
        local ok, val = pcall(function()
            local out = {}
            local ret = uiUtil:GetMapObjectName(worldCtx, FName(masterId), out)
            return toText(out.outName or out.OutName or ret)
        end)
        if ok and type(val) == "string" and val ~= ""
            and val ~= masterId and val ~= "None" and val ~= "NAME_None" then
            resolved = val
        end
    end

    if resolved then
        stationLabelCache[masterId] = resolved
        return resolved
    end
    if M.valid(uiUtil) then
        stationLabelCache[masterId] = masterId
    end
    return masterId
end

-- Safe expedition mission localized display name.
-- Verified signature in CXXHeaderDump/Pal.hpp:37414:
--   UPalUIUtility::GetTeamMissionName(const UObject* WorldContextObject, const FName& MissionId, FText& OutMissionName)
function M.missionLabel(context, missionId)
    if type(missionId) ~= "string" or missionId == "" then
        return missionId
    end
    local cached = missionLabelCache[missionId]
    if cached ~= nil then
        return cached
    end

    local worldCtx = context and context.pc
    if not M.valid(worldCtx) then
        return missionId
    end
    local okUi, uiUtil = pcall(findScript, "/Script/Pal.Default__PalUIUtility")
    if not okUi then uiUtil = nil end

    local resolved = nil
    if M.valid(uiUtil) and uiUtil.GetTeamMissionName then
        local ok, val = pcall(function()
            local out = {}
            local ret = uiUtil:GetTeamMissionName(worldCtx, FName(missionId), out)
            return toText(out.OutMissionName or out.outMissionName or ret)
        end)
        if ok and type(val) == "string" and val ~= ""
            and val ~= missionId and val ~= "None" and val ~= "NAME_None" then
            resolved = val
        end
    end

    if resolved then
        missionLabelCache[missionId] = resolved
        return resolved
    end
    if M.valid(uiUtil) then
        missionLabelCache[missionId] = missionId
    end
    return missionId
end

function M.invalidateRecipeEligibility()
    recipeEligibilityCache = { at = 0, byPlayer = nil, map = {}, availSig = nil, availCatalog = nil, availMap = nil }
    stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
    if recipeCatalogByOutput == nil or recipeCatalogRetryAt ~= nil then
        recipeCatalogRetryAt = 0
    end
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
    if journal.holdsStock(snapshot, request.item, source.id) or journal.holdsStock(snapshot, request.item, destination.id) then
        return nil, "等待核验原版订单后调拨", "delivery"
    end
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
        local ok, hex = pcall(M.guid, g)
        return ok and hex ~= nil
    end
    return false
end

local function validIndividualIdArg(id)
    if not id then return false end
    if type(id) == "string" then return id ~= "" end
    if type(id) == "table" or type(id) == "userdata" then
        local ok, hex = pcall(readInstanceIdGuid, id)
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

        if options.requireMissionMatch then
            if not missionId or missionId == "" then return false, "没有与短缺材料匹配的远征任务" end
            if M.name(model.TargetMissionId) ~= missionId then
                if not hasUi or not expedition.uiModel.RequestSelectMission then
                    return false, "远征所无法选择补料任务"
                end
                expedition.uiModel:RequestSelectMission(FName(missionId))
                if M.name(model.TargetMissionId) ~= missionId then
                    return false, "等待原版确认远征任务，尚未派出队伍"
                end
            end
        end

        if hasUi then
            local um = expedition.uiModel
            if not options.requireMissionMatch and missionId and missionId ~= ""
                and missionId ~= expedition.targetMissionId and um.RequestSelectMission then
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
