# PalIndustrialController v1.0.0 工业服务 API 参考（SERVICE_API）

本文档定义 **PalIndustrialController v1.0.0** 对外暴露的版本化工业服务接口、统一响应信封、错误码、23 个事件主题以及跨 MOD `ModRef` 原始类型 JSON-RPC 通信协议。

- **API 版本**：`1.0.0`（`service.API_VERSION`）
- **MOD 版本**：`1.0.0`（`service.MOD_VERSION`）
- **Wire 协议**：`json-modref-v1`（`service.PROTOCOL`）
- **运行约束**：100% 单线程 GameThread 执行；零 Lua 协程；所有返回值经 `industrial_json.sanitize` 深度清洗，严格不含 UObject、函数、线程或元表。

---

## 1. 调用入口与线程模型

外部 MOD 可通过两种等价传输通道调用完全相同的 17 个服务方法：

1. **同进程 Lua Facade（`lua_direct`）**：直接调用全局只读门面 `_G.PalIndustrialService`（支持点号 `.Method(...)` 与冒号 `:Method(...)` 调用）。此外，门面还额外提供非 RPC 的进程内钩子注册方法：`registerAbstractSimHook(name, fn)` 与 `unregisterAbstractSimHook(name)`。
2. **UE4SS `ModRef` JSON-RPC（`modref_json_rpc`）**：通过 `ModRef:SetSharedVariable` / `ModRef:GetSharedVariable` 的 16 个请求槽位与纯原始类型（`string` / `number` / `boolean` / `nil`）通信，不依赖共享 Lua 表或 `require`。

### 非 GameThread 变更排队（Mutation Queue）

- **只读方法**（`GetVersion`、`GetCapabilities`、`GetDemandStatus`、`GetInventory`、`GetCapacity`、`EstimateProduction`、`SubscribeEvents`、`UnsubscribeEvents`）在可用时直接返回结果。
- **变更方法**（`SubmitDemand`、`UpdateDemand`、`CancelDemand`、`PauseDemand`、`ResumeDemand`、`RequestTransfer`、`ReserveResources`、`ReleaseReservation`、`CommitReservation`）：
  - 若 `svc.state == "transitioning"`（地图切换或初始化期间），立即 fail-closed 返回 `service_unavailable`。
  - 若当前不在 GameThread（`inGameThread == false`），自动进入 `pendingMutations` 队列并在下一个 `TickWorldHUDs` 由 `service.pumpMutations(svc, 8)` 排空执行，同步返回：
    ```json
    {
      "ok": true,
      "apiVersion": "1.0.0",
      "data": { "queued": true, "mutationId": "mut_1", "method": "SubmitDemand" }
    }
    ```
  - 通过 `ModRef` JSON-RPC 投递的请求统一在 GameThread 的 `TickWorldHUDs -> service.pumpRpc` 中同步执行。

---

## 2. 统一响应信封与错误码

### 成功信封

```json
{
  "ok": true,
  "apiVersion": "1.0.0",
  "data": { }
}
```

### 失败信封

```json
{
  "ok": false,
  "apiVersion": "1.0.0",
  "error": {
    "code": "error_code",
    "message": "human-readable description"
  }
}
```

### 标准错误码表

