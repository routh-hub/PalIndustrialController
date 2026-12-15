local M = {}
local journal = require("industrial_journal")
local util = require("industrial_util")
local isFiniteNumber = util.isFiniteNumber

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
local itemProductCache = newBoundedCache()
local buildModCache = nil -- false = unavailable; table = loaded industrial_build module
local recipeCatalogByOutput
local recipeCatalogRetryAt
local recipeEligibilityCache = { at = 0, byPlayer = nil, map = {}, availSig = nil, availCatalog = nil, availMap = nil }
local stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
local expeditionMissionsCache = { at = 0, byCamp = {} }
local recipeCatalogRetryTtlSec = 60
local recipeEligibilityTtlSec = 600
local expeditionMissionsTtlSec = 180
local playerCache = nil

local function callIsValid(o) return o:IsValid() end
local function callGetFullName(o) return o.GetFullName and o:GetFullName() end
local function callGetPlayerUId(pc) return pc:GetPlayerUId() end
local function readGuidFields(v) return v.A, v.B, v.C, v.D end
local function callToString(v) return v:ToString() end
local function getElemGetter(elem) return elem.get end
local function callGetRowNames(access) return access:GetRowNames() end
local function readLength(list) return #list end
local function callGetWorkSuitability(o) if o.GetWorkSuitability then return o:GetWorkSuitability() end end
local function callGetProgressRate(p) return p:GetProgressRate() end
local function callGetBaseCampName(m) return m:GetBaseCampName():ToString() end
local function readInstanceIdGuid(id) return id.InstanceId and M.guid(id.InstanceId) or nil end
local function callIsTransportToStorage(m) return m:IsTransportToStorage() end
local function readViewCanTransportOut(v) return v.bCanTransportOut end
local function callGetFilterOffList(c) return c:GetFilterOffList() end
local function callGetItemContainer(m) return m:GetItemContainer() end
local function callGetItemContainerModule(m) return m:GetItemContainerModule() end
local function callGetContainer(mod) return mod:GetContainer() end
local function readItemSlotArray(c) return c.ItemSlotArray end
local function callGetBaseCampIdBelongTo(m) return m:GetBaseCampIdBelongTo() end
local function callFindAllOf(className) return FindAllOf and FindAllOf(className) or {} end
local function callGetRecipes(m) return m.GetRecipes and m:GetRecipes() or nil end
local function callGetInstanceId(m) return m.GetInstanceId and m:GetInstanceId() or nil end

local function makeFName(value)
    if value == nil then return nil end
    if FName ~= nil then
        local ok, res = pcall(FName, value)
        if ok and res ~= nil then return res end
    end
    return value
end

local function hexToGuid(hex)
    if type(hex) ~= "string" or #hex ~= 32 or not hex:match("^%x+$") then return nil end
    local function part(s)
        local u = tonumber(s, 16)
        if u >= 0x80000000 then u = u - 0x100000000 end
        return u
    end
    return {
        A = part(hex:sub(1, 8)),
        B = part(hex:sub(9, 16)),
        C = part(hex:sub(17, 24)),
        D = part(hex:sub(25, 32)),
    }
end

local function getBuildModule()
    local loaded = package and package.loaded and package.loaded["industrial_build"]
    if type(loaded) == "table" then
        buildModCache = loaded
        return loaded
    end
    if buildModCache == false then return nil end
    local ok, mod = pcall(require, "industrial_build")
    if ok and type(mod) == "table" then
        buildModCache = mod
        return mod
    end
    buildModCache = false
    return nil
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
    itemProductCache = newBoundedCache()
    buildModCache = nil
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
M.fullNameOf = fullNameOf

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

local function cmpById(a, b)
    return a.id < b.id
end

local function rawNameAt(list, i)
    return M.name(list[i])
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
    if not isFiniteNumber(worldX) or not isFiniteNumber(worldY) then
        return nil, nil
    end
    return math.floor((worldY - 158000) / 459 + 0.5),
           math.floor((worldX + 123888) / 459 + 0.5)
end

function M.player(allowGuestPreview)
    local pc = M.localPlayerController()
    if not M.valid(pc) or not pc:IsLocalController() then return nil, "请先进入本地世界" end
    local pawn = pc:K2_GetPawn()
    if not M.valid(pawn) then return nil, "正在加载角色" end
    local guest = pc:HasAuthority() ~= true
    if guest and allowGuestPreview ~= true then return nil, "请在单人或房主模式下使用" end
    local utility = findScript("/Script/Pal.Default__PalUtility")
    local playerState = utility:GetLocalPlayerState(pc)
    if not M.valid(playerState) or not M.valid(playerState.GuildBelongTo) then return nil, "正在加载公会" end
    local guild = M.guid(playerState.GuildBelongTo:GetId())
    if not guild then return nil, "正在加载公会" end
    local pcPath = fullNameOf(pc)
    local world, playerId
    if guest then
        -- A connected client's save-directory name need not be replicated.
        -- This identity only ties UI slices together and is never a file key.
        playerId = M.guid(pc:GetPlayerUId())
        if not playerId then return nil, "玩家尚未就绪" end
        world = "online_" .. playerId
    elseif playerCache and pcPath and playerCache.pcPath == pcPath then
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
    return { pc = pc, pawn = pawn, playerState = playerState, playerId = playerId, guild = guild, world = world, serverGuest = guest,
        currentCamp = currentCamp, baseManager = manager, mapManager = mapManager }
end

local MAT_ID_KEYS = { "Material1_Id", "Material2_Id", "Material3_Id", "Material4_Id", "Material5_Id" }
local MAT_CNT_KEYS = { "Material1_Count", "Material2_Count", "Material3_Count", "Material4_Count", "Material5_Count" }

local function rawFindRecipeRow(access, id)
    local result = {}
    local found = access:BP_FindRow(FName(id), result)
    return found, result.bResult
end

local function rawReadRecipeOutput(row)
    return M.name(row.Product_Id), row.Product_Count
end

local function rawReadRecipeMaterial(row, i)
    return M.name(row[MAT_ID_KEYS[i]]), row[MAT_CNT_KEYS[i]]
end

local function unpackRecipe(access, id)
    if type(id) ~= "string" or id == "" then return nil end
    local okRow, row, bResult = pcall(rawFindRecipeRow, access, id)
    if not okRow then return nil, true end
    if not row or bResult == false then return nil end
    local okOut, output, rawCount = pcall(rawReadRecipeOutput, row)
    if not okOut then return nil end
    local count = positiveInt(rawCount)
    if not output or not count then return nil end
    local materials = {}
    for i = 1, 5 do
        local okMat, material, rawUnits = pcall(rawReadRecipeMaterial, row, i)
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

local function containerKey(container)
    return M.guid(container:GetId().ID)
end

local function registeredCamp(context, model, camps, useRegistered)
    if not M.valid(model) or model.bDisposed then return end
    local camp = camps[M.guid(model:GetBaseCampIdBelongTo())]
    if not camp then return end
    local id = model:GetInstanceId()
    local key = M.guid(id)
    local registered = key and context.mapManager:FindConcreteModel(id)
    if not M.valid(registered) then return nil, key, nil, nil, camp end
    if useRegistered then
        -- FindAllOf may still contain an obsolete wrapper after reload. Read
        -- permissions and inventory from the live registration as one unit.
        if registered.bDisposed or M.guid(registered:GetInstanceId()) ~= key
            or M.guid(registered:GetBaseCampIdBelongTo()) ~= camp.id then
            return nil, key, nil, nil, camp
        end
        model = registered
    end
    local parent = context.mapManager:FindModel(model:GetModelInstanceId())
    if not M.valid(parent) then return nil, key, nil, nil, camp end
    local process = parent.BuildProcess
    if M.valid(process) and not process:IsCompleted() then return end
    return camp, key, parent, registered
end

local function readContainerStock(container)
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

local function readGuildStorage(context, ordinaryStorage)
    local ok, result = pcall(function()
        local ps, pc = context.playerState, context.pc
        local guild = M.valid(ps) and ps.GuildBelongTo
        if not M.valid(pc) or pc:HasAuthority() ~= true or not M.valid(guild)
            or M.guid(guild:GetId()) ~= context.guild then return nil end
        local uid = pc:GetPlayerUId()
        if not context.playerId or M.guid(uid) ~= context.playerId then return nil end
        if guild:CheckGuildChestAccess(uid) ~= true then return { status = "denied" } end
        local storage = guild.ItemStorage
        local container = M.valid(storage) and storage.ItemContainer
        if not M.valid(container) or container.bIsGuildChestContainer ~= true then return nil end
        local id = containerKey(container)
        if not id then return nil end
        if ordinaryStorage[id] then return { status = "already_counted" } end
        local stock = readContainerStock(container)
        return { status = "known", stock = stock }
    end)
    return ok and result or { status = "unavailable" }
end

local function readOptionalNumberPropOrGetter(obj, propName, getterName)
    local okProp, val = pcall(function() return obj[propName] end)
    if okProp and isFiniteNumber(val) then
        return math.floor(val)
    end
    local okCall, gval = pcall(function()
        local fn = obj[getterName]
        if fn ~= nil then return fn(obj) end
        return nil
    end)
    if okCall and isFiniteNumber(gval) then
        return math.floor(gval)
    end
    return nil
end

local function resolvePlayerUidForFGuid(context)
    if type(context) ~= "table" then return nil end
    if M.valid(context.pc) and context.pc.GetPlayerUId then
        local okU, uid = pcall(callGetPlayerUId, context.pc)
        if okU and uid ~= nil and (not context.playerId or M.guid(uid) == context.playerId) then
            return uid
        end
    end
    if type(context.playerId) == "string" then
        return hexToGuid(context.playerId)
    end
    return nil
end

-- Verified against UPalMapObjectConcreteModelBase::GetPasswordLockModule (Pal.hpp:27725),
-- UPalMapObjectPasswordLockModule (Pal.hpp:29692-29722), FPalMapObjectPasswordLockPlayerInfo (Pal.hpp:5453-5459),
-- and EPalMapObjectPasswordLockState::Lock = 0 (Pal_enums.hpp:3535-3539).
local function isChestPasswordAccessible(chest, playerId)
    local okMod, pm = pcall(function()
        return chest.GetPasswordLockModule and chest:GetPasswordLockModule() or nil
    end)
    if not okMod then return false end
    if not M.valid(pm) then return pm == nil end
    local lockState = readOptionalNumberPropOrGetter(pm, "LockState", "GetLockState")
    if lockState ~= 0 then return lockState == 1 end
    local okAuth, authed = pcall(function()
        local infos = pm.PlayerInfos
        if infos == nil then return false end
        local n = math.min(math.max(0, math.floor(readLength(infos))), MAX_SCAN_LIST)
        for i = 1, n do
            local entry = unwrapWorkItem(infos[i])
            if entry ~= nil and entry.TrySuccessCache == true then
                local entryUid = M.guid(entry.PlayerUId)
                    or (type(entry.PlayerUId) == "string" and entry.PlayerUId or nil)
                if playerId ~= nil and entryUid == playerId then
                    return true
                end
            end
        end
        return false
    end)
    if not okAuth then return false end
    return authed == true
end

-- Verified against UPalMapObjectConcreteModelBase::GetGuildSecurityModule (Pal.hpp:27732)
-- and UPalMapObjectGuildSecurityModule::CheckGuildSecurityAccess(const FGuid&) (Pal.hpp:28467).
local function isChestGuildSecurityAccessible(chest, playerUid)
    local okMod, sec = pcall(function()
        return chest.GetGuildSecurityModule and chest:GetGuildSecurityModule() or nil
    end)
    if not okMod then return false end
    if not M.valid(sec) then return sec == nil end
    if playerUid == nil then return false end
    local okCheck, allowed = pcall(function()
        if sec.CheckGuildSecurityAccess then
            return sec:CheckGuildSecurityAccess(playerUid)
        end
        return false
    end)
    return okCheck and allowed == true
