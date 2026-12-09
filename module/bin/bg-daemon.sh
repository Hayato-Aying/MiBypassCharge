#!/system/bin/sh
# bg-daemon.sh — 守护主循环
#
# 执行层是 smart_chg 掩码（驱动级停充），不是 input_suspend。
# 驱动自己保持状态，所以稳态不重写；只有连续几十秒"明显在充电"才补写一次。
#
# 省电（v1.5+）：轮询间隔按场景自适应，不再死守固定秒数
#   旁路中 / 快到阈值 → CHECK_INTERVAL/10（最小 3s）  要精确停充、要发现拔线
#   插着电、离阈值还远 → CHECK_INTERVAL               电量涨得慢
#   没插电           → CHECK_INTERVAL                 这时什么都做不了，只需发现"插上了"
#
# 唤醒（v1.5+）：bg-watch.sh 每 0.5 秒比对充电口签名，变化时杀掉本进程 nap 里的
# sleep，wait 立刻返回并重跑一轮。
# 不要指望信号：mksh 在 wait 子进程时用 sigsuspend，SIGUSR1 会被屏蔽（实测收不到），
# WebUI 改配置能不能立刻生效，真正靠的是 bg-ctl.sh 在 set 之后自己校正一次。
#
# 教训（v1.6.1）：停充位 smart_chg 是"粘"的，拔电也不清。曾试过拔电时把它
# 保留成"充到阈值停"，结果关掉开关后没人去松开它，手机在 79% 一直不充电。
# 现在：拔电照旧清 0；功能关闭 / force_off 每轮都确认它是松开的。

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
. "$MODDIR/bin/bg-lib.sh"

# 版本号从 module.prop 读，不再硬编码（以前写死 v1.7.2 导致升级后日志显示旧版本）
MODVER=$(awk -F= '/^version=/{print $2}' "$MODDIR/module.prop" 2>/dev/null | tr -d '\r')
[ -n "$MODVER" ] || MODVER=unknown

load_conf
find_bat
batt_info

BP=$(read_bp)
TICK=0
STRIKES=0
BACKOFF=0
LAST_STATUS=""
LAST_SMART=""
# 通知用：记上一轮的「已充满」。
# 空串 = 还没测过，首轮只初始化不弹（否则每次开机都先弹一条假状态）。
LAST_FULL=""
# 物理插电沿（plug_online，不看电池状态字）。通知门控与撤通知**都用它**。
# 以前通知门控用 LAST_ONCH（on_charger 的结果，带 STATUS 兜底），拔电后状态字
# 要挂几十秒才翻，导致「拔了马上插」判不出上升沿 → 通知不来。v1.8.4 修复轮统一到 PLUG。
# LAST_ONCH 已删：改用 PLUG 之后它只赋值不读，是死变量。
LAST_PLUG=""
# 通知用：记上一轮的 ENABLED/MODE，用来识别「用户刚手动切换过」。
# 空串 = 首轮，不判定（首轮本来也不发通知）。
LAST_ENABLED=""
LAST_MODE=""
MANUAL_TICK=0
BOOT_TICKS=0
SLEEP_PID=""
# watch 的唤醒计数（.wake 里的值）。记录上一轮看到的数值，
# 用来判断"这一轮里有没有发生过插拔边沿"——见主循环开头与通知门控。
WAKE_SEEN=0

# 连续多少个 tick 都在"明显充电"才认为驱动状态真丢了。
# 80% 附近掉一格再补电是驱动的正常行为，不能一充就补写。
# 按"间隔"算：旁路中走的是 CHECK_INTERVAL（默认 60 秒），2 tick 约 2 分钟；
# 上游曾是 6，那就是 6 分钟，旁路被抢回后要等太久才补写。
REASSERT_TICKS=${REASSERT_TICKS:-2}

VERIFY_ON_TRIES=${VERIFY_ON_TRIES:-8}      # 8×2s = 16s 等它停
VERIFY_OFF_TRIES=${VERIFY_OFF_TRIES:-12}   # 12×2s = 24s 等它重新充

echo $$ > "$DATA_DIR/daemon.pid"

# 退出必须做的事：驱动状态是"粘"的，守护走了还压着 smart_chg，
# 手机就会一直不充电（比功能失效严重得多）。
# 同时提醒：INT/TERM 要显式 exit，否则 trap 跑完循环还在继续。
on_exit() {
  _rc=$?
  if [ -n "$SLEEP_PID" ]; then kill "$SLEEP_PID" 2>/dev/null; fi
  # 锁必须放掉：守护被停用/重启后还压着 CPU 不让睡，比通知失效严重得多
  wakelock_off
  if [ "$BP" = "1" ]; then
    logi "=== daemon exit pid=$$ rc=$_rc → 复位 smart_chg ==="
    smart_clear
    write_bp 0
  else
    logi "=== daemon exit pid=$$ rc=$_rc ==="
  fi
}
trap on_exit EXIT
trap 'exit 0' INT TERM

