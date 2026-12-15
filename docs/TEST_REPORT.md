# PalIndustrialController 审查与测试报告

## v1.0.4 · 2026-12-15，Windows Steam 1.1.0.106683

1. **代码**　客户端 22 个脚本。专服 7 个脚本，独立入口和 6 个依赖。两个手动包与工坊对应内容解压逐文件比对，客户端 22 个文件与隔离游戏副本一致。
2. **静态检查**　Lua 5.4 语法检查 36 个文件和单独的专服入口，共 37 个通过。核对 1.1 的 `Pal.hpp` 11653、13712、17574、17661–17662、17706–17737、24341、26314、27725、27732、27801–27859、28450–28467、28640、29698、31486、37305、37311、39623，及 `Pal_enums.hpp` 1435、2343、3535。头文件签名不证明运行时权限与网络同步。
3. **离线验证**　原有七个套件 302 项，含 `tests/run.lua` 199 项。另有 `tests/v103_features.lua` 83 项、`tests/v103_server.lua` 12 项、`tests/v104_requests.lua` 11 项、`tests/v104_sharing.lua` 22 项，共 430 项通过。13 项升级和回滚检查通过。失效权限对象用例先在未修版失败，修复后来源箱、目标箱都拒绝发送。报告位于主仓库 `.local/v102-verification/run-20261215-185224975` 和 `.local/v11-check/`。
4. **隔离单机实测**　主仓库 `.local/v11-check/104-final-host.log` 记录 18:52:37 加载 v1.0.4，18:53:37 识别 3 个据点、26 个箱子和 52 条链接。18:54:41 水泥 20、木板 10 各确认一次，18:54:42 收到远征所新实体回执。F10 右下角显示确认，关闭后现场可见施工并完工。没有 Lua 报错或堆栈。56 份隔离存档文件与测试前哈希一致，无新增存档文件。隔离账本已恢复。

联机测试与单机结果分别记录。以上单机结果不能验证访客请求、专服权限、跨端同步或多人并发。

## v1.0.3 · 2026-12-15，Windows Steam 1.1.0.106683

1. **代码**　客户端 21 个脚本，Windows 专服独立入口与 5 个依赖。客户端文件与实测目录逐个核对内容，手动包和工坊包内对应脚本相同。
2. **静态检查**　Lua 5.4 解析客户端、共享模块、专服入口和测试共 34 个文件，通过。核对隔离 1.1 头文件。建造使用 `Pal.hpp` 37141 的 FName 和 28959 的 FGuid。专服控制器和公会检查对照 `Pal.hpp` 13557、13712、13734、24326、39483、39670、39786 和 `Engine.hpp` 8008、8257、8290、9036。头文件只能确认符号和形参。
3. **离线验证**　`tests/run.lua` 199 项（含七页布局、输入、访客权限），其余原有套件 103 项，`tests/v103_features.lua` 77 项，`tests/v103_server.lua` 8 项，共 387 项。13 步升级及配对回滚通过。解包目录单独加载专服入口，模拟无人在线时运行一次定时回调，通过。基准和原有测试报告保存在主工作区 `.local/v102-verification/run-20261215-175828057`。
4. **单机实测**　独立游戏副本和独立 UserDir。主工作区 `.local/v11-check/release-end.log` 记录 17:58:51 加载 v1.0.3，18:00:34 识别 3 个据点、26 个箱子、52 条链接。18:02:17 水泥 20、木板 10 两笔调入确认。原版界面四项材料齐全，取消摆放后由 F10 自动建造，18:02:35 确认新实体，工地随后完工。18:03:22 两座远征所分别检查，草原的洞穴出发 20 只，另一队战力不足，改派后仍未出发。右下角同时提示未出发和再建缺水泥 17。18:04:00 两个异地工位各接一批，18:04:16 各入箱 10，库存 3 → 23，任务 17/17，恢复可建。生成器切换木材并有入箱记录。18:04:54 退出，未见 Lua 报错或堆栈。56 份原隔离存档文件内容不变，测试账本已归档，隔离账本恢复到测试前。

未实测联机访客、Windows 专服、两队同时成功、所有第三方建筑、农田切换及远征奖励结算。主目标写入成功但旧兼容文件写入失败时，重启可能读到刚才报错的批次。默认暂停状态下先核对目标和工位，再恢复运行。

## v1.0.0 发布前远征检查（2026-12-09，UTC+8）

- **L1 代码**。远征领奖、后台调度和人工核验分别落在 `industrial_game.lua`、`main.lua` 和 `industrial_diagnostics.lua`。发布包包含 19 个 Lua 脚本。
- **L2 静态**。本机 `Pal.hpp` 和 `Pal_enums.hpp` 已核对远征状态、原生奖励容器、物品槽／仓库标识与移动请求接口。
- **L3 自动化**。`tests/run.lua` 161/161，`tests/test_v1.lua` 20/20。覆盖关闭自动时不搬运、关闭面板后自动部分入库、奖励领完后读取原版空闲、搬运结果不明时的当前会话及重载核验入口。
- **L4 实机**。隔离进程的完整 `-UserDir` 指向 `PalIndustrialP0Acceptance`，世界 ID 为 `0F9F4305C0D44909BE7642DAA3401981`。前一构建在 19:05:45 日志记录 `Loaded v1.0.0`，随后读取远征所并由原版拒绝队伍战力不足的派遣。发布构建未进行完整远征自动领奖实测。

## v1.0.0 当前工作树实机前检查（2026-12-09，UTC+8）

- **L1 代码与候选包**。在 `b58eb37` 和 Antigravity 工作区改动之上修复 `industrial_config.lua`、`industrial_util.lua`、`industrial_goal.lua`、`industrial_journal.lua`、`industrial_demand.lua`、`industrial_reservation.lua` 与 `tests/test_v1.lua`。19 个暂存脚本和启用文件与当前工作区 SHA-256 一致，清单位于 `.local/v1.0.0-l4-20261209/evidence/`。
- **L2 静态与审查**。`luac54 -p` 22/22，`git diff --check` 通过。已在 `UMG.hpp` 核对 `SetRenderScale`、`GetViewportSize` 和 `GetViewportScale`，两位独立审查员复审通过。
- **L3 回归与模拟压力**。常规 160/160，v1 专项 20/20。新增用例覆盖旧账本调拨槽位、258 条外部请求持久化后的幂等与编号继承、配置备份回读，以及跨据点在途量和工种评估。模拟 `500` 个需求 × `50` 个据点的规划 P95 为 `0.938 ms`，1,600 次模拟 RPC 的吞吐为约 `7,273/s`。
- **L4 环境准备**。确认游戏进程已关闭、隔离目录唯一世界 ID 与记录一致。隔离世界 56 个文件已备份并核对哈希，已记录 35 个正式 `Level.sav` 及正式 MOD 档案哈希。此次候选尚未部署或实机验证。此前日志中的 `Loaded v1.0.0` 来自本机旧的 18 脚本构建。

## v1.0.0-rc.1（P5.5）L1–L3 验证与 P5.2 性能压力基准报告（2026-12-08，UTC+8）

基于 `v0.8.0`（`35fb491`）完成 **PalIndustrialController v1.0.0** 18 模块架构重构、工业服务化（17 API + 23 事件 + `ModRef` JSON-RPC）、Journal v3 跨据点并发与部分交付、7 桶战略预留、据点 4 态分类、`abstractSimHook`、Neutral Dark Slate UI 设计系统重构，以及 P5.2/P5.4 自动化压力与兼容性验收。

### 分级验证总览

| 级别 | 状态与实证范围 |
| --- | --- |
| **L1 代码落盘** | ✅ **18 个纯 Lua 5.4 核心模块**（11 原有 + 7 新增：`industrial_json.lua`、`industrial_events.lua`、`industrial_demand.lua`、`industrial_reservation.lua`、`industrial_service.lua`、`industrial_runtime.lua`、`industrial_diagnostics.lua`），`main.lua` 由 `5,323` 行精简至 `~4,272` 行（约 `115 / 200` 顶层局部），0 协程、0 禁用 UE4SS 崩溃接口、100% 单线程 GameThread `TickWorldHUDs`。 |
| **L2 静态检查** | ✅ `luac54 -p` **21 / 21 PASS**（18 个 MOD 脚本 + `tests/run.lua` + `tests/test_v1.lua` + `tests/bench.lua`）；`git diff --check` 退出码 `0`。 |
| **L3 自动化测试** | ✅ `tests/run.lua` **160 / 160 PASS** + `tests/test_v1.lua` **16 / 16 PASS**（共 **176** 项自动化套件全绿），外加 `tests/bench.lua` P5.2 规模与性能压力基准全部通过。 |
| **L4 实机运行** | ⏳ **待执行 v1.0.0 隔离存档 L4 实机终验**（当前未宣称 v1.0.0 已完成实机验收；下节列明待执行 L4 检查清单）。 |

### `tests/test_v1.lua` 16 项 v1.0.0 专项回归清单（16 / 16 PASS）

1. `1.1` JSON 嵌套对象/数组、UTF-8/CJK、转义与代理对编解码
2. `1.2` JSON 拒绝循环引用、深度 `>16`、体积 `>64KB`、`NaN/±Inf`，`sanitize` 剥离函数/userdata/线程
3. `2.1` EventBus 全 23 个主题、`2s` 非终态去重冷却与终态主题免去重
4. `2.2` EventBus 重入保护、风暴上限、严格原始类型 `ModRef`、64 槽环形回绕与会话重置
5. `3.1` Journal v1/v2 兼容读取、`__index` 垫片、v3 15 列往返读写及损坏 fail-closed
6. `3.2` Journal 跨据点同物并发、同据点同物串行、调拨防重入锁与单调部分交付推进
7. `4.1` 多来源需求 CRUD、3 来源竞争（PalWorld / PalEconomy / PalWar）、交付分摊、取消与 TSV 隔离（`player` 不落 `demands-*.tsv`）
8. `5.1` 7 桶库存核算、部分预留、TTL 过期、提交核销、优先级抢占+原子回滚、`reconcile` 调和与规划器保护
9. `6.1` 全部 17 个 Service API 方法直调 + 严格原始类型 `ModRef` JSON-RPC + 门控守卫 + 32KB 摘要截断
10. `7.1` 据点 4 态可用性分类（`player_present` / `loaded_remote` / `temporarily_blocked` / `unloaded_or_inaccessible`）、未加载据点防调拨与 `abstractSimHook` 隔离
11. `8.1` P5.4 兼容模式 1（单人独立零外部干预）与模式 2（第三方物品 / Lv.10 帕鲁 / 外部工位接管避让）
12. `8.2` P5.4 兼容模式 3（PalWorld + PalEconomy + PalWar 同步 `ModRef` 协同）与模式 4（异常/恶意 RPC 与失联 MOD 故障隔离）
13. `9.1` UI 单人零额外胶囊 vs 外部模式渐进式披露、引擎检视器中英双语零重叠、稳态 0 重建/0 构造及 DPI `SetRenderScale` 钳制
14. `9.2` `diagnostics.buildDemandInspector -> panel.show` 契约（`completedQty`、`reservedQty/requestedQty`、4 态可用性标签渲染）
15. `10.1` 连续 **20 轮 `LoadMapPreHook`** 切图重入压力：0 泄漏定时器、0 过期 RPC 串单、`PIC_STATE` 与 `sessionToken` 干净轮转
16. `10.2` 确定性随机种子 100 步故障注入：严格库存守恒与零崩溃

### P5.2 规模与性能压力基准（`tests/bench.lua`，Lua 5.4，对比 v0.8.0 基线）

- **空闲 `onHudTick` 快速路径（10,000 ticks：`pumpRpc` + `events.flush` + `timerQueue:drain`）**：
  - `P50 = 0.002 ms`、`P95 = 0.002 ms`、`P99 = 0.002 ms`（`833,333 ops/s`，`MemDelta = 0.62 KB`）。
- **规模矩阵（`compilePlannerGoals + reconcile + getEffectiveReserves + nextForGoals` 对比 v0.8.0 `planner.nextForGoals`）**：

| 规模 (`Demands × Bases`) | v0.8.0 基线 (`P95`) | v1.0.0 全管线 (`P95`) | v1.0.0 内存 (`Mem`) |
| --- | ---: | ---: | ---: |
| `10 demands × 3 bases` | `0.027 ms` | `0.055 ms` | `823 KB` |
| `50 demands × 10 bases` | `0.043 ms` | `0.156 ms` | `899 KB` |
| `100 demands × 20 bases` | `0.094 ms` | `0.250 ms` | `902 KB` |
| `500 demands × 50 bases`（极限仿真） | `0.250 ms` | `0.812 ms` (`P99=0.812 ms`, `Max=0.812 ms`, `1,326 ops/s`) | `1,456 KB` |

- **`ModRef` JSON-RPC 突发吞吐（`8 req/tick × 200 ticks = 1,600 RPCs`）**：
  - 每 tick 往返 `P50 = 1.000 ms`、`P95 = 2.000 ms`、`P99 = 2.000 ms`（`5,614 RPC/s`）。
- **200 轮长跑内存稳定性（完整提交/预留/调和/过期/取消 + 事件 + 规划闭环）**：
  - `0.565 ms/iter`，内存轨迹 `Start = 755 KB -> Peak = 1,328 KB -> End = 1,084 KB`（无持续泄漏）。

### ⏳ 待执行 v1.0.0 隔离存档 L4 实机终验清单

在 `-UserDir` 隔离存档环境下部署全部 18 个脚本后，需逐项实测以下关键场景并归档 `UE4SS.log`：
1. **返回标题与切图重入（`LoadMapPreHook`）**：同一游戏进程内多次进出隔离世界，确认面板/定时器干净重置、0 原生访问冲突崩溃、`PIC_STATE` 与 `PIC_SESSION_TOKEN` 正常轮转；
2. **外部需求 + 玩家既有持续目标协同**：验证多来源需求合并调度、7 桶 `safetyReserve` 保护玩家库存不被外部需求透支，以及顶栏「工业引擎与据点状态检视器」弹窗正常展示；
3. **跨据点同物并发生产**：两个已加载据点同时各自受理并完成同一物品订单，验证 Journal v3 15 列写入、各自基线独立核销与 `delivered` 部分交付进度；
4. **流式卸载据点保护（`streamed_out`）**：玩家远离某据点使其结构流式卸载后，确认 `baseAvailability` 判定为 `unloaded_or_inaccessible` 并阻止非法调拨与错乱下单，靠近重新加载后恢复；
5. **农田 / 牧场 / 自动远征 / 断电应急 / 90 秒停滞自愈检查点**：按受控条件核验农田选种到收获周期、牧场在岗掉落、自动远征派遣、低电量 `suit=4` 应急发电派工与 `90s` 停滞解派升级。

## v0.8.0 发布构建（2026-12-07，UTC+8）

- **L1 代码**：基于 `22d4b26` 承接未提交的 `main.lua`，修复候选排序、ETA 据点范围与采集缺料刷新，补充三项回归。
- **L2 静态**：`luac54 -p` 12/12，`git diff --check` 通过。独立审查复现三项问题并复审通过。此次收尾未调用新增 UE4SS SDK 接口。
- **L3 自动化**：`tests/run.lua` 160/160，通过同数量候选替换、据点库存排序、同快照切换据点 ETA 及原料库存变化后当轮收运的回归。
- **L4 隔离启动**：PID `8056` 使用完整 `-UserDir` 指向 `PalIndustrialP0Acceptance`，UE4SS 记录 `Loaded v0.8.0`。到载入画面后按用户要求结束实测，最终构建未进世界。已还原测试前的安装脚本，正式目录 26 个 `Level.sav` 与 6 个正式档案 TSV 哈希一致。隔离世界内的 P1–P2 核心实测使用下文所列的 `736c694`。

