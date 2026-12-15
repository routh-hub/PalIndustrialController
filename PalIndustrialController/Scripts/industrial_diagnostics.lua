-- Pure Lua 5.4 diagnostics, candidate search, exception tracing, review modal,
-- and v1.0.0 Progressive Disclosure Demand Inspector view-model builder.
-- Zero coroutines, zero global variable leaks, pure dependency injection.

local okI18n, defaultI18n = pcall(require, "industrial_i18n")
if not okI18n or type(defaultI18n) ~= "table" then
    defaultI18n = nil
end

local okGoal, defaultGoalMod = pcall(require, "industrial_goal")
if not okGoal or type(defaultGoalMod) ~= "table" then
    defaultGoalMod = nil
end

local okPlanner, defaultPlanner = pcall(require, "industrial_planner")
if not okPlanner or type(defaultPlanner) ~= "table" then
    defaultPlanner = nil
end

local journal = require("industrial_journal")
local util = require("industrial_util")

local M = {}

local SUITABILITY_NAMES_EN = {
    [1] = "Kindling",
    [2] = "Watering",
    [3] = "Planting",
    [4] = "Generating Electricity",
    [5] = "Handiwork",
    [6] = "Gathering",
    [7] = "Lumbering",
    [8] = "Mining",
    [9] = "Oil Extraction",
    [10] = "Medicine Production",
    [11] = "Cooling",
    [12] = "Transporting",
    [13] = "Farming",
}

local baselinePalNameCache = setmetatable({}, { __mode = "k" })

local function resolveLangAndEn(langOrEn, cfg)
    if type(langOrEn) == "boolean" then
        return langOrEn and "en-US" or "zh-CN", langOrEn
    elseif type(langOrEn) == "string" and langOrEn ~= "" then
        return langOrEn, langOrEn == "en-US"
    end
    local lang = (type(cfg) == "table" and cfg.language) or "zh-CN"
    return lang, lang == "en-US"
end

local function isSnapshotLike(tbl)
    if type(tbl) ~= "table" then return false end
    return tbl.stations ~= nil or tbl.camps ~= nil or tbl.campById ~= nil
        or tbl.expeditions ~= nil or tbl.stationIds ~= nil or tbl.stock ~= nil
        or tbl.gatherers ~= nil or tbl.ranches ~= nil
end

local function getSnap(deps, explicitSnap)
    if explicitSnap ~= nil then return explicitSnap end
    if type(deps) ~= "table" then return nil end
    if type(deps.getSnapshot) == "function" then return deps.getSnapshot() end
    return deps.snapshot
end

local function getBlocked(deps)
    if type(deps) ~= "table" then return nil end
    if type(deps.isBlocked) == "function" then return deps.isBlocked() end
    return deps.blocked
end

local function getAutomation(deps)
    if type(deps) ~= "table" then return false end
    if type(deps.isAutomationActive) == "function" then return deps.isAutomationActive() == true end
    return deps.automation == true
end

local function getGoalMod(deps)
    if type(deps) == "table" and type(deps.goalMod) == "table" then
        return deps.goalMod
    end
    return defaultGoalMod
end

local function getI18n(deps)
    if type(deps) == "table" and type(deps.i18n) == "table" then
        return deps.i18n
    end
    return defaultI18n
end

local function getPlanner(deps)
    if type(deps) == "table" and type(deps.planner) == "table" then
        return deps.planner
    end
    return defaultPlanner
end

local function translate(deps, key, langOrEn)
    if type(deps) == "table" and type(deps.t) == "function" and langOrEn == nil then
        return deps.t(key)
    end
    local lang = select(1, resolveLangAndEn(langOrEn, type(deps) == "table" and deps.cfg or nil))
    local i18nMod = getI18n(deps)
    if i18nMod and type(i18nMod.t) == "function" then
        return i18nMod.t(lang, key)
    end
    return key
end

local function isRemoteDispatchEnabled(deps)
    if type(deps) == "table" and type(deps.isRemoteDispatchEnabled) == "function" then
        return deps.isRemoteDispatchEnabled() == true
    end
    local cfg = type(deps) == "table" and deps.cfg or nil
    if type(cfg) == "table" then
        if cfg.remoteDispatch ~= nil then return cfg.remoteDispatch == true end
        return cfg.experimentalRemoteDispatch ~= false
    end
    return true
end

local function resolveItemLabel(deps, context, item)
    if item == nil then return "" end
    if type(deps) == "table" then
        if type(deps.itemLabel) == "function" then
            return deps.itemLabel(context, item)
        end
        if type(deps.changedLabels) == "table" and deps.changedLabels[item] then
            return deps.changedLabels[item]
        end
        if type(deps.game) == "table" and type(deps.game.itemLabel) == "function" then
            local lbl = deps.game.itemLabel(context, item)
            if type(deps.changedLabels) == "table" then
                deps.changedLabels[item] = lbl
            end
            return lbl
        end
    end
    return tostring(item)
end

local function resolveSafeCampLabel(deps, snap, campId, langOrEn)
    local lang, en = resolveLangAndEn(langOrEn, type(deps) == "table" and deps.cfg or nil)
    if not campId then return en and "Unknown base" or "未知据点" end
    if type(deps) == "table" and type(deps.safeCampLabel) == "function" then
        return deps.safeCampLabel(snap, campId)
    end
    local dash = type(deps) == "table" and deps.dashboard or nil
    if snap and snap.campById and dash and type(dash.campLabel) == "function" then
        return dash.campLabel(snap, campId, lang)
    end
    if snap and snap.campById and type(snap.campById[campId]) == "table" and snap.campById[campId].name then
        return tostring(snap.campById[campId].name)
    end
    return tostring(campId):sub(1, 6)
end

local function suitabilityLabel(deps, suitId, en)
    if not suitId then return nil end
    if en then return SUITABILITY_NAMES_EN[suitId] end
    local wf = type(deps) == "table" and deps.workforce or nil
    return (wf and type(wf.suitabilityNames) == "table" and wf.suitabilityNames[suitId]) or nil
end

local function resolveSuitability(snap, suitId, stationId, itemId)
    if suitId then return suitId end
    if stationId and snap and snap.stationIds and snap.stationIds[stationId] then
        local st = snap.stationIds[stationId]
        if st and st.workSuitability then return st.workSuitability end
    end
    if itemId and snap then
        for _, st in ipairs(snap.stations or {}) do
            if st.queueItem == itemId and st.workSuitability then
                return st.workSuitability
            end
        end
        for _, st in ipairs(snap.stations or {}) do
            if st.workSuitability and type(st.recipes) == "table" then
                for rid in pairs(st.recipes) do
                    local rec = snap.recipes and snap.recipes[rid]
                    if rec and rec.output == itemId then
                        return st.workSuitability
                    end
                end
            end
        end
        for _, g in ipairs(snap.gatherers or {}) do
            if g.productItem == itemId and g.workSuitability then
                return g.workSuitability
            end
        end
    end
    return nil
end

local function getBaselinePalName(deps, charId)
    if type(charId) ~= "string" or charId == "" then return nil end
    local wf = type(deps) == "table" and deps.workforce or nil
    if not wf or type(wf.baselineCatalog) ~= "function" then return nil end
    local cached = baselinePalNameCache[wf]
    if not cached then
        cached = {}
        for _, sp in ipairs(wf.baselineCatalog() or {}) do
            if sp.id and sp.name then
                cached[sp.id] = sp.name
            end
        end
        baselinePalNameCache[wf] = cached
    end
    if cached[charId] then return cached[charId] end
    local clean = charId:gsub("^[Bb][Oo][Ss][Ss]_", "")
        :gsub("^[Pp][Rr][Ee][Dd][Aa][Tt][Oo][Rr]_", "")
        :gsub("^[Gg][Yy][Mm]_", "")
    return cached[clean]
end

local function palDisplayName(deps, context, pal, fallbackId)
    if pal and pal.hasCustomNick and type(pal.name) == "string" and pal.name ~= "" then
        return pal.name
    end
    local charId = (pal and pal.characterId) or fallbackId
    local game = type(deps) == "table" and deps.game or nil
    local cfg = type(deps) == "table" and deps.cfg or nil
    if type(charId) == "string" and charId ~= "" then
        local localized = game and type(game.palLabel) == "function" and game.palLabel(context, charId) or nil
        local cleanId = charId:gsub("^[Bb][Oo][Ss][Ss]_", "")
            :gsub("^[Pp][Rr][Ee][Dd][Aa][Tt][Oo][Rr]_", "")
            :gsub("^[Gg][Yy][Mm]_", "")
        if type(localized) == "string" and localized ~= "" and localized ~= charId and localized ~= cleanId then
            return localized
        end
        if ((cfg and cfg.language) or "zh-CN") == "zh-CN" then
            local baseName = getBaselinePalName(deps, charId)
            if baseName and baseName ~= "" then
                return baseName
            end
        end
        if pal and type(pal.name) == "string" and pal.name ~= "" then
            return pal.name
        end
        return charId
    end
    if pal and type(pal.name) == "string" and pal.name ~= "" then
        return pal.name
    end
    return tostring(fallbackId or "")
end

local function formatStrengthCompact(val)
    local n = tonumber(val) or 0
    if n >= 10000 then
        return ("%dk"):format(math.floor(n / 1000 + 0.5))
    elseif n >= 1000 then
        return ("%.1fk"):format(n / 1000)
    end
    return tostring(math.floor(n + 0.5))
end

local function buildSimOptions(deps, context, snap)
    if type(deps) == "table" and type(deps.buildSimOptions) == "function" then
        return deps.buildSimOptions(context, snap)
    end
    local cfg = type(deps) == "table" and deps.cfg or {}
    local hyst = cfg.goalHysteresisPct or 10
    local options = {
        maxBatch = 9999,
        unlimitedBatch = true,
        hysteresisPct = hyst,
        defaultHysteresisPct = hyst,
        runtime = type(deps) == "table" and deps.goalRuntime or nil,
        campRoles = cfg.campRoles,
        disabledStations = cfg.disabledStations,
    }
    if not isRemoteDispatchEnabled(deps) and context and context.currentCamp then
        options.onlyCamp = context.currentCamp
    end
    local dash = type(deps) == "table" and deps.dashboard or nil
    local p2 = type(deps) == "table" and deps.p2 or nil
    if dash and type(dash.getThroughput) == "function" and p2 and p2.telemetry then
        options.getThroughputFn = function(stId, recId, itemId)
            return dash.getThroughput(p2.telemetry, stId, recId, itemId)
        end
    end
    if p2 and p2.externalOccupied then
        options.externalOccupied = p2.externalOccupied
    end
    return options
end

local function readAvailableMaterial(matStock, campId, material)
    if type(matStock) == "function" then
        return matStock(campId, material) or 0
    elseif type(matStock) == "table" then
        if campId and type(matStock[campId]) == "table" and type(matStock[campId][material]) == "number" then
            return matStock[campId][material]
        end
        return tonumber(matStock[material]) or 0
    end
    return 0
end

