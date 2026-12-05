#!/system/bin/sh
# bg-tile-keep.sh — 磁贴保活
#
# 为什么需要它：
# HyperOS 的 freezer 会把"没有前台也没有常驻服务"的 App 冻起来。
# 磁贴 App 被冻住后，控制中心点磁贴的那一下要么丢、要么拖几十秒才执行，
# 用户看到的就是「点了没反应，尤其是 App 没在后台的时候」。
#
# 做法：每 20 秒看一眼磁贴 App 的进程，把它的 oom_score_adj 钉到 -900
# （等同于常驻应用，系统不会再把它当缓存进程冻掉），万一已经被冻就解冻。
# 只有一次 /proc 读取，几乎不耗电。总开关关掉时不钉，让它正常休眠。

DATA=/data/adb/MiBypassCharge
PKG=com.changxyz.mibypasscharge.tile
PIDF="$DATA/tile-keep.pid"
MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}

echo $$ > "$PIDF" 2>/dev/null

# 本脚本是整条链的自愈锚点（见下面 survive 段），优先级必须和 init 拉起的常驻守护
# 对齐到 -1000，否则它先被系统清理掉，自愈就等于不存在。
echo -1000 > "/proc/$$/oom_score_adj" 2>/dev/null

# cgroup 逃生（与 bg-supervise.sh 同款内联版）。
# 本脚本比 supervise 更需要这一步：它是整条链的自愈锚点，而且下面
# sup_alive/watch_alive 分支会 setsid 拉起 supervise 和 watch ——
# 如果自己在 App 的进程组里，拉起来的子进程会全部落进那个组，
# 那个 App 被划掉时 cgroup.kill 一次带走整条链（钉 oom 分没用）。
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

pin() {
  for p in $(pidof "$PKG" 2>/dev/null); do
    [ -d "/proc/$p" ] || continue
    _a=$(cat "/proc/$p/oom_score_adj" 2>/dev/null)
    [ "$_a" = "-900" ] || echo -900 > "/proc/$p/oom_score_adj" 2>/dev/null
    # 通配到 apps/ 和 system/ 两层：HyperOS 不同版本把 App 放在哪一层不完全固定，
    # 只扫 apps/ 时若进程其实挂在 system/uid_*/ 下，解冻会静默漏掉。
    for f in /sys/fs/cgroup/*/uid_*/pid_"$p"/cgroup.freeze; do
      [ -f "$f" ] || continue
      [ "$(cat "$f" 2>/dev/null)" = "1" ] && echo 0 > "$f" 2>/dev/null
    done
  done
}

# supervise 是否还活着。只认命令行，不信 pid 文件：
# 被杀后 pid 会残留，pid 复用后 kill -0 会误判成"活着"，自愈就永远不触发。
sup_alive() {
  for p in $(pgrep -f "bg-supervise[.]sh" 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    case "$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)" in
      *bg-supervise.sh*) return 0 ;;
    esac
  done
  return 1
}

# bg-watch 是链的另一条腿（插拔 0.5 秒唤醒），supervise 不管它，
# 清理一次就再也不会自己回来，插拔唤醒会静默退化成"等一个巡检周期"。
# 同样只认命令行。它自己有 .watch.lock 单实例保护，重复起会被自己挡掉。
watch_alive() {
  for p in $(pgrep -f "bg-watch[.]sh" 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    case "$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)" in
      *bg-watch.sh*) return 0 ;;
    esac
  done
  return 1
}

while :; do
  _en=$(sed -n 's/^ENABLED=//p' "$DATA/config.conf" 2>/dev/null | head -1)
  if [ "$_en" = "1" ]; then
    pin
    # 自愈：看住整条链的根。
    # 2026-12-03 22:45 系统清理把 bg-supervise 一起带走，它没人拉，
    # 整条链从此静默 17 小时（插着电、满电，却一条通知都没有）。
    # tile-keep 是链上唯一不依赖 daemon 的常驻进程，由它兼管 supervise 存活。
    sup_alive || {
      echo "$(date '+%m-%d %H:%M:%S') tile-keep: supervisor 不在，重新拉起整链" >> "$DATA/bypass.log" 2>/dev/null
      MODDIR="$MODDIR" setsid sh "$MODDIR/bin/bg-supervise.sh" >/dev/null 2>&1 < /dev/null &
    }
    # supervise 只管 daemon，watch 得自己看住（它有自己的 .watch.lock 单实例保护）。
    watch_alive || {
      echo "$(date '+%m-%d %H:%M:%S') tile-keep: bg-watch 不在，重新拉起" >> "$DATA/bypass.log" 2>/dev/null
      MODDIR="$MODDIR" setsid sh "$MODDIR/bin/bg-watch.sh" >/dev/null 2>&1 < /dev/null &
    }
  fi
  sleep 20
done
