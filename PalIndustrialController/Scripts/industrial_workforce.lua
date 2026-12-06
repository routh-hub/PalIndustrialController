local M = {}

-- Verified against CXXHeaderDump/Pal_enums.hpp (EPalWorkSuitability)
M.suitabilityNames = {
    [1] = "生火",
    [2] = "浇水",
    [3] = "播种",
    [4] = "发电",
    [5] = "手工作业",
    [6] = "采集",
    [7] = "伐木",
    [8] = "采矿",
    [9] = "采油",
    [10] = "制药",
    [11] = "冷却",
    [12] = "搬运",
    [13] = "牧场",
}

-- Verified against CXXHeaderDump/Pal_enums.hpp (EPalBaseCampWorkerSickType)
M.sickNames = {
    [0] = "健康",
    [1] = "感冒",
    [2] = "扭伤",
    [3] = "暴食",
    [4] = "胃溃疡",
    [5] = "骨折",
    [6] = "虚弱",
    [7] = "抑郁",
    [8] = "不安",
}

-- Verified vanilla Palworld base-suitability baseline (pure Lua read-only catalog).
-- Capture regions & exact spawn odds are intentionally NOT fabricated here.
local baselineSpecies = {
    { id = "FoxMage", name = "焰巫狐", tier = 1, nocturnal = false, food = 3, size = "small", suits = { [1] = 2, [5] = 3, [12] = 2 }, note = "早中期手工与生火兼顾，请对照图鉴分布获取" },
    { id = "FireKirin", name = "火麒麟", tier = 2, nocturnal = false, food = 7, size = "large", suits = { [1] = 2, [7] = 1 }, note = "中期生火候补，请对照图鉴分布获取" },
    { id = "FlameBambi", name = "燎火鹿", tier = 1, nocturnal = false, food = 3, size = "small", suits = { [1] = 1 }, note = "前期低成本生火，请对照图鉴分布获取" },
    { id = "Umihebi_Fire", name = "腾炎龙", tier = 3, nocturnal = false, food = 7, size = "large", suits = { [1] = 4 }, note = "高阶纯生火专精，体积较大注意熔炉通道" },
    { id = "Anubis", name = "阿努比斯", tier = 2, nocturnal = false, food = 6, size = "small", suits = { [5] = 4, [8] = 3, [12] = 2 }, note = "高阶手工作业核心，兼顾采矿与搬运" },
    { id = "Monkey", name = "新叶猿", tier = 1, nocturnal = false, food = 2, size = "small", suits = { [3] = 1, [5] = 1, [7] = 1, [12] = 1, [6] = 1 }, note = "前期低食量多面手，容易获取" },
    { id = "SweetsSheep", name = "棉花糖", tier = 1, nocturnal = false, food = 2, size = "small", suits = { [5] = 1, [13] = 1 }, note = "前期低成本手工候补" },
    { id = "CatMage", name = "暗巫猫", tier = 2, nocturnal = true, food = 4, size = "small", suits = { [5] = 2, [10] = 2, [12] = 2 }, note = "夜行手工与搬运，夜间不中断" },
    { id = "CatVampire", name = "夜幕魔蝠", tier = 2, nocturnal = true, food = 5, size = "medium", suits = { [6] = 2, [8] = 2, [12] = 2 }, note = "夜行搬运与采矿，夜间持续运行" },
    { id = "BirdDragon", name = "烽歌龙", tier = 1, nocturnal = true, food = 6, size = "medium", suits = { [1] = 2, [12] = 3 }, note = "夜行搬运兼生火，中前期实用" },
    { id = "LeafMonkey", name = "翠叶鼠", tier = 1, nocturnal = false, food = 1, size = "small", suits = { [3] = 1, [5] = 1, [6] = 1, [7] = 1, [10] = 1 }, note = "前期极低成本，适合初期工作台" },
    { id = "ThunderDragonMan", name = "波鲁杰克斯", tier = 3, nocturnal = false, food = 7, size = "medium", suits = { [4] = 4, [5] = 2, [12] = 3 }, note = "高阶发电与搬运核心，后期推荐" },
    { id = "ElecCat", name = "伏特喵", tier = 1, nocturnal = false, food = 2, size = "small", suits = { [4] = 1, [5] = 1, [12] = 1 }, note = "前期低成本发电与手工" },
    { id = "RaijinDaughter", name = "雷鸣童子", tier = 1, nocturnal = false, food = 2, size = "small", suits = { [4] = 1, [5] = 1, [12] = 1 }, note = "前期小型发电，不易卡地形" },
    { id = "ElecPanda", name = "暴电熊", tier = 2, nocturnal = false, food = 7, size = "large", suits = { [4] = 3, [5] = 2, [7] = 2, [12] = 3 }, note = "中期主力发电与搬运" },
    { id = "Umihebi", name = "覆海龙", tier = 3, nocturnal = false, food = 7, size = "large", suits = { [2] = 4 }, note = "高阶纯浇水专精，注意设备周边通道" },
    { id = "Penguin", name = "企丸丸", tier = 1, nocturnal = false, food = 2, size = "small", suits = { [2] = 1, [5] = 1, [11] = 1, [12] = 1 }, note = "前期低成本浇水与搬运" },
    { id = "WeaselDragon", name = "疾旋鼬", tier = 1, nocturnal = false, food = 3, size = "small", suits = { [6] = 1, [11] = 1 }, note = "前期小型冷却" },
    { id = "Yeti", name = "白绒雪怪", tier = 2, nocturnal = false, food = 7, size = "large", suits = { [5] = 2, [7] = 3, [11] = 2, [12] = 4 }, note = "高搬运等级，适合大宗仓库搬运" },
    { id = "BluePlatypus", name = "冲浪鸭", tier = 1, nocturnal = false, food = 2, size = "small", suits = { [2] = 1, [5] = 1, [12] = 1 }, note = "前期低成本浇水/搬运" },
    { id = "HerculesBeetle", name = "碎岩龟", tier = 2, nocturnal = false, food = 4, size = "medium", suits = { [8] = 3 }, note = "中期采矿专精，不分散岗位" },
    { id = "BlackMetalDragon", name = "魔渊龙", tier = 3, nocturnal = true, food = 9, size = "large", suits = { [8] = 4, [5] = 1 }, note = "高阶夜行采矿，注意饱食与通道" },
    { id = "FlowerRabbit", name = "踏春兔", tier = 1, nocturnal = false, food = 3, size = "small", suits = { [3] = 2, [5] = 2, [6] = 1, [7] = 1, [12] = 2 }, note = "中前期小型多面手，搬运与手工均衡" },
    { id = "VioletFairy", name = "薇莉塔", tier = 2, nocturnal = false, food = 3, size = "small", suits = { [3] = 2, [5] = 2, [6] = 2, [10] = 3, [12] = 2 }, note = "制药与手工兼顾，食量适中" },
    { id = "LilyQueen", name = "百合女王", tier = 3, nocturnal = false, food = 6, size = "medium", suits = { [3] = 4, [5] = 3, [6] = 2, [10] = 3 }, note = "高阶播种/手工/制药兼顾" },
    { id = "Baphomet", name = "炎魔羊", tier = 2, nocturnal = true, food = 5, size = "medium", suits = { [1] = 2, [5] = 2, [8] = 1, [12] = 2 }, note = "夜行生火与手工，夜间不停工" },
    { id = "Horus", name = "荷鲁斯", tier = 3, nocturnal = false, food = 7, size = "medium", suits = { [1] = 3, [12] = 3 }, note = "高阶生火与搬运，移动速度快" },
    { id = "DarkScorpion", name = "冥铠蝎", tier = 3, nocturnal = true, food = 8, size = "large", suits = { [7] = 2, [8] = 3 }, note = "高阶夜行采矿，请对照图鉴分布获取" },
    { id = "HadesBird", name = "雷冥鸟", tier = 2, nocturnal = true, food = 7, size = "medium", suits = { [12] = 3 }, note = "夜行高速搬运专精，夜间持续清运成品" },
}

