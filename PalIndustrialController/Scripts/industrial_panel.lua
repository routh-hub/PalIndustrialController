local game = require("industrial_game")
local i18n = require("industrial_i18n")
local M = {}

local rootPath
local oldCursor
local inputCaptured = false
local gameplaySuppressed = false
local suppressedPcPath = nil
local moveInputIgnored = false
local lookInputIgnored = false
local suppressedPawnPath = nil
local suppressedDefaultCharPath = nil
local closeGeneration = 0
local showGeneration = 0

local scriptCache = {}
local scriptCacheFinder = nil
local cachedFlagName = nil
local cachedFlagMaker = nil

-- Persistent pooled UMG slot keys (NEVER retain raw child UObject wrappers across callbacks!)
local borderPool = {}
local buttonPool = {}
local labelPool = {}
local slotState = {}
local hitTargets = {}
local searchBoxPath, targetBoxPath = nil, nil
local searchBoxActive, targetBoxActive = false, false
local excModalActive = false
local editPath, editPanelPath = nil, nil

local width, height = 1720, 940
local bodyX, bodyWidth = 262, 1430

local function color(r, g, b, alpha)
    return { R = r / 255, G = g / 255, B = b / 255, A = alpha or 1 }
end

local function sameColor(a, b)
    if a == b then return true end
    if not a or not b then return false end
    return a.R == b.R and a.G == b.G and a.B == b.B and a.A == b.A
end