end

-- Physical stock scans and native shared links must agree about access.
function M.canAccessChest(chest, playerId, playerUid)
    local owner = M.guid(chest.PrivateLockPlayerUId)
    return (not owner or owner == playerId)
        and isChestPasswordAccessible(chest, playerId)
        and isChestGuildSecurityAccessible(chest, playerUid)
end

local masterSuitabilityRules = {
    { suit = 11, words = { "cool", "fridge", "icebox", "icecrusher" } },
    { suit = 1, words = { "blastfurnace", "furnace", "smelt", "cook", "campfire", "kitchen", "pot", "cauldron", "stove", "oven" } },
    { suit = 10, words = { "medicine", "pharmacy", "alchemy" } },
    { suit = 2, words = { "crusher", "mill", "flour" } },
    { suit = 5, words = { "workbench", "factory", "weapon", "sphere", "gear", "anvil", "bench", "assembly", "conveyor" } },
    { suit = 4, words = { "electric", "generat" } },
    { suit = 7, words = { "logging", "lumber", "deforest", "wood" } },
    { suit = 9, words = { "oil", "extractor" } },
    { suit = 8, words = { "mining", "mine", "stonepit", "quarry", "ore", "coal", "sulfur", "quartz", "hexolite", "chromite", "pit" } },
}

local productSuitabilityRules = {
    { suit = 7, words = { "wood", "log" } },
    { suit = 9, words = { "oil" } },
    { suit = 8, words = { "stone", "ore", "coal", "sulfur", "quartz", "hexolite", "chromite", "crystal", "paldium" } },
}

local function matchSuitabilityRules(text, rules)
    for _, rule in ipairs(rules) do
        for _, kw in ipairs(rule.words) do
            if text:find(kw, 1, true) then return rule.suit end
        end
    end
    return nil
end

local function inferSuitabilityFromMaster(masterId)
    if not masterId then return nil end
    local lower = masterId:lower()
    if lower:find("farmblock", 1, true) or lower:find("monsterfarm", 1, true) then return nil end
    return matchSuitabilityRules(lower, masterSuitabilityRules)
end

local function inferSuitabilityFromProduct(productItem)
    if not productItem then return nil end
    return matchSuitabilityRules(productItem:lower(), productSuitabilityRules)
end

-- Hoisted zero-closure helpers for readStationRuntime
local function rawReadParentMasterId(parent, station)
    if M.valid(parent) and parent.MapObjectMasterDataId then
        station.masterId = M.name(parent.MapObjectMasterDataId)
    end
end

local function rawReadEnergyModule(model, station)
    if not model.GetEnergyModule then return end
    local energy = model:GetEnergyModule()
    if M.valid(energy) then
        station.energyRequired = energy:IsRequiredEnergy() == true
        if station.energyRequired then
            -- EPalMapObjectEnergyModuleStatusType: 0=Providable, 1=Waiting
            station.energyWaiting = energy:GetCurrentState() == 1
        end
    end
end

local function rawReadWorkGuid(work)
    local raw = work.GetId and work:GetId() or nil
    if not M.guid(raw) and work.GetWorkId then raw = work:GetWorkId() end
    if not M.guid(raw) then raw = work.ID end
    return raw
end

local function rawReadWorkState(work)
    return work.CurrentState
end

local function rawReadAssignableFixedType(work)
    return work.GetAssignableFixedType and work:GetAssignableFixedType() or work.AssignableFixedType
end

local function rawReadAssignLocationsLen(work)
    local locs = work.AssignLocations
    if not locs then return 0 end
    local okLen, len = pcall(readLength, locs)
    if okLen and isFiniteNumber(len) and len >= 0 then
        return math.min(math.floor(len), MAX_SCAN_LIST)
    end
    return 0
end

function M.readNativeWorkRoles(workee)
    local ok, roles = pcall(function()
        local progress = workee.GetWorkProgressMultiType and workee:GetWorkProgressMultiType()
        if not M.valid(progress) then return nil end
        local kinds = progress:GetRegisteredWorkTypes()
        if not kinds or #kinds < 2 or #kinds > 13 then return nil end
        local out = {}
        for i = 1, #kinds do
            local suit = validSuitability(unwrapWorkItem(kinds[i]))
            if not suit or out[suit] then return nil end
            local rank = progress:GetRequiredRankForWorkType(suit)
            local rate = progress:GetProgressRateForWorkType(suit)
            local full = progress:IsWorkTypeAtCapacity(suit)
            if not isFiniteNumber(rank) or rank ~= math.floor(rank) or rank < 0
                or not isFiniteNumber(rate) or type(full) ~= "boolean" then return nil end
            out[suit] = { requiredRank = rank, progress = math.max(0, math.min(1, rate)), atCapacity = full }
        end
        return out
    end)
    return ok and roles or nil
end

local function rawReadAssignItem(items, i, station, acc)
    local elem = unwrapWorkItem(items[i])
    local wa = elem and elem.WorkAssign
    if not M.valid(wa) then return end
    acc.hadWorkAssign = true
    local okTyped, rawTyped = pcall(function() return wa.AssignedWorkSuitability end)
    local suit = okTyped and validSuitability(rawTyped)
    if not suit then
        local okS, raw = pcall(callGetWorkSuitability, wa)
        suit = okS and validSuitability(raw)
    end
    if not station.workSuitability and suit then station.workSuitability = suit end
    if wa.IsAssigned and wa:IsAssigned() == true then
        acc.assignedCount = acc.assignedCount + 1
        local idObj = (wa.GetAssignedIndividualId and wa:GetAssignedIndividualId()) or wa.AssignedIndividualId
        local instKey = idObj and M.guid(idObj.InstanceId)
        if instKey then
            acc.assignedPalIds[instKey] = true
            if suit then station.assignedPalSuitability[instKey] = suit end
        end
        if (wa.IsFixed and wa:IsFixed() == true) or wa.bFixed == true then
            acc.fixedCount = acc.fixedCount + 1
            if instKey then acc.fixedPalIds[instKey] = true end
        end
    end
end

