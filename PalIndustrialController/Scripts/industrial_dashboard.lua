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

function M.goalConsole(snapshot, goalRows, state)
    state = state or {}
    local lang = state.lang or "zh-CN"
    local en = lang == "en-US"
    local rows = {}
    for i, raw in ipairs(goalRows or {}) do
        if type(raw) == "table" then
            local entry = {}
            for k, v in pairs(raw) do entry[k] = v end
            local isBatch = (entry.isBatch == true) or (entry.baseStock ~= nil and entry.batchCount ~= nil)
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
