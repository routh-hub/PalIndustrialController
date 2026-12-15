-- Vanilla + MOD building catalog, unfinished construction site tracking,
-- grounded placement search, build RPC submission, cancellation, and manual
-- placement handoff for PalIndustrialController.
--
-- Pure Lua 5.4, 100% GameThread, zero coroutines, zero external mod dependencies.
-- NEVER calls DataTable:ForEachRow. NEVER sets bNotConsumeMaterials = true.
-- All SDK symbols verified in CXXHeaderDump/Pal.hpp, Pal_enums.hpp, and Engine.hpp:
--   UPalMasterDataTablesUtility::GetBuildObjectDataTableAccess / GetMapObjectDataTableAccess (Pal.hpp:29702, 29759)
--   UPalMasterDataTableAccess_BuildObjectData::BP_FindRow (Pal.hpp:29379)
--   UPalMasterDataTableAccess_MapObjectMasterData::BP_FindRow (Pal.hpp:29524)
--   FPalBuildObjectData / FPalMapObjectMasterData (Pal.hpp:1251-1286, 5240-5260)
--   UPalTechnologyData::IsUnlockBuildObject / IsDeniedBuildObject (Pal.hpp:35446, 35455)
--   UPalMapObjectManager::FindModel / BuildObjectId_PalStorage / CannotPlayerSpawnMapObjectIds (Pal.hpp:27872-27960)
--   UPalBuildProcess::IsCompleted / GetWorkProgress (Pal.hpp:18100-18116)
--   UPalPhysicsUtility::LineTraceSingleByPalTraceType (Pal.hpp:31635; EPalTraceTypeQuery::vsGroundRayCast = 3, Pal_enums.hpp:5069)
--   UKismetSystemLibrary::LineTraceSingle (Engine.hpp:14891)
--   UPalNetworkPlayerComponent::RequestBuild_ToServer (Pal.hpp:30500)
--   FPalBuildRequestDebugParameter::bNotConsumeMaterials (Pal.hpp:1359-1363)
--   UPalNetworkMapObjectComponent::RequestBuildCancel_ToServer (Pal.hpp:30421)
--   APalPlayerState::ReceiveBuildResult_ToRequestClient (Pal.hpp:13332)
--   UPalUIBuildModel::StartBuildObject (Pal.hpp:35811)
--   UPalPlayerInventoryData::IsExistItem (Pal.hpp:31976)

local game = require("industrial_game")
local util = require("industrial_util")

local M = {}

M.CATEGORIES = { "all", "production", "pal", "storage", "infrastructure", "structure", "mod" }

local CATALOG_TTL_SEC = 300
local MAX_BUILD_ROWS = 4096
local MAX_SCAN_LIST = 4096
local MAX_TRACE_CANDIDATES = 36
local DEFAULT_OBJECT_RADIUS = 180
local DEFAULT_CANDIDATE_RADIUS = 220
local MIN_SURFACE_NORMAL_Z = 0.85
local TRACE_UP_OFFSET = 600
local TRACE_DOWN_OFFSET = 800

local HOOK_PATH_BUILD_RESULT = "/Script/Pal.PalPlayerState:ReceiveBuildResult_ToRequestClient"

local MAT_ID_KEYS = { "Material1_Id", "Material2_Id", "Material3_Id", "Material4_Id" }
local MAT_CNT_KEYS = { "Material1_Count", "Material2_Count", "Material3_Count", "Material4_Count" }

-- Verified against EPalBuildObjectTypeA (Pal_enums.hpp:1042-1057)
local TYPE_A_CATEGORY = {
    [0] = "production",     -- Product
    [1] = "pal",            -- Pal
    [2] = "storage",        -- Storage
    [3] = "production",     -- Food (cooking/farming/ranching)
    [4] = "infrastructure", -- Infrastructure
    [5] = "infrastructure", -- Light
    [6] = "structure",      -- Foundation
    [7] = "infrastructure", -- Defense
    [8] = "infrastructure", -- Other
    [9] = "structure",      -- Furniture
    [11] = "infrastructure",-- Blueprint
}

-- Verified against EPalMapObjectOperationResult in Palworld 1.0 (Pal_enums.hpp:3364-3428)
local BUILD_RESULT_MAP_10 = {
    [0]  = { code = "none", zh = "无操作结果", en = "No result" },
    [1]  = { code = "canceled", zh = "建造已取消", en = "Build canceled" },
    [2]  = { code = "limit_volume", zh = "位于世界树禁建区域", en = "Inside World Tree restricted volume" },
    [3]  = { code = "raid_pvp", zh = "当前处于袭击或 PVP 限制中", en = "Restricted during raid/PVP" },
    [4]  = { code = "limit_volume", zh = "位于禁止建造区域", en = "Inside restricted build volume" },
    [5]  = { code = "in_dungeon", zh = "地下城内无法建造", en = "Cannot build inside dungeon" },
    [6]  = { code = "camp_limit", zh = "公会据点数量已达上限", en = "Guild base camp limit reached" },
    [7]  = { code = "world_camp_limit", zh = "世界据点总数已达上限", en = "World base camp limit reached" },
    [8]  = { code = "near_other_camp", zh = "距离其他据点过近", en = "Too close to another base camp" },
    [9]  = { code = "other_guild_camp", zh = "位于其他公会据点范围内", en = "Inside another guild's base camp" },
    [11] = { code = "exceed_max_z", zh = "超出最大建造高度", en = "Exceeds maximum build height" },
    [12] = { code = "under_ocean", zh = "低于海平面无法建造", en = "Below ocean plane" },
    [13] = { code = "need_indoor", zh = "需要建在室内/屋顶下", en = "Must be built indoors" },
    [14] = { code = "need_foundation", zh = "需要建在地基上", en = "Must be built on a foundation" },
    [17] = { code = "not_enough_materials", zh = "材料不足", en = "Not enough materials" },
    [23] = { code = "not_ready", zh = "建造系统尚未就绪", en = "Build system not ready" },
    [24] = { code = "missing_class", zh = "未找到建筑蓝图类", en = "Build blueprint class not found" },
    [25] = { code = "lack_support", zh = "缺少结构支撑", en = "Insufficient structural support" },
    [26] = { code = "not_connected", zh = "需要连接到相邻结构", en = "Must connect to adjacent structure" },
    [27] = { code = "invalid_surface", zh = "无法放置在该地表上", en = "Cannot install on this background surface" },
    [28] = { code = "overlap", zh = "位置与其他物体重叠", en = "Overlaps another object" },
    [29] = { code = "intersect", zh = "与其他建筑或物体碰撞", en = "Intersects another object" },
    [30] = { code = "need_wall", zh = "需要吸附在墙面上", en = "Must attach to a wall" },
    [31] = { code = "need_ceil", zh = "需要吸附在天花板上", en = "Must attach to a ceiling" },
    [32] = { code = "unknown_build_id", zh = "未找到建筑主数据", en = "Build object data not found" },
    [33] = { code = "camp_unavailable", zh = "所属据点不可用", en = "Base camp unavailable" },
    [34] = { code = "camp_not_found", zh = "未找到所属据点", en = "Base camp not found" },
    [35] = { code = "camp_not_found", zh = "生成时未找到所属据点", en = "Base camp not found during spawn" },
    [36] = { code = "exceed_max_in_camp", zh = "已达该建筑单据点上限", en = "Reached base camp limit for this structure" },
    [37] = { code = "need_resource_node", zh = "必须放置在指定资源点（如油田）上", en = "Must be placed on a resource node" },
    [44] = { code = "invalid_surface", zh = "表面不支持放置该建筑", en = "Unsupported surface" },
    [45] = { code = "too_steep", zh = "地形坡度过陡", en = "Slope is too steep" },
    [46] = { code = "not_grounded", zh = "交互入口未贴合地面", en = "Access point not grounded" },
    [47] = { code = "not_grounded", zh = "箱体底座未贴合地面", en = "Chest base not grounded" },
    [51] = { code = "building_limit", zh = "已达据点总建筑上限", en = "Base camp building limit reached" },
    [52] = { code = "raid_area", zh = "突袭 Boss 区域禁止建造", en = "Cannot build in raid boss area" },
    [53] = { code = "raid_area_limit", zh = "突袭区域建筑数量已达上限", en = "Raid boss area build limit reached" },
    [55] = { code = "player_cannot_spawn", zh = "该建筑不允许玩家直接建造", en = "Player cannot spawn this structure" },
    [57] = { code = "no_guild_permission", zh = "没有公会建造权限", en = "No guild build permission" },
    [58] = { code = "floating", zh = "服务端校验浮空失败", en = "Server validation failed: floating" },
    [59] = { code = "no_blueprint", zh = "缺少所需设计图", en = "Missing required blueprint item" },
    [60] = { code = "pending_reservation", zh = "缺少玩家建造预留记录，请核验", en = "Player build reservation missing. Verify the order." },
    [61] = { code = "exceed_player_limit", zh = "已达玩家个人建筑上限", en = "Per-player building limit reached" },
    [62] = { code = "success", zh = "建造请求已确认", en = "Build accepted" },
}

