-- Standalone Lua 5.4 regression test suite for v1.0.3 features:
--   Suite 1: Independent Cross-Base Shared Storage (industrial_shared_storage)
--   Suite 2: Building Orders (Vanilla + MOD) & Facility Ordering (industrial_build + industrial_game + industrial_workforce_opt)
--   Suite 3: Multi-Expedition & Multi-Tool Concurrency (industrial_journal + industrial_planner + industrial_workforce_opt + industrial_diagnostics + main.lua)
--   Suite 4: UI Zero-Overlap, Build Modal, 3-Button Footer & Esc Layering (industrial_panel + main.lua)
--   Suite 5: Palworld 1.1 Compatibility & Shared Storage POST-hooks / Live Verification / Native Access Alignment
--
-- Run standalone via:
--   lua54.exe tests/v103_features.lua

package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local game = require("industrial_game")
local util = require("industrial_util")
local journal = require("industrial_journal")
local planner = require("industrial_planner")
local workforceMod = require("industrial_workforce")
local workforceOpt = require("industrial_workforce_opt")
local diagnostics = require("industrial_diagnostics")
local dashboard = require("industrial_dashboard")
local goalMod = require("industrial_goal")
local configMod = require("industrial_config")
local panel = require("industrial_panel")
local i18n = require("industrial_i18n")

local passed, failed = 0, 0
local failures = {}