## 自治第二阶段（P1 + 卡顿平滑）与第三阶段（P2）L1–L4 综合回归、独立审查与隔离存档实机验收报告（2026-12-07，UTC+8）

针对自治第二阶段（P1.1–P1.4 + 4 项实机卡顿平滑优化）与自治第三阶段（P2.1–P2.4），已完成本地提交 `736c694` 的 L1 代码与部署对齐、L2 静态检查与双阶段独立只读审查、L3 自动化回归，以及 **2026-12-07 11:05–11:30（UTC+8）统一隔离存档 L4 实机验收**（全程 `0` `PalIndustrialController` Lua/运行期/守恒异常）。

- **严格约束边界（100% 遵守）**：全部改动收敛于原有 **11 个核心 Lua 模块**（`PalIndustrialController/Scripts/`），零新增 `.lua` 文件、零新增面板页签或模态弹窗、100% 向后兼容旧 `config-*.tsv` / `goals-*.tsv`（5/8 列）与 `journal-*.tsv` 格式、100% 单线程 GameThread（`TickWorldHUDs` + `RegisterLoadMapPreHook`，0 Lua 协程）、0 禁用崩溃 UE4SS 接口（`ForEachRow`、`TargetContainer.SlotArray`、`WorkerDirector.CharacterContainer` 槽位句柄），并已核验 `UPalMapObjectGenerateEnergyModel` 原生接口读取发电设施（`snapshot.generators`）。
- **自治第二阶段 P1.1–P1.4 + 4 项实机卡顿平滑（检查点 `6382b9c` → 合并提交 `736c694`）**：
  - **P1.1 持续维持目标与防超产**：`industrial_goal.lua` / `industrial_planner.lua` / `main.lua` / `industrial_panel.lua` / `industrial_i18n.lua` 新增 `isSustained`、面板 `goalToggleMode` 切换及 `[维持]`/`[Keep]` 徽标（`5`/`8` 列 TSV 往返兼容，`upsert(batchCount=false)` 支持批次与持续模式切换），并加入 `planner.clampBatches`（针对 `recipe.count > 1`）与在途并发覆盖目标队列诊断以防超产。
  - **P1.2 据点角色分工与选址协同**：`industrial_workforce.lua` 新增 `inferCampRoles`（支持仅设施、设施 + 在岗适性战力、确定性平局决胜、排除禁用设施及 `cfg.campRoles` 人工覆写），`industrial_planner.lua` 接入冶炼/制造特化据点加权与跨据点调拨选址。
  - **P1.3 发电基建自愈与停滞自修复**：`industrial_game.lua` 在 `snapshot` 与 `createPreviewStepper` 中读取 `UPalMapObjectGenerateEnergyModel` 至 `snapshot.generators`；`industrial_workforce_opt.lua` `dispatchPlan` 新增 Step 2-power 应急发电（`suit = 4`）派工（15s 驻留、`reallocated_to_power`、保护监控台 `disabled[4]` 与 `isFixed`，并在恢复后 `power_restored` 解派）；`industrial_journal.lua` 完善设备消失时按实收确认 `received` / 未足额维持 `manual = true`；`main.lua` 落地 90s 停滞自愈（解派释放 + 180s 帕鲁排除 `stallExcludedPals` + 最多 2 次尝试后升级人工处理）、满箱探测恢复及 `dashboard.addSelfHealEvent` / `recentSelfHealSummary` 30 条环形事件摘要。
  - **P1.4 产能建设建议**：`industrial_workforce.lua` 新增 `buildCapacityRecommendations`（覆盖牧场掉落缺口、缺失发电机/发电帕鲁、监控台禁用工种警告及满箱/搬运提示，严格限制最多 2 行中英渲染）。
  - **4 项实机卡顿平滑优化**：`industrial_game.lua` 将 `recipeEligibilityTtlSec` 由 `60s` 延长至 `600s`（玩家变更或手动刷新时失效）；`main.lua` 新增采集收运 `32s / >= 100` 单位节流（结合 `computeCampChestSig` 在箱存变化时清除 `stationCollectCooldown`）、远征失败指数退避（`expBackoffUntil`），以及命中 `BLOCKED_IDLE_CODES` 阻塞闲置时的自适应轮询退避（关窗 `20s` / 开窗 `15s`）。
- **自治第三阶段 P2.1–P2.4（合并提交 `736c694`）**：
  - **P2.1 实绩吞吐遥测与选台决胜**：`industrial_dashboard.lua` 新增 `newTelemetryState`、`recordOrderComplete`、`recordOrderStall`、`recordOrderDecline`、`getThroughput` 与 `stationThroughputScore`（EMA 收敛与档案/切图 `resetP2State` 清理）；`industrial_planner.lua` 接入 `stationPerfScore` 避开低分不稳设备（`< -20`）并在同 `locScore` / `runnable` / `suitPower` 下优先实绩更佳设备。
  - **P2.2 纯只读生产仿真与池化 ETA 提示**：`industrial_planner.lua` 新增 `simulateGoal`（严格零突变深相等校验、节点/环路预算终止、多跳调拨、余量抵扣、置信度分级及在途 `pending` ETA）；`industrial_dashboard.lua` 新增 `formatEtaHint`（中英格式化与瓶颈定位），`main.lua` / `industrial_panel.lua` 仅对当前可见页 `<= 7` 行执行仿真并在稳态 0 重建、0 控件重叠。
  - **P2.3 第三方 MOD 配方/设备/帕鲁容错**：`industrial_game.lua` 在 `snapshot` 与 `createPreviewStepper` 加固外部配方校验、单次 `BP_FindRow` 异常重试、异常设备/发电机隔离（`skippedStations`）、未知工种 `99` 兜底及名称控制字符剥离与有界标签缓存；`industrial_workforce.lua` 新增 `suitabilityName` 安全兜底，并加固 `scanLiveWorkers` 对扩展等级（`1..10`）、速率/SAN/饱食钳制、`0..13` 工种范围及 `OffWorkSuitabilityList` 过滤。
  - **P2.4 共享工位与订单所有权冲突避让**：`industrial_journal.lua` 新增 `newOwnershipState` 与 `observeStationOwnership`（识别 `recipe_changed` / `count_jumped` 180s 冷却与 `external_takeover` 60s 冷却，到期自动释放并清理已移除设备）；`industrial_planner.lua` 与 `industrial_workforce_opt.lua` 遇 `externalOccupied` 绕行备选空闲设备、透出 `external_conflict` 诊断、`collectMissingMaterials` 保留原料需求且 `skipRpc = true`；`main.lua` 触发 `manual = true` 与 `reasonCode = "external_conflict"` fail-closed 锁存，**严格 0 次调用 `cancelOrder` / `unassignWorker`**，并渲染 `warn` 级「避让 / Yield」提示与 `palPlanNote`。

| 阶段 / 基线 | L1 代码与部署 | L2 静态与独立审查 | L3 自动化回归 | L4 隔离存档实机 |
| --- | --- | --- | --- | --- |
| P0 终版（`efa40c2`） | ✅ 11 核心脚本 | ✅ `luac54 -p` **12/12** + 审查 **`APPROVE`** | ✅ **136/136** | ✅ **核心 L4 通过**（PID `32584` / `4204` / `33560` + 2026-12-06 两据点交付补录；边缘 L4 仍待补测） |
| P1 + 卡顿平滑（`6382b9c`） | ✅ 11 核心脚本 | ✅ `luac54 -p` **12/12** + `git diff --check` 0 + 审查 **`APPROVE`**（12 项已清） | ✅ **147/147** | ✅ 已并入 `736c694` 统一 L4 验收（见下行与未触发子项说明） |
| P1 + P2 合并基线（`736c694`） | ✅ 11/11 `.lua` 与本地 `736c694` 一致（`DEPLOY_SHA256_DIFF=0`） | ✅ `luac54 -p` **12/12** + `git diff --check` 0 + P1/P2 双阶段审查 **`APPROVE`** | ✅ **157/157**（+10 P2 用例） | ✅ **隔离 L4 验收通过**（2026-12-07 11:05–11:30，PID `29976`，`0` Lua/运行期/守恒错误；两项自然未触发异常子项保留 L1–L3） |

- **2026-12-07 11:05–11:30（UTC+8）统一隔离存档 L4 实机验收证据（PID `29976`）**：
  - **部署与隔离安全证明**：
    - 已部署脚本：11/11 `.lua` 文件与本地提交 `736c694` 逐文件 SHA-256 一致（`DEPLOY_SHA256_DIFF=0`）；L2 `luac54 -p` **12/12**；L3 `tests/run.lua` **157/157**；P1 与 P2 独立只读审查均 **`APPROVE`**。
    - 实机进程：`Palworld-Win64-Shipping.exe`（PID `29976`），隔离参数 `-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance"`。
    - 正式存档安全：核验 `%LOCALAPPDATA%\Pal\Saved\SaveGames` 下全部 **26 个** `Level.sav` 运行前后 SHA-256 完全一致（`CHANGED=0`）。
    - 归档日志：`.local/l4-p1p2-acceptance-UE4SS.log`（`1,069,320` 字节，含 `297` 条 `PalIndustrialController` 日志行，**`0` 条 `PalIndustrialController` Lua/运行期/守恒错误**；退出时 `orders-*.tsv` 均为空且清理干净）。
  - **实机直接观测并验证通过的 5 类 L4 场景**：
    1. **P1.1 持续维持与批次目标持久化 + 多页 UI（18 条目标 / 3 页）**：`goals-*.tsv` 完整往返读写 5 列持续维持目标（`[维持]`：`CopperIngot`、`WorldTreeIngot`、`MachineParts`）与 8 列批次目标（`[批次]`：`StainlessSteel ×100`、`MachineParts2 ×100`、`Bio_Coolant ×100 p1`），3 页翻页与渲染无控件重叠、0 Lua 错误。
    2. **P2.3 第三方 MOD 生态实机容错**：在同一真实隔离存档并存第三方 MOD（`PalSchema`、`WorldTreeDragonSuperEvolution`、`IntegratedStorage`），成功扫描、规划、派工、生产、自动收运并释放第三方配方/物品（`Bio_Coolant`、`StainlessSteel`、`WorldTreeOre`、`WorldTreeIngot`、`PalSphere_Ancient_2`）及 **MOD 扩展 Lv.10 帕鲁**（`焰煌 生火 Lv.10 spd=46710`、`缀夜星 手工作业 Lv.10 spd=8640`、`贝菈露洁 手工作业 Lv.10 spd=8640`、`融焰娘 手工作业 Lv.10 spd=19440`），全程 **0 错误**。
    3. **P2.1 重复生产、实绩吞吐与跨据点调拨交付**：
       - `11:07:57 -> 11:09:34`：野外远程下单 `StainlessSteel ×100`（`焰煌 Lv.10`）→ 自动入箱并完成交付核销（`1007/1007`，`done=1`）→ 自动解派。
       - `11:12:09 -> 11:14:42`：多波次生产第三方配方 `Bio_Coolant`（`×16`、`×3`、`×7`、`×1`），期间自动执行跨据点原料调拨 `IceOrgan`（`×3`、`×7`、`×1`）与 `PalFluid ×26` 并自动完成帕鲁派工与解派。
       - `11:19:01 -> 11:19:33` 与 `11:27:38 -> 11:28:26`：重复两轮 `MachineParts2 ×100`（`融焰娘 Lv.10`）→ `count=100` 自动入箱并完成核销（`5934/5934`，`done=1`）→ 自动解派（实机触发 P2.1 实绩吞吐 EMA 更新与 P2.2 可见页 ETA 提示）。
    4. **P2.4 共享工位与订单所有权冲突避让**：
       - `11:06:58`：检出玩家既有在制订单（`kind=external_takeover`，`actual=MachineParts`）并自动避让，未执行撤单。
       - `11:14:59`：玩家在游戏内覆写活跃 MOD 工位配方（`kind=recipe_changed`，`expected=Bio_Coolant`，`actual=PalSphere_Ancient_2`）→ fail-closed 锁定为 `Order marked for manual review (external recipe change)`，**严格 `0` 次调用 `cancelOrder` / `unassignWorker`**，玩家新配方毫发无损 → `11:16:11`：玩家确认核对并成功解锁恢复。
    5. **4 项实机卡顿平滑优化实测观测**：
       - 25 分钟活跃运行（`50` 次刷新）测得 `avgTotal=55ms`、`maxStnScan=33ms`（通过 `600s` TTL 彻底消除此前每 5 分钟出现的 `103–143ms` `stnScan` 尖峰）；`woodCollects=26`（约 `1 次/分`，较此前 `7.5 次/分` 下降约 `86%`）；实测命中自适应 `20s` 空闲轮询（`11:28:47 -> 11:29:07 -> 11:29:27 -> 11:29:47 -> 11:30:27`）；实测远征失败指数退避（`11:19:33 -> 11:20:34 (+61s) -> 11:22:34 (+120s) -> 11:26:48 (+254s)`），并在 `11:27:38` 提交新目标时干净重置退避。
  - **本次未自然触发的专项 L4 边界子项（严格如实说明）**：
    - 断电/低电量应急发电派工（`energyRatio < 0.25` 触发 `suit=4` 调度）与 `90s` 帕鲁停滞自愈升级未在这 25 分钟实机过程中自然触发（测试期间发电机持续供电且 Lv.10 帕鲁快速完成了订单）；该两项机制维持 **L1–L3 已验证通过（`157/157`）**，不虚报为 L4 已实测。

## 自治第一阶段 · 指定据点异地生产和成品交付补录（2026-12-06，UTC+8）

- 已部署的 11 个 Lua 脚本与 `efa40c2` 一致，沿用该提交的语法检查 12/12、自动化回归 136/136。冷启动命令行核对 `-UserDir=…\PalIndustrialP0Acceptance`。本轮未改动 MOD 代码。
- 第一笔，玩家位于野外，目标是给据点 `(325, -307)` 增加 10 个碳纤维。`22:50:07` 据点 `(292, -99)` 的现货调拨 ×1，`22:50:15` 该据点原版工位受理余量 ×9，`22:51:03` 成品入箱并跨据点调拨 ×9。控制台 10/10，目标库存 1 → 11。
- 第二笔，`22:53:40` 同一异地工位受理碳纤维 ×10 并派工融焰娘，`22:54:20` 成品入生产据点箱子并跨据点调拨 ×10，`22:54:28` 记录工位空闲解派。控制台显示指定据点 10/10，库存 11 → 21。该笔录入完整介绍视频，游戏生产等待已剪短。
- 冷启动补录前，曾在同一游戏进程内返回标题后再进入隔离世界时触发原生 `EXCEPTION_ACCESS_VIOLATION`，现有证据无法确定归因。两笔新订单的 `PalIndustrialController` 日志未见 Lua 执行错误。原始日志见本机 `.local/promo-full/reentry-crash-UE4SS.log` 与 `.local/promo-full/cross-base-UE4SS.log`。
- 本轮验证为野外操作、两据点执行和交付。视频里的木材 → 木炭 → 碳纤维取自 12 月 1 日隔离实机日志。两条成品目标同时缺两级前置并合批的示例取自自动化回归，未合并计作实机结果。正式存档目录内 10 个 `Level.sav` 的 SHA-256 与开拍前相同。
- 同一隔离存档补拍远征和面板。22:59:25 点击「立即派远征」，日志记录可用帕鲁或属性战力不足，已自动释放预选队伍。录制核对自动远征开关可启闭并恢复关闭，随后演示面板中英文切换、搜索碳纤维和帕鲁树晶矿的缺料详情。草原任务出发、自然完成和原版领奖见下方历史隔离验收。缺料触发自动远征未做专项实机闭环验证。

