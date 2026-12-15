local i18n = require("industrial_i18n")

local M = {}

local MAX_TELEMETRY_ENTRIES = 256
local TELEMETRY_EMA_ALPHA = 0.3

local function nonEmptyKey(v)
    if type(v) == "string" then
        return v ~= "" and v or nil
    elseif type(v) == "number" and v == v then
        return tostring(v)
    end
    return nil
end

local function evictIfFull(map, maxEntries)
    local limit = maxEntries or MAX_TELEMETRY_ENTRIES
    local count = 0
    for _ in pairs(map) do
        count = count + 1
    end
    while count >= limit do
        local oldestKey, oldestAt = nil, nil
        for k, entry in pairs(map) do
            local at = (type(entry) == "table" and tonumber(entry.lastAt)) or 0
            if oldestKey == nil or at < oldestAt or (at == oldestAt and tostring(k) < tostring(oldestKey)) then
                oldestKey = k
                oldestAt = at
            end
        end
        if oldestKey == nil then break end
        map[oldestKey] = nil
        count = count - 1
    end
end

local function recomputeEntry(e)
    local total = (e.completeCount or 0) + (e.stallCount or 0) + (e.declineCount or 0)
    e.failRate = total > 0 and (((e.stallCount or 0) + (e.declineCount or 0)) / total) or 0
    e.unitsPerMin = (e.emaSecPerUnit and e.emaSecPerUnit > 0) and (60 / e.emaSecPerUnit) or nil
end

local function ensureTelemetryMap(telemetry, field)
    local map = telemetry[field]
    if type(map) ~= "table" then
        map = {}
        telemetry[field] = map
    end
    return map
end

local function getOrCreateTelemetryEntry(map, key, maxEntries)
    local e = map[key]
    if type(e) ~= "table" then
        evictIfFull(map, maxEntries or MAX_TELEMETRY_ENTRIES)
        e = {
            samples = 0,
            emaSecPerUnit = nil,
            avgCompletionSec = nil,
            unitsPerMin = nil,
            completeCount = 0,
            stallCount = 0,
            declineCount = 0,
            failRate = 0,
            lastAt = 0,
        }
        map[key] = e
    end
    return e
end

local function forEachTelemetryTarget(telemetry, stationId, recipeId, itemId, updater)
    local sKey = nonEmptyKey(stationId)
    local rKey = nonEmptyKey(recipeId)
    local iKey = nonEmptyKey(itemId)
    if sKey and rKey then
        local map = ensureTelemetryMap(telemetry, "byStationRecipe")
        updater(getOrCreateTelemetryEntry(map, sKey .. "|" .. rKey, MAX_TELEMETRY_ENTRIES))
    end
    if rKey then
        local map = ensureTelemetryMap(telemetry, "byRecipe")
        updater(getOrCreateTelemetryEntry(map, rKey, MAX_TELEMETRY_ENTRIES))
    end
    if iKey then
        local map = ensureTelemetryMap(telemetry, "byItem")
        updater(getOrCreateTelemetryEntry(map, iKey, MAX_TELEMETRY_ENTRIES))
    end
end

function M.newTelemetryState()
    return {
        byStationRecipe = {},
        byRecipe = {},
        byItem = {},
    }
end

function M.recordOrderComplete(telemetry, stationId, recipeId, itemId, units, durationSec, now)
    if type(telemetry) ~= "table" then return end
    local n = tonumber(now)
    local nowNum = (n and n == n) and n or 0
    local validEma = (type(units) == "number" and units > 0 and units == units and units < math.huge
        and type(durationSec) == "number" and durationSec == durationSec
        and durationSec >= 1 and durationSec <= 7200)
    local secPerUnit = validEma and (durationSec / units) or nil
    forEachTelemetryTarget(telemetry, stationId, recipeId, itemId, function(e)
        e.completeCount = (e.completeCount or 0) + 1
        e.lastAt = nowNum
        if validEma then
            if (e.samples or 0) == 0 or not e.emaSecPerUnit then
                e.emaSecPerUnit = secPerUnit
                e.avgCompletionSec = durationSec
            else
                e.emaSecPerUnit = TELEMETRY_EMA_ALPHA * secPerUnit + (1 - TELEMETRY_EMA_ALPHA) * e.emaSecPerUnit
                e.avgCompletionSec = TELEMETRY_EMA_ALPHA * durationSec + (1 - TELEMETRY_EMA_ALPHA) * (e.avgCompletionSec or durationSec)
            end
            e.samples = (e.samples or 0) + 1
        end
        recomputeEntry(e)
    end)
