# 帕鲁工业总控 · Pal Industrial Controller

《幻兽帕鲁》的 UE4SS Lua MOD（**11 个纯核心模块**）。支持按据点设定「再生产 N 个」增量批次目标与跨据点余量调拨/递归补货，安排当前据点设施生产与帕鲁自主派工；采用**纯单屏极简「目标控制台」（`F10` 一键开关）+ 2 个就地轻量弹窗**（待核验订单/调拨接管弹窗与异常详情弹窗），内置据点游戏坐标 `(X, Y)`、实时远征帕鲁与倒计时、红/琥珀分级告警、输入法空格即时容错搜索、`中 / EN` 切换与自适应防卡顿刷新。

**v0.7.0-rc.2**（2026-12-01/02，本地候选版）

- **纯单屏极简架构**：永久移除旧 7 页高级管理面板及 6 个废弃模块（净减 3,050+ 行），收敛为 11 个纯核心 Lua 脚本 + 单屏控制台 + 2 个就地池化弹窗，并向后兼容读取旧 `config-*.tsv`。
- **最新实机 UX 改进与热键改版**：面板开关由 `Ctrl+F10` 改为裸 **`F10`**（消除 `Ctrl` 翻滚冲突）；卡片 1 新增实时远征派遣帕鲁中文名/数量/战力与 `FDateTime` 倒计时、据点地图坐标 `(X, Y)`；卡片 2 严格分离红（`error`）/ 琥珀（`warn`）告警并支持点击直接打开 3 行核对弹窗一键「✓ 已核对 · 解锁并继续运行」；搜索框支持输入法 `Space`（`50 ms`）纯内存即时过滤及 6 级 UTF-8 容错模糊搜索，后台保持 `LoopAsync(8000)` 自适应刷新并内置 5 ms 分片预览扫描 + 轻量占位窗候选（见 [开发交接清单](docs/HANDOFF.md)）。
- **验证状态**：L1 源码已更新（注：游戏目录当前仍保留 `2026-12-02` 分片预览候选之前的 11 脚本构建），L2 `luac54 -p` **12/12**（0 错误、0 禁用接口），L3 `tests/run.lua` **88/88 通过**；L4 隔离存档已在单屏精简构建（`01`/`02` 会话）实机确认 0 Lua 报错、中文帕鲁名（`熔焰娘`/`花丽娜`）与 `MachineParts ×10` 批次交付，**最新 7 项 UX 补丁、裸 `F10` 及分片预览开窗候选尚待独立审查与实机验收**。详见 [测试报告](docs/TEST_REPORT.md)。

**v0.7.0-rc.1**（2026-11-29，公开基线）

- 搜索物品、选择据点和数量，然后点击「设定并执行」。目标控制台显示库存、可造量、派工及可追溯的异常。修复早期开窗崩溃，加入刷新节流与远征失败回滚，自动派遣默认关闭，奖励在原版远征所领取。Lua 语法检查 18/18，自动回归 56/56 并通过隔离复验。

[下载 GitHub 候选版](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.7.0-rc.1)

中间开发版本的变更见 [变更日志](CHANGELOG.md)。

**历史里程碑基线**（`v0.5.0-rc.1` / `v0.5.0-rc.2`，2026-11-29）：引入目标驱动式规划（`planner.nextForGoals`、`goals-<profile>.tsv`、3 次失败指数退避）与无崩溃公会实时帕鲁派工（`industrial_workforce.lua:scanLiveWorkers`，`DEPLOY_SHA256_DIFF=0`，47/47 回归及底层原语隔离实测）；旧 7 页 HUD 相关模块已于 `v0.7.0-rc.2` 精简移除。

- [安装、升级、操作与回滚](PalIndustrialController/README.md)
- [兼容性、实现审查与测试报告](docs/TEST_REPORT.md)
- [开发交接清单](docs/HANDOFF.md)
- [变更日志](CHANGELOG.md)

