#!/system/bin/sh
# bg-watch.sh — 充电插拔监听器
#
# 作用：插拔电源的瞬间把守护的 nap 打断，让它立刻跑一轮，
# 而不是等睡满一个轮询周期。叫醒方式不是发信号（mksh 在 wait 子进程时会
# 屏蔽），而是直接杀掉守护的 sleep 子进程 —— wait 立刻返回。
#
# 历史（v1.5~v1.8.2）：用 Android events buffer 的 battery_status 事件，
# 号称"0 延迟"，代价是 logcat 常驻约 0.233% 单核。
#
# 为什么改：这台 Redmi（HyperOS 3 / Android 16）的 events buffer
# 实质是空的 —— `logcat -b events -g` 显示只消费了 16 KiB，
# `logcat -b events -t 3000` 只有开机那 66 行 auditd，时间戳停在几个月前，
# 盯着看 6 秒零新增。也就是说 battery_status 事件从来没产出过一条，
# 这个监听器从装上那天起就没工作过，.plugged 文件至今不存在。
# 而它不工作是不报错的：logcat 安静地挂着，守护就一直在 nap 里睡到自然醒。
# 未插电时 next_interval 给的是 60s，于是"插上电 → 旁路 → 通知"最坏要等 76 秒。
#
# 两条候选事件源都实测排除了：
#   · sysfs 的 /sys/class/power_supply/usb/uevent 不是阻塞读，
#     `read -r line < uevent` 立刻返回第一行 POWER_SUPPLY_NAME=usb 就结束；
#   · 本机没有 netlink 工具，sysfs 也不支持 inotify。
#
# 所以退化成轮询：每 0.5 秒读一次各充电口的 online，签名变化就唤醒守护。
# 4 个小文件用 shell 内建 read 读，不 fork，开销比常驻 logcat 还低。
# 换来的是插拔延迟从"最坏 60s"变成"最坏 0.5s"，且不依赖任何系统日志行为。

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
DATA_DIR=${DATA_DIR_OVERRIDE:-/data/adb/MiBypassCharge}
PS=${SYSFS_ROOT:-}/sys/class/power_supply
LASTFILE=$DATA_DIR/.plugged
# 轮询粒度。0.5 秒：拔电沿检测从"平均 0.5s"再压到"平均 0.25s / 最坏 0.5s"，
# 这是撤通知链路里唯一还能再压的一环（hide_ui 的 content call 冷启动压不动）。
# 代价只是每秒多醒一次：plug_sig 已写全局 _sig、每轮只 4 次内建 read + 1 个 sleep fork，
# 开销依然可忽略；插着电时 daemon 持 wakelock、CPU 本来就不进 suspend，不额外费电。
WATCH_INTERVAL=${WATCH_INTERVAL:-0.5}

mkdir -p "$DATA_DIR" 2>/dev/null

# 单实例：mkdir 是原子的。光看 pid 会被复用骗到，所以还要认 /proc/<pid>/cmdline
LOCK=$DATA_DIR/.watch.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  old=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$old" ] && [ -r "/proc/$old/cmdline" ]; then
    _wc=""
    read -r _wc 2>/dev/null < "/proc/$old/cmdline"
    case "$_wc" in
      *bg-watch.sh*) exit 0 ;;
    esac
  fi
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK/pid" 2>/dev/null
# 优先级对齐 init 拉起的常驻 root 守护（-1000）。本脚本由 bg-ctl.sh 用 setsid 起，
# 会继承调用它的 su shell 的 -950，正是小米一键清理优先挑走的那一档（见 bg-supervise.sh）。
echo -1000 > "/proc/$$/oom_score_adj" 2>/dev/null
# cgroup 逃生（与 bg-supervise.sh 同款内联版）：oom 分挡得住 LMK，挡不住
# App 被划掉时的 cgroup.kill 整组连带。本脚本由 bg-ctl 直接 fork，
# 若 bg-ctl 是 WebUI 拉起的就落在管理器进程组里，必须搬回 v2 根组。
_cg=
while IFS= read -r _l; do
  case "$_l" in 0::*) _cg=${_l#0::} ;; esac
done < /proc/self/cgroup
case "$_cg" in
  */uid_*|*/pid_*)
    # 用 /proc/self/stat 的真实 pid，不用 $$（子 shell 里 $$ 指向父进程）
    read -r _mypid _rest 2>/dev/null < /proc/self/stat
    case "$_mypid" in ''|*[!0-9]*) _mypid=$$ ;; esac
    echo "$_mypid" > /sys/fs/cgroup/cgroup.procs 2>/dev/null
    ;;
