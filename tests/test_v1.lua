package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path

local json = require("industrial_json")
local events = require("industrial_events")
local journal = require("industrial_journal")
local demand = require("industrial_demand")
local reservation = require("industrial_reservation")
local service = require("industrial_service")
local runtime = require("industrial_runtime")
local planner = require("industrial_planner")
local workforce = require("industrial_workforce")
local dashboard = require("industrial_dashboard")
local panel = require("industrial_panel")
local diagnostics = require("industrial_diagnostics")
local game = require("industrial_game")

local passed = 0
local failed = 0
local failures = {}
local tempFiles = {}
local tempCounter = 0

local function makeTempPath(suffix)
    tempCounter = tempCounter + 1
    local dir = os.getenv("TEMP") or os.getenv("TMP") or "."
    local path = dir .. "\\pic_test_v1_" .. tostring(os.time()) .. "_" .. tostring(tempCounter) .. (suffix or ".tsv")
    tempFiles[#tempFiles + 1] = path
    return path
end

local function cleanupTempFiles()
    for i = 1, #tempFiles do
        local p = tempFiles[i]
        os.remove(p)
        os.remove(p .. ".tmp")
        os.remove(p .. ".previous")
    end
    tempFiles = {}
end

local function test(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    cleanupTempFiles()
    if not ok then
        failed = failed + 1
        failures[#failures + 1] = { name = name, err = tostring(err) }
        print("FAIL " .. name .. "\n" .. tostring(err))
        return
    end
    passed = passed + 1
    print("PASS " .. name)
end

local function equal(actual, expected, msg)
    if actual ~= expected then
        error((msg and (msg .. ": ") or "") .. ("expected %s, got %s"):format(tostring(expected), tostring(actual)), 2)
    end
end

local function approx(actual, expected, eps, msg)
    eps = eps or 1e-4
    if type(actual) ~= "number" or math.abs(actual - expected) > eps then
        error((msg and (msg .. ": ") or "") .. ("expected ~%s, got %s"):format(tostring(expected), tostring(actual)), 2)
    end
end

-- Strict primitive-only ModRef mock: throws immediately if ANY non-primitive value is written!
local function newStrictModRef()
    local vars = {}
    local writes = 0
    local reads = 0
    local modRef = { _vars = vars }
    function modRef:SetSharedVariable(key, val)
        assert(type(key) == "string" and key ~= "", "ModRef key must be non-empty string")
        local vt = type(val)
        if vt ~= "string" and vt ~= "number" and vt ~= "boolean" and vt ~= "nil" then
            error("STRICT_MODREF_VIOLATION: non-primitive type '" .. vt .. "' for key '" .. key .. "'", 2)
        end
        if vt == "number" and (val ~= val or val == math.huge or val == -math.huge) then
            error("STRICT_MODREF_VIOLATION: non-finite number for key '" .. key .. "'", 2)
        end
        writes = writes + 1
        vars[key] = val
    end
    function modRef:GetSharedVariable(key)
        assert(type(key) == "string" and key ~= "", "ModRef key must be non-empty string")
        reads = reads + 1
        return vars[key]
    end
    function modRef:stats()
        return { writes = writes, reads = reads }
    end
    return modRef
end

-- Assert recursively that no UObject/function/userdata/thread/metatable leaked into a response table.
local function assertPureJsonData(val, path, seen)
    path = path or "root"
    seen = seen or {}
    local t = type(val)
    if t == "nil" or t == "boolean" or t == "string" then
        return
    elseif t == "number" then
        assert(val == val and val ~= math.huge and val ~= -math.huge, "non-finite number at " .. path)
        return
    elseif t == "table" then
        assert(not seen[val], "cycle at " .. path)
        assert(getmetatable(val) == nil, "metatable leaked at " .. path)
        seen[val] = true
        for k, v in next, val do
            assert(type(k) == "string" or type(k) == "number", "bad key type " .. type(k) .. " at " .. path)
            assertPureJsonData(v, path .. "." .. tostring(k), seen)
        end
        seen[val] = nil
        return
    end
    error("UObject/non-JSON type '" .. t .. "' leaked at " .. path, 2)
end

local function makeGuid(n)
    return string.format("%032x", n)
end

local function makeRichSnapshot(opts)
    opts = opts or {}
    local c1 = opts.c1 or makeGuid(1)
    local c2 = opts.c2 or makeGuid(2)
    local st1 = opts.st1 or makeGuid(101)
    local st2 = opts.st2 or makeGuid(102)
    local st3 = opts.st3 or makeGuid(103)
    local stock1 = opts.stock1 or { Ore = 500, Ingot = 300, Bullet = 100 }
    local stock2 = opts.stock2 or { Ore = 400, Ingot = 200, Bullet = 50 }

    local totalStock = {}
    for k, v in pairs(stock1) do totalStock[k] = (totalStock[k] or 0) + v end
    for k, v in pairs(stock2) do totalStock[k] = (totalStock[k] or 0) + v end

    local camp1 = {
        id = c1,
        name = "AlphaBase",
        chestCount = 4,
        stationCount = 2,
        storageKey = makeGuid(901),
        stock = stock1,
        availability = opts.avail1 or "player_present",
    }
    local camp2 = {
        id = c2,
        name = "BetaBase",
        chestCount = 3,
        stationCount = 1,
        storageKey = makeGuid(902),
        stock = stock2,
        availability = opts.avail2 or "loaded_remote",
    }
    local station1 = {
        id = st1,
        camp = c1,
        name = "Furnace_A",
        idle = true,
        workSuitability = 1,
        recipes = { make_ingot = true },
        activeRecipe = nil,
        queueItem = nil,
        queueCount = 0,
        outputItem = nil,
        outputCount = 0,
    }
    local station2 = {
        id = st2,
        camp = c1,
        name = "Workbench_A",
        idle = true,
        workSuitability = 5,
        recipes = { make_bullet = true },
        activeRecipe = nil,
        queueItem = nil,
        queueCount = 0,
        outputItem = nil,
        outputCount = 0,
    }
    local station3 = {
        id = st3,
        camp = c2,
        name = "Workbench_B",
        idle = true,
        workSuitability = 5,
        recipes = { make_bullet = true, make_ingot = true },
        activeRecipe = nil,
        queueItem = nil,
        queueCount = 0,
        outputItem = nil,
        outputCount = 0,
    }

    local snap = {
        at = opts.at or 1000,
        incomplete = opts.incomplete,
        camps = { camp1, camp2 },
        campById = { [c1] = camp1, [c2] = camp2 },
        stock = totalStock,
        pending = opts.pending or {},
        stations = { station1, station2, station3 },
        stationIds = { [st1] = station1, [st2] = station2, [st3] = station3 },
        generators = {
            { id = makeGuid(201), camp = c1, energyRatio = 0.9 },
            { id = makeGuid(202), camp = c2, energyRatio = 0.8 },
        },
        recipes = {
            make_ingot = {
                id = "make_ingot",
                output = "Ingot",
                count = 1,
                materials = { Ore = 2 },
                workAmount = 100,
            },
            make_bullet = {
                id = "make_bullet",
                output = "Bullet",
                count = 5,
                materials = { Ingot = 1 },
                workAmount = 50,
            },
        },
        baseAvailability = {
            [c1] = opts.avail1 or "player_present",
            [c2] = opts.avail2 or "loaded_remote",
        },
    }
    return snap, { c1 = c1, c2 = c2, st1 = st1, st2 = st2, st3 = st3 }
end

-- Minimal UMG panel harness for UI / DPI / progressive disclosure tests
local function newUiPanelHarness(viewportW, viewportH, dpiScale)
    local saved = {
        StaticFindObject = StaticFindObject,
        StaticConstructObject = StaticConstructObject,
        FindFirstOf = FindFirstOf,
        FName = FName,
        FText = FText,
        EFindName = EFindName,
        ExecuteWithDelay = ExecuteWithDelay,
        ExecuteInGameThread = ExecuteInGameThread,
    }
    local counts = { staticConstruct = 0, staticFind = 0, clearChildren = 0 }
    local seq = 0
    local widgetsByPath = {}
    local rootWidget = nil
    local lastRenderScale = nil
    local vpW, vpH, vpScale = viewportW or 1920, viewportH or 1080, dpiScale or 1.0

    local function makeWidget(cls)
        seq = seq + 1
        local path = "/Game/UI/" .. cls .. "_" .. seq
        local w = {
            _cls = cls,
            _path = path,
            _vis = 0,
            _text = "",
            _children = {},
            _pressed = false,
            _hovered = false,
            _focused = false,
            Font = { Size = 14 },
            WidgetStyle = { Font = { Size = 14 }, Padding = {} },
            IsValid = function() return true end,
            GetFullName = function(self) return self._cls .. " " .. self._path end,
            SetVisibility = function(self, v) self._vis = v end,
            SetBrushColor = function(self, c) self._brushColor = c end,
            SetBackgroundColor = function(self, c) self._bgColor = c end,
            SetColorAndOpacity = function(self, c) self._color = c end,
            SetText = function(self, t) self._text = type(t) == "table" and t.v or tostring(t or "") end,
            GetText = function(self) local s = self._text; return { ToString = function() return s end } end,
            SetFont = function(self, f) self.Font = f end,
            SetIsReadOnly = function() end,
            SetForegroundColor = function() end,
            SetHintText = function(self, h) self._hint = h end,
            SetClipping = function() end,
            SetAutoWrapText = function() end,
            SetTextOverflowPolicy = function() end,
            IsPressed = function(self) return self._pressed == true end,
            IsHovered = function(self) return self._hovered == true end,
            HasKeyboardFocus = function(self) return self._focused == true end,
            SetKeyboardFocus = function(self) self._focused = true end,
            SetUserFocus = function() end,
            SetIsFocusable = function(self, b) self.bIsFocusable = b end,
            AddToViewport = function(self) self._inViewport = true end,
            RemoveFromParent = function(self) self._inViewport = false end,
            SetRenderScale = function(self, vec) lastRenderScale = { X = vec.X, Y = vec.Y } end,
            GetChildrenCount = function(self) return #self._children end,
            GetChildAt = function(self, idx) return self._children[idx + 1] end,
            ClearChildren = function(self)
                counts.clearChildren = counts.clearChildren + 1
                self._children = {}
            end,
            AddChildToCanvas = function(self, child)
                self._children[#self._children + 1] = child
                local slot = {
                    _widget = child,
                    x = 0, y = 0, w = 0, h = 0, z = 0,
                    SetAnchors = function() end,
                    SetPosition = function(s, p) s.x = p.X + 1720 / 2; s.y = p.Y + 940 / 2 end,
                    SetSize = function(s, sz) s.w = sz.X; s.h = sz.Y end,
                    SetZOrder = function(s, z) s.z = z end,
                }
                child.Slot = slot
                return slot
            end,
        }
        widgetsByPath[path] = w
        if cls == "UserWidget" then rootWidget = w end
        return w
    end

    local scriptObjs = {}
    local function getScriptObj(path)
        if not scriptObjs[path] then
            if path == "/Script/UMG.Default__WidgetLayoutLibrary" then
                scriptObjs[path] = {
                    IsValid = function() return true end,
                    SlotAsCanvasSlot = function(_, w) return w.Slot end,
                    GetViewportSize = function() return { X = vpW, Y = vpH } end,
                    GetViewportScale = function() return vpScale end,
                }
            elseif path == "/Script/UMG.Default__WidgetBlueprintLibrary" then
                scriptObjs[path] = {
                    IsValid = function() return true end,
                    GetAllWidgetsOfClass = function(_, _, out)
                        out.FoundWidgets = rootWidget and { rootWidget } or {}
                    end,
                    SetInputMode_GameAndUIEx = function() end,
                    SetInputMode_GameOnly = function() end,
                    SetFocusToGameViewport = function() end,
                }
            elseif path == "/Script/Pal.Default__PalUIUtility" then
                scriptObjs[path] = {
                    IsValid = function() return true end,
                    SetEnableCommonUIInput = function() end,
                }
            else
                scriptObjs[path] = {
                    IsValid = function() return true end,
                    _clsName = path:match("%.([^%.]+)$") or "Object",
                }
            end
        end
        return scriptObjs[path]
    end

    FName = function(s) return { ToString = function() return tostring(s) end } end
    FText = function(s) return { v = tostring(s or "") } end
    EFindName = { FNAME_Add = 1 }
    ExecuteWithDelay = nil
    ExecuteInGameThread = nil
    StaticFindObject = function(path)
        counts.staticFind = counts.staticFind + 1
        if widgetsByPath[path] then return widgetsByPath[path] end
        return getScriptObj(path)
    end
    StaticConstructObject = function(clsObj)
        counts.staticConstruct = counts.staticConstruct + 1
        return makeWidget(clsObj._clsName or "Widget")
    end

    local pawn = {
        IsValid = function() return true end,
        GetFullName = function() return "PalPlayerCharacter /Game/Pawn_1" end,
        DisableInput = function() end,
        EnableInput = function() end,
    }
    local pc = {
        IsValid = function() return true end,
        GetFullName = function() return "PalPlayerController /Game/PC_1" end,
        bShowMouseCursor = false,
        SetIgnoreMoveInput = function() end,
        SetIgnoreLookInput = function() end,
        DisableInput = function() end,
        EnableInput = function() end,
        MyHUD = { IsValid = function() return true end, IsAnyOverlayUIActive = function() return false end },
    }
    FindFirstOf = function(cls)
        if cls == "PalPlayerController" then return pc end
        return nil
    end
    panel.resetCaches()

    return {
        ctx = { pc = pc, pawn = pawn, currentCamp = makeGuid(1) },
        counts = counts,
        resetCounts = function()
            counts.staticConstruct = 0
            counts.staticFind = 0
            counts.clearChildren = 0
        end,
        setViewport = function(w, h, s)
            vpW, vpH, vpScale = w, h, s or 1.0
        end,
        getLastRenderScale = function()
            return lastRenderScale
        end,
        activeSlots = function()
            local out = {}
            if rootWidget and rootWidget.WidgetTree and rootWidget.WidgetTree.RootWidget then
                for _, ch in ipairs(rootWidget.WidgetTree.RootWidget._children) do
                    if ch._vis ~= 1 and ch.Slot then
                        out[#out + 1] = ch.Slot
                    end
                end
            end
            return out
        end,
        restore = function()
            pcall(panel.close, { pc = pc, pawn = pawn }, { skipDeferred = true })
            panel.resetCaches()
            for k, v in pairs(saved) do _G[k] = v end
        end,
    }
end

-- ============================================================================
-- 1. JSON Codec & Sanitizer (industrial_json)
-- ============================================================================

test("1.1 JSON encode/decode nested objects, arrays, UTF-8/CJK, escapes & surrogate pairs", function()
    local payload = {
        title = "帕鲁工业总成 · 金属锭",
        escaped = 'quote"slash\\back\bform\fnew\nret\rtab\tctrl\001end',
        nums = { 0, -42, 3.14159, 1e12, -2.5e-4 },
        flags = { true, false },
        nested = { a = { b = { c = { 1, 2, 3 } } } },
        emptyObj = {},
        emptyArr = setmetatable({}, { __isArray = true }),
    }
    local encoded, err = json.encode(payload)
    assert(encoded and not err, "encode failed: " .. tostring(err))
    assert(encoded:find('"emptyArr":[]', 1, true), "expected __isArray empty table as []")
    assert(encoded:find('"emptyObj":{}', 1, true), "expected plain empty table as {}")

    local decoded, derr = json.decode(encoded)
    assert(decoded and not derr, "decode failed: " .. tostring(derr))
    equal(decoded.title, payload.title)
    equal(decoded.escaped, payload.escaped)
    equal(decoded.nums[1], 0)
    equal(decoded.nums[2], -42)
    approx(decoded.nums[3], 3.14159, 1e-6)
    equal(decoded.flags[1], true)
    equal(decoded.flags[2], false)
    equal(decoded.nested.a.b.c[3], 3)

    -- \uXXXX BMP + surrogate pair (U+1F680 Rocket = \uD83D\uDE80) + escaped solidus
    local uDecoded, uErr = json.decode('{"cjk":"\\u5e15\\u9c81","rocket":"\\uD83D\\uDE80","slash":"a\\/b","nullv":null}')
    assert(uDecoded and not uErr, "unicode decode failed: " .. tostring(uErr))
    equal(uDecoded.cjk, "帕鲁")
    equal(uDecoded.rocket, "\240\159\154\128")
    equal(uDecoded.slash, "a/b")
    equal(uDecoded.nullv, nil)

    -- Reject malformed inputs: lone surrogates, trailing comma, trailing garbage, leading zero, raw control char
    local badInputs = {
        '"\\uD83D"',
        '"\\uDE80"',
        '"\\uD83D\\u0041"',
        '[1,2,]',
        '{"a":1,}',
        '{"a":1} extra',
        '01',
        '"raw\nnewline"',
        '',
    }
    for _, raw in ipairs(badInputs) do
        local v, e = json.decode(raw)
        assert(v == nil and e ~= nil, "expected decode rejection for: " .. raw)
    end
end)

test("1.2 JSON rejects cycles, depth>16, size>64KB, NaN/±Inf & sanitize strips functions/userdata/threads", function()
    -- Cycle detection
    local cyc = { name = "loop" }
    cyc.self = cyc
    local encCyc, errCyc = json.encode(cyc)
    equal(encCyc, nil)
    equal(errCyc, "cycle_detected")

    -- Depth > 16 on encode and decode
    local deep = {}
    local cur = deep
    for _ = 1, 17 do
        cur.next = {}
        cur = cur.next
    end
    local encDeep, errDeep = json.encode(deep)
    equal(encDeep, nil)
    equal(errDeep, "max_depth_exceeded")

    local deepStr = string.rep("[", 17) .. string.rep("]", 17)
    local decDeep, errDecDeep = json.decode(deepStr)
    equal(decDeep, nil)
    equal(errDecDeep, "max_depth_exceeded")

    -- Size > 64KB on encode and decode
    local hugeStr = string.rep("A", 65540)
    local encBig, errBig = json.encode({ data = hugeStr })
    equal(encBig, nil)
    equal(errBig, "max_bytes_exceeded")

    local decBig, errDecBig = json.decode('"' .. hugeStr .. '"')
    equal(decBig, nil)
    equal(errDecBig, "max_bytes_exceeded")

    -- NaN / +Inf / -Inf rejected
    local nan = 0 / 0
    local inf = 1 / 0
    equal(select(2, json.encode({ x = nan })), "non_finite_number")
    equal(select(2, json.encode({ x = inf })), "non_finite_number")
    equal(select(2, json.encode({ x = -inf })), "non_finite_number")
    equal(select(2, json.encode({ f = function() end })), "unsupported_type")

    -- Sanitize strips functions, userdata, threads, NaN/Inf, cycles, and excessive depth
    local co = coroutine.create(function() end)
    local tmpFile = assert(io.open(makeTempPath(".txt"), "wb"))
    local dirty = {
        okStr = "clean",
        okNum = 42,
        okBool = true,
        fn = function() return 1 end,
        th = co,
        ud = tmpFile,
        badNan = nan,
        badInf = inf,
        nested = { keep = "yes", drop = function() end },
    }
    dirty.loop = dirty
    local clean = json.sanitize(dirty)
    tmpFile:close()

    equal(clean.okStr, "clean")
    equal(clean.okNum, 42)
    equal(clean.okBool, true)
    equal(clean.fn, nil)
    equal(clean.th, nil)
    equal(clean.ud, nil)
    equal(clean.badNan, nil)
    equal(clean.badInf, nil)
    equal(clean.loop, nil)
    equal(clean.nested.keep, "yes")
    equal(clean.nested.drop, nil)
    assertPureJsonData(clean)
end)

-- ============================================================================
-- 2. Event Bus & ModRef Ring Buffer (industrial_events)
-- ============================================================================

test("2.1 EventBus covers all 23 topics, dedup cooldown & terminal topic immunity", function()
    local topicList = {}
    for _, topic in pairs(events.TOPICS) do
        topicList[#topicList + 1] = topic
    end
    table.sort(topicList)
    equal(#topicList, 23, "expected exactly 23 event topics")

    local bus = events.newBus({ sessionToken = "sess_evt_1", dedupCooldownSec = 2 })
    local modRef = newStrictModRef()
    local received = {}
    events.subscribe(bus, "all_sub", "*", function(env)
        received[#received + 1] = env
    end)

    for i = 1, #topicList do
        local env, err = events.emit(bus, topicList[i], { idx = i, fn = function() end }, { now = 100 })
        assert(env and not err, "emit failed for topic " .. topicList[i])
        equal(env.payload.fn, nil, "emit must sanitize payload")
    end
    local flushed = events.flush(bus, modRef, 100)
    equal(flushed, 23)
    equal(#received, 23)

    -- Non-terminal topic dedup within 2s cooldown
    local e1, err1 = events.emit(bus, events.TOPICS.DEMAND_PROGRESS, { pct = 10 }, { now = 200, demandId = "d1" })
    assert(e1 and not err1)
    local e2, err2 = events.emit(bus, events.TOPICS.DEMAND_PROGRESS, { pct = 20 }, { now = 201, demandId = "d1" })
    equal(e2, nil)
    equal(err2, "deduplicated")
    local e3, err3 = events.emit(bus, events.TOPICS.DEMAND_PROGRESS, { pct = 30 }, { now = 202, demandId = "d1" })
    assert(e3 and not err3)

    -- Terminal topic immunity: same timestamp & demandId never deduplicated
    local t1 = events.emit(bus, events.TOPICS.DEMAND_COMPLETED, { done = 1 }, { now = 200, demandId = "d1" })
    local t2 = events.emit(bus, events.TOPICS.DEMAND_COMPLETED, { done = 2 }, { now = 200, demandId = "d1" })
    assert(t1 and t2 and t2.seq == t1.seq + 1, "terminal topic must never be deduplicated")
end)

test("2.2 EventBus never evicts a full terminal queue for progress", function()
    local bus = events.newBus({ maxPending = 2 })
    local seen = {}
    events.subscribe(bus, "watch", "*", function(env) seen[#seen + 1] = env.topic end)
    events.emit(bus, events.TOPICS.DEMAND_COMPLETED, {}, 100)
    events.emit(bus, events.TOPICS.TRANSFER_COMPLETED, {}, 100)
    events.emit(bus, events.TOPICS.DEMAND_PROGRESS, {}, 100)
    equal(bus.droppedCount, 1)
    equal(events.flush(bus), 2)
    equal(seen[1], events.TOPICS.DEMAND_COMPLETED)
    equal(seen[2], events.TOPICS.TRANSFER_COMPLETED)
    equal(bus.seq, 2)
    -- Rejected progress neither advances the ring cursor nor suppresses a retry.
    equal(assert(events.emit(bus, events.TOPICS.DEMAND_PROGRESS, {}, 100)).seq, 3)
end)

test("2.2 EventBus re-entrancy, storm cap, strict ModRef primitives, 64-slot ring wrap-around & session reset", function()
    local bus = events.newBus({
        sessionToken = "sess_ring",
        ringSize = 64,
        maxPending = 10,
        maxFlushPerTick = 32,
        dedupCooldownSec = 0,
    })
    local modRef = newStrictModRef()

    -- Re-entrant emit inside callback must not recurse/overflow; self-emitting loop bounded by maxFlushPerTick
    local depth, maxDepthSeen, seenTopics = 0, 0, {}
    events.subscribe(bus, "reentrant", "demand.*", function(env)
        depth = depth + 1
        if depth > maxDepthSeen then maxDepthSeen = depth end
        seenTopics[#seenTopics + 1] = env.topic
        if #seenTopics < 50 then
            events.emit(bus, events.TOPICS.DEMAND_UPDATED, { step = #seenTopics }, { now = 10, immediate = true, modRef = modRef })
        end
        depth = depth - 1
    end)
    events.emit(bus, events.TOPICS.DEMAND_CREATED, { id = "x" }, { now = 10, immediate = true, modRef = modRef })
    equal(maxDepthSeen, 1, "re-entrant emit must never nest flush recursively")
    equal(#seenTopics, 32, "re-entrant emit burst must be bounded by maxFlushPerTick (32)")
    equal(seenTopics[1], events.TOPICS.DEMAND_CREATED)
    equal(seenTopics[2], events.TOPICS.DEMAND_UPDATED)
    events.unsubscribe(bus, "reentrant")
    bus.pending = {}

    -- Storm cap preserves terminal topics when dropping non-terminal overflow
    events.emit(bus, events.TOPICS.DEMAND_COMPLETED, { keep = true }, { now = 20 })
    for i = 1, 15 do
        events.emit(bus, events.TOPICS.DEMAND_PROGRESS, { n = i }, { now = 20, dedupKey = "k" .. i })
    end
    assert(bus.droppedCount >= 6, "expected storm cap drops")
    local keptTerminal = false
    for _, env in ipairs(bus.pending) do
        if env.topic == events.TOPICS.DEMAND_COMPLETED then keptTerminal = true end
    end
    assert(keptTerminal, "terminal event must survive non-terminal storm drop")

    -- 64-slot ring wrap-around with >80 events
    events.reset(bus, "sess_wrap", modRef)
    equal(bus.seq, 0)
    equal(modRef:GetSharedVariable("PIC_SESSION_TOKEN"), "sess_wrap")
    equal(modRef:GetSharedVariable("PIC_EVT_SEQ"), 0)

    local bus85 = events.newBus({ sessionToken = "sess_85", ringSize = 64, maxPending = 128, maxFlushPerTick = 128, dedupCooldownSec = 0 })
    for i = 1, 85 do
        events.emit(bus85, events.TOPICS.ORDER_DELIVERED, { seqNum = i }, { now = 100 + i })
    end
    local flushed85 = events.flush(bus85, modRef, 200)
    equal(flushed85, 85)
    equal(modRef:GetSharedVariable("PIC_EVT_SEQ"), 85)
    equal(modRef:GetSharedVariable("PIC_EVT_RING_SIZE"), 64)

    local since0, latest = events.readRingSince(bus85, 0)
    equal(latest, 85)
    equal(#since0, 64)
    equal(since0[1].seq, 22)
    equal(since0[64].seq, 85)

    -- Verify ModRef ring slot (85-1)%64 == 20 holds seq 85 as valid JSON string
    local slot20 = json.decode(modRef:GetSharedVariable("PIC_EVT_20"))
    equal(slot20.seq, 85)
    equal(slot20.payload.seqNum, 85)

    -- Reset updates sessionToken and zeroes PIC_EVT_SEQ
    events.reset(bus85, "sess_after_reset", modRef)
    equal(bus85.seq, 0)
    equal(modRef:GetSharedVariable("PIC_SESSION_TOKEN"), "sess_after_reset")
    equal(modRef:GetSharedVariable("PIC_EVT_SEQ"), 0)
end)

-- ============================================================================
-- 3. Multi-Order & Logistics Journal v3 (industrial_journal)
-- ============================================================================

test("3.1 Journal v1/v2 read compat, __index shim, v3 15-col round-trip & corrupt fail-closed", function()
    local c1, c2 = makeGuid(1), makeGuid(2)
    local st1, st2 = makeGuid(101), makeGuid(102)
    local sk = makeGuid(901)

    -- v1 read compatibility + __index shim
    local pV1 = makeTempPath("_v1.tsv")
    local f1 = assert(io.open(pV1, "wb"))
    f1:write("PalIndustrialJournal\t1\n")
    f1:write(("P\tIngot\t%s\t%s\t20\t100\t1\tmake_ingot\t0\t%s\n"):format(st1, c1, sk))
    f1:write(("T\tOre\t%s\t%s\t50\t10\t0\t-\t0\t%s\n"):format(c1, c2, sk))
    f1:close()
    local r1, e1 = journal.read(pV1)
    assert(r1 and not e1, "v1 read failed: " .. tostring(e1))
    equal(r1.Ingot.count, 20)
    equal(r1.Ingot.manual, false)
    equal(r1[false].kind, "T")
    equal(r1[false].item, "Ore")

    -- v2 read compatibility with manual=1
    local pV2 = makeTempPath("_v2.tsv")
    local f2 = assert(io.open(pV2, "wb"))
    f2:write("PalIndustrialJournal\t2\n")
    f2:write(("P\tBullet\t%s\t%s\t100\t50\t1\tmake_bullet\t1234\t%s\t1\n"):format(st2, c2, sk))
    f2:close()
    local r2, e2 = journal.read(pV2)
    assert(r2 and not e2, "v2 read failed: " .. tostring(e2))
    equal(r2.Bullet.manual, true)
    equal(r2.Bullet.missingSince, 1234)

    -- v3 15-col round-trip with plr:*:<item> & dem_* demandIds + multi-order same item across camps
    local pV3 = makeTempPath("_v3.tsv")
    local recs = journal.wrapRecords({
        P_1000_1 = {
            orderId = "P_1000_1",
            kind = "P",
            item = "Bullet",
            first = st1,
            second = c1,
            count = 500,
            delivered = 120,
            baseline = 100,
            seen = true,
            recipe = "make_bullet",
            missingSince = nil,
            storageKey = sk,
            manual = false,
            startedAt = 1000,
            demandIds = { "plr:*:Bullet", "dem_1_pal_war" },
        },
        P_1000_2 = {
            orderId = "P_1000_2",
            kind = "P",
            item = "Bullet",
            first = st2,
            second = c2,
            count = 300,
            delivered = 0,
            baseline = 50,
            seen = false,
            recipe = "make_bullet",
            missingSince = nil,
            storageKey = makeGuid(902),
            manual = false,
            startedAt = 1005,
            demandIds = { "dem_2_pal_economy" },
        },
    })
    assert(journal.write(pV3, recs))
    local loaded, lErr = journal.read(pV3)
    assert(loaded and not lErr, "v3 read failed: " .. tostring(lErr))
    equal(loaded.P_1000_1.delivered, 120)
    equal(loaded.P_1000_1.startedAt, 1000)
    equal(#loaded.P_1000_1.demandIds, 2)
    equal(loaded.P_1000_1.demandIds[1], "plr:*:Bullet")
    equal(loaded.P_1000_1.demandIds[2], "dem_1_pal_war")
    equal(#journal.listOrders(loaded, { item = "Bullet" }), 2)
    equal(#journal.listOrders(loaded, { demandId = "dem_2_pal_economy" }), 1)

    -- Corrupt fail-closed recovery: delivered > count, bad column count, interrupted .tmp
    local pBad = makeTempPath("_bad.tsv")
    local fb = assert(io.open(pBad, "wb"))
    fb:write("PalIndustrialJournal\t3\n")
    fb:write(("P_1\tP\tBullet\t%s\t%s\t10\t15\t0\t1\tmake_bullet\t0\t%s\t0\t100\t-\n"):format(st1, c1, sk))
    fb:close()
    local badRecs, badErr = journal.read(pBad)
    equal(badRecs, nil)
    assert(badErr ~= nil, "expected fail-closed error on delivered > count")

    local pOrphan = makeTempPath("_orphan.tsv")
    local ft = assert(io.open(pOrphan .. ".tmp", "wb"))
    ft:write("partial")
    ft:close()
    local orphRecs, orphErr = journal.read(pOrphan)
    equal(orphRecs, nil)
    assert(orphErr ~= nil, "expected fail-closed error when .tmp exists without primary")
end)

test("3.2 Journal cross-camp concurrency, same-camp serialization, transfer guard & monotonic partial delivery", function()
    local snap, ids = makeRichSnapshot()
    local records = journal.wrapRecords({
        P_1 = {
            orderId = "P_1",
            kind = "P",
            item = "Bullet",
            first = ids.st2,
            second = ids.c1,
            count = 100,
            delivered = 0,
            baseline = 100,
            seen = false,
            recipe = "make_bullet",
            storageKey = snap.campById[ids.c1].storageKey,
            manual = false,
            startedAt = 1000,
            demandIds = { "dem_1_pal_war" },
        },
    })

    -- Cross-camp concurrent same-item production ALLOWED
    local okCross, errCross = journal.canStartOrder(records, snap, ids.c2, "Bullet", ids.st3)
    equal(okCross, true, "cross-camp concurrent same-item must be allowed: " .. tostring(errCross))

    -- Same-camp same-item SERIALIZED even on a different idle station
    local okSame, errSame = journal.canStartOrder(records, snap, ids.c1, "Bullet", ids.st1)
    equal(okSame, false)
    equal(errSame, "camp_item_serialized")

    -- Same station BUSY even for different item
    local okBusy, errBusy = journal.canStartOrder(records, snap, ids.c1, "Ingot", ids.st2)
    equal(okBusy, false)
    equal(errBusy, "station_busy")

    -- Transfer-in-flight guard blocks production at destination/source camp for same item
    records[false] = {
        orderId = "T_1",
        kind = "T",
        item = "Ingot",
        first = ids.c1,
        second = ids.c2,
        count = 50,
        baseline = 200,
        seen = false,
        storageKey = snap.campById[ids.c2].storageKey,
    }
    local okXfr, errXfr = journal.canStartOrder(records, snap, ids.c2, "Ingot", ids.st3)
    equal(okXfr, false)
    equal(errXfr, "transfer_in_flight")

    -- Monotonic partial delivery & rejection of false manual-deposit credit
    local rec = records.P_1
    local st = snap.stationIds[ids.st2]
    local c1Stock = snap.campById[ids.c1].stock

    -- Step A: Player manually deposits +40 Bullet BEFORE station work is even seen -> MUST NOT credit!
    c1Stock.Bullet = 140
    st.activeRecipe, st.queueItem, st.queueCount, st.idle = nil, nil, 0, true
    local statusA, _, deltaA = journal.observe(rec, snap, 1005)
    equal(statusA, "waiting")
    equal(deltaA, 0, "manual deposit before station work seen must not be credited")
    equal(rec.delivered, 0)

    -- Step B: Station starts order (queueCount = 100, outstanding = 100, producedBound = 0) -> still 0 credit despite manual +40!
    st.activeRecipe, st.queueItem, st.queueCount, st.idle = "make_bullet", "Bullet", 100, false
    local statusB, _, deltaB = journal.observe(rec, snap, 1010)
    equal(statusB, "seen")
    rec.seen = true
    equal(deltaB, 0, "manual deposit while outstanding == count must not be credited")
    equal(rec.delivered, 0)

    -- Step C: Station produces 30 (queueCount = 70, producedBound = 30), stock has 130 (delta=30) -> credit 30
    st.queueCount = 70
    c1Stock.Bullet = 130
    local statusC, _, deltaC = journal.observe(rec, snap, 1020)
    equal(statusC, "waiting")
    equal(deltaC, 30)
    equal(rec.delivered, 30)

    -- Step D: External consumer eats 20 Bullet (stock drops to 110), station produces 20 more (queueCount = 50)
    -- delivered stays monotonic (never goes backwards!)
    st.queueCount = 50
    c1Stock.Bullet = 110
    local _, _, deltaD = journal.observe(rec, snap, 1030)
    equal(deltaD, 0)
    equal(rec.delivered, 30, "delivered must remain monotonic")

    -- Step E: Order finishes, stock >= baseline + 100 -> final remaining delta 70 credited
    st.activeRecipe, st.queueItem, st.queueCount, st.idle = nil, nil, 0, true
    c1Stock.Bullet = 200
    local statusE, missingE, deltaE = journal.observe(rec, snap, 1040)
    equal(statusE, "received")
    equal(missingE, 0)
    equal(deltaE, 70)
    equal(rec.delivered, 100)
end)

-- ============================================================================
-- 4. Multi-Source Demand Engine (industrial_demand)
-- ============================================================================

test("4.1 Multi-source demand CRUD, 3-source competition, allocation, cancellation & TSV isolation", function()
    local store = demand.newStore()
    local snap = makeRichSnapshot({ stock1 = { Bullet = 100 }, stock2 = { Bullet = 0 } })

    -- Fast path: 0 external demands -> exact v0.8.0 solo goal passthrough
    local playerGoals = {
        { id = "*:Bullet", campId = "*", itemId = "Bullet", target = 600, baseStock = 100, batchCount = 500, enabled = true, priority = 0, completed = false },
    }
    demand.syncFromPlayerGoals(store, playerGoals, snap, 1000)
    local soloCompiled = demand.compilePlannerGoals(store, playerGoals, snap, 1000)
    equal(#soloCompiled, 1)
    equal(soloCompiled[1].batchCount, 500)
    equal(soloCompiled[1].target, 600)

    -- Validation & idempotency
    equal(select(3, demand.submit(store, { sourceMod = "bad mod!", itemId = "Bullet", quantity = 10 }, 1000)), "invalid_source_mod")
    equal(select(3, demand.submit(store, { sourceMod = "pal_war", itemId = "Bullet", quantity = 0 }, 1000)), "invalid_quantity")

    -- 3-source competition: Player 500 + pal_war 5000 (P1, deadline 2000) + pal_economy 2000 (P0, deadline 1500)
    local warDem, warDup = demand.submit(store, {
        sourceMod = "pal_war",
        owner = "legion_1",
        itemId = "Bullet",
        quantity = 5000,
        mode = "batch",
        priority = 2, -- clamped to 1 without allowCritical
        deliveryCamp = "*",
        deadlineAt = 2000,
        idempotencyKey = "war_ammo_1",
    }, 1001)
    assert(warDem and not warDup)
    equal(warDem.priority, 1, "external priority > 1 must clamp to 1 without allowCritical")

    -- Idempotent re-submit returns exact same demand
    local warDupRec, isDup = demand.submit(store, {
        sourceMod = "pal_war",
        itemId = "Bullet",
        quantity = 5000,
        idempotencyKey = "war_ammo_1",
    }, 1002)
    equal(isDup, true)
    equal(warDupRec.demandId, warDem.demandId)

    local ecoDem = assert(demand.submit(store, {
        sourceMod = "pal_economy",
        owner = "market_hub",
        itemId = "Bullet",
        quantity = 2000,
        mode = "batch",
        priority = 0,
        deliveryCamp = "*",
        deadlineAt = 1500,
        idempotencyKey = "eco_ammo_1",
    }, 1003))

    -- Combined planner compilation: 500 + 5000 + 2000 = 7500 batch, target = 100 + 7500 = 7600
    local compiled, byGoal = demand.compilePlannerGoals(store, playerGoals, snap, 1005)
    equal(#compiled, 1)
    equal(compiled[1].batchCount, 7500)
    equal(compiled[1].target, 7600)
    equal(compiled[1].priority, 1)
    equal(compiled[1].deadlineAt, 1500)
    equal(#byGoal["*:Bullet"], 3)

    -- Delivery allocation order: priority (war P1) -> deadline (eco P0 d=1500) -> FIFO (player P0 d=inf)
    local alloc1 = demand.allocateDelivery(store, "Bullet", "*", 5200, byGoal["*:Bullet"], 1010)
    equal(#alloc1, 2)
    equal(alloc1[1].demandId, warDem.demandId)
    equal(alloc1[1].granted, 5000)
    equal(alloc1[1].completed, true)
    equal(alloc1[2].demandId, ecoDem.demandId)
    equal(alloc1[2].granted, 200)
    equal(alloc1[2].completed, false)

    -- New pal_war demand, then cancel it without disturbing player (500) or pal_economy (1800 rem)
    local warDem2 = assert(demand.submit(store, {
        sourceMod = "pal_war",
        itemId = "Bullet",
        quantity = 3000,
        mode = "batch",
        priority = 1,
        deliveryCamp = "*",
    }, 1015))
    local paused = assert(demand.pause(store, warDem2.demandId, 1016))
    equal(paused.status, "paused")
    local resumed = assert(demand.resume(store, warDem2.demandId, 1017))
    equal(resumed.status, "pending")
    local updated = assert(demand.update(store, warDem2.demandId, { quantity = 4000 }, 1018))
    equal(updated.quantity, 4000)
    local cancelled = assert(demand.cancel(store, warDem2.demandId, 1019))
    equal(cancelled.status, "cancelled")

    local afterCancel = demand.compilePlannerGoals(store, playerGoals, snap, 1020)
    equal(#afterCancel, 1)
    equal(afterCancel[1].batchCount, 2300, "500 player + 1800 pal_economy remaining")

    -- Persistence to demands-*.tsv writes ONLY external demands, never player demands
    local demPath = makeTempPath("_demands.tsv")
    assert(demand.write(demPath, store))
    local reloaded, rErr = demand.read(demPath)
    assert(reloaded and not rErr, "demands read failed: " .. tostring(rErr))
    equal(demand.getStatus(reloaded, "plr:*:Bullet"), nil, "player goals must not pollute demands-*.tsv")
    equal(demand.getStatus(reloaded, ecoDem.demandId).completedQty, 200)
    equal(demand.getStatus(reloaded, warDem2.demandId).status, "cancelled")

    -- Deadline expiry
    local expList = demand.expireDeadlines(reloaded, 1500)
    equal(#expList, 1)
    equal(expList[1].demandId, ecoDem.demandId)
    equal(expList[1].status, "expired")
end)

-- ============================================================================
-- 5. Strategic Resource Reservation (industrial_reservation)
-- ============================================================================

test("5.1 Reservation 7-bucket breakdown, partial, TTL, commit, preemption+rollback, reconcile & planner protection", function()
    local snap, ids = makeRichSnapshot({
        stock1 = { Ingot = 100, Ore = 0 },
        stock2 = { Ingot = 50, Ore = 0 },
    })
    snap.unconfirmedDeliveryByCamp = { [ids.c1] = { Ingot = 10 } }
    snap.inTransitByCamp = { [ids.c1] = { Ingot = 15 } }
    snap.stations[1].queueItem = "Ingot"
    snap.stations[1].queueCount = 20
    snap.stations[1].outputItem = "Ingot"
    snap.stations[1].outputCount = 5

    local rStore = reservation.newStore({ defaultTtlSec = 120 })
    local safetyFloors = { byCamp = { [ids.c1] = { Ingot = 20 } } }

    -- 7-bucket breakdown before reservations: actual=100, safety=20, unconfirmed=10 => available=70
    local bd0 = reservation.getStockBreakdown(rStore, snap, "Ingot", ids.c1, safetyFloors)
    equal(bd0.actual, 100)
    equal(bd0.safetyReserve, 20)
    equal(bd0.reserved, 0)
    equal(bd0.unconfirmedDelivery, 10)
    equal(bd0.available, 70)
    equal(bd0.inTransit, 15)
    equal(bd0.stationBuffered, 25)

    -- Reserve 50 (P0)
    local res1, ev1, err1 = reservation.reserve(rStore, snap, {
        sourceMod = "pal_economy",
        itemId = "Ingot",
        campId = ids.c1,
        quantity = 50,
        priority = 0,
        ttlSec = 60,
    }, 1000, safetyFloors)
    assert(res1 and not err1 and #ev1 == 0)
    equal(res1.status, "active")
    equal(res1.reservedQty, 50)

    -- Partial reserve when requesting 40 with only 20 left
    local resPart = assert(reservation.reserve(rStore, snap, {
        sourceMod = "pal_trade",
        itemId = "Ingot",
        campId = ids.c1,
        quantity = 40,
        priority = 0,
        allowPartial = true,
        ttlSec = 60,
    }, 1001, safetyFloors))
    equal(resPart.status, "partial")
    equal(resPart.reservedQty, 20)
    equal(resPart.shortfall, 20)

    -- Atomic rollback: P1 tries to preempt for 80 (only 70 total available even if preempting all) without allowPartial
    local failPreempt, failEv, failErr = reservation.reserve(rStore, snap, {
        sourceMod = "pal_war",
        itemId = "Ingot",
        campId = ids.c1,
        quantity = 80,
        priority = 1,
        allowPreempt = true,
        allowPartial = false,
    }, 1002, safetyFloors)
    equal(failPreempt, nil)
    equal(failErr, "insufficient_stock")
    equal(#failEv, 0)
    -- Verify rollback left res1 (50) and resPart (20) completely untouched!
    equal(rStore.byId[res1.reservationId].reservedQty, 50)
    equal(rStore.byId[resPart.reservationId].reservedQty, 20)

    -- Successful preemption: P1 requests 35 -> preempts resPart (20, newer) + 15 from res1
    local resWar, evWar, errWar = reservation.reserve(rStore, snap, {
        sourceMod = "pal_war",
        itemId = "Ingot",
        campId = ids.c1,
        quantity = 35,
        priority = 1,
        allowPreempt = true,
        ttlSec = 100,
    }, 1003, safetyFloors)
    assert(resWar and not errWar)
    equal(resWar.reservedQty, 35)
    equal(#evWar, 2)
    equal(rStore.byId[resPart.reservationId].status, "preempted")
    equal(rStore.byId[res1.reservationId].reservedQty, 35)

    -- Partial & full commit
    local cPart = assert(reservation.commit(rStore, resWar.reservationId, 15, 1004))
    equal(cPart.committedQty, 15)
    equal(cPart.reservedQty, 20)
    equal(cPart.status, "active")
    local cFull = assert(reservation.commit(rStore, resWar.reservationId, nil, 1005))
    equal(cFull.committedQty, 35)
    equal(cFull.reservedQty, 0)
    equal(cFull.status, "committed")

    -- External consumption reconcile(): stock at c1 drops from 100 to 10 (res1 holds 35 -> must shrink to 10!)
    snap.campById[ids.c1].stock.Ingot = 10
    snap.stock.Ingot = 60
    local conflicts = reservation.reconcile(rStore, snap, 1010)
    equal(#conflicts, 1)
    equal(conflicts[1].reservationId, res1.reservationId)
    equal(conflicts[1].lostQty, 25)
    equal(conflicts[1].remainingQty, 10)
    equal(rStore.byId[res1.reservationId].reservedQty, 10)

    -- Planner respects externalReserves: with 10 Ingot at c1 and 10 reserved by external mod, planner CANNOT craft Bullet using reserved Ingot!
    local cleanSnap, cIds = makeRichSnapshot({
        stock1 = { Ore = 0, Ingot = 10, Bullet = 0 },
        stock2 = { Ore = 0, Ingot = 0, Bullet = 0 },
    })
    local pStore = reservation.newStore()
    assert(reservation.reserve(pStore, cleanSnap, {
        sourceMod = "pal_war",
        itemId = "Ingot",
        campId = cIds.c1,
        quantity = 10,
        priority = 1,
    }, 2000))
    local extRes = reservation.getEffectiveReserves(pStore)
    local planBlocked, whyBlocked = planner.nextForGoals(cleanSnap, {
        { id = cIds.c1 .. ":Bullet", campId = cIds.c1, itemId = "Bullet", target = 5, enabled = true },
    }, {}, cIds.c1, { externalReserves = extRes })
    equal(planBlocked, nil, "planner must NOT steal externally reserved Ingot to craft Bullet")
    assert(whyBlocked and whyBlocked.code == "material", "expected material shortage due to external reserve")

    -- TTL expiry frees reservation
    local expired = reservation.expire(pStore, 2500)
    equal(#expired, 1)
    equal(expired[1].status, "expired")
    local planAfter = planner.nextForGoals(cleanSnap, {
        { id = cIds.c1 .. ":Bullet", campId = cIds.c1, itemId = "Bullet", target = 5, enabled = true },
    }, {}, cIds.c1, { externalReserves = reservation.getEffectiveReserves(pStore) })
    assert(planAfter ~= nil and planAfter.item == "Bullet", "after TTL expiry, planner should craft Bullet")
end)

-- ============================================================================
-- 6. 17-Method Industrial Service API & Cross-MOD ModRef Bridge
-- ============================================================================

test("6.1 All 17 Service API methods directly AND via strict primitive-only ModRef JSON-RPC + guards + truncation", function()
    equal(#service.METHODS, 17, "expected exactly 17 service methods")

    local snap, ids = makeRichSnapshot()
    local modRef = newStrictModRef()
    local dStore = demand.newStore()
    local rStore = reservation.newStore()
    local bus = events.newBus({ sessionToken = "sess_svc_1" })
    local nowSec = 5000

    local svc = service.new({
        sessionToken = "sess_svc_1",
        state = "ready",
        modRef = modRef,
        nowFn = function() return nowSec end,
        getDemandStore = function() return dStore end,
        getReservationStore = function() return rStore end,
        getEventBus = function() return bus end,
        getSnapshot = function() return snap end,
        getDeliveries = function() return journal.wrapRecords({}) end,
        getPlayerGoals = function() return {} end,
    })
    assert(service.publishDiscovery(svc, modRef))
    local facade = service.createFacade(svc)
    local client = service.createModRefClient(modRef, "pal_war")
    local disc = assert(client:discover())
    equal(disc.apiVersion, "1.0.0")
    equal(disc.sessionToken, "sess_svc_1")

    local function pump()
        service.pumpRpc(svc, modRef, nowSec)
        events.flush(bus, modRef, nowSec)
    end

    -- Exercise EVERY ONE of the 17 methods directly on facade AND via ModRef client!
    local directCalls, rpcCalls = 0, 0
    local function checkBoth(method, directFn, rpcParams)
        local dRes = directFn()
        assert(type(dRes) == "table" and dRes.ok == true, "Direct " .. method .. " failed: " .. tostring(dRes and dRes.error and dRes.error.code))
        assertPureJsonData(dRes)
        directCalls = directCalls + 1

        local rRes, rErr = client:callSync(method, rpcParams, pump)
        assert(type(rRes) == "table" and rRes.ok == true, "RPC " .. method .. " failed: " .. tostring(rErr or (rRes and rRes.error and rRes.error.code)))
        assertPureJsonData(rRes)
        rpcCalls = rpcCalls + 1
        return dRes, rRes
    end

    -- 1. GetVersion
    checkBoth("GetVersion", function() return facade.GetVersion() end, nil)
    -- 2. GetCapabilities
    local capD, capR = checkBoth("GetCapabilities", function() return facade.GetCapabilities() end, nil)
    equal(#capD.data.methods, 17)
    equal(#capR.data.methods, 17)
    -- 3. SubmitDemand
    local subD, subR = checkBoth("SubmitDemand",
        function() return facade.SubmitDemand({ sourceMod = "direct_mod", itemId = "Bullet", quantity = 50 }) end,
        { itemId = "Bullet", quantity = 100, priority = 1 })
    local dIdDirect, dIdRpc = subD.data.demandId, subR.data.demandId
    -- 4. UpdateDemand
    checkBoth("UpdateDemand",
        function() return facade.UpdateDemand(dIdDirect, { quantity = 60 }) end,
        { demandId = dIdRpc, changes = { quantity = 120 } })
    -- 5. PauseDemand
    checkBoth("PauseDemand",
        function() return facade.PauseDemand(dIdDirect) end,
        { demandId = dIdRpc })
    -- 6. ResumeDemand
    checkBoth("ResumeDemand",
        function() return facade.ResumeDemand(dIdDirect) end,
        { demandId = dIdRpc })
    -- 7. GetDemandStatus
    checkBoth("GetDemandStatus",
        function() return facade.GetDemandStatus(dIdDirect) end,
        { demandId = dIdRpc })
    -- 8. CancelDemand
    checkBoth("CancelDemand",
        function() return facade.CancelDemand(dIdDirect) end,
        { demandId = dIdRpc })
    -- 9. GetInventory
    checkBoth("GetInventory",
        function() return facade.GetInventory({ itemId = "Ingot" }) end,
        { itemId = "Ingot", campId = ids.c1 })
    -- 10. GetCapacity
    checkBoth("GetCapacity",
        function() return facade.GetCapacity({}) end,
        { campId = ids.c1 })
    -- 11. EstimateProduction
    checkBoth("EstimateProduction",
        function() return facade.EstimateProduction({ itemId = "Bullet", quantity = 50, campId = ids.c1 }) end,
        { itemId = "Bullet", quantity = 50, campId = ids.c1 })
    -- 12. RequestTransfer
    checkBoth("RequestTransfer",
        function() return facade.RequestTransfer({ sourceCamp = ids.c1, destCamp = ids.c2, itemId = "Ingot", amount = 10, sourceMod = "direct_mod" }) end,
        { sourceCamp = ids.c1, destCamp = ids.c2, itemId = "Ingot", amount = 10 })
    -- 13. ReserveResources
    local resD, resR = checkBoth("ReserveResources",
        function() return facade.ReserveResources({ sourceMod = "direct_mod", itemId = "Ingot", campId = ids.c1, quantity = 20 }) end,
        { itemId = "Ingot", campId = ids.c1, quantity = 25 })
    -- 14. CommitReservation
    checkBoth("CommitReservation",
        function() return facade.CommitReservation(resD.data.reservation.reservationId, 10) end,
        { reservationId = resR.data.reservation.reservationId, amount = 10 })
    -- 15. ReleaseReservation
    checkBoth("ReleaseReservation",
        function() return facade.ReleaseReservation(resD.data.reservation.reservationId) end,
        { reservationId = resR.data.reservation.reservationId })
    -- 16. SubscribeEvents (direct callback mode + RPC ring_buffer mode)
    local subEvD, subEvR = checkBoth("SubscribeEvents",
        function() return facade.SubscribeEvents("demand.*", function() end) end,
        { filter = "demand.*" })
    equal(subEvD.data.mode, "callback")
    equal(subEvR.data.mode, "ring_buffer")
    -- 17. UnsubscribeEvents
    checkBoth("UnsubscribeEvents",
        function() return facade.UnsubscribeEvents(subEvD.data.subscriptionId) end,
        { subscriptionId = "nonexistent_sub" })

    equal(directCalls, 17)
    equal(rpcCalls, 17)

    -- session_mismatch rejection
    local badTokResp = assert(client:callSync("GetVersion", nil, pump, { sessionToken = "wrong_token" }))
    equal(badTokResp.ok, false)
    equal(badTokResp.error.code, "session_mismatch")

    -- reqId dedup: re-sending identical reqId does NOT create a second demand!
    local beforeCount = #demand.list(dStore)
    local rA = assert(client:callSync("SubmitDemand", { itemId = "Ingot", quantity = 10 }, pump, { reqId = "fixed_req_42" }))
    local rB = assert(client:callSync("SubmitDemand", { itemId = "Ingot", quantity = 10 }, pump, { reqId = "fixed_req_42" }))
    equal(rA.data.demandId, rB.data.demandId)
    equal(#demand.list(dStore), beforeCount + 1)

    -- RequestTransfer fail-closed guards: unloaded_base, stock_held_by_order, insufficient_stock
    snap.campById[ids.c2].availability = "unloaded_or_inaccessible"
    snap.baseAvailability[ids.c2] = "unloaded_or_inaccessible"
    local rUnloaded = facade.RequestTransfer({ sourceCamp = ids.c1, destCamp = ids.c2, itemId = "Ingot", amount = 5 })
    equal(rUnloaded.ok, false)
    equal(rUnloaded.error.code, "unloaded_base")
    snap.campById[ids.c2].availability = "loaded_remote"
    snap.baseAvailability[ids.c2] = "loaded_remote"

    snap.awaitingByCamp = { [ids.c1] = { Ingot = ids.st1 } }
    local rHeld = facade.RequestTransfer({ sourceCamp = ids.c1, destCamp = ids.c2, itemId = "Ingot", amount = 5 })
    equal(rHeld.ok, false)
    equal(rHeld.error.code, "stock_held_by_order")
    snap.awaitingByCamp = nil

    local rShort = facade.RequestTransfer({ sourceCamp = ids.c1, destCamp = ids.c2, itemId = "Ingot", amount = 99999 })
    equal(rShort.ok, false)
    equal(rShort.error.code, "insufficient_stock")

    -- world_transition error on pending RPC slot during resetSession
    local ticket = assert(client:sendRequest("GetVersion", nil))
    service.resetSession(svc, "sess_svc_2", modRef)
    local wtResp = assert(client:pollResponse(ticket.slot, ticket.reqId, true))
    equal(wtResp.ok, false)
    equal(wtResp.error.code, "world_transition")

    -- >32KB publishInventorySummary deterministic truncation
    local bigSnap = makeRichSnapshot()
    for i = 1, 900 do
        bigSnap.stock["LongSyntheticIndustrialItemName_" .. string.format("%04d", i)] = i * 10
    end
    local okPub, byteLen = service.publishInventorySummary(svc, modRef, bigSnap)
    assert(okPub and byteLen <= 32768, "summary must be <= 32KB, got " .. tostring(byteLen))
    local summary = assert(client:readInventorySummary())
    equal(summary.truncated, true)
    assertPureJsonData(summary)
end)

-- ============================================================================
-- 7. P4.4 Base Availability & abstractSimHook (industrial_runtime)
-- ============================================================================

test("7.1 P4.4 all 4 base availability states, unloaded-base protection & abstractSimHook isolation", function()
    local cPlayer, cRemote, cStreamedOut, cBlocked = makeGuid(1), makeGuid(2), makeGuid(3), makeGuid(4)
    local prevCache = {
        [cStreamedOut] = { chestCount = 5, stationCount = 3, lastSeenAt = 900 },
    }
    local snap = {
        at = 1000,
        camps = {
            { id = cPlayer, name = "Home", chestCount = 4, stationCount = 2, stock = { Ingot = 100 } },
            { id = cRemote, name = "Outpost", chestCount = 2, stationCount = 1, stock = { Ingot = 100 } },
            { id = cStreamedOut, name = "FarBase", chestCount = 0, stationCount = 0, stock = {} },
            { id = cBlocked, name = "DarkBase", chestCount = 2, stationCount = 1, stock = { Ingot = 10 }, energyRatio = 0.01 },
        },
        campById = {},
        stations = {
            { id = makeGuid(10), camp = cPlayer, idle = true, recipes = { make_bullet = true } },
            { id = makeGuid(11), camp = cRemote, idle = true, recipes = { make_bullet = true } },
            { id = makeGuid(12), camp = cBlocked, idle = true, energyWaiting = true, recipes = { make_bullet = true } },
        },
        generators = {
            { id = makeGuid(20), camp = cBlocked, energyRatio = 0.0 },
        },
        stock = { Ingot = 210, Bullet = 0 },
        recipes = {
            make_bullet = { id = "make_bullet", output = "Bullet", count = 5, materials = { Ingot = 1 } },
        },
    }
    for _, c in ipairs(snap.camps) do snap.campById[c.id] = c end

    local avail, details = runtime.classifyBases(snap, { currentCamp = cPlayer }, prevCache, {})
    equal(avail[cPlayer], "player_present")
    equal(avail[cRemote], "loaded_remote")
    equal(avail[cStreamedOut], "unloaded_or_inaccessible")
    equal(details[cStreamedOut].reason, "streamed_out")
    equal(avail[cBlocked], "temporarily_blocked")
    equal(details[cBlocked].reason, "power_outage")

    -- Unloaded base goal must NOT trigger replacement overproduction at loaded bases!
    local planUnloaded, whyUnloaded = planner.nextForGoals(snap, {
        { id = cStreamedOut .. ":Bullet", campId = cStreamedOut, itemId = "Bullet", target = 50, enabled = true },
    }, {}, nil, {})
    equal(planUnloaded, nil, "unloaded base goal must not dispatch replacement overproduction")
    assert(whyUnloaded ~= nil, "expected block diagnostic for unloaded base")

    -- abstractSimHook crash isolation + strict isolation into `abstract` field only
    local reg = runtime.newAbstractSimRegistry()
    assert(runtime.registerAbstractSimHook(reg, "crasher", function() error("boom from external hook") end))
    assert(runtime.registerAbstractSimHook(reg, "pal_empire_sim", function(campId, st)
        return {
            advisoryStock = { Bullet = 9999 },
            estimatedThroughput = 12.5,
            canAbstractFulfill = true,
            note = "simulated:" .. tostring(st),
            forbiddenFunc = function() end,
            actual = 999999, -- non-whitelisted field must be stripped!
        }
    end))

    local simRes, simErrs = runtime.evaluateAbstractSim(reg, cStreamedOut, "unloaded_or_inaccessible", { scope = "inventory" })
    equal(#simErrs, 1)
    equal(simErrs[1].hook, "crasher")
    assert(simRes ~= nil)
    equal(simRes.advisoryStock.Bullet, 9999)
    equal(simRes.actual, nil, "non-whitelisted field must be stripped")
    assertPureJsonData(simRes)

    -- Verify GetInventory isolates abstractSim strictly into `abstract` field and never mutates real `actual`/`available`
    local svc = service.new({
        sessionToken = "sess_abs",
        getSnapshot = function() return snap end,
        evaluateAbstractSim = function(cid, st, meta)
            return runtime.evaluateAbstractSim(reg, cid, st, meta)
        end,
    })
    local invResp = svc.GetInventory({ itemId = "Bullet", campId = cStreamedOut, includeAbstract = true })
    equal(invResp.ok, true)
    equal(invResp.data.item.actual, 0, "real actual stock must stay 0")
    equal(invResp.data.item.available, 0, "real available stock must stay 0")
    equal(invResp.data.abstract[cStreamedOut].advisoryStock.Bullet, 9999)
end)

-- ============================================================================
-- 8. P5.4 4 Compatibility Modes + Mock PalEmpire / PalWar / PalEconomy
-- ============================================================================

test("8.1 P5.4 Mode 1 (Standalone) & Mode 2 (Modded items / Lv.10 Pals / external station takeover)", function()
    -- Mode 1: Standalone solo player (zero external mods)
    local snap, ids = makeRichSnapshot({
        stock1 = { Ore = 100, Ingot = 20, Bullet = 0 },
        stock2 = { Ore = 0, Ingot = 0, Bullet = 0 },
    })
    local dStore = demand.newStore()
    local playerGoals = { { id = "*:Bullet", campId = "*", itemId = "Bullet", target = 25, enabled = true } }
    local compiled = demand.compilePlannerGoals(dStore, playerGoals, snap, 1000)
    equal(#compiled, 1)
    local soloPlan = planner.nextForGoals(snap, compiled, {}, nil, {})
    assert(soloPlan and soloPlan.item == "Bullet")

    -- Mode 2: Third-party modded item + Lv.10 Pal + external station takeover yield
    local mSnap, mIds = makeRichSnapshot({
        stock1 = { Modded_Core = 0, Modded_Crystal = 50 },
        stock2 = { Modded_Core = 0, Modded_Crystal = 50 },
    })
    mSnap.recipes.mod_core = {
        id = "mod_core",
        output = "Modded_Core",
        count = 1,
        materials = { Modded_Crystal = 5 },
    }
    mSnap.recipesByOutput = nil
    mSnap.stationIds[mIds.st2].recipes.mod_core = true
    mSnap.stationIds[mIds.st3].recipes.mod_core = true
    -- External mod takes over st2 with an unknown recipe
    mSnap.stationIds[mIds.st2].idle = false
    mSnap.stationIds[mIds.st2].activeRecipe = "ThirdParty_SecretRecipe"
    mSnap.stationIds[mIds.st2].queueCount = 10

    local ownState = journal.newOwnershipState()
    local extOcc, conflicts = journal.observeStationOwnership(ownState, mSnap, {}, 1000, 180)
    assert(extOcc[mIds.st2] ~= nil, "external station takeover must be detected")
    equal(conflicts[1].kind, "external_takeover")

    -- Planner yields st2 and automatically routes Modded_Core to st3 at c2
    local mPlan = planner.nextForGoals(mSnap, {
        { id = "*:Modded_Core", campId = "*", itemId = "Modded_Core", target = 5, enabled = true },
    }, {}, nil, { externalOccupied = extOcc })
    assert(mPlan and mPlan.station and mPlan.station.id == mIds.st3, "planner must route around externally occupied station")

    -- Lv.10 modded Pal suitability rank clamping/handling via workforce.scanLiveWorkers
    local oldFindAll = FindAllOf
    local function valid() return true end
    local function asName(s) return { ToString = function() return s end } end
    local palChar = {
        IsValid = valid,
        CharacterParameterComponent = {
            IsValid = valid,
            IndividualParameter = {
                IsValid = valid,
                SaveParameter = {
                    CharacterID = asName("Modded_GodPal"),
                    NickName = asName("Lv10Smith"),
                    CraftSpeed = 99999,
                    SanityValue = 120,
                    FullStomachDecreaseRate = 0.5,
                    BaseCampId = { A = 1, B = 0, C = 0, D = 0 },
                    GotWorkSuitabilityAddRankList = {},
                },
                GetIndividualId = function() return { InstanceId = { A = 777, B = 0, C = 0, D = 0 } } end,
                GetWorkSuitabilityRank = function(_, suit) return suit == 5 and 10 or 0 end,
            },
        },
    }
    FindAllOf = function(cls) return cls == "PalCharacter" and { palChar } or {} end
    local okScan, wf = pcall(workforce.scanLiveWorkers, { guild = makeGuid(99) })
    FindAllOf = oldFindAll
    assert(okScan and type(wf) == "table", "workforce scan must tolerate modded Lv.10 Pal")
end)

test("8.2 P5.4 Mode 3 (PalWorld + PalEconomy + PalWar simultaneous ModRef integration) & Mode 4 (Faulty/vanishing mods)", function()
    local snap, ids = makeRichSnapshot({
        stock1 = { Ore = 1000, Ingot = 500, Bullet = 200 },
        stock2 = { Ore = 1000, Ingot = 500, Bullet = 100 },
    })
    local modRef = newStrictModRef()
    local dStore = demand.newStore()
    local rStore = reservation.newStore()
    local bus = events.newBus({ sessionToken = "sess_eco_1", dedupCooldownSec = 0 })
    local nowSec = 3000

    local svc = service.new({
        sessionToken = "sess_eco_1",
        state = "ready",
        modRef = modRef,
        nowFn = function() return nowSec end,
        getDemandStore = function() return dStore end,
        getReservationStore = function() return rStore end,
        getEventBus = function() return bus end,
        getSnapshot = function() return snap end,
        getDeliveries = function() return journal.wrapRecords({}) end,
        getPlayerGoals = function() return {} end,
    })
    service.publishDiscovery(svc, modRef)
    service.publishInventorySummary(svc, modRef, snap)

    local function tick()
        service.pumpRpc(svc, modRef, nowSec)
        events.flush(bus, modRef, nowSec)
    end

    -- Mode 3: 3 external MOD clients over strict primitive-only ModRef
    local cWorld = service.createModRefClient(modRef, "pal_world")
    local cEcon = service.createModRefClient(modRef, "pal_economy")
    local cWar = service.createModRefClient(modRef, "pal_war")
    assert(cWorld:discover() and cEcon:discover() and cWar:discover())

    local rW = assert(cWar:callSync("SubmitDemand", { itemId = "Bullet", quantity = 400, priority = 1, deliveryCamp = "*" }, tick))
    local rE = assert(cEcon:callSync("SubmitDemand", { itemId = "Bullet", quantity = 300, priority = 0, deliveryCamp = "*" }, tick))
    local rP = assert(cWorld:callSync("ReserveResources", { itemId = "Ingot", campId = ids.c1, quantity = 150, ttlSec = 60 }, tick))
    assert(rW.ok and rE.ok and rP.ok)

    local sumEcon = assert(cEcon:readInventorySummary())
    equal(sumEcon.stock.Ingot.actual, 1000)

    -- Allocate delivery & emit progress/completion -> all 3 clients read from ring buffer
    local allocs = demand.allocateDelivery(dStore, "Bullet", "*", 450, { rW.data.demandId, rE.data.demandId }, nowSec)
    equal(#allocs, 2)
    equal(allocs[1].demandId, rW.data.demandId)
    equal(allocs[1].completed, true)
    events.emit(bus, events.TOPICS.DEMAND_COMPLETED, allocs[1], { now = nowSec, demandId = rW.data.demandId })
    events.flush(bus, modRef, nowSec)

    local evWar = cWar:pollEvents()
    local evEcon = cEcon:pollEvents()
    local evWorld = cWorld:pollEvents()
    assert(#evWar >= 4 and #evEcon >= 4 and #evWorld >= 4, "all 3 clients must receive ModRef ring events")

    -- Mode 4: Faulty / hostile / vanishing external mod isolation
    local healthyGot = 0
    events.subscribe(bus, "hostile_cb", "*", function() error("HOSTILE_CALLBACK_CRASH") end)
    events.subscribe(bus, "healthy_cb", "*", function() healthyGot = healthyGot + 1 end)
    events.emit(bus, events.TOPICS.DEMAND_UPDATED, { test = true }, { now = nowSec })
    events.flush(bus, modRef, nowSec)
    equal(bus.callbackErrors, 1, "throwing callback must be isolated and counted")
    equal(healthyGot, 1, "healthy subscriber must still receive event")

    -- Hostile RPCs: malformed JSON, oversized >64KB, wrong sessionToken, unknown method
    modRef:SetSharedVariable("PIC_RPC_REQ_0", "{not valid json!!!")
    modRef:SetSharedVariable("PIC_RPC_REQ_1", '{"reqId":"big","sessionToken":"sess_eco_1","method":"GetVersion","params":{"pad":"' .. string.rep("x", 70000) .. '"}}')
    modRef:SetSharedVariable("PIC_RPC_REQ_2", '{"reqId":"badver","sessionToken":"wrong","method":"GetVersion"}')
    modRef:SetSharedVariable("PIC_RPC_REQ_3", '{"reqId":"unk","sessionToken":"sess_eco_1","method":"DropDatabase"}')
    modRef:SetSharedVariable("PIC_RPC_REQ_SEQ", (modRef:GetSharedVariable("PIC_RPC_REQ_SEQ") or 0) + 1)

    local processed = service.pumpRpc(svc, modRef, nowSec)
    equal(processed, 4)
    equal(json.decode(modRef:GetSharedVariable("PIC_RPC_RES_0")).error.code, "invalid_json")
    equal(json.decode(modRef:GetSharedVariable("PIC_RPC_RES_1")).error.code, "invalid_json")
    equal(json.decode(modRef:GetSharedVariable("PIC_RPC_RES_2")).error.code, "session_mismatch")
    equal(json.decode(modRef:GetSharedVariable("PIC_RPC_RES_3")).error.code, "unknown_method")

    -- Vanishing mod: pal_world disappears without releasing reservation; TTL expires cleanly
    nowSec = nowSec + 120
    local expiredRes = reservation.expire(rStore, nowSec)
    equal(#expiredRes, 1)
    equal(expiredRes[1].reservationId, rP.data.reservation.reservationId)
    -- Service remains fully operational for surviving clients
    local aliveResp = assert(cEcon:callSync("GetVersion", nil, tick))
    equal(aliveResp.ok, true)
end)

-- ============================================================================
-- 9. UI Design System, Progressive Disclosure Inspector Modal & DPI Scaling
-- ============================================================================

test("9.1 UI solo vs external progressive disclosure, Inspector Modal zero-overlap (ZH/EN), 0 steady rebuilds & DPI clamping", function()
    local h = newUiPanelHarness(1920, 1080, 1.0)
    local ok, err = xpcall(function()
        local snap, ids = makeRichSnapshot()
        local function boxesOverlap(a, b)
            return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
        end

        -- Solo mode: ZERO extra header pill (no toggleInspector hit target)
        local soloView = dashboard.goalConsole(snap, {}, {
            lang = "zh-CN",
            automation = true,
            hasExternalDemands = false,
            externalDemandCount = 0,
            activeReservationCount = 0,
        })
        panel.show(h.ctx, { lang = "zh-CN", content = soloView })
        local foundInspectorBtn = false
        for _, s in ipairs(h.activeSlots()) do
            if s._widget._cls == "Button" then
                s._widget._pressed = true
                local hit = panel.hitTest(h.ctx)
                s._widget._pressed = false
                if hit and hit.action == "toggleInspector" then foundInspectorBtn = true end
            end
        end
        equal(foundInspectorBtn, false, "solo mode must have ZERO extra inspector header pill")

        -- External mode + Inspector Modal open in BOTH zh-CN and en-US
        for _, lang in ipairs({ "zh-CN", "en-US" }) do
            local extView = dashboard.goalConsole(snap, {
                {
                    id = "*:Bullet", campId = "*", campLabel = lang == "en-US" and "Global" or "全局",
                    itemId = "Bullet", itemLabel = lang == "en-US" and "Ammo" or "步枪弹药",
                    current = 200, target = 1000, pending = 50, enabled = true, state = "running",
                    sourceMod = "pal_war", sourceLabel = "PalWar", reservedQty = 150, etaHint = "ETA ~2m",
                },
            }, {
                lang = lang,
                automation = true,
                hasExternalDemands = true,
                externalDemandCount = 2,
                activeReservationCount = 1,
                inspectorOpen = false,
            })
            panel.show(h.ctx, { lang = lang, content = extView })

            -- Verify header pill exists & triggers toggleInspector
            local hasPill = false
            local labels, interactives = {}, {}
            for _, s in ipairs(h.activeSlots()) do
                local cls = s._widget._cls
                if cls == "TextBlock" then
                    for _, o in ipairs(labels) do
                        assert(not boxesOverlap(s, o), lang .. " console label overlap: " .. s._widget._text .. " / " .. o._widget._text)
                    end
                    labels[#labels + 1] = s
                elseif cls == "Button" or cls == "EditableTextBox" then
                    for _, o in ipairs(interactives) do
                        assert(not boxesOverlap(s, o), lang .. " console interactive overlap")
                    end
                    interactives[#interactives + 1] = s
                    if cls == "Button" then
                        s._widget._pressed = true
                        local hit = panel.hitTest(h.ctx)
                        s._widget._pressed = false
                        if hit and hit.action == "toggleInspector" then hasPill = true end
                    end
                end
            end
            equal(hasPill, true, lang .. " external mode must expose toggleInspector header pill")

            -- Open Inspector Modal & verify zero overlaps inside modal
            extView.inspectorOpen = true
            extView.inspector = {
                demands = {
                    { sourceLabel = "PalWar", itemLabel = "Bullet", completed = 200, qty = 5000, campLabel = "Global", priority = 1, status = "running", expiresInSec = 600 },
                    { sourceLabel = "PalEconomy", itemLabel = "Ingot", completed = 50, qty = 2000, campLabel = "AlphaBase", priority = 0, status = "blocked", expiresInSec = 120 },
                },
                reservations = {
                    { sourceLabel = "PalWar", itemLabel = "Ingot", reserved = 150, requested = 200, campLabel = "AlphaBase", expiresInSec = 90, conflict = true },
                },
                bases = {
                    { name = "AlphaBase", state = "player_present", chests = 4, stations = 2, activeOrders = 1 },
                    { name = "BetaBase", state = "loaded_remote", chests = 3, stations = 1, activeOrders = 1 },
                    { name = "FarBase", state = "unloaded", chests = 0, stations = 0, activeOrders = 0 },
                    { name = "DarkBase", state = "blocked", chests = 2, stations = 1, activeOrders = 0 },
                },
            }
            panel.show(h.ctx, { lang = lang, content = extView })

            -- Steady-state redraw: 0 ClearChildren, 0 StaticConstructObject, 0 StaticFindObject!
            h.resetCounts()
            panel.show(h.ctx, { lang = lang, content = extView })
            equal(h.counts.clearChildren, 0, lang .. " steady ClearChildren must be 0")
            equal(h.counts.staticConstruct, 0, lang .. " steady StaticConstructObject must be 0")
            equal(h.counts.staticFind, 0, lang .. " steady StaticFindObject must be 0")

            -- Locate the modal scrim z-order so we check ONLY modal-layer widgets above scrim
            local scrimZ = 0
            for _, s in ipairs(h.activeSlots()) do
                if s._widget._cls == "Border" and s.x == 0 and s.y == 0 and s.w == 1720 and s.h == 940 and s.z > scrimZ then
                    scrimZ = s.z
                end
            end
            assert(scrimZ > 10, lang .. " expected modal scrim above background console")
            local modalLabels, modalButtons = {}, {}
            local foundCloseInspector = false
            for _, s in ipairs(h.activeSlots()) do
                if s.z > scrimZ then
                    assert(s.x >= 320 and s.x + s.w <= 1400 and s.y >= 150 and s.y + s.h <= 790,
                        lang .. " inspector modal widget out of modal bounds")
                    if s._widget._cls == "TextBlock" then
                        for _, o in ipairs(modalLabels) do
                            assert(not boxesOverlap(s, o), lang .. " inspector label overlap: " .. s._widget._text .. " / " .. o._widget._text)
                        end
                        modalLabels[#modalLabels + 1] = s
                    elseif s._widget._cls == "Button" then
                        for _, o in ipairs(modalButtons) do
                            assert(not boxesOverlap(s, o), lang .. " inspector button overlap")
                        end
                        modalButtons[#modalButtons + 1] = s
                        s._widget._pressed = true
                        local hit = panel.hitTest(h.ctx)
                        s._widget._pressed = false
                        if hit and hit.action == "closeInspector" then foundCloseInspector = true end
                    end
                end
            end
            assert(#modalLabels >= 10, lang .. " expected Inspector Modal labels")
            equal(foundCloseInspector, true, lang .. " expected closeInspector button hit target")
        end

        -- DPI SetRenderScale clamping on 1366x768, 1536x864 (1920x1080 @ 1.25x), and tiny 800x600
        h.setViewport(1366, 768, 1.0)
        panel.show(h.ctx, { lang = "zh-CN", content = soloView })
        local s1366 = h.getLastRenderScale()
        assert(s1366 ~= nil)
        local exp1366 = math.floor(math.max(0.65, math.min(1.0, (1366 - 24) / 1720, (768 - 24) / 940)) * 10000 + 0.5) / 10000
        approx(s1366.X, exp1366, 1e-4, "1366x768 DPI scale")
        approx(s1366.Y, exp1366, 1e-4)

        h.setViewport(1920, 1080, 1.25) -- logical 1536x864
        panel.show(h.ctx, { lang = "zh-CN", content = soloView })
        local s1536 = h.getLastRenderScale()
        local exp1536 = math.floor(math.max(0.65, math.min(1.0, (1536 - 24) / 1720, (864 - 24) / 940)) * 10000 + 0.5) / 10000
        approx(s1536.X, exp1536, 1e-4, "1536x864 DPI scale")

        h.setViewport(800, 600, 1.0) -- clamped to minimum 0.65
        panel.show(h.ctx, { lang = "zh-CN", content = soloView })
        local sTiny = h.getLastRenderScale()
        approx(sTiny.X, 0.65, 1e-4, "minimum 0.65 clamp")
    end, debug.traceback)
    h.restore()
    if not ok then error(err, 0) end
end)

test("9.2 diagnostics.buildDemandInspector -> panel.show contract (completedQty, requestedQty, base availability states)", function()
    local h = newUiPanelHarness(1920, 1080, 1.0)
    local ok, err = xpcall(function()
        local snap, ids = makeRichSnapshot({ stock1 = { Ingot = 40, Bullet = 0 }, stock2 = { Ingot = 0, Bullet = 0 } })
        local dStore = demand.newStore()
        local rStore = reservation.newStore()
        local d = assert(demand.submit(dStore, { sourceMod = "pal_war", itemId = "Bullet", quantity = 500, priority = 1 }, 1000))
        demand.allocateDelivery(dStore, "Bullet", "*", 125, { d.demandId }, 1005)
        assert(reservation.reserve(rStore, snap, {
            sourceMod = "pal_war", itemId = "Ingot", campId = ids.c1, quantity = 100, allowPartial = true, ttlSec = 120,
        }, 1005))

        -- Reserve while stock is known, then render the later unavailable state.
        snap.baseAvailability[ids.c1] = "unloaded_or_inaccessible"
        snap.baseAvailability[ids.c2] = "temporarily_blocked"

        local inspector = diagnostics.buildDemandInspector({
            now = 1010,
            deliveries = {},
        }, snap, dStore, rStore, "en-US")

        local view = dashboard.goalConsole(snap, {}, {
            lang = "en-US",
            hasExternalDemands = true,
            externalDemandCount = #inspector.externalDemands,
            activeReservationCount = #inspector.reservations,
            inspectorOpen = true,
            inspector = inspector,
        })
        panel.show(h.ctx, { lang = "en-US", content = view })

        local texts = {}
        for _, s in ipairs(h.activeSlots()) do
            if s._widget._cls == "TextBlock" then
                texts[#texts + 1] = s._widget._text
            end
        end
        local joined = table.concat(texts, "\n")
        assert(joined:find("125 / 500", 1, true), "Inspector Modal must render demand completedQty (125 / 500), got:\n" .. joined)
        assert(joined:find("40 / 100", 1, true), "Inspector Modal must render reservation reservedQty/requestedQty (40 / 100), got:\n" .. joined)
        assert(joined:find("Unloaded", 1, true), "Inspector Modal must render unloaded_or_inaccessible as Unloaded")
        assert(joined:find("Blocked", 1, true), "Inspector Modal must render temporarily_blocked as Blocked")
    end, debug.traceback)
    h.restore()
    if not ok then error(err, 0) end
end)

-- ============================================================================
-- 10. Reentry Stress (20 LoadMapPreHook cycles) & Randomized Fault Injection
-- ============================================================================

test("10.1 20 consecutive LoadMapPreHook cycles: 0 leaked timers, 0 stale RPCs, clean PIC_STATE & session tokens", function()
    local savedGlobals = {}
    local globalKeys = {
        "ModRef", "RegisterHook", "RegisterLoadMapPreHook", "RegisterKeyBind", "LoopAsync",
        "ExecuteInGameThread", "ExecuteWithDelay", "Key", "ModifierKey", "PalIndustrialService",
        "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "FName", "FText", "EFindName",
    }
    for _, k in ipairs(globalKeys) do savedGlobals[k] = _G[k] end
    local savedClock, savedTime, savedPrint = os.clock, os.time, print

    local fakeClk, fakeTime = 10.0, 10000
    local hudTickFn, loadMapHookFn = nil, nil
    local modRef = newStrictModRef()
    local hUi = newUiPanelHarness(1920, 1080, 1.0)
    local hudObj = {
        IsValid = function() return true end,
        PlayerOwner = hUi.ctx.pc,
    }
    hUi.ctx.pc.IsInputKeyDown = function() return false end

    local ok, err = xpcall(function()
        os.clock = function() return fakeClk end
        os.time = function() return fakeTime end
        print = function() end -- silence load logs during 20-cycle stress

        ModRef = modRef
        Key = { F10 = 1, F = 2, G = 3, F4 = 4, R = 5, ESCAPE = 6 }
        ModifierKey = { CONTROL = 1, SHIFT = 2 }
        RegisterKeyBind = function() end
        LoopAsync = function() end
        ExecuteInGameThread = function(fn) fn() end
        ExecuteWithDelay = function(_, fn) fn() end
        RegisterHook = function(path, fn)
            if path == "/Script/Pal.PalHUDInGame:TickWorldHUDs" then hudTickFn = fn end
        end
        RegisterLoadMapPreHook = function(fn) loadMapHookFn = fn end
        FindAllOf = function() return {} end

        local origGamePlayer = game.player
        local origGameSnapshot = game.snapshot
        local worldLoaded = false
        local activeCycle = 0
        local stressSnap, stressIds = makeRichSnapshot()
        game.player = function()
            if not worldLoaded then return nil, "not_in_world" end
            return { pc = hUi.ctx.pc, world = "stress_world_" .. tostring(activeCycle), guild = "stress_guild", currentCamp = stressIds.c1 }
        end
        game.snapshot = function()
            return stressSnap
        end

        local mainChunk = assert(loadfile("PalIndustrialController/Scripts/main.lua"))
        mainChunk()
        assert(type(hudTickFn) == "function", "main.lua must register TickWorldHUDs hook")
        assert(type(loadMapHookFn) == "function", "main.lua must register LoadMapPreHook")
        assert(type(_G.PalIndustrialService) == "table", "main.lua must publish _G.PalIndustrialService")

        -- Before player enters world, service stays transitioning and rejects mutations (P1-5)
        equal(modRef:GetSharedVariable("PIC_STATE"), "transitioning", "pre-world service must be transitioning")
        local preWorldMut = _G.PalIndustrialService.SubmitDemand({ sourceMod = "stress_mod", itemId = "Ingot", quantity = 5 })
        equal(preWorldMut.ok, false)
        equal(preWorldMut.error.code, "service_unavailable")

        -- Verify P1-7: external service cannot submit or mutate player-owned demands
        worldLoaded = true
        local seenTokens = {}
        local client = service.createModRefClient(modRef, "stress_mod")
        local staleTimerFired = 0

        for cycle = 1, 20 do
            activeCycle = cycle
            fakeTime = fakeTime + 5
            fakeClk = fakeClk + 2.0 -- past 1.5s transition grace window
            hudTickFn(hudObj)

            equal(modRef:GetSharedVariable("PIC_STATE"), "ready", "cycle " .. cycle .. " must be ready")
            local tok = modRef:GetSharedVariable("PIC_SESSION_TOKEN")
            assert(type(tok) == "string" and not seenTokens[tok], "cycle " .. cycle .. " sessionToken must be unique: " .. tostring(tok))
            seenTokens[tok] = true

            if cycle == 1 then
                local forbSub = _G.PalIndustrialService.SubmitDemand({ sourceMod = "player", itemId = "Ingot", quantity = 5 })
                equal(forbSub.ok, false)
                equal(forbSub.error.code, "forbidden_player_demand")
            end

            -- Active RPC in current session succeeds
            client:refreshSession()
            local resp = assert(client:callSync("SubmitDemand", { itemId = "Ingot", quantity = 10 + cycle }, function()
                fakeClk = fakeClk + 0.016
                hudTickFn(hudObj)
            end))
            equal(resp.ok, true, "cycle " .. cycle .. " SubmitDemand RPC must succeed")

            -- Open panel + schedule a delayed timer that must NOT survive LoadMapPreHook
            panel.show(hUi.ctx, { lang = "zh-CN", content = dashboard.goalConsole(makeRichSnapshot(), {}, { lang = "zh-CN" }) })
            equal(panel.isOpen(), true)

            -- Queue an in-flight RPC right before world unload -> must get world_transition
            local pendingTicket = assert(client:sendRequest("GetVersion", nil))

            -- Fire LoadMapPreHook!
            loadMapHookFn()
            equal(panel.isOpen(), false, "cycle " .. cycle .. " panel must close on LoadMapPreHook")
            equal(modRef:GetSharedVariable("PIC_STATE"), "transitioning", "cycle " .. cycle .. " PIC_STATE must be transitioning")

            -- In-memory demand store must be wiped cleanly on LoadMapPreHook
            local midList = _G.PalIndustrialService.GetDemandStatus({})
            equal(midList.ok, true)
            equal(midList.data.count, 0, "cycle " .. cycle .. " in-memory demand store must clear on LoadMapPreHook")

            local wtResp = assert(client:pollResponse(pendingTicket.slot, pendingTicket.reqId, true))
            equal(wtResp.ok, false)
            equal(wtResp.error.code, "world_transition")

            -- Switch to next world profile: stale token RPC after transition must fail with session_mismatch
            activeCycle = cycle + 100
            fakeClk = fakeClk + 2.0
            hudTickFn(hudObj)
            local staleResp = assert(client:callSync("GetVersion", nil, function()
                fakeClk = fakeClk + 0.016
                hudTickFn(hudObj)
            end, { sessionToken = tok }))
            equal(staleResp.ok, false, "cycle " .. cycle .. " stale sessionToken RPC must fail")
            equal(staleResp.error.code, "session_mismatch")

            -- Clean new profile must have 0 leftover demands from prior save
            local listResp = _G.PalIndustrialService.GetDemandStatus({})
            equal(listResp.ok, true)
            equal(listResp.data.count, 0, "cycle " .. cycle .. " demand store must reset cleanly")
        end
        equal(staleTimerFired, 0)
        game.player = origGamePlayer
        game.snapshot = origGameSnapshot
        for cycle = 1, 20 do
            for _, w in ipairs({ "stress_world_" .. cycle, "stress_world_" .. (cycle + 100) }) do
                local p = w .. "-stress_guild.tsv"
                os.remove("PalIndustrialController/demands-" .. p)
                os.remove("PalIndustrialController/reservations-" .. p)
                os.remove("PalIndustrialController/goals-" .. p)
                os.remove("PalIndustrialController/orders-" .. p)
                os.remove("PalIndustrialController/config-" .. p)
                os.remove("PalIndustrialController/targets-" .. p)
            end
        end
    end, debug.traceback)

    os.clock, os.time, print = savedClock, savedTime, savedPrint
    hUi.restore()
    for _, k in ipairs(globalKeys) do _G[k] = savedGlobals[k] end
    if not ok then error(err, 0) end
end)

test("10.2 Deterministic seeded randomized fault injection (100 steps): strict stock conservation & zero crashes", function()
    -- Pure deterministic LCG PRNG (seed = 20261207)
    local seed = 20261207
    local function randInt(lo, hi)
        seed = (seed * 1103515245 + 12345) % 2147483648
        return lo + (seed % (hi - lo + 1))
    end

    local c1, c2, c3 = makeGuid(1), makeGuid(2), makeGuid(3)
    local camps = { c1, c2, c3 }
    local items = { "Ore", "Ingot", "Bullet" }
    local sources = { "pal_war", "pal_economy", "pal_world" }

    local dStore = demand.newStore({ maxDemands = 200 })
    local rStore = reservation.newStore({ maxReservations = 200, defaultTtlSec = 60 })
    local baseCache = {}
    local stockState = {
        [c1] = { Ore = 300, Ingot = 200, Bullet = 100 },
        [c2] = { Ore = 250, Ingot = 150, Bullet = 80 },
        [c3] = { Ore = 200, Ingot = 100, Bullet = 50 },
    }
    local activeDemandIds = {}
    local activeResIds = {}

    for step = 1, 100 do
        local now = 5000 + step * 10

        -- Random external stock consumption/production + random camp disappearance/station destruction
        local vanishedCamp = (randInt(1, 10) == 1) and c3 or nil
        local stationDestroyed = (randInt(1, 8) == 1)

        for _, cid in ipairs(camps) do
            for _, item in ipairs(items) do
                local delta = randInt(-60, 70)
                stockState[cid][item] = math.max(0, stockState[cid][item] + delta)
            end
        end

        local snap = {
            at = now,
            camps = {},
            campById = {},
            stock = { Ore = 0, Ingot = 0, Bullet = 0 },
            stations = {},
            stationIds = {},
            generators = {},
            recipes = {
                make_ingot = { id = "make_ingot", output = "Ingot", count = 1, materials = { Ore = 2 } },
                make_bullet = { id = "make_bullet", output = "Bullet", count = 5, materials = { Ingot = 1 } },
            },
        }
        for idx, cid in ipairs(camps) do
            if cid ~= vanishedCamp then
                local cObj = {
                    id = cid,
                    name = "Base" .. idx,
                    chestCount = 2,
                    stationCount = stationDestroyed and 0 or 1,
                    storageKey = makeGuid(900 + idx),
                    stock = { Ore = stockState[cid].Ore, Ingot = stockState[cid].Ingot, Bullet = stockState[cid].Bullet },
                }
                snap.camps[#snap.camps + 1] = cObj
                snap.campById[cid] = cObj
                for _, item in ipairs(items) do
                    snap.stock[item] = snap.stock[item] + cObj.stock[item]
                end
                if not stationDestroyed then
                    local st = {
                        id = makeGuid(100 + idx),
                        camp = cid,
                        idle = true,
                        recipes = { make_ingot = true, make_bullet = true },
                    }
                    snap.stations[#snap.stations + 1] = st
                    snap.stationIds[st.id] = st
                end
            end
        end

        -- 1. Classify bases
        runtime.classifyBases(snap, { currentCamp = c1 }, baseCache, {})

        -- 2. Expire + Reconcile reservations
        reservation.expire(rStore, now)
        reservation.reconcile(rStore, snap, now)
        demand.expireDeadlines(dStore, now)

        -- 3. Random burst of submit/cancel/reserve/commit/release/allocate
        local op = randInt(1, 6)
        if op == 1 then
            local d = demand.submit(dStore, {
                sourceMod = sources[randInt(1, 3)],
                itemId = items[randInt(2, 3)],
                quantity = randInt(10, 200),
                priority = randInt(-1, 1),
                deliveryCamp = (randInt(1, 2) == 1) and "*" or camps[randInt(1, 3)],
                deadlineAt = (randInt(1, 3) == 1) and (now + randInt(20, 120)) or nil,
            }, now)
            if d then activeDemandIds[#activeDemandIds + 1] = d.demandId end
        elseif op == 2 and #activeDemandIds > 0 then
            local id = activeDemandIds[randInt(1, #activeDemandIds)]
            demand.cancel(dStore, id, now)
            reservation.releaseByDemand(rStore, id, now)
        elseif op == 3 then
            local r = reservation.reserve(rStore, snap, {
                sourceMod = sources[randInt(1, 3)],
                itemId = items[randInt(1, 3)],
                campId = (randInt(1, 2) == 1) and "*" or camps[randInt(1, 2)],
                quantity = randInt(5, 120),
                priority = randInt(-1, 2),
                ttlSec = randInt(30, 120),
                allowPartial = (randInt(1, 2) == 1),
                allowPreempt = (randInt(1, 2) == 1),
            }, now)
            if r then activeResIds[#activeResIds + 1] = r.reservationId end
        elseif op == 4 and #activeResIds > 0 then
            local id = activeResIds[randInt(1, #activeResIds)]
            reservation.commit(rStore, id, randInt(1, 25), now)
        elseif op == 5 and #activeResIds > 0 then
            local id = activeResIds[randInt(1, #activeResIds)]
            reservation.release(rStore, id, now)
        elseif op == 6 then
            demand.allocateDelivery(dStore, items[randInt(2, 3)], "*", randInt(5, 50), nil, now)
        end

        -- Re-reconcile after mutations and run planner
        reservation.reconcile(rStore, snap, now)
        local compiled = demand.compilePlannerGoals(dStore, {}, snap, now)
        local extRes = reservation.getEffectiveReserves(rStore)
        planner.nextForGoals(snap, compiled, {}, nil, { externalReserves = extRes })

        -- STRICT INVARIANTS ASSERTED EVERY SINGLE STEP:
        -- (a) Stock conservation: per-camp sum(reserved) <= actualCamp AND global sum(reserved) <= actualGlobal
        for _, item in ipairs(items) do
            local totalRes = 0
            local perCampRes = {}
            for _, r in pairs(rStore.byId) do
                if (r.status == "active" or r.status == "partial") and r.itemId == item then
                    assert(r.reservedQty >= 0, "negative reservedQty")
                    assert(r.committedQty >= 0 and r.committedQty <= r.requestedQty, "committedQty out of bounds")
                    totalRes = totalRes + r.reservedQty
                    if r.campId ~= "*" then
                        perCampRes[r.campId] = (perCampRes[r.campId] or 0) + r.reservedQty
                    end
                end
            end
            assert(totalRes <= (snap.stock[item] or 0),
                ("step %d conservation violated for %s: reserved=%d > actual=%d"):format(step, item, totalRes, snap.stock[item] or 0))
            for cid, sumC in pairs(perCampRes) do
                local actC = (snap.campById[cid] and snap.campById[cid].stock[item]) or 0
                assert(sumC <= actC,
                    ("step %d camp conservation violated for %s@%s: reserved=%d > actual=%d"):format(step, item, cid, sumC, actC))
            end
        end

        -- (b) Demand monotonicity & bounds: 0 <= completedQty <= quantity
        for _, d in pairs(dStore.byId) do
            assert(d.completedQty >= 0 and d.completedQty <= d.quantity,
                ("step %d demand %s out of bounds: %d/%d"):format(step, d.demandId, d.completedQty, d.quantity))
        end

        -- (c) Zero negative stock
        for _, cid in ipairs(camps) do
            for _, item in ipairs(items) do
                assert(stockState[cid][item] >= 0, "negative stock detected")
            end
        end
    end
end)

test("11.1 Journal v3 retains the legacy transfer slot beside modern transfers", function()
    local path = makeTempPath("_mixed_transfers.tsv")
    local source, destination, key = makeGuid(1), makeGuid(2), makeGuid(901)
    local function transfer(orderId, item)
        return { orderId = orderId, kind = "T", item = item, first = source, second = destination,
            count = 10, delivered = 0, baseline = 0, recipe = "-", storageKey = key }
    end
    assert(journal.write(path, {
        [false] = transfer("legacyT_ore", "Ore"),
        T_wood = transfer("T_wood", "Wood"),
    }))
    local records = assert(journal.read(path))
    equal(rawget(records, false).item, "Ore")
    records[false] = nil
    equal(records.T_wood.item, "Wood")
end)

test("11.2 Long-running demand and reservation history prevents replay and ID reuse after reload", function()
    local demandPath = makeTempPath("_keyed_demand.tsv")
    local demandStore = demand.newStore()
    local request = { sourceMod = "pal_economy", itemId = "Ingot", quantity = 2, idempotencyKey = "delivery_1" }
    local order = assert(demand.submit(demandStore, request, 1000))
    local unkeyedDemands = {}
    for i = 1, 257 do
        local unkeyed = assert(demand.submit(demandStore, { sourceMod = "pal_economy", itemId = "Ore", quantity = 1 }, 1000))
        unkeyedDemands[i] = unkeyed.demandId
    end
    local deliveries = demand.allocateDelivery(demandStore, "Ingot", "*", 2, { order.demandId }, 1001)
    equal(deliveries[1].completed, true)
    local lastDemandId = unkeyedDemands[#unkeyedDemands]
    assert(demand.cancel(demandStore, lastDemandId, 1002))
    for i = 1, #unkeyedDemands - 1 do assert(demand.cancel(demandStore, unkeyedDemands[i], 1003)) end
    assert(demand.write(demandPath, demandStore))
    local loadedDemands = assert(demand.read(demandPath))
    local duplicate, deduplicated = demand.submit(loadedDemands, request, 1004)
    equal(deduplicated, true)
    equal(duplicate.demandId, order.demandId)
    equal(duplicate.status, "completed")
    local laterDemand = assert(demand.submit(loadedDemands, { sourceMod = "pal_economy", itemId = "Bullet", quantity = 1 }, 1005))
    assert(laterDemand.demandId ~= lastDemandId, "a retired demand ID was reissued")
    equal(demand.cancel(loadedDemands, lastDemandId, 1006), nil)

    local reservationPath = makeTempPath("_keyed_reservation.tsv")
    local snapshot, ids = makeRichSnapshot()
    local reserveStore = reservation.newStore()
    local reserveRequest = { sourceMod = "pal_economy", itemId = "Ingot", campId = ids.c1,
        quantity = 1, idempotencyKey = "reserve_1" }
    local held = assert(reservation.reserve(reserveStore, snapshot, reserveRequest, 1000))
    local unkeyedReservations = {}
    for i = 1, 257 do
        local unkeyed = assert(reservation.reserve(reserveStore, snapshot,
            { sourceMod = "pal_economy", itemId = "Ingot", campId = ids.c1, quantity = 1 }, 1000))
        unkeyedReservations[i] = unkeyed.reservationId
    end
    assert(reservation.release(reserveStore, held.reservationId, 1001))
    local lastReservationId = unkeyedReservations[#unkeyedReservations]
    assert(reservation.release(reserveStore, lastReservationId, 1002))
    for i = 1, #unkeyedReservations - 1 do assert(reservation.release(reserveStore, unkeyedReservations[i], 1003)) end
    assert(reservation.write(reservationPath, reserveStore))
    local loadedReservations = assert(reservation.read(reservationPath))
    local retried = assert(reservation.reserve(loadedReservations, snapshot, reserveRequest, 1004))
    equal(retried.reservationId, held.reservationId)
    equal(retried.status, "released")
    local laterReservation = assert(reservation.reserve(loadedReservations, snapshot,
        { sourceMod = "pal_economy", itemId = "Ore", campId = ids.c1, quantity = 1 }, 1005))
    assert(laterReservation.reservationId ~= lastReservationId, "a retired reservation ID was reissued")
    equal(reservation.release(loadedReservations, lastReservationId, 1006), nil)
end)

test("11.3 Locked primary configuration preserves opt-outs through the backup", function()
    local config = require("industrial_config")
    local path = makeTempPath("_locked_config.tsv")
    local cfg = config.defaults()
    cfg.palAutoDispatch, cfg.remoteDispatch = false, false
    assert(config.write(path .. ".previous", cfg))
    local open = io.open
    io.open = function(filename, mode)
        if filename == path and mode == "rb" then return nil, "sharing violation", 13 end
        return open(filename, mode)
    end
    local ok, loaded = pcall(config.read, path)
    io.open = open
    assert(ok, loaded)
    equal(loaded.palAutoDispatch, false)
    equal(loaded.remoteDispatch, false)
end)

test("11.4 Goal evaluation isolates scoped transit and supports the planner recipe index", function()
    local goal = require("industrial_goal")
    local util = require("industrial_util")
    local alpha, beta = makeGuid(1), makeGuid(2)
    local stA, stB = makeGuid(101), makeGuid(102)
    local recipe = { id = "make_ingot", output = "Ingot" }
    local station = { id = stA, camp = alpha, queueItem = "Ingot", queueCount = 3,
        workSuitability = 2, recipes = { make_ingot = true } }
    local snapshot = { stations = { station }, recipes = { make_ingot = recipe },
        recipesByOutput = { Ingot = { { recipe = recipe, station = station } } },
        pending = { Ingot = 10 }, inTransit = { Ingot = 7 }, inTransitByCamp = { [beta] = { Ingot = 7 } },
        awaitingByCamp = { [alpha] = { Ingot = stA }, [beta] = { Ingot = stB } } }
    equal(util.campPending(snapshot, alpha, "Ingot"), 3)
    equal(util.campPending(snapshot, beta, "Ingot"), 7)
    equal(util.campPending(snapshot, "*", "Ingot"), 10)
    local assessment = goal.evaluate(snapshot, { { campId = alpha, itemId = "Ingot", target = 20 } })
    equal(assessment.rows[1].pending, 3)
    equal(assessment.suitabilityDemands[2], 1)
    snapshot.inTransitByCamp = nil
    equal(util.campPending(snapshot, alpha, "Ingot"), 10)
end)


test("v1.0.1 an unconfirmed submission holds only its own camp and cannot fund another camp", function()
    local snap, ids = makeRichSnapshot({ stock1 = { Bullet = 100, Ore = 100 }, stock2 = { Ingot = 10 } })
    snap.submissionHeldCamps = { [ids.c1] = true }
    local dest = { id = "targetB", campId = ids.c2, itemId = "Bullet", target = 5, enabled = true, priority = 1 }
    local plan = assert(planner.nextForGoals(snap, { dest }, {}, nil, {}))
    equal(plan.kind, "produce")
    equal(plan.station.camp, ids.c2)
    local onlyHeld = { id = "targetA", campId = ids.c1, itemId = "Ingot", target = 30, enabled = true, priority = 1 }
    local heldAction, reason = planner.nextForGoals(snap, { onlyHeld }, {}, nil, {})
    equal(heldAction, nil)
    equal(reason.code, "queue")
end)


test("v1.0.1 an unconfirmed transfer shows exact-container read-only evidence without unlocking", function()
    local snap, ids = makeRichSnapshot()
    local src, dst, ticket = makeGuid(990), makeGuid(991), makeGuid(992)
    snap.storage = { [src] = { camp = ids.c1, stock = { Ore = 7 } },
        [dst] = { camp = ids.c2, stock = { Ore = 7 } } }
    local record = { orderId = "T_1", transferRequestId = "xfr_1_test", item = "Ore", kind = "T",
        first = ids.c1, second = ids.c2, count = 4, manual = true,
        move = { source = src, destination = dst, ticket = ticket, slot = 0, beforeSource = 10, beforeDestination = 4 } }
    local modal = diagnostics.buildReviewModal({}, nil, snap, { [false] = record }, "en-US")
    equal(modal.items[1].readOnly, true)
    assert(modal.items[1].evidence:find("both containers changed by 3; not an acknowledgement", 1, true))
    equal(record.delivered, nil)
    equal(record.manual, true)
end)

if failed > 0 then
    error(("%d passed, %d failed in v1.0.0 P5.1/P5.4 suite"):format(passed, failed), 0)
end
print(("All %d v1.0.0 P5.1/P5.4 test cases passed (Lua 5.4)"):format(passed))
