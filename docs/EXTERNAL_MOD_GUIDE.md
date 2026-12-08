# 外部 MOD 接入指南（EXTERNAL_MOD_GUIDE）

本指南面向 **PalWorld / PalEconomy / PalWar / PalEmpire** 等第三方或生态协同 Lua MOD 开发者，说明如何发现、接入 **PalIndustrialController v1.0.0** 工业服务，并在其未安装、被禁用或处于切图过渡期时优雅降级。

> **重要原则**：
> 1. **零强依赖**：任何外部 MOD 都不应把 `PalIndustrialController` 设为硬前置；当总控不存在或未就绪时，外部 MOD 必须能平滑回退。
> 2. **原始类型契约**：跨 MOD 使用 `ModRef:SetSharedVariable` / `GetSharedVariable` 时，只允许传递 `string`、`number`、`boolean`、`nil`，严禁传递 Lua `table` 或 UE4SS `UObject`。
> 3. **单线程安全**：服务调用与事件投递全部在 GameThread 执行；如果外部 MOD 处于非 GameThread 回调（如 `LoopAsync`）中，推荐优先通过 `ModRef` 槽位投递异步 RPC。

---

## 1. 服务发现（Discovery）

在 UE4SS 环境中，外部 MOD 可按以下两种方式发现工业总控：

### 方式 A：通过 `ModRef`（推荐，完全解耦、零文件依赖）

在 UE4SS 中获取总控 MOD 引用（或直接在共有 `ModRef` 上读取共享变量）：

```lua
local function findPicModRef()
    -- 若你的 MOD 运行在同一 UE4SS 上下文，可通过 FindMod / ModRef 检查共享变量
    if type(ModRef) == "table" or type(ModRef) == "userdata" then
        local ok, proto = pcall(ModRef.GetSharedVariable, ModRef, "PIC_PROTOCOL")
        if ok and proto == "json-modref-v1" then
            return ModRef
        end
    end
    return nil
end
```

### 方式 B：同进程 Lua Facade（`_G.PalIndustrialService`）

当同一 UE4SS Lua 虚拟机内存在 `_G.PalIndustrialService` 时，可直接调用其 17 个方法及 `registerAbstractSimHook`：

```lua
local svc = rawget(_G, "PalIndustrialService")
if type(svc) == "table" then
    local ver = svc.GetVersion()
    if ver.ok and ver.data.state == "ready" then
        local resp = svc.SubmitDemand({
            sourceMod = "pal_economy",
            itemId = "Ingot",
            quantity = 200,
            mode = "batch",
            priority = 0,
            idempotencyKey = "eco_order_1001",
        })
    end
end
```

---

## 2. 使用 `createModRefClient` 接入

若外部 MOD 可直接引用 `industrial_service.lua`（或将客户端封装复制入自身脚本），可使用内建的 `service.createModRefClient(modRef, sourceMod, opts)`：

```lua
local service = require("industrial_service")

local client = service.createModRefClient(ModRef, "pal_war", { slot = 2 })

-- 1. 发现协议、能力与当前会话令牌
local info, discErr = client:discover()
if not info or info.protocol ~= "json-modref-v1" then
    return -- 降级：总控未加载
end

-- 2. 若服务处于 ready，则发起需求与库存预留
if info.state == "ready" then
    local ticket, sendErr = client:sendRequest("SubmitDemand", {
        itemId = "AssaultRifle_Ammo",
        quantity = 500,
        mode = "batch",
        priority = 1,
        deliveryCamp = "*",
        deadlineAt = os.time() + 1800,
        idempotencyKey = "war_raid_ammo_01",
    })
    -- 下一帧/tick 轮询结果：
    if ticket then
        local resp, pollErr = client:pollResponse(ticket.slot, ticket.reqId, true)
        if resp and resp.ok then
            -- resp.data.demandId
        end
    end
end
```

---

## 3. 零依赖原生 `ModRef` JSON-RPC 接入片段

