# PalIndustrialController 开发交接（v0.7.0-rc.1 → Codex 接手）

## 2026-12-15 · v1.0.4 联机请求

v1.0.3 的专服包只做库存报告。v1.0.4 的 `server/Scripts/main.lua` 启用 `industrial_server.lua` 定时同步，`industrial_shared_storage.lua` 维护本 MOD 登记的链接。服务端不加载本地 HUD。检查实际启动行的模式及在线公会摘要，不能用加载行代替链接或原版扣料证据。

访客通过 `main.lua` 与 `industrial_panel.lua` 进入 `industrial_online.lua`，从 `industrial_game.lua` 发送原版请求。每个玩家和公会一份 `online-*.tsv`，单笔在途。调拨的库存变化无法区分多人同量操作，始终人工核验。权限组件返回失效对象时，在共享和请求两处均拒绝。不要把未同步库存推算为真实可用量。

上一公开版工坊条目 3852286095、Nexus 6184。打包自当前工作树，主仓库的 `.local/publish/v1.0.4/` 分为 manual、server 和 workshop。专服入口和客户端同名，切勿合并覆盖。见[复测记录](TEST_REPORT.md)和[联机操作](../PalIndustrialController/README.md)。

## 2026-12-15 · v1.0.3 适配 1.1

Steam 上一公开版已核实是 v1.0.2-rc.4。工作区为主仓库下的 `.local/v102-stability`。本轮不覆盖原主工作树或正式存档。运行代码最后保存于 17:53:41，测试最后保存于 17:53:53。交付内容见主仓库下 `.local/publish/v1.0.3`。

- 之前调试日志中的远征所订单被原版以材料不足拒绝 118 次。1.1 的箱子链接和本据点实际扣料范围不同。使用 `industrial_shared_storage.lua` 处理链接，`industrial_build.lua` 和 `main.lua` 在房主 F10 下单时先补齐本地缺口，再查本地库存、原版回执和新实体。取消摆放不会把材料搬回。补产按全局缺口记批次，已有库存调入不能重复抵扣新产量。
- 统一使用面板右下角异常区域。访客只加载预览和原版手动摆放，专服包从 `server/Scripts/main.lua` 进入 `industrial_server.lua`，不启动房主调度。详情见[实测记录](TEST_REPORT.md)和[专服说明](../server/README.md)。
- 已知边界包括目标主文件和兼容文件的连续写入。若后者失败，重启前后目标可能不同。后续可在 `persistGoalList` 的第二次写入注入失败并核查重启，避免对已提交目标重复重试。

## 2026-12-13：v1.0.2 稳定性修复（开发中）

### 15:12–15:18 隔离发现的问题（rc.2 不发布）

- 确认 rc.2 进隔离世界、F10 和完整库存预览可用。15:14:50 原版接单后暂停，15:15:01 用户恢复运行，15:15:06 原炉同批金属锭 ×10 正确入箱，批次账本 10/10。从未打开正式档；启动早期 Steam 重定向到原安装目录后停止那个带隔离 UserDir 的进程，改用隔离副本自己的引导器并核实版本。
- 实机复现确认窗内重复下单：15:16:04 A 据点原单，15:16:07 暂停；用户手领取走后，15:16:24 恢复运行，15:16:29 调度向 B 发同一批次的第二笔 ×10。15:16:37 收到第二次不能证明入库的空槽读数，A 才被标为 `native_order_ended`。两笔确属同一批次 ID，不是同物不同批。隔离问题现场单独保留，禁止用这个结果把 rc.2 标为通过。
- 根因是首次确切空槽读取不应显示「在产」，但调度器错误地把它当成可补的缺口。修复是在第二次确证前暂停发新生产/调拨请求，不把空槽计作在产，并记录玩家实际提交的批次 ID 及已验证搬运。v1.0.2-rc.3 离线 284 项与两版迁移 13 步均通过。其中新回归在 rc.2 可复现跨据点重下和先发调拨两个分支，修复后两分支均不发新请求。rc.3 隔离实机尚未复验。


### 第二轮：续接本地候选

- 跨据点自动调拨现在先写入真实搬运量，再以同一票据结算关联的最终需求；两端库存偶然同变不能顶替收据。成功结算后才退原行。中断重进可补记；旧版待核验调拨兼容保留，无确定收据不得补记，人工解锁会暂停精确关联批次。原料/前置品不能冒充成品交付。
- 90 秒停滞使用分工种实际进度。角色进度仍在前进时不误驱逐；缺读和数字微抖不能无限延后。原版拒绝解除时不显示成功。这不是旧的 9/10 现象的根因证明。
- 新建单次目标使用独立批次 ID，修改仍在运行的同一批次保留 ID；旧收据和核验不得影响重新新建的同物目标。早期旧版未分配 ID 的在途工作维持原格式兼容。若已验证入箱但其外部需求账本缺失，保留待补记，不冒充已结算或再搬。
- 采集场、原版多产物收集及远征领取，在原版双端搬运被实际核对后，按发送前冻结的同物批次 ID 结算。首批 4 消耗后重进只补 6；暂停仍可补记已搬量，不会擅自恢复运行。来源与目标随收据落盘，不把普通库存变化、农田或牧场自然产物当作单次交付证据；农田、牧场的单次交付归因仍未接上。
- 14:56 后完整候选输出：283 项离线回归、28 个 Lua 文件语法、v1.0.0/v1.0.1 合成升级与配对回滚 13 步及基准负载均通过。v1.0.2-rc.2 是本地待实机候选，未发布、未进入游戏。