function M.baselineCatalog()
    return baselineSpecies
end

-- Pure-Lua read-only catalog of vanilla Palworld ranch Pal CharacterIDs -> dropped StaticItemIds.
-- Avoids runtime MonsterParameterDataTable:ForEachRow traversal.
M.ranchDrops = {
    CowPal = { "Milk" },
    ChickenPal = { "Egg" },
    BeeKnight = { "Honey" },
    CuteButterfly = { "Honey" },
    SheepBall = { "Wool" },
    Alpaca = { "Wool" },
    WoolFox = { "Wool" },
    SweetsSheep = { "CottonCandy" },
    BerryGoat = { "Berries" },
    Kelpie = { "PalFluid" },
    Kelpie_Fire = { "FlameOrgan" },
    LazyCatfish = { "HighQualityPalOil" },
    LavaGirl = { "FlameOrgan" },
    GhostBeast = { "Bone" },
    GhostCandle = { "Bone" },
    WhiteMoth = { "HighQualityCloth" },
}

local function stripSpeciesPrefix(characterId)
    local s = characterId
    while true do
        local upper = s:upper()
        if upper:sub(1, 5) == "BOSS_" then
            s = s:sub(6)
        elseif upper:sub(1, 9) == "PREDATOR_" then
            s = s:sub(10)
        elseif upper:sub(1, 4) == "GYM_" then
            s = s:sub(5)
        else
            break
        end
    end
    return s
