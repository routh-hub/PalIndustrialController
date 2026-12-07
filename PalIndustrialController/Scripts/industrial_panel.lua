local game = require("industrial_game")
local i18n = require("industrial_i18n")
local M = {}

local rootPath
local rootRef = nil
local customTimerScheduler = nil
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
local buttonChildIdx = {}
local searchBoxChildIdx = nil
local buttonPressLatched = false
local slotState = {}
local hitTargets = {}
local searchBoxPath, targetBoxPath = nil, nil
local searchBoxActive, targetBoxActive = false, false
local searchBoxFocused = false
local searchBoxClickGraceUntil = 0
local frameCacheActive = false
local frameCanvas = nil
local modalOverlayActive = false

local width, height = 1720, 940

local function color(r, g, b, alpha)
    return { R = r / 255, G = g / 255, B = b / 255, A = alpha or 1 }
end

local function sameColor(a, b)
    if a == b then return true end
    if not a or not b then return false end
    return a.R == b.R and a.G == b.G and a.B == b.B and a.A == b.A
end

-- Palworld translucent ice-cyan sci-fi HUD palette (no background artwork)
local palette = {
    frameGlow = color(44, 206, 232, 0.90),
    background = color(11, 34, 54, 0.88),
    header = color(12, 44, 70, 0.94),
    surface = color(15, 48, 74, 0.86),
    card = color(18, 56, 86, 0.90),
    hero = color(19, 64, 96, 0.92),
    tabActive = color(18, 174, 212, 0.96),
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

-- Static zero-closure pcall helpers (avoid per-call Lua closure allocations on hot UMG paths)
local function callFNameAdd(name, flag)
    return FName(name, flag)
end

local function setFocusableProp(root)
    root.bIsFocusable = true
end

local function callSetIsFocusable(root)
    root:SetIsFocusable(true)
end

local function callGetFullName(object)
    return object.GetFullName and object:GetFullName()
end

local function callEntryGet(entry)
    return entry:get()
end

local function callGetAllWidgets(lib, pc, found, cls)
    lib:GetAllWidgetsOfClass(pc, found, cls, true)
end

local function callGetChildrenCount(panelWidget)
    return panelWidget:GetChildrenCount()
end

local function callGetChildAt(panelWidget, idx)
    return panelWidget:GetChildAt(idx)
end

local function readRootWidget(root)
    return root.WidgetTree and root.WidgetTree.RootWidget
end

local function readWidgetSlot(widget)
    return widget.Slot
end

local function callSlotAsCanvasSlot(layoutLib, widget)
    return layoutLib:SlotAsCanvasSlot(widget)
end

local function callReadBoxText(box)
    return box:GetText():ToString()
end

local function callHasKeyboardFocus(widget)
    if widget.HasKeyboardFocus then return widget:HasKeyboardFocus() == true end
    return false
end

local function callIsWidgetHovered(widget)
    if widget.IsHovered then return widget:IsHovered() == true end
    return false
end

local function callSetKeyboardFocus(widget)
    widget:SetKeyboardFocus()
end

local function callSetUserFocus(root, pc)
    root:SetUserFocus(pc)
end

local function callSetVisibility(widget, vis)
    widget:SetVisibility(vis)
end

local function callRemoveFromParent(widget)
    widget:RemoveFromParent()
end

local function callSetEnableCommonUIInput(palUi, pc, flag, enabled)
    palUi:SetEnableCommonUIInput(pc, flag, enabled)
end

local function readPlayerHud(pc)
    local h = pc.MyHUD
    if game.valid(h) then return h end
    if pc.GetHUD then return pc:GetHUD() end
    return nil
end

local function callIsAnyOverlayUIActive(hud)
    return hud:IsAnyOverlayUIActive()
end

local function callGetPawn(pc)
    return pc:K2_GetPawn()
end

local function callGetDefaultPlayerCharacter(pc)
    return pc:GetDefaultPlayerCharacter()
end

local function callSetIgnoreMoveInput(pc, on)
    pc:SetIgnoreMoveInput(on)
end

local function callSetIgnoreLookInput(pc, on)
    pc:SetIgnoreLookInput(on)
end

local function callDisableInput(target, pc)
    if target.DisableInput then target:DisableInput(pc) end
end

local function callEnableInput(target, pc)
    if target.EnableInput then target:EnableInput(pc) end
end

local function callSetDisableInputFlag(pc, flag, on)
    if pc.SetDisableInputFlag then pc:SetDisableInputFlag(flag, on) end
end

local function callSetDisablePlayerInput(pawn, flag, on)
    if pawn.SetDisablePlayerInput then pawn:SetDisablePlayerInput(flag, on) end
end

local function callSetInputModeUIOnlyEx(lib, pc, focusWidget, flush)
    lib:SetInputMode_UIOnlyEx(pc, focusWidget, 0, flush)
end

local function callSetInputModeGameOnly(lib, pc, flush)
    lib:SetInputMode_GameOnly(pc, flush)
end

local function callSetFocusToGameViewport(lib)
    lib:SetFocusToGameViewport()
end

local function callSetInputModeGameAndUIEx5(lib, pc, focusWidget, flush)
    lib:SetInputMode_GameAndUIEx(pc, focusWidget, 0, false, flush == true)
end

local function callSetInputModeGameAndUIEx4(lib, pc, focusWidget)
    lib:SetInputMode_GameAndUIEx(pc, focusWidget, 0, false)
end

local function applyGameAndUIInputMode(lib, pc, focusWidget, flush)
    if not game.valid(lib) or not game.valid(pc) then return false end
    if lib.SetInputMode_GameAndUIEx then
        local ok = pcall(callSetInputModeGameAndUIEx5, lib, pc, focusWidget, flush == true)
        if not ok then
            ok = pcall(callSetInputModeGameAndUIEx4, lib, pc, focusWidget)
        end
        if ok then return true end
    end
    if lib.SetInputMode_UIOnlyEx then
        return pcall(callSetInputModeUIOnlyEx, lib, pc, focusWidget, flush == true)
    end
    return false
end

local function callIsButtonPressed(widget)
    if widget.IsPressed then return widget:IsPressed() == true end
    return false
end

local function queryButtonHitState(widget)
    local p = widget.IsPressed and widget:IsPressed() == true or false
    local h = widget.IsHovered and widget:IsHovered() == true or false
    return p, h
end

local function applyTextBoxStyle(box, fontSize)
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
end

local function initLabelWidget(widget)
    if widget.SetClipping then widget:SetClipping(1) end -- ClipToBounds
    if widget.SetAutoWrapText then widget:SetAutoWrapText(false) end
    widget.WrapTextAt = 0
end

local function callSetTextOverflowPolicy(widget, policy)
    if widget.SetTextOverflowPolicy then widget:SetTextOverflowPolicy(policy) end
end

local function callSetColorAndOpacity(widget, colorVal)
    if widget.SetColorAndOpacity then widget:SetColorAndOpacity(colorVal) end
end

local function callSetBackgroundColor(widget, fill)
    if widget.SetBackgroundColor then widget:SetBackgroundColor(fill) end
end

local function callSetHintText(box, hint)
    if box.SetHintText then box:SetHintText(FText(hint)) end
end

local function getFlagName()
    if cachedFlagName ~= nil and cachedFlagMaker == FName then
        return cachedFlagName
    end
    cachedFlagMaker = FName
    local ok, name = pcall(callFNameAdd, "PalIndustrialController", EFindName and EFindName.FNAME_Add or 1)
    if not ok or name == nil then
        ok, name = pcall(FName, "PalIndustrialController")
    end
    if ok and name ~= nil then
        cachedFlagName = name
        return name
    end
    return nil
end

function M.setTimerScheduler(fn)
    customTimerScheduler = type(fn) == "function" and fn or nil
end

local function canScheduleDelayed()
    return (customTimerScheduler ~= nil) or (ExecuteWithDelay ~= nil and ExecuteInGameThread ~= nil)
end

local function scheduleDelayedGameThread(delayMs, fn)
    if type(fn) ~= "function" then return false end
    if customTimerScheduler ~= nil then
        return pcall(customTimerScheduler, delayMs, fn)
    end
    if ExecuteWithDelay ~= nil and ExecuteInGameThread ~= nil then
        return pcall(ExecuteWithDelay, delayMs, function()
            ExecuteInGameThread(fn)
        end)
    end
    return false
end

function M.resetCaches()
    closeGeneration = closeGeneration + 1
    showGeneration = showGeneration + 1
    rootRef = nil
    buttonChildIdx = {}
    searchBoxChildIdx = nil
    buttonPressLatched = false
    scriptCache = {}
    scriptCacheFinder = nil
    cachedFlagName = nil
    cachedFlagMaker = nil
    slotState = {}
    searchBoxFocused = false
    searchBoxClickGraceUntil = 0
    frameCacheActive = false
    frameCanvas = nil
end

function M.beginHandleFrame()
    frameCacheActive = true
    frameCanvas = nil
end

function M.endHandleFrame()
    frameCacheActive = false
    frameCanvas = nil
end

local function makeFocusable(root)
    if not game.valid(root) then return end
    pcall(setFocusableProp, root)
    if type(root.SetIsFocusable) == "function" then
        pcall(callSetIsFocusable, root)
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
    local ok, name = pcall(callGetFullName, object)
    return ok and type(name) == "string" and name:match("%s(.+)$") or nil
end

local function extractWidget(entry)
    if not entry then return nil end
    if type(entry) == "userdata" and entry.get then
        local ok, inner = pcall(callEntryGet, entry)
        if ok and inner then return inner end
    end
    return entry
end

local function findRootInList(list, targetPath)
    if type(list) == "userdata" and list.ForEach then
        local matched = nil
        list:ForEach(function(_, elem)
            if matched then return end
            local w = extractWidget(elem)
            if game.valid(w) and fullPath(w) == targetPath then
                matched = w
            end
        end)
        return matched
    end
    local n = #list
    for i = 1, n do
        local w = extractWidget(list[i])
        if game.valid(w) and fullPath(w) == targetPath then
            return w
        end
    end
    return nil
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
            local ok = pcall(callGetAllWidgets, lib, pc, found, cls)
            if ok then
                local list = found.FoundWidgets or found
                local okIter, matched = pcall(findRootInList, list, rootPath)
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

local function scanPanelChildren(panelWidget, byPath, byIdx)
    if not game.valid(panelWidget) or not panelWidget.GetChildrenCount or not panelWidget.GetChildAt then
        return false
    end
    local okCount, count = pcall(callGetChildrenCount, panelWidget)
    if not okCount or type(count) ~= "number" then return false end
    for i = 0, count - 1 do
        local okChild, child = pcall(callGetChildAt, panelWidget, i)
        if okChild and game.valid(child) then
            local path = fullPath(child)
            if path then
                byPath[path] = child
                if byIdx then byIdx[path] = i end
            end
        end
    end
    return true
end

local function readRootCanvas(root)
    if not game.valid(root) then return nil end
    local okCanvas, canvas = pcall(readRootWidget, root)
    if okCanvas and game.valid(canvas) then return canvas end
    return nil
end

local function resolveRootAndCanvasFast(context)
    if not rootPath then return nil, nil end
    local root = nil
    if game.valid(rootRef) and fullPath(rootRef) == rootPath then
        root = rootRef
    else
        root = findRoot(context)
        rootRef = game.valid(root) and root or nil
    end
    if not game.valid(root) then return nil, nil end
    local canvas = readRootCanvas(root)
    if not game.valid(canvas) then return root, nil end
    return root, canvas
end

local function resolveCanvasChildren(canvas)
    local byPath = {}
    local usedFastPass = scanPanelChildren(canvas, byPath)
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
    if frameCacheActive and frameCanvas and game.valid(frameCanvas.root) and game.valid(frameCanvas.canvas) then
        return frameCanvas.root, frameCanvas.canvas, frameCanvas.children, frameCanvas.usedFastPass
    end
    local root = findRoot(context)
    if not game.valid(root) then
        frameCanvas = nil
        return nil, nil, nil, false
    end
    local okCanvas, canvas = pcall(readRootWidget, root)
    if not okCanvas or not game.valid(canvas) then
        frameCanvas = nil
        return root, nil, nil, false
    end
    local children, usedFastPass = resolveCanvasChildren(canvas)
    if frameCacheActive then
        frameCanvas = { root = root, canvas = canvas, children = children, usedFastPass = usedFastPass }
    end
    return root, canvas, children, usedFastPass
end

local function validSlot(slot)
    if not slot then return false end
    if type(slot) == "table" then return slot.SetPosition ~= nil end
    return game.valid(slot)
end

local function hasValidDirectSlot(widget)
    local ok, slot = pcall(readWidgetSlot, widget)
    return ok and validSlot(slot)
end

local function attachToCanvas(canvas, widget)
    local slot = canvas:AddChildToCanvas(widget)
    if validSlot(slot) then
        if type(widget) == "table" and widget.Slot == nil then
            widget.Slot = slot
        end
        slot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
        local childIdx = nil
        if canvas.GetChildrenCount then
            local okCount, count = pcall(callGetChildrenCount, canvas)
            if okCount and type(count) == "number" and count >= 1 then
                childIdx = count - 1
            end
        end
        return slot, childIdx
    end
    return nil, nil
end

local function getCanvasSlot(widget)
    if not game.valid(widget) then return nil end
    local ok, slot = pcall(readWidgetSlot, widget)
    if ok and validSlot(slot) then return slot end
    local layoutLib = cachedScriptObject("/Script/UMG.Default__WidgetLayoutLibrary")
    if game.valid(layoutLib) and layoutLib.SlotAsCanvasSlot then
        local ok2, cSlot = pcall(callSlotAsCanvasSlot, layoutLib, widget)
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

local function wrapTextUtf8(normalized, size, maxWidth, lines)
    for paragraph in (normalized .. "\n"):gmatch("(.-)\n") do
        if paragraph == "" then
            lines[#lines + 1] = ""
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
                        lines[#lines + 1] = (table.concat(head):gsub("%s+$", ""))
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
                        lines[#lines + 1] = (table.concat(head):gsub("%s+$", ""))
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
                lines[#lines + 1] = (table.concat(tail):gsub("%s+$", ""))
            end
        end
    end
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
    local ok = pcall(wrapTextUtf8, normalized, size, maxWidth, lines)

    if not ok then
        lines = {}
        local estCharW = math.max(6, size * 1.35 * 0.72)
        local charsPerLine = math.max(8, math.floor(maxWidth / estCharW))
        for paragraph in (normalized .. "\n"):gmatch("(.-)\n") do
            if paragraph == "" then
                lines[#lines + 1] = ""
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
                    lines[#lines + 1] = paragraph:sub(idx, endIdx)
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
    local ok, text = pcall(callReadBoxText, box)
    if ok then return text end
    return nil
end

local function hasKeyboardFocus(widget)
    if not game.valid(widget) then return false end
    local ok, focused = pcall(callHasKeyboardFocus, widget)
    return ok and focused == true
end

local function queryDeferredButtonHit(btn, box)
    if btn.IsPressed and btn:IsPressed() == true then return true end
    if btn.IsHovered and btn:IsHovered() == true then
        return (not game.valid(box)) or (not hasKeyboardFocus(box))
    end
    return false
end

local function isWidgetHoveredObj(widget)
    if not game.valid(widget) then return false end
    local ok, hovered = pcall(callIsWidgetHovered, widget)
    return ok and hovered == true
end

local function collapseWidget(widget, path)
    if not game.valid(widget) then return end
    local st = path and slotState[path]
    if not st or st.vis ~= 1 then
        widget:SetVisibility(1) -- Collapsed
        if path then
            if not st then
                st = {}
                slotState[path] = st
            end
            st.vis = 1
        end
    end
end

local function collapseTextBox(box, path, root)
    if not game.valid(box) then return end
    if hasKeyboardFocus(box) and game.valid(root) and root.SetKeyboardFocus then
        makeFocusable(root)
        pcall(callSetKeyboardFocus, root)
    end
    collapseWidget(box, path)
end

local function setCommonUIInput(pc, flag, enabled)
    if not game.valid(pc) or flag == nil then return end
    local palUi = cachedScriptObject("/Script/Pal.Default__PalUIUtility")
    if game.valid(palUi) and palUi.SetEnableCommonUIInput then
        pcall(callSetEnableCommonUIInput, palUi, pc, flag, enabled == true)
    end
end

local function detectVanillaOverlay(pc, fallbackCursor)
    -- Query the HUD directly. UE4SS can crash while marshaling a bool-return
    -- post-hook before its Lua callback runs.
    if not M.isOpen() and game.valid(pc) then
        local okHud, hud = pcall(readPlayerHud, pc)
        if okHud and game.valid(hud) and hud.IsAnyOverlayUIActive then
            local okActive, active = pcall(callIsAnyOverlayUIActive, hud)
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
            local ok, currentPawn = pcall(callGetPawn, pc)
            if ok then
                local p = addPawn(currentPawn)
                primaryPath = primaryPath or p
            end
        end
        if pc.GetDefaultPlayerCharacter then
            local ok, defChar = pcall(callGetDefaultPlayerCharacter, pc)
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
            moveInputIgnored = pcall(callSetIgnoreMoveInput, pc, true)
            lookInputIgnored = pcall(callSetIgnoreLookInput, pc, true)
        end
        pcall(callDisableInput, pc, pc)
        if flag ~= nil then
            pcall(callSetDisableInputFlag, pc, flag, true)
        end
        for _, pawn in ipairs(pawns) do
            pcall(callDisableInput, pawn, pc)
            if flag ~= nil then
                pcall(callSetDisablePlayerInput, pawn, flag, true)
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
    applyGameAndUIInputMode(lib, pc, focusWidget, flush == true)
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
            if moveInputIgnored then pcall(callSetIgnoreMoveInput, capturedPc, false) end
            if lookInputIgnored then pcall(callSetIgnoreLookInput, capturedPc, false) end
            if controllerChanged then
                if flag ~= nil then
                    pcall(callSetDisableInputFlag, capturedPc, flag, false)
                end
                pcall(callEnableInput, capturedPc, capturedPc)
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
        and canScheduleDelayed()

    if game.valid(pc) then
        if not deferCommonUI then
            setCommonUIInput(pc, flag, true)
        end
        if flag ~= nil then
            pcall(callSetDisableInputFlag, pc, flag, false)
        end
        pcall(callEnableInput, pc, pc)
    end

    for _, pawn in ipairs(pawns) do
        if game.valid(pc) then
            pcall(callEnableInput, pawn, pc)
        end
        if flag ~= nil then
            pcall(callSetDisablePlayerInput, pawn, flag, false)
        end
    end

    if game.valid(pc) then
        local lib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        if not keepUi then
            pc.bShowMouseCursor = false
            if game.valid(lib) then
                if lib.SetInputMode_GameOnly then
                    pcall(callSetInputModeGameOnly, lib, pc, true)
                end
                if lib.SetFocusToGameViewport then
                    pcall(callSetFocusToGameViewport, lib)
                end
            end
            if not skipDeferred and canScheduleDelayed() then
                local delays = deferCommonUI and { 120, 200 } or { 60, 180 }
                for _, delayMs in ipairs(delays) do
                    scheduleDelayedGameThread(delayMs, function()
                        if gen ~= closeGeneration or M.isOpen() then return end
                        local livePc = resolvePlayerController(nil)
                        if not game.valid(livePc) then return end
                        local liveFlag = getFlagName()
                        setCommonUIInput(livePc, liveFlag, true)
                        if detectVanillaOverlay(livePc, false) then return end
                        if liveFlag ~= nil then
                            pcall(callSetDisableInputFlag, livePc, liveFlag, false)
                        end
                        pcall(callEnableInput, livePc, livePc)
                        livePc.bShowMouseCursor = false
                        local liveLib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
                        if game.valid(liveLib) then
                            if liveLib.SetInputMode_GameOnly then
                                pcall(callSetInputModeGameOnly, liveLib, livePc, false)
                            end
                            if liveLib.SetFocusToGameViewport then
                                pcall(callSetFocusToGameViewport, liveLib)
                            end
                        end
                    end)
                end
            end
        else
            pc.bShowMouseCursor = true
            if game.valid(lib) and lib.SetInputMode_GameAndUIEx then
                local ok = pcall(callSetInputModeGameAndUIEx5, lib, pc, nil, false)
                if not ok then
                    pcall(callSetInputModeGameAndUIEx4, lib, pc, nil)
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
    if not rootPath then
        searchBoxFocused = false
        return nil
    end
    if modalOverlayActive then
        searchBoxFocused = false
        return nil
    end
    if not searchBoxActive and not targetBoxActive then
        searchBoxFocused = false
        return nil
    end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    if searchBoxActive and searchBoxPath and hasKeyboardFocus(resolveChild(children, usedFastPass, searchBoxPath)) then
        searchBoxFocused = true
        searchBoxClickGraceUntil = 0
        return "search"
    end
    if not (searchBoxFocused and os.clock() < searchBoxClickGraceUntil) then
        searchBoxFocused = false
    end
    if targetBoxActive and targetBoxPath and hasKeyboardFocus(resolveChild(children, usedFastPass, targetBoxPath)) then
        searchBoxFocused = false
        searchBoxClickGraceUntil = 0
        return "target"
    end
    return nil
end

function M.isTextFocused(context)
    return M.focusedInput(context) ~= nil
end

-- Pure-Lua focus query (ZERO UObject calls): safe from RegisterKeyBind and LoopAsync threads.
function M.isSearchBoxActive()
    return rootPath ~= nil and searchBoxActive == true and searchBoxFocused == true and not modalOverlayActive
end

function M.focusSearch(context)
    if not searchBoxActive or not searchBoxPath then return false end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    local box = resolveChild(children, usedFastPass, searchBoxPath)
    if game.valid(box) then
        pcall(callSetKeyboardFocus, box)
        searchBoxFocused = not modalOverlayActive
        return true
    end
    return false
end

function M.focusTarget(context)
    if not targetBoxActive or not targetBoxPath then return false end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    local box = resolveChild(children, usedFastPass, targetBoxPath)
    if game.valid(box) then
        pcall(callSetKeyboardFocus, box)
        searchBoxFocused = false
        searchBoxClickGraceUntil = 0
        return true
    end
    return false
end

function M.clearTextFocus(context)
    searchBoxFocused = false
    searchBoxClickGraceUntil = 0
    local root = (rootPath and frameCacheActive and frameCanvas and game.valid(frameCanvas.root))
        and frameCanvas.root or findRoot(context)
    if not game.valid(root) then return false end
    local moved = false
    makeFocusable(root)
    local pc = resolvePlayerController(context)
    local lib = game.valid(pc) and cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary") or nil
    if game.valid(pc) and root.SetUserFocus then
        local ok = pcall(callSetUserFocus, root, pc)
        if ok then moved = true end
    end
    if game.valid(lib) and lib.SetFocusToGameViewport then
        local ok = pcall(callSetFocusToGameViewport, lib)
        if ok then moved = true end
    end
    if applyGameAndUIInputMode(lib, pc, root, false) then
        moved = true
    end
    if game.valid(pc) and root.SetUserFocus then
        local ok = pcall(callSetUserFocus, root, pc)
        if ok then moved = true end
    end
    if root.SetKeyboardFocus then
        local ok = pcall(callSetKeyboardFocus, root)
        if ok then moved = true end
    end
    return moved
end

-- Resolves which real UMG UButton was clicked (reverse Z-order, zero StaticFindObject calls in live game).
-- Never triggers when clicking inside an active EditableTextBox so IME & Slate focus work smoothly.
-- Optional onDeferredHit callback recovers quick single-clicks while an EditableTextBox is focused
-- without allowing OS IME candidate popup clicks to penetrate.
function M.hitTest(context, onDeferredHit)
    if not rootPath then
        searchBoxFocused = false
        return nil
    end
    local _, _, children, usedFastPass = resolveCurrentCanvas(context)
    local searchBoxObj = (searchBoxActive and searchBoxPath) and resolveChild(children, usedFastPass, searchBoxPath) or nil
    local targetBoxObj = (targetBoxActive and targetBoxPath) and resolveChild(children, usedFastPass, targetBoxPath) or nil
    if not modalOverlayActive then
        if searchBoxObj and isWidgetHoveredObj(searchBoxObj) then
            searchBoxFocused = true
            searchBoxClickGraceUntil = os.clock() + 0.5
            return nil
        end
        if targetBoxObj and isWidgetHoveredObj(targetBoxObj) then
            searchBoxFocused = false
            searchBoxClickGraceUntil = 0
            return nil
        end
    end

    local activeFocusedBoxPath = nil
    if not modalOverlayActive then
        if searchBoxObj and hasKeyboardFocus(searchBoxObj) then
            activeFocusedBoxPath = searchBoxPath
            searchBoxFocused = true
        elseif targetBoxObj and hasKeyboardFocus(targetBoxObj) then
            activeFocusedBoxPath = targetBoxPath
            searchBoxFocused = false
        else
            searchBoxFocused = false
        end
    else
        searchBoxFocused = false
    end
    local textFocused = activeFocusedBoxPath ~= nil

    local hoveredEntry = nil
    for i = #hitTargets, 1, -1 do
        local entry = hitTargets[i]
        local widget = resolveChild(children, usedFastPass, entry.path)
        if game.valid(widget) then
            local ok, pressed, hovered = pcall(queryButtonHitState, widget)
            if ok then
                if pressed then
                    searchBoxFocused = false
                    return entry.action
                end
                if hovered and hoveredEntry == nil then
                    hoveredEntry = entry
                end
            end
        end
    end

    if not textFocused then
        return hoveredEntry and hoveredEntry.action or nil
    end

    if hoveredEntry ~= nil and type(onDeferredHit) == "function" and canScheduleDelayed() then
        local gen = showGeneration
        local targetPath = hoveredEntry.path
        local targetAction = hoveredEntry.action
        local focusedPath = activeFocusedBoxPath
        scheduleDelayedGameThread(25, function()
            if not M.isOpen() or showGeneration ~= gen then return end
            local _, _, liveChildren, liveFast = resolveCurrentCanvas(nil)
            local btn = resolveChild(liveChildren, liveFast, targetPath)
            if not game.valid(btn) then return end
            local box = focusedPath and resolveChild(liveChildren, liveFast, focusedPath) or nil
            local okHit, shouldFire = pcall(queryDeferredButtonHit, btn, box)
            if okHit and shouldFire then
                searchBoxFocused = false
                pcall(onDeferredHit, targetAction)
            end
        end)
    end
    return nil
end

-- Zero-allocation GameThread UButton:IsPressed() rising-edge detector (reverse Z-order).
function M.pollButtonPress(context)
    if not M.isOpen() or #hitTargets == 0 then
        buttonPressLatched = false
        return nil
    end
    local _, canvas = resolveRootAndCanvasFast(context)
    if not game.valid(canvas) then
        buttonPressLatched = false
        return nil
    end

    local anyPressed = false
    local fallbackChildren, fallbackFast, fallbackIdx = nil, false, nil
    local fallbackLoaded = false
    local hasGetChildAt = canvas.GetChildAt ~= nil

    for i = #hitTargets, 1, -1 do
        local entry = hitTargets[i]
        local path = entry and entry.path
        if path then
            local btn = nil
            local usedIdx = false
            local idx = buttonChildIdx[path]
            if idx ~= nil and hasGetChildAt then
                local okChild, child = pcall(callGetChildAt, canvas, idx)
                if okChild and game.valid(child) then
                    btn = child
                    usedIdx = true
                end
            end
            if not game.valid(btn) then
                if not fallbackLoaded then
                    fallbackChildren = {}
                    fallbackIdx = {}
                    fallbackFast = scanPanelChildren(canvas, fallbackChildren, fallbackIdx)
                    fallbackLoaded = true
                end
                btn = resolveChild(fallbackChildren, fallbackFast, path)
                if fallbackIdx and fallbackIdx[path] ~= nil then
                    buttonChildIdx[path] = fallbackIdx[path]
                end
            end
            if game.valid(btn) then
                local okPressed, pressed = pcall(callIsButtonPressed, btn)
                if okPressed and pressed == true then
                    if usedIdx and fullPath(btn) ~= path then
                        buttonChildIdx[path] = nil
                        if not fallbackLoaded then
                            fallbackChildren = {}
                            fallbackIdx = {}
                            fallbackFast = scanPanelChildren(canvas, fallbackChildren, fallbackIdx)
                            fallbackLoaded = true
                        end
                        btn = resolveChild(fallbackChildren, fallbackFast, path)
                        if fallbackIdx and fallbackIdx[path] ~= nil then
                            buttonChildIdx[path] = fallbackIdx[path]
                        end
                        if game.valid(btn) then
                            okPressed, pressed = pcall(callIsButtonPressed, btn)
                        else
                            okPressed, pressed = false, false
                        end
                    end
                    if okPressed and pressed == true then
                        anyPressed = true
                        if not buttonPressLatched then
                            buttonPressLatched = true
                            searchBoxFocused = false
                            searchBoxClickGraceUntil = 0
                            return entry.action
                        end
                        break
                    end
                end
            end
        end
    end

    if not anyPressed then
        buttonPressLatched = false
    end
    return nil
end

-- GameThread O(1) live search text poll (only reads text while searchBox has keyboard focus).
function M.pollSearchTextIfFocused(context)
    if not M.isOpen() or not searchBoxActive or modalOverlayActive or not searchBoxPath then
        return nil
    end
    local _, canvas = resolveRootAndCanvasFast(context)
    if not game.valid(canvas) then
        searchBoxFocused = false
        return nil
    end
    local searchBox = nil
    local usedIdx = false
    if searchBoxChildIdx ~= nil and canvas.GetChildAt then
        local okChild, child = pcall(callGetChildAt, canvas, searchBoxChildIdx)
        if okChild and game.valid(child) then
            searchBox = child
            usedIdx = true
        end
    end
    if not game.valid(searchBox) then
        local byPath, byIdx = {}, {}
        local usedFastPass = scanPanelChildren(canvas, byPath, byIdx)
        searchBox = resolveChild(byPath, usedFastPass, searchBoxPath)
        if byIdx[searchBoxPath] ~= nil then
            searchBoxChildIdx = byIdx[searchBoxPath]
        end
    end
    if not game.valid(searchBox) or not hasKeyboardFocus(searchBox) then
        searchBoxFocused = false
        return nil
    end
    if usedIdx and fullPath(searchBox) ~= searchBoxPath then
        searchBoxChildIdx = nil
        local byPath, byIdx = {}, {}
        local usedFastPass = scanPanelChildren(canvas, byPath, byIdx)
        searchBox = resolveChild(byPath, usedFastPass, searchBoxPath)
        if byIdx[searchBoxPath] ~= nil then
            searchBoxChildIdx = byIdx[searchBoxPath]
        end
        if not game.valid(searchBox) or not hasKeyboardFocus(searchBox) then
            searchBoxFocused = false
            return nil
        end
    end
    searchBoxFocused = true
    searchBoxClickGraceUntil = 0
    return readBoxTextObj(searchBox)
end

local function styleTextBox(box, fontSize)
    pcall(applyTextBoxStyle, box, fontSize)
end

function M.close(context, opts)
    local wasActive = (rootPath ~= nil) or gameplaySuppressed or inputCaptured
    local skipDeferred = (opts and opts.skipDeferred == true) or (not wasActive)
    local fromEscape = (opts and opts.fromEscape == true)
    closeGeneration = closeGeneration + 1
    showGeneration = showGeneration + 1
    local gen = closeGeneration

    local current
    if rootPath and frameCacheActive and frameCanvas and game.valid(frameCanvas.root) then
        current = frameCanvas.root
    else
        current = findRoot(context)
    end
    -- Clear rootPath FIRST so M.isOpen() becomes false BEFORE querying live MyHUD:IsAnyOverlayUIActive()
    rootPath = nil
    rootRef = nil
    borderPool = {}
    buttonPool = {}
    labelPool = {}
    buttonChildIdx = {}
    searchBoxChildIdx = nil
    buttonPressLatched = false
    slotState = {}
    hitTargets = {}
    searchBoxPath, targetBoxPath = nil, nil
    searchBoxActive, targetBoxActive = false, false
    searchBoxFocused = false
    searchBoxClickGraceUntil = 0
    frameCanvas = nil
    modalOverlayActive = false

    local pc = resolvePlayerController(context)
    local wasCursorVisible = (oldCursor == true)
    local keepUi = detectVanillaOverlay(pc, wasCursorVisible)

    if game.valid(current) then
        pcall(callSetVisibility, current, 1)
        if not keepUi then
            local lib = cachedScriptObject("/Script/UMG.Default__WidgetBlueprintLibrary")
            if game.valid(lib) and lib.SetFocusToGameViewport then
                pcall(callSetFocusToGameViewport, lib)
            end
        end
        pcall(callRemoveFromParent, current)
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

local function drawGoalConsole(ui, data, en)
    local lang = en and "en-US" or "zh-CN"
    local function productionLabel(status)
        if status == "ready" or status == "materials" or status == "prerequisite"
            or status == "producing" or status == "blocked" then
            return i18n.t(lang, "goal_production_" .. status)
        end
        return nil
    end

    -- Zone 1: Minimal Command Bar (x=28..1692, y=84..208, w=1664, h=124)
    ui.card(28, 84, 1664, 124, palette.surface, palette.borderBright)

    -- Row 1 (y=98..140): Search + Mode toggle + Explicit Qty label & input + Camp pill + 1-click Set & Run + Pause/Resume
    local isMaintainMode = (data.goalMode == "maintain")
    local initialSearch = data.searchDraft ~= nil and data.searchDraft or data.searchQuery or ""
    ui.searchBox(48, 98, 340, 42, initialSearch,
        i18n.t(lang, "search_prompt"), data.forceSearchText == true)
    ui.button(396, 98, 74, 42, palette.buttonPrimary, { action = "goalSearchItem" },
        i18n.t(lang, "btn_search"), 14, palette.text, palette.borderBright)

    ui.button(480, 98, 116, 42,
        isMaintainMode and palette.tabActive or palette.button,
        { action = "goalToggleMode" },
        i18n.t(lang, isMaintainMode and "goal_mode_maintain" or "goal_mode_batch"),
        14, palette.text,
        isMaintainMode and palette.borderBright or palette.border)

    ui.text(606, 107, 84, 24,
        i18n.t(lang, isMaintainMode and "goal_maintain_qty_label" or "goal_qty_label"),
        13, palette.muted)
    local initialTarget = data.targetDraft ~= nil and data.targetDraft or ""
    ui.targetBox(694, 98, 104, 42, initialTarget,
        i18n.t(lang, isMaintainMode and "goal_maintain_qty" or "goal_qty"), data.forceTargetText == true)

    local campName = tostring(data.campLabel or i18n.t(lang, "goal_camp_any"))
    local campText
    if campName:sub(1, #"据点 ") == "据点 " or campName:sub(1, #"Base ") == "Base " then
        campText = campName .. " >"
    else
        campText = (en and "Camp: %s >" or "据点：%s >"):format(campName)
    end
    ui.button(810, 98, 220, 42, palette.button, { action = "goalCycleCamp" },
        campText, 14, palette.text, palette.border)

    ui.button(1046, 98, 300, 42, palette.buttonGood, { action = "goalAddAndStart" },
        i18n.t(lang, "goal_add_run"), 16, palette.text, palette.good)

    local autoRunning = data.automation == true
    local autoLabel = autoRunning and i18n.t(lang, "goal_pause_short") or i18n.t(lang, "goal_resume_short")
    local autoFill = autoRunning and palette.button or palette.buttonWarn
    local autoBorder = autoRunning and palette.borderBright or palette.warning
    ui.button(1362, 98, 310, 42, autoFill, { action = "automation" },
        autoLabel, 15, palette.text, autoBorder)

    -- Row 2 (y=154..194): Deduplicated search results (merge selected summary into chip when visible)
    local hasItem = data.itemId ~= nil and data.itemId ~= ""
    local candidates = data.candidates or {}
    local visibleCandCount = math.min(4, #candidates)
    local candPages = math.max(1, tonumber(data.candPages) or 1)
    local candPage = math.max(1, math.min(tonumber(data.candPage) or 1, candPages))
    local pickedInVisible = false
    if hasItem then
        for i = 1, visibleCandCount do
            if candidates[i] and candidates[i].id == data.itemId then
                pickedInVisible = true
                break
            end
        end
    end

    local chipStartX, chipW, chipStride
    if pickedInVisible then
        if candPages > 1 then
            ui.button(48, 154, 32, 40, palette.button, { action = "goalCandPrev" },
                "‹", 16, palette.text, palette.border)
            ui.text(84, 164, 48, 22, ("%d/%d"):format(candPage, candPages), 12, palette.accent)
            ui.button(136, 154, 32, 40, palette.button, { action = "goalCandNext" },
                "›", 16, palette.text, palette.border)
            chipStartX, chipW, chipStride = 180, 364, 376
        else
            chipStartX, chipW, chipStride = 48, 397, 409
        end
    else
        local selectedBorder = not hasItem and palette.border
            or (data.selectedStatus == "blocked" and palette.dangerBorder
            or (data.selectedStatus == "ready" and palette.good or palette.borderBright))
        ui.card(48, 154, 320, 40, palette.card, selectedBorder)
        local selectedText
        if hasItem then
            local prefix = i18n.t(lang, "goal_selected_prefix")
            local itemLabelStr = tostring(data.itemLabel or data.itemId)
            if data.selectedStock ~= nil then
                local stk = tonumber(data.selectedStock) or 0
                local pnd = tonumber(data.selectedPending) or 0
                if pnd > 0 then
                    selectedText = prefix .. (en and "%s · %d/+%d" or "%s · 存%d/产%d"):format(itemLabelStr, stk, pnd)
                else
                    selectedText = prefix .. (en and "%s · %d" or "%s · 存%d"):format(itemLabelStr, stk)
                end
            else
                selectedText = prefix .. itemLabelStr
            end
            local selectedStatus = productionLabel(data.selectedStatus)
            if selectedStatus then selectedText = selectedText .. " · " .. selectedStatus end
        else
            selectedText = (data.itemLabel and data.itemLabel ~= "" and data.itemLabel) or (en and "Pick an item →" or "请搜索或点选右侧物品 →")
        end
        local selectedColor = not hasItem and palette.muted
            or (data.selectedStatus == "blocked" and palette.danger
            or (data.selectedStatus == "ready" and palette.good or palette.accent))
        ui.text(58, 163, 300, 22, selectedText, 13, selectedColor)

        chipStartX, chipW, chipStride = 384, 314, 324
        if candPages > 1 then
            ui.button(378, 154, 32, 40, palette.button, { action = "goalCandPrev" },
                "‹", 16, palette.text, palette.border)
            ui.text(414, 164, 48, 22, ("%d/%d"):format(candPage, candPages), 12, palette.accent)
            ui.button(466, 154, 32, 40, palette.button, { action = "goalCandNext" },
                "›", 16, palette.text, palette.border)
            chipStartX, chipW, chipStride = 510, 282, 292
        end
    end

    for i = 1, visibleCandCount do
        local cand = candidates[i]
        local cx = chipStartX + (i - 1) * chipStride
        local isPicked = hasItem and cand.id == data.itemId
        local chipLabel
        if isPicked then
            local label = tostring(cand.label or data.itemLabel or cand.id or "")
            local selStock = data.selectedStock ~= nil and tonumber(data.selectedStock) or (cand.stock ~= nil and tonumber(cand.stock) or nil)
            local selPending = tonumber(data.selectedPending) or 0
            local selStatusText = productionLabel(data.selectedStatus or cand.status)
            if selStock ~= nil then
                if selPending > 0 then
                    chipLabel = (en and "✓ %s · %d/+%d" or "✓ %s · 存%d/产%d"):format(label, selStock, selPending)
                else
                    chipLabel = (en and "✓ %s · %d" or "✓ %s · 存%d"):format(label, selStock)
                end
            else
                chipLabel = ("✓ %s"):format(label)
            end
            if selStatusText then chipLabel = chipLabel .. " · " .. selStatusText end
        else
            chipLabel = cand.label or tostring(cand.id or "")
            if cand.stock ~= nil then
                chipLabel = (en and "%s (%d)" or "%s (存%d)"):format(chipLabel, tonumber(cand.stock) or 0)
            end
            local candidateStatus = productionLabel(cand.status)
            if candidateStatus then chipLabel = chipLabel .. " · " .. candidateStatus end
        end
        local chipBorder = isPicked and palette.borderBright
            or (cand.status == "blocked" and palette.dangerBorder
            or (cand.status == "ready" and palette.good or palette.border))
        ui.button(cx, 154, chipW, 40, isPicked and palette.tabActive or palette.button,
            { action = "goalPickItem", id = cand.id }, chipLabel, 13, palette.text, chipBorder)
    end

    local selectionMessage = data.targetError
    if not selectionMessage or selectionMessage == "" then
        if data.selectedStatus == "blocked" then selectionMessage = data.selectedReason end
    end
    if selectionMessage and selectionMessage ~= "" then
        ui.text(48, 211, 1620, 18, tostring(selectionMessage), 12, palette.danger)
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

            local isBatch = (row.mode ~= "maintain") and (row.isBatch == true)
            local isMaintain = (row.mode == "maintain") or (row.mode ~= "batch" and not isBatch and row.batchCount == nil)
            local stateKey = isBlocked and "goal_state_blocked"
                or (isPaused and "goal_state_paused"
                or (isMet and (isBatch and "goal_state_done" or "goal_state_met")
                or (isSyncing and "goal_state_syncing" or "goal_state_running")))
            local stateLabel = i18n.t(lang, stateKey)
            if not isBlocked and not isPaused and not isMet and not isSyncing then
                stateLabel = productionLabel(row.productionStatus) or stateLabel
            elseif isBlocked then
                stateLabel = productionLabel("blocked")
            end
            local isReady = (not isBlocked and not isPaused and not isMet and not isSyncing and row.productionStatus == "ready")
            local toneColor = isBlocked and palette.danger
                or (isMet and palette.good
                or (isPaused and palette.muted or palette.accent))
            local badgeColor = isReady and palette.good or toneColor
            local barColor = isBlocked and palette.barRed
                or (isMet and palette.barGreen
                or (isPaused and palette.muted or palette.barCyan))

            ui.card(48, ry, 1000, 74, isBlocked and palette.dangerBg or palette.card,
                isBlocked and palette.dangerBorder or (isMet and palette.good or palette.border))
            ui.box(48, ry, 4, 74, toneColor)

            local modeBadgeBorder = isMaintain and palette.accent or palette.border
            local modeBadgeTone = isMaintain and palette.accent or palette.muted
            ui.card(66, ry + 11, 52, 22, palette.surface, modeBadgeBorder)
            ui.text(69, ry + 13, 46, 18,
                i18n.t(lang, isMaintain and "goal_badge_maintain" or "goal_badge_batch"),
                11, modeBadgeTone)

            local rowItem = row.itemLabel or row.label or tostring(row.item or row.itemId or "")
            ui.text(124, ry + 9, 234, 24, rowItem, 16, palette.text)

            local rowCamp = row.campLabel or row.camp or i18n.t(lang, "goal_camp_any")
            ui.text(364, ry + 11, 126, 22, rowCamp, 12, palette.muted)

            ui.card(496, ry + 10, 138, 24, palette.surface, badgeColor)
            ui.text(504, ry + 12, 122, 20, stateLabel, 12, badgeColor)

            local cur = tonumber(row.current) or 0
            local tgt = tonumber(row.target) or 0
            local pending = tonumber(row.pending) or 0
            local qtyText, ratio
            if isBatch then
                local batchProduced = tonumber(row.batchProduced) or 0
                local batchCount = math.max(1, tonumber(row.batchCount) or 1)
                if pending > 0 then
                    qtyText = (en and "%d/%d (+%d) · %d" or "%d/%d (+%d) · 存%d"):format(batchProduced, batchCount, pending, cur)
                else
                    qtyText = (en and "%d/%d · %d->%d" or "%d/%d · 存%d→%d"):format(batchProduced, batchCount, cur, tgt)
                end
                ratio = batchCount > 0 and (batchProduced / batchCount) or 0
            else
                qtyText = pending > 0 and ("%d / %d (+%d)"):format(cur, tgt, pending) or ("%d / %d"):format(cur, tgt)
                ratio = tgt > 0 and (cur / tgt) or 0
            end
            ui.text(642, ry + 9, 222, 24, qtyText, 14, isBlocked and palette.danger or palette.accent)

            local etaHintText = type(row.etaHint) == "string" and row.etaHint or ""
            ui.textSlot(66, ry + 35, 668, 16, etaHintText, 11, isBlocked and palette.warning or palette.muted)

            drawProgressBar(ui, 66, ry + 54, 668, 8, ratio, barColor)

            local highPriority = row.priority == 1
            local priorityKey = highPriority and "goal_priority_high"
                or (row.priority == -1 and "goal_priority_low" or "goal_priority_normal")
            ui.button(750, ry + 40, 114, 26, palette.button, { action = "goalCyclePriority", id = row.id },
                i18n.t(lang, priorityKey), 12, palette.text, highPriority and palette.borderBright or palette.border)

            local toggleLabel = isPaused and (en and "Resume" or "启用") or (en and "Pause" or "暂停")
            local toggleFill = isPaused and palette.buttonPrimary or palette.button
            ui.button(878, ry + 19, 78, 36, toggleFill, { action = "goalToggle", id = row.id },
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
    ui.box(1112, 286, 560, 1, palette.line)

    ui.wrap(1112, 292, 560, 38, data.currentAction or "", 15,
        isStatusBlocked and palette.danger or palette.text)
    ui.box(1112, 336, 560, 1, palette.line)

    -- Dispatched Pals & Expedition sub-header (generous width so expedition status never clips)
    local palsHdrW = en and 124 or 72
    local expSumX = 1112 + palsHdrW + 8
    ui.text(1112, 344, palsHdrW, 22, i18n.t(lang, "goal_pals_card"), 13, palette.muted)
    local expAction = data.expeditionActionKind
    if expAction == "start" then
        if data.expeditionSummary and data.expeditionSummary ~= "" then
            ui.text(expSumX, 344, 1502 - expSumX, 22, data.expeditionSummary, 12, palette.accent)
        end
        ui.button(1508, 341, 164, 28,
            palette.buttonPrimary,
            { action = "runExpeditionNow" },
            i18n.t(lang, "goal_exp_run_now"),
            12, palette.text,
            palette.borderBright)
    elseif data.expeditionSummary and data.expeditionSummary ~= "" then
        ui.text(expSumX, 344, 1672 - expSumX, 22, data.expeditionSummary, 12, palette.accent)
    end

    local dispatchedPals = data.dispatchedPals or {}
    if #dispatchedPals == 0 then
        ui.text(1112, 410, 560, 26, i18n.t(lang, "goal_pals_empty"), 13, palette.muted)
    else
        for i = 1, math.min(3, #dispatchedPals) do
            local pal = dispatchedPals[i]
            local py = 374 + (i - 1) * 41
            local isExpedition = (pal.kind == "expedition")
            local isGather = (pal.kind == "gather" or pal.kind == "gathering" or pal.kind == "mining")
            local stripeColor
            if isExpedition then
                stripeColor = (pal.expState == 3) and palette.warning or palette.accent
            else
                stripeColor = isGather and palette.accent or palette.good
            end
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

            if isExpedition then
                local expColor = (pal.expState == 3) and palette.warning or palette.accent
                ui.text(1502, py + 8, 160, 22, tostring(pal.stateLabel or ""), 12, expColor)
            else
                local sanNum = tonumber(pal.sanity)
                local sanParts = {}
                if sanNum then sanParts[#sanParts + 1] = ("SAN %d%%"):format(math.floor(sanNum + 0.5)) end
                if pal.stateLabel and pal.stateLabel ~= "" then sanParts[#sanParts + 1] = tostring(pal.stateLabel) end
                local sanColor = (sanNum and sanNum < 50) and palette.danger or palette.good
                ui.text(1502, py + 8, 160, 22, table.concat(sanParts, " · "), 12, sanColor)
            end
        end
    end

    -- Card 1 Footer: dedicated full-width (560px) status line + symmetric toggle row below (zero truncation)
    ui.box(1112, 502, 560, 1, palette.line)
    if data.palPlanNote and data.palPlanNote ~= "" then
        ui.wrap(1112, 510, 560, 36, data.palPlanNote, 12, palette.muted)
    end
    local expAutoOn = data.autoExpedition == true
    ui.button(1112, 554, 274, 36,
        expAutoOn and palette.buttonGood or palette.button,
        { action = "toggleAutoExpedition" },
        i18n.t(lang, expAutoOn and "goal_exp_auto_on" or "goal_exp_auto_off"),
        12, palette.text,
        expAutoOn and palette.good or palette.border)
    local palAutoOn = data.palAutoDispatch ~= false
    ui.button(1398, 554, 274, 36,
        palAutoOn and palette.buttonGood or palette.button,
        { action = "togglePalAutoDispatch" },
        i18n.t(lang, palAutoOn and "goal_pal_auto_on" or "goal_pal_auto_off"),
        12, palette.text,
        palAutoOn and palette.good or palette.border)

    -- Card 2 — Alert Red (error) vs Amber (warn) Exceptions (x=1092, y=620, w=600, h=296 -> y=620..916)
    local exceptions = data.exceptions or {}
    local hasCritical = (data.needsReview == true)
    if not hasCritical then
        for i = 1, #exceptions do
            if exceptions[i] and exceptions[i].severity ~= "warn" then
                hasCritical = true
                break
            end
        end
    end
    local hasAlerts = (#exceptions > 0) or (data.needsReview == true)
    local card2Border = hasCritical and palette.danger or (hasAlerts and palette.warning or palette.border)
    local card2TitleColor = hasCritical and palette.danger or (hasAlerts and palette.warning or palette.text)
    ui.card(1092, 620, 600, 296, palette.surface, card2Border)
    ui.text(1112, 634, 280, 26, i18n.t(lang, "goal_alert_card"), 17, card2TitleColor)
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
            local isWarn = (exc.severity == "warn")
            local rowBg = isWarn and palette.warnBg or palette.dangerBg
            local rowBorder = isWarn and palette.warning or palette.dangerBorder
            local rowTone = isWarn and palette.warning or palette.danger
            ui.button(1112, ey, 560, 40, rowBg,
                { action = "inspectException", index = i },
                "", 13, palette.text, rowBorder)
            ui.box(1112, ey, 4, 40, rowTone)
            ui.text(1126, ey + 9, 174, 22, exc.title or exc.code or "", 13, rowTone)
            ui.text(1308, ey + 9, 336, 22, exc.detail or "", 13, palette.text)
            ui.text(1650, ey + 9, 18, 22, "›", 15, rowTone)
        end
    end

    if data.needsReview == true then
        local revCount = tonumber(data.reviewCount)
            or (type(data.reviewModal) == "table" and type(data.reviewModal.items) == "table" and #data.reviewModal.items or 0)
        local bannerLabel = revCount > 0
            and i18n.t(lang, "review_banner_btn"):format(revCount)
            or i18n.t(lang, "review_banner_btn_generic")
        ui.button(1112, 860, 560, 38, palette.dangerBg, { action = "reviewOrders" },
            bannerLabel, en and 13 or 14, palette.text, palette.dangerBorder)
    end
end

-- Pending Order / Transfer Review & Takeover Modal (pooled, zero ClearChildren, blocks background clicks)
local function drawReviewModal(ui, modal, en)
    local lang = en and "en-US" or "zh-CN"
    if ui.beginModalOverlay then ui.beginModalOverlay() end
    ui.box(0, 0, width, height, color(4, 9, 16, 0.78), 0)
    ui.card(340, 148, 1040, 644, palette.header, palette.danger)
    ui.box(340, 148, 1040, 4, palette.danger)

    ui.text(368, 168, 910, 32, tostring(modal.title or i18n.t(lang, "review_title")), 20, palette.danger)
    ui.button(1312, 166, 44, 34, palette.buttonClose, { action = "closeReviewModal" },
        "✕", 16, palette.text, palette.borderBright)
    ui.box(364, 210, 992, 1, palette.line)

    ui.wrap(368, 220, 984, 48, tostring(modal.subtitle or i18n.t(lang, "review_subtitle")), 14, palette.muted)

    -- Unresolved items list (up to 4 spacious 3-line cards, scroll-free)
    ui.card(364, 276, 992, 390, palette.surface, palette.border)
    local items = type(modal.items) == "table" and modal.items or {}
    if #items == 0 then
        ui.wrap(388, 304, 944, 60, i18n.t(lang, "review_empty"), 15, palette.good)
    else
        local maxRows = math.min(4, #items)
        for i = 1, maxRows do
            local entry = items[i]
            local iy = 288 + (i - 1) * 84
            local isTransfer = (entry.kind == "transfer")
            local badgeColor = isTransfer and palette.warning or palette.danger
            local badgeText = i18n.t(lang, isTransfer and "review_kind_transfer" or "review_kind_order")

            ui.card(370, iy, 980, 78, palette.dangerBg, palette.dangerBorder)
            ui.box(370, iy, 4, 78, badgeColor)

            -- Line 1: kind badge + item + camp + reasonLabel/status
            ui.text(378, iy + 8, 68, 20, badgeText, 12, badgeColor)
            ui.text(454, iy + 8, 230, 20, tostring(entry.item or ""), 14, palette.white)
            ui.text(692, iy + 8, 310, 20, tostring(entry.camp or ""), 13, palette.accent)
            local reasonText = (entry.reasonLabel and entry.reasonLabel ~= "")
                and tostring(entry.reasonLabel) or tostring(entry.status or "")
            ui.text(1010, iy + 8, 332, 20, reasonText, 13, badgeColor)

            -- Line 2: evidence or detail
            local evidenceText = (entry.evidence and entry.evidence ~= "")
                and tostring(entry.evidence) or tostring(entry.detail or "")
            if evidenceText ~= "" then
                ui.text(378, iy + 32, 964, 18, evidenceText, 12, palette.text)
            end

            -- Line 3: checkHint
            if entry.checkHint and entry.checkHint ~= "" then
                ui.text(378, iy + 53, 964, 18, tostring(entry.checkHint), 12, palette.muted)
            end
        end
        if #items > 4 then
            ui.text(378, 632, 964, 22, i18n.t(lang, "review_more"):format(#items - 4), 13, palette.warning)
        end
    end

    -- Optional pause hint warning when automation is still running
    local canAck = modal.canAcknowledge == true
    local pauseHint = (not canAck) and modal.pauseHint and tostring(modal.pauseHint) or nil
    if pauseHint and pauseHint ~= "" then
        ui.card(364, 674, 992, 36, palette.warnBg, palette.warning)
        ui.text(380, 681, 960, 22, pauseHint, 13, palette.warning)
    end

    -- Bottom action bar
    if canAck then
        ui.button(364, 720, 360, 44, palette.buttonGood, { action = "acknowledgeAndResume" },
            i18n.t(lang, "review_ack_resume_btn"), en and 14 or 15, palette.text, palette.good)
        ui.button(738, 720, 260, 44, palette.button, { action = "acknowledge" },
            i18n.t(lang, "review_ack_pause_btn"), en and 13 or 14, palette.text, palette.borderBright)
    elseif modal.needsPause == true then
        ui.button(364, 720, 300, 44, palette.buttonWarn, { action = "automation" },
            i18n.t(lang, "review_pause_first"), en and 14 or 15, palette.text, palette.warning)
    end
    ui.button(1226, 720, 130, 44, palette.buttonClose, { action = "closeReviewModal" },
        i18n.t(lang, "btn_close"), 14, palette.text, palette.borderBright)
end

-- Exception Trace & Resolution Modal Overlay (pooled, zero ClearChildren, blocks background clicks)
local function drawExceptionDetail(ui, exc, en)
    local lang = en and "en-US" or "zh-CN"
    local isWarn = (exc.severity == "warn")
    local accentColor = isWarn and palette.warning or palette.danger
    local summaryBg = isWarn and palette.warnBg or palette.dangerBg
    local summaryBorder = isWarn and palette.warning or palette.dangerBorder
    if ui.beginModalOverlay then ui.beginModalOverlay() end
    ui.box(0, 0, width, height, color(4, 9, 16, 0.78), 0)
    ui.card(360, 150, 1000, 640, palette.header, accentColor)
    ui.box(360, 150, 1000, 4, accentColor)

    ui.text(388, 170, 880, 32, i18n.t(lang, "goal_exc_detail_title"), 20, accentColor)
    ui.button(1296, 168, 44, 34, palette.buttonClose, { action = "closeExceptionDetail" },
        "✕", 16, palette.text, palette.borderBright)
    ui.box(384, 214, 952, 1, palette.line)

    -- Section 1: Blocked Goal / Order Summary
    ui.card(384, 228, 952, 112, summaryBg, summaryBorder)
    ui.box(384, 228, 5, 112, accentColor)
    ui.text(404, 240, 912, 28, tostring(exc.title or exc.code or ""), 18, accentColor)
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

    -- Footer Action Buttons (Re-plan & Retry + Close)
    ui.button(384, 720, 236, 42, palette.buttonGood, { action = "retryException" },
        en and "↻ Re-plan & Retry" or "↻ 立即重规划并重试", 14, palette.text, palette.good)
    ui.button(1206, 720, 130, 42, palette.buttonClose, { action = "closeExceptionDetail" },
        i18n.t(lang, "btn_close"), 14, palette.text, palette.borderBright)
end

function M.show(context, view)
    showGeneration = showGeneration + 1
    local root, tree, canvas, children, usedFastPass
    if frameCacheActive and frameCanvas and game.valid(frameCanvas.root) and game.valid(frameCanvas.canvas) then
        root = frameCanvas.root
        tree = root.WidgetTree
        canvas = frameCanvas.canvas
        children, usedFastPass = frameCanvas.children, frameCanvas.usedFastPass
    else
        root = findRoot(context)
        if game.valid(root) then
            tree = root.WidgetTree
            canvas = tree and tree.RootWidget
            children, usedFastPass = resolveCanvasChildren(canvas)
        end
    end
    local opening = not (game.valid(root) and game.valid(canvas))
    frameCanvas = nil
    if opening then
        rootPath = nil
        rootRef = nil
        borderPool = {}
        buttonPool = {}
        labelPool = {}
        buttonChildIdx = {}
        searchBoxChildIdx = nil
        buttonPressLatched = false
        slotState = {}
        searchBoxPath, targetBoxPath = nil, nil
        searchBoxActive, targetBoxActive = false, false
        searchBoxFocused = false
        searchBoxClickGraceUntil = 0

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
    modalOverlayActive = false
    local borderUsed, buttonUsed, labelUsed = 0, 0, 0
    local zOrder = 0
    local usedSearchBox, usedTargetBox = false, false
    local currentSearchBox = nil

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
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        if slot or st.x ~= x or st.y ~= y or st.w ~= w or st.h ~= h or st.z ~= zOrder then
            applyLayout(slot or getCanvasSlot(widget), st, x, y, w, h, zOrder)
        end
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

    local function acquireLabel(x, y, w, h, value, size, fill, wrap, collapseWhenEmpty)
        labelUsed = labelUsed + 1
        zOrder = zOrder + 1
        local wrapBool = (wrap == true)
        local rawText = value ~= nil and tostring(value) or ""
        local targetVis = (collapseWhenEmpty == true and rawText == "") and 1 or 3 -- 1 = Collapsed, 3 = HitTestInvisible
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
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        if slot or st.x ~= x or st.y ~= y or st.w ~= w or st.h ~= h or st.z ~= zOrder then
            applyLayout(slot or getCanvasSlot(widget), st, x, y, w, h, zOrder)
        end
        local displayText
        if wrapBool then
            local wrapW = math.max(40, w - 8)
            if st.wrappedText ~= nil and st.rawText == rawText and st.wrapW == wrapW and st.wrapFontSize == size then
                displayText = st.wrappedText
            else
                displayText = select(1, wrapText(rawText, size, wrapW))
                st.rawText = rawText
                st.wrapW = wrapW
                st.wrapFontSize = size
                st.wrappedText = displayText
            end
        else
            displayText = rawText
        end
        if isNew then
            -- Explicit \n breaks from wrapText() handle wrapping; keep WrapTextAt=0 & AutoWrapText=false once on
            -- creation so STextBlock never bakes a stale narrow wrap width across pooled reuse!
            pcall(initLabelWidget, widget)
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
            pcall(callSetTextOverflowPolicy, widget, targetOverflow)
            st.overflow = targetOverflow
        end
        if st.vis ~= targetVis then
            widget:SetVisibility(targetVis)
            st.vis = targetVis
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
            if path then
                slotState[path] = nil
                buttonChildIdx[path] = nil
            end
            widget = construct("Button", tree)
            local childIdx
            slot, childIdx = attachToCanvas(canvas, widget)
            path = fullPath(widget)
            buttonPool[buttonUsed] = path
            if path then
                slotState[path] = {}
                if childIdx ~= nil then
                    buttonChildIdx[path] = childIdx
                end
            end
            isNew = true
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        if slot or st.x ~= x or st.y ~= y or st.w ~= w or st.h ~= h or st.z ~= zOrder then
            applyLayout(slot or getCanvasSlot(widget), st, x, y, w, h, zOrder)
        end
        if isNew then
            pcall(callSetColorAndOpacity, widget, palette.white)
        end
        if not sameColor(st.fill, fill) then
            pcall(callSetBackgroundColor, widget, fill)
            st.fill = fill
        end
        if st.vis ~= 0 then
            widget:SetVisibility(0) -- Visible interactive UButton
            st.vis = 0
        end
        if path and action then
            hitTargets[#hitTargets + 1] = { path = path, action = action }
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
            local childIdx
            slot, childIdx = attachToCanvas(canvas, box)
            path = fullPath(box)
            if isSearch then
                searchBoxPath = path
                searchBoxChildIdx = childIdx
            else
                targetBoxPath = path
            end
            if path then slotState[path] = {} end
            isNew = true
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        if slot or st.x ~= x or st.y ~= y or st.w ~= w or st.h ~= h or st.z ~= zOrder then
            applyLayout(slot or getCanvasSlot(box), st, x, y, w, h, zOrder)
        elseif not hasValidDirectSlot(box) then
            getCanvasSlot(box)
        end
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
            pcall(callSetHintText, box, hint)
            st.hint = hint
        end
        if st.vis ~= 0 then
            box:SetVisibility(0)
            st.vis = 0
        end
        if isSearch then
            usedSearchBox = true
            currentSearchBox = box
        else
            usedTargetBox = true
        end
        return box, path
    end

    local ui = {}
    function ui.box(x, y, w, h, fill, vis) return acquireBorder(x, y, w, h, fill, vis) end
    function ui.card(x, y, w, h, fill, bc) return acquireCard(x, y, w, h, fill, bc) end
    function ui.text(x, y, w, h, value, size, fill)
        if value ~= nil and value ~= "" then
            return acquireLabel(x, y, w, h, tostring(value), size, fill or palette.text, false, false)
        end
    end
    function ui.textSlot(x, y, w, h, value, size, fill)
        return acquireLabel(x, y, w, h, value ~= nil and tostring(value) or "", size, fill or palette.text, false, true)
    end
    function ui.wrap(x, y, w, h, value, size, fill)
        if value ~= nil and value ~= "" then
            return acquireLabel(x, y, w, h, tostring(value), size, fill or palette.text, true, false)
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
        modalOverlayActive = true
        searchBoxFocused = false
    end

    local lang = view.lang or "zh-CN"
    local en = lang == "en-US"
    local data = view.content or {}

    -- Outer translucent cyan sci-fi window shell (no complex background artwork)
    ui.box(0, 0, width, height, palette.background, 0)
    ui.box(0, 0, width, 2, palette.frameGlow)
    ui.box(0, height - 2, width, 2, palette.frameGlow)
    ui.box(0, 0, 2, height, palette.frameGlow)
    ui.box(width - 2, 0, 2, height, palette.frameGlow)

    -- Single-screen Goal Console header bar
    ui.box(2, 2, width - 4, 66, palette.header)
    ui.box(2, 68, width - 4, 1, palette.borderBright)
    ui.text(28, 16, 620, 36, view.title or i18n.t(lang, "goal_console_title"), 24, palette.text)
    if not view.loading then
        ui.button(width - 224, 14, 88, 40, palette.button, { action = "toggleLanguage" },
            i18n.t(lang, "goal_lang_btn"), 14, palette.text, palette.border)
    end
    ui.button(width - 124, 14, 96, 40, palette.buttonClose, { action = "close" },
        en and "✕ Close" or "✕ 关闭", 14, palette.text, palette.borderBright)

    if view.loading then
        ui.text(28, 95, 620, 36, en and "Reading base inventory…" or "正在读取据点库存…", 20, palette.muted)
    else
        drawGoalConsole(ui, data, en)
        local reviewModal = type(data.reviewModal) == "table" and data.reviewModal
            or (type(view.reviewModal) == "table" and view.reviewModal or nil)
        local excDetail = type(data.exceptionDetail) == "table" and data.exceptionDetail
            or (type(data.selectedException) == "table" and data.selectedException
                or (type(view.exceptionDetail) == "table" and view.exceptionDetail
                    or (type(view.selectedException) == "table" and view.selectedException or nil)))
        if reviewModal then
            drawReviewModal(ui, reviewModal, en)
        elseif excDetail then
            drawExceptionDetail(ui, excDetail, en)
        end
    end

    -- Collapse unused pooled slots instead of calling ClearChildren()
    for i = borderUsed + 1, #borderPool do
        local path = borderPool[i]
        local st = path and slotState[path]
        if not st or st.vis ~= 1 then
            collapseWidget(resolveChild(children, usedFastPass, path), path)
        end
    end
    for i = buttonUsed + 1, #buttonPool do
        local path = buttonPool[i]
        local st = path and slotState[path]
        if not st or st.vis ~= 1 then
            collapseWidget(resolveChild(children, usedFastPass, path), path)
        end
    end
    for i = labelUsed + 1, #labelPool do
        local path = labelPool[i]
        local st = path and slotState[path]
        if not st or st.vis ~= 1 then
            collapseWidget(resolveChild(children, usedFastPass, path), path)
        end
    end
    searchBoxActive = usedSearchBox
    if not usedSearchBox and searchBoxPath then
        searchBoxFocused = false
        searchBoxClickGraceUntil = 0
        local st = slotState[searchBoxPath]
        if not st or st.vis ~= 1 then
            collapseTextBox(resolveChild(children, usedFastPass, searchBoxPath), searchBoxPath, root)
        end
    elseif modalOverlayActive or not usedSearchBox or not currentSearchBox then
        searchBoxFocused = false
        searchBoxClickGraceUntil = 0
    else
        local liveFocus = hasKeyboardFocus(currentSearchBox)
        if liveFocus then
            searchBoxFocused = true
            searchBoxClickGraceUntil = 0
        elseif not (searchBoxFocused and os.clock() < searchBoxClickGraceUntil) then
            searchBoxFocused = false
        end
    end
    targetBoxActive = usedTargetBox
    if not usedTargetBox and targetBoxPath then
        local st = slotState[targetBoxPath]
        if not st or st.vis ~= 1 then
            collapseTextBox(resolveChild(children, usedFastPass, targetBoxPath), targetBoxPath, root)
        end
    end

    rootPath = assert(fullPath(root))
    rootRef = root
    if opening then
        root:AddToViewport(8900)
        captureInput(context, root, true)
    elseif not inputCaptured then
        captureInput(context, root, false)
    end
    return nil
end

function M.showLoading(context, language)
    M.show(context, { lang = language, loading = true })
    return M.isOpen()
end

return M
