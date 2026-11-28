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

-- Strictly safe read-only degraded mode:
-- Never traverses WorkerDirector.CharacterContainer, PalPlayerDataPalStorage.TargetContainer,
-- slot:GetHandle(), TryGetIndividualParameter(), or MonsterParameterDataTable:ForEachRow,
-- all of which are known native C++ crash vectors in UE4SS / Palworld.
-- playerLevel is intentionally left nil to avoid touching CharacterParameterComponent /
-- IndividualParameter UObjects; callers fall back cleanly to the verified baselineSpecies catalog.
function M.scan(context, snapshot)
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

return M
