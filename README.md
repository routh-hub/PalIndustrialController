# 帕鲁工业总控 · Pal Industrial Controller

设好库存目标，剩下的交给工厂。按 F10 打开帕鲁工业总控：缺什么就按缺口安排什么，材料够不够、卡在哪一步，打开面板就能看见。

## 核心功能
- 按目标补货：支持一次性制造和维持库存；多个目标可共用前置材料，不必逐个工位下单。
- 跨据点分工：汇总可读取的库存，在可用据点安排生产、调拨物资、将总控接管的成品送入仓库。
- 看得见的生产链：追踪订单、库存、在途与阻塞。异常时要求核对，不把手动领走的物品算进仓库。公会箱独立显示。
- 可选帕鲁派工、远征自动化与外部 MOD 接入；本 MOD 可独立使用，不需要安装帕鲁帝国。

## 帕鲁帝国 · 开发中
今天你在安排一条产线；以后，这一箱矿可能是一座城的底气。帕鲁工业总控是工业底座，贸易、势力和领地的故事，还在后面。不是本次更新内容。

---

Set a stock target and let your bases handle the rest. Press F10 to see what needs making, what is in transit, and what is holding up production.

- Craft a batch once or maintain a stock level automatically.
- Share prerequisite batches, route goods between available bases, and move managed output to storage.
- Track orders, stock and exceptions. Manual pickups are not credited as deposits; guild chest stock is shown separately.
- Optional Pal assignment, expedition automation and integration hooks. This mod works on its own.

## Pal Empire · In development
Today you run a production line. Tomorrow, that crate of ore could keep a city running. Trade, factions and territory are not part of this build.

Windows Steam 版《幻兽帕鲁》＋ UE4SS Experimental (Palworld)。升级前关闭游戏，备份存档及旧版 MOD 目录内的 TSV 账本。回退时一起恢复旧 Lua 和升级前账本。 / Requires Palworld on Steam for Windows and UE4SS Experimental (Palworld). Back up saves and TSV ledgers. Restore both the previous Lua files and pre-upgrade ledgers to roll back.

