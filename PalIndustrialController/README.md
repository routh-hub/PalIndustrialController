# 帕鲁工业总控 v0.8.0

## 安装与升级

目标环境为 Windows Steam 版《幻兽帕鲁》1.0.5.102999 与 UE4SS Experimental (Palworld) `2281fa31`。 [下载安装包](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.8.0) · [测试报告](https://github.com/routh-hub/PalIndustrialController/blob/v0.8.0/docs/TEST_REPORT.md)

1. 关闭游戏。备份 `%LOCALAPPDATA%\Pal\Saved\SaveGames` 和已安装的整个 `PalIndustrialController` 文件夹。
2. 在 Steam 创意工坊安装并启用 [UE4SS Experimental (Palworld)](https://steamcommunity.com/sharedfiles/filedetails/?id=3625223587)。
3. 将安装包中的 `PalIndustrialController` 放入游戏目录的 `Mods/NativeMods/UE4SS/Mods/`，保留 `enabled.txt`（共 11 个纯核心 `.lua` 脚本；若从旧版升级，请确保移除已废弃的 `industrial_advisor.lua`、`industrial_history.lua`、`industrial_forecast.lua`、`industrial_simulator.lua`、`industrial_blueprint.lua`、`industrial_api.lua`）。升级时保留备份中的 `goals-*.tsv`、`config-*.tsv`、`orders-*.tsv` 和旧版 `targets-*.tsv`（新版完全向后兼容读取旧键 `config-*.tsv`）。每次只安装一份工业总控。
4. 进入世界后按 **`F10`** 打开面板（裸 `F10` 开关带 `150 ms` 防抖，按 `Esc` 或点击关闭会立即清除防抖；若游戏正在运行，更新脚本后需重启游戏加载新版）。打开面板后会自动显示鼠标，并通过 `SetInputMode_GameAndUIEx` 与移动/视角/按键抑制隔离原版游戏输入（避免点击或打字误触背包、建造、攻击，同时隔离中文输入法组合键与候选框穿透）；关闭面板或驱动钩子异常失效（`hookDisabled`）时 fail-closed 自动交还鼠标和游戏输入。日志位于 UE4SS 目录的 `UE4SS.log`，可搜索 `PalIndustrialController`。

## 界面操作

打开后默认直达**纯单屏目标控制台**，采用 **冰青半透明科幻玻璃 HUD 风格**，全程支持鼠标点击操作：

- **打开与关闭**：按 **`F10`** 打开或关闭面板；也可点击右上角「✕ 关闭」或按 `Esc` 关闭（就地弹窗打开时 `Esc` 先关闭弹窗；文本框聚焦时 `Esc` 先失焦退出输入，再次按 `Esc` 关闭面板）。顶栏右侧提供紧凑的 **`中 / EN`** 按钮，可即时切换界面语言。
- **搜索与模糊匹配**：在搜索框输入物品关键字（由 GameThread 主线程每 `200 ms` 自动轮询检测文本变化并即时纯内存过滤，无需劫持 `Space` 键，不覆写输入法文本、不触发卡顿扫描），内置 6 级 UTF-8 容错模糊匹配（容忍多余标点、空格分词、夹杂英文字母、有序子序列及 CJK 字符重叠）。选中候选物品后，候选区与左侧选中卡片自动去重。
- **设定增量批次目标**：在 `本次生产：` / `Produce:` 输入框填写本次增量数量（默认 `10`），选择据点或全局范围，点击「设定并执行」（提交时核验库存，核验后合批调度）。目标达成后锁定一次性 `已完成` / `Done` 并自动释放库存预留供下游合成。
- **持续维持库存**：点击「单次制造」切换为「维持库存」，填写希望长期保有的库存。目标列表支持常规、高、低三档优先级，并为可估算的目标显示 ETA。
- **卡片 1（据点生产与远征）**：显示当前据点游戏内地图坐标 `据点 (X, Y)`、运行/暂停切换、已派帕鲁中文名称（含 BOSS/捕食者前缀清理）与对应设施中文名，以及实时远征状态（派遣帕鲁中文名、数量、战力与 `FDateTime` 实时倒计时/进度）。远征自动派遣默认关闭，奖励请在原版远征所领取。
- **卡片 2（分级告警与 2 个就地弹窗）**：
  - 严格分离**红色硬故障/人工核对（`error`）**与**琥珀色提示（`warn`）**。
  - **待核验订单/调拨接管弹窗**：点击任意可核验（`canReview`）告警行或顶部红色待核验横幅即可直接打开，显示大白话原因、据点坐标 `(X, Y)`、实时设备队列与库存差额证据及核对提示；支持一键 **「✓ 已核对 · 解锁并继续运行」**（保存失败原子回滚）或 **「仅解锁（保持暂停）」**，必要时也可先一键暂停自动运行。
  - **异常详情弹窗**：点击阻塞原因条目可查看缺失上游原料与缺失帕鲁工种适应性的直接操作建议，并支持「立即重规划并重试」或「关闭」。

## 保留快捷键（可选）

为避免干扰中文输入法选词与回车确认、防止误触原版翻滚/背包按键，已移除旧 7 页高级管理死快捷键（如 `Ctrl+F9`、`Ctrl+Shift+F9`、`Ctrl+E`、`Ctrl+D`、`Ctrl+F8`、`Ctrl+Home`、`Ctrl+←/→`）、裸方向键、裸 `Home`、`PgUp` / `PgDn` 及底层 `Space` / `Enter` 键劫持；搜索框通过 GameThread 每 `200 ms` 自动检测文本变更，并将面板内快捷键严格限定在面板打开时生效：

| 快捷键 | 操作 |
| --- | --- |
| `F10` | 打开或关闭目标控制台（`150 ms` 防抖，不触发 `Ctrl` 翻滚；`Esc` / 关窗即清防抖） |
| `Esc` | 面板打开时依次关闭就地弹窗 → 退出文本框聚焦 → 关闭面板（附 `120 ms` / `200 ms` CommonUI 防误暂停吞键保护） |
| `F4` | 面板打开时：文本框聚焦时提交搜索或设定执行；无焦点时启动/暂停自动运行 |
| `Ctrl+F` / `Ctrl+G` | 面板打开时聚焦搜索框 / 批次数量输入框 |
| `Ctrl+Shift+R` | 面板打开且处于暂停核验状态时快速确认接管待核验订单 |

## 机制与边界说明

- **100% 单线程 GameThread 驱动与零协程分片开窗**：实机环境统一采用单一 `RegisterHook("/Script/Pal.PalHUDInGame:TickWorldHUDs", ...)` GameThread 心跳 + `RegisterLoadMapPreHook` 驱动全部按键检测、实时搜索轮询与 `frameTimers` 定时队列（当 `TickWorldHUDs` 不可用时自动保留传统回退路径），彻底消除 UE4SS `2281fa31` 多线程 `lua_State` 并发崩溃；全程零 Lua 协程，开窗先展示轻量 `showLoading` 占位窗，由 11 阶段主线程步进器（`game.createPreviewStepper`，每帧 `6 ms` 预算）后台分片预览扫描；按钮点击采用 使用缓存控件的 `UButton:IsPressed()` 边缘检测，稳态 UMG 控件池跳过未变化布局与折叠控件并记忆化 `wrapText`；若驱动钩子异常禁用（`hookDisabled`）会 fail-closed 自动释放输入锁并按 `5 s` `IsInputKeyDown` 退避重试。
- **自适应心跳与防卡顿**：刷新间隔随活跃目标、在途订单和窗口状态调整。配方可用性缓存 `600 s`，派工扫描按 `16 s` 节流，新订单可立即触发派工。据点数量随原版公会列表动态增减。
- **执行边界**：本地房主默认可跨据点调拨和远程生产。可在对应档案的 `config-*.tsv` 中将 `remoteDispatch` 设为 `0`，把生产请求限制在当前据点。自动远征默认关闭，可在面板中单独启用。遇到玩家接管的工位时，工业总控会避让或请求人工核验。
- **暂停、恢复与回滚**：
  - `?` 表示待核验数量未知，人工核验标记持久化到第二版任务日志（兼容读取第一版），重启仍保持暂停；核对物资去向后可在就地接管弹窗点击「✓ 已核对 · 解锁并继续运行」或「仅解锁（保持暂停）」。
  - 禁用或卸载：先暂停补货并关闭游戏，将 `PalIndustrialController` 移出 `UE4SS/Mods/` 即可，原版已受理队列随存档保留。
  - 回滚到 v0.7.0：先核对全部待核验订单并关闭游戏，再还原升级前的配置与目标备份。v0.8.0 保存的高、低优先级目标含有旧版无法读取的 `p1` 或 `p-1` 列。