## 自治第一阶段 · 需用工位残留手动产出自动清障与 P0 终版 L4 实机验收（2026-12-06，UTC+8）

针对「活跃目标必需工位残留手动产出（`canTransportOut == false`）阻塞远程续产及状态提示被掩盖」问题完成源码修复与 P0 终版 L1–L4 闭环验证：

- **源码修复（`PalIndustrialController/Scripts/main.lua`、`industrial_planner.lua`）**：
  - `main.lua`：新增 `neededStationsForActiveGoals`（尊重 `disabledStations`、基于上一轮 `goalDiagnostics` 过滤活跃未达标目标、识别同物品产出并执行最多 4 跳的缺料门控前置 BFS）、`syncStationCollectBlocked`（同时接入 `advancePreview`）、按 `failCode` 过滤的 `stationCollectBlocked` 锁存（避免对 `queue` / `access` / `holdsStock` 暂态误锁 120 秒）、`candidateStatus` 阻塞产出识别，以及 `buildTraceForCode` 对 `delivery_stall` 的明细透出；使活跃目标所需工位残留的手动产出可在确保守恒的前提下自动清障入箱。
  - `industrial_planner.lua`：在 `orderStatus`、`planItem`、`M.next` 与 `M.nextForGoals` 间共享 `stationDeliveryStall` 与 `findOutputStallForItem`，避免满箱或未收运的手动产出被健康状态的 `"delivery"` / `"queue"` 掩盖。

| 级别 | 状态与证据 |
| --- | --- |
| L1 代码落盘 | 修改已持久化于 `PalIndustrialController/Scripts/main.lua`、`PalIndustrialController/Scripts/industrial_planner.lua` 及 `tests/run.lua`（延续 11 个核心 Lua 脚本部署体系）。 |
| L2 静态与独立审查 | `.local\lua54\native\luac54.exe -p` **12/12** 通过，`git diff --check` 退出码 0；独立只读 `team-reviewer` 复审给出 **`APPROVE`**（已修复全部 2 P1 + 2 P2 + 3 P3 审查意见）。 |
| L3 自动化回归 | `.local\lua54\native\lua54.exe tests/run.lua` **136/136** 全部通过。 |
| L4 隔离实机（PID `32584`） | ✅ **P0 核心闭环实机通过**（固定隔离参数 `-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance" -windowed`，**0 Lua 错误、0 守恒异常**）：<br>• `19:55:32.928`：活跃目标 `PalUpgradeStone2` 所需的粉碎机 `3dda672e...` 自动将残留手动产出 `Pal_crystal_S ×185`（`canTransportOut == false`）收运至同据点箱子（`dcfb759b...`）。<br>• `19:55:32.943`：15 ms 后在野外（`playerCamp=nil`）远程确认在 `3dda672e...` 提交 `PalUpgradeStone1_2 ×10` 并自动派工 `佩克龙`（浇水 Lv.3）。<br>• `19:56:05.091`：自动收运 `PalUpgradeStone2 ×10` 入箱，完成交付核销（`38 -> 48`，`completed=1`）并释放 `佩克龙`（`station_idle`）。<br>⏳ **仍待补充的边缘 L4 验证项**：农田全周期作物、牧场在岗掉落、三据点零原矿到成品全链，以及 `RegisterLoadMapPreHook` 切图重载恢复。 |

## 自治第一阶段 · 远程据点材料作用域修复与 L4 隔离实机验收（2026-12-06，UTC+8）

在隔离实机验收中定位并修复了**野外 / 空据点远程生产判定失败（Bug #2）**，并完成同步撤单、成品自动入箱、优先级调度与野外远程闭环的 L1–L4 隔离验证：

- **根因定位（Bug #2 — 空据点 / 野外远程生产）**：
  - 实机 L4 日志确认原版 `UPalUIConvertItemModel`（`CalcMaxProductableNum()` / `CanStartProduction()`）通过本地玩家的 `UPalInsideBaseCampCheckComponent::NowInsideBaseCampID`（`Pal.hpp:12650, 25124-25137`）读取据点库存，而非读取 `factory:GetBaseCampIdBelongTo()`，导致玩家处于野外（`playerCamp == nil`）时出现 `原版判定缺少材料`，或当 `playerCamp ~= station.camp` 时按玩家当前据点库存错误钳制批量。
- **源码修复（`PalIndustrialController/Scripts/industrial_game.lua`、`main.lua`）**：
  - 在 GameThread 同步执行远程 `M.startOrder` 期间，临时将本地玩家的 `NowInsideBaseCampID` 作用域切换为 `factory:GetBaseCampIdBelongTo()`，执行双重回读校验（`NowInsideBaseCampID` + `GetInsideBaseCampID()`），并提供骑乘/载具玩家回退（`GetDefaultPlayerCharacter`，`Pal.hpp:13114` / `UPalUtility::GetPlayerCharacter`，`Pal.hpp:38067`）；当有效 Pawn/组件作用域切换失败时 fail-closed 拦截请求，并在每一条返回与错误路径通过无条件 `pcall` 恢复原始状态（含 `{0,0,0,0}` 野外态）且不触发进入/离开据点委托。
  - 在 `main.lua` / `industrial_game.lua` 增加防刷屏 `Plan idle` 与本地/远程 `declined before request` 诊断日志。

| 级别 | 状态与证据 |
| --- | --- |
| L1 代码与部署 | 修改已持久化于 `industrial_game.lua`、`main.lua`、`tests/run.lua`（连同前序 P0.1–P0.5 及 `cancelOrder` / `remoteDispatch` 改动）；全部 11 个 Lua 脚本已部署至 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts`（`DEPLOY_LUA=11`，`DEPLOY_SHA256_DIFF=0`；`v0.7.0` 备份保留于 `%LOCALAPPDATA%\Temp\PalIndustrial-P0L4-Backup-20261206`，正式存档 `7929F8BA...` 未触碰）。 |
| L2 静态与独立审查 | `.local\lua54\native\luac54.exe -p` **12/12** 通过，`git diff --check` 退出码 0；独立只读 `team-reviewer` 审查给出 **`APPROVE`**（0 P0 / 0 P1；P2/P3 加固已落盘并复验）。 |
| L3 自动化回归 | `.local\lua54\native\lua54.exe tests/run.lua` **135/135** 全部通过（新增远程 `NowInsideBaseCampID` 作用域切换、骑乘回退、异常路径恢复及 fail-closed 专项回归）。 |
| L4 隔离实机（PID `4204` & `33560`） | ✅ **核心闭环已通过**（固定隔离参数 `-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance" -windowed`，全程 **0 Lua 错误**）：<br>• **野外（`playerCamp=nil`）远程生产与端到端闭环通过**：`19:21:00` `Thermal_Core ×10`（`76 -> 86`，`completed=1`）与 `19:21:36` `MachineParts2 ×10`（`5724 -> 5734`，`completed=1`）均在 `playerCamp=nil` 下于 `productionCamp=7ef24955...`（`station=0e456102...`）远程受理、自动派工帕鲁（`融焰娘` / `兔绣袖`）、自动收运成品入箱（`Station output collected to chest`）、核销交付（`Delivery inferred`）并释放帕鲁（`station_idle`）。<br>• **成品自动入箱（`collectStationOutput`）通过**：已验证制造设备（`Thermal_Core ×10`、`MachineParts2 ×10`、`MachineParts2 ×9`、`MachineParts2 ×1`、`StainlessSteel ×1`）与伐木场（`Wood ×8485` 及连续采集收获），并严格尊重手动产出的 `canTransportOut == false`（如粉碎机 `PalUpgradeStone2` 安全保留不误收）。<br>• **取消目标同步撤单（`Cancel_ServerInternal`）通过**：`18:30:06` 实测确认 `Pal auto-dispatch released 融焰娘 (goal_cancelled)` 与 `Cancelled native station order on goal removal: station=abea045e... recipe=AIcore (cancelled)`。<br>• **每目标优先级通过**：`p1` 优先级切换正常持久化并按优先级调度。<br>⏳ **本轮未专门执行的 L4 项目**：农田全周期作物与牧场在岗掉落派工、三据点零原矿到成品全链、以及 `RegisterLoadMapPreHook` 切图重载恢复（仍待全矩阵 L4 补充验证）。 |

## 自治第一阶段 · P0.1–P0.5 源码闭环与对抗审查复验（2026-12-05，UTC+8）

Codex 达到用量上限后，Antigravity（Gemini 4 Neon + `gemini-dev-team`）接手自治第一阶段（P0.1–P0.5）并对照 `CXXHeaderDump/Pal.hpp` 与 `Pal_enums.hpp` 核验全部 SDK 签名，在 `industrial_config.lua`、`industrial_game.lua`、`industrial_planner.lua`、`industrial_goal.lua`、`industrial_workforce.lua`、`industrial_workforce_opt.lua` 与 `main.lua` 补齐剩余核心实现及两项 `v0.7.0` 用户反馈修复：

- **P0.1/P0.3 成品自动入箱与跨据点物流加固**：`startOrder` 保持 `persist -> transport -> submit` 并以 `pcall` 保护 `UpdateProductSetting_TransportToStorage(true)`、记录 `station.canTransportOut`；`rankedContainers` 按「同物未满堆叠 > 无过滤空箱 > 有过滤空箱」排序且守卫容器有效性；新增严格守恒型 `collectStationOutput`（核验 `journal.holdsStock` 防同据点基线污染，区分 RPC 前暂态错误与 RPC 后守恒异常）；`collectReadyOutputs` 自动收运设备与采集点产出并在同轮 `reconcileDeliveries` 核销，0/0 退避 120 秒交还原版搬运，尊重 `canTransportOut == false` 与 `disabledStations`，守恒异常 fail-closed 锁定 `collect_unconfirmed` 且不被二次核销覆盖；规划选址加入 `campSuitabilityPower` 加权与少调拨次数/少缺料优先。
- **P0.2 原材料统一获取（采集/多产物/农田/牧场/远征）**：`readGatherers` 读取 `ProductItemModel` 产槽与 `PalMapObjectMultiProductModel`，新增 `readFarms`（`PalMapObjectFarmBlockV2Model` + `GetFarmCropDataTableAccess` 映射与 `FarmBlockV2_Potato` 防误判生火）与 `readRanches`（`PalMapObjectMonsterFarmModel` + 仅在 `IsAssigned()` 为真时读取 `SpawnItemInfoPerAction.StaticItemId`）并同步 `createPreviewStepper`；`industrial_workforce.lua` 新增 `ranchDrops` / `ranchDropsFor` / `ranchSupplyItems` / `campSuitabilityPower`；生长中农田（`cropState == 3`）、牧场与已启用自动远征纳入健康 `phase = "materials"` 原料来源（未选作物 `cropState == 1` 保持阻塞），`runExpeditionCycle` 将生长中农田与牧场计入本地 `gatherableSet`。
- **P0.4 多层/跨范围前置合批与下游共享库存软预留**：`sharedDemand` 扩展至多层单瓶颈依赖链（含 `ancestorMaterials` 保护），默认支持全局 `*` 与据点目标跨范围合批、`crossScopeBatch = true`（远程开启时）支持不同据点目标共用同设备同配方前置批次；`recordArbitration` 支持 4 参 `sharedGoalIds` 清零同批所有目标跳过计数；`nextForGoals` 新增单轮次分层 `softReserve`（保护推进中或等待可达在途前置的高优先级/防饥饿目标已备齐直属原料，硬阻塞/暂停/完工目标不占预留，防饥饿阈值仍可优先轮转）。
- **P0.5 全局优先级派工、搬运帕鲁保护与瓶颈重分配**：接入 `stationPriorities` / `materialPriorities` 派工排序；存在待搬成品（`outputCount > 0`）时保护据点最后 1 只真正空闲搬运帕鲁（排除发电/冷却/牧场关键基建与牧场在岗帕鲁）；支持农田阶段派工与 `farm_growing` / `suit_changed` 自动释放、牧场空位匹配掉落派工与 `material_satisfied` 释放；支持过驻留期（`dwellSeconds`）的 MOD 托管采集/农田帕鲁向紧急生产瓶颈安全释放（`reallocated_to_bottleneck`，与 `pickBestPal` 资格严格一致，不触碰玩家固定岗位或破坏搬运保护）。
- **用户反馈两项 v0.7.0 修复（取消同步撤单 + 跨据点远程调度默认开启）**：
  - **取消目标同步撤单**：`industrial_game.lua` 新增 `game.cancelOrder`（基于已核验 `UPalMapObjectConvertItemModel::Cancel_ServerInternal(const int32 RequestPlayerId)`，`Pal.hpp:26894`），带房主权限、存活 `registeredCamp`、非销毁、据点归属与 `expectedRecipeId` 校验；`main.lua` `goalRemove` 接入 `cancelOrphanedOrdersForRemovedGoal`，取消目标时撤销不再被剩余活跃目标共用的直属与上游 MOD 订单（不触碰共用订单、`manual == true` 订单及已完工 `completed` 批次删除，保留未确认 `not rec.seen` 账本，并在 `saveJournal()` 失败时 fail-closed），同步释放 MOD 托管制造及独占原料采集帕鲁并更新快照/账本。
  - **全公会跨据点远程调度默认开启**：`industrial_config.lua` 在单机/房主权威端将 `remoteDispatch` 默认开启为 `true`（无缝升级含 `experimentalRemoteDispatch\t0` 的 `v0.7.0` `config-*.tsv`，显式 `remoteDispatch\t0` 即使存在旧 `experimentalRemoteDispatch\t1` 也严格关闭；`experimentalAutoExpedition` 保持默认 `false`）；站在空据点（无材料/无工作台）或据点外（`currentCamp == nil`）选择全局 `*` 目标时可立即启动跨据点调拨与远程生产；未加载远程设备继续由 `CanStartProduction() == 2` 安全拦截并在到达时自动重试。

| 级别 | 状态与证据 |
| --- | --- |
| L1 代码落盘 | 全部修改已持久化于工作树（`industrial_config.lua`、`industrial_game.lua`、`industrial_planner.lua`、`industrial_goal.lua`、`industrial_workforce.lua`、`industrial_workforce_opt.lua`、`main.lua`、`tests/run.lua`）；`remoteDispatch = true`（单机/房主权威默认开启），`experimentalAutoExpedition` 保持默认 `false`；尚未部署至游戏 MOD 目录（待阶段末用户协作隔离验收时部署）。 |
| L2 静态与独立审查 | `.local\lua54\native\luac54.exe -p` 校验 **12/12**（0 错误），`git diff --check` 退出码 0；0 禁用崩溃接口（`ForEachRow`、`TargetContainer.SlotArray`、`WorkerDirector.CharacterContainer` 槽位句柄）；0 Lua 协程；全部新增 SDK 符号已在 `CXXHeaderDump/Pal.hpp` 与 `Pal_enums.hpp` 核验；独立只读审查员 `team-reviewer` 对 P0.1–P0.5（首轮 16 项修复后）及本轮两项修复（4 项修复后）复审均给出 **`APPROVE`**（0 P0 / 0 P1 / 0 P2）。 |
| L3 自动化回归 | `.local\lua54\native\lua54.exe tests/run.lua` **134/134** 全部通过（0 失败，含新增 15 项 P0.1–P0.5 及审查修复回归 + 3 项 `cancelOrder`、`goalRemove` 与空据点/野外默认 `remoteDispatch` 专项回归）。 |
| L4 隔离实机 | ⏳ **尚未执行实机验证**，按约定留待阶段末与用户协作在隔离参数 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"` 下集中实测，待验收 8 项核心检查点：1）成品自动入箱与过滤箱优先规则；2）同据点多炉并发的 `holdsStock` 基线保护与 `collect_unconfirmed` 守恒锁；3）农田全周期（选种/生长/收获）与牧场在岗掉落采集；4）搬运帕鲁保护与过驻留期瓶颈重分配；5）三据点协作与零原矿到成品全链；6）全程零崩溃及 `RegisterLoadMapPreHook` 切图重载恢复；7）在目标控制台取消在制订单并通过 `Cancel_ServerInternal` 同步撤单与释放帕鲁；8）加载升级后的 `v0.7.0` 配置从空据点或野外发起全局 `*` 任务并触发跨据点调度。 |