| 错误码 (`error.code`) | 触发来源 | 说明 |
| --- | --- | --- |
| `invalid_argument` | 参数校验 | 缺少必填字段、类型不匹配、越界数值、非法 ID 或 `reqId` 缺失 |
| `invalid_json` | JSON-RPC 解码 | 请求体非合法 RFC 8259 JSON、包含控制字符/循环/深度 > 16 或超过 `65536` 字节 |
| `unknown_method` | 方法路由 | 调用了不在 17 个白名单方法内的方法名 |
| `session_mismatch` | 会话隔离 | 请求中的 `sessionToken` 与当前世界会话 `PIC_SESSION_TOKEN` 不一致 |
| `service_unavailable` | 生命周期门控 | 当前处于 `transitioning`（切图/世界未就绪）状态，拒绝变更类请求 |
| `world_transition` | `resetSession` | 切图卸载（`LoadMapPreHook`）时清退尚未处理的在途 RPC 槽位 |
| `response_too_large` | JSON-RPC 编码 | 响应序列化超出 `65536` 字节上限 |
| `forbidden_player_demand` | 权限隔离 | 外部服务试图以 `sourceMod == "player"` 提交或修改/取消/暂停/恢复玩家自有需求 |
| `demand_not_found` | 需求账本 | 指定 `demandId` 不存在 |
| `demand_terminal` | `industrial_demand` | 需求已处于终态（`completed` / `cancelled` / `expired`），不可再更新/暂停/取消 |
| `quantity_below_completed` | `industrial_demand` | `UpdateDemand` 试图将 `batch` 模式数量改小至低于 `completedQty` |
| `max_demands_exceeded` | `industrial_demand` | 活跃外部需求数量达到上限（默认 `500`） |
| `snapshot_unavailable` | 快照门控 | `EstimateProduction` 调用时尚未取得据点快照 |
| `snapshot_incomplete` | 快照门控 | 快照缺失或不完整（`snap.incomplete == true`），禁止调拨或新建预留 |
| `planner_unavailable` | 规划器门控 | `industrial_planner.simulateGoal` 不可用 |
| `simulation_failed` | 规划器仿真 | `simulateGoal` 执行异常 |
| `unloaded_base` | `baseAvailability` | `RequestTransfer` 的来源或目标据点处于 `unloaded_or_inaccessible` 状态 |
| `stock_held_by_order` | 守恒保护 | `journal.holdsStock` 检测到目标物品在来源或目标据点正被在途订单锁存基线 |
| `insufficient_stock` | 库存/预留核算 | 扣除安全保底、他人预留与未确认交付后，可用余量不足（且抢占或部分预留无法满足） |
| `transfer_rejected` | 调拨入队 | 底层 `enqueueTransfer` 钩子拒绝调拨请求 |
| `reservation_not_found` | 预留账本 | 指定 `reservationId` 不存在 |
| `forbidden_reservation` | 权限隔离 | `RequestTransfer` 引用的 `reservationId` 不属于当前 `sourceMod` |
| `reservation_not_active` | 预留状态机 | 预留不处于活跃态（`active` 或 `partial`） |
| `reservation_mismatch` | 预留校验 | `RequestTransfer` 传入的 `itemId` 或 `campId` 与预留记录不匹配 |
| `max_reservations_exceeded` | `industrial_reservation` | 活跃预留数量达到上限（默认 `500`） |
| `internal_error` | 兜底异常 | 内部 `pcall` 捕获的非预期 Lua 运行异常 |

> 注：`industrial_demand` 与 `industrial_reservation` 的细粒度校验错误码（如 `invalid_source_mod`、`invalid_item_id`、`invalid_quantity`、`invalid_mode`、`invalid_priority`、`invalid_delivery_camp`、`invalid_deadline`、`invalid_hysteresis`、`invalid_idempotency_key`、`invalid_ttl`、`invalid_camp_id`、`reservation_empty`、`invalid_amount`）会直接透传为 `error.code`。

---

## 3. 17 个工业服务方法参考

### 3.1 元信息与能力发现

#### 1. `GetVersion()`
返回 API、MOD 与当前会话状态。
- **参数**：无（或 `nil`）。
- **返回 `data`**：
  ```json
  {
    "apiVersion": "1.0.0",
    "modVersion": "1.0.0",
    "protocol": "json-modref-v1",
    "sessionToken": "pic_1765170000_1",
    "state": "ready"
  }
  ```

#### 2. `GetCapabilities()`
返回支持的方法列表、传输通道、限额及特性开关。
- **参数**：无（或 `nil`）。
- **返回 `data`**：
  - `methods`：全部 17 个方法名数组
  - `transports`：`["lua_direct", "modref_json_rpc"]`
  - `limits`：`{ maxDemands = 500, maxReservations = 500, maxRpcBytes = 65536, rpcSlots = 16, eventRingSize = 64 }`
  - `features`：`{ multiOrder = true, reservations = true, partialDelivery = true, unloadedBaseClassification = true, abstractSimHook = true, externalConflictYield = true }`

---

### 3.2 多来源需求管理（Demands）

