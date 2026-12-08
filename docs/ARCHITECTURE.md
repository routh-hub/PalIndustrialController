# PalIndustrialController v1.0.0 系统架构文档（ARCHITECTURE）

**PalIndustrialController v1.0.0** 采用 **18 个高内聚纯 Lua 5.4 模块**、**100% 单线程 GameThread 运行时**与 **零协程主线程步进**架构，在完全保持 `v0.8.0` 单人体验与 TSV 兼容性的前提下，升级为支持多来源需求竞争、7 桶库存预留、跨据点并发订单账本 v3、外部 `ModRef` JSON-RPC 服务化与 Neutral Dark Slate UI 设计系统的可扩展工业引擎。

---

## 1. 18 模块总体架构图

```mermaid
flowchart TD
    UE4SS["UE4SS GameThread (TickWorldHUDs + LoadMapPreHook)"] --> MAIN["main.lua (协调器 ~4,272行)"]
    EXT["外部 MOD (PalWorld / PalEconomy / PalWar / PalEmpire)"] <-->|"ModRef 原始类型 JSON-RPC / _G.PalIndustrialService"| SVC["industrial_service.lua (17 API + 客户端辅助)"]

    subgraph CoreEngine["核心工业引擎与账本 (v1.0.0 新增 7 模块)"]
        SVC --> JSON["industrial_json.lua (RFC 8259 编解码/清洗)"]
        SVC --> EVT["industrial_events.lua (23 主题总线 + 64 槽环形)"]
        SVC --> DEM["industrial_demand.lua (多来源需求竞争/合并)"]
        SVC --> RES["industrial_reservation.lua (7 桶核算/抢占/调和)"]
        MAIN --> SVC
        MAIN --> RT["industrial_runtime.lua (TimerQueue/Input/Base4态/SimHook)"]
        MAIN --> DIAG["industrial_diagnostics.lua (追溯/核验弹窗/引擎检视器)"]
    end

    subgraph PlanningAndGame["规划、派工、持久化与游戏桥接"]
        MAIN --> PLAN["industrial_planner.lua (递归规划/合批/仿真)"]
        MAIN --> WF["industrial_workforce.lua (全公会活体扫描/分工)"]
        MAIN --> WFO["industrial_workforce_opt.lua (优先级派工/自愈/远征)"]
        MAIN --> GOAL["industrial_goal.lua (玩家目标 TSV + 防饥饿)"]
        MAIN --> JRN["industrial_journal.lua (Journal v3 并发/部分交付)"]
        MAIN --> CFG["industrial_config.lua (配置持久化)"]
        MAIN --> GAME["industrial_game.lua (UE4SS SDK 读写 + 分片预览)"]
    end

    subgraph Presentation["Neutral Dark Slate UI 与双语"]
        MAIN --> DASH["industrial_dashboard.lua (视图模型/EMA遥测/ETA)"]
        MAIN --> PANEL["industrial_panel.lua (DS令牌/池化UMG/DPI缩放)"]
        DASH --> I18N["industrial_i18n.lua (中/EN 词条)"]
        DIAG --> I18N
        PANEL --> I18N
    end
```

---

## 2. 18 模块职责清单