-- Verified against EPalMapObjectOperationResult in Palworld 1.1 (Pal_enums.hpp:3467-3533)
local BUILD_RESULT_MAP_11 = {
    [0]  = { code = "none", zh = "无操作结果", en = "No result" },
    [1]  = { code = "canceled", zh = "建造已取消", en = "Build canceled" },
    [2]  = { code = "limit_volume", zh = "位于世界树禁建区域", en = "Inside World Tree restricted volume" },
    [3]  = { code = "raid_pvp", zh = "当前处于袭击或 PVP 限制中", en = "Restricted during raid/PVP" },
    [4]  = { code = "limit_volume", zh = "位于禁止建造区域", en = "Inside restricted build volume" },
    [5]  = { code = "in_dungeon", zh = "地下城内无法建造", en = "Cannot build inside dungeon" },
    [6]  = { code = "camp_limit", zh = "公会据点数量已达上限", en = "Guild base camp limit reached" },
    [7]  = { code = "world_camp_limit", zh = "世界据点总数已达上限", en = "World base camp limit reached" },
    [8]  = { code = "exceed_max_in_camp", zh = "已达该建筑单据点上限", en = "Reached base camp limit for this structure" },
    [9]  = { code = "exceed_max_in_camp_expedition", zh = "已达该据点远征所数量上限", en = "Reached base camp expedition limit" },
    [10] = { code = "near_other_camp", zh = "距离其他据点过近", en = "Too close to another base camp" },
    [11] = { code = "other_guild_camp", zh = "位于其他公会据点范围内", en = "Inside another guild's base camp" },
    [13] = { code = "exceed_max_z", zh = "超出最大建造高度", en = "Exceeds maximum build height" },
    [14] = { code = "under_ocean", zh = "低于海平面无法建造", en = "Below ocean plane" },
    [15] = { code = "need_indoor", zh = "需要建在室内/屋顶下", en = "Must be built indoors" },
    [16] = { code = "need_base", zh = "只能建在据点范围内", en = "Must be built inside a base" },
    [19] = { code = "not_enough_materials", zh = "材料不足", en = "Not enough materials" },
    [25] = { code = "not_ready", zh = "建造系统尚未就绪", en = "Build system not ready" },
    [26] = { code = "missing_class", zh = "未找到建筑蓝图类", en = "Build blueprint class not found" },
    [27] = { code = "lack_support", zh = "缺少结构支撑", en = "Insufficient structural support" },
    [28] = { code = "not_connected", zh = "需要连接到相邻结构", en = "Must connect to adjacent structure" },
    [29] = { code = "invalid_surface", zh = "无法放置在该地表上", en = "Cannot install on this background surface" },
    [30] = { code = "overlap", zh = "位置与其他物体重叠", en = "Overlaps another object" },
    [31] = { code = "intersect", zh = "与其他建筑或物体碰撞", en = "Intersects another object" },
    [32] = { code = "need_wall", zh = "需要吸附在墙面上", en = "Must attach to a wall" },
    [33] = { code = "need_ceil", zh = "需要吸附在天花板上", en = "Must attach to a ceiling" },
    [34] = { code = "unknown_build_id", zh = "未找到建筑主数据", en = "Build object data not found" },
    [35] = { code = "camp_unavailable", zh = "所属据点不可用", en = "Base camp unavailable" },
    [36] = { code = "camp_not_found", zh = "未找到所属据点", en = "Base camp not found" },
    [37] = { code = "camp_not_found", zh = "生成时未找到所属据点", en = "Base camp not found during spawn" },
    [38] = { code = "need_resource_node", zh = "必须放置在指定资源点（如油田）上", en = "Must be placed on a resource node" },
    [45] = { code = "invalid_surface", zh = "表面不支持放置该建筑", en = "Unsupported surface" },
    [46] = { code = "too_steep", zh = "地形坡度过陡", en = "Slope is too steep" },
    [47] = { code = "not_grounded", zh = "交互入口未贴合地面", en = "Access point not grounded" },
    [48] = { code = "not_grounded", zh = "箱体底座未贴合地面", en = "Chest base not grounded" },
    [52] = { code = "building_limit", zh = "已达据点总建筑上限", en = "Base camp building limit reached" },
    [53] = { code = "raid_area", zh = "突袭 Boss 区域禁止建造", en = "Cannot build in raid boss area" },
    [54] = { code = "raid_area_limit", zh = "突袭区域建筑数量已达上限", en = "Raid boss area build limit reached" },
    [56] = { code = "player_cannot_spawn", zh = "该建筑不允许玩家直接建造", en = "Player cannot spawn this structure" },
    [58] = { code = "no_guild_permission", zh = "没有公会建造权限", en = "No guild build permission" },
    [59] = { code = "floating", zh = "服务端校验浮空失败", en = "Server validation failed: floating" },
    [60] = { code = "no_blueprint", zh = "缺少所需设计图", en = "Missing required blueprint item" },
    [61] = { code = "pending_reservation", zh = "缺少玩家建造预留记录，请核验", en = "Player build reservation missing. Verify the order." },
    [62] = { code = "exceed_player_limit", zh = "已达玩家个人建筑上限", en = "Per-player building limit reached" },
    [63] = { code = "success", zh = "建造请求已确认", en = "Build accepted" },
}

local BUILD_RESULT_SCHEMA_10 = {
    map = BUILD_RESULT_MAP_10,
    successCode = 62,
    pendingReservationCode = 60,
}

local BUILD_RESULT_SCHEMA_11 = {
    map = BUILD_RESULT_MAP_11,
    successCode = 63,
    pendingReservationCode = 61,
}

local PALWORLD_11_PROBE_PATH = "/Script/Pal.PalBaseCampModuleProductionSupply"
local PALWORLD_11_ALT_PATH = "/Script/Pal.PalBaseCampLoadoutModel" -- 1.1 Pal.hpp:17503
local RECEIPT_SITE_TTL = 30

local state = {
    hooksInstalled = false,
    scriptCache = {},
    catalogCache = nil,      -- { key = ..., at = ..., entries = ... }
    campModelsCache = nil,   -- { campId = ..., at = ..., models = ... }
    lastBuildResult = nil,   -- { rawResult, code, zh, en, installLocation, currentBuildingNum, at, seq }
    buildResultSeq = 0,
    refusedSites = {},
    recentSites = {},
    isPalworld11 = nil,      -- explicit override (boolean) via deps.isPalworld11 or M.setPalworld11
    detectedPalworld11 = nil, -- cache positive identification only
    -- Injectable dependencies for wiring & offline tests
    hookFn = nil,
    staticFindObject = nil,
    staticConstructObject = nil,
    findFirstOf = nil,
    findAllOf = nil,
    makeFName = nil,
    clock = nil,
    timeFn = nil,
    onBuildResult = nil,
    log = nil,
}

local function nowClock()
    if type(state.clock) == "function" then
        local ok, v = pcall(state.clock)
        if ok and util.isFiniteNumber(v) then return v end
    end
    return os.clock()
end

