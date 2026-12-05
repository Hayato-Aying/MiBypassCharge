#!/system/bin/sh
# bg-supervise.sh — 守护的看护循环
#
# 只做一件事：把 bg-daemon.sh 当"前台子进程"跑，它退出就重启。
# 守护活着的时候这个脚本在 wait，没有任何定时唤醒（比每 30 秒 pgrep 省电）。
# 单独成文件是为了让 service.sh 和 bg-ctl.sh restart 复用同一份逻辑。

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
DATA_DIR=${DATA_DIR_OVERRIDE:-/data/adb/MiBypassCharge}
mkdir -p "$DATA_DIR" 2>/dev/null

# pid 会被复用，光看 kill -0 不够，要认命令行
_is_running() {
  [ -n "$1" ] || return 1
  [ -r "/proc/$1/cmdline" ] || return 1
  _sc=""
  read -r _sc 2>/dev/null < "/proc/$1/cmdline"
  case "$_sc" in
    *bg-supervise.sh*) return 0 ;;
  esac
  return 1
}

if [ -f "$DATA_DIR/supervisor.pid" ]; then
  _old=$(cat "$DATA_DIR/supervisor.pid" 2>/dev/null)
  if [ "$_old" != "$$" ] && _is_running "$_old"; then
    exit 0
  fi
fi
echo $$ > "$DATA_DIR/supervisor.pid"

# 优先级对齐：init 拉起的常驻守护（rootd / netsig / zencore / AppOpt）全是 -1000，
# 而我们从 WebUI 的 su shell 继承的是 -950。2026-12-03 22:45 那次系统清理，
# 27 个进程里唯独把我们这一组带走，-950 是直接原因。
# 这里把自己钉到 -1000，daemon 作为子进程直接继承，不必各写一份。
echo -1000 > "/proc/$$/oom_score_adj" 2>/dev/null

# cgroup 逃生：钉 oom 只挡住 LMK 那一刀，挡不住 cgroup.kill。
# 本条链是「用户点了重启守护」时从 App 里 fork 出来的，会继承调用方的
# app 进程组；那个 App 被划掉/强停时整组 SIGKILL（oom 分再高也没用）。
# 必须在 fork daemon 之前做 —— 迁移只对当前进程生效，已存在的子进程不跟着走。
# 这里内联而不 source bg-lib.sh：supervise 是整条链的入口，零依赖才最扛造
# （lib 里若哪天出错，source 失败会把整条链一起带死）。
_cg=
while IFS= read -r _l; do
  case "$_l" in 0::*) _cg=${_l#0::} ;; esac
done < /proc/self/cgroup
case "$_cg" in
  */uid_*|*/pid_*)
    # 用 /proc/self/stat 的真实 pid，不用 $$（子 shell 里 $$ 指向父进程）
    read -r _mypid _rest 2>/dev/null < /proc/self/stat
    case "$_mypid" in ''|*[!0-9]*) _mypid=$$ ;; esac
    if echo "$_mypid" > /sys/fs/cgroup/cgroup.procs 2>/dev/null; then
      echo "$(date '+%m-%d %H:%M:%S') cgroup escape ok pid=$_mypid: $_cg -> /" \
        >> "$DATA_DIR/bypass.log" 2>/dev/null
    else
      echo "$(date '+%m-%d %H:%M:%S') cgroup escape FAILED pid=$_mypid: $_cg" \
        >> "$DATA_DIR/bypass.log" 2>/dev/null
    fi
    ;;
esac
unset _cg _l _mypid _rest

while true; do
  # daemon 可能是被 kill -9 干掉的：on_exit 没机会跑，内核里那把 mibypass_daemon 锁就没人放，
  # 整机从此进不了 suspend（比通知失效严重得多）。每次拉起前先无条件放一次，
  # daemon 自己活着会在下一轮重新拿。锁名和 bg-lib.sh 的 WAKE_NAME 保持一致。
  echo mibypass_daemon > /sys/power/wake_unlock 2>/dev/null
  MODDIR="$MODDIR" sh "$MODDIR/bin/bg-daemon.sh" >/dev/null 2>&1
  sleep 3
done
