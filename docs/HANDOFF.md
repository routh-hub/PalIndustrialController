# PalIndustrialController 开发交接（v0.4.0-rc.3）

> 更新时间：2026-11-29（UTC+8）
>
> `v0.4.0-rc.3` 基于 `bca74a5`，最终候选脚本已部署，`DEPLOY_SHA256_DIFF=0`。

---

2026-11-29 隔离实测通过大屏库存、顾问策略、中文候选点选、Esc 关窗与原版背包叠加验收。实机发现的顾问文案截断和设置页缺字已修复并复测。独立审查发现的配方缓存与输入计数问题已修复，最终部署通过 17 项语法检查和 34 项回归。L4 证据见 [测试报告](TEST_REPORT.md) 第 3 节 D。

## 1. 当前架构与全部模块清单（16 个 Lua 模块）

目录结构严格保持原样（`PalIndustrialController/enabled.txt` + `PalIndustrialController/Scripts/*.lua`），禁止迁目录或重写稳定核心：

| 文件 | 阶段 | 职责与当前状态 |
| --- | --- | --- |
| `main.lua` | P0–P3 | UE4SS 入口、安全组合键（已移除裸方向键/`Home`/`PgUp`/`PgDn` 与底层 `Key.RETURN`）、`fromMouse` + 输入框聚焦白名单、`Esc` 先失焦再关窗、`searchDraft` 保留、8 秒扫描仅在 `automation == true` 时触发、`pcall` 模块故障隔离、v2 任务日志与人工核验接管 |
| `industrial_game.lua` | P0 | 动态据点/普通仓库/配方设备快照、共享配方解锁检查、供电与路径采集、本地下单预检、跨据点双端核验调拨 |
| `industrial_planner.lua` | P0/P3 | 纯 Lua 递归供应链规划、保底库存守恒、滞回区间、据点分工、禁用设备过滤、备选路径与精准诊断 |
| `industrial_journal.lua` | P0 | v1/v2 任务日志原子持久化、人工核验（`?`）跨重启保留、拓扑变更与超时 fail-closed |
| `industrial_config.lua` | P0 | 按存档/公会原子持久化运行模式、滞回、据点角色、禁用设备与 P1–P3 开关 |
| `industrial_panel.lua` | P2/v0.4 | `1720×940` 冰青半透明科幻玻璃 HUD（无复杂背景底图）、真实 `UButton`/`EditableTextBox`、顶栏「刷新库存」+「✕ 关闭」、四级 PC 解析 + 双 Pawn 去重 `suppressGameplay`/`releaseInput`、UE5.1 5 参 `SetInputMode_GameAndUIEx`、IME 防穿透 + 模态隔离、`clearTextFocus`、非法 UTF-8 兜底、多页上限回写 |
| `industrial_dashboard.lua` | P2/v0.4 | 7 页视图（首页 Hero + 4 KPI + 队列 + 关键资源、库存、生产作业、据点调拨、帕鲁顾问、库存趋势、设置） |
| `industrial_workforce.lua` | P1 | **安全只读降级**：已彻底剥离所有高危容器/槽位与 `MonsterParameterDataTable:ForEachRow` 遍历；`M.scan` 纯 Lua 返回内置基线 + `readable = false`；保留同类 MOD 冲突探测 |
| `industrial_advisor.lua` | P1 | 纯 Lua 瓶颈因果链、严格隔离非劳动力与劳动力、安全模式内置基线文案、3 种策略与折叠式高级培养 |
| `industrial_workforce_opt.lua` | P2 | 尊重 `OffWorkSuitabilityList` 与 120s 冷却的岗位优化建议，检测到同类 MOD 自动锁定只读 |
| `industrial_history.lua` | P2 | 有界连续库存采样（30 样本 / 128 物品）、实测产出/消耗速率与设备利用率 |
| `industrial_forecast.lua` | P2 | 默认关闭的 EWMA 需求预测（保底/上限钳制与可信度标注） |
| `industrial_i18n.lua` | P2 | `zh-CN` / `en-US` 双语字典 |
| `industrial_simulator.lua` | P3 | 只读 What-If 模拟、多据点全局发展规划与有界自适应反馈 |
| `industrial_blueprint.lua` | P3 | `Ctrl+F8`（设置页）导出 `PalIndustrialBlueprint\t1` 与 fail-closed 导入 |
| `industrial_api.lua` | P3 | `_G.PalIndustrialControllerAPI`（`v1.0.0`）故障隔离扩展接口 |

---

## 2. 关键技术决策与硬性禁区（新对话必须遵守）

