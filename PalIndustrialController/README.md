# 帕鲁工业总控 v1.0.4 · 客户端

Windows Steam 1.1.0.106683 + UE4SS Experimental。单人和房主可使用自动调度。联机访客可发起单次请求，详见下方联机说明。

1. 关闭游戏，备份 `%LOCALAPPDATA%\Pal\Saved\SaveGames` 和整个 MOD 目录，保留全部 TSV 账本。
2. 将 `PalIndustrialController` 放入 `Mods/NativeMods/UE4SS/Mods/`。保留 `enabled.txt`，整套安装 `Scripts` 下 22 个客户端 Lua 脚本。专服包同名，严禁混装。
3. 在 `UE4SS.log` 核对 `Loaded v1.0.4`，进世界按 F10。

## 联机访客 · 测试版

进入本公会的目标据点，按 F10 搜索物品，填入数量。先核对选中的据点，再点击按钮。

- **单次生产**　选当前据点或全部据点，点「提交到服务器」。只在当前据点找已解锁配方的空闲工位。按完整批次取整，并受原版可生产上限约束。右下角确认的是工位接单，成品仍要等生产完成。
- **跨据点调入**　选另一座已同步的同公会据点作为来源，点「调入当前据点」。每次最多搬一叠，来源不足时可能少于填写数量。原版服务器有最终决定权。未同步的箱子不能远程读取或调拨。
- **核验**　同一玩家和公会一次只提交一笔。调拨后即使两端数量吻合，仍需核对是否为你这笔。检查来源箱和目标箱，或检查生产工位，再在右下角点「我已核对 · 解除锁定」和「确认解锁，不重发」。断线、重启或等待超时都不会自动重发。请保留 `online-*.tsv` 账本。
- **建造**　可进入原版手动摆放。自动备料、持续补货、自动建造和远征调度仍限单人或房主。

## 单人和房主的 F10 生产与建造

按 **F10** 打开或关闭面板。顶栏「中 / EN」切换语言。搜索框旁的按钮可在「全部」「物品」「建筑」之间切换。

**生产**　选择物品和据点，填写成品件数，点「设定并执行」。「单次制造」按本次新增数量生产，「维持库存」按目标库存补缺。总控会避开已有原版生产预留或仍在工作的设备。暂停总控后，游戏已接收的队列仍可能继续生产。

**建造前先到目标据点。** 1.1 原版链接其他据点的储物箱后，仍可能只从本地扣料。资源互通（`sharedBaseStorage`）默认开启。房主点击下列任一建造按钮时，总控会先核对库存，必要时把缺少的材料从其他据点有权限的箱子调入当前据点。**即使取消手动摆放或摆放受阻，已调入的材料也会留在目标箱中。**

1. 把 F10 搜索范围切到「建筑」，选中已解锁的建筑，核对据点和材料。目录可读取原版和部分 MOD 建筑，仍需满足各自的解锁与放置条件。
2. 房主可点「一键自动建造」让总控尝试选址并提交。想自己选址时，点「手动摆放」进入原版界面确认位置。若按钮显示「备料后摆放」，点击后会先尝试调入材料。原版 `B` 菜单不会触发总控自动调拨，总控也不远程代放。
3. 看右下角「异常提醒」。若显示「缺料 · 一键补产」，可为能生产的缺料添加生产目标，材料到齐后再决定是否建造。若已确认第一座工地，「再建一座」的缺料提示只针对下一座。

## 如何处理等待和异常

- **建造待确认**　先看目标位置是否已有工地或建筑，再核对背包、来源箱和目标箱。点「核验待确认建造」，确认无误后再点「已核验 · 解除锁定」。解除锁定不会重新下单。结果不明时保留记录，避免重复建造。
- **订单或调拨待核验**　暂停运行，从右下角进入核验，按据点和物品逐条核对设备队列、出料槽及两端库存。只解除已查清的记录。若提示关联外部需求缺失，应恢复同一时点的订单与需求账本，避免新建同名需求重复记账。
- **设施和农田**　房主在「目标与设施」里找到对应行，核对据点与设施编号，点「切换产物」或「切换作物」。显示「等待确认」时不要连点。以原版设施显示的当前产物为准。
- **多座远征所**　总控按每座远征所的状态和可用任务分别判断能否派遣，仍需通过原版队伍校验。「远征自动」默认关闭。开启并继续运行后，总控会尝试将已完成的奖励送入该远征所所在据点的仓库。

## 快捷键

| 按键 | 操作 |
| --- | --- |
| `F10` | 开关总控面板 |
| `Esc` | 逐层关闭弹窗，退出输入焦点，再关闭面板 |
| `Ctrl+F` / `Ctrl+G` | 聚焦搜索框或数量框 |
| `F4` | 提交当前输入框。没有输入焦点时启动或暂停自动运行 |
| `Ctrl+Shift+R` | 仅在有一条可明确识别的普通待核验记录时确认接管。建造核验请使用右下角按钮 |

## 回滚或停用

如果补产时提示写盘失败，先暂停运行并检查磁盘空间与目录权限。主目标文件可能已写入，但兼容文件未能保存。重启后先在 F10 核对目标和工位，再决定是否重试，避免重复下单。

先暂停自动运行，关游戏。新版可读取旧订单，带交付记录的订单可能写入 Journal v4。回退时请将同一时点的脚本、全部账本和对应存档一起恢复。只恢复账本无法撤销游戏内已经发生的搬运或建造。仅停用时可将整个 MOD 目录移出 UE4SS 的 `Mods` 文件夹，游戏已接收的队列仍会保留。

## English

Back up saves and the full mod folder. Install all 22 client scripts at the path above. Never merge the server package. Press F10 and select **中 / EN**. Multiplayer beta. At a guild base, pick an item and quantity. Choose your current base or all bases for **Submit to server**. Choose another synced guild base for **Transfer to current base**. Orders use whole batches and transfers use at most one stack. The server decides what is accepted. Verify both chests before unlocking a transfer in Alerts. Pending requests survive restarts and are never resent automatically. Keep the online ledgers. Guests can also use native manual placement. Host placement may transfer materials before confirmation. They stay at the destination if placement fails or is canceled. After a disk write failure, check the goal list and station queues on restart before retrying.
