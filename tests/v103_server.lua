-- Standalone: lua54.exe tests/v103_server.lua. Real server entry and storage scanner.
package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path
local log, out, queue, peers, chests, models = print, {}, {}, {}, {}, {}
local scans, forbidden, passed, now, delay = 0, 0, 0, 0, 0
os.clock = function() return now end
local function check(label, fn)
    fn()
    passed = passed + 1
    log("ok " .. label)
end
local nextAddress = 0
local function obj(t)
    t = t or {}
    t.IsValid = function() return true end
    nextAddress = nextAddress + 1
    local address = nextAddress
    t.GetAddress = function() return address end
    return t
end
local function guid(n) return { A = 0, B = 0, C = 0, D = n } end
local function hex(n) return ("%032x"):format(n) end
local function player(g, uid)
    local guild = obj({ GetId = function() return guid(g) end, BaseCampIds = { guid(g + 100) } })
    return obj({
        HasAuthority = function() return true end, IsLocalController = function() return false end,
        GetPlayerUId = function() return guid(uid) end, NetConnection = obj(),
        PlayerState = obj({ PlayerUId = guid(uid), GuildBelongTo = guild }),
    })
end
local bases = obj({ TryGetModel = function(_, id, result)
    result.OutModel = obj({
        IsAvailable = function() return true end,
        GetGroupIdBelongTo = function() return guid(id.D - 100) end,
        GetBaseCampName = function() error("names not needed") end,
    })
    return true
end })
local maps = obj({
    FindConcreteModel = function(_, id) return models[id.D] end,
    FindModel = function() return obj() end,
})
local worldState = obj({
    HasAuthority = function() return true end,
    GetWorldSaveDirectoryName = function() return { ToString = function() return "SERVER_A" end } end,
})
local utility = obj({
    GetPalGameStateInGame = function(_, pc) return pc.anotherWorld or worldState end,
    IsDedicatedServer = function(_, pc) return not pc.client end,
    GetBaseCampManager = function() return bases end, GetMapObjectManager = function() return maps end,
})
local function slot(item, amount)
    return obj({ StackCount = amount, ItemId = { StaticId = item } })
