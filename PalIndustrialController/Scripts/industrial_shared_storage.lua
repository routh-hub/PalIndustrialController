-- Independent cross-base guild resource sharing for PalIndustrialController.
-- Cross-registers valid guild chests across all guild base camps' UPalBaseCampModuleItemStorage
-- (even newly built camps with 0 chests) so vanilla building, crafting, cooking, and repairs
-- immediately see resources from all guild camps.
--
-- Pure Lua 5.4, 100% GameThread, zero coroutines, zero external mod dependencies.
-- All SDK symbols verified in CXXHeaderDump/Pal.hpp:
--   UPalBaseCampModuleItemStorage::OnAvailableConcreteModel_ServerInternal / OnNotAvailableConcreteModel_ServerInternal (Pal.hpp:17078-17094)
--   UPalBaseCampModuleItemStackInfo::OnAvailableConcreteModel / OnNotAvailableConcreteModel (Pal.hpp:17062-17076)
--   UPalBaseCampFunctionModuleBase::OwnerBaseCampId (Pal.hpp:16882-16887)
--   FPalBaseCampItemContainerInfo::OwnerMapObjectConcreteModelInstanceId, Type (1.1 Pal.hpp:722-729, Pal_enums.hpp:640-645)
--   FPalBaseCampItemStackRepInfo::MapObjectConcreteModelInstanceId (Pal.hpp:735-743)
--   UPalObjectCollector::OnCreateBaseCampModel_ServerInternal / OnRemoveBaseCampModel_ServerInternal (Pal.hpp:30643-30666)
--   UPalUtility::GetPalObjectCollector (Pal.hpp:38078)
--   UPalBuilderComponent::OnEnterBaseCamp (Pal.hpp:18154)
--   UPalUIBuildModel::OnOpenMenu (Pal.hpp:35812)

local game = require("industrial_game")
local util = require("industrial_util")

local M = {}

local MAX_SCAN_LIST = 4096
local MAX_MODULES_PER_CAMP = 256
local DRIFT_INTERVAL_SEC = 60
local UNLINK_RETRY_SEC = 1
local BACKFILL_DELAYS = { 0.25, 1.2 }

local HOOK_PATHS = {
    storageAvailable = "/Script/Pal.PalBaseCampModuleItemStorage:OnAvailableConcreteModel_ServerInternal",
    storageUnavailable = "/Script/Pal.PalBaseCampModuleItemStorage:OnNotAvailableConcreteModel_ServerInternal",
    campCreate = "/Script/Pal.PalObjectCollector:OnCreateBaseCampModel_ServerInternal",
    campRemove = "/Script/Pal.PalObjectCollector:OnRemoveBaseCampModel_ServerInternal",
    enterCamp = "/Script/Pal.PalBuilderComponent:OnEnterBaseCamp",
    openBuildMenu = "/Script/Pal.PalUIBuildModel:OnOpenMenu",
}

local state = {
    enabled = true,
    hooksInstalled = false,
    installedHooks = {},
    hookCount = 0,
    hookResults = {},
    injecting = false,
    dirty = false,
    pendingTimers = {},
    knownStorages = {},
    injected = {},
    injectedStackInfo = {},
    scope = nil,
    unavailableChests = {},
    removingCamps = {},
    cleanupPending = false,
    retryAt = nil,
    camps = 0,
    chests = 0,
    eligibleHomes = {},
    lastSyncAt = nil,
    lastReason = nil,
    lastError = nil,
    lastStackError = nil,
    campErrors = {},
    lastLoggedSig = nil,
    -- Injectable dependencies (for main.lua wiring and offline unit tests)
    getContext = nil,
    isEnabled = nil,
    onDirty = nil,
    log = nil,
    hookFn = nil,
    findAllOf = nil,
    clock = nil,
}

local HOOK_SPECS = {}

local function nowClock()
    if type(state.clock) == "function" then
        local ok, v = pcall(state.clock)
        if ok and util.isFiniteNumber(v) then return v end
    end
    return os.clock()
end

local function logMsg(msg)
    if type(state.log) == "function" then
        pcall(state.log, "[SharedStorage] " .. tostring(msg))
    end
end

local function notifyDirty(reason)
    -- The callback is optional. The module owns its own tick scheduling.
    state.dirty = true
    if type(state.onDirty) == "function" then
        pcall(state.onDirty, reason)
    end
end

local function scheduleBackfill()
    local now = nowClock()
    for i, delay in ipairs(BACKFILL_DELAYS) do
        state.pendingTimers[i] = now + delay
    end
end

local function unwrapParam(param)
    if param == nil then return nil end
    local t = type(param)
    if t == "userdata" or t == "table" then
        local ok, getter = pcall(function() return param.get end)
        if ok and type(getter) == "function" then
            local okVal, val = pcall(getter, param)
            if okVal then return val end
        end
    end
    return param
end

