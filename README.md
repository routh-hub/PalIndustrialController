# 帕鲁工业总控 · Pal Industrial Controller

《幻兽帕鲁》的 UE4SS Lua MOD。设定库存目标后，系统按公会已读取的据点、原版配方和设备规划递归补货，安排角色所在据点生产，并从同公会仓库调拨原料；内置七页全鼠标可点击冰青玻璃 UMG 面板、只读工业顾问、真实产耗趋势与需求预测、工业模拟、蓝图导出与开放扩展 API。

**v0.4.0-rc.3** 在 `v0.4.0-rc.2` 全鼠标交互 UMG 面板的基础上，完成 **冰青半透明科幻玻璃 HUD 视觉重构、输入隔离防误触加固与空闲零后台重绘优化**：
- **冰青科幻玻璃 HUD 与全鼠标交互**：无复杂背景底图，按 `Ctrl+F10` 打开面板自动显示鼠标，并通过 `SetInputMode_UIOnlyEx` 与游戏内移动/视角/按键抑制隔离原版输入（防止误触背包、建造或攻击）；标题栏右上角新增「刷新库存」与「✕ 关闭」按钮，支持鼠标点击切页、调整设置与目标编辑；
- **精简安全快捷键与中文输入法隔离**：保留 `Ctrl+F10` 开关、`Ctrl+F9` / `Ctrl+Shift+F9` 切页、`Ctrl+F` / `Ctrl+G` 聚焦输入、`F4` 确认/启停、`Esc`（文本框聚焦时先失焦退出输入，再次按 `Esc` 关闭面板）等组合键；彻底移除裸方向键 / `Home` / `PgUp` / `PgDn` 与底层 `Enter` 键劫持，中文输入法回车完全交还系统输入法（提交搜索或保存目标请点击对应按钮或按 `F4`），避免卡死输入法或误触原版按键；
- **首页、库存与设置**：首页单一「▶ 启动补货 / ● 暂停补货」按钮，待核验时列出具体订单与「查看订单 → 确认接管」流程；库存页直出搜索框与行内目标编辑器，设置页全部开关/选项与「导出蓝图」均可直接点击；
- **低开销后台与安全只读顾问**：8 秒后台定时扫描仅在开启自动补货时运行（未启动补货时零后台重绘），且后台刷新在库存页或输入框聚焦时不重建 UI；已移除高危的「顾问页实时帕鲁/终端槽位扫描」按钮与 `Ctrl+F8` 顾问扫描入口（`Ctrl+F8` 仅在设置页导出蓝图），顾问页基于稳定内置帕鲁基线与当前安全只读快照提供建议；
- `v0.4.0-rc.3` 已通过 Windows Steam 单人隔离存档交互验收，实测记录见 [测试报告](docs/TEST_REPORT.md)。

- [安装、升级、操作与回滚](PalIndustrialController/README.md)
- [兼容性、实现审查与测试报告](docs/TEST_REPORT.md)
- [开发交接清单](docs/HANDOFF.md)
- [变更日志](CHANGELOG.md)

## English

A UE4SS Lua mod for local host worlds in Palworld. Set stock targets, recursively plan multi-base supply chains, dispatch native production at the player's current base, and manage restock, production queues, cross-base transfers, read-only bottleneck advice, stock trends, forecasts, settings, and blueprints through a translucent ice-cyan sci-fi glass 7-tab UMG dashboard (`Ctrl+F10`). **v0.4.0-rc.3** adds a top-right **Refresh** button alongside **✕ Close**, suppresses underlying gameplay input while open, removes bare arrow/`Home`/`PgUp`/`PgDn` and underlying `Enter` hijacking so Chinese IME composition and Enter keys stay untouched (click buttons or press `F4` to submit search/target, and press `Esc` to blur text input before closing), runs the 8-second background scan only while restock automation is active (skipping UI rebuilds on the Inventory tab or while typing), and removes the high-risk live Pal/Palbox slot scan trigger from the Advisor tab (`Ctrl+F8` exports blueprints on Settings only). `v0.4.0-rc.3` passed in-game acceptance on a Windows Steam single-player isolated save.

## 许可证 · License

[MIT](LICENSE)
