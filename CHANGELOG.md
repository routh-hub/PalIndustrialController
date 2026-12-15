# 变更日志

## [v1.0.4] 联机单次生产、跨据点调入与 Windows 专服共享仓储

- 访客到本公会据点按 F10。选择本地物品和数量可向服务器提交一次生产。选另一座已同步的公会据点可将一叠物资调入当前据点。两种请求都使用游戏原有接口。
- 发单前保存玩家和公会对应的请求账本。生产只接受工位、版本、玩家、配方和批量相符的回执。移动物资后两端数量可能恰好与其他玩家的操作相同，需核对后从右下角解除锁定。断线重连不重发。
- Windows 专服按在线公会维护普通箱共享链接，核实所有成员的权限。权限信息失效时停止使用该箱子。专服仍需玩家发起生产和调入，无人在线时不自动补货。详见[客户端说明](PalIndustrialController/README.md)、[专服说明](server/README.md)和[验证范围](docs/TEST_REPORT.md)。

**English**　Multiplayer beta adds explicit production and transfer requests from F10, separate pending records and shared storage for online guilds on Windows servers. Check both inventories before unlocking a transfer. Requests are never automatically resent. Unattended server orders remain unsupported.

## [v1.0.3] 适配《幻兽帕鲁》1.1

- F10 可搜索原版和部分 MOD 建筑。进入目标据点后，可选「一键自动建造」或「手动摆放」。需要调入材料时，手动按钮会显示「备料后摆放」。建造、缺料、设施切换与待核验信息集中在右下角「异常提醒」。核验解锁不会重发建造请求。
- 1.1 原版仓储链接不能保证跨据点扣料。开启资源互通后，房主点击上述任一建造按钮时，总控可先将缺料调入当前据点。取消摆放或摆放受阻后，已调入的材料留在目标箱中。原版 `B` 菜单不触发总控自动调拨，不支持远程代放。
- 「目标与设施」按行提供切换产物或作物的操作。请求发出后显示「等待确认」，以原版状态更新为准。生产排程避开已有原版生产预留的设备。多座远征所分别核对状态和可用任务。
- [客户端](PalIndustrialController/README.md)含 21 个 Lua 脚本，访客可浏览已同步信息和使用原版手动摆放。[Windows 专服包](server/README.md)含 6 个脚本，仅预览库存。两个包同名，不能混装。
- 387 项测试和 13 项迁移检查通过。单机隔离实测见[测试报告](docs/TEST_REPORT.md)。联机尚未实测。

**English**　v1.0.3 adds F10 building, facility switching and per-station expedition checks. The separate Windows server preview logs inventory only. Live multiplayer testing is pending.

## [v1.0.2-rc.4] Steam 创意工坊上一公开版