- 已发布基线 v1.0.1：GitHub `26ea791`、Steam 创意工坊 `3852286095`、Nexus `6184` 主文件 `26558`。Nexus 已通过扫描。此分支不是已发布包，保留正式游戏、原开发工作树和正式存档。
- 手领保护：只信同一原版设备、同一出料槽连续读到的空队列；不可读、换槽和卸载不会提前结束核验。已结束原因不会被后续失联覆盖。对本版新发的托管生产单，只用带票据的真实搬运收据记账；旧账兼容继续读取，不把已经确认的交付倒扣。
- 结束且去向未知的订单只允许解除核验并保持暂停；按精确关联 ID 暂停未完的单次目标，含异地/前置料和跨 MOD 需求。目标或外部需求保存失败不清原单；已发出的精确外部收据仍按原账结算，不自动重发。持续库存目标及无关联目标不暂停。
- v1.0.2-rc.1 手领/入箱检查点：28 个 Lua 文件语法通过，258 项自动化回归及 v1.0.0 → 候选 / 成对回滚的 7 个迁移阶段通过。包括无关同物入库、出料错槽、加载后重新确认、上游跨营地批次、外部需求写失败保留原单。[隔离验收清单](V1.0.2_ISOLATED_ACCEPTANCE.md)全部实机项目待验。

## 2026-12-09 v1.0.0 发布构建

- 自动远征开启并继续运行时，后台读取远征所原版状态，并将待领物资送入远征所所在据点的仓库。每次请求先原子写入调拨账本，再检查源容器扣减和目标仓库增加。结果不明会暂停并保留待核验记录，重启后仍可查看。
- 隔离存档中，前一构建已加载 `v1.0.0` 并读取远征所。原版因可用帕鲁或属性战力不足拒绝启动并释放预选队伍。自然完成、自动领奖和返回空闲仍待实机覆盖。详见[测试报告](TEST_REPORT.md)。

## 2026-12-09 v1.0.0 隔离实机准备

- 本轮以 `b58eb37` 加工作区重构为基线，保留 Antigravity 的源码改动。修复了跨据点在途量误计、配方索引下的工种需求、配置主文件不可读时的备份回读，以及旧调拨记录槽位。撤回会丢失幂等记录和导致重启后编号复用的终态裁剪，继续保留原 TSV 格式。
- 最终候选 19 个 Lua 脚本都已放入 `.local/v1.0.0-l4-20261209/candidate/PalIndustrialController/`，含新增的 `industrial_util.lua`。语法 22/22、回归 180/180、`git diff --check` 和独立复审通过，新增 UMG 符号已核对本机 SDK。详见 [测试报告](TEST_REPORT.md)。
- 固定隔离目录为 `C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance`，其中唯一顶层世界的目录 ID 为 `0F9F4305C0D44909BE7642DAA3401981`，显示名 `Palpagos Islands`。阶段目录含隔离世界副本、隔离档案 TSV、安装脚本备份及正式存档哈希基线。游戏仍关闭，候选未安装。
- 开测时先核对候选哈希、启动命令行和实机世界 ID，再测 F10、中文输入与同进程退标题重入。原版订单核验、多据点同物并发与外部需求随后分场景进行，参考测试报告既有 L4 清单。

## 2026-12-08 v1.0.0-rc.1（P5.5）L1–L3 工程收尾与交接

- **架构与版本状态**：基于 `35fb491`（`v0.8.0`）完成 **PalIndustrialController v1.0.0** 全量开发与文档同步。模块架构由 11 模块扩展为 **18 个纯 Lua 5.4 核心模块**（新增 `industrial_json.lua`、`industrial_events.lua`、`industrial_demand.lua`、`industrial_reservation.lua`、`industrial_service.lua`、`industrial_runtime.lua`、`industrial_diagnostics.lua`），`main.lua` 从 `5,323` 行精简至 `~4,272` 行（约 `115 / 200` 顶层局部），保持 0 禁用 UE4SS 接口、0 Lua 协程、100% 单线程 GameThread `TickWorldHUDs` + `RegisterLoadMapPreHook`。
- **核心能力落地**：
  1. **服务化与跨 MOD 桥接**：17 个版本化 Service API + 23 个事件主题（64 槽环形缓冲）+ 16 槽位全原始类型 `ModRef` JSON-RPC（`json-modref-v1`）与 `_G.PalIndustrialService`。
  2. **多来源调度与账本升级**：3 来源需求竞争（零活跃外部需求保留 `v0.8.0` 快速路径）、7 桶战略预留与原子抢占/调和、Journal v3（15 列，兼容 v1/v2）跨据点同物并发与单调部分交付。
  3. **可用性与 UI 重构**：据点 4 态分类 + 隔离 `abstractSimHook`、Neutral Dark Slate 设计系统、渐进式披露顶栏胶囊与池化引擎检视器、DPI `SetRenderScale` 自适应缩放。
  4. **配套文档**：新增 [SERVICE_API.md](SERVICE_API.md)、[EXTERNAL_MOD_GUIDE.md](EXTERNAL_MOD_GUIDE.md)、[ARCHITECTURE.md](ARCHITECTURE.md)、[UPGRADE_AND_TROUBLESHOOTING.md](UPGRADE_AND_TROUBLESHOOTING.md)，并同步更新 [README.md](../README.md)、[PalIndustrialController/README.md](../PalIndustrialController/README.md)、[CHANGELOG.md](../CHANGELOG.md) 与 [TEST_REPORT.md](TEST_REPORT.md)。
