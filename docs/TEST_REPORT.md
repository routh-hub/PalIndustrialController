# PalIndustrialController 审查与测试报告（至 v0.4.0-rc.3）

> 更新时间：2026-11-29（UTC+8）
> 原则：严格区分 **L1 代码编写 / L2 静态检查 / L3 自动化回归 / L4 隔离存档真机实测**，严禁混淆离线模拟与真机结果。

---

## 1. 版本演进概览

| 阶段 / 版本 | 核心交付 | 验证级别 |
| --- | --- | --- |
| `v0.2.0-rc.4` | P0 动态据点增删、跨据点双端核验调拨、本地下单、日志 v2 人工核验持久化、共享配方缓存 | **L4 已通过**（2026-11-27 隔离单人两级递归与 12 轮 A/B 性能实测） |
| `v0.3.0-rc.1` | P0 供电/寻路采集加固 + P1 工业顾问 + P2 七页暗色面板与趋势图 | L2/L3 通过（17/17）；核心 SDK 探针已实机采样 |
| `v0.4.0-rc.1` | 补全 P0 配置/滞回/据点分工、P1 种族 ID 与等级接口修复、P2 需求预测/岗位优化/i18n、P3 模拟/蓝图/开放 API | L2/L3 通过（22/22） |
| `v0.4.0-rc.2` | 全鼠标可点击 UMG 面板（`UButton` + `EditableTextBox`），已发布 GitHub Prerelease（`bca74a5`） | L2/L3 通过（22/22）；实机发现 4 项严重交互/崩溃问题（见第 3 节） |
| `v0.4.0-rc.3` | 1720×940 HUD、16 行库存、帕鲁顾问行动看板、输入隔离与手动扫描计时 | **单人隔离存档 L4 已通过，静态检查 17/17，自动回归 34/34** |

---

