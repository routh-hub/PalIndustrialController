# 帕鲁工业总控 v1.0.0

## 安装与升级

目标环境为 Windows Steam 版《幻兽帕鲁》与 UE4SS Experimental (Palworld)。完整技术文档见仓库 [docs/](../docs/) 目录与 [测试报告](../docs/TEST_REPORT.md)。

1. **备份与准备**：关闭游戏，备份 `%LOCALAPPDATA%\Pal\Saved\SaveGames` 和旧版 `PalIndustrialController` 整个目录（含所有 `*.tsv`）。
2. **安装 UE4SS**：在 Steam 创意工坊或 GitHub 安装并启用 UE4SS Experimental (Palworld)。
3. **部署 18 模块**：将 `PalIndustrialController` 放入游戏目录 `Mods/NativeMods/UE4SS/Mods/`，保留 `enabled.txt`（v1.0.0 包含 `Scripts/` 下 **18 个纯核心 `.lua` 脚本**：11 个原有模块 + 7 个新增工业引擎模块 `industrial_json.lua`、`industrial_events.lua`、`industrial_demand.lua`、`industrial_reservation.lua`、`industrial_service.lua`、`industrial_runtime.lua`、`industrial_diagnostics.lua`）。
4. **无缝保留既有配置**：升级时直接保留原有的 `goals-*.tsv`、`config-*.tsv`、`orders-*.tsv`（及旧版 `targets-*.tsv`）：
   - `goals-*.tsv`（v1）与 `config-*.tsv`（v1）100% 兼容；
   - `orders-*.tsv` 自动兼容读取 v1/v2 并在写入时升级至 15 列 **Journal v3**；
   - v1.0.0 新增 `demands-<profile>.tsv`（仅保存外部 MOD 需求）与 `reservations-<profile>.tsv`（战略预留），纯单人游玩无外部 MOD 时不会产生额外干扰。
5. **进入游戏操作**：进入世界后按 **`F10`** 打开面板（裸 `F10` 带 `150 ms` 防抖，按 `Esc` 或点击关闭即清防抖）。开窗自动显示鼠标并隔离原版移动/视角/CommonUI 按键；关窗或 `hookDisabled` 触发时 fail-closed 自动交还输入。日志位于 `UE4SS.log`，可搜索 `PalIndustrialController`。

## 界面操作（Neutral Dark Slate 设计系统）

v1.0.0 重构为 **中性深石板（Neutral Dark Slate）** 低疲劳配色，颜色仅用于表达语义状态，支持全程鼠标操作与响应式 DPI 缩放（低分辨率下自动平滑缩放至 `[0.65, 1.0]`）：

- **打开与关闭**：按 **`F10`** 开关面板，或点击右上角「✕ 关闭」/ 按 **`Esc`** 逐层关闭弹窗 → 退出输入聚焦 → 关闭面板。顶栏右侧 **`中 / EN`** 按钮可即时切换双语。
- **渐进式披露「工业引擎检视器」**：纯单人模式顶栏保持极简（**0 额外按钮**）；当存在外部 MOD（如 PalWorld / PalEconomy / PalWar / PalEmpire）提交的需求或战略预留时，顶栏自动出现紫色胶囊按钮 **「外部需求 X · 预留 Y」**，点击打开池化 **「工业引擎与据点状态检视器」** 弹窗，直观查看外部需求进度、7 桶库存预留及全公会据点 4 态（当前据点 / 远程已加载 / 暂时受阻 / 未加载）。
- **搜索与模糊匹配**：搜索框由 GameThread 每 `200 ms` 自动轮询检测文本变化（不劫持 `Space` 键、不覆写输入法文本），内置 6 级 UTF-8 容错模糊搜索。
- **设定增量批次 / 维持库存目标**：默认「单次制造」填写增量数量（默认 `10`），可点击切换为「维持库存」，支持高 / 普通 / 低三档优先级、共用前置合批与实时 ETA 提示。
- **卡片 1（据点生产与远征）**：显示当前据点坐标 `据点 (X, Y)`、运行/暂停状态、已派帕鲁中文名与对应设施、实时远征状态与 `FDateTime` 倒计时（自动远征默认关闭，奖励请在原版远征所手动领取）。
- **卡片 2（分级告警与 2 个就地弹窗）**：
  - 严格分离**红色硬故障/人工核对（`error`）**与**琥珀色提示（`warn`）**（含外部占用避让 `external_conflict`）。
  - 点击可核验条目或红色横幅打开 **「待核验订单与调拨 · 一键接管」** 弹窗；点击阻塞条目打开 **「异常详情」** 弹窗并支持「立即重规划并重试」。

## 保留快捷键（仅面板打开时生效）

| 快捷键 | 操作 |
| --- | --- |
| `F10` | 打开或关闭目标控制台（`150 ms` 防抖，不触发 `Ctrl` 翻滚） |
| `Esc` | 依次关闭就地弹窗（核验 / 异常 / 引擎检视器）→ 退出文本框聚焦 → 关闭面板 |
| `F4` | 文本框聚焦时提交搜索或设定执行；无焦点时启动/暂停自动运行 |
| `Ctrl+F` / `Ctrl+G` | 聚焦搜索框 / 批次数量输入框 |
| `Ctrl+Shift+R` | 处于待核验状态时快速确认接管待核验订单 |

## 机制与外部服务说明

- **100% 单线程 GameThread & 跨 MOD 协同**：所有逻辑运行于 `TickWorldHUDs` 主线程；对外同时暴露 `_G.PalIndustrialService`（17 方法 + `abstractSimHook`）与 16 槽位纯原始类型 `ModRef` JSON-RPC（`json-modref-v1`）及 64 槽位事件环形缓冲。总控卸载或切图时通过 `RegisterLoadMapPreHook` 原子轮转 `PIC_SESSION_TOKEN` 并清理内存态与旧世界定时器。
- **跨据点并发与守恒**：Journal v3 支持不同据点并发制造同一物品并支持大批量部分交付推进外部需求进度；同据点同物仍保持串行以保证基线差额守恒。
- **卸载与回滚**：
  - 禁用或卸载：先暂停补货并关闭游戏，将 `PalIndustrialController` 移出 `UE4SS/Mods/` 即可，原版已受理队列随存档保留。
  - 回滚至 v0.8.0：暂停补货并关闭游戏，还原升级前备份的 `11` 脚本目录与 `orders-*.tsv`（v0.8.0 不读取 Journal v3），并移除 `demands-*.tsv` 与 `reservations-*.tsv`。详见 [升级与故障排查](../docs/UPGRADE_AND_TROUBLESHOOTING.md)。
