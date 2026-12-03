# MiBypassCharge v1.8.3 发行说明

这是 [ChangXYZ-CPU/MiBypassCharge](https://github.com/ChangXYZ-CPU/MiBypassCharge) v1.8.0
的个人 fork，只在自己一台 Redmi K70 上验证，**不是上游官方发布**。
上游改动史见 `变更说明.md`（历史档，里面的路径仍是旧的 `bypass_guard`）。

## 本版改动（相对 v1.8.2）

两件事：**拔电自动撤通知**、**清理死代码**。没有新增功能开关。
唯一的行为修正是撤通知的判据（见下面 1.1），它只决定「什么时候撤通知」，不碰任何充电决策。

### 1. 拔电自动撤掉本模块的通知

以前拔掉充电器后，通知栏里那条「正在充电」/「已充满」会一直挂着，得手动划掉。
现在守护每轮检测到**插着电 → 没插电**这个下降沿就调 `hide_ui()` 把通知撤干净，
并记一行 `拔电 → 撤掉本模块通知`。

三个实现要点：

- **挂在主循环，不挂 `do_off()`**。`do_off()` 只在「旁路中拔电」时被调用，普通充电
  （`BP=0`）拔电根本不走那里，挂那儿会漏掉一大半场景
- **不受 `MANUAL_TICK` 影响**。手动切过一次再拔电，残留的「正在充电」照样要清
- **开机首轮不撤**（沿变量为空时跳过），避免白跑一次 provider 冷启动

撤通知复用现成的 `hide_ui()`（`content call --method cancel`），App 进程不在也能
冷启动撤干净，不需要新写 Java、不需要前台服务。

#### 1.1 判据改用 `plug_online()`（修「会消失但很慢」）

第一版把下降沿挂在 `ONCH`（`on_charger()` 的结果）上，真机上是「通知会消失，但慢」，
用户 2026-12-02 报的现象是亮屏二十多秒才走。根因是判据选错：`on_charger()` 末尾有一层
`STATUS` 兜底（`Charging*` / `Full*` / `Not charging` 都算插电），而拔电后电池状态字往往
还要挂几十秒才翻成 `Discharging`。这几十秒里 `on_charger()` 仍返回「插着电」→ 下降沿不成立
→ 该轮不撤；而插拔边沿已被 `bg-watch.sh` 消费掉、不会二次唤醒，只能干等一个巡检周期
（`ONCH=1` 时 `next_interval()` 给的是 30 秒）。现场日志吻合：慢路径 13:53:18 → 13:53:46
差 28 秒，同一份日志里的快路径只差 2 秒。

修法是新增 `plug_online()`，只看**供电口**、不看电池状态字：`usb/online` 为 1，或
`usb/voltage_now` 大于 4 V（旁路中 `usb/online` 偶尔短暂为 0 而 VBUS 还在），或
`ac` / `wireless` / `dc` 任一 `online` 为 1。拔电撤通知改用它，`LAST_PLUG` 与 `LAST_ONCH`
分开记。一个供电口都读不到时（换机型 sysfs 布局不同）退回 `on_charger()` 的结论，
避免恒判「未插电」导致通知永远撤不掉。

**`on_charger()` 一个字没改**，充电决策（停充、恢复、旁路）仍全走它——那层兜底是防
抖动静电导致 `do_off()` → `smart_clear()` 连锁松停充位的，不能动。`plug_online()`
只服务于「要不要撤通知」这一件事。

### 2. 清理死代码

两轮只读审计找出 7 处死代码 + 2 处冗余，全部删除，**不改任何功能行为**：

| 文件 | 删掉的东西 |
|---|---|
| `bin/bg-lib.sh` | `notify_thaw()`（无人调用）、`_mig` 恒假分支、`POLL` 默认值/读写；`push_ui()` 里与 `notify()` 重复的 `NOTIFY` 判断 |
| `bin/bg-daemon.sh` | `wait_charging()`（无人调用）、`LAST_EN`、`LAST_IDLE`、`LAST_BP`（只写不读） |
| `bin/bg-ctl.sh` | `set` 白名单里的 `POLL`；`on\|pause` 里只喂日志的 `lvl` 钳位 |

判定方式是对每个嫌疑符号统计「定义 / 读 / 写」三类出现次数，全为写或零引用才判死，
不靠单次 grep 漏配下结论。删后 `bg-lib.sh` 582 → 559 行、`bg-daemon.sh` 525 → 516 行、
`bg-ctl.sh` 468 → 466 行。（随后 1.1 的 `plug_online()` 又给 `bg-lib.sh` 加了 39 行、
`bg-daemon.sh` 加了 14 行，最终 598 / 530 / 466 行。）

**唯一对外可见的接口变化**：`bg-ctl.sh set POLL` 从「静默成功但无作用」变成返回
`ERR|unknown key`。WebUI 与磁贴都不发这个键，实际使用不受影响；老配置里残留的
`POLL=` 行也没人读了，留着无害。

## v1.8.2 的改动

六件事：**删掉「用到多少才充」**、**通知改由 App 发**、**重排通知文案**、
**修三处边界 bug**、**熄屏后守护不再停摆**、**插电和改设置都立刻生效**。

### 1. 删掉「用到多少才充」（`THRESHOLD_OFF`）

旁路供电时电池由适配器直供，电量根本不掉——真机连续采样 12 次 × 15 秒，
电量恒定在 73%，`current_now` 在 0 附近摆动。既然永远跌不到「恢复点」，
那条滞回下限就是死代码，留着只会让界面多一个改了也没用的旋钮。

现在阈值裁决是纯单阈值：**电量 ≥ 停充点就停充转旁路，掉到停充点以下才恢复充电**。

删掉的位置：`bg-lib.sh` 的默认配置与 `load_conf`/`save_conf`、`bg-daemon.sh` 的
`LAST_DI` 与滞回分支、`bg-ctl.sh` 的 `set THRESHOLD_OFF` 白名单、WebUI 的整块
「用到多少才充」卡片与 `applyLow()`。

老配置里的 `THRESHOLD_OFF=` 行不会被主动清除（`load_conf` 只读不写多余键），
但它已经没有任何代码读它，留着无害。

### 2. 通知改由 App 发（带 App 图标）

以前所有提醒都是 root 跑 `cmd notification post`，通知挂在 `com.android.shell` 名下：
图标是系统的灰图，点开也进不了 App。现在优先让磁贴 App 自己发，发不出去才回落 shell。

| 通道 | 触发方式 | 实测结果 |
|---|---|---|
| **ContentProvider**（实际用的这条） | `content call --uri content://…tile.notify --method notify --arg "文案"` | 稳定。provider 调用必须同步返回，AMS 只能真把进程拉起来跑完 `call()`，不受「后台不许启动」限制；`am force-stop` 之后也能一次成功 |
| 广播 | `am broadcast -n …/.NotifyReceiver` | 废掉。AMS 记 `DELIVERED`、进程也冷启动了，但 `onReceive` 不执行，`dumpsys notification` 里查不到任何记录 |
| Service | `am start-service -n …/.NotifyService` | 废掉。App 不在前台必拒：`Error: app is in background uid … procs:0` |

两个仍在的兜底细节：HyperOS 的 freezer 会把 App 冻住，发之前先解冻（`cgroup.freeze` 写 0，
没有冻结位的机器走 `am unfreeze`）；provider 返回里没有 `ok=true` 就回落 shell 通道——
根因是「通知发不出去」比「图标丑一点」严重得多。

连带的三处配套改动：

- **新增三个类**（`NotifyProvider` / `NotifyReceiver` / `NotifyService`）和
  `POST_NOTIFICATIONS` 权限声明。这三个类必须一起装，缺一个通知链路就断
- **安装时授权**（`bg-tile-install.sh`）：Android 13+ 的通知权限是运行时权限。
  `pm install` 完不要马上 `pm grant`——HyperOS 上这时授权会静默不生效，要 `dumpsys`
  校验、最多重试 5 轮；另外 `pm install -g` 之后 UID 级 `POST_NOTIFICATION` appops
  仍是 `ignore`，得撤一次再授一次才同步成 `allow`
- **撤通知也走 provider**（`content call --method cancel`），进程不在也能冷启动撤干净

老机型 / 没装 App 时行为与旧版完全一致（`tile_installed` 按包目录判断，退回 shell 通道）。

### 3. 重排通知文案

原则：**只在"状态自己变了"时提醒，用户自己动手时不打扰**。

| 场景 | 文案 |
|---|---|
| 什么都没开，插上电开始充电 | `正在充电` |
| 什么都没开，充满 | `已充满` |
| 手动旁路（立即旁充），旁路生效 | `正在旁路充电` |
| 按阈值自动，插上电开始充电 | `正在充电` |
| 按阈值自动，到设定值自动转旁路 | `已到阈值 80%，转旁路充电` |
| 按阈值自动，充满 | `已充满` |
| 任何手动切换（点按钮 / 磁贴） | 不发 |
| 未插电点阈值充电 | 不发 |
| 拔充电器 | 不发 |
| 守护启动 | 不发 |

删掉的旧文案：`旁路供电守护已启动`、`已开启旁路电量 80%`、`阈值充电`、`已恢复充电`。
`已恢复充电` 是「跌到恢复点」的产物，随滞回逻辑一起去掉了。

去重规则不变：跳变才发、开机首轮静默、共用同一个通知 tag（新的盖掉旧的）。
通知默认仍关着（`NOTIFY=0`），要开：

```sh
su -c 'sh /data/adb/modules/MiBypassCharge/bin/bg-ctl.sh set NOTIFY 1'
```

（走 shell 兜底通道时还有两个坑要绕：root 直接 `cmd notification post` 会被 HyperOS
静默丢弃，得降权到 `su 2000`；而这条通知撤不干净——本机 `cmd notification` 没有
`cancel` 子命令，`hide_ui()` 只能用 `snooze` 顶替，但 `snooze` 屏蔽的是这个 key 的
**未来**通知，所以每次 post 前都要先 `unsnooze`，否则拔一次电就会静默一整天。）

### 4. 修三处边界 bug（真机验证过）

1. **阈值相等不停充**：阈值裁决原来用 `-gt`（严格大于），电量恰好等于停充点
   （比如充到 80.0% 正好停在 80）会一直充过头。三处裁决（`bg-daemon.sh` 两处、
   `bg-ctl.sh` 一处）统一改成 `-ge`：**电量 ≥ 停充点就停**，与文案「到设定值就停」一致。
2. **恰好等于阈值时轮询太慢**：巡检间隔是 30 秒，电量在 79% → 80% 跳变的那一轮
   如果落在快慢轮询的分界上，最多多等一个完整巡检周期才停充。现在快轮询分支
   直接看「电量 == 停充点」：到了停充点就用快轮询（2 秒），到位立刻裁决停充。
3. **已旁路时插电报错文案**：已经旁路供电时拔掉再插上，通知分支先判 `MODE=auto`
   再发文案，会把「正在旁路充电」误报成「已到阈值 X%」。现在先判 `PLUG_NEW`
   （插电事件）和当前 `BP` 状态：已经旁路就发「正在旁路充电」，再进入 `MODE=auto`。

### 5. 熄屏后守护不再停摆

熄屏一段时间后内核进 suspend，root shell 里的 `sleep` 跟着停表，守护就「不走了」：
到阈值不停充、也不发提醒（就是「熄屏时充到设定值既不通知也不自动停」）。

这台机的内核 abstract wakelock 可用（`/sys/power/wake_lock` 可写，写名字即持锁），
所以**插电期间持一把 `mibypass_daemon` 锁**让 CPU 不进 suspend，拔电立刻释放，
不影响平时待机。持锁条件是「插着电 + 功能开着」，其余时候一把锁都不留。

锁必须在五处显式释放，否则整机再也进不了 suspend（比通知失效严重得多）：
`bg-daemon.sh` 退出、`bg-ctl.sh` 关功能、`uninstall.sh` 卸载、`service.sh` 开机清理
（上次关机没走 `on_exit` 时锁会残留在内核里），以及 `bg-supervise.sh` 每次拉起守护前
也无条件放一次——守护可能是被 `kill -9` 干掉的，`on_exit` 没机会跑。

### 6. 插电、改设置都立刻生效

**插拔检测改成轮询**。以前靠 `logcat -b events -s battery_status`，号称 0 延迟；
实测这台机的 events buffer 是空的：`logcat -b events -t 3000`
只有开机那 66 行 auditd、时间戳停在几个月前，盯着看 6 秒零新增。也就是说这个监听器
从装上那天起就没工作过，`.plugged` 文件至今不存在——而它不工作还不报错，守护就一直
睡到自然醒，未插电时 `next_interval` 是 60 秒，于是「插上电 → 旁路 → 通知」最坏等 76 秒。

两条事件源都实测排除了（`uevent` 不是阻塞读；sysfs 不支持 inotify；本机没有 netlink 工具），
所以退化成轮询：每 2 秒读 `usb`/`ac`/`wireless`/`dc` 四个口的 `online` 拼成签名，
变了就唤醒守护。4 个小文件用 shell 内建 `read` 读、不 fork，开销比常驻 logcat 还低。
插拔延迟从「最坏 60 s」变成「最坏 2 s」，且不依赖任何系统日志行为。

**叫醒机制重做**。以前唤醒靠 `kill -USR1`，但 mksh 在 `wait` 子进程时用 `sigsuspend`，
信号会被屏蔽，实测守护根本收不到。现在守护把「自己的 pid + 当前 `sleep` 的 pid」写进
`.sleep_pid`（`nap()` 每次 sleep 前后更新），`bg-watch.sh` 和 `bg-ctl.sh` 直接杀掉那个
`sleep`，`wait` 立刻返回。另加一个 `.wake` 标志兜底：万一没杀到（守护恰好在跑一轮、
没有子进程），这一轮收尾时看到标志就跳过 `nap` 立刻再跑一轮——这是「有时候插了电
没反应」的主因。

不能改用 `pgrep -P` 或 `/proc/<pid>/task/<pid>/children`：本机 toybox 的 `pgrep -P`
列不出子进程（`ps` 里明明有 `26556 11210 sleep 3`，`pgrep -P 11210` 返回空），
而这台内核（5.15.194）没开 `CONFIG_PROC_CHILDREN`，`children` 文件直接不存在。
所以只能由守护自己把 pid 写出来；`bg-watch.sh` 里仍留 `pgrep` 兜底，换台机型能列出来时
不至于没路走。

**`set MODE` / `set THRESHOLD_ON` 也走同一套叫醒**。以前只有 `flip` 会叫醒守护，
`reconcile` 只发了个会被屏蔽的 `USR1`，于是 WebUI 改完设置、守护没醒，
下一轮 `save_conf` 用内存里的旧值把刚写进 `config.conf` 的新值整个覆盖回去——
用户看到的就是「设置了没生效」。现在 `bg-ctl.sh` 的 `wake_daemon()` 统一走 `.sleep_pid`。

**`flip` 改成只落意图**。以前磁贴点一下当场同步执行 `bypass_on_now` / `bypass_off_now`：
开是毫秒级，但关必须先写 `0x2`、等 `CLEAR_GAP`（默认 3 秒）再写 `0`，抢不到 `flock`
时两次写各还要重试 6×0.2 秒，最坏约 5.4 秒。现在 `flip` 只写意图、立刻返回，
物理停充/恢复交给守护下一轮（3~5 秒内完成）。磁贴因此不再有「关了却报 su 超时」，
但状态颜色要晚一点才对，所以 `BypassTile` 除原来的 1.5 秒校正外又补了一次 4.5 秒的。

## 相对 v1.8.1 的差异

v1.8.1 是一轮审计修复（阈值持久化、`flip` 带方向、`WATCH` 常开、`smart_clear`
加重试、WebUI 阈值输入防刷新覆盖），**充电裁决仍是滞回双阈值，通知只有四种旧文案、
全部挂在 `com.android.shell` 名下，插拔监听实际上从来没工作过**。
v1.8.2 在它之上加了：

| 改动 | v1.8.1 | v1.8.2 |
|---|---|---|
| 阈值裁决 | 滞回双阈值（`THRESHOLD_ON` / `THRESHOLD_OFF`） | 纯单阈值：`≥` 停充点就停，掉下去才恢复 |
| 「用到多少才充」旋钮 | 有（改了也没用） | 删掉 |
| 通知来源 | 只有 root `cmd notification post`，挂在 `com.android.shell`，图标是系统灰图 | 优先走 App 的 `ContentProvider`（带 App 图标，点开进 App），发不出去才回落 shell |
| 通知权限 / 安装 | 无需运行时权限 | 新增 `POST_NOTIFICATIONS`，安装脚本 `pm grant` + `dumpsys` 校验 + appops `ignore→allow` 修正 |
| 三个通知类 | 无 | 新增 `NotifyProvider`（实际生效）/ `NotifyReceiver` / `NotifyService`（后两条实测废掉，留作入口） |
| 通知文案 | 四种旧文案（`旁路供电守护已启动` / `已开启旁路电量 80%` / `阈值充电` / `已恢复充电`） | 按上表重排，手动操作不打扰 |
| 手动切换时 | 发通知 | 一律不发（`MANUAL_TICK` 抑制） |
| 阈值相等 | `-gt`，恰好等于停充点会充过头 | `-ge`，到位就停 |
| 恰好到停充点时的轮询 | 最多多等一个巡检周期（30 s） | 快轮询（2 s）立刻裁决 |
| 已旁路时插电的通知 | 误报「已到阈值 X%」 | 发「正在旁路充电」 |
| 熄屏后 | 内核 suspend，`sleep` 停表，守护不走了（到阈值不停充也不通知） | 插电期间持 `mibypass_daemon` wakelock，拔电释放；五处显式兜底解锁 |
| 插拔检测 | `logcat -b events -s battery_status`，本机 events buffer 是空的，从装上起就没工作过 | 每 2 秒轮询 `usb`/`ac`/`wireless`/`dc` 的 `online` 签名，插拔延迟 60 s → 2 s |
| 叫醒守护 | `kill -USR1`，mksh 在 `wait` 时屏蔽信号，收不到 | 守护自报 `.sleep_pid`，直接杀 `sleep`；`.wake` 标志兜底 |
| `set MODE` / `set THRESHOLD_ON` | 叫不醒守护 → 下一轮 `save_conf` 把新值覆盖回旧值（「设置了没生效」） | 统一走 `wake_daemon()`，改完立刻生效 |
| `flip` | 同步执行物理停充/恢复，关一路 ≥3 s（最坏 5.4 s），磁贴易报 su 超时 | 只落意图立刻返回，物理操作交给守护；磁贴补一次 4.5 s 状态校正 |
| 磁贴解冻的 cgroup 路径 | `/sys/fs/cgroup/uid_*/…` | `/sys/fs/cgroup/apps/uid_*/…`（这台内核的实际布局，旧路径从来没命中过） |

从 v1.8.1 升上来配置不用动：`THRESHOLD_ON` 还是「充到多少停」，
多出来的 `THRESHOLD_OFF=` 行没人读了，留着无害。App 需要一起升级到本版
（旧版 App 没有 `NotifyProvider`，会一直走 shell 兜底通道，功能不受影响）。

## 与上游 v1.8.0 的差别

### 磁贴 App

- **附带控制中心磁贴**（`tile/`，约 45 KB）：`MainActivity` 是 WebUI 的宿主
  （桌面图标、磁贴长按都进它），`TileService` 是磁贴。刷入时 `customize.sh` 自动装，
  被系统拦下就留到 `/sdcard/Download/`，开机后 `service.sh` 再试一次
- **防冻结**：HyperOS 的 freezer 会把没绑前台的磁贴冻成 `do_freezer_trap`，
  表现为「点了没反应」。root 侧 `bg-tile-keep.sh` 每 20 秒把 `oom_score_adj` 钉到
  `-900` 并解冻已冻进程；守护每 5 轮检查是否被杀，被杀就补起
- **读状态不再起 su**：守护把状态副本写进 App 私有目录（`/data/adb` 是 0700，
  App 读不到），磁贴读文件 0 ms 出状态

### 充电与守护

- **`force_off` 恢复为正式状态**：上游 v1.7.2 那条 `force_off → auto` 的迁移删掉了，
  否则磁贴「关」之后 auto 到阈值又会继续停充，用户看到的就是「关不掉」；
  现在充满后由守护交回 `auto`
- **`flip` 明确带方向**：`flip on` / `flip off` / `flip cancel`，无参数的旧形式保留给
  已安装的旧磁贴（按 `MODE` 翻转）。WebUI 和磁贴都不再让后台猜意图
- **写节点加重试**：`smart_clear` 两次写都加了重试，`flock` 抢不到锁不再静默
- **插拔监听固定常开**：界面上的开关取消，`WATCH` 恒为 1。关掉反而让
  「按阈值自动 + 刚插上」最多等一个巡检周期才停充。检测方式本版从 logcat 改成了
  2 秒轮询（见上文），不再依赖系统日志行为

### WebUI

- **阈值输入不再被刷新覆盖**：3 秒状态刷新会跳过有焦点的输入框
  （以前手动输「充到多少停」，一松手就被改回旧值）
- **版本号唯一来源 `module/module.prop`**：WebUI 底部、安装横幅、日志都从它读，
  不再出现「升了级日志还写 v1.7.2」

## 功能

- 插电后充到「充到多少停」（默认 80%）停充，手机改由适配器直供，电池 0 W
- 停充走小米官方 `smart_chg` 位，与安全中心「导航断充保护」同款，驱动自保持，拔插不丢
- 状态判定只看电池电流：充电为正、放电为负，`|I| < 120 mA` 才算停充成功
- WebUI 可调：总开关、停充阈值、巡检间隔（默认 30 秒）；按钮「立即旁充」/「按阈值自动」
- 总开关关掉 = 守护、看护、监听全停，零常驻

## 安装与升级

如果你之前装的是上游版本，模块 ID 不同（上游是 `bypass_guard`，这里是
`MiBypassCharge`），KernelSU 会把它们当成两个模块，**先卸载旧模块再装本版**，
否则两个守护同时跑会互相打架。配置会自动从 `/data/adb/bypass_guard` 复制到
`/data/adb/MiBypassCharge`。

从 v1.8.1 升上来直接覆盖安装即可，配置不动（`NOTIFY` 仍是原来的值）。

KernelSU → 模块 → 从本地安装 → 选 zip → 重启。装完桌面会有「旁路供电」图标，
控制中心编辑里能找到「旁路充电」磁贴。

自己打包：

```bash
sh build.sh     # 生成 MiBypassCharge-v1.8.3.zip
```

## 卸载与救急

KernelSU 里移除模块即可，`uninstall.sh` 走 `0x2 → 等 3 秒 → 0` 两步复位。

**若刷完发现手机不充电**（root 终端执行）：

```sh
echo 0x2 > /sys/class/qcom-battery/smart_chg
sleep 4
echo 0   > /sys/class/qcom-battery/smart_chg
```

仍不行就重启手机（sysfs 不落盘，重启必然复位）。

## 验证情况

### v1.8.3（本版）

本版是「加一个功能 + 修一处撤通知的判据 + 删死代码」，没有动充电决策逻辑，验证分三层：

| 项目 | 结果 |
|---|---|
| `sh -n`（`module/bin/` 全部 10 个脚本） | 全通过。用设备侧 `/system/bin/sh`（mksh R59）逐个 `-n`，不是宿主 bash |
| 死符号交叉核对 | `notify_thaw` / `POLL` / `_mig` / `wait_charging` / `LAST_IDLE` / `LAST_BP` / `THRESHOLD_OFF` 代码出现次数均为 0（剩余命中全是注释与文档散文） |
| 打包（含 CRLF 校验） | 18 个条目（17 文件 + `README.txt`），无 CRLF，见下方打包校验 |

**拔电撤通知**用假 sysfs 端到端跑过 12 个场景，方式是 `SYSFS_ROOT` +
`DATA_DIR_OVERRIDE` 指向 `/data/local/tmp/mbtest`，造好 `power_supply/battery`、
`usb`、`qcom-battery` 节点和 `config.conf`，把 `push_ui` / `hide_ui` 换成打印，
按 `bg-daemon.sh` 主循环里通知那两段逐行复刻逐 tick 驱动：

| 场景 | 期望 | 实测 |
|---|---|---|
| 插电首轮 | 只初始化，不发不撤 | `ONCH=1 FIRST=1`，无输出 ✓ |
| 插电稳态 | 安静 | 无输出 ✓ |
| 拔电（`status` 已翻 `Discharging`） | `hide_ui` 一次 | `HIDE` + `拔电 → 撤掉本模块通知` ✓ |
| 拔电稳态 | 不重复撤 | 无输出 ✓ |
| **拔电但 `status` 仍 `Charging`（就是用户报的慢路径）** | **同一 tick 就撤** | **`PLUG=0` 立刻 `HIDE`；旧判据 `ONCH=1` 在这里会漏 ✓** |
| 上一条之后 `status` 才翻成 `Discharging` | 不重复撤 | 无输出 ✓ |
| 重新插电 | 发「正在充电」 | `PLUG_NEW=1` ✓ |
| 手动切 `force_off` 那一轮 | 静默 | `MANUAL=1 FIRST=1`，无输出 ✓ |
| 手动切换后再拔电 | 仍然要撤 | `HIDE` ✓ |
| 充满后拔电 | 「已充满」后拔电要撤 | `PUSH 已充满` → `HIDE` ✓ |
| `usb.online=0` 但 VBUS 仍在（旁路瞬间） | 不误撤 | `PLUG=1`，无输出 ✓ |
| 供电口全部读不到（换机型） | 退回状态字判据 | `PLUG=1` → 拔电 `HIDE` ✓ |

**没有在真机上验证**：K70 这一版发布时不在线，插拔实测、`hide_ui` 在真实
HyperOS 通知栏里的观感都没跑过。仿真只证明「决策路径会不会调 `hide_ui`」，
不证明「撤得干不干净、撤得快不快」。

### v1.8.2 当时记录

**v1.8.2 的三处边界修复已在真机（Redmi K70）验证过控制决策路径**：
阈值相等停充（`-ge`）、到位快轮询裁决、已旁路插电的通知文案——
软件决策路径（`bp_on`、通知文案选择）均按预期走通；软件 `bp_on=1` 不等于
物理停充已被驱动确认，但该层在本版之前的多轮真机测试中已反复验证过。

静态检查与假 sysfs 仿真（本版之前做的）：

| 项目 | 结果 |
|---|---|
| `sh -n`（`module/bin/*.sh`） | 当时 bin 下 3 个脚本全通过（设备 `/system/bin/sh -n`）；本版重写的几个脚本没重跑 |
| 假 sysfs 仿真：6 个通知场景 | 全部符合文案表，见下 |
| 打包（含 CRLF 校验） | 17 文件、100725 字节 |

仿真方式：`SYSFS_ROOT` + `DATA_DIR_OVERRIDE` 指向 `/data/local/tmp/mbtest`，造好
`power_supply/battery`、`usb`、`qcom-battery` 节点和 `config.conf`，另起一个循环
模拟驱动（`smart_chg` 非 0 就把 `current_now` 压到 0），再把 `push_ui` 换成打印，
逐场景核对文案与顺序：

| 场景 | 通知序列 |
|---|---|
| 什么都不开 · 插电在充 | `正在充电` |
| 按阈值自动 · 插电在充（未到阈值） | `正在充电` |
| 按阈值自动 · 到阈值转旁路 | `正在充电` → `已到阈值 80%，转旁路充电` |
| 手动旁路 · 生效 | `正在充电` → `正在旁路充电` |
| 充满 | `已充满` |
| 未插电 | 无 |

仿真里抓到两个真 bug，都已修掉：

1. `do_on` 原来按「电量 > 阈值」判断发哪条文案，手动旁路时电量通常低于阈值，
   会被误报成「已到阈值」。改成看 `MODE`：`force_on` → `正在旁路充电`，
   否则 → `已到阈值 X%`。
2. 100% 时主循环先发 `已充满`，紧接着 `do_on` 又发 `已到阈值 100%，转旁路充电`，
   同 id 后发覆盖，用户看到的是错的那条。`do_on` 里加了「已充满就不发」。

下面这些结果来自 v1.8.0-fork.1，**当时的代码和本版差得比较远了**（中间隔了 v1.8.1 的
5 处审计修复和本版的全部改动），只作为基础充电链路曾经跑通的记录，不代表本版逐项复测过：

| 项目 | 结果 |
|---|---|
| 停充 / 恢复（看日志与电池电流） | 通过 |
| 磁贴点击、长按进 WebUI、状态同步 | 通过 |
| 阈值手动输入不被刷新覆盖 | 通过 |
| 版本号显示 `v1.8.0-fork.1 · Redmi K70 · SM8550` | 通过 |
| `docs/test.sh`（未插电跑） | 38 PASS / 0 FAIL / 4 SKIP |

4 个 SKIP 是需要插着电才能测的项（阈值裁决、重启后重新停充、关/开总开关后的
充电恢复）。插电补跑那一轮还没做，所以不写「全过」。

**本版新增的部分里，下面这些没有在真机上验证过**，只用静态检查和假 sysfs 仿真过了：

| 项目 | 状态 |
|---|---|
| App 通知通道（`content call` → `NotifyProvider`） | 真机上手动跑通过（含 `am force-stop` 后冷启动），但没做长时间回归 |
| 熄屏保活 wakelock | 未真机验证。逻辑是「插电且功能开着就持锁」，最坏情况是多耗一点电 |
| `bg-watch.sh` 改 2 秒轮询 | 未真机验证（本版没有在真机上做过插拔计时） |
| `.sleep_pid` 叫醒 | 未真机验证 |
| `flip` 只落意图 | 未真机验证（磁贴的 4.5 秒补校正也就没实测过） |

## 实测环境

| 项目 | 值 |
|---|---|
| 机型 | Redmi K70（`23113RKC6C` / `vermeer` / SM8550） |
| 系统 | `OS4.0.3.0.XNKCNXM`，Android 17，内核 5.15.194 |
| Root | KernelSU（WebUI 依赖 `window.ksu`，不支持 Magisk / APatch） |
| 停充节点 | `/sys/class/qcom-battery/smart_chg`，`persist.vendor.smartchg=6`（含 bit1） |

## 风险提示

修改系统充电行为，**可能导致设备无法充电**。请备份数据并自行承担风险。
与小米、KernelSU 及任何厂商无关。详见仓库 `DISCLAIMER.md`。

## 致谢

- 上游 [ChangXYZ-CPU/MiBypassCharge](https://github.com/ChangXYZ-CPU/MiBypassCharge)（GPL-3.0）
- [bypass-charger](https://github.com/QiZhi-yi/bypass-charger)（v10.3.5）：
  `flock` 串行化写充电节点、退出复位、`trap EXIT` 兜底

## 许可

GPL-3.0