| # | 模块文件 | 行数 | 分类 | 核心职责 |
| --- | --- | ---: | --- | --- |
| 1 | `main.lua` | 4,272 | 核心协调 | 主事件循环、`TickWorldHUDs` / `LoadMapPreHook`、档案切换、订单闭环核销、服务桥接（约 `115 / 200` 顶层局部） |
| 2 | `industrial_service.lua` | 2,262 | **v1.0 新增** | 17 个服务 API、统一信封、16 槽位 `ModRef` JSON-RPC 桥、`createModRefClient`、32KB 库存摘要发布 |
| 3 | `industrial_events.lua` | 558 | **v1.0 新增** | 23 主题发布/订阅、`TERMINAL_TOPICS` 免去重保护、64 槽 `ModRef` 环形缓冲写入与 `pcall` 回调隔离 |
| 4 | `industrial_demand.lua` | 1,235 | **v1.0 新增** | `demands-<profile>.tsv` v1 持久化、3 来源竞争与优先级排序、同 `(camp, item)` 合并编译（零外部需求直通 `v0.8` 路径）、按交付分摊 |
| 5 | `industrial_reservation.lua` | 1,168 | **v1.0 新增** | `reservations-<profile>.tsv` v1 持久化、7 桶库存核算、部分预留、优先级抢占与原子回滚、TTL 到期、`reconcile` 守恒调和 |
| 6 | `industrial_runtime.lua` | 1,091 | **v1.0 新增** | `TimerQueue`、无分配 `InputState` 与切图宽限窗口、P1/P2 自愈状态、据点 4 态可用性分类、`abstractSimHook` 隔离注册表 |
| 7 | `industrial_diagnostics.lua` | 2,262 | **v1.0 新增** | 候选模糊搜索与状态判定、异常根因追溯、核验接管弹窗模型、`buildDemandInspector` 引擎检视器模型 |
| 8 | `industrial_json.lua` | 721 | **v1.0 新增** | 纯 Lua 5.4 RFC 8259 编解码（深度 `<=16`、字节 `<=64KB`、拒 `NaN`/`±Inf`/循环、剥离非原始类型，禁用 `load`） |
| 9 | `industrial_game.lua` | 3,178 | 游戏桥接 | UE4SS 原生对象安全读写（0 禁用崩溃接口）、11 阶段 `6ms`/帧切片预览、`NowInsideBaseCampID` 远程作用域切换、收运/撤单/派工 |
| 10 | `industrial_panel.lua` | 2,806 | UMG UI | Neutral Dark Slate 设计系统、稳态池化 UMG（0 `ClearChildren`）、`wrapText` 记忆化、DPI `SetRenderScale` 自适应 `[0.65, 1.0]` |
| 11 | `industrial_planner.lua` | 2,563 | 工业规划 | 多据点递归供需规划、合批、只读 `simulateGoal`、外部预留 `externalReserves` 扣除、外部占用绕行 |
| 12 | `industrial_workforce.lua` | 1,257 | 劳动力读取 | `scanLiveWorkers`（全公会活体扫描与 `1..10` 适性兼容）、`inferCampRoles` 据点分工、产能建议 |
| 13 | `industrial_workforce_opt.lua` | 1,287 | 派工优化 | 优先级派工、最后 1 只搬运帕鲁保护、应急发电重分配、农田/牧场阶段派工、自动远征匹配 |
| 14 | `industrial_journal.lua` | 811 | 账本引擎 | **Journal v3**（15 列持久化、`v1`/`v2` 无缝升级）、`canStartOrder` 跨据点并发判定、部分交付 `delivered`、所有权冲突检测 |
| 15 | `industrial_goal.lua` | 839 | 玩家目标 | `goals-<profile>.tsv` 持久化（5/7/8 列 + `p1`/`p-1`）、滞回区间、指数退避、多目标防饥饿仲裁 |
| 16 | `industrial_dashboard.lua` | 612 | 视图模型 | 单屏控制台渲染数据组装、EMA 实绩吞吐遥测、`formatEtaHint`、自愈事件环形摘要 |
| 17 | `industrial_i18n.lua` | 209 | 本地化 | 中/英双语词条表（含 v1.0 检视器与 4 态标签） |
| 18 | `industrial_config.lua` | 122 | 配置管理 | `config-<profile>.tsv` 读写（`remoteDispatch = true`、向后兼容旧键） |

---

## 3. 单线程 GameThread `TickWorldHUDs` 执行模型

为根治 UE4SS `2281fa31` 多线程 `lua_State` 并发访问导致的原生崩溃，运行时 **100% 运行在 GameThread**：

