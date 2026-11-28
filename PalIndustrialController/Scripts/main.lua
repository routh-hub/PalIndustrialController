local game = require("industrial_game")
local panel = require("industrial_panel")
local dashboard = require("industrial_dashboard")
local planner = require("industrial_planner")
local journal = require("industrial_journal")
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
local cfg = configLoaded and configMod.defaults() or {
    mode = "automation", language = "zh-CN", advisorEnabled = true,
    advisorStrategy = "balanced", advisorAdvanced = false, spoilerHide = false,
    forecastMode = "off", workforceOptEnabled = true, adaptiveEnabled = true,
    campRoles = {}, disabledStations = {},
}
local query, editing, inventoryAll = "", nil, false
local searchDraft = nil
local targetDraft, targetError = nil, nil
local reviewChecked = false
local section, viewPage = "overview", 1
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
local journalPath, configPath, journalError, goalError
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

local function planningInputs()
    local effective = goals
    if forecastLoaded and cfg.forecastMode == "enabled" then
        local ok, eff = pcall(forecast.effectiveGoals, goals, observations, cfg.forecastMode)
        if ok and eff then effective = eff end
    end
    local preset = configLoaded and configMod.preset(cfg) or { maxBatch = 20, hysteresisPct = 0 }
    local options = {
        maxBatch = preset.maxBatch,
        hysteresisPct = preset.hysteresisPct,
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

local function draw(context, rows, selection, plan, drawOpts)
    local status = displayedPlan or "库存与目标管理 · 设定目标后预览下一步"
    if snapshot.incomplete then status = "据点或仓库正在同步 · 暂缓下单" end
    if blocked then status = blocked end
    local function labelItem(id) return itemLabel(context, id) end
    local lang = cfg.language or "zh-CN"
    local en = lang == "en-US"
    local canAck = not journalError and not goalError and not automation
    local content
    if section == "overview" then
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
            if not workforceSnapshot and workforceLoaded then
                local okWf, scanned = pcall(workforce.scan, context, snapshot)
                if okWf and scanned then workforceSnapshot = scanned end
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
                    conflicts = detectedConflicts, advisoryOnly = true,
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
        if section == "settings" then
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
        title = t("title"),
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
    goals[item] = target > 0 and target or nil
    local saved, message = pcall(saveGoals, profile)
    if not saved then
        goals[item] = previous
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
    if action.kind == "produce" then
        local count = action.batches * action.recipe.count
        local camp = nextSnapshot.campById[action.station.camp]
        key = action.station.id .. "/" .. action.recipe.id
        local now = os.time()
        result, reason, code = game.startOrder(context, action.station, action.recipe, action.batches, function()
            deliveries[action.item] = {
                kind = "P", item = action.item, first = action.station.id,
                second = camp.id, count = count, baseline = camp.stock[action.item] or 0, recipe = action.recipe.id,
                missingSince = now, startedAt = now, storageKey = camp.storageKey,
            }
            saveJournal()
        end)
        if result ~= nil then
            rejected[key] = nil
            nextSnapshot.awaiting[action.item] = action.station.id
            nextSnapshot.pending[action.item] = (nextSnapshot.pending[action.item] or 0) + count
            if result then
                deliveries[action.item].seen = true
                saveJournal()
                nextSnapshot.queued[action.item] = (nextSnapshot.queued[action.item] or 0) + count
                action.station.queueItem, action.station.queueCount = action.item, count
                log(("Automatic order accepted: %s ×%d"):format(action.recipe.id, action.batches))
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
        end)
        if result then
            local now = os.time()
            rejected[key] = nil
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
    local previous = rejected[key]
    local attempts = previous and previous.attempts + 1 or 1
    rejected[key] = {
        attempts = attempts,
        expiry = os.time() + 30,
        diagnostic = {
            code = code or (action.kind == "transfer" and "transport" or "unknown"),
            message = reason,
            item = action.item,
            goal = action.goal,
            camp = action.destination or (action.station and action.station.camp),
            station = action.station and action.station.id,
            suitability = action.station and action.station.workSuitability,
        },
    }
    return reason