# 可被打断的等待：WebUI 改完配置会发 SIGUSR1。
# 注意它只是"锦上添花"——mksh 在 wait 子进程时用 sigsuspend，信号会被屏蔽，
# 所以改配置能不能立刻生效，真正靠的是 bg-ctl.sh 在 set 之后自己校正一次。
trap 'if [ -n "$SLEEP_PID" ]; then kill "$SLEEP_PID" 2>/dev/null; fi' USR1

nap() {
  sleep "${1:-$IV}" &
  SLEEP_PID=$!
  # 把 nap 里那个 sleep 的 pid 公布给 bg-watch：唤醒只能靠杀它，
  # 而 pgrep -P 在本机列不出子进程、/proc/<pid>/task/<pid>/children 干脆不存在。
  # 前半是自己的 pid，watch 会校验它 —— daemon 被强杀后文件会残留旧值，
  # 光看 pid 有可能撞上被系统复用的无关进程，杀掉就是事故。
  # 用 echo 内建写文件，不 fork（这脚本很在意每轮的 fork 数）。
  echo "$$ $SLEEP_PID" > "$DATA_DIR/.sleep_pid" 2>/dev/null
  # 封住唤醒丢失的最后一段窗口：主循环收尾读 .wake 与这里写 .sleep_pid 之间，
  # 如果正好插拔一次，watch 读到的是上一轮留下的 "$$ 0"（表示不在 nap）→ 它不杀 sleep，
  # 只把 .wake 计数 +1。于是这一轮照样睡满 IV，要等到下一轮开头才被看到 ——
  # 旁路中 IV 是 30s，用户看到的就是「插了电没反应」。
  # 写完之后再比一次计数，变了就自己把 sleep 杀掉，nap 立刻返回、马上重跑一轮。
  _wnow=0
  read -r _wnow 2>/dev/null < "$DATA_DIR/.wake"
  if [ "$_wnow" != "$WAKE_SEEN" ]; then
    kill "$SLEEP_PID" 2>/dev/null
  fi
  wait "$SLEEP_PID" 2>/dev/null
  SLEEP_PID=""
  # 0 = 当前不在 nap（正在跑一轮）。保留文件只改内容，省掉一次 rm 的 fork。
  echo "$$ 0" > "$DATA_DIR/.sleep_pid" 2>/dev/null
}

logi "=== daemon start $MODVER pid=$$ backend=$BACKEND mode=$MODE thr=$THRESHOLD_ON iv=$CHECK_INTERVAL ==="

# 启动时无条件重置 BP，让主循环按当前电量重新裁决：
# bp_on 只是我们自己的记账，而 smart_chg 是驱动级状态，进程退出时被 on_exit 清掉后，
# 重启读到的 bp_on=1 就是"假旁路" —— 界面说旁路中，实际 smart_chg=0 在快充。
# 重启多写一次 smart_chg 没有副作用，比漏停充强得多。
#
# 但反向的情况才是致命的：上一任守护被 SIGKILL / LMK 杀掉时 on_exit 根本没跑，
# 驱动里的停充位还武装着、bp_on 也是 1。这时只清记账不清驱动，就留下
# "驱动在停充、界面说没旁路"的僵尸态；而电量一旦跌到停充阈值以下，
# WANT 取 BP=0，do_on/do_off 两支都不进，手机就一直不充电。
# 所以 bp_on=1 时先松一次驱动再重置记账。
if [ "$BP" = "1" ]; then
  logi "startup: 残留 bp_on=1（上个守护可能被强杀）→ 先复位 smart_chg"
  smart_clear
fi
BP=0; write_bp 0

# 注意：这里不要在复位 BP 之后马上写磁贴副本。
# 复位只是记账（bp_on 是上辈子留下的假旁路），此刻的真实结论还没算出来，
# 抢先写就会给磁贴画出一帧 "MODE=force_on 但 BP=0" 的假状态。
# 副本交给主循环：每轮执行完都刷（见下面的 BOOT_TICKS 判断）。

# 守护启动不通知（用户要求手动切换/启停一律安静）

wait_stopped() {
  i=0
  while [ "$i" -lt "$1" ]; do
    # 首轮只等 0.3s：smart_chg 写下去后驱动通常一两百毫秒就停住了，
    # 以前一律 sleep 2 —— 插电/到阈值那一刻的通知要白等这 2 秒才发得出去
    # （通知块排在 do_on 之后，必须等它给出 ACT/BP 结论）。
    if [ "$i" -eq 0 ]; then sleep 0.3; else sleep 2; fi
    batt_info
    is_stopped && return 0
    i=$((i + 1))
  done
  return 1
}