## 自治第一阶段 · 每目标优先级（2026-12-05，UTC+8）

优先级按据点与物品组成的目标 ID 保存，暂停状态可编辑。调度先检查已经达到防饥饿阈值的可执行目标，再比较优先级和缺料紧迫度。目标数量、已完成状态和原版订单的状态继续按原规则处理。

读取旧目标档时默认使用普通优先级，目标档中的显式高、低优先级分别使用 `p1`、`p-1` 后缀。旧公开版 v0.7.0 会因后缀拒读相应目标文件并暂停补货。非法后缀继续触发配置损坏保护。

| 级别 | 状态 |
| --- | --- |
| L1 | 优先级已接入 `industrial_goal.lua`、`industrial_planner.lua`、`main.lua`、`industrial_panel.lua` 和 `industrial_i18n.lua`。 |
| L2 | Lua 语法 12/12，独立审查通过。控制台复用已有按键控件与输入路径。 |
| L3 | 引入优先级后 Lua 5.4 回归 115/115。覆盖同物品不同据点、各档排序与防饥饿、旧格式、损坏拒读、双语按钮、暂停时持久化、保存失败回滚及目标改量。 |
| L4 | 优先级尚未实机验证，留待阶段末隔离验收。 |

## 自治第一阶段 · 共用前置材料合批（2026-12-05，UTC+8）

规划器为同一交付范围内的不同最终物品合并直接前置生产。两条现有规划都须独立选中同一设备和配方，且生产据点就是该前置材料的消费据点。其他下游投入须在当地备齐，合批所需原料与这些投入须分开。系统先加总没有取整的净缺口，再按原版配方产量取整。批量受设备可用材料、公会及据点库存保底、正常批量配置和底层原版预检共同约束。

执行继续使用现有写盘、原版派单和入库核验流程。发现前置材料已有在途数量时，保留原有单目标规划规则。当下游所需物料仍在原版队列或设备产出槽时，下游继续等待。

本轮后续修正了多个目标各自抵扣同一份实际库存导致的少排产。合批先累加直接需求，再只扣一次共同可用库存，最后执行配方取整和原有上限约束。

| 级别 | 状态 |
| --- | --- |
| L1 | 候选已落盘于 `industrial_planner.lua` 和 `tests/run.lua`。游戏安装目录未部署本轮候选。 |
| L2 | Lua 语法 12/12，`git diff --check` 和独立审查通过。此增量使用现有 Lua 接口。 |
| L3 | Lua 5.4 回归 111/111。新用例覆盖库存和批量上限、交付与消费范围、配方不一致、其他投入不足及原版在途产物。主入口模拟中，钉子和砖块各缺 4 个锭，系统先写一条账本，再调用一次原版下单接口，安排 3 批共 9 个锭。模拟入箱核验后，钉子和砖块依次使用同一批锭，期间未追加冶炼订单。 |
| L4 | 本次合批增量未实机验证，留待阶段末隔离验收。 |

## 自治第一阶段 · 多目标仲裁（2026-12-05，UTC+8）

统一规划器继续按紧迫度排序，并记录每条目标实际可执行却未被安排的轮次。四次后在下一次具备执行条件时优先安排等待最长的目标。设备排队、成品待入库和暂时缺料期间不增加计数。更新目标数量、暂停或取消目标后清除计数。仅权威调度轮次更新计数，库存预览和界面绘制可读取计数。

此改动作用于下一次可执行动作的选择。当前原生订单占用、库存保底、可用库存和批量规则均参与原有可执行性判断。共享原料的跨目标配额、批次合并和长期竞争实机仍在当前阶段的验收范围内。

本轮按用户约定先完成源码、静态检查、独立审查和自动化回归。实机集中在阶段末由用户协作。后续复验优先检查未结束的原版队列和产出槽，确认成品入箱后继续调拨，再执行共享设施竞争和零原矿生产场景。

| 级别 | 状态 |
| --- | --- |
| L1 | 候选已落盘于 `industrial_goal.lua`、`industrial_planner.lua`、`main.lua` 和 `tests/run.lua`。 |
| L2 | Lua 语法 12/12，独立审查通过。此增量沿用现有 Lua 规划与目标接口。 |
| L3 | Lua 5.4 回归 106/106。新增用例覆盖四次可执行机会、共享设备忙碌与计数保留、原有优先级、库存预留与批量、预览纯读及目标编辑后的计数清理。 |
| L4 | 本次仲裁增量未实机验证。 |

## 自治第一阶段 · 远程执行保护（2026-12-04，UTC+8）

| 级别 | 状态与证据 |
| --- | --- |
| L1 代码与部署 | 基线 `2b40444`。修改 `industrial_game.lua`、`industrial_goal.lua`、`main.lua`、`tests/run.lua`。远程保护候选首次加载前 11 个部署脚本与当时工作树逐文件 SHA-256 一致。原生场景使用隔离测试副本中的输入与取证辅助代码。告警增量复验版的另外 10 个脚本与最终工作树一致。 |
| L2 静态与独立审查 | `luac54 -p` 12/12，`git diff --check` 通过，独立审查通过。已有原生接口核对见 `Engine.hpp:8008`、`Pal.hpp:26783–26789,26882–26893,27960–27961,30379,35969–35979` 及 `Pal_enums.hpp:5490–5497`。原版预检返回 `2` 表示具体模型不存在，玩家所在地理据点不能用来推断设备是否加载。 |
| L3 自动化回归 | Lua 5.4 通过 103/103。扩展了权限、设备注册、原版预检和双端调拨模拟。运行入口回归覆盖到场后重试、生产异常及远程调拨异常，两个写入异常场景均确认账本人工标记可重载，重载后没有重复提交。成品滞留回归覆盖 89 秒无告警、90 秒红色告警、部分入箱重置及全部入箱后核销。 |
| L4 隔离实机 | 部分通过。PID `35384`、`-UserDir=…\PalIndustrialP0Acceptance`、原版游戏 `v1.0.5.102999`，测试 MOD 记录加载 `v0.7.0` 和 GameThread 心跳。对照启动移除 `IntegratedStorage` 后核对日志未加载该 MOD。其余用户 MOD 仍随游戏加载。本项目该运行无 Lua 错误，其他 MOD 有启动期 traceback。已实测远程队列接受、跨据点实物调拨、派工请求及队列清空，自动成品入箱未通过。 |

### 原版执行与库存证据

- 对照运行使用三处据点，A `(292, -99)`、B `(233, -515)`、C `(325, -307)`。三个据点共 25 个可读取仓库、15 台生产设施。带远程开关的配置只在临时测试 MOD 中使用，测试驱动通过现有控制台提交入口选定真实物品、数量和交付据点。
- **布料**。23:10:04，玩家在 A，B 的实体可见设备 `2b43b3c5470ce3752c434ebe38ce673a` 原版队列接受 `Cloth ×1`。开启隔离帕鲁调度后，23:11:15 发出薇莉塔派工，23:11:31 队列清空并记录释放。玩家随后到 B，原版设备显示布料 `1/1`，控制台显示成品等待搬运，B 仓库仍为 0，未记交付。
- **木材**。23:10:43，玩家仍在 A，原版容器请求完成 B→C `Wood ×1`，双端差值通过。对照库存 B `27161→27160`、C `0→1`，C 木材测试目标记已完成。
- **碳纤维**。23:13:07，玩家在 B，C 的 `CarbonFiber ×2` 目标先收到 A 的 1 个余量。23:13:15，剩余批次由 A 的 `0e456102492bbe8a12505da1e91757ce` 原版设备受理，同时发出融焰娘派工。23:13:31 队列清空并记录释放。C 进度仍为 `1/2`，新产出尚未入箱及交付。该试验由 A、C 两个据点投入物资和仓储，B 为玩家所在据点。
- **性能和限制**。对照首开窗 `5 ms`、预览 `104 ms`，该运行有 10 条活跃刷新计时 `42–72 ms`，快照 `9–53 ms`。v0.7.0 报告为首开窗 `1 ms`、活动刷新 `50–59 ms`。本次执行负载和 MOD 组合有差异，未得出性能同比结论。已证实实体可用时异地接单。实体不在场时的原版推进、自动入箱和 100 个 AI 核心端到端场景仍待验收。
- **重启证据与环境恢复**。前一隔离会话暂停后保存，四个目标与两笔在途生产的临时档案及备份共 8 个文件与重启前哈希一致。随后观察到的加载进入了正式路径的 `7929…` 世界，无法用作隔离重启验收。临时 MOD 为该档案写入了配置、目标及兼容目标文件，这些文件仅位于临时 MOD 目录。对应工业日志只有加载和预览，该临时档案没有生产账本。12 月 5 日已移出临时 MOD，恢复正式 MOD 启用文件与 IntegratedStorage。两个恢复文件及 `mods.txt` SHA-256 与恢复依据一致。原始证据归档在 `%LOCALAPPDATA%/Temp/PalIndustrial-RemoteQA-20261204-230227/`。

### 路线验收状态

下表同时引用正式版及此前候选的历史证据，本轮的隔离试验另行记录。公开竞品对照见[竞品能力矩阵](COMPETITIVE_MATRIX.md)。

| 场景 | 当前状态 |
| --- | --- |
| 1. 三个以上据点完成一个目标 | 自动化测试通过。完整隔离实机链待验收。 |
| 2. 玩家异地派单 | 部分实机验证。两个异地原版订单确认入队，未加载设施和产物自动入箱待验收。 |
| 3. 零原矿到最终产品 | 部分实机验证。已有递归冶炼/制作案例，零库存、连续采矿后入箱的全链待验收。 |
| 4. 多目标竞争相同材料 | 自动化测试通过。长期竞争公平性与实际冲突仲裁待验收。 |
| 5. 任务共享中间产物 | 同范围、同据点及同设备配方的直接前置生产支持合批。多层合批、下游配额和隔离实机待完成。 |
| 6. 自动派工与完工释放 | 部分实机验证。本轮两台设备有异地派工请求、队列清空及释放日志。原版人员身份和关键岗位保护待逐项核验。 |
| 7. 设施损坏后重规划 | 已实现部分重新选择和待核验保护，设施毁损实机待测。 |
| 8. 瓶颈识别与修复 | 缺料及设备阻塞诊断有回归和部分实机证据。完整因果链和可审计的自动修复仍缺失。 |
| 9. 重启后订单恢复 | 部分实机验证。目标和待核验账本可恢复，重启后正常接续远程生产待测。 |
| 10. 调拨中断及资源核验 | 部分实机验证。两个正常异地调拨达成双端核验，中断及重启后的守恒仍待实机验证。 |
| 11. 自动远征获取缺料 | 部分实机验证。已有指定任务派遣、自然完成和手动领奖记录。按缺料自动匹配后回补的全链待测。 |
| 12. 持续库存防超产 | 旧目标库存阈值与部分批量保护有回归。新持续库存目标的完整交互和真实消耗防超产待实现。 |
| 13. 新增帕鲁 MOD 自动识别 | 通用读取有自动化覆盖。指定第三方帕鲁扩展的独立验收待做。 |
| 14. 新增配方与设备适配 | 动态配方发现有自动化覆盖。第三方配方、设备及非标准接口待验收。 |
| 15. 与工业 MOD 的控制冲突 | 现有派工冲突降级有回归。共享订单和设备所有权冲突检测仍缺失。 |
| 16. 模拟前后游戏状态一致 | 只读快照有回归。基于设备、库存与产能的完整生产模拟未实现。 |
| 17. 长时间后台运行 | 短时实机及 GameThread 调度回归通过，长时性能与稳定性待测。 |
| 18. 暂停、取消、接管后的释放 | 部分实机验证，已覆盖暂停恢复与人工接管。多目标取消、设备与劳动力的完整释放仍待验收。 |

## v0.7.0 正式版验证报告（2026-12-04，UTC+8）

| 级别 | 状态 | 精确证据 |
| --- | --- | --- |
| **L1 代码与部署** | ✅ 已完成 | 11 个纯核心 Lua 模块（`PalIndustrialController/Scripts/`，永久精简移除 6 个旧 7 页模块共 `-3,050+` 行）已持久化并部署至游戏 MOD 目录（`DEPLOY_SHA256_DIFF=0`，0 处 `coroutine` 用法）。 |
| **L2 静态与独立审查** | ✅ 已通过 | `luac54 -p` 校验 **12/12**（0 错误）；0 禁用原生崩溃接口（`ForEachRow`、`TargetContainer.SlotArray`、`WorkerDirector.CharacterContainer`）；独立只读审查员（`team-reviewer`）全部审计均给出 **`APPROVE`** 闭环。 |
| **L3 自动化测试** | ✅ 99/99 通过 | `lua54 tests/run.lua` **99/99 通过**（0 失败），包含完整 GameThread hook 模式集成测试套件，实证在 GameThread 模式下对 `RegisterKeyBind` / `LoopAsync` / `ExecuteWithDelay` / `ExecuteInGameThread` **0 次调用**。 |
| **L4 隔离实机（PID `3040`）** | ✅ 已通过 | 使用固定隔离参数 `-UserDir="%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance"` 实测：`UE4SS.log` 确认 `Input/timer driver: GameThread TickWorldHUDs hook (single-threaded)` 与 `TickWorldHUDs active (keysArmed=true)`；首次冷 `F10` 开窗 `Panel opened elapsed=1.0 ms`、`Inventory preview elapsed=229.0 ms cpu=85.0 ms slices=14 slowest=8.0 ms`、冷绘制 `Draw timings=25.0 ms`；`22:10:05–22:10:19` 连续 20+ 次快速连按 `F10` 开关（`Panel opened elapsed=11–24 ms`，周期 `22 ms`；`Inventory preview cpu=10–12 ms slices=2 slowest=6.0 ms`）**0 崩溃、0 Lua 报错**；`22:11:44–22:12:56` 实机完成一键核对解锁、受理 `AIcore ×76` 并自动派遣 `融焰娘`（手工作业 Lv.10），活跃期 `Refresh timings total=50–59 ms`（`snap=12–34 ms`，较此前 `211–329 ms` 大幅收敛）。维护者已确认实机流畅度并批准 `v0.7.0` 官方 GitHub 开源发布。（注：未完整实机闭环的 `experimentalRemoteDispatch` 与 `experimentalAutoExpedition` 保持默认关闭。） |

存档验收日志中的启动标识为 `v0.7.0-rc.2`。正式包启动标识为 `v0.7.0`。原版背包切页的无 MOD 对照仍待验证。

### v0.7.0 关键实机验证指标汇总（2026-12-04，PID `3040`）

