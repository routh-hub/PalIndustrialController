# PalIndustrialController v1.0.0 升级、兼容性与故障排查（UPGRADE_AND_TROUBLESHOOTING）

本文档说明如何从 **v0.8.0（基线 `35fb491`）** 无缝升级至 **v1.0.0**、各 TSV 持久化文件版本与兼容策略、已知原版《幻兽帕鲁》引擎边界、切图重入保护机制，以及 fail-closed 人工核验恢复流程。

---

## 1. v0.8.0 → v1.0.0 无缝升级与回滚

### 1.1 升级步骤

1. **关闭游戏并备份**：备份游戏存档 `%LOCALAPPDATA%\Pal\Saved\SaveGames` 以及当前 MOD 文件夹 `Mods/NativeMods/UE4SS/Mods/PalIndustrialController/`（包含全部 `*.tsv`）。
2. **更新脚本目录**：将新版 `PalIndustrialController/Scripts/`（共 **18 个 `.lua` 模块**）覆盖至 MOD 的 `Scripts/` 目录，确保保留 `enabled.txt`。
3. **保留全部既有 TSV 数据**：无需删除或手工迁移原有的 `goals-*.tsv`、`orders-*.tsv`、`config-*.tsv`（也无需删除历史 `targets-*.tsv`）。
4. **验证加载**：进入游戏世界后查看 `UE4SS.log`，确认出现：
   - `[PalIndustrialController] Input/timer driver: GameThread TickWorldHUDs hook (single-threaded)`
   - `[PalIndustrialController] Loaded v1.0.0`

### 1.2 回滚至 v0.8.0

1. 在控制台完成或清理所有待核验订单，暂停自动补货并退出游戏。
2. 还原升级前备份的 `PalIndustrialController` 11 脚本目录及备份的 `orders-*.tsv`（注意：v1.0.0 会将订单账本升级写入为 `PalIndustrialJournal\t3` 15 列格式，v0.8.0 的 `industrial_journal.lua` 仅读取 v1/v2）。
3. 删除或移出 v1.0.0 新增的 `demands-*.tsv` 与 `reservations-*.tsv`（v0.8.0 不读取这两个文件，不会产生冲突）。

---

## 2. TSV 持久化文件与兼容性矩阵

所有 TSV 文件均采用 **原子写盘**（先写入 `.tmp`，成功后再通过 `.previous` 备份替换主文件），任一步骤出现半截 `.tmp`/`.previous` 且主文件丢失时严格 **fail-closed 报错拒绝猜测续跑**。

| 文件名模式 | 文件头标识 | 列数 | v0.8.0 -> v1.0.0 兼容性 | 说明 |
| --- | --- | --- | --- | --- |
| `goals-<profile>.tsv` | `PalIndustrialGoals\t1` | 5 / 7 / 8 (+可选 `p1`/`p-1`) | **100% 双向兼容** | 玩家目标格式保持 v1 不变；5 列为持续维持，8 列含增量批次与 `completed` 标记 |
| `orders-<profile>.tsv` | `PalIndustrialJournal\t3` | 15 列 | **无缝升级读取 v1 / v2** | 读取时自动识别 `v1`（10 列）、`v2`（11 列）与 `v3`（15 列）；为旧记录合成 `legacyP_` / `legacyT_` `orderId` 并默认 `delivered=0, startedAt=0, demandIds={}`；下次写盘统一升级为 `v3` |
| `config-<profile>.tsv` | `PalIndustrialConfig\t1` | Key-Value TSV | **100% 兼容** | 保留 `remoteDispatch`、`palAutoDispatch`、`experimentalAutoExpedition`、`role.<campId>`、`disable.<stationId>` 等全部既有键值 |
| `demands-<profile>.tsv` | `PalIndustrialDemands\t1` | 15 列 | **v1.0.0 新增** | 仅持久化外部 MOD 提交的需求（`sourceMod ~= "player"`）；玩家需求由 `goals-*.tsv` 单一事实源镜像生成，不重复落盘 |
| `reservations-<profile>.tsv` | `PalIndustrialReservations\t1` | 14 列 | **v1.0.0 新增** | 持久化跨 MOD 库存战略预留及其优先级、TTL 与幂等键 |

---

## 3. 已知原版《幻兽帕鲁》引擎限制

1. **未加载远程据点（`streamed_out` / `CanStartProduction() == 2`）**
   - 当玩家远离某个非当前据点且引擎将其静态模型与容器流式卸载后，原版 `UPalUIConvertItemModel::CanStartProduction()` 会返回 `2`（模型未加载），同时该据点在快照中可能表现为 `chestCount == 0 && stationCount == 0`。
   - **v1.0.0 行为**：`runtime.classifyBaseAvailability` 结合 `baseCache` 将其标记为 `unloaded_or_inaccessible (streamed_out)`；`RequestTransfer` 拒绝向该据点发起调拨并返回 `unloaded_base`，规划器等待玩家传送或靠近加载后自动恢复。