# 「停充位松开、电池重新进电」——和 is_stopped 互为反面。
# do_off 以前等的是「电池重新进电」（要求负电流 >300mA），但电量贴着阈值时恢复充电
# 本身就只有涓流，24 秒等不到 → 又 smart_clear 一次再 sleep 4，一次「旁路→充电」
# 要 30 秒才完成，观感就是「点了恢复，半天没动静」。
# 现在只要不再处于停充态就算恢复（停充位已松、电流离开停充区）。
wait_resumed() {
  i=0
  while [ "$i" -lt "$1" ]; do
    sleep 2
    batt_info
    is_stopped || return 0
    i=$((i + 1))
  done
  return 1
}

do_on() {
  batt_info
  # 没插电就别试了：写进去也停不了（本来就没在充），wait_stopped 必然等满 16 秒，
  # 日志里刷一堆 "smart_set no effect" 把真正的失败淹掉。直接返回 0 = 本轮跳过，
  # WANT 仍是 1，插上电后下一轮自然就做。
  if ! on_charger; then
    return 0
  fi
  lvl=$(smart_target_level)
  if smart_set "$lvl" && wait_stopped "$VERIFY_ON_TRIES"; then
    BP=1; write_bp 1
    ACT=1
    # 记下停充位当前被设成了多少：松开逻辑靠「LAST_SMART != off」判断要不要
    # smart_clear。以前这里不更新，而 force_off 下永远走不到 do_on，所以没暴露；
    # v1.8.5 起 force_off 满电会 do_on，若此处不记，用户随后点「恢复充电」时
    # 松开逻辑会以为停充位已经松开而跳过 smart_clear —— 手机就停在 100% 不充电。
    LAST_SMART="$lvl"
    logi "BP ON smartchg level=$lvl now=$LEVEL cur=$CUR"
    # 通知不在这里发：文案取决于「这轮是插电跳变还是充电中爬到阈值」，
    # 只有主循环知道，统一由它执行完发一条（见「通知（二）」）。
    # 在这里发的话，reassert 顺带调用 do_on 时又会冒出一条。
    return 0
  fi
  logi "smart_set no effect (cur=$CUR status=$STATUS)"
  # 只有"本机根本没有 smart_chg"时才退到 input_suspend。
  # 有 smart_chg 但这次没停住，说明是阈值没到/驱动还在协商，绝不能用断充兜底
  # （断充会让手机转吃电池，UI 上就是"未插电、0W"，v1.2 初版踩过这个坑）。
  _sus_ok=0
  if suspend_present && [ "$FALLBACK" = "1" ] && ! smart_present; then
    _sus_ok=1
  fi
  if [ "$_sus_ok" = "1" ]; then
    suspend_on
    if wait_stopped "$VERIFY_ON_TRIES"; then
      BACKEND=input_suspend
      save_conf
      BP=1; write_bp 1
      ACT=3
      # 兜底断充走的是 input_suspend，smart_chg 位根本没被写。
      LAST_SMART="off"
      return 0
    fi
    suspend_off
  fi
  return 1
}

do_off() {
  # 手动旁路在低电量时用过断充兑底，退出时无条件释放，
  # 残留会让「插着电却当没插电」，只能重启（v1.2 踩过）。
  suspend_off
  case "$BACKEND" in
    input_suspend)
      # 走 write_node 而不是裸重定向：所有节点写必须 flock 串行化（见 bg-lib.sh 的事故记录）
      write_node "$INPUT_SUSPEND" 0
      BACKEND=smartchg; save_conf
      ;;
    *)
      smart_clear
      ;;
  esac

  BP=0; write_bp 0
  # 与 do_on 里的赋值对称：停充位已经松开，让下面的松开逻辑别重复 smart_clear。
  LAST_SMART="off"

  # 拔了电就别等它"充上"了（拔着电永远等不到，会白等 20 多秒）
  # 拔电不弹通知（用户明确要求）：只记日志。
  if ! on_charger; then
    logi "BP OFF (unplugged) level=$LEVEL"
    return 0
  fi

  if wait_resumed "$VERIFY_OFF_TRIES"; then
    logi "BP OFF level=$LEVEL cur=$CUR (charging resumed)"
  else
    logi "BP OFF but not charging yet (cur=$CUR status=$STATUS) → 再补一次"
    smart_clear
    sleep 4
    batt_info
  fi
  return 0
}

