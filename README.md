# 帕鲁工业总控 · Pal Industrial Controller

《幻兽帕鲁》的 UE4SS Lua MOD（**11 个纯核心模块**，**100% 单线程 GameThread 运行时**）。支持按据点设定「再生产 N 个」增量批次目标与跨据点余量调拨/递归补货，安排当前据点设施生产与帕鲁自主派工；采用**纯单屏极简「目标控制台」（裸 `F10` 一键开关）+ 2 个就地轻量弹窗**（待核验订单/调拨接管弹窗与异常详情弹窗），内置据点游戏坐标 `(X, Y)`、实时远征帕鲁与倒计时、红/琥珀分级告警、GameThread `200 ms` 实时容错搜索、`中 / EN` 切换与零协程主线程分片预览。

**v0.8.0**（2026-12-07）新增持续补货、目标优先级、共用前置合批、跨据点远程下单、据点分工、吞吐与 ETA，以及玩家订单冲突避让。默认允许远程生产，自动远征由玩家启用。 [下载 v0.8.0](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.8.0) · [变更日志](CHANGELOG.md)

**历史版本 v0.7.0**（2026-12-04）

- **100% 单线程 GameThread 运行时**：在实机环境以单一 `RegisterHook("/Script/Pal.PalHUDInGame:TickWorldHUDs", ...)` GameThread 心跳 + `RegisterLoadMapPreHook` 替代跨线程 `RegisterKeyBind` / `LoopAsync` / `ExecuteWithDelay` / `ExecuteInGameThread`（保留 `TickWorldHUDs` 不可用时的自动回退），根治 UE4SS `2281fa31` 快速连按 `F10` 引发的多线程 `lua_State` 崩溃。
- **零协程主线程分片预览与输入保护**：彻底移除 Lua 协程，改用 11 阶段主线程步进器（`game.createPreviewStepper`，`6 ms`/帧预算）配合轻量 `showLoading` 占位窗；新增 `F10` `150 ms` 防抖（`Esc`/关窗即清）、`SetInputMode_GameAndUIEx`、使用缓存控件的 `UButton:IsPressed()` 边缘检测、`200 ms` GameThread 实时搜索轮询（免 `Space` 键劫持）及 `frameTimers` 队列（`120 ms` / `200 ms` `Esc` 防 CommonUI 误暂停吞键）。
- **热路径与 UMG 性能加固**：修复 `hasInFlightDelivery()` 排除 `kind == "T"` 人工核验调拨（消除暂停/关窗时的无效 8s 同步扫描）；核心模块改用零闭包 `pcall` 辅助函数；缓存 `findGoalCandidates` 与 O(1) `stationsByOutput`/`gatherersByOutput` 索引；稳态 UMG 控件池跳过未变化布局与折叠控件并记忆化 `wrapText`；`upsertGoalAndStart` 前置权威 `refresh()` 与 `campId` 校验；`hookDisabled` fail-closed 释放输入与 5s `IsInputKeyDown` 重试退避。
- **11 模块单屏控制台与实机 UX 全量落地**：永久移除 6 个旧 7 页模块（净减 3,050+ 行），落地「再生产 N 个」增量批次（8 列 `completed` 持久化与预留释放）、中文化帕鲁/设施/远征名、据点地图坐标 `(X, Y)`、实时远征状态与 `FDateTime` 倒计时、红（`error`）/ 琥珀（`warn`）告警分离、一键核验接管弹窗、裸 `F10`、6 级 UTF-8 容错模糊搜索及 `中 / EN` 切换（实验性远程派单与自动远征保持默认关闭）。
- **L1–L4 完整验证**：L1 `11` 核心脚本部署一致（`DEPLOY_SHA256_DIFF=0`，0 协程）；L2 `luac54 -p` **12/12**（0 错误、0 禁用原生接口）+ 独立 `team-reviewer` **`APPROVE`**；L3 `lua54 tests/run.lua` **99/99 通过**（含 GameThread hook 模式 0 跨线程调用验证）；L4 发布候选隔离实机 PID `3040` 冷开窗 `1.0 ms`（预览 `229.0 ms / cpu 85.0 ms / 14 slices / slowest 8.0 ms`）、20+ 次快速连按 `F10`（`11–24 ms`，**0 崩溃、0 Lua 报错**）、`AIcore ×76` 接单与 `融焰娘`（手工作业 Lv.10）自动派工、活跃刷新 `50–59 ms`（`snap=12–34 ms`）。详见 [测试报告](docs/TEST_REPORT.md)。