如果 **PalEconomy / PalWar / PalEmpire** 不希望引入 `PalIndustrialController` 的任何 `.lua` 模块，只需自带任意轻量 JSON 编解码器（或拼接固定结构 JSON），即可按如下 30 行标准协议与总控通信：

```lua
-- 零外部依赖示例：原生 ModRef JSON-RPC 客户端骨架
local PicBridge = {
    sourceMod = "pal_empire",
    sessionToken = nil,
    reqSeq = 0,
    evtCursor = 0,
}

function PicBridge:isAvailable(modRef)
    if not modRef then return false end
    local ok, proto = pcall(modRef.GetSharedVariable, modRef, "PIC_PROTOCOL")
    if not ok or proto ~= "json-modref-v1" then return false end
    local state = modRef:GetSharedVariable("PIC_STATE")
    self.sessionToken = modRef:GetSharedVariable("PIC_SESSION_TOKEN")
    return state == "ready" and type(self.sessionToken) == "string" and self.sessionToken ~= ""
end

function PicBridge:sendRpc(modRef, jsonEncode, method, paramsJsonObj)
    if not self:isAvailable(modRef) then
        return nil, "service_unavailable"
    end
    local slots = tonumber(modRef:GetSharedVariable("PIC_RPC_SLOTS")) or 16
    local chosenSlot = nil
    for s = 0, slots - 1 do
        local cur = modRef:GetSharedVariable("PIC_RPC_REQ_" .. s)
        if cur == nil or cur == "" then
            chosenSlot = s
            break
        end
    end
    if chosenSlot == nil then
        return nil, "rpc_slots_full"
    end

    self.reqSeq = self.reqSeq + 1
    local reqId = self.sourceMod .. "_" .. tostring(self.reqSeq)
    local payload = jsonEncode({
        reqId = reqId,
        sessionToken = self.sessionToken,
        sourceMod = self.sourceMod,
        method = method,
        params = paramsJsonObj,
    })

    -- 防撕裂写序：先写槽位负载，再递增 PIC_RPC_REQ_SEQ
    modRef:SetSharedVariable("PIC_RPC_REQ_" .. chosenSlot, payload)
    local globalSeq = tonumber(modRef:GetSharedVariable("PIC_RPC_REQ_SEQ")) or 0
    modRef:SetSharedVariable("PIC_RPC_REQ_SEQ", math.floor(globalSeq) + 1)
    return { slot = chosenSlot, reqId = reqId }, nil
end

function PicBridge:pollRpc(modRef, jsonDecode, ticket)
    local resKey = "PIC_RPC_RES_" .. tostring(ticket.slot)
    local raw = modRef:GetSharedVariable(resKey)
    if type(raw) ~= "string" or raw == "" then
        return nil, "pending"
    end
    local resp = jsonDecode(raw)
    if type(resp) == "table" and resp.reqId == ticket.reqId then
        modRef:SetSharedVariable(resKey, "") -- 消费后清空响应槽位
        return resp, nil
    end
    return nil, "pending"
end
```

---

## 4. 事件轮询与会话轮转处理（Session Rotation）

### 4.1 轮询 64 槽事件环形缓冲区

```lua
function PicBridge:pollEvents(modRef, jsonDecode, onEvent)
    local latestSeq = tonumber(modRef:GetSharedVariable("PIC_EVT_SEQ")) or 0
    local ringSize = tonumber(modRef:GetSharedVariable("PIC_EVT_RING_SIZE")) or 64
    local liveToken = modRef:GetSharedVariable("PIC_SESSION_TOKEN")

    -- 会话轮转检测：切图或重载存档后重置本地游标与会话令牌
    if liveToken ~= self.sessionToken or latestSeq < self.evtCursor then
        self.sessionToken = liveToken
        self.evtCursor = 0
    end
    if latestSeq <= self.evtCursor then return end

    local startSeq = math.max(self.evtCursor + 1, latestSeq - ringSize + 1)
    for s = startSeq, latestSeq do
        local slot = (s - 1) % ringSize
        local raw = modRef:GetSharedVariable("PIC_EVT_" .. slot)
        if type(raw) == "string" and raw ~= "" then
            local ok, env = pcall(jsonDecode, raw)
            if ok and type(env) == "table" and env.seq == s then
                onEvent(env)
            end
        end
    end
    self.evtCursor = latestSeq
end
```