# 下一次睡多久。核心思路：smart_chg 是驱动级的「充到 X 停」，
# 插上电后驱动自己就按它执行，守护不需要守着 —— 所以空闲时可以把间隔拉得很长。
# 直接算进 IV，不要用 $(next_interval) —— 命令替换每轮 fork 一次，26ms 白花
next_interval() {
  # CHECK_INTERVAL = 平时巡检秒数（界面直接填），5~120
  _p=$CHECK_INTERVAL
  [ "$_p" -ge 5 ] 2>/dev/null || _p=30
  [ "$_p" -gt 120 ] && _p=120
  # 快档：临界/开机，最小 3 秒（保证精确停在阈值上）
  _fast=$(( _p / 10 ))
  [ "$_fast" -lt 3 ] && _fast=3
  # 开机后头 30 轮用快节奏（CHECK_INTERVAL=60 时约 3 分钟）：PD 还没协商完，容易误判"没插电"
  if [ "$BOOT_TICKS" -le 30 ]; then IV=$_fast; return; fi
  # 没插电 / 功能关：按巡检周期睡（不再 ×2）
  # 以前没插电睡 60s，指望 watch 在插拔时把 nap 打断；但这台机 events buffer
  # 是空的，watch 拿不到 battery_status 事件，60s 就成了「插上电最多等 60s 才反应」。
  # 现在 watch 是 0.5s 轮询 usb/online，正常情况 1s 内就叫醒；
  # 这里仍按 _p 兜底（跟随用户填的值），万一 watch 死了最坏也只慢一个巡检周期。
  if [ "$ENABLED" != "1" ] || [ "$ONCH" != "1" ]; then
    if [ "$MODE" = "force_on" ]; then IV=$_fast; else IV=$_p; fi
    return
  fi
  # 只有 auto 才需要「快到阈值/过了阈值」这种快节奏。
  # force_off 是终态（用户点了恢复正常充电），它插着电的时候读什么都是白读。
  if [ "$MODE" = "auto" ]; then
    _d=$(( THRESHOLD_ON - LEVEL ))
    # 「还没到但快了」用快档：窗口必须比"睡一觉能涨的格数"宽，否则整段窗口被跳过。
    # 快充实测约 2.5~5 %/min，CHECK_INTERVAL=60 时一轮就涨 2.5~5 格，
    # 窗口只留 3 格必然漏（上游 v1.8.4 就是因这个把 4 格改成 10 格）。
    # 必须带 BP!=1：进了旁路后驱动停充，电池电压回落会让容量读数掉 2~3 格，
    # 那时 _d 会落进 1~10 这个区间 —— 不排除掉就会在旁路中每 _fast 秒白醒一次。
    # 旁路中真掉了 5 格以上，裁决那边会转成 WANT=0 去恢复充电，不靠快档发现。
    if [ "$BP" != "1" ] && [ "$_d" -gt 0 ] 2>/dev/null && [ "$_d" -le 10 ] 2>/dev/null; then
      IV=$_fast; return
    fi
    # 正好停在阈值上但还没停住：裁决 2026-11-29 改成 >= 之后，
    # 「LEVEL == THRESHOLD_ON」就是该停的那一刻，必须用快档，
    # 否则又要等满一个巡检周期，用户看到的还是「设 66 却充到 67、68」。
    if [ "$_d" -eq 0 ] 2>/dev/null && [ "$BP" != "1" ]; then
      IV=$_fast; return
    fi
    # 已经过阈值却没停住（上轮 do_on 失败、驱动还在协商，或上一条睡过了头）：
    # 也用快档重试。这一支同时兜住"跳过窗口"的情况 —— 只要发现 _d<0 且没在旁路，
    # 立刻密集重试，不会因为漏掉窗口就干等一整个周期。
    if [ "$BP" != "1" ] && [ "$_d" -lt 0 ] 2>/dev/null; then
      IV=$_fast; return
    fi
  fi
  IV=$_p                                                       # 旁路中/插电中段
}