| 实机场景 / 指标 | 实测观测结果 |
| --- | --- |
| 运行时驱动确认 | `Input/timer driver: GameThread TickWorldHUDs hook (single-threaded)`，`TickWorldHUDs active (keysArmed=true)` |
| 首次冷 `F10` 开窗 | `Panel opened elapsed=1.0 ms`；`Inventory preview elapsed=229.0 ms cpu=85.0 ms slices=14 slowest=8.0 ms`；冷 `Draw timings=25.0 ms` |
| 连续 20+ 次快速连按 `F10`（`22:10:05–22:10:19`） | `Panel opened elapsed=11–24 ms`（周期 `22 ms`）；`Inventory preview cpu=10–12 ms slices=2 slowest=6.0 ms`；**0 崩溃、0 Lua 错误** |
| 活跃自动化与一键核对（`22:11:44–22:12:56`） | 成功确认挂起核对、受理 `AIcore ×76` 并自动派遣 `融焰娘`（手工作业 Lv.10）；活跃刷新 `Refresh timings total=50–59 ms`（`snap=12–34 ms`） |
| 保持默认关闭的实验特性 | 实验性远程派单（`experimentalRemoteDispatch`）与自动远征（`experimentalAutoExpedition`）默认 `false` |

---

## 生产目标候选版（2026-12-01/02，UTC+8）

| 级别 | 结果 |
| --- | --- |
| L1 代码与部署 | 本地候选版 `v0.7.0-rc.2`（基于 `95f4604` 演进），经第一性原理架构精简收敛为 **11 个纯核心 Lua 模块**（`PalIndustrialController/Scripts/`）+ `tests/run.lua`（已永久删除 6 个旧模块并精简 3,050+ 行冗余代码）。在单屏精简版基础上，于 `2026-12-01/02` 完成**热键改版（`Ctrl+F10` → 裸 `F10`，消除幻兽帕鲁 `Ctrl` 翻滚冲突）及 7 项实机 UX 优化**：1）卡片 1 实时远征帕鲁状态与 `FDateTime` 倒计时/进度；2）裸 `F10` 开关面板；3）据点游戏内地图坐标 `(X, Y)`；4）红（`error`）/ 琥珀（`warn`）告警严格分级与 `(code, itemId)` 去重；5）点击 `canReview` 告警行直达 3 行就地核对弹窗并支持一键「✓ 已核对 · 解锁并继续运行」（原子 fail-closed 回滚）；6）纯 Lua `isSearchBoxActive()` 驱动 `Space`（`50 ms`）纯内存即时过滤（已移除原 `LoopAsync(300)` 轮询并恢复 `LoopAsync(8000)` + 单帧画布缓存，不覆写输入法且不触发 `game.snapshot()`）；7）6 级 UTF-8 容错模糊搜索。随后于 `2026-12-02` 在源码树追加**开窗卡顿修复候选**（`showLoading` 轻量占位窗 + 约 `5 ms` 软预算协程分片预览 `previewScan` / `displayOnly`，该候选尚仅在源码树落盘，**未部署至游戏目录、未独立审查、未实机验证**）。 |
| L2 静态检查 | `luac54 -p` **12/12**（11 个核心脚本 + `tests/run.lua`，0 错误）；0 处对已删模块的悬空引用；0 禁用原生崩溃接口（`ForEachRow`、`TargetContainer.SlotArray`、`WorkerDirector.CharacterContainer`）；本批及前序全部 SDK 符号（含 `AssignedInfo.RepInfoArray`、`GetCharacterIDFromTribeID`、`GetTeamMissionName`、`Subtract_DateTimeDateTime`、`GetTotalSeconds`、`Now`、`UPalBaseCampModel` 变换、`GetDisplayNickName`、`GetDatabaseCharacterParameter`、`GetLocalizedCharacterName`、`GetMapObjectName`、`BaseCampIdBelongTo` 等）均已在 `Pal.hpp`、`CoreUObject.hpp`、`Engine.hpp` 与 `Pal_enums.hpp` 核验。 |
| L3 自动化 | `lua54 tests/run.lua` **88/88 通过**（0 失败），覆盖旧 `config-*.tsv` 兼容、批次持久化与下游释放、就地弹窗与纯单屏顶栏，以及上述 7 项实机 UX 优化与裸 `F10` / 6 级模糊搜索 / 实时远征倒计时和红/琥珀分级告警回归（注：`2026-12-02` 分片预览与占位窗主入口路径尚待补齐专项回归与独立审查）。 |
| L4 隔离实机 | 使用固定 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`：`01`–`08`（`17:10–18:02`）早于 UX 补丁与单屏重构；重构后单屏构建在 `01-streamlined-live-UE4SS.log`（`23:01–23:06`）与 `02-card1-and-exp-live-UE4SS.log`（`23:32–23:42`）已实机验证 0 Lua 报错、0 崩溃、中文帕鲁名（`熔焰娘` / `花丽娜`）及 `MachineParts ×10` 增量批次交付；**最新 7 项 UX 补丁（裸 `F10`、据点坐标 `(X, Y)`、卡片 1 远征倒计时/帕鲁、红/琥珀分级、一键核对解锁弹窗、输入法空格即时搜索、6 级容错模糊搜索）、`2026-12-02` 分片预览开窗候选及前序连续采集/纯外部自动远征/矿石全链路均 ⏳ 待实机验证**。 |

- **开窗及直单**。17 个脚本部署哈希一致。核实 PID `30544` 使用固定隔离参数，17:11:18 日志加载 `v0.7.0-rc.2`，17:12:59 首次手动扫描 202 ms、3 个据点、24 个仓库、14 台设备，库存完整。维护者选中钉子并提交 309 的全局库存目标。17:17:53 原版接受 `MachineParts ×1`，系统指派手工作业 Lv.10 的帕鲁。17:18:46 依据设施和库存确认入库，账本清空。该阶段未发现 MOD Lua 报错。日志归档在 `%LOCALAPPDATA%\Temp\PalIndustrial-GoalLive-20261201-171054\01-direct-production-UE4SS.log`。
- **重复提交**。维护者将同一钉子目标提高到 314 并重复操作。目标文件保留一个条目；17:21:22 原版接受一批 `MachineParts`，账本记录一批五件、基准库存 313，17:21:59 确认交付并清空。该轮只观察到一条原版接单记录。日志归档为同目录 `02-duplicate-production-UE4SS.log`。
- **单层前置续产**。建立金属锭 314 的库存预留前产生过一笔 313 批的金属锭补货，已确认交付。钉子目标设为 319 后，17:27:36 接受金属锭前置订单一批，17:28:07 确认入库，同秒接受钉子订单一批。两级订单分别由具有生火和手工作业适应性的帕鲁执行，17:28:31 确认钉子入库、账本清空。同目录日志 `03-single-layer-UE4SS.log`。
- **调拨与续产**。17:38:55 从另一据点调拨木材 1，当前据点由 3594 达到 3595。17:40:09 为木板前置只调拨所需木材 10。调拨后暂停，恢复时留用已调入材料，17:42:15 接受一批木板、17:42:47 入库。另一次 17:44:09 原版接受木板 20，17:44:14 通过关闭自动派工释放在岗帕鲁，账本仍留有原来一笔订单，17:44:39 确认交付并清空，无重复下单。快速刷新 10 次，日志记录一次 156 ms 的实际扫描。日志 `04-transfer-and-recovery-UE4SS.log`。
- **缺设施仍可保存**。搜索并选中库存为零的神秘木板，保存目标 1。目标保留为 `0/1`，异常详情显示缺少可用兼容生产设施；其他目标仍执行。
- **多层原料与远征**。维护者报告矿石链提示原料无法补货。实机配置显示该测试回合的远征自动派遣关闭。17:38:17 开启时原生草原远征成功启动，但当时没有有效目标，重现了开关误触发任意任务。源码已将开关改为仅保存配置，自动派遣要求真正的外部原料缺口、精确奖励匹配和原版任务确认。保留显式手动派遣及失败回滚，已完成离线验证。
- **多层配方备选与恢复**。全局石炭 6712 全部预留且木炭库存为 0，碳纤维目标仍可保存并显示待补充材料。木材预留解除后，保留同一碳纤维目标，17:48:55 接受木炭 5，17:49:35 确认木炭入库并同秒提交木炭路线 `CarbonFiber2 ×1`，17:50:23 确认碳纤维入库，账本无待核验条目。木材等待期间观察到库存增加 30，日志未记录 MOD 新指派采集帕鲁，采集调度和矿石全链路继续待验。日志 `05-carbon-fiber-UE4SS.log`（同批 `01`–`06` 均归档于 `%LOCALAPPDATA%\Temp\PalIndustrial-GoalLive-20261201-171054\`）。
- **冷重启重载与干净收尾**。`17:55:19–18:02:40` 使用部署的 `v0.7.0-rc.2` 冷重启隔离存档，日志确认正常加载 `Loaded v0.7.0-rc.2`，手动扫描耗时 `204.0 ms`（`camps=3 chests=24 stations=14 gatherers=1 expeditions=1 recipes=1061 incomplete=false`），6 条持久化测试目标以暂停态还原；`Ctrl+F10` 关窗并干净保存退回标题界面，全程 0 条 Lua 报错、0 条堆栈回溯。终版日志归档为 `07-fixed-restart-UE4SS.log` 与 `08-final-exit-UE4SS.log`。
- **接手审查修复与环境收尾**。`17:57:40` Codex 达到用量上限后由 Gemini 团队接手修复独立审查发现的 2 P1 + 2 P2 + 2 P3 问题（`79/79` 回归通过），已将更新后的 17 个 `v0.7.0-rc.2` 脚本同步至游戏 MOD 目录（SHA-256 17/17 一致，原 `v0.7.0-rc.1` 脚本留存于 `scripts-before`），并已从 `profiles-before` 还原用户原有 8 个 `.tsv` 配置/目标/账本文件（Codex 测试目标保留于 `test-profiles-before-restart`）。
- **UX、批次目标、帕鲁中文化及防卡顿优化（阶段离线闭环 `84/84`）**。在审查修复后完成 8 项用户反馈优化（覆盖 `industrial_game.lua`、`industrial_workforce.lua`、`industrial_goal.lua`、`industrial_planner.lua`、`main.lua`、`industrial_panel.lua`、`industrial_dashboard.lua`、`industrial_i18n.lua`）：1）搜索第 2 行候选区去重（当前选中物品已在候选胶囊显示时隐藏左侧重复卡片，并对同名条目补充区分标识）；2）数量输入框前新增显式 `本次生产：` / `Produce:` 标签（默认 `10`）；3）目标控制台提交切换为「再生产 N 个」增量批次语义（`baseStock + batchCount`、`PalIndustrialGoals v1` 持久化 8 列 `completed` 状态兼容旧 5/7 列、一次性 `已完成`/`Done` 锁定防止迟滞回弹、完工即释放库存预留供下游合成并防 `snapshot.incomplete` 误结单）；4）消除点击 `设定并执行` 时的阻塞卡顿（移除点击回调中的同步全量 `refresh()`，缺口 `> 0` 时合批 `60 ms` 延迟调度）；5）降低后台周期性卡顿（自适应 `LoopAsync(4000)` 心跳：运行中 `8 s` / 开窗空闲或暂停 `15 s` / 关窗空闲 `25 s` / 关窗暂停 `0 s`；派工扫描门控 + `16 s` 节流并保留下单即时旁路；`PalWorkBase` 跳过异地据点与惰性 `GetId()`；`300 s` `recipeEligibilityTtlSec` 与缓存 `recipeAvailability`）；6）基于 `UPalUIUtility::GetDisplayNickName`（去除 `BOSS_`/`PREDATOR_`/`GYM_` 前缀）、`UPalDatabaseCharacterParameter::GetLocalizedCharacterName` 与 `UPalUIUtility::GetMapObjectName`（全程 `M.valid(worldCtx)` + `pcall` 防护、0 禁用 API）及基准目录回退实现已派帕鲁与设施名中文化；7）移除显式 `↻ 刷新` 按钮改由自适应后台刷新承担；8）移除顶栏显眼的 `高级管理 >` 按钮并替换为紧凑 `中 / EN` 切换（`toggleLanguage`）。
- **第一性原理单屏精简重构（阶段离线闭环 `12/12` + `82/82`）**。将旧 7 页高级管理面板连同专供其使用的 6 个废弃模块永久删除（`industrial_advisor.lua`、`industrial_history.lua`、`industrial_forecast.lua`、`industrial_simulator.lua`、`industrial_blueprint.lua`、`industrial_api.lua`，共 `-1,443` 行），并精简保留的 11 个纯核心模块（`industrial_panel.lua` -652、`main.lua` -453、`industrial_dashboard.lua` -394、`industrial_i18n.lua` -64、`industrial_config.lua` -44，合计移除 **3,050+ 行**冗余代码）；清理死快捷键（`Ctrl+F9`、`Ctrl+Shift+F9`、`Ctrl+E`、`Ctrl+D` 等）并以 `panel.isOpen()` 守护面板内快捷键（`Esc`、`Ctrl+F/G`、`F4`、`Ctrl+Shift+R`）。`industrial_config.lua` 读取含旧键的 `config-*.tsv` 保持 100% 向后兼容，写入仅保留精简核心键。原有 7 页高级界面收敛为**纯单屏目标控制台 + 2 个轻量就地池化弹窗**（`drawReviewModal` 与 `drawExceptionDetail`）。游戏 MOD 目录已同步清理至 `11/11` 核心脚本（`DEPLOY_SHA256_DIFF=0`，原 6 个废弃脚本已从游戏 MOD `Scripts/` 删除；`v0.7.0-rc.1` 原 17 脚本留存于 `scripts-before`，用户原有 8 个 `.tsv` 配置完好保留）。
- **单屏精简构建实机验证（23:01–23:06 与 23:32–23:42）**。在最新 7 项 UX 补丁之前，对单屏精简构建执行了两轮隔离实机验证（`01-streamlined-live-UE4SS.log` `23:01–23:06` 与 `02-card1-and-exp-live-UE4SS.log` `23:32–23:42`）：全程 **0 条 Lua 报错、0 新增崩溃**，实机确认**中文帕鲁名显示（如 `熔焰娘` / `花丽娜`）**与 **`MachineParts ×10` 增量批次生产交付**。
- **7 项最新实机 UX 补丁与裸 `F10` 热键改版（终版离线闭环 `12/12` + `88/88`）**。针对上述两轮实机体验问题继续完成 7 项改进并同步部署 `11/11` 核心脚本（`DEPLOY_SHA256_DIFF=0`）：1）**卡片 1 远征帕鲁状态**：安全读取 `AssignedInfo.RepInfoArray.Items`（`assignedCount`、`totalStrength`、经 `NickName` / `GetCharacterIDFromTribeID` + `palLabel` 解析的中文帕鲁名）、`UPalUIUtility::GetTeamMissionName`，以及经 `UKismetMathLibrary::Subtract_DateTimeDateTime` + `GetTotalSeconds`（含 UTC/本地 `Now()` 回退及 `.Ticks` mock 回退、零原生 UObject 驻留）计算的实时 `FDateTime` 倒计时与进度；2）**裸 `F10` 开关面板**：由 `Ctrl+F10` 改为裸 `F10`，消除幻兽帕鲁 `Ctrl` 翻滚冲突；3）**据点地图坐标 `(X, Y)`**：读取 `UPalBaseCampModel` 变换并换算游戏内地图坐标（`据点 (X, Y)` / `Base (X, Y)`，不可用时回退短 GUID），避免重复的 `据点：据点` 前缀；4）**红（`error`）/ 琥珀（`warn`）告警严格分离**：`goalMod.evaluate` 将健康推进态（`prerequisite`、`pending > 0` 活跃生产、暂停中 `access`）保持为 `running`（不再误标 `blocked`）；卡片 2 严格区分红色硬故障/人工核对与琥珀色提示，按类别加前缀并按 `(code, itemId)` 去重；5）**一键澄清人工核对弹窗**：点击任意 `canReview` 告警行直达升级后的 3 行就地核对弹窗，展示大白话原因、据点地图坐标、实时设备队列与库存差额证据、核对提示，并提供一键 `✓ 已核对 · 解锁并继续运行`（`acknowledgeAndResume`，保存失败原子 fail-closed 回滚）与 `仅解锁（保持暂停）`（`acknowledge`）；6）**输入法空格即时搜索**：纯 Lua `panel.isSearchBoxActive()`（GameThread 外 0 UObject 调用 + `0.5 s` 点击聚焦宽限）驱动 `Key.SPACE_BAR`（`50 ms`）内存即时过滤（初版曾带 `LoopAsync(300)`，随后移除并恢复 `LoopAsync(8000)` + 单帧画布缓存，不覆写输入法文本且不触发 `game.snapshot()`）；7）**6 级 UTF-8 容错模糊搜索**：`goalMod.normalizeSearchQuery` / `scoreSearchMatch` 支持多余标点（`钉子'`）、空格分词（`金属 锭`）、夹杂 ASCII（`钉子abc`）、有序子序列（`金锭`）、CJK 字符重叠（`钉子啊`）及纯标点回退默认候选。