end

local function refresh(context, scheduled, inspect, manual)
    local started = manual and os.clock()
    local nextSnapshot = game.snapshot(context)
    if started then
        log(("Manual inventory scan elapsed=%.1f ms camps=%d chests=%d stations=%d incomplete=%s"):format(
            (os.clock() - started) * 1000, #nextSnapshot.camps, nextSnapshot.chests,
            #nextSnapshot.stations, tostring(nextSnapshot.incomplete == true)))
    end
    nextSnapshot.at = os.time()
    if inspect or not snapshot or #nextSnapshot.camps ~= #snapshot.camps or nextSnapshot.chests ~= snapshot.chests
        or #nextSnapshot.stations ~= #snapshot.stations or nextSnapshot.incomplete ~= snapshot.incomplete then
        local recipeCount = 0
        for _ in pairs(nextSnapshot.recipes) do recipeCount = recipeCount + 1 end
        log(("Scan camps=%d chests=%d stations=%d recipes=%d incomplete=%s"):format(
            #nextSnapshot.camps, nextSnapshot.chests, #nextSnapshot.stations, recipeCount, tostring(nextSnapshot.incomplete == true)))
    end
    local awaitingSubmission = reconcileDeliveries(nextSnapshot)
    if automation and scheduled then
        if awaitingSubmission then
            lastTickMessage = "原版订单待确认 · 暂缓新请求"
        elseif not context.currentCamp then
            lastTickMessage = "等待进入生产据点"
        else
            local effectiveGoals, planOpts = planningInputs()
            local action, why = planner.next(nextSnapshot, effectiveGoals, activeRejections(), context.currentCamp, planOpts)
            if action then
                lastTickMessage = execute(context, nextSnapshot, action)
            else
                lastTickMessage = why.message
            end
        end
    end
    for _, station in ipairs(nextSnapshot.stations) do station.model = nil end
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

    if (action == "toggle" or action == "close") and panel.isOpen() then
        closePanel(getPlayer())
        return
    end
    if action == "cancelEdit" and panel.isOpen() and not editing then
        local cancelCtx = getPlayer()
        if panel.isTextFocused(cancelCtx) then
            if panel.clearTextFocus then panel.clearTextFocus(cancelCtx) end
        else
            closePanel(cancelCtx, { fromEscape = true })
        end
        return
    end
    if action ~= "toggle" and action ~= "inspect"
        and not panel.isOpen() and not (automation and action == "refresh") then return end

    local context, reason = getPlayer()
    if not context then
        if action ~= "refresh" then log(reason) end
        return
    end
    local profile = context.world .. "-" .. context.guild
    if profile ~= snapshotProfile then
        snapshot, snapshotProfile, workforceSnapshot, selected, settingSelection = nil, profile, nil, {}, 1
        goals, goalError = loadGoals(profile)
        changedLabels = {}
        query, searchDraft, displayedPlan, editing, inventoryAll = "", nil, nil, nil, false
        targetDraft, targetError, reviewChecked = nil, nil, false
        section, viewPage, observations, lastDiagnostic = "overview", 1, {}, nil
        cachedRows, transfers, workforceOptState, blueprintNotice, settingError = nil, {}, {}, nil, nil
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

    -- F4 confirms active text input or toggles automation
    if action == "confirm" then
        local focused = panel.focusedInput(context)
        if editing then
            action = "commit"
        elseif focused == "search" then
            action = "applySearch"
        elseif focused == "target" then
            action = "saveTarget"
        else
            action = "automation"
        end
    end

    local selectedItem
    local forceSearchText, forceTargetText = false, false
    if action == "tab" and not editing then
        section, viewPage = step.section or "overview", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
        if section == "production" or section == "logistics" then reviewChecked = true end
    elseif action == "viewReview" and not editing then
        section, viewPage = (type(step) == "table" and step.section) or "production", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
        reviewChecked = true
    elseif action == "jumpItem" and not editing then
        section, viewPage = "inventory", 1
        selectedItem = type(step) == "table" and step.item or nil
        if selectedItem and not goals[selectedItem] then inventoryAll = true end
        searchDraft, targetDraft, targetError = nil, nil, nil
        forceTargetText = true
    elseif action == "home" and not editing then
        section, viewPage = "overview", 1
        searchDraft, targetDraft, targetError = nil, nil, nil
    elseif action == "view" and not editing then
        section, viewPage = dashboard.step(section, step or 1), 1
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
    end

    if not snapshot or action == "toggle" or action == "inspect" or action == "refresh"
        or action == "manualRefresh" or action == "acknowledge" then
        refresh(context, action == "refresh", action == "inspect", action == "manualRefresh")
    end
    if action == "inspect" then return end
    if not panel.isOpen() and action ~= "toggle" then return end
    -- Never destroy EditableTextBox / interrupt Chinese IME during background 8s automation ticks!
    if action == "refresh" and (section == "inventory" or panel.isTextFocused(context) or editing) then return end

    local scope = section == "inventory" and inventoryScope() or (section == "history" and "goals" or nil)
    local rows = scope and displayRows(context, scope) or {}
    local selection = position(rows, selectedItem or selected[section])

    if action == "search" then
        if section ~= "inventory" then searchDraft = nil end
        section, viewPage = "inventory", 1
        rows = displayRows(context, inventoryScope())
        selection = position(rows, selected.inventory)
        draw(context, rows, selection, cachedPlan)
        panel.focusSearch(context)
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
        plan, why = planner.next(snapshot, effectiveGoals, activeRej, context.currentCamp, planOpts)
        if not context.currentCamp and plan then
            why = {
                code = "access",
                message = "等待进入生产据点",
                item = plan.item,
                camp = plan.destination or plan.station.camp,
                goal = plan.goal,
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
    if action == "refresh" then
        if refreshing then return end
        refreshing = true
    end
    ExecuteInGameThread(function()
        local ok, reason = xpcall(function() handle(action, step) end, debug.traceback)
        if action == "refresh" then refreshing = false end
        if not ok then
            if automation then
                automation = false
                lastTickMessage = "出现接口错误，补货已暂停"
            end
            log(reason)
        end
    end)
end

if apiLoaded then
    extApi.bindProviders({
        getStatus = function()
            return {
                version = "0.4.0-rc.3",
                automation = automation,
                blocked = blocked,
                mode = cfg.mode,
                forecastMode = cfg.forecastMode,
                conflicts = detectedConflicts,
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

-- Palworld native overlay gate hooks: block vanilla gameplay hotkeys/actions while our panel is open
-- without ever polluting vanillaOverlayActive with our own override.
local function installOverlayHooks()
    if type(RegisterHook) ~= "function" then return end
    for _, path in ipairs({
        "/Script/Pal.PalHUDInGame:IsAnyOverlayUIActive",
        "/Script/Pal.PalHUDService:IsAnyOverlayUIActive",
    }) do
        pcall(function()
            RegisterHook(path, function() end, function(_, ReturnValue)
                if panel.isOpen() then
                    pcall(function()
                        if ReturnValue and ReturnValue.set then ReturnValue:set(true) end
                    end)
                    return true
                end
                local ok, observed = pcall(function()
                    return ReturnValue and ReturnValue.get and ReturnValue:get()
                end)
                if ok and type(observed) == "boolean" and panel.setVanillaOverlayActive then
                    panel.setVanillaOverlayActive(observed)
                end
            end)
        end)
    end
end
installOverlayHooks()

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
    automation, rejected, deliveries, lastTickMessage, blocked = false, {}, {}, nil, nil
    cachedRows, transfers, workforceOptState = nil, {}, {}
    planDirty, cachedPlan, cachedWhy, planCamp, planRejectedExpiry = true, nil, nil, nil, nil
end)
-- Only run 8s background scan when automation is active (eliminates idle UI stutter & IME freezes!)
LoopAsync(8000, function()
    if automation then schedule("refresh") end
    return false
end)
log("Loaded v0.4.0-rc.3")
