local game = require("industrial_game")
local panel = require("industrial_panel")
local dashboard = require("industrial_dashboard")
local planner = require("industrial_planner")
local journal = require("industrial_journal")
local goalLoaded, goalMod = pcall(require, "industrial_goal")
local configLoaded, configMod = pcall(require, "industrial_config")
local i18nLoaded, i18n = pcall(require, "industrial_i18n")
local advisorLoaded, advisor = pcall(require, "industrial_advisor")
local workforceLoaded, workforce = pcall(require, "industrial_workforce")
local workforceOptLoaded, workforceOpt = pcall(require, "industrial_workforce_opt")
local historyLoaded, history = pcall(require, "industrial_history")
local forecastLoaded, forecast = pcall(require, "industrial_forecast")
local simLoaded, simulator = pcall(require, "industrial_simulator")
local bpLoaded, blueprint = pcall(require, "industrial_blueprint")
local apiLoaded, extApi = pcall(require, "industrial_api")

local rowsPerPage = 16
local selected, settingSelection = {}, 1
local snapshot, snapshotProfile, workforceSnapshot
local goals, changedLabels = {}, {}
local goalList = {}
local goalRuntime = goalLoaded and goalMod.newRuntimeState() or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
local goalCampId, goalItemId, goalQuery = "*", nil, ""
local goalCandPage = 1
local goalSearchDraft, goalTargetDraft, goalTargetError = nil, "100", nil
local activeExceptions, selectedException = {}, nil
local orderProgressTrack = {}
local lastManualRefreshClock = nil
local lastWorkforceScanAt = 0
local cfg = configLoaded and configMod.defaults() or {
    mode = "automation", language = "zh-CN", advisorEnabled = true,
    advisorStrategy = "balanced", advisorAdvanced = false, spoilerHide = false,
    forecastMode = "off", workforceOptEnabled = true, adaptiveEnabled = true,
    goalHysteresisPct = 10, palAutoDispatch = true,
    experimentalRemoteDispatch = false, experimentalPalAutoAssign = false,
    experimentalAutoExpedition = false,
    campRoles = {}, disabledStations = {},
}
local modManagedPals = {}
local lastPalDispatchNote = nil
local query, editing, inventoryAll = "", nil, false
local searchDraft = nil
local targetDraft, targetError = nil, nil
local reviewChecked = false
local section, viewPage = "goal_console", 1
local cachedRows
local observations = {}
local transfers = {}
local workforceOptState = {}
local detectedConflicts = {}
local blueprintNotice, settingError
local lastDiagnostic
local displayedPlan
local cachedPlan, cachedWhy
local planDirty, planCamp, planRejectedExpiry = true, nil, nil
local automation = false
local schedule
local rejected, deliveries = {}, {}
local journalPath, configPath, goalsPath, journalError, goalError
local blocked
local lastTickMessage
local refreshing = false
local directory = assert(debug.getinfo(1, "S").source:match("^@(.+[\\/])[^\\/]+$"))

local function log(message)
    print("[PalIndustrialController] " .. message .. "\n")
end

local function t(key)
    if i18nLoaded then return i18n.t(cfg.language, key) end
    return key
end

local function saveConfig()
    if configLoaded and configPath then
        local ok, saved, reason = pcall(configMod.write, configPath, cfg)
        if ok and saved then return true end
        log("Config save failed: " .. tostring(ok and reason or saved))
    end
    return false
end

local function loadGoals(guild)
    local result = {}
    local path = directory .. "../targets-" .. guild .. ".tsv"
    local file = io.open(path, "r") or io.open(path .. ".previous", "r")
    if not file then return result end
    for line in file:lines() do
        local item, target = line:match("^([%w_%-]+)\t(%d+)\r?$")
        target = tonumber(target)
        if line ~= "" and not (item and target and target >= 1 and target <= 1000000 and not result[item]) then
            file:close()
            return {}, "库存目标文件损坏 · 补货已暂停"
        end
        if item then result[item] = target end
    end
    file:close()
    return result
end