local function nowEpoch()
    if type(state.timeFn) == "function" then
        local ok, v = pcall(state.timeFn)
        if ok and util.isFiniteNumber(v) then return v end
    end
    return os.time()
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
    if list == nil then return 0 end
    local ok, n = pcall(function() return #list end)
    if ok and util.isFiniteNumber(n) and n >= 0 then
        return math.floor(n)
    end
    return 0
end

local function makeFName(value)
    if value == nil then return nil end
    local fn = state.makeFName or _G.FName
    if fn ~= nil then
        local ok, res = pcall(fn, value)
        if ok and res ~= nil then
            return res
        end
    end
    return value
end

local function findScript(context, path)
    local custom = (type(context) == "table" and type(context.staticFindObject) == "function" and context.staticFindObject)
        or state.staticFindObject
    if not custom then
        local cached = state.scriptCache[path]
        if cached and game.valid(cached) then return cached end
    end
    local fn = custom or _G.StaticFindObject
    if type(fn) ~= "function" then return nil end
    local ok, obj = pcall(fn, path)
    if ok and game.valid(obj) then
        if not custom then state.scriptCache[path] = obj end
        return obj
    end
    if not custom then state.scriptCache[path] = nil end
    return nil
end

local function hasAuthority(context)
    if type(context) ~= "table" or not game.valid(context.pc) then return false end
    local ok, auth = pcall(function()
        return context.pc.HasAuthority and context.pc:HasAuthority()
    end)
    return ok and auth == true
end

local function isPalworld11(context)
    if type(state.isPalworld11) == "boolean" then
        return state.isPalworld11
    end
    local ctxFinder = type(context) == "table" and type(context.staticFindObject) == "function" and context.staticFindObject or nil
    if not ctxFinder and state.detectedPalworld11 then return true end
    -- 62 changed from success to a rejection. A single missing class, even
    -- when PalUtility is loaded, must not select the legacy receipt schema.
    local finder = ctxFinder or state.staticFindObject or _G.StaticFindObject
    if type(finder) ~= "function" then return nil end
    local ok, marker = pcall(finder, PALWORLD_11_PROBE_PATH)
    if (not ok or not game.valid(marker)) and not findScript(context, PALWORLD_11_ALT_PATH) then
        local retried, again = pcall(finder, PALWORLD_11_PROBE_PATH)
        if not retried or not game.valid(again) then
            if not ok or not retried then return nil end
            return false
        end
    end
    if not ctxFinder then state.detectedPalworld11 = true end
    return true
end

function M.isPalworld11(context)
    return isPalworld11(context) == true
end

function M.setPalworld11(flag)
    if flag == nil then
        state.isPalworld11 = nil
        state.detectedPalworld11 = nil
    else
        state.isPalworld11 = (flag == true)
    end
end

local function activeBuildResultSchema(isV11Override, context)
    local v11
    if type(isV11Override) == "boolean" then
        v11 = isV11Override
    else
        v11 = isPalworld11(context)
    end
    if v11 == nil then return nil end
    return v11 and BUILD_RESULT_SCHEMA_11 or BUILD_RESULT_SCHEMA_10
end

function M.describeBuildResult(rawResult, isV11Override)
    local codeNum = tonumber(rawResult)
    local schema = activeBuildResultSchema(isV11Override)
    if not schema then
        return {rawResult=codeNum, code="receipt_unavailable", ok=false,
            zh="无法核实建造回执版本，请核验", en="Build result version unknown. Verify the order."}
    end
    local info = codeNum and schema.map[codeNum] or nil
    if info then
        return {
            rawResult = codeNum,
            code = info.code,
            zh = info.zh,
            en = info.en,
            ok = (codeNum == schema.successCode),
        }
    end
    return {
        rawResult = codeNum,
        code = "native_error_" .. tostring(rawResult),
        zh = "建造失败（原版错误码 " .. tostring(rawResult) .. "）",
        en = "Build failed (native code " .. tostring(rawResult) .. ")",
        ok = false,
    }
end

function M.getLastBuildResult()
    if not state.lastBuildResult then return nil end
    local r = state.lastBuildResult
    return {
        rawResult = r.rawResult,
        code = r.code,
        zh = r.zh,
        en = r.en,
        ok = r.ok,
        installLocation = r.installLocation,
        currentBuildingNum = r.currentBuildingNum,
        at = r.at,
        seq = r.seq,
    }
end

function M.clearPending()
    local p = state.pending
    if not p then return end
    -- No other request can be submitted while this one is pending. Start
    -- the guard on release so even a late manual review protects the next click.
    local recent = state.recentSites
    recent[#recent+1] = { x = p.x, y = p.y, z = p.z, untilAt = nowClock() + RECEIPT_SITE_TTL }
    state.pending = nil
end

local function onReceiveBuildResultHook(selfParam, resultParam, paramStruct)
    -- The native result contains no request ID. Never let an unrelated vanilla
    -- placement, a different player or a reply from an old world settle a build.
    local pending = state.pending
    if not pending or game.fullNameOf(unwrapParam(selfParam)) ~= pending.owner then return end
    local rawVal = tonumber(unwrapParam(resultParam))
    if not util.isFiniteNumber(rawVal) or rawVal % 1 ~= 0 then return end
    local paramVal = unwrapParam(paramStruct)
    local v11 = pending.v11
    if not v11 then
        -- A class may have become visible after the request. A failed
        -- resolver is not evidence for the old meaning of 62.
        v11 = isPalworld11(pending.probe)
        if v11 == nil then return end
        pending.v11 = v11
    end
    local schema = activeBuildResultSchema(v11)
    local installLoc = nil
    local buildingNum = nil
    if paramVal ~= nil then
        pcall(function()
            local loc = paramVal.InstallLocation
            if loc and util.isFiniteNumber(loc.X) and util.isFiniteNumber(loc.Y) and util.isFiniteNumber(loc.Z) then
                installLoc = { X = loc.X, Y = loc.Y, Z = loc.Z }
            end
            if util.isFiniteNumber(paramVal.CurrentBuildingNum) then
                buildingNum = math.floor(paramVal.CurrentBuildingNum)
            end
        end)
    end
    if not installLoc or math.abs(installLoc.X - pending.x) > 1
        or math.abs(installLoc.Y - pending.y) > 1 or math.abs(installLoc.Z - pending.z) > 1
        -- This enum also contains dismantle, paint and other non-build operations.
        or rawVal < 1 or not schema.map[rawVal]
        or rawVal == schema.pendingReservationCode then
        if type(state.log) == "function" then
            pcall(state.log, ("[Build] ReceiveBuildResult ignored: raw=%s loc=%s pending=(%.1f,%.1f,%.1f)"):format(
                tostring(rawVal),
                installLoc and ("(%.1f,%.1f,%.1f)"):format(installLoc.X, installLoc.Y, installLoc.Z) or "nil",
                pending.x or 0, pending.y or 0, pending.z or 0))
        end
        return
    end
    local desc = M.describeBuildResult(rawVal, v11)
    M.clearPending()
    -- Never retry a rejected order automatically. On a later explicit click
    -- avoid the rejected spot even when the obstructing actor is not in the
    -- camp's map-object list (e.g. player and roaming Pals).
    if desc.code == "overlap" or desc.code == "intersect" or desc.code == "not_grounded"
        or desc.code == "too_steep" or desc.code == "floating" then
        local sites = state.refusedSites
        if #sites >= 8 then table.remove(sites, 1) end
        sites[#sites+1] = { camp = pending.camp, buildId = pending.buildId, x = pending.x, y = pending.y,
            radius = 110, untilAt = nowClock() + 90 }
    end
    state.buildResultSeq = state.buildResultSeq + 1
    state.lastBuildResult = {
        rawResult = desc.rawResult,
        code = desc.code,
        zh = desc.zh,
        en = desc.en,
        ok = desc.ok,
        installLocation = installLoc,
        currentBuildingNum = buildingNum,
        at = nowClock(),
        seq = state.buildResultSeq,
    }
    if type(state.onBuildResult) == "function" then
        pcall(state.onBuildResult, M.getLastBuildResult())
    end
end

local function applyDeps(deps)
    if type(deps) ~= "table" then return end
    if deps.hookFn ~= nil then state.hookFn = deps.hookFn end
    if deps.staticFindObject ~= nil then
        state.staticFindObject = deps.staticFindObject
        state.detectedPalworld11 = nil
    end
    if deps.staticConstructObject ~= nil then state.staticConstructObject = deps.staticConstructObject end
    if deps.findFirstOf ~= nil then state.findFirstOf = deps.findFirstOf end
    if deps.findAllOf ~= nil then state.findAllOf = deps.findAllOf end
    if deps.makeFName ~= nil then state.makeFName = deps.makeFName end
    if deps.clock ~= nil then state.clock = deps.clock end
    if deps.timeFn ~= nil then state.timeFn = deps.timeFn end
    if deps.onBuildResult ~= nil then state.onBuildResult = deps.onBuildResult end
    if deps.log ~= nil then state.log = deps.log end
    if deps.isPalworld11 ~= nil then state.isPalworld11 = (deps.isPalworld11 == true) end
    if type(deps.env) == "table" then
        if deps.env.RegisterHook ~= nil then state.hookFn = deps.env.RegisterHook end
        if deps.env.StaticFindObject ~= nil then
            state.staticFindObject = deps.env.StaticFindObject
            state.detectedPalworld11 = nil
        end
        if deps.env.StaticConstructObject ~= nil then state.staticConstructObject = deps.env.StaticConstructObject end
        if deps.env.FindFirstOf ~= nil then state.findFirstOf = deps.env.FindFirstOf end
        if deps.env.FindAllOf ~= nil then state.findAllOf = deps.env.FindAllOf end
        if deps.env.FName ~= nil then state.makeFName = deps.env.FName end
        if deps.env.clock ~= nil then state.clock = deps.env.clock end
        if deps.env.time ~= nil then state.timeFn = deps.env.time end
    end
end

function M.installHooks(deps)
    applyDeps(deps)
    if state.hooksInstalled then
        return true, { alreadyInstalled = true, hooksActive = true }
    end
    local hookFn = state.hookFn or _G.RegisterHook
    if type(hookFn) ~= "function" then
        return false, { reason = "RegisterHook_unavailable", hooksActive = false }
    end
    local ok, err = pcall(hookFn, HOOK_PATH_BUILD_RESULT, onReceiveBuildResultHook)
    if ok and err ~= false then
        state.hooksInstalled = true
        return true, { hooksActive = true, path = HOOK_PATH_BUILD_RESULT }
    end
    if type(state.log) == "function" then
        pcall(state.log, "[Build] hook failed: " .. tostring(err))
    end
    return false, { hooksActive = false, error = tostring(err) }
end

function M.reset()
    M.clearPending()
    state.refusedSites = {}
    state.scriptCache = {}
    state.catalogCache = nil
    state.campModelsCache = nil
    state.lastBuildResult = nil
    state.buildResultSeq = 0
    state.detectedPalworld11 = nil
end

-- ---------------------------------------------------------------------------
-- Building Catalog (Vanilla + MOD, ZERO DataTable:ForEachRow)
-- ---------------------------------------------------------------------------

local function readCannotSpawnSet(mapManager)
    local excluded = {}
    if not game.valid(mapManager) then return excluded end
    pcall(function()
        local palBoxId = game.name(mapManager.BuildObjectId_PalStorage)
        if palBoxId then excluded[palBoxId] = true end
    end)
    pcall(function()
        local list = mapManager.CannotPlayerSpawnMapObjectIds
        local count = math.min(safeLen(list), MAX_SCAN_LIST)
        for i = 1, count do
            local elem = unwrapParam(list[i])
            local key = nil
            if type(elem) == "string" then
                key = game.name(elem)
            elseif elem ~= nil then
                local okK, k = pcall(function() return elem.Key end)
                key = (okK and k ~= nil) and game.name(k) or game.name(elem)
            end
            if key then excluded[key] = true end
        end
    end)
    return excluded
end

local function resolveTechnologyData(context)
    local tech = nil
    pcall(function()
        if game.valid(context.playerState) and context.playerState.GetTechnologyData then
            tech = context.playerState:GetTechnologyData()
        end
    end)
    if game.valid(tech) then return tech end
    pcall(function()
        local palUtil = findScript(context, "/Script/Pal.Default__PalUtility")
        if game.valid(palUtil) and palUtil.GetLocalTechnologyData then
            tech = palUtil:GetLocalTechnologyData(context.pc)
        end
    end)
    if game.valid(tech) then return tech end
    return nil
end

local function readLocalizedMapObjectName(context, uiUtil, mapObjectId, fallback)
    if mapObjectId and game.valid(uiUtil) and uiUtil.GetMapObjectName then
        local ok, text = pcall(function()
            local out = {}
            local ret = uiUtil:GetMapObjectName(context.pc, makeFName(mapObjectId), out)
            local raw = out.outName or out.OutName or ret
            if raw == nil then return nil end
            if type(raw) == "string" then return raw end
            return raw.ToString and raw:ToString() or nil
        end)
        if ok and type(text) == "string" then
            local clean = text:gsub("[\r\n\t]+", " "):match("^%s*(.-)%s*$")
            if clean and clean ~= "" and clean ~= "None" and clean ~= "NAME_None" and clean ~= mapObjectId then
                return clean
            end
        end
    end
    if mapObjectId and type(game.stationLabel) == "function" then
        local ok, label = pcall(game.stationLabel, context, mapObjectId)
        if ok and type(label) == "string" and label ~= "" and label ~= mapObjectId then
            return label
        end
    end
    return fallback
end

local function readSoftBlueprintPath(mapRow)
    if mapRow == nil then return nil end
    local ok, rawPath = pcall(function()
        local soft = mapRow.BlueprintClassSoft
        if soft == nil then return nil end
        if type(soft) == "string" then return soft end
        if type(soft) == "table" or type(soft) == "userdata" then
            local okPath, ap = pcall(function() return soft.AssetPathName end)
            if okPath and ap ~= nil then
                local s = game.name(ap) or (type(ap) == "string" and ap or nil)
                if s and s ~= "" then return s end
            end
            local okAssetPath, pkg = pcall(function()
                local ap = soft.AssetPath
                return ap and ap.PackageName
            end)
            if okAssetPath and pkg ~= nil then
                local s = game.name(pkg) or (type(pkg) == "string" and pkg or nil)
                if s and s ~= "" then return s end
            end
            local okObj, op = pcall(function() return soft.ObjectPath end)
            if okObj and op ~= nil then
                local s = game.name(op) or (type(op) == "string" and op or nil)
                if s and s ~= "" then return s end
            end
            local okStr, ts = pcall(function() return soft.ToString and soft:ToString() or tostring(soft) end)
            if okStr and type(ts) == "string" and ts:find("/", 1, true) then return ts end
        end
        return nil
    end)
    if ok and type(rawPath) == "string" and rawPath:find("/", 1, true) then
        local extracted = rawPath:match("(/[A-Za-z0-9_]+/[A-Za-z0-9_/%-%.]+)")
        return extracted or rawPath
    end
    return nil
end

local function isModAssetPath(path)
    if type(path) ~= "string" or path == "" then return false end
    if path:match("^/Game/Pal/") or path:match("^/Script/Pal") or path:match("^/Engine/") then
        return false
    end
    if path:match("^/Game/[Mm]ods/") or path:match("^/[Mm]ods/") then
        return true
    end
    local root = path:match("^/([A-Za-z0-9_]+)/")
    if root and root ~= "Game" and root ~= "Engine" and root ~= "Script" and root ~= "Pal" then
        return true
    end
    return false
end

local function detectIsModBuilding(buildId, mapObjectId, typeA, _sortId, mapRow, knownVanillaIds)
    if type(knownVanillaIds) == "table" then
        return not (knownVanillaIds[buildId] == true or (mapObjectId and knownVanillaIds[mapObjectId] == true))
    end
    local softPath = readSoftBlueprintPath(mapRow)
    if softPath then
        if isModAssetPath(softPath) then
            return true
        end
        if softPath:match("^/Game/Pal/") or softPath:match("^/Script/Pal") then
            return false
        end
    end
    if not util.isFiniteNumber(typeA) or typeA < 0 or typeA >= 13 then
        return true
    end
    for _, id in ipairs({ buildId, mapObjectId }) do
        if type(id) == "string" then
            if id:find("[:/%.]") then return true end
            if id:match("^[Mm][Oo][Dd]_") or id:match("^[Cc]ustom_") or id:match("^BP_[Mm]od") then
                return true
            end
        end
    end
    -- Do NOT use SortId >= 9000 as a MOD heuristic: vanilla buildings (e.g. Expedition / 帕鲁远征所)
    -- legitimately use high SortId values, and UE5 TSoftClassPtr paths may not stringify in UE4SS.
    if mapRow ~= nil then
        local okBp, isModBp = pcall(function()
            local bpName = mapRow.BlueprintClassName and game.name(mapRow.BlueprintClassName) or nil
            if bpName and (bpName:match("^[Mm][Oo][Dd]_") or bpName:find("/Game/Mods/", 1, true)) then
                return true
            end
            return false
        end)
        if okBp and isModBp then return true end
    end
    return false
end

local function evaluateUnlockStatus(technology, buildId)
    if not game.valid(technology) then
        return false, true
    end
    local fname = makeFName(buildId)
    local okU, isU = pcall(function()
        return technology.IsUnlockBuildObject and technology:IsUnlockBuildObject(fname) == true
    end)
    local okD, isD = pcall(function()
        return technology.IsDeniedBuildObject and technology:IsDeniedBuildObject(fname) == true
    end)
    if okU then
        return (isU == true) and not (okD and isD == true), false
    end
    return false, true
end

local function rawFindRow(access, id)
    local out = {}
    local row = access:BP_FindRow(makeFName(id), out)
    if not row or out.bResult == false then return nil end
    return row
end

function M.readBuildCatalog(context, options)
    if type(context) ~= "table" or not game.valid(context.pc) then
        return {}
    end
    options = type(options) == "table" and options or {}
    local now = nowEpoch()
    local cacheKey = tostring(context.world or "") .. ":" .. tostring(context.playerId or "")
    if not options.forceRefresh
        and state.catalogCache
        and state.catalogCache.key == cacheKey
        and (now - state.catalogCache.at) < CATALOG_TTL_SEC then
        local liveTech = resolveTechnologyData(context)
        if game.valid(liveTech) then
            for _, entry in ipairs(state.catalogCache.entries) do
                local unlocked, unlockUnknown = evaluateUnlockStatus(liveTech, entry.buildId)
                entry.unlocked = unlocked
                entry.unlockUnknown = unlockUnknown
            end
        end
        return state.catalogCache.entries
    end

    local masterUtil = findScript(context, "/Script/Pal.Default__PalMasterDataTablesUtility")
    if not game.valid(masterUtil) or not masterUtil.GetBuildObjectDataTableAccess then
        return {}
    end

    local okAccess, buildAccess = pcall(function()
        return masterUtil:GetBuildObjectDataTableAccess(context.pc)
    end)
    if not okAccess or not game.valid(buildAccess) or not buildAccess.GetRowNames or not buildAccess.BP_FindRow then
        return {}
    end

    local mapAccess = nil
    pcall(function()
        if masterUtil.GetMapObjectDataTableAccess then
            local ma = masterUtil:GetMapObjectDataTableAccess(context.pc)
            if game.valid(ma) and ma.BP_FindRow then mapAccess = ma end
        end
    end)

    local okNames, rowNames = pcall(function() return buildAccess:GetRowNames() end)
    if not okNames or not rowNames then return {} end

    local excluded = readCannotSpawnSet(context.mapManager)
    local technology = resolveTechnologyData(context)
    local uiUtil = findScript(context, "/Script/Pal.Default__PalUIUtility")
    local knownVanillaIds = options.knownVanillaIds

    local entries = {}
    local seenBuildIds = {}
    local rowCount = math.min(safeLen(rowNames), MAX_BUILD_ROWS)

    for i = 1, rowCount do
        pcall(function()
            local rawName = unwrapParam(rowNames[i])
            local buildId = game.name(rawName)
            if not buildId or seenBuildIds[buildId] or excluded[buildId] then return end

            local row = rawFindRow(buildAccess, buildId)
            if not row then return end

            local mapObjectId = game.name(row.MapObjectId) or buildId
            if excluded[mapObjectId] then return end

            local typeA = tonumber(row.TypeA)
            if typeA == 10 or typeA == 12 then
                -- Skip non-buildable UI tabs (Dismantle=10, Favorite=12)
                return
            end

            local mapRow = nil
            if mapAccess then
                local okMap, mr = pcall(rawFindRow, mapAccess, mapObjectId)
                if okMap and mr then
                    mapRow = mr
                    if mr.bInDevelop == true then return end
                end
            end

            local materials = {}
            for m = 1, 4 do
                local matId = game.name(row[MAT_ID_KEYS[m]])
                local matCnt = tonumber(row[MAT_CNT_KEYS[m]])
                if matId and util.isFiniteNumber(matCnt) and matCnt > 0 then
                    local units = math.floor(matCnt)
                    if units > 0 then
                        materials[matId] = (materials[matId] or 0) + units
                    end
                end
            end

            local unlocked, unlockUnknown = evaluateUnlockStatus(technology, buildId)

            local sortId = util.isFiniteNumber(tonumber(row.SortId)) and math.floor(tonumber(row.SortId)) or 0
            local typeB = util.isFiniteNumber(tonumber(row.TypeB)) and math.floor(tonumber(row.TypeB)) or 19
            local typeANum = util.isFiniteNumber(typeA) and math.floor(typeA) or 8
            local category = TYPE_A_CATEGORY[typeANum] or "infrastructure"
            local blueprintItemId = game.name(row.BlueprintItemID)
            local maxPerCamp = util.isFiniteNumber(tonumber(row.InstallMaxNumInBaseCamp))
                and math.max(0, math.floor(tonumber(row.InstallMaxNumInBaseCamp))) or 0
            local workAmount = util.isFiniteNumber(tonumber(row.RequiredBuildWorkAmount))
                and math.max(0, tonumber(row.RequiredBuildWorkAmount)) or 0
            local isMod = detectIsModBuilding(buildId, mapObjectId, typeANum, sortId, mapRow, knownVanillaIds)
            local label = readLocalizedMapObjectName(context, uiUtil, mapObjectId, buildId)

            seenBuildIds[buildId] = true
            entries[#entries + 1] = {
                buildId = buildId,
                mapObjectId = mapObjectId,
                label = label,
                typeA = typeANum,
                typeB = typeB,
                category = category,
                sortId = sortId,
                materials = materials,
                blueprintItemId = blueprintItemId,
                maxPerCamp = maxPerCamp,
                onlyOnBase = (row.bIsInstallOnlyOnBase == true),
                onlyInDoor = (row.bIsInstallOnlyInDoor == true),
                workAmount = workAmount,
                isMod = isMod,
                unlocked = unlocked,
                unlockUnknown = unlockUnknown,
            }
        end)
    end

    table.sort(entries, function(a, b)
        if a.sortId ~= b.sortId then return a.sortId < b.sortId end
        return a.buildId < b.buildId
    end)

    state.catalogCache = {
        key = cacheKey,
        at = now,
        entries = entries,
    }
    return entries
end

-- ---------------------------------------------------------------------------
-- Unfinished Construction Site Tracking
-- ---------------------------------------------------------------------------

local function resolveCampModel(context, campGuidOrId)
    if type(context) ~= "table" or not game.valid(context.baseManager) then return nil end
    -- In live UE4SS (userdata baseManager), only pass native FGuid userdata to TryGetModel;
    -- Lua table GUIDs {A,B,C,D} fall through to the guild.BaseCampIds native-FGuid scan below.
    if type(campGuidOrId) == "userdata" or (type(campGuidOrId) == "table" and type(context.baseManager) == "table") then
        local ok, model = pcall(function()
            local out = {}
            local found = context.baseManager:TryGetModel(campGuidOrId, out)
            local m = out.OutModel or out.outModel
            return (found and game.valid(m)) and m or nil
        end)
        if ok and model then return model end
    end
    -- Fallback: scan guild BaseCampIds matching hex campId (for string OR {A,B,C,D} table GUIDs)
    local campIdHex = type(campGuidOrId) == "string" and campGuidOrId or game.guid(campGuidOrId)
    if type(campIdHex) == "string" and campIdHex ~= "" then
        local ok, foundModel = pcall(function()
            local guild = game.valid(context.playerState) and context.playerState.GuildBelongTo
            if not game.valid(guild) then return nil end
            local baseIds = guild.BaseCampIds
            local count = math.min(safeLen(baseIds), MAX_SCAN_LIST)
            for i = 1, count do
                local raw = unwrapParam(baseIds[i])
                if game.guid(raw) == campIdHex then
                    local out = {}
                    local okTry = context.baseManager:TryGetModel(raw, out)
                    local m = out.OutModel or out.outModel
                    if okTry and game.valid(m) then return m end
                end
            end
            return nil
        end)
        if ok and foundModel then return foundModel end
    end
    return nil
end

local function normalizeCampTargets(context, camps, snapshot)
    local list = {}
    local seen = {}

    local function pushEntry(campId, campGuid, campModel)
        if not campId or seen[campId] then return end
        seen[campId] = true
        list[#list + 1] = {
            id = campId,
            guid = campGuid,
            model = campModel,
        }
    end

    if type(camps) == "table" then
        if #camps > 0 then
            for i = 1, #camps do
                local c = camps[i]
                if type(c) == "table" then
                    if c.id then
                        pushEntry(c.id, c.guid, c.model)
                    elseif game.valid(c) and c.GetId then
                        local ok, raw = pcall(function() return c:GetId() end)
                        local cid = ok and game.guid(raw) or nil
                        if cid then pushEntry(cid, game.copyGuid(raw), c) end
                    end
                elseif game.valid(c) and c.GetId then
                    local ok, raw = pcall(function() return c:GetId() end)
                    local cid = ok and game.guid(raw) or nil
                    if cid then pushEntry(cid, game.copyGuid(raw), c) end
                end
            end
        else
            for k, v in pairs(camps) do
                if type(v) == "table" then
                    if v.id then
                        pushEntry(v.id, v.guid, v.model)
                    elseif game.valid(v) and v.GetId then
                        local ok, raw = pcall(function() return v:GetId() end)
                        local cid = (ok and game.guid(raw)) or (type(k) == "string" and k or nil)
                        if cid then pushEntry(cid, ok and game.copyGuid(raw) or nil, v) end
                    elseif type(k) == "string" then
                        pushEntry(k, v.guid, v.model)
                    end
                elseif game.valid(v) and v.GetId then
                    local ok, raw = pcall(function() return v:GetId() end)
                    local cid = (ok and game.guid(raw)) or (type(k) == "string" and k or nil)
                    if cid then pushEntry(cid, ok and game.copyGuid(raw) or nil, v) end
                end
            end
        end
    elseif type(snapshot) == "table" and type(snapshot.camps) == "table" then
        for i = 1, #snapshot.camps do
            local c = snapshot.camps[i]
            if type(c) == "table" and c.id then
                pushEntry(c.id, c.guid, c.model)
            end
        end
    end

    if #list == 0 and type(context) == "table" and game.valid(context.playerState) then
        pcall(function()
            local guild = context.playerState.GuildBelongTo
            if not game.valid(guild) then return end
            local baseIds = guild.BaseCampIds
            local count = math.min(safeLen(baseIds), MAX_SCAN_LIST)
            for i = 1, count do
                local raw = unwrapParam(baseIds[i])
                local cid = game.guid(raw)
                if cid then pushEntry(cid, game.copyGuid(raw), nil) end
            end
        end)
    end

    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

local function hasFunc(obj, key)
    if obj == nil then return false end
    local ok, fn = pcall(function() return obj[key] end)
    if not ok then return false end
    return type(fn) == "function" or (type(fn) == "userdata" and game.valid(fn))
end

local function callFindAllOfSafe(className)
    local fn = state.findAllOf or _G.FindAllOf
    if type(fn) ~= "function" then return nil end
    local ok, list = pcall(fn, className)
    if ok and list ~= nil then return list end
    return nil
end

local function readWorkProgressDetails(work)
    local workId, workGuid = nil, nil
    local progress = 0
    local assignedWorkers = {}
    local assignedCount = 0
    local fixedWorkers = 0
    local maxWorkers = 0
    local workState = nil
    local assignableFixedType = nil

    if not game.valid(work) then
        return workId, workGuid, progress, assignedCount, assignedWorkers, maxWorkers, workState, assignableFixedType, fixedWorkers
    end

    pcall(function()
        local raw = (hasFunc(work, "GetId") and work:GetId())
            or (hasFunc(work, "GetWorkId") and work:GetWorkId())
            or work.ID
        local wid = game.guid(raw)
        if wid then
            workId = wid
            workGuid = game.copyGuid(raw)
        end
    end)

    pcall(function()
        if work.CurrentState ~= nil then
            workState = tonumber(work.CurrentState)
        end
    end)

    pcall(function()
        local ft = hasFunc(work, "GetAssignableFixedType") and work:GetAssignableFixedType() or nil
        if ft == nil and type(work) == "table" then ft = work.AssignableFixedType end
        if ft ~= nil then
            assignableFixedType = tonumber(ft)
        end
    end)

    pcall(function()
        if hasFunc(work, "GetProgressRate") then
            local rate = work:GetProgressRate()
            if util.isFiniteNumber(rate) then
                progress = math.max(0, math.min(1, rate))
            end
        end
    end)

    pcall(function()
        local locs = work.AssignLocations
        if locs then
            maxWorkers = math.min(safeLen(locs), MAX_SCAN_LIST)
        end
    end)

    pcall(function()
        local repArr = work.AssignRepInfoArray
        local items = repArr and repArr.Items
        if not items then return end
        local count = math.min(safeLen(items), 32)
        for i = 1, count do
            pcall(function()
                local elem = unwrapParam(items[i])
                local wa = elem and elem.WorkAssign
                if not game.valid(wa) then return end
                if hasFunc(wa, "IsAssigned") and wa:IsAssigned() ~= true then return end
                assignedCount = assignedCount + 1
                local isFixed = (hasFunc(wa, "IsFixed") and wa:IsFixed() == true)
                    or (wa.bFixed == true)
                    or (type(wa) == "table" and wa.bIsFixed == true)
                if isFixed then
                    fixedWorkers = fixedWorkers + 1
                end
                local idObj = (hasFunc(wa, "GetAssignedIndividualId") and wa:GetAssignedIndividualId())
                    or wa.AssignedIndividualId
                local palKey = idObj and game.guid(idObj.InstanceId) or nil
                if palKey then
                    assignedWorkers[#assignedWorkers + 1] = palKey
                end
            end)
        end
    end)

    return workId, workGuid, progress, assignedCount, assignedWorkers, maxWorkers, workState, assignableFixedType, fixedWorkers
end

function M.readBuildSites(context, camps, snapshot)
    local sites = {}
    if type(context) ~= "table" or not game.valid(context.mapManager) then
        if type(snapshot) == "table" then snapshot.buildSites = sites end
        return sites
    end

    local targets = normalizeCampTargets(context, camps, snapshot)
    local uiUtil = findScript(context, "/Script/Pal.Default__PalUIUtility")
    local seenSites = {}
    local targetById = {}
    for i = 1, #targets do
        targetById[targets[i].id] = targets[i]
    end

    local function appendBuildSite(target, campModel, instGuidRaw, instId, model, buildProc)
        if not instId or seenSites[instId] then return end
        local work = (hasFunc(buildProc, "GetWorkProgress") and buildProc:GetWorkProgress()) or buildProc.BuildWork
        local workId, workGuid, progress, assignedCount, assignedWorkers, maxWorkers, workState, assignableFixedType, fixedWorkers =
            readWorkProgressDetails(work)

        local buildId = game.name(model.BuildObjectId)
        local masterId = game.name(model.MapObjectMasterDataId) or buildId
        local label = readLocalizedMapObjectName(context, uiUtil, masterId, buildId or masterId or instId)

        seenSites[instId] = true
        sites[#sites + 1] = {
            id = instId,
            instanceGuid = game.copyGuid(instGuidRaw),
            camp = target.id,
            campGuid = target.guid or (game.valid(campModel) and hasFunc(campModel, "GetId") and game.copyGuid(campModel:GetId()) or nil),
            buildId = buildId,
            masterId = masterId,
            label = label,
            progress = progress,
            workId = workId,
            workGuid = workGuid,
            workState = workState,
            assignableFixedType = assignableFixedType,
            fixedWorkers = fixedWorkers,
            assignedCount = assignedCount,
            assignedWorkers = assignedWorkers,
            maxWorkers = maxWorkers,
        }
    end

    -- Primary live UE4SS path: enumerate UPalBuildProcess directly via FindAllOf.
    -- Avoids touching UPalBaseCampMapObjectCollection::MapObjectInstanceIdRepInfoArray (offset 0x70)
    -- which can crash UE4SS Experimental on live UObject FFastArraySerializer dereference.
    local processes = callFindAllOfSafe("PalBuildProcess")
    local procCount = processes and math.min(safeLen(processes), MAX_SCAN_LIST) or 0
    for i = 1, procCount do
        pcall(function()
            local buildProc = processes[i]
            if not game.valid(buildProc) then return end
            if type(buildProc) ~= "table" and type(game.fullNameOf) == "function" then
                local pName = game.fullNameOf(buildProc)
                if pName and pName:find("Default__", 1, true) then return end
            end
            local procState = tonumber(buildProc.State)
            if procState ~= nil then
                if procState ~= 0 then return end -- EPalBuildProcessState::Building == 0
            elseif not hasFunc(buildProc, "IsCompleted") or buildProc:IsCompleted() ~= false then
                return
            end
            if not hasFunc(buildProc, "GetOuter") then return end
            local model = buildProc:GetOuter()
            if not game.valid(model) then return end
            if type(model) ~= "table" and type(game.fullNameOf) == "function" then
                local mName = game.fullNameOf(model)
                if not mName or not mName:find("MapObjectModel", 1, true) or mName:find("Default__", 1, true) then
                    return
                end
            end
            local campId = game.guid(model.BaseCampIdBelongTo)
            local target = campId and targetById[campId] or nil
            if not target then return end
            local instGuidRaw = model.InstanceId
            local instId = game.guid(instGuidRaw)
            if not instId or seenSites[instId] then return end
            if hasFunc(context.mapManager, "FindModel") then
                local reg = context.mapManager:FindModel(instGuidRaw)
                if not game.valid(reg) then return end
            end
            appendBuildSite(target, target.model, instGuidRaw, instId, model, buildProc)
        end)
    end

    -- Offline/mock table fallback: only read MapObjectCollection on pure Lua table mocks (never live userdata).
    for i = 1, #targets do
        local target = targets[i]
        local campModel = (type(target.model) == "table" and game.valid(target.model))
            and target.model
            or (type(context.baseManager) == "table" and resolveCampModel(context, target.guid or target.id) or nil)
        if type(campModel) == "table" and game.valid(campModel) then
            pcall(function()
                local col = campModel.MapObjectCollection
                if not game.valid(col) then return end
                local repArr = col.MapObjectInstanceIdRepInfoArray
                local items = repArr and repArr.Items
                if not items then return end
                local count = math.min(safeLen(items), MAX_SCAN_LIST)
                for j = 1, count do
                    pcall(function()
                        local entry = unwrapParam(items[j])
                        local instGuidRaw = entry and entry.InstanceId
                        local instId = game.guid(instGuidRaw)
                        if not instId or seenSites[instId] then return end

                        local model = context.mapManager:FindModel(instGuidRaw)
                        if not game.valid(model) then return end

                        local buildProc = model.BuildProcess
                        if not game.valid(buildProc) then return end
                        if not hasFunc(buildProc, "IsCompleted") or buildProc:IsCompleted() ~= false then return end

                        appendBuildSite(target, campModel, instGuidRaw, instId, model, buildProc)
                    end)
                end
            end)
        end
    end

    table.sort(sites, function(a, b)
        if a.camp ~= b.camp then return tostring(a.camp) < tostring(b.camp) end
        return tostring(a.id) < tostring(b.id)
    end)

    if type(snapshot) == "table" then
        snapshot.buildSites = sites
    end
    return sites
end

-- ---------------------------------------------------------------------------
-- Material Check (Local vs Guild Shared Storage)
-- ---------------------------------------------------------------------------

-- Pal 1.1 Pal.hpp:26586. The adjacent InsideBaseCamp counter already
-- includes linked chests. Adding that value would count the same items twice.
local function carriedCount(context, id)
    if not context or not game.valid(context.pc) then return 0 end
    local utility = findScript(context, "/Script/Pal.Default__PalItemUtility")
    if not utility then return 0 end
    local ok, count = pcall(function()
        return utility:CountLocalPlayerInventoryItemNum64(context.pc, makeFName(id))
    end)
    if ok and util.isFiniteNumber(count) and count > 0 then return math.floor(count) end
    return 0
end

function M.checkMaterials(snapshot, campId, buildEntry, sharedStorageEnabled, context, freeStock)
    local details = {}
    local missingList = {}
    local materials = (type(buildEntry) == "table" and type(buildEntry.materials) == "table")
        and buildEntry.materials or {}

    local keys = util.sortedKeys(materials)
    for i = 1, #keys do
        local itemId = keys[i]
        local reqRaw = tonumber(materials[itemId])
        if util.isFiniteNumber(reqRaw) and reqRaw > 0 then
            local required = math.floor(reqRaw)
            local localStock = util.campStock(snapshot, campId, itemId)
            local guildStock = util.campStock(snapshot, "*", itemId)
            local carried = carriedCount(context, itemId)
            local localFree, guildFree = localStock, guildStock
            if freeStock then localFree, guildFree = freeStock(itemId) end
            local available = carried + ((sharedStorageEnabled == true) and guildFree or localFree)
            local shortage = math.max(0, required - available)
            details[itemId] = {
                required = required,
                localStock = localStock,
                guildStock = guildStock,
                carried = carried,
                toMove = math.max(0, required - carried - localFree),
                protected = math.max(0, (sharedStorageEnabled and guildStock or localStock) + carried - available),
                available = available,
                shortage = shortage,
            }
            if shortage > 0 then
                missingList[#missingList + 1] = {
                    itemId = itemId,
                    required = required,
                    available = available,
                    shortage = shortage,
                }
            end
        end
    end

    return #missingList == 0, details, missingList
end

-- ---------------------------------------------------------------------------
-- Grounded Placement Search
-- ---------------------------------------------------------------------------

local CAMP_MODELS_CACHE_TTL_SEC = 2.0

local function readCampModelsCached(targetCampId, live)
    local now = nowClock()
    local cached = state.campModelsCache
    if not live and state.findAllOf == nil and cached and cached.campId == targetCampId
        and (now - cached.at) < CAMP_MODELS_CACHE_TTL_SEC then
        return cached.models, cached.complete
    end
    local allModels = callFindAllOfSafe("PalMapObjectModel")
    local total = safeLen(allModels)
    local count = math.min(total, MAX_SCAN_LIST)
    local complete = total > 0 and total == count
    local out = {}
    for i = 1, count do
        local ok = pcall(function()
            local model = allModels[i]
            if not game.valid(model) then return end
            if game.guid(model.BaseCampIdBelongTo) ~= targetCampId then return end
            out[#out + 1] = model
        end)
        if not ok then complete = false end
    end
    if state.findAllOf == nil then
        state.campModelsCache = { campId = targetCampId, at = now, models = out, complete = complete }
    end
    return out, complete, total
end

-- 1.1 may create the model without delivering a success RPC. Compare IDs
-- only during this live request. Never infer a build from inventory loss or
-- from an existing building after reloading a journal.
local STATION_CLASS = "PalMapObjectCharacterTeamMissionModel"
local function captureModelIds(pending)
    -- Freeze the enumeration, not camp membership. Ownership and the
    -- FindModel registry can both arrive after the instance ID.
    local stations = pending.buildId == "Expedition"
    local list = stations and callFindAllOfSafe(STATION_CLASS) or nil
    local total = safeLen(list)
    if total == 0 or total > MAX_SCAN_LIST then
        stations = false
        list = callFindAllOfSafe("PalMapObjectModel")
        total = safeLen(list)
    end
    if total == 0 or total > MAX_SCAN_LIST then return nil, total end
    pending.stationScan = stations
    local ids = {}
    for i = 1, total do
        local obj = list[i]
        if not game.valid(obj) then return nil, total end
        if not stations or not obj.bDisposed then
            local id
            if stations then id = game.guid(obj:GetModelInstanceId())
            else id = game.guid(obj.InstanceId) end
            if not id then return nil, total end
            ids[id] = true
        end
    end
    return next(ids) and ids or nil, total
end

local function verificationModels(ctx, pending)
    if not pending.stationScan then return readCampModelsCached(pending.camp, true) end
    local stations = callFindAllOfSafe(STATION_CLASS)
    local count = safeLen(stations)
    if count == 0 or count > MAX_SCAN_LIST then return nil, false end
    local matches = {}
    for i = 1, count do
        local station = stations[i]
        if game.valid(station) and not station.bDisposed
            and game.guid(station:GetBaseCampIdBelongTo()) == pending.camp then
            local guid = station:GetModelInstanceId()
            local id = game.guid(guid)
            if not id then return nil, false end
            if not pending.before[id] then
                local model = ctx.mapManager:FindModel(guid)
                if not game.valid(model) or game.guid(model.InstanceId) ~= id then return nil, false end
                matches[#matches+1] = model
            end
        end
    end
    return matches, true
end

-- UPalMapObjectManager::FindModel and UPalMapObjectModel, 1.1 Pal.hpp
-- 28958, 29032–29053. Read only, without the unsafe replication array.
function M.verifyPending(context)
    local p = state.pending
    if not p or not p.before or not hasAuthority(context) or not game.valid(context.mapManager)
        or p.owner ~= game.fullNameOf(context.playerState) or not p.player or p.player ~= context.playerId
        or p.world ~= context.world or not p.guild or p.guild ~= context.guild then return false end
    local models, complete = verificationModels(context, p)
    if not complete then return false end
    local match, reason = nil, "no new model"
    for _, model in ipairs(models) do
        local id = game.guid(model.InstanceId)
        if id and not p.before[id] and game.name(model.BuildObjectId) == p.buildId then
            local reg = context.mapManager:FindModel(model.InstanceId)
            if not game.valid(reg) or game.guid(reg.InstanceId) ~= id or game.guid(reg.BaseCampIdBelongTo) ~= p.camp
                or game.name(reg.BuildObjectId) ~= p.buildId or game.guid(reg.GroupIdBelongTo) ~= p.guild
                or game.guid(reg.BuildPlayerUId) ~= p.player then
                reason = "owner or registry mismatch"
            else
                local loc = reg.InitialTransformCache.Translation
                if loc and util.isFiniteNumber(loc.X) and util.isFiniteNumber(loc.Y) and util.isFiniteNumber(loc.Z)
                    and math.abs(loc.X-p.x) <= 1 and math.abs(loc.Y-p.y) <= 1 and math.abs(loc.Z-p.z) <= 1 then
                    if match then return false end
                    match = id
                else
                    reason = "location mismatch"
                end
            end
        elseif id and not p.before[id] then
            reason = "different building type"
        end
    end
    if not match then
        if reason ~= p.lastReason and state.log then
            p.lastReason = reason
            pcall(state.log, "Build verification: " .. reason .. " buildId=" .. p.buildId)
        end
        return false
    end
    if state.pending ~= p then return false end
    M.clearPending()
    if state.onBuildResult then
        state.onBuildResult({ok=true, code="new_model_verified", zh="已确认新建工地或建筑",
            en="New construction verified."})
    end
    return true
end

local function collectCampObstacles(context, campModel)
    local obstacles = {}
    if not game.valid(campModel) or not game.valid(context.mapManager) then
        return obstacles
    end
    local function pushModelObstacle(model)
        if not game.valid(model) then return end
        local tf = model.InitialTransformCache
        local loc = tf and (tf.Translation or tf.Location)
        if not loc or not util.isFiniteNumber(loc.X) or not util.isFiniteNumber(loc.Y) then
            return
        end
        local radius = DEFAULT_OBJECT_RADIUS
        pcall(function()
            local box = model.MeshBoxBounds
            if box and box.Min and box.Max then
                local dx = math.abs((box.Max.X or 0) - (box.Min.X or 0)) * 0.5
                local dy = math.abs((box.Max.Y or 0) - (box.Min.Y or 0)) * 0.5
                local r = math.sqrt(dx * dx + dy * dy)
                if util.isFiniteNumber(r) and r > 10 then
                    radius = math.max(80, math.min(600, r))
                end
            end
        end)
        obstacles[#obstacles + 1] = {
            x = loc.X,
            y = loc.Y,
            z = util.isFiniteNumber(loc.Z) and loc.Z or 0,
            radius = radius,
        }
    end

    if type(campModel) == "table" then
        pcall(function()
            local col = campModel.MapObjectCollection
            if not game.valid(col) then return end
            local repArr = col.MapObjectInstanceIdRepInfoArray
            local items = repArr and repArr.Items
            if not items then return end
            local count = math.min(safeLen(items), MAX_SCAN_LIST)
            for i = 1, count do
                pcall(function()
                    local entry = unwrapParam(items[i])
                    local instGuidRaw = entry and entry.InstanceId
                    if not instGuidRaw then return end
                    pushModelObstacle(context.mapManager:FindModel(instGuidRaw))
                end)
            end
        end)
        return obstacles
    end

    local targetCampId = nil
    pcall(function()
        if hasFunc(campModel, "GetId") then targetCampId = game.guid(campModel:GetId()) end
    end)
    if not targetCampId then return obstacles end
    local campModels = readCampModelsCached(targetCampId)
    for i = 1, #campModels do
        pcall(pushModelObstacle, campModels[i])
    end
    return obstacles
end

local function extractHitInfo(hitRes)
    if hitRes == nil then return nil end
    local h = hitRes
    if type(hitRes) == "table" then
        h = hitRes.HitResult or hitRes.OutHit or hitRes
    end
    local ok, px, py, pz, nx, ny, nz, blocking = pcall(function()
        local pt = h.ImpactPoint or h.Location
        local nrm = h.ImpactNormal or h.Normal
        local blk = h.bBlockingHit
        if not pt then return nil end
        return pt.X, pt.Y, pt.Z,
            nrm and nrm.X or 0, nrm and nrm.Y or 0, nrm and nrm.Z or 1,
            blk
    end)
    if not ok or not util.isFiniteNumber(px) or not util.isFiniteNumber(py) or not util.isFiniteNumber(pz) then
        return nil
    end
    if blocking == false or blocking == 0 then
        return nil
    end
    return {
        x = px,
        y = py,
        z = pz,
        nx = util.isFiniteNumber(nx) and nx or 0,
        ny = util.isFiniteNumber(ny) and ny or 0,
        nz = util.isFiniteNumber(nz) and nz or 1,
    }
end

local function verticalGroundTrace(context, x, y, baseZ, options)
    local startVec = { X = x, Y = y, Z = baseZ + TRACE_UP_OFFSET }
    local endVec = { X = x, Y = y, Z = baseZ - TRACE_DOWN_OFFSET }

    if type(options) == "table" and type(options.traceFn) == "function" then
        local ok, hit, info = pcall(options.traceFn, startVec, endVec)
        if not ok or not hit then return nil end
        return extractHitInfo(info)
    end

    local zeroColor = { R = 0.0, G = 0.0, B = 0.0, A = 0.0 }

    -- Primary: UPalPhysicsUtility::LineTraceSingleByPalTraceType (Pal.hpp:31635, vsGroundRayCast = 3)
    local physUtil = findScript(context, "/Script/Pal.Default__PalPhysicsUtility")
    if game.valid(physUtil) and physUtil.LineTraceSingleByPalTraceType then
        local outHit = {}
        local ok, hit = pcall(function()
            return physUtil:LineTraceSingleByPalTraceType(
                context.pc,
                startVec,
                endVec,
                3,      -- EPalTraceTypeQuery::vsGroundRayCast (Pal_enums.hpp:5069)
                false,  -- bTraceComplex
                false,  -- bReturnPhysicalMaterial
                false,  -- bReturnTraceIndex
                outHit, -- FHitResult& HitResult
                0,      -- EDrawDebugTrace::None
                zeroColor,
                zeroColor,
                0.0
            )
        end)
        if ok then
            if hit == true then
                return extractHitInfo(outHit)
            end
            return nil
        end
    end

    -- Fallback: UKismetSystemLibrary::LineTraceSingle (Engine.hpp:14891)
    local kismet = findScript(context, "/Script/Engine.Default__KismetSystemLibrary")
    if game.valid(kismet) and kismet.LineTraceSingle then
        local outHit = {}
        local ok, hit = pcall(function()
            return kismet:LineTraceSingle(
                context.pc,
                startVec,
                endVec,
                0,      -- TraceTypeQuery1 (Visibility)
                false,  -- bTraceComplex
                {},     -- ActorsToIgnore
                0,      -- EDrawDebugTrace::None
                outHit, -- FHitResult& OutHit
                true,   -- bIgnoreSelf
                zeroColor,
                zeroColor,
                0.0
            )
        end)
        if ok and hit == true then
            return extractHitInfo(outHit)
        end
    end

    return nil
end

local function isClearOfObstacles(x, y, candidateRadius, obstacles)
    for i = 1, #obstacles do
        local ob = obstacles[i]
        local dx = x - ob.x
        local dy = y - ob.y
        local minDist = ob.radius + candidateRadius
        if (dx * dx + dy * dy) < (minDist * minDist) then
            return false
        end
    end
    return true
end

local function wasRecentlySubmitted(hit)
    -- Each receipt accepts a +/-1 cm tolerance on each axis. Do not let
    -- those windows overlap across orders, even for different build IDs.
    for _, p in ipairs(state.recentSites) do
        if math.abs(p.x-hit.x) <= 2 and math.abs(p.y-hit.y) <= 2 and math.abs(p.z-hit.z) <= 2 then
            return true
        end
    end
    return false
end

function M.findBuildTransform(context, campModel, buildEntry, options)
    if type(context) ~= "table" or not game.valid(context.pc) or not game.valid(campModel) then
        return nil, "invalid_context"
    end
    options = type(options) == "table" and options or {}

    local campId = nil
    local campCenter = nil
    local campRange = 1500
    pcall(function()
        campId = game.guid(campModel:GetId())
        local tf = (campModel.GetTransform and campModel:GetTransform()) or campModel.Transform
        local loc = tf and (tf.Translation or tf.Location)
        if loc and util.isFiniteNumber(loc.X) and util.isFiniteNumber(loc.Y) and util.isFiniteNumber(loc.Z) then
            campCenter = { X = loc.X, Y = loc.Y, Z = loc.Z }
        end
        if campModel.GetRange then
            local r = campModel:GetRange()
            if util.isFiniteNumber(r) and r > 0 then campRange = r end
        elseif util.isFiniteNumber(campModel.AreaRange) and campModel.AreaRange > 0 then
            campRange = campModel.AreaRange
        end
    end)

    if not campCenter then
        return nil, "camp_transform_unavailable"
    end

    -- A 2.6 m workbench offset puts the Expedition entrance on top of
    -- the player. Reserve a wider approach for the large expedition cave.
    local buildId = buildEntry and buildEntry.buildId
    local large = buildId == "Expedition"
    local candidateRadius = util.isFiniteNumber(options.minClearance) and options.minClearance
        or (large and 1450 or DEFAULT_CANDIDATE_RADIUS)
    local usableRadius = campRange - math.max(250, candidateRadius)
    if usableRadius < 0 then return nil, "no_open_space" end
    local usableRadiusSq = usableRadius * usableRadius
    local obstacles = collectCampObstacles(context, campModel)
    local now = nowClock()
    for i = #state.recentSites, 1, -1 do
        if state.recentSites[i].untilAt <= now then table.remove(state.recentSites, i) end
    end
    for _, refused in ipairs(state.refusedSites) do
        if refused.camp == campId and refused.buildId == buildId and refused.untilAt > now then
            obstacles[#obstacles+1] = refused
        end
    end

    local candidates = {}
    local yaw = 0.0
    local baseZ = campCenter.Z

    local function pushCandidate(x, y, z)
        if #candidates >= MAX_TRACE_CANDIDATES then return end
        local dx = x - campCenter.X
        local dy = y - campCenter.Y
        if (dx * dx + dy * dy) <= usableRadiusSq then
            candidates[#candidates + 1] = { x = x, y = y, z = z }
        end
    end

    -- If player is currently inside the target camp, prioritize points ahead of the player.
    local usedPlayerAnchor = false
    if campId and context.currentCamp == campId and game.valid(context.pawn) then
        pcall(function()
            local pawnLoc = context.pawn:K2_GetActorLocation()
            if not pawnLoc or not util.isFiniteNumber(pawnLoc.X) or not util.isFiniteNumber(pawnLoc.Y) then
                return
            end
            local fwd = { X = 1.0, Y = 0.0, Z = 0.0 }
            if context.pawn.GetActorForwardVector then
                local f = context.pawn:GetActorForwardVector()
                if f and util.isFiniteNumber(f.X) and util.isFiniteNumber(f.Y) then
                    local len = math.sqrt(f.X * f.X + f.Y * f.Y)
                    if len > 0.001 then
                        fwd.X = f.X / len
                        fwd.Y = f.Y / len
                    end
                end
            end
            yaw = math.atan(fwd.Y, fwd.X) + math.pi
            local pz = util.isFiniteNumber(pawnLoc.Z) and pawnLoc.Z or campCenter.Z
            baseZ = pz
            usedPlayerAnchor = true

            obstacles[#obstacles+1] = { x = pawnLoc.X, y = pawnLoc.Y, radius = 38 }
            local offsets = large and { 2150, 1800, 2800, 3900 } or { 260, 360, 460, 220, 520 }
            for i = 1, #offsets do
                local d = offsets[i]
                pushCandidate(pawnLoc.X + fwd.X * d, pawnLoc.Y + fwd.Y * d, pz)
            end
            -- Lateral fan around player forward direction
            local sideX, sideY = -fwd.Y, fwd.X
            for _, d in ipairs(large and { 1850, 2600 } or { 300, 440 }) do
                for _, s in ipairs(large and { -1800, 1800, -3200, 3200 } or { -220, 220, -400, 400 }) do
                    pushCandidate(pawnLoc.X + fwd.X * d + sideX * s, pawnLoc.Y + fwd.Y * d + sideY * s, pz)
                end
            end
        end)
    end

    -- Fill remaining candidates with concentric spiral rings around camp center.
    local ringRadii = large and { usableRadius * 0.6, usableRadius * 0.86, usableRadius * 0.4 }
        or { 260, 480, 720, 960, 1200 }
    local ringSteps = { 6, 8, 10, 12, 12 }
    for rIdx = 1, #ringRadii do
        local r = ringRadii[rIdx]
        if r <= usableRadius then
            local steps = ringSteps[rIdx]
            for s = 0, steps - 1 do
                if #candidates >= MAX_TRACE_CANDIDATES then break end
                local angle = (2 * math.pi * s) / steps + (rIdx * 0.35)
                pushCandidate(
                    campCenter.X + math.cos(angle) * r,
                    campCenter.Y + math.sin(angle) * r,
                    usedPlayerAnchor and baseZ or campCenter.Z
                )
            end
        end
    end

    if #candidates == 0 then
        pushCandidate(campCenter.X, campCenter.Y, campCenter.Z)
    end

    local anyHit = false
    for i = 1, #candidates do
        local c = candidates[i]
        local hit = verticalGroundTrace(context, c.x, c.y, c.z, options)
        if hit then
            anyHit = true
            if hit.nz >= MIN_SURFACE_NORMAL_Z and not wasRecentlySubmitted(hit)
                and isClearOfObstacles(hit.x, hit.y, candidateRadius, obstacles) then
                local halfYaw = yaw * 0.5
                return {
                    Location = { X = hit.x, Y = hit.y, Z = hit.z },
                    Rotation = { X = 0.0, Y = 0.0, Z = math.sin(halfYaw), W = math.cos(halfYaw) },
                }, nil
            end
        end
    end

    if not anyHit then
        return nil, "terrain_unloaded"
    end
    return nil, "no_open_space"
end

-- ---------------------------------------------------------------------------
-- Build Order Submission, Cancellation & Manual Placement Handoff
-- ---------------------------------------------------------------------------

local function countCampStructuresByBuildId(context, campModel, buildId, mapObjectId)
    local count = 0
    if not game.valid(campModel) or not game.valid(context.mapManager) then return 0 end
    if type(campModel) == "table" then
        pcall(function()
            local col = campModel.MapObjectCollection
            if not game.valid(col) then return end
            local repArr = col.MapObjectInstanceIdRepInfoArray
            local items = repArr and repArr.Items
            if not items then return end
            local n = math.min(safeLen(items), MAX_SCAN_LIST)
            for i = 1, n do
                pcall(function()
                    local entry = unwrapParam(items[i])
                    local instGuid = entry and entry.InstanceId
                    if not instGuid then return end
                    local model = context.mapManager:FindModel(instGuid)
                    if not game.valid(model) then return end
                    local mBuildId = game.name(model.BuildObjectId)
                    local mMasterId = game.name(model.MapObjectMasterDataId)
                    if (buildId and mBuildId == buildId) or (mapObjectId and mMasterId == mapObjectId) then
                        count = count + 1
                    end
                end)
            end
        end)
        return count
    end
    local targetCampId = nil
    pcall(function()
        if hasFunc(campModel, "GetId") then targetCampId = game.guid(campModel:GetId()) end
    end)
    if not targetCampId then return 0 end
    local campModels = readCampModelsCached(targetCampId)
    for i = 1, #campModels do
        pcall(function()
            local model = campModels[i]
            if not game.valid(model) then return end
            local mBuildId = game.name(model.BuildObjectId)
            local mMasterId = game.name(model.MapObjectMasterDataId)
            if (buildId and mBuildId == buildId) or (mapObjectId and mMasterId == mapObjectId) then
                count = count + 1
            end
        end)
    end
    return count
end

local function hasBlueprintItem(context, snapshot, campId, blueprintItemId, sharedStorageEnabled, options)
    if not blueprintItemId or blueprintItemId == "" then return true end
    if type(options) == "table" and options.hasBlueprint == true then return true end

    local inPlayerInv = false
    pcall(function()
        local inv = nil
        if game.valid(context.playerState) and context.playerState.GetInventoryData then
            inv = context.playerState:GetInventoryData()
        end
        if not game.valid(inv) then
            local palUtil = findScript(context, "/Script/Pal.Default__PalUtility")
            if game.valid(palUtil) and palUtil.GetLocalInventoryData then
                inv = palUtil:GetLocalInventoryData(context.pc)
            end
        end
        if game.valid(inv) then
            if inv.IsExistItem then
                inPlayerInv = (inv:IsExistItem(makeFName(blueprintItemId)) == true)
            elseif inv.CountItemNum then
                inPlayerInv = (tonumber(inv:CountItemNum(makeFName(blueprintItemId))) or 0) > 0
            end
        end
    end)
    if inPlayerInv then return true end

    local stockCount = util.campStock(snapshot, sharedStorageEnabled and "*" or campId, blueprintItemId)
    return stockCount > 0
end

local function resolveNetworkTransmitter(context)
    local palUtil = findScript(context, "/Script/Pal.Default__PalUtility")
    if not game.valid(palUtil) or not palUtil.GetNetworkTransmitter then return nil end
    local ok, tx = pcall(function() return palUtil:GetNetworkTransmitter(context.pc) end)
    if ok and game.valid(tx) then return tx end
    return nil
end

function M.requestBuild(context, snapshot, campId, buildEntry, beforeRequest, options)
    options = type(options) == "table" and options or {}

    if not hasAuthority(context) then
        return false, "authority", "仅限单人或房主权威端执行建造", nil
    end
    if state.pending then return false, "pending_build", "上一笔建造仍待核验，请勿重复提交" end
    if type(snapshot) ~= "table" or snapshot.incomplete or snapshot.blocked then
        return false, "snapshot_incomplete", "库存未核实，已暂停建造"
    end
    if type(buildEntry) ~= "table" or type(buildEntry.buildId) ~= "string" or buildEntry.buildId == "" then
        return false, "invalid_entry", "建筑条目无效", nil
    end
    if buildEntry.unlocked ~= true then
        return false, "locked", "该建筑科技尚未解锁或状态未确认", nil
    end
    if type(campId) ~= "string" or campId == "" then
        return false, "camp_unavailable", "未指定目标据点", nil
    end

    local campObj = util.findCamp(snapshot, campId)
    local campModel = resolveCampModel(context, (campObj and campObj.guid) or campId)
    if not game.valid(campModel) then
        return false, "camp_unavailable", "目标据点不可用或未加载", nil
    end

    local campValid = false
    pcall(function()
        local avail = campModel.IsAvailable and campModel:IsAvailable() == true
        local groupId = campModel.GetGroupIdBelongTo and game.guid(campModel:GetGroupIdBelongTo())
        campValid = avail and groupId ~= nil and groupId == context.guild
    end)
    if not campValid then
        return false, "camp_unavailable", "目标据点状态不可用或不属于当前公会", nil
    end

    if util.isFiniteNumber(buildEntry.maxPerCamp) and buildEntry.maxPerCamp > 0 then
        local existingCount = countCampStructuresByBuildId(context, campModel, buildEntry.buildId, buildEntry.mapObjectId)
        if existingCount >= buildEntry.maxPerCamp then
            return false, "exceed_max_in_camp",
                ("已达到该建筑单据点上限（%d/%d）"):format(existingCount, buildEntry.maxPerCamp),
                { existing = existingCount, maxPerCamp = buildEntry.maxPerCamp }
        end
    end

    local sharedEnabled = (options.sharedStorageEnabled == true)
    if buildEntry.blueprintItemId and buildEntry.blueprintItemId ~= "" then
        if not hasBlueprintItem(context, snapshot, campId, buildEntry.blueprintItemId, sharedEnabled, options) then
            return false, "no_blueprint", "缺少所需设计图：" .. tostring(buildEntry.blueprintItemId),
                { blueprintItemId = buildEntry.blueprintItemId }
        end
    end

    local matOk, matDetails, missingList = M.checkMaterials(snapshot, campId, buildEntry, sharedEnabled,
        context, options.freeStock)
    if not matOk then
        for _, miss in ipairs(missingList) do
            if matDetails[miss.itemId].protected > 0 then
                return false, "stock_held", "部分材料已预留或待核验", { missing = missingList, details = matDetails }
            end
        end
        return false, "not_enough_materials", "建造材料不足",
            { missing = missingList, details = matDetails }
    end

    local transform, tfErr = M.findBuildTransform(context, campModel, buildEntry, options)
    if not transform then
        local reason = tfErr or "no_open_space"
        local msg = (reason == "terrain_unloaded")
            and "目标据点地形尚未加载，请先前往该据点再建造"
            or "目标据点附近未找到足够平整的空地"
        return false, reason, msg, nil
    end

    local transmitter = resolveNetworkTransmitter(context)
    local playerNet = nil
    if game.valid(transmitter) and transmitter.GetPlayer then
        pcall(function() playerNet = transmitter:GetPlayer() end)
    end
    if not game.valid(playerNet) or not playerNet.RequestBuild_ToServer then
        return false, "network_unavailable", "建造网络接口尚未就绪", nil
    end

    local owner = game.fullNameOf(context.playerState)
    if not state.hooksInstalled or not owner then
        return false, "receipt_unavailable", "无法核验建造回执，请使用手动放置"
    end
    if type(beforeRequest) ~= "function" then
        return false, "journal_unavailable", "建造账本不可用，已中止建造"
    end
    local v11 = isPalworld11(context)
    if v11 == nil then
        return false, "receipt_unavailable", "无法核实建造回执版本，请使用手动放置"
    end
    -- Wait until authority, unlocks, site, transport and receipt hooks are
    -- confirmed. A rejected placement must not initiate a stock transfer.
    if options.prepareMaterials then
        local ready, code, why = options.prepareMaterials(matDetails)
        if not ready then return false, code, why end
    end
    local loc = transform.Location
    local pending = { owner = owner, x = loc.X, y = loc.Y, z = loc.Z, v11 = v11,
        camp = campId, buildId = buildEntry.buildId }
    if not v11 and type(context.staticFindObject) == "function" then
        pending.probe = {staticFindObject = context.staticFindObject}
    end
    if v11 then
        pending.world, pending.guild, pending.player = context.world, context.guild, context.playerId
        local okIds, ids, count = pcall(captureModelIds, pending)
        if okIds and ids then
            pending.before = ids
        elseif state.log then
            pcall(state.log, "Build verification requires receipt: model scan incomplete, count=" .. tostring(count))
        end
    end
    local okPre, preRes, preErr = pcall(beforeRequest, transform)
    if not okPre then
        return false, "before_request_error", "落盘审计记录失败，已中止建造：" .. tostring(preRes), nil
    end
    if preRes ~= true then
        return false, "before_request_rejected", tostring(preErr or "前置校验拒绝建造"), nil
    end

    state.pending = pending
    local seqBefore = state.buildResultSeq
    local okRpc, rpcErr = pcall(function()
        -- HARD INVARIANT: 100% resource conservation — NEVER set bNotConsumeMaterials = true.
        local debugParam = { bNotConsumeMaterials = false }
        playerNet:RequestBuild_ToServer(
            makeFName(buildEntry.buildId),
            transform.Location,
            transform.Rotation,
            {},
            debugParam
        )
    end)
    if state.buildResultSeq > seqBefore and state.lastBuildResult then
        local res = M.getLastBuildResult()
        if res.ok then
            return true, res.code, res.zh, { transform = transform, nativeResult = res }
        end
        return false, res.code, res.zh, { transform = transform, nativeResult = res }
    end
    if not okRpc then
        return false, "rpc_error", "建造结果未知，请核验：" .. tostring(rpcErr), { transform = transform }
    end

    return true, "submitted", "建造请求已提交，等待服务端确认", { transform = transform }
end

function M.cancelBuild(context, instanceId, instanceGuid)
    if not hasAuthority(context) then
        return false, "authority", "仅限单人或房主权威端取消建造"
    end
    -- A cached instance GUID alone is not proof that this is still our site.
    if type(instanceId) ~= "string" or instanceId == "" or (instanceGuid and game.guid(instanceGuid) ~= instanceId) then
        return false, "invalid_instance", "目标施工建筑已变化"
    end
    local guid
    for _, site in ipairs(M.readBuildSites(context, nil, nil)) do
        if site.id == instanceId and game.guid(site.instanceGuid) == instanceId then
            local camp = resolveCampModel(context, site.campGuid or site.camp)
            local ok, owned = pcall(function()
                return game.valid(camp) and context.guild ~= nil and camp:IsAvailable() == true
                    and game.guid(camp:GetGroupIdBelongTo()) == context.guild
            end)
            if ok and owned then guid = site.instanceGuid end
            break
        end
    end
    if not guid or not game.guid(guid) then
        return false, "invalid_instance", "未找到目标施工建筑实例 GUID"
    end

    local transmitter = resolveNetworkTransmitter(context)
    local mapNet = nil
    if game.valid(transmitter) and transmitter.GetMapObject then
        pcall(function() mapNet = transmitter:GetMapObject() end)
    end
    if not game.valid(mapNet) or not mapNet.RequestBuildCancel_ToServer then
        return false, "network_unavailable", "取消建造网络接口尚未就绪"
    end

    local ok, err = pcall(function()
        mapNet:RequestBuildCancel_ToServer(guid)
    end)
    if not ok then
        return false, "rpc_error", "取消建造失败：" .. tostring(err)
    end
    return true, "canceled", "已提交取消建造请求"
end

function M.startManualPlacement(context, buildId)
    if type(context) ~= "table" or not game.valid(context.pc) then
        return false, "invalid_context", "玩家控制器未就绪"
    end
    if type(buildId) ~= "string" or buildId == "" then
        return false, "invalid_build_id", "建筑 ID 无效"
    end

    local uiModel = nil
    local findFirst = (type(context.findFirstOf) == "function" and context.findFirstOf)
        or state.findFirstOf or _G.FindFirstOf
    if type(findFirst) == "function" then
        local ok, obj = pcall(findFirst, "PalUIBuildModel")
        if ok and game.valid(obj) then uiModel = obj end
    end

    if not game.valid(uiModel) then
        local findAll = (type(context.findAllOf) == "function" and context.findAllOf)
            or state.findAllOf or _G.FindAllOf
        if type(findAll) == "function" then
            local ok, list = pcall(findAll, "PalUIBuildModel")
            if ok and list then
                for i = 1, math.min(safeLen(list), 64) do
                    if game.valid(list[i]) then
                        uiModel = list[i]
                        break
                    end
                end
            end
        end
    end

    if not game.valid(uiModel) then
        local cls = findScript(context, "/Script/Pal.PalUIBuildModel")
        local construct = (context.staticConstructObject ~= nil and context.staticConstructObject)
            or state.staticConstructObject or _G.StaticConstructObject
        if game.valid(cls) and construct ~= nil then
            local ok, created = pcall(construct, cls, context.pc)
            if ok and game.valid(created) then uiModel = created end
        end
    end

    if not game.valid(uiModel) or not uiModel.StartBuildObject then
        return false, "ui_model_unavailable", "建造放置模型未就绪"
    end

    local ok, err = pcall(function()
        uiModel:StartBuildObject(makeFName(buildId))
    end)
    if not ok then
        return false, "start_failed", "启动手动放置失败：" .. tostring(err)
    end
    return true, "started", "已进入原版建造放置模式"
end

return M