## English

A streamlined **11-module** UE4SS Lua mod for local host worlds in Palworld. Set per-base incremental batch production goals ("Produce N More"), recursively plan multi-base supply chains with cross-camp surplus transfers and anti-overproduction deduction, and dispatch native production and autonomous Pal worker assignments through a **pure single-screen Goal Console (toggle with bare `F10`) + 2 lightweight in-place pooled modals** (Pending Review & Takeover Modal and Exception Detail Modal).

**v0.7.0-rc.2** (2026-12-01/02, local candidate):
- **Single-Screen Streamlining**: Removed the obsolete 7-tab Advanced Management UI and 6 dedicated modules (-3,050+ lines total), leaving 11 pure core scripts with backwards-compatible loading of legacy `config-*.tsv` files.
- **7 Live-UX Improvements, Bare `F10` Hotkey & Sliced Preview Candidate**: Switched panel toggle from `Ctrl+F10` to bare **`F10`** (avoiding Palworld's `Ctrl` dodge-roll conflict); added live expedition Pal status & `FDateTime` countdown in Card 1; added base in-game map coordinates `(X, Y)`; separated red (`error`) vs amber (`warn`) alerts in Card 2; added 1-click Review & Takeover modal with fail-closed `acknowledgeAndResume`; added IME `Space` (`50 ms`) pure-Lua in-memory live search and 6-tier UTF-8 tolerant fuzzy search; restored `LoopAsync(8000)` adaptive polling and added a 5 ms sliced preview scan + lightweight loading window candidate (see [docs/HANDOFF.md](docs/HANDOFF.md)).
- **Verification**: L1 source updated (the 2026-12-02 sliced-preview candidate is not yet deployed to the game folder), L2 `luac54 -p` **12/12** (0 errors, 0 banned APIs), L3 `tests/run.lua` **88/88 passed**. L4 isolated live sessions (`01`/`02`) verified 0 Lua errors, 0 crashes, Chinese Pal names, and `MachineParts ×10` batch delivery on the prior streamlined build; **the latest 7-item UX patch, bare `F10`, and sliced-preview candidate are pending independent review and live verification**. See [docs/TEST_REPORT.md](docs/TEST_REPORT.md).

**Historical Baseline (`v0.5.0-rc.2`, 2026-11-29)**:
- **Crash-Free Guild-Wide Live Worker Reader (`industrial_workforce.lua:scanLiveWorkers`)**: joins `FindAllOf("PalBaseCampWorkerDirector")` (`BaseCampId` + `CharacterContainer.ID.ID`) with `FindAllOf("PalIndividualCharacterParameter")` (`SaveParameter.SlotId.ContainerId.ID`) and `PalWorkBase.AssignRepInfoArray.Items` (`isFixed`/`fixedWorkId`) with zero `SlotArray`, `GetHandle()`, `TryGetIndividualParameter()`, `MonsterParameterDataTable:ForEachRow`, or `PalPlayerDataPalStorage` traversal.
- **Live Autonomous Pal Dispatch & Auto-Release (`dispatchPlan` / `assignWorker` / `unassignWorker` / `runPalAutoDispatch`)**: `cfg.palAutoDispatch = true` by default, while keeping unverified `experimentalRemoteDispatch = false` and `experimentalPalAutoAssign = false` strictly default OFF. Uses L4-verified `RequestFixedAssignWorkInBaseCamp_ToServer` (deep-copied plain Lua structs) and `RequestUnassignWorkInBaseCamp_ToServer`.
- **Historical Verification**: `v0.5.0-rc.2` passed L1 (`DEPLOY_SHA256_DIFF=0`), L2 (`18/18` + `team-reviewer` `APPROVE`), L3 (`47/47`), and L4 isolated primitive probe (2026-11-29 PID `10692`). See [docs/TEST_REPORT.md](docs/TEST_REPORT.md).

## 许可证 · License

[MIT](LICENSE)