local function saveGoals(guild)
    local name = directory .. "../targets-" .. guild .. ".tsv"
    local lines = {}
    for item, target in pairs(goals) do
        lines[#lines + 1] = item .. "\t" .. target
    end
    table.sort(lines)
    assert(journal.replace(name, lines))
end

local function syncLegacyGoalsFromList()
    if goalLoaded then
        goals = goalMod.toLegacyTargets(goalList)
    end
end

local function persistGoalList(profile)
    if goalLoaded and goalsPath then
        local ok, reason = goalMod.write(goalsPath, goalList, journal.replace)
        if not ok then error(reason or "无法保存目标配置") end
    end
    syncLegacyGoalsFromList()
    saveGoals(profile)
    cachedRows = nil
    planDirty = true
end

local function loadAllGoals(profile)
    if goalLoaded then
        local path = directory .. "../goals-" .. profile .. ".tsv"
        local loaded, err = goalMod.read(path, function() return loadGoals(profile) end)
        if err then return {}, {}, err end
        return goalMod.toLegacyTargets(loaded), loaded, nil
    end
    local legacy, legacyErr = loadGoals(profile)
    return legacy, {}, legacyErr
end

local function goalCampChoices(context)
    local list = {}
    local seen = {}
    if context and context.currentCamp and snapshot and snapshot.campById and snapshot.campById[context.currentCamp] then
        list[#list + 1] = context.currentCamp
        seen[context.currentCamp] = true
    end
    for _, camp in ipairs((snapshot and snapshot.camps) or {}) do
        if not seen[camp.id] then
            list[#list + 1] = camp.id
            seen[camp.id] = true
        end
    end
    list[#list + 1] = "*"
    return list
end

local function effectiveGoalList(effectiveGoals)
    if not effectiveGoals or cfg.forecastMode ~= "enabled" then return goalList end
    local out = {}
    for i, g in ipairs(goalList) do
        local effTarget = g.campId == "*" and effectiveGoals[g.itemId] or nil
        if effTarget and effTarget > g.target then
            out[i] = {
                id = g.id, campId = g.campId, itemId = g.itemId,
                target = effTarget, enabled = g.enabled, hysteresisPct = g.hysteresisPct,
            }
        else
            out[i] = g
        end
    end
    return out
end

local function normalizeGoalCampId()
    if goalCampId ~= "*" and snapshot and snapshot.campById and not snapshot.campById[goalCampId] then
        goalCampId = "*"
    end
    return goalCampId
end

local function cloneGoalList(list)
    local copy = {}
    for i, g in ipairs(list or {}) do
        copy[i] = {
            id = g.id, campId = g.campId, itemId = g.itemId,
            target = g.target, enabled = g.enabled, hysteresisPct = g.hysteresisPct,
        }
    end
    return copy
end

local function planningInputs()
    local effective = goals
    if forecastLoaded and cfg.forecastMode == "enabled" then
        local ok, eff = pcall(forecast.effectiveGoals, goals, observations, cfg.forecastMode)
        if ok and eff then effective = eff end
    end
    local preset = configLoaded and configMod.preset(cfg) or { maxBatch = 9999, hysteresisPct = 0 }
    local options = {
        maxBatch = preset.maxBatch,
        unlimitedBatch = true,
        hysteresisPct = preset.hysteresisPct,
        defaultHysteresisPct = cfg.goalHysteresisPct or 10,
        runtime = goalRuntime,
        campRoles = cfg.campRoles,
        disabledStations = cfg.disabledStations,
    }
    if simLoaded and cfg.adaptiveEnabled ~= false then
        local ok, weights = pcall(simulator.adaptiveWeights, observations, effective, preset.maxBatch)
        if ok and weights then
            options.priorityBonus = weights.priorityBonus
            options.adaptiveBatches = weights.adaptiveBatches
        end
    end
    return effective, options
end

local function itemLabel(context, item)
    if not changedLabels[item] then changedLabels[item] = game.itemLabel(context, item) end
    return changedLabels[item]
end

local function displayRows(context, scope)
    cachedRows = cachedRows or {}
    if cachedRows[scope] then return cachedRows[scope] end
    local items, result = {}, {}
    for item in pairs(goals) do items[item] = true end
    if scope ~= "goals" then
        for item in pairs(snapshot.stock) do items[item] = true end
        for item in pairs(snapshot.pending) do items[item] = true end
        for item in pairs(snapshot.unknownPending) do items[item] = true end
        for item in pairs(snapshot.manualReview) do items[item] = true end
        for _, recipe in pairs(snapshot.recipes) do items[recipe.output] = true end
    end
    for item in pairs(items) do
        local name, resolved
        if scope == "all" and not goals[item] and not (snapshot.stock and snapshot.stock[item])
            and not (snapshot.pending and snapshot.pending[item])
            and not (snapshot.unknownPending and snapshot.unknownPending[item])
            and not (snapshot.manualReview and snapshot.manualReview[item]) then
            if changedLabels[item] then
                name, resolved = changedLabels[item], true
            else
                name, resolved = item, false
            end
        else
            name, resolved = itemLabel(context, item), true
        end
        if scope ~= "search" or name:lower():find(query, 1, true) or item:lower():find(query, 1, true) then
            local summary = planner.inventorySummary(snapshot, goals, item)
            result[#result + 1] = {
                id = item,
                label = name,
                _baseLabel = name,
                labelResolved = resolved,
                target = goals[item],
                stock = summary.actual,
                reserved = summary.reserved,
                available = summary.available,
                shortfall = summary.shortfall,
                queued = snapshot.unknownPending[item] and "?" or tostring(snapshot.queued[item] or 0),
                buffered = snapshot.buffered[item] or 0,
                inTransit = snapshot.manualReview[item] and "?" or (snapshot.inTransit[item] or 0),
            }
        end
    end
    table.sort(result, function(a, b)
        if (a.target ~= nil) ~= (b.target ~= nil) then return a.target ~= nil end
        if (a.stock > 0) ~= (b.stock > 0) then return a.stock > 0 end
        return a.label < b.label or (a.label == b.label and a.id < b.id)
    end)
    local baseCounts = {}
    for _, row in ipairs(result) do
        local base = row._baseLabel
        baseCounts[base] = (baseCounts[base] or 0) + 1
    end
    for _, row in ipairs(result) do
        if (baseCounts[row._baseLabel] or 0) > 1 then
            row.label = row._baseLabel .. "  ·  " .. row.id
        end
    end
    cachedRows[scope] = result
    return result
end

local function inventoryScope()
    if query ~= "" then return "search" end
    return inventoryAll and "all" or "goals"
end

local function findGoalCandidates(context, needle, page)
    local items = {}
    for _, g in ipairs(goalList) do items[g.itemId] = true end
    for item in pairs((snapshot and snapshot.stock) or {}) do items[item] = true end
    for _, recipe in pairs((snapshot and snapshot.recipes) or {}) do
        if recipe.output then items[recipe.output] = true end
    end
    local q = (needle or ""):match("^%s*(.-)%s*$"):lower()
    local matches = {}
    for item in pairs(items) do
        local name = itemLabel(context, item)
        local ok = (q == "") or name:lower():find(q, 1, true) or item:lower():find(q, 1, true)
        if ok then
            local stock = goalLoaded and goalMod.campStock(snapshot, goalCampId, item) or ((snapshot and snapshot.stock and snapshot.stock[item]) or 0)
            local craftable = snapshot and snapshot.recipesByOutput and snapshot.recipesByOutput[item] ~= nil
            local exact = (q ~= "") and (name:lower() == q or item:lower() == q)
            matches[#matches + 1] = {
                id = item, label = name, stock = stock,
                craftable = craftable, exact = exact,
            }
        end
    end
    table.sort(matches, function(a, b)
        if a.exact ~= b.exact then return a.exact end
        if a.craftable ~= b.craftable then return a.craftable end
        if (a.stock > 0) ~= (b.stock > 0) then return a.stock > 0 end
        return a.label < b.label or (a.label == b.label and a.id < b.id)
    end)
    local perPage = 4
    local total = #matches
    local pages = math.max(1, math.ceil(total / perPage))
    local p = math.max(1, math.min(tonumber(page) or 1, pages))
    local firstIdx = (p - 1) * perPage + 1
    local lastIdx = math.min(p * perPage, total)
    local out = {}
    for i = firstIdx, lastIdx do
        local m = matches[i]
        local item = m.id
        local makeQty = (planner.maxCraftable and snapshot) and planner.maxCraftable(snapshot, item) or 0
        local pend = goalLoaded and goalMod.campPending(snapshot, goalCampId, item) or ((snapshot and snapshot.pending and snapshot.pending[item]) or 0)
        out[#out + 1] = {
            id = item,
            label = m.label,
            stock = m.stock,
            craftable = makeQty,
            pending = pend,
        }
    end
    return out, p, pages, total
end

local function buildDispatchedPals(context, en)
    local out, seen = {}, {}
    local palLookup = {}
    if workforceSnapshot and workforceSnapshot.camps then
        for _, workers in pairs(workforceSnapshot.camps) do
            for _, pal in ipairs(workers) do
                if pal.instKey then palLookup[pal.instKey] = pal end
            end
        end
    end
    local suitNames = workforceLoaded and workforce.suitabilityNames or {}
    local function stateStr(pal, kind)
        if not pal then return kind == "gather" and (en and "Gathering" or "采集中") or (en and "Working" or "工作中") end
        if pal.dead then return en and "Incap" or "濒死" end
        if pal.sick == true or (type(pal.sickType) == "number" and pal.sickType > 0) then return en and "Sick" or "生病" end
        if pal.sanity and pal.sanity < 50 then return en and "Low SAN" or "低SAN" end
        if pal.sleeping and not pal.nocturnal then return en and "Sleeping" or "睡眠中" end
        return kind == "gather" and (en and "Gathering" or "采集中") or (en and "Working" or "工作中")
    end
    -- 1. Mod-managed dispatches first (craft + gather)
    local managedKeys = {}
    for k in pairs(modManagedPals) do managedKeys[#managedKeys + 1] = k end
    table.sort(managedKeys)
    for _, instKey in ipairs(managedKeys) do
        if #out >= 4 then break end
        local entry = modManagedPals[instKey]
        local pal = palLookup[instKey]
        local rank = (pal and pal.suitabilities and entry.suit and pal.suitabilities[entry.suit]) or entry.rank or 1
        local sName = suitNames[entry.suit] or (en and "Work" or "作业")
        local targetText
        if entry.kind == "gather" then
            local matLabel = entry.productItem and itemLabel(context, entry.productItem) or (entry.stationMasterId or "采集点")
            targetText = (en and "Gather · %s" or "采集 · %s"):format(matLabel)
        else
            targetText = entry.stationMasterId or (en and "Station" or "设备")
        end
        seen[instKey] = true
        out[#out + 1] = {
            name = (pal and pal.name) or entry.palName or instKey:sub(1, 8),
            target = targetText,
            suitLabel = sName,
            rank = rank,
            sanity = pal and pal.sanity and math.floor(pal.sanity + 0.5) or 100,
            stateLabel = stateStr(pal, entry.kind),
            kind = entry.kind or "craft",
        }
    end
    -- 2. Fill remaining slots with active vanilla-assigned workers on running crafting stations
    if #out < 4 and snapshot and snapshot.stations then
        for _, st in ipairs(snapshot.stations) do
            if #out >= 4 then break end
            if not st.idle and (st.queueCount or 0) > 0 and type(st.assignedPalIds) == "table" then
                for pid in pairs(st.assignedPalIds) do
                    if #out >= 4 then break end
                    if not seen[pid] then
                        local pal = palLookup[pid]
                        if pal then
                            seen[pid] = true
                            local suit = st.workSuitability or pal.currentSuitability
                            local sName = suitNames[suit] or (en and "Work" or "作业")
                            local rank = (pal.suitabilities and suit and pal.suitabilities[suit]) or 1
                            local itemText = st.queueItem and itemLabel(context, st.queueItem) or (st.masterId or "生产")
                            out[#out + 1] = {
                                name = pal.name or pid:sub(1, 8),
                                target = itemText,
                                suitLabel = sName,
                                rank = rank,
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

local function buildExpeditionSummary(en)
    local exps = snapshot and snapshot.expeditions
    if type(exps) ~= "table" or #exps == 0 then return nil, nil end
    local ready, running, reward, minRemain = 0, 0, 0, nil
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
    end
    local parts = {}
    if reward > 0 then parts[#parts + 1] = (en and "%d to claim at station" or "%d 请到远征所领奖"):format(reward) end
    if running > 0 then
        if minRemain then
            local mins = math.max(1, math.ceil(minRemain / 60))
            parts[#parts + 1] = (en and "%d active (%dm)" or "%d 远征中(约%d分)"):format(running, mins)
        else
            parts[#parts + 1] = (en and "%d active" or "%d 远征中"):format(running)
        end
    end
    if ready > 0 then parts[#parts + 1] = (en and "%d idle" or "%d 空闲"):format(ready) end
    if #parts == 0 then return nil, nil end
    local actionKind = ready > 0 and "start" or nil
    return (en and "Expedition: " or "远征：") .. table.concat(parts, " / "), actionKind
end

local function describeResourceSupport(context, itemId, en)
    local pits, activePits = 0, 0
    for _, g in ipairs((snapshot and snapshot.gatherers) or {}) do
        if g.productItem == itemId then
            pits = pits + 1
            if (g.assignedWorkers or 0) > 0 then activePits = activePits + 1 end
        end
    end
    local pitText
    if pits > 0 then
        if activePits > 0 then
            pitText = en and ("Local gathering pit found (%d/%d active); Pals are harvesting."):format(activePits, pits)
                or ("基地已有对应采集点（%d/%d 运行中），系统正在派帕鲁持续补采。"):format(activePits, pits)
        else
            pitText = en and ("Local gathering pit found (%d idle); Pal auto-dispatch will assign idle miners/loggers."):format(pits)
                or ("基地已有 %d 个对应采集点（当前空闲），开启帕鲁自动调度后会自动派闲置帕鲁采集。"):format(pits)
        end
    else
        pitText = en and "No local gathering pit produces this raw material in your bases."
            or "当前所有据点均未建造可产出该原料的采集/采矿设施。"
    end
    local expText = buildExpeditionSummary(en)
    if expText then
        if cfg.experimentalAutoExpedition then
            expText = expText .. (en and " (Auto-expedition ON)" or "（远征自动派遣：已开启）")
        else
            expText = expText .. (en and " (Can dispatch Pals at Pal Expedition Station)" or "（可在帕鲁远征所派遣帕鲁外出收集）")
        end
    else
        expText = en and "No Pal Expedition Station detected in bases." or "当前据点未检测到帕鲁远征所。"
    end
    return pitText, expText, pits > 0
end

local function buildTraceForCode(context, code, itemId, campId, rawMsg, row, en)
    local itemStr = itemId and itemLabel(context, itemId) or (en and "Unknown item" or "未知物品")
    local campStr = (campId and campId ~= "*") and dashboard.campLabel(snapshot, campId) or (en and "Any camp" or "全局据点")
    local orderSummary
    if row then
        orderSummary = (en and "Goal: %s | Camp: %s | Stock: %d / Target: %d (In-flight: +%d)"
            or "异常目标：%s ｜ 目标据点：%s ｜ 当前库存：%d / 目标：%d（在产：+%d）"):format(
            row.itemLabel or itemStr, row.campLabel or campStr,
            tonumber(row.current) or 0, tonumber(row.target) or 0, tonumber(row.pending) or 0)
    else
        orderSummary = (en and "Item: %s | Camp: %s | Status: %s"
            or "涉及物品：%s ｜ 所在据点：%s ｜ 当前状态：%s"):format(itemStr, campStr, tostring(rawMsg or code))
    end

    if code == "material" then
        local pitText, expText, hasPit = describeResourceSupport(context, itemId, en)
        local cause = (en and "Missing raw material: %s (%s).\n%s\n%s"
            or "缺少上游原材料：%s（%s）。\n%s\n%s"):format(itemStr, tostring(rawMsg or "库存不足"), pitText, expText)
        local steps = hasPit and {
            en and "Keep Pal Auto-Assign ON so idle workers automatically fill the gathering pit."
                or "保持右侧「帕鲁自动调度：开」，系统会自动派闲置采集/采矿帕鲁补齐原料。",
            en and "Check if the gathering pit is reachable and has free worker slots."
                or "若长时间无产出，检查对应采集点路径是否被阻挡或工作位已满。",
            en and "Click 'Re-plan & Retry' once raw stock starts arriving."
                or "原料入库后系统会自动继续下单，也可点击下方「立即重规划并重试」。",
        } or {
            en and ("Build a gathering pit for %s in any guild base, or mine it directly."):format(itemStr)
                or ("在任意据点建造可产出「%s」的采集/采矿设施，系统即可自动派帕鲁收集。"):format(itemStr),
            en and "If no pit exists for this material, send Pals via the Pal Expedition Station."
                or "若该材料无法由采集点产出，可前往帕鲁远征所选定含该掉落的远征任务派遣帕鲁收集。",
            en and "Click 'Re-plan & Retry' after replenishing or triggering an expedition."
                or "补充库存或远征归来后，点击下方「立即重规划并重试」恢复生产。",
        }
        return orderSummary, cause, steps
    elseif code == "stall" then
        local cause = (en and "Active order made zero progress for over 90 seconds (%s). Usually caused by no assigned Pal, blocked pathing, low SAN/hungry Pal, or unpowered electric station."
            or "进行中的生产订单已连续 90 秒以上进度无变化（%s）。常见原因：设备无对应适应性帕鲁在岗、帕鲁卡路径、电力不足或帕鲁饥饿/低 SAN。"):format(tostring(rawMsg or ""))
        local steps = {
            en and "Open 'Pal Advisor' to see which suitability Pal is missing at this base."
                or "点击下方「帕鲁顾问诊断」，核查该据点是否缺少对应适应性帕鲁或设备未通电。",
            en and "Verify the station is powered and Pals can walk to it without obstacles."
                or "确认生产设备未被建筑阻挡且发电设施正常供电。",
            en and "Click 'Re-plan & Retry' to trigger a fresh scan and Pal auto-dispatch."
                or "处理后点击「立即重规划并重试」，立即重新扫描并触发帕鲁自动调度。",
        }
        return orderSummary, cause, steps
    elseif code == "access" then
        local cause = (en and "Vanilla safety gate requires being inside the production/destination base (%s) before placing orders or moving items."
            or "为遵循原版安全校验，下单或调拨需要角色位于目标生产据点（%s）范围内，当前角色不在该据点内。"):format(campStr)
        local steps = {
            en and ("Fast-travel to base '%s' so the controller can submit the order safely."):format(campStr)
                or ("传送回据点「%s」，系统将在进入范围后自动继续下单或调拨。"):format(campStr),
            en and "Or click 'Production' / 'Transfers' to inspect queued orders across camps."
                or "也可点击「查看生产作业」或「查看据点调拨」核对各据点状态。",
        }
        return orderSummary, cause, steps
    elseif code == "energy" then
        local cause = en and "Target crafting station reports insufficient power (Energy Waiting)."
            or "目标生产设备处于「电力不足」等待状态，原版引擎拒绝启动生产。"
        local steps = {
            en and "Assign an Electric Pal to your Power Generator or add another generator."
                or "检查该据点发电机是否通电，确保有发电适应性帕鲁在岗。",
            en and "Click 'Re-plan & Retry' once power is restored."
                or "电力恢复后点击「立即重规划并重试」立即恢复下单。",
        }
        return orderSummary, cause, steps
    elseif code == "station" or code == "recipe" then
        local cause = (en and "No unlocked/built station in the guild bases can craft %s (%s)."
            or "当前公会据点中没有已建成且解锁对应配方的生产设备来制造「%s」（%s）。"):format(itemStr, tostring(rawMsg or ""))
        local steps = {
            en and "Unlock the recipe in Technology and build the required crafting bench/furnace."
                or "确认已在科技树解锁该配方，并在据点建造对应的作业台/熔炉/流水线。",
            en and "Click 'Re-plan & Retry' to refresh unlocked recipes immediately."
                or "建造完成后点击「立即重规划并重试」刷新配方缓存并重新派单。",
        }
        return orderSummary, cause, steps
    elseif code == "blocked" then
        local cause = (en and "An earlier order or transfer was interrupted before confirmation (%s). Automation paused to protect your inventory from duplicate orders."
            or "上一笔订单或据点调拨在确认前中断（%s）。为避免重复下单或物资错账，系统已自动暂停等待核验。"):format(tostring(rawMsg or ""))
        local steps = {
            en and "Click 'Production' or 'Transfers' below to inspect the pending record."
                or "点击下方「查看生产作业」或「查看据点调拨」，核对游戏内仓库与设备队列是否一致。",
            en and "After confirming in-game, click 'Confirm Takeover' (or Ctrl+Shift+R) to clear the lock."
                or "核对无误后点击「确认接管」（或按 Ctrl+Shift+R）解除锁定并恢复自主执行。",
        }
        return orderSummary, cause, steps
    end

    local cause = tostring(rawMsg or code or (en and "Execution blocked" or "执行受阻"))
    local steps = {
        en and "Inspect the affected station and base inventory."
            or "检查对应据点的生产设备队列与材料库存。",
        en and "Click 'Re-plan & Retry' to clear retry backoff and re-evaluate immediately."
            or "点击下方「立即重规划并重试」清除重试冷却并立即重新评估。",
    }
    return orderSummary, cause, steps
end

local function buildGoalExceptions(context, evalRows, en)
    local exceptions, seen = {}, {}
    local needsReview = false
    local function addExc(key, title, detail, canReview, severity, trace)
        if seen[key] or #exceptions >= 4 then return end
        seen[key] = true
        if canReview then needsReview = true end
        local entry = {
            code = key, title = title, detail = detail,
            canReview = canReview == true, severity = severity or "error",
        }
        if type(trace) == "table" then
            entry.orderSummary = trace.orderSummary
            entry.cause = trace.cause
            entry.steps = trace.steps
            entry.itemId = trace.itemId
            entry.campId = trace.campId
            entry.goalId = trace.goalId
        end
        exceptions[#exceptions + 1] = entry
    end
    if blocked then
        local hasManual = false
        for _, rec in pairs(deliveries) do
            if rec.manual then hasManual = true; break end
        end
        local summary, cause, steps = buildTraceForCode(context, "blocked", nil, nil, blocked, nil, en)
        addExc("blocked", en and "Manual verification required" or "需要人工核验",
            blocked, hasManual, "error", { orderSummary = summary, cause = cause, steps = steps })
    end
    -- Stalled active orders (>= 90s with zero progress change)
    if goalRuntime and goalRuntime.stallDiagnostics then
        local stallKeys = {}
        for item in pairs(goalRuntime.stallDiagnostics) do stallKeys[#stallKeys + 1] = item end
        table.sort(stallKeys)
        for _, item in ipairs(stallKeys) do
            local stDiag = goalRuntime.stallDiagnostics[item]
            local itemStr = itemLabel(context, item)
            local campStr = stDiag.camp and dashboard.campLabel(snapshot, stDiag.camp) or ""
            local detail = stDiag.message or ""
            if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
            local summary, cause, steps = buildTraceForCode(context, "stall", item, stDiag.camp, detail, nil, en)
            addExc("stall:" .. item,
                (en and "Production stalled · " or "生产停滞 · ") .. itemStr,
                detail, false, "error", { orderSummary = summary, cause = cause, steps = steps, itemId = item, campId = stDiag.camp })
        end
    end
    -- Per-goal persistent blockers (so running Goal B never hides Goal A's exception!)
    for _, row in ipairs(evalRows or {}) do
        if row.state == "blocked" and row.exception then
            local exc = row.exception
            local excItem = exc.item or row.itemId
            local itemStr = exc.item and exc.item ~= row.itemId and (" · " .. itemLabel(context, exc.item)) or ""
            local title = (row.itemLabel or row.itemId) .. " (" .. (row.campLabel or row.campName or "*") .. ")"
            local detail = (exc.message or exc.code or "") .. itemStr
            local summary, cause, steps = buildTraceForCode(context, exc.code or "unknown", excItem, exc.camp or row.campId, detail, row, en)
            addExc("row:" .. row.id, title, detail, false, "error", {
                orderSummary = summary, cause = cause, steps = steps,
                itemId = excItem, campId = exc.camp or row.campId, goalId = row.id,
            })
        end
    end
    if lastDiagnostic and lastDiagnostic.code then
        local c = lastDiagnostic.code
        if c ~= "covered" and c ~= "queue" and c ~= "delivery" and c ~= "recovery" then
            local itemStr = lastDiagnostic.item and itemLabel(context, lastDiagnostic.item) or ""
            local campStr = lastDiagnostic.camp and dashboard.campLabel(snapshot, lastDiagnostic.camp) or ""
            local detail = lastDiagnostic.message or ""
            if itemStr ~= "" then detail = detail .. " · " .. itemStr end
            if campStr ~= "" then detail = detail .. " (" .. campStr .. ")" end
            local rowKey = lastDiagnostic.goalId and ("row:" .. lastDiagnostic.goalId) or nil
            if not (rowKey and seen[rowKey]) then
                local summary, cause, steps = buildTraceForCode(context, c, lastDiagnostic.item, lastDiagnostic.camp, detail, nil, en)
                addExc("diag:" .. c .. ":" .. tostring(lastDiagnostic.item),
                    en and ("Blocked: " .. c) or ("执行受阻 · " .. (lastDiagnostic.message or c)),
                    detail, false, "error", {
                        orderSummary = summary, cause = cause, steps = steps,
                        itemId = lastDiagnostic.item, campId = lastDiagnostic.camp, goalId = lastDiagnostic.goalId,
                    })
            end
        end
    end
    if goalRuntime and goalRuntime.failures then
        local failKeys = {}
        for key in pairs(goalRuntime.failures) do failKeys[#failKeys + 1] = key end
        table.sort(failKeys)
        for _, key in ipairs(failKeys) do
            local rec = goalRuntime.failures[key]
            if rec and rec.escalated and rec.diagnostic then
                local d = rec.diagnostic
                local detail = (d.message or key) .. (d.item and (" · " .. itemLabel(context, d.item)) or "")
                local summary, cause, steps = buildTraceForCode(context, d.code or "unknown", d.item, d.camp, detail, nil, en)
                addExc("fail:" .. key,
                    en and "Auto-retry exhausted" or "自动重试已达上限",
                    detail, false, "error", {
                        orderSummary = summary, cause = cause, steps = steps,
                        itemId = d.item, campId = d.camp, goalId = d.goalId,
                    })
            end
        end
    end
    return exceptions, needsReview
end

local function draw(context, rows, selection, plan, drawOpts)
    local status = displayedPlan or "库存与目标管理 · 设定目标后预览下一步"
    if snapshot.incomplete then status = "据点或仓库正在同步 · 暂缓下单" end
    if blocked then status = blocked end
    local function labelItem(id) return itemLabel(context, id) end
    local lang = cfg.language or "zh-CN"
    local en = lang == "en-US"
    local canAck = not journalError and not goalError and not automation
    local content
    if section == "goal_console" then
        normalizeGoalCampId()
        local evalRes = goalLoaded and goalMod.evaluate(snapshot, goalList, goalRuntime, {
            defaultHysteresisPct = cfg.goalHysteresisPct or 10,
            diagnostic = lastDiagnostic,
        }) or { rows = {}, activeGoals = {}, suitabilityDemands = {} }
        for _, row in ipairs(evalRes.rows) do
            row.itemLabel = labelItem(row.itemId)
            row.campLabel = row.campId == "*" and t("goal_camp_any") or dashboard.campLabel(snapshot, row.campId)
        end
        local candidates, candPage, candPages, totalCandidates = findGoalCandidates(context, goalQuery, goalCandPage)
        goalCandPage = candPage
        local exceptions, needsReview = buildGoalExceptions(context, evalRes.rows, en)
        activeExceptions = exceptions
        if selectedException then
            local matched = nil
            for _, ex in ipairs(exceptions) do
                if ex.code == selectedException.code then matched = ex; break end
            end
            selectedException = matched or selectedException
        end
        local dispatchedPals = buildDispatchedPals(context, en)
        local expeditionSummary, expeditionActionKind = buildExpeditionSummary(en)
        local selStock, selCraftable, selPending = nil, nil, nil
        if goalItemId then
            selStock = goalLoaded and goalMod.campStock(snapshot, goalCampId, goalItemId) or ((snapshot and snapshot.stock and snapshot.stock[goalItemId]) or 0)
            selCraftable = (planner.maxCraftable and snapshot) and planner.maxCraftable(snapshot, goalItemId) or 0
            selPending = goalLoaded and goalMod.campPending(snapshot, goalCampId, goalItemId) or ((snapshot and snapshot.pending and snapshot.pending[goalItemId]) or 0)
        end
        local palPlanNote = nil
        if #detectedConflicts > 0 then
            palPlanNote = en and ("Conflicting mod detected (" .. table.concat(detectedConflicts, ", ") .. "); Pal auto-assign locked read-only.")
                or ("检测到同类 MOD（" .. table.concat(detectedConflicts, ", ") .. "），帕鲁调度已锁定为只读。")
        elseif lastPalDispatchNote and lastPalDispatchNote ~= "" then
            palPlanNote = lastPalDispatchNote
        elseif cfg.palAutoDispatch == false then
            palPlanNote = en and "Pal auto-assign is OFF (vanilla AI & manual locks active)."
                or "帕鲁自动调度已关闭（保持原版 AI 与手动锁定）。"
        elseif workforceSnapshot and workforceSnapshot.readable then
            local managedCount = 0
            for _ in pairs(modManagedPals) do managedCount = managedCount + 1 end
            if managedCount > 0 then
                palPlanNote = en and ("Pal auto-assign active: %d assigned (%d base Pals, locks respected)."):format(managedCount, workforceSnapshot.totalWorkers or 0)
                    or ("帕鲁自动调度运行中 · 已调配 %d / %d 只在岗帕鲁（尊重锁定）"):format(managedCount, workforceSnapshot.totalWorkers or 0)
            else
                palPlanNote = en and ("Pal auto-assign ready: %d base Pals monitored (locks respected)."):format(workforceSnapshot.totalWorkers or 0)
                    or ("帕鲁自动调度就绪 · 已监测 %d 只在岗帕鲁（严格尊重手动锁定）"):format(workforceSnapshot.totalWorkers or 0)
            end
        else
            palPlanNote = en and "Pal auto-assign ready (activates automatically when running)."
                or "帕鲁自动调度就绪 · 启动自主执行后自动匹配最佳帕鲁。"
        end
        local campLabel = goalCampId == "*" and t("goal_camp_any")
            or (snapshot.campById and snapshot.campById[goalCampId] and dashboard.campLabel(snapshot, goalCampId) or t("goal_camp_any"))
        content = dashboard.goalConsole(snapshot, evalRes.rows, {
            lang = lang,
            automation = automation,
            blocked = blocked,
            status = blocked and "blocked" or (snapshot.incomplete and "syncing" or (automation and "running" or "paused")),
            campLabel = campLabel,
            campId = goalCampId,
            itemLabel = goalItemId and labelItem(goalItemId) or nil,
            itemId = goalItemId,
            selectedStock = selStock,
            selectedCraftable = selCraftable,
            selectedPending = selPending,
            candidates = candidates,
            candPage = candPage,
            candPages = candPages,
            totalCandidates = totalCandidates,
            searchQuery = goalQuery,
            searchDraft = goalSearchDraft,
            forceSearchText = drawOpts and drawOpts.forceSearchText == true or false,
            targetDraft = goalTargetDraft,
            forceTargetText = drawOpts and drawOpts.forceTargetText == true or false,
            targetError = goalTargetError,
            dispatchedPals = dispatchedPals,
            expeditionSummary = expeditionSummary,
            expeditionActionKind = expeditionActionKind,
            autoExpedition = cfg.experimentalAutoExpedition == true,
            exceptions = exceptions,
            selectedException = selectedException,
            needsReview = needsReview,
            currentAction = displayedPlan,
            palPlanNote = palPlanNote,
            palAutoDispatch = cfg.palAutoDispatch ~= false,
            page = viewPage,
        })
    elseif section == "overview" then
        content = dashboard.home(snapshot, goals, {
            lang = lang, itemLabel = labelItem, status = status, automation = automation,
            blocked = blocked, deliveries = deliveries,
            canAcknowledge = canAck, reviewChecked = reviewChecked,
            currentCamp = context.currentCamp, diagnostic = lastDiagnostic,
        })
    elseif section == "inventory" then
        content = {
            heading = en and "Stock and targets" or "库存与目标",
            scope = inventoryScope(),
            query = query,
            searchDraft = searchDraft,
            forceSearchText = drawOpts and drawOpts.forceSearchText == true or false,
            forceTargetText = drawOpts and drawOpts.forceTargetText == true or false,
            rows = rows,
            selection = selection,
            incomplete = snapshot.incomplete,
            targetDraft = targetDraft,
            targetError = targetError,
        }
    elseif section == "production" then
        content = dashboard.production(snapshot, deliveries, labelItem, lang, { canAcknowledge = canAck })
    elseif section == "logistics" then
        content = dashboard.logistics(snapshot, deliveries[false], transfers,
            context.currentCamp and plan or nil, labelItem, lang, { canAcknowledge = canAck })
    elseif section == "advisor" then
        local details = {}
        local structured = nil
        local stratName = advisorLoaded and advisor.strategyLabels[cfg.advisorStrategy] or "综合收益"
        if cfg.advisorEnabled == false then
            details = { en and "Pal advisor is turned off in Settings." or "帕鲁工业顾问已在「设置」中关闭。" }
        elseif advisorLoaded then
            if not (workforceSnapshot and workforceSnapshot.readable) and workforceLoaded then
                local nowSec = os.time()
                if (nowSec - lastWorkforceScanAt) >= 15 then
                    lastWorkforceScanAt = nowSec
                    local okWf, scanned = pcall(workforce.scan, context, snapshot, { liveActors = true })
                    if okWf and scanned then workforceSnapshot = scanned end
                end
            end
            local advOpts = {
                strategy = cfg.advisorStrategy,
                advanced = cfg.advisorAdvanced,
                spoilerHide = cfg.spoilerHide,
                currentCamp = context.currentCamp,
            }
            local ok, result = pcall(advisor.describe, lastDiagnostic, context, snapshot, function(ctx, id) return itemLabel(ctx, id) end, workforceSnapshot, advOpts)
            details = ok and result or { "工业顾问暂不可用" }
            if advisor.viewModel then
                local okVm, vm = pcall(advisor.viewModel, lastDiagnostic, context, snapshot, function(ctx, id) return itemLabel(ctx, id) end, workforceSnapshot, advOpts)
                if okVm and type(vm) == "table" then structured = vm end
            end
            if workforceOptLoaded and cfg.workforceOptEnabled ~= false and workforceSnapshot and workforceSnapshot.readable then
                local okOpt, optPlan = pcall(workforceOpt.plan, snapshot, workforceSnapshot, lastDiagnostic, workforceOptState, {
                    conflicts = detectedConflicts, advisoryOnly = true, previewOnly = true,
                })
                if okOpt and optPlan then
                    if optPlan.actions and optPlan.actions[1] then
                        details[#details + 1] = "岗位优化：" .. optPlan.actions[1].reason
                        if structured and structured.extraNotes then
                            structured.extraNotes[#structured.extraNotes + 1] = "岗位优化：" .. optPlan.actions[1].reason
                        end
                    elseif optPlan.summary and optPlan.summary ~= "" then
                        details[#details + 1] = "岗位优化：" .. optPlan.summary
                    end
                end
            end
            if simLoaded and cfg.advisorAdvanced then
                local okSim, sim = pcall(simulator.simulate, snapshot, workforceSnapshot, lastDiagnostic)
                if okSim and sim and sim.scenarios and sim.scenarios[1] then
                    local simLine = ("扩建模拟：%s → %s"):format(sim.scenarios[1].label, sim.scenarios[1].impact)
                    details[#details + 1] = simLine
                    if structured and structured.extraNotes then structured.extraNotes[#structured.extraNotes + 1] = simLine end
                end
                local okGlob, gPlan = pcall(simulator.globalPlan, snapshot, goals, workforceSnapshot, cfg)
                if okGlob and gPlan and gPlan.recommendations and gPlan.recommendations[1] then
                    local globLine = "全局规划：" .. gPlan.recommendations[1].message
                    details[#details + 1] = globLine
                    if structured and structured.extraNotes then structured.extraNotes[#structured.extraNotes + 1] = globLine end
                end
            end
        else
            details = { "工业顾问暂不可用" }
        end
        content = {
            heading = en and "Pal advisor" or "帕鲁顾问",
            advisorEnabled = cfg.advisorEnabled ~= false,
            advanced = cfg.advisorAdvanced == true,
            strategyButton = (en and "Strategy: %s" or "策略：%s"):format(stratName),
            details = details,
            structured = structured,
        }
    elseif section == "history" then
        local row = rows[selection]
        local metrics, estimate
        if historyLoaded and row then
            local okM, sampled = pcall(history.metrics, observations, row.id)
            if okM then metrics = sampled end
            if forecastLoaded and goals[row.id] and cfg.forecastMode ~= "off" then
                local okF, est = pcall(forecast.estimate, observations, row.id, goals[row.id])
                if okF then estimate = est end
            end
        end
        content = dashboard.stockTrend(row, metrics, estimate, lang)
        content.itemCount = #rows
    else
        content = dashboard.settings(cfg, settingSelection, detectedConflicts, blueprintNotice)
        content.notice = settingError
    end
    if content.rows then
        local perPage = rowsPerPage
        if section == "goal_console" then
            perPage = 7
        elseif section == "settings" then
            perPage = math.max(rowsPerPage, #content.rows)
        elseif section == "production" or section == "logistics" then
            perPage = content.canTakeover and 9 or 10
        end
        content.pages = math.max(1, math.ceil(#content.rows / perPage))
        local activeIdx = content.selection or 1
        content.page = content.selection and math.floor((activeIdx - 1) / perPage) + 1
            or math.max(1, math.min(viewPage, content.pages))
        if not content.selection then viewPage = content.page end
        content.first = (content.page - 1) * perPage + 1
        content.last = math.min(content.page * perPage, #content.rows)
        if section == "inventory" then
            for idx = content.first, content.last do
                local row = content.rows[idx]
                if row and not row.labelResolved then
                    local base = itemLabel(context, row.id)
                    row._baseLabel = base
                    row.label = base
                    row.labelResolved = true
                end
            end
            local selRow = content.selection and content.rows[content.selection]
            if selRow and not selRow.labelResolved then
                local base = itemLabel(context, selRow.id)
                selRow._baseLabel = base
                selRow.label = base
                selRow.labelResolved = true
            end
            local baseCounts = {}
            for _, row in ipairs(content.rows) do
                local base = (row.labelResolved and row._baseLabel) or changedLabels[row.id] or row._baseLabel or row.label
                baseCounts[base] = (baseCounts[base] or 0) + 1
            end
            for idx = content.first, content.last do
                local row = content.rows[idx]
                if row then
                    local base = row._baseLabel or row.label
                    if (baseCounts[base] or 0) > 1 then
                        row.label = base .. "  ·  " .. row.id
                    else
                        row.label = base
                    end
                end
            end
            if selRow then
                local base = selRow._baseLabel or selRow.label
                if (baseCounts[base] or 0) > 1 then
                    selRow.label = base .. "  ·  " .. selRow.id
                else
                    selRow.label = base
                end
            end
        end
    end
    content.page = content.page or viewPage
    local modeLabel = blocked and t("status_manual") or (automation and t("status_running") or t("status_paused"))
    local shown, clamped = pcall(panel.show, context, {
        title = section == "goal_console" and t("goal_console_title") or t("title"),
        modeLabel = modeLabel,
        tabs = dashboard.localizedTabs(lang),
        section = section,
        lang = lang,
        automation = automation,
        blocked = blocked,
        content = content,
    })
    if shown then
        if type(clamped) == "number" then viewPage = math.max(1, clamped) end
    else
        pcall(panel.close, context)
        log("Panel unavailable: " .. tostring(clamped))
    end
end

local function activeRejections(now)
    now = now or os.time()
    local active = {}
    local earliestExpiry = nil
    for id, entry in pairs(rejected) do
        if entry.attempts >= 3 then
            active[id] = entry
        elseif entry.expiry > now then
            active[id] = entry
            if not earliestExpiry or entry.expiry < earliestExpiry then
                earliestExpiry = entry.expiry
            end
        end
    end
    return active, earliestExpiry
end

local function updatePlan(context, action, why)
    displayedPlan = nil
    if action and action.kind == "produce" then
        local verb = action.station.camp == context.currentCamp and "计划生产" or "到达目标据点后生产"
        displayedPlan = ("%s · %s  ×%d"):format(verb, itemLabel(context, action.item), action.batches * action.recipe.count)
    elseif action and action.kind == "transfer" then
        displayedPlan = ("计划调拨 · %s  ×%d"):format(itemLabel(context, action.item), action.amount)
    elseif next(goals) and why then
        displayedPlan = why.item and ("%s · %s"):format(why.message, itemLabel(context, why.item)) or why.message
    end
end

local function setTarget(profile, item, target)
    if goalError then error(goalError) end
    if not item:match("^[%w_%-]+$") then error("不能保存此物品 ID") end
    local previous = goals[item]
    local prevList = cloneGoalList(goalList)
    if goalLoaded then
        local gid = goalMod.makeId("*", item)
        if target > 0 then
            local okUp, errUp = goalMod.upsert(goalList, "*", item, target, { enabled = true, hysteresisPct = cfg.goalHysteresisPct or 10 })
            if not okUp then error(errUp) end
        else
            goalMod.remove(goalList, gid)
        end
        if goalRuntime and goalRuntime.met then goalRuntime.met[gid] = nil end
        if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[gid] = nil end
    end
    goals[item] = target > 0 and target or nil
    local saved, message = pcall(function()
        if goalLoaded and goalsPath then
            local okW, errW = goalMod.write(goalsPath, goalList, journal.replace)
            if not okW then error(errW or "无法保存目标配置") end
            syncLegacyGoalsFromList()
        end
        saveGoals(profile)
    end)
    if not saved then
        goals[item] = previous
        goalList = prevList
        error(message)
    end
    cachedRows = nil
    planDirty = true
end

local function position(rows, id)
    for i, row in ipairs(rows) do if row.id == id then return i end end
    return 1
end

local function saveJournal()
    local saved, reason = journal.write(journalPath, deliveries)
    if not saved then
        journalError = "任务记录无法保存 · 补货已暂停"
        error(reason)
    end
end

local function reconcileDeliveries(nextSnapshot)
    local previousBlocked = blocked
    blocked = journalError or goalError
    nextSnapshot.manualReview = {}
    local changed = false
    local awaitingSubmission = false
    local now = os.time()
    for key, record in pairs(deliveries) do
        if record.kind == "T" then
            record.manual = true
            nextSnapshot.manualReview[record.item] = true
            blocked = blocked or "调拨待核验 · 补货已暂停"
        else
            nextSnapshot.awaiting[record.item] = record.first
            if not nextSnapshot.incomplete then
                local since, manual = record.missingSince, record.manual == true
                local state, missing = journal.observe(record, nextSnapshot, now)
                if since ~= record.missingSince or manual ~= (record.manual == true) then changed = true end
                nextSnapshot.inTransit[record.item] = missing
                if state == "received" then
                    local leadSec = record.startedAt and math.max(1, now - record.startedAt) or nil
                    if historyLoaded then
                        pcall(history.recordDelivery, observations, record.item, record.count, leadSec, now)
                    end
                    if apiLoaded then
                        extApi.emit("delivery", { item = record.item, count = record.count, leadSec = leadSec, at = now })
                    end
                    deliveries[key], nextSnapshot.awaiting[record.item] = nil, nil
                    changed = true
                    log("Delivery inferred from station and camp stock: " .. record.item)
                elseif state == "seen" then
                    record.seen, changed = true, true
                end
            end
            if record.manual and deliveries[key] then
                nextSnapshot.manualReview[record.item] = true
                blocked = blocked or ("订单待核验 · " .. record.item)
            elseif not record.seen then
                awaitingSubmission = true
            end
        end
    end
    if blocked then
        automation = false
        if blocked ~= previousBlocked then reviewChecked = false end
    else
        reviewChecked = false
    end
    if changed then saveJournal() end
    nextSnapshot.pending = {}
    for _, category in ipairs({ nextSnapshot.queued, nextSnapshot.buffered, nextSnapshot.inTransit }) do
        for item, count in pairs(category) do
            nextSnapshot.pending[item] = (nextSnapshot.pending[item] or 0) + count
        end
    end
    return awaitingSubmission
end

local function execute(context, nextSnapshot, action)
    local result, reason, code, key
    local execOpts = { experimentalRemoteDispatch = cfg.experimentalRemoteDispatch == true }
    if action.kind == "produce" then
        local orderedBatches = action.batches
        local count = orderedBatches * action.recipe.count
        local camp = nextSnapshot.campById[action.station.camp]
        key = action.station.id .. "/" .. action.recipe.id
        local now = os.time()
        result, reason, code = game.startOrder(context, action.station, action.recipe, action.batches, function(actualBatches)
            if type(actualBatches) == "number" and actualBatches >= 1 then
                orderedBatches = actualBatches
                count = actualBatches * action.recipe.count
            end
            deliveries[action.item] = {
                kind = "P", item = action.item, first = action.station.id,
                second = camp.id, count = count, baseline = camp.stock[action.item] or 0, recipe = action.recipe.id,
                missingSince = now, startedAt = now, storageKey = camp.storageKey,
            }
            saveJournal()
        end, execOpts)
        if result ~= nil then
            rejected[key] = nil
            if goalLoaded then goalMod.clearFailure(goalRuntime, key) end
            nextSnapshot.awaiting[action.item] = action.station.id
            nextSnapshot.pending[action.item] = (nextSnapshot.pending[action.item] or 0) + count
            if result then
                deliveries[action.item].seen = true
                saveJournal()
                nextSnapshot.queued[action.item] = (nextSnapshot.queued[action.item] or 0) + count
                action.station.queueItem, action.station.queueCount = action.item, count
                log(("Automatic order accepted: %s ×%d"):format(action.recipe.id, orderedBatches))
                return ("已下单 %s ×%d"):format(itemLabel(context, action.item), count)
            end
            nextSnapshot.inTransit[action.item] = count
            return "已提交订单，等待设备确认"
        end
    else
        key = planner.routeKey(action.source, action.destination, action.item)
        result, reason, code = game.move(context, nextSnapshot, action, function(amount)
            deliveries[false] = {
                kind = "T", item = action.item, first = action.source,
                second = action.destination, count = amount, baseline = 0,
            }
            saveJournal()
        end, execOpts)
        if result then
            local now = os.time()
            rejected[key] = nil
            if goalLoaded then goalMod.clearFailure(goalRuntime, key) end
            deliveries[false] = nil
            saveJournal()
            local ev = {
                at = now, item = action.item, amount = result,
                source = action.source, destination = action.destination,
            }
            dashboard.addTransfer(transfers, ev)
            if historyLoaded then pcall(history.recordTransfer, observations, action.item, result, now) end
            if apiLoaded then extApi.emit("transfer", ev) end
            log(("Automatic transfer confirmed: %s ×%d"):format(action.item, result))
            return ("已调拨 %s ×%d"):format(itemLabel(context, action.item), result)
        end
        if result == false then
            automation = false
            deliveries[false].manual = true
            nextSnapshot.manualReview[action.item] = true
            blocked = "调拨待核验 · 补货已暂停"
            reviewChecked = false
            saveJournal()
            log(blocked)
            return blocked
        end
    end
    local now = os.time()
    local diag = {
        code = code or (action.kind == "transfer" and "transport" or "unknown"),
        message = reason,
        item = action.item,
        goal = action.goal,
        goalId = action.goalId,
        camp = action.destination or (action.station and action.station.camp),
        station = action.station and action.station.id,
        suitability = action.station and action.station.workSuitability,
    }
    local backoff = goalLoaded and goalMod.recordFailure(goalRuntime, key, diag, now) or nil
    local previous = rejected[key]
    local attempts = backoff and backoff.attempts or (previous and previous.attempts + 1 or 1)
    rejected[key] = {
        attempts = attempts,
        expiry = backoff and backoff.untilTime or (now + 30),
        diagnostic = diag,
    }
    return reason
end

local function releaseAllModManagedPals(context, reasonTag)
    if not context or not game.unassignWorker then
        return
    end
    local released = 0
    for instKey, entry in pairs(modManagedPals) do
        local ok, done, err = pcall(game.unassignWorker, context, entry.campGuid, entry.workGuid, entry.palIdTable)
        if ok and done then
            modManagedPals[instKey] = nil
            released = released + 1
            log(("Pal auto-dispatch released %s (%s)"):format(tostring(entry.palName or instKey), tostring(reasonTag or "reset")))
        else
            log(("Pal auto-dispatch release deferred for %s: %s"):format(
                tostring(entry.palName or instKey), tostring(ok and err or done)))
        end
    end
    if released > 0 then
        lastPalDispatchNote = ("已释放 %d 只自动调配帕鲁，交还原版 AI。"):format(released)
    end
end

local function updateOrderStalls(nextSnapshot)
    goalRuntime.stallDiagnostics = goalRuntime.stallDiagnostics or {}
    if not automation then
        orderProgressTrack = {}
        goalRuntime.stallDiagnostics = {}
        return
    end
    if not nextSnapshot or nextSnapshot.incomplete then return end
    local now = nextSnapshot.at or os.time()
    local activeItems = {}
    for _, rec in pairs(deliveries) do
        if rec.kind == "P" and not rec.manual and rec.item and rec.first then
            local st = nextSnapshot.stationIds and nextSnapshot.stationIds[rec.first]
            if st and st.queueItem == rec.item and (st.queueCount or 0) > 0 then
                activeItems[rec.item] = true
                local progBp = math.floor((st.workProgress or 0) * 10000 + 0.5)
                local sig = ("%s:%d:%d"):format(st.id, st.queueCount, progBp)
                local prev = orderProgressTrack[rec.item]
                if not prev or prev.sig ~= sig then
                    orderProgressTrack[rec.item] = { sig = sig, since = now }
                    goalRuntime.stallDiagnostics[rec.item] = nil
                elseif (now - prev.since) >= 90 then
                    goalRuntime.stallDiagnostics[rec.item] = {
                        code = "stall",
                        message = ("设备停滞超90秒（余 %d），请检查路径/供电/帕鲁"):format(st.queueCount),
                        item = rec.item,
                        camp = st.camp,
                        station = st.id,
                        severity = "error",
                    }
                end
            end
        end
    end
    for item in pairs(orderProgressTrack) do
        if not activeItems[item] then
            orderProgressTrack[item] = nil
        end
    end
    for item in pairs(goalRuntime.stallDiagnostics) do
        if not activeItems[item] then
            goalRuntime.stallDiagnostics[item] = nil
        end
    end
end

local runExpeditionCycle

local function runPalAutoDispatch(context, nextSnapshot, allowAssign)
    if not workforceLoaded or not workforce.scanLiveWorkers then return end
    local okScan, scanned = pcall(workforce.scanLiveWorkers, context, nextSnapshot)
    if not okScan or not scanned then return end
    workforceSnapshot = scanned
    if not workforceOptLoaded or not workforceOpt.dispatchPlan then return end
    if not allowAssign and not next(modManagedPals) then return end
    local now = nextSnapshot.at or os.time()
    local allow = allowAssign and (cfg.palAutoDispatch ~= false) and (cfg.workforceOptEnabled ~= false)
    local missingMaterials = nil
    if goalLoaded and #goalList > 0 and planner.collectMissingMaterials then
        local effGoals = select(1, planningInputs())
        local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, effectiveGoalList(effGoals), {
            runtime = goalRuntime,
        })
        if okMiss and type(miss) == "table" then missingMaterials = miss end
    end
    local okPlan, dPlan = pcall(workforceOpt.dispatchPlan, nextSnapshot, workforceSnapshot, modManagedPals, workforceOptState, {
        conflicts = detectedConflicts,
        palAutoDispatch = allow,
        disabledStations = cfg.disabledStations,
        missingMaterials = missingMaterials,
        requirePalIdTable = true,
        deferDwell = true,
        now = now,
        maxPerTick = 2,
    })
    if not okPlan or not dPlan then return end
    for _, u in ipairs(dPlan.unassigns or {}) do
        if u.skipRpc == true then
            modManagedPals[u.instKey] = nil
            log(("Pal auto-dispatch dropped tracking for %s (%s)"):format(
                tostring(u.palName or u.instKey), tostring(u.reason or "reconciled")))
        elseif game.unassignWorker then
            local okU, doneU, errU = pcall(game.unassignWorker, context, u.campGuid, u.workGuid, u.palIdTable)
            if okU and doneU then
                modManagedPals[u.instKey] = nil
                log(("Pal auto-dispatch unassigned %s (%s)"):format(tostring(u.palName or u.instKey), tostring(u.reason or "done")))
            else
                log("Pal auto-dispatch unassign deferred: " .. tostring(okU and errU or doneU))
            end
        end
    end
    if allow and dPlan.mode == "active" and game.assignWorker then
        workforceOptState.lastChangeAt = workforceOptState.lastChangeAt or {}
        for _, a in ipairs(dPlan.assigns or {}) do
            local okA, doneA, errA = pcall(game.assignWorker, context, a.campGuid, a.workGuid, a.palIdTable, {
                palAutoDispatch = true,
            })
            if okA and doneA then
                if a.dwellKey then workforceOptState.lastChangeAt[a.dwellKey] = now end
                modManagedPals[a.instKey] = {
                    instKey = a.instKey,
                    campKey = a.campKey,
                    campGuid = a.campGuid,
                    stationId = a.stationId,
                    stationMasterId = a.stationMasterId,
                    workId = a.workId,
                    workGuid = a.workGuid,
                    palIdTable = a.palIdTable,
                    palName = a.palName,
                    suit = a.suit,
                    rank = a.rank,
                    kind = a.kind or "craft",
                    productItem = a.productItem,
                    assignedAt = now,
                }
                local suitName = (workforce.suitabilityNames and workforce.suitabilityNames[a.suit]) or tostring(a.suit)
                if a.kind == "gather" and a.productItem then
                    lastPalDispatchNote = ("已派 %s 采集 %s (%sLv.%d)"):format(
                        tostring(a.palName), itemLabel(context, a.productItem), suitName, a.rank or 1)
                else
                    lastPalDispatchNote = ("已指派 %s → %s (Lv.%d)"):format(tostring(a.palName), suitName, a.rank or 1)
                end
                log(("Pal auto-dispatch assigned (%s) %s -> station=%s suit=%s Lv.%d spd=%s"):format(
                    tostring(a.kind or "craft"), tostring(a.palName), tostring(a.stationId), suitName, a.rank or 1, tostring(a.speed or 0)))
            else
                log("Pal auto-dispatch assign skipped: " .. tostring(okA and errA or doneA))
            end
        end
    end
end

runExpeditionCycle = function(context, nextSnapshot, missingMaterials, forceRunNow)
    if not nextSnapshot or type(nextSnapshot.expeditions) ~= "table" or #nextSnapshot.expeditions == 0 then
        if forceRunNow then
            lastPalDispatchNote = "当前据点未检测到已建成的帕鲁远征所。"
        end
        return
    end
    local now = nextSnapshot.at or os.time()
    workforceOptState.expeditionAt = workforceOptState.expeditionAt or {}
    local gatherableSet = {}
    for _, g in ipairs(nextSnapshot.gatherers or {}) do
        if g.productItem then gatherableSet[g.productItem] = true end
    end
    local needNonLocal = false
    for mat, qty in pairs(missingMaterials or {}) do
        if type(qty) == "number" and qty > 0 and not gatherableSet[mat] then
            needNonLocal = true
            break
        end
    end

    -- Ready expeditions can launch while completed missions await native collection.
    if not game.startExpedition then return end
    local launched, lastErr = false, nil
    for _, exp in ipairs(nextSnapshot.expeditions) do
        local lastExp = workforceOptState.expeditionAt[exp.id]
        if exp.state == 1 and (forceRunNow or not lastExp or (now - lastExp) >= 60) then
            if game.resolveExpeditionDetails then
                pcall(game.resolveExpeditionDetails, context, exp)
            end
            local allowFallback = forceRunNow or (needNonLocal and exp.targetMissionId ~= nil)
            local picked = workforceOptLoaded and workforceOpt.selectExpeditionMission
                and workforceOpt.selectExpeditionMission(exp, missingMaterials, gatherableSet, { allowFallback = allowFallback })
                or (allowFallback and exp.targetMissionId and { missionId = exp.targetMissionId, fallback = true } or nil)
            if picked and picked.missionId then
                local okE, doneE, msgE = pcall(game.startExpedition, context, exp, {
                    autoExpedition = true,
                    missionId = picked.missionId,
                })
                workforceOptState.expeditionAt[exp.id] = now
                if okE and doneE then
                    launched = true
                    exp.state = 2
                    exp.targetMissionId = picked.missionId
                    local matchStr = ""
                    if picked.matched and #picked.matched > 0 then
                        matchStr = "（补缺：" .. itemLabel(context, picked.matched[1]) .. "）"
                    end
                    lastPalDispatchNote = ("已派遣远征：%s%s"):format(tostring(picked.missionId), matchStr)
                    log(("Expedition started: %s mission=%s hasUi=%s"):format(
                        tostring(exp.id), tostring(picked.missionId), tostring(exp.hasUiModel)))
                    break
                else
                    lastErr = tostring(okE and msgE or doneE)
                    log(("Expedition skipped (%s): %s"):format(tostring(exp.id), lastErr))
                end
            elseif forceRunNow then
                lastErr = "未检测到可选远征任务（请靠近或打开一次远征所界面）"
            end
        end
    end
    if forceRunNow and not launched and lastErr then
        lastPalDispatchNote = "远征派遣提示：" .. lastErr
    end
end

local function refreshImpl(context, scheduled, inspect, manual, forceExpedition, forceRecipeReload)
    local started = manual and os.clock()
    if (forceRecipeReload or not snapshot) and game.invalidateRecipeEligibility then
        game.invalidateRecipeEligibility()
    end
    local nextSnapshot = game.snapshot(context)
    if started then
        log(("Manual inventory scan elapsed=%.1f ms camps=%d chests=%d stations=%d incomplete=%s"):format(
            (os.clock() - started) * 1000, #nextSnapshot.camps, nextSnapshot.chests,
            #nextSnapshot.stations, tostring(nextSnapshot.incomplete == true)))
    end
    nextSnapshot.at = os.time()
    if inspect or not snapshot or #nextSnapshot.camps ~= #snapshot.camps or nextSnapshot.chests ~= snapshot.chests
        or #nextSnapshot.stations ~= #snapshot.stations or #(nextSnapshot.gatherers or {}) ~= #(snapshot.gatherers or {})
        or #(nextSnapshot.expeditions or {}) ~= #(snapshot.expeditions or {}) or nextSnapshot.incomplete ~= snapshot.incomplete then
        local recipeCount = 0
        for _ in pairs(nextSnapshot.recipes) do recipeCount = recipeCount + 1 end
        log(("Scan camps=%d chests=%d stations=%d gatherers=%d expeditions=%d recipes=%d incomplete=%s"):format(
            #nextSnapshot.camps, nextSnapshot.chests, #nextSnapshot.stations,
            #(nextSnapshot.gatherers or {}), #(nextSnapshot.expeditions or {}),
            recipeCount, tostring(nextSnapshot.incomplete == true)))
        for idx, exp in ipairs(nextSnapshot.expeditions or {}) do
            log(("Expedition[%d] id=%s state=%s target=%s"):format(
                idx, tostring(exp.id), tostring(exp.state), tostring(exp.targetMissionId)))
        end
    end
    local wasAutomation = automation
    local awaitingSubmission = reconcileDeliveries(nextSnapshot)
    updateOrderStalls(nextSnapshot)
    if goalLoaded then
        goalMod.pruneFailures(goalRuntime, nextSnapshot.at)
        goalRuntime.goalDiagnostics = goalRuntime.goalDiagnostics or {}
        if #goalList > 0 and not nextSnapshot.incomplete then
            local effGoals = select(1, planningInputs())
            goalMod.evaluate(nextSnapshot, effectiveGoalList(effGoals), goalRuntime, {
                defaultHysteresisPct = cfg.goalHysteresisPct or 10,
                diagnostic = lastDiagnostic,
            })
        end
    end
    if automation and scheduled then
        local onlyCamp = cfg.experimentalRemoteDispatch and nil or context.currentCamp
        if awaitingSubmission then
            lastTickMessage = "原版订单待确认 · 暂缓新请求"
        elseif not onlyCamp and not cfg.experimentalRemoteDispatch then
            lastTickMessage = "等待进入生产据点"
        else
            local effectiveGoals, planOpts = planningInputs()
            goalRuntime.goalDiagnostics = {}
            planOpts.goalDiagnostics = goalRuntime.goalDiagnostics
            local action, why
            if goalLoaded and #goalList > 0 and planner.nextForGoals then
                action, why = planner.nextForGoals(nextSnapshot, effectiveGoalList(effectiveGoals), activeRejections(), onlyCamp, planOpts)
            else
                action, why = planner.next(nextSnapshot, effectiveGoals, activeRejections(), onlyCamp, planOpts)
            end
            if action then
                lastTickMessage = execute(context, nextSnapshot, action)
            else
                lastTickMessage = why.message
            end
        end
    end
    if wasAutomation and not automation and next(modManagedPals) ~= nil then
        pcall(releaseAllModManagedPals, context, "auto_paused")
    end
    if not nextSnapshot.incomplete then
        local nowSec = nextSnapshot.at or os.time()
        if automation and scheduled then
            lastWorkforceScanAt = nowSec
            pcall(runPalAutoDispatch, context, nextSnapshot, true)
        elseif (not (workforceSnapshot and workforceSnapshot.readable) or next(modManagedPals) ~= nil)
            and (nowSec - lastWorkforceScanAt) >= 15 then
            lastWorkforceScanAt = nowSec
            pcall(runPalAutoDispatch, context, nextSnapshot, false)
        end
    end
    if (forceExpedition or (automation and scheduled and cfg.experimentalAutoExpedition == true)) and not nextSnapshot.incomplete then
        local missingMaterials = nil
        if goalLoaded and #goalList > 0 and planner.collectMissingMaterials then
            local effGoals = select(1, planningInputs())
            local okMiss, miss = pcall(planner.collectMissingMaterials, nextSnapshot, effectiveGoalList(effGoals), {
                runtime = goalRuntime,
            })
            if okMiss and type(miss) == "table" then missingMaterials = miss end
        end
        pcall(runExpeditionCycle, context, nextSnapshot, missingMaterials, forceExpedition == true)
    end
    for _, station in ipairs(nextSnapshot.stations) do station.model = nil end
    for _, gatherer in ipairs(nextSnapshot.gatherers or {}) do gatherer.model = nil end
    for _, exp in ipairs(nextSnapshot.expeditions or {}) do exp.model = nil; exp.uiModel = nil end
    for _, camp in ipairs(nextSnapshot.camps) do camp.containers = nil end
    snapshot = nextSnapshot
    cachedRows = nil
    planDirty = true
    if historyLoaded then
        local ok, reason = pcall(history.record, observations, nextSnapshot, goals)
        if not ok then historyLoaded = false; log(reason) end
    end
    if apiLoaded then
        extApi.emit("snapshot", {
            at = nextSnapshot.at, camps = #nextSnapshot.camps, chests = nextSnapshot.chests,
            stations = #nextSnapshot.stations, incomplete = nextSnapshot.incomplete == true,
        })
    end
end

local function refresh(context, scheduled, inspect, manual, forceExpedition, forceRecipeReload)
    local ownLock = not refreshing
    if ownLock then refreshing = true end
    local ok, err = pcall(refreshImpl, context, scheduled, inspect, manual, forceExpedition, forceRecipeReload)
    if ownLock then refreshing = false end
    if not ok then error(err) end
end

local function applySettingValue(key, newValue)
    if not configLoaded then return end
    local previous = cfg[key]
    if previous == newValue then return end
    cfg[key] = newValue
    if saveConfig() then
        settingError = nil
        planDirty = true
        if key == "advisorEnabled" and not cfg.advisorEnabled then workforceSnapshot = nil end
    else
        cfg[key] = previous
        settingError = t("settings_save_error")
    end
end

local function toggleSetting(idx, direction)
    if not configLoaded then return end
    local key = dashboard.settingKeys[idx]
    local previous = cfg[key]
    if key == "mode" or key == "forecastMode" then
        local choices = key == "mode" and configMod.modes or configMod.forecastModes
        for index, option in ipairs(choices) do
            if option == previous then
                applySettingValue(key, choices[(index - 1 + direction) % #choices + 1])
                break
            end
        end
    elseif key == "language" then
        applySettingValue("language", i18nLoaded and i18n.nextLanguage(cfg.language) or "zh-CN")
    elseif key == "advisorEnabled" or key == "adaptiveEnabled" then
        applySettingValue(key, previous == false)
    elseif key == "spoilerHide" then
        applySettingValue(key, not previous)
    end
end

local function exportBlueprint(profile)
    if not bpLoaded then return end
    local bpPath = directory .. "../blueprint-" .. profile .. ".tsv"
    local ok, written, reason = pcall(blueprint.export, bpPath, goals, cfg, profile)
    local saved = ok and written
    blueprintNotice = saved and t("blueprint_saved") or t("blueprint_failed")
    log(blueprintNotice)
    if not saved then log(tostring(ok and reason or written)) end
    for index, key in ipairs(dashboard.settingKeys) do
        if key == "blueprint" then settingSelection = index; break end
    end
end

local function closePanel(context, opts)
    if editing then panel.endEdit(context); editing = nil end
    searchDraft, targetDraft, targetError = nil, nil, nil
    selectedException = nil
    panel.close(context, opts)
end

local function handle(action, step)
    local fromMouse = (action == "click" or action == "deferredClick")
    local cachedCtx, cachedReason, playerChecked = nil, nil, false
    local function getPlayer()
        if not playerChecked then
            playerChecked = true
            cachedCtx, cachedReason = game.player()
        end
        return cachedCtx, cachedReason
    end

    if action == "deferredClick" then
        if not panel.isOpen() or type(step) ~= "table" then return end
        action, step = step.action, step
        if not action then return end
    elseif action == "click" then
        if not panel.isOpen() then return end
        local hit = panel.hitTest(getPlayer(), function(deferredAction)
            if type(deferredAction) == "table" then
                schedule("deferredClick", deferredAction)
            end
        end)
        if not hit then return end
        action, step = hit.action, hit
    end
    if fromMouse and action == "refresh" then
        action = "manualRefresh"
    end

    if (action == "toggle" or action == "close") and panel.isOpen() then
        closePanel(getPlayer())
        return
    end
    if action == "cancelEdit" and panel.isOpen() and not editing then
        local cancelCtx = getPlayer()
        if section == "goal_console" and selectedException ~= nil then
            selectedException = nil
            -- fall through to redraw Goal Console without modal
        elseif panel.isTextFocused(cancelCtx) then
            if panel.clearTextFocus then panel.clearTextFocus(cancelCtx) end
            return
        else
            closePanel(cancelCtx, { fromEscape = true })
            return
        end
    end
    if action ~= "toggle" and action ~= "inspect"
        and not panel.isOpen() and not ((automation or next(modManagedPals) ~= nil) and action == "refresh") then return end

    local context, reason = getPlayer()
    if not context then
        if action ~= "refresh" then log(reason) end
        return
    end
    local profile = context.world .. "-" .. context.guild
    if profile ~= snapshotProfile then
        snapshot, snapshotProfile, workforceSnapshot, selected, settingSelection = nil, profile, nil, {}, 1
        goalsPath = directory .. "../goals-" .. profile .. ".tsv"
        goals, goalList, goalError = loadAllGoals(profile)
        goalRuntime = goalLoaded and goalMod.newRuntimeState() or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
        goalCampId = context.currentCamp or "*"
        goalItemId, goalQuery, goalCandPage = nil, "", 1
        goalSearchDraft, goalTargetDraft, goalTargetError = nil, "100", nil
        activeExceptions, selectedException = {}, nil
        lastManualRefreshClock, lastWorkforceScanAt = nil, 0
        orderProgressTrack = {}
        changedLabels = {}
        query, searchDraft, displayedPlan, editing, inventoryAll = "", nil, nil, nil, false
        targetDraft, targetError, reviewChecked = nil, nil, false
        section, viewPage, observations, lastDiagnostic = "goal_console", 1, {}, nil
        cachedRows, transfers, workforceOptState, blueprintNotice, settingError = nil, {}, {}, nil, nil
        modManagedPals, lastPalDispatchNote = {}, nil
        cachedPlan, cachedWhy, planDirty, planCamp, planRejectedExpiry = nil, nil, true, nil, nil
        automation, rejected, lastTickMessage = false, {}, nil
        journalPath = directory .. "../orders-" .. profile .. ".tsv"
        configPath = directory .. "../config-" .. profile .. ".tsv"
        if configLoaded then cfg = configMod.read(configPath) end
        if workforceLoaded then
            local extra = apiLoaded and extApi.extraConflicts() or {}
            detectedConflicts = workforce.detectConflicts(directory .. "../../", extra)
        end
        deliveries, journalError = journal.read(journalPath)
        deliveries = deliveries or {}
        blocked = journalError or goalError
    end

    -- While an inline text field has keyboard focus, allow only safe control actions
    -- (plus background refresh, which returns before redraw) so standard text editing
    -- shortcuts (Ctrl+Left/Right/Home/F/G/E/D/F8/Shift+R, etc.) and Chinese IME are never stolen.
    if not fromMouse and panel.isTextFocused(context) and not editing then
        if action ~= "toggle" and action ~= "close" and action ~= "confirm"
            and action ~= "cancelEdit" and action ~= "refresh" then
            return
        end
    end

    -- While Exception Trace Modal is open, block background keyboard shortcuts
    if not fromMouse and section == "goal_console" and selectedException ~= nil and not editing then
        if action == "search" or action == "target" or action == "confirm" then
            return
        end
    end

    -- F4 confirms active text input or toggles automation
    if action == "confirm" then
        local focused = panel.focusedInput(context)
        if editing then
            action = "commit"
        elseif focused == "search" then
            action = section == "goal_console" and "goalSearchItem" or "applySearch"
        elseif focused == "target" then
            action = section == "goal_console" and "goalAddAndStart" or "saveTarget"
        else
            action = "automation"
        end
    end

    local function upsertGoalAndStart(campId, item, target, runNow)
        if goalLoaded then
            local prevList = cloneGoalList(goalList)
            local okUp, errUp = goalMod.upsert(goalList, campId, item, target, {
                enabled = true, hysteresisPct = cfg.goalHysteresisPct or 10,
            })
            if not okUp then return false, errUp end
            local okSave, errSave = pcall(persistGoalList, profile)
            if not okSave then
                goalList = prevList
                syncLegacyGoalsFromList()
                return false, tostring(errSave)
            end
            local gid = goalMod.makeId(campId, item)
            if goalRuntime and goalRuntime.met then goalRuntime.met[gid] = nil end
            if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[gid] = nil end
        else
            setTarget(profile, item, target)
        end
        goalTargetDraft = tostring(target)
        goalTargetError = nil
        selectedException = nil
        if runNow and not blocked then
            automation = true
            rejected = {}
            planDirty = true
            refresh(context, true, false, false)
        end
        return true
    end

    local selectedItem
    local forceSearchText, forceTargetText = false, false
    if action == "toggleAutoExpedition" and not editing then
        local nextVal = not (cfg.experimentalAutoExpedition == true)
        applySettingValue("experimentalAutoExpedition", nextVal)
        if cfg.experimentalAutoExpedition == true then
            lastPalDispatchNote = "远征自动派遣已开启（缺料时自动选任务和选队，奖励请到远征所领取）。"
            refresh(context, false, false, false, true)
        else
            lastPalDispatchNote = "远征自动派遣已关闭。"
        end
    elseif action == "runExpeditionNow" and not editing then
        refresh(context, false, false, false, true)
    elseif action == "togglePalAutoDispatch" and not editing then
        local nextVal = not (cfg.palAutoDispatch ~= false)
        applySettingValue("palAutoDispatch", nextVal)
        if not nextVal then
            releaseAllModManagedPals(context, "toggled_off")
        else
            lastPalDispatchNote = nil
        end
    elseif action == "inspectException" and not editing and section == "goal_console" and type(step) == "table" then
        local exc = activeExceptions and activeExceptions[step.index]
        if exc then
            if panel.clearTextFocus then panel.clearTextFocus(context) end
            selectedException = exc
        end
    elseif action == "closeExceptionDetail" and not editing then
        selectedException = nil
    elseif action == "retryException" and not editing then
        selectedException = nil
        rejected = {}
        orderProgressTrack = {}
        if workforceOptState then
            workforceOptState.stationFailCount = {}
            workforceOptState.stationFailUntil = {}
            workforceOptState.expeditionAt = {}
        end
        if goalRuntime then
            goalRuntime.failures = {}
            goalRuntime.goalDiagnostics = {}
            goalRuntime.stallDiagnostics = {}
        end
        planDirty = true
        if not blocked then
            automation = true
            refresh(context, true, false, true, false, true)
        else
            refresh(context, false, false, true, false, true)
        end
    elseif action == "openAdvisorFromException" and not editing then
        selectedException = nil
        section, viewPage = "advisor", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
    elseif action == "enterAdvanced" and not editing then
        selectedException = nil
        section, viewPage = "overview", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
    elseif action == "enterConsole" and not editing then
        selectedException = nil
        section, viewPage = "goal_console", 1
        goalSearchDraft, goalTargetError = nil, nil
        forceSearchText, forceTargetText = true, true
    elseif action == "reviewOrders" and not editing then
        selectedException = nil
        section = (deliveries[false] and deliveries[false].manual) and "logistics" or "production"
        viewPage = 1
        reviewChecked = true
    elseif action == "prevPage" and not editing and section == "goal_console" then
        viewPage = math.max(1, viewPage - 1)
    elseif action == "nextPage" and not editing and section == "goal_console" then
        viewPage = viewPage + 1
    elseif action == "goalCandPrev" and not editing and section == "goal_console" then
        goalCandPage = math.max(1, goalCandPage - 1)
    elseif action == "goalCandNext" and not editing and section == "goal_console" then
        goalCandPage = goalCandPage + 1
    elseif action == "goalCycleCamp" and not editing and section == "goal_console" then
        local choices = goalCampChoices(context)
        local nextIdx = 1
        for i, cid in ipairs(choices) do
            if cid == goalCampId then nextIdx = (i % #choices) + 1; break end
        end
        goalCampId = choices[nextIdx] or "*"
    elseif action == "goalSearchItem" and not editing and section == "goal_console" then
        local text = panel.readSearchText(context) or ""
        goalQuery = text:match("^%s*(.-)%s*$"):lower()
        goalCandPage = 1
        goalSearchDraft = nil
        local cands = snapshot and findGoalCandidates(context, goalQuery, 1) or {}
        if cands[1] then goalItemId = cands[1].id end
        goalTargetError = nil
    elseif action == "goalPickItem" and not editing and section == "goal_console" and type(step) == "table" and step.id then
        goalItemId = step.id
        goalTargetError = nil
    elseif action == "goalStepTarget" and not editing and section == "goal_console" then
        local delta = type(step) == "table" and (step.step or 0) or (step or 0)
        local raw = (panel.readTargetText(context) or goalTargetDraft or "100"):match("^%s*(.-)%s*$")
        local cur = tonumber(raw) or 100
        local nextVal = math.max(1, math.min(1000000, math.floor(cur) + delta))
        goalTargetDraft = tostring(nextVal)
        goalTargetError = nil
        forceTargetText = true
    elseif (action == "goalAddAndStart" or action == "goalAdd") and not editing and section == "goal_console" then
        if goalError then
            goalTargetError = goalError
        else
            local item = goalItemId
            if not item and snapshot then
                local cands = findGoalCandidates(context, goalQuery, goalCandPage)
                if cands[1] then item = cands[1].id; goalItemId = item end
            end
            local raw = (panel.readTargetText(context) or goalTargetDraft or ""):match("^%s*(.-)%s*$")
            local target = tonumber(raw)
            if not item then
                goalTargetError = cfg.language == "en-US" and "Select a target item first." or "请先搜索或点选目标物品。"
            elseif not (target and target >= 1 and target <= 1000000 and target == math.floor(target)) then
                goalTargetDraft = raw
                goalTargetError = t("target_invalid")
            else
                local campId = normalizeGoalCampId()
                local okUp, errUp = upsertGoalAndStart(campId, item, target, true)
                if okUp then
                    forceTargetText = true
                else
                    goalTargetError = errUp
                end
            end
        end
    elseif action == "goalToggle" and not editing and section == "goal_console" and type(step) == "table" and step.id and goalLoaded then
        local prevList = cloneGoalList(goalList)
        if goalMod.toggle(goalList, step.id) then
            local okSave, errSave = pcall(persistGoalList, profile)
            if not okSave then
                goalList = prevList
                syncLegacyGoalsFromList()
                goalTargetError = tostring(errSave)
            else
                if goalRuntime and goalRuntime.met then goalRuntime.met[step.id] = nil end
                if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[step.id] = nil end
            end
        end
    elseif action == "goalRemove" and not editing and section == "goal_console" and type(step) == "table" and step.id and goalLoaded then
        local prevList = cloneGoalList(goalList)
        if goalMod.remove(goalList, step.id) then
            local okSave, errSave = pcall(persistGoalList, profile)
            if not okSave then
                goalList = prevList
                syncLegacyGoalsFromList()
                goalTargetError = tostring(errSave)
            else
                if goalRuntime and goalRuntime.met then goalRuntime.met[step.id] = nil end
                if goalRuntime and goalRuntime.goalDiagnostics then goalRuntime.goalDiagnostics[step.id] = nil end
            end
        end
    elseif action == "tab" and not editing then
        selectedException = nil
        section, viewPage = step.section or "overview", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
        if section == "production" or section == "logistics" then reviewChecked = true end
    elseif action == "viewReview" and not editing then
        selectedException = nil
        section, viewPage = (type(step) == "table" and step.section) or "production", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
        reviewChecked = true
    elseif action == "jumpItem" and not editing then
        selectedException = nil
        section, viewPage = "inventory", 1
        selectedItem = type(step) == "table" and step.item or nil
        if selectedItem and not goals[selectedItem] then inventoryAll = true end
        searchDraft, targetDraft, targetError = nil, nil, nil
        forceTargetText = true
    elseif action == "home" and not editing then
        selectedException = nil
        section, viewPage = "goal_console", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
    elseif action == "view" and not editing then
        selectedException = nil
        if section == "goal_console" then
            section, viewPage = "overview", 1
        else
            section, viewPage = dashboard.step(section, step or 1), 1
        end
        searchDraft, targetDraft, targetError = nil, nil, nil
        if section == "production" or section == "logistics" then reviewChecked = true end
    elseif action == "applySearch" and not editing and section == "inventory" then
        local text = panel.readSearchText(context) or ""
        query = text:match("^%s*(.-)%s*$"):lower()
        searchDraft, selected.inventory, targetDraft, targetError, cachedRows = nil, nil, nil, nil, nil
        forceTargetText = true
    elseif action == "clearSearch" and not editing and section == "inventory" then
        query = ""
        searchDraft, selected.inventory, targetDraft, targetError, cachedRows = nil, nil, nil, nil, nil
        forceSearchText, forceTargetText = true, true
    elseif action == "inventoryScope" and not editing and section == "inventory" then
        if query ~= "" then
            query = ""
            forceSearchText = true
        else
            inventoryAll = not inventoryAll
        end
        searchDraft, selected.inventory, targetDraft, targetError, cachedRows = nil, nil, nil, nil, nil
        forceTargetText = true
    elseif action == "page" and not editing then
        local dir = type(step) == "table" and (step.step or 1) or (step or 1)
        if section == "inventory" or section == "history" or section == "settings" then
            action, step = "select", dir * rowsPerPage
        else
            viewPage = math.max(1, viewPage + dir)
        end
    elseif action == "enableAdvisor" and not editing then
        if configLoaded then
            applySettingValue("advisorEnabled", true)
        else
            cfg.advisorEnabled = true
            planDirty = true
        end
        section, viewPage = "advisor", 1
    elseif action == "advisorStrategy" and not editing and section == "advisor" and advisorLoaded then
        cfg.advisorStrategy = advisor.nextStrategy(cfg.advisorStrategy)
        saveConfig()
    elseif action == "advisorAdvanced" and not editing and section == "advisor" then
        cfg.advisorAdvanced = not cfg.advisorAdvanced
        saveConfig()
    elseif action == "exportBlueprint" and not editing then
        exportBlueprint(profile)
    elseif action == "contextAction" and not editing and section == "settings" then
        exportBlueprint(profile)
    elseif action == "selectSetting" and not editing and section == "settings" then
        settingSelection = math.max(1, math.min(#dashboard.settingKeys, step.index or 1))
    elseif action == "toggleSetting" and not editing and section == "settings" then
        local idx = type(step) == "table" and step.index or settingSelection
        settingSelection = math.max(1, math.min(#dashboard.settingKeys, idx))
        toggleSetting(settingSelection, type(step) == "table" and (step.step or 1) or 1)
    elseif action == "setSettingValue" and not editing and section == "settings" and type(step) == "table" then
        applySettingValue(step.id, step.value)
    end

    if action == "automation" and not editing then
        automation = not automation and not blocked
        if automation then
            rejected = {}
            lastTickMessage = "等待下一次库存读取"
            log(lastTickMessage)
        else
            lastTickMessage = nil
            releaseAllModManagedPals(context, "automation_paused")
            log("补货已暂停")
        end
        planDirty = true
    end
    if action == "acknowledge" and not editing and not automation and not journalError then
        local changed = false
        for key, record in pairs(deliveries) do
            if record.manual then deliveries[key], changed = nil, true end
        end
        if changed then
            reviewChecked = false
            planDirty = true
            saveJournal()
            log("Player acknowledged unresolved orders or transfers")
        end
    end

    if editing then
        if action ~= "commit" and action ~= "cancelEdit" then return end
        local completed = editing
        editing = nil
        local value = panel.endEdit(context)
        if action == "commit" and value then
            if completed.kind == "search" then
                query = value:match("^%s*(.-)%s*$"):lower()
                searchDraft, selected.inventory, cachedRows = nil, nil, nil
                forceSearchText, forceTargetText = true, true
            else
                local target = tonumber(value)
                if target and target >= 0 and target <= 1000000 and target == math.floor(target) then
                    setTarget(profile, completed.item, target)
                    selectedItem = completed.item
                    forceTargetText = true
                else
                    local rows = displayRows(context, inventoryScope())
                    draw(context, rows, position(rows, completed.item))
                    editing = panel.beginEdit(context, value, t("target_invalid"), cfg.language) and completed or nil
                    return
                end
            end
        end
    end

    if section == "inventory" and panel.isOpen() and (
        action == "selectRow" or action == "saveTarget" or action == "clearTarget"
        or action == "stepTarget" or action == "manualRefresh" or action == "select"
        or action == "edit" or action == "search" or action == "automation"
        or action == "acknowledge"
    ) then
        local live = panel.readSearchText(context)
        if live ~= nil then searchDraft = live end
    elseif section == "goal_console" and panel.isOpen() and (
        action == "goalCycleCamp" or action == "goalPickItem" or action == "goalStepTarget"
        or action == "goalAdd" or action == "goalAddAndStart" or action == "goalToggle" or action == "goalRemove"
        or action == "goalSearchItem" or action == "acknowledge"
        or action == "goalCandPrev" or action == "goalCandNext"
        or action == "inspectException" or action == "closeExceptionDetail"
        or action == "togglePalAutoDispatch" or action == "toggleAutoExpedition" or action == "runExpeditionNow"
        or action == "manualRefresh" or action == "refresh"
        or action == "automation" or action == "prevPage" or action == "nextPage"
    ) then
        if action ~= "goalSearchItem" then
            local liveS = panel.readSearchText(context)
            if liveS ~= nil then goalSearchDraft = liveS end
        end
        if action ~= "goalStepTarget" and action ~= "goalAdd" and action ~= "goalAddAndStart" then
            local liveT = panel.readTargetText(context)
            if liveT ~= nil then goalTargetDraft = liveT end
        end
    end

    if not snapshot or action == "toggle" or action == "inspect" or action == "refresh"
        or action == "manualRefresh" or action == "acknowledge" then
        local skipDebounce = false
        if action == "manualRefresh" and snapshot ~= nil then
            local nowClk = os.clock()
            if lastManualRefreshClock and (nowClk - lastManualRefreshClock) < 1.5 then
                skipDebounce = true
            else
                lastManualRefreshClock = nowClk
            end
        end
        if not skipDebounce then
            refresh(context, action == "refresh", action == "inspect", action == "manualRefresh" or action == "toggle")
        end
    end
    if action == "inspect" then return end
    if not panel.isOpen() and action ~= "toggle" then return end
    -- Never destroy EditableTextBox / interrupt Chinese IME during background 8s automation ticks!
    if action == "refresh" and (section == "inventory" or panel.isTextFocused(context) or editing) then return end

    local scope = section == "inventory" and inventoryScope() or (section == "history" and "goals" or nil)
    local rows = scope and displayRows(context, scope) or {}
    local selection = position(rows, selectedItem or selected[section])

    if action == "search" then
        if section == "goal_console" then
            panel.focusSearch(context)
            return
        end
        if section ~= "inventory" then searchDraft = nil end
        section, viewPage = "inventory", 1
        rows = displayRows(context, inventoryScope())
        selection = position(rows, selected.inventory)
        draw(context, rows, selection, cachedPlan)
        panel.focusSearch(context)
        return
    end
    if action == "target" and section == "goal_console" then
        panel.focusTarget(context)
        return
    end
    if action == "target" and section == "inventory" and rows[selection] then
        if not panel.focusTarget(context) then
            local item = rows[selection].id
            if panel.beginEdit(context, tostring(goals[item] or ""), t("target_prompt"), cfg.language) then
                editing = { kind = "target", item = item }
            end
        end
        return
    end
    if action == "selectRow" and section == "inventory" and type(step) == "table" then
        selection = math.max(1, math.min(#rows, step.index or 1))
        targetDraft, targetError = nil, nil
        forceTargetText = true
    end
    if action == "saveTarget" and section == "inventory" and rows[selection] then
        local row = rows[selection]
        local raw = (panel.readTargetText(context) or ""):match("^%s*(.-)%s*$")
        local target = raw == "" and 0 or tonumber(raw)
        if target and target >= 0 and target <= 1000000 and target == math.floor(target) then
            setTarget(profile, row.id, target)
            targetDraft, targetError = nil, nil
            rows = displayRows(context, inventoryScope())
            selection = position(rows, row.id)
        else
            targetDraft, targetError = raw, t("target_invalid")
        end
        forceTargetText = true
    end
    if action == "clearTarget" and section == "inventory" and rows[selection] then
        local row = rows[selection]
        setTarget(profile, row.id, 0)
        targetDraft, targetError = nil, nil
        rows = displayRows(context, inventoryScope())
        selection = position(rows, row.id)
        forceTargetText = true
    end
    if action == "stepTarget" and section == "inventory" and rows[selection] then
        local row = rows[selection]
        local delta = type(step) == "table" and (step.step or 0) or (step or 0)
        local current = tonumber((panel.readTargetText(context) or ""):match("^%s*(.-)%s*$")) or goals[row.id] or 0
        local target = math.max(0, math.min(1000000, math.floor(current) + delta))
        setTarget(profile, row.id, target)
        targetDraft, targetError = nil, nil
        rows = displayRows(context, inventoryScope())
        selection = position(rows, row.id)
        forceTargetText = true
    end
    if action == "select" then
        local delta = type(step) == "table" and (step.step or 1) or (step or 1)
        if section == "inventory" or section == "history" then
            selection = math.max(1, math.min(#rows, selection + delta))
            targetDraft, targetError = nil, nil
            if section == "inventory" then forceTargetText = true end
        elseif section == "settings" then
            settingSelection = math.max(1, math.min(#dashboard.settingKeys, settingSelection + delta))
        end
    end
    if action == "edit" then
        if section == "inventory" and rows[selection] then
            local row = rows[selection]
            local target = math.max(0, math.min(1000000, (goals[row.id] or 0) + step))
            setTarget(profile, row.id, target)
            targetDraft, targetError = nil, nil
            rows = displayRows(context, inventoryScope())
            selection = position(rows, row.id)
            forceTargetText = true
        elseif section == "settings" then
            toggleSetting(settingSelection, step < 0 and -1 or 1)
        end
    end

    if rows[selection] then selected[section] = rows[selection].id end
    local now = os.time()
    local rejectionExpired = planRejectedExpiry ~= nil and now >= planRejectedExpiry
    local plan, why
    if planDirty or context.currentCamp ~= planCamp or rejectionExpired then
        local effectiveGoals, planOpts = planningInputs()
        local activeRej, nextExpiry = activeRejections(now)
        local onlyCamp = cfg.experimentalRemoteDispatch and nil or context.currentCamp
        if goalLoaded and #goalList > 0 and planner.nextForGoals then
            goalRuntime.goalDiagnostics = {}
            planOpts.goalDiagnostics = goalRuntime.goalDiagnostics
            plan, why = planner.nextForGoals(snapshot, effectiveGoalList(effectiveGoals), activeRej, onlyCamp, planOpts)
        else
            if goalRuntime then goalRuntime.goalDiagnostics = {} end
            plan, why = planner.next(snapshot, effectiveGoals, activeRej, onlyCamp, planOpts)
        end
        if not onlyCamp and not cfg.experimentalRemoteDispatch and plan then
            why = {
                code = "access",
                message = "等待进入生产据点",
                item = plan.item,
                camp = plan.destination or plan.station.camp,
                goal = plan.goal,
                goalId = plan.goalId,
            }
        end
        cachedPlan, cachedWhy = plan, why
        planCamp = context.currentCamp
        planRejectedExpiry = nextExpiry
        planDirty = false
        if blocked then
            lastDiagnostic = { code = "recovery", message = blocked }
        else
            lastDiagnostic = why
        end
        if apiLoaded then
            extApi.emit("plan", { action = plan and plan.kind or "none", diagnostic = lastDiagnostic })
        end
        updatePlan(context, plan, why)
    else
        plan, why = cachedPlan, cachedWhy
        if blocked then
            lastDiagnostic = { code = "recovery", message = blocked }
        else
            lastDiagnostic = why
        end
    end
    if lastTickMessage and (automation or action == "automation" or action == "refresh") then
        displayedPlan = lastTickMessage
    end
    draw(context, rows, selection, plan, {
        forceSearchText = forceSearchText,
        forceTargetText = forceTargetText,
    })
end

schedule = function(action, step)
    local isScan = (action == "refresh" or action == "manualRefresh")
    if isScan then
        if refreshing then return end
        refreshing = true
    end
    ExecuteInGameThread(function()
        local ok, reason = xpcall(function() handle(action, step) end, debug.traceback)
        if isScan then refreshing = false end
        if not ok then
            if automation then
                automation = false
                lastTickMessage = "出现接口错误，补货已暂停"
                if next(modManagedPals) ~= nil then
                    pcall(function()
                        local c = game.player()
                        if c then releaseAllModManagedPals(c, "error_paused") end
                    end)
                end
            end
            log(reason)
        end
    end)
end

if apiLoaded then
    extApi.bindProviders({
        getStatus = function()
            local managedPals = 0
            for _ in pairs(modManagedPals) do managedPals = managedPals + 1 end
            return {
                version = "0.7.0-rc.1",
                automation = automation,
                blocked = blocked,
                mode = cfg.mode,
                forecastMode = cfg.forecastMode,
                conflicts = detectedConflicts,
                goalCount = #goalList,
                palAutoDispatch = cfg.palAutoDispatch ~= false,
                managedPals = managedPals,
            }
        end,
        getMetrics = function(item)
            return historyLoaded and history.metrics(observations, item) or nil
        end,
        simulate = function(scenario)
            return simLoaded and simulator.simulate(snapshot, workforceSnapshot, lastDiagnostic, scenario) or nil
        end,
    })
    extApi.installGlobal()
end

-- Real mouse click binding (active only when panel is open; Enter is left to IME/Slate).
-- All keybind callbacks check only pure Lua state and never touch UObject/UMG on the keybind thread.
if Key.LEFT_MOUSE_BUTTON then
    RegisterKeyBind(Key.LEFT_MOUSE_BUTTON, function()
        if panel.isOpen() then schedule("click") end
    end)
end

-- Safe modifier shortcuts (bare arrow/Home/PgUp/PgDn removed so Chinese IME selection never conflicts!)
RegisterKeyBind(Key.F10, { ModifierKey.CONTROL }, function() schedule("toggle") end)
RegisterKeyBind(Key.F9, { ModifierKey.CONTROL }, function() schedule("view", 1) end)
RegisterKeyBind(Key.F9, { ModifierKey.CONTROL, ModifierKey.SHIFT }, function() schedule("view", -1) end)
RegisterKeyBind(Key.HOME, { ModifierKey.CONTROL }, function() schedule("inventoryScope") end)
RegisterKeyBind(Key.F, { ModifierKey.CONTROL }, function() schedule("search") end)
RegisterKeyBind(Key.G, { ModifierKey.CONTROL }, function() schedule("target") end)
RegisterKeyBind(Key.E, { ModifierKey.CONTROL }, function() schedule("advisorStrategy") end)
RegisterKeyBind(Key.D, { ModifierKey.CONTROL }, function() schedule("advisorAdvanced") end)
RegisterKeyBind(Key.F8, { ModifierKey.CONTROL }, function() schedule("contextAction") end)
RegisterKeyBind(Key.F4, function() schedule("confirm") end)
RegisterKeyBind(Key.R, { ModifierKey.CONTROL, ModifierKey.SHIFT }, function() schedule("acknowledge") end)
RegisterKeyBind(Key.ESCAPE, function() schedule("cancelEdit") end)
RegisterKeyBind(Key.LEFT_ARROW, { ModifierKey.CONTROL }, function() schedule("edit", -10) end)
RegisterKeyBind(Key.RIGHT_ARROW, { ModifierKey.CONTROL }, function() schedule("edit", 10) end)
RegisterKeyBind(Key.LEFT_ARROW, { ModifierKey.CONTROL, ModifierKey.SHIFT }, function() schedule("edit", -100) end)
RegisterKeyBind(Key.RIGHT_ARROW, { ModifierKey.CONTROL, ModifierKey.SHIFT }, function() schedule("edit", 100) end)
RegisterLoadMapPreHook(function()
    local ok, reason = pcall(panel.close, nil, { skipDeferred = true })
    if not ok then log(reason) end
    if panel.resetCaches then pcall(panel.resetCaches) end
    if game.resetCaches then pcall(game.resetCaches) end
    snapshot, snapshotProfile, workforceSnapshot, editing = nil, nil, nil, nil
    searchDraft, targetDraft, targetError, reviewChecked = nil, nil, nil, false
    goalList, goalItemId, goalQuery, goalCandPage = {}, nil, "", 1
    goalSearchDraft, goalTargetDraft, goalTargetError = nil, "100", nil
    activeExceptions, selectedException = {}, nil
    lastManualRefreshClock, lastWorkforceScanAt = nil, 0
    orderProgressTrack = {}
    goalRuntime = goalLoaded and goalMod.newRuntimeState() or { met = {}, failures = {}, lastExceptions = {}, goalDiagnostics = {}, stallDiagnostics = {} }
    automation, rejected, deliveries, lastTickMessage, blocked = false, {}, {}, nil, nil
    cachedRows, transfers, workforceOptState = nil, {}, {}
    modManagedPals, lastPalDispatchNote = {}, nil
    planDirty, cachedPlan, cachedWhy, planCamp, planRejectedExpiry = true, nil, nil, nil, nil
end)
-- Only run 8s background scan when automation is active (eliminates idle UI stutter & IME freezes!)
LoopAsync(8000, function()
    if automation or next(modManagedPals) ~= nil then schedule("refresh") end
    return false
end)
log("Loaded v0.7.0-rc.1")
