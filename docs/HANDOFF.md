# PalIndustrialController 开发交接（v0.7.0-rc.1 → Codex 接手）

## Codex 接手记录（2026-11-29）

- `main` 基线 `08cf655`。保留工作区已有改动。崩溃修复改动在 `PalIndustrialController/Scripts/main.lua`、`industrial_panel.lua` 和 `industrial_i18n.lua`。
- 原始转储的 GameThread 在 `UE4SS.dll+0xc215c3` 读取 `[rax+8]` 时发生异常，`rax=0x98`。调用链经 `LuaType::push_boolproperty` 进入 native post-hook 的返回值封装。调用方 MapCollectablesNative 的 `0x870dd` 帧返回自 `ProcessEvent`，传入的 UFunction 由该模块解析为 `/Script/Pal.PalHUDService:IsAnyOverlayUIActive`。隔离诊断运行完成了全部四段扫描与首帧绘制。
- 移除了 `PalHUDService` 和 `PalHUDInGame` 的两个布尔返回值钩子。使用现有的 CommonUI／控制器／Pawn 输入隔离，关窗时直接读取原生 HUD 状态。两处游戏字体显示为替换字符的箭头改用 `>`，暂停按钮使用纯文字。未修改 UE4SS 或其他 MOD。
- 部署 17 个脚本，`DEPLOY_SHA256_DIFF=0`。静态检查 18/18，Lua 回归 56/56，独立审查通过。实机证据见 [测试报告](TEST_REPORT.md) 的 Codex 接手记录。

发布前复核发现自动领奖绕过任务日志和双端核验，公开包移除该调拨路径，改为原版远征所手动领取。维护者随后确认实机使用及开源授权。

以下为历史交接与崩溃现场记录。

> 更新时间：2026-11-29 23:20（UTC+8）
>
> **当前状态一句话总结**：`v0.7.0-rc.1` 已完成 **彻底删除语音功能、修复远征选帕鲁致终端帕鲁置灰锁死、重构刷新性能与连点防崩、第一性原理极简 2 卡片目标控制台 UI**，并已通过 L1 部署一致（17 个纯 Lua 模块，`DEPLOY_SHA256_DIFF=0`）、L2 静态检查（18/18 `luac54 -p` 0 错误）与独立审查修复闭环、L3 自动回归（**56 / 56 全绿**）。
>
> **⚠️ P0 阻塞问题（L4 未通过）**：隔离存档实测加载 `v0.7.0-rc.1` 正常（0 加载报错），但**按下 `Ctrl+F10` 打开面板瞬间发生 UE4SS 原生崩溃**（`EXCEPTION_ACCESS_VIOLATION reading address 0x00000000000000a0`）。Codex 接手后**首要任务是定位并修复该开窗崩溃**，随后完成 `v0.7.0-rc.1` L4 隔离实机验收。

---

## 1. P0 阻塞崩溃现场与高价值定位线索（优先排查）

- **复现时间**：`2026-11-29 23:18:10`
- **隔离存档进程**：`Palworld-Win64-Shipping.exe`（PID `15960`，`-UserDir="%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance"`）
- **崩溃目录**：`%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance\Saved\Crashes\<崩溃目录>`
- **UE4SS 日志**：`<Palworld>\Mods\NativeMods\UE4SS\UE4SS.log`
- **异常签名**：
  - `Unhandled Exception: EXCEPTION_ACCESS_VIOLATION reading address 0x00000000000000a0`
  - 调用栈：`UE4SS + c215c3 -> c130fc -> 29220e -> 28efda -> 2a5fd0 -> 2a6719 -> 2a5b6e -> 2dc323 -> 45d4dd -> 45e105 -> Palworld-Win64-Shipping + ...`