end
local function box(g, id, slots)
    local container = obj({ bIsGuildChestContainer = false, ItemSlotArray = slots,
        GetId = function() return { ID = guid(id) } end })
    local chest = obj({
        GetBaseCampIdBelongTo = function() return guid(g + 100) end,
        GetInstanceId = function() return guid(id) end, GetModelInstanceId = function() return guid(id) end,
        GetItemContainerModule = function() return obj({ GetContainer = function() return container end }) end,
        GetPasswordLockModule = function() return nil end,
        GetGuildSecurityModule = function() return nil end,
        PrivateLockPlayerUId = guid(0),
    })
    models[id], chests[#chests + 1] = chest, chest
    return chest, container
end
local function trap()
    forbidden = forbidden + 1
    error("forbidden access")
end
local blocked = setmetatable({}, { __len = trap })
function StaticFindObject(path)
    if path ~= "/Script/Pal.Default__PalUtility" then return trap() end
    return utility
end
function FindAllOf(class)
    if class == "PalGameStateInGame" then return { worldState } end
    if class == "PalBaseCampModuleItemStackInfo" then return {} end
    if class == "PalPlayerController" then return peers end
    if class == "PalMapObjectItemChestModel" then scans = scans + 1; return chests end
    return trap()
end
local function enqueue(ms, fn)
    assert((ms == 30000 or ms == 5000) and #queue == 0)
    delay = ms
    queue[1] = fn
end
local function step()
    local n = #out
    now = now + delay / 1000
    assert(table.remove(queue, 1))()
    assert(#queue == 1)
    return out[n + 1] or ""
end
function print(s) out[#out + 1] = s end
RegisterHook, RegisterKeyBind, RegisterConsoleCommandHandler, LoopAsync = trap, trap, trap, trap
local main = assert(loadfile("server/Scripts/main.lua"))
check("entry disables safely without scheduler and never loads client modules", function()
    main()
    assert(out[#out]:find("disabled", 1, true) and #queue == 0)
    ExecuteInGameThreadWithDelay = function() return false end
    main()
    assert(out[#out]:find("disabled", 1, true))
    ExecuteInGameThreadWithDelay = enqueue
    main()
    assert(out[#out]:find("read-only", 1, true) and #queue == 1)
    assert(require("industrial_server").start() and #queue == 1)
    assert(not package.loaded.industrial_panel and not package.loaded.industrial_service)
end)
io.open, os.rename, os.remove = trap, trap, trap
check("offline, client, host, stale, mismatched and untrusted controllers never scan", function()
    assert(step() == "")
    for i = 1, 8 do peers[i] = player(1, i) end
    peers[1].client = true
    peers[2].IsLocalController = function() return true end
    peers[3].NetConnection = nil
    peers[4].PlayerState.PlayerUId = guid(0)
    peers[5].HasAuthority = function() return false end
    peers[6].HasAuthority = function() error("stale") end
    peers[7].PlayerState.GuildBelongTo = nil
    peers[8].anotherWorld = obj()
    assert(step() == "" and scans == 0)
end)
check("real storage scan excludes locked, shared and unverified inventory", function()
    peers = { player(2, 777), player(1, 555), player(1, 333) }
    local visible = box(1, 1, { slot("Wood", 2), slot("Wood", 4), slot("Stone", 6) })
    visible.GetGuildSecurityModule = function()
        return obj({ CheckGuildSecurityAccess = function(_, uid) return uid.D == 333 end })
    end
    chests[#chests + 1] = visible -- one registered container, two wrappers
    box(2, 2, { slot("Ore", 88) })
    box(1, 3, blocked).PrivateLockPlayerUId = guid(333)
    box(1, 4, blocked).GetPasswordLockModule = function()
        return obj({ LockState = 0, PlayerInfos = { { TrySuccessCache = true, PlayerUId = guid(333) } } })
    end
    box(1, 5, blocked).GetGuildSecurityModule = function()
        return obj({ CheckGuildSecurityAccess = function(_, uid) return uid.D == 555 end })
    end
    box(1, 6, blocked).GetGuildSecurityModule = function() return obj() end
    box(1, 7, blocked).GetGuildSecurityModule = function() error("unknown") end
    local _, shared = box(1, 8, blocked)
    shared.bIsGuildChestContainer = true
    local _, ambiguous = box(1, 9, blocked)
    ambiguous.bIsGuildChestContainer = nil
    local line = step()
    assert(line:find("guild=" .. hex(1) .. " camps=1 visible_unlocked_boxes=1 kinds=2 units=12 top=[Stone=6,Wood=6]", 1, true), line)
    assert(scans == 1 and forbidden == 0 and not line:find(hex(333), 1, true))
end)
check("one guild per tick and no stale member after disconnect", function()
    local line = step()
    assert(line:find("guild=" .. hex(2), 1, true) and line:find("top=[Ore=88]", 1, true) and scans == 2)
    peers = { player(1, 888) }
    line = step()
    assert(line:find("visible_unlocked_boxes=0 kinds=0 units=0", 1, true), line)
end)
check("unreadable slots or missing registration suppress totals and recover", function()
    local chest = box(1, 99, { {} })
    assert(step():find(" unavailable", 1, true))
    models[99] = nil
    assert(step():find(" unavailable", 1, true))
    assert(chest == table.remove(chests))
    assert(step():find("units=0", 1, true))
end)
check("bounded summaries sanitize control characters", function()
    local slots = { slot("Name\nFoo", 15) }
    for i = 1, 12 do slots[#slots + 1] = slot("Item" .. i, i) end
    box(1, 100, slots)
    local line = step()
    assert(line:find("kinds=13 units=93 top=[Name_Foo=15,Item12=12", 1, true), line)
    assert(line:find("Item6=6]", 1, true) and not line:find("Item5=", 1, true))
    assert(forbidden == 0)
end)
check("no retained controllers or storage objects after a tick", function()
    local weak = setmetatable({ peers[1], chests[1] }, { __mode = "v" })
    peers, chests, models = {}, {}, {}
    collectgarbage("collect")
    assert(not weak[1] and not weak[2] and step() == "")
end)

-- Real shared-storage module and the native registration/readback contract.
local pre, post, camps, addCount = nil, nil, {}, 0
local function row(id) return { Type = 0, OwnerMapObjectConcreteModelInstanceId = guid(id) } end
local function camp(g, id, rows)
    local storage = obj({
        OwnerBaseCampId = guid(id), ContainerInfos = rows,
        GetFullName = function() return "PalBaseCampModuleItemStorage /Test" end,
        OnAvailableConcreteModel_ServerInternal = function(self, chest)
            addCount = addCount + 1
            table.insert(self.ContainerInfos, row(chest:GetInstanceId().D))
        end,
        OnNotAvailableConcreteModel_ServerInternal = function(self, chest)
            if self.busy then return end
            for i, item in ipairs(self.ContainerInfos) do
                if item.OwnerMapObjectConcreteModelInstanceId.D == chest:GetInstanceId().D then
                    table.remove(self.ContainerInfos, i)
                    return
                end
            end
        end,
    })
    camps[id] = obj({ ModuleArray = { storage }, GetId = function() return guid(id) end,
        IsAvailable = function() return true end, GetGroupIdBelongTo = function() return guid(g) end })
    return storage
end
local function online(g, uid)
    local pc = player(g, uid)
    local guild = pc.PlayerState.GuildBelongTo
    guild.BaseCampIds[2] = guid(g + 200)
    guild.PlayerInfoRepInfoArray = { Items = { { PlayerUId = guid(uid) }, { PlayerUId = guid(uid + 1) } } }
    return pc
end
local targetA, targetB, visible, firstPlayer
check("server entry enables two separate guilds and shares only confirmed unlocked rows", function()
    RegisterLoadMapPreHook = function(fn) assert(not pre); pre = fn end
    RegisterLoadMapPostHook = function(fn) assert(not post); post = fn end
    main()
    assert(pre and post and out[#out]:find("shared storage enabled", 1, true))
    bases.TryGetModel = function(_, id, result) result.OutModel = camps[id.D]; return result.OutModel ~= nil end
    camp(1, 101, { row(11), row(12), row(13), row(14), row(15), row(16) })
    camp(2, 102, { row(21) })
    targetA, targetB = camp(1, 201, { row(999) }), camp(2, 202, {})
    firstPlayer = online(1, 310)
    peers = { firstPlayer, online(2, 410) }
    visible = box(1, 11, { slot("Wood", 9) })
    box(1, 12, blocked).PrivateLockPlayerUId = guid(310)
    box(1, 13, blocked).GetPasswordLockModule = function()
        return obj({ LockState = 0, PlayerInfos = { { TrySuccessCache = true, PlayerUId = guid(310) } } })
    end
    local _, guildBox = box(1, 14, blocked)
    guildBox.bIsGuildChestContainer = true
    box(1, 15, {}).GetGuildSecurityModule = function()
        return obj({ bIsGuildChestModule = false, IsRoleAllowed = function() return true end,
            CheckGuildSecurityAccess = function(_, uid) return uid.D ~= 311 end }) -- offline player denied
    end
    box(1, 16, {}).GetGuildSecurityModule = function()
        return obj({ bIsGuildChestModule = false, IsRoleAllowed = function(_, role) return role ~= 4 end,
            CheckGuildSecurityAccess = function() return true end })
    end
    box(2, 21, { slot("Ore", 6) })
    local line = step()
    assert(delay == 5000 and line:find("links=1", 1, true), line)
    assert(#targetA.ContainerInfos == 2 and targetA.ContainerInfos[2].OwnerMapObjectConcreteModelInstanceId.D == 11)
    assert(#targetB.ContainerInfos == 1 and targetB.ContainerInfos[1].OwnerMapObjectConcreteModelInstanceId.D == 21)
    assert(addCount == 2 and forbidden == 0)
    step()
    assert(addCount == 2) -- no double registration
end)
check("repair drift and revoke only owned links on lock, incomplete roster or logout", function()
    table.remove(targetA.ContainerInfos, 2)
    step()
    assert(addCount == 3 and #targetA.ContainerInfos == 2)
    visible.PrivateLockPlayerUId = guid(310)
    step()
    assert(#targetA.ContainerInfos == 1 and targetA.ContainerInfos[1].OwnerMapObjectConcreteModelInstanceId.D == 999)
    visible.PrivateLockPlayerUId = guid(0)
    step()
    assert(#targetA.ContainerInfos == 2)
    local rows = firstPlayer.PlayerState.GuildBelongTo.PlayerInfoRepInfoArray.Items
    rows[1].PlayerUId = guid(0)
    step()
    assert(#targetA.ContainerInfos == 1)
    rows[1].PlayerUId = guid(310)
    step()
    assert(#targetA.ContainerInfos == 2)
    targetB.busy = true
    peers[2] = nil
    step()
    assert(#targetB.ContainerInfos == 1)
    targetB.busy = false
    step()
    assert(#targetB.ContainerInfos == 0 and #targetA.ContainerInfos == 2)
end)
check("map pre-hook detaches first and suspends writes through post-hook", function()
    pre()
    assert(#targetA.ContainerInfos == 1)
    step()
    assert(#targetA.ContainerInfos == 1)
    post()
    step()
    assert(#targetA.ContainerInfos == 2)
    local weak = setmetatable({ firstPlayer, visible, targetA }, { __mode = "v" })
    firstPlayer, visible, targetA = nil, nil, nil
    peers, chests, models, camps = {}, {}, {}, {}
    collectgarbage("collect")
    assert(not weak[1] and not weak[2] and not weak[3])
    pre()
    post()
end)
check("independent guild, server switch and last logout", function()
    camp(3, 103, { row(31) })
    local target = camp(3, 203, {})
    local pc = online(3, 515)
    local guild = pc.PlayerState.GuildBelongTo
    guild.PlayerInfoRepInfoArray, guild.PlayerUId = nil, guid(515)
    guild.GetFullName = function() return "PalGroupIndependentGuild /Test" end
    peers = { pc }
    box(3, 31, {})
    step()
    assert(#target.ContainerInfos == 1)
    peers = {}
    step()
    assert(#target.ContainerInfos == 0)
    peers = { pc }
    step()
    assert(#target.ContainerInfos == 1)
    assert(require("industrial_server").start({ sharedBaseStorage = false }))
    step()
    assert(delay == 30000 and #target.ContainerInfos == 0)
    step()
    assert(#target.ContainerInfos == 0 and forbidden == 0)
    peers, chests, models = {}, {}, {}
    camp(1, 101, {})
end)
check("legacy timer dispatches only one game-thread scan and retries queue errors", function()
    local loop, work
    ExecuteInGameThreadWithDelay = nil
    LoopAsync = function(ms, cb) assert(ms == 30000 and not loop); loop = cb end
    ExecuteInGameThread = function() error("dispatcher busy") end
    assert(table.remove(queue, 1))() -- timer API disappears, switch to legacy
    assert(loop and #queue == 0)
    peers = { player(1, 333) }
    box(1, 1, { slot("Ore", 3) })
    local before, calls = scans, 0
    assert(loop() == false)
    ExecuteInGameThread = function(cb) calls = calls + 1; work = cb end
    assert(loop() == false and loop() == false and calls == 1 and scans == before)
    now = now + 30
    work()
    assert(scans == before + 1 and out[#out]:find("Ore=3", 1, true))
    assert(loop() == false and calls == 2)
    peers = {}
    work()
    assert(scans == before + 1 and forbidden == 0)
end)
log(("%d dedicated server cases passed (%s)"):format(passed, _VERSION))
