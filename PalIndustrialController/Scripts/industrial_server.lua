-- Dedicated package only. No client commands, RPC, HUD or item transfers.
local game = require("industrial_game")
local M = {}
local running, cursor = false, ""
local prefix = "[PalIndustrialController/server] "
local shared, sharing, suspended, preInstalled, postInstalled
local receipts, session, reportAt = {}, nil, 0

local function sameObject(a, b)
    if not game.valid(a) or not game.valid(b) then return false end
    if a == b then return true end
    local address = a:GetAddress()
    return type(address) == "number" and address ~= 0 and address == b:GetAddress()
end

-- Pal.hpp:11591,11653,39483,39670,39786. Use live world managers even when
-- the last controller has logged out. Ambiguous worlds cannot authorize writes.
local function currentWorld()
    local utility = StaticFindObject("/Script/Pal.Default__PalUtility")
    if not game.valid(utility) then return end
    local state
    for _, candidate in ipairs(FindAllOf("PalGameStateInGame") or {}) do
        if game.valid(candidate) and candidate:HasAuthority() == true and utility:IsDedicatedServer(candidate) == true then
            if state then return end
            state = candidate
        end
    end
    if not state then return end
    local world = state:GetWorldSaveDirectoryName():ToString():upper()
    if not world:match("^[%w_%-]+$") then return end
    local base, map = utility:GetBaseCampManager(state), utility:GetMapObjectManager(state)
    if not game.valid(base) or not game.valid(map) then return end
    local cache = {}
    local function find(class)
        if not cache[class] then cache[class] = FindAllOf(class) or {} end
        return cache[class]
    end
    return { gameState = state, world = world, utility = utility, baseManager = base,
        mapManager = map, serverOnly = true, findAllOf = find }
end

-- Pal 1.1 Pal.hpp:13557,13712,13734,24326,39483. Engine.hpp:8008,8257,8290,9036.
local function member(world, pc)
    local utility = world.utility
    if not game.valid(pc) or pc:HasAuthority() ~= true or pc:IsLocalController() ~= false
        or not game.valid(pc.NetConnection) or utility:IsDedicatedServer(pc) ~= true
        or not sameObject(utility:GetPalGameStateInGame(pc), world.gameState) then return end -- Pal.hpp:39623
    local state = pc.PlayerState
    if not game.valid(state) or not game.valid(state.GuildBelongTo) then return end
    local uid = game.guid(pc:GetPlayerUId())
    if not uid or uid ~= game.guid(state.PlayerUId) then return end
    return game.guid(state.GuildBelongTo:GetId()), uid, state
end

local function onlineGuilds(world)
    local groups = {}
    local first, following
    for _, pc in ipairs(FindAllOf("PalPlayerController") or {}) do
        local ok, guild, uid, state = pcall(member, world, pc)
        if ok and guild then
            local group = groups[guild]
            if not group then
                group = { guild = guild, online = {} }
                for k, v in pairs(world) do group[k] = v end
                groups[guild] = group
                if not first or guild < first then first = guild end
                if guild > cursor and (not following or guild < following) then following = guild end
            end
            group.online[uid] = true
            if not group.playerId or uid < group.playerId then
                group.pc, group.playerState, group.playerId = pc, state, uid
            end
        end
    end
    return groups, groups[following or first]
end

