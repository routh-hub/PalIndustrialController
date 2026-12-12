# 帕鲁工业总控 v1.0.1 · Pal Industrial Controller

## 中文

- 修复生产交付与跨据点调拨的部分结算和重进恢复；移动先记录，再核对来源和目标，减少重复搬运或补单。自动化暂停时，MOD 接管的成品会留在设备，恢复后再入箱。
- 原版订单和出料槽确认已清空，但仓库未收到货时，提示核对去向，不把手领物资算作据点库存。读取帕鲁原版适性，未知值不再显示为 Lv.1。可读的公会箱库存单列，不与普通箱重复计数。
- **已在隔离存档实测**：打开 F10、退出重进、10 个铜锭、10 个 AI 核心和 10 个精炼金属锭完成生产并入箱。最终包通过 245 项自动化回归。手领后的面板状态、三据点连续调拨、生成器供料和远征等完整链路仍待实机验证。
- 适用于 Windows Steam 版《幻兽帕鲁》与 **UE4SS Experimental (Palworld)**。升级前关游戏，并备份存档和整个旧 MOD 目录（包含 TSV 账本）。回滚需同时恢复旧版 Lua 和升级前账本；只换回旧脚本不够。

## English

- Production and inter-base transfers now reconcile partial deliveries and recover after reload. Movement is recorded before it is attempted and checked at both ends. While automation is paused, mod-managed output stays at the station until collection resumes.
- Finished native orders with empty output but no confirmed deposit are flagged for review, without crediting items to base stock. Unknown work suitability no longer displays as Lv. 1. Readable guild chest stock is tracked separately.
- **Tested in a separate in-game save:** F10, reload, and production and deposit of 10 Copper Ingots, 10 AI Cores, and 10 Refined Ingots. The final build passed 245 automated regressions. Manual-pickup display, three-base routing, generator sourcing, and full expedition cycles still need in-game coverage.
- Requires Palworld on Steam for Windows and **UE4SS Experimental (Palworld)**. Close the game and back up your saves and previous mod folder, including TSV data, before upgrading. To roll back, restore the old Lua files and the pre-upgrade ledgers together.
