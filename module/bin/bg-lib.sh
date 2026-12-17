#!/system/bin/sh
# bg-lib.sh — 旁路供电守护公共函数库
#
# 停充走小米充电驱动的官方位：
#   /sys/class/qcom-battery/smart_chg = 0x{电量<<16 | 标志位}
#   标志位 0x3 = 导航模式 + 生效位（安全中心「导航断充保护」用的就是这个）
# 驱动自己保持该状态（拔插都不丢），所以稳态下不需要周期重申。
#
# 省电要点（v1.5）：每一轮都别再 fork 进程
#   实测（K70 / HZ=100，N=100 次）：
#     cat 一个属性           34 ms   ← 其中 26ms 只是 exec toybox cat
#     cat 6 个属性           39 ms
#     cat battery/uevent     72 ms   ← show 全量，反而更贵
#     read < 文件（内建）     1-3 ms  ← 只走 open/read/close，不 exec
#   所以全部改成 read < file，一轮 6 个属性 ~10ms，是原来的 1/15

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
SYS=${SYSFS_ROOT:-}
DATA_DIR=${DATA_DIR_OVERRIDE:-/data/adb/MiBypassCharge}
CONF=$DATA_DIR/config.conf
# 磁贴 App 能读到的状态副本。
# /data/adb 是 0700 root-only，App 根本进不去，所以原来磁贴只能靠起 su 读状态
# —— 每次拉开控制中心都要 fork 一次 su，慢且依赖 KSU 管理器活着。
# 这里由守护把同一份 KV 复制到 App 自己的私有目录，磁贴直接读文件，0ms。
TILE_DIR=/data/data/com.changxyz.mibypasscharge.tile/files
# 同一份副本再写一份到 App 的外部私有目录：某些内核的 SELinux 策略会拦
# root 往 /data/data/<pkg> 写，外部目录基本不会被拦，两边都写最稳。
TILE_DIR_EXT=/storage/emulated/0/Android/data/com.changxyz.mibypasscharge.tile/files
BPFILE=$DATA_DIR/bp_on
LOGFILE=$DATA_DIR/bypass.log

mkdir -p "$DATA_DIR" 2>/dev/null

# ---- 节点 ----
QB=$SYS/sys/class/qcom-battery
PS=$SYS/sys/class/power_supply
SMART_CHG=$QB/smart_chg
INPUT_SUSPEND=$QB/input_suspend

DEFAULT_CONF='ENABLED=1
MODE=auto
THRESHOLD_ON=80
CHECK_INTERVAL=30
BACKEND=smartchg
SMART_MODE=3
FALLBACK=1
NOTIFY=1
HIDE_ICON=0
MANUAL_FROM='

[ -f "$CONF" ] || printf '%s\n' "$DEFAULT_CONF" > "$CONF"

load_conf() {
  . "$CONF" 2>/dev/null
  [ -z "$CHECK_INTERVAL" ] && CHECK_INTERVAL=30
  [ -z "$THRESHOLD_ON" ] && THRESHOLD_ON=80
  [ -z "$MODE" ] && MODE=auto
  [ -z "$ENABLED" ] && ENABLED=1
  [ -z "$NOTIFY" ] && NOTIFY=1
  MANUAL_FROM=${MANUAL_FROM:-}
  [ -z "$BACKEND" ] && BACKEND=smartchg
  [ -z "$SMART_MODE" ] && SMART_MODE=3
  [ -z "$FALLBACK" ] && FALLBACK=1
  [ -z "$HIDE_ICON" ] && HIDE_ICON=0
  # force_off 重新成为正式状态 —— 磁贴的"关"就是它。
  # 原来这里有一条 v1.7.2 的迁移，会把 force_off 强行改回 auto；那样磁贴关掉后
  # 一切回 auto，而 auto 在电量≥阈值时本来就该继续旁路，表现就是"关不掉"。
  # 迁移已删：force_off = 真·恢复充电，充满后由守护自动交回 auto。
  # 老配置缺 CHECK_INTERVAL 时补写回去（否则界面读不到、升级后一直用默认值）。
  # WATCH 这个键已经删掉了（插拔监听固定常开，没有开关），老配置里可能还留着
  # 一行 `WATCH=`：source 成多余变量无害，但留着脏，顺手整份重写掉。
  if ! grep -q '^CHECK_INTERVAL=' "$CONF" 2>/dev/null \
     || ! grep -q '^HIDE_ICON=' "$CONF" 2>/dev/null \
     || grep -q '^WATCH=' "$CONF" 2>/dev/null; then
    save_conf
  fi
}

save_conf() {
  {
    echo "ENABLED=$ENABLED"
    echo "MODE=$MODE"
    echo "THRESHOLD_ON=$THRESHOLD_ON"
    echo "CHECK_INTERVAL=$CHECK_INTERVAL"
    echo "BACKEND=$BACKEND"
    echo "SMART_MODE=$SMART_MODE"
    echo "FALLBACK=$FALLBACK"
    echo "NOTIFY=$NOTIFY"
    echo "HIDE_ICON=$HIDE_ICON"
    echo "MANUAL_FROM=$MANUAL_FROM"
  } > "$CONF"
}