1. **禁止触发 UE4SS Experimental `2281fa31` 原生 C++ 崩溃的接口**：
   - 严禁调用 `MonsterParameterDataTable:ForEachRow`；
   - 严禁遍历空/未同步槽位的 `PalPlayerDataPalStorage.TargetContainer.SlotArray` 与 `WorkerDirector.CharacterContainer` 槽位句柄（`slot:GetHandle():TryGetIndividualParameter()`）；
   - 新增任何游戏引擎 API 必须先在 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\CXXHeaderDump\Pal.hpp` / `Pal_enums.hpp` / `UMG.hpp` 中核实精确签名与参数个数（例如 UE5.1 `SetInputMode_GameAndUIEx` 为 **5 参数**）。
2. **输入隔离与中文 IME 保护决策**：
   - 打开面板时通过 `suppressGameplay` 成对控制 `SetIgnoreMoveInput` / `SetIgnoreLookInput` / `pc:DisableInput` / `pawn:DisableInput` / `pawn:SetDisablePlayerInput(FName("PalIndustrialController"), true)`，并缓存 `suppressedPcPath` / `suppressedPawnPath` 脱离 `game.player()` 强依赖，避免死亡、换坐骑或切图锁死；
   - 绝不在非 GameThread（`RegisterKeyBind` 回调）访问任何 UObject/UMG；绝不劫持 `Key.RETURN` 或裸方向键；文本框聚焦时键盘快捷键走白名单拦截（`fromMouse` 放行鼠标点击）；`hitTest()` 在 `isTextFocused()` 时仅采信 `IsPressed() == true` 防 IME 候选框穿透；
   - `LoopAsync(8000)` 仅在 `automation == true` 时调度，且库存页/文本框聚焦/编辑弹窗期间跳过 UI 重绘。
3. **视觉风格约定**：保持冰青半透明科幻玻璃 HUD 风格（参照用户确认的青蓝配色与 3 行首页布局，**不加复杂背景底图**），鼠标点选为主，不在主界面堆砌大段快捷键说明。
4. **存档与备份红线**：
   - 隔离测试目录固定为 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`（世界 `0F9F4305C0D44909BE7642DAA3401981`）；重启游戏前必须确认 Steam 进程已就绪并通过 `-applaunch 1623730 -UserDir="..."` 拉起，实测前核对 `Win32_Process` 命令行；
   - 严禁覆盖原始备份 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\PalIndustrialController-original-before-p0-acceptance` 及 `PalIndustrialController-backup-before-v040rc2`。

---

## 3. 四级验证现状（严格区分已完成 / 已测试 / 未验证）

| 级别 | 状态 | 精确证据 |
| --- | --- | --- |
| **L1 代码编写完成** | ✅ 已完成 | `v0.4.0-rc.3` 控件池零重建、CommonUI 输入拦截、关窗防锁死、`1720×940` 大屏 HUD（库存 16 行/页、首页 8 行预览、生产/调拨 10 行/页）、第一性原理单页三区「帕鲁顾问」行动看板、`Esc` 120ms 吞尾防弹原版暂停菜单、`EditableTextBox` 15pt 字体比例修复均已落盘并同步部署至 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\Mods\PalIndustrialController`（`DEPLOY_SHA256_DIFF=0`）。 |
| **L2 静态检查通过** | ✅ 已通过 | `.local\lua54\native\luac54.exe -p` 校验全部 **17 / 17** 个 Lua 文件（`LUAC_ERRORS=0`）；核心性能优化与 CommonUI / 输入解锁已通过独立只读审查员（`team-reviewer`）复审 **`APPROVE`**。 |
| **L3 自动化测试通过** | ✅ 已通过 | `.local\lua54\native\lua54.exe tests/run.lua` **34 / 34** 回归用例全绿（含 `1720×940` 7 页零重叠、16 行库存、三区结构化帕鲁顾问零重叠、控件池 0 重建、CommonUI/骑乘解锁与 25ms IME 安全快点校验）。 |
| **L4 实际游戏验证** | ✅ **单人隔离存档通过** | 最终部署进程 `25864`，两处原生 Hook 已注册，零 Lua 执行错误。库存快照 131 ms。用户用实体鼠标选词确认候选框未误触下方按钮。 |

---

## 4. 验收前识别的风险与余留问题

1. **P1 实机必测时序风险（`industrial_panel.lua` `hitTest` + `main.lua` 左键回调）**：当搜索框/目标框聚焦且玩家**直接单次快点**「搜索」「保存目标」「✕ 关闭」时，`ExecuteInGameThread` 与 Slate `MouseDown/Up` 之间可能存在帧间竞态导致 `IsPressed()` 仍为 `false`（表现为首次点击无响应、需点第二次）。若实机复现，需改为延迟采样或改接按钮事件回调。
2. **P1 实机确认项**：验证 UE5.1 下 `clearTextFocus()`（`root:SetKeyboardFocus()` + `SetInputMode_UIOnlyEx(pc, root, 0, false)`）确实令 `EditableTextBox:HasKeyboardFocus()` 变为 `false`，实现第一次 `Esc` 失焦、第二次 `Esc` 关窗。
3. **P3 低危余留（不阻断验收）**：
   - 英文模式设置页 `"No known conflicts"` 在 `132px` 文本区内仍有轻微省略号截断；
   - 纯 UI 浏览操作（切页/选行/选设置）仍会重算一次 `planningInputs()` + `planner.next(...)`。