- **L1–L3 验证与压力基线（已通过）**：
  - **L2 静态**：`luac54 -p` **21 / 21 PASS**（18 脚本 + `tests/run.lua` + `tests/test_v1.lua` + `tests/bench.lua`），`git diff --check` 退出码 `0`。
  - **L3 自动化**：`tests/run.lua` **160 / 160 PASS** + `tests/test_v1.lua` **16 / 16 PASS**（共 **176** 项自动化套件全绿）。
  - **P5.2 压力基准（`tests/bench.lua`）**：空闲 `onHudTick` `P95=0.002 ms`（`833,333 ops/s`）；`500 demands × 50 bases` `P95=0.812 ms`（`1,326 ops/s`）；`1,600 ModRef JSON-RPC` 突发 `5,614 RPC/s`；200 轮长跑 `0.565 ms/iter`（`755 -> 1,084 KB`）。
- **L4 实机状态与下一步**：**`⏳ 待执行 v1.0.0 隔离存档 L4 实机终验`**。请使用隔离 `-UserDir` 部署 18 个脚本后，重点实测：1）返回标题重入世界（`LoadMapPreHook`）；2）外部需求 + 玩家已达标目标协同；3）跨据点同物并发制造；4）流式卸载据点（`streamed_out`）；5）农田/牧场/远征/断电应急/90 秒停滞自愈检查点（详见 [TEST_REPORT.md](TEST_REPORT.md)）。

## 2026-12-07 Nexus Mods v0.8.0