### 4.2 会话轮转处理规范

每当玩家返回标题界面、切换存档或重新加载地图时，`PalIndustrialController` 会在 `RegisterLoadMapPreHook` 中执行以下动作：
1. 广播终态事件 `system.world_unloading`；
2. 将 `PIC_STATE` 置为 `"transitioning"`，清退待处理 RPC 并返回 `world_transition`；
3. 轮转生成全新的 `PIC_SESSION_TOKEN` 并将 `PIC_EVT_SEQ` 归零；
4. 待玩家进入新世界且档案初始化完毕后，将 `PIC_STATE` 置为 `"ready"` 并广播 `system.session_ready`。

**外部 MOD 最佳实践**：
- 收到 `session_mismatch`、`world_transition` 或 `service_unavailable` 错误时，停止发送变更类 RPC，等待 `PIC_STATE == "ready"` 后重新读取 `PIC_SESSION_TOKEN`，并在需要时用原 `idempotencyKey` 安全重放。
- 避免将旧世界的 `demandId` / `reservationId` 跨存档复用。

---

## 5. 各生态 MOD 典型接入模式

| 生态 MOD | 推荐调用组合 | 关键注意事项 |
| --- | --- | --- |
| **PalEconomy（经济/贸易）** | `GetInventory` + `ReserveResources(ttlSec=300)` + `CommitReservation` / `ReleaseReservation` | 贸易挂单锁定货物使用 `ReserveResources`；成交调用 `CommitReservation`，撤单调用 `ReleaseReservation`；玩家离线或 MOD 崩溃后 TTL 自动到期释放，不死锁库存 |
| **PalWar（攻防/战备）** | `SubmitDemand(priority=1, deadlineAt=...)` + `RequestTransfer` + `pollEvents("demand.*")` | 战备物资设置 `deadlineAt` 避免战局结束后无限占用产线；紧急调拨可先 `ReserveResources` 再带 `reservationId` 调用 `RequestTransfer` |
| **PalEmpire / PalWorld（大世界/据点扩展）** | `GetCapacity` + `EstimateProduction` + `registerAbstractSimHook` | 当远程据点被引擎流式卸载（`unloaded_or_inaccessible`）时，可通过 `registerAbstractSimHook` 提供只读抽象产能估算；**注：`abstractSimHook` 仅作只读顾问信息返回，绝不污染真实据点库存或账本** |

---

## 6. 缺失或未加载时的优雅降级

`PalIndustrialController` 设计为可随时热插拔与独立运行：
1. **总控未安装**：`PIC_PROTOCOL` 为 `nil` 且 `_G.PalIndustrialService == nil` -> 外部 MOD 跳过工业总控协作，回退至自身默认逻辑。
2. **总控处于 `transitioning` / `paused`**：
   - 只读查询 `PIC_INVENTORY_SUMMARY` 可继续读取最近一次发布的 32KB 摘要（注意检查 `incomplete` 与 `truncated` 字段）。
   - 变更类请求收到 `service_unavailable` -> 外部 MOD 保留本地待提交状态，待 `system.session_ready` 后重试。
3. **跨据点卸载据点（`unloaded_base`）**：`RequestTransfer` 会安全拦截向未加载据点发起的实物转移；外部 MOD 应推迟转移，待玩家靠近加载该据点后再重试。
4. **单边故障隔离**：外部事件回调函数若抛出 Lua 错误，`industrial_events` 会通过 `pcall` 隔离错误并计入 `bus.callbackErrors`，绝不影响总控主循环或其他健康订阅者。