#### 3. `SubmitDemand(request)`
提交外部工业生产/补货需求。外部 MOD 不可使用 `sourceMod == "player"`。
- **参数 `request`（table）**：
  - `sourceMod` (`string`, 必填/RPC信封自动补全): `1..48` 字符，`^[%w_%-]+$`，不可为 `"player"`
  - `itemId` (`string`, 必填): `1..96` 字符，`^[%w_%-]+$`
  - `quantity` (`integer`, 必填): `1..1000000`
  - `mode` (`string`, 可选, 默认 `"batch"`): `"batch"`（增量批次）或 `"maintain"`（持续库存下限）
  - `priority` (`integer`, 可选, 默认 `0`): `-1..2`（`sourceMod ~= "player"` 且未传 `allowCritical = true` 时自动钳制至最高 `1`）
  - `deliveryCamp` (`string`, 可选, 默认 `"*"`): 目标据点 32 位 GUID 或 `"*"`
  - `deadlineAt` (`integer`, 可选): Unix 秒级到期时间戳，到期自动转为 `expired`
  - `hysteresisPct` (`integer`, 可选, 默认 `10`): `0..50`
  - `idempotencyKey` (`string`, 可选): `1..128` 字符，按 `sourceMod|idempotencyKey` 幂等去重
  - `owner` (`string`, 可选, 默认 `sourceMod`): `1..64` 字符
  - `meta` (`table`, 可选): 最多保留 8 个键值，字符串最多保留 128 字节，保留完整 UTF-8 字符
- **返回 `data`**：`{ demandId, status, deduplicated, demand }`。非去重创建时触发 `demand.created` 事件。

#### 4. `UpdateDemand(demandId, changes)` / `UpdateDemand({ demandId, changes | ... })`
更新非终态外部需求（禁止修改 `sourceMod == "player"` 的需求）。
- **可变更字段 `changes`**：`quantity`、`priority`（受限于 `allowCritical`）、`deliveryCamp`、`deadlineAt`（传 `false` 可清除）、`hysteresisPct`、`reservedQty`、`meta`。
- **行为**：若 `mode == "batch"` 且 `completedQty >= quantity`，自动转为 `completed`、释放关联预留并触发 `reservation.released` 与 `demand.completed`。否则触发 `demand.updated`。
- **返回 `data`**：`{ demand, releasedReservations? }`。

#### 5. `CancelDemand(demandId)` / `CancelDemand({ demandId })`
取消外部需求，清零 `reservedQty`，并自动释放所有以该 `demandId` 关联的活跃预留。
- **触发事件**：`reservation.released`（逐条）与 `demand.cancelled`。
- **返回 `data`**：`{ demand, releasedReservations }`。

#### 6. `PauseDemand(demandId)` / `PauseDemand({ demandId })`
暂停非终态外部需求，状态转为 `paused`，触发 `demand.updated`。
- **返回 `data`**：`{ demand }`。
- 玩家核验一笔已结束但去向未证实的原版订单时，总控也会暂停与该订单显式关联的未完外部单次需求，包括该需求的前置料生产。不会改动维持库存或无关联需求。既有已发请求的确切收据仍可记账，部分交付不会自动恢复新调度。
- 对原版采集场、多产物场、远征奖励，只有总控在发出搬运请求前明确绑定的同物单次需求，且源槽减少与目标箱增加已核对，才会计入批次。普通库存涨跌、农田和牧场自然产物不作为该批次的收据。

#### 7. `ResumeDemand(demandId)` / `ResumeDemand({ demandId })`
将处于 `paused` 的外部需求恢复为 `pending` 并清空 `blockReason`，触发 `demand.updated`。
- **返回 `data`**：`{ demand }`。

#### 8. `GetDemandStatus(demandId | filter | nil)`
查询单条需求详情或按条件过滤需求列表。
- **单条查询**（传 `string` 或 `{ demandId = "..." }`）：返回 `{ demand }`（不存在时报 `demand_not_found`）。
- **列表查询**（传 `nil` 或过滤表 `{ sourceMod, owner, status, itemId, deliveryCamp, externalOnly, activeOnly }`）：按优先级降序、截止时间升序、创建时间升序返回 `{ demands, count }`。

---

### 3.3 库存、产能与生产估算

#### 9. `GetInventory(scope)`
查询精确的 7 桶库存明细与据点可用性状态。
- **参数 `scope`（可为 `nil`）**：`{ itemId?, campId?, includeAbstract? }`。
- **指定 `itemId` 时返回 `data`**：
  - `incomplete` (`boolean`)
  - `scope` (`{ itemId, campId }`)
  - `item`：7 桶对象 `{ itemId, campId, actual, safetyReserve, reserved, unconfirmedDelivery, available, inTransit, stationBuffered }`
  - `items`：`{ [itemId] = item }`
  - `byCamp`：按据点拆分的 7 桶明细（附带 `availability` 4 态之一）
  - `abstract`：当 `includeAbstract == true` 且注册了 `abstractSimHook` 时返回按据点汇总的只读建议信息
