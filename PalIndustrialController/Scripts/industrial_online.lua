-- One explicit online request per local player/guild. No background ordering,
-- authority changes, host goals or retained native objects.
local game = require("industrial_game")
local journal = require("industrial_journal")
local M = {}

local function guid(s)
    return type(s) == "string" and #s == 32 and s:match("^%x+$") and not s:match("^0+$")
end

local function matches(s, c)
    return s and c and c.serverGuest == true and s.uid == c.playerId and s.guild == c.guild
end

function M.open(directory, c)
    if not (c.serverGuest and guid(c.playerId) and guid(c.guild)) then return nil end
    local path = directory .. "../online-" .. c.playerId .. "-" .. c.guild .. ".tsv"
    local rows, err = journal.read(path)
    if not rows or err then return nil, err end
    local key, p = next(rows)
    if key and (key ~= "online" or next(rows, key) or (p.kind == "T" and not journal.validMoveEvidence(p.move))) then
        return nil, "Invalid online request journal"
    end
    return { path=path, uid=c.playerId, guild=c.guild, pending=p }
end

-- Only consider recipes the current player's technology actually unlocked at a
-- registered local station. The native production UI checks materials and power.
local function choice(snap, camp, item, needIdle)
    local chosen, found
    for _,st in ipairs(snap.stations or {}) do
        if st.camp == camp and (not needIdle or st.idle) then
            for id,unlocked in pairs(st.recipes or {}) do
                local r = unlocked and snap.recipes[id]
                if r and r.output == item and r.count > 0 and (not found or id < found.id) then
                    chosen, found = st, r
                end
            end
        end
    end
    return chosen, found
end

function M.canOrder(snap, camp, item)
    return item and camp and choice(snap, camp, item, false) ~= nil or false
end

local function pendingText(s, en)
    local p = s.pending
    local label = ("%s ×%d"):format(p.item, p.count)
    if s.writeFailed then
        return (en and "? Save failed. Still locked · " or "? 写入失败，仍然锁定 · ") .. label
    end
    if s.confirm then
        return en and ("Check the station or both chests before unlocking: " .. label)
            or ("请先检查工位或两端箱子，确认后仅解锁，不重发 · " .. label)
    end
    if s.countsMatch then
        return (en and "? Both counts match. Verify this transfer before unlocking · "
            or "? 两端数量吻合，请核对是本人这笔调入再解锁 · ") .. label
    end
    if s.tries and s.tries > 0 then
        return (en and "Sent, waiting for replication · " or "已发送，等待服务器同步 · ") .. label
    end
    return (en and "? Check the station or both chests · " or "? 回执不明，请核对工位或两端箱子 · ") .. label
end
M.pendingText = pendingText

local function clear(s, en)
    local ok, saved = pcall(journal.write, s.path, {})
    if not ok or not saved then
        s.writeFailed, s.tries, s.nextCheck = true, nil, nil
        return nil, en and "Cannot save. Request remains locked." or "写入失败，保留原请求锁定。"
    end
    s.writeFailed, s.countsMatch = nil, nil
    s.pending, s.confirm, s.tries, s.nextCheck = nil, nil, nil, nil
    s.cooldown = os.clock() + 1
    return true
end

function M.acknowledge(s, c, confirm, en)
    if not matches(s,c) or not s.pending then return end
    if not s.confirm or not confirm then
        s.confirm, s.tries, s.nextCheck, s.writeFailed = true, nil, nil, nil
        s.confirmAt = os.clock()
        return pendingText(s,en), "warn"
    end
    if os.clock() - s.confirmAt < 0.6 then return pendingText(s,en), "warn" end
    local ok, reason = clear(s,en)
    if not ok then return reason, "danger" end
    return en and "Unlocked. Nothing was resent." or "已解除锁定，没有重发请求。", "good"
end