[下载 GitHub 正式版 v0.7.0](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.7.0)

**历史候选基线**（`v0.7.0-rc.1` / `v0.7.0-rc.2`，2026-11-29 ~ 2026-12-02）：完成单屏 11 模块精简重构、7 项 UX 补丁与初始开窗分片预览候选（[下载 v0.7.0-rc.1](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.7.0-rc.1)）。

中间开发版本的变更见 [变更日志](CHANGELOG.md)。

**历史里程碑基线**（`v0.5.0-rc.1` / `v0.5.0-rc.2`，2026-11-29）：引入目标驱动式规划（`planner.nextForGoals`、`goals-<profile>.tsv`、3 次失败指数退避）与无崩溃公会实时帕鲁派工（`industrial_workforce.lua:scanLiveWorkers`，`DEPLOY_SHA256_DIFF=0`，47/47 回归及底层原语隔离实测）；旧 7 页 HUD 相关模块已于 `v0.7.0` 系列精简移除。

- [安装、升级、操作与回滚](PalIndustrialController/README.md)
- [兼容性、实现审查与测试报告](docs/TEST_REPORT.md)
- [开发交接清单](docs/HANDOFF.md)
- [变更日志](CHANGELOG.md)

## English

A streamlined **11-module** UE4SS Lua mod for local host worlds in Palworld running on a **100% single-threaded GameThread runtime**. Set per-base incremental batch production goals ("Produce N More"), recursively plan multi-base supply chains with cross-camp surplus transfers and anti-overproduction deduction, and dispatch native production and autonomous Pal worker assignments through a **pure single-screen Goal Console (toggle with bare `F10`) + 2 lightweight in-place pooled modals** (Pending Review & Takeover Modal and Exception Detail Modal).

**v0.8.0** (2026-12-07) adds stock maintenance targets, goal priorities, shared prerequisite batches, remote production across bases, base specialization, throughput and ETA estimates, and protection for player-owned orders. Remote production is enabled by default. Automatic expeditions are opt-in. [Download v0.8.0](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.8.0) · [Changelog](CHANGELOG.md)