- 加强入箱和调拨核对。原版订单结束但成品去向未确认时，暂停补单并保留核验记录。
- [Steam 创意工坊](https://steamcommunity.com/sharedfiles/filedetails/?id=3852286095) · [隔离验收清单](docs/V1.0.2_ISOLATED_ACCEPTANCE.md)。Nexus 版本待核验。

## [v1.0.1]（2026-12-13）

- 生产入箱与调拨核对、重进恢复；修复手领后旧订单状态和适性显示。见[发布说明](docs/RELEASE_V1.0.1.md)。

## [v1.0.0]（2026-12-09）

- 新增跨 MOD 工业服务、外部需求与战略库存预留、跨据点同物并发和部分交付核验。控制台新增按需显示的工业引擎与据点检视器。
- 远征所状态和倒计时自动刷新。开启「远征自动」并继续运行后，已完成任务的奖励会尝试送入远征所所在据点的仓库。搬运前写入账本并核对两端库存，结果不明时暂停待核验。
- 远征派遣沿用原版目的地和队伍战力检查。自动领奖和状态回落通过 Lua 回归，隔离存档因队伍条件不足未跑完一趟远征。

## [1.0.0-rc.1 / Unreleased] 工业引擎服务化、多订单账本、UI 设计系统重构与压力验收（2026-12-08）

基于 `v0.8.0`（`35fb491`）完成工业引擎服务化、多来源需求与预留核算、Journal v3 跨据点并发、据点可用性建模、Neutral Dark Slate UI 设计系统重构及大规模压力验收：

- **18 模块纯 Lua 5.4 架构重构（11 原有 + 7 新增，`main.lua` 从 `5,323` 行精简至 `~4,272` 行）**：
  - 新增 [industrial_json.lua](PalIndustrialController/Scripts/industrial_json.lua)（纯 Lua 5.4 RFC 8259 编解码与深度清洗，限深 16、限字节 64KB、拒循环与 `NaN`/`±Inf`、禁用 `load`）、[industrial_events.lua](PalIndustrialController/Scripts/industrial_events.lua)（23 主题事件总线、`TERMINAL_TOPICS` 免去重与 64 槽 `ModRef` 环形缓冲）、[industrial_demand.lua](PalIndustrialController/Scripts/industrial_demand.lua)、[industrial_reservation.lua](PalIndustrialController/Scripts/industrial_reservation.lua)、[industrial_service.lua](PalIndustrialController/Scripts/industrial_service.lua)、[industrial_runtime.lua](PalIndustrialController/Scripts/industrial_runtime.lua) 与 [industrial_diagnostics.lua](PalIndustrialController/Scripts/industrial_diagnostics.lua)。
  - [main.lua](PalIndustrialController/Scripts/main.lua) 收敛至约 `115 / 200` 顶层局部，0 禁用 UE4SS API、0 Lua 协程，100% 单线程 GameThread `TickWorldHUDs` + `RegisterLoadMapPreHook` 驱动。
- **版本化工业服务 API 与 `ModRef` JSON-RPC 桥（[SERVICE_API.md](docs/SERVICE_API.md) / [EXTERNAL_MOD_GUIDE.md](docs/EXTERNAL_MOD_GUIDE.md)）**：
  - 实现全部 17 个服务方法（`GetVersion`、`GetCapabilities`、`SubmitDemand`、`UpdateDemand`、`CancelDemand`、`PauseDemand`、`ResumeDemand`、`GetDemandStatus`、`GetInventory`、`GetCapacity`、`EstimateProduction`、`RequestTransfer`、`ReserveResources`、`ReleaseReservation`、`CommitReservation`、`SubscribeEvents`、`UnsubscribeEvents`）与统一 `{ ok, apiVersion, data | error }` 信封。
  - 提供 `_G.PalIndustrialService`（含 `registerAbstractSimHook` / `unregisterAbstractSimHook`）与 16 槽位纯原始类型 `ModRef` JSON-RPC（`json-modref-v1`、`createModRefClient`、32KB 二分裁剪 `PIC_INVENTORY_SUMMARY`），支持非 GameThread 变更排队（`pumpMutations`）与切图会话令牌轮转。
- **多来源需求竞争、7 桶战略预留与 Journal v3 跨据点并发**：
  - [industrial_demand.lua](PalIndustrialController/Scripts/industrial_demand.lua) 支持 `player` 与外部 MOD（如 PalWorld / PalEconomy / PalWar / PalEmpire）同台竞争及同 `(camp, item)` 合并编译，零活跃外部需求时直通 `v0.8.0` 快速路径；外部需求持久化于 `demands-<profile>.tsv`（`PalIndustrialDemands\t1`，15 列）。
  - [industrial_reservation.lua](PalIndustrialController/Scripts/industrial_reservation.lua) 实现 `actual / safetyReserve / reserved / unconfirmedDelivery / available / inTransit / stationBuffered` 7 桶核算、`allowPartial` / `allowPreempt` 原子回滚、TTL（`30..3600s`）过期与 `reconcile` 守恒裁剪，持久化于 `reservations-<profile>.tsv`（`PalIndustrialReservations\t1`，14 列）。
  - [industrial_journal.lua](PalIndustrialController/Scripts/industrial_journal.lua) 升级至 **Journal v3**（`PalIndustrialJournal\t3`，15 列），无缝兼容读取 v1/v2 并提供 `recordsMt` 垫片；`canStartOrder` 允许跨据点同物并发生产并严格串行化同据点同物订单，支持 `delivered` 单调部分交付核销。
- **据点 4 态可用性、`abstractSimHook` 与 UI 设计系统重构**：
  - [industrial_runtime.lua](PalIndustrialController/Scripts/industrial_runtime.lua) 实现 `classifyBaseAvailability`（`player_present` / `loaded_remote` / `temporarily_blocked` / `unloaded_or_inaccessible` 含 `streamed_out` 检测）及隔离白名单清洗的 `abstractSimHook` 注册表。
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 与 [industrial_diagnostics.lua](PalIndustrialController/Scripts/industrial_diagnostics.lua) 落地 **Neutral Dark Slate** 设计系统、渐进式披露顶栏胶囊与池化 **「工业引擎与据点状态检视器」**（单人模式零多余按钮、稳态 0 重建、0 控件重叠、DPI `SetRenderScale` 自适应 `[0.65, 1.0]`）。
- **验证与性能基准（L1–L3 全通；L4 待实机终验）**：
  - **L2 静态**：`luac54 -p` **21/21 PASS**（18 脚本 + `tests/run.lua` + `tests/test_v1.lua` + `tests/bench.lua`），`git diff --check` 退出码 `0`。
  - **L3 自动化**：[tests/run.lua](tests/run.lua) **160/160 PASS** + [tests/test_v1.lua](tests/test_v1.lua) **16/16 PASS**（共 **176** 项自动化套件，含 P5.4 四模式兼容、20 轮连续 `LoadMapPreHook` 切图压力与 100 步随机故障注入）。
  - **P5.2 压力基准（[tests/bench.lua](tests/bench.lua)）**：空闲 `onHudTick` `P95=0.002 ms`（`833,333 ops/s`）；`500 demands × 50 bases` 全管线 `P95=0.812 ms`（`1,326 ops/s`）；`1,600 ModRef JSON-RPC` 突发 `5,614 RPC/s`；200 轮长跑 `0.565 ms/iter`。
  - **L4 实机**：**`⏳ 待执行 v1.0.0 隔离存档 L4 实机终验`**，详见 [测试报告](docs/TEST_REPORT.md)。

## v0.8.0（2026-12-07）

- **发布收尾**：拆分控制台、调度和输入的 Lua 状态。搜索缓存按候选物品与排序条件更新，现存数量实时读取。关闭远程执行时，ETA 随玩家当前据点更新。采集收运按当次快照重新确认缺料。
- **最终验证**：Lua 语法 12/12，自动回归 160/160，独立复审通过。最终构建在隔离启动时由 UE4SS 确认加载 v0.8.0。进世界后的最终构建实机测试未执行。历史核心实机验收见下文和 [测试报告](docs/TEST_REPORT.md)。

### 自治第二、三阶段（P1–P2）

- **自治第三阶段 P2.1–P2.4（合并提交 `736c694`，L1–L3 `157/157` + 独立审查 `APPROVE` 清零 3 项，L4 隔离实机通过）**：
  - **P2.1 实绩吞吐遥测与选台决胜**：[industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua) 新增 EMA 吞吐遥测（`newTelemetryState`、`recordOrderComplete`、`recordOrderStall`、`recordOrderDecline`、`getThroughput`、`stationThroughputScore`）；[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 接入 `stationPerfScore` 避开低分不稳工位（`< -20`）并在同档位优劣决胜；[main.lua](PalIndustrialController/Scripts/main.lua) 在切换档案与 `LoadMapPreHook` 时执行 `resetP2State`。
  - **P2.2 纯只读生产仿真与池化 ETA 提示**：[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 新增严格零突变 `simulateGoal`（深相等校验、节点/环路预算、多跳调拨、余量抵扣、置信度与在途预计）；[industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua) 新增 `formatEtaHint`（中英瓶颈与预计耗时），[main.lua](PalIndustrialController/Scripts/main.lua) 与 [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 仅对当前可见页 `<= 7` 行仿真并保持稳态 0 重建、0 控件重叠。
  - **P2.3 第三方 MOD 配方/设备/帕鲁容错**：[industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 在 `snapshot` 与 `createPreviewStepper` 加固外部配方校验、单次 `BP_FindRow` 异常重试、异常设备/发电机隔离（`skippedStations`）、未知工种 `99` 兜底、名称控制字符剥离与有界标签缓存；[industrial_workforce.lua](PalIndustrialController/Scripts/industrial_workforce.lua) 新增 `suitabilityName` 安全兜底并加固 `scanLiveWorkers`（`1..10` 适性等级、`0..13` 工种范围、速率/SAN/饱食钳制及 `OffWorkSuitabilityList` 过滤）。
  - **P2.4 共享工位与订单所有权冲突避让**：[industrial_journal.lua](PalIndustrialController/Scripts/industrial_journal.lua) 新增 `newOwnershipState` 与 `observeStationOwnership`（识别 `recipe_changed` / `count_jumped` 180s 冷却与 `external_takeover` 60s 冷却，到期过期并清理已移除工位）；[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 与 [industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua) 遇 `externalOccupied` 绕行备选空闲设备、透出 `external_conflict` 诊断、`collectMissingMaterials` 保留原料需求且 `skipRpc = true`；[main.lua](PalIndustrialController/Scripts/main.lua) 触发 `manual = true` + `reasonCode = "external_conflict"` fail-closed 锁存，0 次调用 `cancelOrder` / `unassignWorker`，并在界面呈现「避让 / Yield」提示与 `palPlanNote`。
- **自治第二阶段 P1.1–P1.4 + 4 项实机卡顿平滑优化（检查点 `6382b9c` → 合并提交 `736c694`，L1–L3 `147/147` + 独立审查 `APPROVE` 清零 12 项）**：
  - **P1.1 持续维持目标与防超产**：[industrial_goal.lua](PalIndustrialController/Scripts/industrial_goal.lua)、[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua)、[industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua)、[industrial_i18n.lua](PalIndustrialController/Scripts/industrial_i18n.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 新增 `isSustained`、`goalToggleMode`、`[维持]`/`[Keep]` 徽标与 `batch <-> maintain` 切换（5/8 列 TSV 向后兼容），并引入 `planner.clampBatches`（针对 `recipe.count > 1`）与在途覆盖队列诊断防超产。
  - **P1.2 据点角色分工与选址协同**：[industrial_workforce.lua](PalIndustrialController/Scripts/industrial_workforce.lua) 新增 `inferCampRoles`（支持仅设施/设施+适性战力、确定性决胜、排除禁用设施及 `cfg.campRoles` 覆写），[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 优先冶炼/制造角色匹配据点。
  - **P1.3 发电基建自愈与停滞自修复**：[industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 接入 `UPalMapObjectGenerateEnergyModel` 读取至 `snapshot.generators`；[industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua) 新增 Step 2-power 应急发电（`suit = 4`）派工（15s 驻留、`reallocated_to_power`、保护 `disabled[4]` 与 `isFixed` 及 `power_restored` 释放）；[industrial_journal.lua](PalIndustrialController/Scripts/industrial_journal.lua) 完善设备消失实收核销/未足额维持 `manual = true`；[main.lua](PalIndustrialController/Scripts/main.lua) 落地 90s 停滞解派 + 180s 排除（`stallExcludedPals`）+ 最多 2 次升级、满箱探测恢复及 [industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua) 30 条自愈事件环形摘要。
  - **P1.4 产能建设建议**：[industrial_workforce.lua](PalIndustrialController/Scripts/industrial_workforce.lua) 新增 `buildCapacityRecommendations`（牧场掉落、缺发电机/发电帕鲁、禁用工种警告及满箱搬运提示，限 2 行中英输出）。
  - **4 项实机卡顿平滑优化**：[industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 延长 `recipeEligibilityTtlSec`（`60s -> 600s`）；[main.lua](PalIndustrialController/Scripts/main.lua) 新增采集收运 `32s / >= 100` 单位节流（配合 `computeCampChestSig`）、远征失败指数退避（`expBackoffUntil`）及 `BLOCKED_IDLE_CODES` 空闲自适应退避（`20s` 关窗 / `15s` 开窗）。
- **合并 L1–L4 验证结果与边界说明（2026-12-07 11:05–11:30，UTC+8）**：
  - **L1–L3**：11/11 `.lua` 与本地 `736c694` 一致（`DEPLOY_SHA256_DIFF=0`）；`luac54 -p` **12/12**、`git diff --check` 退出码 0；`tests/run.lua` **157/157**；P1 与 P2 独立审查均 **`APPROVE`**。
  - **L4 隔离实机验收（`Palworld-Win64-Shipping.exe` PID `29976`，`-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance"`）**：正式存档目录 `26` 个 `Level.sav` SHA-256 `CHANGED=0`；`.local/l4-p1p2-acceptance-UE4SS.log`（`1,069,320` 字节，`297` 条 `PalIndustrialController` 行）**`0` 条 Lua/运行期/守恒错误**，退出时 `orders-*.tsv` 清空。实机直接验证：1）P1.1 18 条目标 / 3 页 `goals-*.tsv` 5 列 `[维持]` 与 8 列 `[批次]` 往返（0 重叠/0 报错）；2）P2.3 第三方 MOD（`PalSchema` / `WorldTreeDragonSuperEvolution` / `IntegratedStorage`）及 Lv.10 帕鲁（`焰煌`/`缀夜星`/`贝菈露洁`/`融焰娘`）生产与释放 `Bio_Coolant`/`StainlessSteel`/`WorldTreeOre`/`WorldTreeIngot`/`PalSphere_Ancient_2`；3）P2.1/P2.2 野外远程 `StainlessSteel ×100`（`1007/1007`）、多波次 `Bio_Coolant`（跨据点调拨 `IceOrgan` 与 `PalFluid ×26`）及两轮 `MachineParts2 ×100`（`5934/5934`）；4）P2.4 `external_takeover`（`11:06:58`）与 `recipe_changed`（`11:14:59` `Bio_Coolant -> PalSphere_Ancient_2`）fail-closed 避让、`0` 次 `cancelOrder` / `unassignWorker` 及 `11:16:11` 核对解锁；5）25 分钟 `50` 次刷新 `avgTotal=55ms`、`maxStnScan=33ms`、`woodCollects=26`（降约 `86%`）、`20s` 自适应空闲轮询与远征指数退避及新目标重置。
  - **未自然触发子项说明**：断电应急 `suit=4` 发电调度（`energyRatio < 0.25`）与 `90s` 停滞自愈升级在本次 25 分钟正常供电运行中未自然触发，维持 **L1–L3 已验证（`157/157`）**。

### 自治第一阶段（P0）

- **需用工位残留手动产出自动清障、`delivery_stall` 诊断修复与 P0 终版 L4 验收（2026-12-06）**：
  - [main.lua](PalIndustrialController/Scripts/main.lua)：新增 `neededStationsForActiveGoals`（尊重 `disabledStations`、基于上一轮 `goalDiagnostics` 过滤活跃未达标目标、检测同物品产出并执行最多 4 跳的缺料门控前置 BFS）、`syncStationCollectBlocked`（同时同步接入 `advancePreview`）、按 `failCode` 过滤的 `stationCollectBlocked` 锁存（避免对 `queue` / `access` / `holdsStock` 暂态误触发 120 秒屏蔽）、`candidateStatus` 阻塞产出检测，以及 `buildTraceForCode` 针对 `delivery_stall` 的明细透出；使活跃目标必需工位上残留的 `canTransportOut == false` 手动产出可安全自动清障入箱。
  - [industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua)：在 `orderStatus`、`planItem`、`M.next` 与 `M.nextForGoals` 间共享 `stationDeliveryStall` 与 `findOutputStallForItem`，避免满箱或未收运的手动产出被健康的 `"delivery"` / `"queue"` 状态掩盖。
  - **终版 P0 L1–L4 验证**：L2 `luac54 -p` **12/12**、`git diff --check` 退出码 0，独立只读 `team-reviewer` 在 2 P1 + 2 P2 + 3 P3 修复后复审给出 **`APPROVE`**；L3 `lua54 tests/run.lua` **136/136** 通过；L4 隔离实机（`-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance" -windowed`，PID `32584`，0 Lua 错误、0 守恒异常）实测 `19:55:32.928` 自动将活跃目标 `PalUpgradeStone2` 所需粉碎机 `3dda672e...` 残留手动产出 `Pal_crystal_S ×185`（`canTransportOut == false`）收运入同据点箱子（`dcfb759b...`），`19:55:32.943`（15 ms 后）在野外（`playerCamp=nil`）远程确认 `PalUpgradeStone1_2 ×10` 并派工 `佩克龙`（浇水 Lv.3），`19:56:05.091` 自动收运 `PalUpgradeStone2 ×10` 入箱、核销交付（`38 -> 48`，`completed=1`）并释放 `佩克龙`（`station_idle`）；农田全周期、牧场在岗掉落、三据点零原矿全链与 `RegisterLoadMapPreHook` 切图重载恢复仍待边缘 L4 补验。
- **远程据点材料作用域修复（Bug #2）与诊断日志加固（2026-12-06）**：
  - 根因定位：实机日志证明原版 `UPalUIConvertItemModel`（`CalcMaxProductableNum()` / `CanStartProduction()`）通过本地玩家 `UPalInsideBaseCampCheckComponent::NowInsideBaseCampID`（`Pal.hpp:12650, 25124-25137`）读取据点库存而非 `factory:GetBaseCampIdBelongTo()`，导致在野外（`playerCamp == nil`）触发 `原版判定缺少材料` 或在 `playerCamp ~= station.camp` 时按玩家所在据点库存错误钳制批量。
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 在 GameThread 同步远程 `M.startOrder` 期间临时将 `NowInsideBaseCampID` 切换至 `factory:GetBaseCampIdBelongTo()`，附带 `NowInsideBaseCampID` + `GetInsideBaseCampID()` 双重回读校验、骑乘玩家回退（`GetDefaultPlayerCharacter`，`Pal.hpp:13114` / `UPalUtility::GetPlayerCharacter`，`Pal.hpp:38067`）、有效 Pawn/组件切换失败 fail-closed 保护，以及所有返回与异常路径无条件 `pcall` 还原（含 `{0,0,0,0}` 野外态）且不触发进出据点委托；[main.lua](PalIndustrialController/Scripts/main.lua) 与 [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 增加防刷屏 `Plan idle` 与本地/远程 `declined before request` 诊断日志。
- **P0.1 / P0.3 成品自动入箱、选址加权与严格守恒收运**：
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 在 `startOrder` 维持 `persist -> transport -> submit` 顺序并用 `pcall` 保护 `UpdateProductSetting_TransportToStorage(true)`、记录 `station.canTransportOut`；`rankedContainers` 按「同物未满堆叠 > 无过滤空箱 > 有过滤空箱」排序并守卫容器有效性；新增严格守恒型 `collectStationOutput`（核验 `journal.holdsStock` 防同据点基线污染，区分 RPC 前暂态错误与 RPC 后守恒异常）。
  - [main.lua](PalIndustrialController/Scripts/main.lua) `collectReadyOutputs` 自动收运已完工设备与采集点产出并在同轮 `reconcileDeliveries` 核销；0/0 退避 120 秒交还原版搬运；尊重 `canTransportOut == false` 与 `disabledStations`；守恒异常 fail-closed 锁定 `collect_unconfirmed` 且不被二次核销覆盖。[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 选址新增 `campSuitabilityPower` 加权与少调拨次数/少缺料优先。
- **P0.2 原材料统一获取（采集/多产物/农田/牧场/远征）**：
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 扩展 `readGatherers` 读取 `ProductItemModel` 产槽与 `PalMapObjectMultiProductModel`，新增 `readFarms`（`PalMapObjectFarmBlockV2Model` + `GetFarmCropDataTableAccess` 作物表映射，并守卫 `FarmBlockV2_Potato` 防误判生火）与 `readRanches`（`PalMapObjectMonsterFarmModel` + 仅在 `IsAssigned()` 为真时读取 `SpawnItemInfoPerAction.StaticItemId`）并同步 `createPreviewStepper`。
  - [industrial_workforce.lua](PalIndustrialController/Scripts/industrial_workforce.lua) 新增 `ranchDrops` / `ranchDropsFor` / `ranchSupplyItems` / `campSuitabilityPower`；[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 将生长中农田（`cropState == 3`）、牧场与已启用自动远征纳入健康 `phase = "materials"` 原料来源（未选作物 `cropState == 1` 保持阻塞），`runExpeditionCycle` 将生长中农田与牧场计入本地 `gatherableSet`。
- **P0.4 多层/跨范围前置合批与下游共享库存软预留**：
  - [industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 将 `sharedDemand` 扩展至多层单瓶颈依赖链（含 `ancestorMaterials` 保护），默认支持全局 `*` 与据点目标跨范围合批、`crossScopeBatch = true`（远程开启时）支持不同据点目标共用同设备同配方前置批次；[industrial_goal.lua](PalIndustrialController/Scripts/industrial_goal.lua) `recordArbitration` 支持 4 参 `sharedGoalIds` 清零同批所有目标跳过计数；`nextForGoals` 新增单轮次分层 `softReserve`（保护推进或等待可达在途前置的高优先级/防饥饿目标已备齐直属原料，硬阻塞/暂停/完工目标不占预留，防饥饿阈值仍可优先轮转）。
- **P0.5 全局优先级派工、搬运帕鲁保护与瓶颈重分配**：
  - [industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 接入 `stationPriorities` / `materialPriorities` 优先级派工排序；存在待搬成品（`outputCount > 0`）时保护据点最后 1 只真正空闲的搬运帕鲁（排除发电/冷却/牧场关键基建与牧场在岗帕鲁）；支持农田阶段派工与 `farm_growing` / `suit_changed` 自动释放、牧场空位匹配掉落派工与 `material_satisfied` 释放；支持过驻留期（`dwellSeconds`）的 MOD 托管采集/农田帕鲁向紧急生产瓶颈安全释放（`reallocated_to_bottleneck`，与 `pickBestPal` 资格一致，绝不触碰玩家固定岗位或破坏搬运保护）。
- **取消目标同步撤单与全公会跨据点远程调度默认开启**：
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 新增 `game.cancelOrder`（调用已核验 `UPalMapObjectConvertItemModel::Cancel_ServerInternal(const int32 RequestPlayerId)`，`Pal.hpp:26894`），带房主权限、存活 `registeredCamp`、非销毁、据点归属与 `expectedRecipeId` 校验；[main.lua](PalIndustrialController/Scripts/main.lua) `goalRemove` 接入 `cancelOrphanedOrdersForRemovedGoal`，取消目标时撤销不再被其他活跃目标共用的直属与上游 MOD 订单（不触碰共用订单、`manual == true` 订单与已完工 `completed` 批次删除，保留 `not rec.seen` 未确认账本并在 `saveJournal()` 失败时 fail-closed），释放 MOD 托管制造及独占采集帕鲁并更新快照/账本。
  - [industrial_config.lua](PalIndustrialController/Scripts/industrial_config.lua) 将单机/房主权威端 `remoteDispatch` 默认设为 `true`（无缝升级含 `experimentalRemoteDispatch\t0` 的 `v0.7.0` 配置，同时尊重显式 `remoteDispatch\t0`；`experimentalAutoExpedition` 保持默认 `false`）；身处空据点（无材料/无工作台）或据点外（`currentCamp == nil`）选择全局 `*` 目标即可发起跨据点调拨与远程生产，未加载远程设备继续由 `CanStartProduction() == 2` 安全拦截并在到达时重试。
- **自治第一阶段验证状态（2026-12-06，含 P0.1–P0.5、取消同步撤单、默认远程调度及远程据点材料作用域修复）**：
  - **L1**：修改已落盘于 [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua)、[main.lua](PalIndustrialController/Scripts/main.lua)、[tests/run.lua](tests/run.lua)（连同前序 P0.1–P0.5 与 `cancelOrder` / `remoteDispatch` 改动）；全部 11 个 Lua 脚本已部署至 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts`（`DEPLOY_LUA=11`，`DEPLOY_SHA256_DIFF=0`；`v0.7.0` 备份保留于 `%LOCALAPPDATA%\Temp\PalIndustrial-P0L4-Backup-20261206`，正式存档 `7929F8BA...` 未触碰）。
  - **L2**：`.local\lua54\native\luac54.exe -p` **12/12**（0 错误）、`git diff --check` 退出码 0、0 禁用崩溃接口、0 Lua 协程，全部新增 SDK 符号已在 `CXXHeaderDump/Pal.hpp` 与 `Pal_enums.hpp` 核验；独立只读 `team-reviewer` 对本轮远程作用域修复（含 P2/P3 加固复验）及前序 P0.1–P0.5 / 撤单与远程调度均给出 **`APPROVE`**（0 P0 / 0 P1）。
  - **L3**：`.local\lua54\native\lua54.exe tests/run.lua` **135/135** 全部通过（新增远程 `NowInsideBaseCampID` 作用域切换、骑乘回退、异常恢复与 fail-closed 专项回归）。
  - **L4（隔离实机 `-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance" -windowed`，PID `4204` & `33560`，0 Lua 错误）**：已实机通过**野外（`playerCamp=nil`）远程生产与端到端闭环**（`19:21:00` `Thermal_Core ×10` `76 -> 86` `completed=1`、`19:21:36` `MachineParts2 ×10` `5724 -> 5734` `completed=1`，均在 `productionCamp=7ef24955...` `station=0e456102...` 完成自动派工 `融焰娘`/`兔绣袖`、成品自动入箱、交付核销与 `station_idle` 释放）、**成品自动入箱 `collectStationOutput`**（`Thermal_Core ×10`、`MachineParts2 ×10`/`9`/`1`、`StainlessSteel ×1` 与伐木场 `Wood ×8485` 连续收获，尊重 `canTransportOut == false` 安全保留粉碎机 `PalUpgradeStone2`）、**取消目标同步撤单 `Cancel_ServerInternal`**（`18:30:06` `Pal auto-dispatch released 融焰娘 (goal_cancelled)` + `Cancelled native station order on goal removal: station=abea045e... recipe=AIcore (cancelled)`）及**每目标 `p1` 优先级调度**；农田全周期与牧场在岗掉落派工、三据点零原矿到成品全链及 `RegisterLoadMapPreHook` 切图重载恢复尚未在本轮专门实测（待全矩阵 L4 补充）。
- 实验性远程派单要求明确的房主权限，并从原版注册表复核生产设备、父模型和所属据点。进入生产或调拨目标据点后，先前的远程拒绝退避不会阻止下一轮本地尝试。
- 原生生产或调拨请求在写入意图后抛错时，保留人工核验标记并暂停执行。订单队列确认、生产据点入库和调拨双端确认仍由各自的原版状态提供证据。远程派单和自动远征继续默认关闭。
- 已确认生产队列清空且对应成品连续 90 秒滞留设备时，单屏控制台标出实际生产据点和搬运检查办法。库存完成核验或搬运继续推进后，移除对应告警。
- 统一目标调度保留原有紧迫度排序。目标累计四次可执行却未被选中的机会后，在下一次具备执行条件时优先安排。设备和原料暂时繁忙时保留等待次数，暂停或移除单个目标后清除其等待次数。
- 同一交付范围内的不同目标可共用同一设备、同一配方生产的直接前置材料。系统汇总需求并只扣减一次可用的共用库存，再按配方取整和保底库存限制批量。成品入箱核验后才进入下游生产。
- 可在单屏控制台的目标行切换普通、高或低优先级。设置按目标据点和物品保存。连续被跳过的可执行目标仍受防饥饿轮转保护。
- 重新核对十项竞品的作者说明和技术资料，记录已有公开能力和本项目差距。详见[竞品能力矩阵](docs/COMPETITIVE_MATRIX.md)。

## v0.7.0（2026-12-04）

- **100% 单线程 GameThread 运行时（根治 UE4SS 连按崩溃）**：
  - 在实机《幻兽帕鲁》中彻底移除跨线程 `RegisterKeyBind` / `LoopAsync` / `ExecuteWithDelay` / `ExecuteInGameThread` 调度，统一替换为单一 `RegisterHook("/Script/Pal.PalHUDInGame:TickWorldHUDs", ...)` GameThread 心跳 + `RegisterLoadMapPreHook`（保留 `TickWorldHUDs` 不可用时的自动传统回退）。彻底消除 UE4SS `2281fa31` 在快速连按 `F10` 时发生的多线程 `lua_State` 损坏崩溃。
- **零协程主线程分片预览（`game.createPreviewStepper`）与输入保护**：
  - 全面删除与 UE4SS UObject 元方法不兼容的 Lua 协程；改为 11 阶段主线程步进器（每帧 `6 ms` 预算）配合轻量 `showLoading` 占位窗后台推进预览；
  - 新增 `F10` `150 ms` 防抖（`Esc` 或关闭面板时立即清除）、`SetInputMode_GameAndUIEx`、使用缓存控件的 `UButton:IsPressed()` 边缘检测、`200 ms` GameThread 实时搜索轮询（免去 `Space` 键劫持）以及 `frameTimers` 队列（含 `120 ms` / `200 ms` `Esc` 防 CommonUI 误暂停吞键保护）。
- **热路径与 UMG 控件池优化**：
  - 修复 `hasInFlightDelivery()` 排除 `kind == "T"` 人工核验调拨，消除暂停或关窗期间多余的 8s 同步扫描；
  - 在 [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua)、[industrial_workforce.lua](PalIndustrialController/Scripts/industrial_workforce.lua) 与 [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 全面引入零闭包 `pcall` 辅助函数；
  - 缓存 `findGoalCandidates` 并建立 O(1) `stationsByOutput` / `gatherersByOutput` 索引；稳态 UMG 控件池跳过未变化布局与折叠控件并记忆化 `wrapText`；
  - `upsertGoalAndStart` 前置无条件权威 `refresh()` 与 `campId` 校验；`hookDisabled` 时 fail-closed 自动释放输入锁并执行 `5 s` `IsInputKeyDown` 重试退避。
- **11 模块单屏目标控制台与实机 UX 全量落地**：
  - 永久删除 6 个旧 7 页管理模块（净减 3,050+ 行），收敛为 11 个纯核心 Lua 脚本 + 纯单屏控制台 + 2 个就地池化弹窗，并保持旧 `config-*.tsv` 向后兼容读取；
  - 落地「再生产 N 个」增量批次目标（8 列 `completed` 持久化与完工自动释放预留）、中文化帕鲁/设施/远征名、据点地图坐标 `(X, Y)`、实时远征帕鲁状态与 `FDateTime` 倒计时、红（`error`）/ 琥珀（`warn`）分级告警、一键核验接管弹窗、裸 `F10`、6 级 UTF-8 容错模糊搜索及 `中 / EN` 语言切换（实验性远程派单与自动远征保持默认关闭）。
- **L1–L4 全量验证闭环**：
  - **L1**：11 个纯核心 Lua 脚本 落盘并同步部署（`DEPLOY_SHA256_DIFF=0`，0 `coroutine`）。
  - **L2**：`luac54 -p` **12/12**（0 错误、0 禁用原生崩溃接口 `ForEachRow` / `TargetContainer.SlotArray` / `WorkerDirector.CharacterContainer`）；独立 `team-reviewer` 多轮审查全部以 **`APPROVE`** 闭环。
  - **L3**：`lua54 tests/run.lua` **99/99 通过**（0 失败），含完整 GameThread hook 模式集成测试套件，实证 `RegisterKeyBind` / `LoopAsync` / `ExecuteWithDelay` / `ExecuteInGameThread` 均 **0 次调用**。
  - **L4（2026-12-04 发布候选隔离实机 PID `3040`，`-UserDir="%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance"`）**：`UE4SS.log` 确认 `Input/timer driver: GameThread TickWorldHUDs hook (single-threaded)` 与 `TickWorldHUDs active (keysArmed=true)`；首次冷开窗 `Panel opened elapsed=1.0 ms`（`Inventory preview elapsed=229.0 ms cpu=85.0 ms slices=14 slowest=8.0 ms`，冷绘制 `Draw timings=25.0 ms`）；`22:10:05–22:10:19` 连续 20+ 次快速连按 `F10` 开关（`Panel opened elapsed=11–24 ms`，周期 `22 ms`；`Inventory preview cpu=10–12 ms slices=2 slowest=6.0 ms`）全程 **0 崩溃、0 Lua 报错**；`22:11:44–22:12:56` 实机完成一键核对解锁、受理 `AIcore ×76` 生产并自动指派 `融焰娘`（手工作业 Lv.10），活跃期 `Refresh timings total=50–59 ms`（`snap=12–34 ms`，较旧版 `211–329 ms` 大幅下降）。维护者已确认游戏内流畅度并批准 `v0.7.0` 正式开源发布。

## v0.7.0-rc.1（2026-11-29）

- **目标控制台**：两张状态卡片、候选翻页、库存与可造数量、一键设定并执行，以及异常追溯和重试。
- **开窗与刷新**：移除可触发 UE4SS 布尔返回值封装崩溃的两个 HUD 后置钩子。保留原生输入恢复。配方缓存、远征详情懒加载和手动刷新防抖减少连点扫描。
- **远征**：启动失败时回滚预选。自动派遣仍默认关闭，完成后到原版远征所领取奖励。
- **目标存档**：已有据点目标文件时，重载不再把旧版兼容镜像导入成额外的全局目标。
- **依赖**：移除语音脚本、热键和语音运行环境依赖。
- **验收**：Lua 静态检查 18/18，自动回归 56/56。隔离存档和维护者实机结果见 [测试报告](docs/TEST_REPORT.md)。原版手动领奖是公开包的发布前调整。

## v0.6.0-rc.3（2026-11-29）

- **本地离线神经网络中文语音引擎（SenseVoice-Small int8 + `sherpa-onnx` v2.0.3）与同音纠偏**：
  - `voice_daemon.ps1` 升级为双引擎架构：优先使用本地离线神经网络中文 ASR（Alibaba FunASR `SenseVoice-Small int8` + `sherpa-onnx-offline.exe`，实测 5.6 秒中文音频 142ms 完成转写，RTF 0.025，开启 `--sense-voice-use-itn=true` 自动规范数字，采用相对路径 + `WorkingDirectory` 兼容中文目录，并发异步排空 `stdout`/`stderr` 杜绝管道死锁）；内置纯 C# `winmm.dll` 16kHz 麦克风录音器（非托管 `Marshal.AllocHGlobal` `WAVEHDR` 零 GC 移动风险、单次 prepare 复用缓冲、自适应噪声底噪 VAD、250ms 预录防吞首字与总时长熔断）；未安装 `asr\` 时平滑回退 Windows `System.Speech`。
  - `industrial_voice.lua` 新增上下文安全的帕鲁中文同音短语纠偏（如 `六棱晶定` / `帕路金属定` / `素刚` / `启东` / `暂定`，同时保持 `钉子` / `木炭` / `碳纤维` / `冷冻器官` 零误撞）并拆分精确优先两轮匹配。
- **帕鲁远征所全链路调配与领奖闭环**：
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 升级 `readExpeditions` 联表读取 `UPalUIMapObjectCharacterTeamMissionModel`（获取已解锁远征任务列表及 `RewardStaticItemIds` 掉落表与剩余时间）、新增 `collectExpeditionRewards`（校验实际 `StackCount` 差值并支持跨多箱溢出入库，清空后触发原版状态 `3 -> 1`）与双路径 `startExpedition`（优先 `uiModel:RequestSelectMission` + `RequestSelectAuto` + `CanStartMission` + `RequestStartMission`，无 `uiModel` 时回退 `_ServerInternal` 且验证 `State == 2`）。
  - [industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua) 新增确定性 `selectExpeditionMission`：按缺料数量与是否缺本地采集点（非本地原料 2x 权重）自动匹配最佳已解锁远征任务。
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua)、[industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua)、[industrial_i18n.lua](PalIndustrialController/Scripts/industrial_i18n.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 在目标控制台右侧新增独立开关 **「远征自动：开/关」**（`toggleAutoExpedition`，不再受 `palAutoDispatch` 关停阻塞）与一键 **「▶ 立即派远征 / 🎁 领远征奖励」**（`runExpeditionNow`）。
- **验证状态（L1–L3 全通 + 语音守护双轮压力烟测通过，游戏内实机待验收）**：
  - L1：21 个 MOD 文件（`DEPLOY_SHA256_DIFF=0`）+ 5 个本地 SenseVoice 运行文件已部署至游戏 MOD 目录。
  - L2：19/19 Lua + 2/2 PS1 0 语法错误；独立只读 `team-reviewer` 首轮拦截 **3 P0 + 3 P1 + 4 P2**（非托管 `WAVEHDR` 钉住、prepare-once 生命周期、异步 stdout/stderr 排空、跨箱领奖校验、远征调度解耦与同音短语防碰撞），已全部修复复验。
  - L3：[tests/run.lua](tests/run.lua) **58 / 58** 回归用例全绿。
  - L4：本地 `SenseVoice-Small int8` 中文音频基准 142ms 准确转写，且新 `PalMicRecorder` + `voice_daemon.ps1` 已通过连续多轮无黑窗 File-IPC 烟测；隔离存档实机测试进行中。

## v0.6.0-rc.2（2026-11-29）

- **纯 File-IPC 零黑窗离线中文语音桥**：
  - 新增 `voice_daemon.ps1`（纯 ASCII 源码，运行时 UTF-8 Base64 解码中文语法避免 Windows PowerShell 5.1 CP936/CP1252 乱码或语法错；`Local\PalIndustrialControllerVoiceDaemon` 单实例互斥；`File.Replace` 原子写心跳与识别结果；识别前后刷新心跳）与 `Start-VoiceBridge.vbs`（`WshShell.Run ..., 0, False` 无窗口启动）。
  - `industrial_voice.lua` 彻底移除 `io.popen` / `os.execute` 与遗留编码辅助函数，改为 `isDaemonAlive`（20 秒容差）+ 原子 `requestListen`；[main.lua](PalIndustrialController/Scripts/main.lua) 缓存词表签名，仅在物品变化时重写 `voice-vocab.tsv` 避免重复编译 SRGS 语法。
- **一步「▶ 设定并执行」与全量多页搜索**：
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua)、[industrial_i18n.lua](PalIndustrialController/Scripts/industrial_i18n.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 将主按钮合并为 **「▶ 设定并执行」**（`goalAddAndStart`，语音下单与 `F4` 同样直达），一键保存目标、开启自主执行并立即触发首轮扫描、下单与帕鲁调度；保留次级「⏸ 暂停执行 / ▶ 继续执行」按钮。
  - [main.lua](PalIndustrialController/Scripts/main.lua)、[industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua) 与 [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 实现搜索候选项全量分页（`[‹] 1/N [›]`，每页 4 项带 `存X/可造Y`），不再截断在第 1 页。
- **警戒红异常点击追溯与解决路径弹窗**：
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 将右侧警戒红异常卡片升级为可点击按钮（`inspectException`），打开 **「异常订单追溯与解决路径」** 模态层（池化渲染 0 `ClearChildren`，`excModalActive` 完全隔离背景点击与快捷键，`Esc` 优先关闭弹窗）；展示完整受阻目标/订单摘要、原料与基地采集点/远征所诊断、1-2-3 解决路径，以及 **「↻ 立即重规划并重试」**（同步重置 `rejected`、`orderProgressTrack`、`goalDiagnostics`、`stallDiagnostics`、`stationFailCount`/`stationFailUntil` 与 `expeditionAt`）与快捷跳转按钮。
- **采集派工、远征所受控原语与熔炉防抖冷却**：
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 完善矿产/原油采集点工种推断与扫描日志（`gatherers`/`expeditions` 计数），并新增默认关闭的受控原语 `game.startExpedition`（门控于 `cfg.experimentalAutoExpedition == true` + 权威端 + `State == 1` + `TargetMissionId` + 执行后确认 `State == 2`）。
  - [industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua) 为单设备连续 2 次 `assignment_lost` 增加 180 秒冷却（`stationFailUntil`）且按单 tick `failedStationsThisTick` 隔离多工位采集点，解决熔炉周期性派工失败抖动。
- **验证状态（L1–L3 全通 + L4 隔离加载与语音 File-IPC 实测通过，完整游戏内交互待验收）**：
  - L1：18 Lua + 2 PS1 + `Start-VoiceBridge.vbs`（共 21 文件）同步部署，**`DEPLOY_SHA256_DIFF=0`**。
  - L2：**19 / 19** Lua 文件通过 `luac54 -p`（0 错误），**2 / 2** PS1 通过 PowerShell AST（0 错误），独立 `team-reviewer` 审查发现 **3 P1 + 4 P2 + 5 P3** 已全部修复闭环。
  - L3：[tests/run.lua](tests/run.lua) **57 / 57** 回归用例全绿（含 4 项 `v0.6.0-rc.2` 专项回归）。
  - L4：2026-11-29 实测无黑窗 `Start-VoiceBridge.vbs` / `voice_daemon.ps1` File-IPC 端到端闭环（心跳 `1795961514 -> 1795961517`，触发 2s 静默识别正常返回 `empty`，0 黑窗/0 报错）；隔离存档 `Palworld-Win64-Shipping.exe`（PID `7204`，`-UserDir=...\PalIndustrialP0Acceptance`）启动加载 `[PalIndustrialController] Loaded v0.6.0-rc.2`（0 Lua 报错）；实机游戏内交互体验待玩家核验。

## v0.6.0-rc.1（2026-11-29）

- **递归可造量显示与不设上限单次下单**：
  - [industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 新增纯 Lua、零突变、防循环且带节点预算（512）的 `planner.maxCraftable(snapshot, itemId)`，精确折算共享上游原料后当前可造总量；目标控制台候选芯片与已选物品栏直接展示 `存X/可造Y`（已选栏同时显示在制数）。
  - [industrial_config.lua](PalIndustrialController/Scripts/industrial_config.lua)、[industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 与 [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 解除单次 20 个下单上限（`maxBatch = 9999` / `unlimitedBatch = true`），`prepareOrder` 按原生 `CalcMaxProductableNum()` 与 `GetProductNum()` 自动钳制最大可接受批量并同步至任务日志，防止超限拒单或数量失真。
- **缺原料自动采集派工、远征所只读态势与已派遣帕鲁状态列表**：
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 新增 `snapshot.gatherers`（扫描 `UPalMapObjectProductItemModel` 精准读取 `ProductItemId` 与工作节点）及只读 `snapshot.expeditions`（扫描 `UPalMapObjectCharacterTeamMissionModel` 远征所就绪/进行中/待领奖状态；未实机验收的远征自动发车保持默认关闭 `experimentalAutoExpedition = false`）。
  - [industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 新增考虑目标保底预留的 `collectMissingMaterials`；[industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua) 在 `dispatchPlan` 中自动将空闲合格帕鲁派往紧缺原料对应的矿场/伐木场/采集设施，并在原料满足后自动释放（`material_satisfied`），同时修复 `assignment_lost` 对在岗帕鲁（`st.assignedPalIds`）的误判。
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua)、[industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 将目标控制台右侧升级为三卡片布局：**自主执行状态**、**已派遣帕鲁状态**（最多 4 条实时帕鲁名/设备或采集目标/工种等级/SAN/状态 + 远征所摘要）及 **警戒红异常提示**。
- **警戒红异常、按目标持久异常与 90 秒生产停滞检测**：
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 新增警戒红配色（`danger` / `dangerBg` / `dangerBorder` / `barRed`）覆盖所有异常卡片、受阻目标行、进度条与输入错误提示。
  - [industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua)、[industrial_goal.lua](PalIndustrialController/Scripts/industrial_goal.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 改为按目标独立维护 `goalRuntime.goalDiagnostics`（新目标开始生产不会再覆盖/隐藏旧目标的异常提示，暂停/删除时自动清理），并新增 0.01% 精度、按据点隔离的 90 秒生产停滞报红检测（`updateOrderStalls`）。
- **本地离线中文语音输入（免打字）与刷新卡顿优化**：
  - 新增 `industrial_voice.lua` 与 `voice_listen.ps1`：调用本机 Windows 自带离线中文识别引擎（`System.Speech` `zh-CN`）+ 动态物品词表语法 + 听写兜底，支持目标控制台「🎤 语音」按钮与 `F6` 快捷键说出“精炼金属锭 一千 / 金属锭 / 启动 / 暂停 / 刷新”直接设定目标或控制启停；采用每会话独立结果文件、`ExecuteAsync` 异步拉起防卡顿、文本框聚焦免丢弃轮询及安全引号转义。
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 为配方解锁检查增加 60 秒 TTL 缓存（按世界+玩家键控，点击「刷新库存」或打开面板时立即失效重查新解锁科技），降低常规刷新卡顿。
- **验证状态（L1–L3 已通过，L4 待实机验证）**：
  - L1：18 个 Lua 模块 + `voice_listen.ps1` 已同步部署至游戏 MOD 目录，**`DEPLOY_SHA256_DIFF=0`**。
  - L2：**19 / 19** Lua 文件通过 `luac54 -p`（0 错误），`voice_listen.ps1` 通过 PowerShell AST 语法检查（0 错误）；独立只读 `team-reviewer` 审查发现 4 P1 + 4 P2 + 3 P3，已全部修复并补充回归测试（注：因独立子智能体 429 额度耗尽，修复后复审由主会话逐条对照源码核验闭环）。
  - L3：[tests/run.lua](tests/run.lua) **53 / 53** 回归用例全绿（47 项既有回归 + 6 项 `v0.6.0-rc.1` 专项与审查修复回归）。
  - L4：`v0.5.0-rc.2` 此前已完成 15 分钟隔离存档实测（PID `37728`，0 崩溃、0 Lua 报错）；`v0.6.0-rc.1` 新特性（可造量显示、大批量下单、采集派工、红色异常与本地语音）待在隔离存档实机验收。

## v0.5.0-rc.2（2026-11-29）

- **安全全公会在岗帕鲁实时读取（`scanLiveWorkers`）**：
  - [industrial_workforce.lua](PalIndustrialController/Scripts/industrial_workforce.lua) 新增 `scanLiveWorkers`：通过 `FindAllOf("PalBaseCampWorkerDirector")`（仅读取 `BaseCampId` 与 `CharacterContainer.ID.ID`）联表 `FindAllOf("PalIndividualCharacterParameter")`（`SaveParameter.SlotId.ContainerId.ID`），并读取 `PalWorkBase.AssignRepInfoArray.Items` 完成权威跨据点 `isFixed`/`fixedWorkId` 判定。
  - 全程零调用 `SlotArray`、`GetHandle()`、`TryGetIndividualParameter()`、`MonsterParameterDataTable:ForEachRow` 及 `PalPlayerDataPalStorage` 遍历，彻底规避 UE4SS `2281fa31` 原生 C++ 崩溃风险。
  - 准确提取解包后的 `PassiveSkillList`、真实 `GetWorkSuitabilityRankWithCharacterRank`、真实 `GetCraftSpeed_withBuff_WorkSuitability`、SAN/饱食/生病/睡眠/夜行/远征状态及监控台 `WorkSuitabilityOptionInfo.OffWorkSuitabilityList`。
- **实机打通的自主帕鲁派工与完工释放**：
  - [industrial_config.lua](PalIndustrialController/Scripts/industrial_config.lua)、[industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua)、[industrial_i18n.lua](PalIndustrialController/Scripts/industrial_i18n.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 新增 `cfg.palAutoDispatch = true`（默认开启），支持在目标控制台右上角卡片一键点击 **「帕鲁自动调度：开 / 关」**（`togglePalAutoDispatch`）切换；同时保持未实机验证的 `experimentalRemoteDispatch = false` 与 `experimentalPalAutoAssign = false` 严格默认关闭。
  - [industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua)（`dispatchPlan`）、[industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua)（`assignWorker` / `unassignWorker`）与 [main.lua](PalIndustrialController/Scripts/main.lua)（`runPalAutoDispatch`）通过 L4 实证打通的 `UPalNetworkBaseCampComponent:RequestFixedAssignWorkInBaseCamp_ToServer`（深拷贝纯 Lua 结构体）自动将综合速度最快的合格空闲帕鲁指派至当前活跃且无人值守的生产设备。
  - 严格保护：玩家手动固定指派的帕鲁（`isFixed == true`）、监控台禁用工种（`OffWorkSuitabilityList`）、正在其他活跃生产设备工作的帕鲁（`st.assignedPalIds`）、连续核心基建帕鲁（`4` 发电 / `11` 冷却 / `13` 牧场）、已禁用设备及冲突自动化 MOD（检测到 `PalWorkPriority` / `PalAutoAssign` / `AutoBaseManager` 自动锁定只读）。
  - 自动释放与状态调和：设备完工（`idle` / `queueCount == 0`）、帕鲁生病/低 SAN/饥饿/睡眠、自动生产暂停（手动、`blocked` 或异常）或用户关闭「帕鲁自动调度」开关时，自动调用 `RequestUnassignWorkInBaseCamp_ToServer` 释放 MOD 托管帕鲁；自动调和过期 `workId` 与玩家手动接管（`skipRpc = true`），不干扰玩家手动操作。
- **设备运行时与顾问兼容加固**：
  - [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 修正 `inferSuitabilityFromMaster` 匹配顺序（`ElectricCooler -> 11`、`ElectricFurnace -> 1`、`Medicine -> 10` 优先于 `Electric -> 4`），升级 `readStationRuntime` 采集 `workId`/`workGuid`/`workState`/`assignableFixedType`/`maxWorkers` 及 `AssignRepInfoArray.Items`（`assignedWorkers`、`fixedWorkers`、`assignedPalIds`、`fixedPalIds`）。
  - [industrial_advisor.lua](PalIndustrialController/Scripts/industrial_advisor.lua) 加固生病字段兼容，同时支持布尔 `pal.sick` + 数值 `pal.sickType` 与旧版数值 `pal.sick`。
- **验证状态（L1–L3 全通 + L4 底层读写原语实测通过，完整端到端待测）**：
  - L1：17 个 Lua 模块与 `tests/run.lua` 落盘并同步部署（`DEPLOY_SHA256_DIFF=0`），临时探针 MOD `PalIndustrialPalProbe` 已清理移除。
  - L2：**18 / 18** 个 Lua 文件通过 `luac54 -p`（0 错误）；新增 SDK 符号已在 `CXXHeaderDump/Pal.hpp` / `Pal_enums.hpp` 核验；独立只读 `team-reviewer` 首轮拦截 3 P1 + 3 P2 + 4 P3，全部修复后复审给出 **`APPROVE`**。
  - L3：[tests/run.lua](tests/run.lua) **47 / 47** 用例全绿（42 项既有回归 + 5 项 `v0.5.0-rc.2` 实时帕鲁读取、自动派工与完工释放、防抢占基建与在制设备、玩家改派同步、开关与零重叠回归）。
  - L4：**底层读写原语隔离实测通过**（2026-11-29 进程 PID `10692`，安全枚举 3 个据点 **17 只在岗帕鲁**并完成 `StationDeforest2_0` 指派→`onWork=true, onWorkFixed=true`→解派→`onWork=false, onWorkFixed=false` 闭环，0 崩溃、0 Lua 报错）；`v0.5.0-rc.2` 完整端到端联调验收待运行游戏执行，详见 [测试报告](docs/TEST_REPORT.md)。

## v0.5.0-rc.1（2026-11-29）

- **目标驱动式自主工业核心（Goal-Driven Autonomous Engine）**：
  - 新增纯 Lua 模块 [industrial_goal.lua](PalIndustrialController/Scripts/industrial_goal.lua)（全项目增至 **17 个 Lua 模块**）：支持按据点独立持久化生产目标（`goals-<profile>.tsv`，表头 `PalIndustrialGoals\t1`），采用原子写入 + `.previous` 自动回退 + 损坏 fail-closed 保护，并向后兼容合并旧版 `targets-<profile>.tsv`。
  - 实现带滞回区间的目标自动维持（默认 `goalHysteresisPct = 10`：达标自动停止补货，库存跌破滞回阈值后自动恢复生产）、连续失败 3 次触发的有界指数退避（`15s -> 30s -> 60s`）以及活跃目标工种需求权重输出。
- **跨据点余量优先调拨与防超产规划**：
  - [industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 新增 `planner.nextForGoals`（100% 保持原有 `planner.next` 向后兼容）：优先使用目标据点现有库存；其次从其他据点调拨超出其自身活跃目标预留的真实余量；在计算本地生产需求前扣除可调拨余量，防止玩家站在来源据点时重复触发本地超产，并递归规划上游原料生产。
- **确定性帕鲁调度与实验性 SDK 默认关闭隔离**：
  - [industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua) 新增基于 `goalDemands` 需求权重的确定性帕鲁调度，计入被动词条加成（`CraftSpeed_up2`、`PAL_CorporateSlave`、`CraftSpeed_up1`、`Nocturnal` 夜间作业），严格遵守 `OffWorkSuitabilityList` 岗位锁与健康/SAN/饱食度守卫，并新增 `previewOnly` 模式确保 UI 重绘不会推进驻留冷却。
  - [industrial_config.lua](PalIndustrialController/Scripts/industrial_config.lua) 与 [industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 核验 `CXXHeaderDump/Pal.hpp` 精确签名（`UPalUIConvertItemModel` `Pal.hpp:35965`、`UPalNetworkItemComponent::RequestMoveToContainer_ToServer` `Pal.hpp:30379`、`UPalNetworkTransmitter::GetBaseCamp()` `Pal.hpp:12442`、`UPalNetworkBaseCampComponent::RequestFixedAssignWorkInBaseCamp_ToServer` `Pal.hpp:30175`）；`experimentalRemoteDispatch = false` 与 `experimentalPalAutoAssign = false` 均严格**默认关闭**并隔离于 `pcall` 及权限/安全检查之后，零调用 UE4SS `2281fa31` 禁用高危崩溃接口。
- **极简「目标控制台」首屏与七页高级管理双视图**：
  - [industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua)、[industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua)、[industrial_i18n.lua](PalIndustrialController/Scripts/industrial_i18n.lua) 与 [main.lua](PalIndustrialController/Scripts/main.lua) 重构 `Ctrl+F10` 默认首屏为极简 **目标控制台（Goal Console）**：包含目标据点、目标物品（复用池化 `searchBox` + 4 个快捷推荐芯片）、目标数量（复用池化 `targetBox` + `-10 / +10 / +100`）、启停自主执行、活跃目标与进度条、执行状态及精简可执行异常提示。
  - 一键点击 **「高级管理 ▸」** 进入完整七页管理界面（总览 / 库存 / 生产 / 物流 / 帕鲁顾问 / 趋势 / 设置），顶栏点击 **「← 目标控制台」** 无缝返回；完整保留 `1720×940` 冰青半透明科幻玻璃 HUD、零 `ClearChildren`/重建控件池、CommonUI/游戏按键隔离与中文 IME 输入防护。
- **验证状态（L1–L3 已通过，L4 待实机验证）**：
  - 17 个 Lua 模块与 `tests/run.lua` 已落盘并同步部署（`DEPLOY_SHA256_DIFF=0`）；**18 / 18** Lua 文件通过 `luac54 -p` 语法检查（0 错误）；独立只读审查员（`team-reviewer`）复审给出 **`APPROVE`**；`tests/run.lua` **42 / 42** 回归用例全部通过（34 项既有回归 + 8 项 `v0.5.0-rc.1` 专项回归）；L4 隔离存档实机 4 项验收待运行 Palworld 执行，详见 [测试报告](docs/TEST_REPORT.md)。

## v0.4.0-rc.3

- **冰青半透明科幻玻璃 HUD 与顶栏操作升级**：
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 全面切换为冰青半透明科幻玻璃（ice-cyan）HUD 配色与 1px 描边卡片排版（无复杂背景底图）。
  - 标题栏右上角新增「刷新库存」（`Refresh`）按钮与「✕ 关闭」按钮，未开启自动补货时也可按需手动同步最新库存快照。
- **精简快捷键、中文输入法隔离与防误触加固**：
  - [main.lua](PalIndustrialController/Scripts/main.lua) 彻底移除裸方向键（`←` / `→` / `↑` / `↓`）、裸 `Home`、`PgUp` / `PgDn` 以及底层 `Enter` 键劫持，中文输入法回车完全交还系统输入法（提交搜索或保存目标请点击对应按钮或按 `F4`），仅保留 `Ctrl+F10`、`Ctrl+F9` / `Ctrl+Shift+F9`、`Ctrl+F` / `Ctrl+G`、`Ctrl+Home`、`Ctrl+←/→`、`Ctrl+Shift+←/→`、`Ctrl+E` / `Ctrl+D`、`Ctrl+F8`、`Ctrl+Shift+R`、`F4` 与 `Esc`（文本框聚焦时先失焦退出输入，再次按 `Esc` 关闭面板）。
  - [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 新增 `suppressGameplay`（调用 `SetIgnoreMoveInput`、`SetIgnoreLookInput`、`DisableInput` 与 `SetDisablePlayerInput`），配合 `SetInputMode_UIOnlyEx` 隔离游戏内按键并避免中文输入法组合键/候选框穿透。
- **空闲零重绘与高危扫描移除**：
  - 8 秒 `LoopAsync` 后台定时扫描改为仅在开启自动补货时运行，未启动补货时零后台重绘；后台刷新在库存页、输入框聚焦或弹窗编辑期间不重建 UI，防止打断中文输入法。
  - 移除高危的「顾问页实时帕鲁/终端槽位扫描」按钮与 `Ctrl+F8` 顾问扫描入口（`Ctrl+F8` 仅在设置页导出蓝图），顾问页基于稳定内置帕鲁基线与当前安全只读快照提供建议。
- 大屏布局为 1720×940，库存每页 16 行，顾问改为显示优先行动、工种推荐、词条组合和执行步骤的一页看板。
- 手动刷新会记录库存快照耗时。短暂无法读取的配方会在下一次扫描重试。关窗仅释放面板持有的移动与视角输入锁。
- Windows Steam 单人隔离存档交互验收通过，语法检查 17/17，Lua 5.4 回归 34/34。见 [测试报告](docs/TEST_REPORT.md)。

## v0.4.0-rc.2

- **全鼠标可交互 UMG 面板与输入隔离**：
  - 保留 `Ctrl+F10` 打开/关闭面板；打开后自动显示鼠标并通过 `SetInputMode_UIOnlyEx(..., bFlushInput = true)` 隔离游戏内按键，避免点击和打字触发攻击、建造或交互；关闭后自动交还鼠标和 `GameOnly` 输入。
  - 左侧 7 个导航项与右上角「✕ 关闭」升级为真实 UMG `UButton`，收起界面内大段快捷键说明，保留全部原有快捷键供熟练玩家使用。
  - 首页按当前状态只显示「启动补货」或「暂停补货」按钮；需要人工核验时列出具体待核验订单与「查看订单」入口，进入生产作业/据点调拨页核对后再提供「确认接管」按钮。
  - 库存页顶部直接内嵌 `UEditableTextBox` 搜索框与「搜索 / 清除 / 显示范围」按钮；点击任意物品行即可在右侧直接编辑或 ±10 调整目标数量并点「保存目标」。
  - 设置页全部 8 项单页直出，所有开关、选项与「导出蓝图」均改为可点击控件。
  - 顾问页继续保持默认不自动读取在岗帕鲁与帕鲁终端，仅在玩家手动点击高风险按钮或按 `Ctrl+F8` 时执行。
- **验证**：全部 17 个 Lua 文件通过 `luac54 -p`（0 错误），22 项 Lua 5.4 回归测试全部通过，并通过纯鼠标端到端流程模拟；实机隔离存档验收待执行。

## v0.4.0-rc.1

- **P0 调度与配置扩展**：
  - 新增 [industrial_config.lua](PalIndustrialController/Scripts/industrial_config.lua)：按存档/公会原子持久化运行模式（原版平衡/工业自动化/极限效率）、滞回区间（`hysteresisPct`）、据点分工角色、设备禁用开关与各项 P1/P2/P3 功能开关。
  - [industrial_planner.lua](PalIndustrialController/Scripts/industrial_planner.lua) 支持滞回防抖、据点角色优先级、手动禁用设备过滤、库存「实际/预留/可用/缺口」拆解与配方依赖链展示；[industrial_game.lua](PalIndustrialController/Scripts/industrial_game.lua) 扩展空闲设备工种启发式并传递玩家 Pawn。
- **P1 工业顾问补全与 SDK 修复**：
  - [industrial_workforce.lua](PalIndustrialController/Scripts/industrial_workforce.lua) 修正 `DarkScorpion`/`CatMage`/`LeafMonkey`/`HadesBird` 种族 ID 错配；改用 `Pal.hpp` 实证接口 `APalCharacter:GetCharacterParameterComponent():GetLevel()` 读取玩家等级；帕鲁终端动态扫描全量槽位（默认 960，上限 1920）；`MonsterParameterDataTable` 过滤 `IsUncapturable`/Boss 并读取 `MeshCapsuleRadius` 体型；新增已拥有种族统计与同类 MOD 冲突探测（如 `PalWorkPriority`）。
  - [industrial_advisor.lua](PalIndustrialController/Scripts/industrial_advisor.lua) 扩展至最多 3 只图鉴推荐并标明「已拥有/未拥有」、大体型寻路惩罚、团队工种协同加分与高阶剧透隐藏；高级培养改为解析玩家真实帕鲁 `passives` 词条以识别已有优质配种亲本。
- **P2 指标、需求预测、岗位优化、多语言与交互式设置**：
  - [industrial_history.lua](PalIndustrialController/Scripts/industrial_history.lua) 接入实测入库产出、跨据点内部调拨去重后的估算消耗速率、平均提前期与真实设备利用率（%）。
  - 新增 [industrial_forecast.lua](PalIndustrialController/Scripts/industrial_forecast.lua)：默认关闭、可选开启的 EWMA 需求预测补货（含保底/上限钳制、冷启动回退固定目标与可信度标注）。
  - 新增 [industrial_workforce_opt.lua](PalIndustrialController/Scripts/industrial_workforce_opt.lua)：严格尊重 `OffWorkSuitabilityList` 锁定岗位、健康/SAN 限制与 120s 防震荡冷却的岗位优化建议引擎；检测到同类 MOD 时自动锁定只读防抢占。
  - 新增 [industrial_i18n.lua](PalIndustrialController/Scripts/industrial_i18n.lua)（`zh-CN` / `en-US` 独立语言包）；升级 [industrial_dashboard.lua](PalIndustrialController/Scripts/industrial_dashboard.lua) 与 [industrial_panel.lua](PalIndustrialController/Scripts/industrial_panel.lua) 支持交互式设置页、控件裁剪、自动换行与无重叠排版。
- **P3 模拟、全局规划、蓝图与开放扩展 API**：
  - 新增 [industrial_simulator.lua](PalIndustrialController/Scripts/industrial_simulator.lua)：只读 What-If 扩建/换帕鲁模拟（上游阻塞时拒绝虚报增益）、多据点全局发展规划与有界自适应调度反馈。
  - 新增 [industrial_blueprint.lua](PalIndustrialController/Scripts/industrial_blueprint.lua)：`Ctrl+F8`（设置页）导出版本化工业蓝图（`PalIndustrialBlueprint\t1`），支持 fail-closed 校验导入与合并/覆盖。
  - 新增 [industrial_api.lua](PalIndustrialController/Scripts/industrial_api.lua)：通过 `_G.PalIndustrialControllerAPI`（`v1.0.0`）提供故障隔离的事件订阅、冲突声明、种族扩展与只读状态查询接口。
- **测试与验证**：全部 17 个 Lua 文件通过 `luac54 -p`（0 错误），[tests/run.lua](tests/run.lua) 扩展至 **22 项独立 Lua 5.4 回归测试全部通过**（含 7 页 UMG 布局校验与 P0/P1/P2/P3 全链路验证）；实机游戏内交互验收待后续在隔离存档执行。

## v0.3.0-rc.1

- **P0 加固与收尾**：
  - 设备快照新增供电状态（`UPalMapObjectEnergyModule`）、帕鲁路径可达性（`CannotApproachByWork`）与所需工种采集，规划器可直接识别缺电（`energy`）与路径受阻（`path`）。
  - 保留 `v0.2.0-rc.4` 的第二版任务日志持久化、人工核验标记（`?`）、跨据点动态增删及每轮共享配方解锁/禁用检查优化（实机 12 轮 A/B 对照中位数 `134.5 ms → 105.5 ms`）。
  - 补充缺电、路径受阻与目标仓满格拒绝调拨回归测试。
- **P1 帕鲁工业顾问（独立、可选、默认只读）**：
  - 新增 `industrial_workforce.lua`：仅在打开「帕鲁顾问」页签时按需读取各据点 `WorkerDirector` 在岗帕鲁（等级、星级、SAN、饱食、生病、睡眠、夜行、工作适应性与玩家手动关闭项 `OffWorkSuitabilityList`）及玩家帕鲁终端库存；绝不修改任何游戏对象、帕鲁或存档，故障自动隔离不影响核心调度。
  - 升级 `industrial_advisor.lua`：严格区分非劳动力阻塞（缺料、缺配方、缺电、满仓、寻路、人工核验）与真实劳动力瓶颈；优先建议调配玩家已有帕鲁（终端零机会成本优先，其次其他据点并标明机会成本，尊重玩家关闭的工种）；支持三种图鉴推荐策略（低成本 / 综合收益 / 极限产能，`Ctrl+E` 切换）与按需折叠的高级培养/词条/浓缩/配种建议（`Ctrl+D` 展开/折叠），不虚构捕获坐标或精确吞吐百分比。
- **P2 七页原创管理面板与趋势可视化**：
  - 在 `v0.2.0-rc.4` 核验基线上整合 `industrial_dashboard.lua`、`industrial_panel.lua`、`industrial_history.lua` 与 `main.lua`，恢复七页暗色工业面板（总览 / 库存 / 生产 / 物流 / 帕鲁顾问 / 统计 / 设置）。
  - `Ctrl+F9` / `Ctrl+Shift+F9` 双向切换页签，`PageUp` / `PageDown` 翻页；统计页新增基于真实连续样本的库存趋势条形图，不虚构产耗速率。
- **测试**：独立 Lua 5.4 回归扩展至 **17 项全部通过**；全量 9 个模块通过 `luac54 -p` 语法检查。

## v0.2.0-rc.4

- P0 持久化人工核验状态。订单所属据点或仓库集合改变，以及等待超时后，重启仍须手工接管。数量无法核验时，库存面板显示 `?`。
- 第二版任务日志兼容读取第一版。回滚所需的日志和存档配对方法见安装说明。

## v0.2.0-rc.3

- 将顾问和统计归到 Ctrl+F9 视图切换，避开实测中触发建造菜单和全屏切换的旧键位。
- P0 跨据点递归规划可在角色当前据点执行其他据点所需的上游工序。备选调拨来源按可调量选择，原版调拨需核验源、目标容器余额。
- P0 据点随公会的原版列表动态加入和退出。任务入库记录绑定自己的据点和仓库集合，防止其他据点新增或拆除影响其入库判断。
- P0 增加按存档和公会持久化的任务记录。在下单和调拨前记录意图，恢复时审查现有设备和仓库。遇到无法确认的执行结果时暂停并保留记录。库存目标格式兼容 v0.1.0。
- P0 分列库存、原版排队、设备待搬和待核验量。原版预检失败按设备配方或调拨路径有限重试。限制批量和调度步数，减少重复计划。
- P1 新增按需打开的只读工业顾问，展示可确认的材料、设备、供电、搬运或访问问题与检查建议。
- P2 在现有游戏内面板沿用原创色板，增加基于真实库存采样的有界净变化统计。完整的游戏内验收和开放能力范围见 [测试报告](docs/TEST_REPORT.md)。

## v0.1.0

- 初始版支持公会库存汇总、库存目标、普通仓库发现、跨据点原料调拨和角色所在据点的原版下单。