while true; do
  # watch 在插拔时累加的唤醒计数：这里读到就记下来，本轮照常跑（状态已是最新）。
  # 用计数而不是布尔标志：一个 tick 内可能有多个边沿，布尔只能表达"有过"。
  WAKE_NOW=0
  read -r WAKE_NOW 2>/dev/null < "$DATA_DIR/.wake"
  case "$WAKE_NOW" in ''|*[!0-9]*) WAKE_NOW=0 ;; esac
  # 本轮相比上一轮多出来的边沿数。>0 表示"这轮里有插拔发生过"，
  # 即使本轮采样看到的前后状态相同（拔了又插）也能据此判定该发通知。
  WAKE_DELTA=0
  if [ "$WAKE_NOW" -gt "$WAKE_SEEN" ] 2>/dev/null; then
    WAKE_DELTA=$((WAKE_NOW - WAKE_SEEN))
  fi
  WAKE_SEEN=$WAKE_NOW

  # KernelSU 里"禁用"模块不会跑 uninstall.sh，只能靠这里自己退出并放开充电
  if [ -f "$MODDIR/disable" ]; then
    logi "检测到 disable 标记 → 恢复充电并退出"
    if [ "$BP" = "1" ]; then smart_clear; write_bp 0; BP=0; fi
    break
  fi

  load_conf
  find_bat
  batt_info

  # ---- 手动切换检测 ----
  # 用户点界面/磁贴改过 ENABLED 或 MODE 的那一轮，通知必须安静。
  # 以前只抑制了「reassert / 拔电 / 守护启停」，漏了手动切换本身，于是同一个动作三种结果
  # （用户 2026-11-29 报的 bug2/bug3）：
  #   手动开阈值自动且电量已过阈值 → 冒出「已到阈值 X%，转旁路充电」
  #   手动开阈值自动但电量未过阈值 → 不发
  #   手动关回正常充电 → 不发
  # 统一成「都不发」：手动操作时用户就盯着屏幕，磁贴/界面自己会变色反馈；
  # 通知只留给用户没盯着的自动事件（充电中爬到阈值、插电跳变、充满）。
  # 检测方式是对比上一轮的 ENABLED/MODE —— set ENABLED 1 会顺带写 MODE auto，
  # flip 会写 force_on/force_off，所以三种手动操作都会让这两个值变化。
  MANUAL_TICK=0
  if [ -n "$LAST_ENABLED" ]; then
    if [ "$LAST_ENABLED" != "$ENABLED" ] || [ "$LAST_MODE" != "$MODE" ]; then
      MANUAL_TICK=1
      logi "manual switch (ENABLED $LAST_ENABLED→$ENABLED MODE $LAST_MODE→$MODE) 本轮不发通知"
    fi
  fi
  LAST_ENABLED=$ENABLED
  LAST_MODE=$MODE

  ONCH=0
  on_charger && ONCH=1

  # 物理插电沿（只看供电口，不看电池状态字），只给下面的撤通知用。
  PLUG=0
  plug_online && PLUG=1

  # 插着电就持锁：熄屏后 CPU 不进 suspend，sleep 才继续走，到阈值才有机会停充/发通知。
  # 只在「插着电 + 功能开着」时持锁，拔电/关功能立刻放掉，平时待机不受影响。
  if [ "$ONCH" = "1" ] && [ "$ENABLED" = "1" ]; then
    wakelock_on
  else
    wakelock_off
  fi

  # ---- 通知（一）：充满 ----
  # 文案规则（用户 2026-11-28 晚第三版定稿）：
  #   插电：按本轮裁决完的最终状态只发一条（见下面的「通知（二）」），不再先发「正在充电」
  #   阈值自动、充电中爬到设定值：「已到阈值 X%，转旁路充电」
  #   充满：「已充满」；手动切换 / reassert / 拔电：一律不发
  # 为什么插电文案要押后：以前这里先发「正在充电」，同一轮 do_on 成功又发
  # 「正在旁路充电」，靠同 id 后发覆盖。屏幕上最后只剩一条，但通知事件已经弹了两次
  # （提示音/横幅各一次），用户看到的就是「通知了两遍」。
  # 首轮 LAST_* 为空只初始化不弹（防开机误报）。
  _full=0
  case "$STATUS" in Full*) _full=1 ;; esac
  [ "$LEVEL" -ge 100 ] 2>/dev/null && _full=1

  PLUG_NEW=0        # 本轮是「刚插上电」
  PLUG_NOTIFIED=0   # 本轮已经发过通知了（充满那条）
  FIRST=1           # 首轮（LAST_PLUG 还是空）：只记状态，不说话
  # 插电沿用物理口判据 PLUG，不用 ONCH（v1.8.4 修复轮）：
  # on_charger() 末尾有 STATUS 兜底，刚拔电那几十秒电池状态字还是 Charging，
  # 于是 ONCH 一直是 1。用户拔了马上插（「短时间内插拔」），ONCH 1→1 没有跳变，
  # PLUG_NEW 不成立 → 通知不发；而撤通知那边上一轮已经改用 PLUG，
  # 表现就是「旧的撤掉了、新的不来」，用户感觉"不灵敏"。
  # LAST_PLUG 为空是开机首轮，只初始化不弹（防开机误报），与原来语义一致。
  if [ "$NOTIFY" = "1" ] && [ -n "$LAST_PLUG" ] && [ "$MANUAL_TICK" != "1" ]; then
    FIRST=0
    if [ "$_full" = "1" ] && [ "$LAST_FULL" != "1" ] && [ "$PLUG" = "1" ] \
       && [ "$MODE" = "force_off" ] && [ "$ENABLED" = "1" ] && [ "$BP" != "1" ] \
       && [ "$ONCH" = "1" ] && [ "$LEVEL" -ge 100 ] && [ "$MANUAL_FROM" != "full" ]; then
      # force_off（旁充和阈值都关）：满电这一刻由下面的裁决块决定是否转旁充，
      # 文案也由它发（命中 ACT=1 时是「已充满，转旁路充电」）。
      # 这里必须让路：以前这里先发「已充满」并把 PLUG_NOTIFIED 置 1，
      # 下面那条 force_off 分支就被 PLUG_NOTIFIED 挡死，专属文案永远发不出来。
      :
    elif [ "$_full" = "1" ] && [ "$LAST_FULL" != "1" ] && [ "$PLUG" = "1" ]; then
      # 满电通常还在充（BP=0），给「立即旁路」按钮；已经在旁路时给「恢复正常充电」。
      # 用户 2026-12-05 批准：满电也挂按钮，这是最典型的"该停没停"场景。
      if [ "$BP" = "1" ]; then
        push_ui "已充满" off
      else
        push_ui "已充满" on
      fi
      PLUG_NOTIFIED=1
    elif [ "$PLUG" = "1" ] && [ "$_full" != "1" ] \
         && { [ "$LAST_PLUG" = "0" ] || [ "$WAKE_DELTA" -gt 0 ]; }; then
      # 刚插上电、没充满：先只记一笔，文案等本轮裁决执行完再发。
      #
      # 两个条件任一成立都算「刚插上」：
      #   ① LAST_PLUG=0 —— 上一轮采样看到没插，这一轮插着，正常上升沿。
      #   ② WAKE_DELTA>0 —— 这轮里有插拔边沿发生过，但采样没看见。
      # ② 是为「短时间内插拔」补的：daemon 一轮几十秒，用户拔了立刻插，
      # 前后两次采样都是 PLUG=1，光靠 ① 永远发现不了，表现就是"通知不来"。
      # watch 每 0.5 秒采样一次并把边沿累加进 .wake，所以它看得见，用它兜住。
      PLUG_NEW=1
    fi
  fi

  # 拔电就撤掉本模块之前发出去的通知（2026-11-30 用户要求：拔电后自动清掉）。
  # 必须挂在这里而不是 do_off()：普通充电（BP=0）拔电时 do_off 根本不会被调用，
  # 只有旁路中拔电才会走到那里 —— 挂那儿会漏掉一大半场景。
  # 不受 MANUAL_TICK 影响：手动切过一次再拔电，残留的「正在充电」照样要清。
  # LAST_PLUG 为空是开机首轮，不撤（那时本来也没有本模块的通知）。
  #
  # 判据用 plug_online()（只看供电口），不用 ONCH：on_charger() 末尾有 STATUS 兜底，
  # 拔电后电池状态字要挂几十秒才翻成 Discharging，那段时间 ONCH 仍是 1 →
  # 下降沿不成立 → 这一轮不撤；而插拔边沿已被 bg-watch 消费掉、不会二次唤醒，
  # 于是要干等一个巡检周期（默认 30 秒）才撤。用户 2026-12-02 报的「消失得慢」
  # 就是这条路径（慢 28 秒 vs 快 2 秒）。
  if [ -n "$LAST_PLUG" ] && [ "$LAST_PLUG" = "1" ] && [ "$PLUG" = "0" ]; then
    hide_ui
    logi "拔电 → 撤掉本模块通知"
  fi
  LAST_PLUG=$PLUG
  LAST_FULL=$_full

  # force_off 是终态，别再"贴心"地充满后偷偷改回 auto。
  # 以前这里 LEVEL>=100 就 set_key MODE auto，结果用户点「恢复正常充电」
  # （语义 = 立即旁充和按阈值自动都没开）之后，手机一充满，
  # 按钮就自己亮回「按阈值自动」，而且 100>=停止阈值会立刻再次停充 ——
  # 用户看到的就是"我没碰它，它自己又开回去了"。要开阈值自动只能由用户点。

  # ---- 决策 ----
  if [ "$ENABLED" != "1" ]; then
    WANT=0
  else
    case "$MODE" in
      force_on)
        WANT=1
        ;;
      force_off)
        # v1.8.5 需求：总开关开、旁充与阈值都关（force_off）时，充电到 100%
        # 也自动转旁充。旧行为是 force_off 恒 WANT=0（永不旁充）。
        # 注意：MODE 保持 force_off 不动，绝不偷偷改回 auto（见上方注释）。
        # 去抖余量沿用 auto 分支口径：已在旁充时掉到 95% 以下才退出，
        # 否则满电附近电压回落会导致旁充/充电来回切。
        #
        # MANUAL_FROM=full：用户满电时主动点了「现在恢复充电」，这次满电就别再自动转。
        # 必须记一笔，否则旁充时电量恒为 100%，下一轮又满足 LEVEL>=100，
        # 停充位被立刻写回去 —— 用户看到的就是"点了没反应"。
        # 电量掉下 100% 即失效（下次充满仍会自动转）。
        if [ "$MANUAL_FROM" = "full" ]; then
          if [ "$LEVEL" -lt 100 ] 2>/dev/null; then
            set_key MANUAL_FROM ""
            MANUAL_FROM=""
            logi "电量已回落 $LEVEL%，满电转旁充恢复自动"
          fi
          WANT=0
        elif [ "$ONCH" != "1" ]; then
          WANT=0
        elif [ "$LEVEL" -ge 100 ] 2>/dev/null; then
          WANT=1
        elif [ "$BP" = "1" ] && [ "$LEVEL" -ge 95 ] 2>/dev/null; then
          WANT=1
        else
          WANT=0
        fi
        ;;
      *)
        # 纯阈值裁决（v1.8.2 起去掉了「用到多少才充」的下限）。
        # 边界 2026-11-29 从「>」改成「>=」：用户报「设定值是 66，实际到 68 才停才通知」。
        # 以前用严格大于，等于 66 那一刻判 WANT=0 不停，必须爬到 67 才满足，
        # 再叠加轮询间隔（快档 3 秒、稳态 30 秒）实际就落到 67~68。
        # 注意这与 2026-11-28 那句「＞停充阈值不要等于」相反，是用户 11-29 改的口径。
        # 100% 是特例，满电必须停。
        #
        # 已经在旁路里（BP=1）时不跟着电量读数走：停充后电池电压回落，容量读数
        # 常掉 2~3 格，用同一个门槛会让 WANT 在 0/1 之间来回跳，do_on/do_off 交替，
        # 用户看到的就是「一会旁充一会充电」（现场日志：阈值 55，55↔57 反复
        # BP ON/BP OFF，30~60 秒一个来回）。旁路中电量本就由适配器直供、
        # 不代表真实掉电，所以留 5% 余量：掉满 5% 才当异常恢复充电。
        # 拔电/关开关/改阈值都不受影响，它们在各自的分支里。
        # 这不是「用到多少才充」那个配置项，是内部去抖。
        if [ "$ONCH" != "1" ]; then
          WANT=0
        elif [ "$LEVEL" -ge "$THRESHOLD_ON" ] 2>/dev/null || [ "$LEVEL" -ge 100 ] 2>/dev/null; then
          WANT=1
        elif [ "$BP" = "1" ] && [ "$LEVEL" -gt "$(( THRESHOLD_ON - 5 ))" ] 2>/dev/null; then
          WANT=1
        else
          WANT=0
        fi
        ;;
    esac
  fi

  # 没插电就没必要维持旁路
  if [ "$ONCH" != "1" ] && [ "$MODE" != "force_on" ]; then
    WANT=0
  fi

  # 功能关闭 / 强制充电：必须保证停充位是松开的。
  # 踩过的坑：拔电时把 smart_chg 留成「充到 80 停」，插上电后又关掉开关，
  # 结果没有任何地方去清它 —— 手机一直不充电（79% 卡了半天）。
  # 例外：force_off 且满电转旁充（WANT=1）时不松开，否则每轮都会拆掉停充位。
  # 这里在决策之后，可以直接用 WANT 判断。
  if [ "$ENABLED" != "1" ] || { [ "$MODE" = "force_off" ] && [ "$WANT" != "1" ]; }; then
    suspend_off
    if [ "$LAST_SMART" != "off" ]; then
      smart_clear
      LAST_SMART="off"
      logi "停充位已松开（ENABLED=$ENABLED MODE=$MODE WANT=$WANT）"
    fi
  fi

  TICK=$((TICK + 1))
  BOOT_TICKS=$((BOOT_TICKS + 1))

  # ---- 执行 ----
  # ACT 记录本轮 do_on 干成了什么（1=转旁路 3=断充兜底），供下面的通知块决定发什么。
  # do_on 自己不再发通知：它会被 reassert 顺带调用，那里必须是静默的。
  ACT=0
  if [ "$WANT" = "1" ] && [ "$BP" != "1" ]; then
    if [ "$BACKOFF" -gt 0 ]; then
      BACKOFF=$((BACKOFF - 1))
    elif ! do_on; then
      # 以前是 6：注释按 3 秒一轮算成「半分钟」，但这里 IV 实际是 CHECK_INTERVAL
      # （默认 30s），6 轮就是 3 分钟——到阈值了却一直充着，通知也不发。
      # 现在只压 1 轮，失败后十几秒就重试（do_on 内部本身已等 16 秒才判失败）。
      BACKOFF=1
      logi "do_on failed, backoff 1 tick"
    fi
  elif [ "$WANT" = "0" ] && [ "$BP" = "1" ]; then
    do_off
  elif [ "$WANT" = "1" ] && [ "$BP" = "1" ]; then
    if is_charging; then
      STRIKES=$((STRIKES + 1))
      if [ "$STRIKES" -ge "$REASSERT_TICKS" ]; then
        logi "reassert: charging $STRIKES ticks (cur=$CUR level=$LEVEL) → rewrite"
        do_on >/dev/null 2>&1
        ACT=0   # 重写驱动是维护动作，不是用户可感知事件，别发通知
        STRIKES=0
      fi
    else
      STRIKES=0
    fi
  fi

  # ---- 通知（二）：本轮最多一条 ----
  # 文案规则（用户定稿）：
  #   · 插着电转成旁路（刚插电就转、充电中爬到阈值都算）→「已到阈值 X%，转旁路充电」
  #   · 已经在旁路状态下插电 →「正在旁路充电」
  #   · auto 但还没到阈值 →「正在阈值充电」
  #   · 其它插电 →「正在充电」
  #   · 兜底断充（input_suspend）：不发（它不是旁路，那条通知用户要求删掉）
  #   · 拔电 / 手动切换 / reassert / 守护启停：一律安静
  #
  # 每个 push_ui 的第二个参数是通知按钮（v1.8.4，用户 2026-12-05 定稿）：
  #   统一规则「按钮永远表示切到当前没做的那个动作」——
  #   当前在充电 → 按钮「立即旁路」(on)；当前已停充 → 按钮「恢复正常充电」(off)。
  #   所以「正在阈值充电」不需要特殊设计：它本质就是"在充电"，按钮同样是「立即旁路」。
  #   「已充满」也给「立即旁路」：满电还挂着充电是最典型的"该停没停"。
  if [ "$NOTIFY" = "1" ] && [ "$PLUG_NOTIFIED" != "1" ] && [ "$FIRST" != "1" ] \
     && [ "$MANUAL_TICK" != "1" ]; then
    if [ "$ACT" = "3" ]; then
      : # 兜底断充不是旁路，不发通知
    elif [ "$PLUG_NEW" = "1" ] && [ "$BP" = "1" ]; then
      # 插电那一刻就已经在旁路（电量已过阈值，本轮 do_on 直接停住）——
      # 用户 2026-11-29「优化1」明确要求这条发「正在旁路充电」，不是「已到阈值」。
      # 必须排在 ACT=1 之前：插电即过阈值时 ACT=1 与 PLUG_NEW=1 同时成立，
      # 排在后面会被前一个分支抢走（这正是回归的原因）。
      push_ui "正在旁路充电" off
    elif [ "$ACT" = "1" ] && [ "$MODE" = "force_off" ]; then
      # v1.8.5：force_off（旁充和阈值都关）下充满自动转旁充，单独出条通知。
      # 排 auto 之前：force_off 比 auto 更明确，文案不同。
      push_ui "已充满，转旁路充电" off
    elif [ "$ACT" = "1" ] && [ "$MODE" = "auto" ]; then
      push_ui "已到阈值 ${LEVEL}%，转旁路充电" off
    elif [ "$PLUG_NEW" = "1" ] && [ "$ENABLED" = "1" ] && [ "$MODE" = "auto" ]; then
      push_ui "正在阈值充电" on
    elif [ "$PLUG_NEW" = "1" ]; then
      push_ui "正在充电" on
    fi
  fi

  # 状态变化时记一笔
  if [ "$LAST_STATUS" != "$STATUS" ]; then
    LAST_STATUS=$STATUS
    logi "status -> $STATUS level=$LEVEL cur=$CUR"
  fi

  save_state
  # 磁贴状态副本：开机/重启后头 20 轮每轮都刷，之后每 10 轮一次。
  # 为什么必须每轮：磁贴 App 很可能是 service.sh 在守护起来之后才补装的，
  # 装上的那一刻它的 files 目录才存在，之前所有 write_tile_state 都被
  # "[ -d ] || continue" 静默跳过 —— 于是"没打开过 App 的开机首刷"里磁贴永远读不到副本。
  # 以前只靠"签名变化 + 每 10 轮"，闲置时 10 轮 = 好几分钟，用户等的就是这段时间。
  # 之后降到每 10 轮，只为让"这数据是不是陈货"可判断，不必一直频繁写盘。
  if [ "$BOOT_TICKS" -le 20 ] || [ $((TICK % 10)) -eq 0 ]; then write_tile_state; fi
  # 磁贴保活进程看护：它被系统/管理器清掉后，磁贴又会变回"点了没反应"。
  # 每 5 轮查一次（一个 pgrep，稳态下几十秒一次，可忽略）。
  if [ $((TICK % 5)) -eq 0 ] && [ "$ENABLED" = "1" ]; then
    [ -n "$(tile_keep_pids)" ] || tile_keep_start
  fi
  next_interval
  # 本轮跑的过程中如果又插拔过，立刻再跑一轮（本轮读的状态已经过期）。
  # 正常路径下 watch 的 kill 会直接唤醒 daemon；只有"watch 杀 sleep 时 daemon
  # 正在跑一轮"这种竞态才会落到这里。
  # 比的是计数而不是文件存在性：计数只增不减，不需要 rm，也就不会出现
  # "读和删之间又插一次、那次边沿被删掉"的窗口。
  _wtail=0
  read -r _wtail 2>/dev/null < "$DATA_DIR/.wake"
  case "$_wtail" in ''|*[!0-9]*) _wtail=0 ;; esac
  if [ "$_wtail" != "$WAKE_SEEN" ]; then
    logi "wake flag set during tick → immediate re-run"
    continue
  fi
  nap "$IV"
done
