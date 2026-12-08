local M = {}
local journal = require("industrial_journal")

local ueHelpersOk, UEHelpers = pcall(require, "UEHelpers")
local MAX_RECIPES = 20000
local MAX_SCAN_LIST = 4096
local MAX_LABEL_CACHE = 2048

local function newBoundedCache()
    return { map = {}, count = 0 }
end

local function cacheGet(cache, key)
    return cache.map[key]
end

local function cacheSet(cache, key, value)
    if cache.map[key] == nil then
        if cache.count >= MAX_LABEL_CACHE then
            cache.map = {}
            cache.count = 0
        end
        cache.count = cache.count + 1
    end
    cache.map[key] = value
end

local scriptCache = {}
local recipeCache = {}
local palLabelCache = newBoundedCache()
local stationLabelCache = newBoundedCache()
local missionLabelCache = newBoundedCache()
local farmCropCache = newBoundedCache()
local recipeCatalogByOutput
local recipeCatalogRetryAt
local recipeEligibilityCache = { at = 0, byPlayer = nil, map = {}, availSig = nil, availCatalog = nil, availMap = nil }
local stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
local expeditionMissionsCache = { at = 0, byCamp = {} }
local recipeCatalogRetryTtlSec = 60
local recipeEligibilityTtlSec = 600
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

local function callIsTransportToStorage(model)
    return model:IsTransportToStorage()
end

local function readViewCanTransportOut(view)
    return view.bCanTransportOut
end

local function callGetFilterOffList(container)
    return container:GetFilterOffList()
end

local function callGetItemContainer(model)
    return model:GetItemContainer()
end

local function callGetItemContainerModule(model)
    return model:GetItemContainerModule()
end

local function callGetContainer(mod)
    return mod:GetContainer()
end

local function readItemSlotArray(container)
    return container.ItemSlotArray
end

local function callGetBaseCampIdBelongTo(model)
    return model:GetBaseCampIdBelongTo()
end

local function callFindAllOf(className)
    return FindAllOf and FindAllOf(className) or {}
end

function M.valid(object)
    if not object then return false end
    local ok, valid = pcall(callIsValid, object)
    return ok and valid == true
end

function M.resetCaches()
    scriptCache = {}
    recipeCache = {}
    palLabelCache = newBoundedCache()
    stationLabelCache = newBoundedCache()
    missionLabelCache = newBoundedCache()
    farmCropCache = newBoundedCache()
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

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function positiveInt(v)
    if not isFiniteNumber(v) then return nil end
    local n = math.floor(v)
    if n >= 1 then return n end
    return nil
end

local function validSuitability(v)
    if not isFiniteNumber(v) then return nil end
    local n = math.floor(v)
    if n >= 1 and n <= 13 then return n end
    return nil
end

local placeholderLabels = {
    none = true,
    name_none = true,
    empty = true,
    invalid = true,
}

