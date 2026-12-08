# 帕鲁工业总控 · Pal Industrial Controller

《幻兽帕鲁》的 UE4SS Lua 工业引擎与总控 MOD（**18 个高内聚纯 Lua 5.4 模块**，**100% 单线程 GameThread 运行时**）。在保持 `v0.8.0` 极简单屏体验的基础上，**v1.0.0（P5.5 候选基线，基于 `v0.8.0` `35fb491`）** 演进为面向全生态的工业服务平台：提供 **17 个版本化工业服务 API**、**23 主题事件总线**、**跨 MOD 原始类型 `ModRef` JSON-RPC 桥**、**7 桶库存战略预留与多来源需求竞争**、**Journal v3 跨据点并发与部分交付核销**、**据点 4 态可用性与 `abstractSimHook` 扩展点**，以及 **Neutral Dark Slate 设计系统 + 渐进式披露引擎检视器**。

> **当前验证边界（v1.0.0-rc.1）**：已完成 **L1–L3 全通（`luac54 -p` 21/21 PASS、`git diff --check` 0、176 项自动化回归 `160 + 16` 全绿）** 与 **P5.2 规模/压力基准测试**；**`⏳ 待执行 v1.0.0 隔离存档 L4 实机终验`**（不虚报已通过 v1.0.0 实机）。

---

## v1.0.0 核心特性

- **18 模块纯 Lua 5.4 架构与单线程 GameThread**：在原有 11 个核心模块基础上新增 7 个专注模块（`industrial_json.lua`、`industrial_events.lua`、`industrial_demand.lua`、`industrial_reservation.lua`、`industrial_service.lua`、`industrial_runtime.lua`、`industrial_diagnostics.lua`），`main.lua` 从 `5,323` 行精简至 `~4,272` 行（约 `115 / 200` 顶层局部），`0` 禁用崩溃 UE4SS API、`0` 协程、100% 由 `TickWorldHUDs` + `RegisterLoadMapPreHook` 驱动。详见 [系统架构](docs/ARCHITECTURE.md)。
- **版本化工业服务与 `ModRef` JSON-RPC**：通过 `_G.PalIndustrialService` 与 16 槽位全原始类型 `ModRef` JSON-RPC（`json-modref-v1`）暴露 17 个标准方法与 23 个事件主题（64 槽位环形缓冲），支持 **PalWorld / PalEconomy / PalWar / PalEmpire** 等外部 MOD 零强依赖协同与热插拔降级。详见 [服务 API 参考](docs/SERVICE_API.md) 与 [外部 MOD 接入指南](docs/EXTERNAL_MOD_GUIDE.md)。
- **多来源需求竞争与 7 桶战略预留**：`industrial_demand.lua` 统一编排玩家目标与外部 MOD 需求（零活跃外部需求时直通 `v0.8.0` 快速路径）；`industrial_reservation.lua` 按 `actual / safetyReserve / reserved / unconfirmedDelivery / available / inTransit / stationBuffered` 7 桶严谨核算，支持部分预留、优先级抢占与原子回滚、TTL 过期与实物减损调和（`reconcile`）。
- **Journal v3 跨据点并发与部分交付**：`orders-<profile>.tsv` 升级至 15 列 `PalIndustrialJournal\t3`（无缝兼容读取 v1/v2），允许不同据点并发生产同一物品，同时严格保持同工位互斥与同据点同物串行，支持大批量订单单调部分交付推进需求进度。
- **据点 4 态可用性与 `abstractSimHook`**：每轮识别 `player_present`、`loaded_remote`、`temporarily_blocked`（`manual_review` / `storage_error` / `power_outage`）与 `unloaded_or_inaccessible`（含 `streamed_out` 流式卸载识别），并对外提供只读隔离清洗的 `abstractSimHook` 顾问扩展点。
- **Neutral Dark Slate UI 与渐进式披露**：`industrial_panel.lua` 采用深石板低疲劳语义设计系统，纯单人模式下零多余按钮；仅当存在外部需求或预留时在顶栏显示紫色胶囊入口，打开池化 **「工业引擎与据点状态检视器」**（稳态 0 重建、0 控件重叠、支持 DPI `SetRenderScale` 自适应缩放）。
- **TSV 无缝升级与压力验收**：`goals` v1、`config` v1、`orders` v1/v2->v3 100% 向后兼容；`tests/bench.lua` 实测空闲 tick `P95=0.002 ms`、`500 demands × 50 bases` 全管线 `P95=0.812 ms`、`1,600 ModRef JSON-RPC` 突发 `5,614 RPC/s`。详见 [升级与故障排查](docs/UPGRADE_AND_TROUBLESHOOTING.md) 与 [测试报告](docs/TEST_REPORT.md)。