1. **主心跳入口**：优先注册 `/Script/Pal.PalHUDInGame:TickWorldHUDs`（仅当 `RegisterHook` 不可用时回退至传统键鼠绑定）。
2. **每帧（Tick）执行管线**：
   - `drainFrameTimers(nowClk)`：按 `sessionGen` 校龄排空定时回调。
   - **切图宽限期门控**（`inTransitionGrace`，切图后 `1.5s`）：宽限期内跳过档案引导、RPC 与事件刷新。
   - **档案引导与服务就绪**：发现 `world-guild` 后调用 `switchProfile`，将 `PIC_STATE` 转为 `"ready"` 并发送 `system.session_ready`。
   - **服务步进**：`service.pumpRpc(svc, modRef, nowSec)`（空闲仅 1 次整数读取，繁忙每 tick 最多处理 8 条 RPC）→ `service.pumpMutations(svc, 8)` → `events.flush(p3.eventBus, modRef, nowSec)`（每 tick 最多刷新 32 条事件）。
   - **输入与界面**：`F10` / `Esc` / `F4` / `Ctrl+F` / `Ctrl+G` / `Ctrl+Shift+R` 边缘检测、`panel.pollButtonPress` 控件池点击命中、11 阶段 `previewSlice` 步进、`200ms` 实时搜索轮询及自适应后台库存扫描。
3. **Fail-Closed 熔断**：若 `TickWorldHUDs` 连续 10 次触发 Lua 异常，自动置 `rt.hookDisabled = true`、清空定时器并关窗归还鼠标与游戏输入锁。

---

## 4. Journal v3 守恒与跨据点并发规则

`industrial_journal.lua` 从 `v1/v2`（按 `item` 或 `false` 键控的单单据模型）升级至 **`PalIndustrialJournal\t3`**（15 列按唯一 `orderId` 索引的多订单账本）：

- **15 列结构**：
  `orderId` · `kind(P/T)` · `item` · `first(station/srcCamp)` · `second(camp/dstCamp)` · `count` · `delivered` · `baseline` · `seen(0/1)` · `recipe` · `missingSince` · `storageKey` · `manual(0/1)` · `startedAt` · `demandIds(逗号分隔或-)`
- **跨据点并发 vs 同据点串行（`journal.canStartOrder`）**：
  - **允许跨据点并发**：不同据点可同时制造相同物品（如据点 A 与据点 B 同步生产 `Ingot`），每笔订单持有独立的 `(orderId, camp, station, baseline)`。
  - **工位互斥（`station_busy`）**：同一台生产工位同一时刻至多承载 1 笔活跃 `P` 订单。
  - **同据点同物串行（`camp_item_serialized` / `transfer_in_flight`）**：同一据点同一物品同时仅允许 1 笔在产订单或 1 笔指向该据点/物品的调拨单，从根本上确保 `baseline` 差额与 `holdsStock` 守恒可验证。
- **单调部分交付（`delivered`）**：
  - 在大批量订单（如 `×100`）分批产出并由搬运帕鲁或自动收运入箱期间，`observe()` 根据 `producedBound = count - outstanding` 与 `campDelta = stock - baseline` 计算 `observedDelivered`，单调递增更新 `record.delivered` 并调用 `demand.allocateDelivery` 实时推进需求进度条（`completedQty`）且发送 `demand.progress`。
  - 仅在 `station.idle`（或安全切换配方）且 `seen == true` 且 `campDelta >= count`（或工位消失前已 `seen` 且足额入箱）时完成全额核销。
- **向后兼容垫片**：`journal.wrapRecords` 通过元表 `__index` / `__newindex` 自动兼容旧代码中按 `deliveries[itemId]` 与 `deliveries[false]` 访问的调用方式。

---

## 5. 预留 7 桶库存核算模型

`industrial_reservation.getStockBreakdown` 将每项物品在指定作用域（单据点或全局 `*`）拆分为严谨的 **7 个会计桶**：

| 字段 | 含义 | 说明 |
| --- | --- | --- |
| `actual` | 实际在箱库存 | 来自快照 `camp.stock` 或全局 `snapshot.stock` |
| `safetyReserve` | 玩家安全保底 | 来自玩家活跃持续维持目标（`maintain` 模式目标值） |
| `reserved` | 有效战略预留 | 计入本据点预留 + 全局预留无法被其他据点自由库存吸纳的溢出份额（`globalSpill`） |
| `unconfirmedDelivery` | 未确认交付锁存 | 正在等待核销/人工核验的基线保护量 |
| `available` | **可自由调度/预留净余量** | `max(0, actual - safetyReserve - reserved - unconfirmedDelivery)`（单据点取 `min(localAvail, globalAvailable)`，防多据点双重计数） |
| `inTransit` | 在途队列量 | 原版设备排队未产出数量 |
| `stationBuffered` | 设备产出槽滞留量 | 已产出但尚未入箱的数量 |