local function sanitizeLabelText(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local s = raw:gsub("[\r\n\t]+", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
    if not s or s == "" then return nil end
    if placeholderLabels[s:lower()] then return nil end
    return s
end

function M.name(value)
    if value == nil then return nil end
    local name
    if type(value) == "string" then
        name = value
    else
        local ok, s = pcall(callToString, value)
        if ok then name = s end
    end
    if type(name) == "string" and name ~= "" and name ~= "None" and name ~= "NAME_None" then
        return name
    end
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
    if type(id) ~= "string" or id == "" then return nil end
    local okRow, row, bResult = pcall(function()
        local result = {}
        local found = access:BP_FindRow(FName(id), result)
        return found, result.bResult
    end)
    if not okRow then return nil, true end
    if not row or bResult == false then return nil end
    local okOut, output, rawCount = pcall(function()
        return M.name(row.Product_Id), row.Product_Count
    end)
    if not okOut then return nil end
    local count = positiveInt(rawCount)
    if not output or not count then return nil end
    local materials = {}
    for i = 1, 5 do
        local okMat, material, rawUnits = pcall(function()
            return M.name(row["Material" .. i .. "_Id"]), row["Material" .. i .. "_Count"]
        end)
        if not okMat then return nil end
        if rawUnits ~= nil and rawUnits ~= 0 then
            local units = positiveInt(rawUnits)
            if not units or not material then return nil end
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
    if not okLen or not isFiniteNumber(count) or count <= 0 then
        recipeCatalogRetryAt = retryAt
        return recipeCatalogByOutput
    end
    local limit = math.min(math.floor(count), MAX_RECIPES)
    local catalog = {}
    local retry = false
    for i = 1, limit do
        local okId, id = pcall(readRecipeRowAt, names, i)
        if not okId then
            retry = true
        elseif id then
            local okRow, recipe, rowErr = pcall(readRecipe, id)
            if not okRow or rowErr then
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
    if not isFiniteNumber(amount) or amount < 0 then error("无效的物品数量") end
    amount = math.floor(amount)
    if amount == 0 then return nil, 0 end
    local itemIdObj = slot.ItemId
    local item = itemIdObj and M.name(itemIdObj.StaticId)
    if not item then error("库存内存在无法识别的物品") end
    return item, amount
end

local function readSlotAt(slots, i)
    return readSlot(slots[i])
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
    local registered = key and context.mapManager:FindConcreteModel(id)
    if not M.valid(registered) then return end
    local parent = context.mapManager:FindModel(model:GetModelInstanceId())
    if not M.valid(parent) then return end
    local process = parent.BuildProcess
    if M.valid(process) and not process:IsCompleted() then return end
    return camp, key, parent, registered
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
    local chestLimit = math.min(#chests, MAX_SCAN_LIST)
    for chestIdx = 1, chestLimit do
        local chest = chests[chestIdx]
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
    if lower:find("farmblock", 1, true) or lower:find("monsterfarm", 1, true) then
        return nil
    end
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
                        if locs then
                            local okLen, len = pcall(readLength, locs)
                            if okLen and isFiniteNumber(len) and len >= 0 then
                                station.maxWorkers = math.min(math.floor(len), MAX_SCAN_LIST)
                            else
                                station.maxWorkers = 0
                            end
                        else
                            station.maxWorkers = 0
                        end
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
                                        local vs = okS and validSuitability(s) or nil
                                        if vs then
                                            station.workSuitability = vs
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
                        local vs = okSuit and validSuitability(suit) or nil
                        if vs then
                            station.workSuitability = vs
                        end
                    end
                end
                local progress = workee:GetWorkProgress()
                if M.valid(progress) then
                    local okRate, rate = pcall(callGetProgressRate, progress)
                    if okRate and isFiniteNumber(rate) then
                        station.workProgress = math.max(0, math.min(1, rate))
                    end
                end
            end
        end
    end)
    station.workSuitability = validSuitability(station.workSuitability)
    if not station.workSuitability then
        station.workSuitability = validSuitability(inferSuitabilityFromMaster(station.masterId))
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
        local readErr
        cached, readErr = unpackRecipe(access, id)
        if readErr then return nil, true end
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
    snapshot.skippedStations = snapshot.skippedStations or 0
    local okCur, curId = pcall(function()
        return M.name(model:GetCurrentRecipeId())
    end)
    local okRem, remaining = pcall(function()
        return model:GetRemainCreateNum()
    end)
    local okSlotObj, outputSlot = pcall(function()
        return model:GetProductSlot()
    end)
    if not okCur or not okRem or not okSlotObj or not isFiniteNumber(remaining) then
        snapshot.skippedStations = snapshot.skippedStations + 1
        return false
    end

    local current = curId and storeRecipe(curId) or nil
    local item, amount = nil, 0
    if M.valid(outputSlot) then
        local okSlot, sItem, sAmount = pcall(readSlot, outputSlot)
        if okSlot then
            item = sItem
            amount = (isFiniteNumber(sAmount) and sAmount >= 0) and math.floor(sAmount) or 0
            addStock(snapshot.buffered, item, amount)
        else
            snapshot.incomplete = true
        end
    end

    for recipeId in pairs(station.recipes) do
        facilities[recipeId] = true
    end
    if unlockedList and stationRecMap then
        stationRecMap[station.id] = unlockedList
    end

    local remInt = remaining >= 0 and math.floor(remaining) or remaining
    if current and remInt > 0 then
        local qCount = remInt * current.count
        if isFiniteNumber(qCount) and qCount > 0 then
            station.queueItem, station.queueCount = current.output, math.floor(qCount)
            addStock(snapshot.queued, station.queueItem, station.queueCount)
        else
            snapshot.unknownPending[current.output] = true
            station.queueItem, station.queueUnknown = current.output, true
        end
    elseif current and remaining < 0 then
        snapshot.unknownPending[current.output] = true
        station.queueItem, station.queueUnknown = current.output, true
    elseif remaining ~= 0 then
        snapshot.incomplete = true
    end
    station.outputItem, station.outputCount = item, amount
    station.activeRecipe = current and current.id
    station.idle = remaining == 0 and amount == 0 and current == nil
    local canTransportOut = false
    if model.IsTransportToStorage then
        local okTransport, valTransport = pcall(callIsTransportToStorage, model)
        canTransportOut = okTransport and valTransport == true
    end
    station.canTransportOut = canTransportOut
    readStationRuntime(model, parent, station)
    station.workSuitability = validSuitability(station.workSuitability)
    snapshot.stations[#snapshot.stations + 1] = station
    snapshot.stationIds[station.id] = station
    camp.stationCount = (camp.stationCount or 0) + 1
    return true
end

local function readStations(context, camps, snapshot, timings)
    snapshot.skippedStations = snapshot.skippedStations or 0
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
    local modelCount = math.min(#models, MAX_SCAN_LIST)
    for modelIdx = 1, modelCount do
        local model = models[modelIdx]
        local okReg, camp, id, parent = pcall(registeredCamp, context, model, camps)
        if not okReg then
            snapshot.skippedStations = snapshot.skippedStations + 1
        elseif camp and id and not snapshot.stationIds[id] then
            local okStation = pcall(function()
                local station = { id = id, camp = camp.id, recipes = {}, model = model }
                local cachedIds = stationRecMap and stationRecMap[id] or nil
                local unlockedList
                if cachedIds then
                    local clen = math.min(#cachedIds, MAX_SCAN_LIST)
                    for i = 1, clen do
                        local recipeId = cachedIds[i]
                        if storeRecipe(recipeId) ~= nil then
                            station.recipes[recipeId] = true
                        end
                    end
                else
                    local ids = model.RecipeIds
                    if ids then
                        local okLen, idLen = pcall(readLength, ids)
                        if not okLen or not isFiniteNumber(idLen) then
                            error("invalid RecipeIds")
                        end
                        local limit = math.min(math.max(0, math.floor(idLen)), MAX_SCAN_LIST)
                        unlockedList = stationRecMap and {} or nil
                        for i = 1, limit do
                            local okRec, recipeId = pcall(function() return M.name(ids[i]) end)
                            if okRec and recipeId then
                                if craftable[recipeId] == nil then
                                    local okUnl, unl = pcall(isRecipeUnlockedWith, technology, eligMap, recipeId)
                                    craftable[recipeId] = okUnl and unl == true and storeRecipe(recipeId) ~= nil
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
            end)
            if not okStation then
                snapshot.skippedStations = snapshot.skippedStations + 1
            end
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

local function readModelOutputContainer(model)
    local container = nil
    if model.GetItemContainer then
        local okC, c = pcall(callGetItemContainer, model)
        if okC and M.valid(c) then container = c end
    end
    if not container and model.GetItemContainerModule then
        local okM, mod = pcall(callGetItemContainerModule, model)
        if okM and M.valid(mod) and mod.GetContainer then
            local okC2, c2 = pcall(callGetContainer, mod)
            if okC2 and M.valid(c2) then container = c2 end
        end
    end
    if not M.valid(container) then
        return false, nil, 0
    end
    local outItem, outCount = nil, 0
    local okSlots, slots = pcall(readItemSlotArray, container)
    if okSlots and slots then
        local okLen, size = pcall(readLength, slots)
        if okLen and type(size) == "number" and size > 0 and size <= 4096 then
            for i = 1, size do
                local okS, sItem, sAmount = pcall(readSlotAt, slots, i)
                if okS and sItem and sAmount > 0 then
                    if not outItem then
                        outItem = sItem
                        outCount = sAmount
                    elseif sItem == outItem then
                        outCount = outCount + sAmount
                    end
                end
            end
        end
    end
    return true, outItem, outCount
end

-- Reads registered resource gathering pits (PalMapObjectProductItemModel & PalMapObjectMultiProductModel).
-- Verified in CXXHeaderDump/Pal.hpp:28836-28856 & 28489-28520.
local function readGatherers(context, camps, snapshot, omitModel)
    snapshot.skippedStations = snapshot.skippedStations or 0
    local seen = {}
    for i = 1, #snapshot.gatherers do
        local g = snapshot.gatherers[i]
        if g and g.id then seen[g.id] = true end
    end

    local okList, models = pcall(callFindAllOf, "PalMapObjectProductItemModel")
    if okList and type(models) == "table" then
        local count = math.min(#models, MAX_SCAN_LIST)
        for idx = 1, count do
            local model = models[idx]
            local okReg, camp, id, parent = pcall(registeredCamp, context, model, camps)
            if not okReg then
                snapshot.skippedStations = snapshot.skippedStations + 1
            elseif camp and id and not seen[id] then
                seen[id] = true
                local okItem = pcall(function()
                    local productItem = nil
                    if model.GetProductItemId then
                        productItem = M.name(model:GetProductItemId())
                    end
                    if not productItem and model.ProductItemId then
                        productItem = M.name(model.ProductItemId)
                    end
                    local isWorkable = model.bIsWorkable == true
                    local hasContainer, outItem, outCount = readModelOutputContainer(model)
                    outCount = (isFiniteNumber(outCount) and outCount >= 0) and math.floor(outCount) or 0
                    local gatherer = {
                        id = id,
                        camp = camp.id,
                        campGuid = camp.guid,
                        kind = "gatherer",
                        productItem = productItem,
                        isWorkable = isWorkable,
                        hasContainer = hasContainer,
                        outputItem = outItem,
                        outputCount = outCount,
                    }
                    readStationRuntime(model, parent, gatherer)
                    gatherer.workSuitability = validSuitability(gatherer.workSuitability)
                        or validSuitability(inferSuitabilityFromProduct(productItem))
                    gatherer.model = (not omitModel) and model or nil
                    snapshot.gatherers[#snapshot.gatherers + 1] = gatherer
                end)
                if not okItem then
                    snapshot.skippedStations = snapshot.skippedStations + 1
                end
            end
        end
    end

    local okMulti, multiModels = pcall(callFindAllOf, "PalMapObjectMultiProductModel")
    if okMulti and type(multiModels) == "table" then
        local count = math.min(#multiModels, MAX_SCAN_LIST)
        for idx = 1, count do
            local model = multiModels[idx]
            local okReg, camp, id, parent = pcall(registeredCamp, context, model, camps)
            if not okReg then
                snapshot.skippedStations = snapshot.skippedStations + 1
            elseif camp and id and not seen[id] then
                seen[id] = true
                local okItem = pcall(function()
                    local productItem = nil
                    if model.GetCurrentProductId then
                        productItem = M.name(model:GetCurrentProductId())
                    end
                    if not productItem and model.CurrentProductId then
                        productItem = M.name(model.CurrentProductId)
                    end
                    local isWorkable = model.bIsWorkable == true
                    local hasContainer, outItem, outCount = readModelOutputContainer(model)
                    outCount = (isFiniteNumber(outCount) and outCount >= 0) and math.floor(outCount) or 0
                    local gatherer = {
                        id = id,
                        camp = camp.id,
                        campGuid = camp.guid,
                        kind = "multi_product",
                        productItem = productItem,
                        isWorkable = isWorkable,
                        hasContainer = hasContainer,
                        outputItem = outItem,
                        outputCount = outCount,
                    }
                    readStationRuntime(model, parent, gatherer)
                    gatherer.workSuitability = validSuitability(gatherer.workSuitability)
                        or validSuitability(inferSuitabilityFromProduct(productItem))
                    gatherer.model = (not omitModel) and model or nil
                    snapshot.gatherers[#snapshot.gatherers + 1] = gatherer
                end)
                if not okItem then
                    snapshot.skippedStations = snapshot.skippedStations + 1
                end
            end
        end
    end

    table.sort(snapshot.gatherers, function(a, b) return a.id < b.id end)
end

-- Maps FarmBlock crop data row id -> harvested item id via UPalMasterDataTablesUtility:GetFarmCropDataTableAccess.
-- Verified in CXXHeaderDump/Pal.hpp:5130, 29443, 29735.
local function resolveFarmCropItem(context, cropDataId)
    if not cropDataId then return nil end
    local cached = cacheGet(farmCropCache, cropDataId)
    if cached ~= nil then return cached end
    local ok, item = pcall(function()
        local utility = findScript("/Script/Pal.Default__PalMasterDataTablesUtility")
        if not utility or (utility.IsValid and not M.valid(utility)) or not utility.GetFarmCropDataTableAccess then return nil end
        local access = utility:GetFarmCropDataTableAccess(context.pc)
        if not M.valid(access) or not access.BP_FindRow then return nil end
        local out = {}
        local row = access:BP_FindRow(FName(cropDataId), out)
        if not row or out.bResult == false then return nil end
        return row.CropItemId and M.name(row.CropItemId) or nil
    end)
    if ok and item then
        cacheSet(farmCropCache, cropDataId, item)
        return item
    end
    return cropDataId
end

-- Reads registered plantations / crop plots (PalMapObjectFarmBlockV2Model, including FarmBlockRecipeModel).
-- Verified in CXXHeaderDump/Pal.hpp:27169-27190 & Pal_enums.hpp:1740 (1=NoSelect, 2=Watered, 3=Growup, 4=Harvestable, 5=Seeding).
local function readFarms(context, camps, snapshot)
    snapshot.skippedStations = snapshot.skippedStations or 0
    local okList, models = pcall(callFindAllOf, "PalMapObjectFarmBlockV2Model")
    if not okList or type(models) ~= "table" then return end
    local seen = {}
    for i = 1, #snapshot.gatherers do
        local g = snapshot.gatherers[i]
        if g and g.id then seen[g.id] = true end
    end
    local added = false
    local count = math.min(#models, MAX_SCAN_LIST)
    for idx = 1, count do
        local model = models[idx]
        local okReg, camp, id, parent = pcall(registeredCamp, context, model, camps)
        if not okReg then
            snapshot.skippedStations = snapshot.skippedStations + 1
        elseif camp and id and not seen[id] then
            seen[id] = true
            local okFarm = pcall(function()
                local cropDataId = nil
                if model.GetCurrentCropDataId then
                    cropDataId = M.name(model:GetCurrentCropDataId())
                end
                if not cropDataId and model.CurrentCropDataId then
                    cropDataId = M.name(model.CurrentCropDataId)
                end
                local stateVal = 0
                local s = (model.GetCurrentState and model:GetCurrentState()) or model.CurrentState
                if isFiniteNumber(s) then stateVal = math.floor(s) end
                local productItem = resolveFarmCropItem(context, cropDataId)
                local farm = {
                    id = id,
                    camp = camp.id,
                    campGuid = camp.guid,
                    kind = "farm",
                    productItem = productItem,
                    cropDataId = cropDataId,
                    cropState = stateVal,
                    isWorkable = (stateVal ~= 1 and productItem ~= nil),
                    model = nil,
                }
                readStationRuntime(model, parent, farm)
                farm.workSuitability = validSuitability(farm.workSuitability)
                if not farm.workSuitability then
                    if stateVal == 5 then
                        farm.workSuitability = 3 -- EPalWorkSuitability::Seeding
                    elseif stateVal == 2 then
                        farm.workSuitability = 2 -- EPalWorkSuitability::Watering
                    elseif stateVal == 4 then
                        farm.workSuitability = 6 -- EPalWorkSuitability::Collection (Gathering)
                    end
                end
                snapshot.gatherers[#snapshot.gatherers + 1] = farm
                added = true
            end)
            if not okFarm then
                snapshot.skippedStations = snapshot.skippedStations + 1
            end
        end
    end
    if added then
        table.sort(snapshot.gatherers, function(a, b) return a.id < b.id end)
    end
end

-- Reads registered ranches (PalMapObjectMonsterFarmModel) and active assigned Pal drop items.
-- Verified in CXXHeaderDump/Pal.hpp:28439, 38732-38740, 7977-7982.
local function readRanches(context, camps, snapshot)
    snapshot.skippedStations = snapshot.skippedStations or 0
    local okList, models = pcall(callFindAllOf, "PalMapObjectMonsterFarmModel")
    if not okList or type(models) ~= "table" then return end
    local seen = {}
    local count = math.min(#models, MAX_SCAN_LIST)
    for idx = 1, count do
        local model = models[idx]
        local okReg, camp, id, parent = pcall(registeredCamp, context, model, camps)
        if not okReg then
            snapshot.skippedStations = snapshot.skippedStations + 1
        elseif camp and id and not seen[id] then
            seen[id] = true
            local okRanch = pcall(function()
                local producedItems, producedList = {}, {}
                local ranch = {
                    id = id,
                    camp = camp.id,
                    campGuid = camp.guid,
                    kind = "ranch",
                    producedItems = producedItems,
                    producedList = producedList,
                    model = nil,
                }
                readStationRuntime(model, parent, ranch)
                ranch.workSuitability = validSuitability(ranch.workSuitability) or 13 -- EPalWorkSuitability::MonsterFarm
                pcall(function()
                    if not model.GetWorkeeModule then return end
                    local workee = model:GetWorkeeModule()
                    if not M.valid(workee) then return end
                    local work = workee:GetWork()
                    if not M.valid(work) then return end
                    local repArr = work.AssignRepInfoArray
                    local items = repArr and repArr.Items
                    if not items then return end
                    local itemCount = math.min(#items, 16)
                    for i = 1, itemCount do
                        pcall(function()
                            local elem = unwrapWorkItem(items[i])
                            local wa = elem and elem.WorkAssign
                            if M.valid(wa) and (not wa.IsAssigned or wa:IsAssigned() == true) then
                                local spawnInfo = wa.SpawnItemInfoPerAction
                                local itemId = spawnInfo and spawnInfo.StaticItemId and M.name(spawnInfo.StaticItemId)
                                if itemId and not producedItems[itemId] then
                                    producedItems[itemId] = true
                                    producedList[#producedList + 1] = itemId
                                end
                            end
                        end)
                    end
                end)
                table.sort(producedList)
                snapshot.ranches[#snapshot.ranches + 1] = ranch
            end)
            if not okRanch then
                snapshot.skippedStations = snapshot.skippedStations + 1
            end
        end
    end
    table.sort(snapshot.ranches, function(a, b) return a.id < b.id end)
end

-- Reads registered Power Generators (PalMapObjectGenerateEnergyModel).
-- Verified in CXXHeaderDump/Pal.hpp:27414-27440 (GetStoredEnergyAmount, GetMaxEnergyStorage,
-- StoredEnergyAmount, MaxEnergyStorage).
local function readGenerators(context, camps, snapshot, omitModel)
    snapshot.skippedStations = snapshot.skippedStations or 0
    snapshot.generators = snapshot.generators or {}
    local okList, models = pcall(callFindAllOf, "PalMapObjectGenerateEnergyModel")
    if not okList or type(models) ~= "table" then return end
    local seen = {}
    for i = 1, #snapshot.generators do
        local g = snapshot.generators[i]
        if g and g.id then seen[g.id] = true end
    end
    local count = math.min(#models, MAX_SCAN_LIST)
    for idx = 1, count do
        local model = models[idx]
        local okReg, camp, id, parent = pcall(registeredCamp, context, model, camps)
        if not okReg then
            snapshot.skippedStations = snapshot.skippedStations + 1
        elseif camp and id and not seen[id] then
            seen[id] = true
            local okGen = pcall(function()
                local storedEnergy, maxEnergy = nil, nil
                local rawStored = nil
                if model.GetStoredEnergyAmount then
                    rawStored = model:GetStoredEnergyAmount()
                end
                if type(rawStored) ~= "number" then rawStored = model.StoredEnergyAmount end
                if isFiniteNumber(rawStored) then
                    storedEnergy = math.max(0, rawStored)
                end

                local rawMax = nil
                if model.GetMaxEnergyStorage then
                    rawMax = model:GetMaxEnergyStorage()
                end
                if type(rawMax) ~= "number" then rawMax = model.MaxEnergyStorage end
                if isFiniteNumber(rawMax) then
                    maxEnergy = math.max(0, rawMax)
                end

                local energyRatio = nil
                if isFiniteNumber(storedEnergy) and isFiniteNumber(maxEnergy) and maxEnergy > 0 then
                    energyRatio = math.max(0, math.min(1, storedEnergy / maxEnergy))
                end
                local generator = {
                    id = id,
                    camp = camp.id,
                    campGuid = camp.guid,
                    kind = "generator",
                    storedEnergy = storedEnergy,
                    maxEnergy = maxEnergy,
                    energyRatio = energyRatio,
                    workSuitability = 4, -- EPalWorkSuitability::GenerateElectricity
                    assignedWorkers = 0,
                    maxWorkers = 0,
                    model = (not omitModel) and model or nil,
                }
                readStationRuntime(model, parent, generator)
                generator.workSuitability = 4
                generator.assignedWorkers = generator.assignedWorkers or 0
                generator.maxWorkers = generator.maxWorkers or 0
                snapshot.generators[#snapshot.generators + 1] = generator
            end)
            if not okGen then
                snapshot.skippedStations = snapshot.skippedStations + 1
            end
        end
    end
    table.sort(snapshot.generators, function(a, b) return a.id < b.id end)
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
        gatherers = {}, ranches = {}, generators = {}, expeditions = {}, recipes = {}, chests = 0,
        skippedStations = 0,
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
    readGatherers(context, camps, snapshot, false)
    readFarms(context, camps, snapshot)
    readRanches(context, camps, snapshot)
    readGenerators(context, camps, snapshot, false)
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
                local count = math.min(#chestList, MAX_SCAN_LIST)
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
                local stCount = math.min(#stationList, MAX_SCAN_LIST)
                while stWork ~= nil or stationIdx <= stCount do
                    if stWork == nil then
                        local model = stationList[stationIdx]
                        stationIdx = stationIdx + 1
                        local okReg, camp, id, parent = pcall(registeredCamp, liveContext, model, camps)
                        if not okReg then
                            snapshot.skippedStations = (snapshot.skippedStations or 0) + 1
                        elseif camp and id and not snapshot.stationIds[id] then
                            local station = { id = id, camp = camp.id, recipes = {} }
                            local cachedIds = stationRecMap and stationRecMap[id] or nil
                            if cachedIds then
                                stWork = {
                                    model = model, camp = camp, id = id, parent = parent,
                                    station = station, cachedIds = cachedIds,
                                    recipeIdx = 1, yielded = false,
                                }
                            else
                                local okRecIds, copiedIds, unlockedList = pcall(function()
                                    local rawIds = model.RecipeIds
                                    local cIds, uList = nil, nil
                                    if rawIds then
                                        local okLen, idLen = pcall(readLength, rawIds)
                                        if not okLen or not isFiniteNumber(idLen) then
                                            error("invalid RecipeIds")
                                        end
                                        local limit = math.min(math.max(0, math.floor(idLen)), MAX_SCAN_LIST)
                                        cIds = {}
                                        for i = 1, limit do
                                            local okN, n = pcall(function() return M.name(rawIds[i]) end)
                                            cIds[i] = (okN and n) or false
                                        end
                                        uList = stationRecMap and {} or nil
                                    end
                                    return cIds, uList
                                end)
                                if okRecIds then
                                    stWork = {
                                        model = model, camp = camp, id = id, parent = parent,
                                        station = station, cachedIds = nil, ids = copiedIds,
                                        unlockedList = unlockedList, recipeIdx = 1, yielded = false,
                                    }
                                else
                                    snapshot.skippedStations = (snapshot.skippedStations or 0) + 1
                                end
                            end
                        end
                    end
                    if stWork ~= nil then
                        local processed = 0
                        if stWork.cachedIds then
                            local cids = stWork.cachedIds
                            local clen = math.min(#cids, MAX_SCAN_LIST)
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
                                        local okUnl, unl = pcall(isRecipeUnlockedWith, technology, eligMap, rid)
                                        craftable[rid] = okUnl and unl == true and storeRecipe(rid) ~= nil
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
                            local okRe, liveCamp, liveId, reParent = pcall(registeredCamp, liveContext, stWork.model, camps)
                            if not okRe or liveCamp ~= stWork.camp or liveId ~= stWork.id then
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
                    if not okLen or not isFiniteNumber(count) or count <= 0 then
                        recipeCatalogRetryAt = catRetryAt
                        snapshot.recipeCatalogByOutput = recipeCatalogByOutput
                        timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                        phase = "avail_init"
                    else
                        local cappedCount = math.min(math.floor(count), MAX_RECIPES)
                        catNames = {}
                        catRetry = false
                        for i = 1, cappedCount do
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
                        local okRow, rec, rowErr = pcall(readRecipeWith, access, missingRecipes, id)
                        if not okRow or rowErr then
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
                readGatherers(liveContext, camps, snapshot, true)
                readFarms(liveContext, camps, snapshot)
                readRanches(liveContext, camps, snapshot)
                readGenerators(liveContext, camps, snapshot, true)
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
    if type(id) ~= "string" and type(id) ~= "number" then
        return ""
    end
    id = tostring(id)
    if id == "" then return "" end
    local ok, label = pcall(function()
        local output = {}
        local utility = findScript("/Script/Pal.Default__PalUIUtility")
        utility:GetItemName(context.pc, FName(id), output)
        local value = output.outName or output.OutName
        if value then return toText(value) end
    end)
    local clean = ok and sanitizeLabelText(label) or nil
    return clean or id
end

-- Safe Pal species display name localization (all calls guarded by pcall).
-- Verified signatures in CXXHeaderDump/Pal.hpp:
--   UPalUIUtility::GetDisplayNickName (Pal.hpp:37454)
--   UPalUtility::GetDatabaseCharacterParameter (Pal.hpp:38211)
--   UPalDatabaseCharacterParameter::GetLocalizedCharacterName (Pal.hpp:20375)
function M.palLabel(context, characterId)
    if type(characterId) ~= "string" and type(characterId) ~= "number" then
        return ""
    end
    characterId = tostring(characterId)
    if characterId == "" then
        return ""
    end
    local cached = cacheGet(palLabelCache, characterId)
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

    local function localizedText(s, rawId)
        local clean = sanitizeLabelText(s)
        if not clean then return nil end
        if rawId ~= cleanId then
            return clean ~= rawId and clean or nil
        end
        if clean ~= rawId and clean ~= characterId and clean ~= cleanId then
            return clean
        end
        return nil
    end

    local function queryDisplayNickName(id)
        if not M.valid(uiUtil) or not uiUtil.GetDisplayNickName then return nil end
        local ok, val = pcall(function()
            local out = {}
            local ret = uiUtil:GetDisplayNickName(worldCtx, FName(id), FName("None"), out)
            return toText(out.OutNickName or out.outNickName or ret)
        end)
        if ok then
            return localizedText(val, id)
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
        if okDb then
            resolved = localizedText(val, cleanId)
        end
    end

    if resolved then
        cacheSet(palLabelCache, characterId, resolved)
        return resolved
    end
    if M.valid(uiUtil) then
        cacheSet(palLabelCache, characterId, characterId)
    end
    return characterId
end

-- Safe station / map object localized display name.
-- Verified signature in CXXHeaderDump/Pal.hpp:37439:
--   UPalUIUtility::GetMapObjectName(const UObject* WorldContextObject, const FName& MapObjectName, FText& outName)
function M.stationLabel(context, masterId)
    if type(masterId) ~= "string" and type(masterId) ~= "number" then
        return ""
    end
    masterId = tostring(masterId)
    if masterId == "" then
        return ""
    end
    local cached = cacheGet(stationLabelCache, masterId)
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
        local clean = ok and sanitizeLabelText(val) or nil
        if clean and clean ~= masterId then
            resolved = clean
        end
    end

    if resolved then
        cacheSet(stationLabelCache, masterId, resolved)
        return resolved
    end
    if M.valid(uiUtil) then
        cacheSet(stationLabelCache, masterId, masterId)
    end
    return masterId
end

-- Safe expedition mission localized display name.
-- Verified signature in CXXHeaderDump/Pal.hpp:37414:
--   UPalUIUtility::GetTeamMissionName(const UObject* WorldContextObject, const FName& MissionId, FText& OutMissionName)
function M.missionLabel(context, missionId)
    if type(missionId) ~= "string" and type(missionId) ~= "number" then
        return ""
    end
    missionId = tostring(missionId)
    if missionId == "" then
        return ""
    end
    local cached = cacheGet(missionLabelCache, missionId)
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
        local clean = ok and sanitizeLabelText(val) or nil
        if clean and clean ~= missionId then
            resolved = clean
        end
    end

    if resolved then
        cacheSet(missionLabelCache, missionId, resolved)
        return resolved
    end
    if M.valid(uiUtil) then
        cacheSet(missionLabelCache, missionId, missionId)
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

local function hasRemoteAuthority(context)
    if not M.valid(context.pc) then return false end
    local ok, authority = pcall(function() return context.pc:HasAuthority() end)
    return ok and authority == true
end

local function prepareOrder(context, factory, recipe, batches)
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
                return nil, "原版判定缺少材料", "material", nil, "maxProd=" .. tostring(maxProd)
            end
            actualBatches = math.min(actualBatches, math.floor(maxProd))
        end
    end
    settings:SetProductNumByInput(actualBatches)
    local accepted = settings:GetProductNum()
    if M.name(settings:GetRecipeId()) ~= recipe.id
        or type(accepted) ~= "number" or accepted < 1 or accepted > actualBatches or accepted ~= math.floor(accepted) then
        return nil, "原版面板无法接受该批量", nil, nil,
            ("accepted=%s req=%s"):format(tostring(accepted), tostring(actualBatches))
    end
    actualBatches = accepted
    local result = view:CanStartProduction()
    if result ~= 0 then
        local reasons = { [1] = { "配方不可用", "recipe" }, [2] = { "原版找不到生产设备实体", "access" },
            [3] = { "能源模块不可用", "energy" }, [4] = { "原版判定缺少材料", "material" },
            [5] = { "能源不足", "energy" } }
        local reason = reasons[result]
        local detail = ("canStart=%s batches=%s"):format(tostring(result), tostring(actualBatches))
        if reason then return nil, reason[1], reason[2], nil, detail end
        return nil, "原版生产校验返回 " .. tostring(result), "unknown", nil, detail
    end
    return view, nil, nil, actualBatches, nil
end

local function allowsRemote(options)
    if not options then return false end
    if options.remoteDispatch ~= nil then return options.remoteDispatch == true end
    return options.experimentalRemoteDispatch == true
end

local function readRawGuid(value)
    if not value then return nil end
    local ok, a, b, c, d = pcall(readGuidFields, value)
    if not ok or type(a) ~= "number" or type(b) ~= "number"
        or type(c) ~= "number" or type(d) ~= "number" then
        return nil
    end
    return { A = a, B = b, C = c, D = d }
end

local function guidsEqual(a, b)
    if not a or not b then return false end
    return a.A == b.A and a.B == b.B and a.C == b.C and a.D == b.D
end

local function verifyInsideBaseCampGuid(comp, expected)
    if not M.valid(comp) then return false end
    local okProp, propVal = pcall(function() return comp.NowInsideBaseCampID end)
    if not okProp or not guidsEqual(readRawGuid(propVal), expected) then
        return false
    end
    local okHasFn, hasFn = pcall(function() return comp.GetInsideBaseCampID ~= nil end)
    if not okHasFn then return false end
    if hasFn then
        local okFn, fnVal = pcall(function() return comp:GetInsideBaseCampID() end)
        if not okFn or not guidsEqual(readRawGuid(fnVal), expected) then
            return false
        end
    end
    return true
end

local function writeInsideBaseCampGuid(comp, guidTbl)
    if not M.valid(comp) or not guidTbl then return false end
    local okProp, prop = pcall(function() return comp.NowInsideBaseCampID end)
    if okProp and prop ~= nil then
        local okMut = pcall(function()
            prop.A = guidTbl.A
            prop.B = guidTbl.B
            prop.C = guidTbl.C
            prop.D = guidTbl.D
        end)
        if okMut and verifyInsideBaseCampGuid(comp, guidTbl) then
            return true
        end
    end
    local okAssign = pcall(function()
        comp.NowInsideBaseCampID = { A = guidTbl.A, B = guidTbl.B, C = guidTbl.C, D = guidTbl.D }
    end)
    if okAssign and verifyInsideBaseCampGuid(comp, guidTbl) then
        return true
    end
    return false
end

-- Resolves UPalInsideBaseCampCheckComponent from APalPlayerCharacter (Pal.hpp:12650, 25124).
-- Falls back to UPalUtility::GetPlayerCharacter (Pal.hpp:38067) / GetDefaultPlayerCharacter
-- (Pal.hpp:13114) when the player is riding a Pal.
local function resolveInsideBaseCampComponent(context)
    if not context then return nil end
    if M.valid(context.pawn) then
        local okComp, comp = pcall(function() return context.pawn.InsideBaseCampCheckComponent end)
        if okComp and M.valid(comp) then return comp end
    end
    if M.valid(context.pc) then
        local okDef, defChar = pcall(function()
            return context.pc.GetDefaultPlayerCharacter and context.pc:GetDefaultPlayerCharacter() or nil
        end)
        if okDef and M.valid(defChar) then
            local okComp, comp = pcall(function() return defChar.InsideBaseCampCheckComponent end)
            if okComp and M.valid(comp) then return comp end
        end
        local okUtil, utility = pcall(findScript, "/Script/Pal.Default__PalUtility")
        if okUtil and M.valid(utility) then
            local okChar, playerChar = pcall(function()
                return utility.GetPlayerCharacter and utility:GetPlayerCharacter(context.pc) or nil
            end)
            if okChar and M.valid(playerChar) then
                local okComp, comp = pcall(function() return playerChar.InsideBaseCampCheckComponent end)
                if okComp and M.valid(comp) then return comp end
            end
        end
    end
    return nil
end

-- Temporarily scopes UPalInsideBaseCampCheckComponent::NowInsideBaseCampID (Pal.hpp:25130)
-- to the target factory's base camp during synchronous remote order validation & submission
-- on singleplayer/host authority, without firing enter/leave delegates or moving the player.
-- Returns (restoreFn, scoped, hasComponent).
local function acquireTargetBaseCampScope(context, targetGuidRaw)
    local targetTbl = readRawGuid(targetGuidRaw)
    if not targetTbl or not M.guid(targetTbl) then
        return nil, false, false
    end
    local comp = resolveInsideBaseCampComponent(context)
    if not M.valid(comp) then
        return nil, false, false
    end
    local okCur, curVal = pcall(function() return comp.NowInsideBaseCampID end)
    local savedTbl = okCur and readRawGuid(curVal) or nil
    if not savedTbl then
        return nil, false, true
    end
    if guidsEqual(savedTbl, targetTbl) then
        return nil, true, true
    end
    local okWrite, wrote = pcall(writeInsideBaseCampGuid, comp, targetTbl)
    if not okWrite or not wrote then
        pcall(writeInsideBaseCampGuid, comp, savedTbl)
        return nil, false, true
    end
    local restored = false
    local function restore()
        if restored then return end
        restored = true
        pcall(writeInsideBaseCampGuid, comp, savedTbl)
    end
    return restore, true, true
end

function M.startOrder(context, station, recipe, batches, beforeRequest, options)
    local factory = station.model
    if not station.idle or not station.recipes[recipe.id] or not M.valid(factory) or factory.bDisposed then
        return nil, "设备已变动"
    end
    local remote = context.currentCamp ~= station.camp
    if remote then
        if not allowsRemote(options) then
            return nil, "等待进入生产据点", "access"
        end
        if not hasRemoteAuthority(context) then
            return nil, "远程下单仅限单人或房主权威端", "access"
        end
        local ok, camp, liveId, _, registered = pcall(registeredCamp, context, factory, { [station.camp] = station })
        if not ok or not camp or liveId ~= station.id then
            return nil, "远程设备已变动或未同步", "access"
        end
        local parentId = M.guid(factory:GetModelInstanceId())
        if registered.bDisposed or M.guid(registered:GetInstanceId()) ~= station.id
            or not parentId or M.guid(registered:GetModelInstanceId()) ~= parentId then
            return nil, "远程设备已变动或未同步", "access"
        end
        factory = registered
    end
    local targetCampGuidRaw = factory:GetBaseCampIdBelongTo()
    if M.guid(targetCampGuidRaw) ~= station.camp then return nil, "设备已移动" end
    local output = factory:GetProductSlot()
    if M.name(factory:GetCurrentRecipeId()) or factory:GetRemainCreateNum() ~= 0
        or (M.valid(output) and output.StackCount ~= 0) then return nil, "设备已接单", "queue" end

    local restoreScope, scoped, hasComp = nil, false, false
    if remote then
        restoreScope, scoped, hasComp = acquireTargetBaseCampScope(context, targetCampGuidRaw)
        if not scoped and (hasComp or M.valid(context.pawn)) then
            return nil, "无法切换远程据点仓库上下文", "access",
                ("hasComp=%s pawnValid=%s"):format(tostring(hasComp), tostring(M.valid(context.pawn)))
        end
    end

    local function runOrder()
        local view, why, code, actualBatches, detail
        if remote then
            local prepOk
            prepOk, view, why, code, actualBatches, detail = pcall(prepareOrder, context, factory, recipe, batches)
            if not prepOk then return nil, "远程设备校验失败: " .. tostring(view), "access" end
        else
            view, why, code, actualBatches, detail = prepareOrder(context, factory, recipe, batches)
        end
        if not view then
            local fullDetail = remote
                and (("scoped=%s hasComp=%s %s"):format(tostring(scoped), tostring(hasComp), tostring(detail or "")))
                or detail
            return nil, why, code, fullDetail
        end
        beforeRequest(actualBatches or batches)
        local transportEnabled = false
        if factory.IsTransportToStorage then
            local okT, valT = pcall(callIsTransportToStorage, factory)
            transportEnabled = okT and valT == true
        end
        local okViewT, viewFlag = pcall(readViewCanTransportOut, view)
        local viewTransportOff = okViewT and viewFlag == false
        if view.UpdateProductSetting_TransportToStorage and (not transportEnabled or viewTransportOff) then
            pcall(function() view:UpdateProductSetting_TransportToStorage(true) end)
        end
        view:StartProduction()
        return M.name(factory:GetCurrentRecipeId()) == recipe.id and factory:GetRemainCreateNum() > 0,
            "已提交原版订单，等待设备确认"
    end

    local okRun, r1, r2, r3, r4 = pcall(runOrder)
    if restoreScope then
        pcall(restoreScope)
    end
    if not okRun then
        error(r1, 0)
    end
    return r1, r2, r3, r4
end

-- Safely cancels an active MOD-submitted crafting order on a registered ConvertItemModel
-- using UPalMapObjectConvertItemModel::Cancel_ServerInternal(int32 RequestPlayerId) (Pal.hpp:26894).
-- Works for both local and remote loaded guild bases on singleplayer/host authority.
function M.cancelOrder(context, stationId, expectedRecipeId, campId)
    if type(context) ~= "table" or not stationId or not campId then
        return false, "取消参数不完整"
    end
    if not hasRemoteAuthority(context) then
        return false, "取消生产仅限单人或房主权威端"
    end
    if not M.valid(context.playerState) then
        return false, "玩家状态未就绪"
    end
    local playerId = nil
    pcall(function()
        playerId = (context.playerState.GetPlayerId and context.playerState:GetPlayerId())
            or context.playerState.PlayerId
    end)
    if type(playerId) ~= "number" then
        return false, "无法获取玩家网络 ID"
    end
    local okList, models = pcall(callFindAllOf, "PalMapObjectConvertItemModel")
    if not okList or type(models) ~= "table" then
        return false, "无法读取生产设备列表"
    end
    local campMap = { [campId] = { id = campId } }
    local targetModel = nil
    for _, model in ipairs(models) do
        local okReg, camp, liveId, _, registered = pcall(registeredCamp, context, model, campMap)
        if okReg and camp and liveId == stationId then
            local candidate = (registered and M.valid(registered)) and registered or model
            if M.valid(candidate) and not candidate.bDisposed then
                local okBc, belCamp = pcall(callGetBaseCampIdBelongTo, candidate)
                if okBc and M.guid(belCamp) == campId then
                    targetModel = candidate
                    break
                end
            end
        end
    end
    if not M.valid(targetModel) then
        return false, "目标生产设备已变动或未同步"
    end
    local okCur, curRecipe, remain = pcall(function()
        return M.name(targetModel:GetCurrentRecipeId()), targetModel:GetRemainCreateNum()
    end)
    if not okCur then
        return false, "无法读取设备当前订单"
    end
    if curRecipe == nil and (type(remain) ~= "number" or remain == 0) then
        return true, "already_finished"
    end
    if expectedRecipeId and curRecipe ~= expectedRecipeId then
        return false, "设备当前配方已变化，跳过取消"
    end
    if type(remain) == "number" and remain <= 0 then
        return true, "already_finished"
    end
    if not targetModel.Cancel_ServerInternal then
        return false, "原版取消生产接口不可用"
    end
    local okCancel, errCancel = pcall(function()
        targetModel:Cancel_ServerInternal(playerId)
    end)
    if not okCancel then
        return false, "原版取消生产失败: " .. tostring(errCancel)
    end
    local okAfter, afterRecipe, afterRemain = pcall(function()
        return M.name(targetModel:GetCurrentRecipeId()), targetModel:GetRemainCreateNum()
    end)
    if okAfter and afterRecipe == nil and (type(afterRemain) ~= "number" or afterRemain == 0) then
        return true, "cancelled"
    end
    return false, "原版设备未确认取消"
end

-- Ranks a chest container for receiving `item`:
--   3 = already has a non-max stack of `item` (guaranteed filter-compatible & clean stacking)
--   2 = has an empty slot and unfiltered (GetFilterOffList absent or empty)
--   1 = has an empty slot but has filter entries (fallback)
--   0 = cannot accept (full)
-- Verified in CXXHeaderDump/Pal.hpp:25438 (UPalItemContainer::GetFilterOffList).
local function containerAcceptRank(container, item)
    local slots = container.ItemSlotArray
    if not slots then return 0 end
    local empty = false
    for i = 1, #slots do
        local slot = slots[i]
        local existing, amount = readSlot(slot)
        if amount == 0 then
            empty = true
        elseif existing == item and not slot:IsMaxStack() then
            return 3
        end
    end
    if not empty then return 0 end
    if container.GetFilterOffList then
        local ok, offList = pcall(callGetFilterOffList, container)
        if ok and offList then
            local okLen, len = pcall(readLength, offList)
            if okLen and type(len) == "number" and len > 0 then
                return 1
            end
        end
    end
    return 2
end

local function destinationSlot(container, item)
    return containerAcceptRank(container, item) > 0
end

local function rankedContainers(containers, item, remote)
    local candidates = {}
    if not containers then return candidates end
    for idx = 1, #containers do
        local into = containers[idx]
        local validInto = into ~= nil and ((remote and M.valid(into)) or (not remote and (into.IsValid == nil or M.valid(into))))
        if validInto then
            local okRank, rank = pcall(containerAcceptRank, into, item)
            if okRank and type(rank) == "number" and rank > 0 then
                candidates[#candidates + 1] = { container = into, rank = rank, idx = idx }
            end
        end
    end
    table.sort(candidates, function(a, b)
        if a.rank ~= b.rank then return a.rank > b.rank end
        return a.idx < b.idx
    end)
    return candidates
end

function M.move(context, snapshot, request, beforeRequest, options)
    local source, destination = snapshot.campById[request.source], snapshot.campById[request.destination]
    if not source or not destination or source.id == destination.id then return nil, "调拨路径不可用" end
    if journal.holdsStock(snapshot, request.item, source.id) or journal.holdsStock(snapshot, request.item, destination.id) then
        return nil, "等待核验原版订单后调拨", "delivery"
    end
    local remote = context.currentCamp ~= destination.id
    if remote then
        if not allowsRemote(options) then
            return nil, "等待进入调拨目标据点", "access"
        end
        if not hasRemoteAuthority(context) then
            return nil, "远程调拨仅限单人或房主权威端", "access"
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
                    local candidates = rankedContainers(destination.containers, request.item, remote)
                    if #candidates > 0 then
                        local into = candidates[1].container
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
                    return nil, "目的地无可用仓库格"
                end
            end
        end
    end
    return nil, "来源仓库缺料"
end

-- Safely moves finished output from a ConvertItemModel product slot (only when remaining == 0)
-- or a ProductItemModel/MultiProductModel container into a same-camp chest with strict conservation.
function M.collectStationOutput(context, snapshot, station, options)
    if type(context) ~= "table" or type(station) ~= "table" or not station.camp then
        return nil, "设备信息无效", "delivery"
    end
    local camp = snapshot and snapshot.campById and snapshot.campById[station.camp]
    if not camp or not camp.containers or #camp.containers == 0 then
        return nil, "据点无可用仓库", "transport"
    end
    local remote = context.currentCamp ~= station.camp
    if remote then
        if not allowsRemote(options) or not hasRemoteAuthority(context) then
            return nil, "等待进入生产据点", "access"
        end
    elseif not hasRemoteAuthority(context) then
        return nil, "请在单人或房主模式下使用", "access"
    end
    local model = station.model
    if not M.valid(model) or model.bDisposed then
        return nil, "设备已变动", "access"
    end
    local okReg, liveCamp, liveId, _, registered = pcall(registeredCamp, context, model, { [station.camp] = camp })
    if not okReg or not liveCamp or liveId ~= station.id then
        return nil, "设备已变动或未同步", "access"
    end
    if registered then
        local parentId = M.guid(model:GetModelInstanceId())
        if registered.bDisposed or M.guid(registered:GetInstanceId()) ~= station.id
            or not parentId or M.guid(registered:GetModelInstanceId()) ~= parentId then
            return nil, "设备已变动或未同步", "access"
        end
        model = registered
    end
    local okCampId, belCamp = pcall(callGetBaseCampIdBelongTo, model)
    if not okCampId or M.guid(belCamp) ~= station.camp then
        return nil, "设备已移动", "access"
    end

    local slot, item, amount = nil, nil, 0
    if station.kind == nil then
        local okRem, remNum = pcall(function() return model.GetRemainCreateNum and model:GetRemainCreateNum() end)
        if not okRem or remNum ~= 0 then
            return nil, "设备仍在生产中", "queue"
        end
        local okSlotObj, slotObj = pcall(function() return model.GetProductSlot and model:GetProductSlot() end)
        slot = okSlotObj and slotObj or nil
        if not M.valid(slot) then
            return nil, "设备无待搬成品", "delivery"
        end
        local okRead, rItem, rAmount = pcall(readSlot, slot)
        if not okRead then
            return nil, "设备产出槽暂未同步", "delivery"
        end
        item, amount = rItem, rAmount
        if not item or amount <= 0 then
            return nil, "设备无待搬成品", "delivery"
        end
    elseif station.kind == "gatherer" or station.kind == "multi_product" then
        local srcContainer = nil
        if model.GetItemContainer then
            local okC, c = pcall(callGetItemContainer, model)
            if okC and M.valid(c) then srcContainer = c end
        end
        if not srcContainer and model.GetItemContainerModule then
            local okM, mod = pcall(callGetItemContainerModule, model)
            if okM and M.valid(mod) and mod.GetContainer then
                local okC2, c2 = pcall(callGetContainer, mod)
                if okC2 and M.valid(c2) then srcContainer = c2 end
            end
        end
        if not M.valid(srcContainer) then
            return nil, "设备无待搬成品", "delivery"
        end
        local okSlots, srcSlots = pcall(readItemSlotArray, srcContainer)
        if not okSlots or not srcSlots then
            return nil, "设备无待搬成品", "delivery"
        end
        local okLen, srcSize = pcall(readLength, srcSlots)
        if not okLen or type(srcSize) ~= "number" or srcSize > 4096 then
            return nil, "设备仓库暂未同步", "delivery"
        end
        for i = 1, srcSize do
            local okR, sItem, sAmount = pcall(readSlotAt, srcSlots, i)
            if okR and sItem and sAmount > 0 then
                slot, item, amount = srcSlots[i], sItem, sAmount
                break
            end
        end
        if not slot or not item or amount <= 0 then
            return nil, "设备无待搬成品", "delivery"
        end
    else
        return nil, "该设施不支持直接搬运", "delivery"
    end

    -- Preserve active order baseline isolation: never collect a different station's or gatherer's
    -- output of the same item into a camp while another order for that item is still awaiting receipt.
    local campAwait = type(snapshot.awaitingByCamp) == "table"
        and type(snapshot.awaitingByCamp[station.camp]) == "table"
        and snapshot.awaitingByCamp[station.camp][item] or nil
    local campAwaitSt = type(campAwait) == "table" and campAwait.stationId or campAwait
    local trackedForStation = (campAwaitSt ~= nil and campAwaitSt == station.id)
        or (snapshot.awaiting and snapshot.awaiting[item] == station.id)
    if journal.holdsStock(snapshot, item, station.camp) and not trackedForStation then
        return nil, "等待同据点原版订单核验后再搬运", "delivery"
    end

    local candidates = rankedContainers(camp.containers, item, remote)
    if #candidates == 0 then
        return nil, "据点无可用仓库格", "transport"
    end
    local utility = findScript("/Script/Pal.Default__PalUtility")
    local transmitter = utility and utility.GetNetworkTransmitter and utility:GetNetworkTransmitter(context.pc)
    local network = M.valid(transmitter) and transmitter:GetItem()
    if not M.valid(network) then
        return nil, "物品移动接口尚未就绪", "transport"
    end
    local guidLibrary = findScript("/Script/Engine.Default__KismetGuidLibrary")
    if not guidLibrary or not guidLibrary.NewGuid then
        return nil, "无法生成搬运票据", "transport"
    end

    local itemName = FName(item)
    for i = 1, #candidates do
        local into = candidates[i].container
        local okPre, curItem, beforeSource = pcall(readSlot, slot)
        if not okPre or curItem ~= item or beforeSource <= 0 then
            break
        end
        local moveAmount = math.min(beforeSource, amount)
        local okPreDest, beforeDest, destId, slotId, ticket = pcall(function()
            return into:GetItemStackCount64(itemName), into:GetId(), slot:GetSlotId(), guidLibrary:NewGuid()
        end)
        if okPreDest and type(beforeDest) == "number" and destId and slotId and ticket then
            if options and type(options.onBeforeRpc) == "function" then
                options.onBeforeRpc(item, moveAmount)
            end
            network:RequestMoveToContainer_ToServer(ticket, destId,
                { { SlotId = slotId, Num = moveAmount } })
            local afterItem, afterCount = readSlot(slot)
            if afterItem ~= nil and afterItem ~= item then
                error("设备成品入箱前后数量不一致")
            end
            local afterSource = (afterItem == item) and afterCount or 0
            local removed = beforeSource - afterSource
            local received = into:GetItemStackCount64(itemName) - beforeDest
            if removed == received and received > 0 and received <= moveAmount then
                return received, item
            end
            if removed ~= 0 or received ~= 0 then
                error("设备成品入箱前后数量不一致")
            end
        end
    end
    return nil, "原版未允许直接搬运出设备，等待帕鲁搬运", "delivery"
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
