# PalIndustrialController 开发交接（v0.7.0-rc.1 → Codex 接手）

## 2026-12-04 v0.7.0 正式开源发布收尾

- **工业总控开窗卡顿与连按崩溃修复已通过隔离验收**：
  - **100% 单线程 GameThread 运行时**：实机环境已用单一 `RegisterHook("/Script/Pal.PalHUDInGame:TickWorldHUDs", ...)` GameThread 心跳 + `RegisterLoadMapPreHook` 替代跨线程 `RegisterKeyBind` / `LoopAsync` / `ExecuteWithDelay` / `ExecuteInGameThread`（保留传统回退），根治 UE4SS `2281fa31` 连按 `F10` 的多线程 `lua_State` 崩溃。
  - **零协程主线程分片预览与热路径/UMG 优化**：已移除所有 Lua 协程，落地 11 阶段 `6 ms`/帧预算的 `game.createPreviewStepper` + `showLoading` 占位窗、`F10` `150 ms` 防抖、`SetInputMode_GameAndUIEx`、使用缓存控件的 `UButton:IsPressed()` 边缘检测、`200 ms` GameThread 实时搜索轮询、`frameTimers`（`120 ms` / `200 ms` `Esc` 防误暂停吞键）、`hasInFlightDelivery()` 排除 `kind == "T"` 修复、零闭包 `pcall`、O(1) 产出索引与候选缓存、稳态 UMG 布局跳过及 `wrapText` 记忆化、`upsertGoalAndStart` 权威刷新校验与 `hookDisabled` fail-closed 输入释放。
  - **全级验证结果**：L1 11 个部署脚本与源码一致（`DEPLOY_SHA256_DIFF=0`，0 协程）；L2 `luac54 -p` **12/12** + `team-reviewer` 全部审计 **`APPROVE`**；L3 `lua54 tests/run.lua` **99/99 通过**；L4 发布候选隔离实机 PID `3040`（`-UserDir="%LOCALAPPDATA%\Temp\PalIndustrialP0Acceptance"`）验证冷开窗 `1.0 ms`、20+ 次连按 `F10`（`11–24 ms`）**0 崩溃 / 0 Lua 报错**、`AIcore ×76` 受理与 `融焰娘`（手工作业 Lv.10）自动派工、活跃刷新 `50–59 ms`（`snap=12–34 ms`），维护者确认实机流畅并批准官方 `v0.7.0` GitHub 开源发布。（实验性远程派单与自动远征保持默认关闭。）

## 2026-12-02 交给 Antigravity · 工业总控开窗卡顿修复候选

本地 `main` 基线 `95f4604`。用户要求交回 Antigravity 继续处理。以下候选已在同一工作树落盘，保留原有未提交改动。当前游戏已退出，游戏安装仍为之前的 `v0.7.0-rc.2`，候选未部署、未提交、未实机验证。

| 文件 | 本轮候选 |
| --- | --- |
| `PalIndustrialController/Scripts/main.lua` | `F10` 先显示轻量占位窗或现有快照，再由 `ExecuteWithDelay` 转入 `ExecuteInGameThread`，每轮以约 5 ms 的软预算推进库存与冷物品名称读取。关窗、切图、档案变化和权威刷新取消旧任务。跨帧结果标记 `displayOnly`，绘制使用复制的目标状态。暂停且无在途订单或已接管帕鲁时，周期刷新走分批预览。 |
| `PalIndustrialController/Scripts/industrial_game.lua` | `snapshot(context, checkpoint)` 支持可选暂停点，位置覆盖仓库、设备、配方、采集及远征读取。每个仓库本身保持一次读取，暂停前复制临时配方数组，恢复时检查保留的对象。原同步签名继续可用。 |
| `PalIndustrialController/Scripts/industrial_panel.lua` | 新增 `showLoading(context, language)`，中英文占位窗沿用原有输入捕获，可用鼠标关闭或按 F10／Esc。结果回来后在同一窗口切换到完整控制台。 |

接手先做下面几项，然后部署到隔离存档验收。