## 2. v0.4.0-rc.3 已执行验证（L2 / L3 / 独立审查）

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
- 仓库 `PalIndustrialController/Scripts/*.lua`（16 个文件）与部署目录 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts\` 经 SHA-256 逐一比对：**`DEPLOY_SHA256_DIFF=0`**。

---

## 3. 历史实机发现与 L4 验证记录

### A. 2026-11-28 `v0.4.0-rc.2` 实机暴露问题（均已在 `v0.4.0-rc.3` 定位并修复）
1. 在库存页搜索框输入「钉子」时触发原版背包（`I`）且鼠标失灵 → 原因：`SetInputMode_UIOnlyEx` 未抑制 `PlayerController`/`Pawn` 输入且未调用 `SetDisablePlayerInput`；已通过 `suppressGameplay` + 四级回退解禁修复。
2. 界面严重卡顿且卡死中文输入法 → 原因：未启动补货时仍每 8 秒执行 `LoopAsync` + `canvas:ClearChildren()` 销毁 `EditableTextBox`，且裸方向键与 `Key.RETURN` 抢占 IME；已改为仅运行态扫库、库存/聚焦期跳过重绘、彻底移除裸方向键与 `Key.RETURN`。
3. 点击顾问页橙色扫描按钮导致游戏原生崩溃 → 原因：UE4SS `2281fa31` 下 `MonsterParameterDataTable:ForEachRow` 与 `PalPlayerDataPalStorage.TargetContainer` 空槽位遍历触发 C++ 访问冲突；已移除 UI/快捷键触发入口并在 `industrial_workforce.lua` 彻底封堵高危槽位遍历。
4. 视觉反馈：暗色风格改为用户确认的冰青半透明科幻玻璃 HUD（无复杂背景底图）。

### B. 2026-11-27 `v0.2.0-rc.4` 隔离单人存档实机证据（保留基线）
- 环境：Windows Steam `1.0.5.102999` + UE4SS Experimental `2281fa31`，`-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`（世界 `0F9F4305C0D44909BE7642DAA3401981`）。
- **两级递归实测**（`.local/p0-acceptance/rc4-live-recursive-and-p1-probe-UE4SS.log`）：钉子 `73 → 78` 入库确认、金属锭守恒于 `16`；提目标至 `83` 自动递归熔炼 `CopperIngot ×1` 入库后同秒自动触发 `MachineParts ×1`。
- **12 轮扫描性能对照**（`.local/p0-acceptance/p0-snapshot-comparison.log`）：3 据点 / 24 仓库 / 14 设备，`12/12 matching=true`，单次扫描中位数 `134.5 ms → 105.5 ms`（降幅约 21.6%）。

### C. 2026-11-28 `v0.4.0-rc.3` 隔离存档加载核查（仅旧版预检，新版交互待测）
- 运行中隔离进程 `Palworld-Win64-Shipping.exe`（PID `28232`，启动于 `15:12:25`，命令行确认携带 `-UserDir=$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance`）加载旧版 `v0.4.0-rc.3` 时 `UE4SS.log` 记录 `Loaded v0.4.0-rc.3`、`Scan camps=3 chests=24 stations=14 recipes=1063 incomplete=false`，**0 条 Lua 报错**。
- **待测项（L4 尚未完成）**：需重启游戏或 UE4SS 重载以加载 `15:46` 新部署的 P0 加固脚本，随后完成 `docs/HANDOFF.md` 第 6 节列出的 5 项红线交互验收并回填日志结果。

---

### D. 2026-11-29 `v0.4.0-rc.3` 隔离存档交互验收

- 环境为 Windows Steam `1.0.5.102999`、UE4SS Experimental `2281fa31`。进程命令行确认使用 `-UserDir=…\PalIndustrialP0Acceptance`，隔离世界目录为 `0F9F4305C0D44909BE7642DAA3401981`。游戏窗口截图为 1707×944。部署的 16 个 Lua 文件与仓库 SHA-256 一致。
- 首轮进程 `13616`。库存「全部物品」首屏 16 行与翻页控件完整可见，搜索栏占位文字、英文输入 `i`、目标数量 `10` 均未裁切。焦点内的 `i` 未打开原版背包。第一次 Esc 保留面板，第二次关闭面板而未弹出原版暂停菜单。之后 `I` 可打开背包，背包打开时可叠加工业总控面板，点关闭后仍能返回原版背包。原版建造键也有响应。
- 顾问页同时显示行动横幅、四个工种的推荐、三套四词条配方及执行步骤。策略从「极限产能」切到「低成本」时，手工作业首选从阿努比斯改为焰巫狐，执行步骤同步更新。隔离世界与原世界使用相同的 MOD 配置键。测试后从相邻 `.previous` 恢复了原策略，并核对恢复文件与该副本的 SHA-256 一致。
- 第二轮进程 `27528`。设置页箭头与顾问页缩短的配方标题、只读说明实机显示正常。搜索框聚焦时单击「搜索」和「关闭」各一次生效。鼠标拖动能改变关窗后的镜头朝向。点击一次「刷新库存」，`UE4SS.log` 于 `00:19:12` 记录 `elapsed=142.0 ms camps=3 chests=24 stations=14 incomplete=false`。此计时范围为 `game.snapshot`。
- L1 补丁同步至部署目录。L2 全部 17 个 Lua 文件通过 `luac54 -p`，核对 `Pal.hpp` 的 `IsAnyOverlayUIActive`、`SetEnableCommonUIInput` 和 `Engine.hpp` 的输入接口。L3 全部 34 个用例通过，扩充了瞬时缺失配方跨扫描重试和控制器切换时释放原控制器输入的回归覆盖。
- 最终部署进程 `25864`。`00:21:23` 注册 `PalHUDInGame`（`37, 38`）和 `PalHUDService`（`39, 40`）的 `IsAnyOverlayUIActive` 并加载 `v0.4.0-rc.3`。`00:22:48` 手动快照耗时 `131.0 ms`，读取 3 据点、24 仓库和 14 设备，`incomplete=false`。在库存已达标的情况下验证了补货启动与暂停。
- 最终部署中，微软拼音在搜索和目标框均显示候选。用键盘上屏「钉子」后单击搜索得到匹配项，拼音中的 `i` 没有弹出背包。目标框单击保存无效输入后出现整数限制提示，原目标仍为 10。双 Esc 再次通过，关窗后镜头转动、角色侧移响应和 `I` 打开原版背包可见。
- 三轮 `UE4SS.log` 均未见 Lua 执行错误或堆栈回溯。PalSchema 另记录了原生签名查找失败，标题页会显示上次异常提示，隔离目录未发现本轮新增 UE 崩溃记录。本机日志位于 `.local/p0-acceptance/` 的 `rc3-l4-first-UE4SS.log`、`rc3-l4-timing-UE4SS.log` 和 `rc3-l4-final-UE4SS.log`。
- 用户在最终部署中用实体鼠标点击覆盖「保存目标」的第 3 个微软拼音候选「想」。随后截图确认该字已上屏，未出现黄色整数校验提示，已保存目标仍为 10。鼠标候选未穿透到按钮。

## 4. 兼容性矩阵

| 环境 | 当前状态与边界 |
| --- | --- |
| Windows Steam `1.0.5.102999` + UE4SS Experimental `2281fa31`（单人） | P0 主线已实机通过。`v0.4.0-rc.3` 通过 L2（17/17）与 L3（34/34），L4 见第 3 节 D。 |
| Windows Steam 房主 / 多人客户端 / 专用服务器 | 未验收；写入依赖本地权威玩家与客户端 UMG |
| Steam Deck / Linux Proton / macOS / 主机 | 未验证 |