### 实机验收状态矩阵（`2026-12-01/02`，`-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`）

| 场景 | 状态 | 实机验收证据 / 待测说明 |
| --- | --- | --- |
| 冷启动、开窗及刷新（重构前 `01`–`08`） | ✅ 已通过 | `01`–`08` 隔离会话（`17:10–18:02`，早于 UX 补丁与单屏重构）稳定加载 `v0.7.0-rc.2`，冷重启扫描 `204.0 ms`（`recipes=1061 incomplete=false`），旧 `Ctrl+F10` 开关与退回标题界面 0 Lua 报错、0 新增崩溃。 |
| 材料充足直单 / 重复去重 / 单层前置（重构前 `01`–`03`） | ✅ 已通过 | 重构前已通过钉子 `309` 直单、`314` 重复提交去重及 `319` 金属锭单层前置续产（`01`–`03`）。 |
| 跨据点调拨、暂停恢复、缺设施保留与多层备选（重构前 `04`–`08`） | ✅ 已通过 | 重构前已通过跨据点调拨木材与释放帕鲁恢复、零库存神秘木板保留及 `Wood -> Charcoal -> CarbonFiber2` 多层备选；冷重启 6 条目标暂停还原（`04`/`05`/`07`/`08`）。 |
| 单屏精简构建实机加载、中文帕鲁名与 `MachineParts ×10` 增量批次交付 | ✅ 已通过 | `01-streamlined-live-UE4SS.log`（`23:01–23:06`）与 `02-card1-and-exp-live-UE4SS.log`（`23:32–23:42`）在单屏精简构建（7 项最新补丁前）实机确认 0 Lua 报错、0 崩溃、中文帕鲁名（`熔焰娘` / `花丽娜`）及 `MachineParts ×10` 批次交付。 |
| 裸 `F10` 开关与无 `Ctrl` 翻滚冲突（最新 7 项补丁） | ⏳ 待实机验证 | 需实机确认裸 `F10` 开/关面板不再触发幻兽帕鲁 `Ctrl` 翻滚，且 `panel.isOpen()` 守护下面板内快捷键正常。 |
| 卡片 1 据点地图坐标 `(X, Y)` 与实时远征倒计时/帕鲁（最新 7 项补丁） | ⏳ 待实机验证 | 需实机核验卡片 1 显示 `据点 (X, Y)`（无 `据点：据点` 重复前缀）、远征派遣帕鲁中文名/数量/战力及 `FDateTime` 实时倒计时与进度。 |
| 红/琥珀告警分离与 1 键 `✓ 已核对 · 解锁并继续运行` 弹窗（最新 7 项补丁） | ⏳ 待实机验证 | 需实机验证卡片 2 红（`error`）与琥珀（`warn`）严格分离及点击 `canReview` 行打开 3 行核对弹窗、执行 `acknowledgeAndResume` 与 `acknowledge` 回滚安全及跨弹窗 `Esc` 对称性。 |
| 输入法空格即时搜索与 6 级模糊搜索（最新 7 项补丁） | ⏳ 待实机验证 | 需实机验证微软拼音空格上屏后 `50 ms` 纯内存即时过滤不覆写输入法文本、不卡顿（已移除原 `LoopAsync(300)` 轮询），以及 `钉子'`/`金属 锭`/`钉子abc`/`金锭`/`钉子啊`/纯标点 6 级容错匹配。 |
| `F10` 分片预览扫描与轻量占位窗（2026-12-02 候选） | ⏳ 待部署与实机验证 | 需补齐主入口回归与独立审查后再部署隔离存档实测，对比改动前 `329 ms` HUD 间隔（扫描 `211 ms`）的开窗耗时、取消语义与活跃补货下单交付。 |
| 旧 `config-*.tsv` 兼容、`中 / EN` 切换、下游预留释放与重启持久化 | ⏳ 待实机验证 | 需实机确认含旧键 `config-*.tsv` 加载、顶栏 `中 / EN` 切换、完工批次释放下游预留以及重启后 8 列 `completed` 状态还原。 |
| 审查修复后连续采集、纯外部缺料自动远征与矿石全链路 | ⏳ 待实机验证 | 尚待实机验证连续采集帕鲁派工与 `recipeRank` 排序、纯外部缺料精确 `TargetMissionId` 自动远征匹配，以及 `Ore -> Ingot -> MachineParts` 全链路。 |

## GitHub 发布包隔离复验（2026-11-30，UTC+8）

| 级别 | 结果 |
| --- | --- |
| L1 发布包与部署 | GitHub `v0.7.0-rc.1`（`95f4604`）安装包的 SHA-256 与 GitHub 公布值一致，17 个 Lua 脚本部署哈希差异为 0。源码包中的 28 个文件逐一与公开标签核对，哈希差异为 0。 |
| L2 静态检查 | `luac54 -p` 18/18，0 错误。发布脚本无改动，本轮没有新增产品 SDK 调用。 |
| L3 自动回归 | Lua 5.4 回归 56/56，包括目标迁移、目标文件不可读时拒绝导入兼容镜像，以及远征完成态禁止出现 MOD 领奖动作。 |
| L4 隔离实机 | 实测使用固定 `-UserDir`。发布包在四个隔离进程中成功加载开窗，首次扫描分别为 218、172、191、178 ms。复验期间未发现新的隔离崩溃转储或 Lua 异常日志。 |

- **目标重载**。隔离配置预置两条真实目标：据点钉子 301 和显式全局帕鲁树晶锭 1。兼容文件同时含钉子与一个额外 AI 核心目标。第一次进入只显示两条真实目标。在游戏内将据点钉子设为 302，保存后关闭游戏。第二个游戏进程启动后仍只显示这两条，钉子为 303/302、范围为所选据点。未产生生产单，任务日志哈希保持一致。
- **刷新连点**。11:56:41 连点 12 次刷新，操作约 1.7 秒。日志记录两次实际扫描（151、160 ms），游戏继续运行。
- **一步设定并执行**。在据点已有 303 枚钉子时从发布版界面设定 304。11:58:31 日志记录金属锭一批，11:58:58 确认交付并下单钉子一批，11:59:38 确认钉子交付。面板库存升至 308/304，任务日志无待核验条目。
- **异常追溯**。在全局 AI 核心库存为 1299 时设定 1300，面板显示缺少上游「烈阳金属」。打开异常卡片可见库存、依赖和建议。缺料时立即重规划仍保持阻塞，移除测试目标后异常卡片清除。
- **远征启动失败**。第一次实测单击一次「立即派远征」，游戏拒绝战力不足的队伍，日志记录失败回滚，站点保持空闲。
- **远征启动成功**。临时隔离辅助脚本只用于靠近远征所及选择已解锁的草原任务。11:52:57 通过发布版的「立即派远征」启动 `DUNGEON_GRASS`，MOD 面板与原版远征所均显示「远征中」。任务通过游戏自然计时。 12:23 自然完成，MOD 显示「请到远征所领奖」，开启自动派遣并刷新后仍保留待领奖态，12:24:00 日志确认状态 3。自动派遣开关旁的说明尾部在本机界面被截断，远征状态中的领奖提示完整。
- **原版领取**。移除临时辅助脚本后重启隔离存档，12:30:46 日志仍确认远征状态 3。维护者随后在原版领取并反馈正常。12:37:20 日志记录远征恢复状态 1（空闲）。帕鲁终端逐项核对仍待验证。
- **复验收尾**。关闭游戏后归档临时辅助脚本、四个进程的 UE4SS 日志与测试配置。已恢复 8 个 MOD 配置及账本文件并核对哈希。游戏目录保留公开候选版，正式存档未操作。

## Codex 接手记录（2026-11-29，UTC+8）

| 级别 | 结果与证据 |
| --- | --- |
| L1 代码与部署 | 移除两个 HUD 布尔返回值钩子及其缓存，保留面板输入隔离和关闭时的直接 HUD 查询。修正游戏字体无法显示的方向和暂停符号。部署 17 个 Lua 脚本，`DEPLOY_SHA256_DIFF=0`。 |
| L2 静态检查 | `luac54 -p` 18/18，0 错误。核对本机 `Pal.hpp` 中两个 `IsAnyOverlayUIActive()` 的签名，独立审查通过。 |
| L3 自动回归 | Lua 5.4 回归 56/56，包括七页布局、输入恢复、远征失败和异常回滚。 |
| L4 隔离实机 | `Palworld-Win64-Shipping.exe` PID 28128 的命令行含 `-UserDir=%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance`。`UE4SS.log` 于 23:29:47 记录加载 `v0.7.0-rc.1`。多次 Ctrl+F10 开关成功，原生库存可恢复，12 次连点期间执行 2 次刷新（250 / 240 ms），首次开窗扫描 282 ms。 |

- **目标控制台**。实机可见运行状态与异常两张卡片。候选翻页从 1/301 到 2/301，并显示库存及可造量。搜索 `MachineParts` 命中钉子。将据点目标从 300 设为 305 后一次点击启动，日志于 23:33:04 记录接受钉子订单，23:33:39 记录依据设备与库存推断交付，随后面板显示库存 308/305、已达标。该会话用 Alt+F4 退出，后续启动保留了目标 305，游戏库存仍从 303 开始。
- **异常与输入**。打开 AI 核心的烈阳金属缺料详情并点击「立即重规划并重试」，弹窗正常关闭。面板开启时原生库存快捷键受抑制，普通关窗后可通过 Tab 打开原生库存，从原生库存上打开再关闭 MOD 也保留了原生库存及鼠标。
- **远征失败**。23:32:27 点击「立即派远征」后，日志记录 `Expedition skipped`，原因为可用帕鲁或属性战力不足，站点仍为空闲。随后在同一隔离世界（PID 17396）用只读诊断记录原生远征所的预选记录数。23:37:26 由 72（存档原有）变为 78（自动预选后），失败回滚后为 0。23:37:43 再试，记录数为 0 → 78 → 0，确认可重新预选并再次释放。当次自动化操作未逐只核对原生帕鲁终端界面。维护者随后确认实际游戏使用无问题。诊断代码已从部署移除。
- **最终部署复验**。全部临时诊断移除后校验 17 个 Lua 脚本哈希，差异为 0。PID 27184 以同一隔离参数启动，23:41:26 首次开窗扫描 288 ms，再次连点 12 下，执行 2 次扫描（258 / 283 ms）。各修复会话均无新崩溃目录，`UE4SS.log` 中 Lua 运行时错误与 traceback 均为 0。正式存档未参与验收。隔离测试日志保存在 `%TEMP%\PalIndustrial-Codex-20261129-232429`。

公开包发布前将奖励领取交还原版远征所，保留自动派遣与失败回滚。目标重载优先读取现有目标文件，防止旧版兼容镜像生成额外全局目标。这两项调整通过自动化回归，本轮未追加实机验证。

以下为此前各阶段的历史验证记录。

> 更新时间：2026-11-29 23:20（UTC+8）
> 原则：严格区分 **L1 代码编写 / L2 静态检查 / L3 自动化回归 / L4 隔离存档真机实测**，严禁混淆离线模拟与真机结果。

---

## 1. 版本演进概览

| 阶段 / 版本 | 核心交付 | 验证级别 |
| --- | --- | --- |
| `v0.2.0-rc.4` | P0 动态据点增删、跨据点双端核验调拨、本地下单、日志 v2 人工核验持久化、共享配方缓存 | **L4 已通过**（2026-11-27 隔离单人两级递归与 12 轮 A/B 性能实测） |
| `v0.3.0-rc.1` | P0 供电/寻路采集加固 + P1 工业顾问 + P2 七页暗色面板与趋势图 | L2/L3 通过（17/17）；核心 SDK 探针已实机采样 |
| `v0.4.0-rc.1` | 补全 P0 配置/滞回/据点分工、P1 种族 ID 与等级接口修复、P2 需求预测/岗位优化/i18n、P3 模拟/蓝图/开放 API | L2/L3 通过（22/22） |
| `v0.4.0-rc.2` | 全鼠标可点击 UMG 面板（`UButton` + `EditableTextBox`），已发布 GitHub Prerelease（`bca74a5`） | L2/L3 通过（22/22）；实机发现 4 项严重交互/崩溃问题 |
| `v0.4.0-rc.3` | 1720×940 HUD、16 行库存、帕鲁顾问行动看板、输入隔离与手动扫描计时 | **单人隔离存档 L4 已通过，静态检查 17/17，自动回归 34/34** |
| `v0.5.0-rc.1` | 目标驱动式自主工业系统升级（`industrial_goal.lua`、`planner.nextForGoals`、极简「目标控制台」与 7 页高级管理双视图） | L1–L3 已通过（静态检查 18/18、独立复审 `APPROVE`、自动回归 42/42） |
| `v0.5.0-rc.2` | 实机打通的零崩溃全公会帕鲁读取与自主派工/完工释放（`scanLiveWorkers`、`dispatchPlan`、`assignWorker`/`unassignWorker`） | **L4 30 分钟隔离存档实测通过（PID `37728`，0 崩溃、0 Lua 报错），静态检查 18/18，自动回归 47/47** |
| `v0.6.0-rc.1` | 递归可造量（`存X/可造Y`）、不设上限单次下单、缺原料自动采集派工、远征所只读态势、已派遣帕鲁状态列表、警戒红异常与按目标持久异常、90 秒停滞检测、本地离线中文语音输入与 60 秒配方解锁缓存 | **L4 16 分钟隔离存档实测（PID `38864`，0 崩溃/0 Lua 报错，验证 `SkyislandIngot ×2306` / `AIcore ×68` / 递归下单），暴露黑窗语音/两步下单/搜索截断/熔炉抖动等问题** |
| `v0.6.0-rc.2` | 纯 File-IPC 无黑窗语音桥（`voice_daemon.ps1` + `Start-VoiceBridge.vbs`）、一步「▶ 设定并执行」、搜索结果多页翻页、警戒红异常点击追溯与解决路径弹窗、受控 `startExpedition` 与熔炉 `assignment_lost` 180 秒冷却 | L1–L3 全通（57/57），隔离加载通过；后经 `v0.6.0-rc.3` 试水 SenseVoice 语音与实测，暴露语音识别率不足、远征预选未回滚致终端帕鲁置灰、连刷库存崩溃（`<崩溃目录>`） |
| `v0.7.0-rc.1` | 彻底移除全部语音模块与热键；修复远征预选失败必回滚防终端帕鲁置灰；重构刷新缓存/轻量远征读取/1.5s 防抖与重入锁；第一性原理极简 2 卡片目标控制台 UI | **L1–L3 全通（17 纯 Lua 部署一致、18/18 `luac54` 0 错误、独立审查修复闭环、56/56 自动回归全绿）；❌ L4 未通过（23:18:10 按 `Ctrl+F10` 开窗即崩溃，交接 Codex 修复）** |