1. **核对权威数据边界。** 候选当前在 `snapshot.displayOnly` 时提交增量目标先做同步读取。曾打开过面板并持有旧权威快照时，快速重开后立刻提交仍可能取得旧基线。提交前应统一验证最新库存和据点归属。预览过程中物品可能跨箱移动，其结果仅供显示。当轮同线程读取仍负责完成目标、核销订单、下单和调拨，沿用原子账本。补货运行中或订单在途的周期读取目前仍有整帧开销。
2. **补主入口回归和独立审查。** 定向模拟须覆盖首次开窗先出现占位窗、关闭和切图取消已排队的读操作、跨帧统计提前达到目标不写完成状态、提交时以权威库存计算增量基线。现有 88 项回归通过，未覆盖这组主入口行为。独立审查应核对计时队列失败后的恢复和重新进入时不会发布上个世界的快照。
3. **用同一隔离存档对比改动前后。** 使用 `-UserDir=…/PalIndustrialP0Acceptance`，核验部署哈希，分别量首次开窗、完整窗口出现、反复开关及后台刷新。候选日志提供 `Panel opened elapsed` 和 `Inventory preview elapsed/slices/slowest`。改动前 F10 测得 329 ms 的 HUD 帧间隔，扫描占 211 ms。实机须确认 UE4SS 中的 Lua 协程和原生对象生命周期、Esc 和鼠标恢复、零 Lua 报错，并验证活跃补货仍可下单与交付。
4. **原版背包另做纯原版对照。** 单停工业总控和临时去掉四项背包容量定义时，切页长帧仍复现。本轮尚未测完全无 UE4SS 和其他 MOD 的基线。继续使用隔离存档，对照原版切页。之前测试还原了工业总控启用文件与容量定义，临时计时 MOD 已移出。

验证分级。代码已落盘。上次检查 Lua 语法 12/12 和回归 88/88。快照代理另外强制暂停与恢复 258 次，88 项回归通过；UI 代理模拟中英文占位、窗口复用与关闭恢复输入通过。这一候选暂无实际游戏结果。旧版实测记录见下节及 `%TEMP%/PalIndustrial-InputAB-20261202-024039/`。

## 2026-12-02 原版界面与工业面板点击卡顿排查

- 当前部署为 `v0.7.0-rc.2`，11 个 Lua 脚本与工作树逐文件 SHA-256 一致。本轮仅记录诊断，未改动或部署运行代码。
- F10 开窗经 `main.lua` 的 `schedule → handle → refresh → game.snapshot` 在游戏线程同步扫描。归档位于 `%TEMP%/PalIndustrial-LiveQA-20261201-2258/`。其中 `03-before-stutter-fix-UE4SS.log` 记录 309、246、238 ms，`04-after-stutter-fix-UE4SS.log` 记录 230、175 ms，涵盖 3 据点、24 仓库和 14 设备。计时仅覆盖快照。面板已打开时，左键还会触发控件命中检测，部分操作会重建候选数据并排序，此处尚无实机分段计时。
- 原版界面另行追踪。以实际部署的 Lua 入口模拟刚载入、面板关闭、自动化未启动时的输入，100 次左键回调合计投递 0 个游戏线程任务，W/I/M 无工业 MOD 绑定，F10 投递 1 个任务。12 月 2 日 02:30 的 UE4SS 日志记录了进世界与原版跳跃事件，没有手动库存扫描记录或逐帧耗时。尚不能归因原版点击掉帧。交接中较早提及的 300 ms 搜索轮询在这份部署中已移除。
- 静态检查为 12/12，Lua 回归为 88/88。随后在 `-UserDir=…/PalIndustrialP0Acceptance` 下完成三次独立启动，用相同的据点、站位和 1707×944 窗口操作同一组原版界面。诊断脚本记录相邻 `ReceiveDrawHUD` 回调的墙钟间隔。三轮均无 Lua 错误。该测量可以确认游戏 HUD 的长帧，未采集 GPU Present 耗时或原生调用栈。

| 实机对照条件 | 按 I 打开背包 | 两次切回物品栏 | 两次切到队伍帕鲁 |
| --- | ---: | ---: | ---: |
| 工业总控启用，原版界面测试期间从未打开工业面板 | 149 ms | 162、165 ms | 70、62 ms |
| 仅停用工业总控 | 161 ms | 140、145 ms | 51、50 ms |
| 工业总控停用，另暂停 `4xStorageInvBags` 的四项背包容量定义 | 135 ms | 151、139 ms | 56、60 ms |