- **关键线索（务必优先核对）**：
  1. **日志断在扫描完成前**：`UE4SS.log` 在 `23:17:49` 加载完成 `[PalIndustrialController] Loaded v0.7.0-rc.1` 后无新输出；`23:18:10` 玩家按 `Ctrl+F10` 时，**连 `Manual inventory scan elapsed=...` 都未打印就已崩溃**。说明崩溃发生在 `handle("toggle")` 执行早期——极可能在 `game.player()` / `game.snapshot(context)`（`readStorage` / `readStations` / `readGatherers` / `readExpeditions`）内部，或 `panel.render` 中某 UMG 调用（若 `toggle` 先创建/渲染或首帧触发）。
  2. **偏移量 `0x00A0` 精准线索**：地址 `0x00000000000000a0` 是典型的 **空指针 + `0xA0` 成员解引用**。在 `<Palworld>\Mods\NativeMods\UE4SS\CXXHeaderDump\Pal.hpp` 中，`UPalMapObjectConcreteModelBase::InstanceId`（`FGuid`）偏移量正好是 **`0x00A0`**。重点检查：
     - `industrial_game.lua`：`readStations`（新增 `stationRecipesCache`）、`readExpeditions`（`v0.7.0-rc.1` 新重构的轻量读取路径）、`readGatherers`、`readStorage` 中任何对 `model` / `concreteModel` / `InstanceId` / `GetInstanceId()` / `FindAllOf` 元素未校验 `IsValid()` 或访问无效 C++ 对象的路径；
     - `industrial_panel.lua`：`v0.7.0-rc.1` 精简控件池（`drawGoalConsole`、`buildWindow`、`setVisible`、`clearTextFocus`、`ensureWidgets` 等）中是否访问了已移除/为 `nil`/无效的控件句柄；
     - `main.lua`：`toggle` / `refresh` / `refreshing` 锁逻辑变化。
  3. **基线对照**：上一版 `v0.6.0-rc.3` 在同一隔离存档中 **`Ctrl+F10` 开窗正常**（`22:56:03` 正常打开与操作，直到连续狂点刷新约 20 次才触发旧的 `GetSelectableMissionInfos` 崩溃 `<崩溃目录>`）。因此重点排查 `v0.6.0-rc.3 -> v0.7.0-rc.1` 改动的代码即可快速定位（可用临时打点日志逐段隔离 `toggle` → `snapshot` → `render`）。

---

## 2. v0.7.0-rc.1 已完成改动与模块现状（17 个纯 Lua 模块）