---

## 2. v0.7.0-rc.1 验证记录（L1–L3 通过 / L4 阻塞崩溃）

- **L1 代码编写与部署（✅ 已完成）**：删除全部语音相关脚本、依赖与测试，更新核心、UI 与文档；17 个纯 Lua 模块同步部署至游戏 MOD 目录（`DEPLOY_LUA=17`，**`DEPLOY_SHA256_DIFF=0`**）。
- **L2 静态检查与独立审查（✅ 已通过）**：
  - `.local\lua54\native\luac54.exe -p` 校验全部 **18 / 18** 个 Lua 文件（`0` 错误）；
  - 独立只读审查员（`team-reviewer`）首轮检出 **1 P1 + 3 P2 + 2 P3**，所有 P1/P2 与顾问节流问题均已修复并复验通过。
- **L3 自动化回归（✅ 56 / 56 通过）**：`.local\lua54\native\lua54.exe tests/run.lua` **56 / 56 全绿**（覆盖远征失败必回滚防置灰、`stationRecipesCache`、轻量 `readExpeditions` + 懒加载 `resolveExpeditionDetails`、1.5s 防抖与重入锁、极简 2 卡片目标控制台 UI 等回归）。
- **L4 隔离存档实机验证（❌ 未通过 — P0 阻塞）**：
  - 隔离存档 `Palworld-Win64-Shipping.exe`（PID `15960`，`-UserDir="%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance"`）于 `23:17:49` 成功加载 `[PalIndustrialController] Loaded v0.7.0-rc.1`（0 加载报错）；
  - `23:18:10` 玩家按下 `Ctrl+F10` 打开面板时立即崩溃：`<崩溃目录>`，`Unhandled Exception: EXCEPTION_ACCESS_VIOLATION reading address 0x00000000000000a0`（`UE4SS.dll`），且 `UE4SS.log` 未输出 `Manual inventory scan elapsed=`。详见 [HANDOFF.md](HANDOFF.md) 第 1 节交接线索。

---

## 3. v0.6.0-rc.2 历史验证记录（L1 / L2 / L3 / L4 部分）

- **L1 代码编写与部署（✅ 已完成）**：新增 `voice_daemon.ps1` 与 `Start-VoiceBridge.vbs`，更新 `industrial_voice.lua`、`industrial_game.lua`、`industrial_workforce_opt.lua`、`industrial_i18n.lua`、`industrial_dashboard.lua`、`industrial_panel.lua`、`main.lua` 与 `tests/run.lua`；全部 21 个部署文件同步至游戏 MOD 目录，**`DEPLOY_SHA256_DIFF=0`**。
- **L2 静态检查、SDK 核验与独立审查（✅ 已通过）**：
  - `.local\lua54\native\luac54.exe -p` 校验全部 **19 / 19** 个 Lua 文件（`0` 错误）；PowerShell AST 解析 **2 / 2** 个 `.ps1` 文件（`0` 错误）；`voice_daemon.ps1` 采用纯 ASCII + UTF-8 Base64 运行时解码，免疫 Windows PowerShell 5.1 CP936/CP1252 代码页问题；
  - 独立只读审查员（`team-reviewer`）首轮发现 **3 P1 + 4 P2 + 5 P3**（PS 5.1 中文词表乱码隐患、识别期心跳超时与 `File.Replace` 原子替换、`retryException` 漏清 `orderProgressTrack` 与设备冷却、异常弹窗键盘/焦点隔离、多工位采集点冷却误清、词表无变化重复编译与 `startExpedition` 未校验 `State == 2` 等），已全部逐项修复并通过 L2/L3 复验。
- **L3 自动化测试（✅ 57 / 57 通过）**：`.local\lua54\native\lua54.exe tests/run.lua` **57 / 57 全绿**（含 4 项 `v0.6.0-rc.2` 专项：File-IPC 语音桥心跳/原子触发、`startExpedition` 默认关闭与 `State == 2` 校验、`assignment_lost` 180 秒冷却与恢复、一步 `goalAddAndStart` + 候选项翻页 + 可点击 `inspectException` + 异常追溯弹窗焦点与点击隔离）。
- **L4 实机与宿主环境验证（✅ 基础加载与语音桥已通过，⏳ 完整游戏内操作待验收）**：
  - 无黑窗语音守护 File-IPC 实测通过：`wscript.exe Start-VoiceBridge.vbs` 与后台守护进程心跳实时刷新（`1795961514 -> 1795961517`），真实写入 `voice-trigger.tsv` 后 2 秒静默超时干净返回 `empty`，全程 0 黑窗、0 报错；
  - 隔离存档 `Palworld-Win64-Shipping.exe`（PID `7204`，`Win32_Process` 核实 `"-UserDir=%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance"`）成功加载 `[PalIndustrialController] Loaded v0.6.0-rc.2`，0 Lua 错误；
  - 待玩家实机验收：1. 零黑窗语音输入与直接识别派单；2. 单击「▶ 设定并执行」一步启动；3. 搜索「金属锭」多页翻页；4. 点击警戒红异常行打开追溯弹窗并点「↻ 立即重规划并重试」；5. 缺原料采集派工与远征所态势显示。

---

## 3. v0.6.0-rc.1 历史验证记录（L1 / L2 / L3 / L4）

- **L1 代码编写与部署（✅ 已完成）**：新增 `industrial_voice.lua` 与 `voice_listen.ps1`，全量 18 个 Lua 脚本 + 1 个 PowerShell 语音脚本已同步部署至游戏 MOD 目录，**`DEPLOY_SHA256_DIFF=0`**。
- **L2 静态检查、SDK 核验与独立审查（✅ 已通过）**：
  - `.local\lua54\native\luac54.exe -p` 校验全部 **19 / 19** 个 Lua 文件（`0` 错误）；PowerShell AST 解析 `voice_listen.ps1`（`0` 错误）；
  - `CXXHeaderDump/Pal.hpp` 核验 `UPalMapObjectProductItemModel`、`UPalMapObjectCharacterTeamMissionModel`、`EPalMapObjectCharacterTeamMissionState` 与 `UPalUIProductSettingModel::CalcMaxProductableNum`；
  - 独立只读审查员（`team-reviewer`）发现 **4 项 P1 + 4 项 P2 + 3 项 P3**（`voicePoll` 聚焦丢弃、语音会话文件隔离与 `ExecuteAsync`、超大批量 `prepareOrder` 原生钳制、暂停/删除目标清理 `goalDiagnostics`、帕鲁卡片重复 `Lv.`、手动刷新失效配方缓存、0.01% 精度按据点隔离停滞检测、采集缺料扣减预留库存、`maxCraftable` 节点预算及智能引号转义），**已全部修复并补充回归用例**（独立审查子智能体在提交报告后触发 429 额度限制，修复后由主控逐条对照源码与测试闭环核验）。
- **L3 自动化测试（✅ 53 / 53 通过）**：`.local\lua54\native\lua54.exe tests/run.lua` **53 / 53 全绿**（47 项既有回归 + 6 项 `v0.6.0-rc.1` 专项与审查修复回归）。
- **L4 实际游戏验证（⏳ 待实机验收）**：
  - 此前 `v0.5.0-rc.2` 已于 `2026-11-29 15:15–15:46` 在隔离存档（PID `37728`）实测 30 分钟，`UE4SS.log` 零 Lua 报错、零崩溃，验证了 `Plastic` ×20/×3、`WorldTreeIngot` ×20 自动生产入库与 `BOSS_KingBahamut` 自动派工，同时暴露了手动刷新 95ms 耗时、`assignment_lost` 误判与单一异常覆盖问题（均已在 `v0.6.0-rc.1` 修复）；
  - `v0.6.0-rc.1` 需在隔离存档实测：1. 搜索显示 `存X/可造Y` 与 >20 大批量单次下单；2. 缺原料自动派帕鲁去采集与右侧「已派遣帕鲁状态」显示；3. 警戒红异常及多目标并存时不丢失旧异常；4. 点击「🎤 语音」或按 `F6` 离线中文语音设目标；5. 点击「刷新库存」响应速度与新解锁科技即时可见。

---

## 3. v0.5.0-rc.2 历史验证记录（L1 / L2 / L3 / L4）

