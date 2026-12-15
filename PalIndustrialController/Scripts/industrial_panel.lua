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
local viewportLayoutLib = nil
local viewportLayoutLibFinder = nil
local lastAppliedScale = nil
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

-- Unified First-Principles Design System (Neutral Dark Slate + Semantic Accents)
local DS = {
    -- Neutral Dark Slate Surfaces (calm depth, zero neon fatigue)
    shellBg      = color(15, 19, 26, 0.94),
    headerBg     = color(20, 25, 34, 0.98),
    surface      = color(24, 30, 41, 0.94),
    card         = color(31, 39, 52, 0.94),
    cardAlt      = color(27, 34, 46, 0.94),
    cardHover    = color(38, 49, 66, 0.96),
    inputBg      = color(18, 23, 32, 0.98),
    hairline     = color(64, 78, 98, 0.42),
    border       = color(72, 88, 110, 0.55),
    borderFocus  = color(86, 168, 224, 0.90),
    modalBg      = color(18, 23, 32, 0.98),
    scrim        = color(6, 9, 14, 0.72),

    -- Typography & Contrast
    text         = color(238, 243, 249, 1.0),
    muted        = color(148, 163, 184, 1.0),
    subtle       = color(106, 120, 140, 1.0),
    darkText     = color(18, 23, 32, 1.0),
    white        = color(255, 255, 255, 1.0),

    -- Semantic Accents ONLY (color = state, never decoration)
    accent       = color(82, 174, 232, 1.0),
    accentBg     = color(26, 52, 74, 0.92),
    good         = color(62, 202, 142, 1.0),
    goodBg       = color(20, 56, 46, 0.92),
    warning      = color(236, 182, 76, 1.0), -- G = 0.7137 > 0.6 amber
    warnBg       = color(62, 48, 22, 0.92),
    danger       = color(232, 84, 92, 1.0),
    dangerBg     = color(64, 24, 30, 0.92),
    sourceExt    = color(162, 134, 232, 1.0),
    sourceExtBg  = color(44, 34, 72, 0.92),

    -- Interactive Button Fills
    btnNeutral   = color(34, 43, 58, 0.96),
    btnGhost     = color(26, 33, 45, 0.96),
    btnPrimary   = color(36, 108, 158, 0.96),
    btnGood      = color(28, 124, 88, 0.96),
    btnWarn      = color(148, 96, 28, 0.96),
    btnDanger    = color(128, 38, 46, 0.96),

    -- Progress Track
    barTrack     = color(18, 24, 34, 0.96),

    -- Spacing & Typography Scale
    space        = { xs = 4, sm = 8, md = 12, lg = 16, xl = 24 },
    font         = { title = 22, h2 = 17, body = 14, meta = 12, micro = 11 },
}