2. **远程生产原版材料作用域限制**
   - 原版 `CalcMaxProductableNum()` 读取本地玩家 `UPalInsideBaseCampCheckComponent::NowInsideBaseCampID`。
   - 总控在 GameThread 同步调用远程 `startOrder` 期间会临时将 `NowInsideBaseCampID` 切换至目标工位所属据点并在所有返回/异常路径无条件恢复（含野外 `{0,0,0,0}` 态）。
3. **远征所奖励领取**
   - 公开版支持可选开启自动远征派遣（`experimentalAutoExpedition`，默认关闭），但**奖励仍需玩家在原版远征所手动领取**，以确保原版仓库容器与账本守恒安全。
4. **UE4SS `ModRef` 跨 MOD 变量限制**
   - UE4SS C++ 桥接层禁止在 `ModRef:SetSharedVariable` 中传入 Lua `table`、`function`、`thread` 或 `userdata`。外部 MOD 必须遵循 `json-modref-v1` 字符串/标量规范。

---

## 4. 世界切图与重入保护（LoadMapPreHook）

在旧版本早期实测中，同一游戏进程内返回标题菜单再重新进入世界属于高风险场景。v1.0.0 在 `main.lua` 与 `industrial_runtime.lua` 中强化了完整的重入清理闭环：

1. **瞬时清理（`RegisterLoadMapPreHook`）**：
   - 递增 `rt.sessionGen` 使所有旧定时器失效并调用 `rt.timers:clear()`；
   - 重置 `rt.hookDisabled = false`、`rt.hookErrorCount = 0`、`input.resetForWorldTransition(os.clock(), 1.5)`（清理 `FName`/`StaticFindObject` 缓存并开启 `1.5s` 过渡宽限窗）；
   - 强制关闭面板与预览扫描，清空 `panel` 与 `game` 缓存；
   - 立即发送 `system.world_unloading`，调用 `service.resetSession(svc, newToken, modRef)` 将 `PIC_STATE` 置为 `"transitioning"`、清理内存中旧存档的 `demandStore` / `reservationStore`、清退滞留 RPC 并回写 `world_transition`。
2. **新世界启动门控**：
   - 进入新世界后，须在 `1.5s` 宽限期结束后通过 `TickWorldHUDs` 成功解析新 `world-guild` 档案并加载全部 TSV，才会将 `PIC_STATE` 转为 `"ready"` 并广播 `system.session_ready`。
3. **旧会话令牌拒绝**：任何携带旧 `sessionToken` 发来的延迟 RPC 都会被 `session_mismatch` 安全拦截。

---

## 5. Fail-Closed 人工核验与故障恢复

当系统检测到无法自动证明守恒一致的异常情况时，总控会立刻将相关账本记录锁存为 `manual = true` 并暂停自动推进，**绝不猜测库存或强行撤销玩家订单**。

### 常见人工核验原因码（`reasonCode`）

| `reasonCode` | 中文提示 | 常见诱因与排查步骤 |
| --- | --- | --- |
| `external_conflict` | 外部占用避让 | 玩家或其他工业 MOD 修改了在产工位的配方或队列数量；核对工位实际产出与箱内存量后在核验弹窗点击「已核对 · 解锁并继续运行」 |
| `collect_unconfirmed` | 设备成品入箱数量异常 | `collectStationOutput` 搬运成品前后箱存差额未按预期变化；检查设备产出槽与据点箱子是否已满或存在过滤箱限制 |
| `transfer_unconfirmed` | 跨据点调拨未即时确认 | 调拨请求已发出但未在同帧确认双端库存差额；核对来源箱与目标箱实际数量 |
| `chest_changed` | 生产期间据点箱子发生变动 | 订单未完工前据点存储拓扑/箱子数量（`storageKey`）发生变化；确认是否有玩家或 MOD 拆建箱子 |
| `order_timeout` | 订单超 90 秒未确认 | `missingSince` 连续 90 秒在设备队列与产出槽中均未看到预期物品；检查设备是否被取消或已自行完工入箱 |
| `station_missing` | 生产设备已拆除或失联 | 目标工位在订单完成前从快照消失；核对拆除前是否已掉入箱子 |
| `request_unconfirmed` | 生产请求结果待核验 | 写入意图后调用原版接口期间抛错 |
| `prev_session` | 上次会话遗留的未确认记录 | 跨进程重启后发现未结案的待核验订单或调拨单 |

### 恢复操作

1. 按 `F10` 打开控制台，点击顶部红色横幅或右侧卡片 2 中标记红/琥珀的告警条目，打开 **「待核验订单与调拨 · 一键接管」** 弹窗。
2. 对照弹窗展示的据点名、设备队列实时数量与库存差额，在游戏内箱子中确认物品实际去向。
3. 若确认无误：
   - 点击 **「✓ 已核对 · 解锁并继续运行」**：原子保存清理后的账本（保存失败自动回滚）并恢复自主运行。
   - 或点击 **「仅解锁（保持暂停）」**：仅清除核验锁，保持暂停态以便继续手动调整目标。
4. 若遇到 `账本文件损坏` / `需求配置文件损坏` 等磁盘错误：检查对应 `.tsv` 与 `.tsv.tmp` / `.tsv.previous` 是否因游戏强退残留，核对内容后保留有效主文件并移除残缺 `.tmp` 后重启游戏。