- 已公开发布 Pal Industrial Controller，条目 `6184`，分类 Gameplay。双语介绍、封面、UE4SS 外部依赖、MIT 许可和 AI 生成内容及媒体披露已填写。 [Nexus Mods 条目](https://www.nexusmods.com/palworld/mods/6184)
- 唯一主文件为 `PalIndustrialController-v0.8.0.zip`。脚本与 GitHub v0.8.0 一致，Nexus 版另附 MIT 许可证。已验证公开文件列表，发布时 Nexus 正在扫描。 [公开文件页](https://www.nexusmods.com/palworld/mods/6184?tab=files)

## 2026-12-07 Steam 创意工坊 v0.8.0

- 已公开上架 Steam 创意工坊，条目 `3852286095`。公开页面已核对标题、封面、订阅入口、1.192 MB 内容及 UE4SS 需求项 `3625223587`。 [工坊条目](https://steamcommunity.com/sharedfiles/filedetails/?id=3852286095)
- 工坊详情页中英文均已补全 5 项核心功能、6 项特色功能和安装说明，以实测异地交付碳纤维 ×10 开篇。已核对 Steam API 返回的说明与发布稿一致，公开页面显示完整双语内容。
- 工坊包位于 `.local/publish/v0.8.0-workshop/`。11 个 Lua 与 GitHub 标签 `v0.8.0`（`35fb491`）逐字节一致，工坊包 Lua 语法 11/11，包结构独立复审通过。本机已安装的 UE4SS DLL 与工坊需求项的 DLL 哈希一致。本次未用新订阅进入游戏。

## 2026-12-07 v0.8.0 发布交接

- 从本地 `main` 的 `22d4b26` 及 Antigravity 未提交的 v0.8.0 `main.lua` 接续。完成候选排序、ETA 据点范围及采集缺料刷新修复。项目技能和工作流的本地未提交文件保存在工作区。
- Lua 静态检查 12/12，回归 160/160，两位独立审查员复审通过。隔离进程确认装载 v0.8.0。按用户要求直接发布，最终构建进世界后的验收未执行。测试前的本机脚本已还原，正式存档与正式档案文件哈希一致。
- `736c694` 的隔离核心验收见下文。断电应急派工与 90 秒停滞升级保留自动化证据，待相应场景的实机专项。

## 2026-12-07 自治第二阶段（P1 + 卡顿平滑）与第三阶段（P2）L1–L4 综合闭环（`736c694`）

- **当前版本与代码状态**：
  - **P0（自治第一阶段）**：已提交于 `efa40c2`，L1–L4 核心闭环通过（`136/136` + 隔离存档实机已验证）。
  - **P1（P1.1–P1.4 + 4 项实机卡顿平滑）**：检查点 `6382b9c`，已并入当前本地提交 **`736c694`**；包含持续目标与防超产、据点角色分工、发电基建与 90s 停滞自愈、产能建设建议及 4 项帧卡顿平滑（`600s` 配方解锁缓存、采集 `32s / >= 100` 节流、远征指数退避、闲置自适应退避）。
  - **P2（P2.1–P2.4）**：已合并提交于本地 **`736c694`**；包含实绩吞吐遥测与选台决胜（`dashboard` + `planner`）、纯只读 `simulateGoal` 与可见页池化 `etaHint`、第三方 MOD 配方/设备/帕鲁异常容错（`skippedStations`、未知工种 `99` 兜底、`1..10` 等级与控制字符过滤），以及共享工位/订单所有权冲突避让（`observeStationOwnership`、`external_conflict` fail-closed 锁存与 `0` 次强撤单/解派）。
  - 全部改动严格限定在原有 **11 个核心 Lua 模块**，无新增文件/页签/模态弹窗，TSV 格式 100% 向后兼容，100% 单线程 GameThread（0 协程、0 禁用崩溃接口）。
- **L1–L4 综合验证结果（严格区分已实测与未自然触发项）**：
  - **L1（代码与部署一致）**：已部署的 11/11 `.lua` 文件与本地提交 `736c694` 逐文件 SHA-256 一致（`DEPLOY_SHA256_DIFF=0`）。
  - **L2（静态检查与独立审查）**：`luac54 -p` **12/12** 通过、`git diff --check` 退出码 0；P1 与 P2 独立只读 `team-reviewer` 复审均给出 **`APPROVE`**。
  - **L3（自动化回归）**：`tests/run.lua` **157/157** 全部通过（0 失败）。
  - **L4（统一隔离存档实机验收，2026-12-07 11:05–11:30 UTC+8）**：✅ **已通过核心合并场景**（`Palworld-Win64-Shipping.exe` PID `29976`，`-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance"`；`%LOCALAPPDATA%\Pal\Saved\SaveGames` 下 `26` 个 `Level.sav` 运行前后 SHA-256 `CHANGED=0`；归档日志 `.local/l4-p1p2-acceptance-UE4SS.log` 共 `1,069,320` 字节 / `297` 条 `PalIndustrialController` 记录，**`0` 条 Lua/运行期/守恒错误**，退出时 `orders-*.tsv` 清空）：
    1. **P1.1 持久化与多页 UI（18 条目标 / 3 页）**：`goals-*.tsv` 正常往返 5 列 `[维持]`（`CopperIngot`、`WorldTreeIngot`、`MachineParts`）与 8 列 `[批次]`（`StainlessSteel ×100`、`MachineParts2 ×100`、`Bio_Coolant ×100 p1`），无 UI 重叠、0 Lua 错误。
    2. **P2.3 第三方 MOD 实机容错**：并存 `PalSchema`、`WorldTreeDragonSuperEvolution`、`IntegratedStorage`，完整扫描、规划、派工、生产、收运并解派 MOD 配方（`Bio_Coolant`、`StainlessSteel`、`WorldTreeOre`、`WorldTreeIngot`、`PalSphere_Ancient_2`）与 Lv.10 帕鲁（`焰煌 生火 Lv.10 spd=46710`、`缀夜星 手工作业 Lv.10 spd=8640`、`贝菈露洁 手工作业 Lv.10 spd=8640`、`融焰娘 手工作业 Lv.10 spd=19440`），0 错误。
    3. **P2.1 重复生产、吞吐遥测与跨据点调拨**：`11:07:57->11:09:34` 野外远程 `StainlessSteel ×100`（`焰煌 Lv.10`）自动收运核销 `1007/1007`（`done=1`）并解派；`11:12:09->11:14:42` 多波次 `Bio_Coolant`（`×16`/`×3`/`×7`/`×1`）自动跨据点调拨 `IceOrgan`（`×3`/`×7`/`×1`）与 `PalFluid ×26` 并自动派工/解派；`11:19:01->11:19:33` 与 `11:27:38->11:28:26` 重复两轮 `MachineParts2 ×100`（`融焰娘 Lv.10`）`count=100` 收运核销 `5934/5934`（`done=1`）并解派（实机触发 P2.1 EMA 与 P2.2 可见页 ETA）。
    4. **P2.4 所有权冲突避让**：`11:06:58` 识别已有玩家订单（`external_takeover`，`actual=MachineParts`）未撤单；`11:14:59` 玩家覆写活跃 MOD 工位配方（`recipe_changed`，`expected=Bio_Coolant` -> `actual=PalSphere_Ancient_2`）后 fail-closed 锁定为 `Order marked for manual review (external recipe change)`，**0 次调用 `cancelOrder` / `unassignWorker`**，并于 `11:16:11` 经玩家核对解锁恢复。
    5. **4 项帧卡顿平滑**：25 分钟（`50` 次刷新）`avgTotal=55ms`、`maxStnScan=33ms`（`600s` TTL 消除此前 5 分钟 `103–143ms` 尖峰）；`woodCollects=26`（约 `1/min`，较此前 `7.5/min` 降约 `86%`）；命中自适应 `20s` 空闲轮询（`11:28:47->11:29:07->11:29:27->11:29:47->11:30:27`）；命中远征失败指数退避（`11:19:33->11:20:34 (+61s)->11:22:34 (+120s)->11:26:48 (+254s)`）并在 `11:27:38` 新目标提交时重置。
  - **未自然触发专项子项（保持诚实边界）**：断电应急 `suit=4` 发电重分配（`energyRatio < 0.25`）与 `90s` 帕鲁停滞自愈升级在本次 25 分钟正常供电及 Lv.10 高速完工运行中未自然触发，维持 **L1–L3 已验证（`157/157`）**。
- **下一步动作**：
  1. 将本轮 4 份文档（`TEST_REPORT.md`、`HANDOFF.md`、`COMPETITIVE_MATRIX.md`、`CHANGELOG.md`）的 L4 验收同步记录一并纳入仓库状态。
  2. 如后续需要针对断电应急派工（`energyRatio < 0.25`）与 `90s` 停滞升级补齐 L4 实机专项，应在受控断电或故意阻滞条件下单独复测记录；未专项实测前继续如实标为 L1–L3 已验证。详见[测试报告](TEST_REPORT.md)。

## 2026-12-06 完整介绍视频与两据点交付实录

- 一分钟内的宣传版位于 `C:\Users\sunyi\Videos\PalIndustrialController-Short-Intro-1080p.mp4`，58.25 秒，1080p，已完整解码。沿用隔离存档素材，保留跨据点交付、逐级补料、自动派工、远征、同类差异和片尾 F10 导览。
- 完整版位于 `C:\Users\sunyi\Videos\PalIndustrialController-Full-Intro-1080p.mp4`。包含跨据点碳纤维实录、多级配方流程、材料预留与合批、派工解派、交付核验、远征手动与自动，以及六款同类 MOD 的作者公开功能对照。片尾用实际界面介绍 F10 的下单、目标列表、运行状态、两个独立开关和告警诊断。历史实机日志和自动化用例在片中注明来源类型。
- 对照部署的第一阶段 `efa40c2`，在隔离存档实机跑通两笔向 `(325, -307)` 交付的碳纤维订单。第一笔复用 1 个余量，再跨据点生产和交付 9 个，目标库存 1 → 11。第二笔全程录下异地下单、派工及收货，生产在 `(292, -99)` 执行，目标库存 11 → 21，最终 10/10。详见测试报告顶部。
- 一次在同一游戏进程内重进隔离世界时出现原生访问冲突，归因待查。冷启动后完成上述两单。正式存档 `Level.sav` 核对无变化。成片保存在本机，Steam 录制已恢复为关闭。
- 远征补录记录了队伍条件不足时的安全退出，以及自动远征开关。片中引用此前手动草原远征完成的实机记录，注明玩家在原版远征所领奖。缺料触发自动远征仍待专项实机验证。

## 2026-12-06 自治第一阶段介绍视频

- 成片位于 `C:\Users\sunyi\Videos\PalIndustrialController-Phase1-Intro-1080p.mp4`，58.6 秒，1080p，含普通话合成旁白和中文字幕，已完整解码验证。画面标注开发版预览，片尾指向 GitHub 公开下载的 v0.7.0。
- 录制前确认部署的 11 个 Lua 文件与 `efa40c2` 一致，语法检查 12/12，自动化回归 136/136。实录进程使用 `-UserDir=…\PalIndustrialP0Acceptance`，`UE4SS.log` 记录野外远程生产、佩克龙派工、中型帕鲁之魂 ×10 自动入箱及完工解派。控制台显示库存 48 → 58。录制前后比对正式目录下 10 个 `Level.sav` 的 SHA-256 均相同。
- 未上传成片。用户停止电脑操作时，录制已保存，隔离游戏进程仍在运行。工作区同期有第二阶段未提交改动，本片取材于已部署的第一阶段提交。

## 2026-12-06 自治第一阶段 · 需用工位自动清障修复与 P0 终版 L4 闭环

- **需用工位残留手动产出自动清障与 `delivery_stall` 修复**：
  - `PalIndustrialController/Scripts/main.lua`：新增 `neededStationsForActiveGoals`（尊重 `disabledStations`、基于上一轮 `goalDiagnostics` 过滤活跃未达标目标、识别同物品输出并执行最多 4 跳的缺料门控前置 BFS）、`syncStationCollectBlocked`（同步接入 `advancePreview`）、按 `failCode` 过滤的 `stationCollectBlocked` 锁存（避免对 `queue` / `access` / `holdsStock` 暂态误锁 120 秒）、`candidateStatus` 阻塞产出检测，以及 `buildTraceForCode` 针对 `delivery_stall` 的明细透出。
  - `PalIndustrialController/Scripts/industrial_planner.lua`：在 `orderStatus`、`planItem`、`M.next` 与 `M.nextForGoals` 间共享 `stationDeliveryStall` 与 `findOutputStallForItem`，防止满箱或未收运的手动产出被健康态 `"delivery"` / `"queue"` 掩盖。
- **L1–L4 验证状态（如实记录）**：
  - **L1**：修改已落盘于 `main.lua`、`industrial_planner.lua` 及 `tests/run.lua`（未改目录结构，11 核心脚本部署体系不变）。
  - **L2**：`luac54 -p` **12/12**、`git diff --check` 退出码 0；独立只读 `team-reviewer` 在 2 P1 + 2 P2 + 3 P3 修复后复审给出 **`APPROVE`**。
  - **L3**：`lua54 tests/run.lua` **136/136** 全部通过。
  - **L4（隔离实机 `-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance" -windowed`，PID `32584`，0 Lua 错误、0 守恒异常）**：
    - `19:55:32.928`：活跃目标 `PalUpgradeStone2` 所需粉碎机 `3dda672e...` 自动清障收运残留手动产出 `Pal_crystal_S ×185`（`canTransportOut == false`）至同据点箱子（`dcfb759b...`）。
    - `19:55:32.943`：15 ms 后在野外（`playerCamp=nil`）远程确认 `PalUpgradeStone1_2 ×10` 于 `3dda672e...` 受理并自动派工 `佩克龙`（浇水 Lv.3）。
    - `19:56:05.091`：自动收运 `PalUpgradeStone2 ×10` 入箱并核销交付（`38 -> 48`，`completed=1`），随即释放 `佩克龙`（`station_idle`）。
    - 农田全周期作物、牧场在岗掉落、三据点零原矿到成品全链及 `RegisterLoadMapPreHook` 切图重载恢复仍为未专项实测的边缘 L4 项，详见[测试报告](TEST_REPORT.md)。

## 2026-12-06 自治第一阶段 · 远程据点材料作用域修复与 L4 隔离验收

- **Bug #2 根因与修复（空据点 / 野外远程生产）**：
  - 隔离实机 L4 日志证实原版 `UPalUIConvertItemModel`（`CalcMaxProductableNum()` / `CanStartProduction()`）通过本地玩家的 `UPalInsideBaseCampCheckComponent::NowInsideBaseCampID`（`Pal.hpp:12650, 25124-25137`）读取据点库存而非 `factory:GetBaseCampIdBelongTo()`，从而在野外（`playerCamp == nil`）报 `原版判定缺少材料`，或在 `playerCamp ~= station.camp` 时按玩家当前据点库存错误钳制批量。
  - 在 `PalIndustrialController/Scripts/industrial_game.lua` 的 GameThread 同步远程 `M.startOrder` 期间临时将 `NowInsideBaseCampID` 切换为 `factory:GetBaseCampIdBelongTo()`，执行 `NowInsideBaseCampID` + `GetInsideBaseCampID()` 双重回读校验，支持骑乘玩家回退（`GetDefaultPlayerCharacter`，`Pal.hpp:13114` / `UPalUtility::GetPlayerCharacter`，`Pal.hpp:38067`），对有效 Pawn/组件切换失败采用 fail-closed 拦截，并在所有返回及异常路径通过无条件 `pcall` 恢复原始状态（含 `{0,0,0,0}` 野外态）且不触发进出据点委托；同时在 `main.lua` / `industrial_game.lua` 新增防刷屏 `Plan idle` 与本地/远程 `declined before request` 诊断日志。
- **L1–L4 验证状态（如实记录）**：
  - **L1**：修改已落盘于 `industrial_game.lua`、`main.lua`、`tests/run.lua`（连同前序 P0.1–P0.5 与撤单/远程调度改动）；11 个 Lua 脚本已全部部署至 `E:\Steam1\steamapps\common\Palworld\Mods\NativeMods\UE4SS\Mods\PalIndustrialController\Scripts`（`DEPLOY_LUA=11`，`DEPLOY_SHA256_DIFF=0`；`v0.7.0` 备份保留于 `%LOCALAPPDATA%\Temp\PalIndustrial-P0L4-Backup-20261206`，正式存档 `7929F8BA...` 未触碰）。
  - **L2**：`.local\lua54\native\luac54.exe -p` **12/12**、`git diff --check` 退出码 0；独立只读 `team-reviewer` 返回 **`APPROVE`**（0 P0 / 0 P1；P2/P3 加固已应用并复验）。
  - **L3**：`.local\lua54\native\lua54.exe tests/run.lua` **135/135** 通过（覆盖远程 `NowInsideBaseCampID` 作用域切换、骑乘回退、异常恢复与 fail-closed 保护）。
  - **L4（隔离实机 `-UserDir="C:\Users\sunyi\AppData\Local\Temp\PalIndustrialP0Acceptance" -windowed`，PID `4204` & `33560`，0 Lua 错误）**：已实机通过**野外（`playerCamp=nil`）远程下单与端到端闭环**（`19:21:00` `Thermal_Core ×10` `76 -> 86` `completed=1`、`19:21:36` `MachineParts2 ×10` `5724 -> 5734` `completed=1`，均在 `productionCamp=7ef24955...` `station=0e456102...` 完成自动派工 `融焰娘`/`兔绣袖`、成品自动入箱、交付核销与 `station_idle` 释放）、**成品自动入箱 `collectStationOutput`**（`Thermal_Core ×10`、`MachineParts2 ×10`/`9`/`1`、`StainlessSteel ×1` 及伐木场 `Wood ×8485` 连续收获，尊重 `canTransportOut == false` 保留粉碎机 `PalUpgradeStone2`）、**取消目标同步撤单 `Cancel_ServerInternal`**（`18:30:06` `Pal auto-dispatch released 融焰娘 (goal_cancelled)` + `Cancelled native station order on goal removal: station=abea045e... recipe=AIcore (cancelled)`）及**每目标 `p1` 优先级切换**；农田全周期作物与牧场在岗掉落派工、三据点零原矿到成品全链、`RegisterLoadMapPreHook` 切图重载恢复在本轮未专门实测，仍列为待全矩阵 L4 补充项。详见[测试报告](TEST_REPORT.md)。

## 2026-12-05 自治第一阶段 · Antigravity 接手完成 P0.1–P0.5 源码与审查闭环

- Codex 达到用量上限后，由 Antigravity（Gemini 4 Neon + `gemini-dev-team`）接手完成自治第一阶段（P0.1–P0.5）剩余源码实现与核验：对照 `CXXHeaderDump/Pal.hpp` 与 `Pal_enums.hpp` 逐项核对新增 SDK 签名，更新 `industrial_game.lua`、`industrial_planner.lua`、`industrial_goal.lua`、`industrial_workforce.lua`、`industrial_workforce_opt.lua` 与 `main.lua`；经独立只读审查员（`team-reviewer`）对抗审查首轮检出 16 项问题（1 P0 + 7 P1 + 5 P2 + 3 P3），全部修复后二轮复审给出 **`APPROVE`**（0 P0 / 0 P1）。
- **P0.1/P0.3 成品自动入箱与跨据点物流加固**：`industrial_game.lua` 在 `startOrder` 保持 `persist -> transport -> submit` 顺序并用 `pcall` 保护 `UpdateProductSetting_TransportToStorage(true)`、记录 `station.canTransportOut`；`rankedContainers` 按「同物未满堆叠 > 无过滤空箱 > 有过滤空箱」排序并守卫容器有效性；新增严格守恒型 `collectStationOutput`（核验 `journal.holdsStock` 防同据点基线污染，区分 RPC 前暂态错误与 RPC 后守恒异常）。`main.lua` `collectReadyOutputs` 自动收运已完工设备与采集点产出并在同轮 `reconcileDeliveries` 核销，0/0 退避 120 秒交还原版搬运，尊重 `canTransportOut == false` 与 `disabledStations`，守恒异常 fail-closed 锁定 `collect_unconfirmed` 且不被二次核销覆盖。`industrial_planner.lua` 增加 `campSuitabilityPower` 选址加权与少调拨次数/少缺料优先选址。
- **P0.2 原材料统一获取（采集/多产物/农田/牧场/远征）**：`industrial_game.lua` 扩展 `readGatherers` 读取 `ProductItemModel` 产槽与 `PalMapObjectMultiProductModel`，新增 `readFarms`（`PalMapObjectFarmBlockV2Model` + `GetFarmCropDataTableAccess` 作物表映射，并守卫 `FarmBlockV2_Potato` 防误判生火）与 `readRanches`（`PalMapObjectMonsterFarmModel` + 仅在 `IsAssigned()` 为真时读取 `SpawnItemInfoPerAction.StaticItemId`），同步至 `createPreviewStepper`；`industrial_workforce.lua` 新增纯 Lua `ranchDrops` / `ranchDropsFor` / `ranchSupplyItems` / `campSuitabilityPower`；`industrial_planner.lua` 与 `main.lua` 将生长中农田（`cropState == 3`）、牧场与已启用自动远征纳入健康 `phase = "materials"` 原料来源（未选作物 `cropState == 1` 保持阻塞），`runExpeditionCycle` 将生长中农田与牧场计入本地 `gatherableSet`。
- **P0.4 多层/跨范围前置合批与下游共享库存软预留**：`industrial_planner.lua` 将 `sharedDemand` 扩展至多层单瓶颈依赖链（带 `ancestorMaterials` 保护防消耗上级原料），默认支持全局 `*` 与据点目标跨范围合批、`crossScopeBatch = true`（远程开启时）支持不同据点目标共用同设备同配方前置批次；`industrial_goal.lua` `recordArbitration` 支持 4 参 `sharedGoalIds` 清零同批所有目标跳过计数；`nextForGoals` 新增单轮次分层 `softReserve`（高优先级或防饥饿目标在推进或等待可达在途前置时保护已备齐直属原料，硬阻塞/暂停/完工目标不占预留，防饥饿阈值仍可优先轮转）。
- **P0.5 全局优先级派工、搬运帕鲁保护与瓶颈重分配**：`industrial_workforce_opt.lua` 与 `main.lua` 接入 `stationPriorities` / `materialPriorities` 优先级派工排序；当据点有待搬成品（`outputCount > 0`）时保护据点最后 1 只真正空闲的搬运帕鲁（排除发电/冷却/牧场关键基建与牧场在岗帕鲁）；支持农田阶段派工与 `farm_growing` / `suit_changed` 自动释放、牧场空位匹配掉落派工与 `material_satisfied` 释放；支持过驻留期（`dwellSeconds`）的 MOD 托管采集/农田帕鲁向紧急生产瓶颈安全释放（`reallocated_to_bottleneck`，严格与 `pickBestPal` 资格一致，绝不触碰玩家固定岗位或破坏搬运保护）。
- **用户反馈两项 v0.7.0 修复闭环（取消同步撤单 + 跨据点远程调度默认开启）**：
  - **取消目标同步撤单**：`industrial_game.lua` 新增 `game.cancelOrder`（基于已核验 `UPalMapObjectConvertItemModel::Cancel_ServerInternal(const int32 RequestPlayerId)`，`Pal.hpp:26894`），带房主权限、存活 `registeredCamp`、非销毁、据点归属与 `expectedRecipeId` 校验；`main.lua` `goalRemove` 接入 `cancelOrphanedOrdersForRemovedGoal`，取消目标时同步撤销不再被剩余活跃目标共用的直属与上游 MOD 订单（不触碰共用订单、`manual == true` 手动单及已完工 `completed` 批次删除，保留未确认 `not rec.seen` 账本，并在 `saveJournal()` 失败时 fail-closed），立即释放 MOD 托管制造及独占原料采集帕鲁并刷新快照/账本。
  - **跨据点远程调度默认开启**：`industrial_config.lua` 在单机/房主权威端将 `remoteDispatch` 默认设为 `true`（无缝升级含 `experimentalRemoteDispatch\t0` 的旧版 `v0.7.0` `config-*.tsv`，同时严格尊重显式 `remoteDispatch\t0` 退出配置；`experimentalAutoExpedition` 保持默认 `false`）；玩家站在无材料/无工作台的空据点或全部据点之外（`currentCamp == nil`）选择全局 `*` 目标时，可立即发起跨据点调拨与远程生产而无需返回生产据点；未加载远程设备仍通过 `CanStartProduction() == 2` 安全拦截并在到达时自动重试。
- **四级验证现状（严格区分）**：L1 全部修改已落盘于工作树（含 `industrial_config.lua`、`industrial_game.lua`、`industrial_planner.lua`、`industrial_goal.lua`、`industrial_workforce.lua`、`industrial_workforce_opt.lua`、`main.lua`、`tests/run.lua`；`remoteDispatch = true` 默认开启、`experimentalAutoExpedition` 保持默认 `false`，尚未部署至游戏 MOD 目录）；L2 `.local\lua54\native\luac54.exe -p` **12/12** 0 错误、`git diff --check` 退出码 0、0 禁用崩溃接口（`ForEachRow`、`TargetContainer.SlotArray`、`WorkerDirector.CharacterContainer` 槽位句柄）、0 Lua 协程、全部新增 SDK 符号已在 `CXXHeaderDump/Pal.hpp` 与 `Pal_enums.hpp` 核验，独立只读 `team-reviewer` 对 P0.1–P0.5（16 项修复）与本轮两项修复（4 项修复）复审均给出 **`APPROVE`**（0 P0 / 0 P1 / 0 P2）；L3 `.local\lua54\native\lua54.exe tests/run.lua` **134/134** 通过（0 失败，含新增 15 项 P0.1–P0.5 回归及 3 项 `cancelOrder` / `goalRemove` / 空据点与野外默认 `remoteDispatch` 专项回归）；L4 ⏳ **尚未执行实机验证**，按约定留待阶段末与用户协作在隔离参数 `-UserDir="$env:LOCALAPPDATA\Temp\PalIndustrialP0Acceptance"` 下部署并集中实测（关键检查点：成品自动入箱与过滤箱、同据点多炉基线保护、农田全周期与牧场掉落、搬运帕鲁保护与瓶颈重分配、三据点协作与零原矿全链、零崩溃与 `RegisterLoadMapPreHook` 重载、目标控制台取消在制订单调用 `Cancel_ServerInternal`、升级旧 `v0.7.0` 配置后从空据点/野外发起全局 `*` 任务），详见[测试报告](TEST_REPORT.md)。

## 2026-12-05 自治第一阶段 · 每目标优先级

- 在现有目标行点击优先级按钮，按普通、高、低、普通循环。暂停时可设置。`industrial_panel.lua` 与 `industrial_i18n.lua` 沿用现有按钮池和中英文显示。`industrial_goal.lua`、`industrial_planner.lua` 和 `main.lua` 负责目标持久化、排序和动作入口。
- 有效等待次数已达轮转阈值的目标优先安排。其他可执行目标按高、普通、低排序，同档继续按缺口紧迫度和原有决胜规则排序。优先级修改只原子写入 `goals-*.tsv`，写入失败恢复界面原值。
- 旧 5、7、8 列目标读取为普通。高低优先级使用可选后缀，普通优先级沿用原格式。v0.7.0 读取含显式优先级的目标文件时会暂停。阶段末隔离实机统一验收。
- 优先级增量完成语法 12/12、独立审查与自动化 115/115，详见[测试报告](TEST_REPORT.md)。

## 2026-12-05 自治第一阶段 · 共用前置材料合批

- `industrial_planner.lua` 合并不同最终物品选择的同一笔直接前置订单。交付范围、消费据点、生产设备和配方须一致。每条下游计划在当地已有足够的其他投入。前置批次不会消耗这些下游直接投入。
- 合并量先累加同批目标的直接需求，再统一扣一次共用库存和按配方取整。批量受原有库存保底和上限约束。执行仍通过一笔原版订单和一条 v2 账本记录，等待所在据点入箱核验。
- 语法 12/12、独立审查、自动化 111/111 通过。多层依赖、跨范围合批和共享库存归属仍待实现。候选留待阶段末隔离实机。对应回归见[测试报告](TEST_REPORT.md)。

## 2026-12-05 自治第一阶段 · 多目标仲裁

- `industrial_planner.lua` 在既有紧迫度排序上增加等待轮次保护。`industrial_goal.lua` 只为可执行而被跳过的目标增加计数，设备排队、待搬运和暂时缺料期间保留已累计计数。`main.lua` 只在正常权威调度轮次记录选择。重启后重新计数。
- 此增量静态语法 12/12、独立审查与回归 106/106 通过。一次性目标当前以目标据点库存净增判断完成，后续应核对已有余量、手动补货和新产物在进度中的归属。
- 实机集中在当前阶段最后由用户协作。运行前同时核对 `Palworld-Win64-Shipping.exe` 的完整 `-UserDir` 和游戏内隔离世界身份。优先复验保存后的在途账本、滞留告警与设备产出入箱，再验证零原矿到成品。异地仓库暂时不可见与真实拆除目前难以区分，仓储身份变化继续进入人工核验。

## 2026-12-04 自治第一阶段 · 远程执行保护

- 工作树基线 `2b40444`（v0.7.0），保留原有 `.agents/skills/` 和 `.agents/workflows/`。候选源码在共享工作树，发布仍以正式版为准。新增[竞品能力矩阵](COMPETITIVE_MATRIX.md)，其中记录了真实物料搬运、递归排产、只读预览和已加载据点规则等竞品公开能力。
- `industrial_game.lua` 要求远程调拨和派单取得明确房主权限。派单从原版注册表重新取得设备，核对设备、父模型及所属据点，再走原版预检。`main.lua` 在玩家到达目标据点后忽略该路径的远程退避。请求在意图落盘后抛错时原地暂停，并保留账本人工核验标记。账本 v2 保留人工标记，重载后使用通用核验提示。
- 远程执行保护及成品滞留告警的静态 12/12、独立审查、自动化 103/103 通过。隔离实机核验到异地设备受理、双端调拨及成品停留在设备。临时 MOD 和测试配置已归档，已恢复正式 MOD 启用文件及 IntegratedStorage 并核对哈希。启动边界和 18 项路线状态见[测试报告](TEST_REPORT.md)。完整 P0.1–P0.5 尚未验收，远程派单与自动远征默认关闭。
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