- **未指定 `itemId` 时返回 `data`**：`{ incomplete, scope, items, byCamp, abstract }`（涵盖快照中非零物品及活跃预留物品）。

#### 10. `GetCapacity(scope)`
查询各据点工业设施、发电状态、在制订单与能力评分。
- **参数 `scope`（可为 `nil`）**：`{ campId?, includeAbstract? }`。
- **返回 `data.camps[campId]`**：
  `{ campId, name, availability, chestCount, stationCount, idleStations, busyStations, generatorCount, minEnergyRatio, suitabilityPower, activeOrderCount, role, abstract }`。

#### 11. `EstimateProduction(request)`
调用只读 `planner.simulateGoal` 预估指定物品生产路径、调拨步骤、瓶颈与 ETA（严格零突变）。
- **参数 `request`**：`{ itemId (必填), quantity (1..1000000, 必填), campId?, includeAbstract? }`。
- **返回 `data`**：`{ craftableNow, totalDeficit, steps, transfers, bottlenecks, etaSec, etaConfidence, abstractHint }`。

---

### 3.4 跨据点调拨与 7 桶战略预留

#### 12. `RequestTransfer(request)`
校验可用余量与守恒规则后，将跨据点实物调拨请求入队。
- **参数 `request`**：
  - `sourceCamp` (`string`, 必填, 不可为 `"*"`)
  - `destCamp` (`string`, 必填, 不可为 `"*"`, 不可等于 `sourceCamp`)
  - `itemId` (`string`, 必填)
  - `amount` (`integer`, `1..1000000`, 必填)
  - `sourceMod` (`string`, 默认 `"external"`)
  - `reservationId` (`string`, 可选): 若传入，校验归属、活跃态、`itemId` 与 `campId`，并精确解锁该预留自身份额（计入 `otherCampReservedAtSource` 与 `globalSpillAtSource` 防越界透支）
  - `demandId` (`string`, 可选)
  - `idempotencyKey` (`string`, 可选)
- **前置门控**：`snapshot.incomplete ~= true`、双端据点非 `unloaded_or_inaccessible`、`not journal.holdsStock(...)`、源据点 `available >= amount`。
- **返回 `data`**：`{ transferRequestId, status = "queued", deduplicated }`。

#### 13. `ReserveResources(request)`
创建或幂等复用库存战略预留。
- **参数 `request`**：
  - `sourceMod` (`string`, 必填)
  - `itemId` (`string`, 必填)
  - `quantity` (`integer`, `1..1000000`, 必填)
  - `campId` (`string`, 可选, 默认 `"*"`)
  - `priority` (`integer`, 可选, 默认 `0`, 范围 `-1..2`)
  - `ttlSec` (`integer`, 可选, 默认 `300`, 范围 `30..3600`)
  - `allowPartial` (`boolean`, 可选): 可用库存不足时是否允许创建 `partial` 部分预留
  - `allowPreempt` (`boolean`, 可选): 是否允许抢占更低优先级预留（若抢占后仍不满足需求且无 `allowPartial`，**原子回滚**所有被抢占记录）
  - `demandId` / `owner` / `idempotencyKey` (`string`, 可选)
- **触发事件**：`reservation.preempted`（每条被削减预留）与 `reservation.created`。
- **返回 `data`**：`{ reservation, preempted, deduplicated }`。

#### 14. `ReleaseReservation(reservationId)` / `ReleaseReservation({ reservationId })`
主动释放活跃（`active`/`partial`）预留，将 `reservedQty` 清零、状态设为 `released`，并触发 `reservation.released`。
- **返回 `data`**：`{ reservation }`。

#### 15. `CommitReservation(reservationId, amount)` / `CommitReservation({ reservationId, amount? })`
提交消费部分或全部已预留库存（`amount == nil` 时提交全部剩余 `reservedQty`）；当 `reservedQty` 归零时状态转为 `committed`。触发 `reservation.committed`。
- **返回 `data`**：`{ reservation }`。

---

### 3.5 事件订阅与退订

#### 16. `SubscribeEvents(eventTypeOrReq, callback)`
- **Lua 进程内回调模式**（提供 `callback` 函数）：注册通配/前缀/精确过滤器（`"*"`、`"demand.*"`、`"order.delivered"` 或数组 `{ "demand.*", "transfer.failed" }`），返回 `{ subscriptionId, mode = "callback", cursorSeq, sessionToken }`。
- **ModRef 环形缓冲拉取模式**（无 `callback`，含 JSON-RPC 调用）：返回 `{ mode = "ring_buffer", cursorSeq, ringSize = 64, sessionToken, keyPrefix = "PIC_EVT_", seqKey = "PIC_EVT_SEQ" }`。