end

function M.recordOrderStall(telemetry, stationId, recipeId, itemId, now)
    if type(telemetry) ~= "table" then return end
    local n = tonumber(now)
    local nowNum = (n and n == n) and n or 0
    forEachTelemetryTarget(telemetry, stationId, recipeId, itemId, function(e)
        e.stallCount = (e.stallCount or 0) + 1
        e.lastAt = nowNum
        recomputeEntry(e)
    end)
end

function M.recordOrderDecline(telemetry, stationId, recipeId, itemId, now)
    if type(telemetry) ~= "table" then return end
    local n = tonumber(now)
    local nowNum = (n and n == n) and n or 0
    forEachTelemetryTarget(telemetry, stationId, recipeId, itemId, function(e)
        e.declineCount = (e.declineCount or 0) + 1
        e.lastAt = nowNum
        recomputeEntry(e)
    end)
end

function M.getThroughput(telemetry, stationId, recipeId, itemId)
    if type(telemetry) ~= "table" then return nil end
    local sKey = nonEmptyKey(stationId)
    local rKey = nonEmptyKey(recipeId)
    local iKey = nonEmptyKey(itemId)
    if sKey and rKey and type(telemetry.byStationRecipe) == "table" then
        local e = telemetry.byStationRecipe[sKey .. "|" .. rKey]
        if type(e) == "table" and (e.samples or 0) > 0 then
            return e
        end
    end
    if rKey and type(telemetry.byRecipe) == "table" then
        local e = telemetry.byRecipe[rKey]
        if type(e) == "table" and (e.samples or 0) > 0 then
            return e
        end
    end
    if iKey and type(telemetry.byItem) == "table" then
        local e = telemetry.byItem[iKey]
        if type(e) == "table" and (e.samples or 0) > 0 then
            return e
        end
    end
    return nil
end

function M.stationThroughputScore(telemetry, stationId, recipeId)
    if type(telemetry) ~= "table" or type(telemetry.byStationRecipe) ~= "table" then return 0 end
    local sKey = nonEmptyKey(stationId)
    local rKey = nonEmptyKey(recipeId)
    if not sKey or not rKey then return 0 end
    local e = telemetry.byStationRecipe[sKey .. "|" .. rKey]
    if type(e) ~= "table" then return 0 end
    if (e.samples or 0) == 0 and (e.stallCount or 0) == 0 and (e.declineCount or 0) == 0 then
        return 0
    end
    local speedBonus = (e.unitsPerMin and e.unitsPerMin > 0) and math.min(60, math.floor(e.unitsPerMin * 2)) or 0
    local failPenalty = math.floor((e.failRate or 0) * 50)
    local stallPenalty = math.min(20, (e.stallCount or 0) * 5)
    local score = speedBonus - failPenalty - stallPenalty
    if score < -50 then
        return -50
    elseif score > 60 then
        return 60
    end
    return score
end

local function formatEtaDuration(sec)
    local rounded = math.max(1, math.floor(sec + 0.5))
    if rounded < 60 then
        return ("%ds"):format(rounded)
    elseif rounded < 3600 then
        local mins = math.max(1, math.floor(rounded / 60 + 0.5))
        if mins >= 60 then
            return "1.0h"
        end
        return ("%dm"):format(mins)
    end
    return ("%.1fh"):format(rounded / 3600)
end

local function formatEtaBottleneck(kind, en)
    if kind == "external_conflict" then
        return en and "Station in external use" or "设备外部占用中"
    elseif kind == "raw_material" then
        return en and "Raw material short" or "缺基础原料"
    elseif kind == "missing_station" then
        return en and "No compatible station" or "缺兼容设备"
    elseif kind == "energy" then
        return en and "Waiting for power" or "等待供电"
    elseif kind == "unloaded_base" then
        return i18n.t(en and "en-US" or "zh-CN", "unloaded_base_short")
    end
    return ""
