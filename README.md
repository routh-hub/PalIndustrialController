# 帕鲁工业总控 · Pal Industrial Controller

**v1.0.4 · Windows Steam 1.1.0.106683**　[客户端安装与备份](PalIndustrialController/README.md) · [Windows 专服与共享仓储](server/README.md)

**联机测试版**　玩家在本公会据点按 F10，选物品和数量。选择当前据点可向服务器提交单次生产，选择另一座已同步据点可调入一叠物资。调拨后先核对两端，再从右下角解除锁定。服务器维护同公会成员均可使用的普通箱链接。专服包 7 个脚本，与客户端同名，不能混装。无人在线时不自动补货。

适用于 Windows Steam 版和 UE4SS Experimental (Palworld)。安装时请保留 `enabled.txt` 和 `Scripts` 下全部 22 个 Lua 脚本。按 **F10** 打开总控，可以安排生产、查看据点库存与远征状态，也可以在当前据点建造。

## 从 F10 开始

- **生产**　搜索物品，选据点，填成品数量，点「设定并执行」。「单次制造」生产本次新增的数量，「维持库存」按目标库存补缺。总控会避开已有原版生产预留的设备。
- **建造**　先到目标据点，在 F10 搜索栏切到「建筑」，选中已解锁的建筑并核对据点。房主可点「一键自动建造」让总控尝试选址并提交。想自己选址时，点「手动摆放」，需要调入材料时按钮会显示「备料后摆放」。目录可读取原版和部分 MOD 建筑，能搜到不代表一定能放置。
- **设施与远征**　在「目标与设施」中按行切换产物或作物。显示「等待确认」时，等原版更新当前产物。多座远征所分别检查状态和可用任务，派遣仍需满足原版队伍要求。「远征自动」默认关闭。
- **异常与核验**　看右下角「异常提醒」。缺料时可按提示补产。建造结果不明时，先查工地和材料，再解除锁定。解锁不会重发建造请求，请勿连续下单。

**1.1 建造前可能先调入材料。** 原版即使已链接其他据点的储物箱，也未必能跨据点扣料。开启资源互通时，房主点击 F10 的两种建造按钮，都可能先把缺少的材料从其他据点调入当前据点的箱子。取消手动摆放或摆放受阻后，已调入的材料留在目标箱中。请在目标据点操作，总控不远程代放，也不为原版 `B` 菜单自动调拨。

## 验证范围

v1.0.4 已通过 430 项离线测试、13 项升级回滚检查。隔离单机再次确认 20 份水泥、10 块木板调入和远征所完工。联机操作与专服的实测范围见[测试报告](docs/TEST_REPORT.md)。

v1.0.3 隔离单机实测识别 3 个据点、26 个箱子、52 条链接。生成器切换到木材。调入 20 份水泥和 10 块木板后取消手动摆放，随后一次自动建造收到回执并完工。两座远征所中，一队 20 只出发，另一队改派后战力仍不足。右下角同时显示未出发和再建缺 17 份水泥。补产两批各 10 份均入箱，进度 17/17，库存 23。未见 Lua 错误。387 项测试和 13 项迁移检查通过，见[测试报告](docs/TEST_REPORT.md)。

## 文档与历史版本

- [安装、操作与快捷键](PalIndustrialController/README.md) · [历史升级与故障排查](docs/UPGRADE_AND_TROUBLESHOOTING.md)
- [系统架构](docs/ARCHITECTURE.md) · [开发交接](docs/HANDOFF.md) · [变更日志](CHANGELOG.md)
- 外部 MOD 可通过 `_G.PalIndustrialService` 或 `ModRef` JSON-RPC 提交需求、查询库存、预留物资和订阅事件。详见[服务 API](docs/SERVICE_API.md)与[外部 MOD 接入指南](docs/EXTERNAL_MOD_GUIDE.md)。
- [v1.0.1 发布说明](docs/RELEASE_V1.0.1.md)记录该版生产入箱验证与回滚办法。v1.0.0 引入跨 MOD 工业服务、同物跨据点并发及部分交付核验。更早的版本见 [v0.8.0](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.8.0) 和 [v0.7.0](https://github.com/routh-hub/PalIndustrialController/releases/tag/v0.7.0)。

## English

**v1.0.4 · Windows Steam 1.1.0.106683**. Multiplayer beta. Guests can request a single local batch or transfer a stack from a synced guild base. Check both chests before unlocking a transfer. The [Windows server](server/README.md) maintains links for guild-wide ordinary storage. No unattended server orders. Never merge the two packages.

1. Close the game. Back up the saves and the entire mod folder, including all ledger files. Use UE4SS Experimental (Palworld). Install `PalIndustrialController` under `Mods/NativeMods/UE4SS/Mods/` with `enabled.txt` and all 22 Lua scripts in `Scripts/`. To roll back, restore the matching backup of scripts, ledgers and saves together.
2. Press **F10** and choose **中 / EN**. Search for an item, select **One-shot** for an additional quantity or **Maintain** for a stock target, then choose **Set & Run**. The controller skips stations with active native production reservations.
3. Enter the target base, switch the search to **Build** and pick an unlocked building. **Auto Build** looks for a site and submits a request. **Place** opens the game's placement controls. If the host needs to bring in materials, the button reads **Prep & place**. The catalog can include modded buildings. Some may have their own placement rules.

**Both buttons can move materials before placement.** In 1.1, linked chests do not guarantee that the game can consume materials across bases. With sharing enabled, a host's F10 action can transfer the shortfall into chests at the current base. If placement fails or you cancel, the materials stay there. The controller does not place buildings remotely or transfer materials automatically from the vanilla `B` menu.

Check **Alerts** at the bottom right. Verify the site and inventory before clearing a pending build. Clearing it never resubmits the request. For a facility or farm, use **Switch Mode** or **Switch Crop** on its row and wait for confirmation. Each expedition station is checked separately for readiness and eligible missions. Auto-expedition is off by default.

For cross-mod demands, reservations and events, see the [service API](docs/SERVICE_API.md) and [integration guide](docs/EXTERNAL_MOD_GUIDE.md).

## 许可证 · License

[MIT](LICENSE)