- 第三轮键盘 `Q` 切回物品栏为 163 ms，点击已经显示的物品栏标签为 20 ms。已复现的原版长帧集中于打开背包、切换原版标签，工业总控和四项扩容定义停用时均存在。其余 MOD 与游戏内部的具体耗时还待隔离。
- 第一轮完成原版测试后按 F10 开窗，测得 329 ms HUD 间隔，UE4SS 同期明确记录 211 ms 同步库存扫描。两次工业面板候选翻页为 23、32 ms，点击关闭为 20 ms。开窗 8 秒和 16 秒后另有 202、186 ms 两次长间隔，与存在待核验订单时的后台扫描周期一致，尚缺每次扫描分段计时证实。
- 证据位于 `%TEMP%/PalIndustrial-InputAB-20261202-024039/`，包含三轮 UE4SS 日志、原始 HUD 采样、输入时间窗和 `summary.txt`。已关闭测试游戏，移出临时测量 MOD，按 SHA-256 核验还原工业总控启用文件及背包容量定义。第三轮前后的隔离存档逐文件哈希无差异。

## 生产目标候选版（2026-12-01/02）

- 本地 `v0.7.0-rc.2`（基于 `95f4604` 未提交工作树，经第一性原理单屏精简后收敛为 **11 个纯核心 Lua 模块** + `tests/run.lua`）将可选配方与当前库存及设施解耦。目标保存后复用原版下单、双端调拨核验和帕鲁调度，规划按可用库存、跨据点调拨、采集和前置生产推进，保留目标、进度和阻塞原因。
- 配方规划纳入库存下限、已排队和待搬运数量；订单收货确认前隔离同物品在对应据点的库存基线（并在 `buffered > 0` 时锁存 `record.seen`），避免调拨或消耗干扰任务账本。对明确的原生请求拒绝保留退避并自动重试，结果不明的订单和调拨留待人工核验。
- 与发布版相同，远程原版请求默认关闭。可以从其他据点向当前据点调拨，跨据点的生产步骤需到达相应据点，实验远程请求仍需满足原版权限。重启会还原目标和任务账本，自动化从暂停开始。
- **Codex 实机推进与 Gemini 接手演进**：
  1. **重构前 `01`–`08` 实机（`17:10–18:02`）**：在固定隔离存档（`-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`）完成开窗、钉子搜索、原版直单、重复提交去重、单层前置链、跨据点调拨与暂停恢复、缺设施目标保留、多层备选配方链（`Wood -> Charcoal -> CarbonFiber2`）及冷重启 6 条目标暂停还原（0 Lua 报错、0 新增崩溃；日志 `01`–`08` 归档于 `%LOCALAPPDATA%\Temp\PalIndustrial-GoalLive-20261201-171054\`）。
  2. **审查修复与 8 项 UX/批次/中文化/防卡顿优化**：`17:57:40` Codex 达到用量上限后由 Gemini 团队接手修复独立代码审查 2 P1 + 2 P2 + 2 P3 问题，并完成搜索第 2 行去重与同名消歧、`本次生产：` / `Produce:` 标签（默认 `10`）、增量批次目标（`baseStock + batchCount`、8 列 `completed`、一次性 `已完成`/`Done`、完工释放下游预留）、`60 ms` 合批延迟调度、自适应 `LoopAsync(4000)` 心跳 + 派工 16s 节流/`PalWorkBase` 异地跳过 + `300 s` 配方缓存、帕鲁/BOSS/设施名中文化、移除 `↻ 刷新` 与顶栏 `中 / EN` 切换。
  3. **第一性原理单屏精简重构（累计移除 `3,050+` 行死代码）**：永久删除专供旧 7 页高级面板的 6 个废弃模块（`industrial_advisor.lua`、`industrial_history.lua`、`industrial_forecast.lua`、`industrial_simulator.lua`、`industrial_blueprint.lua`、`industrial_api.lua`，`-1,443` 行），精简 11 个核心模块；彻底移除 7 页高级管理与死快捷键（`Ctrl+F9`、`Ctrl+Shift+F9`、`Ctrl+E`、`Ctrl+D` 等），以 `panel.isOpen()` 守护面板内快捷键；保持旧 `config-*.tsv` 100% 向后兼容读取；UI 收敛为**纯单屏目标控制台 + 2 个轻量就地池化弹窗**（`drawReviewModal` 与 `drawExceptionDetail`）。单屏构建在 `01-streamlined-live-UE4SS.log`（`23:01–23:06`）与 `02-card1-and-exp-live-UE4SS.log`（`23:32–23:42`）已实机验证 0 Lua 报错、0 崩溃、中文帕鲁名（`熔焰娘` / `花丽娜`）及 `MachineParts ×10` 批次交付。
  4. **热键改版（`Ctrl+F10` → 裸 `F10`）与 7 项最新实机 UX 补丁（`2026-12-01/02`）**：① 卡片 1 实时远征帕鲁状态与 `FDateTime` 倒计时/进度（`AssignedInfo.RepInfoArray.Items`、`GetCharacterIDFromTribeID`、`GetTeamMissionName`、`Subtract_DateTimeDateTime` + `GetTotalSeconds` + UTC/本地 `Now()` / `.Ticks` mock 回退）；② 裸 `F10` 开关面板，消除 `Ctrl` 翻滚冲突；③ 据点地图坐标 `(X, Y)`（`UPalBaseCampModel` 变换换算，避免重复 `据点：据点` 前缀）；④ `goalMod.evaluate` 保持健康推进态为 `running` 并严格分离卡片 2 红（`error`）/ 琥珀（`warn`）告警及 `(code, itemId)` 去重；⑤ 点击 `canReview` 行直达升级版 3 行就地核对弹窗，支持一键 `✓ 已核对 · 解锁并继续运行`（`acknowledgeAndResume`，原子 fail-closed 回滚）+ `仅解锁（保持暂停）`（`acknowledge`）；⑥ 纯 Lua `panel.isSearchBoxActive()` 驱动 `Space`（`50 ms`）内存即时搜索（初版曾带 `LoopAsync(300)`，随后已移除并恢复 `LoopAsync(8000)` 与单帧画布缓存，不覆写输入法文本、不触发 `game.snapshot()`）；⑦ `goalMod.normalizeSearchQuery` / `scoreSearchMatch` 6 级 UTF-8 容错模糊搜索。
- **验证与环境收尾状态**：此前已将 7 项 UX 补丁版的 `11/11` 核心脚本同步至游戏 MOD 目录并移除 6 个已删废弃脚本（原 `v0.7.0-rc.1` 17 脚本留存于 `scripts-before`，用户原有 8 个 `.tsv` 配置完好保留于 MOD 根目录及 `profiles-before`，Codex 测试目标保留于 `test-profiles-before-restart`；注：顶部 `2026-12-02` 分片预览候选尚未部署至游戏目录）；当前工作树 L2 `luac54 -p` **12/12**（0 错误、0 悬空引用、0 禁用原生崩溃 API，全部新符号已在 `Pal.hpp` / `CoreUObject.hpp` / `Engine.hpp` / `Pal_enums.hpp` 核验）；L3 `lua54 tests/run.lua` **88/88 通过**（0 失败）。**仍待 L4 实机验证**：① 最新 7 项 UX 补丁全部项目（裸 `F10` 无翻滚冲突、据点坐标 `(X, Y)`、卡片 1 远征倒计时与派遣帕鲁、红/琥珀分离、一键核对解锁弹窗、输入法空格即时搜索及 6 级容错模糊搜索）；② `2026-12-02` 分片预览与占位窗开窗候选；③ 旧 `config-*.tsv` 兼容、`中 / EN` 切换、下游预留释放与重启持久化；④ 连续采集帕鲁派工与 `recipeRank` 排序；⑤ 纯外部缺料自动远征精确 `TargetMissionId` 匹配与失败回滚；⑥ 含活体采集帕鲁调度的矿石全链路（`Ore -> Ingot -> MachineParts`）。详见 [测试报告](TEST_REPORT.md)。

## 发布验收跟进（2026-11-30）

GitHub 候选版 `v0.7.0-rc.1` 指向 `95f4604`。安装包和源码包已核验。固定隔离存档通过开窗、连点刷新、据点目标跨进程重载、钉子补货交付与缺料追溯。草原远征自然完成，开启自动派遣时仍保留待领奖状态，重启后继续待领奖。维护者随后在原版远征所成功领取，日志确认远征所恢复空闲。帕鲁终端逐项置灰检查仍待补验。验收后的临时辅助脚本已移出，原有 MOD 配置与账本已恢复。详见 [测试报告](TEST_REPORT.md)。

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
