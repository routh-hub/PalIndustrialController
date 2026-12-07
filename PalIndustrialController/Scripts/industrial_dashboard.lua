local i18n = require("industrial_i18n")

local M = {}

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
    if not camp then return "据点 " .. prefix end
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
        return "据点 " .. prefix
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

function M.goalConsole(snapshot, goalRows, state)
    state = state or {}
    local lang = state.lang or "zh-CN"
    local en = lang == "en-US"
    local rows = {}
    for i, raw in ipairs(goalRows or {}) do
        if type(raw) == "table" then
            local entry = {}
            for k, v in pairs(raw) do entry[k] = v end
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

    local perPage = 7
    local pages = state.pages or math.max(1, math.ceil(#rows / perPage))
    local page = math.max(1, math.min(state.page or 1, pages))
    local first = state.first or (#rows > 0 and ((page - 1) * perPage + 1) or 1)
    local last = state.last or math.min(page * perPage, #rows)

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
    local reviewModal = type(state.reviewModal) == "table" and state.reviewModal or nil
    local reviewCount = tonumber(state.reviewCount)
    if reviewCount == nil and reviewModal and type(reviewModal.items) == "table" then
        reviewCount = #reviewModal.items
    end

    return {
        heading = i18n.t(lang, "goal_console_title"),
        goalMode = (state and state.goalMode == "maintain") and "maintain" or "batch",
        automation = state.automation == true,
        blocked = state.blocked,
        status = state.status or (state.blocked and "blocked" or (snapshot and snapshot.incomplete and "syncing" or (state.automation and "running" or "paused"))),
        campLabel = campLabel,
        campId = campId,
        itemLabel = state.itemLabel,
        itemId = state.itemId,
        selectedStock = state.selectedStock,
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
            active = active,
            met = met,
            blocked = blockedCount,
        },
        page = page,
        pages = pages,
        first = first,
        last = last,
    }
end

return M