function M.submit(s,c,action,item,scope,raw,en)
    if not matches(s,c) or not guid(c.currentCamp) then
        return en and "Enter a guild base first." or "请先进入本公会据点。","warn"
    end
    if s.pending then return pendingText(s,en), "warn" end
    if s.busy or (s.cooldown and os.clock() < s.cooldown) then
        return en and "Wait before submitting again." or "请稍后再提交。","warn"
    end
    local qty = tonumber(type(raw) == "string" and raw:match("^%s*(%d+)%s*$") or "")
    if not qty or qty < 1 or qty > 1000000 then
        return en and "Enter a quantity from 1 to 1000000." or "数量请输入 1 到 1000000 的整数。", "warn"
    end
    local move = action == "guestTransfer"
    if type(item) ~= "string" or not item:match("^[%w_%-]+$") or (move and (not guid(scope) or scope == c.currentCamp))
        or (not move and (action ~= "guestOrder" or (scope ~= "*" and scope ~= c.currentCamp))) then
        return en and "Select the item and base again." or "请重新选择物品和据点。", "warn"
    end
    local function issue()
        local rows = assert(journal.read(s.path))
        if next(rows) then error("Another request is pending") end
        local snap = game.snapshot(c, {storageOnly=move})
        local camp = snap.campById[c.currentCamp]
        if not camp or (snap.unavailableCamps and snap.unavailableCamps[c.currentCamp]) then
            return nil, en and "Base is still syncing." or "当前据点尚未同步。"
        end
        local function save(p)
            assert(not s.pending, "duplicate request")
            p.orderId, p.startedAt, p.item, p.second = "online", os.time(), item, c.currentCamp
            assert(journal.write(s.path, {online=p}))
            s.pending = p
        end
        if move then
            if not snap.campById[scope] then return nil, en and "Source is unavailable." or "来源据点未同步。" end
            return game.requestGuestMove(c,snap,{source=scope,destination=c.currentCamp,item=item,amount=qty},
                function(actual,evidence)
                    assert(journal.validMoveEvidence(evidence) and actual > 0 and actual <= qty)
                    save({kind="T",first=scope,count=actual,baseline=evidence.beforeDestination,move=evidence})
                end)
        end
        local st,recipe = choice(snap,c.currentCamp,item,true)
        if not st then return nil, en and "No idle local station with an unlocked recipe." or "当前据点没有已解锁此配方的空闲工位。" end
        local batches = math.ceil(qty / recipe.count)
        return game.requestGuestOrder(c,snap,st,recipe,batches,function(actual,evidence)
            assert(actual > 0 and actual <= batches and type(evidence.revision) == "number")
            -- For this separate online journal the baseline is the station's order revision.
            save({kind="P",first=st.id,count=actual*recipe.count,baseline=evidence.revision,recipe=recipe.id})
        end)
    end
    s.busy = true
    local ok, sent, reason = pcall(issue)
    s.busy = nil
    if s.pending then
        if ok and sent then s.tries, s.nextCheck = 3, os.clock()+1 end
        return pendingText(s,en), "warn"
    end
    if en and ok and reason and reason:find("[\128-\255]") then
        reason = move and "Cannot move items. Check permissions, stock and free slots."
            or "Order rejected. Check the local station, recipe and materials."
    end
    return (ok and reason) or (en and "Cannot verify or save order. Nothing sent." or "无法核验或写入请求，未提交。"), "danger"
end

function M.check(s,c,en)
    if not matches(s,c) or not s.pending or not s.tries or s.tries < 1 or s.confirm then return end
    local p = s.pending
    s.tries = s.tries - 1
    s.nextCheck = s.tries > 0 and os.clock()+2 or nil
    local function observed()
        local snap = game.snapshot(c,{storageOnly=p.kind=="T"})
        if p.kind == "T" then return journal.observeMove(p,snap) == "received" end
        local st = snap.stationIds[p.first]
        local recipe = snap.recipes[p.recipe]
        if not st or st.camp ~= p.second or not recipe or recipe.output ~= p.item then return false end
        local rev,uid,id,remaining,requested = game.guestOrderState(st)
        return rev == p.baseline+1 and uid == s.uid and id == p.recipe and type(requested) == "number"
            and requested*recipe.count == p.count and remaining > 0 and remaining <= requested
    end
    local ok, matched = pcall(observed)
    if not ok or not matched then return pendingText(s,en), "warn" end
    if p.kind == "T" then
        -- Other guild members can make the exact same move. Stock deltas do
        -- not identify a network ticket, so only the player may clear it.
        s.countsMatch, s.tries, s.nextCheck = true, nil, nil
        return pendingText(s,en), "warn"
    end
    local saved, reason = clear(s,en)
    if not saved then return reason, "danger" end
    local status = en and "Server queue confirmed" or "服务器生产队列已确认"
    return ("%s · %s ×%d"):format(status,p.item,p.count), "good"
end

return M