end

function M.formatEtaHint(simResult, throughputEntry, lang)
    if type(simResult) ~= "table" then return "" end
    local en = (lang == "en-US")
    local etaSec = simResult.etaSec
    local validEta = (type(etaSec) == "number" and etaSec == etaSec and etaSec < math.huge)
    if (not validEta) or simResult.etaConfidence == "unknown" then
        if type(simResult.bottlenecks) == "table" and #simResult.bottlenecks > 0 then
            local first = simResult.bottlenecks[1]
            local kind = type(first) == "table" and first.kind or nil
            return formatEtaBottleneck(kind, en)
        end
        return ""
    end
    if etaSec <= 0 then
        return ""
    end
    local dur = formatEtaDuration(etaSec)
    local rate = nil
    if type(throughputEntry) == "table" then
        local upm = throughputEntry.unitsPerMin
        if type(upm) == "number" and upm > 0 and upm == upm and upm < math.huge then
            local rateNum = upm >= 10 and ("%d"):format(math.floor(upm + 0.5)) or ("%.1f"):format(upm)
            rate = rateNum .. (en and "/min" or "/分")
        end
    end
    local isEstimated = (simResult.etaConfidence == "estimated")
    if en then
        return "ETA ~" .. dur .. (rate and (" · " .. rate) or "") .. (isEstimated and " (est)" or "")
    end
    return "预计 ~" .. dur .. (rate and (" · " .. rate) or "") .. (isEstimated and " (估)" or "")
end

local function isGenericCampName(name, id)
    if type(name) ~= "string" then return true end
    local trimmed = name:match("^%s*(.-)%s*$")
    if trimmed == "" or trimmed == id then return true end
    if trimmed:find("テンプレート名", 1, true) then return true end
    if trimmed == "BaseCamp" or trimmed == "据点" then return true end
    return false
end

function M.campLabel(snapshot, id, lang)
    if not id then return lang == "en-US" and "Unknown Base" or "未知据点" end
    local camp = snapshot and snapshot.campById and snapshot.campById[id] or nil
    local prefix = tostring(id):sub(1, 6)
    if not camp then return (lang == "en-US" and "Base " or "据点 ") .. prefix end
    if type(camp.mapX) == "number" and type(camp.mapY) == "number"
        and camp.mapX == camp.mapX and camp.mapY == camp.mapY
        and math.abs(camp.mapX) < 1e9 and math.abs(camp.mapY) < 1e9 then
        local coords = ("(%d, %d)"):format(math.floor(camp.mapX + 0.5), math.floor(camp.mapY + 0.5))
        if isGenericCampName(camp.name, id) then
            return (lang == "en-US" and "Base " or "据点 ") .. coords
        end
        return camp.name .. " " .. coords
    end
    if not camp.name or camp.name == "" or camp.name == id or camp.name:find("テンプレート名", 1, true) then
        return (lang == "en-US" and "Base " or "据点 ") .. prefix
    end
    return camp.name .. " · " .. prefix
end