**Historical release v0.7.0** (2026-12-04). [GitHub release](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.7.0)
- **100% Single-Threaded GameThread Runtime**: Replaced off-GameThread `RegisterKeyBind` / `LoopAsync` / `ExecuteWithDelay` / `ExecuteInGameThread` in live Palworld with a single `RegisterHook("/Script/Pal.PalHUDInGame:TickWorldHUDs", ...)` GameThread heartbeat + `RegisterLoadMapPreHook` (retaining automatic legacy fallback if `TickWorldHUDs` is unavailable), eliminating UE4SS `2281fa31` multi-thread `lua_State` corruption crashes on rapid `F10` toggles.
- **Zero-Coroutine Main-Thread Sliced Preview & Input Guard**: Removed all Lua coroutines (incompatible with UE4SS UObject metamethods); an 11-phase main-thread stepper (`game.createPreviewStepper`) advances at a `6 ms`/frame budget behind a lightweight `showLoading` placeholder, paired with `F10` `150 ms` debounce (cleared on `Esc`/Close), `SetInputMode_GameAndUIEx`, cached-widget `UButton:IsPressed()` edge detection, `200 ms` GameThread live search polling (no Spacebar keybind hijack), and `frameTimers` queue (`120 ms` / `200 ms` Escape CommonUI anti-pause swallow).
- **Hot-Path & UMG Optimizations**: Fixed `hasInFlightDelivery()` to exclude `kind == "T"` manual-review transfers (eliminating spurious 8s sync scans while paused/closed); zero-closure `pcall` helpers across `industrial_game.lua`, `industrial_workforce.lua`, and `industrial_panel.lua`; cached `findGoalCandidates` & O(1) `stationsByOutput`/`gatherersByOutput` lookups; steady-state UMG pool skips unchanged layout/collapsed widgets & memoizes `wrapText`; unconditional authoritative `refresh()` + `campId` validation on `upsertGoalAndStart`; fail-closed `hookDisabled` input release & 5s `IsInputKeyDown` retry backoff.
- **Streamlined 11-Module Single-Screen Goal Console**: Permanently removed 6 obsolete 7-tab modules (-3,050+ lines), incremental batch goals ("Produce N More" with 8-col `completed` persistence & reserve release), localized Chinese Pal/station/mission names, base map coords `(X, Y)`, live expedition Pal status & `FDateTime` countdown, Red (`error`) / Amber (`warn`) alert split, 1-click Review & Takeover modal, bare `F10`, 6-tier UTF-8 tolerant fuzzy search, and `中 / EN` toggle. (Experimental remote dispatch and auto-expedition remain default OFF.)
- **Verified L1–L4**: L1 11 pure Lua scripts deployed (`DEPLOY_SHA256_DIFF=0`, 0 coroutines); L2 `luac54 -p` **12/12** (0 errors, 0 banned APIs) + independent `team-reviewer` **`APPROVE`**; L3 `lua54 tests/run.lua` **99/99 passed** (proving 0 off-GameThread hook/timer calls in GameThread mode); L4 isolated live release-candidate testing (2026-12-04, PID `3040`) confirmed cold first `F10` open `1.0 ms` (`Inventory preview elapsed=229.0 ms cpu=85.0 ms slices=14 slowest=8.0 ms`), 20+ consecutive rapid `F10` toggles (`11–24 ms`, **0 crashes, 0 Lua errors**), `AIcore ×76` acceptance & `融焰娘` (Handiwork Lv.10) auto-dispatch, and active `Refresh timings total=50–59 ms` (`snap=12–34 ms`). See [docs/TEST_REPORT.md](docs/TEST_REPORT.md).

**Historical Baseline (`v0.5.0-rc.2`, 2026-11-29)**:
- **Crash-Free Guild-Wide Live Worker Reader (`industrial_workforce.lua:scanLiveWorkers`)**: joins `FindAllOf("PalBaseCampWorkerDirector")` (`BaseCampId` + `CharacterContainer.ID.ID`) with `FindAllOf("PalIndividualCharacterParameter")` (`SaveParameter.SlotId.ContainerId.ID`) and `PalWorkBase.AssignRepInfoArray.Items` (`isFixed`/`fixedWorkId`) with zero `SlotArray`, `GetHandle()`, `TryGetIndividualParameter()`, `MonsterParameterDataTable:ForEachRow`, or `PalPlayerDataPalStorage` traversal.
- **Live Autonomous Pal Dispatch & Auto-Release (`dispatchPlan` / `assignWorker` / `unassignWorker` / `runPalAutoDispatch`)**: `cfg.palAutoDispatch = true` by default, while keeping unverified `experimentalRemoteDispatch = false` and `experimentalPalAutoAssign = false` strictly default OFF. Uses L4-verified `RequestFixedAssignWorkInBaseCamp_ToServer` (deep-copied plain Lua structs) and `RequestUnassignWorkInBaseCamp_ToServer`.
- **Historical Verification**: `v0.5.0-rc.2` passed L1 (`DEPLOY_SHA256_DIFF=0`), L2 (`18/18` + `team-reviewer` `APPROVE`), L3 (`47/47`), and L4 isolated primitive probe (2026-11-29 PID `10692`). See [docs/TEST_REPORT.md](docs/TEST_REPORT.md).

## 许可证 · License

[MIT](LICENSE)