esac
unset _cg _l _mypid _rest
# 坑：以前主循环里有 `logcat | while read`，管道会 fork 子 shell，子 shell 继承
# EXIT trap，它一结束就 rm -rf LOCK，把还活着的父进程的锁删了 → 下一个实例能起来 → 多实例。
# 而 POSIX 规定 $$ 在子 shell 里与父 shell 相同，所以"锁里的 pid == $$"这种校验拦不住它。
# 现在虽然已经没有管道了，这个规矩继续保留：不挂 EXIT trap，
# 进程只会因为信号退出（主循环是 while true），交给 INT/TERM/HUP 收尾；
# 万一被 SIGKILL 杀掉，锁会留下，下次启动按 pid + 命令行认出死锁主并自己重建。
release_lock() {
  [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK" 2>/dev/null
}
trap 'release_lock; exit 0' INT TERM HUP

wake_daemon() {
  P=$(cat "$DATA_DIR/daemon.pid" 2>/dev/null)
  case "$P" in ''|*[!0-9]*) return 0 ;; esac
  [ -r "/proc/$P/cmdline" ] || return 0
  _dc=""
  read -r _dc 2>/dev/null < "/proc/$P/cmdline"
  case "$_dc" in
    *bg-daemon.sh*) ;;
    *) return 0 ;;
  esac
  # 落一个待唤醒**计数**：万一下面杀不到 sleep（daemon 恰好正在跑一轮，没有子进程），
  # daemon 这一轮收尾时会看到计数变了，跳过 nap 立刻再跑一轮。
  # 用计数而不是布尔标志（v1.8.4 修复轮，用户报「短时间内插拔不灵敏」）：
  # 一次 tick 里可能有多个插拔边沿，布尔标志只能表达"有过"，中间全丢。
  # daemon 采样周期比插拔慢时（它自己看到的前后都是 PLUG=1），光靠采样永远发现不了
  # 「拔了又插」，但计数变了就能判定这轮里确实发生过边沿 → 该发通知。
  _wc=0
  read -r _wc 2>/dev/null < "$DATA_DIR/.wake"
  case "$_wc" in ''|*[!0-9]*) _wc=0 ;; esac
  echo $((_wc + 1)) > "$DATA_DIR/.wake" 2>/dev/null
  # 杀掉 nap 里那个 sleep，wait 就会立刻返回，守护马上跑一轮。
  # 为什么不用 pgrep -P：本机 toybox 的 pgrep -P 列不出子进程 —— 实测 ps 里有
  # "26556 11210 sleep 3"，`pgrep -P 11210` 返回空，一个也杀不到；
  # 为什么不用 /proc/<pid>/task/<pid>/children：这台内核（5.15.194）没开
  # CONFIG_PROC_CHILDREN，文件直接 "No such file or directory"。
  # 所以由 daemon 自己把「自己的 pid + nap 里 sleep 的 pid」写进 .sleep_pid。
  # 前半校验是为了防 PID 复用：daemon 被强杀时文件会残留旧值，
  # 那个 pid 可能已经被系统分给别的进程，照杀就是事故。
  read -r _sp _ss 2>/dev/null < "$DATA_DIR/.sleep_pid"
  if [ "$_sp" = "$P" ]; then
    case "$_ss" in
      ''|*[!0-9]*|0) ;;
      *) kill "$_ss" 2>/dev/null ;;
    esac
  fi
  # pgrep 留着兜底：换台机型/内核能列出来时不至于没路走
  for c in $(pgrep -P "$P" 2>/dev/null); do
    kill "$c" 2>/dev/null
  done
}

# 充电口签名：usb/ac/wireless/dc 四个口的 online 拼起来。
# 只看 usb/online 会漏掉无线充和部分 PD 走 ac 的机型；
# 读不到的路径 read 直接返回空串，拼出来仍是稳定签名。
#
# 结果写进全局 _sig，不用 echo + 命令替换：$(plug_sig) 每轮要多 fork 一个子 shell，
# 而本循环是 0.5 秒一轮，这笔 fork 比四次内建 read 本身还贵。
plug_sig() {
  _pu=""; _pa=""; _pw=""; _pd=""
  read -r _pu 2>/dev/null < "$PS/usb/online"
  read -r _pa 2>/dev/null < "$PS/ac/online"
  read -r _pw 2>/dev/null < "$PS/wireless/online"
  read -r _pd 2>/dev/null < "$PS/dc/online"
  _sig="${_pu:-0}:${_pa:-0}:${_pw:-0}:${_pd:-0}"
}

# 首次进来先记下当前状态，不要一启动就"以为刚插上电"
_last=$(cat "$LASTFILE" 2>/dev/null)
if [ -z "$_last" ]; then
  plug_sig
  _last=$_sig
  echo "$_last" > "$LASTFILE" 2>/dev/null
fi

while true; do
  plug_sig
  if [ "$_sig" != "$_last" ]; then
    _last=$_sig
    echo "$_last" > "$LASTFILE" 2>/dev/null
    wake_daemon
  fi
  sleep "$WATCH_INTERVAL"
done