end

function M.ranchDropsFor(characterId)
    if type(characterId) ~= "string" or characterId == "" then return nil end
    local direct = M.ranchDrops[characterId]
    if direct then return direct end
    local stripped = stripSpeciesPrefix(characterId)
    local matched = M.ranchDrops[stripped]
    if matched then return matched end
    local lower = stripped:lower()
    for k, drops in pairs(M.ranchDrops) do
        if type(k) == "string" and k:lower() == lower then
            return drops
        end
    end
    return nil
end

local function isPalSick(pal)
    if type(pal.sickType) == "number" and pal.sickType > 0 then return true end
    if type(pal.sick) == "number" then return pal.sick > 0 end
    return pal.sick == true
end

local function isPalUnhealthy(pal)
    return pal.dead == true or isPalSick(pal) or (pal.sanity and pal.sanity < 40)
        or (pal.stomachRate and pal.stomachRate < 0.25)
end

local function hasPalPassive(pal, skillName)
    local list = pal.passives or pal.passiveSkills
    if type(list) ~= "table" then return false end
    if list[skillName] then return true end
    for _, v in ipairs(list) do
        if v == skillName then return true end
    end
    return false
end

local function isPalNocturnal(pal)
    return pal.nocturnal == true or hasPalPassive(pal, "Nocturnal")
end