#### 17. `UnsubscribeEvents(subscriptionId)` / `UnsubscribeEvents({ subscriptionId })`
移除进程内订阅者，返回 `{ subscriptionId, unsubscribed }`。

---

## 4. 全部 23 个事件主题（`industrial_events.TOPICS`）

`industrial_events` 维护严格 FIFO 队列与 64 槽环形缓冲区（`ringSize = 64`，`maxPending = 256`，每 tick 最多刷新 `maxFlushPerTick = 32`）。

- **去重策略**：**非终态事件**默认有 `dedupCooldownSec = 2` 秒去重冷却（按 `topic|dedupKey/demandId/orderId`）；终态事件不走去重冷却，满队列时优先保留；如果整条队列都是终态且仍有新终态进入，最旧事件会被淘汰。消费者重连或发现序号缺口时应重新查询状态。

| 分类 | 主题 (`topic`) | 终态 (`TERMINAL_TOPICS`) | 典型触发时机 |
| --- | --- | --- | --- |
| **需求 (7)** | `demand.created` | 否 | `SubmitDemand` 创建新需求 |
| | `demand.updated` | 否 | `UpdateDemand` / `PauseDemand` / `ResumeDemand` |
| | `demand.progress` | 否 | 交付核销推进外部需求 `completedQty` |
| | `demand.blocked` | 否 | 需求遭遇生产/材料/设施阻塞 |
| | `demand.completed` | **是** | 批次需求全额交付或更新达标 |
| | `demand.cancelled` | **是** | `CancelDemand` 取消需求 |
| | `demand.expired` | **是** | 超过 `deadlineAt` 到期 |
| **订单 (3)** | `order.started` | 否 | 原版工位订单受理并写入 Journal v3 |
| | `order.delivered` | **是** | 订单交付核销完成（含部分交付进度） |
| | `order.manual_review` | **是** | 账本触发 `manual = true` 人工核验锁 |
| **调拨 (2)** | `transfer.completed` | **是** | 跨据点调拨双端差额核验成功 |
| | `transfer.failed` | **是** | 跨据点调拨失败或超时转人工核验 |
| **预留 (6)** | `reservation.created` | 否 | `ReserveResources` 新建预留 |
| | `reservation.committed` | **是** | `CommitReservation` 核销预留 |
| | `reservation.released` | **是** | `ReleaseReservation` 或取消/完成需求联动释放 |
| | `reservation.preempted` | **是** | 高优先级预留抢占低优先级预留 |
| | `reservation.conflict` | **是** | `reservation.reconcile` 检测到实物库存低于预留总量 |
| | `reservation.expired` | **是** | 预留超过 `ttlSec` 到期清理 |
| **系统与冲突 (5)** | `conflict.external_order` | 否 | `observeStationOwnership` 检测到外部 MOD 占用或改单 |
| | `facility.unavailable` | 否 | 据点或设施处于未加载/暂时受阻状态 |
| | `system.session_ready` | **是** | 世界加载完成、档案初始化且 `PIC_STATE` 转为 `"ready"` |
| | `system.world_unloading` | **是** | `RegisterLoadMapPreHook` 触发世界卸载 |
| | `system.service_unavailable` | **是** | 服务不可用/切图停机通告 |

### 事件信封结构

```json
{
  "seq": 42,
  "sessionToken": "pic_1765170000_1",
  "topic": "order.delivered",
  "at": 1765170120,
  "sourceMod": "pal_war",
  "demandId": "dem_1_pal_war",
  "orderId": "P_1765170080_1",
  "payload": { }
}
```

---

## 5. `ModRef` 原始类型 JSON-RPC 线协议与环形缓冲

UE4SS `ModRef:SetSharedVariable` / `ModRef:GetSharedVariable` 严格禁止传递 Lua 表或 UObject，否则可能引发运行期异常或崩溃。`PalIndustrialController` 使用全原始类型（`string` / `number` / `boolean`）的 `json-modref-v1` 协议：

### 5.1 共享变量注册表（Discovery & State）