function M.addTransfer(history, event)
    if #history == 20 then table.remove(history, 1) end
    history[#history + 1] = event
end

function M.addSelfHealEvent(logList, event, maxEntries)
    if type(logList) ~= "table" or type(event) ~= "table" then return nil end
    local limit = math.max(1, math.floor(tonumber(maxEntries) or 30))
    local entry = {
        at = event.at,
        kind = event.kind,
        camp = event.camp,
        station = event.station,
        item = event.item,
        pal = event.pal,
        outcome = event.outcome,
        detail = event.detail,
    }
    logList[#logList + 1] = entry
    while #logList > limit do
        table.remove(logList, 1)
    end
    return entry
end

local function selfHealKindLabel(kind, en)
    if kind == "pal_rescue" or kind == "stuck_pal" or kind == "respawn_pal" then
        return en and "Pal rescue" or "帕鲁脱困"
    elseif kind == "stall_redispatch" or kind == "pal_reassign" or kind == "reassign_pal" or kind == "pal_rotate" or kind == "san_rotate" then
        return en and "Stall re-dispatch" or "卡单重派"
    elseif kind == "power_emergency" then
        return en and "Power emergency" or "紧急供电"
    elseif kind == "chest_probe" or kind == "collect_output" or kind == "collect" or kind == "clear_output" then
        return en and "Output collect" or "成品回收"
    elseif kind == "station_failover" or kind == "reroute" or kind == "transfer_reroute" then
        return en and "Station failover" or "设备切换"
    elseif kind == "retry_order" or kind == "order_retry" or kind == "retry" then
        return en and "Order retry" or "重投订单"
    elseif kind == "cancel_order" or kind == "order_cancel" then
        return en and "Order cancel" or "取消异常单"
    elseif type(kind) == "string" and kind ~= "" then
        return kind
    end
    return en and "Self-heal" or "自愈"
end

local function selfHealOutcomeLabel(outcome, en)
    if outcome == "ok" or outcome == "success" or outcome == "recovered" or outcome == true then
        return en and "ok" or "成功"
    elseif outcome == "escalated" then
        return en and "escalated" or "已升级人工"
    elseif outcome == "failed" or outcome == "error" or outcome == false then
        return en and "failed" or "失败"
    elseif outcome == "skipped" or outcome == "cooldown" then
        return en and "skipped" or "跳过"
    elseif type(outcome) == "string" and outcome ~= "" then
        return outcome
    end
    return nil
end

local function selfHealDetailLabel(detail, en)
    if detail == "released_stalled_worker" then
        return en and "released stalled Pal" or "已释放卡顿帕鲁并重派"
    elseif detail == "cleared_backoff_retry" then
        return en and "cleared backoff for retry" or "已清退避等待重派"
    elseif detail == "max_stall_retries_reached" then
        return en and "max retries reached" or "达最大重试次数，请检查路径或帕鲁"
    elseif detail == "dispatched_power_pal" then
        return en and "dispatched Electricity Pal" or "已紧急派遣发电帕鲁"
    elseif detail == "reallocated_to_power" then
        return en and "reallocated Pal to generator" or "已紧急调配帕鲁供电"
    elseif detail == "chest_space_available" then
        return en and "chest space recovered" or "箱格恢复并完成入箱"
    elseif detail == "fallback_compatible_station" then
        return en and "rerouted to alternate station" or "已切至备用空闲设备"
    elseif detail == "station_missing" then
        return en and "station missing, awaiting review" or "原设备缺失，转人工核验"
    end
    return detail
end

function M.recentSelfHealSummary(logList, filter, maxItems, lang)
    if type(logList) ~= "table" or #logList == 0 then return nil end
    local limit = math.max(1, math.floor(tonumber(maxItems) or 2))
    local en = (lang == "en-US")
    local fItem = type(filter) == "table" and filter.item or nil
    local fStation = type(filter) == "table" and filter.station or nil
    local fCamp = type(filter) == "table" and filter.camp or nil
    if fItem == "" then fItem = nil end
    if fStation == "" then fStation = nil end
    if fCamp == "" then fCamp = nil end

    local collected = {}
    for i = #logList, 1, -1 do
        local ev = logList[i]
        if type(ev) == "table" then
            local match = true
            if fItem ~= nil and ev.item ~= fItem then match = false end
            if match and fStation ~= nil and ev.station ~= fStation then match = false end
            if match and fCamp ~= nil and ev.camp ~= fCamp then match = false end
            if match then
                local text = selfHealKindLabel(ev.kind, en)
                if type(ev.pal) == "string" and ev.pal ~= "" then
                    text = text .. (en and (" (%s)"):format(ev.pal) or ("（%s）"):format(ev.pal))
                end
                local outcomeText = selfHealOutcomeLabel(ev.outcome, en)
                if outcomeText then
                    text = text .. (en and (" [%s]"):format(outcomeText) or ("[%s]"):format(outcomeText))
                end
                if type(ev.detail) == "string" and ev.detail ~= "" then
                    text = text .. (en and ": " or "：") .. selfHealDetailLabel(ev.detail, en)
                elseif type(ev.item) == "string" and ev.item ~= "" and fItem == nil then
                    text = text .. (en and ": " or "：") .. ev.item
                end
                collected[#collected + 1] = text
                if #collected >= limit then break end
            end
        end
    end
    if #collected == 0 then return nil end
    return table.concat(collected, en and "; " or "；")
end

-- Preview and click must agree, including when two native modes yield the same item.
function M.facilityOptions(g)
    if type(g) ~= "table" then return nil end
    local options, key, currentId
    if g.kind == "multi_product" then
        options, key, currentId = g.availableModes, "productId", g.currentProductId
    elseif g.kind == "farm" and g.isSelectableCrop ~= false then
        options, key, currentId = g.availableCrops, "cropId", g.cropDataId
    end
    if type(options) ~= "table" or #options < 2 then return nil end
    local choices, seen, exact, byItem = {}, {}
    for _, opt in ipairs(options) do
        local id = type(opt) == "table" and opt[key]
        if type(id) == "string" and id ~= "" and id ~= "None" and id ~= "NAME_None" and not seen[id] then
            seen[id] = true
            choices[#choices + 1] = opt
            if id == currentId then exact = #choices end
            if g.productItem and (opt.itemId or opt.productItem or id) == g.productItem then
                byItem = byItem or #choices
            end
        end
    end
    if #choices < 2 then return nil end
    local index = exact or byItem or 0
    return choices[index % #choices + 1], choices[index]
end

local function optionLabel(opt)
    return opt and (opt.label or opt.itemId or opt.productItem or opt.cropId or opt.productId)
end

local function appendFacilities(rows, snapshot, lang)
    if not snapshot or snapshot.incomplete or type(snapshot.gatherers) ~= "table" then return end
    for _, g in ipairs(snapshot.gatherers) do
        local target, current = M.facilityOptions(g)
        if target and type(g.id) == "string" and g.id ~= ""
            and (not snapshot.baseAvailability or snapshot.baseAvailability[g.camp] ~= "unloaded_or_inaccessible") then
            local targetLabel = optionLabel(target)
            if g.pendingSwitch then
                targetLabel = g.pendingSwitch
                for _, opt in ipairs(g.kind == "farm" and g.availableCrops or g.availableModes) do
                    if type(opt) == "table" and (opt.itemId or opt.productItem or opt.cropId or opt.productId) == g.pendingSwitch then
                        targetLabel = optionLabel(opt)
                        break
                    end
                end
            end
            rows[#rows + 1] = {
                facilityId = g.id, facilityKind = g.kind, masterId = g.masterId,
                label = g.label or g.masterId, campLabel = M.campLabel(snapshot, g.camp, lang),
                currentLabel = optionLabel(current) or g.productItem or g.currentProductId or g.cropDataId or "—",
                targetLabel = targetLabel, pendingSwitch = g.pendingSwitch,
            }
        end
    end
end

function M.goalConsole(snapshot, goalRows, state)
    state = state or {}
    local lang = state.lang or "zh-CN"
    local en = lang == "en-US"
    local rows = {}
    for i, raw in ipairs(goalRows or {}) do
        if type(raw) == "table" then
            local entry = {}
            for k, v in pairs(raw) do entry[k] = v end
            entry.etaHint = type(raw.etaHint) == "string" and raw.etaHint or ""
            if type(raw.sourceMod) == "string" and raw.sourceMod ~= "" then
                entry.sourceMod = raw.sourceMod
            else
                entry.sourceMod = nil
            end
            if type(raw.sourceLabel) == "string" and raw.sourceLabel ~= "" then
                entry.sourceLabel = raw.sourceLabel
            else
                entry.sourceLabel = nil
            end
            local resQty = tonumber(raw.reservedQty)
            entry.reservedQty = (resQty and resQty > 0) and math.floor(resQty) or nil
            local isBatch = (entry.mode ~= "maintain") and ((entry.isBatch == true) or (entry.baseStock ~= nil and entry.batchCount ~= nil))
            if isBatch then
                entry.isBatch = true
                local baseStock = tonumber(entry.baseStock) or 0
                local batchCount = math.max(1, tonumber(entry.batchCount) or math.max(1, (tonumber(entry.target) or 0) - baseStock))
                entry.baseStock = baseStock
                entry.batchCount = batchCount
                if entry.batchProduced == nil then
                    local cur = tonumber(entry.current) or 0
                    entry.batchProduced = math.max(0, math.min(batchCount, cur - baseStock))
                else
                    entry.batchProduced = math.max(0, tonumber(entry.batchProduced) or 0)
                end
            end
            rows[i] = entry
        else
            rows[i] = raw
        end
    end

    local total, active, met, blockedCount = #rows, 0, 0, 0
    for _, row in ipairs(rows) do
        local st = row.state
        if st == "blocked" or row.blocked == true then
            blockedCount = blockedCount + 1
        elseif st == "met" or (st == nil and row.enabled ~= false and (row.target or 0) > 0 and (row.current or 0) >= (row.target or 0)) then
            met = met + 1
        elseif st == "running" or st == "active" or (st == nil and row.enabled ~= false and row.paused ~= true) then
            active = active + 1
        end
    end

    local candidates = {}
    if type(state.candidates) == "table" then
        for i = 1, math.min(4, #state.candidates) do
            candidates[i] = state.candidates[i]
        end
    end

    local exceptions = {}
    local hasReviewException = false
    if type(state.exceptions) == "table" then
        for i = 1, math.min(4, #state.exceptions) do
            local exc = state.exceptions[i]
            if type(exc) == "table" and exc.code == "external_conflict" and exc.canReview ~= true and exc.severity ~= "warn" then
                local copy = {}
                for k, v in pairs(exc) do copy[k] = v end
                copy.severity = "warn"
                exc = copy
            end
            exceptions[i] = exc
            if exc and exc.canReview == true then
                hasReviewException = true
            end
        end
    end

    local dispatchedPals = {}
    if type(state.dispatchedPals) == "table" then
        for i = 1, math.min(4, #state.dispatchedPals) do
            dispatchedPals[i] = state.dispatchedPals[i]
        end
    end

    local campId = state.campId or "*"
    local campLabel = state.campLabel
    if not campLabel or campLabel == "" then
        if campId == "*" then
            campLabel = i18n.t(lang, "goal_camp_any")
        elseif snapshot and snapshot.campById then
            campLabel = M.campLabel(snapshot, campId, lang)
        else
            campLabel = campId
        end
    end

    -- Facilities share pagination but are never counted or controlled as goals.
    appendFacilities(rows, snapshot, lang)
    local perPage = 7
    local pages = state.pages or math.max(1, math.ceil(#rows / perPage))
    local page = math.max(1, math.min(state.page or 1, pages))
    local first = state.first or (#rows > 0 and ((page - 1) * perPage + 1) or 1)
    local last = state.last or math.min(page * perPage, #rows)
    if type(state.facilityLabel) == "function" then
        for idx = math.max(total + 1, first), math.min(last, #rows) do
            local row = rows[idx]
            if row.masterId then
                local ok, label = pcall(state.facilityLabel, row.masterId)
                if ok and type(label) == "string" and label ~= "" then row.label = label end
            end
        end
    end

    local currentAction = state.currentAction
    if not currentAction or currentAction == "" then
        if state.blocked then
            currentAction = tostring(state.blocked)
        elseif snapshot and snapshot.incomplete then
            currentAction = en and "Syncing base inventory..." or "正在同步据点库存..."
        elseif total == 0 then
            currentAction = en and "Waiting for goals to be configured." or "尚未设定生产目标，等待配置。"
        elseif met == total and total > 0 then
            currentAction = en and "All goals are met and being maintained." or "全部目标已达标维持中。"
        elseif state.automation then
            currentAction = en and "Autonomous execution running." or "自主执行运行中。"
        else
            currentAction = en and "Autonomous execution is paused." or "自主执行已暂停。"
        end
    end

    local excDetail = type(state.exceptionDetail) == "table" and state.exceptionDetail
        or (type(state.selectedException) == "table" and state.selectedException or nil)
    if type(excDetail) == "table" and excDetail.code == "external_conflict" and excDetail.canReview ~= true and excDetail.severity ~= "warn" then
        local copy = {}
        for k, v in pairs(excDetail) do copy[k] = v end
        copy.severity = "warn"
        excDetail = copy
    end
    local reviewModal = type(state.reviewModal) == "table" and state.reviewModal or nil
    local reviewCount = tonumber(state.reviewCount)
    if reviewCount == nil and reviewModal and type(reviewModal.items) == "table" then
        reviewCount = #reviewModal.items
    end
    local inspector = type(state.inspector) == "table" and state.inspector or nil
    local externalDemandCount = tonumber(state.externalDemandCount)
    if externalDemandCount == nil then
        local inspectorDemands = inspector and (inspector.demands or inspector.externalDemands) or nil
        externalDemandCount = type(inspectorDemands) == "table" and #inspectorDemands or 0
    end
    local activeReservationCount = tonumber(state.activeReservationCount)
    if activeReservationCount == nil then
        local inspectorRes = inspector and (inspector.reservations or inspector.activeReservations) or nil
        activeReservationCount = type(inspectorRes) == "table" and #inspectorRes or 0
    end
    local hasExternalDemands = (state.hasExternalDemands == true) or (externalDemandCount > 0)
    local inspectorOpen = state.inspectorOpen == true

    return {
        heading = i18n.t(lang, "goal_console_title"),
        serverGuest = state.serverGuest == true,
        goalMode = (state and state.goalMode == "maintain") and "maintain" or "batch",
        automation = state.automation == true,
        blocked = state.blocked,
        status = state.status or (state.blocked and "blocked" or (snapshot and snapshot.incomplete and "syncing" or (state.automation and "running" or "paused"))),
        campLabel = campLabel,
        campId = campId,
        itemLabel = state.itemLabel,
        itemId = state.itemId,
        selectedKind = state.selectedKind,
        selectedBuildId = state.selectedBuildId,
        selectedBuildIsMod = state.selectedBuildIsMod == true,
        selectedBuildUnlocked = state.selectedBuildUnlocked,
        selectedBuildCanAfford = state.selectedBuildCanAfford == true,
        selectedBuildCanQueueMissing = state.selectedBuildCanQueueMissing == true,
        selectedBuildMaterials = state.selectedBuildMaterials,
        sharedStatus = state.sharedStatus,
        stageBeforePlacement = state.stageBeforePlacement,
        searchScope = state.searchScope or "all",
        buildFeedback = state.buildFeedback,
        buildFeedbackTone = state.buildFeedbackTone,
        pendingBuild = state.pendingBuild,
        pendingBuildCamp = state.pendingBuildCamp,
        reviewingBuild = state.reviewingBuild == true,
        selectedStock = state.selectedStock,
        selectedGuildShared = state.selectedGuildShared,
        selectedStatus = state.selectedStatus,
        selectedReason = state.selectedReason,
        selectedPending = state.selectedPending,
        candidates = candidates,
        candPage = state.candPage or 1,
        candPages = state.candPages or 1,
        totalCandidates = state.totalCandidates or #candidates,
        dispatchedPals = dispatchedPals,
        expeditionSummary = state.expeditionSummary,
        expeditionActionKind = state.expeditionActionKind,
        autoExpedition = state.autoExpedition == true,
        selectedException = excDetail,
        exceptionDetail = excDetail,
        reviewModal = reviewModal,
        reviewCount = reviewCount,
        searchQuery = state.searchQuery or "",
        searchDraft = state.searchDraft,
        forceSearchText = state.forceSearchText == true,
        targetDraft = state.targetDraft,
        forceTargetText = state.forceTargetText == true,
        targetError = state.targetError,
        rows = rows,
        exceptions = exceptions,
        needsReview = (state.needsReview == true) or hasReviewException,
        currentAction = currentAction,
        palPlanNote = state.palPlanNote,
        palAutoDispatch = state.palAutoDispatch ~= false,
        summary = {
            total = total,
            facilities = #rows - total,
            active = active,
            met = met,
            blocked = blockedCount,
        },
        page = page,
        pages = pages,
        first = first,
        last = last,
        hasExternalDemands = hasExternalDemands,
        externalDemandCount = externalDemandCount,
        activeReservationCount = activeReservationCount,
        inspectorOpen = inspectorOpen,
        inspector = inspector,
    }
end

return M
