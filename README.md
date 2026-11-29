# 帕鲁工业总控 · Pal Industrial Controller

《幻兽帕鲁》的 UE4SS Lua MOD。支持按据点设定工业生产目标与滞回维持，系统按公会已读取的据点、原版配方和设备规划跨据点余量调拨与递归补货，安排角色所在据点生产；内置默认直达的极简「目标控制台」与一键切换的七页冰青半透明科幻玻璃 HUD（`1720×940`）、只读工业顾问、真实产耗趋势与需求预测、工业模拟、蓝图导出与开放扩展 API。

**v0.7.0-rc.1**（2026-11-29）

- 搜索物品、选择据点和数量，然后点击「设定并执行」。目标控制台显示库存、可造量、派工及可追溯的异常。
- 修复 `Ctrl+F10` 开窗崩溃，加入手动刷新节流，并移除语音模块。远征启动失败时清理预选队伍。自动派遣默认关闭，奖励在原版远征所领取。
- Lua 语法检查 18/18，自动回归 56/56。隔离存档实测验证了开窗、连点刷新、一键生产、异常追溯和远征回滚，维护者另行确认了游戏内表现。详见 [测试报告](docs/TEST_REPORT.md)。

[下载 GitHub 候选版](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.7.0-rc.1)

中间开发版本的变更见 [变更日志](CHANGELOG.md)。

**v0.5.0-rc.1**（2026-11-29）基线能力保留：**目标驱动式自主工业系统升级**——默认直达极简「目标控制台（Goal Console）」与一键切换 7 页冰青半透明科幻玻璃 HUD（`1720×940`）、分据点持久化 `goals-<profile>.tsv`（滞回维持 + 3 次失败指数退避 `15s -> 30s -> 60s`）与跨据点余量优先防超产规划（`planner.nextForGoals`）。

- [安装、升级、操作与回滚](PalIndustrialController/README.md)
- [兼容性、实现审查与测试报告](docs/TEST_REPORT.md)
- [开发交接清单](docs/HANDOFF.md)
- [变更日志](CHANGELOG.md)

## English

A UE4SS Lua mod for local host worlds in Palworld. Set per-camp production goals with hysteresis maintenance, recursively plan multi-base supply chains with cross-camp surplus transfers and anti-overproduction deduction, dispatch native production and autonomous Pal worker assignments at the player's current base, and operate everything through a minimal **Goal Console** (`Ctrl+F10` default landing view) with one-click switching (**「高级管理 >」** / **「← 目标控制台」**) to the full 7-tab translucent ice-cyan sci-fi glass UMG dashboard (`1720×940`).

**v0.5.0-rc.2** (2026-11-29) delivers the **Live Autonomous Pal Dispatch Upgrade** on top of the `v0.5.0-rc.1` goal-driven baseline:
- **Crash-Free Guild-Wide Live Worker Reader (`industrial_workforce.lua:scanLiveWorkers`)**: joins `FindAllOf("PalBaseCampWorkerDirector")` (`BaseCampId` + `CharacterContainer.ID.ID`) with `FindAllOf("PalIndividualCharacterParameter")` (`SaveParameter.SlotId.ContainerId.ID`) and `PalWorkBase.AssignRepInfoArray.Items` (`isFixed`/`fixedWorkId`) with zero `SlotArray`, `GetHandle()`, `TryGetIndividualParameter()`, `MonsterParameterDataTable:ForEachRow`, or `PalPlayerDataPalStorage` traversal; extracts unwrapped `PassiveSkillList`, `GetWorkSuitabilityRankWithCharacterRank`, `GetCraftSpeed_withBuff_WorkSuitability`, health/SAN/stomach/sleep/nocturnal/expedition status, and Monitoring Stand `OffWorkSuitabilityList`.
- **Live Autonomous Pal Dispatch & Auto-Release (`dispatchPlan` / `assignWorker` / `unassignWorker` / `runPalAutoDispatch`)**: `cfg.palAutoDispatch = true` by default (1-click toggle in the Goal Console right top card via `togglePalAutoDispatch`), while keeping unverified `experimentalRemoteDispatch = false` and `experimentalPalAutoAssign = false` strictly default OFF. Uses L4-verified `RequestFixedAssignWorkInBaseCamp_ToServer` (deep-copied plain Lua structs) and `RequestUnassignWorkInBaseCamp_ToServer`, while strictly protecting player fixed-assigned Pals, `OffWorkSuitabilityList`, Pals active on other stations, critical infrastructure (`4` Electricity / `11` Cooling / `13` Ranch), disabled stations, and conflicting mods (`PalWorkPriority` / `PalAutoAssign` / `AutoBaseManager`).
- **Station Runtime & Advisor Compatibility**: fixes `inferSuitabilityFromMaster` ordering (`ElectricCooler -> 11`, `ElectricFurnace -> 1`, `Medicine -> 10` before `Electric -> 4`), collects `workId`/`workGuid`/`workState`/`assignableFixedType`/`maxWorkers` and `AssignRepInfoArray.Items`, and supports both boolean `pal.sick` + numeric `pal.sickType` and legacy numeric `pal.sick`.
- **Verification**: `v0.5.0-rc.2` passed L1 deployment sync (`DEPLOY_SHA256_DIFF=0`, temporary `PalIndustrialPalProbe` removed), L2 static checks (`18/18` `luac54 -p` + `Pal.hpp`/`Pal_enums.hpp` contract checks + `team-reviewer` `APPROVE`), L3 automated regression (`47/47` in `tests/run.lua`), and **L4 isolated primitive probe verification** (2026-11-29 PID `10692`: safely read 17 live workers across 3 bases and completed `StationDeforest2_0` fixed-assign + unassign roundtrip with 0 crashes / 0 Lua errors); full `v0.5.0-rc.2` end-to-end live integration acceptance is pending. See [docs/TEST_REPORT.md](docs/TEST_REPORT.md).

## 许可证 · License

[MIT](LICENSE)