---

## 文档导航

- [安装、操作、快捷键与回滚（MOD 内置说明）](PalIndustrialController/README.md)
- [系统架构文档（18 模块、Journal v3、7 桶核算、UI 设计系统）](docs/ARCHITECTURE.md)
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

**PalIndustrialController v1.0.0** (Release Candidate P5.5, built on `v0.8.0` `35fb491`) evolves the mod into an **18-module pure Lua 5.4** industrial engine and cross-MOD service platform running on a **100% single-threaded GameThread runtime** (0 coroutines, 0 banned UE4SS APIs, `main.lua` slimmed from 5,323 to ~4,272 lines).

- **Versioned Service API & `ModRef` JSON-RPC**: Exposes **17 methods**, **23 EventBus topics** (64-slot ring buffer), and a **16-slot primitive-only `ModRef` JSON-RPC bridge** (`json-modref-v1`) alongside `_G.PalIndustrialService`, enabling zero-hard-dependency integration with external ecosystem mods (PalWorld, PalEconomy, PalWar, PalEmpire). See [docs/SERVICE_API.md](docs/SERVICE_API.md) and [docs/EXTERNAL_MOD_GUIDE.md](docs/EXTERNAL_MOD_GUIDE.md).
- **Multi-Source Demands & 7-Bucket Reservations**: Competes player goals and external demands cleanly (preserving exact `v0.8.0` fast-path when no external demands are active), while `industrial_reservation.lua` enforces 7-bucket accounting (`actual`, `safetyReserve`, `reserved`, `unconfirmedDelivery`, `available`, `inTransit`, `stationBuffered`), priority preemption with atomic rollback, TTL expiry, and physical stock reconciliation.
- **Journal v3 Cross-Camp Concurrency & Partial Delivery**: `PalIndustrialJournal\t3` (15 columns, seamlessly reading v1/v2) supports concurrent crafting of the same item across different bases while serializing same-camp same-item orders and reporting monotonic partial deliveries.
- **4-State Base Availability & `abstractSimHook`**: Classifies bases into `player_present`, `loaded_remote`, `temporarily_blocked`, and `unloaded_or_inaccessible` (`streamed_out` detection), with an isolated sanitized `abstractSimHook` registry.
- **Neutral Dark Slate UI & Progressive Disclosure**: Refactored `industrial_panel.lua` with calm semantic-only accents, zero extra header clutter in solo mode, an on-demand pooled Engine Inspector modal when external demands/reservations exist, zero steady-state rebuilds, and clamped DPI `SetRenderScale`. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/UPGRADE_AND_TROUBLESHOOTING.md](docs/UPGRADE_AND_TROUBLESHOOTING.md).
- **Truthful Verification Status (v1.0.0-rc.1)**:
  - **L2 Static**: `luac54 -p` **21/21 PASS** (18 scripts + `tests/run.lua` + `tests/test_v1.lua` + `tests/bench.lua`), `git diff --check` exit `0`.
  - **L3 Automated**: `tests/run.lua` **160/160 PASS** + `tests/test_v1.lua` **16/16 PASS** (total **176** automated suites), plus `tests/bench.lua` stress benchmarks (`0.002 ms` idle tick P95, `0.812 ms` P95 at `500 demands × 50 bases`, `5,614 RPC/s` ModRef burst).
  - **L4 Live Runtime**: **`⏳ 待执行 v1.0.0 隔离存档 L4 实机终验`** (live v1.0.0 isolated-save verification is pending; historical v0.8.0 / v0.7.0 L4 results remain documented in [docs/TEST_REPORT.md](docs/TEST_REPORT.md)).

## 许可证 · License

[MIT](LICENSE)