set_key() {
  # 内部变量必须用专属名字，不能叫 k/v：sh 的函数没有 local，会污染调用者的全局变量。
  # 踩过的坑（v1.8.4）：bg-ctl.sh 的 `set MODE xxx` 先调 `set_key MANUAL_FROM ""`，
  # 那次调用把全局 k/v 改写成 "MANUAL_FROM" 和 ""，紧接着的 `set_key "$k" "$v"`
  # 于是又写了一遍 MANUAL_FROM= —— MODE 根本没被写过。
  # 表现就是 `bg-ctl.sh set MODE auto` 明明返回 OK、config.conf 里的 MODE 却一直
  # 停在上一个值，WebUI/磁贴改模式静默失效（而 set THRESHOLD_ON 正常，因为它不走那条分支）。
  _sk=$1; _sv=$2
  if grep -q "^$_sk=" "$CONF" 2>/dev/null; then
    sed -i "s|^$_sk=.*|$_sk=$_sv|" "$CONF"
  else
    echo "$_sk=$_sv" >> "$CONF"
  fi
}

# 日志：每 40 条才检查一次行数（原来每条都 wc -l，白花 fork）
LOGN=0
logi() {
  echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOGFILE" 2>/dev/null
  LOGN=$((LOGN + 1))
  [ $((LOGN % 40)) -eq 0 ] || return 0
  n=$(wc -l < "$LOGFILE" 2>/dev/null)
  if [ "${n:-0}" -gt 400 ]; then
    tail -200 "$LOGFILE" > "$LOGFILE.tmp" 2>/dev/null && mv "$LOGFILE.tmp" "$LOGFILE"
  fi
}

rd() { cat "$1" 2>/dev/null; }

# 只认数字（允许前导 -），其它一律当 0。
# 结果写进全局 _N，不要用 $(chk ...) —— 命令替换本身 fork 一次，就把 read 省下的全吃回去了。
# 另外必须用 printf：echo "-154000" 在某些 shell 里会被当成选项，吐空串。
# 注意：临时变量必须用 _cs 这种"专属"名字。以前这里用 _t，而 bg-ctl.sh 的 flip
# 也用 _t 存目标模式 —— batt_info 一跑就把 _t 改写成电流值，导致
# [ "$_t" = "force_on" ] 永远不成立，旁路开关静默失效（v1.0 的真·元凶）。
chk_set() {
  case "$1" in
    ''|-) _N=0 ;;
    -*) _cs=${1#-}
        case "$_cs" in ''|*[!0-9]*) _N=0 ;; *) _N="-$_cs" ;; esac ;;
    *[!0-9]*) _N=0 ;;
    *) _N=$1 ;;
  esac
}