local palette = {
    shellBg = DS.shellBg,
    headerBg = DS.headerBg,
    background = DS.shellBg,
    header = DS.headerBg,
    surface = DS.surface,
    card = DS.card,
    cardAlt = DS.cardAlt,
    cardHover = DS.cardHover,
    inputBg = DS.inputBg,
    hero = DS.surface,
    modalBg = DS.modalBg,
    scrim = DS.scrim,
    hairline = DS.hairline,
    line = DS.hairline,
    border = DS.border,
    borderFocus = DS.borderFocus,
    borderBright = DS.borderFocus,
    tabActive = DS.btnPrimary,
    button = DS.btnNeutral,
    buttonGhost = DS.btnGhost,
    buttonPrimary = DS.btnPrimary,
    buttonGood = DS.btnGood,
    buttonWarn = DS.btnWarn,
    buttonClose = DS.btnGhost,
    accent = DS.accent,
    accentBg = DS.accentBg,
    barTrack = DS.barTrack,
    barGreen = DS.good,
    barCyan = DS.accent,
    barRed = DS.danger,
    barAmber = DS.warning,
    text = DS.text,
    muted = DS.muted,
    subtle = DS.subtle,
    darkText = DS.darkText,
    good = DS.good,
    goodBg = DS.goodBg,
    warning = DS.warning,
    warnBg = DS.warnBg,
    danger = DS.danger,
    dangerBg = DS.dangerBg,
    dangerBorder = DS.danger,
    sourceExt = DS.sourceExt,
    sourceExtBg = DS.sourceExtBg,
    white = DS.white,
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

local function callGetViewportSize(layoutLib, pc)
    return layoutLib:GetViewportSize(pc)
end

local function callGetViewportScale(layoutLib, pc)
    return layoutLib:GetViewportScale(pc)
end

local function readVector2D(vec)
    return vec.X, vec.Y
end

local function callSetRenderScale(widget, scaleVec)
    widget:SetRenderScale(scaleVec)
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
    viewportLayoutLib = nil
    viewportLayoutLibFinder = nil
    lastAppliedScale = nil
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

local function resolveViewportLayoutLib()
    if viewportLayoutLibFinder == StaticFindObject then
        if viewportLayoutLib == false then return nil end
        if game.valid(viewportLayoutLib) then return viewportLayoutLib end
    end
    viewportLayoutLibFinder = StaticFindObject
    local found = cachedScriptObject("/Script/UMG.Default__WidgetLayoutLibrary")
    if game.valid(found) then
        viewportLayoutLib = found
        return found
    end
    viewportLayoutLib = false
    return nil
end

local function applyResponsiveScale(context, root)
    if not game.valid(root) or not root.SetRenderScale then return nil end
    local layoutLib = resolveViewportLayoutLib()
    if not game.valid(layoutLib) or not layoutLib.GetViewportSize then return nil end
    local pc = resolvePlayerController(context)
    if not game.valid(pc) then return nil end
    local okSize, sz, sz2 = pcall(callGetViewportSize, layoutLib, pc)
    if not okSize or sz == nil then return nil end

    local vw, vh = nil, nil
    if type(sz) == "number" then
        vw, vh = sz, tonumber(sz2)
    elseif type(sz) == "table" or type(sz) == "userdata" then
        local okXY, xVal, yVal = pcall(readVector2D, sz)
        if okXY then
            vw, vh = tonumber(xVal), tonumber(yVal)
        end
    end
    if not vw or not vh or vw <= 0 or vh <= 0 then return nil end

    if layoutLib.GetViewportScale then
        local okScale, dpiScale = pcall(callGetViewportScale, layoutLib, pc)
        if okScale and type(dpiScale) == "number" and dpiScale > 0.1 and dpiScale < 10 then
            vw = vw / dpiScale
            vh = vh / dpiScale
        end
    end

    local targetScale = 1.0
    if vw < 1744 or vh < 964 then
        targetScale = math.max(0.65, math.min(1.0, (vw - 24) / width, (vh - 24) / height))
    end
    targetScale = math.floor(targetScale * 10000 + 0.5) / 10000

    if lastAppliedScale == nil and targetScale == 1.0 then
        return 1.0
    end
    if lastAppliedScale ~= targetScale then
        local okApply = pcall(callSetRenderScale, root, { X = targetScale, Y = targetScale })
        if okApply then
            lastAppliedScale = targetScale
        end
    end
    return targetScale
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
                -- Removing a sibling shifts valid indices; refresh known input paths on this scan.
                if buttonChildIdx[path] ~= nil then buttonChildIdx[path] = i end
                if path == searchBoxPath then searchBoxChildIdx = i end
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
    lastAppliedScale = nil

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

local function drawGoalConsole(ui, data, en, currentCamp)
    local lang = en and "en-US" or "zh-CN"
    local guest = data.serverGuest == true
    local function productionLabel(status)
        if guest then return nil end
        if status == "ready" or status == "materials" or status == "prerequisite"
            or status == "producing" or status == "blocked" then
            return i18n.t(lang, "goal_production_" .. status)
        end
        return nil
    end

    -- Zone 1: Calm Command Bar (x=28..1692, y=82..204, w=1664, h=122)
    ui.card(28, 82, 1664, 122, palette.surface, palette.border)

    -- Row 1 (y=96..136): Unified Search + Scope Pill + Contextual Action Area (Item vs Building) + Pause/Resume
    local isMaintainMode = (data.goalMode == "maintain")
    local isBuildSelected = (data.selectedKind == "build") and (type(data.selectedBuildId) == "string") and (data.selectedBuildId ~= "")
    local hasItem = data.itemId ~= nil and data.itemId ~= ""
    local searchScope = (data.searchScope == "item" or data.searchScope == "build") and data.searchScope or "all"
    local initialSearch = data.searchDraft ~= nil and data.searchDraft or data.searchQuery or ""
    ui.searchBox(48, 96, 260, 40, initialSearch,
        i18n.t(lang, "search_prompt"), data.forceSearchText == true)
    local scopeActive = (searchScope ~= "all")
    ui.button(316, 96, 66, 40,
        scopeActive and palette.accentBg or palette.button,
        { action = "goalCycleSearchScope" },
        i18n.t(lang, "goal_scope_" .. searchScope),
        12, scopeActive and palette.accent or palette.text,
        scopeActive and palette.accent or palette.border)
    ui.button(390, 96, 78, 40, palette.buttonPrimary, { action = "goalSearchItem" },
        i18n.t(lang, "btn_search"), 13, palette.text, palette.accent)

    local campName = tostring(data.campLabel or i18n.t(lang, "goal_camp_any"))
    local campText
    if campName:sub(1, #"据点 ") == "据点 " or campName:sub(1, #"Base ") == "Base " then
        campText = campName .. " >"
    else
        campText = (en and "Camp: %s >" or "据点：%s >"):format(campName)
    end

    local buildConfirmed = isBuildSelected and data.selectedStatus == "build_confirmed"
    local buildWaiting = isBuildSelected and data.selectedStatus == "build_waiting"
    if guest then
        ui.button(480, 96, 224, 40, palette.button, { action = "goalCycleCamp" },
            campText, 13, palette.text, palette.border)
        ui.button(716, 96, 116, 40, palette.button, { action = "manualRefresh" },
            en and "Refresh" or "刷新", 13, palette.text, palette.border)
        if isBuildSelected then
            ui.text(852, 104, 636, 24, en
                and "Synced stock only · Server confirms manual placement"
                or "联机 · 仅已同步库存 · 手动摆放由服务器确认", 14, palette.accent)
            if data.selectedBuildUnlocked == true then
                ui.button(1500, 96, 172, 40, palette.buttonPrimary,
                    { action = "manualBuild", buildId = data.selectedBuildId },
                    i18n.t(lang, "build_manual_place_btn"), 14, palette.text, palette.accent)
            end
        else
            local atBase = type(currentCamp) == "string" and currentCamp ~= ""
            local transfer = atBase and data.campId and data.campId ~= "*" and data.campId ~= currentCamp
            ui.text(848, 105, 98, 22, transfer and (en and "Transfer" or "调入数量")
                or i18n.t(lang, "goal_qty_label"), 13, palette.muted)
            ui.targetBox(954, 96, 104, 40, data.targetDraft or "",
                transfer and (en and "Quantity" or "数量") or i18n.t(lang, "goal_qty"), data.forceTargetText == true)
            if not data.guestPending and atBase and hasItem and (transfer or data.guestCanOrder == true) then
                local label = transfer and (en and "Transfer to current base" or "调入当前据点")
                    or (en and "Submit to server" or "提交到服务器")
                ui.button(1074, 96, 276, 40, palette.buttonPrimary,
                    { action = transfer and "guestTransfer" or "guestOrder", itemId = data.itemId,
                        campId = data.campId, currentCamp = currentCamp },
                    label, 14, palette.text, palette.accent)
            else
                local hint = data.guestPending and (en and "Awaiting review" or "上一笔请求待核对")
                    or not atBase and (en and "Enter a base" or "请先进入据点")
                    or transfer and (en and "Select an item" or "请选择调入物品")
                    or (en and "Select a recipe" or "请选择可生产的物品")
                ui.card(1074, 96, 276, 40, palette.card, palette.border)
                ui.text(1086, 105, 252, 22, hint, 14, palette.muted)
            end
            ui.text(1366, 104, 306, 24, en and "Online · Synced stock only" or "联机 · 仅已同步库存",
                14, palette.accent)
        end
    elseif isBuildSelected then
        local bLocked = (data.selectedBuildUnlocked == false)
        local bAfford = (data.selectedBuildCanAfford == true)
        local bCanQueue = (not bLocked) and (not bAfford) and (data.selectedBuildCanQueueMissing == true)
        local matSummary = (type(data.selectedBuildMaterials) == "string" and data.selectedBuildMaterials ~= "")
            and data.selectedBuildMaterials
            or (bLocked and i18n.t(lang, "build_locked_tag") or i18n.t(lang, "build_mat_free"))
        if buildWaiting then
            ui.card(480, 96, 318, 40, palette.card, palette.borderFocus)
            ui.text(490, 105, 298, 22, en and "Verifying site and materials" or "正在核对工地与用料", 13, palette.accent)
        elseif bCanQueue then
            ui.button(480, 96, 318, 40, palette.warnBg,
                { action = "queueBuildMissingMaterials", buildId = data.selectedBuildId },
                buildConfirmed and (en and "Queue materials for another →" or "再建一座 · 补齐材料 →")
                    or i18n.t(lang, "build_queue_missing_btn"), 13, palette.warning, palette.warning)
        else
            local matBg = bLocked and palette.dangerBg or (bAfford and palette.goodBg or palette.warnBg)
            local matBorder = bLocked and palette.dangerBorder or (bAfford and palette.good or palette.warning)
            local matCol = bLocked and palette.danger or (bAfford and palette.good or palette.warning)
            ui.card(480, 96, 318, 40, matBg, matBorder)
            ui.text(490, 105, 298, 22, buildConfirmed and not bAfford
                and (en and "More materials needed for another" or "再建一座需要补充材料") or matSummary, 12, matCol)
        end
        ui.button(812, 96, 224, 40, palette.button, { action = "goalCycleCamp" },
            campText, 13, palette.text, palette.border)
        if type(data.pendingBuild) == "table" then
            ui.card(1052, 96, 296, 40, palette.warnBg, palette.warning)
            ui.text(1062, 105, 276, 22,
                en and "Build pending verification…" or "建造待确认 · 请先核验下方提示", 12, palette.warning)
        else
            local canDirect = (not bLocked) and bAfford
            ui.button(1052, 96, 182, 40,
                canDirect and palette.buttonGood or palette.button,
                { action = "orderBuild", buildId = data.selectedBuildId },
                i18n.t(lang, "build_auto_order_btn"), en and 13 or 14,
                canDirect and palette.text or palette.muted,
                canDirect and palette.good or palette.border)
            ui.button(1244, 96, 104, 40,
                bLocked and palette.button or palette.buttonPrimary,
                { action = "manualBuild", buildId = data.selectedBuildId },
                data.stageBeforePlacement and (en and "Prep & place" or "备料后摆放")
                    or i18n.t(lang, "build_manual_place_btn"), 13,
                bLocked and palette.muted or palette.text,
                bLocked and palette.border or palette.accent)
        end
    else
        ui.button(480, 96, 114, 40,
            isMaintainMode and palette.accentBg or palette.button,
            { action = "goalToggleMode" },
            i18n.t(lang, isMaintainMode and "goal_mode_maintain" or "goal_mode_batch"),
            13, isMaintainMode and palette.accent or palette.text,
            isMaintainMode and palette.accent or palette.border)

        ui.text(604, 105, 84, 22,
            i18n.t(lang, isMaintainMode and "goal_maintain_qty_label" or "goal_qty_label"),
            13, palette.muted)
        local initialTarget = data.targetDraft ~= nil and data.targetDraft or ""
        ui.targetBox(694, 96, 104, 40, initialTarget,
            i18n.t(lang, isMaintainMode and "goal_maintain_qty" or "goal_qty"), data.forceTargetText == true)

        ui.button(812, 96, 224, 40, palette.button, { action = "goalCycleCamp" },
            campText, 13, palette.text, palette.border)

        ui.button(1052, 96, 296, 40, palette.buttonGood, { action = "goalAddAndStart" },
            i18n.t(lang, "goal_add_run"), 15, palette.text, palette.good)
    end

    if not guest then
        local autoRunning = data.automation == true
        local autoLabel = autoRunning and i18n.t(lang, "goal_pause_short") or i18n.t(lang, "goal_resume_short")
        local autoFill = autoRunning and palette.button or palette.buttonWarn
        local autoBorder = autoRunning and palette.border or palette.warning
        ui.button(1364, 96, 308, 40, autoFill, { action = "automation" },
            autoLabel, 14, palette.text, autoBorder)
    end

    -- Row 2 (y=148..188): Deduplicated search results (merge selected summary into chip when visible)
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

    local function pickedLabel(prefix, label, stock, status)
        local text = prefix .. tostring(label)
        if stock ~= nil then
            local pending = tonumber(data.selectedPending) or 0
            text = text .. (en and " · %d" or " · 存%d"):format(stock)
            if not guest and pending > 0 then text = text .. (en and "/+%d" or "/产%d"):format(pending) end
        end
        local shared = tonumber(data.selectedGuildShared) or 0
        if shared > 0 then
            return text .. (en and " · Guild %d" or " · 公会箱%d"):format(shared)
        end
        local statusText = productionLabel(status)
        return statusText and text .. " · " .. statusText or text
    end

    local function formatBuildCandidate(prefix, label, isMod, unlocked, canAfford, selected)
        local tag = i18n.t(lang, isMod and "build_tag_mod" or "build_tag_vanilla")
        local stTag
        if guest then
            stTag = unlocked == true and (en and "Unlocked" or "已解锁") or i18n.t(lang, "build_locked_tag")
        elseif selected and buildWaiting then
            stTag = en and "Verifying" or "核验中"
        elseif selected and buildConfirmed then
            stTag = en and "Accepted" or "已确认"
        elseif unlocked == false then
            stTag = i18n.t(lang, "build_locked_tag")
        elseif canAfford == true then
            stTag = en and "Ready" or "可建"
        else
            stTag = en and "Need mat" or "缺料"
        end
        return ("%s%s %s · %s"):format(prefix, tag, tostring(label or ""), stTag)
    end

    if not pickedInVisible then
        local selectedBorder = not hasItem and palette.border
            or (data.selectedStatus == "blocked" and palette.danger
            or (data.selectedStatus == "ready" and palette.good or palette.borderFocus))
        ui.card(48, 148, 320, 40, palette.card, selectedBorder)
        local selectedText
        if isBuildSelected then
            selectedText = formatBuildCandidate(
                i18n.t(lang, "goal_selected_prefix"),
                data.itemLabel or data.selectedBuildId,
                data.selectedBuildIsMod == true,
                data.selectedBuildUnlocked,
                data.selectedBuildCanAfford == true, true)
        elseif hasItem then
            local stock = data.selectedStock ~= nil and (tonumber(data.selectedStock) or 0) or nil
            selectedText = pickedLabel(i18n.t(lang, "goal_selected_prefix"), data.itemLabel or data.itemId,
                stock, data.selectedStatus)
        else
            selectedText = (data.itemLabel and data.itemLabel ~= "" and data.itemLabel) or (en and "Pick an item or building →" or "请搜索或点选物品/建筑 →")
        end
        local selectedColor = not hasItem and palette.muted
            or (data.selectedStatus == "blocked" and palette.danger
            or (data.selectedStatus == "ready" and palette.good or palette.accent))
        ui.text(60, 157, 296, 22, selectedText, 13, selectedColor)
    end

    local chipStartX = pickedInVisible and 48 or 380
    local chipW = pickedInVisible and 397 or 314
    if candPages > 1 then
        ui.button(chipStartX, 148, 32, 40, palette.button, { action = "goalCandPrev" },
            "‹", 15, palette.text, palette.border)
        ui.text(chipStartX + 36, 158, 48, 20, ("%d/%d"):format(candPage, candPages), 12, palette.muted)
        ui.button(chipStartX + 88, 148, 32, 40, palette.button, { action = "goalCandNext" },
            "›", 15, palette.text, palette.border)
        chipStartX, chipW = chipStartX + 132, chipW - 33
    end
    local chipStride = chipW + 12

    for i = 1, visibleCandCount do
        local cand = candidates[i]
        local cx = chipStartX + (i - 1) * chipStride
        local isPicked = hasItem and cand.id == data.itemId
        local isBuildCand = (cand.kind == "build")
        local chipLabel
        if isBuildCand then
            chipLabel = formatBuildCandidate(
                isPicked and "✓ " or "",
                cand.label or cand.buildId or cand.id,
                cand.isMod == true,
                cand.unlocked,
                cand.canAfford == true, isPicked)
        elseif isPicked then
            local label = tostring(cand.label or data.itemLabel or cand.id or "")
            local selStock = data.selectedStock ~= nil and tonumber(data.selectedStock) or (cand.stock ~= nil and tonumber(cand.stock) or nil)
            chipLabel = pickedLabel("✓ ", label, selStock, data.selectedStatus or cand.status)
        else
            chipLabel = cand.label or tostring(cand.id or "")
            if cand.stock ~= nil then
                chipLabel = (en and "%s (%d)" or "%s (存%d)"):format(chipLabel, tonumber(cand.stock) or 0)
            end
            local candidateStatus = productionLabel(cand.status)
            if candidateStatus then chipLabel = chipLabel .. " · " .. candidateStatus end
        end
        local chipFill = isPicked and palette.accentBg or palette.card
        local chipBorder = isPicked and palette.accent
            or (cand.status == "blocked" and palette.danger
            or (cand.status == "ready" and palette.good or palette.border))
        local chipTextColor = (isBuildCand and cand.unlocked == false) and palette.muted or palette.text
        ui.button(cx, 148, chipW, 40, chipFill,
            { action = "goalPickItem", id = cand.id }, chipLabel, 13, chipTextColor, chipBorder)
    end

    -- Keep the existing inline validation for production goal input.
    local selectionMessage = data.targetError
    if (not selectionMessage or selectionMessage == "") and not isBuildSelected
        and data.selectedStatus == "blocked" then
        selectionMessage = data.selectedReason
    end
    ui.textSlot(48, 210, 1624, 20, guest and "" or selectionMessage or "", 12, palette.danger)

    -- Zone 2 Left Column (x=28..1068, y=236..916, w=1040, h=680): Production Goals
    ui.card(28, 236, 1040, 680, palette.surface, palette.border)
    local summary = data.summary or {}
    local facilityCount = summary.facilities or 0
    ui.text(50, 252, 200, 26, guest and (en and "Base activity" or "据点动态")
        or i18n.t(lang, facilityCount > 0 and "build_facilities_title" or "goal_active_list"),
        17, palette.text)
    local totalCount = summary.total or #(data.rows or {})
    local activeCount = summary.active or 0
    local metCount = summary.met or 0
    local blockedCount = summary.blocked or 0
    local summaryFormat = facilityCount > 0
        and (en and "Tasks %d · Running %d · Met %d" or "任务 %d · 执行中 %d · 已达标 %d")
        or (en and "Total %d · Running %d · Met %d" or "共 %d 项 · 执行中 %d · 已达标 %d")
    local summaryText = summaryFormat:format(totalCount, activeCount, metCount)
    if blockedCount > 0 then
        summaryText = summaryText .. (en and (" · Blocked %d"):format(blockedCount) or (" · 阻塞 %d"):format(blockedCount))
    end
    if facilityCount > 0 then
        summaryText = totalCount == 0 and i18n.t(lang, "goal_empty")
            or summaryText .. (en and " · Facilities %d" or " · 设施 %d"):format(facilityCount)
    end
    if guest then
        summaryText = (en and "%d synced entries" or "已同步 %d 项"):format(#(data.rows or {}))
    end
    ui.text(260, 256, 610, 20, summaryText, 13, blockedCount > 0 and palette.danger or palette.muted)

    local rows = data.rows or {}
    local pages = math.max(1, data.pages or math.ceil(math.max(1, #rows) / 7))
    local page = math.max(1, math.min(data.page or 1, pages))
    if pages > 1 then
        ui.button(898, 248, 38, 32, palette.button, { action = "prevPage" },
            "‹", 15, palette.text, palette.border)
        ui.text(942, 254, 56, 20, ("%d/%d"):format(page, pages), 13, palette.muted)
        ui.button(1004, 248, 38, 32, palette.button, { action = "nextPage" },
            "›", 15, palette.text, palette.border)
    end
    ui.box(48, 290, 1000, 1, palette.hairline)

    if #rows == 0 then
        ui.wrap(120, 540, 840, 72, guest and (en and "No synced base activity" or "暂无已同步的据点动态")
            or i18n.t(lang, "goal_empty"), 15, palette.muted)
    else
        local first = data.first or ((page - 1) * 7 + 1)
        local last = math.min(data.last or math.min(page * 7, #rows), first + 6, #rows)
        for idx = first, last do
            local row = rows[idx]
            local rowOffset = idx - first
            local ry = 304 + rowOffset * 86
            if row.facilityId then
                local farm = row.facilityKind == "farm"
                local badge = i18n.t(lang, farm and "build_farm_badge" or "build_facility_badge")
                ui.box(48, ry, 1000, 76, (rowOffset % 2 == 0) and palette.card or palette.cardAlt)
                ui.box(48, ry + 75, 1000, 1, palette.hairline)
                ui.box(64, ry + 11, 76, 22, palette.accentBg)
                ui.text(72, ry + 13, 60, 18, badge, 11, palette.accent)
                ui.text(152, ry + 9, 308, 24, row.label or badge, 15, palette.text)
                ui.text(472, ry + 12, 258, 20, row.campLabel, 12, palette.muted)
                ui.text(742, ry + 12, 98, 20, "#" .. row.facilityId:sub(1, 8), 12, palette.muted)
                ui.text(64, ry + 41, 368, 22, i18n.t(lang, "build_facility_current_fmt"):format(row.currentLabel),
                    13, palette.text)
                if not guest then
                    local targetKey = row.pendingSwitch and "build_facility_requested_fmt" or "build_facility_next_fmt"
                    ui.text(444, ry + 41, 396, 22, i18n.t(lang, targetKey):format(row.targetLabel),
                        13, row.pendingSwitch and palette.warning or palette.accent)
                    if row.pendingSwitch then
                        ui.text(852, ry + 27, 184, 22, i18n.t(lang, "build_facility_pending"), 12, palette.warning)
                    else
                        ui.button(852, ry + 20, 184, 36, palette.button,
                            { action = farm and "cycleFarmCrop" or "cycleFacilityMode", id = row.facilityId },
                            i18n.t(lang, farm and "build_cycle_farm_btn" or "build_cycle_facility_btn"),
                            13, palette.accent, palette.borderFocus)
                    end
                end
            elseif row.isBuildSite == true then
                local progress = math.max(0, math.min(1, tonumber(row.progress) or 0))
                local pct = math.floor(progress * 100 + 0.5)
                local assigned = math.max(0, math.floor(tonumber(row.assignedCount) or 0))
                local maxW = math.max(0, math.floor(tonumber(row.maxWorkers) or 0))
                local working = assigned > 0
                local siteState = i18n.t(lang, working and "build_site_working" or "build_site_waiting")
                local rowBg = (rowOffset % 2 == 0) and palette.card or palette.cardAlt
                ui.box(48, ry, 1000, 76, rowBg)
                ui.box(48, ry + 75, 1000, 1, palette.hairline)
                ui.box(48, ry, 3, 76, palette.accent)

                ui.box(64, ry + 11, 48, 22, palette.accentBg)
                ui.text(68, ry + 13, 40, 18, i18n.t(lang, "build_site_badge"), 11, palette.accent)

                local siteName = tostring(row.itemLabel or row.label or row.siteId or "")
                ui.text(120, ry + 9, 188, 24, siteName, 15, palette.text)

                local siteCamp = tostring(row.campLabel or row.camp or "")
                ui.text(316, ry + 12, 110, 20, siteCamp, 12, palette.muted)

                ui.box(434, ry + 10, 114, 24, working and palette.goodBg or palette.accentBg)
                ui.text(442, ry + 13, 98, 18, siteState, 12, working and palette.good or palette.accent)

                local progText
                if maxW > 0 then
                    progText = (en and "%d%% · %d/%d Pals" or "%d%% · %d/%d 帕鲁"):format(pct, assigned, maxW)
                elseif assigned > 0 then
                    progText = (en and "%d%% · %d Pals" or "%d%% · %d 帕鲁"):format(pct, assigned)
                else
                    progText = ("%d%%"):format(pct)
                end
                ui.text(558, ry + 10, 204, 22, progText, 13, palette.accent)

                local metaText = guest and "" or (type(row.etaHint) == "string" and row.etaHint ~= "")
                    and row.etaHint
                    or (en and "Auto-assigning Handiwork Pals" or "自动指派手工作业帕鲁施工中")
                ui.textSlot(64, ry + 37, 698, 16, metaText, 11, palette.muted)
                drawProgressBar(ui, 64, ry + 58, 698, 6, progress, palette.barCyan)

                if not guest then
                    ui.button(956, ry + 20, 80, 36, palette.buttonClose,
                        { action = "cancelBuildSite", id = row.siteId or row.id },
                        i18n.t(lang, "build_cancel_site_btn"), 12, palette.muted, palette.border)
                end
            else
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
                stateLabel = productionLabel("blocked") or stateLabel
            end
            local isReady = (not isBlocked and not isPaused and not isMet and not isSyncing and row.productionStatus == "ready")
            local isExternalRow = (type(row.sourceLabel) == "string" and row.sourceLabel ~= "")
                or (type(row.sourceMod) == "string" and row.sourceMod ~= "" and row.sourceMod ~= "player" and row.sourceMod ~= "local")
            local reservedQty = tonumber(row.reservedQty) or 0
            local hasReserved = reservedQty > 0

            local toneColor = isBlocked and palette.danger
                or (isMet and palette.good
                or (isPaused and palette.subtle
                or (isReady and palette.good or palette.accent)))
            local badgeColor = isReady and palette.good or toneColor
            local statePillBg = isBlocked and palette.dangerBg
                or ((isMet or isReady) and palette.goodBg
                or (isPaused and palette.cardHover or palette.accentBg))
            local barColor = isBlocked and palette.barRed
                or (isMet and palette.barGreen
                or (isPaused and palette.subtle or palette.barCyan))

            -- Clean elevated row (zero heavy double borders) + 3px left semantic status bar + 1px bottom hairline
            local rowBg = isBlocked and palette.dangerBg or ((rowOffset % 2 == 0) and palette.card or palette.cardAlt)
            ui.box(48, ry, 1000, 76, rowBg)
            ui.box(48, ry + 75, 1000, 1, isBlocked and palette.danger or palette.hairline)
            ui.box(48, ry, 3, 76, toneColor)

            -- Top line (y = ry+10..ry+34): Mode pill + Item + Camp + State pill + Quantity
            ui.box(64, ry + 11, 48, 22, isMaintain and palette.accentBg or palette.cardHover)
            ui.text(68, ry + 13, 40, 18,
                i18n.t(lang, isMaintain and "goal_badge_maintain" or "goal_badge_batch"),
                11, isMaintain and palette.accent or palette.muted)

            local rowItem = row.itemLabel or row.label or tostring(row.item or row.itemId or "")
            ui.text(120, ry + 9, 188, 24, rowItem, 15, palette.text)

            local rowCamp = row.campLabel or row.camp or i18n.t(lang, "goal_camp_any")
            ui.text(316, ry + 12, 110, 20, rowCamp, 12, palette.muted)

            ui.box(434, ry + 10, 114, 24, statePillBg)
            ui.text(442, ry + 13, 98, 18, stateLabel, 12, badgeColor)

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
            ui.text(558, ry + 10, 204, 22, qtyText, 13, isBlocked and palette.danger or palette.text)

            -- Middle meta sub-line (y = ry+37..ry+53): progressive disclosure [source] / reservation + ETA hint
            local metaParts = {}
            if isExternalRow then
                local srcTag = (type(row.sourceLabel) == "string" and row.sourceLabel ~= "") and row.sourceLabel or tostring(row.sourceMod)
                metaParts[#metaParts + 1] = "[" .. srcTag .. "]"
            end
            if hasReserved then
                metaParts[#metaParts + 1] = i18n.t(lang, "res_badge_fmt"):format(math.floor(reservedQty))
            end
            if type(row.etaHint) == "string" and row.etaHint ~= "" then
                metaParts[#metaParts + 1] = row.etaHint
            end
            local metaText = #metaParts > 0 and table.concat(metaParts, " · ") or ""
            local metaColor = isBlocked and palette.warning
                or (isExternalRow and palette.sourceExt
                or (hasReserved and palette.warning or palette.muted))
            ui.textSlot(64, ry + 37, 698, 16, metaText, 11, metaColor)

            -- Bottom progress bar (y = ry+58..ry+64)
            drawProgressBar(ui, 64, ry + 58, 698, 6, ratio, barColor)

            -- Right-side controls cleanly aligned on ONE balanced vertical axis (y = ry+20..ry+56, h=36)
            if not guest then
                local highPriority = row.priority == 1
                local priorityKey = highPriority and "goal_priority_high"
                    or (row.priority == -1 and "goal_priority_low" or "goal_priority_normal")
                ui.button(776, ry + 20, 108, 36,
                    highPriority and palette.accentBg or palette.button,
                    { action = "goalCyclePriority", id = row.id },
                    i18n.t(lang, priorityKey), en and 11 or 12,
                    highPriority and palette.accent or palette.text,
                    highPriority and palette.accent or palette.border)

                local toggleLabel = isPaused and (en and "Resume" or "启用") or (en and "Pause" or "暂停")
                local toggleFill = isPaused and palette.buttonPrimary or palette.button
                ui.button(894, ry + 20, 72, 36, toggleFill, { action = "goalToggle", id = row.id },
                    toggleLabel, 12, palette.text, isPaused and palette.accent or palette.border)
                ui.button(976, ry + 20, 60, 36, palette.buttonClose, { action = "goalRemove", id = row.id },
                    en and "Del" or "删除", 12, palette.muted, palette.border)
            end
            end
        end
    end

end

local function drawGuestSelection(ui, data, en)
    local lang = en and "en-US" or "zh-CN"
    ui.card(1092, 236, 600, 368, palette.surface, palette.border)
    ui.text(1112, 252, 560, 26, data.campLabel or i18n.t(lang, "goal_camp_any"), 17, palette.text)
    ui.box(1112, 288, 560, 1, palette.hairline)
    if not data.itemId and not data.selectedBuildId then
        ui.text(1112, 312, 560, 28, i18n.t(lang, "search_prompt"), 15, palette.muted)
        return
    end
    ui.wrap(1112, 312, 560, 62, data.itemLabel or data.selectedBuildId or data.itemId, 19, palette.text)
    if data.selectedKind == "build" then
        local unlocked = data.selectedBuildUnlocked == true
        ui.text(1112, 392, 560, 26, unlocked and (en and "Unlocked" or "已解锁")
            or i18n.t(lang, "build_locked_tag"), 15, unlocked and palette.good or palette.warning)
        ui.wrap(1112, 436, 560, 144, data.selectedBuildMaterials, 14, palette.muted)
    else
        ui.text(1112, 392, 560, 34, (en and "Synced stock  " or "已同步库存  ")
            .. tostring(data.selectedStock or "—"), 18, palette.accent)
        if data.selectedGuildShared ~= nil then
            ui.text(1112, 442, 560, 28, (en and "Guild chest  " or "公会箱  ")
                .. tostring(data.selectedGuildShared), 15, palette.muted)
        end
        ui.wrap(1112, 492, 560, 96, en
            and "Choose Global or this base for a one-time production order here. Choose another base to bring its stock here."
            or "选择全局或当前据点，在本据点提交一次生产订单。选择其他据点，从那里调入物品。", 14, palette.muted)
    end
end

local function drawFactoryStatus(ui, data, en)
    local lang = en and "en-US" or "zh-CN"
    local autoRunning = data.automation == true
    -- Zone 2 Right Column (x=1092..1692, y=236..916, w=600, h=680): 2 Clean Cards
    -- Card 1 — Factory Status + Dispatched Pals + Expedition (x=1092, y=236, w=600, h=368 -> y=236..604)
    local isStatusBlocked = data.blocked ~= nil and data.blocked ~= false
    local isStatusSyncing = data.status == "syncing"
    local statusText, statusColor, statusPillBg
    if isStatusBlocked then
        statusText = en and "Needs review" or "需人工核验"
        statusColor = palette.danger
        statusPillBg = palette.dangerBg
    elseif isStatusSyncing then
        statusText = en and "Syncing" or "同步中"
        statusColor = palette.accent
        statusPillBg = palette.accentBg
    elseif autoRunning then
        statusText = en and "Running" or "运行中"
        statusColor = palette.good
        statusPillBg = palette.goodBg
    else
        statusText = en and "Paused" or "已暂停"
        statusColor = palette.muted
        statusPillBg = palette.cardAlt
    end

    ui.card(1092, 236, 600, 368, isStatusBlocked and palette.dangerBg or palette.surface,
        isStatusBlocked and palette.danger or palette.border)
    ui.text(1112, 252, 150, 26, i18n.t(lang, "goal_status_card"), 17, palette.text)
    ui.textSlot(1266, 256, 236, 20, data.sharedStatus or "", 12, palette.accent)
    ui.card(1510, 250, 162, 28, statusPillBg, statusColor)
    ui.text(1520, 254, 142, 20, statusText, 12, statusColor)
    ui.box(1112, 288, 560, 1, palette.hairline)

    ui.wrap(1112, 296, 560, 38, data.currentAction or "", 14,
        isStatusBlocked and palette.danger or palette.text)
    ui.box(1112, 340, 560, 1, palette.hairline)

    -- Dispatched Pals & Expedition sub-header
    local palsHdrW = en and 124 or 72
    local expSumX = 1112 + palsHdrW + 8
    ui.text(1112, 350, palsHdrW, 20, i18n.t(lang, "goal_pals_card"), 12, palette.muted)
    local expAction = data.expeditionActionKind
    if expAction == "start" then
        if data.expeditionSummary and data.expeditionSummary ~= "" then
            ui.text(expSumX, 350, 1500 - expSumX, 20, data.expeditionSummary, 12, palette.accent)
        end
        ui.button(1508, 346, 164, 28,
            palette.buttonPrimary,
            { action = "runExpeditionNow" },
            i18n.t(lang, "goal_exp_run_now"),
            12, palette.text,
            palette.accent)
    elseif data.expeditionSummary and data.expeditionSummary ~= "" then
        ui.text(expSumX, 350, 1672 - expSumX, 20, data.expeditionSummary, 12, palette.accent)
    end

    local dispatchedPals = data.dispatchedPals or {}
    if #dispatchedPals == 0 then
        ui.text(1112, 418, 560, 24, i18n.t(lang, "goal_pals_empty"), 13, palette.muted)
    else
        for i = 1, math.min(3, #dispatchedPals) do
            local pal = dispatchedPals[i]
            local py = 380 + (i - 1) * 40
            local isExpedition = (pal.kind == "expedition")
            local isGather = (pal.kind == "gather" or pal.kind == "gathering" or pal.kind == "mining")
            local stripeColor
            if isExpedition then
                stripeColor = (pal.expState == 3) and palette.warning or palette.accent
            else
                stripeColor = isGather and palette.accent or palette.good
            end
            ui.box(1112, py, 560, 36, (i % 2 == 1) and palette.card or palette.cardAlt)
            ui.box(1112, py, 3, 36, stripeColor)

            ui.text(1124, py + 8, 134, 20, tostring(pal.name or ""), 13, palette.text)

            local targetParts = {}
            if pal.target and pal.target ~= "" then targetParts[#targetParts + 1] = tostring(pal.target) end
            if pal.suitLabel and pal.suitLabel ~= "" then
                local sLbl = tostring(pal.suitLabel)
                local rankNum = tonumber(pal.rank)
                if rankNum and rankNum > 0 and not sLbl:find("Lv%.", 1) then
                    sLbl = sLbl .. "Lv." .. tostring(math.floor(rankNum))
                    if pal.rankSource == "base" then sLbl = sLbl .. (en and " (base)" or "（基础）") end
                elseif pal.rankSource == "none" then
                    sLbl = sLbl .. (en and " (none)" or "（无）")
                elseif pal.rankUnknown then
                    sLbl = sLbl .. (en and " (unread)" or "（未读取）")
                end
                targetParts[#targetParts + 1] = sLbl
            end
            ui.text(1266, py + 8, 228, 20, table.concat(targetParts, " · "), 12, palette.accent)

            if isExpedition then
                local expColor = (pal.expState == 3) and palette.warning or palette.accent
                ui.text(1502, py + 8, 160, 20, tostring(pal.stateLabel or ""), 12, expColor)
            else
                local sanNum = tonumber(pal.sanity)
                local sanParts = {}
                if sanNum then sanParts[#sanParts + 1] = ("SAN %d%%"):format(math.floor(sanNum + 0.5)) end
                if pal.stateLabel and pal.stateLabel ~= "" then sanParts[#sanParts + 1] = tostring(pal.stateLabel) end
                local sanColor = (sanNum and sanNum < 50) and palette.danger or palette.good
                ui.text(1502, py + 8, 160, 20, table.concat(sanParts, " · "), 12, sanColor)
            end
        end
    end

    -- Card 1 Footer: dedicated full-width status line + 2 symmetric strategy toggles below
    ui.box(1112, 506, 560, 1, palette.hairline)
    if data.palPlanNote and data.palPlanNote ~= "" then
        ui.wrap(1112, 514, 560, 36, data.palPlanNote, 12, palette.muted)
    end
    local expAutoOn = data.autoExpedition == true
    ui.button(1112, 558, 274, 34,
        expAutoOn and palette.goodBg or palette.button,
        { action = "toggleAutoExpedition" },
        i18n.t(lang, expAutoOn and "goal_exp_auto_on" or "goal_exp_auto_off"),
        12, expAutoOn and palette.good or palette.text,
        expAutoOn and palette.good or palette.border)
    local palAutoOn = data.palAutoDispatch ~= false
    ui.button(1398, 558, 274, 34,
        palAutoOn and palette.goodBg or palette.button,
        { action = "togglePalAutoDispatch" },
        i18n.t(lang, palAutoOn and "goal_pal_auto_on" or "goal_pal_auto_off"),
        12, palAutoOn and palette.good or palette.text,
        palAutoOn and palette.good or palette.border)

end

local function drawAlerts(ui, data, en)
    local lang = en and "en-US" or "zh-CN"
    local isBuildSelected = data.selectedKind == "build" and type(data.selectedBuildId) == "string" and data.selectedBuildId ~= ""
    -- Build, placement and facility feedback share the existing exception card.
    local exceptions = data.exceptions or {}
    local pendingBuild = type(data.pendingBuild) == "table" and data.pendingBuild or nil
    local feedback = type(data.buildFeedback) == "string" and data.buildFeedback or ""
    local feedbackTone = data.buildFeedbackTone
    if data.guestPending and feedback == "" then
        feedback = en and "Check the order or stock at both bases before unlocking."
            or "请先核对订单或两端据点的库存，再解除锁定。"
        feedbackTone = "warn"
    elseif pendingBuild then
        if feedback == "" then
            feedback = (en and "Pending build: %s · %s" or "待核验建造：%s · %s")
                :format(tostring(data.pendingBuildCamp or pendingBuild.campId or ""),
                    tostring(pendingBuild.buildId or ""))
            feedbackTone = "warn"
        end
        feedback = (en and "Verify site and materials before clearing.\n"
            or "核验工地与材料后再解除。\n") .. feedback
    elseif feedback == "" and isBuildSelected and not data.selectedBuildCanAfford then
        feedback = data.selectedBuildUnlocked == false and data.selectedReason or data.selectedBuildMaterials
        feedbackTone = "warn"
    end
    for _, exc in ipairs(exceptions) do
        if exc.isBuildAlert and not pendingBuild then feedback = ""; break end
    end
    local hasFeedback = type(feedback) == "string" and feedback ~= ""
    local feedbackOk = hasFeedback and (feedbackTone == "good" or feedbackTone == "ok")
        and not pendingBuild and not data.guestPending
    local feedbackError = hasFeedback and (feedbackTone == "danger" or feedbackTone == "error")
    local hasCritical = data.needsReview == true or feedbackError
    if not hasCritical then
        for i = 1, #exceptions do
            if exceptions[i] and exceptions[i].severity ~= "warn" then
                hasCritical = true
                break
            end
        end
    end
    local hasAlerts = #exceptions > 0 or data.needsReview == true or (hasFeedback and not feedbackOk)
    local card2Border = hasCritical and palette.danger or (hasAlerts and palette.warning or palette.border)
    local card2TitleColor = hasCritical and palette.danger or (hasAlerts and palette.warning or palette.text)
    ui.card(1092, 620, 600, 296, palette.surface, card2Border)
    ui.text(1112, 634, 260, 26, i18n.t(lang, "goal_alert_card"), 17, card2TitleColor)
    if #exceptions > 0 then
        ui.text(1386, 638, 286, 20,
            en and "Click any alert to trace & retry" or "点击任意项查看原因与解决路径",
            12, palette.muted)
    end
    ui.box(1112, 668, 560, 1, palette.hairline)

    local maxExc = data.needsReview == true and 3 or 4
    local visibleExceptions = math.min(maxExc, #exceptions)
    if not hasAlerts and not hasFeedback then
        ui.box(1112, 686, 560, 76, palette.goodBg)
        ui.box(1112, 686, 3, 76, palette.good)
        ui.text(1130, 712, 526, 24, en and "✓ No alerts" or "✓ 暂无异常提醒", 14, palette.good)
    else
        for i = 1, visibleExceptions do
            local exc = exceptions[i]
            local ey = 680 + (i - 1) * 46
            local isWarn = (exc.severity == "warn")
            local rowBg = isWarn and palette.warnBg or palette.dangerBg
            local rowBorder = isWarn and palette.warning or palette.dangerBorder
            local rowTone = isWarn and palette.warning or palette.danger
            ui.button(1112, ey, 560, 40, rowBg,
                { action = "inspectException", index = i },
                "", 13, palette.text, rowBorder)
            ui.box(1112, ey, 3, 40, rowTone)
            ui.text(1126, ey + 9, 174, 22, exc.title or exc.code or "", 13, rowTone)
            ui.text(1308, ey + 9, 336, 22, exc.detail or "", 13, palette.text)
            ui.text(1650, ey + 9, 18, 22, "›", 15, rowTone)
        end
    end

    if hasFeedback then
        local fy = 680 + visibleExceptions * 46
        local fh = math.min(76, (data.needsReview == true and 858 or 904) - fy)
        local tone = feedbackError and palette.danger or (feedbackOk and palette.good or palette.warning)
        local bg = feedbackError and palette.dangerBg or (feedbackOk and palette.goodBg or palette.warnBg)
        ui.box(1112, fy, 560, fh, bg)
        ui.box(1112, fy, 3, fh, tone)
        ui.wrap(1126, fy + 3, pendingBuild and 376 or 530, fh - 6, feedback, 13, tone)
        if pendingBuild then
            local action = data.reviewingBuild == true and "confirmBuildReview" or "reviewBuild"
            local label = data.reviewingBuild == true and "build_pending_confirm_btn" or "build_pending_review_btn"
            ui.button(1510, fy + math.floor((fh - 32) / 2), 154, 32, palette.button, { action = action },
                i18n.t(lang, label), 12, palette.warning, palette.warning)
        end
    end

    if data.guestPending then
        local confirm = data.guestConfirm == true
        local label = confirm and (en and "Confirm unlock without resending" or "确认解锁，不重发")
            or (en and "I've checked · Unlock" or "我已核对 · 解除锁定")
        ui.button(1112, 860, 560, 38, confirm and palette.dangerBg or palette.warnBg,
            { action = "guestAcknowledge", confirm = confirm }, label, 14, palette.text,
            confirm and palette.dangerBorder or palette.warning)
    elseif data.needsReview == true then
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
    ui.box(0, 0, width, height, palette.scrim, 0)
    ui.card(340, 148, 1040, 644, palette.modalBg, palette.danger)
    ui.box(340, 148, 1040, 3, palette.danger)

    ui.text(368, 168, 910, 32, tostring(modal.title or i18n.t(lang, "review_title")), 19, palette.danger)
    ui.button(1312, 166, 44, 34, palette.buttonClose, { action = "closeReviewModal" },
        "✕", 15, palette.text, palette.border)
    ui.box(364, 210, 992, 1, palette.hairline)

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

            ui.box(370, iy, 980, 78, palette.dangerBg)
            ui.box(370, iy + 77, 980, 1, palette.hairline)
            ui.box(370, iy, 3, 78, badgeColor)

            -- Line 1: kind badge + item + camp + reasonLabel/status
            ui.text(380, iy + 8, 68, 20, badgeText, 12, badgeColor)
            ui.text(456, iy + 8, 228, 20, tostring(entry.item or ""), 14, palette.white)
            ui.text(692, iy + 8, 310, 20, tostring(entry.camp or ""), 13, palette.accent)
            local reasonText = (entry.reasonLabel and entry.reasonLabel ~= "")
                and tostring(entry.reasonLabel) or tostring(entry.status or "")
            ui.text(1010, iy + 8, 332, 20, reasonText, 13, badgeColor)

            -- Line 2: evidence or detail
            local evidenceText = (entry.evidence and entry.evidence ~= "")
                and tostring(entry.evidence) or tostring(entry.detail or "")
            if evidenceText ~= "" then
                ui.text(380, iy + 32, 962, 18, evidenceText, 12, palette.text)
            end

            -- Line 3: checkHint
            if entry.checkHint and entry.checkHint ~= "" then
                ui.text(380, iy + 53, 850, 18, tostring(entry.checkHint), 12, palette.muted)
            end
            if entry.readOnly then
                ui.text(1240, iy + 52, 102, 18, en and "Retained" or "保留记录", 12, palette.warning)
            elseif entry.orderId and #items > 1 then
                local selected = modal.selectedId == entry.orderId
                ui.button(1238, iy + 51, 108, 24, selected and palette.buttonGood or palette.button,
                    { action = "selectReviewOrder", orderId = entry.orderId },
                    selected and (en and "Selected" or "已选") or (en and "Review This" or "核对本笔"),
                    12, palette.text, selected and palette.good or palette.border)
            end
        end
        if #items > 4 then
            ui.text(380, 632, 962, 22, i18n.t(lang, "review_more"):format(#items - 4), 13, palette.warning)
        end
    end

    -- Clearing an uncertain linked operation must never resume its batch.
    local keepPaused
    if modal.selectedId then
        for _, entry in ipairs(items) do
            if entry.orderId == modal.selectedId and (entry.reasonCode == "native_order_ended"
                or entry.reasonCode == "planner_transfer_unconfirmed") then
                keepPaused = entry
                break
            end
        end
    end
    local canAck = modal.canAcknowledge == true
    local pauseHint = (not canAck) and modal.pauseHint and tostring(modal.pauseHint) or nil
    if canAck and keepPaused and keepPaused.pauseHint then
        canAck, pauseHint = false, keepPaused.pauseHint
    end
    if pauseHint and pauseHint ~= "" then
        ui.card(364, 674, 992, 36, palette.warnBg, palette.warning)
        ui.text(380, 681, 960, 22, pauseHint, 13, palette.warning)
    end

    -- Bottom action bar
    if canAck then
        if not keepPaused then
            ui.button(364, 720, 360, 44, palette.buttonGood, { action = "acknowledgeAndResume", orderId = modal.selectedId },
                i18n.t(lang, "review_ack_resume_btn"), en and 14 or 15, palette.text, palette.good)
        end
        ui.button(keepPaused and 364 or 738, 720, 260, 44, palette.button, { action = "acknowledge", orderId = modal.selectedId },
            i18n.t(lang, "review_ack_pause_btn"), en and 13 or 14, palette.text, palette.border)
    elseif modal.needsPause == true then
        ui.button(364, 720, 300, 44, palette.buttonWarn, { action = "automation" },
            i18n.t(lang, "review_pause_first"), en and 14 or 15, palette.text, palette.warning)
    end
    ui.button(1226, 720, 130, 44, palette.buttonClose, { action = "closeReviewModal" },
        i18n.t(lang, "btn_close"), 14, palette.text, palette.border)
end

-- Exception Trace & Resolution Modal Overlay (pooled, zero ClearChildren, blocks background clicks)
local function drawExceptionDetail(ui, exc, en)
    local lang = en and "en-US" or "zh-CN"
    local isWarn = (exc.severity == "warn")
    local accentColor = isWarn and palette.warning or palette.danger
    local summaryBg = isWarn and palette.warnBg or palette.dangerBg
    local summaryBorder = isWarn and palette.warning or palette.dangerBorder
    if ui.beginModalOverlay then ui.beginModalOverlay() end
    ui.box(0, 0, width, height, palette.scrim, 0)
    ui.card(360, 150, 1000, 640, palette.modalBg, accentColor)
    ui.box(360, 150, 1000, 3, accentColor)

    ui.text(388, 170, 880, 32, i18n.t(lang, "goal_exc_detail_title"), 19, accentColor)
    ui.button(1296, 168, 44, 34, palette.buttonClose, { action = "closeExceptionDetail" },
        "✕", 15, palette.text, palette.border)
    ui.box(384, 214, 952, 1, palette.hairline)

    -- Section 1: Blocked Goal / Order Summary
    ui.card(384, 228, 952, 112, summaryBg, summaryBorder)
    ui.box(384, 228, 3, 112, accentColor)
    ui.text(404, 240, 912, 28, tostring(exc.title or exc.code or ""), 17, accentColor)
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
        exc.expeditionIssue and exc.expeditionIssue.other and (en and "Dispatch to alternate" or "改派至建议目的地")
            or (exc.isBuildAlert or exc.expeditionIssue) and (en and "↻ Refresh status" or "↻ 重新核对状态")
            or (en and "↻ Re-plan & Retry" or "↻ 立即重规划并重试"), 14, palette.text, palette.good)
    ui.button(1206, 720, 130, 42, palette.buttonClose, { action = "closeExceptionDetail" },
        i18n.t(lang, "btn_close"), 14, palette.text, palette.border)
end

-- Pooled Industrial Engine & Base Status Inspector Modal (w=1080, h=640 centered at x=320, y=150)
local function drawInspectorModal(ui, inspector, en)
    local lang = en and "en-US" or "zh-CN"
    if ui.beginModalOverlay then ui.beginModalOverlay() end
    ui.box(0, 0, width, height, palette.scrim, 0)
    ui.card(320, 150, 1080, 640, palette.modalBg, palette.border)
    ui.box(320, 150, 1080, 3, palette.sourceExt)

    local demands = type(inspector.demands) == "table" and inspector.demands
        or (type(inspector.externalDemands) == "table" and inspector.externalDemands or {})
    local reservations = type(inspector.reservations) == "table" and inspector.reservations
        or (type(inspector.activeReservations) == "table" and inspector.activeReservations or {})
    local bases = type(inspector.bases) == "table" and inspector.bases
        or (type(inspector.baseStates) == "table" and inspector.baseStates
            or (type(inspector.camps) == "table" and inspector.camps or {}))

    -- Header (y=166..202)
    ui.text(344, 170, 520, 30, tostring(inspector.title or i18n.t(lang, "inspector_title")), 19, palette.text)
    local summaryCounters = (en and "Demands %d · Reservations %d · Bases %d" or "外部需求 %d · 战略预留 %d · 据点 %d"):format(
        #demands, #reservations, #bases)
    ui.text(880, 175, 436, 22, summaryCounters, 13, palette.muted)
    ui.button(1332, 168, 44, 34, palette.buttonClose, { action = "closeInspector" },
        "✕", 15, palette.text, palette.border)
    ui.box(344, 212, 1032, 1, palette.hairline)

    -- Section 1: External Demands (y=222..382)
    ui.text(344, 222, 420, 22, i18n.t(lang, "inspector_sec_demands"), 14, palette.sourceExt)
    if #demands == 0 then
        ui.box(344, 250, 1032, 42, palette.cardAlt)
        ui.text(360, 261, 1000, 20, i18n.t(lang, "inspector_empty_demands"), 13, palette.muted)
    else
        for i = 1, math.min(4, #demands) do
            local d = demands[i]
            local ry = 248 + (i - 1) * 34
            local statusStr = tostring(d.statusLabel or d.status or "")
            local isBlocked = (d.status == "blocked" or d.status == "failed" or d.status == "expired")
            local isDone = (d.status == "completed" or d.status == "met" or d.status == "done")
            local isWarn = (d.status == "paused" or d.status == "unloaded" or d.status == "warning")
            local barCol = isBlocked and palette.danger
                or (isDone and palette.good
                or (isWarn and palette.warning or palette.sourceExt))
            ui.box(344, ry, 1032, 30, (i % 2 == 1) and palette.card or palette.cardAlt)
            ui.box(344, ry, 3, 30, barCol)

            local src = tostring(d.sourceLabel or d.sourceMod or d.modId or d.source or i18n.t(lang, "source_external"))
            local itemLbl = tostring(d.itemLabel or d.label or d.itemId or d.item or "")
            ui.text(356, ry + 5, 340, 20, ("[%s] %s"):format(src, itemLbl), 13, palette.text)

            local completed = tonumber(d.completedQty or d.completed or d.delivered or d.produced or d.current) or 0
            local qty = tonumber(d.qty or d.quantity or d.target or d.requested) or 0
            ui.text(708, ry + 5, 136, 20, ("%d / %d"):format(completed, qty), 12, palette.accent)

            local campStr = tostring(d.campLabel or d.camp or i18n.t(lang, "goal_camp_any"))
            ui.text(856, ry + 5, 176, 20, campStr, 12, palette.muted)

            local prioStr
            if type(d.priorityLabel) == "string" and d.priorityLabel ~= "" then
                prioStr = d.priorityLabel
            elseif d.priority == 1 then
                prioStr = i18n.t(lang, "goal_priority_high")
            elseif d.priority == -1 then
                prioStr = i18n.t(lang, "goal_priority_low")
            elseif type(d.priority) == "number" and d.priority ~= 0 then
                prioStr = ("P%d"):format(math.floor(d.priority))
            else
                prioStr = i18n.t(lang, "goal_priority_normal")
            end
            ui.text(1044, ry + 5, 110, 20, prioStr, 12, palette.muted)

            local deadlineStr = d.deadlineLabel or d.deadlineText
            if (not deadlineStr or deadlineStr == "") and tonumber(d.expiresInSec) then
                local sec = math.max(0, math.floor(tonumber(d.expiresInSec) + 0.5))
                deadlineStr = sec < 60 and ("%ds"):format(sec) or ("%dm"):format(math.max(1, math.floor(sec / 60 + 0.5)))
            end
            local rightMeta = statusStr
            if deadlineStr and deadlineStr ~= "" then
                rightMeta = rightMeta ~= "" and (rightMeta .. " · " .. tostring(deadlineStr)) or tostring(deadlineStr)
            end
            ui.text(1166, ry + 5, 200, 20, rightMeta, 12, barCol)
        end
    end
    ui.box(344, 390, 1032, 1, palette.hairline)

    -- Section 2: Strategic Reservations (y=398..554)
    ui.text(344, 398, 420, 22, i18n.t(lang, "inspector_sec_reservations"), 14, palette.warning)
    if #reservations == 0 then
        ui.box(344, 426, 1032, 42, palette.cardAlt)
        ui.text(360, 437, 1000, 20, i18n.t(lang, "inspector_empty_reservations"), 13, palette.muted)
    else
        for i = 1, math.min(4, #reservations) do
            local r = reservations[i]
            local ry = 424 + (i - 1) * 33
            local hasConflict = (r.conflict == true) or (r.status == "conflict") or (r.shortfall == true) or ((tonumber(r.conflictQty) or 0) > 0)
            local barCol = hasConflict and palette.danger or palette.warning
            ui.box(344, ry, 1032, 29, (i % 2 == 1) and palette.card or palette.cardAlt)
            ui.box(344, ry, 3, 29, barCol)

            local src = tostring(r.sourceLabel or r.sourceMod or r.modId or r.owner or r.source or i18n.t(lang, "source_external"))
            local itemLbl = tostring(r.itemLabel or r.label or r.itemId or r.item or "")
            ui.text(356, ry + 5, 360, 19, ("[%s] %s"):format(src, itemLbl), 13, palette.text)

            local reserved = tonumber(r.reserved or r.reservedQty or r.allocated or r.held) or 0
            local requested = tonumber(r.requestedQty or r.requested or r.qty or r.target or r.wanted) or reserved
            ui.text(728, ry + 5, 156, 19, ("%d / %d"):format(reserved, requested), 12, palette.warning)

            local campStr = tostring(r.campLabel or r.camp or i18n.t(lang, "goal_camp_any"))
            ui.text(896, ry + 5, 216, 19, campStr, 12, palette.muted)

            local resParts = {}
            if hasConflict then
                resParts[#resParts + 1] = en and "Shortfall" or "预留不足"
            elseif type(r.statusLabel) == "string" and r.statusLabel ~= "" then
                resParts[#resParts + 1] = r.statusLabel
            end
            if type(r.expiryLabel) == "string" and r.expiryLabel ~= "" then
                resParts[#resParts + 1] = r.expiryLabel
            elseif tonumber(r.expiresInSec) then
                local sec = math.max(0, math.floor(tonumber(r.expiresInSec) + 0.5))
                local dur = sec < 60 and ("%ds"):format(sec) or ("%dm"):format(math.max(1, math.floor(sec / 60 + 0.5)))
                resParts[#resParts + 1] = (en and "TTL %s" or "剩余 %s"):format(dur)
            end
            local resMeta = #resParts > 0 and table.concat(resParts, " · ") or (en and "Locked" or "已锁定")
            ui.text(1124, ry + 5, 242, 19, resMeta, 12, hasConflict and palette.danger or palette.muted)
        end
    end
    ui.box(344, 562, 1032, 1, palette.hairline)

    -- Section 3: Base Availability (y=570..726)
    ui.text(344, 570, 420, 22, i18n.t(lang, "inspector_sec_bases"), 14, palette.accent)
    if #bases == 0 then
        ui.box(344, 598, 1032, 42, palette.cardAlt)
        ui.text(360, 609, 1000, 20, i18n.t(lang, "inspector_empty_bases"), 13, palette.muted)
    else
        for i = 1, math.min(4, #bases) do
            local b = bases[i]
            local ry = 596 + (i - 1) * 33
            local bState = b.state or b.availability or "loaded_remote"
            local stateKey, stateCol, pillBg
            if bState == "player_present" or bState == "local" then
                stateKey, stateCol, pillBg = "base_state_player_present", palette.good, palette.goodBg
            elseif bState == "unloaded_or_inaccessible" or bState == "unloaded" then
                stateKey, stateCol, pillBg = "base_state_unloaded", palette.warning, palette.warnBg
            elseif bState == "temporarily_blocked" or bState == "blocked" then
                stateKey, stateCol, pillBg = "base_state_blocked", palette.danger, palette.dangerBg
            else
                stateKey, stateCol, pillBg = "base_state_loaded_remote", palette.accent, palette.accentBg
            end

            ui.box(344, ry, 1032, 29, (i % 2 == 1) and palette.card or palette.cardAlt)
            ui.box(344, ry, 3, 29, stateCol)

            local campLbl = tostring(b.campLabel or b.label or b.name or b.campId or "")
            ui.text(356, ry + 5, 320, 19, campLbl, 13, palette.text)

            ui.box(688, ry + 4, 148, 21, pillBg)
            ui.text(696, ry + 6, 132, 17, i18n.t(lang, stateKey), 11, stateCol)

            local chests = tonumber(b.chests or b.chestCount) or 0
            local stations = tonumber(b.stations or b.stationCount) or 0
            local orders = tonumber(b.activeOrders or b.orders or b.orderCount) or 0
            local metrics = (en and "Chests %d · Stations %d · Active Orders %d" or "箱子 %d · 设备 %d · 在制订单 %d"):format(
                chests, stations, orders)
            if type(b.note) == "string" and b.note ~= "" then
                metrics = metrics .. " · " .. b.note
            end
            ui.text(852, ry + 5, 514, 19, metrics, 12, palette.muted)
        end
    end

    -- Footer (y=734..778)
    ui.box(344, 734, 1032, 1, palette.hairline)
    ui.button(1246, 742, 130, 36, palette.buttonClose, { action = "closeInspector" },
        i18n.t(lang, "btn_close"), 14, palette.text, palette.border)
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
        lastAppliedScale = nil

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

    local function pooledWidget(pool, index, class, x, y, w, h)
        zOrder = zOrder + 1
        local path = pool[index]
        local widget = path and resolveChild(children, usedFastPass, path) or nil
        local slot, childIdx
        local isNew = not game.valid(widget)
        if isNew then
            if path then
                slotState[path] = nil
                if pool == buttonPool then buttonChildIdx[path] = nil end
            end
            widget = construct(class, tree)
            slot, childIdx = attachToCanvas(canvas, widget)
            path = fullPath(widget)
            pool[index] = path
            if path then
                slotState[path] = {}
                if pool == buttonPool then buttonChildIdx[path] = childIdx end
            end
        end
        local st = path and slotState[path]
        if not st then
            st = {}
            if path then slotState[path] = st end
        end
        if slot or st.x ~= x or st.y ~= y or st.w ~= w or st.h ~= h or st.z ~= zOrder then
            applyLayout(slot or getCanvasSlot(widget), st, x, y, w, h, zOrder)
        end
        return widget, st, isNew, path
    end

    local function acquireBorder(x, y, w, h, fill, visibility)
        borderUsed = borderUsed + 1
        local vis = visibility or 3
        local widget, st = pooledWidget(borderPool, borderUsed, "Border", x, y, w, h)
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
        local widget, st, isNew = pooledWidget(labelPool, labelUsed, "TextBlock", x, y, w, h)
        local wrapBool = (wrap == true)
        local rawText = value ~= nil and tostring(value) or ""
        local targetVis = (collapseWhenEmpty == true and rawText == "") and 1 or 3 -- 1 = Collapsed, 3 = HitTestInvisible
        local targetOverflow = wrapBool and 0 or 1 -- 0 = Clip, 1 = Ellipsis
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
        local widget, st, isNew, path = pooledWidget(buttonPool, buttonUsed, "Button", x, y, w, h)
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
            local th = math.max(16, (y + h - 2) - ty)
            acquireLabel(x + 8, ty, math.max(12, w - 16), th, tostring(textValue), sz, textFill or palette.text, false)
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

    -- Outer neutral dark slate window shell with crisp 1px outer border
    ui.box(0, 0, width, height, palette.shellBg, 0)
    ui.box(0, 0, width, 1, palette.border)
    ui.box(0, height - 1, width, 1, palette.border)
    ui.box(0, 0, 1, height, palette.border)
    ui.box(width - 1, 0, 1, height, palette.border)

    -- Single-screen Goal Console header bar
    ui.box(1, 1, width - 2, 66, palette.headerBg)
    ui.box(1, 67, width - 2, 1, palette.hairline)
    ui.text(28, 17, 560, 34, view.title or i18n.t(lang, "goal_console_title"), 22, palette.text)

    local extDemandCount = tonumber(data.externalDemandCount)
    if extDemandCount == nil then extDemandCount = tonumber(view.externalDemandCount) or 0 end
    local activeResCount = tonumber(data.activeReservationCount)
    if activeResCount == nil then activeResCount = tonumber(view.activeReservationCount) or 0 end
    local hasExternalDemands = (data.hasExternalDemands == true) or (view.hasExternalDemands == true) or (extDemandCount > 0)
    local inspectorOpen = (data.inspectorOpen == true) or (view.inspectorOpen == true)
    local inspectorData = type(data.inspector) == "table" and data.inspector
        or (type(view.inspector) == "table" and view.inspector or nil)

    if not view.loading then
        -- Progressive Disclosure: ONLY show external engine pill when external demands or reservations exist
        if not data.serverGuest and (hasExternalDemands or activeResCount > 0) then
            local pillLabel = i18n.t(lang, "inspector_btn_fmt"):format(math.floor(extDemandCount), math.floor(activeResCount))
            ui.button(1236, 16, 244, 36,
                palette.sourceExtBg,
                { action = "toggleInspector" },
                pillLabel, 13,
                inspectorOpen and palette.text or palette.sourceExt,
                palette.sourceExt)
        end
        ui.button(width - 224, 15, 88, 38, palette.button, { action = "toggleLanguage" },
            i18n.t(lang, "goal_lang_btn"), 13, palette.text, palette.border)
    end
    ui.button(width - 124, 15, 96, 38, palette.buttonClose, { action = "close" },
        en and "✕ Close" or "✕ 关闭", 13, palette.text, palette.border)

    if view.loading then
        ui.text(28, 95, 620, 36, en and "Reading base inventory…" or "正在读取据点库存…", 20, palette.muted)
    elseif data.serverGuest then
        drawGoalConsole(ui, data, en, context and context.currentCamp)
        drawGuestSelection(ui, data, en)
        -- Never revive a host review, inspector or pending order after a role change.
        drawAlerts(ui, { buildFeedback = data.buildFeedback, buildFeedbackTone = data.buildFeedbackTone,
            guestPending = data.guestPending, guestConfirm = data.guestConfirm }, en)
    else
        drawGoalConsole(ui, data, en)
        drawFactoryStatus(ui, data, en)
        drawAlerts(ui, data, en)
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
        elseif inspectorOpen and inspectorData then
            drawInspectorModal(ui, inspectorData, en)
        end
    end

    -- Collapse unused pooled slots instead of calling ClearChildren()
    local function collapseUnused(pool, used)
        for i = used + 1, #pool do
            local path = pool[i]
            local st = path and slotState[path]
            if not st or st.vis ~= 1 then collapseWidget(resolveChild(children, usedFastPass, path), path) end
        end
    end
    collapseUnused(borderPool, borderUsed)
    collapseUnused(buttonPool, buttonUsed)
    collapseUnused(labelPool, labelUsed)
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
    applyResponsiveScale(context, root)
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