local function scanAssignItems(items, station, acc)
    if not items then return false end
    local count = math.min(#items, 16)
    if count <= 0 then return false end
    acc.hadWorkAssign = false
    for i = 1, count do
        pcall(rawReadAssignItem, items, i, station, acc)
    end
    return acc.hadWorkAssign
end

local function rawScanAssignRepItems(work, station, acc)
    local repArr = work.AssignRepInfoArray
    local items = repArr and repArr.Items
    if not items then return false end
    if scanAssignItems(items, station, acc) then return true end
    if station.idle == true then
        local okLen, len = pcall(readLength, items)
        if okLen and len == 0 then return true end
    end
    return false
end

local function rawGetWorkAssignInfo(work)
    if not work.GetWorkAssignInfo then return nil end
    local out = {}
    work:GetWorkAssignInfo(out)
    return out
end

local function rawReadWorkeeModule(model, station)
    if not model.GetWorkeeModule then return end
    local workee = model:GetWorkeeModule()
    if not M.valid(workee) then return end
    station.cannotApproach = workee:CannotApproachByWork() == true
    station.workRoles = M.readNativeWorkRoles(workee)
    station.assignedPalSuitability = {}
    local work = workee:GetWork()
    if M.valid(work) then
        local okWg, workGuidRaw = pcall(rawReadWorkGuid, work)
        local wid = okWg and M.guid(workGuidRaw) or nil
        if wid then
            station.workId = wid
            station.workGuid = copyGuid(workGuidRaw)
        end
        local okSt, st = pcall(rawReadWorkState, work)
        if okSt and type(st) == "number" then station.workState = st end
        local okFt, ft = pcall(rawReadAssignableFixedType, work)
        if okFt and type(ft) == "number" then station.assignableFixedType = ft end
        local okMw, mw = pcall(rawReadAssignLocationsLen, work)
        if okMw then station.maxWorkers = mw end

        local acc = { assignedCount = 0, fixedCount = 0, assignedPalIds = {}, fixedPalIds = {}, hadWorkAssign = false }
        local okRep, scanned = pcall(rawScanAssignRepItems, work, station, acc)
        if not (okRep and scanned) then
            local okInfo, info = pcall(rawGetWorkAssignInfo, work)
            if okInfo and type(info) == "table" then
                local list = info.OutWorkAssignInfo or info
                if type(list) == "table" or type(list) == "userdata" then
                    if not scanAssignItems(list, station, acc) then
                        local okLen, len = pcall(readLength, list)
                        if okLen and type(len) == "number" and len > 0 then acc.assignedCount = len end
                    end
                end
            end
        end

        station.assignedWorkers = acc.assignedCount
        station.fixedWorkers = acc.fixedCount
        station.assignedPalIds = acc.assignedPalIds
        station.fixedPalIds = acc.fixedPalIds

        if not station.workSuitability then
            local okSuit, suit = pcall(callGetWorkSuitability, work)
            local vs = okSuit and validSuitability(suit) or nil
            if vs then station.workSuitability = vs end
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

local function readStationRuntime(model, parent, station)
    pcall(rawReadParentMasterId, parent, station)
    pcall(rawReadEnergyModule, model, station)
    pcall(rawReadWorkeeModule, model, station)
    station.workSuitability = validSuitability(station.workSuitability)
        or validSuitability(inferSuitabilityFromMaster(station.masterId))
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
    return table.concat(util.sortedKeys(facilities), ",")
end

local function rawGetCurrentRecipeId(model) return M.name(model:GetCurrentRecipeId()) end
local function rawGetRemainCreateNum(model) return model:GetRemainCreateNum() end
local function rawGetProductSlot(model) return model:GetProductSlot() end
local function readProductSlotIdentity(slot)
    return M.guid(slot.ContainerId.ID), slot.SlotIndex
end

local function scanCount(snapshot, list, scanKey, affectsAutomation)
    local count = #list
    if count > MAX_SCAN_LIST then
        snapshot.scanTruncated[scanKey] = count
        if affectsAutomation then snapshot.incomplete = true end
        return MAX_SCAN_LIST
    end
    return count
end

local function noteUnavailableDevice(snapshot, camp, id, reason)
    snapshot.skippedStations = snapshot.skippedStations + 1
    if camp then camp.stationError = reason end
    if id then snapshot.unavailableDevices[id] = { camp = camp and camp.id, reason = reason } end
end

local function rawUnwrappedNameAt(list, i)
    return M.name(unwrapWorkItem(list[i]))
end

local function rawCopyStationRecipeIds(model, wantUnlockedList)
    local rawIds = model.RecipeIds
    local okLen, idLen = false, nil
    if rawIds then
        okLen, idLen = pcall(readLength, rawIds)
    end
    -- MOD crafting bench hardening: some MOD benches leave RecipeIds empty and populate GetRecipes() dynamically.
    -- Verified in CXXHeaderDump/Pal.hpp:26888 (UPalMapObjectConvertItemModel::GetRecipes).
    local needFallback = (not rawIds) or (not okLen) or (not isFiniteNumber(idLen)) or idLen <= 0
    if needFallback then
        local okDyn, dynIds = pcall(callGetRecipes, model)
        if okDyn and dynIds then
            local okDynLen, dynLen = pcall(readLength, dynIds)
            if okDynLen and isFiniteNumber(dynLen) and (dynLen > 0 or not rawIds) then
                rawIds, okLen, idLen = dynIds, true, dynLen
            end
        end
    end
    if not rawIds then return nil, nil end
    if not okLen or not isFiniteNumber(idLen) then error("invalid RecipeIds") end
    local limit = math.min(math.max(0, math.floor(idLen)), MAX_SCAN_LIST)
    local copied = {}
    for i = 1, limit do
        local okN, n = pcall(rawNameAt, rawIds, i)
        if not okN then okN, n = pcall(rawUnwrappedNameAt, rawIds, i) end
        copied[i] = (okN and n) or false
    end
    return copied, wantUnlockedList and {} or nil, idLen > MAX_SCAN_LIST and idLen or nil
end

local function finalizeStation(model, parent, station, camp, snapshot, facilities, stationRecMap, unlockedList, storeRecipe)
    local okCur, curId = pcall(rawGetCurrentRecipeId, model)
    local okRem, remaining = pcall(rawGetRemainCreateNum, model)
    local okSlotObj, outputSlot = pcall(rawGetProductSlot, model)
    if not okCur or not okRem or not okSlotObj or not isFiniteNumber(remaining) then
        return false
    end

    local current = curId and storeRecipe(curId) or nil
    local item, amount = nil, 0
    station.outputKnown = false
    if M.valid(outputSlot) then
        local okIdentity, containerId, slotIndex = pcall(readProductSlotIdentity, outputSlot)
        if okIdentity then station.outputContainerId, station.outputSlotIndex = containerId, slotIndex end
        local okSlot, sItem, sAmount = pcall(readSlot, outputSlot)
        if okSlot then
            station.outputKnown = true
            item = sItem
            amount = (isFiniteNumber(sAmount) and sAmount >= 0) and math.floor(sAmount) or 0
            addStock(snapshot.buffered, item, amount)
        else
            snapshot.incomplete = true
        end
    end

    for recipeId in pairs(station.recipes) do facilities[recipeId] = true end
    if unlockedList and stationRecMap then stationRecMap[station.id] = unlockedList end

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
    elseif remaining == 0 then
        -- Native completion is explicit; nil is reserved for an unobservable queue.
        station.queueCount = 0
    else
        snapshot.incomplete = true
    end

    -- Palworld 1.1 Production Reservation awareness (Pal.hpp:27803-27806, 27853-27857; Pal_enums.hpp:1435-1448).
    -- Never clobber a player's active native 1.1 reservation order or non-idle production state.
    local prodMode = readOptionalNumberPropOrGetter(model, "ProductionMode", "GetProductionMode")
    local prodState = readOptionalNumberPropOrGetter(model, "ProductionState", "GetProductionState")
    local pendingNum = readOptionalNumberPropOrGetter(model, "PendingProductNum", "GetPendingProductNum")
    if prodMode ~= nil then station.productionMode = prodMode end
    if prodState ~= nil then station.productionState = prodState end
    station.waitingOutput = prodState == 3 and remInt == 0 and current ~= nil
        and current.output == item and amount > 0
    if pendingNum ~= nil then station.pendingProductNum = pendingNum end
    local hasReservation = (pendingNum ~= nil and pendingNum > 0)
        or (prodState ~= nil and prodState ~= 0)
        or (prodMode == 1 and (current ~= nil or (pendingNum ~= nil and pendingNum > 0) or (prodState ~= nil and prodState ~= 0)))
    if pendingNum ~= nil and pendingNum > 0 then
        if current ~= nil and remInt == 0 then
            local pCount = pendingNum * current.count
            if isFiniteNumber(pCount) and pCount > 0 then
                local addAmt = math.floor(pCount)
                station.queueItem = current.output
                station.queueCount = (station.queueCount or 0) + addAmt
                addStock(snapshot.queued, station.queueItem, addAmt)
            else
                snapshot.unknownPending[current.output] = true
                station.queueItem, station.queueUnknown = current.output, true
            end
        elseif current == nil then
            station.queueUnknown = true
            snapshot.unknownPending[curId or item or station.id or "__reservation__"] = true
        end
    end

    station.outputItem, station.outputCount = item, amount
    station.activeRecipe = current and current.id
    station.idle = remaining == 0 and amount == 0 and current == nil and not hasReservation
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

-- The first six values are also used to select a single slot for collection.
local function readModelOutputContainer(model, preferredItem)
    local container = nil
    local hasProvider = model.GetItemContainer or model.GetItemContainerModule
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
        return false, nil, 0, nil, 0, not hasProvider, not hasProvider and {} or nil
    end
    local okKey, key = pcall(containerKey, container)
    if not okKey then key = nil end
    local outItem, firstSlot, firstAmount = nil, nil, 0
    local okSlots, slots = pcall(readItemSlotArray, container)
    if not okSlots or not slots then
        return true, nil, 0, nil, 0, false, nil, key
    end
    local okLen, size = pcall(readLength, slots)
    if not okLen or type(size) ~= "number" or size > 4096 then
        return true, nil, 0, nil, 0, false, nil, key
    end
    local stock = {}
    for i = 1, size do
        local okS, sItem, sAmount = pcall(readSlotAt, slots, i)
        if not okS then return true, nil, 0, nil, 0, false, nil, key end
        if sItem then
            addStock(stock, sItem, sAmount)
            if not outItem and (not preferredItem or sItem == preferredItem) then
                outItem, firstSlot, firstAmount = sItem, slots[i], sAmount
            end
        end
    end
    return true, outItem, stock[outItem] or 0, firstSlot, firstAmount, true, stock, key
end

local function seenIdsFrom(list)
    local seen = {}
    if list then
        for i = 1, #list do
            local e = list[i]
            if e and e.id then seen[e.id] = true end
        end
    end
    return seen
end

local function scanRegisteredModels(className, context, camps, snapshot, seen, scanFn, arg1, arg2, arg3)
    snapshot.skippedStations = snapshot.skippedStations or 0
    local okList, models = pcall(callFindAllOf, className)
    if not okList or type(models) ~= "table" then return false end
    local added = false
    local count = scanCount(snapshot, models, className, false)
    for idx = 1, count do
        local model = models[idx]
        local okReg, camp, id, parent, _, pendingCamp = pcall(registeredCamp, context, model, camps)
        if not okReg then
            noteUnavailableDevice(snapshot, nil, nil, "device_registration_unreadable")
        elseif pendingCamp then
            noteUnavailableDevice(snapshot, pendingCamp, id, "device_registration_unavailable")
        elseif camp and id and not seen[id] then
            seen[id] = true
            if pcall(scanFn, model, parent, camp, id, snapshot, arg1, arg2, arg3) then
                added = true
            else
                noteUnavailableDevice(snapshot, camp, id, "device_state_unreadable")
            end
        end
    end
    return added
end

local function extractRowKeyName(raw)
    raw = unwrapWorkItem(raw)
    if raw == nil then return nil end
    if type(raw) == "string" then return M.name(raw) end
    local okKey, key = pcall(function() return raw.Key end)
    if okKey and key ~= nil then
        local kn = M.name(key)
        if kn then return kn end
    end
    return M.name(raw)
end

local function rawResolveItemProductItem(context, productId)
    if type(context) ~= "table" or not context.pc then return nil end
    local utility = findScript("/Script/Pal.Default__PalMasterDataTablesUtility")
    if not utility or (utility.IsValid and not M.valid(utility)) or not utility.GetItemProductDataTableAccess then return nil end
    local access = utility:GetItemProductDataTableAccess(context.pc)
    if not M.valid(access) or not access.BP_FindRow then return nil end
    local out = {}
    local row = access:BP_FindRow(makeFName(productId), out)
    if not row or out.bResult == false then return nil end
    return (row.Product_Id and M.name(row.Product_Id))
        or (row.ProductItemId and M.name(row.ProductItemId))
        or nil
end

-- Maps ItemProductData row id -> produced StaticItemId via UPalMasterDataTablesUtility:GetItemProductDataTableAccess.
-- Verified in CXXHeaderDump/Pal.hpp:5212, 29485, 29714.
local function resolveItemProductItem(context, productId)
    if not productId then return nil end
    local cached = cacheGet(itemProductCache, productId)
    if cached ~= nil then return cached end
    local ok, item = pcall(rawResolveItemProductItem, context, productId)
    if ok and item then
        cacheSet(itemProductCache, productId, item)
        return item
    end
    return productId
end

local gathererDescriptors = {
    { className = "PalMapObjectProductItemModel", kind = "gatherer", getter = "GetProductItemId", prop = "ProductItemId" },
    { className = "PalMapObjectMultiProductModel", kind = "multi_product", getter = "GetCurrentProductId", prop = "CurrentProductId" },
}

local function scanOneGatherer(model, parent, camp, id, snapshot, desc, omitModel, context)
    local productItem = nil
    local fn = model[desc.getter]
    if fn then productItem = M.name(fn(model)) end
    if not productItem and model[desc.prop] then productItem = M.name(model[desc.prop]) end
    local currentProductId = nil
    if desc.kind == "multi_product" then
        currentProductId = productItem
        if currentProductId then
            productItem = resolveItemProductItem(context, currentProductId) or currentProductId
        end
    end
    local okInst, instGuidRaw = pcall(callGetInstanceId, model)
    local instGuid = okInst and copyGuid(instGuidRaw) or nil
    local hasContainer, outItem, outCount, _, _, outputKnown, outputStock, outputContainerId = readModelOutputContainer(model)
    outCount = (isFiniteNumber(outCount) and outCount >= 0) and math.floor(outCount) or 0
    local gatherer = {
        id = id, instanceGuid = instGuid, camp = camp.id, campGuid = camp.guid, kind = desc.kind,
        productItem = productItem, isWorkable = (model.bIsWorkable == true),
        hasContainer = hasContainer, outputItem = outItem, outputCount = outCount,
        outputKnown = outputKnown, outputStock = outputStock, outputContainerId = outputContainerId,
    }
    if desc.kind == "multi_product" then
        gatherer.currentProductId = currentProductId
        local availableModes, seenModes = {}, {}
        pcall(function()
            if not model.GetAvailableModes then return end
            local modes = model:GetAvailableModes()
            if not modes then return end
            local okLen, len = pcall(readLength, modes)
            if not okLen or not isFiniteNumber(len) or len <= 0 then return end
            local limit = math.min(math.floor(len), 64)
            for i = 1, limit do
                pcall(function()
                    local mode = unwrapWorkItem(modes[i])
                    if not mode then return end
                    local pid = extractRowKeyName(mode.ProductId)
                    if pid and not seenModes[pid] then
                        seenModes[pid] = true
                        local itemId = resolveItemProductItem(context, pid) or pid
                        local label = (type(context) == "table" and M.itemLabel(context, itemId)) or itemId
                        availableModes[#availableModes + 1] = {
                            productId = pid,
                            itemId = itemId,
                            label = (type(label) == "string" and label ~= "") and label or itemId,
                        }
                    end
                end)
            end
        end)
        gatherer.availableModes = availableModes
    end
    readStationRuntime(model, parent, gatherer)
    gatherer.workSuitability = validSuitability(gatherer.workSuitability)
        or validSuitability(inferSuitabilityFromProduct(productItem))
    gatherer.model = (not omitModel) and model or nil
    snapshot.gatherers[#snapshot.gatherers + 1] = gatherer
end

-- Reads registered resource gathering pits (PalMapObjectProductItemModel & PalMapObjectMultiProductModel).
-- Verified in CXXHeaderDump/Pal.hpp:28836-28856 & 28489-28520.
local function readGatherers(context, camps, snapshot, omitModel)
    local seen = seenIdsFrom(snapshot.gatherers)
    for _, desc in ipairs(gathererDescriptors) do
        scanRegisteredModels(desc.className, context, camps, snapshot, seen, scanOneGatherer, desc, omitModel, context)
    end
    table.sort(snapshot.gatherers, cmpById)
end

local function rawResolveFarmCropItem(context, cropDataId)
    local utility = findScript("/Script/Pal.Default__PalMasterDataTablesUtility")
    if not utility or (utility.IsValid and not M.valid(utility)) or not utility.GetFarmCropDataTableAccess then return nil end
    local access = utility:GetFarmCropDataTableAccess(context.pc)
    if not M.valid(access) or not access.BP_FindRow then return nil end
    local out = {}
    local row = access:BP_FindRow(makeFName(cropDataId), out)
    if not row or out.bResult == false then return nil end
    return row.CropItemId and M.name(row.CropItemId) or nil
end

-- Maps FarmBlock crop data row id -> harvested item id via UPalMasterDataTablesUtility:GetFarmCropDataTableAccess.
-- Verified in CXXHeaderDump/Pal.hpp:5130, 29443, 29735.
local function resolveFarmCropItem(context, cropDataId)
    if not cropDataId then return nil end
    local cached = cacheGet(farmCropCache, cropDataId)
    if cached ~= nil then return cached end
    local ok, item = pcall(rawResolveFarmCropItem, context, cropDataId)
    if ok and item then
        cacheSet(farmCropCache, cropDataId, item)
        return item
    end
    return cropDataId
end

local farmStateSuitability = { [5] = 3, [2] = 2, [4] = 6 }

local function scanOneFarm(model, parent, camp, id, snapshot, context, omitModel)
    local cropDataId = model.GetCurrentCropDataId and M.name(model:GetCurrentCropDataId()) or nil
    if not cropDataId and model.CurrentCropDataId then cropDataId = M.name(model.CurrentCropDataId) end
    local s = (model.GetCurrentState and model:GetCurrentState()) or model.CurrentState
    local stateVal = isFiniteNumber(s) and math.floor(s) or 0
    local productItem = resolveFarmCropItem(context, cropDataId)
    local okInst, instGuidRaw = pcall(callGetInstanceId, model)
    local instGuid = okInst and copyGuid(instGuidRaw) or nil
    local isSelectableCrop, availableCrops = false, nil
    pcall(function()
        if type(model) ~= "table" then
            local fn = fullNameOf(model)
            if not fn or not fn:find("FarmBlockRecipe", 1, true) then return end
        end
        local rawCrops = model.GetAvailableCropDataIds and model:GetAvailableCropDataIds()
            or model.AvailableCropDataIds
        if not rawCrops then return end
        local okLen, len = pcall(readLength, rawCrops)
        if not okLen or not isFiniteNumber(len) or len <= 0 then return end
        local list, seenCrops = {}, {}
        local limit = math.min(math.floor(len), 64)
        for i = 1, limit do
            pcall(function()
                local cid = extractRowKeyName(rawCrops[i])
                if cid and not seenCrops[cid] then
                    seenCrops[cid] = true
                    local itemId = resolveFarmCropItem(context, cid) or cid
                    local label = (type(context) == "table" and M.itemLabel(context, itemId)) or itemId
                    list[#list + 1] = {
                        cropId = cid,
                        itemId = itemId,
                        label = (type(label) == "string" and label ~= "") and label or itemId,
                    }
                end
            end)
        end
        if #list > 0 then
            isSelectableCrop = true
            availableCrops = list
        end
    end)
    local farm = {
        id = id, instanceGuid = instGuid, camp = camp.id, campGuid = camp.guid, kind = "farm",
        productItem = productItem, cropDataId = cropDataId, cropState = stateVal,
        isWorkable = (stateVal ~= 1 and productItem ~= nil),
        model = (isSelectableCrop and not omitModel) and model or nil,
    }
    if isSelectableCrop then
        farm.isSelectableCrop = true
        farm.availableCrops = availableCrops
    end
    readStationRuntime(model, parent, farm)
    farm.workSuitability = validSuitability(farm.workSuitability) or farmStateSuitability[stateVal]
    snapshot.gatherers[#snapshot.gatherers + 1] = farm
end

-- Reads registered plantations / crop plots (PalMapObjectFarmBlockV2Model, including FarmBlockRecipeModel).
-- Verified in CXXHeaderDump/Pal.hpp:27139-27190 & Pal_enums.hpp:1740 (1=NoSelect, 2=Watered, 3=Growup, 4=Harvestable, 5=Seeding).
local function readFarms(context, camps, snapshot, omitModel)
    local seen = seenIdsFrom(snapshot.gatherers)
    if scanRegisteredModels("PalMapObjectFarmBlockV2Model", context, camps, snapshot, seen, scanOneFarm, context, omitModel) then
        table.sort(snapshot.gatherers, cmpById)
    end
end

local function scanOneRanchAssignItem(items, i, producedItems, producedList)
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
end

local function scanRanchAssignItems(model, producedItems, producedList)
    if not model.GetWorkeeModule then return end
    local workee = model:GetWorkeeModule()
    if not M.valid(workee) then return end
    local work = workee:GetWork()
    if not M.valid(work) then return end
    local repArr = work.AssignRepInfoArray
    local items = repArr and repArr.Items
    if not items then return end
    for i = 1, math.min(#items, 16) do
        pcall(scanOneRanchAssignItem, items, i, producedItems, producedList)
    end
end

local function scanOneRanch(model, parent, camp, id, snapshot)
    local producedItems, producedList = {}, {}
    local ranch = {
        id = id, camp = camp.id, campGuid = camp.guid, kind = "ranch",
        producedItems = producedItems, producedList = producedList, model = nil,
    }
    readStationRuntime(model, parent, ranch)
    ranch.workSuitability = validSuitability(ranch.workSuitability) or 13 -- EPalWorkSuitability::MonsterFarm
    pcall(scanRanchAssignItems, model, producedItems, producedList)
    table.sort(producedList)
    snapshot.ranches[#snapshot.ranches + 1] = ranch
end

-- Reads registered ranches (PalMapObjectMonsterFarmModel) and active assigned Pal drop items.
-- Verified in CXXHeaderDump/Pal.hpp:28439, 38732-38740, 7977-7982.
local function readRanches(context, camps, snapshot)
    scanRegisteredModels("PalMapObjectMonsterFarmModel", context, camps, snapshot, {}, scanOneRanch)
    table.sort(snapshot.ranches, cmpById)
end

local function scanOneGenerator(model, parent, camp, id, snapshot, omitModel)
    local rawStored = model.GetStoredEnergyAmount and model:GetStoredEnergyAmount() or nil
    if type(rawStored) ~= "number" then rawStored = model.StoredEnergyAmount end
    local storedEnergy = isFiniteNumber(rawStored) and math.max(0, rawStored) or nil

    local rawMax = model.GetMaxEnergyStorage and model:GetMaxEnergyStorage() or nil
    if type(rawMax) ~= "number" then rawMax = model.MaxEnergyStorage end
    local maxEnergy = isFiniteNumber(rawMax) and math.max(0, rawMax) or nil

    local energyRatio = (isFiniteNumber(storedEnergy) and isFiniteNumber(maxEnergy) and maxEnergy > 0)
        and math.max(0, math.min(1, storedEnergy / maxEnergy)) or nil
    local generator = {
        id = id, camp = camp.id, campGuid = camp.guid, kind = "generator",
        storedEnergy = storedEnergy, maxEnergy = maxEnergy, energyRatio = energyRatio,
        workSuitability = 4, assignedWorkers = 0, maxWorkers = 0,
        model = (not omitModel) and model or nil,
    }
    readStationRuntime(model, parent, generator)
    generator.workSuitability = 4
    generator.assignedWorkers = generator.assignedWorkers or 0
    generator.maxWorkers = generator.maxWorkers or 0
    snapshot.generators[#snapshot.generators + 1] = generator
end

-- Reads registered Power Generators (PalMapObjectGenerateEnergyModel).
-- Verified in CXXHeaderDump/Pal.hpp:27414-27440 (GetStoredEnergyAmount, GetMaxEnergyStorage,
-- StoredEnergyAmount, MaxEnergyStorage).
local function readGenerators(context, camps, snapshot, omitModel)
    snapshot.generators = snapshot.generators or {}
    local seen = seenIdsFrom(snapshot.generators)
    scanRegisteredModels("PalMapObjectGenerateEnergyModel", context, camps, snapshot, seen, scanOneGenerator, omitModel)
    table.sort(snapshot.generators, cmpById)
end

-- Lightweight expedition station scan (PalMapObjectCharacterTeamMissionModel).
-- Avoids calling GetSelectableMissionInfos(out) on every refresh to prevent UE4SS TArray<UStruct> GC churn & lag.
-- Detailed UIModel + missions list are resolved lazily only when actually dispatching an expedition.
local function readExpeditions(context, camps, snapshot, omitModel)
    local okList, models = pcall(callFindAllOf, "PalMapObjectCharacterTeamMissionModel")
    if not okList or type(models) ~= "table" then return end

    local seen = {}
    for _, model in ipairs(models) do
        local okReg, camp, id, _, registered = pcall(registeredCamp, context, model, camps)
        if okReg and camp and id and not seen[id] then
            seen[id] = true
            model = registered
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
                                -- Palworld 1.1 replaced TribeId with FName CharacterID (Pal.hpp:5139).
                                local okChar, charIdRaw = pcall(function() return info.CharacterID end)
                                local charId = okChar and charIdRaw ~= nil and M.name(charIdRaw) or nil
                                if not charId then
                                    local okTribe, tribeId = pcall(function() return info.TribeId end)
                                    if okTribe and tribeId ~= nil then
                                        if palUtil == nil then
                                            local okU, u = pcall(findScript, "/Script/Pal.Default__PalUtility")
                                            palUtil = (okU and M.valid(u)) and u or false
                                        end
                                        if palUtil and palUtil.GetCharacterIDFromTribeID then
                                            charId = M.name(palUtil:GetCharacterIDFromTribeID(tribeId))
                                        end
                                    end
                                end
                                if charId then
                                    local label = M.palLabel(context, charId)
                                    if type(label) == "string" and label ~= "" then
                                        assignedPals[#assignedPals + 1] = label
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
    table.sort(snapshot.expeditions, cmpById)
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

    local now = os.time()
    local cacheKey = tostring(context and context.world or "") .. ":" .. tostring(expedition.id)
    local cached = expeditionMissionsCache.byCamp[cacheKey]
    if cached and (now - (cached.at or 0)) < expeditionMissionsTtlSec then
        expedition.missions = cached.missions
        return
    end
    if not expedition.uiModel then return end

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
        catalogMs = 0, availMs = 0, gatherersMs = 0, expeditionsMs = 0, buildSitesMs = 0,
    }
    local snapshot = {
        camps = {}, campById = {}, stock = {}, storage = {}, stations = {}, stationIds = {},
        gatherers = {}, ranches = {}, generators = {}, expeditions = {}, buildSites = {}, recipes = {}, chests = 0,
        skippedStations = 0, scanTruncated = {}, unavailableCamps = {}, unavailableDevices = {},
        queued = {}, buffered = {}, inTransit = {}, awaiting = {}, unknownPending = {}, manualReview = {},
        timings = timings,
    }
    return snapshot, timings
end

local function rawReadCampMapCoords(model, camp)
    local tf = (model.GetTransform and model:GetTransform()) or model.Transform
    local loc = tf and (tf.Translation or tf.Location)
    if loc and type(loc.X) == "number" and type(loc.Y) == "number"
        and not (loc.X == 0 and loc.Y == 0 and (loc.Z or 0) == 0) then
        camp.mapX, camp.mapY = M.worldToMapCoords(loc.X, loc.Y)
    end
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
        if not id then
            snapshot.incomplete = true
        elseif not found or not M.valid(model) or not model:IsAvailable() then
            snapshot.incomplete = true
            snapshot.unavailableCamps[id] = "camp_unavailable"
        elseif M.guid(model:GetGroupIdBelongTo()) ~= context.guild then
            snapshot.incomplete = true
            snapshot.unavailableCamps[id] = "camp_guild_mismatch"
        elseif not camps[id] then
            local named, name = pcall(callGetBaseCampName, model)
            local camp = { id = id, guid = copyGuid(guid), name = named and name ~= "" and name or id, stationCount = 0, chestCount = 0,
                stock = {}, containers = {}, storageIds = {} }
            pcall(rawReadCampMapCoords, model, camp)
            camps[id] = camp
            snapshot.camps[#snapshot.camps + 1] = camp
        end
    end
    table.sort(snapshot.camps, cmpById)
end

local function finalizeCampStorage(snapshot)
    for _, camp in ipairs(snapshot.camps) do
        table.sort(camp.storageIds)
        camp.chestCount = #camp.storageIds
        camp.storageKey = table.concat(camp.storageIds, ",")
        camp.storageIds = nil
    end
end

-- Unified snapshot stepper running 100% on the main lua_State* without child Lua states.
-- syncMode = true  -> M.snapshot (keeps container/model refs, fails closed on bad storage/duplicate camp).
-- syncMode = false -> M.createPreviewStepper (omits container/model refs, sets snapshot.incomplete on transient faults).
local function createSnapshotStepper(context, syncMode, opts)
    local initContext = context
    local omitModel = not syncMode
    local storageOnly = type(opts) == "table" and opts.storageOnly == true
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
        initContext, access, technology = nil, nil, nil
        chestList, stationList, stWork = nil, nil, nil
        catNames, catMap, availKeys, availMap = nil, nil, nil, nil
    end

    local stepper = {}

    function stepper:cancel()
        clearState()
        phase = "cancelled"
    end

    local function stepImpl(liveContext, budgetSec)
        if phase == "done" then return true, snapshot end
        if phase == "cancelled" then return true, nil end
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
                local count = scanCount(snapshot, chestList, "PalMapObjectItemChestModel", true)
                local playerUid = resolvePlayerUidForFGuid(liveContext)
                while chestIdx <= count do
                    local chest = chestList[chestIdx]
                    chestIdx = chestIdx + 1
                    rawChests = rawChests + 1
                    local camp, chestId, _, registered, pendingCamp = registeredCamp(liveContext, chest, camps, true)
                    if pendingCamp then
                        pendingCamp.storageError = "storage_registration_unavailable"
                        snapshot.incomplete = true
                    end
                    if camp then
                        chest = registered
                        campChests = campChests + 1
                        local serverOnly = opts and opts.serverOnly == true
                        local owner = not serverOnly and liveContext.playerId or nil
                        if (not opts or not opts.buildChestHomes or opts.buildChestHomes[chestId] == camp.id)
                            and M.canAccessChest(chest, owner, playerUid) then
                            local module = chest:GetItemContainerModule()
                            local container = M.valid(module) and module:GetContainer()
                            -- Shared aliases must go through readGuildStorage's permission check.
                            if not M.valid(container) then
                                camp.storageError = "storage_container_unavailable"
                                snapshot.incomplete = true
                            elseif container.bIsGuildChestContainer == false
                                or (not serverOnly and container.bIsGuildChestContainer ~= true) then
                                local key = containerKey(container)
                                local storage = key and snapshot.storage[key]
                                if not key then
                                    camp.storageError = "storage_identity_unavailable"
                                    snapshot.incomplete = true
                                elseif not storage then
                                    local okChest, chestStock, size, nonEmpty
                                    if syncMode then
                                        chestStock, size, nonEmpty = readContainerStock(container)
                                        okChest = true
                                    else
                                        okChest, chestStock, size, nonEmpty = pcall(readContainerStock, container)
                                    end
                                    if okChest then
                                        totalSlots = totalSlots + size
                                        nonEmptySlots = nonEmptySlots + nonEmpty
                                        storage = { camp = camp.id, stock = chestStock, chestId = chestId }
                                        snapshot.storage[key] = storage
                                        camp.storageIds[#camp.storageIds + 1] = key
                                        for item, amount in pairs(chestStock) do
                                            addStock(camp.stock, item, amount)
                                            addStock(snapshot.stock, item, amount)
                                        end
                                        if syncMode then
                                            camp.containers[#camp.containers + 1] = container
                                        end
                                        snapshot.chests = snapshot.chests + 1
                                    else
                                        camp.storageError = "storage_contents_unreadable"
                                        snapshot.incomplete = true
                                    end
                                elseif storage.camp ~= camp.id then
                                    if syncMode then error("同一个仓库属于多个据点") end
                                    camp.storageError = "storage_camp_conflict"
                                    camps[storage.camp].storageError = "storage_camp_conflict"
                                    snapshot.incomplete = true
                                end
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
                if storageOnly then
                    clearState()
                    phase = "done"
                    return true, snapshot
                end
                phase = "stations_find"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "stations_find" then
                access, technology = getRecipeAccessAndTech(liveContext)
                eligMap, stationRecMap = ensureRecipeEligibilityCache(liveContext)
                local t0 = os.clock()
                stationList = FindAllOf("PalMapObjectConvertItemModel") or {}
                timings.stationsFindMs = math.max(0, (os.clock() - t0) * 1000)
                stationIdx, facilities, craftable, missingRecipes, stWork = 1, {}, {}, {}, nil
                phase = "stations_scan"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "stations_scan" then
                local t0 = os.clock()
                if not M.valid(access) then access = getRecipeAccess(liveContext) end
                if not M.valid(technology) then
                    technology = liveContext.playerState:GetTechnologyData()
                    if not M.valid(technology) then error("科技列表还未就绪") end
                end
                local stCount = scanCount(snapshot, stationList, "PalMapObjectConvertItemModel", true)
                while stWork ~= nil or stationIdx <= stCount do
                    if stWork == nil then
                        local model = stationList[stationIdx]
                        stationIdx = stationIdx + 1
                        local okReg, camp, id, parent, _, pendingCamp = pcall(registeredCamp, liveContext, model, camps)
                        if not okReg then
                            noteUnavailableDevice(snapshot, nil, nil, "station_registration_unreadable")
                        elseif pendingCamp then
                            noteUnavailableDevice(snapshot, pendingCamp, id, "station_registration_unavailable")
                        elseif camp and id and not snapshot.stationIds[id] then
                            local station = { id = id, camp = camp.id, recipes = {}, model = syncMode and model or nil }
                            local cachedIds = stationRecMap and stationRecMap[id] or nil
                            if cachedIds then
                                stWork = {
                                    model = model, camp = camp, id = id, parent = parent,
                                    station = station, cachedIds = cachedIds, recipeIdx = 1, yielded = false,
                                }
                            else
                                local okRecIds, copiedIds, unlockedList, truncated = pcall(rawCopyStationRecipeIds, model, stationRecMap ~= nil)
                                if okRecIds then
                                    if truncated then
                                        snapshot.scanTruncated[id] = truncated
                                        snapshot.incomplete = true
                                        unlockedList = nil
                                    end
                                    stWork = {
                                        model = model, camp = camp, id = id, parent = parent,
                                        station = station, cachedIds = nil, ids = copiedIds,
                                        unlockedList = unlockedList, recipeIdx = 1, yielded = false,
                                    }
                                else
                                    noteUnavailableDevice(snapshot, camp, id, "station_recipes_unreadable")
                                end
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
                                if storeRecipe(rid) ~= nil then stWork.station.recipes[rid] = true end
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
                                noteUnavailableDevice(snapshot, stWork.camp, stWork.id, "station_registration_changed")
                                stationValid = false
                            else
                                liveParent = reParent
                            end
                        end
                        if stationValid then
                            local okFin, registered = pcall(finalizeStation, stWork.model, liveParent, stWork.station, stWork.camp,
                                snapshot, facilities, stationRecMap, stWork.unlockedList, storeRecipe)
                            if not okFin or not registered then
                                noteUnavailableDevice(snapshot, stWork.camp, stWork.id, "station_state_unreadable")
                            end
                        end
                        stWork = nil
                    end
                    if (stWork ~= nil or stationIdx <= stCount) and (os.clock() - sliceStart) >= budgetSec then
                        timings.stationsScanMs = timings.stationsScanMs + math.max(0, (os.clock() - t0) * 1000)
                        return false, nil
                    end
                end
                table.sort(snapshot.stations, cmpById)
                stationList = nil
                timings.stationsScanMs = timings.stationsScanMs + math.max(0, (os.clock() - t0) * 1000)
                phase = "catalog_init"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "catalog_init" then
                local t0 = os.clock()
                if not M.valid(access) then access = getRecipeAccess(liveContext) end
                local now = os.time()
                if (recipeCatalogRetryAt and now < recipeCatalogRetryAt)
                    or (recipeCatalogByOutput and not recipeCatalogRetryAt)
                    or not access.GetRowNames then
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
                        catNames, catRetry = {}, false
                        for i = 1, cappedCount do
                            local okId, id = pcall(readRecipeRowAt, names, i)
                            if not okId then catRetry = true end
                            catNames[i] = id or false
                        end
                        catIdx, catMap = 1, {}
                        timings.catalogMs = timings.catalogMs + math.max(0, (os.clock() - t0) * 1000)
                        phase = "catalog_scan"
                    end
                end
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "catalog_scan" then
                local t0 = os.clock()
                if not M.valid(access) then access = getRecipeAccess(liveContext) end
                local count, processed = #catNames, 0
                while catIdx <= count do
                    local id = catNames[catIdx]
                    catIdx = catIdx + 1
                    processed = processed + 1
                    if id then
                        local okRow, rec, rowErr = pcall(readRecipeWith, access, missingRecipes, id)
                        if not okRow or rowErr then
                            catRetry = true
                        elseif rec then
                            local bucket = catMap[rec.output]
                            if not bucket then bucket = {}; catMap[rec.output] = bucket end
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
                catNames, catMap = nil, nil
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
                    availIdx, availMap = 1, {}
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
                local count, processed = #availKeys, 0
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
                -- Keep recipe discovery available while the catalog is unavailable or syncing.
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
                availKeys, availMap = nil, nil
                timings.availMs = timings.availMs + math.max(0, (os.clock() - t0) * 1000)
                phase = "gatherers"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "gatherers" then
                local t0 = os.clock()
                readGatherers(liveContext, camps, snapshot, omitModel)
                readFarms(liveContext, camps, snapshot, omitModel)
                readRanches(liveContext, camps, snapshot)
                readGenerators(liveContext, camps, snapshot, omitModel)
                timings.gatherersMs = math.max(0, (os.clock() - t0) * 1000)
                phase = "expeditions"
                if (os.clock() - sliceStart) >= budgetSec then return false, nil end

            elseif phase == "expeditions" then
                local t0 = os.clock()
                readExpeditions(liveContext, camps, snapshot, omitModel)
                snapshot.guildStorage = readGuildStorage(liveContext, snapshot.storage)
                timings.expeditionsMs = math.max(0, (os.clock() - t0) * 1000)
                local tBuild = os.clock()
                snapshot.buildSites = {}
                if next(camps) ~= nil then
                    local buildMod = getBuildModule()
                    if buildMod and type(buildMod.readBuildSites) == "function" then
                        pcall(buildMod.readBuildSites, liveContext, camps, snapshot)
                    end
                end
                if type(snapshot.buildSites) ~= "table" then snapshot.buildSites = {} end
                timings.buildSitesMs = math.max(0, (os.clock() - tBuild) * 1000)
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

function M.snapshot(context, opts)
    local stepper = createSnapshotStepper(context, true, opts)
    local _, snapshot = stepper:step(context, math.huge)
    return snapshot
end

function M.createPreviewStepper(context)
    return createSnapshotStepper(context, false)
end

local function rawQueryItemName(pc, id)
    local output = {}
    local utility = findScript("/Script/Pal.Default__PalUIUtility")
    utility:GetItemName(pc, FName(id), output)
    local value = output.outName or output.OutName
    if value then return toText(value) end
end

function M.itemLabel(context, id)
    if type(id) ~= "string" and type(id) ~= "number" then return "" end
    id = tostring(id)
    if id == "" then return "" end
    local ok, label = pcall(rawQueryItemName, context.pc, id)
    local clean = ok and sanitizeLabelText(label) or nil
    return clean or id
end

local function cachedUiLabel(cache, id, context, queryFn)
    if type(id) ~= "string" and type(id) ~= "number" then return "" end
    id = tostring(id)
    if id == "" then return "" end
    local cached = cacheGet(cache, id)
    if cached ~= nil then return cached end
    local worldCtx = context and context.pc
    if not M.valid(worldCtx) then return id end
    local okUi, uiUtil = pcall(findScript, "/Script/Pal.Default__PalUIUtility")
    if not okUi then uiUtil = nil end
    local resolved = queryFn(worldCtx, uiUtil, id)
    if resolved then
        cacheSet(cache, id, resolved)
        return resolved
    end
    if M.valid(uiUtil) then cacheSet(cache, id, id) end
    return id
end

local function rawUiLabelCall(uiUtil, method, worldCtx, id, f1, f2)
    local out = {}
    local ret = uiUtil[method](uiUtil, worldCtx, FName(id), out)
    return toText(out[f1] or out[f2] or ret)
end

local function querySimpleUiLabel(worldCtx, uiUtil, id, method, f1, f2)
    if not M.valid(uiUtil) or not uiUtil[method] then return nil end
    local ok, val = pcall(rawUiLabelCall, uiUtil, method, worldCtx, id, f1, f2)
    local clean = ok and sanitizeLabelText(val) or nil
    return (clean and clean ~= id) and clean or nil
end

local function rawQueryDisplayNickName(uiUtil, worldCtx, id)
    local out = {}
    local ret = uiUtil:GetDisplayNickName(worldCtx, FName(id), FName("None"), out)
    return toText(out.OutNickName or out.outNickName or ret)
end

local function rawQueryDbCharacterName(worldCtx, cleanId)
    local palUtil = findScript("/Script/Pal.Default__PalUtility")
    if not M.valid(palUtil) or not palUtil.GetDatabaseCharacterParameter then return nil end
    local db = palUtil:GetDatabaseCharacterParameter(worldCtx)
    if not M.valid(db) or not db.GetLocalizedCharacterName then return nil end
    local out = {}
    local ret = db:GetLocalizedCharacterName(FName(cleanId), out)
    return toText(out.OutText or out.outText or ret)
end

local function acceptLocalizedPalText(s, rawId, characterId, cleanId)
    local clean = sanitizeLabelText(s)
    if not clean then return nil end
    if rawId ~= cleanId then
        return clean ~= rawId and clean or nil
    end
    return (clean ~= rawId and clean ~= characterId and clean ~= cleanId) and clean or nil
end

local function queryPalLabel(worldCtx, uiUtil, characterId)
    local upperStripped = util.stripSpeciesPrefix(characterId:upper())
    local cleanId = (#upperStripped < #characterId) and characterId:sub(#characterId - #upperStripped + 1) or characterId
    if cleanId == "" then cleanId = characterId end

    local resolved = nil
    if M.valid(uiUtil) and uiUtil.GetDisplayNickName then
        local ok, val = pcall(rawQueryDisplayNickName, uiUtil, worldCtx, characterId)
        if ok then resolved = acceptLocalizedPalText(val, characterId, characterId, cleanId) end
        if not resolved and cleanId ~= characterId then
            local ok2, val2 = pcall(rawQueryDisplayNickName, uiUtil, worldCtx, cleanId)
            if ok2 then resolved = acceptLocalizedPalText(val2, cleanId, characterId, cleanId) end
        end
    end
    if not resolved then
        local okDb, val = pcall(rawQueryDbCharacterName, worldCtx, cleanId)
        if okDb then resolved = acceptLocalizedPalText(val, cleanId, characterId, cleanId) end
    end
    return resolved
end

local function queryStationLabel(worldCtx, uiUtil, masterId)
    return querySimpleUiLabel(worldCtx, uiUtil, masterId, "GetMapObjectName", "outName", "OutName")
end

local function queryMissionLabel(worldCtx, uiUtil, missionId)
    return querySimpleUiLabel(worldCtx, uiUtil, missionId, "GetTeamMissionName", "OutMissionName", "outMissionName")
end

-- Safe Pal species / station / mission display name localization (all calls guarded by pcall).
-- Verified signatures in CXXHeaderDump/Pal.hpp:37454, 38211, 20375, 37439, 37414.
function M.palLabel(context, characterId)
    return cachedUiLabel(palLabelCache, characterId, context, queryPalLabel)
end

function M.stationLabel(context, masterId)
    return cachedUiLabel(stationLabelCache, masterId, context, queryStationLabel)
end

function M.missionLabel(context, missionId)
    return cachedUiLabel(missionLabelCache, missionId, context, queryMissionLabel)
end

function M.invalidateRecipeEligibility()
    recipeEligibilityCache = { at = 0, byPlayer = nil, map = {}, availSig = nil, availCatalog = nil, availMap = nil }
    stationRecipesCache = { at = 0, byPlayer = nil, byStation = {} }
    if recipeCatalogByOutput == nil or recipeCatalogRetryAt ~= nil then
        recipeCatalogRetryAt = 0
    end
end

function M.isHostAuthority(context)
    if type(context) ~= "table" or not M.valid(context.pc) then return false end
    local ok, authority = pcall(function()
        return context.pc.HasAuthority and context.pc:HasAuthority()
    end)
    return ok and authority == true
end

local function hasRemoteAuthority(context)
    return M.isHostAuthority(context)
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
            [5] = { "能源不足", "energy" }, [6] = { "设备未开启生产预留", "recipe" },
            [7] = { "生产预留数量无效", "recipe" }, [8] = { "生产模式无效", "recipe" } }
        local reason = reasons[result]
        local detail = ("canStart=%s batches=%s"):format(tostring(result), tostring(actualBatches))
        if reason then return nil, reason[1], reason[2], nil, detail end
        return nil, "原版生产校验返回 " .. tostring(result), "unknown", nil, detail
    end
    return view, nil, nil, actualBatches, nil
end

-- Client requests are explicit single actions. Re-read the actual local player
-- before dispatch rather than treating a selection in the panel as authority.
local function currentGuest(context, snap)
    if type(context) ~= "table" or context.serverGuest ~= true or not context.currentCamp
        or not context.guild or not context.playerId or type(snap) ~= "table"
        or not snap.campById or not snap.campById[context.currentCamp] then return end
    local live = M.player(true)
    if live and live.serverGuest == true and live.pc:IsLocalController() == true and live.pc:HasAuthority() == false
        and live.currentCamp == context.currentCamp and live.guild == context.guild
        and live.playerId == context.playerId and live.world == context.world then return live end
end

-- Pal 1.1 Pal.hpp:27801,27805,27812,27850,27858-59. The dispatching player is
-- replicated separately from the queue. A missing UID cannot confirm a request.
local function readGuestOrder(station)
    local model = station.model
    if not M.valid(model) or model.bDisposed or not station.id or not station.camp
        or M.guid(model:GetInstanceId()) ~= station.id
        or M.guid(model:GetBaseCampIdBelongTo()) ~= station.camp then return end
    local revision = model.OrderRevision
    if revision == nil then revision = model:GetOrderRevision() end
    local remaining = model:GetRemainCreateNum()
    if not isFiniteNumber(revision) or not util.parseStrictInt(revision, 0, 2147483647)
        or not isFiniteNumber(remaining) or not util.parseStrictInt(remaining, 0, 2147483647) then return end
    return revision, M.guid(model.CurrentRecipeRequestPlayerUId), M.name(model:GetCurrentRecipeId()),
        remaining, util.parseStrictInt(model.RequestedProductNum, 0, 2147483647)
end

function M.guestOrderState(station)
    local ok, revision, uid, recipe, remaining, requested = pcall(readGuestOrder, station)
    if ok then return revision, uid, recipe, remaining, requested end
end

function M.requestGuestOrder(context, snap, station, recipe, batches, beforeRequest)
    local live = currentGuest(context, snap)
    if not live or type(beforeRequest) ~= "function" or not isFiniteNumber(batches)
        or not util.parseStrictInt(batches, 1, 1000000) then return nil, "请在当前公会据点核对生产数量" end
    if type(station) ~= "table" or station.camp ~= live.currentCamp or not station.idle
        or not snap.stationIds or snap.stationIds[station.id] ~= station
        or type(recipe) ~= "table" or not snap.recipes or snap.recipes[recipe.id] ~= recipe
        or not station.recipes or not station.recipes[recipe.id] then return nil, "当前据点没有可用的已解锁工位" end
    local camp, id, _, factory = registeredCamp(live, station.model, snap.campById, true)
    if not camp or camp.id ~= station.camp or id ~= station.id
        or M.guid(factory:GetModelInstanceId()) ~= M.guid(station.model:GetModelInstanceId()) then
        return nil, "工位已变动，请刷新"
    end
    local target = { id = id, camp = camp.id, model = factory }
    local revision, _, active, remaining = M.guestOrderState(target)
    local slot = factory:GetProductSlot()
    if not revision or active or remaining ~= 0 or not M.valid(slot) or slot.StackCount ~= 0
        or readOptionalNumberPropOrGetter(factory, "PendingProductNum", "GetPendingProductNum") ~= 0
        or readOptionalNumberPropOrGetter(factory, "ProductionState", "GetProductionState") ~= 0 then
        return nil, "工位在生产、已有预留或尚未同步"
    end
    local view, reason, code, actual = prepareOrder(live, factory, recipe, batches)
    if not view then return nil, reason, code end
    -- Preserve native transport preferences and never convert a manual order
    -- into a reservation. Pal.hpp:37305,37311 and Pal_enums.hpp:1435.
    if view.SelectedProductionMode ~= 0 or M.guestOrderState(target) ~= revision then
        return nil, "工位状态已变动，请刷新"
    end
    if beforeRequest(actual, { revision = revision }) == false then return nil, "任务未保存" end
    view:StartProduction()
    return true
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
-- A failed rollback taints this world's player context, even before submission.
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
    if not savedTbl or not verifyInsideBaseCampGuid(comp, savedTbl) then
        return nil, false, true
    end
    if guidsEqual(savedTbl, targetTbl) then
        return nil, true, true
    end
    local function restore()
        local ok, restored = pcall(writeInsideBaseCampGuid, comp, savedTbl)
        return ok and restored
    end
    local okWrite, wrote = pcall(writeInsideBaseCampGuid, comp, targetTbl)
    if not okWrite or not wrote then
        return nil, false, true, not restore()
    end
    return restore, true, true
end

function M.startOrder(context, station, recipe, batches, beforeRequest, options)
    if context.serverGuest then return nil, "联机生产请使用手动请求" end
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
    local livePending = readOptionalNumberPropOrGetter(factory, "PendingProductNum", "GetPendingProductNum")
    local liveProdState = readOptionalNumberPropOrGetter(factory, "ProductionState", "GetProductionState")
    if M.name(factory:GetCurrentRecipeId()) or factory:GetRemainCreateNum() ~= 0
        or (M.valid(output) and output.StackCount ~= 0)
        or (livePending ~= nil and livePending > 0)
        or (liveProdState ~= nil and liveProdState ~= 0) then return nil, "设备已接单", "queue" end

    local restoreScope, scoped, hasComp, rollbackFailed
    if remote then
        restoreScope, scoped, hasComp, rollbackFailed = acquireTargetBaseCampScope(context, targetCampGuidRaw)
        if rollbackFailed then return nil, "无法恢复玩家据点上下文，请重新进入世界", "context_restore" end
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
        if options and options.managedPickup then
            -- When vanilla can empty a fast line between snapshots, physical
            -- attribution is lost. Only our orders request the output to stay
            -- in the machine for one recorded, two-sided pickup.
            local okFlag, transport = pcall(readViewCanTransportOut, view)
            if not okFlag or transport ~= false then
                local setOk = pcall(function() view:UpdateProductSetting_TransportToStorage(false) end)
                local verifyOk, verifiedFlag = pcall(readViewCanTransportOut, view)
                if not setOk or not verifyOk or verifiedFlag ~= false then
                    return nil, "无法确认成品留在设备内，未发出订单", "delivery"
                end
            end
            beforeRequest(actualBatches or batches)
        else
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
        end
        view:StartProduction()
        return M.name(factory:GetCurrentRecipeId()) == recipe.id and factory:GetRemainCreateNum() > 0,
            "已提交原版订单，等待设备确认"
    end

    local okRun, r1, r2, r3, r4 = pcall(runOrder)
    if restoreScope and not restoreScope() then
        return nil, "无法恢复玩家据点上下文，请重新进入世界", "context_restore", not okRun and tostring(r1) or nil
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

local function guestChest(context, snapshot, id, campId)
    local entry = snapshot.storage and snapshot.storage[id]
    if not entry or entry.camp ~= campId then return false end
    local guid = hexToGuid(entry.chestId)
    local chest = guid and context.mapManager:FindConcreteModel(guid)
    if not M.valid(chest) or chest.bDisposed or M.guid(chest:GetInstanceId()) ~= entry.chestId
        or M.guid(chest:GetBaseCampIdBelongTo()) ~= campId
        or not M.canAccessChest(chest, context.playerId, context.pc:GetPlayerUId()) then return false end
    local module = chest:GetItemContainerModule()
    local container = M.valid(module) and module:GetContainer()
    return M.valid(container) and container.bIsGuildChestContainer == false and containerKey(container) == id
end

local function move(context, snapshot, request, beforeRequest, options, guest)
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
                        local ticket, destId, slotId, fromId = guidLibrary:NewGuid(), into:GetId(), slot:GetSlotId(), from:GetId()
                        local sourceGuid = M.guid(fromId and fromId.ID)
                        local evidence = {
                            source = M.guid(slotId and slotId.ContainerId and slotId.ContainerId.ID),
                            destination = M.guid(destId and destId.ID), slot = slotId and slotId.SlotIndex,
                            ticket = M.guid(ticket), beforeSource = beforeSource, beforeDestination = beforeDestination,
                        }
                        if evidence.source ~= sourceGuid or not journal.validMoveEvidence(evidence)
                            or beforeSource < amount then
                            return nil, "调拨仓储未完整同步，未发出移动请求", "access"
                        end
                        if guest and (not guestChest(context, snapshot, sourceGuid, source.id)
                            or not guestChest(context, snapshot, evidence.destination, destination.id)) then
                            return nil, "仓储权限或箱子已变动，请刷新"
                        end
                        local persisted = beforeRequest(amount, evidence)
                        if guest and persisted == false then return nil, "任务未保存" end
                        network:RequestMoveToContainer_ToServer(ticket, destId,
                            { { SlotId = slotId, Num = amount } })
                        -- Network replication is asynchronous. A zero delta now
                        -- is not a rejection or grounds for another RPC.
                        if guest then return true end
                        if not M.valid(from) or not M.valid(into) or M.guid(from:GetId().ID) ~= sourceGuid
                            or M.guid(into:GetId().ID) ~= evidence.destination then
                            error("调拨后原版仓库已失效或变动")
                        end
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

function M.move(context, snapshot, request, beforeRequest, options)
    if context.serverGuest then return nil, "联机调拨请使用手动请求" end
    return move(context, snapshot, request, beforeRequest, options, false)
end

function M.requestGuestMove(context, snap, request, beforeRequest)
    local live = currentGuest(context, snap)
    if not live or type(request) ~= "table" or request.destination ~= live.currentCamp
        or not request.source or request.source == request.destination or snap.incomplete
        or type(beforeRequest) ~= "function" or type(request.item) ~= "string"
        or not request.item:match("^[%w_%-]+$") or not isFiniteNumber(request.amount)
        or not util.parseStrictInt(request.amount, 1, 1000000) then return nil, "请核对调拨数量和当前据点的同步状态" end
    local source = snap.campById[request.source]
    local result = {}
    if not source or source.id ~= request.source or not source.guid or M.guid(source.guid) ~= source.id
        or not live.baseManager:TryGetModel(source.guid, result) or not M.valid(result.OutModel)
        or not result.OutModel:IsAvailable() or M.guid(result.OutModel:GetId()) ~= source.id
        or M.guid(result.OutModel:GetGroupIdBelongTo()) ~= live.guild then return nil, "来源据点不可用或不属于当前公会" end
    return move(live, snap, request, beforeRequest, nil, true)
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
        local hasContainer, firstItem, _, firstSlot, firstAmount, slotsValid = readModelOutputContainer(model, options and options.preferredItem)
        if not hasContainer then
            return nil, "设备无待搬成品", "delivery"
        end
        if not slotsValid then
            return nil, "设备仓库暂未同步", "delivery"
        end
        slot, item, amount = firstSlot, firstItem, firstAmount
        if not slot or not item or amount <= 0 then
            return nil, "设备无待搬成品", "delivery"
        end
    else
        return nil, "该设施不支持直接搬运", "delivery"
    end

    -- Preserve active order baseline isolation: never collect a different station's or gatherer's
    -- output of the same item into a camp while another order for that item is still awaiting receipt.
    -- Check awaitingStations / util.awaitingEntryForStation FIRST so 2nd/3rd concurrent managedPickup
    -- stations in the same camp are recognized as tracked and never falsely blocked.
    local stationAwait = util.awaitingEntryForStation(snapshot, station.id)
    local trackedByStation = false
    if stationAwait ~= nil then
        if type(stationAwait) == "table" then
            trackedByStation = (stationAwait.item == nil or stationAwait.item == item)
                and (stationAwait.camp == nil or stationAwait.camp == station.camp)
        else
            trackedByStation = stationAwait == true or stationAwait == station.id or stationAwait == item
        end
    end
    local campAwait = type(snapshot.awaitingByCamp) == "table"
        and type(snapshot.awaitingByCamp[station.camp]) == "table"
        and snapshot.awaitingByCamp[station.camp][item] or nil
    local campAwaitSt = util.awaitingEntryStationId(campAwait)
    local trackedForStation = trackedByStation
        or (campAwaitSt ~= nil and campAwaitSt == station.id)
        or (snapshot.awaiting and util.awaitingEntryStationId(snapshot.awaiting[item]) == station.id)
    if not trackedForStation and journal.holdsStock(snapshot, item, station.camp) then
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
                local evidence = {
                    source = M.guid(slotId.ContainerId and slotId.ContainerId.ID),
                    destination = M.guid(destId.ID), slot = slotId.SlotIndex,
                    ticket = M.guid(ticket), beforeSource = beforeSource, beforeDestination = beforeDest,
                }
                if not journal.validMoveEvidence(evidence)
                    or (station.outputContainerId and station.outputContainerId ~= evidence.source) then
                    return nil, "设备仓储未完整同步，未发出搬运请求", "access"
                end
                options.onBeforeRpc(item, moveAmount, evidence)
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
            -- A sent RPC can still arrive after a 0/0 read. Never try another chest.
            return false, "原版尚未确认设备成品入箱", "collect_unconfirmed"
        end
    end
    return nil, "原版未允许直接搬运出设备，等待帕鲁搬运", "delivery"
end

function M.collectExpeditionReward(context, snapshot, expedition, beforeRequest, options)
    if type(beforeRequest) ~= "function" or snapshot.incomplete or expedition.state ~= 3
        or not hasRemoteAuthority(context) then
        return nil, "远征领奖条件未满足"
    end
    local remote = context.currentCamp ~= expedition.camp
    if remote and not allowsRemote(options) then return nil, "等待进入远征所据点" end
    local camp = snapshot.campById[expedition.camp]
    if not camp or not camp.containers or #camp.containers == 0 then return nil, "远征所据点无可用仓库" end

    local liveCamp, id, parent, model = registeredCamp(context, expedition.model, snapshot.campById)
    if liveCamp ~= camp or id ~= expedition.id or model.bDisposed or model.State ~= 3
        or M.guid(model:GetInstanceId()) ~= id
        or M.guid(model:GetModelInstanceId()) ~= M.guid(expedition.model:GetModelInstanceId())
        or M.guid(parent.GroupIdBelongTo) ~= context.guild
        or M.guid(model:GetBaseCampIdBelongTo()) ~= expedition.camp then
        return nil, "远征所状态已变动"
    end
    local module = model:GetItemContainerModule()
    local source = M.valid(module) and module:GetContainer()
    if not M.valid(source) then return nil, "远征奖励仓库未同步" end
    local sourceKey = M.guid(source:GetId().ID)
    local slots = source.ItemSlotArray
    if not sourceKey or not slots or #slots == 0 or #slots > 4096 then return nil, "远征奖励仓库未同步" end

    local utility = findScript("/Script/Pal.Default__PalUtility")
    local transmitter = utility and utility:GetNetworkTransmitter(context.pc)
    local network = M.valid(transmitter) and transmitter:GetItem()
    local guidLibrary = findScript("/Script/Engine.Default__KismetGuidLibrary")
    if not M.valid(network) or not guidLibrary or not guidLibrary.NewGuid then
        return nil, "远征领奖接口未就绪"
    end
    for index = 1, #slots do
        local slot = slots[index]
        local item, amount = readSlot(slot)
        if item and not journal.holdsStock(snapshot, item, expedition.camp) then
            for _, candidate in ipairs(rankedContainers(camp.containers, item, remote)) do
                local dest = candidate.container
                local destId = dest:GetId()
                local destKey = M.guid(destId.ID)
                if destKey and destKey ~= sourceKey then
                    local name = FName(item)
                    local slotId = slot:GetSlotId()
                    local ticket = guidLibrary:NewGuid()
                    local beforeSource = source:GetItemStackCount64(name)
                    local beforeDest = dest:GetItemStackCount64(name)
                    if M.guid(slotId.ContainerId.ID) ~= sourceKey or not M.guid(ticket)
                        or not isFiniteNumber(beforeSource) or beforeSource < amount
                        or not isFiniteNumber(beforeDest) or beforeDest < 0 then
                        return nil, "远征奖励数量或仓库未同步"
                    end
                    beforeRequest(item, amount, beforeDest, sourceKey, destKey, {
                        source = sourceKey, destination = destKey, slot = slotId.SlotIndex, ticket = M.guid(ticket),
                        beforeSource = beforeSource, beforeDestination = beforeDest,
                    })
                    network:RequestMoveToContainer_ToServer(ticket, destId, { { SlotId = slotId, Num = amount } })
                    if not M.valid(source) or not M.valid(dest)
                        or M.guid(source:GetId().ID) ~= sourceKey or M.guid(dest:GetId().ID) ~= destKey then
                        error("远征领奖后原版仓库已失效或变动")
                    end
                    local removed = beforeSource - source:GetItemStackCount64(name)
                    local received = dest:GetItemStackCount64(name) - beforeDest
                    if removed == received and received > 0 and received <= amount then
                        return received, item
                    end
                    error("远征领奖后未能核对远征所和仓库的数量")
                end
            end
        end
    end
    return nil, "等待远征奖励可搬运或仓库腾出空间"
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

-- A Ready snapshot can become stale between native mission, team and start calls.
local function requireReadyExpedition(model)
    if not M.valid(model) or model.bDisposed then error("远征所已移除", 0) end
    if model.State ~= 1 then error("远征所未处于待命状态", 0) end
end

local function releaseExpeditionTeam(context, expedition, allowFallback)
    if not context.pc.HasAuthority or not context.pc:HasAuthority() then return false end
    local model, ui = expedition.model, expedition.uiModel
    requireReadyExpedition(model)
    if M.valid(ui) and ui.RequestUnselectAll then
        local released = pcall(function() ui:RequestUnselectAll() end)
        if released or not allowFallback then return released end
    end
    local player = context.playerState
    local pid = player and (player.GetPlayerId and player:GetPlayerId() or player.PlayerId)
    if type(pid) ~= "number" or not model.RequestUnselectAll_ServerInternal then return false end
    requireReadyExpedition(model)
    model:RequestUnselectAll_ServerInternal(pid)
    return true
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
    -- Only legacy callers without a live target field may rely on a UI
    -- selection alone. Both F10 actions require a matching live mission.
    local function matchesTarget()
        local live = expedition.model.TargetMissionId
        if live == nil and not options.requireMissionMatch then return true end
        return M.name(live) == missionId
    end
    local didSelect, teamRefused = false, false
    local ok, started, detail = pcall(function()
        if not context.pc.HasAuthority or not context.pc:HasAuthority() then
            error("仅限单人或房主权威端执行")
        end
        local model = expedition.model
        requireReadyExpedition(model)

        if options.requireMissionMatch or model.TargetMissionId ~= nil then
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
            if not options.requireMissionMatch and model.TargetMissionId == nil and missionId and missionId ~= ""
                and missionId ~= expedition.targetMissionId and um.RequestSelectMission then
                um:RequestSelectMission(FName(missionId))
            end
            if um.RequestSelectAuto then
                requireReadyExpedition(model)
                if not matchesTarget() then return false, "目的地已变化，未编队" end
                didSelect = true
                um:RequestSelectAuto()
            end
            if um.CanStartMission and um:CanStartMission() ~= true then
                teamRefused = true
                return false, "帕鲁终端可用帕鲁或属性战力未满足远征要求"
            end
            if not um.RequestStartMission then return false, "远征所发车接口不可用" end
            requireReadyExpedition(model)
            if not matchesTarget() then return false, "目的地已变化，未发车" end
            um:RequestStartMission()
            if not matchesTarget() then return false, "原版远征目的地已变化，请核对远征所" end
            if model.State == 2 then
                return true, missionId or expedition.targetMissionId
            end
            return false, "远征队条件未满足，未出发"
        end

        local playerId = context.playerState.GetPlayerId and context.playerState:GetPlayerId() or context.playerState.PlayerId
        if type(playerId) ~= "number" then
            error("无法获取玩家网络 ID")
        end
        if not model.RequestStartMission_ServerInternal then
            error("远征所发车接口不可用")
        end
        if model.RequestSelectAuto_ServerInternal then
            requireReadyExpedition(model)
            didSelect = true
            model:RequestSelectAuto_ServerInternal(playerId)
        end
        requireReadyExpedition(model)
        if not matchesTarget() then return false, "目的地已变化，未发车" end
        model:RequestStartMission_ServerInternal(playerId)
        if not matchesTarget() then return false, "原版远征目的地已变化，请核对远征所" end
        if model.State == 2 then
            return true, missionId
        end
        return false, "远征队条件未满足，未出发"
    end)

    -- A failed call can still have changed the native state. Only release a confirmed idle team.
    if didSelect and (not ok or started ~= true) then
        pcall(function()
            if M.valid(expedition.model) and not expedition.model.bDisposed and matchesTarget() then
                releaseExpeditionTeam(context, expedition, true)
            end
        end)
    end

    if not ok then
        return false, tostring(started)
    end
    if started ~= true then
        return false, tostring(detail or "远征队条件未满足，未出发"), teamRefused and "team_refused" or nil
    end
    return true, ("已自动派遣远征：%s"):format(tostring(detail or ""))
end

-- Explicitly release any pre-selected Pals staged on an idle (State == 1) Expedition Station.
function M.unselectExpeditionPals(context, expedition)
    if not context or not M.valid(context.pc) or type(expedition) ~= "table" or not M.valid(expedition.model) then
        return false
    end
    if expedition.state ~= 1 then return false end
    local ok, done = pcall(releaseExpeditionTeam, context, expedition, false)
    return ok and done == true
end

local function resolveConcreteModel(context, entry)
    if type(entry) ~= "table" then return nil end
    local model = entry.model
    if not entry.camp and M.valid(model) and not model.bDisposed then
        return model
    end
    if type(context) ~= "table" or not M.valid(context.mapManager) or not context.mapManager.FindConcreteModel then
        return nil
    end
    local guidArg = entry.instanceGuid or hexToGuid(entry.id)
    if guidArg then
        local ok, found = pcall(function()
            return context.mapManager:FindConcreteModel(guidArg)
        end)
        if ok and M.valid(found) and not found.bDisposed
            and M.guid(found:GetInstanceId()) == entry.id
            and (not entry.camp or M.guid(found:GetBaseCampIdBelongTo()) == entry.camp) then
            return found
        end
    end
    return nil
end

local function readCurrentProductId(model)
    local ok, cur = pcall(function()
        if model.GetCurrentProductId then return M.name(model:GetCurrentProductId()) end
        if model.CurrentProductId then return M.name(model.CurrentProductId) end
        return nil
    end)
    return ok and cur or nil
end

-- Switches the active production mode on a UPalMapObjectMultiProductModel.
-- Verified in CXXHeaderDump/Pal.hpp:28489-28520 (GetCurrentProductId, RequestChangeProductMode).
function M.setMultiProductMode(context, gatherer, productId)
    if not M.isHostAuthority(context) then
        return false, "仅限单人或房主权威端执行"
    end
    if type(gatherer) ~= "table" then
        return false, "采集设施信息无效"
    end
    if type(productId) ~= "string" or productId == "" or productId == "None" or productId == "NAME_None" then
        return false, "产物模式 ID 无效"
    end
    local model = resolveConcreteModel(context, gatherer)
    if not M.valid(model) or model.bDisposed then
        return false, "采集设施实例未就绪或已移除"
    end
    if readCurrentProductId(model) == productId then
        return true, nil, "unchanged"
    end
    if not model.RequestChangeProductMode then
        return false, "设施不支持切换产物模式"
    end
    local okCall, callErr = pcall(function()
        model:RequestChangeProductMode(makeFName(productId))
    end)
    if not okCall then
        return false, "切换产物模式失败：" .. tostring(callErr)
    end
    if readCurrentProductId(model) == productId then
        gatherer.currentProductId = productId
        gatherer.productItem = resolveItemProductItem(context, productId) or productId
        return true, nil, "confirmed"
    end
    return true, nil, "pending"
end

local function readCurrentCropDataId(model)
    local ok, cur = pcall(function()
        if model.GetCurrentCropDataId then return M.name(model:GetCurrentCropDataId()) end
        if model.CurrentCropDataId then return M.name(model.CurrentCropDataId) end
        return nil
    end)
    return ok and cur or nil
end

local function unwrapWeak(obj)
    if obj == nil then return nil end
    local okHasGet, getFn = pcall(function() return obj.Get end)
    if okHasGet and type(getFn) == "function" then
        local okGet, resolved = pcall(getFn, obj)
        if okGet then return resolved end
    end
    return obj
end

local function ownerMatchesModel(owner, model, targetId)
    local resolved = unwrapWeak(owner)
    if not resolved then return false end
    if resolved == model then return true end
    if not M.valid(resolved) then return false end
    if not targetId then return false end
    local okId, rawId = pcall(callGetInstanceId, resolved)
    return okId and M.guid(rawId) == targetId
end

-- Selects and requests a crop change on a UPalMapObjectFarmBlockRecipeModel via UPalUIMapObjectFarmBlockRecipeModel.
-- Verified in CXXHeaderDump/Pal.hpp:27139-27155 & 36633-36642 (OwnerModel, SelectCropDataId, CanRequestSelectCrop, RequestSelectCrop).
function M.setFarmCrop(context, farm, cropDataId)
    if not M.isHostAuthority(context) then
        return false, "仅限单人或房主权威端执行"
    end
    if type(farm) ~= "table" then
        return false, "农田信息无效"
    end
    if type(cropDataId) ~= "string" or cropDataId == "" or cropDataId == "None" or cropDataId == "NAME_None" then
        return false, "作物 ID 无效"
    end
    local model = resolveConcreteModel(context, farm)
    if not M.valid(model) or model.bDisposed then
        return false, "农田实例未就绪或已移除"
    end
    if readCurrentCropDataId(model) == cropDataId then
        return true, nil, "unchanged"
    end

    local okInst, rawInstId = pcall(callGetInstanceId, model)
    local targetId = (okInst and M.guid(rawInstId)) or farm.id

    local ui, alreadyBound = nil, false
    pcall(function()
        local existing = callFindAllOf("PalUIMapObjectFarmBlockRecipeModel")
        if type(existing) ~= "table" then return end
        for i = 1, math.min(#existing, 64) do
            local candidate = existing[i]
            if M.valid(candidate) then
                local okOwn, owner = pcall(function() return candidate.OwnerModel end)
                if okOwn and ownerMatchesModel(owner, model, targetId) then
                    ui = candidate
                    alreadyBound = true
                    return
                end
            end
        end
    end)

    if not M.valid(ui) and StaticConstructObject ~= nil then
        local uiClass = nil
        pcall(function() uiClass = findScript("/Script/Pal.PalUIMapObjectFarmBlockRecipeModel") end)
        if M.valid(uiClass) then
            local okC, created = pcall(StaticConstructObject, uiClass, context.pc)
            if okC and M.valid(created) then
                ui = created
            end
        else
            local okC, created = pcall(StaticConstructObject, "/Script/Pal.PalUIMapObjectFarmBlockRecipeModel", context.pc)
            if okC and M.valid(created) then
                ui = created
            end
        end
    end

    if not M.valid(ui) then
        return false, "农田作物界面模型不可用"
    end

    if not alreadyBound then
        local okBind, bindErr = pcall(function()
            ui.OwnerModel = model
        end)
        if not okBind then
            return false, "原版农田界面模型不支持绑定 OwnerModel：" .. tostring(bindErr)
        end
        local okVerify, boundOwner = pcall(function() return ui.OwnerModel end)
        if not okVerify or not ownerMatchesModel(boundOwner, model, targetId) then
            return false, "无法绑定农田作物界面模型"
        end
    end

    if not ui.SelectCropDataId or not ui.CanRequestSelectCrop or not ui.RequestSelectCrop then
        return false, "农田切换作物接口不可用"
    end

    local okSel, selErr = pcall(function()
        ui:SelectCropDataId(makeFName(cropDataId))
    end)
    if not okSel then
        return false, "选择农田作物失败：" .. tostring(selErr)
    end

    local okCan, canRequest = pcall(function()
        return ui:CanRequestSelectCrop()
    end)
    if not okCan or canRequest ~= true then
        return false, "原版校验拒绝切换该农田作物"
    end

    local okReq, reqErr = pcall(function()
        ui:RequestSelectCrop()
    end)
    if not okReq then
        return false, "提交农田作物变更失败：" .. tostring(reqErr)
    end

    if readCurrentCropDataId(model) == cropDataId then
        farm.cropDataId = cropDataId
        farm.productItem = resolveFarmCropItem(context, cropDataId) or cropDataId
        return true, nil, "confirmed"
    end
    return true, nil, "pending"
end

return M