local function test(label, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        passed = passed + 1
        print("PASS " .. label)
    else
        failed = failed + 1
        failures[#failures + 1] = { label = label, err = err }
        print("FAIL " .. label .. "\n" .. tostring(err))
    end
end

local function equal(actual, expected, msg)
    if actual ~= expected then
        error(((msg and (msg .. ": ") or "") .. "expected %s, got %s"):format(tostring(expected), tostring(actual)), 2)
    end
end

local function contains(haystack, needle, msg)
    if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
        error(((msg and (msg .. ": ") or "") .. "expected %q to contain %q"):format(tostring(haystack), tostring(needle)), 2)
    end
end

local function valid() return true end
local function asName(v) return { ToString = function() return tostring(v) end } end
local function mkGuid(a, b, c, d) return { A = a, B = b or 0, C = c or 0, D = d or 0 } end
local function wrapParam(v) return { get = function() return v end } end

local tempSeq = 0
local function makeTempDir(tag)
    tempSeq = tempSeq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_v103_" .. tostring(tag or "t") .. "_" .. tostring(tempSeq)
    assert(os.execute('mkdir "' .. dir .. '" >NUL 2>&1'), "failed to create temp dir: " .. dir)
    return dir
end

local function removeDir(dir)
    if dir and dir ~= "" then
        os.execute('rmdir /s /q "' .. dir .. '" >NUL 2>&1')
    end
end

local function freshSharedStorage()
    package.loaded["industrial_shared_storage"] = nil
    return require("industrial_shared_storage")
end

local function freshBuildMod()
    package.loaded["industrial_build"] = nil
    return require("industrial_build")
end

-- ===========================================================================
-- Helper: Shared Storage World Fixture (Suite 1)
-- ===========================================================================
local function newSharedStorageFixture(opts)
    opts = opts or {}
    local sharedMod = freshSharedStorage()
    local clockVal = opts.startClock or 10.0
    local guildGuid = mkGuid(900)
    local otherGuildGuid = mkGuid(999)
    local playerGuid = mkGuid(777)
    local otherPlayerGuid = mkGuid(888)
    local authority = opts.authority ~= false
    local hooks = {}
    local dirtyReasons = {}

    local camps = {}
    local chests = {}
    local concreteById = {}
    local parentById = {}

    local function makeStorageModule(campGuid, campId)
        local mod = {
            _valid = true,
            _full = "PalBaseCampModuleItemStorage /Transient.Storage_" .. campId,
            OwnerBaseCampId = campGuid,
            ContainerInfos = {},
            availCalls = {},
            unavailCalls = {},
            throwOnAvail = false,
            reenterHookOnAvail = false,
            IsValid = function(self) return self._valid end,
            GetFullName = function(self) return self._full end,
        }
        function mod:OnAvailableConcreteModel_ServerInternal(chest)
            self.availCalls[#self.availCalls + 1] = chest
            if self.throwOnAvail then
                error("simulated C++ exception in OnAvailableConcreteModel_ServerInternal")
            end
            local cid = chest and chest.GetInstanceId and chest:GetInstanceId() or nil
            if cid then
                self.ContainerInfos[#self.ContainerInfos + 1] = {
                    OwnerMapObjectConcreteModelInstanceId = cid,
                }
            end
            if self.reenterHookOnAvail and hooks.storageAvailable then
                hooks.storageAvailable(wrapParam(self), wrapParam(chest))
            end
        end
        function mod:OnNotAvailableConcreteModel_ServerInternal(chest)
            self.unavailCalls[#self.unavailCalls + 1] = chest
            local cidHex = chest and chest.GetInstanceId and game.guid(chest:GetInstanceId()) or nil
            if cidHex then
                for i = #self.ContainerInfos, 1, -1 do
                    if game.guid(self.ContainerInfos[i].OwnerMapObjectConcreteModelInstanceId) == cidHex then
                        table.remove(self.ContainerInfos, i)
                    end
                end
            end
        end
        return mod
    end

    local function makeStackInfoModule(campGuid, campId)
        local mod = {
            _valid = true,
            _full = "PalBaseCampModuleItemStackInfo /Transient.StackInfo_" .. campId,
            OwnerBaseCampId = campGuid,
            ItemStackRepInfoArray = { Items = {} },
            availCalls = {},
            unavailCalls = {},
            IsValid = function(self) return self._valid end,
            GetFullName = function(self) return self._full end,
        }
        function mod:OnAvailableConcreteModel(chest)
            self.availCalls[#self.availCalls + 1] = chest
            local cid = chest and chest.GetInstanceId and chest:GetInstanceId() or nil
            if cid then
                self.ItemStackRepInfoArray.Items[#self.ItemStackRepInfoArray.Items + 1] = {
                    MapObjectConcreteModelInstanceId = cid,
                }
            end
        end
        function mod:OnNotAvailableConcreteModel(chest)
            self.unavailCalls[#self.unavailCalls + 1] = chest
            local cidHex = chest and chest.GetInstanceId and game.guid(chest:GetInstanceId()) or nil
            if cidHex then
                local items = self.ItemStackRepInfoArray.Items
                for i = #items, 1, -1 do
                    if game.guid(items[i].MapObjectConcreteModelInstanceId) == cidHex then
                        table.remove(items, i)
                    end
                end
            end
        end
        return mod
    end

    local function addCamp(num, campOpts)
        campOpts = campOpts or {}
        local campGuid = mkGuid(num)
        local campId = game.guid(campGuid)
        local storage = (not campOpts.omitModules) and makeStorageModule(campGuid, campId) or nil
        local stackInfo = (not campOpts.omitModules) and makeStackInfoModule(campGuid, campId) or nil
        local camp = {
            _valid = true,
            _active = true,
            id = campId,
            guid = campGuid,
            bTemporary = campOpts.temporary == true,
            ModuleArray = {},
            storage = storage,
            stackInfo = stackInfo,
            IsValid = function(self) return self._valid end,
            IsAvailable = function(self) return self._valid and self._active end,
            GetId = function(self) return self.guid end,
            GetGroupIdBelongTo = function() return campOpts.otherGuild and otherGuildGuid or guildGuid end,
        }
        if storage and not campOpts.viaFindAllOnly then
            camp.ModuleArray[#camp.ModuleArray + 1] = storage
        end
        if stackInfo and not campOpts.viaFindAllOnly then
            camp.ModuleArray[#camp.ModuleArray + 1] = stackInfo
        end
        camps[#camps + 1] = camp
        return camp
    end

    local function attachModulesToCamp(camp)
        if not camp.storage then
            camp.storage = makeStorageModule(camp.guid, camp.id)
        end
        if not camp.stackInfo then
            camp.stackInfo = makeStackInfoModule(camp.guid, camp.id)
        end
        camp.ModuleArray = { camp.storage, camp.stackInfo }
    end

    local function addChest(camp, num, chestOpts)
        chestOpts = chestOpts or {}
        local instGuid = mkGuid(num)
        local instId = game.guid(instGuid)
        local modelGuid = mkGuid(num + 10000)
        local container = {
            _valid = true,
            bIsGuildChestContainer = chestOpts.guildChest == true,
            IsValid = function(self) return self._valid end,
        }
        local chest = {
            _valid = true,
            id = instId,
            guid = instGuid,
            bDisposed = chestOpts.disposed == true,
            PrivateLockPlayerUId = chestOpts.privateOwner,
            IsValid = function(self) return self._valid end,
            GetInstanceId = function() return instGuid end,
            GetModelInstanceId = function() return modelGuid end,
            GetBaseCampIdBelongTo = function() return camp.guid end,
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return container end }
            end,
        }
        local parent = {
            _valid = true,
            IsValid = function(self) return self._valid end,
            BuildProcess = {
                IsValid = valid,
                IsCompleted = function() return chestOpts.unfinished ~= true end,
            },
        }
        concreteById[instId] = chestOpts.unregistered and nil or chest
        parentById[game.guid(modelGuid)] = parent
        chests[#chests + 1] = chest

        -- Home camp naturally knows its own chest when completed & valid (unless preRegistered == false)
        if chestOpts.preRegistered ~= false and camp.storage and not chestOpts.disposed and not chestOpts.unfinished then
            camp.storage.ContainerInfos[#camp.storage.ContainerInfos + 1] = {
                OwnerMapObjectConcreteModelInstanceId = instGuid,
            }
        end
        if chestOpts.preRegistered ~= false and camp.stackInfo and not chestOpts.disposed and not chestOpts.unfinished then
            camp.stackInfo.ItemStackRepInfoArray.Items[#camp.stackInfo.ItemStackRepInfoArray.Items + 1] = {
                MapObjectConcreteModelInstanceId = instGuid,
            }
        end
        return chest
    end

    local guildObj = {
        IsValid = valid,
        GetId = function() return guildGuid end,
    }
    setmetatable(guildObj, {
        __index = function(_, k)
            if k == "BaseCampIds" then
                local ids = {}
                for _, c in ipairs(camps) do
                    if c._active then ids[#ids + 1] = c.guid end
                end
                return ids
            end
        end,
    })

    local baseManager = {
        IsValid = valid,
        TryGetModel = function(_, g, out)
            local target = game.guid(g)
            for _, c in ipairs(camps) do
                if c._active and c.id == target then
                    out.OutModel = c
                    return true
                end
            end
            return false
        end,
    }
    local mapManager = {
        IsValid = valid,
        FindConcreteModel = function(_, g)
            return concreteById[game.guid(g)]
        end,
        FindModel = function(_, g)
            return parentById[game.guid(g)]
        end,
    }
    local pc = {
        IsValid = valid,
        HasAuthority = function() return authority end,
        GetPlayerUId = function() return playerGuid end,
    }
    local playerState = {
        IsValid = valid,
        GuildBelongTo = guildObj,
    }

    local function findAllOf(cls)
        if cls == "PalMapObjectItemChestModel" then
            return chests
        elseif cls == "PalBaseCampModuleItemStorage" then
            local list = {}
            for _, c in ipairs(camps) do
                if c._active and c.storage then list[#list + 1] = c.storage end
            end
            return list
        elseif cls == "PalBaseCampModuleItemStackInfo" then
            local list = {}
            for _, c in ipairs(camps) do
                if c._active and c.stackInfo then list[#list + 1] = c.stackInfo end
            end
            return list
        end
        return {}
    end

    local ctx = {
        pc = pc,
        playerState = playerState,
        baseManager = baseManager,
        mapManager = mapManager,
        guild = game.guid(guildGuid),
        playerId = game.guid(playerGuid),
        objectCollector = { IsValid = valid },
        currentCamp = nil,
        findAllOf = findAllOf,
    }

    local function hookFn(path, cb)
        if path:find("OnAvailableConcreteModel_ServerInternal", 1, true) then
            hooks.storageAvailable = cb
        elseif path:find("OnNotAvailableConcreteModel_ServerInternal", 1, true) then
            hooks.storageUnavailable = cb
        elseif path:find("OnCreateBaseCampModel_ServerInternal", 1, true) then
            hooks.campCreate = cb
        elseif path:find("OnRemoveBaseCampModel_ServerInternal", 1, true) then
            hooks.campRemove = cb
        elseif path:find("OnEnterBaseCamp", 1, true) then
            hooks.enterCamp = cb
        elseif path:find("OnOpenMenu", 1, true) then
            hooks.openBuildMenu = cb
        end
    end

    local enabledFlag = true
    local okHooks, infoHooks = sharedMod.installHooks({
        getContext = function() return ctx end,
        isEnabled = function() return enabledFlag end,
        onDirty = function(reason) dirtyReasons[#dirtyReasons + 1] = reason end,
        hookFn = hookFn,
        findAllOf = findAllOf,
        clock = function() return clockVal end,
    })
    assert(okHooks and infoHooks.hookCount == 6, "expected all 6 shared storage hooks installed")

    return {
        mod = sharedMod,
        ctx = ctx,
        hooks = hooks,
        dirtyReasons = dirtyReasons,
        camps = camps,
        chests = chests,
        addCamp = addCamp,
        attachModulesToCamp = attachModulesToCamp,
        addChest = addChest,
        playerGuid = playerGuid,
        otherPlayerGuid = otherPlayerGuid,
        setAuthority = function(v) authority = v end,
        setEnabledFlag = function(v) enabledFlag = v end,
        setClock = function(v) clockVal = v end,
        advanceClock = function(dt) clockVal = clockVal + dt end,
        hasContainer = function(camp, chest)
            for _, info in ipairs(camp.storage.ContainerInfos) do
                if game.guid(info.OwnerMapObjectConcreteModelInstanceId) == chest.id then
                    return true
                end
            end
            return false
        end,
        hasStackInfo = function(camp, chest)
            for _, item in ipairs(camp.stackInfo.ItemStackRepInfoArray.Items) do
                if game.guid(item.MapObjectConcreteModelInstanceId) == chest.id then
                    return true
                end
            end
            return false
        end,
    }
end

-- ===========================================================================
-- SUITE 1: Independent Cross-Base Shared Storage
-- ===========================================================================

test("S1.1 Brand-new camp with 0 chests receives older camps' chests via reconcile, OnCreateBaseCamp (+0.25s/+1.2s timers), OnEnterBaseCamp & OnOpenMenu", function()
    local f = newSharedStorageFixture()
    local campA = f.addCamp(1)
    local chestA1 = f.addChest(campA, 101)
    local chestA2 = f.addChest(campA, 102)

    -- 1) Initial reconcile with 1 camp: 0 foreign injections
    local st0 = f.mod.reconcile(f.ctx, "init")
    equal(st0.camps, 1)
    equal(st0.chests, 2)
    equal(st0.addedNow, 0)
    equal(st0.injectedLinks, 0)

    -- 2) Brand-new Camp B created with 0 chests AND ModuleArray initially delayed (common in UE4 spawn lifecycle)
    local campB = f.addCamp(2, { omitModules = true })
    f.hooks.campCreate(wrapParam({}), wrapParam(campB.guid))
    -- Immediate reconcile could not inject into Camp B yet because storage module wasn't ready
    equal(f.mod.getStatus().injectedLinks, 0)

    -- Modules finish spawning before +0.25s deferred timer fires
    f.attachModulesToCamp(campB)
    f.advanceClock(0.26)
    local ticked1, st1 = f.mod.tick(f.ctx, 10.26)
    equal(ticked1, true)
    equal(st1.lastReason, "deferred_new_camp")
    equal(st1.addedNow, 2)
    equal(st1.injectedLinks, 2)
    assert(f.hasContainer(campB, chestA1), "Camp B must receive chestA1")
    assert(f.hasContainer(campB, chestA2), "Camp B must receive chestA2")
    assert(f.hasStackInfo(campB, chestA1), "Camp B stackInfo must receive chestA1")
    assert(f.hasStackInfo(campB, chestA2), "Camp B stackInfo must receive chestA2")
    equal(#campA.storage.availCalls, 0, "Camp A must never receive its own chests")

    -- +1.2s second deferred timer fires and is idempotent (0 double-injections)
    f.setClock(11.30)
    local ticked2, st2 = f.mod.tick(f.ctx, 11.30)
    equal(ticked2, true)
    equal(st2.lastReason, "deferred_new_camp")
    equal(st2.addedNow, 0)
    equal(st2.skippedExisting, 2)

    -- 3) Brand-new Camp C discovered via OnEnterBaseCamp (0 chests)
    local campC = f.addCamp(3)
    f.hooks.enterCamp(wrapParam({}), wrapParam(campC))
    assert(f.hasContainer(campC, chestA1), "Camp C must receive chestA1 on OnEnterBaseCamp")
    assert(f.hasContainer(campC, chestA2), "Camp C must receive chestA2 on OnEnterBaseCamp")
    equal(f.mod.getStatus().injectedLinks, 4)

    -- 4) Brand-new Camp D discovered via OnOpenMenu (0 chests, player currently inside Camp D)
    local campD = f.addCamp(4)
    f.ctx.currentCamp = campD.id
    f.hooks.openBuildMenu(wrapParam({}))
    assert(f.hasContainer(campD, chestA1), "Camp D must receive chestA1 on OnOpenMenu")
    assert(f.hasContainer(campD, chestA2), "Camp D must receive chestA2 on OnOpenMenu")
    equal(f.mod.getStatus().injectedLinks, 6)
end)

test("S1.2 ContainerInfos deduplication prevents double-injection across repeated reconciles", function()
    local f = newSharedStorageFixture()
    local campA = f.addCamp(1)
    local campB = f.addCamp(2)
    local chestA1 = f.addChest(campA, 111)

    -- Pre-populate Camp B's ContainerInfos with chestA1 as if already registered
    campB.storage.ContainerInfos[#campB.storage.ContainerInfos + 1] = {
        OwnerMapObjectConcreteModelInstanceId = chestA1.guid,
    }
    local st1 = f.mod.reconcile(f.ctx, "dedup1")
    equal(st1.addedNow, 0)
    equal(st1.skippedExisting, 1)
    equal(#campB.storage.availCalls, 0)

    -- Add chestA2 not yet in Camp B -> injected once, then skipped on 2nd reconcile
    local chestA2 = f.addChest(campA, 112)
    local st2 = f.mod.reconcile(f.ctx, "dedup2")
    equal(st2.addedNow, 1)
    equal(st2.skippedExisting, 1)
    equal(#campB.storage.availCalls, 1)

    local st3 = f.mod.reconcile(f.ctx, "dedup3")
    equal(st3.addedNow, 0)
    equal(st3.skippedExisting, 2)
    equal(#campB.storage.availCalls, 1)
    assert(f.hasContainer(campB, chestA2))
end)

test("S1.3 Chest added/destroyed hooks propagate across same-guild camps, block recursion, and recover injecting guard if C++ throws", function()
    local f = newSharedStorageFixture()
    local campA = f.addCamp(1)
    local campB = f.addCamp(2)
    local campC = f.addCamp(3)
    f.mod.reconcile(f.ctx, "init")

    -- Simulate C++ re-entering storageAvailable hook during injection -> must NOT infinitely recurse
    campB.storage.reenterHookOnAvail = true
    local chestA1 = f.addChest(campA, 121)
    f.hooks.storageAvailable(wrapParam(campA.storage), wrapParam(chestA1))
    equal(#campB.storage.availCalls, 1, "re-entrancy guard must stop recursive injection")
    equal(#campC.storage.availCalls, 1)
    equal(#campA.storage.availCalls, 0)
    campB.storage.reenterHookOnAvail = false

    -- Simulate C++ throwing during injection on Camp B -> injecting guard MUST reset!
    campB.storage.throwOnAvail = true
    local chestA2 = f.addChest(campA, 122)
    f.hooks.storageAvailable(wrapParam(campA.storage), wrapParam(chestA2))
    equal(#campB.storage.availCalls, 2) -- attempted & threw
    equal(#campC.storage.availCalls, 2) -- Camp C still succeeded because guard reset!
    campB.storage.throwOnAvail = false

    -- Subsequent reconcile succeeds for Camp B (proving injecting guard is false)
    local stAfterThrow = f.mod.reconcile(f.ctx, "after_throw")
    equal(stAfterThrow.addedNow, 1)
    assert(f.hasContainer(campB, chestA2))

    -- Destroy chestA1 via storageUnavailable hook -> unregisters from B and C, never touches A
    f.hooks.storageUnavailable(wrapParam(campA.storage), wrapParam(chestA1))
    equal(#campB.storage.unavailCalls, 1)
    equal(#campC.storage.unavailCalls, 1)
    equal(#campA.storage.unavailCalls, 0)
    assert(not f.hasContainer(campB, chestA1))
    assert(not f.hasContainer(campC, chestA1))
    assert(f.hasContainer(campA, chestA1), "home camp must never be unregistered by foreign cleanup")
end)

test("S1.4 Camp removal cleans up foreign links cleanly without touching remaining home chests", function()
    local f = newSharedStorageFixture()
    local campA = f.addCamp(1)
    local campB = f.addCamp(2)
    local campC = f.addCamp(3)
    local chestA1 = f.addChest(campA, 131)
    local chestB1 = f.addChest(campB, 132)
    local st = f.mod.reconcile(f.ctx, "init")
    equal(st.injectedLinks, 4) -- A1->B, A1->C, B1->A, B1->C

    -- Remove Camp A
    campA._active = false
    f.hooks.campRemove(wrapParam(f.ctx.objectCollector), wrapParam(campA.guid))
    assert(not f.hasContainer(campB, chestA1), "Camp B must unregister removed Camp A's chest")
    assert(not f.hasContainer(campC, chestA1), "Camp C must unregister removed Camp A's chest")
    assert(f.hasContainer(campB, chestB1), "Camp B must keep its own home chest")
    assert(f.hasContainer(campC, chestB1), "Camp C must keep surviving Camp B's chest")
    equal(f.mod.getStatus().injectedLinks, 1) -- only B1->C remains
end)

test("S1.5 setEnabled(false) unregisters ONLY foreign injected chests and NEVER unregisters home-camp chests", function()
    local f = newSharedStorageFixture()
    local campA = f.addCamp(1)
    local campB = f.addCamp(2)
    local chestA1 = f.addChest(campA, 141)
    local chestB1 = f.addChest(campB, 142)

    local stOn = f.mod.reconcile(f.ctx, "init")
    equal(stOn.injectedLinks, 2)
    assert(f.hasContainer(campA, chestB1))
    assert(f.hasContainer(campB, chestA1))

    f.setEnabledFlag(false)
    local stOff = f.mod.setEnabled(false, f.ctx)
    equal(stOff.enabled, false)
    equal(stOff.injectedLinks, 0)
    -- Home chests untouched
    assert(f.hasContainer(campA, chestA1), "Camp A home chest must remain registered")
    assert(f.hasContainer(campB, chestB1), "Camp B home chest must remain registered")
    -- Foreign chests removed
    assert(not f.hasContainer(campA, chestB1), "Camp A foreign chest must be removed")
    assert(not f.hasContainer(campB, chestA1), "Camp B foreign chest must be removed")
    equal(#campA.storage.unavailCalls, 1)
    equal(campA.storage.unavailCalls[1], chestB1)
    equal(#campB.storage.unavailCalls, 1)
    equal(campB.storage.unavailCalls[1], chestA1)

    -- Re-enabling restores links cleanly
    f.setEnabledFlag(true)
    local stReOn = f.mod.setEnabled(true, f.ctx)
    equal(stReOn.enabled, true)
    equal(stReOn.injectedLinks, 2)
end)

test("S1.6 Filters out disposed, unfinished, GuildChest, foreign private lock, temporary camp, and non-authority clients", function()
    local f = newSharedStorageFixture()
    local campA = f.addCamp(1)
    local campB = f.addCamp(2)
    local campTemp = f.addCamp(3, { temporary = true })
    local campOtherGuild = f.addCamp(4, { otherGuild = true })

    local chestValid = f.addChest(campA, 151)
    local chestOwnPrivate = f.addChest(campA, 152, { privateOwner = f.playerGuid })
    local chestDisposed = f.addChest(campA, 153, { disposed = true })
    local chestUnfinished = f.addChest(campA, 154, { unfinished = true })
    local chestGuild = f.addChest(campA, 155, { guildChest = true })
    local chestForeignLock = f.addChest(campA, 156, { privateOwner = f.otherPlayerGuid })
    local chestTempCamp = f.addChest(campTemp, 157)
    local chestOtherGuild = f.addChest(campOtherGuild, 158)

    local st = f.mod.reconcile(f.ctx, "filter_check")
    equal(st.camps, 2, "temporary & other-guild camps must be excluded")
    equal(st.chests, 2, "only normal & own-private chests are eligible")
    assert(f.hasContainer(campB, chestValid))
    assert(f.hasContainer(campB, chestOwnPrivate))
    assert(not f.hasContainer(campB, chestDisposed))
    assert(not f.hasContainer(campB, chestUnfinished))
    assert(not f.hasContainer(campB, chestGuild))
    assert(not f.hasContainer(campB, chestForeignLock))
    assert(not f.hasContainer(campB, chestTempCamp))
    assert(not f.hasContainer(campB, chestOtherGuild))
    equal(#campTemp.storage.availCalls, 0)
    equal(#campOtherGuild.storage.availCalls, 0)

    -- Non-authority client must fail closed with "not_authority"
    local fClient = newSharedStorageFixture({ authority = false })
    local c1 = fClient.addCamp(1)
    local c2 = fClient.addCamp(2)
    fClient.addChest(c1, 161)
    local stClient = fClient.mod.reconcile(fClient.ctx, "client")
    equal(stClient.lastError, "not_authority")
    equal(stClient.injectedLinks, 0)
    equal(#c2.storage.availCalls, 0)
end)

test("S1.7 reset() clears cached UObject refs & injected maps cleanly on LoadMapPreHook", function()
    local f = newSharedStorageFixture()
    local campA = f.addCamp(1)
    local campB = f.addCamp(2)
    f.addChest(campA, 171)
    equal(f.mod.reconcile(f.ctx, "init").injectedLinks, 1)

    f.mod.reset()
    local st = f.mod.getStatus()
    equal(st.camps, 0)
    equal(st.chests, 0)
    equal(st.injectedLinks, 0)
    equal(st.lastReason, "reset")

    -- Calling setEnabled(false) after reset must NOT invoke stale storage UObjects
    f.mod.setEnabled(false, nil)
    equal(#campB.storage.unavailCalls, 0)
end)

test("S1.8 Disable retries storage and stack unlink until absence is confirmed", function()
    local f = newSharedStorageFixture()
    local a, b = f.addCamp(1), f.addCamp(2)
    local chest = f.addChest(a, 181)
    equal(f.mod.reconcile(f.ctx, "init").injectedLinks, 1)

    local removeStorage = b.storage.OnNotAvailableConcreteModel_ServerInternal
    local removeStack = b.stackInfo.OnNotAvailableConcreteModel
    b.storage.OnNotAvailableConcreteModel_ServerInternal = function() error("temporary failure") end
    b.stackInfo.OnNotAvailableConcreteModel = function() end
    f.setEnabledFlag(false)
    local disabled = f.mod.setEnabled(false, f.ctx)
    equal(disabled.cleanupPending, true)
    equal(disabled.injectedLinks, 1)
    equal(disabled.lastError, "cleanup_pending")
    assert(f.hasContainer(b, chest))
    assert(f.hasStackInfo(b, chest))

    equal(f.mod.tick(f.ctx, 10.5), false, "failed cleanup must wait for its retry interval")
    b.storage.OnNotAvailableConcreteModel_ServerInternal = removeStorage
    local ticked, stackPending = f.mod.tick(f.ctx, 11)
    equal(ticked, true)
    equal(stackPending.injectedLinks, 0)
    equal(stackPending.cleanupPending, true, "StackInfo-only work must remain pending")
    assert(not f.hasContainer(b, chest))
    assert(f.hasStackInfo(b, chest))

    b.stackInfo.OnNotAvailableConcreteModel = removeStack
    f.setClock(12)
    local tickedAgain, after = f.mod.tick(f.ctx, 12)
    equal(tickedAgain, true)
    equal(after.cleanupPending, false)
    assert(not f.hasStackInfo(b, chest))
    assert(f.hasContainer(a, chest))
    assert(f.hasStackInfo(a, chest))
end)

test("S1.9 Missing camps and unreadable registries retain ownership without guessing", function()
    local f = newSharedStorageFixture()
    local a, b = f.addCamp(1), f.addCamp(2)
    local chest = f.addChest(a, 191)
    local storageRows = b.storage.ContainerInfos
    local stackRows = b.stackInfo.ItemStackRepInfoArray.Items
    b.storage.ContainerInfos = nil
    b.stackInfo.ItemStackRepInfoArray.Items = nil
    equal(f.mod.reconcile(f.ctx, "not_loaded").injectedLinks, 0)
    equal(#b.storage.availCalls, 0, "an unreadable registry cannot prove this add is needed")
    equal(#b.stackInfo.availCalls, 0)
    b.storage.ContainerInfos = storageRows
    b.stackInfo.ItemStackRepInfoArray.Items = stackRows
    equal(f.mod.reconcile(f.ctx, "loaded").injectedLinks, 1)

    b._active = false
    equal(f.mod.reconcile(f.ctx, "target_missing").injectedLinks, 1)
    f.setEnabledFlag(false)
    local disabled = f.mod.setEnabled(false, f.ctx)
    equal(disabled.cleanupPending, true)
    equal(disabled.injectedLinks, 1)
    equal(#b.storage.unavailCalls, 0)
    b._active = true
    f.setClock(11)
    local _, cleaned = f.mod.tick(f.ctx, 11)
    equal(cleaned.cleanupPending, false)
    assert(not f.hasContainer(b, chest))
    assert(not f.hasStackInfo(b, chest))
end)

test("S1.10 Cleanup stays in its original scope and preserves pre-existing rows", function()
    local f = newSharedStorageFixture()
    f.ctx.world = "WorldA"
    local a, b = f.addCamp(1), f.addCamp(2)
    local owned = f.addChest(a, 201)
    local existing = f.addChest(a, 202)
    b.storage.ContainerInfos[1] = { OwnerMapObjectConcreteModelInstanceId = existing.guid }
    b.stackInfo.ItemStackRepInfoArray.Items[1] = { MapObjectConcreteModelInstanceId = existing.guid }
    equal(f.mod.reconcile(f.ctx, "init").injectedLinks, 1)

    local other = {}
    for k, v in pairs(f.ctx) do other[k] = v end
    other.world = "WorldB"
    f.setEnabledFlag(false)
    local ignored = f.mod.setEnabled(false, other)
    equal(ignored.lastError, "scope_mismatch")
    equal(ignored.cleanupPending, true)
    equal(#b.storage.unavailCalls, 0)
    equal(#b.stackInfo.unavailCalls, 0)

    local exited = f.mod.reset(f.ctx)
    equal(exited.cleanupPending, false)
    equal(f.mod.getStatus().injectedLinks, 0)
    assert(not f.hasContainer(b, owned))
    assert(not f.hasStackInfo(b, owned))
    assert(f.hasContainer(b, existing))
    assert(f.hasStackInfo(b, existing))
end)

test("S1.11 A foreign target callback cannot remove links from other camps", function()
    local f = newSharedStorageFixture()
    local a, b, c = f.addCamp(1), f.addCamp(2), f.addCamp(3)
    local chest = f.addChest(a, 211)
    equal(f.mod.reconcile(f.ctx, "init").injectedLinks, 2)
    f.hooks.storageUnavailable(wrapParam(b.storage), wrapParam(chest))
    assert(f.hasContainer(c, chest))
    assert(f.hasStackInfo(c, chest))
    equal(#c.storage.unavailCalls, 0)
    equal(#c.stackInfo.unavailCalls, 0)

    a._active = false
    f.hooks.campRemove(wrapParam({ IsValid = function() return true end }), wrapParam(a.guid))
    assert(f.hasContainer(c, chest), "a different collector must not retire the camp")
    assert(f.hasStackInfo(c, chest))
end)

-- ===========================================================================
-- Helper: Build Module Fixture (Suite 2)
-- ===========================================================================
local function newBuildFixture(opts)
    opts = opts or {}
    local buildMod = freshBuildMod()
    local authority = opts.authority ~= false
    local epoch = 1000
    local clk = 10.0
    local hooks = {}
    local buildRpcCalls = {}
    local cancelRpcCalls = {}
    local manualPlacementCalls = {}
    local forEachRowCalled = false
    local playerInventory = opts.playerInventory or {}
    local unlocked = opts.unlocked or {
        WorkBench = true,
        Furnace = true,
        MOD_HyperForge = true,
        BlueprintBench = true,
    }
    local denied = opts.denied or { DeniedBench = true }

    local buildRows = opts.buildRows or {
        WorkBench = {
            MapObjectId = asName("WorkBench"),
            TypeA = 0, TypeB = 1, SortId = 10,
            Material1_Id = asName("Wood"), Material1_Count = 10,
            Material2_Id = asName("Stone"), Material2_Count = 5,
            InstallMaxNumInBaseCamp = 0,
            RequiredBuildWorkAmount = 100,
        },
        Furnace = {
            MapObjectId = asName("Furnace"),
            TypeA = 0, TypeB = 2, SortId = 20,
            Material1_Id = asName("Wood"), Material1_Count = 20,
            Material2_Id = asName("Stone"), Material2_Count = 50,
            Material3_Id = asName("FlameOrgan"), Material3_Count = 3,
            Material4_Id = asName("Wood"), Material4_Count = 5, -- duplicate slot merges to 25 Wood
            InstallMaxNumInBaseCamp = 2,
            RequiredBuildWorkAmount = 200,
        },
        MOD_HyperForge = {
            MapObjectId = asName("MOD_HyperForge"),
            TypeA = 0, TypeB = 2, SortId = 9500,
            Material1_Id = asName("Ingot"), Material1_Count = 10,
            InstallMaxNumInBaseCamp = 0,
            RequiredBuildWorkAmount = 150,
        },
        BlueprintBench = {
            MapObjectId = asName("BlueprintBench"),
            TypeA = 0, TypeB = 3, SortId = 30,
            Material1_Id = asName("Ingot"), Material1_Count = 5,
            BlueprintItemID = asName("BP_SecretBench"),
            InstallMaxNumInBaseCamp = 0,
        },
        DevOnlyStruct = {
            MapObjectId = asName("DevOnlyStruct"),
            TypeA = 0, TypeB = 1, SortId = 40,
        },
        PalStorage = {
            MapObjectId = asName("PalStorage"),
            TypeA = 1, TypeB = 1, SortId = 1,
        },
        NoSpawnObj = {
            MapObjectId = asName("NoSpawnObj"),
            TypeA = 4, TypeB = 1, SortId = 50,
        },
        DeniedBench = {
            MapObjectId = asName("DeniedBench"),
            TypeA = 0, TypeB = 1, SortId = 60,
        },
        DismantleTab = {
            MapObjectId = asName("DismantleTab"),
            TypeA = 10, TypeB = 1, SortId = 70,
        },
    }
    local mapRows = opts.mapRows or {
        WorkBench = { bInDevelop = false },
        Furnace = { bInDevelop = false },
        MOD_HyperForge = { bInDevelop = false, BlueprintClassName = asName("/Game/Mods/HyperForge/BP_ModHyperForge") },
        BlueprintBench = { bInDevelop = false },
        DevOnlyStruct = { bInDevelop = true },
        PalStorage = { bInDevelop = false },
        NoSpawnObj = { bInDevelop = false },
        DeniedBench = { bInDevelop = false },
    }

    local buildAccess = {
        IsValid = valid,
        ForEachRow = function()
            forEachRowCalled = true
            error("DataTable:ForEachRow MUST NEVER BE CALLED")
        end,
        GetRowNames = function()
            local list = {}
            for k in pairs(buildRows) do list[#list + 1] = asName(k) end
            table.sort(list, function(a, b) return a:ToString() < b:ToString() end)
            return list
        end,
        BP_FindRow = function(_, fn, out)
            local row = buildRows[fn:ToString()]
            if not row then
                if type(out) == "table" then out.bResult = false end
                return nil
            end
            if type(out) == "table" then out.bResult = true end
            return row
        end,
    }
    local mapAccess = {
        IsValid = valid,
        ForEachRow = function()
            forEachRowCalled = true
            error("DataTable:ForEachRow MUST NEVER BE CALLED")
        end,
        BP_FindRow = function(_, fn, out)
            local row = mapRows[fn:ToString()]
            if not row then
                if type(out) == "table" then out.bResult = false end
                return nil
            end
            if type(out) == "table" then out.bResult = true end
            return row
        end,
    }

    local guildGuid = mkGuid(900)
    local campGuid = mkGuid(1)
    local campId = game.guid(campGuid)
    local mapObjects = {}
    local mapObjList = {}

    local function addMapObject(num, objOpts)
        objOpts = objOpts or {}
        local g = mkGuid(num)
        local idHex = game.guid(g)
        local workGuid = objOpts.workGuid or mkGuid(num + 5000)
        local work = {
            IsValid = valid,
            GetId = function() return workGuid end,
            GetProgressRate = function() return objOpts.progress or 0.25 end,
            AssignLocations = objOpts.maxWorkers and (function()
                local t = {}
                for i = 1, objOpts.maxWorkers do t[i] = {} end
                return t
            end)() or { {}, {} },
            AssignRepInfoArray = {
                Items = objOpts.assignedWorkers and (function()
                    local items = {}
                    for _, palGuid in ipairs(objOpts.assignedWorkers) do
                        items[#items + 1] = {
                            WorkAssign = {
                                IsValid = valid,
                                IsAssigned = function() return true end,
                                GetAssignedIndividualId = function() return { InstanceId = palGuid } end,
                            },
                        }
                    end
                    return items
                end)() or {},
            },
        }
        local model = {
            IsValid = valid,
            BuildObjectId = asName(objOpts.buildId or "WorkBench"),
            MapObjectMasterDataId = asName(objOpts.masterId or objOpts.buildId or "WorkBench"),
            InitialTransformCache = {
                Translation = objOpts.location or { X = 0, Y = 0, Z = 0 },
            },
            MeshBoxBounds = objOpts.bounds or {
                Min = { X = -100, Y = -100, Z = 0 },
                Max = { X = 100, Y = 100, Z = 100 },
            },
            BuildProcess = {
                IsValid = valid,
                IsCompleted = function() return objOpts.completed ~= false end,
                GetWorkProgress = function() return work end,
            },
        }
        mapObjects[idHex] = model
        mapObjList[#mapObjList + 1] = { InstanceId = g }
        return idHex, g, model
    end

    local campModel = {
        IsValid = valid,
        GetId = function() return campGuid end,
        IsAvailable = function() return true end,
        GetGroupIdBelongTo = function() return guildGuid end,
        GetTransform = function() return { Translation = { X = 1000, Y = 2000, Z = 100 } } end,
        GetRange = function() return 1500 end,
        MapObjectCollection = {
            IsValid = valid,
            MapObjectInstanceIdRepInfoArray = { Items = mapObjList },
        },
    }

    local baseManager = {
        IsValid = valid,
        TryGetModel = function(_, g, out)
            if game.guid(g) == campId then
                out.OutModel = campModel
                return true
            end
            return false
        end,
    }
    local mapManager = {
        IsValid = valid,
        BuildObjectId_PalStorage = asName("PalStorage"),
        CannotPlayerSpawnMapObjectIds = { { Key = asName("NoSpawnObj") } },
        FindModel = function(_, g) return mapObjects[game.guid(g)] end,
    }

    local nextSyncResult = nil
    local playerState
    local playerNet = {
        IsValid = valid,
        RequestBuild_ToServer = function(_, buildId, loc, rot, extra, debugParam)
            buildRpcCalls[#buildRpcCalls + 1] = {
                buildId = type(buildId) == "table" and buildId:ToString() or tostring(buildId),
                location = loc,
                rotation = rot,
                extra = extra,
                debugParam = debugParam,
            }
            if nextSyncResult and hooks.buildResult then
                local code = nextSyncResult
                nextSyncResult = nil
                hooks.buildResult(wrapParam(playerState), wrapParam(code), wrapParam({ InstallLocation = loc, CurrentBuildingNum = 3 }))
            end
        end,
    }
    local mapNet = {
        IsValid = valid,
        RequestBuildCancel_ToServer = function(_, guid)
            cancelRpcCalls[#cancelRpcCalls + 1] = game.guid(guid)
        end,
    }
    local transmitter = {
        IsValid = valid,
        GetPlayer = function() return playerNet end,
        GetMapObject = function() return mapNet end,
    }
    local palUtil = {
        IsValid = valid,
        GetNetworkTransmitter = function() return transmitter end,
    }
    local masterUtil = {
        IsValid = valid,
        GetBuildObjectDataTableAccess = function() return buildAccess end,
        GetMapObjectDataTableAccess = function() return mapAccess end,
    }
    local uiUtil = {
        IsValid = valid,
        GetMapObjectName = function(_, _, fn, out)
            local mapNames = {
                WorkBench = "原始作业台",
                Furnace = "原始熔炉",
                MOD_HyperForge = "MOD 超级熔炉",
                BlueprintBench = "秘传工作台",
            }
            out.outName = asName(mapNames[fn:ToString()] or fn:ToString())
        end,
    }
    local physTraceResult = function(startVec)
        return true, {
            bBlockingHit = true,
            ImpactPoint = { X = startVec.X, Y = startVec.Y, Z = 100 },
            ImpactNormal = { X = 0, Y = 0, Z = 1.0 },
        }
    end
    local physUtil = {
        IsValid = valid,
        LineTraceSingleByPalTraceType = function(_, _ctx, startVec, endVec, traceType, _c, _m, _t, outHit)
            equal(traceType, 3, "must use EPalTraceTypeQuery::vsGroundRayCast (3)")
            local hit, info = physTraceResult(startVec, endVec)
            if hit and info then
                for k, v in pairs(info) do outHit[k] = v end
                return true
            end
            return false
        end,
    }
    local uiBuildModel = {
        IsValid = valid,
        StartBuildObject = function(_, fn)
            manualPlacementCalls[#manualPlacementCalls + 1] = type(fn) == "table" and fn:ToString() or tostring(fn)
        end,
    }
    local staticMap = {
        ["/Script/Pal.Default__PalMasterDataTablesUtility"] = masterUtil,
        ["/Script/Pal.Default__PalUtility"] = palUtil,
        ["/Script/Pal.Default__PalUIUtility"] = uiUtil,
        ["/Script/Pal.Default__PalPhysicsUtility"] = physUtil,
    }

    local techData = {
        IsValid = valid,
        IsUnlockBuildObject = function(_, fn)
            local k = fn:ToString()
            return unlocked[k] == true or k == "DeniedBench"
        end,
        IsDeniedBuildObject = function(_, fn) return denied[fn:ToString()] == true end,
    }
    local invData = {
        IsValid = valid,
        IsExistItem = function(_, fn) return playerInventory[fn:ToString()] == true end,
    }
    local guildObj = {
        IsValid = valid,
        GetId = function() return guildGuid end,
        BaseCampIds = { campGuid },
    }
    playerState = {
        IsValid = valid,
        GuildBelongTo = guildObj,
        GetFullName = function() return "PlayerState BuildFixture" end,
        GetTechnologyData = function() return techData end,
        GetInventoryData = function() return invData end,
    }
    local pc = {
        IsValid = valid,
        HasAuthority = function() return authority end,
    }

    local ctx = {
        pc = pc,
        playerState = playerState,
        baseManager = baseManager,
        mapManager = mapManager,
        guild = game.guid(guildGuid),
        world = "W1",
        playerId = "P1",
        currentCamp = campId,
        staticFindObject = function(path) return staticMap[path] end,
        findFirstOf = function(cls)
            if cls == "PalUIBuildModel" then return uiBuildModel end
            return nil
        end,
    }

    local receivedResults = {}
    local okHook = buildMod.installHooks({
        hookFn = function(path, cb)
            if path:find("ReceiveBuildResult_ToRequestClient", 1, true) then
                hooks.buildResult = cb
            end
        end,
        staticFindObject = ctx.staticFindObject,
        makeFName = asName,
        clock = function() return clk end,
        timeFn = function() return epoch end,
        onBuildResult = function(res) receivedResults[#receivedResults + 1] = res end,
    })
    assert(okHook, "buildMod.installHooks must succeed")

    return {
        mod = buildMod,
        ctx = ctx,
        campId = campId,
        campGuid = campGuid,
        campModel = campModel,
        hooks = hooks,
        buildRpcCalls = buildRpcCalls,
        cancelRpcCalls = cancelRpcCalls,
        manualPlacementCalls = manualPlacementCalls,
        receivedResults = receivedResults,
        addMapObject = addMapObject,
        wasForEachRowCalled = function() return forEachRowCalled end,
        setAuthority = function(v) authority = v end,
        setTraceFn = function(fn) physTraceResult = fn end,
        setNextSyncResult = function(code) nextSyncResult = code end,
        setInventory = function(itemId, has) playerInventory[itemId] = has end,
    }
end

-- ===========================================================================
-- SUITE 2: Building Orders (Vanilla + MOD) & Facility Ordering
-- ===========================================================================

test("S2.1 readBuildCatalog enumerates vanilla+MOD via GetRowNames+BP_FindRow (ZERO ForEachRow), filters dev/Palbox/CannotSpawn/TypeA=10, parses 4 material slots", function()
    local f = newBuildFixture()
    local catalog = f.mod.readBuildCatalog(f.ctx, { forceRefresh = true })
    equal(f.wasForEachRowCalled(), false, "ForEachRow must NEVER be called")

    local byId = {}
    for _, e in ipairs(catalog) do byId[e.buildId] = e end

    assert(byId.WorkBench, "WorkBench should be present")
    assert(byId.Furnace, "Furnace should be present")
    assert(byId.MOD_HyperForge, "MOD_HyperForge should be present")
    assert(byId.BlueprintBench, "BlueprintBench should be present")
    assert(byId.DeniedBench, "DeniedBench present but marked locked")
    equal(byId.DevOnlyStruct, nil, "bInDevelop=true must be filtered out")
    equal(byId.PalStorage, nil, "BuildObjectId_PalStorage must be excluded")
    equal(byId.NoSpawnObj, nil, "CannotPlayerSpawnMapObjectIds must be excluded")
    equal(byId.DismantleTab, nil, "TypeA=10 must be excluded")

    equal(byId.WorkBench.isMod, false)
    equal(byId.WorkBench.unlocked, true)
    equal(byId.WorkBench.label, "原始作业台")
    equal(byId.WorkBench.materials.Wood, 10)
    equal(byId.WorkBench.materials.Stone, 5)

    -- 4 material slots with duplicate Wood merged (20 + 5 = 25)
    equal(byId.Furnace.materials.Wood, 25)
    equal(byId.Furnace.materials.Stone, 50)
    equal(byId.Furnace.materials.FlameOrgan, 3)
    equal(byId.Furnace.maxPerCamp, 2)

    -- MOD detection + Denied override
    equal(byId.MOD_HyperForge.isMod, true)
    equal(byId.MOD_HyperForge.unlocked, true)
    equal(byId.DeniedBench.unlocked, false, "IsDeniedBuildObject must override IsUnlockBuildObject")
    equal(byId.BlueprintBench.blueprintItemId, "BP_SecretBench")
end)

test("S2.2 checkMaterials uses local camp stock when sharedBaseStorage=false and guild-wide stock when sharedBaseStorage=true", function()
    local buildMod = freshBuildMod()
    local snap = {
        stock = { Wood = 25, Stone = 60 },
        campById = {
            c1 = { id = "c1", stock = { Wood = 10, Stone = 10 } },
            c2 = { id = "c2", stock = { Wood = 15, Stone = 50 } },
        },
    }
    local entry = { buildId = "Furnace", materials = { Wood = 25, Stone = 50 } }

    local okLocal, detLocal, missLocal = buildMod.checkMaterials(snap, "c1", entry, false)
    equal(okLocal, false)
    equal(#missLocal, 2)
    equal(detLocal.Wood.available, 10)
    equal(detLocal.Wood.shortage, 15)
    equal(detLocal.Stone.available, 10)
    equal(detLocal.Stone.shortage, 40)

    local okShared, detShared, missShared = buildMod.checkMaterials(snap, "c1", entry, true)
    equal(okShared, true)
    equal(#missShared, 0)
    equal(detShared.Wood.available, 25)
    equal(detShared.Stone.available, 60)
end)

test("S2.3 findBuildTransform succeeds on flat ground, rejects steep slopes, avoids obstacles, and fails closed with terrain_unloaded on raycast miss", function()
    local f = newBuildFixture()

    -- 1) Flat ground succeeds
    local tf, err = f.mod.findBuildTransform(f.ctx, f.campModel, { buildId = "WorkBench" })
    assert(tf ~= nil and err == nil, "flat ground must succeed")
    equal(tf.Location.Z, 100)

    -- 2) Steep slope everywhere (ImpactNormal.Z < 0.85) -> no_open_space
    f.setTraceFn(function(startVec)
        return true, {
            bBlockingHit = true,
            ImpactPoint = { X = startVec.X, Y = startVec.Y, Z = 100 },
            ImpactNormal = { X = 0.7, Y = 0.0, Z = 0.71 },
        }
    end)
    local tfSteep, errSteep = f.mod.findBuildTransform(f.ctx, f.campModel, { buildId = "WorkBench" })
    equal(tfSteep, nil)
    equal(errSteep, "no_open_space")

    -- 3) Obstacle at first spiral ring point -> picks a clear point farther out
    f.setTraceFn(function(startVec)
        return true, {
            bBlockingHit = true,
            ImpactPoint = { X = startVec.X, Y = startVec.Y, Z = 100 },
            ImpactNormal = { X = 0, Y = 0, Z = 1.0 },
        }
    end)
    -- Place an obstacle right on top of the first candidate (tf.Location)
    f.addMapObject(501, {
        buildId = "WorkBench",
        location = { X = tf.Location.X, Y = tf.Location.Y, Z = tf.Location.Z },
        bounds = { Min = { X = -200, Y = -200, Z = 0 }, Max = { X = 200, Y = 200, Z = 100 } },
    })
    local tfAvoid, errAvoid = f.mod.findBuildTransform(f.ctx, f.campModel, { buildId = "WorkBench" })
    assert(tfAvoid ~= nil and errAvoid == nil)
    local dx = tfAvoid.Location.X - tf.Location.X
    local dy = tfAvoid.Location.Y - tf.Location.Y
    assert(math.sqrt(dx * dx + dy * dy) >= 400, "must clear existing obstacle radius + candidate clearance")

    -- 4) Raycast misses everywhere -> terrain_unloaded (fail closed!)
    f.setTraceFn(function() return false, nil end)
    local tfMiss, errMiss = f.mod.findBuildTransform(f.ctx, f.campModel, { buildId = "WorkBench" })
    equal(tfMiss, nil)
    equal(errMiss, "terrain_unloaded")
end)

test("S2.4 requestBuild ALWAYS passes bNotConsumeMaterials=false, enforces authority/unlock/maxPerCamp/blueprint/materials/beforeRequest & maps ReceiveBuildResult codes", function()
    local f = newBuildFixture()
    local snap = {
        stock = { Wood = 50, Stone = 100, FlameOrgan = 10, Ingot = 20 },
        camps = { { id = f.campId, guid = f.campGuid } },
        campById = { [f.campId] = { id = f.campId, guid = f.campGuid, stock = { Wood = 50, Stone = 100, FlameOrgan = 10, Ingot = 20 } } },
    }
    local catalog = f.mod.readBuildCatalog(f.ctx, { forceRefresh = true })
    local byId = {}
    for _, e in ipairs(catalog) do byId[e.buildId] = e end

    -- Authority guard
    f.setAuthority(false)
    local okAuth, codeAuth = f.mod.requestBuild(f.ctx, snap, f.campId, byId.WorkBench)
    equal(okAuth, false); equal(codeAuth, "authority")
    f.setAuthority(true)

    -- Unlock guard
    local okLock, codeLock = f.mod.requestBuild(f.ctx, snap, f.campId, byId.DeniedBench)
    equal(okLock, false); equal(codeLock, "locked")

    -- Blueprint guard (missing -> rejected; present in player inv -> allowed)
    local okBp1, codeBp1 = f.mod.requestBuild(f.ctx, snap, f.campId, byId.BlueprintBench)
    equal(okBp1, false); equal(codeBp1, "no_blueprint")
    f.setInventory("BP_SecretBench", true)

    -- beforeRequest rejection aborts BEFORE RPC
    local preCalled = false
    local okPre, codePre = f.mod.requestBuild(f.ctx, snap, f.campId, byId.BlueprintBench, function()
        preCalled = true
        return false, "audit_rejected"
    end)
    equal(preCalled, true)
    equal(okPre, false)
    equal(codePre, "before_request_rejected")
    equal(#f.buildRpcCalls, 0)

    -- Successful build with synchronous native code 62 (Success)
    f.setNextSyncResult(62)
    local okSub, codeSub, _, metaSub = f.mod.requestBuild(f.ctx, snap, f.campId, byId.BlueprintBench, function(tf)
        assert(tf and tf.Location)
        return true
    end)
    equal(okSub, true)
    equal(codeSub, "success")
    equal(metaSub.nativeResult.rawResult, 62)
    equal(#f.buildRpcCalls, 1)
    equal(f.buildRpcCalls[1].buildId, "BlueprintBench")
    equal(f.buildRpcCalls[1].debugParam.bNotConsumeMaterials, false, "HARD INVARIANT: bNotConsumeMaterials MUST be false")

    -- Native error codes via ReceiveBuildResult_ToRequestClient: 17, 28, 58
    for _, tc in ipairs({
        { raw = 17, code = "not_enough_materials" },
        { raw = 28, code = "overlap" },
        { raw = 58, code = "floating" },
    }) do
        f.setNextSyncResult(tc.raw)
        local okErr, codeErr = f.mod.requestBuild(f.ctx, snap, f.campId, byId.WorkBench, function() return true end)
        equal(okErr, false)
        equal(codeErr, tc.code)
        equal(f.mod.getLastBuildResult().rawResult, tc.raw)
    end

    -- maxPerCamp enforcement (Furnace has maxPerCamp = 2)
    f.addMapObject(601, { buildId = "Furnace" })
    f.addMapObject(602, { buildId = "Furnace" })
    local okMax, codeMax = f.mod.requestBuild(f.ctx, snap, f.campId, byId.Furnace)
    equal(okMax, false)
    equal(codeMax, "exceed_max_in_camp")

    -- Materials enforcement
    local poorSnap = {
        stock = { Wood = 1 },
        camps = { { id = f.campId, guid = f.campGuid } },
        campById = { [f.campId] = { id = f.campId, guid = f.campGuid, stock = { Wood = 1 } } },
    }
    local okMat, codeMat = f.mod.requestBuild(f.ctx, poorSnap, f.campId, byId.WorkBench)
    equal(okMat, false)
    equal(codeMat, "not_enough_materials")
end)

test("S2.5 cancelBuild invokes RequestBuildCancel_ToServer and startManualPlacement invokes UPalUIBuildModel:StartBuildObject", function()
    local f = newBuildFixture()
    local siteId, siteGuid = f.addMapObject(701, { buildId = "Furnace", completed = false, progress = 0.35 })

    -- Cancel by explicit guid
    local okC1, codeC1 = f.mod.cancelBuild(f.ctx, siteId, siteGuid)
    equal(okC1, true); equal(codeC1, "canceled")
    equal(#f.cancelRpcCalls, 1)
    equal(f.cancelRpcCalls[1], siteId)

    -- Cancel by resolving instanceId from readBuildSites
    local okC2, codeC2 = f.mod.cancelBuild(f.ctx, siteId, nil)
    equal(okC2, true); equal(codeC2, "canceled")
    equal(#f.cancelRpcCalls, 2)
    equal(f.cancelRpcCalls[2], siteId)

    -- Non-authority cannot cancel
    f.setAuthority(false)
    local okC3, codeC3 = f.mod.cancelBuild(f.ctx, siteId, siteGuid)
    equal(okC3, false); equal(codeC3, "authority")
    f.setAuthority(true)

    -- Manual placement handoff
    local okM, codeM = f.mod.startManualPlacement(f.ctx, "MOD_HyperForge")
    equal(okM, true); equal(codeM, "started")
    equal(#f.manualPlacementCalls, 1)
    equal(f.manualPlacementCalls[1], "MOD_HyperForge")
end)

test("S2.6 readBuildSites scans unfinished BuildProcess sites; workforceOpt dispatches Handcraft (suit=5) Pals & releases with build_completed", function()
    local f = newBuildFixture()
    local unfinishedId = f.addMapObject(801, { buildId = "Furnace", completed = false, progress = 0.25, maxWorkers = 2 })
    f.addMapObject(802, { buildId = "WorkBench", completed = true, progress = 1.0 })

    local snap = {
        camps = { { id = f.campId, guid = f.campGuid } },
        campById = { [f.campId] = { id = f.campId, guid = f.campGuid } },
        stations = {}, gatherers = {}, ranches = {}, generators = {},
    }
    local sites = f.mod.readBuildSites(f.ctx, snap.camps, snap)
    equal(#sites, 1, "completed BuildProcess must be excluded")
    equal(sites[1].id, unfinishedId)
    equal(sites[1].progress, 0.25)
    equal(sites[1].maxWorkers, 2)
    assert(sites[1].workId ~= nil and sites[1].workGuid ~= nil)

    -- Workforce optimizer dispatches Handcraft (suit=5) Pal to the unfinished site
    local palGuid = mkGuid(901)
    local palKey = game.guid(palGuid)
    local wf = {
        readable = true,
        camps = {
            [f.campId] = {
                {
                    instKey = palKey,
                    idTable = { InstanceId = palGuid },
                    name = "Anubis",
                    suitabilities = { [5] = 4, [7] = 3 },
                    san = 95, hunger = 90,
                    isFixed = false, dead = false, sick = false,
                },
            },
        },
    }
    local modManaged = {}
    local optState = {}
    local plan1 = workforceOpt.dispatchPlan(snap, wf, modManaged, optState, { now = 100, maxPerTick = 4 })
    equal(#plan1.assigns, 1, "must dispatch Handcraft Pal to build site")
    equal(plan1.assigns[1].kind, "build")
    equal(plan1.assigns[1].suit, 5)
    equal(plan1.assigns[1].stationId, unfinishedId)
    equal(plan1.assigns[1].instKey, palKey)

    -- Record managed assignment and then complete the site (removed from snapshot.buildSites)
    modManaged[palKey] = {
        kind = "build",
        stationId = unfinishedId,
        workId = sites[1].workId,
        workGuid = sites[1].workGuid,
        camp = f.campId,
        assignedAt = 100,
    }
    snap.buildSites = {}
    local plan2 = workforceOpt.dispatchPlan(snap, wf, modManaged, optState, { now = 110, maxPerTick = 4 })
    equal(#plan2.unassigns, 1, "completed build site must release managed Pal")
    equal(plan2.unassigns[1].instKey, palKey)
    equal(plan2.unassigns[1].reason, "build_completed")
end)

test("S2.7 game.setMultiProductMode & game.setFarmCrop handle struct unwrapping, unchanged short-circuit, and fail-closed guards", function()
    local savedFind = _G.StaticFindObject
    local savedConstruct = _G.StaticConstructObject
    local savedFindAll = _G.FindAllOf
    local savedFName = _G.FName

    local okRun, errRun = pcall(function()
        game.resetCaches()
        _G.FName = asName
        local authority = true
        local multiCalls = {}
        local curMode = "Product_Stone"
        local multiModel = {
            IsValid = valid,
            GetCurrentProductId = function() return asName(curMode) end,
            RequestChangeProductMode = function(_, fn)
                local v = fn:ToString()
                multiCalls[#multiCalls + 1] = v
                curMode = v
            end,
        }

        local curCrop = "Crop_Berry"
        local canSelectCrop = true
        local farmSelectCalls, farmReqCalls = {}, 0
        local farmGuid = mkGuid(444)
        local farmModel = {
            IsValid = valid,
            GetInstanceId = function() return farmGuid end,
            GetCurrentCropDataId = function() return asName(curCrop) end,
        }
        local farmUi = {
            IsValid = valid,
            OwnerModel = nil,
            _selected = nil,
            SelectCropDataId = function(self, fn)
                self._selected = fn:ToString()
                farmSelectCalls[#farmSelectCalls + 1] = self._selected
            end,
            CanRequestSelectCrop = function() return canSelectCrop end,
            RequestSelectCrop = function(self)
                farmReqCalls = farmReqCalls + 1
                curCrop = self._selected
            end,
        }

        local itemProductAccess = {
            IsValid = valid,
            BP_FindRow = function(_, fn, out)
                local map = { Product_Stone = "Stone", Product_Ore = "Ore" }
                local pid = map[fn:ToString()]
                if not pid then out.bResult = false; return nil end
                out.bResult = true
                return { Product_Id = asName(pid) }
            end,
        }
        local farmCropAccess = {
            IsValid = valid,
            BP_FindRow = function(_, fn, out)
                local map = { Crop_Berry = "Berries", Crop_Wheat = "Wheat" }
                local cid = map[fn:ToString()]
                if not cid then out.bResult = false; return nil end
                out.bResult = true
                return { CropItemId = asName(cid) }
            end,
        }
        local masterUtil = {
            IsValid = valid,
            GetItemProductDataTableAccess = function() return itemProductAccess end,
            GetFarmCropDataTableAccess = function() return farmCropAccess end,
        }
        _G.StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterUtil end
            if path == "/Script/Pal.PalUIMapObjectFarmBlockRecipeModel" then return { IsValid = valid } end
            return nil
        end
        _G.StaticConstructObject = function() return farmUi end
        _G.FindAllOf = function(cls)
            if cls == "PalUIMapObjectFarmBlockRecipeModel" then return {} end
            return {}
        end

        local ctx = {
            pc = { IsValid = valid, HasAuthority = function() return authority end },
            mapManager = { IsValid = valid, FindConcreteModel = function() return nil end },
        }
        local gatherer = { id = "g1", model = multiModel, kind = "multi_product" }
        local farm = { id = game.guid(farmGuid), model = farmModel, kind = "farm" }

        -- Multi-product: already-equal short-circuit
        local okSame, _, stSame = game.setMultiProductMode(ctx, gatherer, "Product_Stone")
        equal(okSame, true); equal(stSame, "unchanged"); equal(#multiCalls, 0)

        -- Multi-product: switch succeeds & resolves item via ItemProductData
        local okSw, _, stSw = game.setMultiProductMode(ctx, gatherer, "Product_Ore")
        equal(okSw, true); equal(stSw, "confirmed")
        equal(#multiCalls, 1); equal(multiCalls[1], "Product_Ore")
        equal(gatherer.productItem, "Ore")

        -- Multi-product: non-authority fails closed
        authority = false
        local okAuthM = game.setMultiProductMode(ctx, gatherer, "Product_Stone")
        equal(okAuthM, false); equal(#multiCalls, 1)
        authority = true

        -- Farm crop: already-equal short-circuit
        local okFSame, _, stFSame = game.setFarmCrop(ctx, farm, "Crop_Berry")
        equal(okFSame, true); equal(stFSame, "unchanged"); equal(farmReqCalls, 0)

        -- Farm crop: CanRequestSelectCrop() == false fails closed (NEVER calls RequestSelectCrop)
        canSelectCrop = false
        local okFDeny = game.setFarmCrop(ctx, farm, "Crop_Wheat")
        equal(okFDeny, false); equal(farmReqCalls, 0)
        canSelectCrop = true

        -- Farm crop: switch succeeds & resolves item via FarmCropData
        local okFSw, _, stFSw = game.setFarmCrop(ctx, farm, "Crop_Wheat")
        equal(okFSw, true); equal(stFSw, "confirmed")
        equal(farmUi.OwnerModel, farmModel)
        equal(farmReqCalls, 1)
        equal(farm.productItem, "Wheat")

        -- Farm crop: non-authority fails closed
        authority = false
        local okFAuth = game.setFarmCrop(ctx, farm, "Crop_Berry")
        equal(okFAuth, false); equal(farmReqCalls, 1)
    end)

    _G.StaticFindObject = savedFind
    _G.StaticConstructObject = savedConstruct
    _G.FindAllOf = savedFindAll
    _G.FName = savedFName
    if not okRun then error(errRun, 0) end
end)

test("S2.8 game.snapshot unwraps FPalDataTableRowName_ItemProductData { Key = ... } structs for multi-product modes and selectable farm crops", function()
    local savedFind = _G.StaticFindObject
    local savedFindAll = _G.FindAllOf
    local savedFName = _G.FName

    local okRun, errRun = pcall(function()
        game.resetCaches()
        _G.FName = asName
        local guildGuid = mkGuid(900)
        local campGuid = mkGuid(1)
        local campHex = game.guid(campGuid)
        local multiGuid = mkGuid(610)
        local farmGuid = mkGuid(611)

        local multiModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return multiGuid end,
            GetModelInstanceId = function() return multiGuid end,
            GetCurrentProductId = function() return asName("Product_Stone") end,
            GetAvailableModes = function()
                return {
                    { ProductId = { Key = asName("Product_Stone") } },
                    { ProductId = { Key = asName("Product_Ore") } },
                }
            end,
            bIsWorkable = true,
        }
        local farmModel = {
            IsValid = valid,
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return farmGuid end,
            GetModelInstanceId = function() return farmGuid end,
            GetCurrentCropDataId = function() return asName("Crop_Berry") end,
            GetCurrentState = function() return 2 end,
            GetAvailableCropDataIds = function()
                return {
                    { Key = asName("Crop_Berry") },
                    { Key = asName("Crop_Wheat") },
                }
            end,
        }
        local campModel = {
            IsValid = valid,
            IsAvailable = valid,
            GetGroupIdBelongTo = function() return guildGuid end,
            GetId = function() return campGuid end,
            GetBaseCampName = function() return asName("FarmBase") end,
        }
        local itemProductAccess = {
            IsValid = valid,
            BP_FindRow = function(_, fn, out)
                local map = { Product_Stone = "Stone", Product_Ore = "Ore" }
                local pid = map[fn:ToString()]
                if not pid then out.bResult = false; return nil end
                out.bResult = true
                return { Product_Id = asName(pid) }
            end,
        }
        local farmCropAccess = {
            IsValid = valid,
            BP_FindRow = function(_, fn, out)
                local map = { Crop_Berry = "Berries", Crop_Wheat = "Wheat" }
                local cid = map[fn:ToString()]
                if not cid then out.bResult = false; return nil end
                out.bResult = true
                return { CropItemId = asName(cid) }
            end,
        }
        local masterUtil = {
            IsValid = valid,
            GetItemProductDataTableAccess = function() return itemProductAccess end,
            GetFarmCropDataTableAccess = function() return farmCropAccess end,
            GetItemRecipeDataTableAccess = function()
                return { IsValid = valid, GetRowNames = function() return {} end, BP_FindRow = function() return nil end }
            end,
        }
        local uiUtil = {
            IsValid = valid,
            GetItemName = function(_, _, fn, out) out.outName = asName(fn:ToString()) end,
        }
        _G.StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterUtil end
            if path == "/Script/Pal.Default__PalUIUtility" then return uiUtil end
            return nil
        end
        _G.FindAllOf = function(cls)
            if cls == "PalMapObjectMultiProductModel" then return { multiModel } end
            if cls == "PalMapObjectFarmBlockV2Model" then return { farmModel } end
            return {}
        end

        local ctx = {
            pc = { IsValid = valid, HasAuthority = valid },
            guild = game.guid(guildGuid),
            currentCamp = campHex,
            playerState = {
                IsValid = valid,
                GuildBelongTo = { IsValid = valid, GetId = function() return guildGuid end, BaseCampIds = { campGuid } },
                GetTechnologyData = function() return { IsValid = valid, IsUnlockCraftRecipe = function() return false end } end,
            },
            baseManager = {
                IsValid = valid,
                TryGetModel = function(_, g, out)
                    if game.guid(g) == campHex then out.OutModel = campModel; return true end
                    return false
                end,
            },
            mapManager = {
                IsValid = valid,
                FindConcreteModel = function(_, g)
                    local id = game.guid(g)
                    if id == game.guid(multiGuid) then return multiModel end
                    if id == game.guid(farmGuid) then return farmModel end
                    return nil
                end,
                FindModel = function() return { IsValid = valid, GroupIdBelongTo = guildGuid } end,
            },
        }

        local snap = game.snapshot(ctx)
        local gMulti, gFarm = nil, nil
        for _, g in ipairs(snap.gatherers or {}) do
            if g.kind == "multi_product" then gMulti = g end
            if g.kind == "farm" then gFarm = g end
        end
        assert(gMulti, "multi_product gatherer must be scanned")
        equal(gMulti.currentProductId, "Product_Stone")
        equal(gMulti.productItem, "Stone")
        equal(#gMulti.availableModes, 2)
        equal(gMulti.availableModes[1].productId, "Product_Stone")
        equal(gMulti.availableModes[1].itemId, "Stone")
        equal(gMulti.availableModes[2].productId, "Product_Ore")
        equal(gMulti.availableModes[2].itemId, "Ore")

        assert(gFarm, "selectable farm must be scanned")
        equal(gFarm.isSelectableCrop, true)
        equal(gFarm.cropDataId, "Crop_Berry")
        equal(gFarm.productItem, "Berries")
        equal(#gFarm.availableCrops, 2)
        equal(gFarm.availableCrops[1].cropId, "Crop_Berry")
        equal(gFarm.availableCrops[1].itemId, "Berries")
        equal(gFarm.availableCrops[2].cropId, "Crop_Wheat")
        equal(gFarm.availableCrops[2].itemId, "Wheat")
    end)

    _G.StaticFindObject = savedFind
    _G.FindAllOf = savedFindAll
    _G.FName = savedFName
    if not okRun then error(errRun, 0) end
end)

-- ===========================================================================
-- Helper: Self-Contained Panel & main.lua End-to-End Harness (Suites 3 & 4)
-- ===========================================================================

local function newPanelHarness()
    if panel.resetCaches then panel.resetCaches() end
    local objs, nextId = {}, 1
    local viewportWidgets = {}
    local widgetSlots = {}
    local log = {}
    local counts = {
        clearChildren = 0,
        staticConstruct = 0,
    }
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
            SetIsFocusable = function(self, f) self._focusable = f end,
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
                for _, existing in ipairs(viewportWidgets) do
                    if existing == self then return end
                end
                viewportWidgets[#viewportWidgets + 1] = self
            end,
            RemoveFromParent = function(self)
                removeValue(viewportWidgets, self)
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
            SlotAsCanvasSlot = function(_, widget) return widgetSlots[widget] or (widget and widget.Slot) or nil end,
            GetAllWidgetsOfClass = function(_, _, outTable)
                for _, w in ipairs(viewportWidgets) do
                    if w._valid then outTable[#outTable + 1] = w end
                end
            end,
            SetEnableCommonUIInput = function(_, _, _, enabled) log[#log + 1] = "CommonUI:" .. tostring(enabled) end,
            SetInputMode_UIOnlyEx = function(_, _, focusWidget, _, flush)
                log[#log + 1] = "UIOnly:" .. tostring(flush)
                if focusWidget and focusWidget.SetKeyboardFocus then focusWidget:SetKeyboardFocus() end
            end,
            SetInputMode_GameOnly = function(_, _, flush) log[#log + 1] = "GameOnly:" .. tostring(flush) end,
            SetInputMode_GameAndUIEx = function(_, _, focusWidget, _, _, flush)
                log[#log + 1] = "GameAndUI:" .. tostring(flush == true)
                if focusWidget and focusWidget.SetKeyboardFocus then focusWidget:SetKeyboardFocus() end
            end,
            SetFocusToGameViewport = function() log[#log + 1] = "FocusViewport"; clearFocus() end,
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

    local function makePC(tag, pawn)
        local path = "/Transient." .. tag
        local pc = {
            _valid = true, bShowMouseCursor = false, bEnableClickEvents = false, bEnableMouseOverEvents = false,
            _pawn = pawn,
            IsValid = function(self) return self._valid end,
            GetFullName = function() return "PalPlayerController " .. path end,
            K2_GetPawn = function(self) return self._pawn end,
            SetIgnoreMoveInput = function(_, v) log[#log + 1] = tag .. "Move:" .. tostring(v) end,
            SetIgnoreLookInput = function(_, v) log[#log + 1] = tag .. "Look:" .. tostring(v) end,
            SetShowMouseCursor = function(self, v) self.bShowMouseCursor = v end,
            FlushPressedKeys = function() log[#log + 1] = tag .. "Flush" end,
        }
        objs[path] = pc
        return pc
    end

    local staticObjects = {
        ["/Script/UMG.UserWidget"] = makeObj("Class_UserWidget", "/Script/UMG.UserWidget"),
        ["/Script/UMG.WidgetTree"] = makeObj("Class_WidgetTree", "/Script/UMG.WidgetTree"),
        ["/Script/UMG.CanvasPanel"] = makeObj("Class_CanvasPanel", "/Script/UMG.CanvasPanel"),
        ["/Script/UMG.Border"] = makeObj("Class_Border", "/Script/UMG.Border"),
        ["/Script/UMG.Button"] = makeObj("Class_Button", "/Script/UMG.Button"),
        ["/Script/UMG.TextBlock"] = makeObj("Class_TextBlock", "/Script/UMG.TextBlock"),
        ["/Script/UMG.EditableTextBox"] = makeObj("Class_EditableTextBox", "/Script/UMG.EditableTextBox"),
        ["/Script/UMG.Default__WidgetLayoutLibrary"] = makeObj("WidgetLayoutLibrary", "/Script/UMG.Default__WidgetLayoutLibrary"),
        ["/Script/UMG.Default__WidgetBlueprintLibrary"] = makeObj("WidgetBlueprintLibrary", "/Script/UMG.Default__WidgetBlueprintLibrary"),
        ["/Script/Pal.Default__PalUIUtility"] = makeObj("PalUIUtility", "/Script/Pal.Default__PalUIUtility"),
    }

    local function staticFind(path)
        return staticObjects[path] or objs[path]
    end
    local function staticConstruct(cls)
        counts.staticConstruct = counts.staticConstruct + 1
        local name = cls._cls:gsub("^Class_", "")
        return makeObj(name)
    end

    local saved = {
        StaticFindObject = _G.StaticFindObject,
        StaticConstructObject = _G.StaticConstructObject,
        FText = _G.FText,
    }
    _G.StaticFindObject = staticFind
    _G.StaticConstructObject = staticConstruct
    _G.FText = function(s) return { v = tostring(s), ToString = function(self) return self.v end } end

    local function activeWidgets()
        local out = {}
        local root = viewportWidgets[1]
        if not root or not root.WidgetTree or not root.WidgetTree.RootWidget then return out end
        local canvas = root.WidgetTree.RootWidget
        for _, slot in ipairs(canvas._slots or {}) do
            if slot._widget and slot._widget._valid and slot._widget._vis ~= 1 then
                out[#out + 1] = slot
            end
        end
        return out
    end

    local function restore()
        _G.StaticFindObject = saved.StaticFindObject
        _G.StaticConstructObject = saved.StaticConstructObject
        _G.FText = saved.FText
        if panel.resetCaches then panel.resetCaches() end
    end

    return {
        log = log,
        counts = counts,
        makePawn = makePawn,
        makePC = makePC,
        activeWidgets = activeWidgets,
        staticFind = staticFind,
        staticConstruct = staticConstruct,
        restore = restore,
    }
end

local function rectsOverlap(a, b)
    return a.x < (b.x + b.w) and (a.x + a.w) > b.x
        and a.y < (b.y + b.h) and (a.y + a.h) > b.y
end

local function assertUiGeometryClean(slots, opts)
    opts = opts or {}
    local minZ = opts.minZ or -1e9
    local maxZ = opts.maxZ or 1e9
    local bounds = opts.bounds or { x1 = 0, y1 = 0, x2 = 1720, y2 = 940 }
    local texts, interactives, editBoxes = {}, {}, {}

    for _, s in ipairs(slots) do
        local z = s.z or 0
        if z >= minZ and z <= maxZ then
            local cls = s._widget._cls or ""
            -- Bounds check (ignore full-screen modal scrim at 0,0,1720,940 when checking inner modal bounds)
            local isScrim = cls == "Border" and s.x == 0 and s.y == 0 and s.w == 1720 and s.h == 940
            if not isScrim then
                assert(s.x >= bounds.x1 and s.y >= bounds.y1
                    and (s.x + s.w) <= bounds.x2 and (s.y + s.h) <= bounds.y2,
                    ("widget %s (%s) out of bounds [%d..%d, %d..%d]: x=%d y=%d w=%d h=%d"):format(
                        cls, tostring(s._widget._text or ""), bounds.x1, bounds.x2, bounds.y1, bounds.y2, s.x, s.y, s.w, s.h))
            end
            if cls == "TextBlock" then
                if tostring(s._widget._text or "") ~= "" then
                    texts[#texts + 1] = s
                end
            elseif cls == "Button" then
                interactives[#interactives + 1] = s
            elseif cls == "EditableTextBox" then
                interactives[#interactives + 1] = s
                editBoxes[#editBoxes + 1] = s
            end
        end
    end

    if opts.forbidEditBox then
        equal(#editBoxes, 0, "Build Modal must contain 0 EditableTextBox widgets")
    end

    for i = 1, #texts do
        for j = i + 1, #texts do
            if rectsOverlap(texts[i], texts[j]) then
                error(("label overlap: %q (%d,%d,%dx%d) overlaps %q (%d,%d,%dx%d)"):format(
                    texts[i]._widget._text, texts[i].x, texts[i].y, texts[i].w, texts[i].h,
                    texts[j]._widget._text, texts[j].x, texts[j].y, texts[j].w, texts[j].h))
            end
        end
    end
    for i = 1, #interactives do
        for j = i + 1, #interactives do
            if rectsOverlap(interactives[i], interactives[j]) then
                error(("interactive overlap: %s (%d,%d,%dx%d) overlaps %s (%d,%d,%dx%d)"):format(
                    interactives[i]._widget._cls, interactives[i].x, interactives[i].y, interactives[i].w, interactives[i].h,
                    interactives[j]._widget._cls, interactives[j].x, interactives[j].y, interactives[j].w, interactives[j].h))
            end
        end
    end
    return { texts = #texts, interactives = #interactives, editBoxes = #editBoxes }
end

-- End-to-end main.lua runtime harness supporting multi-tool, multi-expedition, build modal, and workforce dispatch
local function newMainV103Harness(opts)
    opts = opts or {}
    game.resetCaches()
    if panel.resetCaches then panel.resetCaches() end
    package.loaded["industrial_shared_storage"] = nil
    package.loaded["industrial_build"] = nil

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
        gameStartExpedition = game.startExpedition,
        gameCollectExpeditionReward = game.collectExpeditionReward,
        workforceScan = workforceMod.scanLiveWorkers,
        gameAssignWorker = game.assignWorker,
        gameUnassignWorker = game.unassignWorker,
    }

    local tempBase = makeTempDir("main")
    local scriptsDir = tempBase .. "\\Scripts"
    assert(os.execute('mkdir "' .. scriptsDir .. '" >NUL 2>&1'))

    local ph = newPanelHarness()
    local panelStaticFind = ph.staticFind
    local panelStaticConstruct = ph.staticConstruct

    local fakeClock = 100.0
    local fakeTime = opts.startTime or 1700500000
    local logs = {}
    local keyBinds = {}
    local keyDown = {}
    local loopCb = nil
    local loadMapHook = nil
    local registeredHooks = {}
    local productionOrders = {}
    local buildRpcCalls = {}
    local manualPlacementCalls = {}
    local assignPalCalls = {}
    local unassignPalCalls = {}
    local guildGuid = mkGuid(900)
    local playerGuid = mkGuid(777)

    local world = {
        name = opts.worldName or "V103WORLD",
        guildGuid = guildGuid,
        guildHex = game.guid(guildGuid),
        playerGuid = playerGuid,
        currentCampIndex = 1,
        camps = {},
        stations = {},
        gatherers = {},
        expeditions = {},
        buildRows = opts.buildRows or {
            WorkBench = {
                MapObjectId = asName("WorkBench"),
                TypeA = 0, TypeB = 1, SortId = 10,
                Material1_Id = asName("Wood"), Material1_Count = 5,
            },
            MOD_AutoPress = {
                MapObjectId = asName("MOD_AutoPress"),
                TypeA = 0, TypeB = 2, SortId = 9100,
                Material1_Id = asName("Ingot"), Material1_Count = 5,
            },
        },
        recipes = opts.recipes or {
            refine_ingot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 2 },
        },
        unlocked = opts.unlocked or { refine_ingot = true },
        unlockedBuilds = opts.unlockedBuilds or { WorkBench = true, MOD_AutoPress = true },
        itemNames = opts.itemNames or {
            Ore = "金属矿石", Ingot = "金属锭", Wood = "木材", Stone = "石头",
            Arrow = "箭矢", Paldium = "帕鲁矿碎块", BakedBerry = "烤野莓", Med = "低品质药品",
            Berry = "野莓", Herb = "药草", Soul = "帕鲁之魂", Quartz = "纯水晶",
        },
        stockByCamp = {},
        workforceData = opts.workforceData,
    }

    local slotIdSeq = 50000
    local ticketSeq = 60000
    local function nextGuid()
        ticketSeq = ticketSeq + 1
        return mkGuid(ticketSeq)
    end

    local function makeCamp(idx, name, stockMap)
        local campGuid = mkGuid(idx)
        local campHex = game.guid(campGuid)
        world.stockByCamp[campHex] = stockMap or {}
        local chestGuid = mkGuid(100 + idx)
        local containerGuid = mkGuid(200 + idx)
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
                if k == "ItemSlotArray" then
                    local slots = {}
                    local keys = {}
                    for item in pairs(world.stockByCamp[campHex]) do keys[#keys + 1] = item end
                    table.sort(keys)
                    for _, item in ipairs(keys) do
                        local cnt = world.stockByCamp[campHex][item] or 0
                        if cnt > 0 then
                            local si = #slots
                            slots[si + 1] = {
                                IsValid = valid, StackCount = cnt,
                                ItemId = { StaticId = asName(item) },
                                IsMaxStack = function() return false end,
                                GetSlotId = function()
                                    return { ContainerId = { ID = containerGuid }, SlotIndex = si,
                                        _camp = campHex, _item = item }
                                end,
                            }
                        end
                    end
                    -- Always keep a free slot so collectStationOutput can deposit into chests
                    slots[#slots + 1] = {
                        IsValid = valid, StackCount = 0,
                        ItemId = { StaticId = asName("None") },
                        IsMaxStack = function() return false end,
                        GetSlotId = function() return { ContainerId = { ID = containerGuid }, SlotIndex = #slots } end,
                    }
                    return slots
                end
            end,
        })
        local chestModel = {
            _valid = true, _idA = 100 + idx, _campGuid = campGuid,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return chestGuid end,
            GetModelInstanceId = function() return chestGuid end,
            GetItemContainerModule = function()
                return { IsValid = valid, GetContainer = function() return container end }
            end,
        }
        local baseModel = {
            _valid = true,
            IsValid = function(self) return self._valid end,
            IsAvailable = function(self) return self._valid end,
            GetGroupIdBelongTo = function() return world.guildGuid end,
            GetId = function() return campGuid end,
            GetBaseCampName = function() return asName(name or ("Base" .. idx)) end,
            GetTransform = function() return { Translation = { X = idx * 5000, Y = 0, Z = 100 } } end,
            GetRange = function() return 1500 end,
            MapObjectCollection = { IsValid = valid, MapObjectInstanceIdRepInfoArray = { Items = {} } },
            ModuleArray = {},
        }
        local entry = {
            idx = idx, guid = campGuid, hex = campHex, name = name or ("Base" .. idx),
            base = baseModel, chest = chestModel, container = container,
            containerGuidHex = game.guid(containerGuid), active = true,
        }
        world.camps[#world.camps + 1] = entry
        return entry
    end

    local function addStation(campEntry, idNum, recipeNames, stOpts)
        stOpts = stOpts or {}
        local stGuid = mkGuid(idNum)
        slotIdSeq = slotIdSeq + 1
        local prodContGuid = mkGuid(slotIdSeq)
        local recipeFNames = {}
        for _, r in ipairs(recipeNames or {}) do recipeFNames[#recipeFNames + 1] = asName(r) end
        local prodSlot = {
            _item = stOpts.outputItem or "None",
            _count = stOpts.outputCount or 0,
            _contGuid = prodContGuid,
            IsValid = valid,
            IsMaxStack = function() return false end,
            GetSlotId = function(self) return { ContainerId = { ID = self._contGuid }, SlotIndex = 0, _slotRef = self } end,
        }
        setmetatable(prodSlot, {
            __index = function(self, k)
                if k == "StackCount" then return self._count end
                if k == "ItemId" then return { StaticId = asName(self._item) } end
            end,
        })
        local stModel = {
            _valid = true,
            _idA = idNum,
            _campGuid = campEntry.guid,
            _campHex = campEntry.hex,
            _currentRecipe = stOpts.currentRecipe or "None",
            _remain = stOpts.remain or 0,
            _canTransport = stOpts.canTransport ~= false,
            _prodSlot = prodSlot,
            _workGuid = mkGuid(idNum + 9000),
            _workSuit = stOpts.workSuitability or 5,
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return stGuid end,
            GetModelInstanceId = function() return stGuid end,
            RecipeIds = recipeFNames,
            GetCurrentRecipeId = function(self) return asName(self._currentRecipe) end,
            GetRemainCreateNum = function(self) return self._remain end,
            GetProductSlot = function(self) return self._prodSlot end,
            IsTransportToStorage = function(self) return self._canTransport end,
            GetWorkeeModule = function(self)
                local stSelf = self
                return {
                    IsValid = valid,
                    CannotApproachByWork = function() return false end,
                    GetWorkProgress = function() return nil end,
                    GetWork = function()
                        if stSelf._remain <= 0 then return nil end
                        return {
                            IsValid = valid,
                            CurrentState = 1,
                            GetId = function() return stSelf._workGuid end,
                            GetAssignableFixedType = function() return 0 end,
                            GetWorkSuitability = function() return stSelf._workSuit end,
                            AssignLocations = { {}, {} },
                            AssignRepInfoArray = { Items = {} },
                        }
                    end,
                }
            end,
        }
        world.stations[#world.stations + 1] = stModel
        return stModel
    end

    local function addExpedition(campEntry, idNum, expOpts)
        expOpts = expOpts or {}
        local expGuid = mkGuid(idNum)
        local expModel = {
            _valid = true,
            _idA = idNum,
            _campGuid = campEntry.guid,
            State = expOpts.state or 1,
            TargetMissionId = asName(expOpts.targetMissionId or "None"),
            _missions = expOpts.missions or {},
            IsValid = function(self) return self._valid end,
            GetBaseCampIdBelongTo = function(self) return self._campGuid end,
            GetInstanceId = function() return expGuid end,
            GetModelInstanceId = function() return expGuid end,
            GetCurrentState = function(self) return self.State end,
            GetTargetMissionId = function(self) return self.TargetMissionId end,
        }
        world.expeditions[#world.expeditions + 1] = expModel
        return expModel
    end

    for idx, c in ipairs(opts.camps or { { name = "Alpha", stock = { Ore = 300, Wood = 100, Ingot = 20 } } }) do
        makeCamp(idx, c.name, c.stock)
    end
    for _, st in ipairs(opts.stations or {}) do
        addStation(world.camps[st.camp or 1], st.idNum, st.recipes, st)
    end
    for _, ex in ipairs(opts.expeditions or {}) do
        addExpedition(world.camps[ex.camp or 1], ex.idNum, ex)
    end

    local pawn = ph.makePawn("V103Pawn")
    pawn.K2_GetActorLocation = function() return { X = 5000, Y = 0, Z = 100 } end
    pawn.GetActorForwardVector = function() return { X = 1, Y = 0, Z = 0 } end
    pawn.InsideBaseCampCheckComponent = {
        IsValid = valid,
        NowInsideBaseCampID = world.camps[1].guid,
        GetInsideBaseCampID = function(self) return self.NowInsideBaseCampID end,
    }
    local pc = ph.makePC("V103PC", pawn)
    pc.IsLocalController = valid
    pc.HasAuthority = function() return opts.guest ~= true end
    pc.GetPlayerUId = function() return world.playerGuid end
    pc.IsInputKeyDown = function(_, fkey)
        local kn = fkey and fkey.KeyName and fkey.KeyName.ToString and fkey.KeyName:ToString() or nil
        return kn ~= nil and keyDown[kn] == true
    end

    local gameState = {
        IsValid = valid,
        GetWorldSaveDirectoryName = function() return asName(world.name) end,
    }
    local technology = {
        IsValid = valid,
        IsUnlockCraftRecipe = function(_, fn) return world.unlocked[fn:ToString()] == true end,
        IsDeniedRecipe = function() return false end,
        IsUnlockBuildObject = function(_, fn) return world.unlockedBuilds[fn:ToString()] == true end,
        IsDeniedBuildObject = function() return false end,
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
        GetFullName = function() return "PlayerState V103Harness" end,
        GetTechnologyData = function() return technology end,
        GetPlayerId = function() return 101 end,
    }
    local baseManager = {
        IsValid = valid,
        TryGetModel = function(_, g, out)
            local target = game.guid(g)
            for _, c in ipairs(world.camps) do
                if c.active and c.hex == target then
                    out.OutModel = c.base
                    return true
                end
            end
            return false
        end,
        GetInRangedBaseCamp = function() return world.camps[world.currentCampIndex].base end,
    }
    local mapManager = {
        IsValid = valid,
        FindConcreteModel = function(_, id)
            local target = game.guid(id)
            for _, c in ipairs(world.camps) do
                if c.active and game.guid(c.chest:GetInstanceId()) == target then return c.chest end
            end
            for _, s in ipairs(world.stations) do
                if game.guid(s:GetInstanceId()) == target then return s end
            end
            for _, g in ipairs(world.gatherers) do
                if game.guid(g:GetInstanceId()) == target then return g end
            end
            for _, e in ipairs(world.expeditions) do
                if game.guid(e:GetInstanceId()) == target then return e end
            end
            return nil
        end,
        FindModel = function(_, id)
            for _, model in ipairs(opts.models or {}) do
                if game.guid(id) == game.guid(model.InstanceId) then
                    if not model.unregistered then return model end
                    return nil
                end
            end
            return { IsValid = valid, GroupIdBelongTo = world.guildGuid }
        end,
    }

    local itemNet = {
        IsValid = valid,
        RequestMoveToContainer_ToServer = function(_, _ticket, destId, moves)
            local m = moves and moves[1]
            if m and m.SlotId and m.SlotId._camp then
                local id, source = m.SlotId._item, world.stockByCamp[m.SlotId._camp]
                local dest
                for _, c in ipairs(world.camps) do
                    if c.containerGuidHex == game.guid(destId.ID) then dest = world.stockByCamp[c.hex] end
                end
                assert(dest, "unknown transfer destination")
                if opts.onMove then opts.onMove(id, m.Num, source, dest) end
                if opts.refuseMove then return end
                local n = math.min(m.Num, source[id], opts.stackLimit or m.Num)
                source[id], dest[id] = source[id] - n, (dest[id] or 0) + n
                return
            end
            if not m or not m.SlotId or not m.SlotId._slotRef then return end
            local slot = m.SlotId._slotRef
            local num = math.min(m.Num or 0, slot._count or 0)
            if num <= 0 then return end
            local destHex = game.guid(destId and destId.ID)
            for _, c in ipairs(world.camps) do
                if c.containerGuidHex == destHex then
                    local itemId = slot._item
                    slot._count = slot._count - num
                    if slot._count <= 0 then slot._item = "None" end
                    world.stockByCamp[c.hex][itemId] = (world.stockByCamp[c.hex][itemId] or 0) + num
                    return
                end
            end
        end,
    }
    local playerNet = {
        IsValid = valid,
        RequestBuild_ToServer = function(_, buildId, loc, rot, extra, debugParam)
            buildRpcCalls[#buildRpcCalls + 1] = {
                buildId = type(buildId) == "table" and buildId:ToString() or tostring(buildId),
                location = loc,
                rotation = rot,
                debugParam = debugParam,
            }
            if opts.onBuild then opts.onBuild(buildRpcCalls[#buildRpcCalls]) end
            if not opts.delayBuild and registeredHooks["/Script/Pal.PalPlayerState:ReceiveBuildResult_ToRequestClient"] then
                registeredHooks["/Script/Pal.PalPlayerState:ReceiveBuildResult_ToRequestClient"](
                    wrapParam(playerState), wrapParam(opts.result or (opts.v11 and 63 or 62)),
                    wrapParam({ InstallLocation = loc, CurrentBuildingNum = 1 }))
            end
        end,
    }
    local transmitter = {
        IsValid = valid,
        GetItem = function() return itemNet end,
        GetPlayer = function() return playerNet end,
    }
    local palUtil = {
        IsValid = valid,
        GetLocalPlayerState = function() return playerState end,
        GetBaseCampManager = function() return baseManager end,
        GetMapObjectManager = function() return mapManager end,
        GetNetworkTransmitter = function() return transmitter end,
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
    local buildAccess = {
        IsValid = valid,
        GetRowNames = function()
            local names = {}
            for k in pairs(world.buildRows) do names[#names + 1] = asName(k) end
            table.sort(names, function(a, b) return a:ToString() < b:ToString() end)
            return names
        end,
        BP_FindRow = function(_, fn, out)
            local row = world.buildRows[fn:ToString()]
            if not row then if type(out) == "table" then out.bResult = false end; return nil end
            if type(out) == "table" then out.bResult = true end
            return row
        end,
    }
    local masterUtil = {
        IsValid = valid,
        GetItemRecipeDataTableAccess = function() return recipeAccess end,
        GetBuildObjectDataTableAccess = function() return buildAccess end,
    }
    local uiUtil = {
        IsValid = valid,
        SetEnableCommonUIInput = function(_, _, _, enabled) ph.log[#ph.log + 1] = "CommonUI:" .. tostring(enabled) end,
        IsControlDown_ForUI = function() return false end,
        IsShiftDown_ForUI = function() return false end,
        GetItemName = function(_, _, fn, out) out.outName = asName(world.itemNames[fn:ToString()] or fn:ToString()) end,
        GetMapObjectName = function(_, _, fn, out) out.outName = asName(fn:ToString()) end,
        GetDisplayNickName = function(_, _, fn, _, out) out.OutNickName = asName(fn:ToString()) end,
        GetTeamMissionName = function(_, _, fn, out) out.OutMissionName = asName(fn:ToString()) end,
    }
    local physUtil = {
        IsValid = valid,
        LineTraceSingleByPalTraceType = function(_, _ctx, startVec, _endVec, _tt, _c, _m, _t, outHit)
            if opts.noTerrain then return false end
            outHit.bBlockingHit = true
            outHit.ImpactPoint = { X = startVec.X, Y = startVec.Y, Z = 100 }
            outHit.ImpactNormal = { X = 0, Y = 0, Z = 1.0 }
            return true
        end,
    }
    local uiBuildModel = {
        IsValid = valid,
        StartBuildObject = function(_, fn)
            ph.log[#ph.log + 1] = "StartBuildObject:" .. (type(fn) == "table" and fn:ToString() or tostring(fn))
            manualPlacementCalls[#manualPlacementCalls + 1] = type(fn) == "table" and fn:ToString() or tostring(fn)
        end,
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
            SelectedProductionMode = 0,
            Initialize = function(_, factory) boundFactory = factory end,
            CanStartProduction = function() return 0 end,
            UpdateProductSetting_TransportToStorage = function(self, enabled) self.bCanTransportOut = enabled end,
            StartProduction = function()
                if boundFactory then
                    local rec = world.recipes[settings._id]
                    if rec then
                        for i = 1, 5 do
                            local mid = rec["Material" .. i .. "_Id"]
                            local mcnt = rec["Material" .. i .. "_Count"]
                            if mid and mcnt then
                                local stock = world.stockByCamp[boundFactory._campHex]
                                stock[mid] = math.max(0, (stock[mid] or 0) - mcnt * settings._n)
                            end
                        end
                    end
                    boundFactory._currentRecipe = settings._id
                    boundFactory._remain = settings._n
                    productionOrders[#productionOrders + 1] = {
                        stationId = game.guid(boundFactory:GetInstanceId()),
                        stationNum = boundFactory._idA,
                        recipe = settings._id,
                        batches = settings._n,
                        canTransport = true,
                    }
                end
            end,
        }
    end

    os.clock = function() return fakeClock end
    os.time = function() return fakeTime end
    _G.print = function(msg) logs[#logs + 1] = tostring(msg) end
    _G.Key = {
        LEFT_MOUSE_BUTTON = 1, F10 = 10, F = 20, G = 21,
        F4 = 22, R = 23, ESCAPE = 24, SPACE_BAR = 25,
    }
    _G.ModifierKey = { CONTROL = 1, SHIFT = 2 }
    _G.FName = asName
    _G.RegisterHook = function(sig, cb)
        if sig == "/Script/Pal.PalHUDInGame:TickWorldHUDs" then
            error("use keybind+loop mode in test harness")
        end
        if opts.onHook then opts.onHook(sig) end
        registeredHooks[sig] = cb
        return 1, 2
    end
    _G.RegisterKeyBind = function(key, modsOrCb, maybeCb)
        keyBinds[key] = type(modsOrCb) == "function" and modsOrCb or maybeCb
    end
    _G.LoopAsync = function(_, cb) loopCb = cb end
    _G.ExecuteInGameThread = function(fn) fn() end
    _G.ExecuteWithDelay = function(_, fn) fn() end
    _G.RegisterLoadMapPreHook = function(cb) loadMapHook = cb end
    _G.FindFirstOf = function(cls)
        if cls == "PalPlayerController" then return pc end
        if cls == "PalGameStateInGame" then return gameState end
        if cls == "PalUIBuildModel" then return uiBuildModel end
        return nil
    end
    _G.FindAllOf = function(cls)
        if cls == "PalMapObjectModel" then
            return opts.models or {}
        elseif cls == "PalMapObjectItemChestModel" then
            local list = {}
            for _, c in ipairs(world.camps) do if c.active then list[#list + 1] = c.chest end end
            return list
        elseif cls == "PalMapObjectConvertItemModel" then
            return world.stations
        elseif cls == "PalMapObjectMultiProductModel" or cls == "PalMapObjectFarmBlockV2Model" then
            local visible = {}
            for _, g in ipairs(world.gatherers) do
                if g._class == cls then visible[#visible+1] = g end
            end
            return visible
        elseif cls == "PalUIMapObjectFarmBlockRecipeModel" and world.farmUi then
            return {world.farmUi}
        elseif cls == "PalMapObjectCharacterTeamMissionModel" then
            return world.expeditions
        end
        return {}
    end
    _G.StaticFindObject = function(path)
        if path == "/Script/Pal.Default__PalUtility" then return palUtil end
        if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterUtil end
        if path == "/Script/Pal.PalBaseCampModuleProductionSupply" and opts.v11 then return {IsValid=valid} end
        if path == "/Script/Pal.Default__PalItemUtility" and opts.bag then
            return { IsValid = valid, CountLocalPlayerInventoryItemNum64 = function(_, _, id)
                return opts.bag[id:ToString()] or 0
            end }
        end
        if path == "/Script/Pal.Default__PalUIUtility" then return uiUtil end
        if path == "/Script/Pal.Default__PalPhysicsUtility" then return physUtil end
        if path == "/Script/Engine.Default__KismetGuidLibrary" then
            return { IsValid = valid, NewGuid = nextGuid }
        end
        if path == "/Script/Pal.PalUIConvertItemModel" then return convertClass end
        return panelStaticFind(path)
    end
    _G.StaticConstructObject = function(cls, outer)
        if cls == convertClass then return makeConvertView() end
        return panelStaticConstruct(cls, outer)
    end

    if opts.onStartExpedition then
        game.startExpedition = opts.onStartExpedition
    end
    if opts.onCollectExpeditionReward then
        game.collectExpeditionReward = opts.onCollectExpeditionReward
    end
    if opts.workforceData then
        workforceMod.scanLiveWorkers = function() return world.workforceData end
        game.assignWorker = function(_, _campGuid, workGuid, palIdTable)
            assignPalCalls[#assignPalCalls + 1] = {
                pal = palIdTable and game.guid(palIdTable.InstanceId) or nil,
                workId = game.guid(workGuid),
            }
            return true
        end
        game.unassignWorker = function(_, _campGuid, palIdTable)
            unassignPalCalls[#unassignPalCalls + 1] = {
                pal = palIdTable and game.guid(palIdTable.InstanceId) or nil,
            }
            return true
        end
    end

    local profile = world.name:upper() .. "-" .. world.guildHex
    local goalsPath = tempBase .. "\\goals-" .. profile .. ".tsv"
    local ordersPath = tempBase .. "\\orders-" .. profile .. ".tsv"
    local configPath = tempBase .. "\\config-" .. profile .. ".tsv"

    if opts.preSeed then
        opts.preSeed({
            profile = profile, goalsPath = goalsPath, ordersPath = ordersPath, configPath = configPath,
            world = world, goalMod = goalMod, journal = journal, configMod = configMod,
        })
    end

    -- Patch expedition mission resolution when expeditions carry synthetic missions
    local savedResolveExp = game.resolveExpeditionDetails
    game.resolveExpeditionDetails = function(_, exp)
        if exp and exp.model and exp.model._missions and #exp.model._missions > 0 then
            exp.missions = exp.model._missions
            return true
        end
        return savedResolveExp and savedResolveExp(_, exp) or false
    end

    local f = assert(io.open("PalIndustrialController/Scripts/main.lua", "rb"))
    local src = f:read("*a")
    f:close()
    local mainChunk = assert(load(src, "@" .. scriptsDir .. "\\main.lua", "t"))
    mainChunk()

    local function findActiveButtonByAction(actionName, matchFn)
        local ctx = { pc = pc, pawn = pawn, currentCamp = world.camps[1].hex }
        for _, s in ipairs(ph.activeWidgets()) do
            local w = s._widget
            if w._cls:find("Button", 1, true) then
                w._pressed = true
                local hit = panel.hitTest(ctx)
                w._pressed = false
                if hit and hit.action == actionName and (not matchFn or matchFn(hit, s)) then
                    return s, hit
                end
            end
        end
        return nil, nil
    end

    local function clickAction(actionName, matchFn)
        local slot, hit = findActiveButtonByAction(actionName, matchFn)
        assert(slot, "button not found for action: " .. tostring(actionName))
        slot._widget._pressed = true
        keyBinds[_G.Key.LEFT_MOUSE_BUTTON]()
        slot._widget._pressed = false
        return hit
    end

    local function pressKey(keyCode)
        assert(keyBinds[keyCode], "keybind not registered for key: " .. tostring(keyCode))
        keyBinds[keyCode]()
    end

    local function runTick(dt)
        dt = dt or 20
        fakeClock = fakeClock + dt
        fakeTime = fakeTime + math.floor(dt)
        if loopCb then loopCb() end
    end

    local function cleanup()
        if loadMapHook then pcall(loadMapHook) end
        ph.restore()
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
        game.startExpedition = saved.gameStartExpedition
        game.collectExpeditionReward = saved.gameCollectExpeditionReward
        workforceMod.scanLiveWorkers = saved.workforceScan
        game.assignWorker = saved.gameAssignWorker
        game.unassignWorker = saved.gameUnassignWorker
        game.resolveExpeditionDetails = savedResolveExp
        removeDir(tempBase)
    end

    return {
        world = world,
        ph = ph,
        logs = logs,
        productionOrders = productionOrders,
        buildRpcCalls = buildRpcCalls,
        manualPlacementCalls = manualPlacementCalls,
        assignPalCalls = assignPalCalls,
        unassignPalCalls = unassignPalCalls,
        goalsPath = goalsPath,
        ordersPath = ordersPath,
        configPath = configPath,
        loadMap = function() loadMapHook() end,
        emitBuild = function(code, loc, actor)
            registeredHooks["/Script/Pal.PalPlayerState:ReceiveBuildResult_ToRequestClient"](
                wrapParam(actor or playerState), wrapParam(code), wrapParam({ InstallLocation = loc }))
        end,
        clickAction = clickAction,
        findActiveButtonByAction = findActiveButtonByAction,
        pressKey = pressKey,
        runTick = runTick,
        advanceTime = function(dt) fakeClock = fakeClock + dt; fakeTime = fakeTime + math.floor(dt) end,
        cleanup = cleanup,
    }
end

-- ===========================================================================
-- SUITE 3: Multi-Expedition & Multi-Tool Concurrency
-- ===========================================================================

test("S3.1 Multi-Expedition: 2+ stations launch concurrently in 1 tick (not blocked by running/reward station), diversify, double-up, per-station backoff & multi-slot reward drain", function()
    -- Part A: Diversification across 2 missing materials + already running station + per-station backoff on #3
    local launched = {}
    local rewardMoves = {}
    local expRewards = {
        [704] = { { item = "Soul", count = 5 }, { item = "Quartz", count = 4 } },
        [705] = { { item = "Soul", count = 3 }, { item = "Quartz", count = 2 } },
    }
    local failStation703 = true
    local mSoul = { id = "Mission_Soul", enabled = true, rewardList = { "Soul" } }
    local mQuartz = { id = "Mission_Quartz", enabled = true, rewardList = { "Quartz" } }

    local h = newMainV103Harness({
        camps = { { name = "ExpCamp", stock = { Ore = 50 } } },
        recipes = {
            craft_relic = { Product_Id = "Relic", Product_Count = 1, Material1_Id = "Soul", Material1_Count = 10, Material2_Id = "Quartz", Material2_Count = 10 },
        },
        unlocked = { craft_relic = true },
        stations = { { camp = 1, idNum = 301, recipes = { "craft_relic" } } },
        expeditions = {
            { camp = 1, idNum = 700, state = 2, targetMissionId = "Mission_Other", missions = { mSoul, mQuartz } }, -- already running!
            { camp = 1, idNum = 701, state = 1, missions = { mSoul, mQuartz } }, -- ready #1
            { camp = 1, idNum = 702, state = 1, missions = { mSoul, mQuartz } }, -- ready #2
            { camp = 1, idNum = 703, state = 1, missions = { mSoul, mQuartz } }, -- ready #3 -> fails Palbox shortage
            { camp = 1, idNum = 704, state = 3, missions = { mSoul, mQuartz } }, -- reward station #1 (2 slots)
            { camp = 1, idNum = 705, state = 3, missions = { mSoul, mQuartz } }, -- reward station #2 (2 slots)
        },
        preSeed = function(ctx)
            local cfg = ctx.configMod.defaults()
            cfg.experimentalAutoExpedition = true
            assert(ctx.configMod.write(ctx.configPath, cfg))
            assert(ctx.goalMod.write(ctx.goalsPath, {
                { campId = "*", itemId = "Relic", target = 5, mode = "maintain", enabled = true },
            }))
        end,
        onStartExpedition = function(_ctx, exp, opts)
            local num = exp.model and exp.model._idA
            if num == 703 and failStation703 then
                return false, "Palbox战力不足"
            end
            launched[#launched + 1] = { id = exp.id, num = num, missionId = opts.missionId }
            if exp.model then
                exp.model.State = 2
                exp.model.TargetMissionId = asName(opts.missionId)
            end
            return true
        end,
        onCollectExpeditionReward = function(_ctx, snap, exp, beforeRpc)
            local num = exp.model and exp.model._idA
            local q = expRewards[num]
            if not q or #q == 0 then
                if exp.model then exp.model.State = 1 end
                return nil, "no_rewards"
            end
            local slot = table.remove(q, 1)
            local camp = snap.campById[exp.camp]
            local base = (camp and camp.stock and camp.stock[slot.item]) or 0
            local ev = {
                source = game.guid(mkGuid(8000 + num)),
                destination = game.guid(mkGuid(9000 + num)),
                slot = #q,
                ticket = game.guid(mkGuid(7000 + #rewardMoves + 1)),
                beforeSource = slot.count,
                beforeDestination = base,
            }
            beforeRpc(slot.item, slot.count, base, ev.source, ev.destination, ev)
            rewardMoves[#rewardMoves + 1] = { num = num, item = slot.item, count = slot.count }
            if #q == 0 and exp.model then exp.model.State = 1 end
            return slot.count, slot.item
        end,
    })

    local okRun, errRun = pcall(function()
        -- Open panel & enable automation (F10 + runTick)
        h.pressKey(_G.Key.F10)
        h.clickAction("automation")
        h.runTick(25)

        -- 1) Both reward stations drained ALL 4 reward slots across 2 stations in 1 single tick!
        equal(#rewardMoves, 4, "must drain all 4 reward slots across 2 stations in 1 tick (logs=" .. table.concat(h.logs, " | ") .. ")")
        -- 2) Ready stations 701, 702 (and newly-drained 704, 705) launched concurrently in 1 tick
        --    even though 700 was ALREADY running (state==2) and 703 failed with Palbox shortage!
        assert(#launched >= 2, ("expected >=2 concurrent expedition launches in 1 tick, got %d"):format(#launched))
        -- Verify first two ready stations (701 & 702) diversified across Soul & Quartz
        local firstTwo = {}
        for i = 1, 2 do firstTwo[launched[i].missionId] = true end
        assert(firstTwo.Mission_Soul and firstTwo.Mission_Quartz,
            "2 ready stations with 2 missing materials must diversify across Mission_Soul and Mission_Quartz")

        -- 3) Per-station backoff: reset 701 back to state=1 and advance 65s (past 60s cooldown, still within 703's backoff? Wait: 703 backoff is 60s on 1st skip; let's test at +30s with 703 still backed off vs a fresh ready station!)
        -- Even better: make 703 fail twice (backoff 120s), then advance 70s -> 701 launches while 703 is skipped!
        h.world.expeditions[2].State = 1 -- 701 becomes ready again
        h.advanceTime(65) -- > 60s: 701 ready, 703 fails 2nd time -> backoff 120s
        local beforeCount = #launched
        h.runTick(0)
        assert(#launched >= beforeCount + 1, "701 must launch despite 703 failing")
        -- Now 703 has 120s backoff. Reset 701 to ready and advance 70s (< 120s): 701 launches, 703 NOT attempted
        h.world.expeditions[2].State = 1
        local prevLaunched = #launched
        h.advanceTime(70)
        h.runTick(0)
        assert(#launched == prevLaunched + 1, "701 must launch while 703 stays in per-station backoff")
    end)
    h.cleanup()
    if not okRun then error(errRun, 0) end

    -- Part B: Double up when ONLY 1 mission matches missing material
    local doubled = {}
    local mOnly = { id = "Mission_OnlySoul", enabled = true, rewardList = { "Soul" } }
    local h2 = newMainV103Harness({
        camps = { { name = "ExpDouble", stock = {} } },
        recipes = { craft_soul = { Product_Id = "Relic", Product_Count = 1, Material1_Id = "Soul", Material1_Count = 10 } },
        unlocked = { craft_soul = true },
        stations = { { camp = 1, idNum = 301, recipes = { "craft_soul" } } },
        expeditions = {
            { camp = 1, idNum = 711, state = 1, missions = { mOnly } },
            { camp = 1, idNum = 712, state = 1, missions = { mOnly } },
        },
        preSeed = function(ctx)
            local cfg = ctx.configMod.defaults()
            cfg.experimentalAutoExpedition = true
            assert(ctx.configMod.write(ctx.configPath, cfg))
            assert(ctx.goalMod.write(ctx.goalsPath, {
                { campId = "*", itemId = "Relic", target = 5, mode = "maintain", enabled = true },
            }))
        end,
        onStartExpedition = function(_ctx, exp, opts)
            doubled[#doubled + 1] = { num = exp.model._idA, missionId = opts.missionId }
            exp.model.State = 2
            exp.model.TargetMissionId = asName(opts.missionId)
            return true
        end,
    })
    local okRun2, errRun2 = pcall(function()
        h2.pressKey(_G.Key.F10)
        h2.clickAction("automation")
        h2.runTick(25)
        equal(#doubled, 2, "both expedition stations must double up on the single matching mission in 1 tick")
        equal(doubled[1].missionId, "Mission_OnlySoul")
        equal(doubled[2].missionId, "Mission_OnlySoul")
    end)
    h2.cleanup()
    if not okRun2 then error(errRun2, 0) end
end)

test("S3.2 5 active goals targeting 5 distinct idle stations (workbench, furnace, crusher, cooking pot, medicine bench) ALL start in 1 single tick", function()
    local h = newMainV103Harness({
        camps = { { name = "Factory", stock = { Wood = 100, Ore = 100, Stone = 100, Berry = 100, Herb = 100 } } },
        recipes = {
            r_arrow = { Product_Id = "Arrow", Product_Count = 1, Material1_Id = "Wood", Material1_Count = 1 },
            r_ingot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 2 },
            r_paldium = { Product_Id = "Paldium", Product_Count = 1, Material1_Id = "Stone", Material1_Count = 5 },
            r_berry = { Product_Id = "BakedBerry", Product_Count = 1, Material1_Id = "Berry", Material1_Count = 1 },
            r_med = { Product_Id = "Med", Product_Count = 1, Material1_Id = "Herb", Material1_Count = 2 },
        },
        unlocked = { r_arrow = true, r_ingot = true, r_paldium = true, r_berry = true, r_med = true },
        stations = {
            { camp = 1, idNum = 311, recipes = { "r_arrow" } },   -- Workbench
            { camp = 1, idNum = 312, recipes = { "r_ingot" } },   -- Furnace
            { camp = 1, idNum = 313, recipes = { "r_paldium" } }, -- Crusher
            { camp = 1, idNum = 314, recipes = { "r_berry" } },   -- Cooking Pot
            { camp = 1, idNum = 315, recipes = { "r_med" } },     -- Medicine Bench
        },
        preSeed = function(ctx)
            local campId = ctx.world.camps[1].hex
            assert(ctx.goalMod.write(ctx.goalsPath, {
                { campId = campId, itemId = "Arrow", target = 10, mode = "maintain", enabled = true },
                { campId = campId, itemId = "Ingot", target = 10, mode = "maintain", enabled = true },
                { campId = campId, itemId = "Paldium", target = 10, mode = "maintain", enabled = true },
                { campId = campId, itemId = "BakedBerry", target = 10, mode = "maintain", enabled = true },
                { campId = campId, itemId = "Med", target = 10, mode = "maintain", enabled = true },
            }))
        end,
    })

    local okRun, errRun = pcall(function()
        h.pressKey(_G.Key.F10)
        h.clickAction("automation")
        h.runTick(25)
        equal(#h.productionOrders, 5, "ALL 5 distinct stations must start in 1 single tick")
        local seenStations = {}
        for _, o in ipairs(h.productionOrders) do seenStations[o.stationNum] = o.recipe end
        equal(seenStations[311], "r_arrow")
        equal(seenStations[312], "r_ingot")
        equal(seenStations[313], "r_paldium")
        equal(seenStations[314], "r_berry")
        equal(seenStations[315], "r_med")
    end)
    h.cleanup()
    if not okRun then error(errRun, 0) end
end)

test("S3.3 Same-camp 3 idle furnaces split 100 Ingots as 34+33+33=100 in 1 tick (zero overproduction) and settle independently with exact conservation", function()
    local h = newMainV103Harness({
        camps = { { name = "Smeltery", stock = { Ore = 300 } } },
        recipes = {
            refine_ingot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 2 },
        },
        unlocked = { refine_ingot = true },
        stations = {
            { camp = 1, idNum = 321, recipes = { "refine_ingot" } },
            { camp = 1, idNum = 322, recipes = { "refine_ingot" } },
            { camp = 1, idNum = 323, recipes = { "refine_ingot" } },
        },
        preSeed = function(ctx)
            local campId = ctx.world.camps[1].hex
            assert(ctx.goalMod.write(ctx.goalsPath, {
                { campId = campId, itemId = "Ingot", target = 100, batchCount = 100, baseStock = 0, batchId = "b100", enabled = true },
            }))
        end,
    })

    local okRun, errRun = pcall(function()
        h.pressKey(_G.Key.F10)
        h.clickAction("automation")
        h.runTick(25)

        equal(#h.productionOrders, 3, "must split across all 3 furnaces in 1 tick")
        local batches = {}
        local sum = 0
        for i = 1, 3 do
            batches[i] = h.productionOrders[i].batches
            sum = sum + batches[i]
        end
        table.sort(batches)
        equal(batches[1], 33)
        equal(batches[2], 33)
        equal(batches[3], 34)
        equal(sum, 100, "exact split sum must equal 100 with zero overproduction")

        -- Verify exact Ore consumption (200 Ore consumed out of 300 -> 100 left)
        local campHex = h.world.camps[1].hex
        equal(h.world.stockByCamp[campHex].Ore, 100)

        -- Simulate all 3 furnaces finishing production into their product slots
        for _, st in ipairs(h.world.stations) do
            st._prodSlot._item = "Ingot"
            st._prodSlot._count = st._remain
            st._remain = 0
            st._currentRecipe = "None"
        end

        -- Run 1 collection tick -> all 3 settle independently via collectStationOutput + recordCollection
        h.runTick(25)
        equal(h.world.stockByCamp[campHex].Ingot, 100, "exact 100 Ingots deposited in camp stock")
        equal(#h.productionOrders, 3, "zero overproduction orders started after settlement")

        -- Verify journal deliveries are all retired and goal reached 100/100
        local remainingOrders = assert(journal.read(h.ordersPath))
        equal(next(remainingOrders), nil, "all 3 delivery records must retire cleanly")
        local savedGoals = assert(goalMod.read(h.goalsPath))
        equal(savedGoals[1].deliveredQty, 100, "batch goal must settle at exact 100/100")
        equal(savedGoals[1].completed, true, "batch goal must mark completed")
    end)
    h.cleanup()
    if not okRun then error(errRun, 0) end
end)

test("S3.4 industrial_journal: confirmed managedPickup does NOT hold chest stock, while legacy/manual/unconfirmed/transfer orders DO hold stock and serialize (camp, item)", function()
    -- 1) Confirmed managedPickup order
    local managedRec = {
        kind = "P", item = "Ingot", first = "st1", second = "c1",
        count = 34, seen = true, managedPickup = true, manual = false,
    }
    equal(journal.recordHoldsCampStock(managedRec), false)
    local ok2nd = journal.canStartOrder({ k1 = managedRec }, {}, "c1", "Ingot", "st2")
    equal(ok2nd, true, "confirmed managedPickup must allow a 2nd station in the same camp")
    local okSameSt, denySame = journal.canStartOrder({ k1 = managedRec }, {}, "c1", "Ingot", "st1")
    equal(okSameSt, false); equal(denySame, "station_busy")

    -- 2) Legacy (managedPickup ~= true)
    local legacyRec = { kind = "P", item = "Ingot", first = "st1", second = "c1", count = 10, seen = true }
    equal(journal.recordHoldsCampStock(legacyRec), true)
    local okLeg, denyLeg = journal.canStartOrder({ k1 = legacyRec }, {}, "c1", "Ingot", "st2")
    equal(okLeg, false); equal(denyLeg, "camp_item_serialized")

    -- 3) Manual review (manual == true)
    local manualRec = { kind = "P", item = "Ingot", first = "st1", second = "c1", count = 10, seen = true, managedPickup = true, manual = true }
    equal(journal.recordHoldsCampStock(manualRec), true)
    local okMan, denyMan = journal.canStartOrder({ k1 = manualRec }, {}, "c1", "Ingot", "st2")
    equal(okMan, false); equal(denyMan, "camp_item_serialized")

    -- 4) Unconfirmed (seen ~= true)
    local unseenRec = { kind = "P", item = "Ingot", first = "st1", second = "c1", count = 10, seen = false, managedPickup = true }
    equal(journal.recordHoldsCampStock(unseenRec), true)
    local okUnseen, denyUnseen = journal.canStartOrder({ k1 = unseenRec }, {}, "c1", "Ingot", "st2")
    equal(okUnseen, false); equal(denyUnseen, "camp_item_serialized")

    -- 5) Transfer order (kind == "T")
    local xfrRec = { kind = "T", item = "Ingot", first = "c1", second = "c2", count = 10 }
    equal(journal.recordHoldsCampStock(xfrRec), true)
    local okXfr, denyXfr = journal.canStartOrder({ k1 = xfrRec }, {}, "c1", "Ingot", "st2")
    equal(okXfr, false); equal(denyXfr, "transfer_in_flight")

    -- 6) holdsStock honors stockHeldByCamp
    local snapFree = { stockHeldByCamp = {}, awaitingByCamp = { c1 = { Ingot = "st1" } } }
    equal(journal.holdsStock(snapFree, "Ingot", "c1"), false)
    local snapHeld = { stockHeldByCamp = { c1 = { Ingot = true } } }
    equal(journal.holdsStock(snapHeld, "Ingot", "c1"), true)
    equal(journal.holdsStock(snapHeld, "Ingot", "c2"), false)
end)

test("S3.5 collectReadyOutputs drains >2 (5) finished stations in 1 tick; runPalAutoDispatch staffs >2 (5) concurrent stations in 1 tick", function()
    -- Part A: collectReadyOutputs drains 5 finished stations in 1 single tick
    local hCollect = newMainV103Harness({
        camps = { { name = "CollectCamp", stock = { Ore = 50 } } },
        recipes = {
            r1 = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 1 },
        },
        unlocked = { r1 = true },
        stations = {
            { camp = 1, idNum = 341, recipes = { "r1" }, outputItem = "Ingot", outputCount = 10, canTransport = false },
            { camp = 1, idNum = 342, recipes = { "r1" }, outputItem = "Ingot", outputCount = 10, canTransport = false },
            { camp = 1, idNum = 343, recipes = { "r1" }, outputItem = "Ingot", outputCount = 10, canTransport = false },
            { camp = 1, idNum = 344, recipes = { "r1" }, outputItem = "Ingot", outputCount = 10, canTransport = false },
            { camp = 1, idNum = 345, recipes = { "r1" }, outputItem = "Ingot", outputCount = 10, canTransport = false },
        },
        preSeed = function(ctx)
            local campId = ctx.world.camps[1].hex
            assert(ctx.goalMod.write(ctx.goalsPath, {
                { campId = campId, itemId = "Ingot", target = 50, mode = "maintain", enabled = true },
            }))
        end,
    })
    local okA, errA = pcall(function()
        hCollect.pressKey(_G.Key.F10)
        hCollect.clickAction("automation")
        hCollect.runTick(25)
        local campHex = hCollect.world.camps[1].hex
        equal(hCollect.world.stockByCamp[campHex].Ingot, 50, "all 5 finished stations (>2, up to 8) must drain in 1 tick")
    end)
    hCollect.cleanup()
    if not okA then error(errA, 0) end

    -- Part B: runPalAutoDispatch staffs 5 concurrent mod-owned active stations in 1 single tick
    local camp1Hex = game.guid(mkGuid(1))
    local pals = {}
    for i = 1, 5 do
        local g = mkGuid(950 + i)
        pals[i] = {
            instKey = game.guid(g),
            palIdTable = { InstanceId = g },
            name = "Worker" .. i,
            suitabilities = { [5] = 3 },
            san = 95, hunger = 90, isFixed = false, dead = false, sick = false,
        }
    end
    local hWf = newMainV103Harness({
        camps = { { name = "WorkCamp", stock = { Wood = 100, Ore = 100, Stone = 100, Berry = 100, Herb = 100 } } },
        recipes = {
            r1 = { Product_Id = "Arrow", Product_Count = 1, Material1_Id = "Wood", Material1_Count = 1 },
            r2 = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Ore", Material1_Count = 1 },
            r3 = { Product_Id = "Paldium", Product_Count = 1, Material1_Id = "Stone", Material1_Count = 1 },
            r4 = { Product_Id = "BakedBerry", Product_Count = 1, Material1_Id = "Berry", Material1_Count = 1 },
            r5 = { Product_Id = "Med", Product_Count = 1, Material1_Id = "Herb", Material1_Count = 1 },
        },
        unlocked = { r1 = true, r2 = true, r3 = true, r4 = true, r5 = true },
        stations = {
            { camp = 1, idNum = 351, recipes = { "r1" }, workSuitability = 5 },
            { camp = 1, idNum = 352, recipes = { "r2" }, workSuitability = 5 },
            { camp = 1, idNum = 353, recipes = { "r3" }, workSuitability = 5 },
            { camp = 1, idNum = 354, recipes = { "r4" }, workSuitability = 5 },
            { camp = 1, idNum = 355, recipes = { "r5" }, workSuitability = 5 },
        },
        workforceData = { readable = true, camps = { [camp1Hex] = pals } },
        preSeed = function(ctx)
            assert(ctx.goalMod.write(ctx.goalsPath, {
                { campId = camp1Hex, itemId = "Arrow", target = 10, mode = "maintain", enabled = true },
                { campId = camp1Hex, itemId = "Ingot", target = 10, mode = "maintain", enabled = true },
                { campId = camp1Hex, itemId = "Paldium", target = 10, mode = "maintain", enabled = true },
                { campId = camp1Hex, itemId = "BakedBerry", target = 10, mode = "maintain", enabled = true },
                { campId = camp1Hex, itemId = "Med", target = 10, mode = "maintain", enabled = true },
            }))
        end,
    })
    local okB, errB = pcall(function()
        hWf.pressKey(_G.Key.F10)
        hWf.clickAction("automation")
        -- Tick 1 starts all 5 mod-owned orders
        hWf.runTick(25)
        equal(#hWf.productionOrders, 5, "all 5 stations must start orders on tick 1")
        local assignsBeforeTick2 = #hWf.assignPalCalls
        -- Tick 2 scans live work queues on all 5 stations and staffs ALL 5 in 1 single tick!
        hWf.runTick(25)
        equal(#hWf.assignPalCalls - assignsBeforeTick2, 5,
            "runPalAutoDispatch must staff all 5 concurrent stations (>2, up to 8) in 1 single tick")
    end)
    hWf.cleanup()
    if not okB then error(errB, 0) end
end)

test("S3.6 diagnostics.describeResourceSupport reports available ready expedition stations even when another station is running or awaiting reward", function()
    local deps = {
        cfg = { experimentalAutoExpedition = true, palAutoDispatch = true },
        rt = {},
        automation = true,
        itemLabel = function(_, itemId) return itemId end,
    }
    local mSoul = { id = "M_Soul", enabled = true, rewardList = { "Soul" } }
    local snap = {
        gatherers = {}, ranches = {},
        expeditions = {
            { id = "e1", camp = "c1", state = 1, missions = { mSoul } },
            { id = "e2", camp = "c1", state = 2, remainSeconds = 600, missions = { mSoul } },
            { id = "e3", camp = "c1", state = 3, missions = { mSoul } },
        },
    }

    local _, zhExp = diagnostics.describeResourceSupport(deps, snap, "Soul", "zh-CN")
    contains(zhExp, "1 个空闲远征所可派遣")
    contains(zhExp, "1 个远征中")
    contains(zhExp, "1 个待领奖")

    local _, enExp = diagnostics.describeResourceSupport(deps, snap, "Soul", "en-US")
    contains(enExp, "1 idle expedition station(s) available")
    contains(enExp, "1 running")
    contains(enExp, "1 awaiting reward")
end)

-- ===========================================================================
-- SUITE 4: UI Zero-Overlap, Build Modal, 3-Button Footer & Esc Layering
-- ===========================================================================

test("S4.1 UI zero-overlap, strict bounds, clean 2-button footer, unified F10 building search & build site rows with 0 ClearChildren across zh-CN & en-US", function()
    for _, lang in ipairs({ "zh-CN", "en-US" }) do
        local h = newPanelHarness()
        local okRun, errRun = pcall(function()
            local pawn = h.makePawn("UiPawn_" .. lang)
            local pc = h.makePC("UiPC_" .. lang, pawn)
            local ctx = { pc = pc, pawn = pawn, currentCamp = "c1" }

            -- 1) Goal Console SOLO mode: verify 0 overlap, clean 2-button footer, NO openBuildModal, NO toggleSharedBaseStorage, NO toggleInspector
            local soloView = dashboard.goalConsole(nil, {}, { lang = lang, automation = true, campId = "c1" })
            soloView.autoExpedition = true
            soloView.palAutoDispatch = true
            soloView.palPlanNote = (lang == "en-US") and "Pal auto-assign active." or "帕鲁自动调度运行中。"
            panel.show(ctx, { lang = lang, content = soloView })
            assertUiGeometryClean(h.activeWidgets())

            local actions = {}
            for _, s in ipairs(h.activeWidgets()) do
                if s._widget._cls == "Button" then
                    s._widget._pressed = true
                    local hit = panel.hitTest(ctx)
                    s._widget._pressed = false
                    if hit and hit.action then actions[hit.action] = (actions[hit.action] or 0) + 1 end
                end
            end
            equal(actions.openBuildModal, nil, lang .. " solo must NOT show openBuildModal")
            equal(actions.toggleInspector, nil, lang .. " solo must NOT show toggleInspector")
            equal(actions.toggleSharedBaseStorage, nil, lang .. " footer must NOT show toggleSharedBaseStorage")
            equal(actions.toggleAutoExpedition, 1, lang .. " footer must show toggleAutoExpedition")
            equal(actions.togglePalAutoDispatch, 1, lang .. " footer must show togglePalAutoDispatch")
            equal(actions.goalCycleSearchScope, 1, lang .. " search bar must show goalCycleSearchScope")

            -- 2) Unified F10 Building Selected (Ready + Build Sites in main queue + MOD badge)
            local buildSiteRows = {
                {
                    id = "site:s1", siteId = "s1", isBuildSite = true, mode = "build", state = "running",
                    itemLabel = (lang == "en-US") and "Auto Press" or "自动压片机",
                    campLabel = (lang == "en-US") and "Base Alpha" or "一号据点",
                    progress = 0.45, assignedCount = 2, maxWorkers = 4,
                },
                {
                    id = "site:s2", siteId = "s2", isBuildSite = true, mode = "build", state = "running",
                    itemLabel = (lang == "en-US") and "Expedition Station" or "帕鲁远征所",
                    campLabel = (lang == "en-US") and "Base Alpha" or "一号据点",
                    progress = 0.1, assignedCount = 0, maxWorkers = 2,
                },
            }
            local buildView = dashboard.goalConsole(nil, buildSiteRows, {
                lang = lang, automation = true, campId = "c1",
                itemId = "build:MOD_AutoPress", itemLabel = (lang == "en-US") and "Auto Press" or "自动压片机",
                selectedKind = "build", selectedBuildId = "MOD_AutoPress",
                selectedBuildIsMod = true, selectedBuildUnlocked = true, selectedBuildCanAfford = true,
                selectedBuildMaterials = (lang == "en-US") and "Wood 50/10 · Ingot 20/5" or "木材 50/10 · 金属锭 20/5",
                searchScope = "build",
                buildFeedback = (lang == "en-US") and "Build order submitted." or "建造请求已提交。",
                buildFeedbackTone = "good",
                candidates = {
                    { id = "build:MOD_AutoPress", kind = "build", buildId = "MOD_AutoPress", label = "Auto Press", isMod = true, unlocked = true, canAfford = true, status = "ready" },
                    { id = "build:WorkBench", kind = "build", buildId = "WorkBench", label = "WorkBench", isMod = false, unlocked = true, canAfford = false, status = "materials" },
                },
            })
            panel.show(ctx, { lang = lang, content = buildView })
            assertUiGeometryClean(h.activeWidgets())

            local buildActions = {}
            for _, s in ipairs(h.activeWidgets()) do
                if s._widget._cls == "Button" then
                    s._widget._pressed = true
                    local hit = panel.hitTest(ctx)
                    s._widget._pressed = false
                    if hit and hit.action then buildActions[hit.action] = (buildActions[hit.action] or 0) + 1 end
                end
            end
            equal(buildActions.orderBuild, 1, lang .. " build selection must show Auto Build button")
            equal(buildActions.manualBuild, 1, lang .. " build selection must show Place button")
            equal(buildActions.cancelBuildSite, 2, lang .. " main queue must show cancel button for each build site")

            local function assertFeedbackInAlerts(message)
                local shown
                for _, slot in ipairs(h.activeWidgets()) do
                    local label = slot._widget._text
                    if type(label) == "string" and label:find(message, 1, true) then
                        assert(not shown, "feedback must appear once")
                        assert(slot.x >= 1112 and slot.y >= 680 and slot.y + slot.h <= 916,
                            "feedback must appear in the existing bottom-right alerts card")
                        shown = slot
                    end
                end
                assert(shown, "alerts card did not show " .. message)
            end

            assertFeedbackInAlerts(buildView.buildFeedback)
            local exceptions = {}
            for i = 1, 4 do
                exceptions[i] = { code = "test" .. i, title = "Existing " .. i, severity = "warn" }
            end
            local feedbackCases = {
                { tone = "warn", message = (lang == "en-US") and "Not enough materials" or "材料不足" },
                { tone = "danger", message = (lang == "en-US") and "Build failed" or "建造失败" },
            }
            for _, feedbackCase in ipairs(feedbackCases) do
                local feedbackView = dashboard.goalConsole(nil, {}, {
                    lang = lang, buildFeedback = feedbackCase.message, buildFeedbackTone = feedbackCase.tone,
                    exceptions = exceptions, currentAction = "Production status",
                })
                panel.show(ctx, { lang = lang, content = feedbackView })
                assertFeedbackInAlerts(feedbackCase.message)
                assertUiGeometryClean(h.activeWidgets())
                local seen = {}
                for _, slot in ipairs(h.activeWidgets()) do
                    if slot._widget._cls == "Button" then
                        slot._widget._pressed = true
                        local hit = panel.hitTest(ctx)
                        slot._widget._pressed = false
                        if hit and hit.action == "inspectException" then seen[hit.index] = true end
                    end
                end
                for i = 1, 4 do
                    assert(seen[i], "existing exception must retain its clickable index")
                end
            end

            -- 3) Building Selected with missing craftable materials (Queue Missing button) + pendingBuild bar
            local missView = dashboard.goalConsole(nil, buildSiteRows, {
                lang = lang, automation = true, campId = "c1",
                itemId = "build:WorkBench", itemLabel = "WorkBench",
                selectedKind = "build", selectedBuildId = "WorkBench",
                selectedBuildUnlocked = true, selectedBuildCanAfford = false, selectedBuildCanQueueMissing = true,
                selectedBuildMaterials = "Ingot 0/5",
                pendingBuild = { campId = "c1", buildId = "WorkBench" },
                pendingBuildCamp = "Alpha",
                reviewingBuild = false,
            })
            missView.needsReview = true
            missView.exceptions = exceptions
            missView.buildFeedback = (lang == "en-US") and "Waiting for confirmation" or "等待原版确认"
            missView.buildFeedbackTone = "warn"
            panel.show(ctx, { lang = lang, content = missView })
            assertUiGeometryClean(h.activeWidgets())
            assertFeedbackInAlerts(missView.buildFeedback)

            missView.pendingBuild, missView.buildFeedback = nil, nil
            panel.show(ctx, { lang = lang, content = missView })
            assertUiGeometryClean(h.activeWidgets())
            assertFeedbackInAlerts(missView.selectedBuildMaterials)

            -- 4) Pooled redraw: ZERO ClearChildren calls across all redraws!
            equal(h.counts.clearChildren, 0, "redraw must NEVER call ClearChildren()")
            panel.close(ctx)
        end)
        h.restore()
        if not okRun then error(errRun, 0) end
    end
end)

test("S4.2 main.lua harness: unified F10 search picks MOD building -> orderBuild (bNotConsumeMaterials=false) -> manualBuild restores GameOnly BEFORE StartBuildObject -> queueBuildMissingMaterials", function()
    local h = newMainV103Harness({
        camps = { { name = "Alpha", stock = { Wood = 50, Ingot = 50 } } },
        recipes = {
            rIngot = { Product_Id = "Ingot", Product_Count = 1, Material1_Id = "Wood", Material1_Count = 1 },
        },
        unlocked = { rIngot = true },
        stations = { { camp = 1, idNum = 401, recipes = { "rIngot" } } },
    })

    local okRun, errRun = pcall(function()
        -- 1) Open panel via F10 (no build modal button exists)
        h.pressKey(_G.Key.F10)
        assert(panel.isOpen(), "panel must open on F10")
        equal(h.findActiveButtonByAction("openBuildModal"), nil, "no separate build modal button")
        equal(h.findActiveButtonByAction("toggleSharedBaseStorage"), nil, "no frontend shared storage button")

        -- 2) Switch unified search scope to 'build' and pick MOD_AutoPress right from the main bar
        h.clickAction("goalCycleSearchScope")
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        assert(h.findActiveButtonByAction("orderBuild", function(hit) return hit.buildId == "MOD_AutoPress" end) ~= nil,
            "selecting build candidate must surface Auto Build action directly in main bar")

        -- 3) Click orderBuild on MOD_AutoPress
        h.clickAction("orderBuild", function(hit) return hit.buildId == "MOD_AutoPress" end)
        equal(#h.buildRpcCalls, 1)
        equal(h.buildRpcCalls[1].buildId, "MOD_AutoPress")
        equal(h.buildRpcCalls[1].debugParam.bNotConsumeMaterials, false)

        -- 4) Esc directly closes main panel and restores game input (no modal layer in between)
        local logMark1 = #h.ph.log
        h.pressKey(_G.Key.ESCAPE)
        equal(panel.isOpen(), false, "Esc must close main panel")
        local restoredGameOnly = false
        for i = logMark1 + 1, #h.ph.log do
            if h.ph.log[i]:find("GameOnly:", 1, true) then restoredGameOnly = true end
        end
        assert(restoredGameOnly, "Esc must restore GameOnly input mode")

        -- 5) Re-open panel -> click manualBuild directly from main bar:
        --    MUST close panel AND restore game input BEFORE calling StartBuildObject!
        h.pressKey(_G.Key.F10)
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        local logMark2 = #h.ph.log
        h.clickAction("manualBuild", function(hit) return hit.buildId == "MOD_AutoPress" end)
        equal(panel.isOpen(), false, "manualBuild must close panel")
        equal(#h.manualPlacementCalls, 1)
        equal(h.manualPlacementCalls[1], "MOD_AutoPress")

        local gameOnlyIdx, startBuildIdx = nil, nil
        for i = logMark2 + 1, #h.ph.log do
            if not gameOnlyIdx and h.ph.log[i]:find("GameOnly:", 1, true) then gameOnlyIdx = i end
            if not startBuildIdx and h.ph.log[i] == "StartBuildObject:MOD_AutoPress" then startBuildIdx = i end
        end
        assert(gameOnlyIdx ~= nil and startBuildIdx ~= nil and gameOnlyIdx < startBuildIdx,
            ("manualBuild must restore game input BEFORE StartBuildObject (gameOnly=%s, startBuild=%s)"):format(
                tostring(gameOnlyIdx), tostring(startBuildIdx)))

        -- 6) Missing craftable material: queueBuildMissingMaterials queues batch goal for missing Ingots
        local campHex = h.world.camps[1].hex
        h.world.stockByCamp[campHex].Ingot = 0
        h.pressKey(_G.Key.F10)
        h.runTick(25)
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        assert(h.findActiveButtonByAction("queueBuildMissingMaterials") ~= nil,
            "missing craftable Ingots must expose Queue Missing button")
        h.clickAction("queueBuildMissingMaterials")
        local savedGoals = assert(goalMod.read(h.goalsPath))
        local foundIngot = false
        for _, g in ipairs(savedGoals) do
            if g.itemId == "Ingot" then foundIngot = true end
        end
        assert(foundIngot, "queueBuildMissingMaterials must enqueue missing Ingot goal")
    end)
    h.cleanup()
    if not okRun then error(errRun, 0) end
end)

test("S2.9 Direct builds require verified journal acceptance, live site identity and a complete snapshot", function()
    local f = newBuildFixture()
    local c = { id = f.campId, guid = f.campGuid, stock = { Wood = 100, Stone = 100 } }
    local snap = { stock = c.stock, camps = { c }, campById = { [c.id] = c } }
    local entry
    for _, e in ipairs(f.mod.readBuildCatalog(f.ctx, { forceRefresh = true })) do
        if e.buildId == "WorkBench" then entry = e end
    end
    local function try(pre)
        local ok, code = f.mod.requestBuild(f.ctx, snap, c.id, entry, pre)
        equal(ok, false)
        return code
    end
    equal(try(nil), "journal_unavailable")
    equal(try(function() end), "before_request_rejected")
    snap.incomplete = true
    equal(try(function() return true end), "snapshot_incomplete")
    equal(#f.buildRpcCalls, 0)
    local site, guid, model = f.addMapObject(704, { buildId = "Furnace", completed = false })
    equal(f.mod.cancelBuild(f.ctx, site, mkGuid(706)), false)
    model.BuildProcess.IsCompleted = function() return true end
    equal(f.mod.cancelBuild(f.ctx, site, guid), false)
    model.BuildProcess.IsCompleted = function() return false end
    f.campModel.GetGroupIdBelongTo = function() return mkGuid(707) end
    equal(f.mod.cancelBuild(f.ctx, site, guid), false)
    equal(#f.cancelRpcCalls, 0)
end)

local function seedStorage(seed, mainStorages)
    mainStorages = mainStorages or {}
    for _, c in ipairs(seed.world.camps) do
        local stMod = {
            IsValid = valid,
            OwnerBaseCampId = c.guid,
            ContainerInfos = {
                { OwnerMapObjectConcreteModelInstanceId = c.chest:GetInstanceId(), Type = 0 },
            },
            GetFullName = function() return "PalBaseCampModuleItemStorage /Transient.MainStor_" .. c.hex end,
            OnAvailableConcreteModel_ServerInternal = function(self, ch)
                self.ContainerInfos[#self.ContainerInfos + 1] = {
                    OwnerMapObjectConcreteModelInstanceId = ch:GetInstanceId(),
                    Type = 0,
                }
            end,
            OnNotAvailableConcreteModel_ServerInternal = function(self, ch)
                local cid = game.guid(ch:GetInstanceId())
                for i = #self.ContainerInfos, 1, -1 do
                    if game.guid(self.ContainerInfos[i].OwnerMapObjectConcreteModelInstanceId) == cid then
                        table.remove(self.ContainerInfos, i)
                    end
                end
            end,
        }
        local skMod = {
            IsValid = valid,
            OwnerBaseCampId = c.guid,
            ItemStackRepInfoArray = {
                Items = {
                    { MapObjectConcreteModelInstanceId = c.chest:GetInstanceId() },
                },
            },
            GetFullName = function() return "PalBaseCampModuleItemStackInfo /Transient.MainStack_" .. c.hex end,
            OnAvailableConcreteModel = function(self, ch)
                self.ItemStackRepInfoArray.Items[#self.ItemStackRepInfoArray.Items + 1] = {
                    MapObjectConcreteModelInstanceId = ch:GetInstanceId(),
                }
            end,
            OnNotAvailableConcreteModel = function(self, ch)
                local cid = game.guid(ch:GetInstanceId())
                local arr = self.ItemStackRepInfoArray.Items
                for i = #arr, 1, -1 do
                    if game.guid(arr[i].MapObjectConcreteModelInstanceId) == cid then
                        table.remove(arr, i)
                    end
                end
            end,
        }
        c.base.ModuleArray = { stMod, skMod }
        mainStorages[c.idx] = stMod
    end
end

local function withBuildHarness(opts, run)
    opts.camps = opts.camps or { { name = "Alpha", stock = { Wood = 50, Ingot = 50 } } }
    local h = newMainV103Harness(opts)
    local originalReplace, originalSnapshot, originalWrite = journal.replace, game.snapshot, configMod.write
    local ok, err = xpcall(function()
        h.pressKey(_G.Key.F10)
        h.clickAction("goalCycleSearchScope")
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        h.order = function() h.clickAction("orderBuild", function(hit) return hit.buildId == "MOD_AutoPress" end) end
        h.pending = function()
            local recs, reason, meta = journal.read(h.ordersPath)
            assert(recs, reason)
            return meta and meta.pendingBuild
        end
        run(h)
    end, debug.traceback)
    journal.replace, game.snapshot, configMod.write = originalReplace, originalSnapshot, originalWrite
    h.cleanup()
    if not ok then error(err, 0) end
end

test("S4.3 Real click journals before RPC and ignores foreign, locationless, ambiguous and duplicate results", function()
    local readBefore, opts = nil, { delayBuild = true }
    withBuildHarness(opts, function(h)
        opts.onBuild = function() readBefore = h.pending() end
        h.order()
        equal(#h.buildRpcCalls, 1)
        equal(readBefore.buildId, "MOD_AutoPress")
        local loc = h.buildRpcCalls[1].location
        equal(readBefore.x, loc.X)
        equal(h.findActiveButtonByAction("orderBuild"), nil)
        equal(h.findActiveButtonByAction("manualBuild"), nil)
        h.emitBuild(62, loc, { GetFullName = function() return "AnotherPlayer" end })
        h.emitBuild(62, { X = loc.X + 100, Y = loc.Y, Z = loc.Z })
        h.emitBuild(62, nil)
        h.emitBuild(60, loc)
        h.emitBuild(0, loc)
        h.emitBuild(999, loc)
        assert(h.pending())
        h.pressKey(_G.Key.F10)
        h.pressKey(_G.Key.F10)
        equal(h.findActiveButtonByAction("orderBuild"), nil)
        h.emitBuild(62, loc)
        equal(h.pending(), nil)
        h.emitBuild(62, loc)
        equal(#h.buildRpcCalls, 1)
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        h.order()
        equal(#h.buildRpcCalls, 2)
        h.emitBuild(17, h.buildRpcCalls[2].location)
        equal(h.pending(), nil)
    end)
end)

test("S4.4 A map reload keeps unresolved builds on disk, rejects old callbacks and never resends on review", function()
    withBuildHarness({ delayBuild = true }, function(h)
        h.order()
        assert(h.pending())
        h.loadMap()
        h.advanceTime(3)
        h.pressKey(_G.Key.F10)
        h.clickAction("goalCycleSearchScope")
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        h.emitBuild(62, h.buildRpcCalls[1].location)
        assert(h.pending())
        equal(h.findActiveButtonByAction("orderBuild"), nil)
        h.clickAction("reviewBuild")
        assert(h.pending())
        h.clickAction("confirmBuildReview")
        equal(h.pending(), nil)
        equal(#h.buildRpcCalls, 1)
        assert(h.findActiveButtonByAction("orderBuild"))
    end)
end)

test("S4.5 A rejected intent write and a fresh incomplete scan each stop the native call", function()
    withBuildHarness({}, function(h)
        local oldSnap = game.snapshot
        game.snapshot = function(...) local snap = oldSnap(...); snap.incomplete = true; return snap end
        h.order()
        equal(#h.buildRpcCalls, 0)
        game.snapshot = oldSnap
        local oldReplace, attempts = journal.replace, 0
        journal.replace = function(path, lines)
            if path:find("orders-", 1, true) then attempts = attempts + 1; return nil, "disk full" end
            return oldReplace(path, lines)
        end
        h.order()
        equal(attempts, 1)
        equal(#h.buildRpcCalls, 0)
        equal(h.pending(), nil)
    end)
end)

test("S4.6 A thrown native call or failed receipt write leaves the build locked for inspection", function()
    withBuildHarness({ onBuild = function() error("simulated transport loss") end }, function(h)
        h.order()
        assert(h.pending())
        equal(#h.buildRpcCalls, 1)
        journal.replace = function() return nil, "cannot settle" end
        h.emitBuild(62, h.buildRpcCalls[1].location)
        assert(h.pending())
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        equal(h.findActiveButtonByAction("orderBuild"), nil)
    end)
end)

test("S4.7 Failed build hooks retry without duplicating successful hooks", function()
    local fail, attempts = true, 0
    withBuildHarness({ onHook = function(sig)
        if sig:find("ReceiveBuildResult", 1, true) then
            attempts = attempts + 1
            if fail then error("not ready") end
        end
    end }, function(h)
        h.order()
        equal(#h.buildRpcCalls, 0)
        fail = false
        h.order()
        equal(#h.buildRpcCalls, 1)
        local count = attempts
        h.order()
        equal(#h.buildRpcCalls, 2)
        equal(attempts, count)
        equal(h.pending(), nil)
    end)
end)

test("S4.8 Code review P0/P1 regressions: weak-ptr farm crop isolation, concurrent diagnostics, private-lock unlink, live unlock & BlueprintClassSoft, buildSite workState", function()
    -- 1. P0-1: setFarmCrop unwraps TWeakObjectPtr and NEVER mutates another farm's UI model
    local savedFind = _G.StaticFindObject
    local savedConstruct = _G.StaticConstructObject
    local savedFindAll = _G.FindAllOf
    local savedFName = _G.FName
    local okP0, errP0 = pcall(function()
        game.resetCaches()
        _G.FName = asName
        local farmAId, farmBId = mkGuid(901), mkGuid(902)
        local curA, curB = "Crop_Berry", "Crop_Berry"
        local farmA = { IsValid = valid, GetInstanceId = function() return farmAId end, GetCurrentCropDataId = function() return asName(curA) end }
        local farmB = { IsValid = valid, GetInstanceId = function() return farmBId end, GetCurrentCropDataId = function() return asName(curB) end }
        local otherReq = 0
        local otherUi = {
            IsValid = valid,
            OwnerModel = { Get = function() return farmB end },
            SelectCropDataId = function() end,
            CanRequestSelectCrop = function() return true end,
            RequestSelectCrop = function() otherReq = otherReq + 1; curB = "Crop_Wheat" end,
        }
        _G.FindAllOf = function(cls) return cls == "PalUIMapObjectFarmBlockRecipeModel" and { otherUi } or {} end
        _G.StaticFindObject = function() return nil end
        _G.StaticConstructObject = nil
        local ctx = { pc = { IsValid = valid, HasAuthority = function() return true end }, mapManager = { IsValid = valid } }
        -- When StaticConstructObject is unavailable, must fail closed and NEVER touch otherUi (farmB)
        local okFail = game.setFarmCrop(ctx, { id = game.guid(farmAId), model = farmA }, "Crop_Wheat")
        equal(okFail, false)
        equal(otherReq, 0)
        equal(curB, "Crop_Berry")
        -- When an existing UI model's TWeakObjectPtr matches farmB via :Get(), it reuses cleanly
        local okMatch = game.setFarmCrop(ctx, { id = game.guid(farmBId), model = farmB }, "Crop_Wheat")
        equal(okMatch, true)
        equal(otherReq, 1)
        equal(curB, "Crop_Wheat")
        -- If newly constructed UI fails OwnerModel bind verification, fails closed without calling RequestSelectCrop
        local silentRejectReq = 0
        local badUi = {
            IsValid = valid,
            SelectCropDataId = function() end,
            CanRequestSelectCrop = function() return true end,
            RequestSelectCrop = function() silentRejectReq = silentRejectReq + 1 end,
        }
        setmetatable(badUi, { __newindex = function() end }) -- ignores OwnerModel write
        _G.FindAllOf = function() return {} end
        _G.StaticConstructObject = function() return badUi end
        local okBindFail = game.setFarmCrop(ctx, { id = game.guid(farmAId), model = farmA }, "Crop_Wheat")
        equal(okBindFail, false)
        equal(silentRejectReq, 0)
    end)
    _G.StaticFindObject = savedFind
    _G.StaticConstructObject = savedConstruct
    _G.FindAllOf = savedFindAll
    _G.FName = savedFName
    if not okP0 then error(errP0, 0) end

    -- 2. P1-1: diagnostics.candidateStatus does NOT falsely block 2nd concurrent managedPickup station
    local st1 = { id = "s1", camp = "c1", outputItem = nil, outputCount = 0, queueCount = 0, canTransportOut = false }
    local st2 = { id = "s2", camp = "c1", outputItem = "Ingot", outputCount = 5, queueCount = 0, canTransportOut = false }
    local snap = {
        camps = { { id = "c1", name = "Alpha" } },
        campById = { c1 = { id = "c1", stock = {}, stockRead = true } },
        stock = {},
        stations = { st1, st2 },
        queued = {},
        inTransit = {},
        awaiting = { Ingot = "s1" },
        awaitingByCamp = { c1 = { Ingot = "s1" } },
        awaitingStations = {
            s1 = { stationId = "s1", camp = "c1", item = "Ingot", managedPickup = true, seen = true },
            s2 = { stationId = "s2", camp = "c1", item = "Ingot", managedPickup = true, seen = true },
        },
        buffered = { Ingot = 5 },
        pending = { Ingot = 5 },
    }
    local st2Status = diagnostics.candidateStatus({
        snapshot = snap,
        cfg = { disabledStations = {} },
        isRemoteDispatchEnabled = function() return true end,
    }, "Ingot", "c1")
    equal(st2Status, "producing")

    -- 3. P1-2: newly private-locked chest is actively uninjected from foreign camps on reconcile
    local shared = freshSharedStorage()
    shared.reset()
    local campAGuid, campBGuid = mkGuid(51), mkGuid(52)
    local chestGuid = mkGuid(501)
    local guildGuid = mkGuid(99)
    local ownerLock = mkGuid(0)
    local foreignRows = {}
    local unavailCalls = 0
    local function mkStorage(cGuid, rows)
        return {
            IsValid = valid,
            OwnerBaseCampId = cGuid,
            bTriggeredReady = true,
            ContainerInfos = rows,
            GetClass = function() return { GetFName = function() return asName("PalBaseCampModuleItemStorage") end } end,
            OnAvailableConcreteModel_ServerInternal = function(_, m)
                rows[#rows + 1] = { OwnerMapObjectConcreteModelInstanceId = m:GetInstanceId() }
            end,
            OnNotAvailableConcreteModel_ServerInternal = function(_, m)
                unavailCalls = unavailCalls + 1
                local target = game.guid(m:GetInstanceId())
                for i = #rows, 1, -1 do
                    if game.guid(rows[i].OwnerMapObjectConcreteModelInstanceId) == target then
                        table.remove(rows, i)
                    end
                end
            end,
        }
    end
    local storA = mkStorage(campAGuid, { { OwnerMapObjectConcreteModelInstanceId = chestGuid } })
    local storB = mkStorage(campBGuid, foreignRows)
    local campA = { IsValid = valid, IsAvailable = function() return true end, bTemporary = false, GetId = function() return campAGuid end, GetGroupIdBelongTo = function() return guildGuid end, ModuleArray = { storA } }
    local campB = { IsValid = valid, IsAvailable = function() return true end, bTemporary = false, GetId = function() return campBGuid end, GetGroupIdBelongTo = function() return guildGuid end, ModuleArray = { storB } }
    local chest = {
        IsValid = valid, bDisposed = false,
        GetInstanceId = function() return chestGuid end,
        GetModelInstanceId = function() return chestGuid end,
        GetBaseCampIdBelongTo = function() return campAGuid end,
        GetItemContainerModule = function() return { IsValid = valid, GetContainer = function() return { IsValid = valid, bIsGuildChestContainer = false } end } end,
        PrivateLockPlayerUId = ownerLock,
    }
    local sCtx = {
        pc = { IsValid = valid, HasAuthority = function() return true end },
        playerState = { IsValid = valid, PlayerUId = mkGuid(7), GuildBelongTo = { IsValid = valid, GetId = function() return guildGuid end, BaseCampIds = { campAGuid, campBGuid } } },
        baseManager = { IsValid = valid, TryGetModel = function(_, g, out) local id = game.guid(g); out.OutModel = (id == game.guid(campAGuid)) and campA or campB; return true end },
        mapManager = { IsValid = valid, FindConcreteModel = function() return chest end, FindModel = function() return { IsValid = valid, BuildProcess = { IsValid = valid, IsCompleted = function() return true end } } end },
    }
    shared.installHooks({ findAllOf = function(c) return c == "PalMapObjectItemChestModel" and { chest } or {} end, hookFn = function() end })
    shared.setEnabled(true, sCtx)
    equal(#foreignRows, 1)
    -- Now player sets a foreign private lock on the chest and reconcile runs
    chest.PrivateLockPlayerUId = mkGuid(888)
    shared.reconcile(sCtx, "lock_check")
    equal(unavailCalls, 1)
    equal(#foreignRows, 0)
    shared.reset()

    -- 4. P1-4 & P1-5: live Tech Tree unlock refresh on cached catalog, BlueprintClassSoft MOD detection, and buildSite workState/fixedWorkers
    local buildMod = freshBuildMod()
    buildMod.reset()
    local unlockedMap = { VanillaBench = false, ModReactor = true }
    local rows = {
        VanillaBench = { MapObjectId = asName("VanillaBench"), TypeA = 1, SortId = 9500 },
        ModReactor = { MapObjectId = asName("ModReactor"), TypeA = 1, SortId = 50 },
    }
    local mapRows = {
        VanillaBench = { bInDevelop = false, BlueprintClassSoft = "/Game/Pal/Blueprint/MapObject/BP_Bench.BP_Bench_C" },
        ModReactor = { bInDevelop = false, BlueprintClassSoft = "/Game/Mods/Reactor/BP_Reactor.BP_Reactor_C" },
    }
    local buildAccess = { IsValid = valid, GetRowNames = function() return { asName("VanillaBench"), asName("ModReactor") } end, BP_FindRow = function(_, fn, out) out.bResult = true; return rows[fn:ToString()] end }
    local mapAccess = { IsValid = valid, BP_FindRow = function(_, fn, out) out.bResult = true; return mapRows[fn:ToString()] end }
    local tech = { IsValid = valid, IsUnlockBuildObject = function(_, fn) return unlockedMap[fn:ToString()] == true end, IsDeniedBuildObject = function() return false end }
    local bCtx = {
        world = "w1", playerId = "p1",
        pc = { IsValid = valid, HasAuthority = function() return true end },
        playerState = { IsValid = valid, GetTechnologyData = function() return tech end },
        mapManager = { IsValid = valid },
    }
    local savedFind2, savedFName2 = _G.StaticFindObject, _G.FName
    _G.FName = asName
    _G.StaticFindObject = function(p)
        if p == "/Script/Pal.Default__PalMasterDataTablesUtility" then
            return { IsValid = valid, GetBuildObjectDataTableAccess = function() return buildAccess end, GetMapObjectDataTableAccess = function() return mapAccess end }
        end
        return nil
    end
    local cat1 = buildMod.readBuildCatalog(bCtx)
    local byId = {}
    for _, e in ipairs(cat1) do byId[e.buildId] = e end
    equal(byId.VanillaBench.isMod, false) -- BlueprintClassSoft starts with /Game/Pal/ so sortId=9500 does NOT false-positive
    equal(byId.ModReactor.isMod, true)    -- BlueprintClassSoft under /Game/Mods/ detected as MOD
    equal(byId.VanillaBench.unlocked, false)
    -- Unlock in Tech Tree without forceRefresh -> cached catalog MUST reflect unlocked=true immediately!
    unlockedMap.VanillaBench = true
    local cat2 = buildMod.readBuildCatalog(bCtx)
    local byId2 = {}
    for _, e in ipairs(cat2) do byId2[e.buildId] = e end
    equal(byId2.VanillaBench.unlocked, true)
    -- P1-5: readBuildSites includes workState, assignableFixedType, fixedWorkers
    local siteGuid, workGuid = mkGuid(701), mkGuid(702)
    local campModel = {
        IsValid = valid,
        GetId = function() return campAGuid end,
        MapObjectCollection = { IsValid = valid, MapObjectInstanceIdRepInfoArray = { Items = { { InstanceId = siteGuid } } } },
    }
    local workObj = {
        IsValid = valid,
        CurrentState = 1,
        GetId = function() return workGuid end,
        GetProgressRate = function() return 0.4 end,
        GetAssignableFixedType = function() return 2 end,
        AssignLocations = { {}, {} },
        AssignRepInfoArray = { Items = {
            { WorkAssign = { IsValid = valid, IsAssigned = function() return true end, IsFixed = function() return true end, GetAssignedIndividualId = function() return { InstanceId = mkGuid(801) } end } },
        } },
    }
    bCtx.mapManager.FindModel = function()
        return {
            IsValid = valid,
            BuildObjectId = asName("ModReactor"),
            MapObjectMasterDataId = asName("ModReactor"),
            BuildProcess = { IsValid = valid, IsCompleted = function() return false end, GetWorkProgress = function() return workObj end },
        }
    end
    local sites = buildMod.readBuildSites(bCtx, { { id = game.guid(campAGuid), guid = campAGuid, model = campModel } }, {})
    equal(#sites, 1)
    equal(sites[1].workState, 1)
    equal(sites[1].assignableFixedType, 2)
    equal(sites[1].fixedWorkers, 1)
    equal(sites[1].assignedCount, 1)
    _G.StaticFindObject = savedFind2
    _G.FName = savedFName2
    buildMod.reset()
end)

test("S4.9 Live QA root-cause regressions: callable-table FName & shared storage ignores optional ItemStackInfo/zero-GUID/non-storage subclasses", function()
    -- 1. UE4SS FName is a callable table/userdata (type(FName) ~= "function"): must still invoke FName()!
    local savedFName, savedFind = _G.FName, _G.StaticFindObject
    local okFn, errFn = pcall(function()
        local fnameCalls = 0
        _G.FName = setmetatable({}, {
            __call = function(_, s)
                fnameCalls = fnameCalls + 1
                return asName(s)
            end,
        })
        assert(type(_G.FName) == "table", "simulate UE4SS non-function callable FName")
        local buildMod = freshBuildMod()
        buildMod.reset()
        local rows = { Bench = { MapObjectId = asName("Bench"), TypeA = 1 } }
        local buildAccess = {
            IsValid = valid,
            GetRowNames = function() return { asName("Bench") } end,
            BP_FindRow = function(_, fn, out)
                assert(type(fn) == "table" and fn.ToString, "BP_FindRow must receive FName object, never raw string")
                out.bResult = true
                return rows[fn:ToString()]
            end,
        }
        _G.StaticFindObject = function(p)
            if p == "/Script/Pal.Default__PalMasterDataTablesUtility" then
                return { IsValid = valid, GetBuildObjectDataTableAccess = function() return buildAccess end }
            end
            return nil
        end
        local cat = buildMod.readBuildCatalog({
            world = "w_fn", playerId = "p_fn",
            pc = { IsValid = valid, HasAuthority = function() return true end },
            playerState = { IsValid = valid, GetTechnologyData = function() return { IsValid = valid, IsUnlockBuildObject = function() return true end, IsDeniedBuildObject = function() return false end } end },
            mapManager = { IsValid = valid },
        }, { forceRefresh = true })
        equal(#cat, 1)
        assert(fnameCalls >= 2, "callable-table FName must be invoked by makeFName")
        buildMod.reset()
    end)
    _G.FName, _G.StaticFindObject = savedFName, savedFind
    if not okFn then error(errFn, 0) end

    -- 2. Shared storage: optional ItemStackInfo omitting empty chests, zero-GUID ContainerInfos slots,
    --    and non-storage chest subclasses excluded by home camp MUST NOT trigger storage_unconfirmed (lastError == nil)!
    local f = newSharedStorageFixture()
    local a, b = f.addCamp(1), f.addCamp(2)
    local normalChest = f.addChest(a, 501)
    -- Add a zero-GUID slot in Camp B's ContainerInfos (valid struct, empty GUID)
    b.storage.ContainerInfos[#b.storage.ContainerInfos + 1] = { OwnerMapObjectConcreteModelInstanceId = mkGuid(0) }
    -- Add a special FeedBox/Cooler chest NOT accepted by its own home camp A's ItemStorage
    local feedBox = f.addChest(a, 502, { preRegistered = false })
    -- Simulate Palworld ItemStackInfo ignoring empty chests on Camp B
    b.stackInfo.OnAvailableConcreteModel = function() end
    local st = f.mod.reconcile(f.ctx, "order_build")
    equal(st.lastError, nil, "optional stackErr, zero-GUID slot, and home-excluded chest must NOT set lastError")
    equal(st.injectedLinks, 1, "normalChest must still be linked into Camp B")
    assert(f.hasContainer(b, normalChest), "Camp B must receive normalChest")
    assert(not f.hasContainer(b, feedBox), "Camp B must NOT attempt to inject home-excluded feedBox")
    f.mod.reset()

    -- 3. UE4SS InvalidObject trap: non-storage modules in camp.ModuleArray return truthy InvalidObject
    --    for missing properties/methods; discoverCampModules must skip them and find real ItemStorage.
    local f2 = newSharedStorageFixture()
    local c1, c2 = f2.addCamp(11), f2.addCamp(12)
    local chest1 = f2.addChest(c1, 601)
    local invalidObj = setmetatable({}, {
        __len = function() error("InvalidObject has no length") end,
        __index = function() return nil end,
    })
    local function makeOtherModule(className, campGuid)
        return setmetatable({
            IsValid = function() return true end,
            GetFullName = function() return className .. " /Game/World:PersistentLevel." .. className .. "_1" end,
            OwnerBaseCampId = campGuid,
        }, {
            __index = function() return invalidObj end,
        })
    end
    -- Prepend Energy and FacilityReservation modules ahead of real ItemStorage & ItemStackInfo
    -- AND simulate Palworld's real server runtime where bTriggeredReady remains false on live modules.
    c1.storage.bTriggeredReady = false
    c2.storage.bTriggeredReady = false
    c1.stackInfo.bTriggeredReady = false
    c2.stackInfo.bTriggeredReady = false
    table.insert(c1.ModuleArray, 1, makeOtherModule("PalBaseCampModuleEnergy", c1.guid))
    table.insert(c1.ModuleArray, 2, makeOtherModule("PalBaseCampModuleFacilityReservation", c1.guid))
    table.insert(c2.ModuleArray, 1, makeOtherModule("PalBaseCampModuleEnergy", c2.guid))
    table.insert(c2.ModuleArray, 2, makeOtherModule("PalBaseCampModuleFacilityReservation", c2.guid))
    local st2 = f2.mod.reconcile(f2.ctx, "enable")
    equal(st2.lastError, nil, "bTriggeredReady=false & InvalidObject sibling modules must NOT block shared storage")
    equal(st2.lastStackError, nil, "bTriggeredReady=false & InvalidObject sibling modules must NOT block stackInfo")
    equal(st2.injectedLinks, 1, "real ItemStorage must be found and linked")
    assert(f2.hasContainer(c2, chest1), "Camp 2 must link chest1 via its real ItemStorage")
    f2.mod.reset()
end)

-- ===========================================================================
-- SUITE 5: Palworld 1.1 Compatibility & Shared Storage Hardening
-- ===========================================================================

test("S5.1 Palworld 1.1 EPalMapObjectOperationResult auto-detection, 63=success, 62=exceed_player_limit, 61=pending ignored, 19/8/9/60 codes & 1.0 schema fallback", function()
    -- 1. Global StaticFindObject auto-detection via /Script/Pal.PalBaseCampModuleProductionSupply
    local savedStaticFind = _G.StaticFindObject
    local okAuto, errAuto = pcall(function()
        local probePresent = true
        _G.StaticFindObject = function(path)
            if probePresent and path == "/Script/Pal.PalBaseCampModuleProductionSupply" then
                return { IsValid = valid }
            end
            return nil
        end

        local bm = freshBuildMod()
        bm.reset()
        bm.setPalworld11(nil)
        equal(bm.isPalworld11(), true, "1.1 probe must auto-detect Palworld 1.1")

        local r63 = bm.describeBuildResult(63)
        equal(r63.ok, true)
        equal(r63.code, "success")
        equal(r63.rawResult, 63)

        local r62 = bm.describeBuildResult(62)
        equal(r62.ok, false, "62 must NOT be treated as success in Palworld 1.1")
        equal(r62.code, "exceed_player_limit")
        equal(r62.rawResult, 62)

        local r61 = bm.describeBuildResult(61)
        equal(r61.ok, false)
        equal(r61.code, "pending_reservation")

        local r19 = bm.describeBuildResult(19)
        equal(r19.ok, false)
        equal(r19.code, "not_enough_materials")

        local r8 = bm.describeBuildResult(8)
        equal(r8.ok, false)
        equal(r8.code, "exceed_max_in_camp")

        local r9 = bm.describeBuildResult(9)
        equal(r9.ok, false)
        equal(r9.code, "exceed_max_in_camp_expedition")

        local r60 = bm.describeBuildResult(60)
        equal(r60.ok, false)
        equal(r60.code, "no_blueprint")

        -- When probe is absent, reset clears detection cache and falls back to 1.0 schema (62/60/17/36)
        probePresent = false
        bm.reset()
        equal(bm.isPalworld11(), false, "missing 1.1 probe must fall back to Palworld 1.0")

        local v10_62 = bm.describeBuildResult(62)
        equal(v10_62.ok, true)
        equal(v10_62.code, "success")

        local v10_60 = bm.describeBuildResult(60)
        equal(v10_60.ok, false)
        equal(v10_60.code, "pending_reservation")

        local v10_17 = bm.describeBuildResult(17)
        equal(v10_17.ok, false)
        equal(v10_17.code, "not_enough_materials")

        local v10_36 = bm.describeBuildResult(36)
        equal(v10_36.ok, false)
        equal(v10_36.code, "exceed_max_in_camp")
        bm.reset()
    end)
    _G.StaticFindObject = savedStaticFind
    if not okAuto then error(errAuto, 0) end

    -- 2. End-to-end requestBuild + ReceiveBuildResult hook in Palworld 1.1 mode
    local f11 = newBuildFixture()
    local baseFind11 = f11.ctx.staticFindObject
    f11.ctx.staticFindObject = function(path)
        if path == "/Script/Pal.PalBaseCampModuleProductionSupply" then
            return { IsValid = valid }
        end
        return baseFind11(path)
    end
    equal(f11.mod.isPalworld11(f11.ctx), true)

    local camp11 = { id = f11.campId, guid = f11.campGuid, stock = { Wood = 200, Stone = 200 } }
    local snap11 = { stock = camp11.stock, camps = { camp11 }, campById = { [camp11.id] = camp11 } }
    local bench11
    for _, e in ipairs(f11.mod.readBuildCatalog(f11.ctx, { forceRefresh = true })) do
        if e.buildId == "WorkBench" then bench11 = e end
    end
    assert(bench11, "WorkBench entry must exist")

    -- Async submission: 61 (pending reservation) and out-of-range 64/0 are ignored; 63 settles as success
    local okSub, codeSub, _, detSub = f11.mod.requestBuild(f11.ctx, snap11, camp11.id, bench11, function() return true end)
    equal(okSub, true)
    equal(codeSub, "submitted")
    local loc11 = detSub.transform.Location

    f11.hooks.buildResult(wrapParam(f11.ctx.playerState), wrapParam(61), wrapParam({ InstallLocation = loc11, CurrentBuildingNum = 1 }))
    f11.hooks.buildResult(wrapParam(f11.ctx.playerState), wrapParam(64), wrapParam({ InstallLocation = loc11, CurrentBuildingNum = 1 }))
    f11.hooks.buildResult(wrapParam(f11.ctx.playerState), wrapParam(0), wrapParam({ InstallLocation = loc11, CurrentBuildingNum = 1 }))
    equal(#f11.receivedResults, 0, "61/64/0 must be ignored and leave build pending in 1.1")
    local okDup, codeDup = f11.mod.requestBuild(f11.ctx, snap11, camp11.id, bench11, function() return true end)
    equal(okDup, false)
    equal(codeDup, "pending_build")

    f11.hooks.buildResult(wrapParam(f11.ctx.playerState), wrapParam(63), wrapParam({ InstallLocation = loc11, CurrentBuildingNum = 4 }))
    equal(#f11.receivedResults, 1, "63 must settle pending build in 1.1")
    equal(f11.receivedResults[1].ok, true)
    equal(f11.receivedResults[1].code, "success")
    equal(f11.receivedResults[1].rawResult, 63)

    -- Sync 62 in 1.1 MUST be rejected as exceed_player_limit (NEVER success!)
    f11.setNextSyncResult(62)
    local ok62, code62, _, det62 = f11.mod.requestBuild(f11.ctx, snap11, camp11.id, bench11, function() return true end)
    equal(ok62, false, "62 must reject in 1.1")
    equal(code62, "exceed_player_limit")
    equal(det62.nativeResult.ok, false)
    equal(det62.nativeResult.rawResult, 62)

    -- Sync 19, 8, 9, 60 in 1.1
    local expectedV11Errors = {
        { raw = 19, code = "not_enough_materials" },
        { raw = 8,  code = "exceed_max_in_camp" },
        { raw = 9,  code = "exceed_max_in_camp_expedition" },
        { raw = 60, code = "no_blueprint" },
    }
    for _, tc in ipairs(expectedV11Errors) do
        f11.setNextSyncResult(tc.raw)
        local okE, codeE, _, detE = f11.mod.requestBuild(f11.ctx, snap11, camp11.id, bench11, function() return true end)
        equal(okE, false, "v1.1 code " .. tc.raw .. " must fail")
        equal(codeE, tc.code)
        equal(detE.nativeResult.ok, false)
        equal(detE.nativeResult.rawResult, tc.raw)
    end

    -- 3. End-to-end requestBuild + ReceiveBuildResult hook in Palworld 1.0 mode (probe absent)
    local f10 = newBuildFixture()
    equal(f10.mod.isPalworld11(f10.ctx), false)
    local camp10 = { id = f10.campId, guid = f10.campGuid, stock = { Wood = 200, Stone = 200 } }
    local snap10 = { stock = camp10.stock, camps = { camp10 }, campById = { [camp10.id] = camp10 } }
    local bench10
    for _, e in ipairs(f10.mod.readBuildCatalog(f10.ctx, { forceRefresh = true })) do
        if e.buildId == "WorkBench" then bench10 = e end
    end
    local ok10Sub, code10Sub, _, det10Sub = f10.mod.requestBuild(f10.ctx, snap10, camp10.id, bench10, function() return true end)
    equal(ok10Sub, true)
    equal(code10Sub, "submitted")
    local loc10 = det10Sub.transform.Location

    -- In 1.0, 60 is pending_reservation (ignored) and 63 is > maxCode=62 (ignored)
    f10.hooks.buildResult(wrapParam(f10.ctx.playerState), wrapParam(60), wrapParam({ InstallLocation = loc10, CurrentBuildingNum = 1 }))
    f10.hooks.buildResult(wrapParam(f10.ctx.playerState), wrapParam(63), wrapParam({ InstallLocation = loc10, CurrentBuildingNum = 1 }))
    equal(#f10.receivedResults, 0, "60 and 63 must be ignored in 1.0 schema")

    -- In 1.0, 62 settles as success
    f10.hooks.buildResult(wrapParam(f10.ctx.playerState), wrapParam(62), wrapParam({ InstallLocation = loc10, CurrentBuildingNum = 2 }))
    equal(#f10.receivedResults, 1)
    equal(f10.receivedResults[1].ok, true)
    equal(f10.receivedResults[1].code, "success")

    -- In 1.0, 17=not_enough_materials and 36=exceed_max_in_camp still map cleanly
    f10.setNextSyncResult(17)
    local ok17, code17 = f10.mod.requestBuild(f10.ctx, snap10, camp10.id, bench10, function() return true end)
    equal(ok17, false)
    equal(code17, "not_enough_materials")

    f10.setNextSyncResult(36)
    local ok36, code36 = f10.mod.requestBuild(f10.ctx, snap10, camp10.id, bench10, function() return true end)
    equal(ok36, false)
    equal(code36, "exceed_max_in_camp")
end)

test("S5.2 Palworld 1.1 Expedition CharacterID (with 1.0 TribeId fallback), Production Reservation finalizeStation idle/queued/unknownPending & prepareOrder codes 6/7/8", function()
    local savedFind = _G.StaticFindObject
    local savedConstruct = _G.StaticConstructObject
    local savedFindAll = _G.FindAllOf
    local savedFName = _G.FName

    local okRun, errRun = xpcall(function()
        game.resetCaches()
        _G.FName = asName
        local guildGuid = mkGuid(900)
        local campGuid = mkGuid(1)
        local campHex = game.guid(campGuid)
        local expGuid = mkGuid(710)

        -- 1. Expedition individual entries: 1.1 CharacterID (TribeId throws!) + 1.0 TribeId fallback
        local tribeLookupCalls = 0
        local infoV11 = setmetatable({
            NickName = asName(""),
            Strength = 500,
            CharacterID = asName("Anubis"),
        }, {
            __index = function(_, k)
                if k == "TribeId" then
                    error("TribeId removed in Palworld 1.1")
                end
                return nil
            end,
        })
        local infoV10 = setmetatable({
            NickName = asName(""),
            Strength = 300,
            TribeId = 42,
        }, {
            __index = function(_, k)
                if k == "CharacterID" then
                    error("CharacterID absent in Palworld 1.0")
                end
                return nil
            end,
        })
        local expModel = {
            IsValid = valid,
            State = 2,
            TargetMissionId = asName("Mission_Cave"),
            GetBaseCampIdBelongTo = function() return campGuid end,
            GetInstanceId = function() return expGuid end,
            GetModelInstanceId = function() return expGuid end,
            AssignedInfo = {
                IsValid = valid,
                RepInfoArray = {
                    Items = {
                        { IndividualInfo = infoV11 },
                        { IndividualInfo = infoV10 },
                    },
                },
            },
        }

        -- 2. Workstations covering 1.1 Production Reservation states & normal idle station
        local function makeStation(num, opts)
            opts = opts or {}
            local g = mkGuid(num)
            local slot = {
                IsValid = valid,
                StackCount = opts.outCount or 0,
                ItemId = { StaticId = asName(opts.outItem or "None") },
                GetSlotId = function() return { ContainerId = { ID = mkGuid(num + 5000) }, SlotIndex = 0 } end,
            }
            local m = {
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return campGuid end,
                GetInstanceId = function() return g end,
                GetModelInstanceId = function() return g end,
                RecipeIds = { asName("refine_ingot") },
                GetCurrentRecipeId = function() return asName(opts.curRecipe or "None") end,
                GetRemainCreateNum = function() return opts.remain or 0 end,
                GetProductSlot = function() return slot end,
                IsTransportToStorage = function() return true end,
                ProductionMode = opts.prodMode,
                ProductionState = opts.prodState,
                PendingProductNum = opts.pendingNum,
                GetProductionMode = opts.getProdMode,
                GetProductionState = opts.getProdState,
                GetPendingProductNum = opts.getPendingNum,
            }
            return g, game.guid(g), m
        end

        local gIdle, idIdle, mIdle = makeStation(721, { prodMode = 0, prodState = 0, pendingNum = 0 })
        local gMode, idMode, mMode = makeStation(722, { prodMode = 1, prodState = 0, pendingNum = 0 })
        local gState, idState, mState = makeStation(723, { prodMode = 0, prodState = 2, pendingNum = 0 })
        local gPendKnown, idPendKnown, mPendKnown = makeStation(724, {
            curRecipe = "refine_ingot", remain = 0, prodMode = 1, prodState = 1, pendingNum = 3,
        })
        local gPendUnk, idPendUnk, mPendUnk = makeStation(725, {
            curRecipe = "None", remain = 0,
            getProdMode = function() return 1 end,
            getProdState = function() return 2 end,
            getPendingNum = function() return 4 end,
        })

        local concreteMap = {
            [game.guid(expGuid)] = expModel,
            [idIdle] = mIdle,
            [idMode] = mMode,
            [idState] = mState,
            [idPendKnown] = mPendKnown,
            [idPendUnk] = mPendUnk,
        }
        local campModel = {
            IsValid = valid,
            IsAvailable = valid,
            GetGroupIdBelongTo = function() return guildGuid end,
            GetId = function() return campGuid end,
            GetBaseCampName = function() return asName("V11Base") end,
        }
        local palUtil = {
            IsValid = valid,
            GetCharacterIDFromTribeID = function(_, tribeId)
                tribeLookupCalls = tribeLookupCalls + 1
                if tribeId == 42 then return asName("Pengullet") end
                return asName("None")
            end,
        }
        local recipeAccess = {
            IsValid = valid,
            GetRowNames = function() return { asName("refine_ingot") } end,
            BP_FindRow = function(_, fn, out)
                if fn:ToString() == "refine_ingot" then
                    if type(out) == "table" then out.bResult = true end
                    return {
                        Product_Id = asName("Ingot"),
                        Product_Count = 2,
                        Material1_Id = asName("Ore"),
                        Material1_Count = 2,
                    }
                end
                if type(out) == "table" then out.bResult = false end
                return nil
            end,
        }
        local masterUtil = {
            IsValid = valid,
            GetItemRecipeDataTableAccess = function() return recipeAccess end,
        }
        local uiUtil = {
            IsValid = valid,
            GetItemName = function(_, _, fn, out) out.outName = asName(fn:ToString()) end,
            GetDisplayNickName = function(_, _, fn, _, out)
                local names = { Anubis = "阿努比斯", Pengullet = "企丸丸" }
                out.OutNickName = asName(names[fn:ToString()] or fn:ToString())
            end,
        }

        local canStartCode = 0
        local startProdCalls = 0
        local convertClass = { IsValid = valid, _cls = "PalUIConvertItemModel" }
        _G.StaticFindObject = function(path)
            if path == "/Script/Pal.Default__PalUtility" then return palUtil end
            if path == "/Script/Pal.Default__PalMasterDataTablesUtility" then return masterUtil end
            if path == "/Script/Pal.Default__PalUIUtility" then return uiUtil end
            if path == "/Script/Pal.PalUIConvertItemModel" then return convertClass end
            return nil
        end
        _G.StaticConstructObject = function(cls)
            if cls == convertClass then
                local settings = {
                    IsValid = valid,
                    SelectRecipe = function(self, id) self._id = id:ToString() end,
                    CalcMaxProductableNum = function() return 10 end,
                    SetProductNumByInput = function(self, n) self._n = n end,
                    GetRecipeId = function(self) return asName(self._id or "None") end,
                    GetProductNum = function(self) return self._n or 0 end,
                }
                return {
                    IsValid = valid,
                    ProductSettingModel = settings,
                    Initialize = function() end,
                    CanStartProduction = function() return canStartCode end,
                    StartProduction = function() startProdCalls = startProdCalls + 1 end,
                }
            end
            return nil
        end
        _G.FindAllOf = function(cls)
            if cls == "PalMapObjectCharacterTeamMissionModel" then return { expModel } end
            if cls == "PalMapObjectConvertItemModel" then return { mIdle, mMode, mState, mPendKnown, mPendUnk } end
            return {}
        end

        local ctx = {
            pc = { IsValid = valid, HasAuthority = valid },
            guild = game.guid(guildGuid),
            currentCamp = campHex,
            playerState = {
                IsValid = valid,
                GuildBelongTo = { IsValid = valid, GetId = function() return guildGuid end, BaseCampIds = { campGuid } },
                GetTechnologyData = function()
                    return {
                        IsValid = valid,
                        IsUnlockCraftRecipe = function(_, fn) return fn:ToString() == "refine_ingot" end,
                        IsDeniedRecipe = function() return false end,
                    }
                end,
            },
            baseManager = {
                IsValid = valid,
                TryGetModel = function(_, g, out)
                    if game.guid(g) == campHex then out.OutModel = campModel; return true end
                    return false
                end,
            },
            mapManager = {
                IsValid = valid,
                FindConcreteModel = function(_, g) return concreteMap[game.guid(g)] end,
                FindModel = function() return { IsValid = valid, GroupIdBelongTo = guildGuid } end,
            },
        }

        local snap = game.snapshot(ctx)

        -- Assert expedition CharacterID (1.1) + TribeId fallback (1.0)
        equal(#(snap.expeditions or {}), 1)
        local exp = snap.expeditions[1]
        equal(exp.assignedCount, 2)
        equal(exp.totalStrength, 800)
        equal(exp.assignedPals[1], "阿努比斯", "1.1 CharacterID must resolve directly even when TribeId throws")
        equal(exp.assignedPals[2], "企丸丸", "1.0 TribeId fallback must still resolve via GetCharacterIDFromTribeID")
        equal(tribeLookupCalls, 1, "GetCharacterIDFromTribeID must only run when CharacterID is absent")

        -- Assert finalizeStation 1.1 Production Reservation fields, idle=false, queued & unknownPending
        local stIdle = snap.stationIds[idIdle]
        local stMode = snap.stationIds[idMode]
        local stState = snap.stationIds[idState]
        local stPendKnown = snap.stationIds[idPendKnown]
        local stPendUnk = snap.stationIds[idPendUnk]

        equal(stIdle.idle, true, "normal idle station must remain idle=true")
        equal(stIdle.productionMode, 0)
        equal(stIdle.productionState, 0)
        equal(stIdle.pendingProductNum, 0)

        -- Sticky ProductionMode=1 with idle state, 0 pending, and no active recipe must NOT permanently deadlock the station.
        equal(stMode.idle, true, "sticky ProductionMode=1 with idle state and 0 pending must remain idle=true")
        equal(stMode.productionMode, 1)

        equal(stState.idle, false, "ProductionState=2 must mark station idle=false")
        equal(stState.productionState, 2)

        equal(stPendKnown.idle, false, "PendingProductNum>0 with known recipe must mark station idle=false")
        equal(stPendKnown.pendingProductNum, 3)
        equal(stPendKnown.queueItem, "Ingot")
        equal(stPendKnown.queueCount, 6, "3 pending batches * 2 output = 6 queued")
        equal(snap.queued.Ingot, 6, "snapshot.queued must include PendingProductNum units")
        equal(stPendKnown.waitingOutput, false)
        local slot = mPendKnown:GetProductSlot()
        slot.StackCount, slot.ItemId.StaticId, mPendKnown.ProductionState = 10, asName("Ingot"), 3
        local waiting = game.snapshot(ctx).stationIds[idPendKnown]
        equal(waiting.waitingOutput, true)
        equal(waiting.queueCount, 6)
        equal(waiting.outputCount, 10)
        slot.StackCount, slot.ItemId.StaticId, mPendKnown.ProductionState = 0, asName("None"), 1

        equal(stPendUnk.idle, false, "PendingProductNum>0 without recipe must mark station idle=false")
        equal(stPendUnk.pendingProductNum, 4)
        equal(stPendUnk.queueUnknown, true)
        equal(snap.unknownPending[idPendUnk], true, "snapshot.unknownPending must track unresolved reservation")

        -- Automation must never clobber reserved stations via startOrder or planner
        local beforeCalls = 0
        local recipe = snap.recipes["refine_ingot"]
        local okRes, whyRes = game.startOrder(ctx, stState, recipe, 1, function() beforeCalls = beforeCalls + 1 end)
        equal(okRes, nil)
        equal(whyRes, "设备已变动")
        equal(beforeCalls, 0)

        -- Verify planner never dispatches to active reserved stations (clone snap with only reserved stations & plenty of Ore)
        snap.stock.Ore = 100
        snap.campById[campHex].stock.Ore = 100
        snap.campById[campHex].stockRead = true
        snap.stations = { stState, stPendKnown, stPendUnk }
        snap.queued = {}
        snap.pending = {}
        snap.unknownPending = {}
        local reservedGoal = { { id = "g1", itemId = "Ingot", target = 10, campId = campHex, enabled = true, priority = 1 } }
        local plannedAct = planner.nextForGoals(snap, reservedGoal, {}, nil, {})
        equal(plannedAct, nil, "planner must never schedule work on 1.1 reserved stations")
        -- Adding stIdle back makes the exact same goal runnable on stIdle only
        snap.stations = { stState, stPendKnown, stPendUnk, stIdle }
        snap.recipesByOutput = nil
        snap.stationsByRecipe = nil
        local idleAct, idleWhy = planner.nextForGoals(snap, reservedGoal, {}, nil, {})
        assert(idleAct and idleAct.station == stIdle,
            "planner must only pick the truly idle station (got act=" .. tostring(idleAct and idleAct.kind)
            .. " why=" .. tostring(idleWhy and idleWhy.code) .. ":" .. tostring(idleWhy and idleWhy.message) .. ")")

        -- 3. prepareOrder maps 1.1 EPalUIConvertItemRequestStartResponse codes 6, 7, 8
        local expectedStartResponses = {
            { codeVal = 6, why = "设备未开启生产预留", kind = "recipe" },
            { codeVal = 7, why = "生产预留数量无效", kind = "recipe" },
            { codeVal = 8, why = "生产模式无效", kind = "recipe" },
        }
        for _, tc in ipairs(expectedStartResponses) do
            canStartCode = tc.codeVal
            local okOrd, whyOrd, kindOrd, detailOrd = game.startOrder(ctx, stIdle, recipe, 2, function()
                beforeCalls = beforeCalls + 1
            end)
            equal(okOrd, nil, "CanStartProduction=" .. tc.codeVal .. " must fail")
            equal(whyOrd, tc.why)
            equal(kindOrd, tc.kind)
            contains(detailOrd, "canStart=" .. tc.codeVal)
        end
        equal(beforeCalls, 0)
        equal(startProdCalls, 0)
    end, debug.traceback)

    _G.StaticFindObject = savedFind
    _G.StaticConstructObject = savedConstruct
    _G.FindAllOf = savedFindAll
    _G.FName = savedFName
    game.resetCaches()
    if not okRun then error(errRun, 0) end
end)

test("S5.3 Shared Storage POST-hooks, foreign_link_dropped dirty flag, verifyCampLinks (onOpenBuildMenu + buildOps.submit), PasswordLock/GuildSecurity & homeAccepted Type filtering", function()
    -- 1. Live _G.RegisterHook uses 3-arg POST-hook (path, noopPre, fn) and NEVER calls OnRep_ContainerInfos / OnUpdateItemContainer*
    local savedRegHook = _G.RegisterHook
    local okPost, errPost = xpcall(function()
        local calls = {}
        _G.RegisterHook = function(...)
            local argc = select("#", ...)
            local path, a2, a3 = ...
            calls[#calls + 1] = { argc = argc, path = path, pre = a2, post = a3 }
            return 1, 2
        end

        local sharedLive = freshSharedStorage()
        local guildGuid = mkGuid(900)
        local playerGuid = mkGuid(777)
        local campAGuid, campBGuid = mkGuid(1), mkGuid(2)
        local chestAGuid = mkGuid(301)
        local forbiddenTrapCalled = false

        local function makeTrappedStorage(cGuid, rows)
            local mod = {
                IsValid = valid,
                OwnerBaseCampId = cGuid,
                ContainerInfos = rows,
                GetFullName = function() return "PalBaseCampModuleItemStorage /Transient.Trapped_" .. game.guid(cGuid) end,
                OnAvailableConcreteModel_ServerInternal = function(self, ch)
                    self.ContainerInfos[#self.ContainerInfos + 1] = { OwnerMapObjectConcreteModelInstanceId = ch:GetInstanceId(), Type = 0 }
                end,
                OnNotAvailableConcreteModel_ServerInternal = function(self, ch)
                    local cid = game.guid(ch:GetInstanceId())
                    for i = #self.ContainerInfos, 1, -1 do
                        if game.guid(self.ContainerInfos[i].OwnerMapObjectConcreteModelInstanceId) == cid then
                            table.remove(self.ContainerInfos, i)
                        end
                    end
                end,
                OnRep_ContainerInfos = function()
                    forbiddenTrapCalled = true
                    error("OnRep_ContainerInfos MUST NEVER BE CALLED")
                end,
                OnUpdateItemContainer = function()
                    forbiddenTrapCalled = true
                    error("OnUpdateItemContainer MUST NEVER BE CALLED")
                end,
                OnUpdateItemContainer_ServerInternal = function()
                    forbiddenTrapCalled = true
                    error("OnUpdateItemContainer_ServerInternal MUST NEVER BE CALLED")
                end,
            }
            return mod
        end

        local storA = makeTrappedStorage(campAGuid, { { OwnerMapObjectConcreteModelInstanceId = chestAGuid, Type = 0 } })
        local storB = makeTrappedStorage(campBGuid, {})
        local campA = { IsValid = valid, IsAvailable = valid, bTemporary = false, GetId = function() return campAGuid end, GetGroupIdBelongTo = function() return guildGuid end, ModuleArray = { storA } }
        local campB = { IsValid = valid, IsAvailable = valid, bTemporary = false, GetId = function() return campBGuid end, GetGroupIdBelongTo = function() return guildGuid end, ModuleArray = { storB } }
        local chestA = {
            IsValid = valid, bDisposed = false,
            GetInstanceId = function() return chestAGuid end,
            GetModelInstanceId = function() return chestAGuid end,
            GetBaseCampIdBelongTo = function() return campAGuid end,
            GetItemContainerModule = function() return { IsValid = valid, GetContainer = function() return { IsValid = valid, bIsGuildChestContainer = false } end } end,
        }
        local liveCtx = {
            pc = { IsValid = valid, HasAuthority = valid, GetPlayerUId = function() return playerGuid end },
            playerState = { IsValid = valid, PlayerUId = playerGuid, GuildBelongTo = { IsValid = valid, GetId = function() return guildGuid end, BaseCampIds = { campAGuid, campBGuid } } },
            baseManager = { IsValid = valid, TryGetModel = function(_, g, out) out.OutModel = (game.guid(g) == game.guid(campAGuid)) and campA or campB; return true end },
            mapManager = { IsValid = valid, FindConcreteModel = function() return chestA end, FindModel = function() return { IsValid = valid, BuildProcess = { IsValid = valid, IsCompleted = valid } } end },
            guild = game.guid(guildGuid),
            playerId = game.guid(playerGuid),
            currentCamp = game.guid(campBGuid),
        }

        local dirtyList = {}
        local okInst, infoInst = sharedLive.installHooks({
            getContext = function() return liveCtx end,
            isEnabled = function() return true end,
            onDirty = function(r) dirtyList[#dirtyList + 1] = r end,
            findAllOf = function(cls) return cls == "PalMapObjectItemChestModel" and { chestA } or {} end,
            clock = function() return 10.0 end,
        })
        equal(okInst, true)
        equal(infoInst.hookCount, 6)
        equal(#calls, 6)

        local openMenuPre = nil
        for _, c in ipairs(calls) do
            assert(not c.path:find("OnRep_ContainerInfos", 1, true), "must never hook OnRep_ContainerInfos")
            assert(not c.path:find("OnUpdateItemContainer", 1, true), "must never hook OnUpdateItemContainer*")
            if c.path:find("OnOpenMenu", 1, true) then
                -- OnOpenMenu MUST be a 2-arg PRE-hook so missing links repair BEFORE vanilla B-menu renders.
                equal(c.argc, 2, "OnOpenMenu MUST register as a 2-arg PRE-hook: " .. tostring(c.path))
                equal(type(c.pre), "function", "OnOpenMenu PRE-hook must be a function")
                openMenuPre = c.pre
            else
                equal(c.argc, 3, "live _G.RegisterHook MUST pass 3 args (path, noopPre, postFn): " .. tostring(c.path))
                equal(type(c.pre), "function", "arg 2 must be noopPre function")
                equal(type(c.post), "function", "arg 3 must be real POST-hook handler")
                assert(c.pre ~= c.post, "noopPre and postFn must be distinct functions")
                c.pre() -- calling noopPre must be a safe no-op
            end
        end
        equal(#dirtyList, 0, "noopPre must not fire hooks or mark dirty")

        local stLive = sharedLive.reconcile(liveCtx, "post_hook_check")
        equal(stLive.injectedLinks, 1)
        equal(forbiddenTrapCalled, false)
        -- Drop link silently and confirm the registered OnOpenMenu PRE-hook repairs before render
        storB.ContainerInfos = {}
        assert(openMenuPre, "OnOpenMenu PRE-hook must be captured")
        openMenuPre(wrapParam({}))
        equal(#storB.ContainerInfos, 1, "OnOpenMenu PRE-hook callback must reconcile dropped link")
        sharedLive.setEnabled(false, liveCtx)
        equal(forbiddenTrapCalled, false, "disable must never call OnRep_ContainerInfos or OnUpdateItemContainer*")
        sharedLive.reset()
    end, debug.traceback)
    _G.RegisterHook = savedRegHook
    if not okPost then error(errPost, 0) end

    -- 2. onStorageUnavailableHook from foreign camp preserves S1.11 AND sets dirty=true (foreign_link_dropped)
    local f = newSharedStorageFixture()
    local campA, campB, campC = f.addCamp(1), f.addCamp(2), f.addCamp(3)
    local chestA = f.addChest(campA, 311)
    equal(f.mod.reconcile(f.ctx, "init").injectedLinks, 2)
    equal(f.mod.isTickDue(10.0), false)

    -- Foreign camp B drops injected chestA -> Camp C untouched (S1.11), dirty=true, reason="foreign_link_dropped"
    f.hooks.storageUnavailable(wrapParam(campB.storage), wrapParam(chestA))
    assert(f.hasContainer(campC, chestA), "S1.11: Camp C must retain chestA")
    assert(f.hasStackInfo(campC, chestA), "S1.11: Camp C stackInfo must retain chestA")
    equal(#campC.storage.unavailCalls, 0)
    equal(#campC.stackInfo.unavailCalls, 0)
    equal(f.dirtyReasons[#f.dirtyReasons], "foreign_link_dropped")
    equal(f.mod.isTickDue(10.1), true, "foreign_link_dropped must mark dirty=true immediately")

    -- Simulate Camp B having actually lost the row; tick immediately heals it via dirty reconcile
    campB.storage.ContainerInfos = {}
    local tickedDrop, stHealed = f.mod.tick(f.ctx, 10.1)
    equal(tickedDrop, true)
    equal(stHealed.lastReason, "dirty")
    equal(stHealed.addedNow, 1)
    assert(f.hasContainer(campB, chestA), "dirty tick must re-link dropped chest into Camp B")

    -- Also verify fallback foreign branch when source.OwnerBaseCampId is nil (not sameObject as home storage)
    local savedOwner = campB.storage.OwnerBaseCampId
    campB.storage.OwnerBaseCampId = nil
    local prevDirtyCount = #f.dirtyReasons
    f.hooks.storageUnavailable(wrapParam(campB.storage), wrapParam(chestA))
    campB.storage.OwnerBaseCampId = savedOwner
    assert(f.hasContainer(campC, chestA), "S1.11 fallback: Camp C must remain untouched")
    equal(#f.dirtyReasons, prevDirtyCount + 1)
    equal(f.dirtyReasons[#f.dirtyReasons], "foreign_link_dropped")
    equal(f.mod.isTickDue(10.2), true)
    f.mod.reconcile(f.ctx, "clear_dirty")

    -- 3a. verifyCampLinks detects silently dropped link -> onOpenBuildMenuHook immediately reconciles
    equal(f.mod.isTickDue(10.2), false)
    local vOk1, vReason1 = f.mod.verifyCampLinks(f.ctx, campB.id)
    equal(vOk1, true)
    equal(vReason1, "ok")

    -- Silently remove chestA from Camp B's live ContainerInfos without firing any hook
    campB.storage.ContainerInfos = {}
    equal(f.mod.isTickDue(10.2), false, "silent drop leaves dirty=false until verified")
    local vOk2, vReason2 = f.mod.verifyCampLinks(f.ctx, campB.id)
    equal(vOk2, false)
    equal(vReason2, "link_dropped")

    f.ctx.currentCamp = campB.id
    f.hooks.openBuildMenu(wrapParam({}))
    equal(f.mod.getStatus().lastReason, "open_build_menu", "onOpenBuildMenuHook must reconcile when verifyCampLinks fails")
    assert(f.hasContainer(campB, chestA), "onOpenBuildMenuHook must restore dropped link in Camp B")
    local vOk3, vReason3 = f.mod.verifyCampLinks(f.ctx, campB.id)
    equal(vOk3, true)
    equal(vReason3, "ok")

    -- New Camp D with 0 tracked foreign links fails verifyCampLinks with missing_foreign_links
    local campD = f.addCamp(4)
    local vOkD, vReasonD = f.mod.verifyCampLinks(f.ctx, campD.id)
    equal(vOkD, false)
    equal(vReasonD, "missing_foreign_links")
    f.mod.reset()

    -- 3b. buildOps.submit in main.lua calls verifyCampLinks -> immediately reconciles silently dropped link BEFORE RequestBuild_ToServer
    local mainStorages = {}
    local mainLinkPresentAtBuild = nil
    local h = newMainV103Harness({
        camps = {
            { name = "Alpha", stock = { Wood = 50 } },          -- Camp 1 has NO Ingot locally
            { name = "Beta",  stock = { Ingot = 50, Wood = 10 } }, -- Camp 2 holds the 5 Ingot needed for MOD_AutoPress
        },
        preSeed = function(seed)
            seedStorage(seed, mainStorages)
        end,
        onBuild = function()
            local camp1Rows = mainStorages[1].ContainerInfos
            mainLinkPresentAtBuild = #camp1Rows
        end,
    })
    local okMain, errMain = xpcall(function()
        local mainShared = package.loaded["industrial_shared_storage"]
        assert(mainShared, "main.lua must load industrial_shared_storage")

        -- Open UI & tick so shared storage reconciles cleanly into healthy state
        h.pressKey(_G.Key.F10)
        h.runTick(2)
        local stHealthy = mainShared.getStatus()
        equal(stHealthy.enabled, true)
        equal(stHealthy.camps, 2)
        equal(stHealthy.injectedLinks, 2)
        equal(stHealthy.lastError, nil)
        equal(mainShared.isTickDue(), false, "shared storage must be clean & not due before silent drop")
        equal(#mainStorages[1].ContainerInfos, 2, "Camp 1 must hold home chest + Camp 2 foreign chest")

        -- Silently drop Camp 2's foreign chest from Camp 1's ContainerInfos (leave only Camp 1 home row)
        table.remove(mainStorages[1].ContainerInfos, 2)
        equal(#mainStorages[1].ContainerInfos, 1)
        equal(mainShared.isTickDue(), false, "silent drop must NOT set tick due on its own")

        -- Spy on verifyCampLinks and reconcile to prove buildOps.submit detects drop and immediately reconciles
        local origVerify = mainShared.verifyCampLinks
        local origReconcile = mainShared.reconcile
        local healthyNow, reasonNow = origVerify(game.player(), h.world.camps[1].hex)
        equal(healthyNow, false)
        equal(reasonNow, "link_dropped")
        local verifyCalls = {}
        local reconcileReasons = {}
        mainShared.verifyCampLinks = function(...)
            local okV, rV = origVerify(...)
            verifyCalls[#verifyCalls + 1] = { ok = okV, reason = rV }
            return okV, rV
        end
        mainShared.reconcile = function(ctxArg, reasonArg)
            reconcileReasons[#reconcileReasons + 1] = reasonArg
            return origReconcile(ctxArg, reasonArg)
        end

        h.clickAction("goalCycleSearchScope")
        h.clickAction("goalPickItem", function(hit) return hit.id == "build:MOD_AutoPress" end)
        h.clickAction("orderBuild", function(hit) return hit.buildId == "MOD_AutoPress" end)

        mainShared.verifyCampLinks = origVerify
        mainShared.reconcile = origReconcile

        assert(#verifyCalls >= 1, "buildOps.submit must invoke verifyCampLinks")
        equal(verifyCalls[1].ok, true, "the player action must refresh ownership before checking the destination")
        assert(#reconcileReasons >= 1 and reconcileReasons[1] == "order_build",
            "buildOps.submit must immediately reconcile even when the periodic tick is not due")
        equal(mainLinkPresentAtBuild, 2, "Camp 2 chest must be re-linked into Camp 1 BEFORE RequestBuild_ToServer runs")
        equal(#h.buildRpcCalls, 1)
    end, debug.traceback)
    h.cleanup()
    if not okMain then error(errMain, 0) end

    -- 4a. validateChestForSharing (PasswordLockModule & GuildSecurityModule) & homeAccepted info.Type filtering
    local fAcc = newSharedStorageFixture()
    local aAcc, bAcc = fAcc.addCamp(1), fAcc.addCamp(2)

    local function registerHomeRow(chest, cType)
        aAcc.storage.ContainerInfos[#aAcc.storage.ContainerInfos + 1] = {
            OwnerMapObjectConcreteModelInstanceId = chest.guid,
            Type = cType,
        }
    end

    local chType0 = fAcc.addChest(aAcc, 401, { preRegistered = false })
    registerHomeRow(chType0, 0) -- EPalBaseCampItemContainerType::Chest == 0 -> ALLOWED

    local chTypeNil = fAcc.addChest(aAcc, 402, { preRegistered = false })
    registerHomeRow(chTypeNil, nil) -- mock without .Type -> ALLOWED

    local chType1 = fAcc.addChest(aAcc, 403, { preRegistered = false })
    registerHomeRow(chType1, 1) -- non-Chest Type ~= 0 -> REJECTED by homeAccepted

    local chType2 = fAcc.addChest(aAcc, 404, { preRegistered = false })
    registerHomeRow(chType2, 2) -- non-Chest Type ~= 0 -> REJECTED by homeAccepted

    local chPwdLockedNoAuth = fAcc.addChest(aAcc, 405, { preRegistered = false })
    registerHomeRow(chPwdLockedNoAuth, 0)
    chPwdLockedNoAuth.GetPasswordLockModule = function()
        return {
            IsValid = valid,
            LockState = 0,
            PlayerInfos = {
                { PlayerUId = fAcc.otherPlayerGuid, TrySuccessCache = true },
                { PlayerUId = fAcc.playerGuid, TrySuccessCache = false },
            },
        }
    end

    local chPwdLockedGetter = fAcc.addChest(aAcc, 406, { preRegistered = false })
    registerHomeRow(chPwdLockedGetter, 0)
    chPwdLockedGetter.GetPasswordLockModule = function()
        return { IsValid = valid, GetLockState = function() return 0 end, PlayerInfos = {} }
    end

    local chPwdLockedAuthed = fAcc.addChest(aAcc, 407, { preRegistered = false })
    registerHomeRow(chPwdLockedAuthed, 0)
    chPwdLockedAuthed.GetPasswordLockModule = function()
        return {
            IsValid = valid,
            LockState = 0,
            PlayerInfos = {
                { PlayerUId = fAcc.playerGuid, TrySuccessCache = true },
            },
        }
    end

    local pwdUnlockState = 1
    local chPwdUnlocked = fAcc.addChest(aAcc, 408, { preRegistered = false })
    registerHomeRow(chPwdUnlocked, 0)
    chPwdUnlocked.GetPasswordLockModule = function()
        return { IsValid = valid, LockState = pwdUnlockState, PlayerInfos = {} }
    end

    local chSecDenied = fAcc.addChest(aAcc, 409, { preRegistered = false })
    registerHomeRow(chSecDenied, 0)
    chSecDenied.GetGuildSecurityModule = function()
        return {
            IsValid = valid,
            CheckGuildSecurityAccess = function(_, uid)
                assert(game.guid(uid) == game.guid(fAcc.playerGuid), "must pass localPlayerUIdRaw to CheckGuildSecurityAccess")
                return false
            end,
        }
    end

    local secAllowedFlag = true
    local chSecAllowed = fAcc.addChest(aAcc, 410, { preRegistered = false })
    registerHomeRow(chSecAllowed, 0)
    chSecAllowed.GetGuildSecurityModule = function()
        return {
            IsValid = valid,
            CheckGuildSecurityAccess = function() return secAllowedFlag end,
        }
    end

    local stAcc = fAcc.mod.reconcile(fAcc.ctx, "access_filter")
    equal(stAcc.lastError, nil)
    equal(stAcc.chests, 5, "only Type=0/nil + accessible chests (401, 402, 407, 408, 410) are eligible")
    assert(fAcc.hasContainer(bAcc, chType0), "info.Type == 0 must be accepted")
    assert(fAcc.hasContainer(bAcc, chTypeNil), "info.Type == nil mock must be accepted")
    assert(not fAcc.hasContainer(bAcc, chType1), "info.Type == 1 must be rejected by homeAccepted")
    assert(not fAcc.hasContainer(bAcc, chType2), "info.Type == 2 must be rejected by homeAccepted")
    assert(not fAcc.hasContainer(bAcc, chPwdLockedNoAuth), "LockState=0 without TrySuccessCache=true must be excluded")
    assert(not fAcc.hasContainer(bAcc, chPwdLockedGetter), "GetLockState()==0 without auth must be excluded")
    assert(fAcc.hasContainer(bAcc, chPwdLockedAuthed), "LockState=0 WITH local TrySuccessCache=true must be allowed")
    assert(fAcc.hasContainer(bAcc, chPwdUnlocked), "LockState=1 (unlocked) must be allowed")
    assert(not fAcc.hasContainer(bAcc, chSecDenied), "CheckGuildSecurityAccess==false must be excluded")
    assert(fAcc.hasContainer(bAcc, chSecAllowed), "CheckGuildSecurityAccess==true must be allowed")

    -- Live revocation: locking chPwdUnlocked & denying chSecAllowed must actively unlink them from Camp B
    pwdUnlockState = 0
    secAllowedFlag = false
    local stRevoked = fAcc.mod.reconcile(fAcc.ctx, "access_revoked")
    equal(stRevoked.chests, 3)
    assert(not fAcc.hasContainer(bAcc, chPwdUnlocked), "newly password-locked chest must be unlinked")
    assert(not fAcc.hasContainer(bAcc, chSecAllowed), "newly guild-security-denied chest must be unlinked")
    assert(fAcc.hasContainer(bAcc, chType0))
    assert(fAcc.hasContainer(bAcc, chTypeNil))
    assert(fAcc.hasContainer(bAcc, chPwdLockedAuthed))
    fAcc.mod.reset()

    -- 4b. industrial_game.lua storage scan excludes PasswordLockModule & GuildSecurityModule blocked chests
    local savedFind2, savedFindAll2, savedFName2 = _G.StaticFindObject, _G.FindAllOf, _G.FName
    local okGameAcc, errGameAcc = xpcall(function()
        game.resetCaches()
        _G.FName = asName
        local gGuid = mkGuid(900)
        local pGuid = mkGuid(777)
        local otherGuid = mkGuid(888)
        local cGuid = mkGuid(1)
        local cHex = game.guid(cGuid)

        local chestsList = {}
        local concreteByHex = {}
        local function addGameChest(num, woodQty, extra)
            local chG = mkGuid(num)
            local contG = mkGuid(num + 2000)
            local cont = {
                IsValid = valid,
                bIsGuildChestContainer = false,
                GetId = function() return { ID = contG } end,
                ItemSlotArray = {
                    {
                        IsValid = valid,
                        StackCount = woodQty,
                        ItemId = { StaticId = asName("Wood") },
                    },
                },
            }
            local ch = {
                IsValid = valid,
                GetBaseCampIdBelongTo = function() return cGuid end,
                GetInstanceId = function() return chG end,
                GetModelInstanceId = function() return chG end,
                GetItemContainerModule = function() return { IsValid = valid, GetContainer = function() return cont end } end,
            }
            if extra then
                for k, v in pairs(extra) do ch[k] = v end
            end
            chestsList[#chestsList + 1] = ch
            concreteByHex[game.guid(chG)] = ch
            return ch
        end

        addGameChest(801, 10) -- normal -> +10
        addGameChest(901, 200, { GetGuildSecurityModule = function()
            return { IsValid = valid, CheckGuildSecurityAccess = function() error("no reply") end }
        end })
        addGameChest(902, 200, { GetPasswordLockModule = function() error("no reply") end })
        addGameChest(903, 200, { GetPasswordLockModule = function() return { IsValid = valid } end })
        addGameChest(904, 200, { GetGuildSecurityModule = function() return { IsValid = valid } end })
        addGameChest(802, 100, {
            GetPasswordLockModule = function()
                return {
                    IsValid = valid,
                    LockState = 0,
                    PlayerInfos = {
                        { PlayerUId = otherGuid, TrySuccessCache = true },
                        { PlayerUId = pGuid, TrySuccessCache = false },
                    },
                }
            end,
        }) -- password locked, no local TrySuccessCache=true -> EXCLUDED
        addGameChest(803, 20, {
            GetPasswordLockModule = function()
                return {
                    IsValid = valid,
                    LockState = 0,
                    PlayerInfos = { { PlayerUId = pGuid, TrySuccessCache = true } },
                }
            end,
        }) -- password locked WITH local TrySuccessCache=true -> +20
        addGameChest(804, 5, {
            GetPasswordLockModule = function()
                return { IsValid = valid, LockState = 1, PlayerInfos = {} }
            end,
        }) -- password unlocked -> +5
        addGameChest(805, 200, {
            GetGuildSecurityModule = function()
                return { IsValid = valid, CheckGuildSecurityAccess = function() return false end }
            end,
        }) -- guild security denied -> EXCLUDED
        addGameChest(806, 7, {
            GetGuildSecurityModule = function()
                return { IsValid = valid, CheckGuildSecurityAccess = function() return true end }
            end,
        }) -- guild security allowed -> +7

        local campM = {
            IsValid = valid, IsAvailable = valid,
            GetGroupIdBelongTo = function() return gGuid end,
            GetId = function() return cGuid end,
            GetBaseCampName = function() return asName("SecBase") end,
        }
        _G.StaticFindObject = function() return nil end
        _G.FindAllOf = function(cls)
            if cls == "PalMapObjectItemChestModel" then return chestsList end
            return {}
        end
        local gCtx = {
            pc = { IsValid = valid, HasAuthority = valid, GetPlayerUId = function() return pGuid end },
            guild = game.guid(gGuid),
            playerId = game.guid(pGuid),
            currentCamp = cHex,
            playerState = {
                IsValid = valid,
                GuildBelongTo = { IsValid = valid, GetId = function() return gGuid end, BaseCampIds = { cGuid } },
            },
            baseManager = {
                IsValid = valid,
                TryGetModel = function(_, g, out)
                    if game.guid(g) == cHex then out.OutModel = campM; return true end
                    return false
                end,
            },
            mapManager = {
                IsValid = valid,
                FindConcreteModel = function(_, g) return concreteByHex[game.guid(g)] end,
                FindModel = function() return { IsValid = valid, GroupIdBelongTo = gGuid } end,
            },
        }
        local gSnap = game.snapshot(gCtx, { storageOnly = true })
        assert(not gSnap.incomplete, "storageOnly snapshot must complete cleanly")
        equal(gSnap.stock.Wood, 42, "10 + 20 + 5 + 7 = 42 Wood (locked 100 and guild-denied 200 must be excluded)")
        equal(gSnap.campById[cHex].stock.Wood, 42)
    end, debug.traceback)
    _G.StaticFindObject, _G.FindAllOf, _G.FName = savedFind2, savedFindAll2, savedFName2
    game.resetCaches()
    if not okGameAcc then error(errGameAcc, 0) end
end)

test("S5.4 Partial link refusal is visible and an unrelated row cannot replace an eligible chest", function()
    local f = newSharedStorageFixture()
    local a, b = f.addCamp(1), f.addCamp(2)
    local first, second = f.addChest(a, 880), f.addChest(a, 881)
    local register = b.storage.OnAvailableConcreteModel_ServerInternal
    b.storage.OnAvailableConcreteModel_ServerInternal = function(self, chest)
        if game.guid(chest:GetInstanceId()) ~= game.guid(second.guid) then register(self, chest) end
    end
    local stats = f.mod.reconcile(f.ctx, "partial")
    assert(f.hasContainer(b,first) and not f.hasContainer(b,second))
    equal(stats.campErrors[b.id], "not_registered")
    table.insert(b.storage.ContainerInfos, {OwnerMapObjectConcreteModelInstanceId = mkGuid(882)})
    equal(f.mod.verifyCampLinks(f.ctx,b.id), false)
    b.storage.OnAvailableConcreteModel_ServerInternal = register
    equal(f.mod.reconcile(f.ctx,"retry").lastError, nil)
    equal(f.mod.verifyCampLinks(f.ctx,b.id), true)
    second.GetGuildSecurityModule = function() error("unknown access") end
    f.mod.reconcile(f.ctx,"lost_access")
    assert(not f.hasContainer(b,second))
    f.mod.reset(f.ctx)
end)

local function stagingOptions()
    return { v11 = true, preSeed = seedStorage, camps = {
        { name = "Here", stock = { Ingot = 1 } },
        { name = "Remote", stock = { Ingot = 8 } },
    } }
end

test("S5.5 1.1 stages only the gap, journaling each split move and the final build separately", function()
    local opts, history = stagingOptions(), {}
    opts.stackLimit, opts.bag = 2, {Ingot=1}
    withBuildHarness(opts, function(h)
        opts.onMove = function(id, amount)
            local orders, err, state = journal.read(h.ordersPath)
            assert(orders,err)
            assert(not (state and state.pendingBuild))
            local rec = assert(orders[false])
            assert(rec.item == id and rec.count == amount and journal.validMoveEvidence(rec.move))
            history[#history+1] = amount
        end
        local localStock = opts.camps[1].stock
        local seen
        opts.onBuild = function() seen = localStock.Ingot end
        h.order()
        equal(#h.buildRpcCalls,1,table.concat(h.logs," | "))
        equal(seen,4)
        equal(table.concat(history,","),"3,1")
        equal(opts.camps[2].stock.Ingot,5)
        equal(h.pending(),nil)
        equal(next(assert(journal.read(h.ordersPath))),nil)
        equal(h.buildRpcCalls[1].debugParam.bNotConsumeMaterials,false)
    end)
end)

test("S5.6 A refused move keeps its audit record and never reaches the build RPC", function()
    local opts = stagingOptions()
    opts.refuseMove = true
    withBuildHarness(opts, function(h)
        h.order()
        equal(#h.buildRpcCalls,0)
        local rec = assert(assert(journal.read(h.ordersPath))[false])
        assert(rec.manual and rec.count==4)
        equal(opts.camps[1].stock.Ingot,1)
        equal(opts.camps[2].stock.Ingot,8)
    end)
end)

test("S5.7 No staging on blocked terrain, total shortage, disabled sharing or failed journal write", function()
    for _,kind in ipairs({"terrain","shortage","disabled","disk"}) do
        local opts, moves = stagingOptions(), 0
        opts.onMove = function() moves=moves+1 end
        opts.noTerrain = kind=="terrain"
        if kind=="shortage" then opts.camps[2].stock.Ingot=3 end
        if kind=="disabled" then opts.preSeed = function(seed)
            seedStorage(seed)
            local cfg = configMod.defaults()
            cfg.sharedBaseStorage=false
            assert(configMod.write(seed.configPath,cfg,journal.replace))
        end end
        withBuildHarness(opts, function(h)
            if kind=="disk" then journal.replace = function() return false,"disk error" end end
            h.order()
            equal(moves,0,kind)
            equal(#h.buildRpcCalls,0,kind)
        end)
    end
end)

test("S5.8 Player inventory + local stock suffice without sharing and a fast repeat cannot spam result 19", function()
    local opts = {v11=true,bag={Ingot=4},result=19,camps={{name="Here",stock={Ingot=1}}}}
    withBuildHarness(opts, function(h)
        h.order()
        h.order()
        equal(#h.buildRpcCalls,1)
        equal(h.pending(),nil)
        h.advanceTime(1)
        h.order()
        equal(#h.buildRpcCalls,2)
    end)
end)

test("S5.9 F10 short tap between HUD frames is recognized once", function()
    local input = require("industrial_runtime").newInputState(game,nil,{getFName=function() return asName end})
    local tap = false
    local pc = { IsInputKeyDown=function() return false end, WasInputKeyJustPressed=function() return tap end }
    equal(input.pollKeyEdge(pc,"F10",1),false)
    tap=true
    equal(input.pollKeyEdge(pc,"F10",2),true)
    tap=false
    equal(input.pollKeyEdge(pc,"F10",3),false)
end)

test("S5.10 F10 build refusal is one clickable bottom-right alert. Refreshing never reorders", function()
    local opts = {v11=true,result=19}
    withBuildHarness(opts, function(h)
        h.order()
        local hit = assert(h.findActiveButtonByAction("inspectException"))
        assert(hit.x >= 1112 and hit.y >= 680)
        local shown = 0
        for _, slot in ipairs(h.ph.activeWidgets()) do
            local label = slot._widget._text
            if type(label) == "string" and label:find("材料不足",1,true) then
                assert(slot.x >= 1112 and slot.y >= 680)
                shown = shown + 1
            end
        end
        equal(shown,1)
        h.clickAction("inspectException")
        h.clickAction("retryException")
        equal(#h.buildRpcCalls,1)
        equal(h.findActiveButtonByAction("inspectException"),nil)
        assert(h.findActiveButtonByAction("orderBuild"))
    end)
end)

test("S5.11 Missing-material batches respect existing player floors and reread changed stock", function()
    local opts = {v11=true, camps={{name="Here",stock={Ingot=3}}}, preSeed=function(seed)
        local goals={}
        assert(goalMod.upsert(goals,seed.world.camps[1].hex,"Ingot",3,{enabled=true}))
        assert(goalMod.write(seed.goalsPath,goals,journal.replace))
    end}
    withBuildHarness(opts, function(h)
        opts.camps[1].stock.Ingot=5
        h.clickAction("queueBuildMissingMaterials")
        local goals = assert(goalMod.read(h.goalsPath))
        equal(#goals,2,table.concat(h.logs," | "))
        for _,g in ipairs(goals) do
            if g.campId=="*" then
                equal(g.batchCount,3)
                assert(g.batchId)
            else
                equal(g.target,3)
                equal(g.batchCount,nil)
            end
        end
        equal(#h.buildRpcCalls,0)
    end)
end)

test("S5.12 An occupied destination or a rescan mismatch never queues a building", function()
    for _, scenario in ipairs({"full","rescan"}) do
        local opts = stagingOptions()
        if scenario=="full" then
            opts.preSeed = function(seed)
                seedStorage(seed)
                seed.world.camps[1].container.ItemSlotArray = {
                    { IsValid=valid,StackCount=1,ItemId={StaticId=asName("Ingot")},IsMaxStack=valid }
                }
            end
        end
        withBuildHarness(opts, function(h)
            if scenario=="rescan" then
                local orig, n = game.snapshot, 0
                game.snapshot = function(...)
                    local s = orig(...)
                    n=n+1
                    if n==2 then s.stock.Ingot=s.stock.Ingot+1 end
                    return s
                end
            end
            h.order()
            equal(#h.buildRpcCalls,0,scenario)
            equal(opts.camps[2].stock.Ingot,scenario=="full" and 8 or 4)
        end)
    end
end)

test("S5.13 An explicit second click avoids the location rejected by the server, without auto retry", function()
    local opts={v11=true,delayBuild=true}
    withBuildHarness(opts, function(h)
        h.order()
        local p=h.buildRpcCalls[1].location
        h.emitBuild(30,p)
        equal(h.pending(),nil)
        assert(h.findActiveButtonByAction("inspectException"))
        equal(#h.buildRpcCalls,1)
        h.advanceTime(2)
        h.order()
        local q=h.buildRpcCalls[2].location
        assert((p.X-q.X)^2+(p.Y-q.Y)^2 > 300^2)
        h.emitBuild(63,q)
        equal(h.pending(),nil)
        assert(h.findActiveButtonByAction("orderBuild"))
    end)
end)

test("S5.14 Large expedition sites leave room for the player and stay inside the base", function()
    local f=newBuildFixture()
    f.campModel.GetRange=function() return 7000 end
    f.campModel.GetTransform=function() return {Translation={X=0,Y=0,Z=100}} end
    f.ctx.currentCamp=game.guid(f.campModel:GetId())
    f.ctx.pawn={IsValid=valid,K2_GetActorLocation=function() return {X=3000,Y=0,Z=100} end}
    local p=assert(f.mod.findBuildTransform(f.ctx,f.campModel,{buildId="Expedition"})).Location
    assert((p.X-3000)^2+p.Y^2 >= 1500^2)
    assert(p.X^2+p.Y^2 <= (7000-1450)^2)
end)

test("S5.15 A move cannot authorize a potentially protected remote debit", function()
    local opts=stagingOptions()
    opts.preSeed=function(seed)
        seedStorage(seed)
        local goals={}
        assert(goalMod.upsert(goals,seed.world.camps[2].hex,"Ingot",3,{enabled=true}))
        assert(goalMod.write(seed.goalsPath,goals,journal.replace))
    end
    withBuildHarness(opts,function(h)
        h.order()
        equal(#h.buildRpcCalls,0)
        assert(opts.camps[2].stock.Ingot>=3)
        equal(opts.camps[1].stock.Ingot+opts.camps[2].stock.Ingot,9)
        equal(h.pending(),nil)
    end)
end)

local function testBuildModel(h, num, loc)
    return {IsValid=valid, InstanceId=mkGuid(num), BaseCampIdBelongTo=h.world.camps[1].guid,
        GroupIdBelongTo=h.world.guildGuid, BuildPlayerUId=h.world.playerGuid,
        BuildObjectId=asName("MOD_AutoPress"), InitialTransformCache={Translation=loc}}
end

test("S5.16 Only a unique registered new model at the requested site resolves a missing receipt", function()
    local opts = {v11=true, delayBuild=true, models={}}
    withBuildHarness(opts, function(h)
        local verify = package.loaded.industrial_build.verifyPending
        local models = opts.models
        models[1] = testBuildModel(h, 8801, {X=9000,Y=8000,Z=0})
        h.order()
        assert(h.pending())
        local ctx, loc = game.player(), h.buildRpcCalls[1].location
        models[1].InitialTransformCache.Translation = loc
        equal(verify(ctx),false,"a pre-existing building does not prove a new order")
        local m = testBuildModel(h, 8802, loc)
        models[2] = m
        for field, wrong in pairs({world="ELSEWHERE", playerId="someone", guild="another"}) do
            local prev = ctx[field]
            ctx[field] = wrong
            equal(verify(ctx),false,field)
            ctx[field] = prev
        end
        for field, wrong in pairs({BaseCampIdBelongTo=mkGuid(12), BuildPlayerUId=mkGuid(11),
                GroupIdBelongTo=mkGuid(999), unregistered=true, BuildObjectId=asName("Other"),
                InitialTransformCache={Translation={X=loc.X,Y=loc.Y,Z=loc.Z+10}}}) do
            local prev = m[field]
            m[field] = wrong
            equal(verify(ctx),false,field)
            m[field] = prev
        end
        models[3] = testBuildModel(h, 8803, loc)
        equal(verify(ctx),false,"ambiguous match")
        assert(h.pending())
        models[3] = nil
        equal(verify(ctx),true,table.concat(h.logs," | "))
        equal(h.pending(),nil)
        equal(verify(ctx),false)
        h.emitBuild(63,loc)
        equal(#h.buildRpcCalls,1)
    end)
end)

test("S5.17 Missing baseline or map change never authorizes settlement from a later sighting", function()
    for _, transition in ipairs({false,true}) do
        local opts = {v11=true, delayBuild=true, models={}}
        withBuildHarness(opts, function(h)
            if transition then opts.models[1] = testBuildModel(h, 8801, {X=9000,Y=8000,Z=0}) end
            h.order()
            assert(h.pending())
            if transition then h.loadMap() end
            opts.models[#opts.models+1] = testBuildModel(h, 8802, h.buildRpcCalls[1].location)
            equal(package.loaded.industrial_build.verifyPending(game.player()),false)
            assert(h.pending())
            equal(#h.buildRpcCalls,1)
        end)
    end
end)

test("S1.12 Successful home events refresh physical owners without an onDirty callback or a 60s delay", function()
    local f = newSharedStorageFixture()
    local a, b = f.addCamp(1), f.addCamp(2)
    f.addChest(a, 221)
    f.addChest(b, 222)
    f.mod.installHooks({ onDirty = false })
    equal(f.mod.reconcile(f.ctx, "init").injectedLinks, 2)
    local chest = f.addChest(a, 223)
    f.hooks.storageAvailable(wrapParam(a.storage), wrapParam(chest))
    assert(f.hasContainer(b, chest) and f.hasStackInfo(b, chest))
    equal(f.mod.buildChestHomes()[chest.id],a.id)
    equal(f.mod.isTickDue(), true)
    equal(f.mod.tick(f.ctx), true)
    equal(f.mod.buildChestHomes()[chest.id], a.id)
    equal(f.mod.getStatus().chests, 3)
    equal(f.mod.verifyCampLinks(f.ctx, b.id), true)
    equal(#b.storage.availCalls, 2, "dirty tick must not re-add the same chest")
    equal(f.mod.isTickDue(), false)
    f.hooks.storageUnavailable(wrapParam(a.storage), wrapParam(chest))
    equal(f.mod.isTickDue(), true)
    equal(f.mod.tick(f.ctx), true)
    equal(f.mod.buildChestHomes()[chest.id], nil)
    equal(f.mod.getStatus().chests, 2)
    equal(f.mod.verifyCampLinks(f.ctx, b.id), true)
end)

test("S1.13 A non-Chest home row blocks hook injection and revokes only owned links", function()
    local f = newSharedStorageFixture()
    local a, b, c = f.addCamp(1), f.addCamp(2), f.addCamp(3)
    local chest = f.addChest(a, 231)
    local home = a.storage.ContainerInfos[1]
    c.storage.ContainerInfos[1] = { OwnerMapObjectConcreteModelInstanceId = chest.guid }
    c.stackInfo.ItemStackRepInfoArray.Items[1] = { MapObjectConcreteModelInstanceId = chest.guid }
    home.Type = 2
    f.hooks.storageAvailable(wrapParam(a.storage), wrapParam(chest))
    equal(#b.storage.availCalls, 0)
    equal(#b.stackInfo.availCalls, 0)
    equal(f.mod.reconcile(f.ctx, "other").chests, 0)
    home.Type = 0
    equal(f.mod.reconcile(f.ctx, "chest").injectedLinks, 1)
    assert(f.hasContainer(b, chest) and f.hasStackInfo(b, chest))
    home.Type = 2
    a.storage.ContainerInfos[2] = {} -- unrelated damaged row must not hide an explicit type refusal
    local st = f.mod.reconcile(f.ctx, "revoked")
    equal(st.chests, 0)
    equal(st.injectedLinks, 0)
    equal(f.mod.buildChestHomes()[chest.id], nil)
    assert(not f.hasContainer(b, chest) and not f.hasStackInfo(b, chest))
    assert(f.hasContainer(a, chest) and f.hasStackInfo(a, chest))
    assert(f.hasContainer(c, chest) and f.hasStackInfo(c, chest))
    equal(#c.storage.unavailCalls + #c.stackInfo.unavailCalls, 0)
end)

test("S1.14 Delayed home registration retries without admitting unverified chests", function()
    local f = newSharedStorageFixture()
    local a, b = f.addCamp(1), f.addCamp(2)
    f.mod.reconcile(f.ctx, "init")
    local chest = f.addChest(a, 241, { preRegistered = false })
    f.hooks.storageAvailable(wrapParam(a.storage), wrapParam(chest))
    f.mod.tick(f.ctx)
    equal(#b.storage.availCalls + #b.stackInfo.availCalls, 0)
    equal(f.mod.buildChestHomes()[chest.id], nil)
    a.storage.ContainerInfos[1] = { OwnerMapObjectConcreteModelInstanceId = chest.guid, Type = 0 }
    f.advanceClock(1)
    equal(f.mod.tick(f.ctx), true)
    equal(f.mod.buildChestHomes()[chest.id], a.id)
    assert(f.hasContainer(b, chest) and f.hasStackInfo(b, chest))
end)

test("S1.15 Loss of permission still invalidates an already shared chest on availability", function()
    local f = newSharedStorageFixture()
    local a, b = f.addCamp(1), f.addCamp(2)
    local chest = f.addChest(a, 251)
    equal(f.mod.reconcile(f.ctx, "init").injectedLinks, 1)
    chest.PrivateLockPlayerUId = f.otherPlayerGuid
    f.hooks.storageAvailable(wrapParam(a.storage), wrapParam(chest))
    equal(f.mod.isTickDue(), true)
    f.mod.tick(f.ctx)
    equal(f.mod.buildChestHomes()[chest.id], nil)
    assert(not f.hasContainer(b, chest) and not f.hasStackInfo(b, chest))
    assert(f.hasContainer(a, chest) and f.hasStackInfo(a, chest))
end)

local function withV11Panel(opts, run)
    opts.camps = opts.camps or {{name="Here", stock={Wood=10}}}
    opts.v11 = true
    local h = newMainV103Harness(opts)
    local ok, err = xpcall(function()
        h.pressKey(_G.Key.F10)
        run(h)
    end, debug.traceback)
    h.cleanup()
    if not ok then error(err, 0) end
end

local function hasLabel(h, str)
    for _, s in ipairs(h.ph.activeWidgets()) do
        local label = s._widget._text
        if type(label) == "string" and label:find(str,1,true) then return true end
    end
    return false
end

test("S5.18 Live registration supplies both permissions and contents, never a stale chest wrapper",function()
    withV11Panel({},function(h)
        local live = h.world.camps[1].chest
        local obsolete = setmetatable({
            PrivateLockPlayerUId=mkGuid(0),
            GetItemContainerModule=function() error("obsolete wrapper read") end,
        },{__index=live})
        local orig = _G.FindAllOf
        _G.FindAllOf = function(cls)
            if cls == "PalMapObjectItemChestModel" then return {obsolete,live} end
            return orig(cls)
        end
        local opts = {storageOnly=true,buildChestHomes={[game.guid(live:GetInstanceId())]=h.world.camps[1].hex}}
        local snap = game.snapshot(game.player(),opts)
        equal(snap.stock.Wood,10)
        equal(snap.chests,1)
        live.PrivateLockPlayerUId=mkGuid(997)
        equal(game.snapshot(game.player(),opts).stock.Wood,nil)
    end)
end)

test("S5.19 F10 Place stages exactly the local gap, never builds or repeats on cancel, and refuses shortages",function()
    for _, ample in ipairs({true,false}) do
        local opts=stagingOptions()
        if not ample then opts.camps[2].stock.Ingot=1 end
        withBuildHarness(opts,function(h)
            h.clickAction("manualBuild")
            equal(#h.buildRpcCalls,0)
            equal(h.pending(),nil)
            equal(#h.manualPlacementCalls,ample and 1 or 0,table.concat(h.logs," | "))
            equal(opts.camps[1].stock.Ingot,ample and 5 or 1)
            if ample then
                h.pressKey(_G.Key.F10)
                h.clickAction("goalPickItem", function(hit) return hit.id=="build:MOD_AutoPress" end)
                h.clickAction("manualBuild")
                equal(#h.manualPlacementCalls,2)
                equal(opts.camps[1].stock.Ingot,5)
                equal(opts.camps[2].stock.Ingot,4)
            else
                assert(h.findActiveButtonByAction("inspectException"))
            end
        end)
    end
end)

test("S5.20 Spending the last materials confirms this order and labels the next shortage separately",function()
    local opts={v11=true,camps={{name="Alpha",stock={Ingot=5}}}}
    opts.onBuild=function() opts.camps[1].stock.Ingot=0 end
    withBuildHarness(opts,function(h)
        h.order()
        equal(#h.buildRpcCalls,1)
        assert(hasLabel(h,"已确认") and hasLabel(h,"再建一座"))
        h.order()
        equal(#h.buildRpcCalls,1)
        assert(hasLabel(h,"还缺") and h.findActiveButtonByAction("inspectException"))
    end)
end)

local function seedSelectableFacilities(seed)
    local w=seed.world
    local function fixture(num, cls)
        local guid=mkGuid(num)
        local m={IsValid=valid,_class=cls,calls=0,bIsWorkable=true,
            GetInstanceId=function() return guid end, GetModelInstanceId=function() return guid end,
            GetBaseCampIdBelongTo=function() return w.camps[1].guid end}
        w.gatherers[#w.gatherers+1]=m
        return m
    end
    local pit=fixture(613,"PalMapObjectMultiProductModel")
    pit.product="Stone"
    pit.GetCurrentProductId=function(self) return asName(self.product) end
    pit.GetAvailableModes=setmetatable({},{__call=function()
        return {{ProductId={Key=asName("Stone")}},{ProductId={Key=asName("Ore")}}}
    end})
    pit.RequestChangeProductMode=function(self, name) self.calls=self.calls+1; self.request=name:ToString() end
    local farm=fixture(614,"PalMapObjectFarmBlockV2Model")
    farm.product="Berry"
    farm.GetCurrentCropDataId=pit.GetCurrentProductId
    farm.GetCurrentState=function() return 2 end
    farm.GetAvailableCropDataIds=setmetatable({},{__call=function()
        return {{Key=asName("Berry")},{Key=asName("Wheat")}}
    end})
    w.farmUi={IsValid=valid,OwnerModel=farm,CanRequestSelectCrop=valid,
        SelectCropDataId=function(_,name) farm.request=name:ToString() end,
        RequestSelectCrop=function() farm.calls=farm.calls+1 end}
end

test("S7.1 Real panel cycles modes and crops through callable native members and waits for actual confirmation",function()
    withV11Panel({preSeed=seedSelectableFacilities},function(h)
        for i,action in ipairs({"cycleFacilityMode","cycleFarmCrop"}) do
            local m=h.world.gatherers[i]
            h.clickAction(action)
            equal(m.calls,1,table.concat(h.logs," | "))
            equal(m.request,i==1 and "Ore" or "Wheat")
            assert(hasLabel(h,"等待确认"))
            assert(not hasLabel(h,"已切换为"))
            equal(h.findActiveButtonByAction(action),nil)
            h.runTick(4)
            equal(m.calls,1)
            m.product=m.request
            h.pressKey(_G.Key.F10)
            h.advanceTime(4)
            h.pressKey(_G.Key.F10)
            assert(h.findActiveButtonByAction(action))
            assert(hasLabel(h,"已切换为"))
            equal(m.calls,1)
        end
    end)
end)

test("S7.2 A stale station ID or changed home prevents manual facility switching",function()
    withV11Panel({preSeed=seedSelectableFacilities},function(h)
        local g=h.world.gatherers[1]
        g.GetBaseCampIdBelongTo=function() return mkGuid(999) end
        h.clickAction("cycleFacilityMode")
        equal(g.calls,0)
        assert(h.findActiveButtonByAction("inspectException"))
    end)
end)

test("S7.3 Expedition dispatch cannot record an unconfirmed or changed mission as the requested one",function()
    local oldFName=_G.FName
    _G.FName=asName
    local ok,why=pcall(function()
        for _, stage in ipairs({"select","team","launch","ok"}) do
            local launches,releases=0,0
            local model={IsValid=valid,State=1,TargetMissionId=asName("Wrong")}
            local e={model=model,state=1,targetMissionId="Wrong",uiModel={
                IsValid=valid,CanStartMission=valid,
                RequestSelectMission=function(_,id) if stage~="select" then model.TargetMissionId=id end end,
                RequestSelectAuto=function() if stage=="team" then model.TargetMissionId=asName("Changed") end end,
                RequestStartMission=function()
                    launches=launches+1
                    model.State=2
                    if stage=="launch" then model.TargetMissionId=asName("Changed") end
                end,
                RequestUnselectAll=function() releases=releases+1 end}}
            local ctx={pc={IsValid=valid,HasAuthority=valid},playerState={IsValid=valid}}
            local result=game.startExpedition(ctx,e,{autoExpedition=true,missionId="Right",requireMissionMatch=true})
            equal(result,stage=="ok")
            equal(launches,(stage=="launch" or stage=="ok") and 1 or 0)
            equal(releases,0)
        end
    end)
    _G.FName=oldFName
    assert(ok,why)
end)

test("S7.4 Manual dispatch requires target confirmation and throttles repeated clicks separately per hall",function()
    local requests={}
    withV11Panel({
        expeditions={{idNum=777,state=1,targetMissionId="First"},{idNum=778,state=1,targetMissionId="Second"}},
        onStartExpedition=function(_,e,opts)
            requests[#requests+1]={id=e.id,strict=opts.requireMissionMatch}
            return false,"not confirmed"
        end
    },function(h)
        h.clickAction("runExpeditionNow")
        equal(#requests,2,table.concat(h.logs," | "))
        assert(requests[1].strict and requests[2].strict and requests[1].id~=requests[2].id)
        h.advanceTime(1)
        h.clickAction("runExpeditionNow")
        equal(#requests,2)
        h.advanceTime(6)
        h.clickAction("runExpeditionNow")
        equal(#requests,4)
    end)
end)

test("S6.1 A change in camp ownership or a late replication update is not a new build", function()
    local opts = {v11=true, delayBuild=true, models={}}
    withBuildHarness(opts, function(h)
        local models = opts.models
        models[1] = testBuildModel(h, 8810, {X=0,Y=0,Z=0})
        models[2] = testBuildModel(h, 8811, {X=0,Y=0,Z=0})
        models[2].BaseCampIdBelongTo = nil
        h.order()
        local loc = h.buildRpcCalls[1].location
        models[2].BaseCampIdBelongTo = models[1].BaseCampIdBelongTo
        models[2].InitialTransformCache.Translation = loc
        local verify = package.loaded.industrial_build.verifyPending
        equal(verify(game.player()), false)
        assert(h.pending())
        models[3] = testBuildModel(h, 8812, loc)
        equal(verify(game.player()), true)
        equal(h.pending(), nil)
    end)
end)

local function receiptFixture()
    local f = newBuildFixture()
    local camp = {id=f.campId, guid=f.campGuid, stock={}}
    local snap = {stock={}, camps={camp}, campById={[camp.id]=camp}}
    f.order = function(build)
        return f.mod.requestBuild(f.ctx, snap, f.campId, {buildId=build or "WorkBench", unlocked=true, materials={}}, valid)
    end
    f.reply = function(code, loc)
        f.hooks.buildResult(wrapParam(f.ctx.playerState), wrapParam(code), wrapParam({InstallLocation=loc}))
    end
    return f
end

test("S6.2 Expedition uses station IDs before camp assignment and registry resolution", function()
    local f = receiptFixture()
    f.mod.setPalworld11(true)
    f.campModel.GetRange = function() return 7000 end
    local player = mkGuid(8820)
    f.ctx.playerId = game.guid(player)
    local stations = {}
    local function addStation(num, camp)
        local guid = mkGuid(num)
        stations[#stations+1] = {IsValid=valid, GetModelInstanceId=function() return guid end,
            GetBaseCampIdBelongTo=function() return camp end}
    end
    addStation(8821, mkGuid(9))
    f.mod.installHooks({findAllOf=function(cls)
        assert(cls == "PalMapObjectCharacterTeamMissionModel")
        return stations
    end})
    assert(f.order("Expedition"))
    local loc = f.buildRpcCalls[1].location
    local function register(num)
        local _, id, m = f.addMapObject(num, {buildId="Expedition", location=loc})
        m.InstanceId, m.BaseCampIdBelongTo = id, f.campGuid
        m.GroupIdBelongTo, m.BuildPlayerUId = f.campModel:GetGroupIdBelongTo(), player
    end
    stations[1].GetBaseCampIdBelongTo = function() return f.campGuid end
    register(8821)
    equal(f.mod.verifyPending(f.ctx), false)
    addStation(8822, f.campGuid)
    register(8822)
    equal(f.mod.verifyPending(f.ctx), true)
    equal(f.receivedResults[1].code, "new_model_verified")
end)

test("S6.3 Late receipts cannot settle a different build after refusal or manual review", function()
    local f = receiptFixture()
    local now = 5
    f.mod.installHooks({isPalworld11=true, clock=function() return now end})
    f.setNextSyncResult(19)
    local ok, code = f.order()
    equal(ok, false)
    equal(code, "not_enough_materials")
    local a = f.buildRpcCalls[1].location
    assert(f.order("Furnace"))
    local b = f.buildRpcCalls[2].location
    f.reply(63, a)
    equal(#f.receivedResults, 1)
    f.mod.clearPending()
    assert(f.order("Furnace"))
    local c = f.buildRpcCalls[3].location
    f.reply(63, b)
    f.reply(19, a)
    equal(#f.receivedResults, 1)
    f.reply(63, c)
    equal(#f.receivedResults, 2)
    equal(#f.buildRpcCalls, 3)
    now = now + 100
    assert(f.order())
    equal(f.buildRpcCalls[4].location.X, a.X)
    equal(f.buildRpcCalls[4].location.Y, a.Y)
end)

test("S6.4 Dismantle, paint and malformed replies cannot settle a build in either version", function()
    for _, v11 in ipairs({true,false}) do
        local f = receiptFixture()
        f.mod.setPalworld11(v11)
        assert(f.order())
        local loc = f.buildRpcCalls[1].location
        for _, raw in ipairs(v11 and {12,22,23,24,49,51,61,63.5} or {10,20,21,22,48,50,60,62.5}) do
            f.reply(raw, loc)
            equal(#f.receivedResults, 0, tostring(raw))
        end
        f.reply(v11 and 63 or 62, loc)
        equal(#f.receivedResults, 1)
    end
end)

test("S6.5 A transient 1.1 class lookup failure must not turn a player limit into success", function()
    local f = receiptFixture()
    local find, probes = f.ctx.staticFindObject, 0
    f.ctx.staticFindObject = function(path)
        if path == "/Script/Pal.PalBaseCampModuleProductionSupply" then
            probes = probes + 1
            if probes > 1 then return {IsValid=valid} end
        end
        return find(path)
    end
    f.mod.installHooks({staticFindObject=f.ctx.staticFindObject})
    f.ctx.staticFindObject = nil
    f.setNextSyncResult(62)
    local ok, code = f.order()
    equal(ok, false)
    equal(code, "exceed_player_limit")
    contains(f.mod.describeBuildResult(61).zh, "预留")
end)

test("S6.6 A second 1.1 marker disambiguates 62 and a broken resolver cannot confirm a build", function()
    local f = receiptFixture()
    local baseFind, mode = f.ctx.staticFindObject, "legacy"
    f.ctx.staticFindObject = function(path)
        if path == "/Script/Pal.PalBaseCampModuleProductionSupply" and mode == "error" then error("not ready") end
        if path == "/Script/Pal.PalBaseCampLoadoutModel" and mode == "v11" then return {IsValid=valid} end
        return baseFind(path)
    end
    f.mod.installHooks({staticFindObject=f.ctx.staticFindObject})
    assert(f.order())
    local loc = f.buildRpcCalls[1].location
    mode = "error"
    f.reply(62, loc)
    equal(#f.receivedResults, 0)
    equal(f.mod.describeBuildResult(62).ok, false)
    mode = "v11"
    f.reply(62, loc)
    equal(f.receivedResults[1].code, "exceed_player_limit")
    equal(#f.buildRpcCalls, 1)
end)

test("S7.5 Partial expedition refusal appears in the existing card. Only a new explicit choice sends the alternate",function()
    local requests={}
    local missions={{id="High", enabled=true,recommendedStrength=800,rewardList={}},
        {id="Closed",enabled=false,recommendedStrength=1,rewardList={}},
        {id="Low", enabled=true,recommendedStrength=200,rewardList={}}}
    withV11Panel({
        expeditions={{idNum=707,state=1,targetMissionId="High",missions=missions},
            {idNum=708,state=1,targetMissionId="Low",missions=missions}},
        onStartExpedition=function(_,e,opts)
            requests[#requests+1]={id=e.id,mission=opts.missionId}
            if opts.missionId=="High" then return false,"原版拒绝本队","team_refused" end
            e.model.TargetMissionId=asName(opts.missionId)
            e.model.State=2
            return true
        end
    },function(h)
        h.clickAction("runExpeditionNow")
        equal(#requests,2)
        local alert=assert(h.findActiveButtonByAction("inspectException"))
        assert(alert.x>=1112 and alert.y>=680)
        assert(hasLabel(h,"远征 · 未出发") and not hasLabel(h,"远征派遣提示"))
        h.advanceTime(6)
        h.clickAction("inspectException")
        equal(#requests,2)
        assert(hasLabel(h,"改派至建议目的地"))
        h.clickAction("retryException")
        equal(#requests,3,table.concat(h.logs," | "))
        equal(requests[3].mission,"Low")
        equal(requests[3].id,game.guid(mkGuid(707)))
        equal(h.findActiveButtonByAction("inspectException"), nil)
        equal(h.world.expeditions[1].State,2)
        equal(h.world.expeditions[2].State,2)
    end)
end)

test("S7.6 An alternate expedition cannot target a different hall or a newly selected mission",function()
    local calls=0
    withV11Panel({
        expeditions={{idNum=709,state=1,targetMissionId="High",missions={
            {id="High", enabled=true,recommendedStrength=500,rewardList={}},
            {id="Low",enabled=true,recommendedStrength=10,rewardList={}}}}},
        onStartExpedition=function()
            calls=calls+1
            return false,"原版拒绝本队","team_refused"
        end
    },function(h)
        h.clickAction("runExpeditionNow")
        h.advanceTime(8)
        h.clickAction("inspectException")
        h.world.expeditions[1].TargetMissionId=asName("MyOtherChoice")
        h.clickAction("retryException")
        equal(calls,1)
    end)
end)

test("S7.7 Shared shortage requests new output and cannot be credited for moving existing stock",function()
    local opts=stagingOptions()
    opts.camps[1].stock.Ingot=0
    opts.camps[2].stock.Ingot=3
    withBuildHarness(opts,function(h)
        h.clickAction("queueBuildMissingMaterials")
        local rows=assert(goalMod.read(h.goalsPath))
        equal(#rows,1)
        equal(rows[1].campId,"*")
        equal(rows[1].batchCount,2)
        equal(rows[1].baseStock,3)
        equal(rows[1].target,5)
        local original=rows[1].batchId
        h.clickAction("queueBuildMissingMaterials")
        rows=assert(goalMod.read(h.goalsPath))
        equal(#rows,1)
        equal(rows[1].batchId,original)
        equal(rows[1].batchCount,2)
    end)
end)

test("S7.9 Unconfirmed remote stock never expands the global batch on a second click",function()
    local opts=stagingOptions()
    opts.camps[1].stock.Ingot=0
    opts.camps[2].stock.Ingot=3
    withBuildHarness(opts,function(h)
        h.clickAction("queueBuildMissingMaterials")
        local check=journal.holdsStock
        local allCamps=false
        journal.holdsStock=function(s,id,camp)
            if id=="Ingot" and not camp then allCamps=true; return true end
            return check(s,id,camp)
        end
        local ok,err=pcall(h.clickAction,"queueBuildMissingMaterials")
        journal.holdsStock=check
        assert(ok,err)
        assert(allCamps)
        equal(assert(goalMod.read(h.goalsPath))[1].batchCount,2)
    end)
end)

test("S7.8 A shared safety floor or partial local batch cannot consume the same transfer twice",function()
    for _,floor in ipairs({true,false}) do
        local opts=stagingOptions()
        opts.camps[1].stock.Ingot=1
        opts.camps[2].stock.Ingot=3
        local prior
        opts.preSeed=function(seed)
            seedStorage(seed)
            local goals={}
            if floor then
                assert(goalMod.upsert(goals,"*","Ingot",2,{enabled=true}))
            else
                assert(goalMod.upsert(goals,seed.world.camps[1].hex,"Ingot",2,{baseStock=0,batchCount=2,newBatch=true,enabled=true}))
                goals[1].deliveredQty=1
                prior=goals[1].batchId
            end
            assert(goalMod.write(seed.goalsPath,goals,journal.replace))
        end
        withBuildHarness(opts,function(h)
            h.clickAction("queueBuildMissingMaterials")
            local rows=assert(goalMod.read(h.goalsPath))
            equal(#rows,floor and 2 or 1)
            for _,g in ipairs(rows) do
                if g.campId=="*" then
                    equal(g.target,2)
                    equal(g.batchCount,nil)
                elseif floor then
                    equal(g.batchCount,6)
                else
                    equal(g.batchId,prior)
                    equal(g.deliveredQty,1)
                    equal(g.batchCount,5)
                end
            end
        end)
    end
end)

test("S8.1 Multiplayer guest gets F10 preview without host hooks, orders, automation, or file writes",function()
    local hooks, requests=0,0
    local opts={guest=true,preSeed=seedSelectableFacilities,
        onHook=function() hooks=hooks+1 end,
        onStartExpedition=function() requests=requests+1 end,
        expeditions={{idNum=731,state=1,targetMissionId="High"}}}
    withV11Panel(opts,function(h)
        equal(game.player(),nil,"ordinary callers must still require authority")
        assert(game.player(true).serverGuest)
        assert(panel.isOpen(),table.concat(h.logs," | "))
        for _,act in ipairs({"automation","goalAddAndStart","cycleFacilityMode","cycleFarmCrop",
                "runExpeditionNow","toggleAutoExpedition","togglePalAutoDispatch","orderBuild","queueBuildMissingMaterials"}) do
            equal(h.findActiveButtonByAction(act),nil,act)
        end
        h.clickAction("manualRefresh")
        h.clickAction("toggleLanguage")
        h.pressKey(_G.Key.F4)
        h.pressKey(_G.Key.R)
        h.runTick(25)
        equal(hooks,0)
        equal(requests,0)
        equal(#h.productionOrders,0)
        equal(#h.buildRpcCalls,0)
        equal(#h.assignPalCalls,0)
        equal(h.world.gatherers[1].calls,0)
        for _,path in ipairs({h.ordersPath,h.configPath,h.goalsPath}) do
            local f=io.open(path,"rb")
            if f then f:close(); error("guest wrote host profile") end
        end
    end)
end)

test("S8.2 Connected client may hand off manual placement in the current base with no automatic inventory actions",function()
    local opts={guest=true,v11=true,camps={{name="Alpha",stock={Ingot=1}},{name="Beta",stock={Ingot=9}}}}
    withBuildHarness(opts,function(h)
        assert(h.findActiveButtonByAction("manualBuild"),table.concat(h.logs," | "))
        equal(h.findActiveButtonByAction("orderBuild"),nil)
        equal(h.findActiveButtonByAction("queueBuildMissingMaterials"),nil)
        h.clickAction("manualBuild")
        equal(#h.manualPlacementCalls,1)
        equal(#h.buildRpcCalls,0)
        equal(opts.camps[1].stock.Ingot,1)
        equal(opts.camps[2].stock.Ingot,9)
        equal(panel.isOpen(),false)
    end)
end)

test("S8.3 Online preview cannot see a previous guild after changing maps or read host save names",function()
    withV11Panel({guest=true,worldName="not/a/file"},function(h)
        local c=assert(game.player(true))
        equal(c.world,"online_"..c.playerId)
        assert(panel.isOpen())
        h.loadMap()
        equal(panel.isOpen(),false)
        h.advanceTime(4)
        h.pressKey(_G.Key.F10)
        assert(panel.isOpen(),table.concat(h.logs," | "))
        equal(game.player(),nil)
        h.pressKey(_G.Key.ESCAPE)
        equal(panel.isOpen(),false)
    end)
end)

local function onlineOpts()
    return {guest=true,camps={{name="A",stock={Ore=100,Ingot=0}},{name="B",stock={Ingot=18}}},
        stations={{camp=1,idNum=401,recipes={"refine_ingot"}}}}
end

local function pickOnline(h)
    local st=h.world.stations[1]
    st.OrderRevision,st.ProductionState,st.PendingProductNum,st.RequestedProductNum=5,0,0,0
    for _,c in ipairs(h.world.camps) do c.container.bIsGuildChestContainer=false end
    h.clickAction("goalPickItem",function(hit) return hit.id=="Ingot" end)
    local ctx=assert(game.player(true))
    return st,h.ordersPath:match("^(.*[\\/])").."online-"..ctx.playerId.."-"..ctx.guild..".tsv"
end

test("S9.1 Connected F10 sends only one player order and checks revision, owner, recipe and quantity",function()
    withV11Panel(onlineOpts(),function(h)
        local st,path=pickOnline(h)
        h.clickAction("guestOrder")
        assert(#h.productionOrders==1,table.concat(h.logs," | "))
        equal(h.productionOrders[1].batches,10)
        local record=assert(assert(journal.read(path)).online)
        equal(record.baseline,5)
        equal(h.findActiveButtonByAction("guestOrder"),nil)
        st.OrderRevision,st.CurrentRecipeRequestPlayerUId,st.RequestedProductNum=6,mkGuid(901),10
        h.advanceTime(2)
        h.clickAction("manualRefresh")
        assert(assert(journal.read(path)).online,"another player's order is not a receipt")
        st.CurrentRecipeRequestPlayerUId=h.world.playerGuid
        h.advanceTime(3)
        h.clickAction("manualRefresh")
        equal(next(assert(journal.read(path))),nil)
        equal(#h.productionOrders,1)
        equal(io.open(h.ordersPath,"rb"),nil)
    end)
end)

test("S9.2 Guest selects a source and moves only to the current base, then confirms exact box deltas",function()
    local opts=onlineOpts()
    local requests=0
    opts.onMove=function() requests=requests+1 end
    withV11Panel(opts,function(h)
        local _,path=pickOnline(h)
        h.clickAction("goalCycleCamp")
        h.clickAction("goalCycleCamp")
        h.clickAction("guestTransfer")
        assert(requests==1,table.concat(h.logs," | "))
        equal(opts.camps[1].stock.Ingot,10)
        equal(opts.camps[2].stock.Ingot,8)
        assert(assert(journal.read(path)).online.move)
        h.advanceTime(2)
        h.clickAction("manualRefresh")
        assert(assert(journal.read(path)).online,"another member can produce the same deltas")
        assert(hasLabel(h,"两端数量吻合"))
        equal(h.findActiveButtonByAction("guestTransfer"),nil)
        h.clickAction("guestAcknowledge")
        h.advanceTime(1)
        h.clickAction("guestAcknowledge")
        equal(next(assert(journal.read(path))),nil)
        equal(requests,1)
    end)
end)

test("S9.3 Lost acknowledgement persists across load, blocks repeats and requires two explicit clicks",function()
    withV11Panel(onlineOpts(),function(h)
        local _,path=pickOnline(h)
        h.clickAction("guestOrder")
        h.loadMap()
        h.advanceTime(5)
        h.pressKey(_G.Key.F10)
        assert(h.findActiveButtonByAction("guestAcknowledge"))
        h.clickAction("guestAcknowledge")
        assert(assert(journal.read(path)).online)
        h.advanceTime(1)
        h.clickAction("guestAcknowledge")
        equal(next(assert(journal.read(path))),nil)
        equal(#h.productionOrders,1)
    end)
end)

test("S9.4 Online order journal failure stops before issuing a native request",function()
    withV11Panel(onlineOpts(),function(h)
        pickOnline(h)
        local write=journal.write
        journal.write=function() return nil,"disk fault" end
        local ok,err=pcall(h.clickAction,"guestOrder")
        journal.write=write
        assert(ok,err)
        equal(#h.productionOrders,0)
    end)
end)

test("S9.5 Rejected transfer times out without replay and never counts a one-sided stock change",function()
    local o=onlineOpts()
    local calls=0
    o.refuseMove=true
    o.onMove=function() calls=calls+1 end
    withV11Panel(o,function(h)
        local _,path=pickOnline(h)
        h.clickAction("goalCycleCamp")
        h.clickAction("goalCycleCamp")
        h.clickAction("guestTransfer")
        o.camps[1].stock.Ingot=10
        for i=1,5 do h.runTick(10) end
        equal(calls,1)
        equal(o.camps[2].stock.Ingot,18)
        assert(assert(journal.read(path)).online)
        assert(h.findActiveButtonByAction("guestAcknowledge"))
        equal(h.findActiveButtonByAction("guestTransfer"),nil)
    end)
end)

test("S9.6 Guest receipt rejects mismatched count and a later order with the same owner and recipe",function()
    withV11Panel(onlineOpts(),function(h)
        local st,path=pickOnline(h)
        h.clickAction("guestOrder")
        st.OrderRevision,st.CurrentRecipeRequestPlayerUId,st.RequestedProductNum=6,h.world.playerGuid,11
        h.runTick(10)
        assert(assert(journal.read(path)).online)
        st.OrderRevision,st.RequestedProductNum=7,10
        h.runTick(10)
        assert(assert(journal.read(path)).online)
        equal(#h.productionOrders,1)
    end)
end)

print(("%d v1.0.4 feature regression cases passed, %d failed (Lua 5.4)"):format(passed, failed))
if failed > 0 then
    os.exit(1)
end