[下载 v1.0.2-rc.4 与更新说明](https://github.com/routh-hub/PalIndustrialController/releases/tag/v1.0.2-rc.4) · [v1.0.1](https://github.com/routh-hub/PalIndustrialController/releases/tag/v1.0.1)

---

## v1.0.0 技术档案

- **19 个 Lua 5.4 模块**在 GameThread 上运行。界面刷新与切图清理由 `TickWorldHUDs` 和 `RegisterLoadMapPreHook` 驱动。详见[系统架构](docs/ARCHITECTURE.md)。
- **自动远征**会后台刷新远征所状态。开启选项并继续运行后，完成奖励会尝试送入远征所所在据点的仓库。派遣仍须通过游戏的目的地和队伍战力检查。
- **版本化工业服务与 `ModRef` JSON-RPC**：通过 `_G.PalIndustrialService` 与 16 槽位全原始类型 `ModRef` JSON-RPC（`json-modref-v1`）暴露 17 个标准方法与 23 个事件主题（64 槽位环形缓冲），支持 **PalWorld / PalEconomy / PalWar / PalEmpire** 等外部 MOD 零强依赖协同与热插拔降级。详见 [服务 API 参考](docs/SERVICE_API.md) 与 [外部 MOD 接入指南](docs/EXTERNAL_MOD_GUIDE.md)。
- **多来源需求竞争与 7 桶战略预留**：`industrial_demand.lua` 统一编排玩家目标与外部 MOD 需求（零活跃外部需求时直通 `v0.8.0` 快速路径）；`industrial_reservation.lua` 按 `actual / safetyReserve / reserved / unconfirmedDelivery / available / inTransit / stationBuffered` 7 桶严谨核算，支持部分预留、优先级抢占与原子回滚、TTL 过期与实物减损调和（`reconcile`）。
- **Journal v3 跨据点并发与部分交付**：`orders-<profile>.tsv` 升级至 15 列 `PalIndustrialJournal\t3`（无缝兼容读取 v1/v2），允许不同据点并发生产同一物品，同时严格保持同工位互斥与同据点同物串行，支持大批量订单单调部分交付推进需求进度。
- **据点 4 态可用性与 `abstractSimHook`**：每轮识别 `player_present`、`loaded_remote`、`temporarily_blocked`（`manual_review` / `storage_error` / `power_outage`）与 `unloaded_or_inaccessible`（含 `streamed_out` 流式卸载识别），并对外提供只读隔离清洗的 `abstractSimHook` 顾问扩展点。
- **Neutral Dark Slate UI 与渐进式披露**：`industrial_panel.lua` 采用深石板低疲劳语义设计系统，纯单人模式下零多余按钮；仅当存在外部需求或预留时在顶栏显示紫色胶囊入口，打开池化 **「工业引擎与据点状态检视器」**（稳态 0 重建、0 控件重叠、支持 DPI `SetRenderScale` 自适应缩放）。
- **TSV 无缝升级与压力验收**：`goals` v1、`config` v1、`orders` v1/v2->v3 100% 向后兼容；`tests/bench.lua` 实测空闲 tick `P95=0.002 ms`、`500 demands × 50 bases` 全管线 `P95=0.812 ms`、`1,600 ModRef JSON-RPC` 突发 `5,614 RPC/s`。详见 [升级与故障排查](docs/UPGRADE_AND_TROUBLESHOOTING.md) 与 [测试报告](docs/TEST_REPORT.md)。

---

## 文档导航

- [安装、操作、快捷键与回滚（MOD 内置说明）](PalIndustrialController/README.md)
- [系统架构文档（Journal v3、库存核算、UI 设计系统）](docs/ARCHITECTURE.md)
- [工业服务 API 参考（17 方法、错误码、23 事件、`ModRef` JSON-RPC）](docs/SERVICE_API.md)
- [外部 MOD 接入指南（发现、客户端、事件轮询、降级）](docs/EXTERNAL_MOD_GUIDE.md)
- [升级、TSV 兼容与故障排查](docs/UPGRADE_AND_TROUBLESHOOTING.md)
- [审查、性能基准与测试报告](docs/TEST_REPORT.md)
- [开发交接清单](docs/HANDOFF.md)
- [变更日志](CHANGELOG.md)

---

## 历史版本（v0.8.0 / v0.7.0）

**v0.8.0**（2026-12-07）新增持续补货、目标优先级、共用前置合批、跨据点远程下单、据点分工、吞吐与 ETA，以及玩家订单冲突避让。默认允许远程生产，自动远征由玩家启用。[下载 v0.8.0](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.8.0) · [变更日志](CHANGELOG.md)

**历史版本 v0.7.0**（2026-12-04）：落地 100% 单线程 GameThread `TickWorldHUDs` 运行时、零协程 11 阶段分片预览、裸 `F10` 单屏控制台与 2 个就地弹窗、6 级 UTF-8 容错模糊搜索与中英文切换。[下载 GitHub 正式版 v0.7.0](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.7.0) · 完整验证记录见 [测试报告](docs/TEST_REPORT.md)。

**历史里程碑基线**（`v0.5.0-rc.1` / `v0.5.0-rc.2`，2026-11-29）：引入目标驱动式规划（`planner.nextForGoals`、`goals-<profile>.tsv`）与无崩溃公会实时帕鲁派工（`industrial_workforce.lua:scanLiveWorkers`）。

---

## English

**PalIndustrialController v1.0.0** is a 19-module Lua 5.4 industrial controller and cross-mod service for Palworld. The mod runs on the GameThread.

- **Versioned Service API & `ModRef` JSON-RPC**: Exposes **17 methods**, **23 EventBus topics** (64-slot ring buffer), and a **16-slot primitive-only `ModRef` JSON-RPC bridge** (`json-modref-v1`) alongside `_G.PalIndustrialService`, enabling zero-hard-dependency integration with external ecosystem mods (PalWorld, PalEconomy, PalWar, PalEmpire). See [docs/SERVICE_API.md](docs/SERVICE_API.md) and [docs/EXTERNAL_MOD_GUIDE.md](docs/EXTERNAL_MOD_GUIDE.md).
- **Multi-Source Demands & 7-Bucket Reservations**: Competes player goals and external demands cleanly (preserving exact `v0.8.0` fast-path when no external demands are active), while `industrial_reservation.lua` enforces 7-bucket accounting (`actual`, `safetyReserve`, `reserved`, `unconfirmedDelivery`, `available`, `inTransit`, `stationBuffered`), priority preemption with atomic rollback, TTL expiry, and physical stock reconciliation.
- **Journal v3 Cross-Camp Concurrency & Partial Delivery**: `PalIndustrialJournal\t3` (15 columns, seamlessly reading v1/v2) supports concurrent crafting of the same item across different bases while serializing same-camp same-item orders and reporting monotonic partial deliveries.
- **4-State Base Availability & `abstractSimHook`**: Classifies bases into `player_present`, `loaded_remote`, `temporarily_blocked`, and `unloaded_or_inaccessible` (`streamed_out` detection), with an isolated sanitized `abstractSimHook` registry.
- **Neutral Dark Slate UI & Progressive Disclosure**: Refactored `industrial_panel.lua` with calm semantic-only accents, zero extra header clutter in solo mode, an on-demand pooled Engine Inspector modal when external demands/reservations exist, zero steady-state rebuilds, and clamped DPI `SetRenderScale`. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/UPGRADE_AND_TROUBLESHOOTING.md](docs/UPGRADE_AND_TROUBLESHOOTING.md).
- **Auto-Expedition** refreshes station status in the background and attempts to store completed rewards at the station's base while automation is running. It is off by default, and game-native destination and team requirements still apply.
- **Verification**. All 181 Lua regression cases passed. The earlier isolated build reached the game's team-strength check. Automatic reward collection still awaits a complete in-game run. See the [test report](docs/TEST_REPORT.md).

## 许可证 · License

[MIT](LICENSE)