-- Returns { [itemId] = campId } for items actively produced by a workable non-disabled ranch
-- in snapshot.ranches, or producible by an available healthy awake unfixed suit-13 Pal in a
-- camp with a workable non-disabled ranch that has open worker slots.
function M.ranchSupplyItems(snapshot, workforce, disabledStations)
    local items = {}
    if type(snapshot) ~= "table" or type(snapshot.ranches) ~= "table" then
        return items
    end
    disabledStations = type(disabledStations) == "table" and disabledStations or nil

    local ranches = {}
    for _, r in ipairs(snapshot.ranches) do
        if type(r) == "table" then
            ranches[#ranches + 1] = r
        end
    end
    table.sort(ranches, function(a, b)
        local ca, cb = a.camp or "", b.camp or ""
        if ca ~= cb then return ca < cb end
        return (a.id or "") < (b.id or "")
    end)

    local campHasOpenRanch = {}
    for _, r in ipairs(ranches) do
        local usable = r.camp ~= nil
            and not (disabledStations and disabledStations[r.id])
            and r.isWorkable ~= false
            and (r.workState == nil or r.workState == 1)
            and not r.cannotApproach
            and not r.energyWaiting
        if usable then
            if type(r.producedItems) == "table" then
                for k, v in pairs(r.producedItems) do
                    if type(k) == "number" and type(v) == "string" and v ~= "" then
                        if not items[v] then items[v] = r.camp end
                    elseif type(k) == "string" and k ~= "" and v and v ~= false and v ~= 0 then
                        if not items[k] then items[k] = r.camp end
                    end
                end
            end
            local maxWorkers = math.max(1, r.maxWorkers or 1)
            local fixedType = r.assignableFixedType
            local fixedOk = (fixedType == nil or fixedType == 0 or fixedType == 2)
            if fixedOk and (r.assignedWorkers or 0) < maxWorkers and (r.fixedWorkers or 0) < maxWorkers then
                campHasOpenRanch[r.camp] = true
            end
        end
    end

    if type(workforce) == "table" and workforce.readable ~= false and type(workforce.camps) == "table" then
        local campKeys = {}
        for campId in pairs(campHasOpenRanch) do
            campKeys[#campKeys + 1] = campId
        end
        table.sort(campKeys)
        for _, campId in ipairs(campKeys) do
            for _, pal in ipairs(workforce.camps[campId] or {}) do
                local rank = pal.suitabilities and pal.suitabilities[13] or 0
                if rank > 0
                    and not (pal.disabled and pal.disabled[13])
                    and not pal.isFixed
                    and not isPalUnhealthy(pal)
                    and (not pal.sleeping or isPalNocturnal(pal)) then
                    local drops = M.ranchDropsFor(pal.characterId)
                    if type(drops) == "table" then
                        for _, itemId in ipairs(drops) do
                            if type(itemId) == "string" and itemId ~= "" and not items[itemId] then
                                items[itemId] = campId
                            end
                        end
                    end
                end
            end
        end
    end

    return items
end

-- Returns { [campId] = { [suit] = totalScore } } summing (rank * 100 + craftSpeed)
-- of healthy, awake/nocturnal, non-disabled workers in each camp.
function M.campSuitabilityPower(workforce)
    local power = {}
    if type(workforce) ~= "table" or workforce.readable == false or type(workforce.camps) ~= "table" then
        return power
    end
    for campId, workers in pairs(workforce.camps) do
        local campPower = {}
        for _, pal in ipairs(workers or {}) do
            if not isPalUnhealthy(pal) and (not pal.sleeping or isPalNocturnal(pal)) then
                for suit, rank in pairs(pal.suitabilities or {}) do
                    if type(rank) == "number" and rank > 0 and not (pal.disabled and pal.disabled[suit]) then
                        local spd = (pal.craftSpeeds and type(pal.craftSpeeds[suit]) == "number")
                            and pal.craftSpeeds[suit] or 0
                        campPower[suit] = (campPower[suit] or 0) + (rank * 100 + spd)
                    end
                end
            end
        end
        power[campId] = campPower
    end
    return power
end

function M.detectConflicts(modsParentDir, extraMods)
    local found = {}
    if not modsParentDir then return found end
    local candidates = { "PalWorkPriority", "PalAutoAssign", "AutoBaseManager" }
    if extraMods then
        for _, m in ipairs(extraMods) do candidates[#candidates + 1] = m end
    end
    for _, name in ipairs(candidates) do
        local f = io.open(modsParentDir .. name .. "/enabled.txt", "rb")
        if f then
            f:close()
            found[#found + 1] = name
        end
    end
    return found
end

local function callIsValid(obj)
    return obj:IsValid()
end

local function readGuidFields(value)
    return value.A, value.B, value.C, value.D
end

local function getElemGetter(elem)
    return elem.get
end

local function callToString(value)
    return value:ToString()
end

local function callGetSuitRank(indiv, s)
    if indiv.GetWorkSuitabilityRankWithCharacterRank then
        return indiv:GetWorkSuitabilityRankWithCharacterRank(s)
    end
    return 0
end

local function callGetCraftSpeed(indiv, s)
    if indiv.GetCraftSpeed_withBuff_WorkSuitability then
        return indiv:GetCraftSpeed_withBuff_WorkSuitability(s)
    end
    return 0
end

local function isValid(obj)
    if not obj then return false end
    local ok, valid = pcall(callIsValid, obj)
    return ok and valid == true
end

local function guidHex(value)
    if not value then return nil end
    local ok, a, b, c, d = pcall(readGuidFields, value)
    if not ok or not (a and b and c and d) or (a == 0 and b == 0 and c == 0 and d == 0) then
        return nil
    end
    return ("%08x%08x%08x%08x"):format(a & 0xffffffff, b & 0xffffffff, c & 0xffffffff, d & 0xffffffff)
end

local function copyGuidRaw(value)
    if not value then return { A = 0, B = 0, C = 0, D = 0 } end
    local ok, a, b, c, d = pcall(readGuidFields, value)
    if not ok then return { A = 0, B = 0, C = 0, D = 0 } end
    return { A = a or 0, B = b or 0, C = c or 0, D = d or 0 }
end

local function unwrapParam(elem)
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

local function toNameStr(value)
    value = unwrapParam(value)
    if value == nil then return nil end
    if type(value) == "string" then
        return value ~= "" and value ~= "None" and value or nil
    end
    local ok, s = pcall(callToString, value)
    if ok and type(s) == "string" and s ~= "" and s ~= "None" then
        return s
    end
    return nil
end

local function toNickStr(value)
    value = unwrapParam(value)
    if value == nil then return nil end
    if type(value) == "string" then
        return value ~= "" and value or nil
    end
    local ok, s = pcall(callToString, value)
    if ok and type(s) == "string" and s ~= "" then
        return s
    end
    return nil
end

local function emptyWorkforce()
    return {
        at = os.time(),
        camps = {},
        palbox = {},
        ownedSpecies = {},
        totalWorkers = 0,
        playerLevel = nil,
        species = baselineSpecies,
        readable = false,
    }
end

-- Safe full-guild live base-Pal enumeration (L4-verified on Palworld 1.0.5 + UE4SS 2281fa31).
-- NEVER touches SlotArray, GetHandle, TryGetIndividualParameter, MonsterParameterDataTable:ForEachRow,
-- or PalPlayerDataPalStorage.
function M.scanLiveWorkers(context, snapshot)
    local result = emptyWorkforce()
    if not FindAllOf or not snapshot or not snapshot.campById then
        return result
    end

    local campById = snapshot.campById
    local campByContainerId = {}

    -- 1. Map each guild camp's WorkerDirector CharacterContainer.ID.ID -> campKey (no SlotArray!)
    local okDirs, directors = pcall(FindAllOf, "PalBaseCampWorkerDirector")
    if okDirs and type(directors) == "table" then
        for _, dir in ipairs(directors) do
            pcall(function()
                if not isValid(dir) then return end
                local campKey = guidHex(dir.BaseCampId)
                if not campKey or not campById[campKey] then return end
                local container = dir.CharacterContainer
                if not isValid(container) then return end
                local cid = container.ID
                local containerHex = cid and guidHex(cid.ID)
                if containerHex then
                    campByContainerId[containerHex] = campKey
                end
            end)
        end
    end

    -- 2. Scan UPalWorkBase.AssignRepInfoArray.Items (up to 16 per work) for fixed assignments
    local fixedByPal = {}
    local okWorks, works = pcall(FindAllOf, "PalWorkBase")
    if okWorks and type(works) == "table" then
        for _, work in ipairs(works) do
            pcall(function()
                if not isValid(work) then return end
                local okBc, workCampHex = pcall(function() return guidHex(work.BaseCampIdBelongTo) end)
                if okBc and workCampHex and not campById[workCampHex] then return end
                local repArr = work.AssignRepInfoArray
                local items = repArr and repArr.Items
                if not items then return end
                local count = math.min(#items, 16)
                local workKey = nil
                local workKeyResolved = false
                for i = 1, count do
                    pcall(function()
                        local elem = unwrapParam(items[i])
                        local wa = elem and elem.WorkAssign
                        if not isValid(wa) then return end
                        local assigned = wa.IsAssigned and wa:IsAssigned() == true
                        local fixed = wa.IsFixed and wa:IsFixed() == true
                        if assigned and fixed then
                            local idObj = (wa.GetAssignedIndividualId and wa:GetAssignedIndividualId()) or wa.AssignedIndividualId
                            local instKey = idObj and guidHex(idObj.InstanceId)
                            if instKey then
                                if not workKeyResolved then
                                    workKeyResolved = true
                                    pcall(function()
                                        if work.GetId then workKey = guidHex(work:GetId()) end
                                        if not workKey and work.GetWorkId then workKey = guidHex(work:GetWorkId()) end
                                        if not workKey then workKey = guidHex(work.ID) end
                                    end)
                                end
                                fixedByPal[instKey] = workKey or ""
                            end
                        end
                    end)
                end
            end)
        end
    end

    -- 3. Enumerate UPalIndividualCharacterParameter and join with campByContainerId
    local camps = {}
    local ownedSpecies = {}
    local seenPal = {}
    local totalWorkers = 0
    local okParams, params = pcall(FindAllOf, "PalIndividualCharacterParameter")
    if okParams and type(params) == "table" then
        for _, indiv in ipairs(params) do
            pcall(function()
                if not isValid(indiv) then return end
                local save = indiv.SaveParameter
                if save and save.IsPlayer == true then return end

                local slotContainerHex = nil
                pcall(function()
                    local slotId = save and save.SlotId
                    local cid = slotId and slotId.ContainerId
                    if cid then slotContainerHex = guidHex(cid.ID) end
                end)
                local campKey = slotContainerHex and campByContainerId[slotContainerHex] or nil
                if not campKey and (not slotContainerHex or next(campByContainerId) == nil) then
                    local okBc, bcHex = pcall(function()
                        local rawBc = indiv.BaseCampId
                        if not rawBc and indiv.GetBaseCampId then rawBc = indiv:GetBaseCampId() end
                        return guidHex(rawBc)
                    end)
                    if okBc and bcHex and campById[bcHex] then
                        campKey = bcHex
                    end
                end
                if not campKey then return end

                -- Skip Pals currently assigned to an expedition
                local onExpedition = false
                pcall(function()
                    if indiv.IsAssignedToExpedition and indiv:IsAssignedToExpedition() == true then
                        onExpedition = true
                    end
                end)
                if onExpedition then return end

                -- Skip party Pals (Otomo) if actor is currently spawned
                local isOtomo = false
                pcall(function()
                    local actor = indiv.IndividualActor
                    if isValid(actor) then
                        local cpc = actor.CharacterParameterComponent
                        if isValid(cpc) and cpc.IsOtomo and cpc:IsOtomo() == true then
                            isOtomo = true
                        end
                    end
                end)
                if isOtomo then return end

                local rawId = nil
                pcall(function()
                    rawId = indiv.IndividualId
                    if not rawId and indiv.GetPalId then rawId = indiv:GetPalId() end
                end)
                local instKey = rawId and guidHex(rawId.InstanceId)
                if not instKey or seenPal[instKey] then return end
                seenPal[instKey] = true

                local palIdTable = {
                    PlayerUId = copyGuidRaw(rawId.PlayerUId),
                    InstanceId = copyGuidRaw(rawId.InstanceId),
                    DebugName = "",
                }

                local characterId = nil
                pcall(function()
                    characterId = save and toNameStr(save.CharacterID)
                    if not characterId and indiv.GetCharacterID then
                        characterId = toNameStr(indiv:GetCharacterID())
                    end
                end)
                characterId = characterId or "Unknown"

                local nick = nil
                pcall(function()
                    nick = save and toNickStr(save.NickName)
                end)
                local name = nick or characterId

                local suitabilities = {}
                local craftSpeeds = {}
                for s = 1, 13 do
                    local okRank, rank = pcall(callGetSuitRank, indiv, s)
                    if okRank and type(rank) == "number" and rank > 0 then
                        suitabilities[s] = rank
                        local okSpd, spd = pcall(callGetCraftSpeed, indiv, s)
                        if okSpd and type(spd) == "number" then
                            craftSpeeds[s] = spd
                        end
                    end
                end

                local passives = {}
                pcall(function()
                    local list = save and save.PassiveSkillList
                    if list then
                        local n = math.min(#list, 16)
                        for i = 1, n do
                            local pName = toNameStr(list[i])
                            if pName then
                                passives[#passives + 1] = pName
                            end
                        end
                    end
                end)

                local disabled = {}
                pcall(function()
                    local optInfo = save and save.WorkSuitabilityOptionInfo
                    local offList = optInfo and optInfo.OffWorkSuitabilityList
                    if offList then
                        local n = math.min(#offList, 32)
                        for i = 1, n do
                            local val = unwrapParam(offList[i])
                            if type(val) == "number" and val >= 1 and val <= 13 then
                                disabled[val] = true
                            end
                        end
                    end
                end)

                local sanity = 100
                pcall(function()
                    local v = indiv.GetSanityValue and indiv:GetSanityValue() or (save and save.SanityValue)
                    if type(v) == "number" then sanity = v end
                end)

                local stomachRate = 1.0
                pcall(function()
                    local v = nil
                    if indiv.GetFullStomachRate then
                        v = indiv:GetFullStomachRate()
                    elseif save and type(save.FullStomach) == "number"
                        and type(save.MaxFullStomach) == "number" and save.MaxFullStomach > 0 then
                        v = save.FullStomach / save.MaxFullStomach
                    end
                    if type(v) == "number" then stomachRate = v end
                end)

                local sickType = 0
                pcall(function()
                    local v = indiv.GetWorkerSick and indiv:GetWorkerSick() or (save and save.WorkerSick)
                    if type(v) == "number" then sickType = v end
                end)

                local sleeping = false
                pcall(function()
                    if indiv.IsSleeping then sleeping = indiv:IsSleeping() == true end
                end)

                local dead = false
                pcall(function()
                    if indiv.IsDead then dead = indiv:IsDead() == true end
                end)

                local nocturnal = false
                pcall(function()
                    local n1 = indiv.IsNocturnal and indiv:IsNocturnal() == true
                    local n2 = indiv.IsNightOwl and indiv:IsNightOwl() == true
                    nocturnal = n1 or n2
                end)

                local currentSuitability = 0
                pcall(function()
                    local v = indiv.GetCurrentWorkSuitability and indiv:GetCurrentWorkSuitability()
                        or (save and save.CurrentWorkSuitability)
                    if type(v) == "number" then currentSuitability = v end
                end)

                local fixedEntry = fixedByPal[instKey]
                local isFixed = fixedEntry ~= nil
                local fixedWorkId = (type(fixedEntry) == "string" and fixedEntry ~= "") and fixedEntry or nil

                local pal = {
                    instKey = instKey,
                    palIdTable = palIdTable,
                    camp = campKey,
                    characterId = characterId,
                    name = name,
                    hasCustomNick = (nick ~= nil),
                    suitabilities = suitabilities,
                    craftSpeeds = craftSpeeds,
                    passives = passives,
                    disabled = disabled,
                    sanity = sanity,
                    stomachRate = stomachRate,
                    sickType = sickType,
                    sick = sickType ~= 0,
                    sleeping = sleeping,
                    dead = dead,
                    nocturnal = nocturnal,
                    currentSuitability = currentSuitability,
                    isFixed = isFixed,
                    fixedWorkId = fixedWorkId,
                }

                camps[campKey] = camps[campKey] or {}
                camps[campKey][#camps[campKey] + 1] = pal
                ownedSpecies[characterId] = (ownedSpecies[characterId] or 0) + 1
                totalWorkers = totalWorkers + 1
            end)
        end
    end

    for _, list in pairs(camps) do
        table.sort(list, function(a, b) return (a.instKey or "") < (b.instKey or "") end)
    end

    result.camps = camps
    result.ownedSpecies = ownedSpecies
    result.totalWorkers = totalWorkers
    result.readable = totalWorkers > 0
    return result
end

-- Safe-mode default when called without options or without options.liveActors == true.
-- Delegates to M.scanLiveWorkers when options.liveActors == true.
function M.scan(context, snapshot, options)
    if options and options.liveActors == true then
        return M.scanLiveWorkers(context, snapshot)
    end
    return emptyWorkforce()
end

return M