### A. L1 代码落盘与部署一致性校验（✅ 已完成）
- **落盘范围**：`PalIndustrialController/Scripts/*.lua`（共 **17 个 Lua 模块**）与 `tests/run.lua` 已更新落盘。
- **同步部署与清理**：仓库 `PalIndustrialController/Scripts/*.lua`（17 个文件）已同步部署至 `<Palworld>\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts\`，SHA-256 逐一比对结果：**`DEPLOY_SHA256_DIFF=0`**；临时探针 MOD `PalIndustrialPalProbe` 已清理移除。

### B. L2 静态检查、SDK 合约核验与独立审查（✅ 已通过）
- **工具**：`.local\lua54\native\luac54.exe -p`
- **范围**：`PalIndustrialController/Scripts/*.lua`（17 个文件）+ `tests/run.lua`（1 个文件）
- **结果**：**18 / 18 通过，`LUAC_ERRORS=0`**。
- **SDK 实证核验（`CXXHeaderDump/Pal.hpp` / `Pal_enums.hpp`）**：
  - 全公会在岗帕鲁安全读取联表：`PalBaseCampWorkerDirector`（仅 `BaseCampId` + `CharacterContainer.ID.ID`）× `PalIndividualCharacterParameter`（`SaveParameter.SlotId.ContainerId.ID`）× `PalWorkBase.AssignRepInfoArray.Items`（跨据点 `isFixed`/`fixedWorkId`），提取解包 `PassiveSkillList`、`GetWorkSuitabilityRankWithCharacterRank`、`GetCraftSpeed_withBuff_WorkSuitability`、健康/SAN/饱食/睡眠/夜行/远征与 `WorkSuitabilityOptionInfo.OffWorkSuitabilityList`，全程零 `SlotArray`、零 `GetHandle()`、零 `TryGetIndividualParameter()`、零 `MonsterParameterDataTable:ForEachRow`、零 `PalPlayerDataPalStorage` 遍历；
  - 派工与释放 RPC：`UPalNetworkBaseCampComponent::RequestFixedAssignWorkInBaseCamp_ToServer`（深拷贝纯 Lua 结构体）与 `RequestUnassignWorkInBaseCamp_ToServer`，已严格保护玩家固定指派、`OffWorkSuitabilityList`、他机在制帕鲁（`st.assignedPalIds`）、基建工种（`4` 发电 / `11` 冷却 / `13` 牧场）、禁用设备与冲突 MOD（`PalWorkPriority` / `PalAutoAssign` / `AutoBaseManager`），同时保持未实机验证的 `experimentalRemoteDispatch = false` 与 `experimentalPalAutoAssign = false` 严格默认关闭；
  - 兼容修复：`inferSuitabilityFromMaster` 排序修正（`ElectricCooler -> 11`、`ElectricFurnace -> 1`、`Medicine -> 10` 优先于 `Electric -> 4`）、`readStationRuntime` 采集 `workId`/`workGuid`/`workState`/`assignableFixedType`/`maxWorkers` 及 `AssignRepInfoArray.Items`，`industrial_advisor.lua` 兼容布尔 `pal.sick` + 数值 `pal.sickType` 与旧版数值 `pal.sick`。
- **独立只读代码审查（`team-reviewer`）**：
  - 首轮拦截 **3 项 P1 + 3 项 P2 + 4 项 P3**；
  - 全部修复后独立复审确认闭环，给出 **`APPROVE`**。

### C. L3 离线自动化回归测试（✅ 47 / 47 通过）
- **工具**：`.local\lua54\native\lua54.exe tests/run.lua`
- **结果**：**47 / 47 回归用例全部通过**（42 项既有回归 + 5 项 `v0.5.0-rc.2` 专项回归）：
  - 既有 42 项回归完整保持通过；
  - 新增 5 项 `v0.5.0-rc.2` 专项覆盖：
    1. 实时帕鲁读取（`scanLiveWorkers` 容器联表、被动词条解包、实测速度、`OffWorkSuitabilityList` 与 `AssignRepInfoArray`）；
    2. 自动派工与完工自动释放（`dispatchPlan` + `assignWorker` + `unassignWorker` + `runPalAutoDispatch`）；
    3. 防抢占关键连续基建（`4`/`11`/`13`）与他机在制设备（`st.assignedPalIds`）；
    4. 玩家手动改派与过期 `workId` 同步调和（`skipRpc = true`）；
    5. 「帕鲁自动调度：开 / 关」（`togglePalAutoDispatch`）暂停/关闭即刻释放与目标控制台零重叠回归。

### D. L4 实际游戏验证（✅ 底层读写原语实测通过 / ⏳ 完整端到端联调待执行）
- **已通过：底层读写原语隔离实测（2026-11-29）**：
  - 环境：Windows Steam 隔离进程 PID **`10692`**，`-UserDir="%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance"`（世界 `<隔离世界>`），探针脚本 `.local/pal-dispatch-probe.lua`（v5）；
  - 结果：**0 崩溃、0 Lua 报错**；
    1. 安全枚举全部 3 个据点共 **17 只在岗帕鲁**（含真实词条与实测速度）；
    2. 对 `StationDeforest2_0` 调用 `RequestFixedAssignWorkInBaseCamp_ToServer`（深拷贝纯 Lua 表结构）→ +2s 核验 `onWork=true, onWorkFixed=true`；
    3. 调用 `RequestUnassignWorkInBaseCamp_ToServer` → +2s 核验 `onWork=false, onWorkFixed=false`。
- **待执行：`v0.5.0-rc.2` 完整端到端联调验收**：
  - 需在隔离存档启动已部署的 `v0.5.0-rc.2` 完成：**目标控制台下单 → 自动派工 → 完工自动释放 → 暂停/关开关立即释放** 与 `UE4SS.log` **0 报错**验证（同时一并覆盖 `v0.5.0-rc.1` 目标达标滞回与跨据点余量防超产实机观察）。

---

## 3. v0.5.0-rc.1 已执行验证（L1 / L2 / L3 / 独立审查）与 L4 待办

### A. L1 代码落盘与部署一致性校验（✅ 已完成）
- **落盘范围**：新增 `PalIndustrialController/Scripts/industrial_goal.lua`（全项目共 **17 个 Lua 模块**）+ `tests/run.lua`。
- **同步部署**：仓库 `PalIndustrialController/Scripts/*.lua`（17 个文件）已同步部署至 `<Palworld>\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts\`，SHA-256 逐一比对结果：**`DEPLOY_SHA256_DIFF=0`**。

### B. L2 静态检查、SDK 合约核验与独立审查（✅ 已通过）
- **工具**：`.local\lua54\native\luac54.exe -p`
- **范围**：`PalIndustrialController/Scripts/*.lua`（17 个文件）+ `tests/run.lua`（1 个文件）
- **结果**：**18 / 18 通过，`LUAC_ERRORS=0`**。
- **SDK 实证核验（`CXXHeaderDump/Pal.hpp`）**：
  - `UPalUIConvertItemModel`（`Pal.hpp:35965`）；
  - `UPalNetworkItemComponent::RequestMoveToContainer_ToServer`（`Pal.hpp:30379`）；
  - `UPalNetworkTransmitter::GetBaseCamp()`（`Pal.hpp:12442`）；
  - `UPalNetworkBaseCampComponent::RequestFixedAssignWorkInBaseCamp_ToServer`（`Pal.hpp:30175`）；
  - `experimentalRemoteDispatch = false` 与 `experimentalPalAutoAssign = false` 均默认关闭并隔离于 `pcall` 与权限/安全守卫之后；零调用 UE4SS `2281fa31` 已知崩溃 API（`MonsterParameterDataTable:ForEachRow`、空 `PalPlayerDataPalStorage` / `WorkerDirector` 槽位句柄）。
- **独立只读代码审查（`team-reviewer`）**：
  - 首轮拦截 **1 项 P0 + 1 项 P1 + 4 项 P2 + 2 项 P3**；
  - 全部修复后独立复审确认闭环，给出 **`APPROVE`**。

### C. L3 离线自动化回归测试（✅ 42 / 42 通过）
- **工具**：`.local\lua54\native\lua54.exe tests/run.lua`
- **结果**：**42 / 42 回归用例全部通过**（34 项既有回归 + 8 项 `v0.5.0-rc.1` 专项回归）：
  - 既有 34 项回归完整保持通过（含 `planner.next` 100% 向后兼容与 `1720×940` 7 页控件池零重建）；
  - 新增 8 项 `v0.5.0-rc.1` 专项覆盖：分据点 `goals-<profile>.tsv`（`PalIndustrialGoals\t1`）原子持久化 / `.previous` 回退 / 损坏 fail-closed 与旧版 `targets-<profile>.tsv` 合并、滞回维持（`goalHysteresisPct = 10` 达标停产与跌破阈值恢复）、跨据点余量优先调拨与来源据点防超产扣除、连续失败 3 次有界指数退避（`15s -> 30s -> 60s`）、确定性帕鲁调度（`goalDemands` + 词条加成 + `OffWorkSuitabilityList`/健康守卫 + `previewOnly`）、`experimentalRemoteDispatch` / `experimentalPalAutoAssign` 默认关闭隔离，以及极简「目标控制台」零重叠与控件池复用校验。

### D. L4 隔离存档实际游戏验证（⏳ 待实机验证）
- **当前状态**：尚未执行（当前未运行 Palworld 游戏进程）。
- **待在 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"` 隔离存档内完成以下 4 项实机检查点**：
  1. 目标达标关窗后，消耗库存跌破滞回阈值时自动恢复补货；
  2. 双据点余量场景下，玩家站在来源据点时不发生本地重复超产；
  3. 目标控制台中文 IME 输入与 8s 后台刷新零冲突，及双 `Esc`（先失焦再关窗）正常退出；
  4. 「目标控制台」↔ 7 页「高级管理」无缝切换与输入框聚焦态自动收起。

---

## 4. v0.4.0-rc.3 已执行验证（L2 / L3 / 独立审查）

### A. L2 静态检查与 SDK 合约核验（✅ 通过）
- **工具**：`.local\lua54\native\luac54.exe -p`
- **范围**：`PalIndustrialController/Scripts/*.lua`（16 个文件）+ `tests/run.lua`（1 个文件）
- **结果**：**17 / 17 通过，`LUAC_ERRORS=0`**。
- **SDK 实证核验**：对照 `CXXHeaderDump/Pal.hpp`、`Pal_enums.hpp`、`UMG.hpp`：
  - `APalCharacter:GetCharacterParameterComponent():GetLevel()`（替代不存在的 `APalPlayerState:GetPlayerLevel()`）；
  - `UWidgetBlueprintLibrary::SetInputMode_GameAndUIEx` 在 Palworld UE5.1（`UMG.hpp:2005`）为 **5 参数** `(PlayerController, InWidgetToFocus, InMouseLockMode, bHideCursorDuringCapture, bFlushInput)`，已在 `industrial_panel.lua` 补齐 5 参调用与 4 参回退。

### B. L3 离线自动化回归测试（首轮 26 / 26 通过）
- **工具**：`.local\lua54\native\lua54.exe tests/run.lua`
- **结果**：**`26 regression cases passed (Lua 5.4)`**（退出码 `0`），完整覆盖：
  1–17. 完整保留 `v0.3.0-rc.1` 全部 17 项核心 P0/P1/P2 回归（五据点动态拓扑、共享配方缓存、三据点递归、保底库存与批量取整、备选调拨路径、防重复下单、循环配方预算、日志 v1/v2 fail-closed、人工核验持久化、双端差额核验、远程拒单与预检、缺电/寻路/满仓拒单、顾问非劳动力隔离与策略、7 页导航与趋势图、有界历史重置）；
  18. 7 页 UMG 面板裁剪、自动换行、真实 `UButton` 命中与零重叠排版校验；
  19. P0 配置持久化、滞回、据点分工、禁用设备与库存拆解；
  20. P1 顾问已拥有种族、体型惩罚、剧透隐藏与真实配种亲本词条；
  21. P2 实测产耗/利用率、EWMA 需求预测、双语 i18n 与岗位优化；
  22. P3 模拟、全局规划、自适应反馈、蓝图与扩展 API；
  23. **新增（rc.3 P0）**：`releaseInput` / `suppressGameplay` 在 `game.player() == nil`、PC 失效与切换 Pawn 场景下完整解禁旧/新 Pawn 且零 `gameplaySuppressed` 泄漏；
  24. **新增（rc.3 P1）**：原版菜单已打开（`oldCursor == true`）时关闭面板保留鼠标并走 `SetInputMode_GameAndUIEx`，不强切 `GameOnly`；
  25. **新增（rc.3 P1/P2）**：中文 IME 防穿透（文本框聚焦时仅采信 `pressed == true`）、`searchDraft`（含空串）保留与 `clearTextFocus` 失焦；
  26. **新增（rc.3 P2/P3）**：顾问页非法 UTF-8 字节安全兜底，`advisor`/`production`/`logistics` 翻页上限回写，以及 `workforce.scan` 注入高危调用陷阱（`GetHandle`/`TryGetIndividualParameter`/`ForEachRow`/`TryGetModel`/`PalPlayerDataPalStorage`）计数严格为 0。

### C. 独立只读代码审查与复审（✅ P0 全部闭环）
- 由强制只读 `pic-reviewer` 独立完成两轮审查：
  - 首轮拦截 **2 项 P0**（退窗/切图输入锁死风险、`Key.RETURN` 非 GameThread 调用与中文 IME 冲突）、**3 项 P1**（IME 候选框穿透、聚焦期快捷键未白名单隔离、`oldCursor` 退出冲突）及 P2/P3 问题；
  - 修复后独立复审额外发现 UE5.1 `SetInputMode_GameAndUIEx` 少传第 5 参数（已修复），确认全部 P0 与文档漂移闭环，给出 **有条件放行进入隔离存档 L4 实机验收** 结论，并列出 2 项实机重点观察项（聚焦态单次快点按钮时序、`Esc` 失焦后 `HasKeyboardFocus()` 变化）。

### D. 部署一致性校验（✅ 通过）
- 仓库 `PalIndustrialController/Scripts/*.lua`（16 个文件）与部署目录 `<Palworld>\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts\` 经 SHA-256 逐一比对：**`DEPLOY_SHA256_DIFF=0`**。

---

## 5. 历史实机发现与 L4 验证记录

### A. 2026-11-28 `v0.4.0-rc.2` 实机暴露问题（均已在 `v0.4.0-rc.3` 定位并修复）
1. 在库存页搜索框输入「钉子」时触发原版背包（`I`）且鼠标失灵 → 原因：`SetInputMode_UIOnlyEx` 未抑制 `PlayerController`/`Pawn` 输入且未调用 `SetDisablePlayerInput`；已通过 `suppressGameplay` + 四级回退解禁修复。
2. 界面严重卡顿且卡死中文输入法 → 原因：未启动补货时仍每 8 秒执行 `LoopAsync` + `canvas:ClearChildren()` 销毁 `EditableTextBox`，且裸方向键与 `Key.RETURN` 抢占 IME；已改为仅运行态扫库、库存/聚焦期跳过重绘、彻底移除裸方向键与 `Key.RETURN`。
3. 点击顾问页橙色扫描按钮导致游戏原生崩溃 → 原因：UE4SS `2281fa31` 下 `MonsterParameterDataTable:ForEachRow` 与 `PalPlayerDataPalStorage.TargetContainer` 空槽位遍历触发 C++ 访问冲突；已移除 UI/快捷键触发入口并在 `industrial_workforce.lua` 彻底封堵高危槽位遍历。
4. 视觉反馈：暗色风格改为用户确认的冰青半透明科幻玻璃 HUD（无复杂背景底图）。

### B. 2026-11-27 `v0.2.0-rc.4` 隔离单人存档实机证据（保留基线）
- 环境：Windows Steam `1.0.5.102999` + UE4SS Experimental `2281fa31`，`-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`（世界 `<隔离世界>`）。
- **两级递归实测**（`.local/p0-acceptance/rc4-live-recursive-and-p1-probe-UE4SS.log`）：钉子 `73 → 78` 入库确认、金属锭守恒于 `16`；提目标至 `83` 自动递归熔炼 `CopperIngot ×1` 入库后同秒自动触发 `MachineParts ×1`。
- **12 轮扫描性能对照**（`.local/p0-acceptance/p0-snapshot-comparison.log`）：3 据点 / 24 仓库 / 14 设备，`12/12 matching=true`，单次扫描中位数 `134.5 ms → 105.5 ms`（降幅约 21.6%）。

### C. 2026-11-28 `v0.4.0-rc.3` 隔离存档加载核查（仅旧版预检，新版交互待测）
- 运行中隔离进程 `Palworld-Win64-Shipping.exe`（PID `28232`，启动于 `15:12:25`，命令行确认携带 `-UserDir=$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance`）加载旧版 `v0.4.0-rc.3` 时 `UE4SS.log` 记录 `Loaded v0.4.0-rc.3`、`Scan camps=3 chests=24 stations=14 recipes=1063 incomplete=false`，**0 条 Lua 报错**。
- **待测项（L4 尚未完成）**：需重启游戏或 UE4SS 重载以加载 `15:46` 新部署的 P0 加固脚本，随后完成 `docs/HANDOFF.md` 第 6 节列出的 5 项红线交互验收并回填日志结果。

---

### D. 2026-11-29 `v0.4.0-rc.3` 隔离存档交互验收

- 环境为 Windows Steam `1.0.5.102999`、UE4SS Experimental `2281fa31`。进程命令行确认使用 `-UserDir=…\PalIndustrialP0Acceptance`，隔离世界目录为 `<隔离世界>`。游戏窗口截图为 1707×944。部署的 16 个 Lua 文件与仓库 SHA-256 一致。
- 首轮进程 `13616`。库存「全部物品」首屏 16 行与翻页控件完整可见，搜索栏占位文字、英文输入 `i`、目标数量 `10` 均未裁切。焦点内的 `i` 未打开原版背包。第一次 Esc 保留面板，第二次关闭面板而未弹出原版暂停菜单。之后 `I` 可打开背包，背包打开时可叠加工业总控面板，点关闭后仍能返回原版背包。原版建造键也有响应。
- 顾问页同时显示行动横幅、四个工种的推荐、三套四词条配方及执行步骤。策略从「极限产能」切到「低成本」时，手工作业首选从阿努比斯改为焰巫狐，执行步骤同步更新。隔离世界与原世界使用相同的 MOD 配置键。测试后从相邻 `.previous` 恢复了原策略，并核对恢复文件与该副本的 SHA-256 一致。
- 第二轮进程 `27528`。设置页箭头与顾问页缩短的配方标题、只读说明实机显示正常。搜索框聚焦时单击「搜索」和「关闭」各一次生效。鼠标拖动能改变关窗后的镜头朝向。点击一次「刷新库存」，`UE4SS.log` 于 `00:19:12` 记录 `elapsed=142.0 ms camps=3 chests=24 stations=14 incomplete=false`。此计时范围为 `game.snapshot`。
- L1 补丁同步至部署目录。L2 全部 17 个 Lua 文件通过 `luac54 -p`，核对 `Pal.hpp` 的 `IsAnyOverlayUIActive`、`SetEnableCommonUIInput` 和 `Engine.hpp` 的输入接口。L3 全部 34 个用例通过，扩充了瞬时缺失配方跨扫描重试和控制器切换时释放原控制器输入的回归覆盖。
- 最终部署进程 `25864`。`00:21:23` 注册 `PalHUDInGame`（`37, 38`）和 `PalHUDService`（`39, 40`）的 `IsAnyOverlayUIActive` 并加载 `v0.4.0-rc.3`。`00:22:48` 手动快照耗时 `131.0 ms`，读取 3 据点、24 仓库和 14 设备，`incomplete=false`。在库存已达标的情况下验证了补货启动与暂停。
- 最终部署中，微软拼音在搜索和目标框均显示候选。用键盘上屏「钉子」后单击搜索得到匹配项，拼音中的 `i` 没有弹出背包。目标框单击保存无效输入后出现整数限制提示，原目标仍为 10。双 Esc 再次通过，关窗后镜头转动、角色侧移响应和 `I` 打开原版背包可见。
- 三轮 `UE4SS.log` 均未见 Lua 执行错误或堆栈回溯。PalSchema 另记录了原生签名查找失败，标题页会显示上次异常提示，隔离目录未发现本轮新增 UE 崩溃记录。本机日志位于 `.local/p0-acceptance/` 的 `rc3-l4-first-UE4SS.log`、`rc3-l4-timing-UE4SS.log` 和 `rc3-l4-final-UE4SS.log`。
- 用户在最终部署中用实体鼠标点击覆盖「保存目标」的第 3 个微软拼音候选「想」。随后截图确认该字已上屏，未出现黄色整数校验提示，已保存目标仍为 10。鼠标候选未穿透到按钮。

## 6. 兼容性矩阵

| 环境 | 当前状态与边界 |
| --- | --- |
| Windows Steam `1.0.5.102999` + UE4SS Experimental `2281fa31`（单人） | `v0.7.0-rc.2`（基于 `95f4604` 未提交工作树）：收敛为 11 个纯核心脚本 + 单屏目标控制台 + 2 个就地池化弹窗，并完成裸 `F10` 热键改版与 7 项实机 UX 优化；L1 `11/11` 脚本部署同步（`DEPLOY_SHA256_DIFF=0`）、L2 `luac54 -p` **12/12**（`Pal.hpp`/`CoreUObject.hpp`/`Engine.hpp`/`Pal_enums.hpp` 符号核验、0 悬空引用、0 禁用 API）、L3 `88/88` 回归通过。L4 隔离存档在 `01`–`08`（`17:10–18:02`，重构前）通过旧形态主流程，在 `01-streamlined-live-UE4SS.log`（`23:01–23:06`）与 `02-card1-and-exp-live-UE4SS.log`（`23:32–23:42`）验证单屏精简构建 0 Lua 报错/0 崩溃、中文帕鲁名（`熔焰娘`/`花丽娜`）与 `MachineParts ×10` 批次交付；**最新 7 项 UX 补丁（裸 `F10`、据点坐标 `(X, Y)`、实时远征倒计时/帕鲁、红/琥珀分级、一键核对解锁弹窗、输入法空格即时搜索、6 级模糊搜索）及连续采集/外部自动远征/矿石全链路均 ⏳ 待实机验证**。公开基线 `v0.7.0-rc.1`（`95f4604`）已通过 L1–L3（56/56）及隔离复验；历史基线 `v0.5.0-rc.2` 见第 5 节 D（`v0.4.0-rc.3`）与第 6 节前序记录。 |
| Windows Steam 房主 / 多人客户端 / 专用服务器 | 未验收；写入依赖本地权威玩家与客户端 UMG |
| Steam Deck / Linux Proton / macOS / 主机 | 未验证 |