- **生命周期与守护**：支持 `allowPartial`、`allowPreempt`（按优先级升序、创建时间降序削减低优预留；不足则全量回滚）、`ttlSec`（`30..3600s`，默认 `300s`）过期清理，以及每轮调度前调用 `reservation.reconcile` 在物理库存意外减少（如玩家手动拿走）时先按单据点、再按全局守恒裁剪并标出 `conflict` 与 `reservation.conflict` 事件。

---

## 6. 据点 4 态可用性与 `abstractSimHook`

`industrial_runtime.classifyBaseAvailability` 每轮对公会所有据点输出 4 个确定性可用性状态：

1. **`player_present`**：玩家当前身处该据点内（`currentCamp == campId`），所有容器与工位已完全加载。
2. **`loaded_remote`**：非当前据点，但引擎当前仍完整加载其容器或设备结构且无故障。
3. **`temporarily_blocked`**：据点已加载但当前无法安全调度，包含 3 种细粒度原因：`manual_review`（存在人工核验锁）、`storage_error`（存储拓扑异常）或 `power_outage`（所有设备等待供电且发电机电量 `< 5%`）。
4. **`unloaded_or_inaccessible`**：据点缺失、标记不可用，或非当前据点但 `chestCount == 0 && stationCount == 0` 且 `baseCache` 记录此前曾存在建筑（判定为 `streamed_out` 流式卸载）。调度器与 `RequestTransfer` 对该状态严格 fail-closed 拒单。

### `abstractSimHook` 隔离注册表

外部 MOD 可通过 `PalIndustrialService.registerAbstractSimHook(name, fn)` 注册只读顾问回调，用于评估 `unloaded_or_inaccessible` 据点的抽象产能：
- 仅在传入 `includeAbstract = true` 时按需调用；
- 回调返回结果经过严格白名单与深度清洗，仅保留 `advisoryStock`、`estimatedThroughput`、`canAbstractFulfill`、`note`（截断 256 字符）；
- 回调异常由 `pcall` 捕获隔离，绝对不可篡改真实库存快照或账本状态。

---

## 7. Neutral Dark Slate UI 设计系统

`industrial_panel.lua` 在 v1.0.0 重构了高对比度深石板（Neutral Dark Slate）设计系统与渐进式披露（Progressive Disclosure）交互：

- **色彩令牌（`DS`）**：
  - 中性深石板层次：`shellBg (15,19,26)` → `headerBg (20,25,34)` → `surface (24,30,41)` → `card (31,39,52)` / `cardAlt (27,34,46)` → `inputBg (18,23,32)`，配合 `hairline` 细分隔线。
  - **纯语义强调色（颜色即状态，零霓虹装饰）**：`accent`（青蓝 · 进行中/信息）、`good`（翠绿 · 达标/健康）、`warning`（琥珀 · 警告/预留）、`danger`（告警红 · 阻塞/核验）、`sourceExt`（紫罗兰 · 外部 MOD 来源标记）。
- **渐进式披露（Progressive Disclosure）**：
  - **纯单人模式**（`externalDemandCount == 0 && activeReservationCount == 0`）：顶栏 **0 额外按钮**，保持 `v0.8.0` 极简单屏体验。
  - **外部协同模式**：顶栏右侧自动浮现紫色胶囊按钮（`外部需求 X · 预留 Y`），点击弹出池化 **「工业引擎与据点状态检视器」**（`1080×640` 模态层，展示外部需求列表、战略预留与 4 态据点分布）。
- **池化渲染与 DPI 自适应**：
  - 稳态重绘 `0 ClearChildren`、`0 StaticConstructObject`、`0 StaticFindObject`；
  - `applyResponsiveScale` 自动读取视口尺寸与 DPI 缩放，并在低分辨率下按 `math.max(0.65, math.min(1.0, (vw-24)/1720, (vh-24)/940))` 平滑缩放。
