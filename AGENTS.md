# PalIndustrialController — 项目规则与多智能体协作规范

## 1. 项目定位与目录边界

- 本项目是《幻兽帕鲁》（Palworld Windows Steam + UE4SS Experimental）的轻量化 Lua 工业总控 MOD，**不是大型企业软件**，严禁过度抽象或引入重型外部依赖。
- 项目根目录固定为当前仓库根目录，**禁止擅自迁移目录、重写稳定核心或变更 MOD 安装结构**（`PalIndustrialController/enabled.txt` + `PalIndustrialController/Scripts/*.lua`）。
- 本机参考路径（只读参考，严禁篡改正式存档）：
  - 游戏 SDK 头文件：`E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\CXXHeaderDump\Pal.hpp`、`Pal_enums.hpp`、`UMG.hpp`
  - MOD 部署目录：`E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\Mods\PalIndustrialController`
  - 隔离验收目录：`-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"`（严禁在未隔离参数下进入正式存档测试）
  - Lua 5.4 工具链：`.local\lua54\native\lua54.exe` 与 `luac54.exe`
  - Git / GitHub CLI：`C:\Program Files\Git\cmd\git.exe`、`C:\Program Files\GitHub CLI\gh.exe`（若终端 PATH 未刷新请直接调用绝对路径）

## 2. 多智能体分工（复用全局 `gemini-dev-team` 插件）

- 通用 Gemini 模型策略、动态并行调度、写入隔离、独立审查与四级验收规范直接继承全局插件 `~/.gemini/config/plugins/gemini-dev-team/`，本文件仅补充帕鲁 MOD 领域上下文。
- 本项目直接调用全局常驻子智能体并注入本仓库帕鲁约束：
  - `team-architect`（`inherit`，只读）：核对 `CXXHeaderDump` 与模块接口契约。
  - `team-core-dev`（`inherit`，可写）：Lua/UE4SS 核心调度、账本持久化、P0–P3 逻辑。
  - `team-ui-engineer`（`inherit`，可写）：UMG 青蓝玻璃 HUD、鼠标交互、输入抑制与中文 IME 适配。
  - `team-qa-engineer`（`inherit`，可写）：`luac54`、`tests/run.lua` 回归与隔离存档 `UE4SS.log` 核查。
  - `team-reviewer`（`inherit`，强制只读）：独立审查资源守恒、原生崩溃风险、输入对称性与性能。
  - `team-maintainer`（`flash`，可写）：中英文档、`README.md` 与 `CHANGELOG.md` 同步。

## 3. Palworld / UE4SS 硬性工程约束

1. **资源守恒与 Fail-Closed**：不得复制或丢失物资；下单/调拨前必须先原子落盘任务日志（`industrial_journal.lua` v2）；遇到异常立即暂停并标 `?` 等待人工核验。
2. **禁止已知原生崩溃 API**：
   - 严禁调用 `MonsterParameterDataTable:ForEachRow`（在 UE4SS Experimental `2281fa31` 上触发原生 C++ 崩溃）。
   - 严禁遍历未同步/空槽位的 `PalPlayerDataPalStorage.TargetContainer.SlotArray`。
   - 所有新增游戏引擎 API 必须先在 `CXXHeaderDump/Pal.hpp` 或 `UMG.hpp` 中核实签名后再写代码。
3. **UI 输入隔离与中文输入法保护**：
   - 打开面板时必须成对管理 `PlayerController`/`Pawn` 的 `DisableInput`/`EnableInput`、`SetIgnoreMoveInput`/`SetIgnoreLookInput`、`SetDisablePlayerInput`，关闭与切图时必须调用 `SetInputMode_GameOnly` 和 `SetFocusToGameViewport()`。
   - 禁止在暂停状态每 8 秒全量重建 UMG 控件；禁止在库存页或文本框聚焦时因后台刷新销毁 `EditableTextBox`；禁止绑定裸方向键/Home/PgUp/PgDn 干扰中文输入法选词。
4. **模块故障隔离**：所有 P1/P2/P3 模块在 `main.lua` 中必须通过 `pcall` 加载与调用，非核心模块异常不得影响 P0 自动补货核心。

## 4. 四级验收标准（严禁混淆或造假）

每次汇报必须严格区分并如实标注以下 4 个阶段，禁止把模拟测试等同于游戏实测：
1. **代码编写完成**：已落盘修改，列出精确文件路径。
2. **静态检查通过**：全部 `PalIndustrialController/Scripts/*.lua` 与 `tests/run.lua` 通过 `luac54 -p`（0 错误），且所有新增 SDK 符号已在 `CXXHeaderDump` 核验。
3. **自动化测试通过**：`.local\lua54\native\lua54.exe tests/run.lua` 全部通过（含 7 页零重叠布局检查与输入模式对称检查）。
4. **实际游戏验证通过**：在 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"` 隔离存档内实测并通过 `UE4SS.log` 核验加载版本与 0 Lua 报错。