| 变量名 | 类型 | 说明 |
| --- | --- | --- |
| `PIC_API_VERSION` | `string` | `"1.0.0"` |
| `PIC_MOD_VERSION` | `string` | `"1.0.0"` |
| `PIC_PROTOCOL` | `string` | `"json-modref-v1"` |
| `PIC_SESSION_TOKEN` | `string` | 当前世界会话令牌，每次 `LoadMapPreHook` 轮转 |
| `PIC_STATE` | `string` | `"transitioning"` / `"ready"` / `"paused"` |
| `PIC_RPC_SLOTS` | `number` | `16`（槽位索引 `0..15`） |
| `PIC_EVT_RING_SIZE` | `number` | `64`（事件槽位 `0..63`） |
| `PIC_CAPABILITIES` | `string` | `GetCapabilities()` 的 JSON 字符串 |
| `PIC_INVENTORY_SUMMARY` | `string` | 周期发布的只读库存摘要 JSON（严格上限 `32768` 字节，超限二分裁剪 `stock` 并置 `truncated = true`） |

### 5.2 16 槽位 RPC 协议（防撕裂写序）

- **请求槽位**：`PIC_RPC_REQ_0` .. `PIC_RPC_REQ_15`（JSON 字符串），`PIC_RPC_REQ_SEQ`（递增整数）。
- **响应槽位**：`PIC_RPC_RES_0` .. `PIC_RPC_RES_15`（JSON 字符串），`PIC_RPC_RES_SEQ`（递增整数）。
- **防撕裂规则**：
  - **客户端写入**：必须**先写** `PIC_RPC_REQ_<slot>`，**再递增** `PIC_RPC_REQ_SEQ`。
  - **服务端响应**：`pumpRpc` 在无请求时仅读 1 次 `PIC_RPC_REQ_SEQ` 快速跳过（空跑 10,000 次 `P95 = 0.002 ms`）；每 tick 最多处理 `MAX_RPC_PER_TICK = 8` 个非空槽位，清空请求槽位后执行方法，并**先写** `PIC_RPC_RES_<slot>`，**再递增** `PIC_RPC_RES_SEQ`。
  - **请求幂等缓存**：服务端保留最近 `MAX_RPC_DEDUP_ENTRIES = 128` 个 `reqId` 的编码响应，防止客户端重发重复执行变更。

### 5.3 64 槽位事件环形缓冲区

- **变量**：`PIC_EVT_0` .. `PIC_EVT_63`（JSON 字符串），`PIC_EVT_SEQ`（单调递增序号，每次 `resetSession` 归零并更新 `PIC_SESSION_TOKEN`）。
- **防撕裂规则**：`events.flush` 先写 `PIC_EVT_<((seq - 1) % ringSize)>`，再写 `PIC_EVT_RING_SIZE` 与 `PIC_EVT_SEQ`。
- **消费者游标**：外部 MOD 维护本地 `cursorSeq`；若检测到 `latestSeq < cursorSeq` 或 `PIC_SESSION_TOKEN` 变更，需重置 `cursorSeq = 0` 并同步刷新 `sessionToken`。

## v1.0.1 候选：异步结果与调拨核对

- 对返回 queued/mutationId 的非游戏线程写入，可以用 GetDemandStatus({ mutationId = id }) 查询 queued 或 completed，后者的 response 为同一请求的最终结果。结果与队列均有上限，切世界失效；请结合 sessionToken 使用。排队入参会复制，后续改写原表不会修改已排队请求。
- RequestTransfer 的 idempotencyKey 按声明的 sourceMod 区分。同一来源和键、同一调拨参数会返回已存的请求号、状态和累计移动量；参数不同会报 idempotency_conflict。GetDemandStatus({ transferRequestId = id, sourceMod = source }) 用于查看进度。ModRef 的声明来源用于合作式分流，不是可信身份验证，不能在不信任同进程 MOD 时当安全边界。
- 接受调拨前总控写入请求记录，已发但未核实的请求保持 unconfirmed，不会被同一个键重发。明确已交付的一部分在安全校验后续运余量；部分数量写入需求时只关联请求明确指定的 demandId。persistence_failed 时不要换键盲重试，先重新进入世界并核对账本。
- rc.2 的全局 `GetInventory` 返回可选的 `guildShared`。已知且有本机玩家的原版权限时，单物品查询返回 `quantity`，全量查询返回其独立的 `stock`；拒绝、不完整或与普通箱重合时只给状态。该字段不计入据点可用量，不改变原版权限或允许调拨的范围。
- 以上是本地候选协议行为，尚未以发布版本在游戏内验收。