# 电池目录只找一次（原来每 tick 遍历 power_supply/* 并 cat type）
find_bat() {
  if [ -n "$BAT_DIR" ] && [ -r "$BAT_DIR/uevent" ]; then return 0; fi
  BAT_DIR=""
  for d in "$PS"/*; do
    [ -r "$d/type" ] || continue
    if [ "$(rd "$d/type")" = "Battery" ]; then BAT_DIR=$d; break; fi
  done
  [ -z "$BAT_DIR" ] && BAT_DIR=$PS/battery
}

# 功率：VOL(µV) × CUR(µA) / 1e12 = W
# 设备上的 sh 是 32 位算术（实测 4119000*403000 溢出成 2099623744），
# 所以先降到 mV / mA 再乘，最大 20000×12000=2.4e8，安全。
# mV×mA = µW；0.01W = 10000µW，四舍五入到 0.01W。
# current_now 负=充电，乘 -1 后：充电为正、放电为负（和 Scene 一致）
calc_power() {
  chk_set "$VOL"; _v=$_N
  chk_set "$CUR"; _c=$_N
  _v=$(( _v / 1000 ))
  _c=$(( _c / 1000 ))
  _p=$(( _v * _c * -1 ))
  _neg=""
  if [ "$_p" -lt 0 ]; then _neg="-"; _p=$(( _p * -1 )); fi
  _q=$(( (_p + 5000) / 10000 ))
  _r=$(( _q % 100 ))
  [ "$_r" -lt 10 ] && _r="0$_r"
  POWER="$_neg$(( _q / 100 )).$_r"
}

# 全部用 shell 内建 read + 重定向，不 fork（见文件头的实测数据）
batt_info() {
  LEVEL=""; STATUS=""; CUR=""; VOL=""; TMP=""
  read -r LEVEL  2>/dev/null < "$BAT_DIR/capacity"
  read -r STATUS 2>/dev/null < "$BAT_DIR/status"
  read -r CUR    2>/dev/null < "$BAT_DIR/current_now"
  read -r VOL    2>/dev/null < "$BAT_DIR/voltage_now"
  read -r TMP    2>/dev/null < "$BAT_DIR/temp"

  chk_set "$LEVEL"; LEVEL=$_N
  STATUS=${STATUS:-Unknown}
  chk_set "$CUR"; CUR=$_N
  chk_set "$VOL"; VOL=$_N
  chk_set "$TMP"; TMP=$_N
  calc_power
}

# 停充判定：电池已不在进电
# current_now 的符号语义（本机实测）：负 = 电池在进电，正 = 电池在放电/由适配器直供。
# 以前只看绝对值 <120mA，而停住之后电流常落在 +23000 ~ +385000 这一段
# （实测日志：cur=23000 停住；cur=385000 也是停住，只是驱动还在慢慢收敛）。
# 于是明明停了却判成「没生效」→ do_on 失败 → backoff 6 轮 ≈ 半分钟没反应。
# 现在：正值一律算已停（真在充电必然是负值），负值只放过涓流级。
is_stopped() {
  case "$CUR" in
    -*) _c=${CUR#-}
        case "$_c" in ''|*[!0-9]*) return 1 ;; esac
        # 门槛必须与下面的 is_charging 对齐（300mA）：两者之间原来是空档。
        # 电量刚到阈值那一段是涓流，实测 cur 常落在 -120000 ~ -300000，
        # 以前判成「没停住」→ do_on 失败 → backoff 半分钟（IV 30s×6），
        # 用户看到的就是「到阈值了还一会充一会停，通知也半天不来」。
        [ "$_c" -lt 300000 ] ;;
    '')  return 1 ;;
    *[!0-9]*) return 1 ;;
    *)   return 0 ;;
  esac
}

# 充电判定：明显在充电
is_charging() {
  case "$CUR" in
    -*) _c=${CUR#-}; case "$_c" in ''|*[!0-9]*) return 1 ;; esac
        [ "$_c" -gt 300000 ] ;;
    *) return 1 ;;
  esac
}

# 是否插着电：内建 read，usb.online 一次 1ms，再靠 VBUS / 状态字兜底
on_charger() {
  _on=""
  read -r _on 2>/dev/null < "$PS/usb/online"
  [ "$_on" = "1" ] && return 0

  # 旁路中 usb.online 偶尔短暂为 0，但 VBUS 还在
  _uv=""
  read -r _uv 2>/dev/null < "$PS/usb/voltage_now"
  chk_set "$_uv"
  [ "$_N" -gt 4000000 ] && return 0

  # 无线充 / 其它口兜底（K70 没有，留给别的机型；文件不存在时 read 直接失败，成本极低）
  for _p in ac wireless dc; do
    _on=""
    read -r _on 2>/dev/null < "$PS/$_p/online"
    [ "$_on" = "1" ] && return 0
  done

  case "$STATUS" in
    Charging*|Full*|"Not charging") return 0 ;;
  esac
  return 1
}

# 物理插电判据：只看供电口 online 与 VBUS，不看电池状态字。
# 只给「拔电撤通知」用，不参与任何充电决策 —— 决策仍旧走 on_charger()。
# 为什么需要它：on_charger() 末尾有 STATUS 兜底，拔电之后电池状态字往往还要挂几十秒
# 才从 Charging 翻成 Discharging，那一轮 on_charger 仍返回「插着电」→ 撤通知的下降沿
# 不成立，而插拔边沿已经被 bg-watch 消费掉、不会二次唤醒 → 只能干等一个巡检周期。
# 现场（2026-12-02 用户报「消失得慢」）：慢路径 13:53:18→13:53:46 差 28 秒，
# 同一份日志里的快路径只差 2 秒，差别就在那次 tick 有没有踩中状态字兜底。
# VBUS 兜底保留（旁路中 usb.online 偶尔短暂为 0 而 VBUS 还在），只去掉状态字那一层。
plug_online() {
  _pf=0
  _po=""
  read -r _po 2>/dev/null < "$PS/usb/online"
  if [ -n "$_po" ]; then
    _pf=1
    [ "$_po" = "1" ] && return 0
  fi

  _pov=""
  read -r _pov 2>/dev/null < "$PS/usb/voltage_now"
  chk_set "$_pov"
  [ "$_N" -gt 4000000 ] && return 0

  for _pc in ac wireless dc; do
    _pol=""
    read -r _pol 2>/dev/null < "$PS/$_pc/online"
    if [ -n "$_pol" ]; then
      _pf=1
      [ "$_pol" = "1" ] && return 0
    fi
  done

  # 一个供电口都读不到（换台机型 sysfs 布局不同）：退回电池状态字判据，
  # 否则 plug_online 会恒为「未插电」，拔电沿永远不成立、通知永不撤。
  if [ "$_pf" = "0" ]; then
    on_charger && return 0
  fi
  return 1
}

# ---------------- 节点写入串行化 ----------------
# 来自开源项目 bypass-charger v10.3.5 记录的真实事故（2026-11-10）：
# 守护进程和 WebUI 同时写同一个充电节点，触发厂商充电驱动内部死锁，
# 进程卡在 D 状态、杀不掉、插电不充。所以写节点一律 flock 串行化。
# 用 -n 非阻塞：拿不到锁就放弃本次写入（下一轮再试），绝不阻塞等锁。
LOCKFILE=$DATA_DIR/.node_lock

# $1=节点 $2=值
write_node() {
  [ -z "$1" ] && return 1
  [ ! -e "$1" ] && return 1
  (
    flock -n 9 || return 1
    echo "$2" > "$1" 2>/dev/null
  ) 9>"$LOCKFILE"
}

# ---------------- smart_chg 官方停充位 ----------------

smart_present() { [ -e "$SMART_CHG" ] && [ -w "$SMART_CHG" ]; }

smart_set() {          # $1 = 停充电量
  smart_present || return 1
  v=$(printf '0x%x' $(( ($1 << 16) | SMART_MODE )) 2>/dev/null)
  [ -z "$v" ] && return 1
  write_node "$SMART_CHG" "$v" || return 1
  logi "smart_set $v (level=$1 mode=$SMART_MODE)"
  return 0
}

smart_clear() {        # 实测：只写 0 有时解不掉，必须先 0x2 再 0
  smart_present || return 1
  # 两次写之间要放锁，否则别的进程这三秒全被挡住
  _ok1=0; _ok2=0
  # write_node 用 flock -n，抢不到锁会"静默失败"（返回非 0 但没人看）。
  # 以前这里直接忽略返回值，于是并发点两下时可能留下"停充位还武装着"的状态，
  # 用户看到的就是"点了像没反应 / 关了又在充"。这里重试几次，拿不到锁就明说。
  _i=0
  while [ "$_i" -lt 6 ]; do
    write_node "$SMART_CHG" 0x2 && { _ok1=1; break; }
    _i=$((_i+1)); sleep 0.2
  done
  sleep "${CLEAR_GAP:-3}"
  _i=0
  while [ "$_i" -lt 6 ]; do
    write_node "$SMART_CHG" 0 && { _ok2=1; break; }
    _i=$((_i+1)); sleep 0.2
  done
  if [ "$_ok1" != "1" ] || [ "$_ok2" != "1" ]; then
    logi "warn: smart_clear 写节点失败 (0x2=$_ok1 0=$_ok2) 可能仍处于停充态"
    return 1
  fi
  logi "smart_clear done"
  return 0
}

# 该写多少"停充电量"：
#   auto      → THRESHOLD_ON（这时 LEVEL 已经 ≥ 阈值，写进去立刻生效）
#   force_on  → 当前电量（用户点"立即旁路"时不管阈值，马上停）
#   force_off → 当前电量。正常路径下 force_off 恒 WANT=0 不会走到这里；
#               唯一会调的是「充满到 100% 自动转旁充」，按当前电量写 100 才精确，
#               否则会跟随 THRESHOLD_ON（用户关掉阈值开关后那个值可能是 80）。
smart_target_level() {
  case "$MODE" in
    force_on|force_off) lv=$LEVEL ;;
    *)        lv=$THRESHOLD_ON ;;
  esac
  [ -z "$lv" ] && lv=80
  [ "$lv" -lt 20 ] 2>/dev/null && lv=20
  [ "$lv" -gt 100 ] 2>/dev/null && lv=100
  echo "$lv"
}

suspend_present() { [ -e "$INPUT_SUSPEND" ] && [ -w "$INPUT_SUSPEND" ]; }

suspend_on() {
  suspend_present || return 1
  write_node "$INPUT_SUSPEND" 1 || return 1
  logi "input_suspend=1 (断充兜底)"
  return 0
}

suspend_off() {
  suspend_present || return 0
  write_node "$INPUT_SUSPEND" 0 2>/dev/null
  return 0
}

# 立即旁路：把「停充电量」写成当前电量，驱动立刻停充。
# 实测（K70 / HyperOS2）：任何电量值都能生效，没有 80% 下限这回事，
# 所以这里就写当前电量，不做任何钳制。
bypass_on_now() {
  _lv=$LEVEL
  [ -z "$_lv" ] && _lv=80
  [ "$_lv" -lt 20 ] 2>/dev/null && _lv=20
  [ "$_lv" -gt 100 ] 2>/dev/null && _lv=100
  smart_set "$_lv" >/dev/null 2>&1
  write_bp 1
  # 同步本进程的记账值：调用方（bg-ctl）随后要用 print_state 写磁贴副本，
  # 只写文件不改变量的话，副本里会留着上一次的 BP —— 磁贴就会显示成
  # "总开关已关 / 已恢复正常充电，但磁贴还是旁路开启"。
  BP=1
  return 0
}

# 取消旁路：两条通道都要松，残留会导致「插着电却当没插电」。
bypass_off_now() {
  suspend_off
  smart_clear >/dev/null 2>&1
  write_bp 0
  BP=0          # 同上：让调用方写出的状态副本和真实记账一致
  return 0
}

read_bp() { if [ -f "$BPFILE" ]; then cat "$BPFILE" 2>/dev/null; else echo 0; fi; }
write_bp() { echo "$1" > "$BPFILE" 2>/dev/null; }

# 守护是否活着：不能只看 kill -0（pid 会被复用），要认 /proc/<pid>/cmdline
daemon_alive() {
  [ -f "$DATA_DIR/daemon.pid" ] || return 1
  _d=$(cat "$DATA_DIR/daemon.pid" 2>/dev/null)
  [ -n "$_d" ] || return 1
  [ -r "/proc/$_d/cmdline" ] || return 1
  _dc=""
  read -r _dc 2>/dev/null < "/proc/$_d/cmdline"
  case "$_dc" in
    *bg-daemon.sh*) return 0 ;;
  esac
  return 1
}

# 输出状态 KV 到 stdout（WebUI 的 status 直接用它，拿到的是实时值，不是旧文件）
print_state() {
  echo "LEVEL=$LEVEL"
  echo "STATUS=$STATUS"
  echo "CUR=$CUR"
  echo "VOL=$VOL"
  echo "TMP=$TMP"
  echo "POWER=$POWER"
  echo "BP=$BP"
  echo "MODE=$MODE"
  echo "ENABLED=$ENABLED"
  echo "ON_CHARGER=$ONCH"
  echo "BACKEND=$BACKEND"
  [ "$1" = "ts" ] && echo "TS=$(date +%s)"
  return 0
}

# 状态变化时立刻刷磁贴副本 —— 磁贴要即时反映"旁路开了/关了"，等下一个
# 定时轮次会慢半分钟。电流/电压/温度不参与比较：它们一直在抖，参与就是每轮都刷。
# 但"停没停"(|CUR|<120mA)必须参与：磁贴的旁充判据和 WebUI 一样是 BP=1 且电流≈0，
# 只比 LEVEL/STATUS 的话，补电结束电流归零那一刻副本不刷新，磁贴会一直停在"补电中"。
# 比的是布尔而不是电流原值：布尔不变 ⇒ 副本里那个旧 CUR 与新 CUR 同在阈值的同一侧，
# 两边判出来的结果必然相同，所以不会因此每轮都写盘。空值/非数字按 0 算，与 WebUI 一致。
STATE_SIG=""
save_state() {
  case "$CUR" in
    ''|*[!0-9-]*) _stop=1 ;;
    *) if [ "${CUR#-}" -lt 120000 ]; then _stop=1; else _stop=0; fi ;;
  esac
  _sig="$LEVEL|$STATUS|$BP|$MODE|$ENABLED|$ONCH|$BACKEND|$_stop"
  [ "$_sig" = "$STATE_SIG" ] && return 0
  STATE_SIG=$_sig
  write_tile_state
}

# 给磁贴 App 写状态副本。目录是 App 的私有 files 目录，root 写进去后
# 644 权限 App 就能直接读；文件不存在/App 没装时静默跳过。
write_tile_state() {
  _kv=$(print_state ts)
  for _d in "$TILE_DIR" "$TILE_DIR_EXT"; do
    [ -d "$_d" ] || continue
    echo "$_kv" > "$_d/state" 2>/dev/null || continue
    chmod 644 "$_d/state" 2>/dev/null
    restorecon "$_d/state" >/dev/null 2>&1
  done
  return 0
}

# 通知改由磁贴 App 自己发：这样通知归 App，带 App 图标，点一下还能直接开面板。
# 为什么不用 shell 的 `cmd notification post`：那条路发出来的通知归 com.android.shell，
# 小图标只能是系统那套灰图，而且部分 ROM（实测 Android 16 / HyperOS 3）上会被静默丢弃。
# App 没装时退回原来那条，行为与旧版一致。
NOTIFY_PKG=com.changxyz.mibypasscharge.tile

# ---- 桌面图标 ----
# 隐藏桌面图标 = 禁掉 LAUNCHER 那个 activity-alias（AndroidManifest 里 .Launcher）。
# 绝对不能改成禁 MainActivity：磁贴长按的设置页就是它，禁了用户再没有入口改回来。
# provider / TileService 都不受组件禁用影响，所以通知和磁贴照常工作。
# 开机早期 pm 会失败（PackageManager 还没就绪），因此重试几次；
# 本函数幂等，多调几次没有副作用。App 没装时直接跳过。
apply_icon() {
  pm list packages 2>/dev/null | grep -qx "package:$NOTIFY_PKG" || return 0
  # 组件名必须写全（pkg/pkg.Launcher）。用 `<pkg>/.Launcher` 这种简写时 pm 不报错，
  # 但只回 "new state: default" —— 等于什么都没做，图标照旧。2026-12-06 实测踩到。
  #
  # 而且只能用 `pm disable` / `pm enable`，**不能用 `disable-user --user 0`**：
  # 后者对 activity-alias 这个组件不生效（它只回显当前状态，比如在 enabled 时
  # 也回 "new state: enabled"），看上去成功、实际图标没变。同样是 2026-12-06 实测。
  _comp="$NOTIFY_PKG/${NOTIFY_PKG}.Launcher"
  case "$HIDE_ICON" in 1) _ai=disable ;; *) _ai=enable ;; esac
  _ic=0
  while [ "$_ic" -lt 3 ]; do
    pm "$_ai" "$_comp" >/dev/null 2>&1 && return 0
    _ic=$((_ic + 1))
    [ "$_ic" -lt 3 ] && sleep 2
  done
  logi "apply_icon: pm $_ai 失败（HIDE_ICON=$HIDE_ICON）"
  return 1
}

notify_via_app() {
  # shell → App 唯一可靠的一条路是 ContentProvider（App 里对应 NotifyProvider）：
  #   content call --uri content://<pkg>.notify --method notify --arg "<文案>"
  # 因为 provider 调用必须同步返回 Bundle，AMS 为了拿到返回值只能真正把进程拉起来、
  # 把 call() 执行完，完全不受「后台启动 Service/Activity」那套限制。
  #
  # 另外两条路都在 Redmi K70 / Android 16 / HyperOS 3 上实测废掉：
  #   ① am broadcast：AMS 记 `DELIVERED ... terminal +44ms`、进程也确实被冷启动，
  #      但 onReceive 不执行，dumpsys notification 里查不到任何 NotificationRecord；
  #      连发 6 次、重启 logd 都救不回来，只出现过 1 次不可复现的偶发成功。
  #   ② am start-service：App 不在前台时必拒（Error: app is in background uid ... CEM ... procs:0）。
  #
  # 成败如实返回给 notify()：输出里带 ok=true 才算发成功，否则回落 shell 通道。
  # 实测连 am force-stop 之后都能一次成功（冷启动 + post 通知 + 返回 ok=true）。
  #
  # 第二个参数是通知切换按钮的类型（v1.8.4 起）：
  #   on  → method notify_on，按钮「立即旁路」（当前在充电时用）
  #   off → method notify_off，按钮「恢复正常充电」（当前已停充时用）
  #   其它/空 → method notify，不带按钮
  # 用 method 而不是 --extra 传类型，理由见 NotifyProvider 的注释。
  case "$2" in
    on)  _nmeth=notify_on ;;
    off) _nmeth=notify_off ;;
    *)   _nmeth=notify ;;
  esac
  # 失败原因要能被上层记进日志：写进全局 _NVR，别用命令替换接（那会再 fork 一次）。
  _NVR=$(content call --uri "content://$NOTIFY_PKG.notify" --method "$_nmeth" \
           --arg "$1" 2>&1)
  case "$_NVR" in
    *ok=true*) return 0 ;;
    # 一点输出都没有：既不是成功也不是失败，是「不知道」（见 notify() 里的处理）。
    '')        return 2 ;;
  esac
  return 1
}

# 通知到底在不在通知栏里 —— 只在 App 通道「无输出」这种不确定的情况下才调。
#
# 为什么要它：provider 的 call() 是**同步执行完 NotifyReceiver.handle() 才返回 Bundle**
# 的，所以「content 一点输出都没有」只说明 content 这个进程没拿到返回值
# （Binder 超时 / App 被 freezer 冻住），通知本身往往已经落到通知栏了。
# 这时候若按失败回落 shell 通道，用户就看到两条：App 一条 + com.android.shell 一条，
# 后者本机还撤不掉（见 hide_ui）。2026-12-17 用户报「不光 app 通知，shell 也通知了」
# 就是这条路径，日志里对应这一对：
#   notify: App 通道失败 retry (content 无输出（App 可能被冻结）)
#   notify: App 通道两次都失败，回落 shell（本条无按钮）
#
# 判据用文案而不是 id：通知 id 固定 19778 且同 id 覆盖，光看「有这条通知」
# 分不清是这次刚发的还是上一轮的残留。
# 代价约 200~270ms，只在异常路径上付；正常路径 content 一次就回 ok=true，不查。
ntf_present() {
  dumpsys notification --noredact 2>/dev/null \
    | grep -qF "android.text=String ($1)"
}

# shell 通道：不依赖 App 进程，任何时候都发得出去。
# 两个坑：① root（uid 0）直接 cmd notification post 会被 HyperOS 静默丢弃，要降到 shell(2000)；
#        ② 这条通知归 com.android.shell，图标是系统灰图，而且当前 ROM 的 cmd notification
#           没有 cancel 子命令，撤不干净 —— 只当兜底，能用 App 通道就不走它。
SHELL_NTF_KEY='0|com.android.shell|2020|mibypasscharge|2000'

notify_shell() {
  # post 之前必须先 unsnooze 自己这个 key，否则会「静默一整天」：
  # 本机 cmd notification 没有 cancel 子命令，hide_ui() 只能拿 snooze 当"撤回"用，
  # 而 snooze 是按 key 屏蔽*未来*通知，不是只藏那一条。shell 通道所有消息共用同一个
  # tag，key 因此是固定的 —— 只要拔过一次电（触发 hide_ui），之后 24 小时里 shell
  # 通道发的每一条都会被系统吞掉。App 不在进程里时正好全走这条路，用户看到的就是
  # 「熄屏到阈值还是没通知」。
  if [ "$(id -u)" = "0" ]; then
    su 2000 -c "cmd notification unsnooze '$SHELL_NTF_KEY' >/dev/null 2>&1; cmd notification post -S bigtext -t MiBypassCharge mibypasscharge '$1'" >/dev/null 2>&1
  else
    cmd notification unsnooze "$SHELL_NTF_KEY" >/dev/null 2>&1
    cmd notification post -S bigtext -t MiBypassCharge mibypasscharge "$1" >/dev/null 2>&1
  fi
}

# App 装没装看包目录，别看 TILE_DIR —— 那个是守护写状态副本的地方，
# 副本要等第一次写成功才存在，拿它当「App 已安装」会误判成没装。
tile_installed() {
  [ -d "/data/data/$NOTIFY_PKG" ] || [ -d "/storage/emulated/0/Android/data/$NOTIFY_PKG" ]
}

notify() {
  [ "$NOTIFY" = "1" ] || return 0
  # App 装了就直接走 provider：content call 会冷启动进程，不要求进程已经活着，
  # 所以这里不需要先看 pidof。发不成功（没装 / 旧版 App 没有 provider / 被拒）
  # 一律落 shell 通道兜底 —— 通知发不出去比"图标丑一点"严重得多。
  #
  # $2 = 切换按钮类型（on/off/空），只有 App 通道支持；
  # shell 通道的 cmd notification post 没法挂按钮，兜底时自然就没有按钮。
  #
  # v1.8.4 补：provider 是间歇性失败（实测手动调用 100% ok，但守护链偶发回落），
  # 而原实现失败即静默降级 —— 用户看到的就是"插拔几次后通知变成 shell 的、没按钮"，
  # 且日志里一个字都没有，无从定位。现在两件事：
  #   ①失败先重试一次（provider 冷启动/刚被 force-stop 时偶发超时，重试基本能过）；
  #   ②仍然失败才落 shell 通道，并把真实报错写进日志。
  if tile_installed; then
    if notify_via_app "$1" "$2"; then
      return 0
    fi
    # $_NVR 为空是重要信号，不要让它显示成一对空括号：
    # content 一点输出都没有就返回，通常意味着 App 进程被 freezer 冻住、
    # Binder 调用卡到超时（实测 oom 从 -900 掉回 905 时就是这个现象，
    # 根因是 bg-tile-keep.sh 的 pidof 认不到进程、保活失效）。
    _why=$_NVR
    [ -n "$_why" ] || _why="content 无输出（App 可能被冻结）"
    # 先核实通知是不是其实已经进通知栏了（见 ntf_present 的注释）：
    # 已经在，就既不用重试也不用回落 —— 重试会再发一次、回落会多一条 shell 的。
    if ntf_present "$1"; then
      logi "notify: App 通道无回执但通知已在栏内，不重试不回落 ($_why)"
      return 0
    fi
    logi "notify: App 通道失败 retry ($_why)"
    if notify_via_app "$1" "$2"; then
      logi "notify: App 通道重试成功"
      return 0
    fi
    _why2=$_NVR
    [ -n "$_why2" ] || _why2="content 无输出（App 可能被冻结）"
    # 重试同样可能「发到了但没回执」，回落前再确认一次。
    if ntf_present "$1"; then
      logi "notify: App 通道重试无回执但通知已在栏内，不回落 ($_why2)"
      return 0
    fi
    logi "notify: App 通道两次都失败，回落 shell（本条无按钮）($_why2)"
  else
    logi "notify: 磁贴 App 未安装，直接走 shell 通道（无按钮）"
  fi
  notify_shell "$1"
}

# 没有壳 App 了，这里只做"纯文本通知"。NOTIFY 门控在 notify() 里做，这里不重复判。
# $2 = 切换按钮类型（on/off/空），透传给 notify()。
push_ui() {
  notify "$1" "$2"
}

hide_ui() {
  # App 那条和旧版 shell 那条都收掉，升级过来的残留也一并清掉。
  # 撤通知同样走 provider（content call --method cancel）：它和 notify 一条路，
  # 进程不在也能冷启动，实测一次就撤干净（撤后 dumpsys 里该包通知数归 0）。
  if tile_installed; then
    content call --uri "content://$NOTIFY_PKG.notify" --method cancel >/dev/null 2>&1
  fi
  # 这里原本还有一条 `cmd notification cancel mibypasscharge`，已删：
  # 本机 cmd notification 根本没有 cancel 子命令（Android 16），它 100% 失败，
  # 纯白花一次 fork —— 拔电清通知本来就在拼毫秒。
  #
  # shell 通道那条在本机撤不掉（没有 cancel 子命令），只能按 key 放进
  # snooze 让状态栏立刻消失。注意 snooze 屏蔽的是"这个 key 的未来通知"，所以 notify_shell()
  # 每次 post 前都会把它 unsnooze 回来，否则拔一次电就会静默一整天。
  # key 里的 | 必须再套一层引号 —— su -c 后面这串还要过一遍 sh，不然会被当成管道拆掉。
  #
  # 必须放后台且 setsid 脱离进程组：这一条是 hide_ui 里唯一还要 fork 一个 su 的动作
  # （su 本身就要几十到几百毫秒），而它只是在撤一条兜底通道的通知，调用方
  # （守护主循环 / bg-ctl hide）完全不需要等它。以前同步等，拔电那一下通知要晚这么久
  # 才从状态栏消失。setsid 不能省：bg-ctl 由 WebUI exec 拉起，它一退出就会把
  # 自己 fork 的后台进程一起清掉（见 bg-ctl.sh 里 start 那段的老坑）。
  setsid su 2000 -c "cmd notification snooze --for 86400000 '$SHELL_NTF_KEY'" \
    >/dev/null 2>&1 < /dev/null &
}

# ---------------- 熄屏保活 ----------------
# 熄屏后内核会进 suspend，root shell 里的 sleep 跟着停表 —— 守护就"不走了"：
# 到阈值不停充、也不发通知（用户 2026 报的「熄屏时充到设定值也不通知、不会自动停」）。
# 这台机的内核 abstract wakelock 可用（/sys/power/wake_lock 可写，写名字即持锁），
# 所以插电期间持一把锁让 CPU 不进 suspend；拔电立刻释放，不影响平时待机。
WAKE_NAME=mibypass_daemon
WAKE_ON=0

wakelock_on() {
  [ "$WAKE_ON" = "1" ] && return 0
  [ -w /sys/power/wake_lock ] || return 1
  echo "$WAKE_NAME" > /sys/power/wake_lock 2>/dev/null || return 1
  WAKE_ON=1
  return 0
}

wakelock_off() {
  [ "$WAKE_ON" = "1" ] || return 0
  echo "$WAKE_NAME" > /sys/power/wake_unlock 2>/dev/null
  WAKE_ON=0
  return 0
}

# ---------------- cgroup 逃生 ----------------
# 抗杀有两条互相独立的维度，钉 oom_score_adj 只管住其中一条。
#
# 另一条是进程组：从 WebUI(ksu.exec) 或终端 su 拉起的进程，会继承调用者的
# app 进程组 `/<层>/uid_<uid>/pid_<pid>`。用户划掉 / force-stop 那个 App 时，
# Android 对那个目录写 `cgroup.kill`，整个组一起 SIGKILL —— 与 PPid=1、
# oom_score_adj=-1000、SELinux 上下文全都无关，trap 也一个都来不及跑。
# 所以「抗杀指标全拉满还是被杀」的根因就在这里。
#
# 判据只有一条：/proc/<pid>/cgroup 的 v2 那行（0::）是 `/` 就安全，
# 含 uid_ / pid_ 就危险。开机由 service.sh 拉起的链本来就在 `/`，
# 函数直接返回；只有「用户点了重启守护」这类从 App 里拉起的才会需要搬。
#
# 搬法是把自己 pid 写进 v2 根组的 cgroup.procs，之后 fork 的子进程全部继承。
# 本机 cgroup v2 只挂了进程组控制器（内存/CPU 在 v1 的 /dev/memcg、/dev/cpuctl，
# 是独立挂载），迁移不影响内存记账与调度。实测 2026-12-05：
#   写前 0::/system/uid_0/pid_4197 → 写后 0::/ ，且 memory/cpu 那几行原样不动。
#
# 默认静默：bg-ctl 被 WebUI 每 3 秒轮询一次 status，每次都写日志会把
# bypass.log 刷满、还多一次 flash 写。只有真正拉起常驻链的入口传 loud。
# 失败一律记日志，不管 loud 与否（失败了就是下一次清理还会被杀）。
cg_escape() {
  [ -w /sys/fs/cgroup/cgroup.procs ] || return 0
  _cg=
  while IFS= read -r _line; do
    case "$_line" in 0::*) _cg=${_line#0::} ;; esac
  done < /proc/self/cgroup
  case "$_cg" in
    */uid_*|*/pid_*) : ;;        # 在某个 app 进程组里，需要搬
    *) return 0 ;;               # 已经在根组，什么都不做
  esac
  # 必须用 /proc/self/stat 取真实 pid，不能用 $$：
  # POSIX 规定 $$ 在子 shell 里与父 shell 相同，调用方若用 ( ) / $( ) 包了本函数，
  # 写 $$ 就等于搬父进程、自己原地不动（实测 2026-12-05：
  # 子 shell 里 $$=2683 而 /proc/self/stat 是 2686，按 $$ 写时 cgroup 没变）。
  read -r _mypid _rest 2>/dev/null < /proc/self/stat
  case "$_mypid" in ''|*[!0-9]*) _mypid=$$ ;; esac
  if echo "$_mypid" > /sys/fs/cgroup/cgroup.procs 2>/dev/null; then
    [ -n "${1:-}" ] && logi "cgroup escape ok pid=$_mypid: $_cg -> /"
  else
    logi "cgroup escape FAILED pid=$_mypid: $_cg"
    return 1
  fi
  return 0
}

# 磁贴保活：HyperOS 的 freezer 会冻住没有前台也没有常驻服务的 App。
# 冻住之后控制中心点磁贴的那一下就丢了（或者拖几十秒才执行）——
# 用户看到的就是「点了没反应，尤其是 App 没在后台的时候」。
tile_keep_pids() {
  for p in $(pgrep -f "bg-tile-keep[.]sh" 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    _kc=""
    read -r _kc 2>/dev/null < "/proc/$p/cmdline"
    case "$_kc" in
      *bg-tile-keep.sh*) echo "$p" ;;
    esac
  done
}

tile_keep_start() {
  [ -n "$(tile_keep_pids)" ] && return 0
  setsid sh "$MODDIR/bin/bg-tile-keep.sh" >/dev/null 2>&1 < /dev/null &
}

tile_keep_stop() {
  for p in $(tile_keep_pids); do kill "$p" 2>/dev/null; done
  i=0
  while [ "$i" -lt 10 ]; do
    [ -z "$(tile_keep_pids)" ] && break
    sleep 0.2
    i=$((i + 1))
  done
  for p in $(tile_keep_pids); do kill -9 "$p" 2>/dev/null; done
  rm -f "$DATA_DIR/tile-keep.pid" 2>/dev/null
}