-- Palworld translucent ice-cyan sci-fi HUD palette (matching user's reference mockup, no background art)
local palette = {
    frameGlow = color(44, 206, 232, 0.90),
    background = color(11, 34, 54, 0.88),
    header = color(12, 44, 70, 0.94),
    sidebar = color(9, 28, 46, 0.78),
    surface = color(15, 48, 74, 0.86),
    card = color(18, 56, 86, 0.90),
    hero = color(19, 64, 96, 0.92),
    tabActive = color(18, 174, 212, 0.96),
    tabIdle = color(15, 44, 68, 0.72),
    button = color(20, 68, 100, 0.92),
    buttonPrimary = color(20, 152, 192, 0.96),
    buttonGood = color(36, 194, 132, 0.98),
    buttonWarn = color(218, 134, 44, 0.96),
    buttonClose = color(24, 66, 94, 0.92),
    border = color(58, 162, 198, 0.58),
    borderBright = color(96, 228, 248, 0.95),
    line = color(44, 128, 162, 0.45),
    accent = color(76, 224, 246, 1),
    barTrack = color(14, 46, 70, 0.95),
    barGreen = color(56, 218, 152, 1),
    barCyan = color(64, 214, 244, 1),
    text = color(244, 250, 255, 1),
    muted = color(174, 212, 230, 1),
    darkText = color(10, 32, 52, 1),
    good = color(78, 234, 168, 1),
    warning = color(255, 204, 108, 1),
    warnBg = color(62, 46, 30, 0.92),
    danger = color(250, 71, 82, 1.0),
    dangerBg = color(61, 13, 20, 0.92),
    dangerBorder = color(245, 77, 87, 0.95),
    barRed = color(245, 77, 87, 1.0),
    white = color(255, 255, 255, 1),
}

local function cachedScriptObject(path)
    if scriptCacheFinder ~= StaticFindObject then
        scriptCache = {}
        scriptCacheFinder = StaticFindObject
    end
    local cached = scriptCache[path]
    if game.valid(cached) then return cached end
    local ok, found = pcall(StaticFindObject, path)
    if ok and game.valid(found) then
        scriptCache[path] = found
        return found
    end
    return nil
end

local function getFlagName()
    if cachedFlagName ~= nil and cachedFlagMaker == FName then
        return cachedFlagName
    end
    cachedFlagMaker = FName
    local ok, name = pcall(function()
        return FName("PalIndustrialController", EFindName and EFindName.FNAME_Add or 1)
    end)
    if not ok or name == nil then
        ok, name = pcall(FName, "PalIndustrialController")
    end
    if ok and name ~= nil then
        cachedFlagName = name
        return name
    end
    return nil
end

function M.resetCaches()
    closeGeneration = closeGeneration + 1
    showGeneration = showGeneration + 1
    scriptCache = {}
    scriptCacheFinder = nil
    cachedFlagName = nil
    cachedFlagMaker = nil
end

local function makeFocusable(root)
    if not game.valid(root) then return end
    pcall(function() root.bIsFocusable = true end)
    if type(root.SetIsFocusable) == "function" then
        pcall(function() root:SetIsFocusable(true) end)
    end
end

local function construct(class, outer)
    local cls = cachedScriptObject("/Script/UMG." .. class)
    local object = cls and StaticConstructObject(cls, outer) or nil
    if not game.valid(object) then error("无法创建界面组件 " .. class) end
    return object
end

local function fullPath(object)
    if not object then return nil end
    local ok, name = pcall(function() return object.GetFullName and object:GetFullName() end)
    return ok and type(name) == "string" and name:match("%s(.+)$") or nil
end

local function extractWidget(entry)
    if not entry then return nil end
    if type(entry) == "userdata" and entry.get then
        local ok, inner = pcall(function() return entry:get() end)
        if ok and inner then return inner end
    end
    return entry
end

local function resolvePlayerController(context)
    if context and game.valid(context.pc) then return context.pc end
    if type(game.localPlayerController) == "function" then
        local ok, found = pcall(game.localPlayerController)
        if ok and game.valid(found) then return found end
    end
    if suppressedPcPath then
        local ok, cached = pcall(StaticFindObject, suppressedPcPath)
        if ok and game.valid(cached) then return cached end
    end
    local okFb, fb = pcall(game.player)
    if okFb and fb and game.valid(fb.pc) then return fb.pc end
    if FindFirstOf then
        local ok, found = pcall(FindFirstOf, "PalPlayerController")
        if ok and game.valid(found) then return found end
    end
    return nil
end

local function findRoot(context)
    if not rootPath then return nil end
    local pc = resolvePlayerController(context)
    if game.valid(pc) then
        local lib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        local cls = cachedScriptObject("/Script/UMG.UserWidget")
        if game.valid(lib) and game.valid(cls) and lib.GetAllWidgetsOfClass then
            local found = {}
            local ok = pcall(function()
                lib:GetAllWidgetsOfClass(pc, found, cls, true)
            end)
            if ok then
                local list = found.FoundWidgets or found
                local matched = nil
                local okIter = pcall(function()
                    if type(list) == "userdata" and list.ForEach then
                        list:ForEach(function(_, elem)
                            if matched then return end
                            local w = extractWidget(elem)
                            if game.valid(w) and fullPath(w) == rootPath then
                                matched = w
                            end
                        end)
                    else
                        local n = #list
                        for i = 1, n do
                            local w = extractWidget(list[i])
                            if game.valid(w) and fullPath(w) == rootPath then
                                matched = w
                                break
                            end
                        end
                    end
                end)
                if okIter and game.valid(matched) then
                    return matched
                end
            end
        end
    end
    local ok, fallback = pcall(StaticFindObject, rootPath)
    if ok and game.valid(fallback) then return fallback end
    return nil
end

local function scanPanelChildren(panelWidget, byPath)
    if not game.valid(panelWidget) or not panelWidget.GetChildrenCount or not panelWidget.GetChildAt then
        return false
    end
    local okCount, count = pcall(function() return panelWidget:GetChildrenCount() end)
    if not okCount or type(count) ~= "number" then return false end
    for i = 0, count - 1 do
        local okChild, child = pcall(function() return panelWidget:GetChildAt(i) end)
        if okChild and game.valid(child) then
            local path = fullPath(child)
            if path then byPath[path] = child end
        end
    end
    return true
end

local function resolveCanvasChildren(canvas)
    local byPath = {}
    local usedFastPass = scanPanelChildren(canvas, byPath)
    if usedFastPass and editPanelPath and game.valid(byPath[editPanelPath]) then
        scanPanelChildren(byPath[editPanelPath], byPath)
    end
    return byPath, usedFastPass
end

local function resolveChild(children, usedFastPass, path)
    if not path then return nil end
    local w = children and children[path]
    if game.valid(w) then return w end
    if not usedFastPass then
        local ok, found = pcall(StaticFindObject, path)
        if ok and game.valid(found) then return found end
    end
    return nil
end

local function resolveCurrentCanvas(context)
    local root = findRoot(context)
    if not game.valid(root) then return nil, nil, nil, false end
    local okCanvas, canvas = pcall(function() return root.WidgetTree and root.WidgetTree.RootWidget end)
    if not okCanvas or not game.valid(canvas) then return root, nil, nil, false end
    local children, usedFastPass = resolveCanvasChildren(canvas)
    return root, canvas, children, usedFastPass
end

local function validSlot(slot)
    if not slot then return false end
    if type(slot) == "table" then return slot.SetPosition ~= nil end
    return game.valid(slot)
end

local function attachToCanvas(canvas, widget)
    local slot = canvas:AddChildToCanvas(widget)
    if validSlot(slot) then
        if type(widget) == "table" and widget.Slot == nil then
            widget.Slot = slot
        end
        slot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
        return slot
    end
    return nil
end

local function getCanvasSlot(widget)
    if not game.valid(widget) then return nil end
    local ok, slot = pcall(function() return widget.Slot end)
    if ok and validSlot(slot) then return slot end
    local layoutLib = cachedScriptObject("/Script/UMG.Default__WidgetLayoutLibrary")
    if game.valid(layoutLib) and layoutLib.SlotAsCanvasSlot then
        local ok2, cSlot = pcall(function() return layoutLib:SlotAsCanvasSlot(widget) end)
        if ok2 and validSlot(cSlot) then return cSlot end
    end
    return nil
end

local function applyLayout(slot, st, x, y, w, h, z)
    if not validSlot(slot) then return end
    if st.x ~= x or st.y ~= y then
        slot:SetPosition({ X = x - width / 2, Y = y - height / 2 })
        st.x, st.y = x, y
    end
    if st.w ~= w or st.h ~= h then
        slot:SetSize({ X = w, Y = h })
        st.w, st.h = w, h
    end
    if st.z ~= z then
        if slot.SetZOrder then slot:SetZOrder(z) end
        st.z = z
    end
end

local function placeOnce(canvas, widget, x, y, w, h, z)
    local slot = attachToCanvas(canvas, widget)
    if validSlot(slot) then
        slot:SetPosition({ X = x - width / 2, Y = y - height / 2 })
        slot:SetSize({ X = w, Y = h })
        if z and slot.SetZOrder then slot:SetZOrder(z) end
    end
    return slot
end

local function charWidth(code, size)
    local px = size * 1.38
    if code > 127 then
        return px
    elseif code == 32 or code == 9 then
        return px * 0.34
    elseif code == 73 or code == 105 or code == 108 or code == 46 or code == 44 or code == 58 or code == 59 then
        return px * 0.38
    elseif code == 77 or code == 87 or code == 109 or code == 119 then
        return px * 0.78
    elseif code >= 65 and code <= 90 then
        return px * 0.66
    end
    return px * 0.56
end

-- Deterministic UTF-8 line wrapper (tolerates invalid UTF-8 bytes cleanly via pcall fallback).
-- Returns (wrappedString, lineCount) with explicit \n line breaks so UE5.1 TextBlocks never collapse to 0 width.
local function wrapText(value, size, maxWidth)
    local raw = tostring(value or "")
    if raw == "" then return "", 1 end
    size = size or 14
    if not maxWidth or maxWidth <= 0 then
        local _, nl = raw:gsub("\n", "\n")
        return raw, nl + 1
    end

    local normalized = raw:gsub("\r\n", "\n"):gsub("\r", "\n")
    local lines = {}
    local function pushLine(line)
        lines[#lines + 1] = line
    end

    local ok = pcall(function()
        for paragraph in (normalized .. "\n"):gmatch("(.-)\n") do
            if paragraph == "" then
                pushLine("")
            else
                local tokens = {}
                for _, code in utf8.codes(paragraph) do
                    local ch = utf8.char(code)
                    local cw = charWidth(code, size)
                    local breakable = (code > 127) or (code == 32) or (code == 45) or (code == 47)
                    tokens[#tokens + 1] = { ch = ch, w = cw, code = code, breakable = breakable }
                end
                local cur, curW, lastBreakIdx = {}, 0, nil
                local i = 1
                while i <= #tokens do
                    local tok = tokens[i]
                    if curW + tok.w > maxWidth and #cur > 0 then
                        if lastBreakIdx and lastBreakIdx < #cur then
                            local head = {}
                            for k = 1, lastBreakIdx do head[k] = cur[k].ch end
                            pushLine((table.concat(head):gsub("%s+$", "")))
                            local tail, tailW = {}, 0
                            for k = lastBreakIdx + 1, #cur do
                                if #tail > 0 or cur[k].code ~= 32 then
                                    tail[#tail + 1] = cur[k]
                                    tailW = tailW + cur[k].w
                                end
                            end
                            cur, curW, lastBreakIdx = tail, tailW, nil
                        else
                            local head = {}
                            for k = 1, #cur do head[k] = cur[k].ch end
                            pushLine((table.concat(head):gsub("%s+$", "")))
                            cur, curW, lastBreakIdx = {}, 0, nil
                            if tok.code == 32 then i = i + 1 end
                        end
                    else
                        if #cur == 0 and tok.code == 32 then
                            i = i + 1
                        else
                            cur[#cur + 1] = tok
                            curW = curW + tok.w
                            if tok.breakable then lastBreakIdx = #cur end
                            i = i + 1
                        end
                    end
                end
                if #cur > 0 then
                    local tail = {}
                    for k = 1, #cur do tail[k] = cur[k].ch end
                    pushLine((table.concat(tail):gsub("%s+$", "")))
                end
            end
        end
    end)

    if not ok then
        lines = {}
        local estCharW = math.max(6, size * 1.35 * 0.72)
        local charsPerLine = math.max(8, math.floor(maxWidth / estCharW))
        for paragraph in (normalized .. "\n"):gmatch("(.-)\n") do
            if paragraph == "" then
                pushLine("")
            else
                local idx, len = 1, #paragraph
                while idx <= len do
                    local endIdx = math.min(len, idx + charsPerLine - 1)
                    while endIdx < len and endIdx > idx do
                        local b = paragraph:byte(endIdx + 1)
                        if b >= 0x80 and b <= 0xBF then
                            endIdx = endIdx - 1
                        else
                            break
                        end
                    end
                    if endIdx < idx then endIdx = math.min(len, idx + charsPerLine - 1) end
                    pushLine(paragraph:sub(idx, endIdx))
                    idx = endIdx + 1
                end
            end
        end
    end

    if #lines == 0 then return "", 1 end
    return table.concat(lines, "\n"), #lines
end

local function readBoxTextObj(box)
    if not game.valid(box) then return nil end
    local ok, text = pcall(function() return box:GetText():ToString() end)
    if ok then return text end
    return nil
end

local function hasKeyboardFocus(widget)
    if not game.valid(widget) then return false end
    local ok, focused = pcall(function()
        if widget.HasKeyboardFocus then return widget:HasKeyboardFocus() == true end
        return false
    end)
    return ok and focused == true
end

local function isWidgetHoveredObj(widget)
    if not game.valid(widget) then return false end
    local ok, hovered = pcall(function()
        if widget.IsHovered then return widget:IsHovered() == true end
        return false
    end)
    return ok and hovered == true
end

local function collapseWidget(widget, path)
    if not game.valid(widget) then return end
    local st = path and slotState[path]
    if not st or st.vis ~= 1 then
        widget:SetVisibility(1) -- Collapsed
        if st then st.vis = 1 end
    end
end

local function collapseTextBox(box, path, root)
    if not game.valid(box) then return end
    if hasKeyboardFocus(box) and game.valid(root) and root.SetKeyboardFocus then
        makeFocusable(root)
        pcall(function() root:SetKeyboardFocus() end)
    end
    collapseWidget(box, path)
end

local function setCommonUIInput(pc, flag, enabled)
    if not game.valid(pc) or flag == nil then return end
    local palUi = cachedScriptObject("/Script/Pal.Default__PalUIUtility")
    if game.valid(palUi) and palUi.SetEnableCommonUIInput then
        pcall(function() palUi:SetEnableCommonUIInput(pc, flag, enabled == true) end)
    end
end

local function detectVanillaOverlay(pc, fallbackCursor)
    -- Query the HUD directly. UE4SS can crash while marshaling a bool-return
    -- post-hook before its Lua callback runs.
    if not M.isOpen() and game.valid(pc) then
        local okHud, hud = pcall(function()
            local h = pc.MyHUD
            if game.valid(h) then return h end
            if pc.GetHUD then return pc:GetHUD() end
            return nil
        end)
        if okHud and game.valid(hud) and hud.IsAnyOverlayUIActive then
            local okActive, active = pcall(function() return hud:IsAnyOverlayUIActive() end)
            if okActive and type(active) == "boolean" then
                return active
            end
        end
    end
    return fallbackCursor == true
end

local function collectCandidatePawns(context, pc, includeSaved)
    local pawns, seen = {}, {}
    local function addPawn(candidate)
        if not game.valid(candidate) then return nil end
        local p = fullPath(candidate)
        local key = p or candidate
        if not seen[key] then
            seen[key] = true
            pawns[#pawns + 1] = candidate
        end
        return p
    end

    local primaryPath = nil
    local defaultCharPath = nil
    if context and context.pawn then
        primaryPath = addPawn(context.pawn) or primaryPath
    end
    if game.valid(pc) then
        if pc.K2_GetPawn then
            local ok, currentPawn = pcall(function() return pc:K2_GetPawn() end)
            if ok then
                local p = addPawn(currentPawn)
                primaryPath = primaryPath or p
            end
        end
        if pc.GetDefaultPlayerCharacter then
            local ok, defChar = pcall(function() return pc:GetDefaultPlayerCharacter() end)
            if ok then
                defaultCharPath = addPawn(defChar)
            end
        end
    end
    if includeSaved then
        if suppressedPawnPath and not seen[suppressedPawnPath] then
            local ok, cachedPawn = pcall(StaticFindObject, suppressedPawnPath)
            if ok then addPawn(cachedPawn) end
        end
        if suppressedDefaultCharPath and not seen[suppressedDefaultCharPath] then
            local ok, cachedDef = pcall(StaticFindObject, suppressedDefaultCharPath)
            if ok then addPawn(cachedDef) end
        end
    end
    return pawns, primaryPath, defaultCharPath
end

-- Suppresses CommonUI (I/Tab/M/B) and PlayerController/Pawn gameplay inputs while panel is open.
local function suppressGameplay(context, on)
    on = (on == true)
    local pc = resolvePlayerController(context)
    local flag = getFlagName()
    if on then
        closeGeneration = closeGeneration + 1
        if not game.valid(pc) then return end
        setCommonUIInput(pc, flag, false)
        if gameplaySuppressed then return end
        suppressedPcPath = fullPath(pc)
        local pawns, primaryPath, defaultCharPath = collectCandidatePawns(context, pc, false)
        suppressedPawnPath = primaryPath
        suppressedDefaultCharPath = defaultCharPath
        if suppressedPcPath then
            moveInputIgnored = pcall(function() pc:SetIgnoreMoveInput(true) end)
            lookInputIgnored = pcall(function() pc:SetIgnoreLookInput(true) end)
        end
        pcall(function() if pc.DisableInput then pc:DisableInput(pc) end end)
        if flag ~= nil then
            pcall(function() if pc.SetDisableInputFlag then pc:SetDisableInputFlag(flag, true) end end)
        end
        for _, pawn in ipairs(pawns) do
            pcall(function() if pawn.DisableInput then pawn:DisableInput(pc) end end)
            if flag ~= nil then
                pcall(function() if pawn.SetDisablePlayerInput then pawn:SetDisablePlayerInput(flag, true) end end)
            end
        end
        gameplaySuppressed = true
    end
end

local function captureInput(context, focusWidget, flush)
    closeGeneration = closeGeneration + 1
    local pc = resolvePlayerController(context)
    if not game.valid(pc) then return end
    suppressGameplay(context or { pc = pc }, true)
    local lib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if not inputCaptured then
        oldCursor = pc.bShowMouseCursor
        inputCaptured = true
    end
    pc.bShowMouseCursor = true
    if game.valid(lib) and lib.SetInputMode_UIOnlyEx then
        pcall(function() lib:SetInputMode_UIOnlyEx(pc, focusWidget, 0, flush == true) end)
    end
end

-- Unconditional full unlock on close: NEVER early-return when gameplaySuppressed == false.
local function releaseInput(context, gen, resolvedPc, precomputedKeepUi, skipDeferred, fromEscape)
    if gen == nil then
        closeGeneration = closeGeneration + 1
        gen = closeGeneration
    end
    local pc = game.valid(resolvedPc) and resolvedPc or resolvePlayerController(context)
    local flag = getFlagName()
    local wasCursorVisible = (oldCursor == true)
    local keepUi
    if precomputedKeepUi ~= nil then
        keepUi = (precomputedKeepUi == true)
    else
        keepUi = detectVanillaOverlay(pc, wasCursorVisible)
    end

    local pawns = collectCandidatePawns(context, pc, true)
    if suppressedPcPath then
        local capturedPc = pc
        local controllerChanged = fullPath(capturedPc) ~= suppressedPcPath
        if controllerChanged then
            local ok, found = pcall(StaticFindObject, suppressedPcPath)
            capturedPc = ok and found or nil
        end
        if game.valid(capturedPc) then
            if moveInputIgnored then pcall(function() capturedPc:SetIgnoreMoveInput(false) end) end
            if lookInputIgnored then pcall(function() capturedPc:SetIgnoreLookInput(false) end) end
            if controllerChanged then
                if flag ~= nil then
                    pcall(function() if capturedPc.SetDisableInputFlag then capturedPc:SetDisableInputFlag(flag, false) end end)
                end
                pcall(function() if capturedPc.EnableInput then capturedPc:EnableInput(capturedPc) end end)
            end
        end
    end

    gameplaySuppressed = false
    inputCaptured = false
    oldCursor = nil
    suppressedPcPath = nil
    moveInputIgnored = false
    lookInputIgnored = false
    suppressedPawnPath = nil
    suppressedDefaultCharPath = nil

    -- When closing via Esc in live UE4SS, delay CommonUI re-enable by ~120ms so the trailing
    -- Esc key event is swallowed and cannot open Palworld's native Esc Pause menu.
    local deferCommonUI = (fromEscape == true) and (not skipDeferred) and (not keepUi)
        and (ExecuteWithDelay ~= nil) and (ExecuteInGameThread ~= nil)

    if game.valid(pc) then
        if not deferCommonUI then
            setCommonUIInput(pc, flag, true)
        end
        if flag ~= nil then
            pcall(function() if pc.SetDisableInputFlag then pc:SetDisableInputFlag(flag, false) end end)
        end
        pcall(function() if pc.EnableInput then pc:EnableInput(pc) end end)
    end

    for _, pawn in ipairs(pawns) do
        if game.valid(pc) then
            pcall(function() if pawn.EnableInput then pawn:EnableInput(pc) end end)
        end
        if flag ~= nil then
            pcall(function() if pawn.SetDisablePlayerInput then pawn:SetDisablePlayerInput(flag, false) end end)
        end
    end

    if game.valid(pc) then
        local lib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        if not keepUi then
            pc.bShowMouseCursor = false
            if game.valid(lib) then
                if lib.SetInputMode_GameOnly then
                    pcall(function() lib:SetInputMode_GameOnly(pc, true) end)
                end
                if lib.SetFocusToGameViewport then
                    pcall(function() lib:SetFocusToGameViewport() end)
                end
            end
            if not skipDeferred and ExecuteWithDelay and ExecuteInGameThread then
                local delays = deferCommonUI and { 120, 200 } or { 60, 180 }
                for _, delayMs in ipairs(delays) do
                    pcall(ExecuteWithDelay, delayMs, function()
                        ExecuteInGameThread(function()
                            if gen ~= closeGeneration or M.isOpen() then return end
                            local livePc = resolvePlayerController(nil)
                            if not game.valid(livePc) then return end
                            local liveFlag = getFlagName()
                            setCommonUIInput(livePc, liveFlag, true)
                            if detectVanillaOverlay(livePc, false) then return end
                            if liveFlag ~= nil then
                                pcall(function() if livePc.SetDisableInputFlag then livePc:SetDisableInputFlag(liveFlag, false) end end)
                            end
                            pcall(function() if livePc.EnableInput then livePc:EnableInput(livePc) end end)
                            livePc.bShowMouseCursor = false
                            local liveLib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
                            if game.valid(liveLib) then
                                if liveLib.SetInputMode_GameOnly then
                                    pcall(function() liveLib:SetInputMode_GameOnly(livePc, false) end)
                                end
                                if liveLib.SetFocusToGameViewport then
                                    pcall(function() liveLib:SetFocusToGameViewport() end)
                                end
                            end
                        end)
                    end)
                end
            end
        else
            pc.bShowMouseCursor = true
            if game.valid(lib) and lib.SetInputMode_GameAndUIEx then
                local ok = pcall(function() lib:SetInputMode_GameAndUIEx(pc, nil, 0, false, false) end)
                if not ok then
                    pcall(function() lib:SetInputMode_GameAndUIEx(pc, nil, 0, false) end)
                end
            end
        end
    end
end

function M.readSearchText(context)
    if not searchBoxActive or not searchBoxPath then return nil end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    return readBoxTextObj(resolveChild(children, usedFastPass, searchBoxPath))
end

function M.readTargetText(context)
    if not targetBoxActive or not targetBoxPath then return nil end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    return readBoxTextObj(resolveChild(children, usedFastPass, targetBoxPath))
end

function M.focusedInput(context)
    if not rootPath then return nil end
    if excModalActive then return nil end
    if not editPath and not searchBoxActive and not targetBoxActive then return nil end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    if editPath and hasKeyboardFocus(resolveChild(children, usedFastPass, editPath)) then return "modal" end
    if searchBoxActive and searchBoxPath and hasKeyboardFocus(resolveChild(children, usedFastPass, searchBoxPath)) then return "search" end
    if targetBoxActive and targetBoxPath and hasKeyboardFocus(resolveChild(children, usedFastPass, targetBoxPath)) then return "target" end
    return nil
end

function M.isTextFocused(context)
    return M.focusedInput(context) ~= nil
end

function M.focusSearch(context)
    if not searchBoxActive or not searchBoxPath then return false end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    local box = resolveChild(children, usedFastPass, searchBoxPath)
    if game.valid(box) then
        pcall(function() box:SetKeyboardFocus() end)
        return true
    end
    return false
end

function M.focusTarget(context)
    if not targetBoxActive or not targetBoxPath then return false end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    local box = resolveChild(children, usedFastPass, targetBoxPath)
    if game.valid(box) then
        pcall(function() box:SetKeyboardFocus() end)
        return true
    end
    return false
end

function M.clearTextFocus(context)
    local root = findRoot(context)
    if not game.valid(root) then return false end
    local moved = false
    makeFocusable(root)
    local pc = resolvePlayerController(context)
    local lib = game.valid(pc) and cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary") or nil
    if game.valid(pc) and root.SetUserFocus then
        local ok = pcall(function() root:SetUserFocus(pc) end)
        if ok then moved = true end
    end
    if game.valid(lib) and lib.SetFocusToGameViewport then
        local ok = pcall(function() lib:SetFocusToGameViewport() end)
        if ok then moved = true end
    end
    if game.valid(pc) and game.valid(lib) and lib.SetInputMode_UIOnlyEx then
        local ok = pcall(function() lib:SetInputMode_UIOnlyEx(pc, root, 0, false) end)
        if ok then moved = true end
    end
    if game.valid(pc) and root.SetUserFocus then
        local ok = pcall(function() root:SetUserFocus(pc) end)
        if ok then moved = true end
    end
    if root.SetKeyboardFocus then
        local ok = pcall(function() root:SetKeyboardFocus() end)
        if ok then moved = true end
    end
    return moved
end

-- Resolves which real UMG UButton was clicked (reverse Z-order, zero StaticFindObject calls in live game).
-- Never triggers when clicking inside an active EditableTextBox so IME & Slate focus work smoothly.
-- Optional onDeferredHit callback recovers quick single-clicks while an EditableTextBox is focused
-- without allowing OS IME candidate popup clicks to penetrate.
function M.hitTest(context, onDeferredHit)
    if not rootPath then return nil end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    local modalActive = editPath ~= nil
    if modalActive then
        if isWidgetHoveredObj(resolveChild(children, usedFastPass, editPath)) then return nil end
    elseif not excModalActive then
        if searchBoxActive and searchBoxPath and isWidgetHoveredObj(resolveChild(children, usedFastPass, searchBoxPath)) then
            return nil
        end
        if targetBoxActive and targetBoxPath and isWidgetHoveredObj(resolveChild(children, usedFastPass, targetBoxPath)) then
            return nil
        end
    end

    local activeFocusedBoxPath = nil
    if modalActive then
        if hasKeyboardFocus(resolveChild(children, usedFastPass, editPath)) then
            activeFocusedBoxPath = editPath
        end
    elseif not excModalActive then
        if searchBoxActive and searchBoxPath and hasKeyboardFocus(resolveChild(children, usedFastPass, searchBoxPath)) then
            activeFocusedBoxPath = searchBoxPath
        elseif targetBoxActive and targetBoxPath and hasKeyboardFocus(resolveChild(children, usedFastPass, targetBoxPath)) then
            activeFocusedBoxPath = targetBoxPath
        end
    end
    local textFocused = activeFocusedBoxPath ~= nil

    local hoveredEntry = nil
    for i = #hitTargets, 1, -1 do
        local entry = hitTargets[i]
        if (modalActive and entry.modal == true) or (not modalActive and not entry.modal) then
            local widget = resolveChild(children, usedFastPass, entry.path)
            if game.valid(widget) then
                local ok, pressed, hovered = pcall(function()
                    local p = widget.IsPressed and widget:IsPressed() == true or false
                    local h = widget.IsHovered and widget:IsHovered() == true or false
                    return p, h
                end)
                if ok then
                    if pressed then return entry.action end
                    if hovered and hoveredEntry == nil then
                        hoveredEntry = entry
                    end
                end
            end
        end
    end

    if not textFocused then
        return hoveredEntry and hoveredEntry.action or nil
    end

    if hoveredEntry ~= nil and type(onDeferredHit) == "function" and ExecuteWithDelay and ExecuteInGameThread then
        local gen = showGeneration
        local targetPath = hoveredEntry.path
        local targetAction = hoveredEntry.action
        local focusedPath = activeFocusedBoxPath
        pcall(ExecuteWithDelay, 25, function()
            ExecuteInGameThread(function()
                if not M.isOpen() or showGeneration ~= gen then return end
                local _, _, liveChildren, liveFast = resolveCurrentCanvas(nil)
                local btn = resolveChild(liveChildren, liveFast, targetPath)
                if not game.valid(btn) then return end
                local box = focusedPath and resolveChild(liveChildren, liveFast, focusedPath) or nil
                local okHit, shouldFire = pcall(function()
                    if btn.IsPressed and btn:IsPressed() == true then return true end
                    if btn.IsHovered and btn:IsHovered() == true then
                        return (not game.valid(box)) or (not hasKeyboardFocus(box))
                    end
                    return false
                end)
                if okHit and shouldFire then
                    pcall(onDeferredHit, targetAction)
                end
            end)
        end)
    end
    return nil
end

local function modalBlock(tree, canvas, x, y, w, h, fill, visibility)
    local widget = construct("Border", tree)
    widget:SetBrushColor(fill)
    widget:SetVisibility(visibility or 3)
    placeOnce(canvas, widget, x, y, w, h)
    return widget
end

local function modalCard(tree, canvas, x, y, w, h, fill, borderColor)
    modalBlock(tree, canvas, x, y, w, h, borderColor or palette.border, 3)
    if w > 2 and h > 2 then
        modalBlock(tree, canvas, x + 1, y + 1, w - 2, h - 2, fill or palette.surface, 3)
    end
end

local function modalLabel(tree, canvas, x, y, w, h, value, size, fill)
    local widget = construct("TextBlock", tree)
    local font = widget.Font
    font.Size = size
    widget:SetFont(font)
    widget:SetColorAndOpacity({ SpecifiedColor = fill, ColorUseRule = 0 })
    widget:SetText(FText(value))
    widget:SetVisibility(3)
    pcall(function()
        if widget.SetClipping then widget:SetClipping(1) end
        if widget.SetAutoWrapText then widget:SetAutoWrapText(false) end
        widget.WrapTextAt = 0
        if widget.SetTextOverflowPolicy then widget:SetTextOverflowPolicy(1) end
    end)
    placeOnce(canvas, widget, x, y, w, h)
    return widget
end

local function modalButton(tree, canvas, x, y, w, h, fill, action, textValue, textSize, textFill, borderColor)
    if borderColor then
        local bx, by = math.max(0, x - 1), math.max(0, y - 1)
        modalBlock(tree, canvas, bx, by, math.min(width, x + w + 1) - bx, math.min(height, y + h + 1) - by, borderColor, 3)
    end
    local widget = construct("Button", tree)
    pcall(function()
        if widget.SetBackgroundColor then widget:SetBackgroundColor(fill) end
        if widget.SetColorAndOpacity then widget:SetColorAndOpacity(palette.white) end
    end)
    widget:SetVisibility(0)
    placeOnce(canvas, widget, x, y, w, h)
    local path = fullPath(widget)
    if path and action then
        hitTargets[#hitTargets + 1] = { path = path, action = action, modal = true }
    end
    if textValue and textValue ~= "" then
        local sz = textSize or 14
        local ty = y + math.max(2, math.floor((h - (sz + 8)) / 2))
        modalLabel(tree, canvas, x + 8, ty, math.max(12, w - 16), math.max(20, h - 4), tostring(textValue), sz, textFill or palette.text)
    end
    return widget
end

local function styleTextBox(box, fontSize)
    pcall(function()
        local style = box.WidgetStyle
        if style then
            if style.Font then
                style.Font.Size = fontSize
            end
            if style.Padding then
                style.Padding.Left = 10
                style.Padding.Top = 6
                style.Padding.Right = 10
                style.Padding.Bottom = 6
            end
            box.WidgetStyle = style
        end
    end)
end

function M.beginEdit(context, initial, hint, lang)
    local root, canvas, children, usedFastPass = resolveCurrentCanvas(context)
    if not game.valid(root) or not game.valid(canvas) then return false end
    if editPanelPath then
        local oldOverlay = resolveChild(children, usedFastPass, editPanelPath)
        if game.valid(oldOverlay) then
            pcall(function() oldOverlay:SetVisibility(1) end)
            pcall(function() oldOverlay:RemoveFromParent() end)
        end
        editPath, editPanelPath = nil, nil
        for i = #hitTargets, 1, -1 do
            if hitTargets[i].modal then table.remove(hitTargets, i) end
        end
    end
    local tree = root.WidgetTree
    local overlay = construct("CanvasPanel", tree)
    overlay:SetVisibility(0)
    placeOnce(canvas, overlay, 0, 0, width, height, 10000)
    modalCard(tree, overlay, 560, 340, 600, 210, palette.header, palette.borderBright)
    modalLabel(tree, overlay, 584, 360, 552, 34, tostring(hint or ""), 20, palette.text)
    local box = construct("EditableTextBox", tree)
    box:SetText(FText(initial or ""))
    box:SetIsReadOnly(false)
    pcall(function()
        if box.SetHintText and hint then box:SetHintText(FText(hint)) end
    end)
    box:SetForegroundColor(palette.darkText)
    styleTextBox(box, 16)
    box.SelectAllTextWhenFocused = true
    box:SetVisibility(0)
    placeOnce(overlay, box, 584, 408, 552, 46)
    modalButton(tree, overlay, 584, 474, 150, 42, palette.buttonPrimary, { action = "commit" },
        lang == "en-US" and "Save" or "确认保存", 15, palette.text, palette.borderBright)
    modalButton(tree, overlay, 748, 474, 130, 42, palette.button, { action = "cancelEdit" },
        lang == "en-US" and "Cancel" or "取消", 15, palette.text, palette.border)
    editPath = assert(fullPath(box))
    editPanelPath = assert(fullPath(overlay))
    showGeneration = showGeneration + 1
    pcall(function() box:SetKeyboardFocus() end)
    return true
end

function M.endEdit(context)
    if not editPath then return nil end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    local value = readBoxTextObj(resolveChild(children, usedFastPass, editPath))
    local overlay = editPanelPath and resolveChild(children, usedFastPass, editPanelPath) or nil
    if game.valid(overlay) then
        pcall(function() overlay:SetVisibility(1) end)
        pcall(function() overlay:RemoveFromParent() end)
    end
    editPath, editPanelPath = nil, nil
    showGeneration = showGeneration + 1
    for i = #hitTargets, 1, -1 do
        if hitTargets[i].modal then table.remove(hitTargets, i) end
    end
    return value
end

function M.close(context, opts)
    local wasActive = (rootPath ~= nil) or gameplaySuppressed or inputCaptured
    local skipDeferred = (opts and opts.skipDeferred == true) or (not wasActive)
    local fromEscape = (opts and opts.fromEscape == true)
    closeGeneration = closeGeneration + 1
    showGeneration = showGeneration + 1
    local gen = closeGeneration

    local current = findRoot(context)
    -- Clear rootPath FIRST so M.isOpen() becomes false BEFORE querying live MyHUD:IsAnyOverlayUIActive()
    rootPath = nil
    borderPool = {}
    buttonPool = {}
    labelPool = {}
    slotState = {}
    hitTargets = {}
    searchBoxPath, targetBoxPath = nil, nil
    searchBoxActive, targetBoxActive = false, false
    excModalActive = false
    editPath, editPanelPath = nil, nil

    local pc = resolvePlayerController(context)
    local wasCursorVisible = (oldCursor == true)
    local keepUi = detectVanillaOverlay(pc, wasCursorVisible)

    if game.valid(current) then
        pcall(function() current:SetVisibility(1) end)
        if not keepUi then
            local lib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
            if game.valid(lib) and lib.SetFocusToGameViewport then
                pcall(function() lib:SetFocusToGameViewport() end)
            end
        end
        pcall(function() current:RemoveFromParent() end)
    end

    releaseInput(context, gen, pc, keepUi, skipDeferred, fromEscape)
end

function M.isOpen()
    return rootPath ~= nil
end

local function drawProgressBar(ui, x, y, w, h, ratio, fill)
    ui.box(x, y, w, h, palette.barTrack)
    local filled = math.floor(w * math.max(0, math.min(1, ratio or 0)))
    if filled > 0 then ui.box(x, y, filled, h, fill or palette.barGreen) end
end

local function drawHome(ui, data, en)
    -- Row 1: Hero Status Banner (clean translucent cyan card, no background scenery art)
    local hx, hy, hw, hh = bodyX, 92, bodyWidth, 104
    ui.card(hx, hy, hw, hh, data.warning and palette.warnBg or palette.hero,
        data.warning and palette.warning or palette.borderBright)
    local dotColor = data.warning and palette.warning or (data.automation and palette.good or palette.accent)
    ui.box(hx + 24, hy + 28, 16, 16, dotColor)
    local textMaxW = data.blocked and (hw - 450) or (hw - 300)
    ui.text(hx + 54, hy + 14, textMaxW, 40, data.headline or "", 24, data.warning and palette.warning or palette.text)
    ui.text(hx + 54, hy + 58, textMaxW, 28, data.detail or "", 15, palette.muted)

    if data.blocked then
        ui.button(hx + hw - 360, hy + 28, 164, 48, palette.buttonWarn,
            { action = "viewReview", section = data.reviewSection or "production" },
            en and "View orders" or "查看订单", 15, palette.text, palette.warning)
        if data.canAcknowledge and data.reviewChecked then
            ui.button(hx + hw - 184, hy + 28, 164, 48, palette.buttonGood,
                { action = "acknowledge" },
                en and "Confirm takeover" or "确认接管", 15, palette.text, palette.good)
        elseif data.canAcknowledge then
            ui.text(hx + hw - 184, hy + 36, 168, 32,
                en and "Inspect order first" or "请先点左侧查看", 13, palette.warning)
        end
    else
        local restockLabel = data.automation and (en and "● Pause restock" or "● 暂停补货") or (en and "▶ Start restock" or "▶ 启动补货")
        local restockFill = data.automation and palette.buttonGood or palette.buttonPrimary
        ui.button(hx + hw - 216, hy + 28, 196, 48, restockFill,
            { action = "automation" }, restockLabel, 16, palette.text, palette.borderBright)
    end

    -- Row 2: 4 KPI Stat Cards
    local kpiY, kpiH, kpiGap = 212, 92, 16
    local kpiW = math.floor((bodyWidth - kpiGap * 3) / 4)
    local kpis = {
        {
            label = en and "Guild bases" or "公会据点",
            value = tostring(data.campCount or 0),
            ratio = (data.campCount or 0) > 0 and 1 or 0,
            bar = palette.barCyan,
        },
        {
            label = en and "Stations busy" or "生产设备",
            value = ("%d / %d"):format(data.busyStations or 0, data.stationCount or 0),
            ratio = (data.stationCount or 0) > 0 and ((data.busyStations or 0) / data.stationCount) or 0,
            bar = palette.barGreen,
        },
        {
            label = en and "Targets met" or "目标达标",
            value = data.unread and (en and "Syncing" or "同步中") or ("%d / %d"):format(data.metCount or 0, data.targetCount or 0),
            ratio = (data.targetCount or 0) > 0 and ((data.metCount or 0) / data.targetCount) or 0,
            bar = palette.barCyan,
        },
        {
            label = en and "Chests read" or "可读仓库",
            value = tostring(data.chestCount or 0),
            ratio = (data.chestCount or 0) > 0 and 1 or 0,
            bar = palette.barGreen,
        },
    }
    for i, k in ipairs(kpis) do
        local kx = bodyX + (i - 1) * (kpiW + kpiGap)
        ui.card(kx, kpiY, kpiW, kpiH, palette.card, palette.border)
        ui.text(kx + 18, kpiY + 12, kpiW - 36, 24, k.label, 14, palette.muted)
        ui.text(kx + 18, kpiY + 38, kpiW - 36, 34, k.value, 24, palette.text)
        drawProgressBar(ui, kx + 18, kpiY + 76, kpiW - 36, 5, k.ratio, k.bar)
    end

    -- Row 3 Left: Production Queue Card + "+ 设目标" button
    local qx, qy, qw, qh = bodyX, 320, 830, 594
    ui.card(qx, qy, qw, qh, palette.surface, palette.border)
    ui.text(qx + 20, qy + 16, 460, 30, (en and "Production Queue (%d)" or "生产队列 (%d)"):format(data.queueCount or 0), 18, palette.text)
    ui.button(qx + qw - 140, qy + 12, 122, 38, palette.buttonPrimary,
        { action = "tab", section = "inventory" }, en and "+ Set target" or "+ 设目标", 14, palette.text, palette.borderBright)
    ui.box(qx + 16, qy + 58, qw - 32, 1, palette.line)

    local queues = data.queuePreview or {}
    if #queues == 0 then
        ui.wrap(qx + 22, qy + 82, qw - 44, 68,
            en and "No active production orders. Click '+ Set target' to add a stock target."
                or "当前没有进行中的订单。点击右上角「+ 设目标」配置常备物品。",
            15, palette.muted)
    else
        for i = 1, math.min(8, #queues) do
            local row = queues[i]
            local ry = qy + 70 + (i - 1) * 64
            local cells = row.cells
            local tone = row.warning and palette.warning or palette.barGreen
            ui.button(qx + 14, ry, qw - 28, 56, palette.card, { action = "tab", section = "production" })
            ui.text(qx + 26, ry + 6, 360, 24, cells[1], 15, palette.text)
            ui.text(qx + 400, ry + 6, 390, 24, (en and "Q:%s · R:%s" or "排队 %s · 待搬 %s"):format(cells[4], cells[5]), 13, palette.muted)
            drawProgressBar(ui, qx + 26, ry + 38, 360, 5, row.warning and 0.35 or 0.72, tone)
            ui.text(qx + 400, ry + 31, 390, 22, cells[6], 12, row.warning and palette.warning or palette.muted)
        end
    end

    -- Row 3 Right: Key Resources (Stock / Target) Card
    local rx, ry, rw, rh = bodyX + qw + 16, 320, bodyWidth - qw - 16, 594
    ui.card(rx, ry, rw, rh, palette.surface, palette.border)
    ui.text(rx + 20, ry + 16, rw - 40, 30, en and "Key Resources (Stock / Target)" or "关键资源（库存 / 目标）", 18, palette.text)
    ui.box(rx + 16, ry + 58, rw - 32, 1, palette.line)

    local shortages = data.shortages or {}
    if #shortages == 0 then
        local msg = data.unread and (en and "Waiting for stock sync..." or "等待库存同步...")
            or (en and "No stock targets set yet." or "尚未设置任何库存目标。")
        ui.wrap(rx + 20, ry + 82, rw - 40, 68, msg, 15, palette.muted)
    else
        for i = 1, math.min(8, #shortages) do
            local row = shortages[i]
            local itemY = ry + 70 + (i - 1) * 64
            local ratio = row.target > 0 and (row.stock / row.target) or 0
            local barColor = row.review and palette.warning or (ratio >= 1 and palette.barGreen or palette.barCyan)
            ui.button(rx + 14, itemY, rw - 28, 56, palette.card, { action = "jumpItem", item = row.item })
            ui.text(rx + 26, itemY + 7, rw - 220, 26, row.label, 15, palette.text)
            local qty = row.review and (en and "Review" or "待核验") or ("%d / %d"):format(row.stock, row.target)
            ui.text(rx + rw - 186, itemY + 8, 160, 24, qty, 14, row.review and palette.warning or palette.accent)
            drawProgressBar(ui, rx + 26, itemY + 39, rw - 52, 5, ratio, barColor)
        end
    end
end

local function drawInventory(ui, data, en)
    local listW = 964
    local x, infoX = bodyX, bodyX + listW + 16
    local cardW = bodyWidth - listW - 16
    -- Direct inline persistent search box + Search / Clear / Scope toggle
    local initialSearch = data.searchDraft ~= nil and data.searchDraft or data.query or ""
    ui.searchBox(x, 136, 480, 44, initialSearch,
        en and "Search item name or ID" or "搜索物品名或 ID", data.forceSearchText == true)
    ui.button(x + 490, 136, 98, 44, palette.buttonPrimary, { action = "applySearch" },
        en and "Search" or "搜索", 15, palette.text, palette.borderBright)
    if (data.query or "") ~= "" then
        ui.button(x + 598, 136, 92, 44, palette.button, { action = "clearSearch" },
            en and "Clear" or "清除", 15, palette.text, palette.border)
    end
    local scopeLabel = data.scope == "all" and (en and "Showing: All" or "显示：全部物品")
        or (data.scope == "search" and (en and "Show all" or "显示全部") or (en and "Showing: Targets" or "显示：已设目标"))
    ui.button(infoX, 136, 210, 44, palette.button, { action = "inventoryScope" }, scopeLabel, 14, palette.text, palette.border)
    if data.incomplete then
        ui.text(infoX + 224, 145, 210, 26, en and "Syncing..." or "正在同步", 14, palette.warning)
    end

    -- Left item list card (16 rows per page!)
    ui.card(x, 192, listW, 684, palette.surface, palette.border)
    ui.text(x + 18, 202, 530, 24, en and "Item" or "物品", 14, palette.muted)
    ui.text(x + 566, 202, 160, 24, en and "Stock" or "库存", 14, palette.muted)
    ui.text(x + 748, 202, 190, 24, en and "Target" or "目标", 14, palette.muted)
    ui.box(x + 14, 232, listW - 28, 1, palette.line)

    local rows = data.rows or {}
    local first = data.first or 1
    local last = math.min(data.last or math.min(16, #rows), first + 15)
    for index = first, last do
        local row = rows[index]
        local y = 240 + (index - first) * 39
        local focused = index == data.selection
        ui.button(x + 10, y, listW - 20, 34, focused and palette.tabActive or palette.card,
            { action = "selectRow", index = index }, nil, nil, nil, focused and palette.borderBright or nil)
        ui.text(x + 22, y + 5, 530, 24, row.label, 14, palette.text)
        local needsAttention = row.inTransit == "?" or (row.target and row.stock < row.target)
        ui.text(x + 566, y + 5, 160, 24, data.incomplete and "—" or row.stock, 14,
            needsAttention and palette.warning or palette.text)
        ui.text(x + 748, y + 5, 190, 24, row.target or "—", 14, focused and palette.text or palette.accent)
    end
    if #rows == 0 then
        local empty = data.scope == "goals"
            and (en and "Type an item name above and click Search, or click 'Showing: Targets' to browse all."
                or "在上方输入物品名点「搜索」，或点右侧「显示：已设目标」查看全部物品。")
            or (en and "No matching items." or "没有找到符合条件的物品。")
        ui.wrap(x + 22, 256, listW - 44, 72, empty, 15, palette.muted)
    end

    -- Right direct target editor card (when row is nil, persistent targetBox is collapsed automatically)
    local row = rows[data.selection]
    if not row then return end
    ui.card(infoX, 192, cardW, 684, palette.card, palette.border)
    ui.wrap(infoX + 20, 208, cardW - 40, 66, row.label, 21, palette.text)
    local description, tone
    if data.incomplete then
        description, tone = en and "Waiting for inventory sync" or "等待库存同步", palette.muted
    elseif row.inTransit == "?" then
        description, tone = en and "Order needs review" or "此物品的订单待核验", palette.warning
    elseif not row.target then
        description, tone = en and "No stock target" or "尚未设置库存目标", palette.muted
    elseif row.stock < row.target then
        description, tone = (en and "%d short of target" or "距离目标还差 %d"):format(row.target - row.stock), palette.warning
    else
        description, tone = en and "Stock target met" or "库存已达目标", palette.good
    end
    ui.text(infoX + 20, 282, cardW - 40, 28, description, 16, tone)
    ui.box(infoX + 20, 320, cardW - 40, 1, palette.line)
    if not data.incomplete then
        local facts = {
            { en and "Queued" or "待生产", row.queued },
            { en and "Ready for pickup" or "待搬运", row.buffered },
            { en and "Awaiting confirmation" or "待确认入库", row.inTransit },
        }
        local fy = 336
        for _, fact in ipairs(facts) do
            if fact[2] ~= nil and tostring(fact[2]) ~= "0" then
                ui.text(infoX + 20, fy, 260, 24, fact[1], 14, palette.muted)
                ui.text(infoX + 290, fy, 120, 24, fact[2], 14, palette.text)
                fy = fy + 30
            end
        end
    end

    ui.box(infoX + 20, 456, cardW - 40, 1, palette.line)
    ui.text(infoX + 20, 472, cardW - 40, 24, en and "Stock target" or "目标数量", 15, palette.muted)
    local initialTarget = data.targetDraft ~= nil and data.targetDraft or (row.target and tostring(row.target) or "")
    ui.targetBox(infoX + 20, 504, 210, 44, initialTarget,
        en and "0 to clear" or "0 清除", data.forceTargetText == true)
    ui.button(infoX + 240, 504, 88, 44, palette.button, { action = "stepTarget", step = -10 }, "-10", 14, palette.text, palette.border)
    ui.button(infoX + 338, 504, 92, 44, palette.button, { action = "stepTarget", step = 10 }, "+10", 14, palette.text, palette.border)
    ui.button(infoX + 20, 564, 220, 46, palette.buttonPrimary, { action = "saveTarget" },
        en and "Save target" or "保存目标", 15, palette.text, palette.borderBright)
    ui.button(infoX + 252, 564, 178, 46, palette.button, { action = "clearTarget" },
        en and "Clear" or "清除目标", 14, palette.text, palette.border)
    if data.targetError then
        ui.wrap(infoX + 20, 626, cardW - 40, 56, data.targetError, 14, palette.warning)
    end
end

local function drawOrders(ui, data, en)
    local topY = 140
    if data.canTakeover then
        ui.card(bodyX, 134, bodyWidth, 56, palette.warnBg, palette.warning)
        ui.text(bodyX + 20, 148, bodyWidth - 230, 28, data.reviewPrompt or "", 15, palette.warning)
        ui.button(bodyX + bodyWidth - 190, 142, 172, 40, palette.buttonGood, { action = "acknowledge" },
            en and "Confirm takeover" or "确认接管", 15, palette.text, palette.good)
        topY = 204
    end
    local rows = data.rows or {}
    local maxVisible = data.canTakeover and 9 or 10
    local pages = math.max(1, math.ceil(#rows / maxVisible))
    local page = math.max(1, math.min(data.page or 1, pages))
    local first = (page - 1) * maxVisible + 1
    local last = math.min(page * maxVisible, #rows)
    for index = first, last do
        local row = rows[index]
        local cells = row.cells
        local y = topY + (index - first) * 68
        local tone = row.warning and palette.warning or palette.barGreen
        ui.card(bodyX, y, bodyWidth, 62, row.warning and palette.warnBg or palette.surface,
            row.warning and palette.warning or palette.border)
        ui.box(bodyX, y, 5, 62, tone)
        ui.text(bodyX + 22, y + 6, 520, 26, cells[1], 16, palette.text)
        ui.text(bodyX + 560, y + 8, 420, 24, cells[2] .. " / " .. cells[3], 14, palette.muted)
        ui.text(bodyX + 1000, y + 8, 400, 24, (en and "Queued %s · Ready %s" or "排队 %s   待搬 %s"):format(cells[4], cells[5]), 15, palette.accent)
        ui.text(bodyX + 22, y + 35, bodyWidth - 44, 22, cells[6], 13, row.warning and palette.warning or palette.muted)
    end
    if #rows == 0 then ui.text(bodyX, topY + 16, bodyWidth, 32, data.empty, 16, palette.muted) end
    return page, pages
end

local function drawTransfers(ui, data, en)
    local topY = 140
    if data.canTakeover then
        ui.card(bodyX, 134, bodyWidth, 56, palette.warnBg, palette.warning)
        ui.text(bodyX + 20, 148, bodyWidth - 230, 28, data.reviewPrompt or "", 15, palette.warning)
        ui.button(bodyX + bodyWidth - 190, 142, 172, 40, palette.buttonGood, { action = "acknowledge" },
            en and "Confirm takeover" or "确认接管", 15, palette.text, palette.good)
        topY = 204
    end
    local rows = data.rows or {}
    local maxVisible = data.canTakeover and 9 or 10
    local pages = math.max(1, math.ceil(#rows / maxVisible))
    local page = math.max(1, math.min(data.page or 1, pages))
    local first = (page - 1) * maxVisible + 1
    local last = math.min(page * maxVisible, #rows)
    for index = first, last do
        local row = rows[index]
        local cells = row.cells
        local y = topY + (index - first) * 68
        ui.card(bodyX, y, bodyWidth, 62, row.warning and palette.warnBg or palette.surface,
            row.warning and palette.warning or palette.border)
        ui.text(bodyX + 20, y + 6, 620, 26, ("%s × %s"):format(cells[1], cells[4]), 16, palette.text)
        ui.text(bodyX + 1060, y + 8, 340, 24, cells[5], 15, row.warning and palette.warning or palette.good)
        ui.text(bodyX + 20, y + 35, 420, 22, cells[2], 14, palette.muted)
        ui.text(bodyX + 454, y + 35, 36, 22, "→", 15, palette.accent)
        ui.text(bodyX + 504, y + 35, 420, 22, cells[3], 14, palette.muted)
    end
    if #rows == 0 then
        ui.wrap(bodyX, topY + 16, bodyWidth, 62, data.empty or (en and "No transfers." or "暂无调拨。"), 16, palette.muted)
    end
    return page, pages
end

local function drawSettings(ui, data, en)
    local rows = data.rows or {}
    local first = data.first or 1
    local last = data.last or #rows
    local stepY, rowH, ctrlH = 74, 60, 44
    local ctrlOff = math.floor((rowH - ctrlH) / 2)
    local lblOff = math.floor((rowH - 26) / 2)
    local infoTextOff = math.max(6, math.floor((ctrlH - 24) / 2))
    for index = first, last do
        local row = rows[index]
        local y = 142 + (index - first) * stepY
        local active = index == data.selection
        ui.button(bodyX, y, 540, rowH, active and palette.tabActive or palette.surface,
            { action = "selectSetting", index = index }, nil, nil, nil, active and palette.borderBright or palette.border)
        ui.text(bodyX + 18, y + lblOff, 504, 26, row.label, 16, palette.text)

        local ctrlX, ctrlW = bodyX + 556, 248
        if row.kind == "toggle" then
            ui.button(ctrlX, y + ctrlOff, ctrlW, ctrlH, row.checked and palette.buttonGood or palette.button,
                { action = "toggleSetting", index = index, step = 1 }, row.value, 14, palette.text,
                row.checked and palette.good or palette.border)
        elseif row.kind == "choice" then
            ui.button(ctrlX, y + ctrlOff, ctrlW, ctrlH, palette.button,
                { action = "toggleSetting", index = index, step = 1 }, row.value .. " >", 14, palette.text, palette.border)
        elseif row.kind == "action" then
            ui.button(ctrlX, y + ctrlOff, ctrlW, ctrlH, palette.buttonPrimary,
                { action = "exportBlueprint" }, row.value, 14, palette.text, palette.borderBright)
        else
            ui.card(ctrlX, y + ctrlOff, ctrlW, ctrlH, palette.surface, palette.border)
            ui.text(ctrlX + 12, y + ctrlOff + infoTextOff, ctrlW - 24, 24, row.value, 13, palette.muted)
        end
    end

    local row = rows[data.selection]
    if not row then return end
    local x = bodyX + 826
    local w = bodyWidth - 826
    ui.card(x, 142, w, 680, palette.card, palette.border)
    ui.wrap(x + 24, 166, w - 48, 56, row.label, 21, palette.text)
    ui.wrap(x + 24, 232, w - 48, 120, row.description or "", 15, palette.muted)
    if row.kind == "choice" and row.options then
        for i, opt in ipairs(row.options) do
            local oy = 376 + (i - 1) * 58
            local isCur = opt.id == row.current
            ui.button(x + 24, oy, w - 48, 46, isCur and palette.buttonPrimary or palette.button,
                { action = "setSettingValue", id = row.id, value = opt.id },
                (isCur and "● " or "○ ") .. opt.label, 15, palette.text, isCur and palette.borderBright or palette.border)
        end
    elseif row.kind == "toggle" then
        ui.button(x + 24, 386, w - 48, 50, row.checked and palette.buttonGood or palette.button,
            { action = "toggleSetting", index = data.selection, step = 1 },
            (row.checked and (en and "ON · Click to disable" or "当前：已开启（点击关闭）")
                or (en and "OFF · Click to enable" or "当前：已关闭（点击开启）")), 15, palette.text, palette.borderBright)
    elseif row.kind == "action" then
        ui.button(x + 24, 386, w - 48, 50, palette.buttonPrimary,
            { action = "exportBlueprint" }, en and "Export blueprint" or "导出蓝图", 16, palette.text, palette.borderBright)
    end
    if data.notice then
        ui.wrap(x + 24, 590, w - 48, 60, data.notice, 14, palette.good)
    end
end

local function drawTrend(ui, series, y, en)
    if not series or #series < 2 then return end
    local x, w, h = bodyX, bodyWidth, 340
    ui.card(x, y, w, h, palette.surface, palette.border)
    local minV, maxV = series[1].count, series[1].count
    for _, sample in ipairs(series) do
        minV, maxV = math.min(minV, sample.count), math.max(maxV, sample.count)
    end
    local baseLine = y + h - 54
    ui.box(x + 20, baseLine, w - 40, 1, palette.line)
    local slot = math.floor((w - 56) / #series)
    for index, sample in ipairs(series) do
        local ratio = minV == maxV and 0.5 or (sample.count - minV) / (maxV - minV)
        local bar = math.floor(14 + ratio * (h - 94))
        ui.box(x + 28 + (index - 1) * slot, baseLine - bar, math.max(4, slot - 6), bar,
            index == #series and palette.barGreen or palette.barCyan)
    end
    ui.text(x + 22, baseLine + 14, 420, 26, (en and "First  %d" or "最初  %d"):format(series[1].count), 14, palette.muted)
    ui.text(x + w - 240, baseLine + 14, 218, 26, (en and "Latest  %d" or "最近  %d"):format(series[#series].count), 14, palette.accent)
end

local function drawHistory(ui, data, en)
    if data.item then
        ui.text(bodyX, 140, 760, 36, data.item.label, 22, palette.text)
        ui.text(bodyX + 780, 146, 360, 28, (en and "In stock  %d" or "当前库存  %d"):format(data.item.stock), 16, palette.accent)
        if (data.itemCount or 0) > 1 then
            ui.button(bodyX + bodyWidth - 236, 138, 110, 40, palette.button, { action = "select", step = -1 },
                en and "Prev" or "上一个", 14, palette.text, palette.border)
            ui.button(bodyX + bodyWidth - 114, 138, 110, 40, palette.button, { action = "select", step = 1 },
                en and "Next" or "下一个", 14, palette.text, palette.border)
        end
    end
    if data.empty then
        ui.wrap(bodyX, 216, bodyWidth, 68, data.empty, 17, palette.muted)
        return
    end
    local cardGap = 16
    local cardW = math.floor((bodyWidth - cardGap * 2) / 3)
    for index, metric in ipairs(data.metrics or {}) do
        local x = bodyX + (index - 1) * (cardW + cardGap)
        ui.card(x, 198, cardW, 96, palette.card, palette.border)
        ui.text(x + 20, 210, cardW - 40, 26, metric.label, 14, palette.muted)
        ui.text(x + 20, 242, cardW - 40, 36, metric.value, 24, palette.text)
    end
    ui.text(bodyX, 310, bodyWidth, 26, data.period or "", 14, palette.muted)
    drawTrend(ui, data.series, 346, en)
    if data.forecast then ui.text(bodyX, 706, bodyWidth, 32, data.forecast, 16, palette.accent) end
end

local function drawAdvisor(ui, data, en)
    if data.advisorEnabled ~= false then
        ui.button(bodyX, 136, 240, 42, palette.buttonPrimary, { action = "advisorStrategy" },
            data.strategyButton or (en and "Switch strategy" or "切换策略"), 15, palette.text, palette.borderBright)
        ui.button(bodyX + 256, 136, 200, 42, palette.button, { action = "advisorAdvanced" },
            data.advanced and (en and "Hide advanced" or "收起高级建议") or (en and "Show advanced" or "展开高级建议"),
            15, palette.text, palette.border)
    else
        ui.button(bodyX, 136, 216, 42, palette.buttonPrimary, { action = "enableAdvisor" },
            en and "Enable Pal advisor" or "开启帕鲁顾问", 15, palette.text, palette.borderBright)
    end

    -- First-principles 3-zone single-screen Advisor Dashboard when structured viewModel is available
    local vm = data.advisorEnabled ~= false and type(data.structured) == "table" and data.structured or nil
    if vm then
        -- Zone 1: Top Action Banner (What to do right now)
        local bx, by, bw, bh = bodyX, 190, bodyWidth, 80
        ui.card(bx, by, bw, bh, vm.warning and palette.warnBg or palette.hero,
            vm.warning and palette.warning or palette.borderBright)
        ui.box(bx, by, 5, bh, vm.warning and palette.warning or palette.accent)
        ui.text(bx + 22, by + 12, bw - 44, 30, vm.headline or "", 19, vm.warning and palette.warning or palette.text)
        ui.text(bx + 22, by + 46, bw - 44, 24, vm.subline or "", 14, palette.muted)

        -- Zone 2 (Left): 2x2 Suitability -> Top 3 Pal Recommendation Grid ("Which Pals to get")
        local leftX, leftY, leftW = bodyX, 284, 880
        local gap = 14
        local cellW = math.floor((leftW - gap) / 2)
        local cellH = 290
        local groups = vm.suitGroups or {}
        for i = 1, math.min(4, #groups) do
            local g = groups[i]
            local col = (i - 1) % 2
            local rowIdx = math.floor((i - 1) / 2)
            local cx = leftX + col * (cellW + gap)
            local cy = leftY + rowIdx * (cellH + gap)
            ui.card(cx, cy, cellW, cellH, palette.surface, g.highlight and palette.borderBright or palette.border)
            ui.box(cx, cy, cellW, 4, g.highlight and palette.warning or palette.accent)
            local title = g.highlight and ("★ 瓶颈工种：" .. g.suitName) or (g.suitName .. " · 推荐 Top 3")
            ui.text(cx + 16, cy + 12, cellW - 32, 26, title, 16, g.highlight and palette.warning or palette.accent)
            ui.box(cx + 14, cy + 44, cellW - 28, 1, palette.line)
            for j, pick in ipairs(g.picks or {}) do
                local py = cy + 54 + (j - 1) * 76
                ui.card(cx + 12, py, cellW - 24, 68, palette.card, j == 1 and palette.borderBright or palette.line)
                ui.text(cx + 24, py + 7, 170, 26, ("%d. %s"):format(j, pick.name), 16, j == 1 and palette.good or palette.text)
                ui.text(cx + 200, py + 9, cellW - 224, 22, pick.tags or "", 13, palette.accent)
                ui.text(cx + 24, py + 37, cellW - 48, 22, pick.note or "", 13, palette.muted)
            end
        end

        -- Zone 3 (Right): Passive Skill Builds + Step-by-step Action Plan + Live Notes
        local rx, rw = leftX + leftW + 16, bodyWidth - leftW - 16
        -- Card A: Passive Builds ("Which passives to breed")
        ui.card(rx, leftY, rw, 290, palette.card, palette.borderBright)
        ui.text(rx + 18, leftY + 12, rw - 36, 26, "推荐打什么词条（4 词条配方）", 16, palette.accent)
        ui.box(rx + 14, leftY + 44, rw - 28, 1, palette.line)
        for i, build in ipairs(vm.passiveBuilds or {}) do
            local py = leftY + 54 + (i - 1) * 76
            ui.card(rx + 12, py, rw - 24, 68, palette.surface, palette.border)
            ui.text(rx + 22, py + 5, 190, 22, build.title or "", 13, palette.good)
            ui.text(rx + 216, py + 5, rw - 238, 22, build.tags or "", 13, palette.text)
            ui.text(rx + 22, py + 35, rw - 44, 24, build.desc or "", 12, palette.muted)
        end

        -- Card B: Step-by-step Actions & Live Notes ("What to do step by step")
        local by2 = leftY + 290 + gap
        ui.card(rx, by2, rw, 290, palette.surface, palette.border)
        ui.text(rx + 18, by2 + 12, rw - 36, 26, "执行步骤（照着做）", 16, palette.text)
        ui.box(rx + 14, by2 + 44, rw - 28, 1, palette.line)
        local sy = by2 + 54
        for _, stepText in ipairs(vm.actionSteps or {}) do
            local _, lc = wrapText(stepText, 14, rw - 44)
            local sh = math.max(30, lc * 22 + 8)
            ui.wrap(rx + 18, sy, rw - 36, sh, stepText, 14, palette.text)
            sy = sy + sh + 6
        end
        local noteY = math.max(sy + 6, by2 + 196)
        ui.box(rx + 14, noteY - 6, rw - 28, 1, palette.line)
        for i, note in ipairs(vm.extraNotes or {}) do
            if noteY + 26 <= by2 + 282 then
                ui.text(rx + 18, noteY, rw - 36, 24, note, 12, i == 1 and palette.muted or palette.accent)
                noteY = noteY + 26
            end
        end
        return 1, 1
    end

    local details = {}
    if type(data.details) == "table" then
        local keys = {}
        for k, v in pairs(data.details) do
            if type(k) == "number" and k >= 1 and k == math.floor(k) and v ~= nil and tostring(v) ~= "" then
                keys[#keys + 1] = k
            end
        end
        table.sort(keys)
        for _, k in ipairs(keys) do
            details[#details + 1] = tostring(data.details[k])
        end
    end
    if #details == 0 then
        details[1] = en and "Summarizing base status and station readiness..." or "正在汇总当前据点与设备状态..."
    end

    local top, bottom = 194, 874
    local pages, used = { {} }, 0
    for _, line in ipairs(details) do
        local _, lineCount = wrapText(line, 15, bodyWidth - 44)
        local boxHeight = math.max(40, math.min(bottom - top, lineCount * 24 + 14))
        if used > 0 and used + boxHeight > bottom - top then
            pages[#pages + 1] = {}
            used = 0
        end
        local page = pages[#pages]
        page[#page + 1] = { message = line, height = boxHeight, offset = used }
        used = used + boxHeight + 8
    end
    local current = math.max(1, math.min(data.page or 1, #pages))
    for _, entry in ipairs(pages[current]) do
        local y = top + entry.offset
        ui.card(bodyX, y, bodyWidth, entry.height, palette.surface, palette.border)
        ui.wrap(bodyX + 18, y + 6, bodyWidth - 36, entry.height - 8, entry.message, 15, palette.text)
    end
    return current, #pages
end

local function drawGoalConsole(ui, data, en)
    local lang = en and "en-US" or "zh-CN"

    -- Zone 1: Minimal Command Bar (x=28..1692, y=84..208, w=1664, h=124)
    ui.card(28, 84, 1664, 124, palette.surface, palette.borderBright)

    -- Row 1 (y=98..140): Search + Qty + Camp pill + 1-click Set & Run + Pause/Resume
    local initialSearch = data.searchDraft ~= nil and data.searchDraft or data.searchQuery or ""
    ui.searchBox(48, 98, 480, 42, initialSearch,
        i18n.t(lang, "search_prompt"), data.forceSearchText == true)
    ui.button(538, 98, 82, 42, palette.buttonPrimary, { action = "goalSearchItem" },
        i18n.t(lang, "btn_search"), 14, palette.text, palette.borderBright)

    local initialTarget = data.targetDraft ~= nil and data.targetDraft or ""
    ui.targetBox(642, 98, 150, 42, initialTarget,
        i18n.t(lang, "goal_qty"), data.forceTargetText == true)

    local campName = data.campLabel or i18n.t(lang, "goal_camp_any")
    local campText = (en and "Camp: %s >" or "据点：%s >"):format(campName)
    ui.button(812, 98, 230, 42, palette.button, { action = "goalCycleCamp" },
        campText, 14, palette.text, palette.border)

    ui.button(1064, 98, 300, 42, palette.buttonGood, { action = "goalAddAndStart" },
        i18n.t(lang, "goal_add_run"), 16, palette.text, palette.good)

    local autoRunning = data.automation == true
    local autoLabel = autoRunning and i18n.t(lang, "goal_pause_short") or i18n.t(lang, "goal_resume_short")
    local autoFill = autoRunning and palette.button or palette.buttonWarn
    local autoBorder = autoRunning and palette.borderBright or palette.warning
    ui.button(1384, 98, 288, 42, autoFill, { action = "automation" },
        autoLabel, 15, palette.text, autoBorder)

    -- Row 2 (y=154..194): Selected item summary + Paginated search results
    local hasItem = data.itemId ~= nil and data.itemId ~= ""
    ui.card(48, 154, 320, 40, palette.card, hasItem and palette.borderBright or palette.border)
    local selectedText
    if hasItem then
        local itemLabelStr = tostring(data.itemLabel or data.itemId)
        if data.selectedStock ~= nil then
            local stk = tonumber(data.selectedStock) or 0
            local mk = data.selectedCraftable ~= nil and tonumber(data.selectedCraftable) or nil
            local pnd = tonumber(data.selectedPending) or 0
            if mk ~= nil and pnd > 0 then
                selectedText = (en and "%s · %d/Mk%d/+%d" or "%s · 存%d/可造%d/产%d"):format(itemLabelStr, stk, mk, pnd)
            elseif mk ~= nil then
                selectedText = (en and "%s · %d/Mk%d" or "%s · 存%d/可造%d"):format(itemLabelStr, stk, mk)
            elseif pnd > 0 then
                selectedText = (en and "%s · %d/+%d" or "%s · 存%d/产%d"):format(itemLabelStr, stk, pnd)
            else
                selectedText = (en and "%s · %d" or "%s · 存%d"):format(itemLabelStr, stk)
            end
        else
            selectedText = itemLabelStr
        end
    else
        selectedText = (data.itemLabel and data.itemLabel ~= "" and data.itemLabel) or (en and "Pick an item →" or "请搜索或点选右侧物品 →")
    end
    ui.text(58, 163, 300, 22, selectedText, 13, hasItem and palette.accent or palette.muted)

    local candidates = data.candidates or {}
    local candPages = math.max(1, tonumber(data.candPages) or 1)
    local candPage = math.max(1, math.min(tonumber(data.candPage) or 1, candPages))
    local chipStartX, chipW, chipStride = 384, 314, 324
    if candPages > 1 then
        ui.button(378, 154, 32, 40, palette.button, { action = "goalCandPrev" },
            "‹", 16, palette.text, palette.border)
        ui.text(414, 164, 48, 22, ("%d/%d"):format(candPage, candPages), 12, palette.accent)
        ui.button(466, 154, 32, 40, palette.button, { action = "goalCandNext" },
            "›", 16, palette.text, palette.border)
        chipStartX, chipW, chipStride = 510, 282, 292
    end
    for i = 1, math.min(4, #candidates) do
        local cand = candidates[i]
        local cx = chipStartX + (i - 1) * chipStride
        local isPicked = hasItem and cand.id == data.itemId
        local chipLabel = cand.label or tostring(cand.id or "")
        if cand.stock ~= nil then
            local mk = cand.craftable ~= nil and tonumber(cand.craftable) or nil
            local pnd = tonumber(cand.pending) or 0
            if mk ~= nil then
                chipLabel = (en and "%s (%d/Mk%d)" or "%s (存%d/可造%d)"):format(chipLabel, cand.stock, mk)
            elseif pnd > 0 then
                chipLabel = (en and "%s (%d/+%d)" or "%s (存%d/产%d)"):format(chipLabel, cand.stock, pnd)
            else
                chipLabel = (en and "%s (%d)" or "%s (存%d)"):format(chipLabel, cand.stock)
            end
        end
        ui.button(cx, 154, chipW, 40, isPicked and palette.tabActive or palette.button,
            { action = "goalPickItem", id = cand.id }, chipLabel, 13, palette.text,
            isPicked and palette.borderBright or palette.border)
    end

    if data.targetError and data.targetError ~= "" then
        ui.text(48, 211, 1620, 18, data.targetError, 12, palette.danger)
    end

    -- Zone 2 Left Column (x=28..1068, y=232..916, w=1040, h=684): Spacious Production Goals
    ui.card(28, 232, 1040, 684, palette.surface, palette.border)
    ui.text(50, 248, 220, 28, i18n.t(lang, "goal_active_list"), 18, palette.text)

    local summary = data.summary or {}
    local totalCount = summary.total or #(data.rows or {})
    local activeCount = summary.active or 0
    local metCount = summary.met or 0
    local blockedCount = summary.blocked or 0
    local summaryText = (en and "Total %d · Running %d · Met %d" or "共 %d 项 · 执行中 %d · 已达标 %d"):format(
        totalCount, activeCount, metCount)
    if blockedCount > 0 then
        summaryText = summaryText .. (en and (" · Blocked %d"):format(blockedCount) or (" · 阻塞 %d"):format(blockedCount))
    end
    ui.text(280, 252, 560, 24, summaryText, 14, blockedCount > 0 and palette.danger or palette.muted)

    local rows = data.rows or {}
    local pages = math.max(1, data.pages or math.ceil(math.max(1, #rows) / 7))
    local page = math.max(1, math.min(data.page or 1, pages))
    if pages > 1 then
        ui.button(898, 244, 40, 34, palette.button, { action = "prevPage" },
            "‹", 16, palette.text, palette.border)
        ui.text(944, 250, 54, 24, ("%d/%d"):format(page, pages), 13, palette.muted)
        ui.button(1004, 244, 42, 34, palette.button, { action = "nextPage" },
            "›", 16, palette.text, palette.border)
    end
    ui.box(48, 288, 1000, 1, palette.line)

    if #rows == 0 then
        ui.wrap(120, 540, 840, 72, i18n.t(lang, "goal_empty"), 16, palette.muted)
    else
        local first = data.first or ((page - 1) * 7 + 1)
        local last = math.min(data.last or math.min(page * 7, #rows), first + 6, #rows)
        for idx = first, last do
            local row = rows[idx]
            local ry = 304 + (idx - first) * 84
            local st = row.state
            local isBlocked = (st == "blocked") or (row.blocked == true)
            local isPaused = (st == "paused") or (row.enabled == false)
            local isMet = (st == "met")
            local isSyncing = (st == "syncing")

            local stateKey = isBlocked and "goal_state_blocked"
                or (isPaused and "goal_state_paused"
                or (isMet and "goal_state_met"
                or (isSyncing and "goal_state_syncing" or "goal_state_running")))
            local stateLabel = i18n.t(lang, stateKey)
            local toneColor = isBlocked and palette.danger
                or (isMet and palette.good
                or (isPaused and palette.muted or palette.accent))
            local barColor = isBlocked and palette.barRed
                or (isMet and palette.barGreen
                or (isPaused and palette.muted or palette.barCyan))

            ui.card(48, ry, 1000, 74, isBlocked and palette.dangerBg or palette.card,
                isBlocked and palette.dangerBorder or (isMet and palette.good or palette.border))
            ui.box(48, ry, 4, 74, toneColor)

            local rowItem = row.itemLabel or row.label or tostring(row.item or row.itemId or "")
            ui.text(66, ry + 9, 340, 26, rowItem, 17, palette.text)

            local rowCamp = row.campLabel or row.camp or i18n.t(lang, "goal_camp_any")
            ui.text(416, ry + 11, 140, 22, rowCamp, 12, palette.muted)

            ui.card(566, ry + 10, 104, 24, palette.surface, toneColor)
            ui.text(574, ry + 12, 88, 20, stateLabel, 12, toneColor)

            local cur = tonumber(row.current) or 0
            local tgt = tonumber(row.target) or 0
            local pending = tonumber(row.pending) or 0
            local qtyText = pending > 0 and ("%d / %d (+%d)"):format(cur, tgt, pending) or ("%d / %d"):format(cur, tgt)
            ui.text(680, ry + 10, 186, 24, qtyText, 14, isBlocked and palette.danger or palette.accent)

            local ratio = tgt > 0 and (cur / tgt) or 0
            drawProgressBar(ui, 66, ry + 50, 800, 8, ratio, barColor)

            local toggleLabel = isPaused and (en and "Resume" or "启用") or (en and "Pause" or "暂停")
            local toggleFill = isPaused and palette.buttonPrimary or palette.button
            ui.button(882, ry + 19, 74, 36, toggleFill, { action = "goalToggle", id = row.id },
                toggleLabel, 13, palette.text, isPaused and palette.borderBright or palette.border)
            ui.button(964, ry + 19, 70, 36, palette.buttonClose, { action = "goalRemove", id = row.id },
                en and "Del" or "删除", 13, palette.text, palette.border)
        end
    end

    -- Zone 2 Right Column (x=1092..1692, y=232..916, w=600, h=684): 2 Clean Cards
    -- Card 1 — Factory Status + Dispatched Pals + Expedition (x=1092, y=232, w=600, h=368 -> y=232..600)
    local isStatusBlocked = data.blocked ~= nil and data.blocked ~= false
    local isStatusSyncing = data.status == "syncing"
    local statusText, statusColor
    if isStatusBlocked then
        statusText = en and "Needs review" or "需人工核验"
        statusColor = palette.danger
    elseif isStatusSyncing then
        statusText = en and "Syncing" or "同步中"
        statusColor = palette.accent
    elseif autoRunning then
        statusText = en and "Running" or "运行中"
        statusColor = palette.good
    else
        statusText = en and "Paused" or "已暂停"
        statusColor = palette.muted
    end

    ui.card(1092, 232, 600, 368, isStatusBlocked and palette.dangerBg or palette.hero,
        isStatusBlocked and palette.dangerBorder or palette.borderBright)
    ui.text(1112, 248, 300, 28, i18n.t(lang, "goal_status_card"), 18, palette.text)
    ui.card(1510, 246, 162, 30, palette.surface, statusColor)
    ui.text(1520, 250, 142, 22, statusText, 13, statusColor)
    ui.box(1112, 288, 560, 1, palette.line)

    ui.wrap(1112, 298, 560, 46, data.currentAction or "", 15,
        isStatusBlocked and palette.danger or palette.text)
    ui.box(1112, 350, 560, 1, palette.line)

    -- Dispatched Pals & Expedition sub-header
    ui.text(1112, 358, 146, 22, i18n.t(lang, "goal_pals_card"), 13, palette.muted)
    local expAction = data.expeditionActionKind
    if expAction == "start" then
        if data.expeditionSummary and data.expeditionSummary ~= "" then
            ui.text(1264, 358, 236, 22, data.expeditionSummary, 12, palette.accent)
        end
        ui.button(1508, 354, 164, 28,
            palette.buttonPrimary,
            { action = "runExpeditionNow" },
            i18n.t(lang, "goal_exp_run_now"),
            12, palette.text,
            palette.borderBright)
    elseif data.expeditionSummary and data.expeditionSummary ~= "" then
        ui.text(1264, 358, 408, 22, data.expeditionSummary, 12, palette.accent)
    end

    local dispatchedPals = data.dispatchedPals or {}
    if #dispatchedPals == 0 then
        ui.text(1112, 412, 560, 26, i18n.t(lang, "goal_pals_empty"), 13, palette.muted)
    else
        for i = 1, math.min(3, #dispatchedPals) do
            local pal = dispatchedPals[i]
            local py = 392 + (i - 1) * 44
            local isGather = (pal.kind == "gather" or pal.kind == "gathering" or pal.kind == "mining")
            local stripeColor = isGather and palette.accent or palette.good
            ui.card(1112, py, 560, 38, palette.card, palette.border)
            ui.box(1112, py, 4, 38, stripeColor)

            ui.text(1124, py + 8, 136, 22, tostring(pal.name or ""), 13, palette.text)

            local targetParts = {}
            if pal.target and pal.target ~= "" then targetParts[#targetParts + 1] = tostring(pal.target) end
            if pal.suitLabel and pal.suitLabel ~= "" then
                local sLbl = tostring(pal.suitLabel)
                local rankNum = tonumber(pal.rank)
                if rankNum and rankNum > 0 and not sLbl:find("Lv%.", 1) then
                    sLbl = sLbl .. "Lv." .. tostring(math.floor(rankNum))
                end
                targetParts[#targetParts + 1] = sLbl
            end
            ui.text(1266, py + 8, 230, 22, table.concat(targetParts, " · "), 12, palette.accent)

            local sanNum = tonumber(pal.sanity)
            local sanParts = {}
            if sanNum then sanParts[#sanParts + 1] = ("SAN %d%%"):format(math.floor(sanNum + 0.5)) end
            if pal.stateLabel and pal.stateLabel ~= "" then sanParts[#sanParts + 1] = tostring(pal.stateLabel) end
            local sanColor = (sanNum and sanNum < 50) and palette.danger or palette.good
            ui.text(1502, py + 8, 160, 22, table.concat(sanParts, " · "), 12, sanColor)
        end
    end

    -- Card 1 Footer: status note + compact Auto-Expedition & Auto-Pal toggles
    ui.box(1112, 532, 560, 1, palette.line)
    if data.palPlanNote and data.palPlanNote ~= "" then
        ui.wrap(1112, 544, 236, 40, data.palPlanNote, 12, palette.muted)
    end
    local expAutoOn = data.autoExpedition == true
    ui.button(1356, 546, 146, 36,
        expAutoOn and palette.buttonGood or palette.button,
        { action = "toggleAutoExpedition" },
        i18n.t(lang, expAutoOn and "goal_exp_auto_on" or "goal_exp_auto_off"),
        12, palette.text,
        expAutoOn and palette.good or palette.border)
    local palAutoOn = data.palAutoDispatch ~= false
    ui.button(1510, 546, 162, 36,
        palAutoOn and palette.buttonGood or palette.button,
        { action = "togglePalAutoDispatch" },
        i18n.t(lang, palAutoOn and "goal_pal_auto_on" or "goal_pal_auto_off"),
        12, palette.text,
        palAutoOn and palette.good or palette.border)

    -- Card 2 — Alert Red Exceptions (x=1092, y=620, w=600, h=296 -> y=620..916)
    local exceptions = data.exceptions or {}
    local hasAlerts = (#exceptions > 0) or (data.needsReview == true)
    ui.card(1092, 620, 600, 296, palette.surface, hasAlerts and palette.danger or palette.border)
    ui.text(1112, 634, 280, 26, i18n.t(lang, "goal_alert_card"), 17,
        hasAlerts and palette.danger or palette.text)
    if #exceptions > 0 then
        ui.text(1404, 638, 268, 20,
            en and "Click any alert to trace & retry" or "点击任意项查看原因与解决路径",
            12, palette.muted)
    end
    ui.box(1112, 668, 560, 1, palette.line)

    if #exceptions == 0 then
        ui.card(1112, 688, 560, 76, palette.card, palette.good)
        ui.box(1112, 688, 4, 76, palette.good)
        ui.text(1132, 702, 524, 24,
            en and "✓ All systems nominal · No action needed" or "✓ 系统运行正常 · 无需人工干预",
            15, palette.good)
        ui.text(1132, 732, 524, 20,
            en and "Production and maintenance run automatically." or "生产与库存维持正在后台自主运行。",
            12, palette.muted)
    else
        local maxExc = (data.needsReview == true) and 3 or 4
        for i = 1, math.min(maxExc, #exceptions) do
            local exc = exceptions[i]
            local ey = 680 + (i - 1) * 46
            ui.button(1112, ey, 560, 40, palette.dangerBg,
                { action = "inspectException", index = i },
                "", 13, palette.text, palette.dangerBorder)
            ui.box(1112, ey, 4, 40, palette.danger)
            ui.text(1126, ey + 9, 174, 22, exc.title or exc.code or "", 13, palette.danger)
            ui.text(1308, ey + 9, 336, 22, exc.detail or "", 13, palette.text)
            ui.text(1650, ey + 9, 18, 22, "›", 15, palette.danger)
        end
    end

    if data.needsReview == true then
        ui.button(1112, 860, 560, 38, palette.dangerBg, { action = "reviewOrders" },
            en and "Review pending orders ▸" or "前往核验订单 ▸", 15, palette.text, palette.dangerBorder)
    end

    -- Exception Trace & Resolution Modal Overlay (zero ClearChildren, blocks background clicks)
    if type(data.selectedException) == "table" then
        local exc = data.selectedException
        if ui.beginModalOverlay then ui.beginModalOverlay() end
        ui.box(0, 0, width, height, color(4, 9, 16, 0.78), 0)
        ui.card(360, 150, 1000, 640, palette.header, palette.danger)
        ui.box(360, 150, 1000, 4, palette.danger)

        ui.text(388, 170, 880, 32, i18n.t(lang, "goal_exc_detail_title"), 20, palette.danger)
        ui.button(1296, 168, 44, 34, palette.buttonClose, { action = "closeExceptionDetail" },
            "✕", 16, palette.text, palette.borderBright)
        ui.box(384, 214, 952, 1, palette.line)

        -- Section 1: Blocked Goal / Order Summary
        ui.card(384, 228, 952, 112, palette.dangerBg, palette.dangerBorder)
        ui.box(384, 228, 5, 112, palette.danger)
        ui.text(404, 240, 912, 28, tostring(exc.title or exc.code or ""), 18, palette.danger)
        ui.wrap(404, 274, 912, 58, tostring(exc.orderSummary or exc.detail or ""), 14, palette.text)

        -- Section 2: Full Root Cause & Diagnostics
        ui.card(384, 354, 952, 164, palette.surface, palette.border)
        ui.text(404, 366, 912, 24,
            en and "Full Root Cause & Live Diagnostics" or "完整异常原因与现场诊断", 15, palette.accent)
        ui.wrap(404, 396, 912, 114, tostring(exc.cause or exc.detail or ""), 14, palette.text)

        -- Section 3: Recommended Resolution Path
        ui.card(384, 532, 952, 170, palette.surface, palette.border)
        ui.text(404, 544, 912, 24,
            en and "Recommended Resolution Path" or "建议解决路径", 15, palette.good)
        local stepLines = {}
        if type(exc.steps) == "table" and #exc.steps > 0 then
            for sIdx, step in ipairs(exc.steps) do
                stepLines[#stepLines + 1] = ("%d. %s"):format(sIdx, tostring(step))
            end
        else
            stepLines[1] = en and "1. Inspect stock, base stations, and Pal assignments."
                or "1. 请检查对应据点的材料库存、生产设备与帕鲁派工状态。"
        end
        ui.wrap(404, 574, 912, 120, table.concat(stepLines, "\n"), 14, palette.text)

        -- Footer Action Buttons
        ui.button(384, 720, 206, 42, palette.buttonGood, { action = "retryException" },
            en and "↻ Re-plan & Retry" or "↻ 立即重规划并重试", 14, palette.text, palette.good)
        ui.button(602, 720, 156, 42, palette.buttonPrimary, { action = "viewReview", section = "production" },
            en and "Production" or "查看生产作业", 14, palette.text, palette.borderBright)
        ui.button(770, 720, 156, 42, palette.button, { action = "viewReview", section = "logistics" },
            en and "Transfers" or "查看据点调拨", 14, palette.text, palette.border)
        ui.button(938, 720, 156, 42, palette.button, { action = "openAdvisorFromException" },
            en and "Pal Advisor" or "帕鲁顾问诊断", 14, palette.text, palette.border)
        ui.button(1206, 720, 130, 42, palette.buttonClose, { action = "closeExceptionDetail" },
            en and "Close" or "关闭", 14, palette.text, palette.borderBright)
    end
end

function M.show(context, view)
    showGeneration = showGeneration + 1
    local root = findRoot(context)
    local tree, canvas, children, usedFastPass
    local opening = not game.valid(root)
    if not opening then
        tree = root.WidgetTree
        canvas = tree.RootWidget
        children, usedFastPass = resolveCanvasChildren(canvas)
        if editPanelPath then
            local oldOverlay = resolveChild(children, usedFastPass, editPanelPath)
            if game.valid(oldOverlay) then
                pcall(function() oldOverlay:SetVisibility(1) end)
                pcall(function() oldOverlay:RemoveFromParent() end)
            end
            editPath, editPanelPath = nil, nil
        end
    else
        rootPath = nil
        borderPool = {}
        buttonPool = {}
        labelPool = {}
        slotState = {}
        searchBoxPath, targetBoxPath = nil, nil
        searchBoxActive, targetBoxActive = false, false
        editPath, editPanelPath = nil, nil

        root = construct("UserWidget", context.pc)
        tree = construct("WidgetTree", root)
        root.WidgetTree = tree
        canvas = construct("CanvasPanel", tree)
        tree.RootWidget = canvas
        makeFocusable(root)
        root:SetVisibility(0)
        canvas:SetVisibility(0)
        children, usedFastPass = {}, true
    end

    hitTargets = {}
    excModalActive = false
    local borderUsed, buttonUsed, labelUsed = 0, 0, 0
    local zOrder = 0
    local usedSearchBox, usedTargetBox = false, false

    local function acquireBorder(x, y, w, h, fill, visibility)
        borderUsed = borderUsed + 1
        zOrder = zOrder + 1
        local vis = visibility or 3
        local path = borderPool[borderUsed]
        local widget = path and resolveChild(children, usedFastPass, path) or nil
        local slot
        if not game.valid(widget) then
            if path then slotState[path] = nil end
            widget = construct("Border", tree)
            slot = attachToCanvas(canvas, widget)
            path = fullPath(widget)
            borderPool[borderUsed] = path
            if path then slotState[path] = {} end
        else
            slot = getCanvasSlot(widget)
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        applyLayout(slot, st, x, y, w, h, zOrder)
        if not sameColor(st.fill, fill) then
            widget:SetBrushColor(fill)
            st.fill = fill
        end
        if st.vis ~= vis then
            widget:SetVisibility(vis)
            st.vis = vis
        end
        return widget
    end

    local function acquireCard(x, y, w, h, fill, borderColor)
        acquireBorder(x, y, w, h, borderColor or palette.border, 3)
        if w > 2 and h > 2 then
            acquireBorder(x + 1, y + 1, w - 2, h - 2, fill or palette.surface, 3)
        end
    end

    local function acquireLabel(x, y, w, h, value, size, fill, wrap)
        labelUsed = labelUsed + 1
        zOrder = zOrder + 1
        local wrapBool = (wrap == true)
        local rawText = tostring(value)
        local displayText = wrapBool and select(1, wrapText(rawText, size, math.max(40, w - 8))) or rawText
        local targetOverflow = wrapBool and 0 or 1 -- 0 = Clip, 1 = Ellipsis
        local path = labelPool[labelUsed]
        local widget = path and resolveChild(children, usedFastPass, path) or nil
        local slot
        local isNew = false
        if not game.valid(widget) then
            if path then slotState[path] = nil end
            widget = construct("TextBlock", tree)
            slot = attachToCanvas(canvas, widget)
            path = fullPath(widget)
            labelPool[labelUsed] = path
            if path then slotState[path] = {} end
            isNew = true
        else
            slot = getCanvasSlot(widget)
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        applyLayout(slot, st, x, y, w, h, zOrder)
        if isNew then
            -- Explicit \n breaks from wrapText() handle wrapping; keep WrapTextAt=0 & AutoWrapText=false once on
            -- creation so STextBlock never bakes a stale narrow wrap width across pooled reuse!
            pcall(function()
                if widget.SetClipping then widget:SetClipping(1) end -- ClipToBounds
                if widget.SetAutoWrapText then widget:SetAutoWrapText(false) end
                widget.WrapTextAt = 0
            end)
        end
        if st.fontSize ~= size then
            local font = widget.Font
            font.Size = size
            widget:SetFont(font)
            st.fontSize = size
        end
        if not sameColor(st.textFill, fill) then
            widget:SetColorAndOpacity({ SpecifiedColor = fill, ColorUseRule = 0 })
            st.textFill = fill
        end
        if st.text ~= displayText then
            widget:SetText(FText(displayText))
            st.text = displayText
        end
        if st.overflow ~= targetOverflow then
            pcall(function()
                if widget.SetTextOverflowPolicy then widget:SetTextOverflowPolicy(targetOverflow) end
            end)
            st.overflow = targetOverflow
        end
        if st.vis ~= 3 then
            widget:SetVisibility(3) -- HitTestInvisible so clicks reach underlying UButton
            st.vis = 3
        end
        return widget
    end

    local function acquireButton(x, y, w, h, fill, action, textValue, textSize, textFill, borderColor)
        if borderColor then
            local bx = math.max(0, x - 1)
            local by = math.max(0, y - 1)
            acquireBorder(bx, by, math.min(width, x + w + 1) - bx, math.min(height, y + h + 1) - by, borderColor, 3)
        end
        buttonUsed = buttonUsed + 1
        zOrder = zOrder + 1
        local path = buttonPool[buttonUsed]
        local widget = path and resolveChild(children, usedFastPass, path) or nil
        local slot
        local isNew = false
        if not game.valid(widget) then
            if path then slotState[path] = nil end
            widget = construct("Button", tree)
            slot = attachToCanvas(canvas, widget)
            path = fullPath(widget)
            buttonPool[buttonUsed] = path
            if path then slotState[path] = {} end
            isNew = true
        else
            slot = getCanvasSlot(widget)
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        applyLayout(slot, st, x, y, w, h, zOrder)
        if isNew then
            pcall(function()
                if widget.SetColorAndOpacity then widget:SetColorAndOpacity(palette.white) end
            end)
        end
        if not sameColor(st.fill, fill) then
            pcall(function()
                if widget.SetBackgroundColor then widget:SetBackgroundColor(fill) end
            end)
            st.fill = fill
        end
        if st.vis ~= 0 then
            widget:SetVisibility(0) -- Visible interactive UButton
            st.vis = 0
        end
        if path and action then
            hitTargets[#hitTargets + 1] = { path = path, action = action, modal = false }
        end
        if textValue and textValue ~= "" then
            local sz = textSize or 14
            local ty = y + math.max(2, math.floor((h - (sz + 8)) / 2))
            acquireLabel(x + 8, ty, math.max(12, w - 16), math.max(20, h - 4), tostring(textValue), sz, textFill or palette.text, false)
        end
        return widget
    end

    local function acquirePersistentTextBox(kind, x, y, w, h, initial, hint, forceText)
        zOrder = zOrder + 1
        local isSearch = (kind == "search")
        local path = isSearch and searchBoxPath or targetBoxPath
        local box = path and resolveChild(children, usedFastPass, path) or nil
        local slot
        local isNew = false
        local desired = tostring(initial or "")
        if not game.valid(box) then
            if path then slotState[path] = nil end
            box = construct("EditableTextBox", tree)
            slot = attachToCanvas(canvas, box)
            path = fullPath(box)
            if isSearch then searchBoxPath = path else targetBoxPath = path end
            if path then slotState[path] = {} end
            isNew = true
        else
            slot = getCanvasSlot(box)
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        applyLayout(slot, st, x, y, w, h, zOrder)
        if isNew then
            box:SetIsReadOnly(false)
            box:SetForegroundColor(palette.darkText)
            styleTextBox(box, 15)
            box.SelectAllTextWhenFocused = true
            box:SetText(FText(desired))
        else
            -- IME protection: never overwrite live text while focused unless explicitly forced
            if forceText or not hasKeyboardFocus(box) then
                if readBoxTextObj(box) ~= desired then
                    box:SetText(FText(desired))
                end
            end
        end
        if hint and st.hint ~= hint then
            pcall(function()
                if box.SetHintText then box:SetHintText(FText(hint)) end
            end)
            st.hint = hint
        end
        if st.vis ~= 0 then
            box:SetVisibility(0)
            st.vis = 0
        end
        if isSearch then usedSearchBox = true else usedTargetBox = true end
        return box, path
    end

    local ui = {}
    function ui.box(x, y, w, h, fill, vis) return acquireBorder(x, y, w, h, fill, vis) end
    function ui.card(x, y, w, h, fill, bc) return acquireCard(x, y, w, h, fill, bc) end
    function ui.text(x, y, w, h, value, size, fill)
        if value ~= nil and value ~= "" then
            return acquireLabel(x, y, w, h, tostring(value), size, fill or palette.text, false)
        end
    end
    function ui.wrap(x, y, w, h, value, size, fill)
        if value ~= nil and value ~= "" then
            return acquireLabel(x, y, w, h, tostring(value), size, fill or palette.text, true)
        end
    end
    function ui.button(x, y, w, h, fill, action, textValue, textSize, textFill, bc)
        return acquireButton(x, y, w, h, fill, action, textValue, textSize, textFill, bc)
    end
    function ui.searchBox(x, y, w, h, initial, hint, forceText)
        return acquirePersistentTextBox("search", x, y, w, h, initial, hint, forceText)
    end
    function ui.targetBox(x, y, w, h, initial, hint, forceText)
        return acquirePersistentTextBox("target", x, y, w, h, initial, hint, forceText)
    end
    function ui.beginModalOverlay()
        hitTargets = {}
        excModalActive = true
    end

    local lang = view.lang or "zh-CN"
    local en = lang == "en-US"
    local data = view.content or {}
    local section = view.section
    local isGoalConsole = (section == "goal_console")

    -- Outer translucent cyan sci-fi window shell (no complex background artwork)
    ui.box(0, 0, width, height, palette.background, 0)
    ui.box(0, 0, width, 2, palette.frameGlow)
    ui.box(0, height - 2, width, 2, palette.frameGlow)
    ui.box(0, 0, 2, height, palette.frameGlow)
    ui.box(width - 2, 0, 2, height, palette.frameGlow)

    -- Header bar
    ui.box(2, 2, width - 4, 66, palette.header)
    ui.box(2, 68, width - 4, 1, palette.borderBright)
    if isGoalConsole then
        ui.text(28, 16, 620, 36, view.title or i18n.t(lang, "goal_console_title"), 24, palette.text)

        ui.button(width - 384, 14, 104, 40, palette.button, { action = "manualRefresh" },
            en and "↻ Sync" or "↻ 刷新", 14, palette.text, palette.border)
        ui.button(width - 268, 14, 132, 40, palette.buttonPrimary, { action = "enterAdvanced" },
            i18n.t(lang, "goal_advanced_btn"), 14, palette.text, palette.borderBright)
        ui.button(width - 124, 14, 96, 40, palette.buttonClose, { action = "close" },
            en and "✕ Close" or "✕ 关闭", 14, palette.text, palette.borderBright)
    else
        ui.text(28, 16, 480, 36, view.title or "帕鲁工业总控", 24, palette.text)

        ui.button(width - 420, 14, 140, 40, palette.buttonPrimary, { action = "enterConsole" },
            i18n.t(lang, "goal_back_console"), 14, palette.text, palette.borderBright)
        ui.button(width - 268, 14, 132, 40, palette.button, { action = "manualRefresh" },
            en and "↻ Sync" or "↻ 刷新", 14, palette.text, palette.border)
        ui.button(width - 124, 14, 96, 40, palette.buttonClose, { action = "close" },
            en and "✕ Close" or "✕ 关闭", 14, palette.text, palette.borderBright)
    end

    local page, pages = data.page or 1, data.pages or 1
    if isGoalConsole then
        drawGoalConsole(ui, data, en)
    else
        -- Left Navigation Rail (glowing cyan active pill matching mockup)
        ui.box(2, 75, 236, height - 77, palette.sidebar)
        ui.box(238, 75, 1, height - 77, palette.line)
        for index, tab in ipairs(view.tabs or {}) do
            local y = 96 + (index - 1) * 68
            local active = tab.id == section
            ui.button(18, y, 202, 54, active and palette.tabActive or palette.tabIdle,
                { action = "tab", section = tab.id }, tab.label, 16, palette.text,
                active and palette.borderBright or palette.line)
        end

        -- Body section
        if section ~= "overview" then
            ui.text(bodyX, 88, bodyWidth, 38, data.heading, 23, palette.text)
        end
        if section == "overview" then drawHome(ui, data, en)
        elseif section == "inventory" then drawInventory(ui, data, en)
        elseif section == "production" then page, pages = drawOrders(ui, data, en)
        elseif section == "logistics" then page, pages = drawTransfers(ui, data, en)
        elseif section == "settings" then drawSettings(ui, data, en)
        elseif section == "history" then drawHistory(ui, data, en)
        elseif section == "advisor" then page, pages = drawAdvisor(ui, data, en) end

        -- Minimal bottom pagination bar (only when multi-page)
        if pages > 1 then
            ui.button(width - 334, height - 54, 104, 38, palette.button, { action = "page", step = -1 },
                en and "Prev" or "上一页", 14, palette.text, palette.border)
            ui.text(width - 220, height - 46, 84, 24, ("%d / %d"):format(page, pages), 14, palette.muted)
            ui.button(width - 128, height - 54, 100, 38, palette.button, { action = "page", step = 1 },
                en and "Next" or "下一页", 14, palette.text, palette.border)
        end
    end

    -- Collapse unused pooled slots instead of calling ClearChildren()
    for i = borderUsed + 1, #borderPool do
        local path = borderPool[i]
        collapseWidget(resolveChild(children, usedFastPass, path), path)
    end
    for i = buttonUsed + 1, #buttonPool do
        local path = buttonPool[i]
        collapseWidget(resolveChild(children, usedFastPass, path), path)
    end
    for i = labelUsed + 1, #labelPool do
        local path = labelPool[i]
        collapseWidget(resolveChild(children, usedFastPass, path), path)
    end
    searchBoxActive = usedSearchBox
    if not usedSearchBox and searchBoxPath then
        collapseTextBox(resolveChild(children, usedFastPass, searchBoxPath), searchBoxPath, root)
    end
    targetBoxActive = usedTargetBox
    if not usedTargetBox and targetBoxPath then
        collapseTextBox(resolveChild(children, usedFastPass, targetBoxPath), targetBoxPath, root)
    end

    rootPath = assert(fullPath(root))
    if opening then
        root:AddToViewport(8900)
        captureInput(context, root, true)
    elseif not inputCaptured then
        captureInput(context, root, false)
    end
    if section == "advisor" or section == "production" or section == "logistics" then
        return page
    end
    return nil
end

return M