4. **工具链环境限制**：
   - 本机未安装真实 Python 3.8+（仅 Microsoft Store 占位符），`.agents/workflows/verify_and_review.py` 需装 Python 3 后才能通过 `run_workflow` 执行；原生并行子智能体完全可用；
   - 终端 PATH 未刷新时调用绝对路径：`C:\Program Files\Git\cmd\git.exe`、`C:\Program Files\GitHub CLI\gh.exe`；Windows 沙箱内运行 `.local\lua54\native\lua54.exe` 会报 `{Illegal System DLL Relocation}`，需在沙箱外执行。

---

## 5. 多智能体持久化状态与未完成智能体任务

### 已持久化配置（不依赖当前对话上下文）
- **全局持久化插件（跨所有项目与新对话自动加载）**：`~\.gemini\config\plugins\gemini-dev-team\`
  - 清单：`plugin.json`、`README.md`（`GetAllPlugins` 已验证 `isGlobal=True, disabled=False`，且零帕鲁内容污染 `GLOBAL_POLLUTION_HITS=0`）
  - 全局规则：`rules/AGENTS.md`（仅限 Gemini 最高可用模型、动态并行调度、写入隔离、开发与只读审查分离、严格 L1–L4 验收）
  - 6 个全局常驻子智能体：`agents/team-architect.md`、`team-core-dev.md`、`team-ui-engineer.md`、`team-qa-engineer.md`、`team-reviewer.md`（强制只读）、`team-maintainer.md`（`flash`）
  - 全局编排技能：`skills/gemini-team/SKILL.md`
  - 已在全新独立对话实测验证可直接发现并调用 `team-reviewer`。
- **项目级持久化配置（仅保留帕鲁 MOD 专属规则，复用全局 `team-*`）**：
  - `AGENTS.md`
  - `.agents/skills/pal-multi-agent/SKILL.md`
  - `.agents/skills/pal-mod-verify/SKILL.md`
  - `.agents/workflows/verify_and_review.py`

### Codex 原生团队（2026-11-28）

- 在 Codex 新聊天中使用 `$codex-team`。相应角色为 `architect`、`developer`、`ui-engineer`、`qa-engineer`、`reviewer`、`maintainer`，主会话负责调度与验收。派发时传入本仓库路径、现有项目规则和相关验收要求。
- Codex 与 Antigravity 继续使用同一工作区和本交接、`docs/TEST_REPORT.md` 等共享记录。修改前核对 Git 状态，明确文件归属，必要时用 worktree 隔离。Antigravity 按上文的 Gemini 角色分工运行。
- 本机 Codex CLI `0.171.0-alpha.13.2` 的临时目录协作测试中，`architect` 为 High、`qa-engineer` 为 Medium，两者均返回预期结果。

### 尚未完成的智能体任务
- **数量：0**。本对话派发的全部会话内子智能体（`pic-reviewer`、`pic-maintainer`、`pic-core-dev`、`pic-ui-engineer`）均已执行完毕并处于 `idle`，成果已全部落盘，无运行中的后台任务；旧会话中曾卡在部署确认的 `pic-qa-engineer` 已安全终止并由主控完成最终部署与校验。新对话无需依赖任何旧子智能体，直接调用全局 `team-*` 即可。

---

## 6. 本轮隔离验收执行清单（复测时参考）

1. **重启/重载隔离存档游戏**：确认旧进程（`PID 28232`）已退出后，以 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"` 启动隔离存档（或在运行中通过 UE4SS 控制台重载 Mods），读取 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\UE4SS.log` 确认加载 `v0.4.0-rc.3` 新脚本且 0 Lua 报错。
2. **执行 L4 隔离存档 5 项红线实测**：
   - `Ctrl+F10` 打开冰青玻璃 HUD → 库存页中文输入 `钉子`（不弹原版背包、回车上屏不卡顿、点击 IME 候选词不穿透下方按钮）；
   - 输入完成后**单次快点**「搜索」「保存目标」「✕ 关闭」是否一次生效；
   - 输入框聚焦按 `Esc` 一次失焦、二次关窗，退出后视角/移动/鼠标恢复正常；
   - 开着原版背包（`I`）开关本面板，确认原版背包与输入模式无冲突；
   - 点击「帕鲁顾问」「设置」「刷新库存」及启停补货，全程零卡顿、零闪退。
3. **如实测暴露问题**：按全局 `gemini-dev-team` 机制并行修复 → `luac54` + `tests/run.lua` 回归 → `team-reviewer` 复审 → 重新部署并复测 L4。
4. **L4 验收全部通过后发版**：更新 `docs/TEST_REPORT.md` 写入真实 L4 证据 → `git add` & `git commit` → 推送 `routh-hub/PalIndustrialController` → 打包并发布 `v0.4.0-rc.3` GitHub Release。
