# 帕鲁工业总控 v1.0.4 · Windows 专用服务器

**联机测试版。** 服务器为在线公会维护普通箱的跨据点共享链接。玩家通过各自客户端的 F10 发起单次生产或调入，游戏服务器决定是否接受。无人在线时，MOD 不代玩家下单、补货、建造或派远征。

1. 停服，备份存档和整个 MOD 目录。安装 UE4SS Experimental (Palworld)。手动安装时，把专服压缩包内的 `PalIndustrialController` 放进服务器的 `UE4SS/Mods/`，核对 `enabled.txt` 和 `Scripts/` 下 7 个 Lua 脚本。玩家应安装对应的客户端包。两包同名，切勿混装。
2. 在服务器的 `UE4SS.log` 查找 `Loaded v1.0.4 (dedicated server, shared storage enabled)`。这行只代表共享功能已启动。有公会成员在线后，再看 `[PalIndustrialController/server]` 里的箱子和链接数。链接不保证原版能自动跨据点扣料。
3. 若只需盘点，停服后把服务器 `Scripts/main.lua` 中的 `sharedBaseStorage` 改成 `false` 并重启。缺少切图回调时也会退回 `read-only`。此设置仅控制服务器的共享链接，不改变游戏本身授予玩家的操作权限。

每 5 秒复核在线公会的成员和箱子。只共享全员可用的普通箱，排除私人箱、上锁箱、公会箱、限制职务或权限不明的箱子。失权、全员下线及切图时只清理本 MOD 添加的链接。每 30 秒轮询一个在线公会，库存摘要以一名在线成员可见的普通箱为准。权限未确认时请检查实际箱子，不要根据总数重复发单。

## Windows dedicated server · Multiplayer beta

Back up the world and mod folder. Install the seven-script server package under the server’s UE4SS Mods folder. Each player uses the separate client build. Never combine the two folders.

The server maintains shared links for ordinary chests open to the entire guild while members are online. Private, locked, guild and role-restricted chests are excluded. Check the startup line above and the per-guild link count. Set `sharedBaseStorage` to `false` and restart for inventory reports only. Missing map hooks also disable sharing.

Players use F10 for a single local production order or a transfer from a synced base. The game validates each request. Verify both inventories before unlocking any transfer. Unlocking never resends it. No unattended orders, automatic construction or expeditions on dedicated servers.