function M.ensureSnapshotOutputIndex(snap)
    if not snap then return nil, nil end
    if snap.stationsByOutput and snap.gatherersByOutput then
        return snap.stationsByOutput, snap.gatherersByOutput
    end
    local byStation = {}
    for _, station in ipairs(snap.stations or {}) do
        for id in pairs(station.recipes or {}) do
            local recipe = snap.recipes and snap.recipes[id]
            if recipe and recipe.output then
                local list = byStation[recipe.output]
                if not list then
                    list = {}
                    byStation[recipe.output] = list
                end
                list[#list + 1] = { station = station, recipe = recipe }
            end
        end
    end
    local byGatherer = {}
    for _, gatherer in ipairs(snap.gatherers or {}) do
        if gatherer.productItem then
            local list = byGatherer[gatherer.productItem]
            if not list then
                list = {}
                byGatherer[gatherer.productItem] = list
            end
            list[#list + 1] = gatherer
        end
    end
    snap.stationsByOutput = byStation
    snap.gatherersByOutput = byGatherer
    return byStation, byGatherer
end

-- ============================================================================
-- 1. Candidate Status & P3.3 Cached Goal Candidate Search
-- ============================================================================

function M.candidateStatus(deps, item, availableMaterial, required, campId, currentCamp, ranchSupply)
    deps = type(deps) == "table" and deps or {}
    local snap = getSnap(deps)
    if not snap or snap.incomplete then
        return "blocked", translate(deps, "goal_state_syncing")
    end
    local cfg = deps.cfg or {}
    local en = cfg.language == "en-US"
    local blockedVal = getBlocked(deps)
    if blockedVal or (snap.manualReview and snap.manualReview[item]) or (snap.unknownPending and snap.unknownPending[item]) then
        return "blocked", en and "Production requires verification" or "生产需要先核验"
    end

    local availability = snap.recipeAvailability and snap.recipeAvailability[item]
    local ui = deps.ui or {}
    local scopeCamp = (type(campId) == "string" and campId ~= "") and campId or (ui.goalCampId or "*")
    local reqCount = type(required) == "number" and required or nil
    local goalMod = getGoalMod(deps)

    local pending = (goalMod and type(goalMod.campPending) == "function")
        and goalMod.campPending(snap, scopeCamp, item)
        or (snap.pending and snap.pending[item]) or 0
    if pending > 0 then
        local hasActiveQueueOrTransit = false
        if scopeCamp == "*" then
            hasActiveQueueOrTransit = ((snap.queued and snap.queued[item]) or 0) > 0
                or ((snap.inTransit and snap.inTransit[item]) or 0) > 0
        else
            for _, st in ipairs(snap.stations or {}) do
                if st.camp == scopeCamp and st.queueItem == item and ((st.queueCount or 0) > 0 or st.queueUnknown) then
                    hasActiveQueueOrTransit = true
                    break
                end
            end
            if not hasActiveQueueOrTransit and snap.inTransitByCamp and snap.inTransitByCamp[scopeCamp]
                and (snap.inTransitByCamp[scopeCamp][item] or 0) > 0 then
                hasActiveQueueOrTransit = true
            end
        end
        if not hasActiveQueueOrTransit then
            local hasUnblockedOutput, blockedReason = false, nil
            for _, st in ipairs(snap.stations or {}) do
                if (scopeCamp == "*" or st.camp == scopeCamp)
                    and st.outputItem == item and (st.outputCount or 0) > 0
                    and (st.queueCount or 0) == 0 and not st.queueUnknown then
                    if st.collectBlockedReason then
                        blockedReason = blockedReason or st.collectBlockedReason
                    elseif st.canTransportOut == false then
                        local awaitEntry = util.awaitingEntryForStation(snap, st.id)
                        local isTracked = (awaitEntry ~= nil and (type(awaitEntry) ~= "table" or awaitEntry.item == nil or awaitEntry.item == item))
                            or (util.awaitingStationFor(snap, item, st.camp) == st.id)
                            or (snap.awaiting and snap.awaiting[item] == st.id)
                        if not isTracked then
                            blockedReason = blockedReason or (en and "Manual output (transport off)" or "残留未开启搬运的成品")
                        else
                            hasUnblockedOutput = true
                        end
                    else
                        hasUnblockedOutput = true
                    end
                end
            end
            if blockedReason and not hasUnblockedOutput then
                return "blocked", en
                    and ("Station output blocked: " .. tostring(blockedReason))
                    or ("设备产出槽无法入箱：" .. tostring(blockedReason))
            end
        end
        return "producing"
    end

    if availability and not availability.unlocked then
        return "blocked", en and "Recipe technology is locked" or "配方科技未解锁"
    end

    local stationsByOutput, gatherersByOutput = M.ensureSnapshotOutputIndex(snap)
    local found = false
    local disabledStationFound = false
    local unavailableStationReason
    local remoteEnabled = isRemoteDispatchEnabled(deps)
    local stationEntries = stationsByOutput and stationsByOutput[item]
    if stationEntries then
        for _, entry in ipairs(stationEntries) do
            local station = entry.station
            local recipe = entry.recipe
            local disabled = cfg.disabledStations and cfg.disabledStations[station.id]
            if disabled then
                disabledStationFound = true
            elseif not remoteEnabled and station.camp ~= currentCamp then
                unavailableStationReason = unavailableStationReason or
                    (en and "Enter a base with a compatible facility" or "请进入有兼容设施的据点")
            elseif station.energyRequired and station.energyWaiting then
                unavailableStationReason = en and "Compatible facility lacks power" or "兼容生产设施缺电"
            elseif station.cannotApproach then
                unavailableStationReason = en and "Pals cannot reach the facility" or "帕鲁无法接近生产设施"
            elseif (station.outputCount or 0) > 0 and (station.queueCount or 0) == 0
                and not station.queueUnknown and station.collectBlockedReason then
                unavailableStationReason = en
                    and ("Station output blocked: " .. tostring(station.collectBlockedReason))
                    or ("设备产出槽无法入箱：" .. tostring(station.collectBlockedReason))
            else
                found = true
                local recCount = (recipe and recipe.count and recipe.count > 0) and recipe.count or 1
                local batches = math.max(1, math.ceil((reqCount or recCount) / recCount))
                local enough = true
                for material, units in pairs((recipe and recipe.materials) or {}) do
                    if readAvailableMaterial(availableMaterial, station.camp, material) < units * batches then
                        enough = false
                        break
                    end
                end
                if enough then return "ready" end
            end
        end
    end
    if found then return "materials" end
    if unavailableStationReason then return "blocked", unavailableStationReason end
    if disabledStationFound then
        return "blocked", en and "Compatible station is disabled" or "兼容生产设施已被手动禁用"
    end

    local gathererReason, gathererRank = nil, 99
    local gathererEntries = gatherersByOutput and gatherersByOutput[item]
    if gathererEntries then
        for _, gatherer in ipairs(gathererEntries) do
            local disabled = cfg.disabledStations and cfg.disabledStations[gatherer.id]
            local noEnergy = gatherer.energyRequired and gatherer.energyWaiting
            local noPath = gatherer.cannotApproach
            local isFarmGrowup = gatherer.kind == "farm" and gatherer.cropState == 3
            local isFarmNoSelect = gatherer.kind == "farm" and gatherer.cropState == 1
            local unworkable = not isFarmGrowup and (isFarmNoSelect or gatherer.isWorkable == false)
            if not disabled and not noEnergy and not noPath and not unworkable then
                return "materials"
            end
            local rank, reason
            if disabled then
                rank, reason = 3, en and "Gathering facility is disabled" or "采集设施已被手动禁用"
            elseif noEnergy then
                rank, reason = 1, en and "Gathering facility lacks power" or "采集设施缺电，等待供电恢复"
            elseif noPath then
                rank, reason = 2, en and "Pals cannot reach gathering facility" or "帕鲁无法接近采集设施，请检查路径"
            elseif isFarmNoSelect then
                rank, reason = 4, en and "Plantation has no crop selected" or "农田尚未选定作物"
            else
                rank, reason = 4, en and "Gathering facility is not workable" or "采集设施当前不可作业"
            end
            if rank < gathererRank then
                gathererRank, gathererReason = rank, reason
            end
        end
    end

    if type(snap.ranches) == "table" and #snap.ranches > 0 then
        local rItems = ranchSupply
        local wf = deps.workforce
        if rItems == nil and wf and type(wf.ranchSupplyItems) == "function" then
            local conflicts = deps.detectedConflicts or {}
            local staffWf = (cfg.palAutoDispatch ~= false and #conflicts == 0) and deps.workforceSnapshot or nil
            local okR, computed = pcall(wf.ranchSupplyItems, snap, staffWf, cfg.disabledStations)
            if okR and type(computed) == "table" then rItems = computed end
        end
        if type(rItems) == "table" and rItems[item] then
            return "materials"
        end
        for _, ranch in ipairs(snap.ranches) do
            local disabled = cfg.disabledStations and cfg.disabledStations[ranch.id]
            if not disabled and not ranch.cannotApproach and not (ranch.energyRequired and ranch.energyWaiting)
                and ranch.producedItems and ranch.producedItems[item] then
                return "materials"
            end
        end
    end

    if gathererReason then
        return "blocked", gathererReason
    end
    if availability then
        return "blocked", en and "Compatible production facility unavailable" or "缺少可用生产设施"
    end
    return "blocked", en and "No automatic supply known" or "暂无自动获取途径"
end

local function computeCandidateRanks(snap, goalList, goalCampId, goalMod)
    local items = {}
    for _, goal in ipairs(goalList or {}) do
        if goal.itemId then items[goal.itemId] = true end
    end
    for item in pairs((snap and snap.stock) or {}) do items[item] = true end
    for item in pairs((snap and snap.recipeCatalogByOutput) or {}) do items[item] = true end
    for _, recipe in pairs((snap and snap.recipes) or {}) do
        if recipe.output then items[recipe.output] = true end
    end
    for _, gatherer in ipairs((snap and snap.gatherers) or {}) do
        if gatherer.productItem then items[gatherer.productItem] = true end
    end
    for item in pairs(items) do
        local stock = (goalMod and type(goalMod.campStock) == "function")
            and goalMod.campStock(snap, goalCampId, item)
            or ((snap and snap.stock and snap.stock[item]) or 0)
        local hasRecipe = (snap and snap.recipeAvailability and snap.recipeAvailability[item] ~= nil)
            or (snap and snap.recipesByOutput and snap.recipesByOutput[item] ~= nil)
        -- Prefer recipes first, then positive stock for items with the same search score.
        items[item] = (hasRecipe and 2 or 0) + (stock > 0 and 1 or 0)
    end
    return items
end

local function sameCandidateRanks(previous, current)
    if type(previous) ~= "table" or type(current) ~= "table" then return false end
    for item, rank in pairs(current) do
        if previous[item] ~= rank then return false end
    end
    for item in pairs(previous) do
        if current[item] == nil then return false end
    end
    return true
end

function M.findGoalCandidates(deps, context, needle, page, rowByItem, availableMaterial, ranchSupply)
    deps = type(deps) == "table" and deps or {}
    local snap = getSnap(deps)
    local cfg = deps.cfg or {}
    local ui = deps.ui or {}
    local goalList = deps.goalList or {}
    local goalCampId = ui.goalCampId or "*"
    local goalListVersion = deps.goalListVersion
    if goalListVersion == nil and type(deps.rt) == "table" then
        goalListVersion = deps.rt.goalListVersion
    end
    goalListVersion = goalListVersion or 0
    local goalMod = getGoalMod(deps)
    local planner = getPlanner(deps)

    local rawQuery = tostring(needle or "")
    local lang = cfg.language or "zh-CN"
    local searchScope = ui.goalSearchScope
    if searchScope ~= "item" and searchScope ~= "build" then searchScope = "all" end
    local buildCatalog = type(deps.buildCatalog) == "table" and deps.buildCatalog or nil
    local buildCount = buildCatalog and #buildCatalog or 0
    local cache = ui.candidateCache
    local sameScope = cache and cache.campId == goalCampId and cache.goalListVersion == goalListVersion
        and cache.searchScope == searchScope and cache.buildCount == buildCount
        and cache.buildCatalog == buildCatalog
    local ranks = (sameScope and cache.snapshot == snap) and cache.ranks
        or computeCandidateRanks(snap, goalList, goalCampId, goalMod)

    local matches
    if sameScope and cache.query == rawQuery and cache.language == lang
        and (cache.ranks == ranks or sameCandidateRanks(cache.ranks, ranks)) then
        cache.snapshot = snap
        matches = cache.matches
    else
        local trimmedQuery = rawQuery:match("^%s*(.-)%s*$")
        local normQuery = (trimmedQuery ~= "" and goalMod and type(goalMod.normalizeSearchQuery) == "function")
            and goalMod.normalizeSearchQuery(rawQuery) or nil
        local hasQuery = trimmedQuery ~= "" and (not normQuery or normQuery.compact ~= "")
        local useFuzzy = hasQuery and goalMod and type(goalMod.scoreSearchMatch) == "function"
        local lowerQ = trimmedQuery:lower()
        matches = {}
        if searchScope ~= "build" then
            for item, rank in pairs(ranks) do
                local name = resolveItemLabel(deps, context, item)
                local score = 1
                if hasQuery then
                    if useFuzzy then
                        score = goalMod.scoreSearchMatch(normQuery or rawQuery, name, item) or 0
                    else
                        local nl, il = name:lower(), item:lower()
                        if nl == lowerQ or il == lowerQ then
                            score = 100
                        elseif nl:find(lowerQ, 1, true) or il:find(lowerQ, 1, true) then
                            score = 60
                        else
                            score = 0
                        end
                    end
                end
                if score > 0 then
                    matches[#matches + 1] = {
                        id = item, kind = "item", label = name, rank = rank, score = score,
                    }
                end
            end
        end
        if searchScope ~= "item" and buildCatalog then
            for _, entry in ipairs(buildCatalog) do
                if type(entry) == "table" and type(entry.buildId) == "string" and entry.buildId ~= "" then
                    local bid = entry.buildId
                    local name = (type(entry.label) == "string" and entry.label ~= "") and entry.label or bid
                    local mid = type(entry.mapObjectId) == "string" and entry.mapObjectId or ""
                    local score = 1
                    if hasQuery then
                        if useFuzzy then
                            local s1 = goalMod.scoreSearchMatch(normQuery or rawQuery, name, bid) or 0
                            local s2 = (mid ~= "" and mid ~= bid)
                                and (goalMod.scoreSearchMatch(normQuery or rawQuery, name, mid) or 0) or 0
                            score = math.max(s1, s2)
                        else
                            local nl, bl, ml = name:lower(), bid:lower(), mid:lower()
                            if nl == lowerQ or bl == lowerQ or (ml ~= "" and ml == lowerQ) then
                                score = 100
                            elseif nl:find(lowerQ, 1, true) or bl:find(lowerQ, 1, true)
                                or (ml ~= "" and ml:find(lowerQ, 1, true)) then
                                score = 60
                            else
                                score = 0
                            end
                        end
                    end
                    if score > 0 then
                        -- In "all" mode without a query, keep items above buildings; with a query or in "build" mode,
                        -- matched buildings surface naturally by match score and unlock state.
                        local bRank = (searchScope == "build" or hasQuery)
                            and (entry.unlocked == true and 4 or 1)
                            or (entry.unlocked == true and 0 or -1)
                        matches[#matches + 1] = {
                            id = "build:" .. bid,
                            kind = "build",
                            buildId = bid,
                            label = name,
                            isMod = entry.isMod == true,
                            unlocked = entry.unlocked == true,
                            category = entry.category,
                            entry = entry,
                            rank = bRank,
                            score = score,
                        }
                    end
                end
            end
        end
        table.sort(matches, function(a, b)
            if a.score ~= b.score then return a.score > b.score end
            if a.rank ~= b.rank then return a.rank > b.rank end
            return a.label < b.label or (a.label == b.label and a.id < b.id)
        end)
        local baseCounts = {}
        for _, m in ipairs(matches) do
            local key = (m.kind or "item") .. ":" .. m.label
            baseCounts[key] = (baseCounts[key] or 0) + 1
        end
        for _, m in ipairs(matches) do
            local key = (m.kind or "item") .. ":" .. m.label
            if (baseCounts[key] or 0) > 1 then
                m.label = m.label .. " · " .. (m.buildId or m.id)
            end
        end
        ui.candidateCache = {
            snapshot = snap,
            ranks = ranks,
            campId = goalCampId,
            searchScope = searchScope,
            buildCatalog = buildCatalog,
            buildCount = buildCount,
            query = rawQuery,
            goalListVersion = goalListVersion,
            language = lang,
            matches = matches,
        }
    end

    local perPage = 4
    local total = #matches
    local pages = math.max(1, math.ceil(total / perPage))
    local p = math.max(1, math.min(tonumber(page) or 1, pages))
    local firstIdx = (p - 1) * perPage + 1
    local lastIdx = math.min(p * perPage, total)
    local out = {}
    local matStock = availableMaterial or (snap and planner and type(planner.materialStock) == "function"
        and planner.materialStock(snap, goalList))
    local curCamp = type(context) == "table" and context.currentCamp or nil
    local buildCampId = (goalCampId ~= "*" and snap and snap.campById and snap.campById[goalCampId]) and goalCampId
        or (curCamp and snap and snap.campById and snap.campById[curCamp] and curCamp)
        or (snap and snap.camps and snap.camps[1] and snap.camps[1].id)
        or nil
    local sharedOn = (cfg.sharedBaseStorage ~= false)
    for i = firstIdx, lastIdx do
        local m = matches[i]
        if m.kind == "build" then
            local entry = m.entry
            local unlocked = (entry ~= nil) and (entry.unlocked == true) or (entry == nil and m.unlocked == true)
            local canAfford = false
            if unlocked and entry and type(deps.checkBuildMaterials) == "function" then
                local okM, aff = pcall(deps.checkBuildMaterials, snap, buildCampId, entry, sharedOn)
                if okM then canAfford = (aff == true) end
            end
            local bStatus = (not unlocked) and "blocked" or (canAfford and "ready" or "materials")
            out[#out + 1] = {
                id = m.id,
                kind = "build",
                buildId = m.buildId,
                label = m.label,
                isMod = m.isMod == true,
                unlocked = unlocked,
                canAfford = canAfford,
                status = bStatus,
            }
        else
            local item = m.id
            local liveStock = (goalMod and type(goalMod.campStock) == "function")
                and goalMod.campStock(snap, goalCampId, item)
                or ((snap and snap.stock and snap.stock[item]) or 0)
            local liveHasRecipe = (snap and snap.recipeAvailability and snap.recipeAvailability[item] ~= nil)
                or (snap and snap.recipesByOutput and snap.recipesByOutput[item] ~= nil) or false
            local pend = (goalMod and type(goalMod.campPending) == "function")
                and goalMod.campPending(snap, goalCampId, item)
                or ((snap and snap.pending and snap.pending[item]) or 0)
            local status, reason = M.candidateStatus(deps, item, matStock, nil, nil, curCamp, ranchSupply)
            local matchedRow = rowByItem and rowByItem[item]
            if matchedRow and matchedRow.productionStatus then
                status = matchedRow.productionStatus
                reason = matchedRow.exception and matchedRow.exception.message or reason
            end
            out[#out + 1] = {
                id = item,
                kind = "item",
                label = m.label,
                stock = liveStock,
                hasRecipe = liveHasRecipe,
                status = status,
                reason = reason,
                pending = pend,
            }
        end
    end
    return out, p, pages, total
end

-- ============================================================================
-- 2. Dispatched Pals & Expedition Summaries

local function expeditionAutoCollecting(deps, expedition)
    local cfg = deps.cfg or {}
    return cfg.experimentalAutoExpedition == true and deps.automation == true and not deps.blocked
        and not (expedition and cfg.disabledStations and cfg.disabledStations[expedition.id])
end
-- ============================================================================

local function resolveDispatchView(deps, arg1, arg2, arg3)
    local snap, context, language
    if isSnapshotLike(arg1) then
        snap = arg1
        if type(arg2) == "boolean" or type(arg2) == "string" then
            context, language = deps.context, arg2
        else
            context, language = arg2 or deps.context, arg3
        end
    else
        context, snap, language = arg1 or deps.context, getSnap(deps), arg2
    end
    return snap, context, select(2, resolveLangAndEn(language, deps.cfg))
end

function M.buildDispatchedPals(deps, arg1, arg2, arg3)
    deps = type(deps) == "table" and deps or {}
    local snap, context, en = resolveDispatchView(deps, arg1, arg2, arg3)

    local game = deps.game or {}
    local workforceSnapshot = deps.workforceSnapshot
    local modManagedPals = deps.modManagedPals or {}
    local out, seen = {}, {}

    if snap and type(snap.expeditions) == "table" then
        for _, e in ipairs(snap.expeditions) do
            if #out >= 4 then break end
            if e.state == 2 or e.state == 3 then
                local count = tonumber(e.assignedCount) or 0
                if count <= 0 and type(e.assignedPals) == "table" then
                    count = #e.assignedPals
                end
                local nameText
                if e.state == 3 then
                    if count > 0 then
                        nameText = (en and "Exp. Done (%d)" or "远征完成 (%d只)"):format(count)
                    else
                        nameText = en and "Exp. Done" or "远征完成"
                    end
                else
                    if count > 0 then
                        nameText = (en and "Expedition (%d)" or "远征队 (%d只)"):format(count)
                    else
                        nameText = en and "Expedition" or "远征队"
                    end
                end
                local missionName = (e.targetMissionId and game.missionLabel and game.missionLabel(context, e.targetMissionId))
                    or e.targetMissionId or (en and "Expedition" or "远征")
                local previewSuffix = nil
                if type(e.assignedPals) == "table" and #e.assignedPals > 0 then
                    local firstRaw = type(e.assignedPals[1]) == "table" and e.assignedPals[1].name or e.assignedPals[1]
                    if type(firstRaw) == "string" and firstRaw ~= "" then
                        local firstName = (not en and getBaselinePalName(deps, firstRaw)) or firstRaw
                        if count > 1 or #e.assignedPals > 1 then
                            previewSuffix = en and (firstName .. " +") or (firstName .. "等")
                        else
                            previewSuffix = firstName
                        end
                    end
                end
                if not previewSuffix and (tonumber(e.totalStrength) or 0) > 0 then
                    previewSuffix = (en and "PWR %s" or "战力%s"):format(formatStrengthCompact(e.totalStrength))
                end
                local targetText = previewSuffix and (missionName .. " · " .. previewSuffix) or missionName
                local stateText
                if e.state == 3 then
                    if expeditionAutoCollecting(deps, e) then
                        stateText = en and "Auto-claim pending" or "等待自动入库"
                    else
                        stateText = en and "Rewards ready" or "待领取奖励"
                    end
                elseif type(e.remainSeconds) == "number" then
                    local mins = math.max(1, math.ceil(e.remainSeconds / 60))
                    if type(e.progress) == "number" then
                        local pct = math.max(0, math.min(100, math.floor(e.progress * 100 + 0.5)))
                        stateText = en and ("%dm · %d%%"):format(mins, pct) or ("剩 %d分 · %d%%"):format(mins, pct)
                    else
                        stateText = en and ("%dm"):format(mins) or ("剩 %d分"):format(mins)
                    end
                else
                    stateText = en and "Active" or "远征中"
                end
                out[#out + 1] = {
                    name = nameText,
                    target = targetText,
                    suitLabel = en and "Expedition" or "远征",
                    rank = nil,
                    sanity = nil,
                    stateLabel = stateText,
                    kind = "expedition",
                    expState = e.state,
                    assignedCount = count,
                    remainSeconds = e.remainSeconds,
                    progress = e.progress,
                }
            end
        end
    end

    local palLookup = {}
    if workforceSnapshot and workforceSnapshot.camps then
        for _, workers in pairs(workforceSnapshot.camps) do
            for _, pal in ipairs(workers) do
                if pal.instKey then palLookup[pal.instKey] = pal end
            end
        end
    end

    local function kindActiveLabel(kind)
        if kind == "build" then return en and "Building" or "建造中" end
        if kind == "gather" then return en and "Gathering" or "采集中" end
        if kind == "farm" then return en and "Farming" or "农作中" end
        if kind == "ranch" then return en and "Ranching" or "牧场中" end
        if kind == "power" then return en and "Powering" or "发电中" end
        return en and "Working" or "工作中"
    end

    local function stateStr(pal, kind)
        if not pal then return kindActiveLabel(kind) end
        if pal.dead then return en and "Incap" or "濒死" end
        if pal.sick == true or (type(pal.sickType) == "number" and pal.sickType > 0) then return en and "Sick" or "生病" end
        if pal.sanity and pal.sanity < 50 then return en and "Low SAN" or "低SAN" end
        if pal.sleeping and not pal.nocturnal then return en and "Sleeping" or "睡眠中" end
        return kindActiveLabel(kind)
    end

    local function knownSuit(suit)
        return type(suit) == "number" and suit >= 1 and suit <= 13 and suit == math.floor(suit) and suit or nil
    end
    local function readRank(pal, suit)
        local rank = pal and pal.suitabilities and suit and pal.suitabilities[suit]
        if type(rank) == "number" and rank >= 1 and rank <= 10 and rank == math.floor(rank) then return rank, "effective" end
        if pal and pal.suitabilityKnown and suit and pal.suitabilityKnown[suit] then return nil, "none" end
        local base = pal and pal.baseSuitabilities and suit and pal.baseSuitabilities[suit]
        if type(base) == "number" and base > 0 then return base, "base" end
        return nil, "unread"
    end
    local managedKeys = {}
    for k in pairs(modManagedPals) do managedKeys[#managedKeys + 1] = k end
    table.sort(managedKeys)
    for _, instKey in ipairs(managedKeys) do
        if #out >= 4 then break end
        local entry = modManagedPals[instKey]
        local pal = palLookup[instKey]
        local suit = knownSuit(entry.suit)
        local rank, rankSource = readRank(pal, suit)
        local sName = suitabilityLabel(deps, suit, en) or (en and "Work" or "作业")
        local targetText
        if entry.kind == "gather" or entry.kind == "farm" or entry.kind == "ranch" then
            local matLabel = entry.productItem and resolveItemLabel(deps, context, entry.productItem)
                or (entry.stationMasterId and game.stationLabel and game.stationLabel(context, entry.stationMasterId))
                or entry.stationMasterId
                or (entry.kind == "farm" and (en and "Plantation" or "农田")
                    or (entry.kind == "ranch" and (en and "Ranch" or "牧场")
                    or (en and "Gathering Pit" or "采集点")))
            local prefix = entry.kind == "farm" and (en and "Farm · %s" or "农作 · %s")
                or (entry.kind == "ranch" and (en and "Ranch · %s" or "牧场 · %s")
                or (en and "Gather · %s" or "采集 · %s"))
            targetText = prefix:format(matLabel)
        elseif entry.kind == "power" then
            local genLabel = (entry.stationMasterId and game.stationLabel and game.stationLabel(context, entry.stationMasterId))
                or entry.stationMasterId or (en and "Power Generator" or "发电机")
            targetText = (en and "Power · %s" or "发电 · %s"):format(genLabel)
        else
            local st = entry.stationId and snap and snap.stationIds and snap.stationIds[entry.stationId]
            local queueItem = st and st.queueItem
            if queueItem then
                targetText = resolveItemLabel(deps, context, queueItem)
            elseif entry.stationMasterId and game.stationLabel then
                targetText = game.stationLabel(context, entry.stationMasterId)
            else
                targetText = entry.stationMasterId or (en and "Station" or "设备")
            end
        end
        seen[instKey] = true
        local dispName
        if pal then
            dispName = palDisplayName(deps, context, pal, entry.characterId or entry.palName or instKey:sub(1, 8))
        elseif entry.characterId then
            dispName = palDisplayName(deps, context, nil, entry.characterId)
        else
            dispName = palDisplayName(deps, context, nil, entry.palName or instKey:sub(1, 8))
        end
        out[#out + 1] = {
            name = dispName,
            target = targetText,
            suitLabel = sName,
            rank = rank,
            rankUnknown = rankSource == "unread",
            rankSource = rankSource,
            sanity = pal and pal.sanity and math.floor(pal.sanity + 0.5) or 100,
            stateLabel = stateStr(pal, entry.kind),
            kind = entry.kind or "craft",
        }
    end

    if #out < 4 and snap and snap.stations then
        for _, st in ipairs(snap.stations) do
            if #out >= 4 then break end
            if not st.idle and (st.queueCount or 0) > 0 and type(st.assignedPalIds) == "table" then
                for pid in pairs(st.assignedPalIds) do
                    if #out >= 4 then break end
                    if not seen[pid] then
                        local pal = palLookup[pid]
                        if pal then
                            seen[pid] = true
                            local assigned = st.assignedPalSuitability and st.assignedPalSuitability[pid]
                            local suit = knownSuit(assigned) or knownSuit(st.workSuitability) or knownSuit(pal.currentSuitability)
                            local sName = suitabilityLabel(deps, suit, en) or (en and "Work" or "作业")
                            local rank, rankSource = readRank(pal, suit)
                            local itemText = st.queueItem and resolveItemLabel(deps, context, st.queueItem)
                                or (st.masterId and game.stationLabel and game.stationLabel(context, st.masterId))
                                or st.masterId or (en and "Crafting" or "生产")
                            out[#out + 1] = {
                                name = palDisplayName(deps, context, pal, pid:sub(1, 8)),
                                target = itemText,
                                suitLabel = sName,
                                rank = rank,
                                rankUnknown = rankSource == "unread",
                                rankSource = rankSource,
                                sanity = pal.sanity and math.floor(pal.sanity + 0.5) or 100,
                                stateLabel = stateStr(pal, "craft"),
                                kind = "craft",
                            }
                        end
                    end
                end
            end
        end
    end
    return out
end

function M.buildExpeditionSummary(deps, arg1, arg2, arg3)
    deps = type(deps) == "table" and deps or {}
    local snap, context, en = resolveDispatchView(deps, arg1, arg2, arg3)

    local exps = snap and snap.expeditions
    if type(exps) ~= "table" or #exps == 0 then return nil, nil end
    local game = deps.game or {}
    local ready, running, reward, autoReward, minRemain = 0, 0, 0, 0, nil
    local runningPals, singleRunning, singleReward = 0, nil, nil
    for _, e in ipairs(exps) do
        if e.state == 3 then
            reward = reward + 1
            if expeditionAutoCollecting(deps, e) then autoReward = autoReward + 1 end
            singleReward = e
        elseif e.state == 2 then
            running = running + 1
            singleRunning = e
            local cnt = tonumber(e.assignedCount) or (type(e.assignedPals) == "table" and #e.assignedPals or 0)
            runningPals = runningPals + cnt
            if type(e.remainSeconds) == "number" and e.remainSeconds >= 0 then
                if not minRemain or e.remainSeconds < minRemain then minRemain = e.remainSeconds end
            end
        elseif e.state == 1 then
            ready = ready + 1
        end
    end
    local function missionText(e)
        if not e or not e.targetMissionId then return nil end
        return (game.missionLabel and game.missionLabel(context, e.targetMissionId)) or e.targetMissionId
    end
    local parts = {}
    if reward > 0 then
        local mName = reward == 1 and missionText(singleReward) or nil
        if autoReward == reward then
            parts[#parts + 1] = (en and "%s awaiting auto-claim" or "%s 等待奖励入库"):format(mName or tostring(reward))
        else
            parts[#parts + 1] = (en and "%s rewards ready" or "%s 待领取奖励"):format(mName or tostring(reward))
        end
    end
    if running > 0 then
        local mins = minRemain and math.max(1, math.ceil(minRemain / 60)) or nil
        local mName = running == 1 and missionText(singleRunning) or nil
        if mName then
            local meta = {}
            if runningPals > 0 then
                meta[#meta + 1] = (en and "%d Pals" or "%d只"):format(runningPals)
            end
            if mins then
                meta[#meta + 1] = (en and "%dm" or "剩%d分"):format(mins)
            end
            if #meta > 0 then
                parts[#parts + 1] = ("%s (%s)"):format(mName, table.concat(meta, " · "))
            else
                parts[#parts + 1] = (en and "%s (active)" or "%s (远征中)"):format(mName)
            end
        elseif mins and runningPals > 0 then
            parts[#parts + 1] = (en and "%d active (%d Pals · %dm)" or "%d 远征中(%d只 · 约%d分)"):format(running, runningPals, mins)
        elseif mins then
            parts[#parts + 1] = (en and "%d active (%dm)" or "%d 远征中(约%d分)"):format(running, mins)
        elseif runningPals > 0 then
            parts[#parts + 1] = (en and "%d active (%d Pals)" or "%d 远征中(%d只)"):format(running, runningPals)
        else
            parts[#parts + 1] = (en and "%d active" or "%d 远征中"):format(running)
        end
    end
    if ready > 0 then parts[#parts + 1] = (en and "%d idle" or "%d 空闲"):format(ready) end
    if #parts == 0 then return nil, nil end
    local actionKind = ready > 0 and "start" or nil
    return (en and "Expedition: " or "远征：") .. table.concat(parts, " / "), actionKind
end

-- ============================================================================
-- 3. Resource Support & Root-Cause Exception Tracing
-- ============================================================================

function M.describeResourceSupport(deps, arg1, arg2, arg3)
    deps = type(deps) == "table" and deps or {}
    local snap, context, itemId, en
    if isSnapshotLike(arg1) then
        snap = arg1
        context = deps.context
        itemId = arg2
        en = select(2, resolveLangAndEn(arg3, deps.cfg))
    else
        context = arg1 or deps.context
        snap = getSnap(deps)
        itemId = arg2
        en = select(2, resolveLangAndEn(arg3, deps.cfg))
    end

    local cfg = deps.cfg or {}
    local rt = deps.rt or {}
    local automationActive = getAutomation(deps)

    local pits, activePits, pitSuitId = 0, 0, nil
    for _, g in ipairs((snap and snap.gatherers) or {}) do
        if g.productItem == itemId then
            pits = pits + 1
            if not pitSuitId and g.workSuitability then pitSuitId = g.workSuitability end
            if (g.assignedWorkers or 0) > 0 or (g.kind == "farm" and g.cropState == 3) then activePits = activePits + 1 end
        end
    end
    for _, r in ipairs((snap and snap.ranches) or {}) do
        if r.producedItems and r.producedItems[itemId] then
            pits = pits + 1
            if not pitSuitId then pitSuitId = 13 end
            if (r.assignedWorkers or 0) > 0 then activePits = activePits + 1 end
        end
    end
    local pitText
    if pits > 0 then
        if activePits > 0 then
            pitText = en and ("Local gathering pit found (%d/%d active); Pals are harvesting."):format(activePits, pits)
                or ("基地已有对应采集点（%d/%d 运行中），系统正在派帕鲁持续补采。"):format(activePits, pits)
        else
            pitText = en and ("Local gathering pit found (%d idle); Pal auto-dispatch will assign idle workers."):format(pits)
                or ("基地已有 %d 个对应采集点（当前空闲），开启帕鲁自动调度后会自动派闲置帕鲁采集。"):format(pits)
        end
    else
        pitText = en and "No local gathering pit produces this raw material in your bases."
            or "当前所有据点均未建造可产出该原料的采集/采矿设施。"
    end

    local exps = snap and snap.expeditions
    local expText, expStepHint
    if type(exps) ~= "table" or #exps == 0 then
        expText = en and "Auto-expedition skipped: no Pal Expedition Station built in your bases."
            or "未自动派远征原因：当前据点未建造帕鲁远征所。"
        expStepHint = en and "Build a Pal Expedition Station and unlock its destinations, or harvest/farm this material manually."
            or "建造帕鲁远征所并解锁对应目的地，或直接手动采集/讨伐获取。"
    else
        local ready, running, reward, minRemain = 0, 0, 0, nil
        local totalMissions, matchedMission, lockedMatched = 0, nil, false
        for _, e in ipairs(exps) do
            if e.state == 3 then
                reward = reward + 1
            elseif e.state == 2 then
                running = running + 1
                if type(e.remainSeconds) == "number" and e.remainSeconds > 0 then
                    if not minRemain or e.remainSeconds < minRemain then minRemain = e.remainSeconds end
                end
            elseif e.state == 1 then
                ready = ready + 1
            end
            if type(e.missions) == "table" and #e.missions > 0 then
                for _, m in ipairs(e.missions) do
                    local dropsItem = false
                    if itemId then
                        if type(m.rewards) == "table" and m.rewards[itemId] then
                            dropsItem = true
                        elseif type(m.rewardList) == "table" then
                            for _, rid in ipairs(m.rewardList) do
                                if rid == itemId then dropsItem = true; break end
                            end
                        end
                    end
                    if m.enabled ~= false then
                        totalMissions = totalMissions + 1
                        if dropsItem and not matchedMission then
                            matchedMission = m.id or m.missionId or true
                        end
                    elseif dropsItem then
                        lockedMatched = true
                    end
                end
            end
        end
        local itemStr = itemId and resolveItemLabel(deps, context, itemId) or (en and "this material" or "该材料")
        if reward > 0 and ready == 0 then
            expText = en and "An expedition has finished. The station can dispatch again when its rewards have been collected."
                or "远征已完成，奖励领完后可开始下一轮。"
            if expeditionAutoCollecting(deps) then
                expStepHint = en and "Rewards are moved automatically to available storage at the expedition base."
                    or "奖励会自动送入远征所所在据点有空间的仓库。"
            else
                expStepHint = en and "Claim at the station, or enable Auto-Expedition and resume automation."
                    or "可在原版远征所领取，或开启「远征自动」并继续运行。"
            end
        elseif lockedMatched and not matchedMission then
            expText = (en and "Auto-expedition skipped: an expedition destination drops %s, but it is still locked (unlock it first)."
                or "未自动派远征原因：存在可产出「%s」的远征目的地，但该目的地尚未解锁，系统无法自动派遣。"):format(itemStr)
            expStepHint = (en and "Unlock the required expedition destination first, or gather/farm %s manually."
                or "请先解锁产出「%s」的远征目的地，或直接手动采集/讨伐获取。"):format(itemStr)
        elseif totalMissions > 0 and not matchedMission then
            expText = (en and "Auto-expedition skipped: none of the %d unlocked expedition destinations drop %s (destination not unlocked yet, or not obtainable via expedition)."
                or "未自动派远征原因：当前已解锁的 %d 个远征目的地奖励中均不含「%s」（可能未解锁对应目的地，或该材料无法通过远征产出）。"):format(totalMissions, itemStr)
            expStepHint = (en and "Unlock a higher-tier expedition destination that drops %s, or gather/farm it manually."
                or "请先解锁可产出「%s」的远征目的地，或直接手动采集/讨伐获取。"):format(itemStr)
        elseif running > 0 and ready == 0 then
            local remStr = minRemain
                and ((en and " (~%dm left)" or "（约剩 %d 分钟）"):format(math.max(1, math.ceil(minRemain / 60))))
                or ""
            expText = (en and "Auto-expedition skipped: your Expedition Station is currently busy on another mission%s; it cannot launch a new one until that finishes and rewards are claimed."
                or "未自动派远征原因：远征所正在执行其他远征任务%s，需等当前任务结束并领奖后才能自动派遣。"):format(remStr)
            expStepHint = en and "Wait for the expedition to finish. With Auto-Expedition running, rewards go to base storage."
                or "等待当前远征完成。远征自动运行时，奖励会送入据点仓库。"
        elseif not cfg.experimentalAutoExpedition then
            expText = matchedMission
                and (en and "Auto-expedition skipped: a matching unlocked destination exists, but Auto-Expedition is OFF."
                    or "未自动派远征原因：已解锁目的地可产出该材料，但右侧「远征自动」开关当前为关闭状态。")
                or (en and "Auto-expedition skipped: Auto-Expedition toggle is OFF."
                    or "未自动派远征原因：右侧「远征自动」开关处于关闭状态，开启后才会按缺料自动派遣。")
            expStepHint = en and "Turn ON 'Auto-Exp: ON' on the right panel (or click 'Run Expedition') to dispatch."
                or "开启右侧「远征自动：开」（或点击「立即派远征」）即可自动尝试派遣。"
        elseif not automationActive then
            expText = en and "Auto-expedition skipped: automation is currently paused."
                or "未自动派远征原因：自动运行当前已暂停，恢复运行后系统会自动尝试派遣。"
            expStepHint = en and "Click 'Resume' at the top right to start automatic expedition dispatch."
                or "点击上方「继续运行」即可触发自动远征派遣。"
        elseif totalMissions == 0 then
            expText = en and "The unlocked destination list is currently unavailable."
                or "当前还未读到已解锁的远征目的地列表。"
            expStepHint = en and "Choose a destination at the vanilla station if you want to change the selected mission."
                or "如需切换目的地，可在原版远征所里选择。"
        elseif rt.lastExpeditionError and rt.lastExpeditionError ~= "" then
            expText = (en and "Auto-expedition skipped: last native launch was rejected (%s; e.g. insufficient team firepower or not at expedition base)."
                or "未自动派远征原因：上次自动派遣未通过原版校验（%s；常见原因：队伍战力不足或不在远征所据点）。"):format(rt.lastExpeditionError)
            expStepHint = en and "Check Palbox firepower for the expedition or visit the expedition base, then click 'Re-plan & Retry'."
                or "检查远征可用帕鲁战力或回到远征所据点后，点击「立即重规划并重试」。"
        elseif ready > 0 and (running > 0 or reward > 0) then
            local otherParts = {}
            if running > 0 then
                otherParts[#otherParts + 1] = en and ("%d running"):format(running) or ("%d 个远征中"):format(running)
            end
            if reward > 0 then
                otherParts[#otherParts + 1] = en and ("%d awaiting reward"):format(reward) or ("%d 个待领奖"):format(reward)
            end
            local otherStr = table.concat(otherParts, en and ", " or "、")
            expText = en
                and ("%d idle expedition station(s) available (%s) with a matching unlocked destination; dispatch will be attempted on the next tick."):format(ready, otherStr)
                or ("当前有 %d 个空闲远征所可派遣（另有 %s），已匹配到可产出该材料的远征目的地，将在下一轮调度或点击「立即重规划并重试」时尝试派遣。"):format(ready, otherStr)
            expStepHint = en and "Click 'Re-plan & Retry' to trigger expedition dispatch immediately."
                or "点击下方「立即重规划并重试」立即触发远征派遣尝试。"
        else
            expText = en and "A matching unlocked expedition destination is available and will be attempted on the next dispatch tick."
                or "已匹配到可产出该材料的远征目的地，将在下一轮调度或点击「立即重规划并重试」时尝试派遣。"
            expStepHint = en and "Click 'Re-plan & Retry' to trigger expedition dispatch immediately."
                or "点击下方「立即重规划并重试」立即触发远征派遣尝试。"
        end
    end
    return pitText, expText, pits > 0, pitSuitId, expStepHint
end

local function suitabilityHint(deps, suitId, en)
    local name = suitabilityLabel(deps, suitId, en)
    if name then
        return en and ("Assign a Pal with [%s] suitability to this base."):format(name)
            or ("请安排具备【%s】适应性的帕鲁驻场。"):format(name)
    end
    return en and "Assign a Pal with the required work suitability to this base."
        or "请安排具备对应工作适应性的帕鲁驻场。"
end

function M.buildTraceForCode(deps, arg1, arg2, arg3, arg4, arg5, arg6, arg7, arg8)
    deps = type(deps) == "table" and deps or {}
    local context, snap, code, itemId, campId, rawMsg, row, en, extra

    local arg1IsSnap = isSnapshotLike(arg1)
    local isSpecSignature = arg1IsSnap and (
        type(arg6) == "number"
        or (type(arg7) == "string" and arg7 ~= "zh-CN" and arg7 ~= "en-US")
        or (arg5 ~= nil and arg6 == nil and type(arg7) == "nil" and type(arg8) == "table")
    )
    if isSpecSignature then
        -- (deps, snap, code, item, camp, station, suit, fallbackText, excObj)
        snap = arg1
        context = deps.context
        code = arg2
        itemId = arg3
        campId = arg4
        rawMsg = arg7
        row = nil
        en = select(2, resolveLangAndEn(deps.lang, deps.cfg))
        local excObj = type(arg8) == "table" and arg8 or nil
        extra = {
            station = arg5 or (excObj and excObj.station),
            suitability = arg6 or (excObj and excObj.suitability),
            goalId = excObj and excObj.goalId,
            goal = excObj and excObj.goal,
            simOpts = excObj and excObj.simOpts,
        }
    else
        -- (deps, context, code, itemId, campId, rawMsg, row, en, extra)
        if arg1IsSnap then
            snap = arg1
            context = deps.context
        else
            context = arg1 or deps.context
            snap = getSnap(deps)
        end
        code = arg2
        itemId = arg3
        campId = arg4
        rawMsg = arg5
        row = arg6
        en = select(2, resolveLangAndEn(arg7, deps.cfg))
        extra = arg8
    end

    local cfg = deps.cfg or {}
    local wf = deps.workforce
    local planner = getPlanner(deps)
    local dash = deps.dashboard
    local selfHealLog = deps.selfHealLog
    local goalList = deps.goalList
    local i18nMod = getI18n(deps)

    local itemStr = itemId and resolveItemLabel(deps, context, itemId) or (en and "Unknown item" or "未知物品")
    local campStr = (campId and campId ~= "*") and resolveSafeCampLabel(deps, snap, campId, en) or (en and "Any camp" or "全局据点")
    local stationId = extra and extra.station or nil
    local effectiveCampId = (campId and campId ~= "*") and campId or nil
    local suitId = resolveSuitability(snap, extra and extra.suitability, stationId, itemId)
    local orderSummary
    if type(row) == "table" then
        orderSummary = (en and "Goal: %s | Camp: %s | Stock: %d / Target: %d (In-flight: +%d)"
            or "异常目标：%s ｜ 目标据点：%s ｜ 当前库存：%d / 目标：%d（在产：+%d）"):format(
            row.itemLabel or itemStr, row.campLabel or campStr,
            tonumber(row.current) or 0, tonumber(row.target) or 0, tonumber(row.pending) or 0)
    else
        orderSummary = (en and "Item: %s | Camp: %s | Status: %s"
            or "涉及物品：%s ｜ 所在据点：%s ｜ 当前状态：%s"):format(itemStr, campStr, tostring(rawMsg or code))
    end

    local function finalizeTrace(causeText, stepList, suggestionText)
        local finalSteps = {}
        local seenStep = {}
        for _, s in ipairs(stepList or {}) do
            if #finalSteps >= 4 then break end
            if type(s) == "string" and s ~= "" and not seenStep[s] then
                seenStep[s] = true
                finalSteps[#finalSteps + 1] = s
            end
        end
        if #finalSteps < 4 and wf and type(wf.buildCapacityRecommendations) == "function" then
            local okRec, rec = pcall(wf.buildCapacityRecommendations, snap, deps.workforceSnapshot, {
                code = code,
                itemId = itemId,
                itemLabel = itemStr,
                campId = effectiveCampId,
                suitId = suitId,
                lang = cfg.language or (en and "en-US" or "zh-CN"),
            })
            if okRec and type(rec) == "table" and type(rec.lines) == "table" then
                for _, line in ipairs(rec.lines) do
                    if #finalSteps >= 4 then break end
                    if type(line) == "string" and line ~= "" and not seenStep[line] then
                        seenStep[line] = true
                        finalSteps[#finalSteps + 1] = line
                    end
                end
            end
        end

        local finalCause = causeText or ""
        if snap and not snap.incomplete and planner and type(planner.simulateGoal) == "function" and code ~= "blocked" then
            local goalObj = nil
            local targetGoalId = (type(row) == "table" and row.id) or (extra and extra.goalId) or nil
            if targetGoalId and type(goalList) == "table" then
                for _, g in ipairs(goalList) do
                    if g.id == targetGoalId then goalObj = g; break end
                end
            end
            if not goalObj and extra and extra.goal and type(goalList) == "table" then
                for _, g in ipairs(goalList) do
                    if g.itemId == extra.goal and g.enabled ~= false then goalObj = g; break end
                end
            end
            if not goalObj and type(row) == "table" and row.itemId and row.target then
                goalObj = row
            end
            if goalObj then
                local simOpts = (extra and extra.simOpts) or buildSimOptions(deps, context, snap)
                local okSim, simRes = pcall(planner.simulateGoal, snap, goalObj, simOpts)
                if okSim and type(simRes) == "table" and type(simRes.bottlenecks) == "table" and #simRes.bottlenecks > 0 then
                    local b = simRes.bottlenecks[1]
                    if type(b) == "table" and b.kind and b.kind ~= "syncing" then
                        local bLang = cfg.language or (en and "en-US" or "zh-CN")
                        local bItem = b.item and resolveItemLabel(deps, context, b.item) or nil
                        local bSuit = nil
                        if b.suitability then
                            if wf and type(wf.suitabilityName) == "function" then
                                bSuit = wf.suitabilityName(b.suitability, bLang)
                            else
                                bSuit = suitabilityLabel(deps, b.suitability, en)
                            end
                        end
                        local bMissing = (type(b.missing) == "number" and b.missing > 0) and math.ceil(b.missing) or nil
                        local kindText
                        if b.kind == "raw_material" then
                            kindText = en and "Raw material short" or "缺基础原料"
                        elseif b.kind == "external_conflict" then
                            kindText = en and "Station in external use" or "设备外部占用中"
                        elseif b.kind == "unloaded_base" then
                            kindText = en and "Target base unloaded" or "目标据点未加载"
                        elseif b.kind == "missing_station" then
                            kindText = en and "No compatible station" or "缺兼容设备"
                        elseif b.kind == "missing_recipe" then
                            kindText = en and "Recipe locked" or "配方未解锁"
                        elseif b.kind == "disabled_station" then
                            kindText = en and "Station disabled" or "设备已禁用"
                        elseif b.kind == "energy" then
                            kindText = en and "Waiting for power" or "等待供电"
                        elseif b.kind == "cycle" then
                            kindText = en and "Recipe cycle" or "配方循环"
                        elseif b.kind == "budget" then
                            kindText = en and "Dependency chain too deep" or "配方链过深"
                        end
                        if kindText then
                            local parts = { kindText }
                            if bItem and bItem ~= "" then
                                parts[#parts + 1] = bMissing and ("%s ×%d"):format(bItem, bMissing) or bItem
                            end
                            if bSuit and bSuit ~= "" then
                                parts[#parts + 1] = bSuit
                            end
                            local bHint = table.concat(parts, " · ")
                            if not finalCause:find(bHint, 1, true) then
                                local prefix = en and "\nTop bottleneck: " or "\n首要瓶颈："
                                finalCause = finalCause .. prefix .. bHint
                            end
                        end
                    end
                end
            end
        end

        if dash and type(dash.recentSelfHealSummary) == "function" and type(selfHealLog) == "table" and #selfHealLog > 0 then
            local langStr = cfg.language or (en and "en-US" or "zh-CN")
            local okHeal, healSummary = pcall(dash.recentSelfHealSummary, selfHealLog, {
                item = itemId,
                station = stationId,
                camp = effectiveCampId,
            }, 2, langStr)
            if not (okHeal and type(healSummary) == "string" and healSummary ~= "") then
                healSummary = nil
            end
            if not healSummary and code == "energy" and effectiveCampId then
                local powerEvents = {}
                for _, ev in ipairs(selfHealLog) do
                    if type(ev) == "table" and ev.kind == "power_emergency" and ev.camp == effectiveCampId then
                        powerEvents[#powerEvents + 1] = ev
                    end
                end
                if #powerEvents > 0 then
                    local okPow, powSum = pcall(dash.recentSelfHealSummary, powerEvents, { camp = effectiveCampId }, 2, langStr)
                    if okPow and type(powSum) == "string" and powSum ~= "" then
                        healSummary = powSum
                    end
                end
            end
            if healSummary then
                local prefix = en and "\nRecent self-heal: " or "\n最近自愈记录："
                finalCause = finalCause .. prefix .. healSummary
            end
        end
        return orderSummary, finalCause, finalSteps, suggestionText
    end

    if code == "material" then
        local localDeps = deps
        if snap ~= deps.snapshot or context ~= deps.context then
            localDeps = setmetatable({ snapshot = snap, context = context }, { __index = deps })
        end
        local pitText, expText, hasPit, pitSuitId, expStepHint = M.describeResourceSupport(localDeps, context, itemId, en)
        local gatherSuit = pitSuitId or suitId
        local gatherSuitName = suitabilityLabel(deps, gatherSuit, en)
        local cause = (en and "Missing raw material: %s (%s).\n%s\n%s"
            or "缺少上游原材料：%s（%s）。\n%s\n%s"):format(itemStr, tostring(rawMsg or "库存不足"), pitText, expText)
        local step1
        if hasPit then
            if gatherSuitName then
                step1 = en and ("Keep Pal Auto ON and assign an idle Pal with [%s] suitability to this base."):format(gatherSuitName)
                    or ("保持「帕鲁调度：开」，并安排具备【%s】适应性的闲置帕鲁驻场采集。"):format(gatherSuitName)
            else
                step1 = en and "Keep Pal Auto ON so idle workers automatically fill the gathering pit."
                    or "保持右侧「帕鲁调度：开」，系统会自动派闲置采集/采矿帕鲁补齐原料。"
            end
        else
            step1 = en and ("Build a gathering pit for %s in any guild base, or harvest it directly."):format(itemStr)
                or ("在任意据点建造可产出「%s」的采集/采矿设施，或直接采集补充库存。"):format(itemStr)
        end
        local steps = hasPit and {
            step1,
            en and "Check if the gathering pit is reachable and has free worker slots."
                or "若长时间无产出，检查对应采集点路径是否被阻挡或工作位已满。",
            en and "Click 'Re-plan & Retry' once raw stock starts arriving."
                or "原料入库后系统会自动继续下单，也可点击下方「立即重规划并重试」。",
        } or {
            expStepHint or step1,
            step1,
            en and "Click 'Re-plan & Retry' after replenishing stock."
                or "补充库存或领取远征奖励后，点击「立即重规划并重试」。",
        }
        return finalizeTrace(cause, steps, (not hasPit and expStepHint) or step1)
    elseif code == "delivery_stall" then
        local detailSuffix = (type(rawMsg) == "string" and rawMsg ~= "") and ("（" .. rawMsg .. "）") or ""
        local detailSuffixEn = (type(rawMsg) == "string" and rawMsg ~= "") and (" (" .. rawMsg .. ")") or ""
        local cause = en
            and ("The finished item is still in the production station and has not reached base storage" .. detailSuffixEn .. ".")
            or ("成品仍留在生产设备，尚未进入对应据点的箱子" .. detailSuffix .. "。")
        local step = (en and "At %s, check that a chest accepts the item and has free slots (or a Pal can carry it)."
            or "检查 %s 是否有空余且允许收纳该物品的箱子，或搬运帕鲁是否可到达。"):format(campStr)
        local manual = en and "To take over, move the output from the station to a chest in the same base."
            or "需要接管时，将该设备的成品取出并放入同一据点的箱子。"
        return finalizeTrace(cause, { step, manual }, step)
    elseif code == "stall" then
        local hint = suitabilityHint(deps, suitId, en)
        local cause = (en and "Active order made zero progress for over 90 seconds (%s). Usually caused by no matching Pal stationed, blocked pathing, low SAN/hungry Pal, or unpowered electric station."
            or "进行中的生产订单已连续 90 秒以上进度无变化（%s）。常见原因：据点缺少对应适应性帕鲁、帕鲁卡路径、电力不足或帕鲁饥饿/低 SAN。"):format(tostring(rawMsg or ""))
        local steps = {
            hint,
            en and "Verify the station is powered, unobstructed, and Pal Auto-Dispatch is ON."
                or "确认生产设备未被建筑阻挡、发电正常，且右侧「帕鲁调度：开」。",
            en and "Click 'Re-plan & Retry' to trigger a fresh scan and Pal auto-dispatch."
                or "处理后点击「立即重规划并重试」，立即重新扫描并触发帕鲁自动调度。",
        }
        return finalizeTrace(cause, steps, hint)
    elseif code == "workforce" or code == "suitability" or code == "pal" then
        local hint = suitabilityHint(deps, suitId, en)
        local cause = (en and "No available Pal with the required work suitability at %s (%s)."
            or "据点 %s 缺少可用的对应适应性帕鲁（%s）。"):format(campStr, tostring(rawMsg or code))
        local steps = {
            hint,
            en and "Keep Pal Auto-Dispatch ON and click 'Re-plan & Retry'."
                or "确认右侧「帕鲁调度：开」，然后点击「立即重规划并重试」。",
        }
        return finalizeTrace(cause, steps, hint)
    elseif code == "path" then
        local sName = suitabilityLabel(deps, suitId, en)
        local cause = en and "Pals cannot reach the target facility (blocked pathing)."
            or "帕鲁无法接近目标设施（路径受阻）。"
        local step1 = en and "Clear obstacles around the facility so Pals can walk to it freely."
            or "清理目标设施周边遮挡物，确保帕鲁能够正常通行。"
        local step2 = sName
            and (en and ("Ensure a Pal with [%s] suitability is stationed at this base, then click 'Re-plan & Retry'."):format(sName)
                or ("确认据点内有具备【%s】适应性的帕鲁驻场，然后点击「立即重规划并重试」。"):format(sName))
            or (en and "Click 'Re-plan & Retry' once the path is clear."
                or "通道畅通后点击「立即重规划并重试」。")
        return finalizeTrace(cause, { step1, step2 }, step1)
    elseif code == "access" then
        local cause = (en and "Vanilla safety gate requires being inside the production/destination base (%s) before placing orders or moving items."
            or "为遵循原版安全校验，下单或调拨需要角色位于目标生产据点（%s）范围内，当前角色不在该据点内。"):format(campStr)
        local step1 = (en and "Fast-travel to base '%s' so the controller can submit the order safely."
            or "传送回据点「%s」，系统将在进入范围后自动继续下单或调拨。"):format(campStr)
        local steps = {
            step1,
            en and "Click 'Re-plan & Retry' after arriving to submit immediately."
                or "抵达据点后可等待自动扫描，或点击「立即重规划并重试」立即提交。",
        }
        return finalizeTrace(cause, steps, step1)
    elseif code == "energy" then
        local cause = en and "Target crafting or gathering station reports insufficient power (Energy Waiting)."
            or "目标生产/采集设备处于「电力不足」等待状态，原版引擎拒绝启动生产。"
        local step1 = en and "Assign a Pal with [Generating Electricity] suitability to your Power Generator or add another generator."
            or "请安排具备【发电】适应性的帕鲁驻场为发电机供电，或补充发电机。"
        local steps = {
            step1,
            en and "Click 'Re-plan & Retry' once power is restored."
                or "电力恢复后点击「立即重规划并重试」立即恢复下单。",
        }
        return finalizeTrace(cause, steps, step1)
    elseif code == "technology" then
        local cause = (en and "The recipe for %s is locked by Technology." or "「%s」的配方科技尚未解锁。"):format(itemStr)
        local step1 = en and "Unlock the recipe in Technology. The saved goal will resume automatically."
            or "在科技树解锁对应配方。系统会自动重新评估保留的目标。"
        return finalizeTrace(cause, { step1 }, step1)
    elseif code == "station" or code == "recipe" then
        local cause = (en and "No unlocked/built station in guild bases can craft %s (%s)."
            or "当前公会据点中没有已建成且解锁对应配方的生产设备来制造「%s」（%s）。"):format(itemStr, tostring(rawMsg or ""))
        local step1 = en and "Unlock the recipe in Technology and build the required crafting bench/furnace."
            or "确认已在科技树解锁该配方，并在据点建造对应的作业台/熔炉/流水线。"
        local steps = {
            step1,
            en and "Click 'Re-plan & Retry' to refresh unlocked recipes immediately."
                or "建造完成后点击「立即重规划并重试」刷新配方缓存并重新派单。",
        }
        return finalizeTrace(cause, steps, step1)
    elseif code == "external_conflict" then
        local langKey = en and "en-US" or "zh-CN"
        local cause = (i18nMod and type(i18nMod.t) == "function") and i18nMod.t(langKey, "external_conflict_cause")
            or (en and "Player or another MOD modified or occupied this station; auto-yielding and routing to alternate stations without cancelling external orders."
                or "检测到玩家或其他 MOD 正在使用或修改该设备队列，总控已自动避让并改派其他空闲设备，绝不取消外部订单。")
        local step1 = (i18nMod and type(i18nMod.t) == "function") and i18nMod.t(langKey, "external_conflict_step1")
            or (en and "Wait for the external order on this station to finish; control resumes automatically after cooldown."
                or "等待玩家或其他 MOD 完成当前设备订单后，冷却结束即自动恢复接管。")
        local step2 = (i18nMod and type(i18nMod.t) == "function") and i18nMod.t(langKey, "external_conflict_step2")
            or (en and "Build an additional compatible station in the base if you want parallel automated production."
                or "如需加速并行生产，可在据点增建同型空闲工位供自动总控独立调度。")
        return finalizeTrace(cause, { step1, step2 }, step1)
    elseif code == "unloaded_base" then
        local langKey = en and "en-US" or "zh-CN"
        local function tOr(key, fbEn, fbZh)
            if i18nMod and type(i18nMod.t) == "function" then
                local v = i18nMod.t(langKey, key)
                if type(v) == "string" and v ~= "" and v ~= key then return v end
            end
            return en and fbEn or fbZh
        end
        local cause = tOr("unloaded_base_cause",
            "This target base is currently unloaded in the world; stations and Pals cannot be accessed safely, so scheduling is paused automatically.",
            "目标据点当前处于世界未加载（远距休眠）状态，设备与帕鲁实体暂不可写，总控已自动挂起该据点派单以防止误操作。")
        local step1 = tOr("unloaded_base_step1",
            "Fast travel or move near the base to load it; automation will resume automatically once loaded.",
            "传送或前往该据点附近使其重新加载，加载完成后总控将自动恢复生产。")
        local step2 = tOr("unloaded_base_step2",
            "Switch the goal to Global or an actively loaded base if you want uninterrupted local production.",
            "若希望持续在当前据点生产，可将目标切换至【全局】或当前在线据点。")
        return finalizeTrace(cause, { step1, step2 }, step1)
    elseif code == "blocked" then
        local cause = (en and "An earlier order or transfer was interrupted before confirmation (%s). Automation paused to protect your inventory from duplicate orders."
            or "上一笔订单或据点调拨在确认前中断（%s）。为避免重复下单或物资错账，系统已自动暂停等待核验。"):format(tostring(rawMsg or ""))
        local step1 = en and "Click 'Review pending orders' to inspect unresolved records against your in-game chests and stations."
            or "点击「前往核验订单」打开核验清单，对照游戏内仓库与设备队列核对物资。"
        local steps = {
            step1,
            en and "'Unlock Only' keeps automation paused. Ctrl+Shift+R does the same for a single eligible record."
                or "核对无误后可选择「仅解锁」，自动化保持暂停。只有一笔待核验且可解锁时，也可按 Ctrl+Shift+R。",
        }
        return finalizeTrace(cause, steps, step1)
    end

    local cause = tostring(rawMsg or code or (en and "Execution blocked" or "执行受阻"))
    local step1 = suitId and suitabilityHint(deps, suitId, en)
        or (en and "Inspect the affected station and base inventory."
            or "检查对应据点的生产设备队列与材料库存。")
    local steps = {
        step1,
        en and "Click 'Re-plan & Retry' to clear retry backoff and re-evaluate immediately."
            or "点击下方「立即重规划并重试」清除重试冷却并立即重新评估。",
    }
    return finalizeTrace(cause, steps, step1)
end

-- ============================================================================
-- 4. Alert Prefixes, Severity Classification & Goal Exceptions
-- ============================================================================

function M.alertCategoryPrefix(deps, code, langOrEn)
    if type(deps) == "string" then
        langOrEn = code
        code = deps
        deps = nil
    end
    local lang, en = resolveLangAndEn(langOrEn, type(deps) == "table" and deps.cfg or nil)
    local i18nMod = getI18n(deps)
    if code == "blocked" then return en and "Review · " or "需核验 · "
    elseif code == "external_conflict" then
        return (i18nMod and type(i18nMod.t) == "function") and i18nMod.t(lang, "alert_prefix_yield")
            or (en and "Yield · " or "避让 · ")
    elseif code == "unloaded_base" then
        return en and "Suspended · " or "挂起 · "
    elseif code == "delivery_stall" then return en and "Pickup stalled · " or "待搬运 · "
    elseif code == "stall" then return en and "Stalled · " or "停滞 · "
    elseif code == "energy" then return en and "No Power · " or "缺电 · "
    elseif code == "path" then return en and "Path · " or "路径 · "
    elseif code == "technology" then return en and "Tech · " or "缺科技 · "
    elseif code == "station" or code == "recipe" then return en and "Station · " or "缺设施 · "
    elseif code == "material" then return en and "Material · " or "缺原料 · "
    elseif code == "access" then return en and "Enter Base · " or "需进据点 · "
    elseif code == "workforce" or code == "suitability" or code == "pal" then return en and "Pal · " or "缺帕鲁 · "
    elseif code == "transport" then return en and "Transfer · " or "调拨 · "
    elseif code == "fail" then return en and "Failed · " or "反复失败 · "
    elseif code == "build" then return en and "Build · " or "建造 · "
    elseif code == "facility" then return en and "Facility · " or "设施 · "
    end
    return en and "Alert · " or "异常 · "
end

function M.classifyAlertSeverity(deps, code, phaseOrFallback, pending, isAutomation)
    if type(deps) == "string" then
        isAutomation = pending
        pending = phaseOrFallback
        phaseOrFallback = code
        code = deps
        deps = nil
    end
    if not code then return nil end
    if code == "covered" or code == "queue" or code == "delivery"
        or code == "recovery" or code == "ready" or code == "prerequisite" then
        return nil
    end
    if phaseOrFallback == "ready" or phaseOrFallback == "prerequisite" or phaseOrFallback == "materials" then
        return nil
    end
    if code == "external_conflict" or code == "unloaded_base" then
        return "warn"
    end
    if code == "material" then
        if (pending or 0) > 0 then return nil end
        return "warn"
    end
    if code == "access" then
        local auto = isAutomation
        if auto == nil and type(deps) == "table" then
            auto = getAutomation(deps)
        end
        if auto ~= true or (pending or 0) > 0 then return nil end
        return "warn"
    end
    if code == "blocked" or code == "stall" or code == "delivery_stall" or code == "energy" or code == "path"
        or code == "technology" or code == "station" or code == "recipe" or code == "fail" then
        return "error"
    end
    if (pending or 0) > 0 then return nil end
    if pending == nil and isAutomation == nil and (phaseOrFallback == "warn" or phaseOrFallback == "error" or phaseOrFallback == "info") then
        return phaseOrFallback
    end
    return "error"
end

local BUILD_WARN_CODES = {
    not_enough_materials = true,
    no_open_space = true,
    terrain_unloaded = true,
    locked = true,
    technology = true,
    no_blueprint = true,
    exceed_max_in_camp = true,
    exceed_max_in_camp_expedition = true,
    building_limit = true,
    exceed_player_limit = true,
    camp_limit = true,
    world_camp_limit = true,
    pending = true,
    submitted = true,
    pending_reservation = true,
    pending_build = true,
    stock_held = true,
    storage_unconfirmed = true,
    no_craftable_missing = true,
    need_indoor = true,
    need_foundation = true,
    need_wall = true,
    need_ceil = true,
    need_resource_node = true,
    overlap = true,
    intersect = true,
    too_steep = true,
    not_grounded = true,
    floating = true,
    lack_support = true,
    not_connected = true,
    invalid_surface = true,
    facility_options_unavailable = true,
    facility_mode_unavailable = true,
    farm_options_unavailable = true,
    farm_crop_unavailable = true,
    use_build_button = true,
}

local BUILD_GEOMETRY_CODES = {
    need_indoor = true,
    need_foundation = true,
    need_wall = true,
    need_ceil = true,
    need_resource_node = true,
    too_steep = true,
    not_grounded = true,
    floating = true,
    lack_support = true,
    not_connected = true,
    invalid_surface = true,
    exceed_max_z = true,
    under_ocean = true,
    limit_volume = true,
    in_dungeon = true,
    raid_pvp = true,
    raid_area = true,
    raid_area_limit = true,
    near_other_camp = true,
    other_guild_camp = true,
}

local function pickLocalizedText(en, zhVal, enVal)
    if en then
        if type(enVal) == "string" and enVal ~= "" then return enVal end
        if type(zhVal) == "string" and zhVal ~= "" then return zhVal end
    else
        if type(zhVal) == "string" and zhVal ~= "" then return zhVal end
        if type(enVal) == "string" and enVal ~= "" then return enVal end
    end
    return nil
end

local function pickLocalizedSteps(en, zhSteps, enSteps)
    local primary = en and enSteps or zhSteps
    local secondary = en and zhSteps or enSteps
    local chosen = (type(primary) == "table" and #primary > 0) and primary
        or ((type(secondary) == "table" and #secondary > 0) and secondary or nil)
    if not chosen then return nil end
    local out = {}
    for i = 1, math.min(4, #chosen) do
        if type(chosen[i]) == "string" and chosen[i] ~= "" then
            out[#out + 1] = chosen[i]
        end
    end
    return #out > 0 and out or nil
end

local function inferBuildAlertSeverity(alert)
    local sev = type(alert) == "table" and alert.severity or nil
    if sev == "warn" or sev == "warning" then return "warn" end
    if sev == "error" or sev == "danger" then return "error" end
    local code = type(alert) == "table" and alert.code or nil
    if type(code) == "string" and BUILD_WARN_CODES[code] then
        return "warn"
    end
    return "error"
end

local function buildAlertTrace(alert, en, targetLabel, campStr, rawMsg)
    local code = type(alert.code) == "string" and alert.code or ""
    local isFacility = (alert.kind == "facility")
    local statusText = (type(rawMsg) == "string" and rawMsg ~= "") and rawMsg
        or (code ~= "" and code or (en and "Action failed" or "操作失败"))

    local orderSummary = pickLocalizedText(en, alert.orderSummary, alert.orderSummaryEn)
    if not orderSummary then
        if isFacility then
            orderSummary = (en and "Facility: %s | Camp: %s | Status: %s"
                or "涉及设施：%s ｜ 目标据点：%s ｜ 当前状态：%s"):format(targetLabel, campStr, statusText)
        else
            orderSummary = (en and "Structure: %s | Camp: %s | Status: %s"
                or "建造目标：%s ｜ 目标据点：%s ｜ 当前状态：%s"):format(targetLabel, campStr, statusText)
        end
    end

    local customCause = pickLocalizedText(en, alert.cause, alert.causeEn)
    local customSteps = pickLocalizedSteps(en, alert.steps, alert.stepsEn)
    if customCause and customSteps then
        return orderSummary, customCause, customSteps, customSteps[1]
    end

    local hasExtraMsg = (type(rawMsg) == "string" and rawMsg ~= "" and rawMsg ~= code)
    local suffixZh = hasExtraMsg and ("（" .. rawMsg .. "）") or ""
    local suffixEn = hasExtraMsg and (" (" .. rawMsg .. ")") or ""

    local fallbackCause, fallbackSteps
    if code == "not_enough_materials" then
        fallbackCause = en
            and ("Insufficient available materials at %s to construct %s" .. suffixEn .. "."):format(campStr, targetLabel)
            or ("目标据点「%s」可用材料不足，无法建造「%s」" .. suffixZh .. "。"):format(campStr, targetLabel)
        fallbackSteps = en and {
            "If missing materials are craftable, click 'Queue Missing Materials' in the top bar to auto-produce them.",
            "Auto Build can transfer missing items from accessible base chests when sharing is on.",
            "Once materials are ready, click 'Auto Build' or 'Place' again.",
        } or {
            "若缺少可制造材料，点击上方「缺料 · 一键补产」将缺口加入生产队列。",
            "开启资源互通后，一键建造可从其他据点有权限的箱子调入缺少的材料。",
            "材料备齐后，点击「一键自动建造」或「手动摆放」。",
        }
    elseif code == "staging_stopped" or code == "staging_partial" or code == "staging_changed" or code == "stock_held" then
        fallbackCause = statusText
        fallbackSteps = en and {
            "Check free chest slots at the target and protected stock at the source.",
            "Verify any pending transfer. Items already moved remain at the destination.",
            "Refresh status and click Auto Build again when ready.",
        } or {
            "检查目标据点的箱子空位，以及来源据点的库存保底和预留。",
            "如有待核验的调拨，先核对两端库存。已调入的材料会留在目标据点。",
            "重新核对状态，确认无误后再点击一键建造。",
        }
    elseif code == "no_open_space" or code == "overlap" or code == "intersect" then
        fallbackCause = en
            and ("No clear open ground was found inside %s to place %s" .. suffixEn .. "."):format(campStr, targetLabel)
            or ("据点「%s」内未找到足够的平坦空地放置「%s」" .. suffixZh .. "。"):format(campStr, targetLabel)
        fallbackSteps = en and {
            "Clear nearby obstacles or open up a larger flat area inside the base.",
            "Click 'Place' in the top bar to position the structure manually with the vanilla preview.",
            "Or switch the target camp to another base with more open space and retry.",
        } or {
            "清理据点内多余杂物或预留更大的平坦空地。",
            "点击上方「手动摆放」，使用原版建造预览亲自选定精确落点。",
            "或切换上方目标据点至空间更充裕的据点后重试。",
        }
    elseif code == "terrain_unloaded" or code == "camp_unavailable" or code == "camp_not_found" then
        fallbackCause = en
            and ("The target base (%s) terrain is currently unloaded or inaccessible, so placement cannot be safely validated" .. suffixEn .. "."):format(campStr)
            or ("目标据点「%s」地形当前未加载或不可访问，服务端无法安全校验地面与碰撞" .. suffixZh .. "。"):format(campStr)
        fallbackSteps = en and {
            ("Fast-travel or move near %s so its terrain and base structures finish loading."):format(campStr),
            "Once loaded, click 'Auto Build' or 'Place' again.",
        } or {
            ("先传送或移动至据点「%s」附近，待地形与据点实体加载完成。"):format(campStr),
            "加载完成后重新点击「自动建造」或「手动摆放」。",
        }
    elseif code == "exceed_max_in_camp" or code == "exceed_max_in_camp_expedition"
        or code == "building_limit" or code == "exceed_player_limit"
        or code == "camp_limit" or code == "world_camp_limit" then
        fallbackCause = en
            and ("%s has reached the vanilla building limit for %s" .. suffixEn .. "."):format(campStr, targetLabel)
            or ("据点「%s」已达到「%s」或建筑总数的原版建造上限" .. suffixZh .. "。"):format(campStr, targetLabel)
        fallbackSteps = en and {
            "Dismantle an unused structure of the same type (or free up camp building slots).",
            "Or switch the target camp to another guild base that still has remaining capacity.",
        } or {
            "先拆除据点内不再使用的同类建筑或多余建筑释放配额。",
            "或切换上方目标据点，在尚未达上限的其他据点中建造。",
        }
    elseif code == "locked" or code == "technology" then
        fallbackCause = en
            and ("Structure %s is still locked in the Technology tree and cannot be built yet."):format(targetLabel)
            or ("建筑「%s」尚未在科技树中解锁，当前无法建造或摆放。"):format(targetLabel)
        fallbackSteps = en and {
            ("Open the Technology tree (T) and unlock %s."):format(targetLabel),
            "Re-open the F10 panel or click 'Refresh status' to refresh unlocked buildings.",
        } or {
            ("打开原版科技树（T）消耗科技点解锁「%s」。"):format(targetLabel),
            "解锁后重新打开 F10 面板或点击下方「重新核对状态」刷新状态。",
        }
    elseif code == "no_blueprint" then
        fallbackCause = en
            and ("Building %s requires its blueprint item, which was not found in inventory."):format(targetLabel)
            or ("建造「%s」需要对应设计图，但当前未检测到所需设计图。"):format(targetLabel)
        fallbackSteps = en and {
            ("Obtain the blueprint for %s and place it in your player inventory."):format(targetLabel),
            "Retry 'Auto Build' or 'Place' once the blueprint is available.",
        } or {
            ("获取对应的「%s」设计图并放入角色背包。"):format(targetLabel),
            "备齐设计图后重新点击「自动建造」或「手动摆放」。",
        }
    elseif code == "storage_unconfirmed" or code == "snapshot_incomplete"
        or code == "journal_unavailable" or code == "before_request_rejected" then
        fallbackCause = en
            and ("Base storage or build journal state could not be verified" .. suffixEn .. "; the build request was aborted to protect your materials.")
            or ("据点仓库或施工日志状态尚未完成核验" .. suffixZh .. "，为防止误扣材料或重复下单，系统已中止本次建造请求。")
        fallbackSteps = en and {
            "Wait a few seconds for base inventory sync to complete, or visit the base to verify chests.",
            "Click 'Refresh status' below to refresh the snapshot, then retry building.",
        } or {
            "等待数秒让据点库存同步完成，或前往目标据点确认箱子状态正常。",
            "点击下方「重新核对状态」刷新快照后再重新点击建造。",
        }
    elseif code == "stock_held" or code == "pending_reservation" or code == "pending_build" or code == "pending" or code == "submitted" then
        fallbackCause = en
            and ("An unconfirmed build or stock hold is currently active" .. suffixEn .. "; new build orders wait until confirmation completes.")
            or ("当前存在尚未确认的建造或库存预留" .. suffixZh .. "，在确认完成前暂不可提交新的建造请求。")
        fallbackSteps = en and {
            "Inspect the base build site and chests to verify whether the previous build started.",
            "If the pending build appears in Alerts, verify and clear the hold before ordering again.",
        } or {
            "检查据点现场工地与仓库材料是否已实际扣除或生成。",
            "若右下角显示待核验建造，核验并确认解除锁定后再继续建造。",
        }
    elseif code == "authority" or code == "not_authority" or code == "no_guild_permission" then
        fallbackCause = en
            and ("This client lacks server/host authority or guild build permission required for automated construction" .. suffixEn .. ".")
            or ("当前客户端没有服务端/房主权威权限或缺少公会建造权限，原版拒绝执行自动建造" .. suffixZh .. "。")
        fallbackSteps = en and {
            "Auto-build requires host/server authority; on multiplayer clients, click 'Place' for vanilla synced placement.",
            "Verify your character belongs to the guild with base construction permissions.",
        } or {
            "单人存档或主机端可直接使用自动建造；联机客户端请改用「手动摆放」由原版同步。",
            "确认角色已加入对应公会并具备据点建造权限。",
        }
    elseif code == "rpc_error" or code == "not_ready" or code == "missing_class"
        or code == "unknown_build_id" or code == "player_cannot_spawn" or code == "build_module_unavailable" then
        fallbackCause = en
            and ("The native build interface did not succeed for %s" .. suffixEn .. "; this structure may require vanilla manual placement."):format(targetLabel)
            or ("原版建造接口调用未成功（%s）" .. suffixZh .. "，该建筑可能需要手动摆放或当前状态受限。"):format(targetLabel)
        fallbackSteps = en and {
            "Click 'Place' in the top bar to place this structure with the vanilla placement preview.",
            "If this is a MOD structure, verify the MOD is loaded and the base is accessible.",
        } or {
            "点击上方「手动摆放」尝试使用原版建造预览放置该建筑。",
            "若为 MOD 建筑，确认该 MOD 已正确加载且当前据点状态正常。",
        }
    elseif BUILD_GEOMETRY_CODES[code] then
        fallbackCause = en
            and ("The auto-selected spot does not meet vanilla placement rules for %s" .. suffixEn .. "."):format(targetLabel)
            or ("自动选点不满足「%s」的原版建造环境约束" .. suffixZh .. "，无法直接落点。"):format(targetLabel)
        fallbackSteps = en and {
            "Click 'Place' above to position the structure manually on a valid spot (e.g. foundation, indoors, wall, or resource node).",
            "If inside a restricted or raid area, move to a valid base area before building.",
        } or {
            "点击上方「手动摆放」，在满足条件的位置（如地基、室内、墙面或资源点）手动放置。",
            "若位于禁建区或突袭区域，请先移至合法据点范围内再建造。",
        }
    elseif isFacility or code:find("^facility_") or code:find("^farm_") then
        fallbackCause = en
            and ("Facility action for %s did not complete" .. suffixEn .. "."):format(targetLabel)
            or ("设施「%s」模式/作物切换未生效" .. suffixZh .. "。"):format(targetLabel)
        fallbackSteps = en and {
            "Confirm the facility is in a loaded base and has not been dismantled or occupied.",
            "Click 'Refresh status' below to refresh facility state, then try switching again.",
        } or {
            "确认该设施位于当前已加载据点内且未被拆除或占用。",
            "点击下方「重新核对状态」刷新据点设施状态后再尝试切换。",
        }
    else
        fallbackCause = en
            and ("Build / facility action for %s did not complete: %s."):format(targetLabel, statusText)
            or ("「%s」的建造/设施操作未完成：%s。"):format(targetLabel, statusText)
        fallbackSteps = en and {
            "Check base materials, open build space, and technology unlock status.",
            "Try 'Place' manually or click 'Refresh status' below to refresh state.",
        } or {
            "检查据点材料库存、可建造空间与科技解锁状态。",
            "可改用「手动摆放」或点击下方「重新核对状态」刷新状态后重试。",
        }
    end

    local finalCause = customCause or fallbackCause
    local finalSteps = customSteps or fallbackSteps
    return orderSummary, finalCause, finalSteps, finalSteps and finalSteps[1] or nil
end

function M.buildGoalExceptions(deps, arg1, arg2, arg3, arg4)
    deps = type(deps) == "table" and deps or {}
    local context, snap, evalRows, en, sharedSimOpts
    if isSnapshotLike(arg1) then
        snap = arg1
        context = deps.context
        evalRows = arg2
        en = select(2, resolveLangAndEn(arg3, deps.cfg))
        sharedSimOpts = arg4
    else
        context = arg1 or deps.context
        snap = getSnap(deps)
        evalRows = arg2
        en = select(2, resolveLangAndEn(arg3, deps.cfg))
        sharedSimOpts = arg4
    end

    local localDeps = deps
    if snap ~= deps.snapshot or context ~= deps.context then
        localDeps = setmetatable({ snapshot = snap, context = context }, { __index = deps })
    end

    local blockedVal = getBlocked(deps)
    local automationActive = getAutomation(deps)
    local deliveries = deps.deliveries or {}
    local goalRuntime = deps.goalRuntime
    local ui = deps.ui or {}

    local errorList, warnList = {}, {}
    local seen, seenCodeItem = {}, {}
    local needsReview = false
    local function getSimOpts()
        if sharedSimOpts ~= nil then return sharedSimOpts end
        if snap and not snap.incomplete then
            sharedSimOpts = buildSimOptions(localDeps, context, snap)
        end
        return sharedSimOpts
    end
    local function addExc(key, dedupCode, dedupItem, title, detail, canReview, severity, trace)
        if seen[key] then return end
        local ciKey = dedupCode and (tostring(dedupCode) .. ":" .. tostring(dedupItem or "")) or nil
        if ciKey and seenCodeItem[ciKey] then return end
        local bucket = (severity == "warn") and warnList or errorList
        if #bucket >= 4 then return end
        seen[key] = true
        if ciKey then seenCodeItem[ciKey] = true end
        if canReview then needsReview = true end
        local entry = {
            code = key, title = title, detail = detail,
            canReview = canReview == true, severity = severity or "error",
        }
        if type(trace) == "table" then
            entry.orderSummary = trace.orderSummary
            entry.cause = trace.cause
            entry.steps = trace.steps
            entry.suggestion = trace.suggestion
            entry.itemId = trace.itemId
            entry.campId = trace.campId
            entry.goalId = trace.goalId
            if trace.buildId ~= nil then entry.buildId = trace.buildId end
            if trace.isBuildAlert == true then entry.isBuildAlert = true end
            if trace.expeditionIssue then entry.expeditionIssue = trace.expeditionIssue end
        end
        bucket[#bucket + 1] = entry
        return entry
    end

    -- The pending building has its own review control in this same card.
    if blockedVal and (not deps.pendingBuildBlock or next(deliveries) ~= nil) then
        local manualCount, firstManualItem = 0, nil
        for key, rec in pairs(deliveries) do
            if type(rec) == "table" and ((key == false and (rec.manual or rec.kind == "T"))
                or (key ~= false and rec.kind == "P" and rec.manual)) then
                manualCount = manualCount + 1
                if not firstManualItem and rec.item then firstManualItem = rec.item end
            end
        end
        local hasManual = manualCount > 0
        local titleSuffix
        if manualCount == 1 and firstManualItem then
            titleSuffix = resolveItemLabel(localDeps, context, firstManualItem)
        elseif manualCount > 1 then
            titleSuffix = (en and "%d pending records" or "%d 笔待核验"):format(manualCount)
        else
            titleSuffix = en and "Manual verification required" or "待人工核验"
        end
        local summary, cause, steps, suggestion = M.buildTraceForCode(localDeps, context, "blocked", firstManualItem, nil, blockedVal, nil, en)
        addExc("blocked", "blocked", firstManualItem or "*",
            M.alertCategoryPrefix(localDeps, "blocked", en) .. titleSuffix,
            blockedVal, hasManual, "error", {
                orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                itemId = firstManualItem,
            })
    end

    local buildAlert = (type(ui) == "table" and type(ui.lastBuildAlert) == "table" and next(ui.lastBuildAlert) ~= nil and ui.lastBuildAlert)
        or (type(deps.buildAlert) == "table" and next(deps.buildAlert) ~= nil and deps.buildAlert)
        or nil
    local buildAlertEntry = nil
    if buildAlert then
        local isFacility = (buildAlert.kind == "facility")
        local alertCode = (type(buildAlert.code) == "string" and buildAlert.code ~= "")
            and buildAlert.code
            or (isFacility and "facility_error" or "build_error")
        local targetLabel = (type(buildAlert.buildLabel) == "string" and buildAlert.buildLabel ~= "")
            and buildAlert.buildLabel
            or ((type(buildAlert.buildId) == "string" and buildAlert.buildId ~= "") and buildAlert.buildId
                or (isFacility and (en and "Facility" or "设施") or (en and "Build" or "建造")))
        local hasCamp = (type(buildAlert.campId) == "string" and buildAlert.campId ~= "" and buildAlert.campId ~= "*")
        local campStr = hasCamp and resolveSafeCampLabel(localDeps, snap, buildAlert.campId, en)
            or (en and "Current base" or "当前据点")
        local rawMsg = pickLocalizedText(en, buildAlert.message, buildAlert.messageEn)
            or pickLocalizedText(en, buildAlert.detail, buildAlert.detailEn)
            or alertCode
        local detail = pickLocalizedText(en, buildAlert.detail, buildAlert.detailEn) or rawMsg
        if hasCamp and campStr ~= "" and not detail:find(campStr, 1, true) then
            detail = detail .. " (" .. campStr .. ")"
        end
        local sev = inferBuildAlertSeverity(buildAlert)
        local summary, cause, steps, suggestion = buildAlertTrace(buildAlert, en, targetLabel, campStr, rawMsg)
        local excKey = (isFacility and "facility:" or "build:") .. alertCode .. ":" .. tostring(buildAlert.buildId or "")
        local title = M.alertCategoryPrefix(localDeps, isFacility and "facility" or "build", en) .. targetLabel
        buildAlertEntry = addExc(excKey, nil, nil, title, detail, false, sev, {
            orderSummary = summary,
            cause = cause,
            steps = steps,
            suggestion = suggestion,
            campId = buildAlert.campId,
            buildId = buildAlert.buildId,
            isBuildAlert = true,
        })
    end

    local issue = deps.expeditionIssue
    if issue then
        local base = resolveSafeCampLabel(localDeps, snap, issue.camp, en)
        local team = issue.reason == "team_refused"
        local cause = en and (team and "The available Pals or their strength did not meet the selected mission's requirements."
            or "The game has not confirmed this expedition. Check the destination and the station.")
            or issue.message
        local first = en and "Check the selected destination, available Pals and team strength at the station."
            or "请在这座远征所核对目的地、可用帕鲁和队伍战力。"
        local second = en and "Refresh the status, then use Run Expedition to try again."
            or "重新核对状态后，可点「立即派远征」再试。"
        if issue.other then
            second = (en and "You can send this station to %s instead. Other stations will not be changed."
                or "也可以改派这座远征所前往战力要求较低的「%s」。其他队伍保持不变。"):format(issue.otherLabel or issue.other)
        end
        addExc("expedition:" .. issue.station, nil, nil,
            en and "Expedition" or "远征 · 未出发",
            (team and (en and "Team requirements unmet" or "队伍未满足远征要求") or (en and "Check destination" or "请核对目的地"))
                .. " · " .. base, false, "warn", {
                expeditionIssue=issue, campId=issue.camp,
                orderSummary=(en and "Expedition station · " or "远征所 · ") .. base,
                cause=cause, steps={first,second}, suggestion=second,
            })
    end

    local orderStalls = goalRuntime and goalRuntime.stallDiagnosticsByOrder
    local stalls = orderStalls or (goalRuntime and goalRuntime.stallDiagnostics)
    if stalls then
        local stallKeys = {}
        for key in pairs(stalls) do stallKeys[#stallKeys + 1] = key end
        table.sort(stallKeys)
        for _, key in ipairs(stallKeys) do
            local stDiag = stalls[key]
            local item = stDiag.item or key
            local code = stDiag.code
            local itemStr = resolveItemLabel(localDeps, context, item)
            local campStr = stDiag.camp and resolveSafeCampLabel(localDeps, snap, stDiag.camp, en) or ""
            local detail = en and stDiag.messageEn or stDiag.message or ""
            if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
            local summary, cause, steps, suggestion = M.buildTraceForCode(
                localDeps, context, code, item, stDiag.camp, detail, nil, en,
                { station = stDiag.station, suitability = stDiag.suitability })
            addExc(code .. ":" .. key, orderStalls == nil and code or nil, item,
                M.alertCategoryPrefix(localDeps, code, en) .. itemStr,
                detail, false, "error", {
                    orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                    itemId = item, campId = stDiag.camp,
                })
        end
    end

    for _, row in ipairs(evalRows or {}) do
        if row.state == "blocked" and row.exception then
            local exc = row.exception
            local code = exc.code or "unknown"
            local sev = M.classifyAlertSeverity(localDeps, code, exc.phase, row.pending, automationActive)
            if sev and not (exc.orderKey and seen[code .. ":" .. exc.orderKey]) then
                local excItem = exc.item or row.itemId
                local titleItem = excItem and resolveItemLabel(localDeps, context, excItem) or (row.itemLabel or row.itemId)
                local title = M.alertCategoryPrefix(localDeps, code, en) .. titleItem
                local campStr = (exc.camp and exc.camp ~= "*") and resolveSafeCampLabel(localDeps, snap, exc.camp, en)
                    or ((row.campId and row.campId ~= "*") and (row.campLabel or resolveSafeCampLabel(localDeps, snap, row.campId, en)) or "")
                local detail = exc.message or code
                if exc.item and exc.item ~= row.itemId then
                    detail = detail .. " · " .. (row.itemLabel or resolveItemLabel(localDeps, context, row.itemId))
                end
                if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
                local summary, cause, steps, suggestion = M.buildTraceForCode(
                    localDeps, context, code, excItem, exc.camp or row.campId, detail, row, en,
                    { station = exc.station, suitability = exc.suitability, goalId = row.id, goal = row.itemId, simOpts = getSimOpts() })
                addExc("row:" .. row.id, code, excItem, title, detail, false, sev, {
                    orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                    itemId = excItem, campId = exc.camp or row.campId, goalId = row.id,
                })
            end
        end
    end

    if ui.lastDiagnostic and ui.lastDiagnostic.code then
        local c = ui.lastDiagnostic.code
        local dItem = ui.lastDiagnostic.item
        local dPending = (dItem and snap and snap.pending and snap.pending[dItem]) or 0
        local sev = M.classifyAlertSeverity(localDeps, c, ui.lastDiagnostic.phase, dPending, automationActive)
        if sev then
            local itemStr = dItem and resolveItemLabel(localDeps, context, dItem) or ""
            local campStr = ui.lastDiagnostic.camp and resolveSafeCampLabel(localDeps, snap, ui.lastDiagnostic.camp, en) or ""
            local detail = ui.lastDiagnostic.message or ""
            if itemStr ~= "" then detail = detail .. " · " .. itemStr end
            if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
            local rowKey = ui.lastDiagnostic.goalId and ("row:" .. ui.lastDiagnostic.goalId) or nil
            if not (rowKey and seen[rowKey]) then
                local summary, cause, steps, suggestion = M.buildTraceForCode(
                    localDeps, context, c, dItem, ui.lastDiagnostic.camp, detail, nil, en,
                    { station = ui.lastDiagnostic.station, suitability = ui.lastDiagnostic.suitability,
                      goalId = ui.lastDiagnostic.goalId, goal = ui.lastDiagnostic.goal, simOpts = getSimOpts() })
                local titleSuffix = itemStr ~= "" and itemStr or (ui.lastDiagnostic.message or c)
                addExc("diag:" .. c .. ":" .. tostring(dItem), c, dItem,
                    M.alertCategoryPrefix(localDeps, c, en) .. titleSuffix,
                    detail, false, sev, {
                        orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                        itemId = dItem, campId = ui.lastDiagnostic.camp, goalId = ui.lastDiagnostic.goalId,
                    })
            end
        end
    end

    local escalatedMap = {}
    local retryingGoals = {}
    for _, row in ipairs(evalRows or {}) do
        if row.state == "blocked" then retryingGoals[row.id] = true end
    end
    local now = deps.now or os.time()
    if goalRuntime and goalRuntime.failures then
        for key, rec in pairs(goalRuntime.failures) do
            if rec.escalated and rec.untilTime > now and rec.diagnostic and retryingGoals[rec.diagnostic.goalId] then
                escalatedMap[key] = rec.diagnostic
            end
        end
    end
    if next(escalatedMap) then
        local failKeys = {}
        for key in pairs(escalatedMap) do failKeys[#failKeys + 1] = key end
        table.sort(failKeys)
        for _, key in ipairs(failKeys) do
            local d = escalatedMap[key]
            local itemStr = d.item and resolveItemLabel(localDeps, context, d.item) or key
            local detail = (d.message or key) .. (d.item and (" · " .. itemStr) or "")
            local summary, cause, steps, suggestion = M.buildTraceForCode(
                localDeps, context, d.code or "unknown", d.item, d.camp, detail, nil, en,
                { station = d.station, suitability = d.suitability,
                  goalId = d.goalId, goal = d.goal, simOpts = getSimOpts() })
            addExc("fail:" .. key, "fail", d.item or key,
                M.alertCategoryPrefix(localDeps, "fail", en) .. itemStr,
                detail, false, "error", {
                    orderSummary = summary, cause = cause, steps = steps, suggestion = suggestion,
                    itemId = d.item, campId = d.camp, goalId = d.goalId,
                })
        end
    end

    local exceptions = {}
    for _, e in ipairs(errorList) do
        if #exceptions >= 4 then break end
        exceptions[#exceptions + 1] = e
    end
    for _, e in ipairs(warnList) do
        if #exceptions >= 4 then break end
        exceptions[#exceptions + 1] = e
    end
    if buildAlertEntry then
        local visibleCap = needsReview and 3 or 4
        local inVisible = false
        local existingIdx = nil
        for i = 1, #exceptions do
            if exceptions[i] == buildAlertEntry then
                existingIdx = i
                if i <= visibleCap then inVisible = true end
                break
            end
        end
        if not inVisible then
            if existingIdx then
                table.remove(exceptions, existingIdx)
            end
            local insertAt = math.min(visibleCap, #exceptions + 1)
            table.insert(exceptions, insertAt, buildAlertEntry)
            while #exceptions > 4 do
                table.remove(exceptions)
            end
        end
    end
    return exceptions, needsReview
end

-- ============================================================================
-- 5. Manual Review Modal & Reason Copy
-- ============================================================================

function M.reviewReasonCopy(deps, recOrCode, langOrEn)
    if type(deps) == "string" then
        langOrEn = recOrCode
        recOrCode = deps
        deps = nil
    end
    local reasonCode = recOrCode
    if type(recOrCode) == "table" then
        reasonCode = recOrCode.reasonCode or (recOrCode.kind == "T" and "transfer_unconfirmed" or "prev_session")
    end
    local lang, en = resolveLangAndEn(langOrEn, type(deps) == "table" and deps.cfg or nil)
    local i18nMod = getI18n(deps)

    if reasonCode == "transfer_unconfirmed" then
        return en and "Cross-base transfer not confirmed" or "跨据点调拨未即时确认",
            en and "Check source/dest chests to confirm whether items moved, then confirm below."
                or "核对来源与目标据点箱子库存是否已转移，确认无误后点击下方解除锁定。"
    elseif reasonCode == "expedition_reward_unconfirmed" then
        return en and "Expedition reward needs review" or "远征奖励待核验",
            en and "Check the Expedition Station reward slots and the base chest before resuming."
                or "核对远征所奖励槽和据点仓库后再继续运行。"
    elseif reasonCode == "chest_changed" then
        return en and "Base chests changed during order" or "生产期间据点箱子发生变动",
            en and "Check station queue and chest stock for finished items, then confirm below."
                or "核对生产设备队列与据点箱子成品数量，确认无误后点击下方继续。"
    elseif reasonCode == "native_order_ended" then
        return en and "Native order ended · destination unconfirmed" or "原版订单已结束 · 待核对去向",
            en and "Check whether the items were taken into a backpack. Nothing was credited to base stock."
                or "核对成品是否被手动领入背包；未计入据点库存，也不会自动重下。"
    elseif reasonCode == "order_timeout" then
        return en and "Order unconfirmed after 90s" or "订单超 90 秒未在队列或库存中确认",
            en and "Check if the order finished into chests or was canceled, then confirm below."
                or "核对设备是否已完成入箱或被手动取消，确认无误后点击下方继续。"
    elseif reasonCode == "request_unconfirmed" then
        return en and "Production request outcome unknown" or "生产请求结果待核验",
            en and "Check the station queue and base chests before continuing."
                or "核对生产设备队列和据点箱子后再继续。"
    elseif reasonCode == "collect_unconfirmed" then
        return en and "Station output collection mismatch" or "设备成品入箱数量异常",
            en and "Check the station output slot and base chests for item count before resuming."
                or "核对设备产出槽与据点箱子内物品数量，确认无误后点击下方解除锁定。"
    elseif reasonCode == "station_missing" then
        return en and "Production station missing or dismantled" or "生产设备已拆除或失联",
            en and "Check if finished items entered base chests before the station was removed, then confirm below."
                or "核对设备拆除前成品是否已进入据点箱子，确认无误后点击下方解除锁定。"
    elseif reasonCode == "external_conflict" then
        local label = (i18nMod and type(i18nMod.t) == "function") and i18nMod.t(lang, "external_conflict_short")
            or (en and "Yielding (External)" or "外部占用避让")
        local hint = (i18nMod and type(i18nMod.t) == "function") and i18nMod.t(lang, "review_reason_external_conflict")
            or (en and "Station recipe was changed externally; verify station output and chest stock before taking over."
                or "设备订单被外部改写，请确认该设备当前产出与箱内库存后点击接管。")
        return label, hint
    end
    return en and "Unconfirmed record from previous session" or "上次会话遗留的未确认记录",
        en and "Verify current station queue and base stock, then confirm below to continue."
            or "核对当前生产设备队列与据点库存是否正常，确认后点击下方接管继续。"
end

function M.countReviewItems(deliv)
    local count = 0
    for key, rec in pairs(deliv or {}) do
        if type(rec) == "table" and ((key == false and (rec.manual or rec.kind == "T"))
            or (key ~= false and rec.kind == "P" and rec.manual)) then
            count = count + 1
        end
    end
    return count
end

-- A missing entry in a readable stock table means zero; a failed read does not.
local function reviewCampUnavailable(snap, id)
    return not snap or snap.incomplete or (snap.unavailableCamps and snap.unavailableCamps[id])
        or (snap.baseAvailability and snap.baseAvailability[id] == "unloaded_or_inaccessible")
        or (snap.campById and snap.campById[id] and snap.campById[id].unavailable)
end

local function reviewStock(snap, id, item)
    if reviewCampUnavailable(snap, id) then return nil end
    local camp = snap.campById and snap.campById[id]
    if not camp or type(camp.stock) ~= "table" or camp.storageError or camp.storageTopologyError then return nil end
    return camp.stock[item] == nil and 0 or tonumber(camp.stock[item])
end

local function reviewQueue(snap, st, rec)
    if not st or st.camp ~= rec.second or reviewCampUnavailable(snap, rec.second)
        or (snap.unavailableDevices and snap.unavailableDevices[rec.first])
        or st.queueUnknown or st.outputKnown ~= true then return nil end
    local queued = st.queueItem ~= rec.item and 0 or tonumber(st.queueCount)
    local output = st.outputItem ~= rec.item and 0 or tonumber(st.outputCount)
    return queued and output and queued + output
end

function M.buildReviewModal(deps, arg1, arg2, arg3, arg4)
    deps = type(deps) == "table" and deps or {}
    local context, snap, deliv, langArg
    if isSnapshotLike(arg1) and (arg2 == nil or type(arg2) == "string" or type(arg2) == "boolean") then
        -- (deps, snap, lang)
        snap = arg1
        context = deps.context
        deliv = deps.deliveries
        langArg = arg2
    else
        -- (deps, context, snap, deliv, lang)
        context = arg1 or deps.context
        snap = arg2 or getSnap(deps)
        deliv = arg3 or deps.deliveries
        langArg = arg4
    end

    local _, en = resolveLangAndEn(langArg, deps.cfg)
    local game = deps.game or {}
    local rt = deps.rt or {}
    local items = {}

    if type(deliv) == "table" then
        local pendingTransfer = deliv[false]
        if type(pendingTransfer) == "table" and (pendingTransfer.manual or pendingTransfer.kind == "T") then
            local srcCamp = resolveSafeCampLabel(deps, snap, pendingTransfer.first, en)
            local dstCamp = resolveSafeCampLabel(deps, snap, pendingTransfer.second, en)
            local srcStock = reviewStock(snap, pendingTransfer.first, pendingTransfer.item)
            local dstStock = reviewStock(snap, pendingTransfer.second, pendingTransfer.item)
            local qty = tonumber(pendingTransfer.count) or 0
            local reasonCode = pendingTransfer.reasonCode or "transfer_unconfirmed"
            local reasonLabel, checkHint = M.reviewReasonCopy(deps, reasonCode, en)
            local evidence = (en and "Source stock %s · Dest stock %s" or "来源库存 %s · 目标库存 %s")
                :format(srcStock or "?", dstStock or "?")
            local localCollection = pendingTransfer.first == pendingTransfer.second
            local location = srcCamp .. " → " .. dstCamp
            if localCollection then
                local fromExpedition = reasonCode == "expedition_reward_unconfirmed"
                location = (fromExpedition and (en and "Expedition Station" or "远征所")
                    or (en and "Output slot" or "设备出料槽")) .. " → " .. dstCamp
            end
            local settlementPending = journal.plannerTransferReceiptId(pendingTransfer) ~= nil
            if settlementPending then
                reasonLabel = en and "Moved · settlement pending" or "实物已到 · 待补记"
                evidence = (en and "Verified transfer: %d" or "已核对实搬：%d"):format(pendingTransfer.delivered)
                checkHint = en and "The transfer is retained for recovery and will not be sent again."
                    or "保留原调拨供恢复结算，不会再次搬运。"
            elseif journal.isLinkedPlannerTransfer(pendingTransfer) then
                reasonCode = "planner_transfer_unconfirmed"
                if localCollection then
                    reasonLabel = en and "Batch collection needs review" or "关联批次入箱待核验"
                    evidence = (en and "Destination stock %s" or "目标库存 %s"):format(dstStock or "?")
                    checkHint = en and "Verify the output or reward slot and the destination chest. Unlocking keeps the batch paused."
                        or "核对出料槽或奖励栏与收货箱；解锁后关联批次保持暂停。"
                else
                    reasonLabel = en and "Batch transfer needs review" or "关联批次调拨待核验"
                    checkHint = en and "Verify both chests; unlocking keeps related one-time demands paused."
                        or "先核对两端仓库；解锁后关联的单次需求保持暂停。"
                end
            elseif pendingTransfer.transferRequestId then
                local status, observed = journal.observeMove(pendingTransfer, snap)
                local m = pendingTransfer.move
                local text
                if status == "received" or status == "partial" then
                    text = (en and "both containers changed by %d; not an acknowledgement" or "两端均变化 %d；不等于原版回执"):format(observed)
                elseif status == "waiting" then
                    text = en and "waiting for matching changes in both containers" or "尚未观察到一致的双端变化"
                elseif status == "conflict" then
                    text = en and "container changes conflict with the request" or "两端变化与原请求冲突"
                else
                    text = en and "source or destination cannot be read" or "源或目标容器不可读取"
                end
                evidence = journal.validMoveEvidence(m)
                    and ("%s → %s · %s"):format(m.source:sub(-6), m.destination:sub(-6), text) or text
                checkHint = en and "The MOD retains this request and will not resend it."
                    or "该调拨保留记录，不会自动重发。"
            elseif reasonCode == "expedition_reward_unconfirmed" then
                local station, chest = (pendingTransfer.storageKey or ""):match("^(%x+),%x+,(%x+)$")
                location = dstCamp
                if station and chest then
                    evidence = (en and "Station %s → Chest %s · Before %d" or "远征所 %s → 仓库 %s · 原库存 %d")
                        :format(station:sub(-6), chest:sub(-6), pendingTransfer.baseline or 0)
                else
                    evidence = en and "Expedition Station → Base storage" or "远征所 → 据点仓库"
                end
            end
            local pauseHint
            if reasonCode == "planner_transfer_unconfirmed" and (deps.nativeAckBlocked or rt.goalError) then
                pauseHint = en and "Cannot safely pause the linked goal. The transfer is still retained."
                    or "无法安全暂停关联目标，已保留该调拨。"
            end
            items[#items + 1] = {
                kind = "transfer", orderId = pendingTransfer.orderId, pauseHint = pauseHint,
                readOnly = pendingTransfer.transferRequestId ~= nil or settlementPending,
                reasonCode = reasonCode,
                reasonLabel = reasonLabel,
                camp = location,
                item = ("%s ×%d"):format(resolveItemLabel(deps, context, pendingTransfer.item), qty),
                evidence = evidence,
                checkHint = checkHint,
                detail = evidence,
                status = reasonLabel,
            }
        end
        local prodRecords = {}
        for key, rec in pairs(deliv) do
            if key ~= false and type(rec) == "table" and rec.kind == "P" and rec.manual then
                prodRecords[#prodRecords + 1] = rec
            end
        end
        table.sort(prodRecords, function(a, b)
            if a.item ~= b.item then return (a.item or "") < (b.item or "") end
            return (a.orderId or "") < (b.orderId or "")
        end)
        for _, rec in ipairs(prodRecords) do
            local campStr = resolveSafeCampLabel(deps, snap, rec.second, en)
            local st = snap and snap.stationIds and snap.stationIds[rec.first]
            local stName = (st and st.masterId and game.stationLabel and game.stationLabel(context, st.masterId))
                or (st and st.masterId)
                or ((en and "Station " or "设备 ") .. (type(rec.first) == "string" and rec.first:sub(1, 6) or "?"))
            local liveQueue = reviewQueue(snap, st, rec)
            local curStock = reviewStock(snap, rec.second, rec.item)
            local baseStock = tonumber(rec.baseline)
            local stockText = curStock or "?"
            if curStock and baseStock then
                stockText = (en and "%d (%+d vs baseline)" or "%d（较下单 %+d）"):format(curStock, curStock - baseStock)
            end
            local qty = tonumber(rec.count) or 0
            local reasonCode = rec.reasonCode or "prev_session"
            local reasonLabel, checkHint = M.reviewReasonCopy(deps, reasonCode, en)
            local evidence = (en and "%s · Queue %s · Stock %s" or "%s · 队列 %s · 据点库存 %s")
                :format(stName, liveQueue or "?", stockText)
            local pauseHint
            if reasonCode == "native_order_ended" and (deps.nativeAckBlocked or rt.goalError) then
                pauseHint = en and "Cannot safely pause the linked goal. Check the goals file before unlocking this order."
                    or "无法安全暂停关联目标，已保留该订单。请检查目标文件后再解锁。"
            end
            items[#items + 1] = {
                kind = "order", orderId = rec.orderId,
                pauseHint = pauseHint,
                reasonCode = reasonCode,
                reasonLabel = reasonLabel,
                camp = campStr,
                item = ("%s ×%d"):format(resolveItemLabel(deps, context, rec.item), qty),
                evidence = evidence,
                checkHint = checkHint,
                detail = evidence,
                status = reasonLabel,
            }
        end
    end

    local journalError = rt.journalError
    local pauseHint = journalError and tostring(journalError) or nil
    return {
        title = en and "Pending Orders & Transfers · Manual Review" or "待核验订单与调拨 · 逐笔核对",
        subtitle = en and "Verify the chests and station queue, then unlock only the selected record. Unconfirmed service transfers stay recorded."
            or "请对照仓库与设备队列，仅解除选中的一笔。结果不明的跨 MOD 调拨保留记录，不会重发。",
        canAcknowledge = (not journalError) and (#items > 0),
        needsPause = false,
        pauseHint = pauseHint,
        items = items,
    }
end

-- ============================================================================
-- 6. v1.0.0 Progressive Disclosure Demand / Reservation / Base Inspector
-- ============================================================================

local DEMAND_STATUS_RANK = {
    blocked = 1,
    running = 2,
    pending = 3,
    paused = 4,
    completed = 5,
    expired = 6,
    cancelled = 7,
}

local DEMAND_TERMINAL = {
    completed = true,
    expired = true,
    cancelled = true,
}

local RESERVATION_STATUS_RANK = {
    conflict = 1,
    partial = 2,
    active = 3,
}

local BASE_AVAIL_ORDER = {
    player_present = 1,
    loaded_remote = 2,
    temporarily_blocked = 3,
    unloaded_or_inaccessible = 4,
}

local function formatAvailabilityLabel(avail, en)
    if avail == "player_present" then
        return en and "Current Base (Loaded)" or "当前所在据点（已加载）"
    elseif avail == "loaded_remote" then
        return en and "Remote (Loaded)" or "远程据点（已加载）"
    elseif avail == "unloaded_or_inaccessible" then
        return en and "Unloaded / Inaccessible" or "未加载 / 无法访问"
    elseif avail == "temporarily_blocked" then
        return en and "Temporarily Blocked" or "暂时受阻"
    end
    return tostring(avail or (en and "Unknown" or "未知"))
end

local function formatDeadlineText(deadlineAt, now, en)
    if type(deadlineAt) ~= "number" or deadlineAt <= 0 then
        return ""
    end
    local rem = deadlineAt - now
    if rem <= 0 then
        return en and "Expired" or "已超时"
    elseif rem < 60 then
        return (en and "%ds" or "%d秒"):format(math.floor(rem))
    elseif rem < 3600 then
        return (en and "%dm" or "%d分"):format(math.ceil(rem / 60))
    end
    return (en and "%.1fh" or "%.1f小时"):format(rem / 3600)
end

local function formatDemandBlockText(blockReason)
    if type(blockReason) == "table" then
        if type(blockReason.message) == "string" and blockReason.message ~= "" then
            return blockReason.message
        end
        if type(blockReason.code) == "string" and blockReason.code ~= "" then
            return blockReason.code
        end
        return ""
    elseif type(blockReason) == "string" then
        return blockReason
    end
    return ""
end

function M.buildDemandInspector(deps, snap, demandStore, reservationStore, lang)
    deps = type(deps) == "table" and deps or {}
    snap = snap or getSnap(deps)
    local context = deps.context
    local _, en = resolveLangAndEn(lang, deps.cfg)
    local now = tonumber(deps.now) or (snap and tonumber(snap.at)) or os.time()

    local function campLabelFor(campId)
        if campId == nil or campId == "" or campId == "*" then
            return en and "Global" or "全局"
        end
        return resolveSafeCampLabel(deps, snap, campId, en)
    end

    -- 1) External non-player demands (active + recent terminal within 600s)
    local rawDemands = {}
    if type(demandStore) == "table" then
        local src = type(demandStore.byId) == "table" and demandStore.byId or demandStore
        for _, d in pairs(src) do
            if type(d) == "table" and d.sourceMod ~= nil and d.sourceMod ~= "player" then
                local status = tostring(d.status or "pending")
                local isTerminal = DEMAND_TERMINAL[status] == true
                local updatedAt = tonumber(d.updatedAt) or tonumber(d.createdAt) or now
                if (not isTerminal) or (now - updatedAt <= 600) then
                    rawDemands[#rawDemands + 1] = d
                end
            end
        end
    end
    table.sort(rawDemands, function(a, b)
        local ra = DEMAND_STATUS_RANK[a.status or "pending"] or 9
        local rb = DEMAND_STATUS_RANK[b.status or "pending"] or 9
        if ra ~= rb then return ra < rb end
        local pa, pb = tonumber(a.priority) or 0, tonumber(b.priority) or 0
        if pa ~= pb then return pa > pb end
        local da, db = tonumber(a.deadlineAt) or math.huge, tonumber(b.deadlineAt) or math.huge
        if da ~= db then return da < db end
        return tostring(a.demandId or "") < tostring(b.demandId or "")
    end)

    local externalDemands = {}
    for i = 1, #rawDemands do
        local d = rawDemands[i]
        local campId = d.deliveryCamp or "*"
        externalDemands[#externalDemands + 1] = {
            demandId = tostring(d.demandId or ""),
            sourceMod = tostring(d.sourceMod or "unknown"),
            owner = tostring(d.owner or ""),
            itemId = d.itemId,
            itemLabel = resolveItemLabel(deps, context, d.itemId),
            quantity = tonumber(d.quantity) or 0,
            completedQty = tonumber(d.completedQty) or 0,
            mode = tostring(d.mode or "batch"),
            priority = tonumber(d.priority) or 0,
            status = tostring(d.status or "pending"),
            campId = campId,
            campLabel = campLabelFor(campId),
            deadlineText = formatDeadlineText(d.deadlineAt, now, en),
            blockText = formatDemandBlockText(d.blockReason),
        }
    end

    -- 2) Active / partial / conflict reservations
    local rawReservations = {}
    if type(reservationStore) == "table" then
        local src = type(reservationStore.byId) == "table" and reservationStore.byId or reservationStore
        for _, r in pairs(src) do
            if type(r) == "table" and RESERVATION_STATUS_RANK[r.status] ~= nil then
                rawReservations[#rawReservations + 1] = r
            end
        end
    end
    table.sort(rawReservations, function(a, b)
        local ra = RESERVATION_STATUS_RANK[a.status] or 9
        local rb = RESERVATION_STATUS_RANK[b.status] or 9
        if ra ~= rb then return ra < rb end
        local pa, pb = tonumber(a.priority) or 0, tonumber(b.priority) or 0
        if pa ~= pb then return pa > pb end
        local ea, eb = tonumber(a.expiresAt) or math.huge, tonumber(b.expiresAt) or math.huge
        if ea ~= eb then return ea < eb end
        return tostring(a.reservationId or "") < tostring(b.reservationId or "")
    end)

    local reservations = {}
    for i = 1, #rawReservations do
        local r = rawReservations[i]
        local campId = r.campId or "*"
        local expiresInSec = nil
        if type(r.expiresAt) == "number" and r.expiresAt > 0 then
            expiresInSec = math.max(0, math.floor(r.expiresAt - now))
        end
        reservations[#reservations + 1] = {
            reservationId = tostring(r.reservationId or ""),
            demandId = r.demandId,
            sourceMod = tostring(r.sourceMod or "unknown"),
            itemId = r.itemId,
            itemLabel = resolveItemLabel(deps, context, r.itemId),
            campId = campId,
            campLabel = campLabelFor(campId),
            reservedQty = tonumber(r.reservedQty) or 0,
            requestedQty = tonumber(r.requestedQty) or 0,
            status = tostring(r.status or "active"),
            expiresInSec = expiresInSec,
            conflictQty = tonumber(r.conflictQty) or 0,
        }
    end

    -- 3) Guild base availability & active order count
    local activeOrderStations = {}
    local activeOrderExtra = {}
    local function markActiveOrder(campId, stationKey)
        if type(campId) ~= "string" or campId == "" or campId == "*" then return end
        if type(stationKey) == "string" and stationKey ~= "" then
            activeOrderStations[campId] = activeOrderStations[campId] or {}
            activeOrderStations[campId][stationKey] = true
        else
            activeOrderExtra[campId] = (activeOrderExtra[campId] or 0) + 1
        end
    end

    if type(deps.deliveries) == "table" then
        for key, rec in pairs(deps.deliveries) do
            if key ~= false and type(rec) == "table" and rec.kind == "P" and not rec.manual and rec.second then
                markActiveOrder(rec.second, rec.first)
            end
        end
    end
    if snap and type(snap.stations) == "table" then
        for _, st in ipairs(snap.stations) do
            if type(st) == "table" and st.camp and (tonumber(st.queueCount) or 0) > 0 then
                markActiveOrder(st.camp, st.id)
            end
        end
    end

    local campIdSet, campIdList = {}, {}
    local function collectCamp(cid)
        if type(cid) ~= "string" or cid == "" or cid == "*" or campIdSet[cid] then return end
        campIdSet[cid] = true
        campIdList[#campIdList + 1] = cid
    end
    if snap then
        for _, c in ipairs(snap.camps or {}) do
            if type(c) == "table" then collectCamp(c.id) end
        end
        if type(snap.campById) == "table" then
            for cid in pairs(snap.campById) do collectCamp(cid) end
        end
        if type(snap.baseAvailability) == "table" then
            for cid in pairs(snap.baseAvailability) do collectCamp(cid) end
        end
    end

    local bases = {}
    local loadedBaseCount = 0
    local unloadedBaseCount = 0
    local blockedBaseCount = 0

    for i = 1, #campIdList do
        local campId = campIdList[i]
        local camp = snap and snap.campById and snap.campById[campId]
        local detail = snap and snap.baseAvailabilityDetails and snap.baseAvailabilityDetails[campId]
        local avail = (snap and snap.baseAvailability and snap.baseAvailability[campId])
            or (detail and detail.state)
            or (camp and "loaded_remote" or "unloaded_or_inaccessible")

        if avail == "player_present" or avail == "loaded_remote" then
            loadedBaseCount = loadedBaseCount + 1
        elseif avail == "unloaded_or_inaccessible" then
            unloadedBaseCount = unloadedBaseCount + 1
        elseif avail == "temporarily_blocked" then
            blockedBaseCount = blockedBaseCount + 1
        end

        local activeCount = activeOrderExtra[campId] or 0
        if activeOrderStations[campId] then
            for _ in pairs(activeOrderStations[campId]) do
                activeCount = activeCount + 1
            end
        end

        local chestCount = (detail and tonumber(detail.chestCount))
            or (camp and tonumber(camp.chestCount)) or 0
        local stationCount = (detail and tonumber(detail.stationCount))
            or (camp and tonumber(camp.stationCount)) or 0

        bases[#bases + 1] = {
            campId = campId,
            campLabel = campLabelFor(campId),
            availability = avail,
            availabilityLabel = formatAvailabilityLabel(avail, en),
            chestCount = chestCount,
            stationCount = stationCount,
            activeOrders = activeCount,
        }
    end

    table.sort(bases, function(a, b)
        local oa = BASE_AVAIL_ORDER[a.availability] or 9
        local ob = BASE_AVAIL_ORDER[b.availability] or 9
        if oa ~= ob then return oa < ob end
        return tostring(a.campId) < tostring(b.campId)
    end)

    return {
        externalDemands = externalDemands,
        reservations = reservations,
        bases = bases,
        summary = {
            externalCount = #externalDemands,
            reservationCount = #reservations,
            loadedBaseCount = loadedBaseCount,
            unloadedBaseCount = unloadedBaseCount,
            blockedBaseCount = blockedBaseCount,
        },
    }
end

return M