local function safeLen(list)
    if list == nil then return nil end
    local ok, n = pcall(function() return #list end)
    if ok and util.isFiniteNumber(n) and n >= 0 then
        return math.floor(n)
    end
    return nil
end

local function callFindAllOf(context, className)
    local fn = (type(context) == "table" and type(context.findAllOf) == "function" and context.findAllOf)
        or (type(state.findAllOf) == "function" and state.findAllOf)
        or _G.FindAllOf
    if type(fn) ~= "function" then return {} end
    local ok, list = pcall(fn, className)
    if ok and (type(list) == "table" or type(list) == "userdata") then
        return list
    end
    return {}
end

local function hasAuthority(context)
    if type(context) ~= "table" or not game.valid(context.pc) then return false end
    local ok, auth = pcall(function()
        return context.pc.HasAuthority and context.pc:HasAuthority()
    end)
    return ok and auth == true
end

local function effectiveEnabled()
    if type(state.isEnabled) == "function" then
        local ok, flag = pcall(state.isEnabled)
        if ok and type(flag) == "boolean" then
            state.enabled = flag
        end
    end
    return state.enabled == true
end

local function countKeys(t)
    if type(t) ~= "table" then return 0 end
    local n = 0
    for _ in pairs(t) do
        n = n + 1
    end
    return n
end

local function countInjectedLinks()
    local total = 0
    for _, chestMap in pairs(state.injected) do
        for _ in pairs(chestMap) do
            total = total + 1
        end
    end
    return total
end

local function readFullName(obj)
    if not game.valid(obj) then return nil end
    local ok, name = pcall(function()
        return obj.GetFullName and obj:GetFullName() or nil
    end)
    if ok and type(name) == "string" and name ~= "" then return name end
    local okCls, clsName = pcall(function()
        local cls = obj.GetClass and obj:GetClass()
        return cls and cls.GetFullName and cls:GetFullName() or nil
    end)
    if okCls and type(clsName) == "string" and clsName ~= "" then return clsName end
    return nil
end

local function isCallableMember(obj, key)
    if obj == nil then return false end
    local ok, fn = pcall(function() return obj[key] end)
    if not ok or fn == nil then return false end
    local t = type(fn)
    if t == "function" then return true end
    if t == "userdata" then
        local okV, valid = pcall(function() return fn.IsValid and fn:IsValid() end)
        return okV and valid == true
    end
    return false
end

local function isItemStorageModule(mod)
    if not game.valid(mod) then return false end
    local full = readFullName(mod)
    if full and full:find("PalBaseCampModuleItemStorage", 1, true) then
        return true
    end
    -- UE4SS returns truthy InvalidObject userdata for missing UObject members,
    -- so structural fallback must check for a callable UFunction/function and a readable array length.
    local okSig, matched = pcall(function()
        return isCallableMember(mod, "OnAvailableConcreteModel_ServerInternal")
            and safeLen(mod.ContainerInfos) ~= nil
    end)
    return okSig and matched == true
end

local function isItemStackInfoModule(mod)
    if not game.valid(mod) then return false end
    local full = readFullName(mod)
    if full and full:find("PalBaseCampModuleItemStackInfo", 1, true) then
        return true
    end
    local okSig, matched = pcall(function()
        local arr = mod.ItemStackRepInfoArray
        return isCallableMember(mod, "OnAvailableConcreteModel")
            and arr ~= nil
            and safeLen(arr.Items) ~= nil
    end)
    return okSig and matched == true
end

local function readModuleOwnerCampId(mod)
    if not game.valid(mod) then return nil end
    local ok, id = pcall(function()
        return game.guid(mod.OwnerBaseCampId)
    end)
    return ok and id or nil
end

local function makeFName(value)
    if value == nil then return nil end
    local fn = _G.FName
    if fn ~= nil then
        local ok, res = pcall(fn, value)
        if ok and res ~= nil then return res end
    end
    return value
end

local function callOnAvailableStorage(storage, chest)
    storage:OnAvailableConcreteModel_ServerInternal(chest)
end

local function callOnNotAvailableStorage(storage, chest)
    storage:OnNotAvailableConcreteModel_ServerInternal(chest)
end

local function callOnAvailableStackInfo(stackInfo, chest)
    stackInfo:OnAvailableConcreteModel(chest)
end

local function callOnNotAvailableStackInfo(stackInfo, chest)
    stackInfo:OnNotAvailableConcreteModel(chest)
end

local function resolveGuildContext(context)
    if type(context) ~= "table" then return nil, "no_context" end
    if not hasAuthority(context) then return nil, "not_authority" end
    if not game.valid(context.baseManager) or not game.valid(context.mapManager) then
        return nil, "managers_not_ready"
    end
    local guildObj = nil
    local guildId = context.guild
    pcall(function()
        if game.valid(context.playerState) and game.valid(context.playerState.GuildBelongTo) then
            guildObj = context.playerState.GuildBelongTo
        end
    end)
    if not game.valid(guildObj) then
        return nil, "guild_not_ready"
    end
    local liveGuildId = nil
    pcall(function()
        liveGuildId = game.guid(guildObj:GetId())
    end)
    if not liveGuildId then
        return nil, "guild_id_invalid"
    end
    if guildId and guildId ~= liveGuildId then
        return nil, "guild_mismatch"
    end
    local localPlayerUIdRaw = nil
    local function acceptRawPlayerUid(raw)
        if raw == nil then return nil end
        local hex = game.guid(raw)
        if not hex then return nil end
        if context.playerId and hex ~= context.playerId then return nil end
        return raw, hex
    end
    local localPlayerUId = context.playerId
    pcall(function()
        if context.pc and isCallableMember(context.pc, "GetPlayerUId") then
            local raw, hex = acceptRawPlayerUid(context.pc:GetPlayerUId())
            if raw ~= nil then
                localPlayerUIdRaw = raw
                localPlayerUId = localPlayerUId or hex
            end
        end
    end)
    if not localPlayerUIdRaw then
        pcall(function()
            if game.valid(context.playerState) and context.playerState.PlayerUId ~= nil then
                local raw, hex = acceptRawPlayerUid(context.playerState.PlayerUId)
                if raw ~= nil then
                    localPlayerUIdRaw = raw
                    localPlayerUId = localPlayerUId or hex
                end
            end
        end)
    end
    return {
        guildObj = guildObj,
        guildId = liveGuildId,
        baseManager = context.baseManager,
        mapManager = context.mapManager,
        world = context.world,
        localPlayerUId = localPlayerUId,
        localPlayerUIdRaw = localPlayerUIdRaw,
    }, nil
end

local function sameObject(a, b)
    if not game.valid(a) or not game.valid(b) then return false end
    if a == b then return true end
    if type(a) ~= "userdata" or type(b) ~= "userdata" then return false end
    -- UE4SS may return different Lua wrappers for the same live UObject.
    local ok, same = pcall(function()
        local address = a:GetAddress()
        return address ~= nil and address ~= 0 and address == b:GetAddress()
    end)
    return ok and same
end

local function hasOwnedLinks()
    return next(state.injected) ~= nil or next(state.injectedStackInfo) ~= nil
end

local function clearScope()
    state.scope = nil
    state.injected = {}
    state.injectedStackInfo = {}
    state.knownStorages = {}
    state.unavailableChests = {}
    state.removingCamps = {}
    state.cleanupPending = false
    state.retryAt = nil
    state.pendingTimers = {}
    state.camps = 0
    state.chests = 0
    state.eligibleHomes = {}
    state.campErrors = {}
    state.lastStackError = nil
    state.lastLoggedSig = nil
end

local function resolveScope(context)
    local gctx, err = resolveGuildContext(context)
    if not gctx then return nil, err end
    local scope = state.scope
    if scope and (scope.world ~= gctx.world or scope.guildId ~= gctx.guildId
        or not sameObject(scope.baseManager, gctx.baseManager)
        or not sameObject(scope.mapManager, gctx.mapManager)) then
        if hasOwnedLinks() then return nil, "scope_mismatch" end
        clearScope()
    end
    state.scope = gctx
    return gctx
end

-- Discover ALL valid guild base camps (including newly established camps with 0 chests).
local function discoverGuildCamps(gctx)
    local campsById = {}
    local campIds = {}
    local okIds, baseIds = pcall(function() return gctx.guildObj.BaseCampIds end)
    if not okIds or not baseIds then return campsById, campIds end
    local count = math.min(safeLen(baseIds) or 0, MAX_SCAN_LIST)
    for i = 1, count do
        pcall(function()
            local rawGuid = unwrapParam(baseIds[i])
            local campId = game.guid(rawGuid)
            if not campId or campsById[campId] then return end
            local out = {}
            local found = gctx.baseManager:TryGetModel(rawGuid, out)
            local camp = out.OutModel or out.outModel
            if not found or not game.valid(camp) then return end
            if not camp.IsAvailable or camp:IsAvailable() ~= true then return end
            if camp.bTemporary == true then return end
            local groupId = game.guid(camp:GetGroupIdBelongTo())
            if groupId ~= gctx.guildId then return end
            campsById[campId] = camp
            campIds[#campIds + 1] = campId
        end)
    end
    table.sort(campIds)
    return campsById, campIds
end

local function moduleBelongsToCamp(module, camp)
    -- FindAllOf spans worlds. A matching camp GUID alone does not establish
    -- which instance of a save owns a globally discovered module.
    local ok, outer = pcall(function() return module:GetOuter() end)
    return ok and sameObject(outer, camp)
end

-- Locate UPalBaseCampModuleItemStorage (and optional UPalBaseCampModuleItemStackInfo) for every guild camp.
local function discoverCampModules(context, campsById, campIds)
    local storagesByCamp = {}
    local stackInfosByCamp = {}
    local missingStorage = false
    local missingStackInfo = false

    for i = 1, #campIds do
        local campId = campIds[i]
        local camp = campsById[campId]
        pcall(function()
            local modules = camp.ModuleArray
            local mlen = math.min(safeLen(modules) or 0, MAX_MODULES_PER_CAMP)
            for j = 1, mlen do
                local mod = unwrapParam(modules[j])
                if game.valid(mod) then
                    local ownerId = readModuleOwnerCampId(mod)
                    local ownedHere = (ownerId == campId or ownerId == nil)
                    if ownedHere and not storagesByCamp[campId] and isItemStorageModule(mod) then
                        storagesByCamp[campId] = mod
                    elseif ownedHere and not stackInfosByCamp[campId] and isItemStackInfoModule(mod) then
                        stackInfosByCamp[campId] = mod
                    end
                end
            end
        end)
        if not storagesByCamp[campId] then missingStorage = true end
        if not stackInfosByCamp[campId] then missingStackInfo = true end
    end

    if missingStorage then
        local allStorages = callFindAllOf(context, "PalBaseCampModuleItemStorage")
        local slen = math.min(safeLen(allStorages) or 0, MAX_SCAN_LIST)
        for i = 1, slen do
            local mod = allStorages[i]
            if game.valid(mod) and isItemStorageModule(mod) then
                local ownerId = readModuleOwnerCampId(mod)
                if ownerId and not storagesByCamp[ownerId] and moduleBelongsToCamp(mod, campsById[ownerId]) then
                    storagesByCamp[ownerId] = mod
                elseif ownerId == nil then
                    for _, cid in ipairs(campIds) do
                        if not storagesByCamp[cid] and moduleBelongsToCamp(mod, campsById[cid]) then
                            storagesByCamp[cid] = mod
                            break
                        end
                    end
                end
            end
        end
    end

    if missingStackInfo then
        local allStacks = callFindAllOf(context, "PalBaseCampModuleItemStackInfo")
        local slen = math.min(safeLen(allStacks) or 0, MAX_SCAN_LIST)
        for i = 1, slen do
            local mod = allStacks[i]
            if game.valid(mod) and isItemStackInfoModule(mod) then
                local ownerId = readModuleOwnerCampId(mod)
                if ownerId and not stackInfosByCamp[ownerId] and moduleBelongsToCamp(mod, campsById[ownerId]) then
                    stackInfosByCamp[ownerId] = mod
                elseif ownerId == nil then
                    for _, cid in ipairs(campIds) do
                        if not stackInfosByCamp[cid] and moduleBelongsToCamp(mod, campsById[cid]) then
                            stackInfosByCamp[cid] = mod
                            break
                        end
                    end
                end
            end
        end
    end

    return storagesByCamp, stackInfosByCamp
end

-- Validate whether a chest concrete model is eligible for cross-base sharing.
local function validateChestForSharing(gctx, campsById, chest)
    if not game.valid(chest) then return nil end
    local ok, rec, ineligible = pcall(function()
        if chest.bDisposed == true then return nil, true end
        local homeCampId = chest.GetBaseCampIdBelongTo and game.guid(chest:GetBaseCampIdBelongTo()) or nil
        if not homeCampId or not campsById[homeCampId] then return nil end

        local instGuid = chest.GetInstanceId and chest:GetInstanceId() or nil
        local chestId = game.guid(instGuid)
        if not chestId then return nil end

        local registered = gctx.mapManager:FindConcreteModel(instGuid)
        if not sameObject(registered, chest) then return nil end
        if registered.bDisposed == true then return nil, true end

        local modelGuid = chest.GetModelInstanceId and chest:GetModelInstanceId() or nil
        local parent = modelGuid and gctx.mapManager:FindModel(modelGuid) or nil
        if not game.valid(parent) then return nil end
        local buildProc = parent.BuildProcess
        if game.valid(buildProc) and buildProc.IsCompleted and buildProc:IsCompleted() ~= true then
            return nil
        end

        local mod = chest.GetItemContainerModule and chest:GetItemContainerModule() or nil
        local container = game.valid(mod) and mod.GetContainer and mod:GetContainer() or nil
        if not game.valid(container) then return nil end
        if container.bIsGuildChestContainer == true then return nil, true end

        if not game.canAccessChest(chest, gctx.localPlayerUId, gctx.localPlayerUIdRaw) then
            return nil, true
        end

        return {
            id = chestId,
            homeCampId = homeCampId,
            chest = registered,
        }
    end)
    if ok then return rec, ineligible end
    return nil
end

local function discoverValidChests(context, gctx, campsById)
    local rawChests = callFindAllOf(context, "PalMapObjectItemChestModel")
    local count = math.min(safeLen(rawChests) or 0, MAX_SCAN_LIST)
    local validChests = {}
    local chestById = {}
    for i = 1, count do
        local rec = validateChestForSharing(gctx, campsById, rawChests[i])
        if rec and not chestById[rec.id] then
            chestById[rec.id] = rec
            validChests[#validChests + 1] = rec
        end
    end
    table.sort(validChests, function(a, b) return a.id < b.id end)
    return validChests
end

local STORAGE_LINK = {
    tracking = "injected",
    readArray = function(target) return target.ContainerInfos end,
    idField = "OwnerMapObjectConcreteModelInstanceId",
    add = callOnAvailableStorage,
    remove = callOnNotAvailableStorage,
}
local STACK_LINK = {
    tracking = "injectedStackInfo",
    readArray = function(target) return target.ItemStackRepInfoArray.Items end,
    idField = "MapObjectConcreteModelInstanceId",
    add = callOnAvailableStackInfo,
    remove = callOnNotAvailableStackInfo,
}

local function readExistingLinks(target, link, onlyChestType, strictType)
    local existing = {}
    local ok, items = pcall(link.readArray, target)
    local length = ok and safeLen(items)
    if not length then return existing, false end
    local complete = length <= MAX_SCAN_LIST
    for i = 1, math.min(length, MAX_SCAN_LIST) do
        local okItem, validSlot, id, accepted = pcall(function()
            local item = unwrapParam(items[i])
            if not item then return false, nil, false end
            local raw = item[link.idField]
            if raw == nil then return false, nil, false end
            local parsed = game.guid(raw)
            if parsed then
                if onlyChestType then
                    local cType = item.Type
                    -- Chest = 0. Legacy Lua fixtures omit Type, live structs must supply it.
                    return true, parsed, cType == 0 or (not strictType and cType == nil and type(item) == "table")
                end
                return true, parsed, true
            end
            -- Only accept an explicit all-zero FGuid as a valid empty slot; corrupt/unreadable structs fail closed.
            local a, b, c, d = raw.A, raw.B, raw.C, raw.D
            if util.isFiniteNumber(a) and util.isFiniteNumber(b)
                and util.isFiniteNumber(c) and util.isFiniteNumber(d)
                and a == 0 and b == 0 and c == 0 and d == 0 then
                return true, nil, false
            end
            return false, nil, false
        end)
        if okItem and validSlot then
            -- Explicit non-Chest evidence wins even if the same GUID appears twice.
            if id and existing[id] ~= false then existing[id] = accepted end
        else
            complete = false
        end
    end
    return existing, complete
end

local function readHomeRows(storage, strictType)
    if not game.valid(storage) then return {} end
    local rows, complete = readExistingLinks(storage, STORAGE_LINK, true, strictType)
    -- Only a populated, readable registry can prove absence. An explicit
    -- non-Chest row still proves rejection if a different slot is unreadable.
    return { rows = rows, ready = complete and next(rows) ~= nil }
end

local function homeAccepts(home, id)
    if home.rows and home.rows[id] == false then return false end
    if home.ready then return home.rows[id] == true end
    return nil
end

local function changeLink(fn, target, chest)
    state.injecting = true
    local ok, err = pcall(fn, target, chest)
    state.injecting = false
    return ok, err
end

local function syncCampLinks(link, targetCampId, target, validChests)
    local added, skipped, err = 0, 0, nil
    if not game.valid(target) or #validChests == 0 then return added, skipped end
    local existing, complete = readExistingLinks(target, link)
    local map = state[link.tracking]
    local campMap = map[targetCampId] or {}
    local attempted = {}

    for _, rec in ipairs(validChests) do
        if rec.homeCampId ~= targetCampId then
            if existing[rec.id] then
                skipped = skipped + 1
            elseif not complete then
                err = "links_unreadable"
            else
                local owned = campMap[rec.id]
                if owned and not sameObject(owned.target, target) then
                    err = "target_changed"
                elseif not owned or not owned.remove then
                    attempted[#attempted + 1] = rec.id
                    -- The row was absent before our call. Keep the attempt when
                    -- readback fails, including when the native call throws.
                    campMap[rec.id] = { chest = rec.chest, homeCampId = rec.homeCampId, target = target }
                    map[targetCampId] = campMap
                    local ok, callErr = changeLink(link.add, target, rec.chest)
                    if not ok then err = tostring(callErr) end
                end
            end
        end
    end

    if #attempted > 0 then
        local after, readable = readExistingLinks(target, link)
        local rejected = 0
        for _, chestId in ipairs(attempted) do
            if after[chestId] then
                added = added + 1
            elseif readable then
                campMap[chestId] = nil
                rejected = rejected + 1
            else
                err = err or "links_unreadable"
            end
        end
        if rejected > 0 and (link == STORAGE_LINK or (added == 0 and skipped == 0)) then
            err = err or "not_registered"
        end
        if next(campMap) == nil then map[targetCampId] = nil end
    end
    return added, skipped, err
end

local function removeCampLinks(link, targetCampId, target, campMap, removals, retiredTarget)
    local pending = false
    if not game.valid(target) then
        for _, chestId in ipairs(removals) do
            if retiredTarget and not game.valid(campMap[chestId].target) then
                campMap[chestId] = nil
            else
                pending = true
            end
        end
        return pending
    end

    local existing, readable = readExistingLinks(target, link)
    local attempted = {}
    for _, chestId in ipairs(removals) do
        local entry = campMap[chestId]
        if not sameObject(target, entry.target) then
            pending = true
        elseif not existing[chestId] then
            if readable then campMap[chestId] = nil else pending = true end
        elseif game.valid(entry.chest) then
            local ok, actualId, homeCampId = pcall(function()
                return game.guid(entry.chest:GetInstanceId()), game.guid(entry.chest:GetBaseCampIdBelongTo())
            end)
            if not ok or actualId ~= chestId or not homeCampId then
                pending = true
            elseif homeCampId == targetCampId then
                -- The native row is now a home link.
                campMap[chestId] = nil
            else
                changeLink(link.remove, target, entry.chest)
                attempted[#attempted + 1] = chestId
            end
        else
            pending = true
        end
    end

    if #attempted > 0 then
        local after, complete = readExistingLinks(target, link)
        for _, chestId in ipairs(attempted) do
            if complete and not after[chestId] then
                campMap[chestId] = nil
            else
                pending = true
            end
        end
    end
    return pending
end

local function getRetiredCamps(gctx, campsById)
    local retired = {}
    for campId, rawId in pairs(state.removingCamps) do
        if not campsById[campId] then
            local ok, missing = pcall(function()
                local out = {}
                return gctx.baseManager:TryGetModel(rawId, out) == false
                    and not game.valid(out.OutModel or out.outModel)
            end)
            if ok and missing then retired[campId] = true end
        end
    end
    return retired
end

local function cleanLinks(link, targets, retired, removeAll, wantedChest, isIneligible)
    local pending = false
    local map = state[link.tracking]
    for targetCampId, campMap in pairs(map) do
        local removals = {}
        for chestId, entry in pairs(campMap) do
            if not wantedChest or (wantedChest.id == chestId and sameObject(wantedChest.model, entry.chest)) then
                local shouldRemove = removeAll or entry.remove or retired[targetCampId] or retired[entry.homeCampId]
                if not shouldRemove and isIneligible then shouldRemove = isIneligible(chestId, entry) end
                if shouldRemove then
                    if not removeAll or wantedChest then entry.remove = true end
                    if retired[targetCampId] then
                        pending = removeCampLinks(link, targetCampId, entry.target, campMap, { chestId }, true) or pending
                    else
                        removals[#removals + 1] = chestId
                    end
                end
            end
        end
        if #removals > 0 then
            pending = removeCampLinks(link, targetCampId, targets[targetCampId], campMap, removals) or pending
        end
        if next(campMap) == nil then map[targetCampId] = nil end
    end
    return pending
end

local function cleanOwnedLinks(storages, stacks, retired, removeAll, wantedChest, isIneligible)
    local pendingStorage = cleanLinks(STORAGE_LINK, storages, retired, removeAll, wantedChest, isIneligible)
    local pendingStack = cleanLinks(STACK_LINK, stacks, retired, removeAll, wantedChest, isIneligible)
    return pendingStorage or pendingStack
end

local function updateCleanup(pending, now)
    state.cleanupPending = pending
    state.retryAt = pending and (now + UNLINK_RETRY_SEC) or nil
end

local function buildStats(addedNow, skippedExisting)
    local total = #HOOK_SPECS
    return {
        enabled = state.enabled == true,
        camps = state.camps,
        chests = state.chests,
        injectedLinks = countInjectedLinks(),
        cleanupPending = state.cleanupPending,
        addedNow = addedNow or 0,
        skippedExisting = skippedExisting or 0,
        hooksActive = state.hookCount > 0,
        allHooksInstalled = (total > 0 and state.hookCount == total),
        hookCount = state.hookCount,
        lastSyncAt = state.lastSyncAt,
        lastReason = state.lastReason,
        lastError = state.lastError,
        lastStackError = state.lastStackError,
        campErrors = state.campErrors,
    }
end

local function getLiveTargets(context, gctx)
    local campsById, campIds = discoverGuildCamps(gctx)
    local storages, stacks = discoverCampModules(context, campsById, campIds)
    state.knownStorages = storages
    return campsById, campIds, storages, stacks
end

-- Dedicated 1.1. Guild-wide links may never use a particular player's private
-- lock or password exception. Check even unoccupied roles, then each member.
-- Pal.hpp 26314, 27725/27732, 28450-67, 28640, 29698. Pal_enums.hpp 2343, 3535.
local function serverChest(context, chest)
    local owner = chest.PrivateLockPlayerUId
    if not owner or owner.A ~= 0 or owner.B ~= 0 or owner.C ~= 0 or owner.D ~= 0 then return false end
    local container = chest:GetItemContainerModule():GetContainer()
    if not game.valid(container) or container.bIsGuildChestContainer ~= false then return false end
    local password = chest:GetPasswordLockModule()
    if password ~= nil and (not game.valid(password) or password.LockState ~= 1) then return false end
    local security = chest:GetGuildSecurityModule()
    if security ~= nil then
        if not game.valid(security) then return false end
        if security.bIsGuildChestModule ~= false then return false end
        for role = 1, 4 do
            if security:IsRoleAllowed(role) ~= true then return false end
        end
        for _, uid in ipairs(context.memberUids) do
            if security:CheckGuildSecurityAccess(uid) ~= true then return false end
        end
    end
    return true
end

-- Stash only scalar identities and copied FGuids. Never keep a UObject between
-- game-thread ticks. An address is compared, never used as an object handle.
local function serverIdentity(obj)
    if not game.valid(obj) then return nil end
    if type(obj) == "table" and not obj.GetAddress then return tostring(obj) end
    local ok, addr = pcall(function() return obj:GetAddress() end)
    if ok and type(addr) == "number" and addr ~= 0 then return addr end
end

local function serverRegisteredChest(context, record, id)
    local model = context.mapManager:FindConcreteModel(record.guid)
    if not game.valid(model) or model.bDisposed == true or game.guid(model:GetInstanceId()) ~= id then return end
    return model, game.guid(model:GetBaseCampIdBelongTo())
end

-- Only an absent -> present transition that we initiated can establish ownership.
-- Existing native or third-party rows are deliberately not adopted.
local function serverRows(context, campId, target, link, prior, desired, status)
    if not target then
        if prior then status.err = "cleanup_pending" end
        return prior, {}
    end
    local token = serverIdentity(target)
    if not token then status.err = "module_identity"; return prior, {} end
    local saved = prior and prior.token == token and prior or { token = token, rows = {} }
    local live, complete = readExistingLinks(target, link)
    local touched = false
    for id, record in pairs(saved.rows) do
        if not live[id] then
            if complete then saved.rows[id] = nil else status.err = "links_unreadable" end
        elseif not desired[id] or desired[id].homeCampId ~= record.home or desired[id].token ~= record.token then
            local ok, model, home = pcall(serverRegisteredChest, context, record, id)
            if not ok or not model or not home then
                status.err = "cleanup_pending"
            elseif home == campId or serverIdentity(model) ~= record.token then
                -- A new native home or a replaced object is not our link.
                saved.rows[id] = nil
            else
                changeLink(link.remove, target, model)
                touched = true
            end
        end
    end
    if complete and not status.err then
        for id, rec in pairs(desired) do
            if rec.homeCampId ~= campId and not live[id] then
                saved.rows[id] = { guid = rec.guid, home = rec.homeCampId, token = rec.token }
                local success = changeLink(link.add, target, rec.chest)
                touched = true
                if not success then status.err = "registration_failed"; break end
            end
        end
    end
    if touched then live, complete = readExistingLinks(target, link) end
    if not complete then status.err = "links_unreadable" end
    for id in pairs(saved.rows) do
        if complete and not live[id] then
            saved.rows[id] = nil
            if desired[id] and link == STORAGE_LINK then status.err = "not_registered" end
        elseif not desired[id] then
            status.err = "cleanup_pending"
        elseif live[id] and link == STORAGE_LINK then
            status.links = status.links + 1
        end
    end
    return next(saved.rows) and saved or nil, live
end

local function serverScopeValid(context)
    return type(context) == "table" and context.serverOnly == true
        and type(context.world) == "string" and context.world ~= ""
        and type(context.guild) == "string" and #context.guild == 32
        and game.valid(context.baseManager) and game.valid(context.mapManager)
        and game.valid(context.gameState) and context.gameState:HasAuthority() == true
end

local function syncServer(context, prior, clear)
    local status = { camps = 0, chests = 0, links = 0 }
    local ok, valid = pcall(serverScopeValid, context)
    if not ok or not valid or (prior and (prior.world ~= context.world or prior.guild ~= context.guild)) then
        status.err = "invalid_scope"
        return prior, status
    end
    local saved = prior or { world = context.world, guild = context.guild, camps = {} }
    local guild, camps, ids = nil, {}, {}
    if not clear then
        guild, status.err = resolveGuildContext(context)
        local found = false
        for _, uid in ipairs(context.memberUids or {}) do
            local member = game.guid(uid)
            if not member then found = false; break end
            if member == context.playerId then found = true end
        end
        if guild and found and guild.localPlayerUIdRaw and context.pc:IsLocalController() == false then
            camps, ids = discoverGuildCamps(guild)
            status.camps = #ids
            if #ids ~= safeLen(guild.guildObj.BaseCampIds) then status.err = "camps_unavailable" end
        else
            status.err = status.err or "members_unavailable"
        end
    end
    -- Restore target identities even when the last player has disconnected.
    -- Pal.hpp 17574 and 17661-62, TryGetModel / GetId / GetGroupIdBelongTo.
    for id, old in pairs(saved.camps) do
        if not camps[id] then
            local success, camp = pcall(function()
                local out = {}
                if context.baseManager:TryGetModel(old.guid, out) and game.valid(out.OutModel)
                    and game.guid(out.OutModel:GetId()) == id
                    and game.guid(out.OutModel:GetGroupIdBelongTo()) == context.guild then return out.OutModel end
            end)
            if success and camp then camps[id] = camp; ids[#ids + 1] = id
            else status.err = "cleanup_pending" end
        end
    end
    -- Validate every target before the first mutation. A stale model on a
    -- later camp must not discard earlier registrations and their receipts.
    local rawIds = {}
    for _, id in ipairs(ids) do
        local readable, raw = pcall(function() return game.copyGuid(camps[id]:GetId()) end)
        if readable and game.guid(raw) == id then rawIds[id] = raw
        else status.err = "camp_identity" end
    end
    local storages, stacks = discoverCampModules(context, camps, ids)
    local eligible, homes, replicated = {}, {}, {}
    if not clear and not status.err and #ids == status.camps then
        for id in pairs(camps) do
            homes[id] = readHomeRows(storages[id], true)
            if not storages[id] and #ids > 1 then status.err = "storage_not_ready" end
            if stacks[id] then replicated[id] = readExistingLinks(stacks[id], STACK_LINK) end
        end
        guild.localPlayerUId = nil
        for _, rec in ipairs(discoverValidChests(context, guild, camps)) do
            local checked, raw = pcall(function()
                if serverChest(context, rec.chest) then return game.copyGuid(rec.chest:GetInstanceId()) end
            end)
            if checked and game.guid(raw) == rec.id and homeAccepts(homes[rec.homeCampId], rec.id) then
                rec.token = serverIdentity(rec.chest)
                rec.guid = raw
                if rec.token and rec.guid then
                    eligible[rec.id] = rec
                    status.chests = status.chests + 1
                end
            end
        end
    end
    for _, id in ipairs(ids) do
        local old = saved.camps[id] or {}
        local raw = rawIds[id]
        if raw then
            local storage, present = serverRows(context, id, storages[id], STORAGE_LINK, old.storage, eligible, status)
            -- Replicate only a confirmed storage link with an existing home stack.
            local stackRows = {}
            for chestId, rec in pairs(eligible) do
                local home = replicated[rec.homeCampId]
                if present[chestId] and home and home[chestId] then stackRows[chestId] = rec end
            end
            local stack = serverRows(context, id, stacks[id], STACK_LINK, old.stack, stackRows, status)
            saved.camps[id] = (storage or stack) and { guid = raw, storage = storage, stack = stack } or nil
        end
    end
    return next(saved.camps) and saved or nil, status
end

function M.syncServerGuild(context, prior)
    return syncServer(context, prior, false)
end

function M.clearServerGuild(context, prior)
    return syncServer(context, prior, true)
end

function M.reconcile(context, reason)
    reason = tostring(reason or "reconcile")
    local now = nowClock()
    state.lastReason = reason
    if not effectiveEnabled() then
        return buildStats()
    end
    local gctx, err = resolveScope(context)
    if not gctx then
        state.campErrors = {}
        state.lastError = err
        if state.cleanupPending then updateCleanup(true, now) end
        return buildStats()
    end

    local campsById, campIds, storages, stacks = getLiveTargets(context, gctx)
    local retired = getRetiredCamps(gctx, campsById)
    local validChests = discoverValidChests(context, gctx, campsById)
    local eligibleChests, eligibleHomes = {}, {}
    -- A lone camp without a populated registry has no foreign destinations. Keep its
    -- validated physical stock visible to local building and material goals.
    local localOnly = #campIds == 1
    local homeRows = {}
    for _, campId in ipairs(campIds) do
        homeRows[campId] = readHomeRows(storages[campId])
    end
    for chestId, chest in pairs(state.unavailableChests) do
        if not game.valid(chest) then state.unavailableChests[chestId] = nil end
    end
    for _, rec in ipairs(validChests) do
        local unavailable = state.unavailableChests[rec.id]
        if unavailable and not sameObject(unavailable, rec.chest) then
            state.unavailableChests[rec.id] = nil
            unavailable = nil
        end
        local accepted = homeAccepts(homeRows[rec.homeCampId], rec.id)
        if not unavailable and not retired[rec.homeCampId] and (accepted or (localOnly and accepted == nil)) then
            eligibleChests[#eligibleChests + 1] = rec
            eligibleHomes[rec.id] = rec.homeCampId
        end
    end

    local ineligibleById = {}
    local function isIneligible(chestId, entry)
        if eligibleHomes[chestId] == entry.homeCampId or not campsById[entry.homeCampId] then return false end
        if homeAccepts(homeRows[entry.homeCampId], chestId) == false then return true end
        -- An incomplete registry or a missed FindAllOf result is not proof of
        -- revocation. Confirm loss of permission against the tracked model.
        if ineligibleById[chestId] == nil then
            local _, ineligible = validateChestForSharing(gctx, campsById, entry.chest)
            ineligibleById[chestId] = ineligible == true
        end
        return ineligibleById[chestId]
    end
    updateCleanup(cleanOwnedLinks(storages, stacks, retired, false, nil, isIneligible), now)
    local addedNow, skippedExisting, lastErr, lastStackErr, needsRetry = 0, 0, nil, nil, false
    local campErrors = {}
    local function isRetryableErr(code)
        return code == "storage_not_ready" or code == "not_registered" or code == "links_unreadable"
    end
    for _, campId in ipairs(campIds) do
        local hasForeignChest = false
        for _, rec in ipairs(eligibleChests) do
            if rec.homeCampId ~= campId then hasForeignChest = true; break end
        end
        if hasForeignChest and not storages[campId] then
            campErrors[campId] = "storage_not_ready"
            lastErr = "storage_not_ready"
            needsRetry = true
        else
            local added, skipped, storageErr = syncCampLinks(STORAGE_LINK, campId, storages[campId], eligibleChests)
            -- ItemStackInfo is an optional UI replication cache; empty chests or inactive camps legitimately
            -- omit entries from ItemStackRepInfoArray, so stackErr must not poison authoritative storage status.
            local _, _, stackErr = syncCampLinks(STACK_LINK, campId, stacks[campId], eligibleChests)
            addedNow = addedNow + added
            skippedExisting = skippedExisting + skipped
            if storageErr then
                campErrors[campId] = storageErr
                if isRetryableErr(storageErr) then needsRetry = true end
                lastErr = storageErr or lastErr
            end
            if stackErr and not lastStackErr then
                lastStackErr = stackErr
            end
        end
    end

    state.camps = #campIds
    state.chests = #eligibleChests
    state.eligibleHomes = eligibleHomes
    state.dirty = needsRetry
    state.lastSyncAt = now
    state.campErrors = campErrors
    state.lastStackError = lastStackErr
    state.lastError = state.cleanupPending and "cleanup_pending" or lastErr
    local logSig = table.concat({
        tostring(state.camps), tostring(state.chests), tostring(countInjectedLinks()),
        tostring(state.lastError or "ok"), tostring(lastStackErr or "ok"),
    }, "|")
    if logSig ~= state.lastLoggedSig then
        state.lastLoggedSig = logSig
        logMsg(("reconcile(%s) camps=%d storages=%d chests=%d links=%d err=%s stackErr=%s"):format(
            reason, state.camps, countKeys(storages), state.chests, countInjectedLinks(),
            tostring(state.lastError or "none"), tostring(lastStackErr or "none")))
    end
    return buildStats(addedNow, skippedExisting)
end

local function unregisterAllInjected(context, now)
    if not hasOwnedLinks() then
        updateCleanup(false, now)
        return nil
    end
    local gctx, err = resolveScope(context)
    if not gctx then
        updateCleanup(true, now)
        return err
    end
    local campsById, _, storages, stacks = getLiveTargets(context, gctx)
    local pending = cleanOwnedLinks(storages, stacks, getRetiredCamps(gctx, campsById), true)
    updateCleanup(pending, now)
    return pending and "cleanup_pending" or nil
end

function M.setEnabled(enabled, context)
    state.enabled = enabled == true
    if state.enabled then
        state.dirty = true
        if context then return M.reconcile(context, "enable") end
        state.lastReason = "enable_pending"
        return buildStats()
    end

    local now = nowClock()
    state.campErrors = {}
    state.lastError = unregisterAllInjected(context, now)
    state.pendingTimers = {}
    state.dirty = false
    state.lastSyncAt = now
    state.lastReason = "disable"
    return buildStats()
end

function M.reset(context)
    local stats
    if context then
        state.lastError = unregisterAllInjected(context, nowClock())
        stats = buildStats()
    end
    clearScope()
    state.injecting = false
    state.dirty = false
    state.lastSyncAt = nil
    state.lastReason = "reset"
    state.lastError = nil
    return stats
end

local function cleanupDue(now)
    return state.cleanupPending and now >= state.retryAt
end

function M.isTickDue(nowClk)
    local now = util.isFiniteNumber(nowClk) and nowClk or nowClock()
    if cleanupDue(now) or (not state.enabled and hasOwnedLinks() and not state.cleanupPending) then return true end
    if not state.enabled then return false end
    if state.dirty or not state.lastSyncAt or state.lastSyncAt == 0 then return true end
    for _, fireAt in ipairs(state.pendingTimers) do
        if fireAt <= now then return true end
    end
    return (now - state.lastSyncAt) >= DRIFT_INTERVAL_SEC
end

function M.tick(context, nowClk)
    local enabled = effectiveEnabled()
    local now = util.isFiniteNumber(nowClk) and nowClk or nowClock()
    if not M.isTickDue(now) then return false end
    if not enabled then
        state.campErrors = {}
        state.lastError = unregisterAllInjected(context, now)
        state.lastReason = "disable_retry"
        state.lastSyncAt = now
        return true, buildStats()
    end

    local dueReason
    local remaining = {}
    for _, fireAt in ipairs(state.pendingTimers) do
        if fireAt <= now then
            dueReason = "deferred_new_camp"
        else
            remaining[#remaining + 1] = fireAt
        end
    end
    state.pendingTimers = remaining
    return true, M.reconcile(context, dueReason or (cleanupDue(now) and "cleanup_retry")
        or (state.dirty and "dirty") or "periodic_drift")
end

function M.getStatus()
    return buildStats()
end

-- Snapshot of eligible physical owners, never a list of injected aliases.
function M.buildChestHomes()
    if not effectiveEnabled() then return nil end
    local result = {}
    for id, home in pairs(state.eligibleHomes) do
        if not state.unavailableChests[id] then result[id] = home end
    end
    return result
end

-- Verify the expected chest identities, not just the row count.
function M.verifyCampLinks(context, targetCampId)
    if not effectiveEnabled() then return true, "disabled" end
    if not targetCampId then return false, "no_target_camp" end
    local target = state.knownStorages[targetCampId]
    if not game.valid(target) and context ~= nil then
        local gctx = resolveScope(context)
        if gctx then
            getLiveTargets(context, gctx)
            target = state.knownStorages[targetCampId]
        end
    end
    if not game.valid(target) then
        return false, "storage_not_ready"
    end
    local existing, complete = readExistingLinks(target, STORAGE_LINK)
    if not complete then
        return false, "links_unreadable"
    end
    local campMap = state.injected[targetCampId]
    if type(campMap) == "table" then
        for chestId, entry in pairs(campMap) do
            if entry.remove or state.eligibleHomes[chestId] ~= entry.homeCampId then
                return false, "unconfirmed_chest"
            end
            if not existing[chestId] then
                return false, "link_dropped"
            end
        end
    end
    if state.camps > 1 and state.chests > 0 then
        -- Include pre-existing rows we do not own. An unrelated, extra row
        -- must not mask a missing remote chest with the same total row count.
        local hasForeign = false
        for chestId, home in pairs(state.eligibleHomes) do
            if home ~= targetCampId then
                hasForeign = true
                if not existing[chestId] then return false, "missing_foreign_links" end
            end
        end
        if hasForeign and (not campMap or next(campMap) == nil) and countKeys(existing) < state.chests then
            return false, "missing_foreign_links"
        end
    end
    return true, "ok"
end

-- Read-only diagnostic for native material mismatch investigation.
-- Never mutates game state; logs exact ContainerInfos & ItemStackRepInfoArray details for targetCampId.
function M.diagnoseCampMaterials(context, targetCampId, itemIds)
    local out = {}
    local gctx = resolveScope(context)
    if not gctx or not targetCampId then return "no_scope" end
    local campsById, campIds, storages, stacks = getLiveTargets(context, gctx)
    local validChests = discoverValidChests(context, gctx, campsById)
    local stMod = storages[targetCampId]
    local skMod = stacks[targetCampId]
    local wantItems = {}
    for _, id in ipairs(itemIds or {}) do wantItems[id] = true end

    local stRows, stHome, stForeign, stUseCache, stNonZeroCache = 0, 0, 0, 0, 0
    local stByChest = {}
    local stTypeByChest = {}
    local homeByChest = {}
    for _, rec in ipairs(validChests) do homeByChest[rec.id] = rec.homeCampId end

    if game.valid(stMod) then
        pcall(function()
            local arr = stMod.ContainerInfos
            local n = math.min(safeLen(arr) or 0, MAX_SCAN_LIST)
            stRows = n
            for i = 1, n do
                pcall(function()
                    local info = unwrapParam(arr[i])
                    if not info then return end
                    local cid = game.guid(info.OwnerMapObjectConcreteModelInstanceId)
                    local cType = info.Type
                    local useC = info.bShouldUseContainerIdCache == true
                    local cacheId = info.ContainerIdCache and game.guid(info.ContainerIdCache.ID) or nil
                    if useC then stUseCache = stUseCache + 1 end
                    if cacheId then stNonZeroCache = stNonZeroCache + 1 end
                    if cid then
                        if homeByChest[cid] == targetCampId then stHome = stHome + 1 else stForeign = stForeign + 1 end
                        stTypeByChest[cid] = cType
                        stByChest[cid] = ("T=%s,uc=%s,cid=%s"):format(
                            tostring(cType), tostring(useC), cacheId and cacheId:sub(1, 6) or "nil")
                    end
                end)
            end
        end)
    end

    local skRows, skByChest = 0, {}
    local skTotals = {}
    if game.valid(skMod) then
        pcall(function()
            local arr = skMod.ItemStackRepInfoArray and skMod.ItemStackRepInfoArray.Items
            local n = math.min(safeLen(arr) or 0, MAX_SCAN_LIST)
            skRows = n
            for i = 1, n do
                pcall(function()
                    local rep = unwrapParam(arr[i])
                    if not rep then return end
                    local cid = game.guid(rep.MapObjectConcreteModelInstanceId)
                    local stacksArr = rep.ItemStackInfos
                    local sn = math.min(safeLen(stacksArr) or 0, MAX_SCAN_LIST)
                    local sec = rep.bHasGuildSecurityRestriction == true
                    local availN = safeLen(rep.AvailablePlayerUIds) or 0
                    if cid then
                        skByChest[cid] = ("n=%d,sec=%s,ap=%d"):format(sn, tostring(sec), availN)
                    end
                    for j = 1, sn do
                        pcall(function()
                            local si = unwrapParam(stacksArr[j])
                            local iid = si and si.ItemId and game.name(si.ItemId.StaticId)
                            local cnt = si and tonumber(si.StackCount) or 0
                            if iid and wantItems[iid] and cnt > 0 then
                                skTotals[iid] = (skTotals[iid] or 0) + cnt
                            end
                        end)
                    end
                end)
            end
        end)
    end

    out[#out + 1] = ("stRows=%d(h=%d,f=%d,uc=%d,nc=%d) skRows=%d"):format(
        stRows, stHome, stForeign, stUseCache, stNonZeroCache, skRows)
    local skParts = {}
    for _, id in ipairs(itemIds or {}) do
        skParts[#skParts + 1] = ("%s=%d"):format(tostring(id), skTotals[id] or 0)
    end
    out[#out + 1] = "skSeen=[" .. table.concat(skParts, ",") .. "]"

    -- Query UPalBuilderComponent::CollectItemInfoEnableToUseMaterial (Pal.hpp:13091, 18884)
    -- to capture the exact material totals vanilla B-menu sees.
    local builderSees = {}
    local builderStatus = "no_builder"
    local okBuilderOuter, errBuilderOuter = pcall(function()
        local builder = nil
        if type(context) == "table" and game.valid(context.pawn) then
            local okB, bc = pcall(function() return context.pawn.BuilderComponent end)
            if okB and game.valid(bc) then builder = bc end
        end
        if not game.valid(builder) then
            local findFirst = (type(context) == "table" and type(context.findFirstOf) == "function" and context.findFirstOf)
                or _G.FindFirstOf
            if type(findFirst) == "function" then
                local okF, bc = pcall(findFirst, "PalBuilderComponent")
                if okF and game.valid(bc) then builder = bc end
            end
        end
        if not game.valid(builder) then return end
        if not isCallableMember(builder, "CollectItemInfoEnableToUseMaterial") then
            builderStatus = "no_method"
            return
        end
        local fnames = {}
        for _, id in ipairs(itemIds or {}) do
            fnames[#fnames + 1] = makeFName(id)
        end
        local outInfos = {}
        local okCall, ret = pcall(function()
            return builder:CollectItemInfoEnableToUseMaterial(fnames, outInfos)
        end)
        if not okCall then
            builderStatus = "err:" .. tostring(ret)
            return
        end
        local list = outInfos.OutItemInfos or outInfos.outItemInfos or outInfos
        if (safeLen(list) or 0) == 0 and ret ~= nil then list = ret end
        local bn = math.min(safeLen(list) or 0, MAX_SCAN_LIST)
        builderStatus = "no_readback"
        for i = 1, bn do
            pcall(function()
                local entry = unwrapParam(list[i])
                if not entry then return end
                local iid = game.name(entry.StaticItemId)
                local num = tonumber(entry.Num)
                if iid and wantItems[iid] and num then
                    builderStatus = "ok"
                    builderSees[iid] = (builderSees[iid] or 0) + num
                end
            end)
        end
    end)
    if not okBuilderOuter then
        builderStatus = "err:" .. tostring(errBuilderOuter)
    end
    if builderStatus == "ok" then
        local bParts = {}
        for _, id in ipairs(itemIds or {}) do
            bParts[#bParts + 1] = ("%s=%d"):format(tostring(id), builderSees[id] or 0)
        end
        out[#out + 1] = "builderSees=[" .. table.concat(bParts, ",") .. "]"
    else
        out[#out + 1] = "builderSees=[" .. builderStatus .. "]"
    end

    -- Scalar native count check via UPalItemUtility::CountLocalPlayerInsideBaseCampItemNum64 (Pal.hpp:26585)
    -- and server camp geometry / PlayerUIdsExistsInsideInServer (Pal.hpp:17633) — zero TArray marshaling ambiguity.
    pcall(function()
        local sf = (type(context) == "table" and type(context.staticFindObject) == "function" and context.staticFindObject)
            or _G.StaticFindObject
        if type(sf) == "function" and game.valid(context.pc) then
            local okU, itemUtil = pcall(sf, "/Script/Pal.Default__PalItemUtility")
            if okU and game.valid(itemUtil) then
                local uInside, uInv = {}, {}
                for _, id in ipairs(itemIds or {}) do
                    local fn = makeFName(id)
                    local nIn = isCallableMember(itemUtil, "CountLocalPlayerInsideBaseCampItemNum64")
                        and select(2, pcall(function() return itemUtil:CountLocalPlayerInsideBaseCampItemNum64(context.pc, fn) end)) or "n/a"
                    local nIv = isCallableMember(itemUtil, "CountLocalPlayerInventoryItemNum64")
                        and select(2, pcall(function() return itemUtil:CountLocalPlayerInventoryItemNum64(context.pc, fn) end)) or "n/a"
                    uInside[#uInside + 1] = ("%s=%s"):format(tostring(id), tostring(nIn))
                    uInv[#uInv + 1] = ("%s=%s"):format(tostring(id), tostring(nIv))
                end
                out[#out + 1] = "utilInside=[" .. table.concat(uInside, ",") .. "]"
                out[#out + 1] = "utilInv=[" .. table.concat(uInv, ",") .. "]"
            end
        end
    end)

    pcall(function()
        local camp = campsById[targetCampId]
        if not game.valid(camp) then return end
        local rng = isCallableMember(camp, "GetRange") and camp:GetRange() or camp.AreaRange
        local tf = (isCallableMember(camp, "GetTransform") and camp:GetTransform()) or camp.Transform
        local cloc = tf and (tf.Translation or tf.Location)
        local ploc = game.valid(context.pawn) and context.pawn.K2_GetActorLocation and context.pawn:K2_GetActorLocation() or nil
        local dist = -1
        if cloc and ploc and util.isFiniteNumber(cloc.X) and util.isFiniteNumber(ploc.X) then
            local dx, dy = ploc.X - cloc.X, ploc.Y - cloc.Y
            dist = math.sqrt(dx * dx + dy * dy)
        end
        local inSrv = "n/a"
        local insideArr = camp.PlayerUIdsExistsInsideInServer
        local nIn = safeLen(insideArr)
        if nIn ~= nil then
            inSrv = "false(n=" .. tostring(nIn) .. ")"
            for i = 1, math.min(nIn, 64) do
                local uid = game.guid(unwrapParam(insideArr[i]))
                if uid and uid == gctx.localPlayerUId then
                    inSrv = "true(n=" .. tostring(nIn) .. ")"
                    break
                end
            end
        end
        out[#out + 1] = ("campGeo=[distPawn=%.0f,range=%s,inServer=%s]"):format(dist, tostring(rng), tostring(inSrv))
    end)

    -- Include both validChests AND any guild chests filtered out by validateChestForSharing
    -- so diagnostics never hide why a chest's materials were excluded.
    local diagChests = {}
    local seenDiagIds = {}
    for _, rec in ipairs(validChests) do
        seenDiagIds[rec.id] = true
        diagChests[#diagChests + 1] = { id = rec.id, homeCampId = rec.homeCampId, chest = rec.chest, eligible = true }
    end
    local rawAllChests = callFindAllOf(context, "PalMapObjectItemChestModel")
    local rawN = math.min(safeLen(rawAllChests) or 0, MAX_SCAN_LIST)
    for i = 1, rawN do
        pcall(function()
            local ch = rawAllChests[i]
            if not game.valid(ch) then return end
            local cid = ch.GetInstanceId and game.guid(ch:GetInstanceId()) or nil
            local hcid = ch.GetBaseCampIdBelongTo and game.guid(ch:GetBaseCampIdBelongTo()) or nil
            if cid and hcid and campsById[hcid] and not seenDiagIds[cid] then
                seenDiagIds[cid] = true
                diagChests[#diagChests + 1] = { id = cid, homeCampId = hcid, chest = ch, eligible = false }
            end
        end)
    end

    local chestHits = {}
    for _, rec in ipairs(diagChests) do
        pcall(function()
            local cm = rec.chest:GetItemContainerModule()
            local cont = game.valid(cm) and cm:GetContainer() or nil
            if not game.valid(cont) then return end
            local slots = cont.ItemSlotArray
            local slen = math.min(safeLen(slots) or 0, 512)
            local found = {}
            for s = 1, slen do
                pcall(function()
                    local slot = unwrapParam(slots[s])
                    if not game.valid(slot) then return end
                    local iid = slot.ItemId and game.name(slot.ItemId.StaticId)
                    local cnt = tonumber(slot.StackCount) or 0
                    if iid and wantItems[iid] and cnt > 0 then
                        found[iid] = (found[iid] or 0) + cnt
                    end
                end)
            end
            if next(found) ~= nil then
                local cls = readFullName(rec.chest) or "?"
                cls = cls:match("^([^%s]+)") or cls
                local usage = cm.UsageType
                local pwd = false
                pcall(function()
                    local pm = isCallableMember(rec.chest, "GetPasswordLockModule") and rec.chest:GetPasswordLockModule() or nil
                    if game.valid(pm) then
                        if isCallableMember(pm, "GetLockState") then
                            pwd = pm:GetLockState()
                        elseif pm.LockState ~= nil then
                            pwd = pm.LockState
                        end
                    end
                end)
                local secVal = "n/a"
                pcall(function()
                    local sm = isCallableMember(rec.chest, "GetGuildSecurityModule") and rec.chest:GetGuildSecurityModule() or nil
                    if game.valid(sm) and isCallableMember(sm, "CheckGuildSecurityAccess") and gctx.localPlayerUIdRaw ~= nil then
                        secVal = tostring(sm:CheckGuildSecurityAccess(gctx.localPlayerUIdRaw))
                    end
                end)
                local supVal = "n/a"
                pcall(function()
                    local supMod = isCallableMember(rec.chest, "GetProductionSupplySourceModule") and rec.chest:GetProductionSupplySourceModule() or nil
                    if game.valid(supMod) then
                        if isCallableMember(supMod, "IsProductionSupplyEnabled") then
                            supVal = tostring(supMod:IsProductionSupplyEnabled())
                        elseif supMod.bProductionSupplyEnabled ~= nil then
                            supVal = tostring(supMod.bProductionSupplyEnabled)
                        end
                    end
                end)
                local inTargetSt = (stByChest[rec.id] ~= nil)
                local cTypeVal = stTypeByChest[rec.id]
                local fParts = {}
                for k, v in pairs(found) do fParts[#fParts + 1] = k .. ":" .. v end
                table.sort(fParts)
                chestHits[#chestHits + 1] = ("%s(%s,elig=%s,home=%s,u=%s,pwd=%s,sec=%s,sup=%s,inTargetSt=%s,type=%s,st=[%s],sk=[%s],has={%s})"):format(
                    rec.id:sub(1, 6), cls, tostring(rec.eligible),
                    rec.homeCampId == targetCampId and "LOCAL" or rec.homeCampId:sub(1, 6),
                    tostring(usage), tostring(pwd),
                    tostring(secVal), tostring(supVal),
                    tostring(inTargetSt), tostring(cTypeVal),
                    tostring(stByChest[rec.id] or "NONE"),
                    tostring(skByChest[rec.id] or "NONE"),
                    table.concat(fParts, ","))
            end
        end)
    end
    out[#out + 1] = "chests=[" .. table.concat(chestHits, "; ") .. "]"
    return table.concat(out, " | ")
end

-- ---------------------------------------------------------------------------
-- Native Hook Handlers (all GameThread, re-entrancy protected, pcall-guarded)
-- ---------------------------------------------------------------------------

local function fetchLiveContext()
    if type(state.getContext) ~= "function" then return nil end
    local ok, ctx = pcall(state.getContext)
    if ok and type(ctx) == "table" then return ctx end
    return nil
end

local function eventIds(model)
    local ok, id, home = pcall(function()
        return game.guid(model:GetInstanceId()), game.guid(model:GetBaseCampIdBelongTo())
    end)
    if ok then return id, home end
end

local function updateHome(id, homeCampId)
    if state.eligibleHomes[id] == homeCampId then return end
    state.eligibleHomes[id] = homeCampId
    state.chests = countKeys(state.eligibleHomes)
end

local function onStorageAvailableHook(selfParam, modelParam)
    if state.injecting or not effectiveEnabled() then return end
    local model = unwrapParam(modelParam)
    local source = unwrapParam(selfParam)
    if not game.valid(model) or not game.valid(source) then
        notifyDirty("chest_available")
        return
    end

    local ctx = fetchLiveContext()
    local gctx = resolveScope(ctx)
    if not gctx then
        notifyDirty("chest_available")
        return
    end

    local campsById, campIds, storages, stacks = getLiveTargets(ctx, gctx)
    local rec, rejected = validateChestForSharing(gctx, campsById, model)
    if not rec then
        -- Permission may have changed, or the POST event may precede registration.
        if rejected then
            local id, home = eventIds(model)
            if id and sameObject(source, storages[home]) then updateHome(id, nil) end
        else
            scheduleBackfill()
        end
        notifyDirty("chest_available")
        return
    end
    if not storages[rec.homeCampId] then
        scheduleBackfill()
        notifyDirty("chest_available")
        return
    end
    if not sameObject(source, storages[rec.homeCampId]) then return end
    if getRetiredCamps(gctx, campsById)[rec.homeCampId] then return end
    state.unavailableChests[rec.id] = nil
    local home = readHomeRows(source)
    if not homeAccepts(home, rec.id) then
        updateHome(rec.id, nil)
        if not home.ready or home.rows[rec.id] == nil then scheduleBackfill() end
        notifyDirty("chest_available")
        return
    end
    local chests = { rec }
    local confirmed = true
    for _, campId in ipairs(campIds) do
        local _, _, err = syncCampLinks(STORAGE_LINK, campId, storages[campId], chests)
        if err or not storages[campId] then confirmed = false end
        syncCampLinks(STACK_LINK, campId, stacks[campId], chests)
    end
    if confirmed then updateHome(rec.id, rec.homeCampId) end
    notifyDirty("chest_available")
end

local function onStorageUnavailableHook(selfParam, modelParam)
    if state.injecting or (not effectiveEnabled() and not hasOwnedLinks()) then return end
    local model = unwrapParam(modelParam)
    local source = unwrapParam(selfParam)
    if not game.valid(model) or not game.valid(source) then
        notifyDirty("chest_unavailable")
        return
    end

    local ctx = fetchLiveContext()
    local gctx = resolveScope(ctx)
    if not gctx then
        notifyDirty("chest_unavailable")
        return
    end
    local chestId, homeCampId = eventIds(model)
    local sourceOwner = readModuleOwnerCampId(source)
    if not chestId or not homeCampId then
        notifyDirty("chest_unavailable")
        return
    end
    if sourceOwner ~= nil and sourceOwner ~= homeCampId then
        -- Foreign camp dropped an injected chest (e.g., stream/fast-travel/reload):
        -- never unregister from other camps, just mark dirty for guild camps / tracked links.
        local isGuildForeign = (state.knownStorages[sourceOwner] ~= nil)
            or (state.injected[sourceOwner] ~= nil and state.injected[sourceOwner][chestId] ~= nil)
        if effectiveEnabled() and isGuildForeign then
            notifyDirty("foreign_link_dropped")
        end
        return
    end
    local campsById, _, storages, stacks = getLiveTargets(ctx, gctx)
    if not campsById[homeCampId] then return end
    if not sameObject(source, storages[homeCampId]) then
        local isGuildStorage = false
        for _, st in pairs(storages) do
            if sameObject(source, st) then
                isGuildStorage = true
                break
            end
        end
        if effectiveEnabled() and isGuildStorage then
            notifyDirty("foreign_link_dropped")
        end
        return
    end

    state.unavailableChests[chestId] = model
    updateHome(chestId, nil)
    local pending = cleanOwnedLinks(storages, stacks, {}, true, { id = chestId, model = model })
    if pending then
        updateCleanup(true, nowClock())
        state.lastError = "cleanup_pending"
    end
    notifyDirty("chest_unavailable")
end

local function onCreateBaseCampHook(_selfParam, _baseCampIdParam)
    if state.injecting or not effectiveEnabled() then return end
    scheduleBackfill()
    notifyDirty("create_base_camp")
    local ctx = fetchLiveContext()
    if ctx then
        pcall(M.reconcile, ctx, "create_base_camp")
    end
end

local function isLiveCollector(context, source)
    if not game.valid(source) then return false end
    local collector = context.objectCollector
    if not game.valid(collector) then
        local ok, live = pcall(function()
            local utility = StaticFindObject("/Script/Pal.Default__PalUtility")
            if game.valid(utility) then return utility:GetPalObjectCollector(context.pc) end
        end)
        if not ok then return false end
        collector = live
    end
    return sameObject(source, collector)
end

local function onRemoveBaseCampHook(selfParam, baseCampIdParam)
    if state.injecting or not hasOwnedLinks() then return end
    local ctx = fetchLiveContext()
    local gctx = resolveScope(ctx)
    if not gctx or not isLiveCollector(ctx, unwrapParam(selfParam)) then return end
    local rawId = unwrapParam(baseCampIdParam)
    local campId = game.guid(rawId)
    if not campId then return end
    state.removingCamps[campId] = game.copyGuid(rawId)

    if effectiveEnabled() then
        M.reconcile(ctx, "remove_base_camp")
        -- The UFunction hook can run before the manager clears its model.
        state.dirty = true
    else
        local now = nowClock()
        state.lastError = unregisterAllInjected(ctx, now)
    end
    notifyDirty("remove_base_camp")
end

local function onEnterBaseCampHook(_selfParam, baseCampModelParam)
    if not effectiveEnabled() then return end
    local campModel = unwrapParam(baseCampModelParam)
    local campId = nil
    if game.valid(campModel) then
        pcall(function() campId = game.guid(campModel:GetId()) end)
    end
    local needsSync = state.dirty
        or #state.pendingTimers > 0
        or (campId ~= nil and not game.valid(state.knownStorages[campId]))
    if not needsSync and campId ~= nil then
        local linksOk = M.verifyCampLinks(nil, campId)
        if not linksOk then needsSync = true end
    end
    if not needsSync then return end
    local ctx = fetchLiveContext()
    if ctx then
        pcall(M.reconcile, ctx, "enter_base_camp")
    else
        state.dirty = true
    end
end

local function onOpenBuildMenuHook(_selfParam)
    if not effectiveEnabled() then return end
    local ctx = fetchLiveContext()
    local campId = ctx and ctx.currentCamp or nil
    local missingForeignLinks = campId ~= nil
        and state.chests > 0
        and countKeys(state.knownStorages) > 1
        and (not state.injected[campId] or next(state.injected[campId]) == nil)
    local needsSync = state.dirty
        or #state.pendingTimers > 0
        or (campId ~= nil and not game.valid(state.knownStorages[campId]))
        or missingForeignLinks
    if not needsSync and campId ~= nil then
        local linksOk = M.verifyCampLinks(ctx, campId)
        if not linksOk then needsSync = true end
    end
    if not needsSync then return end
    if ctx then
        pcall(M.reconcile, ctx, "open_build_menu")
    else
        state.dirty = true
    end
end

HOOK_SPECS = {
    { key = "storageAvailable", path = HOOK_PATHS.storageAvailable, fn = onStorageAvailableHook, phase = "post" },
    { key = "storageUnavailable", path = HOOK_PATHS.storageUnavailable, fn = onStorageUnavailableHook, phase = "post" },
    { key = "campCreate", path = HOOK_PATHS.campCreate, fn = onCreateBaseCampHook, phase = "post" },
    { key = "campRemove", path = HOOK_PATHS.campRemove, fn = onRemoveBaseCampHook, phase = "post" },
    { key = "enterCamp", path = HOOK_PATHS.enterCamp, fn = onEnterBaseCampHook, phase = "post" },
    -- OnOpenMenu MUST run as a PRE-hook so missing links are repaired BEFORE vanilla B-menu renders material counts.
    { key = "openBuildMenu", path = HOOK_PATHS.openBuildMenu, fn = onOpenBuildMenuHook, phase = "pre" },
}

local function applyDeps(deps)
    if type(deps) ~= "table" then return end
    if deps.getContext ~= nil then state.getContext = deps.getContext end
    if deps.isEnabled ~= nil then state.isEnabled = deps.isEnabled end
    if deps.onDirty ~= nil then state.onDirty = deps.onDirty end
    if deps.log ~= nil then state.log = deps.log end
    if deps.hookFn ~= nil then state.hookFn = deps.hookFn end
    if deps.findAllOf ~= nil then state.findAllOf = deps.findAllOf end
    if deps.clock ~= nil then state.clock = deps.clock end
    if type(deps.env) == "table" then
        if deps.env.RegisterHook ~= nil then state.hookFn = deps.env.RegisterHook end
        if deps.env.FindAllOf ~= nil then state.findAllOf = deps.env.FindAllOf end
        if deps.env.clock ~= nil then state.clock = deps.env.clock end
    end
end

function M.installHooks(deps)
    applyDeps(deps)
    state.installedHooks = state.installedHooks or {}
    local total = #HOOK_SPECS

    local alreadyCount = 0
    for i = 1, total do
        if state.installedHooks[HOOK_SPECS[i].key] then
            alreadyCount = alreadyCount + 1
        end
    end
    if alreadyCount == total then
        state.hookCount = total
        state.hooksInstalled = true
        return true, {
            alreadyInstalled = true,
            allInstalled = true,
            installed = total,
            total = total,
            hooksActive = true,
            hookCount = total,
            totalHooks = total,
            hooks = state.hookResults,
        }
    end

    local hookFn = state.hookFn or _G.RegisterHook
    if type(hookFn) ~= "function" then
        return false, {
            reason = "RegisterHook_unavailable",
            allInstalled = false,
            installed = alreadyCount,
            total = total,
            hooksActive = alreadyCount > 0,
            hookCount = alreadyCount,
            totalHooks = total,
            hooks = state.hookResults,
        }
    end

    local usePostHook = (state.hookFn == nil and hookFn == _G.RegisterHook)
    local noopPreHook = usePostHook and function() end or nil
    local installedCount = 0
    local results = state.hookResults or {}
    for i = 1, total do
        local spec = HOOK_SPECS[i]
        if state.installedHooks[spec.key] then
            results[spec.key] = true
            installedCount = installedCount + 1
        else
            local ok, err
            if usePostHook and spec.phase == "post" then
                ok, err = pcall(hookFn, spec.path, noopPreHook, spec.fn)
            else
                ok, err = pcall(hookFn, spec.path, spec.fn)
            end
            local succeeded = ok and err ~= false
            results[spec.key] = succeeded and true or tostring(err)
            if succeeded then
                state.installedHooks[spec.key] = true
                installedCount = installedCount + 1
            else
                logMsg("hook failed " .. spec.path .. ": " .. tostring(err))
            end
        end
    end

    local allInstalled = (installedCount == total)
    state.hookCount = installedCount
    state.hookResults = results
    state.hooksInstalled = allInstalled
    return allInstalled, {
        allInstalled = allInstalled,
        installed = installedCount,
        total = total,
        hooksActive = installedCount > 0,
        hookCount = installedCount,
        totalHooks = total,
        hooks = results,
    }
end

return M