-- Pal.hpp:24341,3088-3090,3886-3889,24416-24419. Read the authoritative
-- roster (including offline members), not just the controller selected for logs.
local function roster(group)
    local guild = group.playerState.GuildBelongTo
    local seen, members = {}, {}
    local function add(raw)
        local id = game.guid(raw)
        if not id or seen[id] then return false end
        seen[id], members[#members + 1] = true, raw
        return true
    end
    if (game.fullNameOf(guild) or ""):match("^PalGroupIndependentGuild ") then
        if not add(guild.PlayerUId) then return end
    else
        local rows = guild.PlayerInfoRepInfoArray.Items
        local count = #rows
        if count < 1 or count > 4096 then return end
        for i = 1, count do
            local row = rows[i]
            local ok, getter = pcall(function() return row.get end)
            if ok and type(getter) == "function" then row = getter(row) end
            if not add(row.PlayerUId) then return end
        end
    end
    for uid in pairs(group.online) do if not seen[uid] then return end end
    return members
end

-- FindAllOf spans every guild. Partition once per tick, then let the shared
-- module independently verify camp ownership, registration and permissions.
local function chestIndex(world)
    local index = {}
    for _, chest in ipairs(world.findAllOf("PalMapObjectItemChestModel")) do
        local ok, home = pcall(function()
            if game.valid(chest) then return game.guid(chest:GetBaseCampIdBelongTo()) end
        end)
        if ok and home then
            local list = index[home] or {}
            index[home], list[#list + 1] = list, chest
        end
    end
    return index
end

local function scopedFind(group, index, find)
    return function(class)
        if class ~= "PalMapObjectItemChestModel" then return find(class) end
        local ids, result = group.playerState.GuildBelongTo.BaseCampIds, {}
        for i = 1, math.min(#ids, 4096) do
            for _, box in ipairs(index[game.guid(ids[i])] or {}) do result[#result + 1] = box end
        end
        return result
    end
end

local function summary(snap)
    if not snap or snap.incomplete then return "unavailable" end
    local ids, total = {}, 0
    for id, count in pairs(snap.stock) do
        ids[#ids + 1], total = id, total + count
    end
    table.sort(ids, function(a, b)
        if snap.stock[a] ~= snap.stock[b] then return snap.stock[a] > snap.stock[b] end
        return a < b
    end)
    local top = {}
    for i = 1, math.min(8, #ids) do
        local id = ids[i]
        local safe = id:sub(1, 64):gsub("[%c%s,=]", "_")
        top[i] = safe .. "=" .. snap.stock[id]
    end
    return ("camps=%d visible_unlocked_boxes=%d kinds=%d units=%d top=[%s]"):format(
        #snap.camps, snap.chests, #ids, total, table.concat(top, ","))
end

local function cleanup(world, guild)
    world.guild = guild
    local ok, remaining = pcall(shared.clearServerGuild, world, receipts[guild])
    if ok then receipts[guild] = remaining end
    if receipts[guild] then print(prefix .. "guild=" .. guild .. " unlink pending\n") end
end

local function maintain()
    if suspended then return end
    local world = currentWorld()
    if not world then return end
    if session ~= world.world then
        receipts, session, cursor, reportAt = {}, world.world, "", 0
    end
    local groups, selected = onlineGuilds(world)
    if sharing then
        local first = next(groups)
        local index = first and next(groups, first) and chestIndex(world)
        for _, group in pairs(groups) do
            local ok, ids = pcall(roster, group)
            if ok then group.memberUids = ids end
            if index then group.findAllOf = scopedFind(group, index, world.findAllOf) end
        end
    end
    for guild in pairs(receipts) do
        if not groups[guild] or not groups[guild].memberUids then cleanup(world, guild) end
    end
    for guild, group in pairs(groups) do
        if group.memberUids then
            local ok, nextState, status = pcall(shared.syncServerGuild, group, receipts[guild])
            if ok then receipts[guild], group.status = nextState, status
            elseif receipts[guild] then cleanup(world, guild) end
        end
    end
    local now = os.clock()
    if selected and now >= reportAt then
        cursor, reportAt = selected.guild, now + 30
        local status = selected.status
        local links = ""
        if sharing then
            links = status and not status.err and (" links=" .. tostring(status.links)) or " links=unconfirmed"
        end
        local ok, snap = pcall(game.snapshot, selected, { storageOnly = true, serverOnly = true })
        print(prefix .. "guild=" .. cursor .. " " .. (ok and summary(snap) or "unavailable") .. links .. "\n")
    end
end

local function safeReport()
    if not pcall(maintain) then print(prefix .. "storage maintenance unavailable\n") end
end

local function beforeMap()
    suspended = true
    if next(receipts) then
        local ok, world = pcall(currentWorld)
        if ok and world and session == world.world then
            for guild in pairs(receipts) do cleanup(world, guild) end
        end
        if next(receipts) then print(prefix .. "map exit unlink unconfirmed\n") end
    end
    receipts, session, cursor, reportAt = {}, nil, "", 0
end

local function install(fn, callback)
    if type(fn) ~= "function" then return false end
    local ok, result = pcall(fn, callback)
    return ok and result ~= false
end

local function tick()
    safeReport()
    running = false
    local ok, reason = M.start()
    if not ok then print(prefix .. reason .. "\n") end
end

-- Legacy UE4SS timer runs outside GameThread. Coalesce outstanding work and
-- never inspect a controller or capture a UObject in this timer callback.
local pending = false
local function dispatchedReport()
    safeReport()
    pending = false
end
local function legacyTick()
    if not pending then
        pending = true
        local ok, handle = pcall(ExecuteInGameThread, dispatchedReport)
        if not ok or handle == false then pending = false end
    end
    return false
end

function M.start(options)
    if type(FindAllOf) ~= "function" or type(StaticFindObject) ~= "function" then
        return false, "UE4SS object lookup unavailable"
    end
    if options then
        sharing = false
        if options.sharedBaseStorage == true then
            local ok, mod = pcall(require, "industrial_shared_storage")
            if ok and type(mod.syncServerGuild) == "function" and type(mod.clearServerGuild) == "function" then
                postInstalled = postInstalled or install(RegisterLoadMapPostHook, function() suspended = false end)
                preInstalled = postInstalled and (preInstalled or install(RegisterLoadMapPreHook, beforeMap))
                if preInstalled then shared, sharing = mod, true end
            end
        end
    end
    local interval = (sharing or next(receipts)) and 5000 or 30000
    if not running and type(ExecuteInGameThreadWithDelay) == "function" then
        local ok, handle = pcall(ExecuteInGameThreadWithDelay, interval, tick)
        running = ok and handle ~= false
    end
    if not running and type(LoopAsync) == "function" and type(ExecuteInGameThread) == "function" then
        local ok, handle = pcall(LoopAsync, interval, legacyTick)
        running = ok and handle ~= false
    end
    if not running then return false, "UE4SS game-thread scheduling unavailable" end
    return true, sharing and "shared storage enabled" or "read-only"
end

return M
