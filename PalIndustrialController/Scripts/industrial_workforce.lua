local M = {}

local util = require("industrial_util")
local okGameMod, gameMod = pcall(require, "industrial_game")
local isFiniteNumber = util.isFiniteNumber
local sortedKeys = util.sortedKeys

-- Verified against CXXHeaderDump/Pal_enums.hpp (EPalWorkSuitability)
M.suitabilityNames = {
    [1] = "生火", [2] = "浇水", [3] = "播种", [4] = "发电", [5] = "手工作业",
    [6] = "采集", [7] = "伐木", [8] = "采矿", [9] = "采油", [10] = "制药",
    [11] = "冷却", [12] = "搬运", [13] = "牧场",
}

M.suitabilityNamesEn = {
    [1] = "Kindling", [2] = "Watering", [3] = "Planting", [4] = "Generating Electricity",
    [5] = "Handiwork", [6] = "Gathering", [7] = "Lumbering", [8] = "Mining",
    [9] = "Oil Extraction", [10] = "Medicine Production", [11] = "Cooling",
    [12] = "Transporting", [13] = "Farming",
}

local suitabilityShortEnOverride = { [4] = "Electricity", [10] = "Medicine" }

local function stripControlChars(s)
    if type(s) ~= "string" or s == "" then return nil end
    local cleaned = s:gsub("[\r\n\t]+", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
    return (cleaned and cleaned ~= "") and cleaned or nil
end

function M.suitabilityName(suitId, lang)
    local idx = isFiniteNumber(suitId) and math.floor(suitId) or nil
    if idx and idx == suitId and idx >= 1 and idx <= 13 then
        if lang == "en-US" then
            return suitabilityShortEnOverride[idx] or M.suitabilityNamesEn[idx] or ("Suit #" .. tostring(suitId))
        end
        return M.suitabilityNames[idx] or ("工种#" .. tostring(suitId))
    end
    return (lang == "en-US" and "Suit #" or "工种#") .. tostring(suitId)
end

-- Verified against CXXHeaderDump/Pal_enums.hpp (EPalBaseCampWorkerSickType)
M.sickNames = {
    [0] = "健康", [1] = "感冒", [2] = "扭伤", [3] = "暴食", [4] = "胃溃疡",
    [5] = "骨折", [6] = "虚弱", [7] = "抑郁", [8] = "不安",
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
    CowPal = { "Milk" }, ChickenPal = { "Egg" }, BeeKnight = { "Honey" }, CuteButterfly = { "Honey" },
    SheepBall = { "Wool" }, Alpaca = { "Wool" }, WoolFox = { "Wool" }, SweetsSheep = { "CottonCandy" },
    BerryGoat = { "Berries" }, Kelpie = { "PalFluid" }, Kelpie_Fire = { "FlameOrgan" },
    LazyCatfish = { "HighQualityPalOil" }, LavaGirl = { "FlameOrgan" }, GhostBeast = { "Bone" },
    GhostCandle = { "Bone" }, WhiteMoth = { "HighQualityCloth" },
}

local function stripSpeciesPrefix(characterId)
    if type(characterId) ~= "string" then return "" end
    local s = characterId
    while true do
        local stripped = util.stripSpeciesPrefix(s:upper())
        if #stripped < #s then
            s = s:sub(#s - #stripped + 1)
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

M.isPalSick = isPalSick
M.isUnhealthy = isPalUnhealthy
M.hasPassive = hasPalPassive
M.isNocturnal = isPalNocturnal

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
        for _, campId in ipairs(sortedKeys(campHasOpenRanch)) do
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

local validExplicitCampRoles = {
    mining = true,
    smelting = true,
    manufacturing = true,
    farming = true,
}

local function isFacilityOperational(fac, disabledStations)
    if type(fac) ~= "table" then return false end
    if fac.disabled == true or fac.bDisposed == true or fac.isWorkable == false then
        return false
    end
    if disabledStations and fac.id and disabledStations[fac.id] then
        return false
    end
    return true
end

-- Infers specialization roles ("general"|"mining"|"smelting"|"manufacturing"|"farming")
-- for each camp in snapshot.camps, preserving explicit non-"general" roles.
function M.inferCampRoles(snapshot, workforce, explicitRoles, disabledStationsArg, precomputedPower)
    local roles = {}
    local details = {}
    if type(snapshot) ~= "table" or type(snapshot.camps) ~= "table" then
        return roles, details
    end

    explicitRoles = type(explicitRoles) == "table" and explicitRoles or nil
    local disabledStations = type(disabledStationsArg) == "table" and disabledStationsArg
        or (type(snapshot.disabledStations) == "table" and snapshot.disabledStations or nil)
    local scoresByCamp = {}
    local campOrder = {}

    for _, camp in ipairs(snapshot.camps) do
        local campId = type(camp) == "table" and camp.id or (type(camp) == "string" and camp or nil)
        if campId and not scoresByCamp[campId] then
            scoresByCamp[campId] = { mining = 0, smelting = 0, manufacturing = 0, farming = 0 }
            campOrder[#campOrder + 1] = campId
        end
    end

    -- 1. Score operational non-disabled facilities
    for _, st in ipairs(snapshot.stations or {}) do
        local sc = st and st.camp and scoresByCamp[st.camp]
        if sc and isFacilityOperational(st, disabledStations) then
            local suit = st.workSuitability
            if suit == 1 then
                sc.smelting = sc.smelting + 300
            elseif suit == 5 then
                sc.manufacturing = sc.manufacturing + 300
            elseif suit == 10 then
                sc.manufacturing = sc.manufacturing + 150
            elseif suit == 2 then
                sc.farming = sc.farming + 150
            end
        end
    end

    local countedFarmIds = {}
    for _, g in ipairs(snapshot.gatherers or {}) do
        local sc = g and g.camp and scoresByCamp[g.camp]
        if sc and isFacilityOperational(g, disabledStations) then
            if g.kind == "farm" then
                if g.id then countedFarmIds[g.id] = true end
                sc.farming = sc.farming + 300
            else
                local suit = g.workSuitability
                if suit == 7 or suit == 8 or suit == 9 then
                    sc.mining = sc.mining + 300
                end
            end
        end
    end

    for _, f in ipairs(snapshot.farms or {}) do
        local sc = f and f.camp and scoresByCamp[f.camp]
        if sc and isFacilityOperational(f, disabledStations) and not (f.id and countedFarmIds[f.id]) then
            if f.id then countedFarmIds[f.id] = true end
            sc.farming = sc.farming + 300
        end
    end

    for _, r in ipairs(snapshot.ranches or {}) do
        local sc = r and r.camp and scoresByCamp[r.camp]
        if sc and isFacilityOperational(r, disabledStations) then
            sc.farming = sc.farming + 300
        end
    end

    -- 2. Add 0.5x live Pal suitability power per camp
    local powerByCamp = type(precomputedPower) == "table" and precomputedPower or M.campSuitabilityPower(workforce)
    for _, campId in ipairs(campOrder) do
        local cp = powerByCamp[campId]
        local sc = scoresByCamp[campId]
        if type(cp) == "table" then
            sc.smelting = sc.smelting + 0.5 * (cp[1] or 0)
            sc.manufacturing = sc.manufacturing + 0.5 * ((cp[5] or 0) + (cp[10] or 0))
            sc.mining = sc.mining + 0.5 * ((cp[7] or 0) + (cp[8] or 0) + (cp[9] or 0))
            sc.farming = sc.farming + 0.5 * ((cp[2] or 0) + (cp[3] or 0) + (cp[6] or 0) + (cp[13] or 0))
        end
    end

    -- 3. Resolve explicit overrides or pick highest qualifying role
    for _, campId in ipairs(campOrder) do
        local sc = scoresByCamp[campId]
        local explicit = explicitRoles and explicitRoles[campId]
        local role = "general"
        local source = "inferred"
        if type(explicit) == "string" and validExplicitCampRoles[explicit] then
            role = explicit
            source = "explicit"
        else
            local ranked = {
                { role = "manufacturing", score = sc.manufacturing, prio = 1 },
                { role = "smelting", score = sc.smelting, prio = 2 },
                { role = "mining", score = sc.mining, prio = 3 },
                { role = "farming", score = sc.farming, prio = 4 },
            }
            table.sort(ranked, function(a, b)
                if a.score ~= b.score then return a.score > b.score end
                return a.prio < b.prio
            end)
            local top = ranked[1]
            local second = ranked[2]
            if top.score >= 300 and (second.score == 0 or top.score >= second.score * 1.15) then
                role = top.role
            end
        end
        roles[campId] = role
        details[campId] = {
            role = role,
            source = source,
            scores = {
                mining = sc.mining,
                smelting = sc.smelting,
                manufacturing = sc.manufacturing,
                farming = sc.farming,
            },
        }
    end

    return roles, details
end

local ranchSpeciesZhNames = {
    CowPal = "波霸牛", ChickenPal = "皮皮鸡", BeeKnight = "骑士蜂", CuteButterfly = "幻悦蝶",
    SheepBall = "棉悠悠", Alpaca = "美露帕", WoolFox = "玉藻狐", SweetsSheep = "棉花糖",
    BerryGoat = "灌木羊", Kelpie = "水灵儿", Kelpie_Fire = "火灵儿", LazyCatfish = "趴趴鲶",
    LavaGirl = "融焰娘", WhiteMoth = "冰丝特", GhostBeast = "噬魂兽", GhostCandle = "冥灯鬼",
}

local function collectOwnedSpecies(workforce)
    local owned = {}
    if type(workforce) ~= "table" then return owned end
    local function mark(cid)
        if type(cid) ~= "string" or cid == "" then return end
        owned[cid] = true
        owned[cid:lower()] = true
        local stripped = stripSpeciesPrefix(cid)
        owned[stripped] = true
        owned[stripped:lower()] = true
    end
    if type(workforce.ownedSpecies) == "table" then
        for cid, cnt in pairs(workforce.ownedSpecies) do
            if cnt and cnt ~= false and cnt ~= 0 then mark(cid) end
        end
    end
    local function scanList(list)
        if type(list) ~= "table" then return end
        for _, pal in pairs(list) do
            if type(pal) == "table" then
                mark(pal.characterId or pal.id)
            elseif type(pal) == "string" then
                mark(pal)
            end
        end
    end
    if type(workforce.camps) == "table" then
        for _, workers in pairs(workforce.camps) do
            scanList(workers)
        end
    end
    scanList(workforce.workers)
    scanList(workforce.boxPals)
    scanList(workforce.palbox)
    return owned
end

local function isSpeciesOwned(owned, speciesId)
    if type(speciesId) ~= "string" or speciesId == "" then return false end
    return owned[speciesId] == true or owned[speciesId:lower()] == true
end

local function workersForCamp(workforce, campId)
    local list = {}
    if type(workforce) ~= "table" then return list end
    if type(workforce.camps) == "table" then
        if campId ~= nil then
            if type(workforce.camps[campId]) == "table" then
                return workforce.camps[campId]
            end
        else
            for _, k in ipairs(sortedKeys(workforce.camps)) do
                for _, pal in ipairs(workforce.camps[k] or {}) do
                    list[#list + 1] = pal
                end
            end
            if #list > 0 then return list end
        end
    end
    if type(workforce.workers) == "table" then
        for _, pal in ipairs(workforce.workers) do
            if type(pal) == "table" and (campId == nil or pal.camp == campId) then
                list[#list + 1] = pal
            end
        end
    end
    return list
end

local function topCatalogSpeciesForSuit(suitId, owned, en, limit)
    limit = limit or 2
    local matches = {}
    for _, sp in ipairs(M.baselineCatalog()) do
        local rank = sp.suits and sp.suits[suitId]
        if type(rank) == "number" and rank > 0 then
            matches[#matches + 1] = {
                id = sp.id,
                name = sp.name,
                rank = rank,
                tier = sp.tier or 9,
                owned = isSpeciesOwned(owned, sp.id),
            }
        end
    end
    if #matches == 0 then return {}, 0 end
    table.sort(matches, function(a, b)
        if a.rank ~= b.rank then return a.rank > b.rank end
        if a.owned ~= b.owned then return a.owned end
        if a.tier ~= b.tier then return a.tier < b.tier end
        return a.id < b.id
    end)

    local picked = {}
    local hasOwned = false
    for i = 1, math.min(limit, #matches) do
        picked[i] = matches[i]
        if matches[i].owned then hasOwned = true end
    end
    if not hasOwned and #picked == limit then
        for i = limit + 1, #matches do
            if matches[i].owned then
                picked[limit] = matches[i]
                break
            end
        end
    end

    local labels = {}
    for _, sp in ipairs(picked) do
        local base = en and sp.id or (sp.name or sp.id)
        local tag = sp.owned and (en and " (owned)" or "(已拥有)") or ""
        labels[#labels + 1] = ("%s Lv.%d%s"):format(base, sp.rank, tag)
    end
    return labels, matches[1].rank
end

local function ranchSpeciesForItem(itemId)
    local out = {}
    if type(itemId) ~= "string" or itemId == "" then return out end
    local lower = itemId:lower()
    for _, spId in ipairs(sortedKeys(M.ranchDrops)) do
        local drops = M.ranchDrops[spId]
        if type(drops) == "table" then
            for _, d in ipairs(drops) do
                if d == itemId or (type(d) == "string" and d:lower() == lower) then
                    out[#out + 1] = spId
                    break
                end
            end
        end
    end
    return out
end

-- Builds up to 2 concise capacity/build recommendations for a diagnostic context.
-- ctx = { code, itemId, campId, suitId, lang }
function M.buildCapacityRecommendations(snapshot, workforce, ctx)
    ctx = type(ctx) == "table" and ctx or {}
    local en = (ctx.lang == "en-US")
    local lines = {}
    local seenLine = {}

    local function addLine(s)
        if type(s) == "string" and s ~= "" and #lines < 2 and not seenLine[s] then
            seenLine[s] = true
            lines[#lines + 1] = s
        end
    end

    local owned = collectOwnedSpecies(workforce)
    local workers = workersForCamp(workforce, ctx.campId)
    local recommendedSuit4Pal = false

    -- 1. Ranch drop reverse lookup
    if type(ctx.itemId) == "string" and ctx.itemId ~= "" then
        local ranchSpecies = ranchSpeciesForItem(ctx.itemId)
        if #ranchSpecies > 0 then
            table.sort(ranchSpecies, function(a, b)
                local oa, ob = isSpeciesOwned(owned, a), isSpeciesOwned(owned, b)
                if oa ~= ob then return oa end
                return a < b
            end)
            local formatted = {}
            for i = 1, math.min(2, #ranchSpecies) do
                local spId = ranchSpecies[i]
                local base = en and spId or (ranchSpeciesZhNames[spId] or spId)
                local tag = isSpeciesOwned(owned, spId) and (en and " (owned)" or "(已拥有)") or ""
                formatted[#formatted + 1] = base .. tag
            end
            local hasRanchInCamp = false
            if type(snapshot) == "table" and type(snapshot.ranches) == "table" then
                for _, r in ipairs(snapshot.ranches) do
                    if type(r) == "table" and (ctx.campId == nil or r.camp == ctx.campId) then
                        hasRanchInCamp = true
                        break
                    end
                end
            end
            local spText = table.concat(formatted, ", ")
            local itemDisp = (type(ctx.itemLabel) == "string" and ctx.itemLabel ~= "") and ctx.itemLabel or ctx.itemId
            if hasRanchInCamp then
                addLine(en
                    and ("Assign %s to a Ranch to produce %s"):format(spText, itemDisp)
                    or ("建议将 %s 派驻牧场产出 %s"):format(spText, itemDisp))
            else
                addLine(en
                    and ("Build a Ranch and assign %s to produce %s"):format(spText, itemDisp)
                    or ("建议建造牧场并派遣 %s 产出 %s"):format(spText, itemDisp))
            end
        end
    end

    -- 2. Power / Generator check
    if #lines < 2 and (ctx.code == "energy" or ctx.suitId == 4) then
        local built, assigned = 0, 0
        if type(snapshot) == "table" and type(snapshot.generators) == "table" then
            for _, g in ipairs(snapshot.generators) do
                if type(g) == "table" and (ctx.campId == nil or g.camp == ctx.campId) then
                    built = built + 1
                    assigned = assigned + (g.assignedWorkers or 0)
                end
            end
        end
        if built == 0 then
            addLine(en
                and "No Power Generator built in this base; build a Power Generator and assign an Electricity Pal"
                or "该据点尚未建造发电机，建议建造发电机并补充发电帕鲁")
        elseif assigned == 0 or ctx.code == "energy" then
            local spText = table.concat(topCatalogSpeciesForSuit(4, owned, en, 2), ", ")
            recommendedSuit4Pal = true
            if assigned == 0 then
                addLine(en
                    and ("Power Generator has 0 workers; add/assign an Electricity Pal (%s)"):format(spText)
                    or ("发电机暂无发电帕鲁值守，建议补充或派遣发电帕鲁（%s）"):format(spText))
            else
                addLine(en
                    and ("Power capacity is overloaded; build another Power Generator or upgrade Electricity Pal (%s)"):format(spText)
                    or ("供电负荷偏高，建议增建发电机或提升发电帕鲁等级（%s）"):format(spText))
            end
        end
    end

    -- 3. Delivery stall check
    if #lines < 2 and ctx.code == "delivery_stall" then
        local camp = util.findCamp(snapshot, ctx.campId)
        local chestCount = camp and camp.chestCount or nil
        local transportCount = 0
        for _, pal in ipairs(workers) do
            local rank = pal.suitabilities and pal.suitabilities[12] or 0
            if rank > 0 and not (pal.disabled and pal.disabled[12]) and not isPalUnhealthy(pal) then
                transportCount = transportCount + 1
            end
        end
        local spText = table.concat(topCatalogSpeciesForSuit(12, owned, en, 2), ", ")
        if chestCount ~= nil and chestCount <= 0 then
            addLine(en
                and "No storage chests in this base; build storage chests so Transport Pals can clear output"
                or "该据点缺少储物箱，建议建造储物箱以便搬运帕鲁清运成品")
        elseif transportCount == 0 then
            addLine(en
                and ("No active Transport Pal; add chest space or deploy Transport Pal (%s)"):format(spText)
                or ("该据点缺少搬运帕鲁，建议扩充箱位或补充搬运帕鲁（%s）"):format(spText))
        else
            addLine(en
                and ("Output delivery stalled; add storage chest space or extra Transport Pals (%s)"):format(spText)
                or ("成品搬运受阻，建议增加可用储物箱或补充搬运帕鲁（%s）"):format(spText))
        end
    end

    -- 4. Suitability workforce check (1..13)
    local suitId = ctx.suitId
    if #lines < 2 and type(suitId) == "number" and suitId >= 1 and suitId <= 13 then
        local suitName = en
            and (M.suitabilityNamesEn[suitId] or ("Suitability " .. tostring(suitId)))
            or (M.suitabilityNames[suitId] or ("适应性" .. tostring(suitId)))
        local disabledCount, enabledCount, maxEnabledRank = 0, 0, 0
        for _, pal in ipairs(workers) do
            local rank = pal.suitabilities and pal.suitabilities[suitId] or 0
            if pal.disabled and pal.disabled[suitId] == true then
                disabledCount = disabledCount + 1
            elseif rank > 0 then
                enabledCount = enabledCount + 1
                if rank > maxEnabledRank then maxEnabledRank = rank end
            end
        end
        if disabledCount > 0 then
            addLine(en
                and ("%d Pal(s) in this base have %s disabled; re-enable it in the Monitoring Stand"):format(disabledCount, suitName)
                or ("据点内有 %d 只帕鲁被禁用了「%s」，请在监控台重新开启"):format(disabledCount, suitName))
        elseif not (suitId == 4 and recommendedSuit4Pal) then
            local recs, topRank = topCatalogSpeciesForSuit(suitId, owned, en, 2)
            local spText = table.concat(recs, ", ")
            if enabledCount == 0 then
                addLine(#recs > 0
                    and (en and ("No %s Pal in this base; recommended: %s"):format(suitName, spText)
                        or ("据点缺少「%s」帕鲁，推荐补充：%s"):format(suitName, spText))
                    or (en and ("No %s Pal available in this base"):format(suitName)
                        or ("据点缺少「%s」帕鲁"):format(suitName)))
            elseif maxEnabledRank <= 1 and #recs > 0 and topRank > maxEnabledRank then
                addLine(en
                    and ("Low-Lv %s workforce (max Lv.%d); recommended upgrades: %s"):format(suitName, maxEnabledRank, spText)
                    or ("「%s」帕鲁等级偏低（最高 Lv.%d），建议补充：%s"):format(suitName, maxEnabledRank, spText))
            end
        end
    end

    return { lines = lines, summary = lines[1] }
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

local function callIsValid(obj) return obj:IsValid() end
local function readGuidFields(v) return v.A, v.B, v.C, v.D end
local function getElemGetter(elem) return elem.get end
local function callToString(v) return v:ToString() end
local function callGetSuitRank(indiv, s)
    if indiv.GetWorkSuitabilityRankWithCharacterRank then return indiv:GetWorkSuitabilityRankWithCharacterRank(s) end
end
local function callGetCraftSpeed(indiv, s)
    return indiv.GetCraftSpeed_withBuff_WorkSuitability and indiv:GetCraftSpeed_withBuff_WorkSuitability(s) or 0
end

local isValid = (okGameMod and gameMod and gameMod.valid) or function(obj)
    if not obj then return false end
    local ok, valid = pcall(callIsValid, obj)
    return ok and valid == true
end

local guidHex = (okGameMod and gameMod and gameMod.guid) or function(value)
    if not value then return nil end
    local ok, a, b, c, d = pcall(readGuidFields, value)
    if not ok or not (a and b and c and d) or (a == 0 and b == 0 and c == 0 and d == 0) then return nil end
    return ("%08x%08x%08x%08x"):format(a & 0xffffffff, b & 0xffffffff, c & 0xffffffff, d & 0xffffffff)
end

local gameCopyGuid = okGameMod and gameMod and gameMod.copyGuid or nil
local gameName = okGameMod and gameMod and gameMod.name or nil

local function copyGuidRaw(value)
    if not value then return { A = 0, B = 0, C = 0, D = 0 } end
    local copied = gameCopyGuid and gameCopyGuid(value)
    if copied then return copied end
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

local function toNickStr(value)
    value = unwrapParam(value)
    if value == nil then return nil end
    local s
    if type(value) == "string" then
        s = value
    else
        local ok, raw = pcall(callToString, value)
        if ok and type(raw) == "string" then s = raw end
    end
    return stripControlChars(s)
end

local function toNameStr(value)
    value = unwrapParam(value)
    if value == nil then return nil end
    local s = gameName and gameName(value) or toNickStr(value)
    s = stripControlChars(s)
    if s and s ~= "None" and s ~= "NAME_None" then return s end
    return nil
end

local function emptyWorkforce()
    return {
        at = os.time(), camps = {}, palbox = {}, ownedSpecies = {},
        totalWorkers = 0, playerLevel = nil, species = baselineSpecies, readable = false,
    }
end

local function cmpByInstKey(a, b) return (a.instKey or "") < (b.instKey or "") end

-- Hoisted zero-closure helpers for scanLiveWorkers
local function readPalField(indiv, save, methodName, fieldName)
    local v
    if methodName and indiv[methodName] then v = indiv[methodName](indiv) end
    if v == nil and save and fieldName then v = save[fieldName] end
    return v
end

local function scanOneDirector(dir, campById, campByContainerId)
    if not isValid(dir) then return end
    local campKey = guidHex(dir.BaseCampId)
    if not campKey or not campById[campKey] then return end
    local container = dir.CharacterContainer
    if not isValid(container) then return end
    local containerHex = container.ID and guidHex(container.ID.ID)
    if containerHex then campByContainerId[containerHex] = campKey end
end

local function readWorkCampHex(work) return guidHex(work.BaseCampIdBelongTo) end
local function readWorkIdHex(work)
    local wk = work.GetId and guidHex(work:GetId()) or nil
    if not wk and work.GetWorkId then wk = guidHex(work:GetWorkId()) end
    return wk or guidHex(work.ID)
end

local function readManagedAssignment(context, instKey, entry)
    local stationId = entry.stationId
    if type(stationId) ~= "string" or #stationId ~= 32 or not stationId:match("^%x+$")
        or not entry.campKey or guidHex(entry.campGuid) ~= entry.campKey
        or not entry.workId or guidHex(entry.workGuid) ~= entry.workId
        or not instKey or not entry.palIdTable or guidHex(entry.palIdTable.InstanceId) ~= instKey
        or not isValid(context.mapManager) then return "unknown" end

    local model = context.mapManager:FindConcreteModel({
        A = tonumber(stationId:sub(1, 8), 16), B = tonumber(stationId:sub(9, 16), 16),
        C = tonumber(stationId:sub(17, 24), 16), D = tonumber(stationId:sub(25, 32), 16),
    })
    if not isValid(model) or model.bDisposed then return "unknown" end
    local modelId = guidHex(model:GetInstanceId())
    local campId = guidHex(model:GetBaseCampIdBelongTo())
    if not modelId or not campId then return "unknown" end
    if modelId ~= stationId or campId ~= entry.campKey then return "changed" end

    local workee = model:GetWorkeeModule()
    local work = isValid(workee) and workee:GetWork()
    if not isValid(work) then return "unknown" end
    local workId = readWorkIdHex(work)
    if not workId then return "unknown" end
    if workId ~= entry.workId then return "changed" end
    local rep = work.AssignRepInfoArray
    local items = rep and rep.Items
    if not items or #items > 16 then return "unknown" end
    for i = 1, #items do
        local item = unwrapParam(items[i])
        local wa = item and item.WorkAssign
        if not isValid(wa) then return "unknown" end
        local assigned = wa:IsAssigned()
        if type(assigned) ~= "boolean" then return "unknown" end
        if assigned then
            local fixed = wa:IsFixed()
            if type(fixed) ~= "boolean" then return "unknown" end
            if fixed then
                local pal = wa:GetAssignedIndividualId()
                local livePalId = pal and guidHex(pal.InstanceId)
                if not livePalId then return "unknown" end
                if livePalId == instKey then return "fixed" end
            end
        end
    end
    return "absent"
end

function M.readManagedAssignment(context, instKey, entry)
    local ok, state = pcall(readManagedAssignment, context, instKey, entry)
    return ok and state or "unknown"
end

local function scanOneWorkAssignItem(items, i, work, idState, fixedByPal)
    local elem = unwrapParam(items[i])
    local wa = elem and elem.WorkAssign
    if not isValid(wa) then return false end
    local assigned = wa:IsAssigned()
    if type(assigned) ~= "boolean" then return false end
    if not assigned then return end
    local fixed = wa:IsFixed()
    if type(fixed) ~= "boolean" then return false end
    if not fixed then return end
    local idObj = (wa.GetAssignedIndividualId and wa:GetAssignedIndividualId()) or wa.AssignedIndividualId
    local instKey = idObj and guidHex(idObj.InstanceId)
    if not instKey then return false end
    if not idState.resolved then
        idState.resolved = true
        local okWk, wk = pcall(readWorkIdHex, work)
        if okWk then idState.workKey = wk end
    end
    fixedByPal[instKey] = idState.workKey or ""
end

local function scanOneWorkBase(work, campById, fixedByPal)
    if not isValid(work) then return end
    local okBc, workCampHex = pcall(readWorkCampHex, work)
    if okBc and workCampHex and not campById[workCampHex] then return end
    local rep = work.AssignRepInfoArray
    if not rep then return end
    local items = rep.Items
    if not items then return false end
    local idState = { resolved = false, workKey = nil }
    local complete = #items <= 16
    for i = 1, math.min(#items, 16) do
        local ok, read = pcall(scanOneWorkAssignItem, items, i, work, idState, fixedByPal)
        if not ok or read == false then complete = false end
    end
    return complete
end

local function readSlotContainerHex(save)
    local cid = save and save.SlotId and save.SlotId.ContainerId
    return cid and guidHex(cid.ID) or nil
end

local function readIndivBaseCampHex(indiv)
    local rawBc = indiv.BaseCampId or (indiv.GetBaseCampId and indiv:GetBaseCampId())
    return guidHex(rawBc)
end

local function readExpeditionState(indiv)
    if not indiv.IsAssignedToExpedition then return false end -- older builds
    return indiv:IsAssignedToExpedition()
end

local function checkIsOtomo(indiv)
    local actor = indiv.IndividualActor
    local cpc = isValid(actor) and actor.CharacterParameterComponent or nil
    return isValid(cpc) and cpc.IsOtomo and cpc:IsOtomo() == true
end

local function readIndivId(indiv) return indiv.IndividualId or (indiv.GetPalId and indiv:GetPalId()) end
local function readCharacterId(indiv, save)
    return (save and toNameStr(save.CharacterID)) or (indiv.GetCharacterID and toNameStr(indiv:GetCharacterID())) or nil
end
local function readNickName(save) return save and toNickStr(save.NickName) or nil end

local function readPassiveSkills(save, passives)
    local list = save and save.PassiveSkillList
    if not list then return end
    for i = 1, math.min(#list, 16) do
        local pName = toNameStr(list[i])
        if pName then passives[#passives + 1] = pName end
    end
end

local function readDisabledSuitabilities(save, disabled)
    local offList = save and save.WorkSuitabilityOptionInfo and save.WorkSuitabilityOptionInfo.OffWorkSuitabilityList
    if not offList then return end
    local complete = #offList <= 32
    for i = 1, math.min(#offList, 32) do
        local val = unwrapParam(offList[i])
        if not isFiniteNumber(val) then
            complete = false
        elseif val == math.floor(val) and val >= 1 and val <= 13 then
            disabled[val] = true
        end
    end
    return complete
end

local function readStomachRate(indiv, save)
    if indiv.GetFullStomachRate then return indiv:GetFullStomachRate() end
    if save and isFiniteNumber(save.FullStomach) and isFiniteNumber(save.MaxFullStomach) and save.MaxFullStomach > 0 then
        return save.FullStomach / save.MaxFullStomach
    end
    return nil
end

local function readIsNocturnal(indiv)
    return (indiv.IsNocturnal and indiv:IsNocturnal() == true)
        or (indiv.IsNightOwl and indiv:IsNightOwl() == true)
end

local function normalizedSuitRank(value)
    if not isFiniteNumber(value) or value < 0 or value ~= math.floor(value) then return nil end
    return math.min(10, value)
end

function M.readWorkRanks(indiv, assignedSuit)
    local ranks, known, base, bulk = {}, {}, {}, nil
    local function readBulk()
        if bulk then return bulk end
        bulk = {}
        local ok, native = pcall(function() return indiv:GetWorkSuitabilityRanksWithCharacterRank() end)
        if not ok or not native then return bulk end
        local function add(k, v)
            local suit, rank = unwrapParam(k), normalizedSuitRank(unwrapParam(v))
            if type(suit) == "number" and suit >= 1 and suit <= 13 and rank ~= nil then bulk[suit] = rank end
        end
        local iterated = pcall(function() native:ForEach(add) end)
        if not iterated and type(native) == "table" then
            for k, v in pairs(native) do add(k, v) end
        end
        return bulk
    end
    for suit = 1, 13 do
        local ok, raw = pcall(callGetSuitRank, indiv, suit)
        local rank = ok and normalizedSuitRank(raw) or nil
        if rank == nil or (rank == 0 and suit == assignedSuit) then
            rank = readBulk()[suit] or rank
        end
        if rank ~= nil then
            known[suit] = true
            if rank > 0 then ranks[suit] = rank end
        else
            local okBase, rawBase = pcall(function() return indiv:GetWorkSuitabilityRank(suit) end)
            local baseRank = okBase and normalizedSuitRank(rawBase) or nil
            if baseRank and baseRank > 0 then base[suit] = baseRank end
        end
    end
    return ranks, known, base
end

local function scanOneWorker(indiv, campByContainerId, campById, fixedByPal, acc)
    if not isValid(indiv) then return end
    local save = indiv.SaveParameter
    if save and save.IsPlayer == true then return end

    local okSlot, slotContainerHex = pcall(readSlotContainerHex, save)
    if not okSlot then slotContainerHex = nil end
    local campKey = slotContainerHex and campByContainerId[slotContainerHex] or nil
    if not campKey and (not slotContainerHex or next(campByContainerId) == nil) then
        local okBc, bcHex = pcall(readIndivBaseCampHex, indiv)
        if okBc and bcHex and campById[bcHex] then campKey = bcHex end
    end
    if not campKey then return end

    local okExp, onExpedition = pcall(readExpeditionState, indiv)
    if okExp and onExpedition == true then return end

    local okOtomo, isOtomo = pcall(checkIsOtomo, indiv)
    if okOtomo and isOtomo == true then return end

    local okId, rawId = pcall(readIndivId, indiv)
    local instKey = okId and rawId and guidHex(rawId.InstanceId) or nil
    if not instKey or acc.seenPal[instKey] then return end
    acc.seenPal[instKey] = true

    local palIdTable = {
        PlayerUId = copyGuidRaw(rawId.PlayerUId),
        InstanceId = copyGuidRaw(rawId.InstanceId),
        DebugName = "",
    }

    local okChar, characterId = pcall(readCharacterId, indiv, save)
    characterId = (okChar and characterId) or "Unknown"

    local okNick, nick = pcall(readNickName, save)
    if not okNick then nick = nil end

    local currentSuitability = 0
    local okSuit, rawSuit = pcall(readPalField, indiv, save, "GetCurrentWorkSuitability", "CurrentWorkSuitability")
    if okSuit and isFiniteNumber(rawSuit) then
        local iv = math.floor(rawSuit)
        if iv == rawSuit and iv >= 0 and iv <= 13 then currentSuitability = iv end
    end
    local suitabilities, suitabilityKnown, baseSuitabilities = M.readWorkRanks(indiv, currentSuitability)
    local craftSpeeds = {}
    for suit in pairs(suitabilities) do
        local okSpd, spd = pcall(callGetCraftSpeed, indiv, suit)
        if okSpd and isFiniteNumber(spd) then craftSpeeds[suit] = math.max(0, math.min(100000, spd)) end
    end

    local passives, disabled = {}, {}
    pcall(readPassiveSkills, save, passives)
    local okDisabled, disabledRead = pcall(readDisabledSuitabilities, save, disabled)

    local okSan, rawSan = pcall(readPalField, indiv, save, "GetSanityValue", "SanityValue")
    local sanity = (okSan and isFiniteNumber(rawSan)) and math.max(0, math.min(100, rawSan)) or 100

    local okStom, rawStom = pcall(readStomachRate, indiv, save)
    local stomachRate = (okStom and isFiniteNumber(rawStom)) and math.max(0, math.min(1, rawStom)) or 1.0

    local okSick, rawSick = pcall(readPalField, indiv, save, "GetWorkerSick", "WorkerSick")
    local sickType = (okSick and isFiniteNumber(rawSick) and rawSick >= 0) and math.floor(rawSick) or 0

    local okSlp, rawSlp = pcall(readPalField, indiv, nil, "IsSleeping", nil)
    local sleeping = okSlp and rawSlp == true

    local okDead, rawDead = pcall(readPalField, indiv, nil, "IsDead", nil)
    local dead = okDead and rawDead == true

    local okNoc, rawNoc = pcall(readIsNocturnal, indiv)
    local nocturnal = okNoc and rawNoc == true

    local fixedEntry = fixedByPal[instKey]
    local pal = {
        instKey = instKey,
        palIdTable = palIdTable,
        camp = campKey,
        characterId = characterId,
        name = nick or characterId,
        hasCustomNick = (nick ~= nil),
        suitabilities = suitabilities,
        suitabilityKnown = suitabilityKnown,
        baseSuitabilities = baseSuitabilities,
        craftSpeeds = craftSpeeds,
        passives = passives,
        disabled = disabled,
        -- Retain the worker for existing assignments; a failed read is not permission to dispatch.
        dispatchUnknown = not okExp or onExpedition ~= false or not okDisabled or disabledRead == false,
        sanity = sanity,
        stomachRate = stomachRate,
        sickType = sickType,
        sick = sickType ~= 0,
        sleeping = sleeping,
        dead = dead,
        nocturnal = nocturnal,
        currentSuitability = currentSuitability,
        isFixed = fixedEntry ~= nil,
        fixedWorkId = (type(fixedEntry) == "string" and fixedEntry ~= "") and fixedEntry or nil,
    }

    local list = acc.camps[campKey]
    if not list then list = {}; acc.camps[campKey] = list end
    list[#list + 1] = pal
    acc.ownedSpecies[characterId] = (acc.ownedSpecies[characterId] or 0) + 1
    acc.totalWorkers = acc.totalWorkers + 1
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
            pcall(scanOneDirector, dir, campById, campByContainerId)
        end
    end

    -- 2. Scan UPalWorkBase.AssignRepInfoArray.Items (up to 16 per work) for fixed assignments
    local fixedByPal = {}
    local okWorks, works = pcall(FindAllOf, "PalWorkBase")
    if okWorks and type(works) == "table" then
        for _, work in ipairs(works) do
            local ok, complete = pcall(scanOneWorkBase, work, campById, fixedByPal)
            if not ok or complete == false then result.fixedScanIncomplete = true end
        end
    else
        result.fixedScanIncomplete = true
    end

    -- 3. Enumerate UPalIndividualCharacterParameter and join with campByContainerId
    local acc = { camps = {}, ownedSpecies = {}, seenPal = {}, totalWorkers = 0 }
    local okParams, params = pcall(FindAllOf, "PalIndividualCharacterParameter")
    if okParams and type(params) == "table" then
        for _, indiv in ipairs(params) do
            pcall(scanOneWorker, indiv, campByContainerId, campById, fixedByPal, acc)
        end
    end

    for _, list in pairs(acc.camps) do
        table.sort(list, cmpByInstKey)
    end

    result.camps = acc.camps
    result.ownedSpecies = acc.ownedSpecies
    result.totalWorkers = acc.totalWorkers
    result.readable = acc.totalWorkers > 0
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