所有更改当前处于**未提交（uncommitted）**工作区状态（包含 `v0.5.0-rc.1` 至 `v0.7.0-rc.1` 全部迭代），且已镜像部署至 `<Palworld>\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts\`（`DEPLOY_LUA=17`，`DEPLOY_SHA256_DIFF=0`）。

### 本轮（v0.7.0-rc.1）已完成修复
1. **语音功能彻底删除**：
   - 已从仓库与部署目录删除 `industrial_voice.lua`、`voice_listen.ps1`、`voice_daemon.ps1`、`Start-VoiceBridge.vbs`、部署目录 `asr/`、临时 `voice-*` 文件及 `.local/asr/`；
   - `main.lua`、`industrial_panel.lua`、`industrial_dashboard.lua`、`industrial_i18n.lua`、`tests/run.lua`、`README.md`、`CHANGELOG.md` 中所有语音代码、`F6` 热键、UI 按钮与语音测试已清除；后台语音守护进程已终止。
2. **修复终端帕鲁被远征所置灰/禁用问题（`industrial_game.lua`）**：
   - 根因：旧版 `startExpedition` 调用 `RequestSelectAuto*()` 预选帕鲁后，一旦 `CanStartMission()` 为 `false` 或启动失败即直接 `return`，未释放预选导致帕鲁停留在远征预选态而在帕鲁终端置灰不可用。
   - 修复：新增 `didSelect` 追踪，只要执行过选帕鲁且最终未成功进入 `State == 2`（含异常路径），强制回滚调用 `um:RequestUnselectAll()`（兜底 `model:RequestUnselectAll_ServerInternal(playerId)`）；补充 `unselectExpeditionPals(context, expedition)` 与基于多箱子实际 `StackCount` 增量校验的 `collectExpeditionRewards`。
   - **注意（旧存档残留）**：当前隔离存档内如果仍有 `v0.6.0-rc.3` 留下的已预选帕鲁，需在游戏内远征所点一次「全部取消选择」（或触发一次 `unselectExpeditionPals`）才能解除旧置灰状态。
3. **刷新卡顿与连点卡退加固（`industrial_game.lua`、`main.lua`）**：
   - `readStations` 增加 60 秒单设备配方列表缓存 `stationRecipesCache`；
   - `readExpeditions` 改为轻量路径，移除每次刷新触发的 `FindAllOf("PalUIMapObjectCharacterTeamMissionModel")` 与 `GetSelectableMissionInfos(out)`（旧版每次耗时 260–289ms 且连刷 ~20 次后崩溃），改由 `runExpeditionCycle` 按需调用 `resolveExpeditionDetails`（180 秒缓存）；
   - `manualRefresh` 增加 1.5 秒防抖；`refresh()` 内置统一 `refreshing` 重入锁；`workforce.scanLiveWorkers` 增加 15 秒 `lastWorkforceScanAt` 节流。
4. **第一性原理极简 UI 重构（`industrial_panel.lua`、`industrial_dashboard.lua`、`industrial_i18n.lua`）**：
   - 目标控制台精简为：4 元素极简顶栏（标题/状态点、`↻ 刷新`、`高级管理 ▸`、`✕`）+ 6 控件单行命令条（搜索框、搜索按钮、数量、据点切换、绿色一键 **`▶ 设定并执行`**、全局 **`⏸ 暂停运行 / ▶ 继续运行`**）+ 多页候选项条（`[‹] 1/N [›]`，展示 `存X/可造Y`）+ 左侧宽敞 7 行目标列表 + 右侧仅保留 2 张卡片（卡片 1：工厂状态 + 已派遣帕鲁 + 远征控制；卡片 2：警戒红可点击异常列表 → 点击展开异常追溯与一键重试弹窗）。

### 模块清单（17 个纯 Lua 模块，结构严禁变动）
目录保持 `PalIndustrialController/enabled.txt` + `PalIndustrialController/Scripts/*.lua`：
- `main.lua`：UE4SS 入口、热键、防抖/重入锁刷新、自主执行调度、帕鲁自动派工、远征周期、异常诊断与双视图分发
- `industrial_game.lua`：动态据点/仓库/设备/采集点/远征所快照、配方缓存、下单/调拨、帕鲁固定指派/释放、远征安全启停与回滚
- `industrial_goal.lua`：分据点生产目标持久化、滞回维持、指数退避
- `industrial_planner.lua`：递归规划、跨据点真实余量调拨、`maxCraftable` 递归可造量
- `industrial_workforce.lua` / `industrial_workforce_opt.lua`：零崩溃全公会帕鲁实时读取与自动派工/释放算法
- `industrial_panel.lua` / `industrial_dashboard.lua` / `industrial_i18n.lua`：极简目标控制台 + 7 页高级管理 HUD、输入/IME 隔离、双语词条
- `industrial_journal.lua` / `industrial_config.lua` / `industrial_advisor.lua` / `industrial_history.lua` / `industrial_forecast.lua` / `industrial_simulator.lua` / `industrial_blueprint.lua` / `industrial_api.lua`：日志/配置/顾问/统计/预测/模拟/蓝图/开放 API

---

## 3. 四级验证现状（如实汇报）

| 级别 | 状态 | 精确证据 |
| --- | --- | --- |
| **L1 代码编写完成** | ✅ 已完成 | 17 个纯 Lua 模块与 `tests/run.lua` 已落盘并同步至部署目录（`DEPLOY_LUA=17`，`DEPLOY_SHA256_DIFF=0`）；语音脚本与模型全部清理。 |
| **L2 静态检查通过** | ✅ 已通过 | `.local\lua54\native\luac54.exe -p` 校验全部 **18 / 18** 个 Lua 文件（`0` 错误）；独立只读审查员（`team-reviewer`）检出 1 P1 + 3 P2 + 2 P3，所有 P1/P2 与顾问节流均已修复复验。 |
| **L3 自动化测试通过** | ✅ 已通过 | `.local\lua54\native\lua54.exe tests/run.lua` **56 / 56 全绿**。 |
| **L4 实际游戏验证** | ❌ **未通过（P0 开窗崩溃）** | 隔离存档 PID `15960` 成功加载 `[PalIndustrialController] Loaded v0.7.0-rc.1`（0 加载报错），但 `23:18:10` 按 `Ctrl+F10` 打开面板立即崩溃（`EXCEPTION_ACCESS_VIOLATION` @ `0x00000000000000a0`，见第 1 节）。 |

---

## 4. 硬性红线与工具链路径（Codex 必须遵守）

1. **禁止触碰原生崩溃接口**：严禁调用 `MonsterParameterDataTable:ForEachRow`、`PalPlayerDataPalStorage.TargetContainer.SlotArray` 与 `WorkerDirector.CharacterContainer` 槽位句柄；新增/修改任何引擎 API 必须先在 `<Palworld>\Mods\NativeMods\UE4SS\CXXHeaderDump\Pal.hpp` / `Pal_enums.hpp` / `UMG.hpp` 核对精确签名与字段偏移。
2. **禁止在非 GameThread 访问 UObject/UMG**；保持 `RegisterKeyBind` 回调仅做轻量入队再 `ExecuteInGameThread`。
3. **存档与目录红线**：
   - 严禁修改目录结构或动正式存档；隔离测试固定使用 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`（世界 `<隔离世界>`）；
   - 严禁覆盖备份 `PalIndustrialController-original-before-p0-acceptance` 与 `PalIndustrialController-backup-before-v040rc2`。
4. **工具路径**：
   - 仓库：`<repo>`
   - 部署：`<Palworld>\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\`
   - Lua 5.4：`.local\lua54\native\lua54.exe` / `.local\lua54\native\luac54.exe`（Windows 沙箱内可能报 `Illegal System DLL Relocation`，需在沙箱外执行）
   - 进程检查：启动游戏后核对 `Win32_Process` 命令行确认包含 `-UserDir=...PalIndustrialP0Acceptance`。
5. **当前后台任务与子智能体**：全部清空为 **0**（无运行中游戏进程、无语音守护、无活跃子智能体）。

---

## 5. Codex 接手行动清单

1. **修复 P0 开窗崩溃**：
   - 读取 `%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance\Saved\Crashes\<崩溃目录>\CrashContext.runtime-xml` 与 `UE4SS.log`；
   - 优先排查 `v0.7.0-rc.1` 在 `industrial_game.lua`（`readStations` / `readExpeditions` / `InstanceId` 偏移 `0xA0`）、`main.lua`（`toggle` / `refresh`）、`industrial_panel.lua`（极简 UI 控件池）的改动，加阶段打点定位崩溃精确行并根治；
2. **补齐 L1–L3 验证与独立审查**：
   - 同步部署至游戏 MOD 目录并核验 `DEPLOY_SHA256_DIFF=0`；
   - 跑通 `luac54 -p`（18/18 0 错误）与 `lua54 tests/run.lua`（全绿）并由独立 reviewer 审查；
3. **完成 `v0.7.0-rc.1` 隔离存档 L4 实测**：
   - 启动隔离存档，按 `Ctrl+F10` 稳定打开极简目标控制台，0 崩溃 / 0 Lua 报错；
   - 验证 `↻ 刷新` 响应迅速（明显低于旧版 ~280ms），连续点击 10+ 次防抖不卡退；
   - 验证极简 2 卡片 UI 布局清晰、搜索多页翻页（`存X/可造Y`）、一键 `▶ 设定并执行` 生效、警戒红异常点击追溯弹窗正常；
   - 验证远征所派发/失败回滚不再令终端帕鲁置灰（提醒玩家先在远征所点一次「全部取消选择」清理旧存档残留）；
4. **L4 全部通过后再提交与发版**：更新 `docs/TEST_REPORT.md` 记录真实 L4 证据，再按用户确认决定是否 `git commit` 与发版。
