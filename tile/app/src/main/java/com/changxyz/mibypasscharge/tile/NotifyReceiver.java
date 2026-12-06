package com.changxyz.mibypasscharge.tile;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.res.Configuration;
import android.content.res.Resources;
import android.os.Build;
import android.util.Log;
import android.widget.RemoteViews;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStreamReader;
import java.util.concurrent.TimeUnit;

/**
 * 充电提醒的发射器。
 *
 * 为什么不让 shell 直接 `cmd notification post`：那条路发出的通知归属 com.android.shell，
 * 在部分 ROM（实测 Android 16 / HyperOS 3）上以 root uid 调用会被系统静默丢弃；而且
 * 小图标只能是系统那套灰图，看着不像本模块。改成由本 App 发，通知自动带 App 图标，
 * 点一下还能直接打开面板。
 *
 * 触发方式：守护进程（root）用 ContentProvider 的 `content call` 调用
 * NotifyProvider，再由它把 Intent 交到 {@link #handle}。
 * （`am broadcast` 与 `am start-service` 在本机实测都不可用，详见 NotifyProvider 的类注释。）
 *
 * 本类自身的 onReceive 现在只服务一种场景：**通知上的切换按钮被点击**。
 * 那条链路走 PendingIntent + NotificationManagerService 的 allowlist，
 * 与「后台 App 收不到广播」是两回事，实测可靠。
 *
 * 只用 getIdentifier 取图标，不引用 R 类 —— build-app.sh 是 aapt2 手工链，没生成 R.java，
 * 这样不用改构建脚本也不会编译失败。
 *
 * v1.8.4 起通知带一个切换按钮（见下面 BTN_* 与 handleToggle）：
 *   当前在充电 → 按钮「立即旁路」  → 点它 flip on
 *   当前已停充 → 按钮「恢复充电」  → 点它 flip cancel
 * 统一规则是「按钮永远表示切到当前没做的那个动作」，所以不用为每种文案单独设计。
 */
public class NotifyReceiver extends BroadcastReceiver {

    public static final String ACTION = "com.changxyz.mibypasscharge.tile.NOTIFY";
    /** 通知按钮点下去时发来的 action（PendingIntent 指向本 Receiver 自己）。 */
    public static final String ACTION_TOGGLE = "com.changxyz.mibypasscharge.tile.TOGGLE";

    public static final String EXTRA_TEXT = "text";
    /** 撤通知用：NotifyProvider 收到 method=cancel 时置位，走 handle() 里的取消分支。 */
    public static final String EXTRA_CANCEL = "cancel";
    /**
     * 通知按钮的含义，由 shell 侧在发通知时给定：
     *   "on"     → 按钮「立即旁路」，点它 flip on
     *   "cancel" → 按钮「恢复正常充电」，点它 flip cancel
     * 不给 / 其它值 → 这条通知不带按钮。
     */
    public static final String EXTRA_ACT = "act";

    private static final String TAG = "BypassNotify";
    /**
     * 渠道 id 从 bypass_charge 改到 bypass_charge_v2（v1.8.4），再改到 v3（同日第二轮）。
     *
     * 为什么必须换 id：**NotificationChannel 一旦创建，importance 就锁死了**，
     * 之后代码里再怎么 createNotificationChannel 都改不动它 —— 只有用户能在系统设置里改。
     *
     * 第一次：本机实测旧渠道 `bypass_charge` 的 mImportance=4（IMPORTANCE_HIGH），
     * 所以它一直在弹 heads-up 悬浮横幅，用户在 2026-12-05 反馈「悬浮窗通知太大」。
     * 换成 v2 后实测**又被系统锁成 4**（dumpsys 里 mImportance=4 / mOriginalImp=2，
     * 说明系统按 mOriginalImp=2 记录了我们请求的值，但把生效值提到了 4）——
     * 这是 HyperOS 对"充电类"通知的策略提级，不是我们写错。
     * 所以再换 v3，并把 v2 一并删掉。若 v3 仍被提到 4，说明这台 ROM 对该 uid 的
     * 通知强制 HIGH，代码层无解，只能由用户在系统设置里手动降级。
     */
    private static final String CHANNEL_ID = "bypass_charge_v3";
    private static final String CHANNEL_ID_OLD = "bypass_charge";
    private static final String CHANNEL_ID_V2 = "bypass_charge_v2";

    /**
     * 渠道只初始化一次。删除旧渠道 + 建新渠道要三次 Binder IPC，
     * 而守护链每次状态变化都会发通知，没必要每条都重跑一遍。
     * 进程重启后归零、会重做一次，createNotificationChannel 本身幂等。
     */
    private static volatile boolean sChannelReady = false;
    private static final String CHANNEL_NAME = "旁路供电";
    /** 固定 id：新提醒覆盖旧提醒，和原来 shell 那条共用一个 tag 的行为一致。 */
    private static final int NOTI_ID = 0x4D42;

    /** 按钮三态。数值只在本类内部使用，不要写进配置文件。 */
    private static final int BTN_NONE = 0;
    private static final int BTN_STOP = 1;    // 当前在充电 → 「立即旁路」
    private static final int BTN_RESUME = 2;  // 当前已停充 → 「恢复正常充电」

    /**
     * 和 BypassTile 同一套：先找 modules 再找 modules_update，
     * 模块没装就直接报错退出，绝不空跑。
     */
    private static final String RESOLVE =
            "P=/data/adb/modules/MiBypassCharge/bin/bg-ctl.sh; " +
            "[ -f \"$P\" ] || P=/data/adb/modules_update/MiBypassCharge/bin/bg-ctl.sh; " +
            "[ -f \"$P\" ] || { echo 'ERR|未安装 MiBypassCharge 模块'; exit 0; }; ";

    @Override
    public void onReceive(Context ctx, Intent intent) {
        if (intent != null && ACTION_TOGGLE.equals(intent.getAction())) {
            handleToggle(ctx, intent, goAsync());
            return;
        }
        handle(ctx, intent);
    }

    /**
     * 发通知 / 撤通知的唯一入口，由 NotifyProvider 调用。
     *
     * 返回 true 表示已交给系统。注意：不要在这里读回 getActiveNotifications() 做二次校验，
     * notify() 的投递是异步的（provider 冷启动 / 首次建渠道时尤其慢），刚发完就读活动列表
     * 常常读不到，于是这里误判成失败 → 守护回落 shell 通道 → 一次事件两条通知
     * （一条归 App、一条归 com.android.shell），而且 shell 那条在本机撤不干净会越积越多。
     * 这条误判路径实测比"偶发发不出去"糟糕得多，故不校验。
     */
    public static boolean handle(Context ctx, Intent intent) {
        if (ctx == null || intent == null) return false;
        if (intent.getBooleanExtra(EXTRA_CANCEL, false)) {
            try {
                NotificationManager nm =
                        (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
                if (nm == null) return false;
                nm.cancel(NOTI_ID);
                return true;
            } catch (Throwable t) {
                Log.w(TAG, "cancel failed: " + t);
                return false;
            }
        }
        String text = intent.getStringExtra(EXTRA_TEXT);
        if (text == null) text = intent.getStringExtra("message");
        if (text == null || text.trim().isEmpty()) return false;
        try {
            return post(ctx, text.trim(), buttonOf(intent.getStringExtra(EXTRA_ACT)));
        } catch (Throwable t) {
            // 通知发不出去绝不能把广播进程带崩
            Log.w(TAG, "post failed: " + t);
            return false;
        }
    }

    private static int buttonOf(String act) {
        if ("on".equals(act)) return BTN_STOP;
        if ("cancel".equals(act)) return BTN_RESUME;
        return BTN_NONE;
    }

    /** 返回值只表示"没抛异常"，provider 已不再据此判断成败（见 NotifyProvider.call）。 */
    private static boolean post(Context ctx, String text, int btn) {
        NotificationManager nm =
                (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm == null) return false;

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !sChannelReady) {
            // 旧渠道 importance 被锁在 HIGH（见 CHANNEL_ID 那段注释），删掉它们，
            // 免得系统设置里留一串"旁路供电"还能弹横幅。
            // 只在进程内第一次发通知时做一次：这三个调用是 Binder IPC，
            // 没必要每发一条通知就重跑一遍（守护链每条通知都走这里）。
            // 进程重启后标志归零、会再执行一次，都是幂等操作。
            try { nm.deleteNotificationChannel(CHANNEL_ID_OLD); } catch (Throwable ignored) {}
            try { nm.deleteNotificationChannel(CHANNEL_ID_V2); } catch (Throwable ignored) {}
            NotificationChannel ch = new NotificationChannel(
                    CHANNEL_ID, CHANNEL_NAME, NotificationManager.IMPORTANCE_LOW);
            // 充电提醒是"看一眼就行"的信息，不响不震不挂角标、不弹悬浮横幅
            ch.setShowBadge(false);
            ch.enableVibration(false);
            ch.setSound(null, null);
            ch.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
            // IMPORTANCE_LOW 本身就不弹 heads-up；这三行是双保险（防止被系统策略提级）
            ch.setBypassDnd(false);
            nm.createNotificationChannel(ch);
            sChannelReady = true;
        }

        Notification.Builder b = (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                ? new Notification.Builder(ctx, CHANNEL_ID)
                : new Notification.Builder(ctx);
        // 不再用 BigTextStyle：文案最长也就「已到阈值 60%，转旁路充电」十几个字，
        // 单行放得下。BigTextStyle 会让卡片预留展开空间、折叠态也显得更高，
        // 用户 2026-12-05 反馈「通知太大」，去掉它最直接。
        b.setContentTitle(CHANNEL_NAME)
                .setContentText(text)
                .setAutoCancel(true)
                .setShowWhen(true)
                .setWhen(System.currentTimeMillis());
        int icon = smallIcon(ctx);
        if (icon != 0) b.setSmallIcon(icon);
        // 低版本没有渠道静音，逐个通知关掉声音振动
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            b.setDefaults(0);
        }

        int flags = PendingIntent.FLAG_UPDATE_CURRENT;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            flags |= PendingIntent.FLAG_IMMUTABLE;
        }

        // 点通知本体：打开面板。requestCode 固定 0，和按钮那两个错开。
        try {
            Intent open = new Intent(ctx, MainActivity.class);
            open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            b.setContentIntent(PendingIntent.getActivity(ctx, 0, open, flags));
        } catch (Throwable ignored) {
            // 没有 PendingIntent 也照样把通知发出去
        }

        // 切换按钮的 PendingIntent。requestCode 必须按语义分开（1/2），否则
        // FLAG_UPDATE_CURRENT 会让两个 extra 不同的 PendingIntent 互相覆盖，
        // 出现"点哪个都做同一件事"。
        PendingIntent btnPi = null;
        String btnLabel = null;
        if (btn != BTN_NONE) {
            try {
                Intent t = new Intent(ctx, NotifyReceiver.class);
                t.setAction(ACTION_TOGGLE);
                t.putExtra(EXTRA_ACT, btn == BTN_STOP ? "on" : "cancel");
                int rc = (btn == BTN_STOP) ? 1 : 2;
                btnPi = PendingIntent.getBroadcast(ctx, rc, t, flags);
                // 按钮文案压到 4 个字：通知卡片宽度有限，长标签会把按钮撑满整行、
                // 看着更"大"（用户 2026-12-05 反馈）。语义不变。
                btnLabel = (btn == BTN_STOP) ? "立即旁路" : "恢复充电";
            } catch (Throwable t) {
                Log.w(TAG, "toggle PendingIntent failed: " + t);
            }
        }

        // ---- 自定义布局：按钮放右侧、和文案同一排 ----
        // 用户 2026-12-05 明确要求「按钮放在右边与通知一排」。系统默认布局的
        // action 按钮永远在正文下方单独一排，无论怎么调 addAction 都改不了，
        // 只有 setCustomContentView 自绘才能做到。
        // 自绘的代价：深浅色要自己照顾 —— 下拉卡片固定白字、悬浮窗跟随
        // 系统深浅色，颜色一律由代码显式 setTextColor（见下方 buildRv 说明）。
        int ridLayout = ctx.getResources().getIdentifier("noti_custom", "layout", ctx.getPackageName());
        int ridIcon   = ctx.getResources().getIdentifier("noti_icon", "id", ctx.getPackageName());
        int ridTitle  = ctx.getResources().getIdentifier("noti_title", "id", ctx.getPackageName());
        int ridText   = ctx.getResources().getIdentifier("noti_text", "id", ctx.getPackageName());
        int ridBtn    = ctx.getResources().getIdentifier("noti_btn", "id", ctx.getPackageName());
        int ridIconImg = ctx.getResources().getIdentifier("noti_icon", "drawable", ctx.getPackageName());

        if (ridLayout != 0) {
            try {
                // 颜色规则（用户 2026-12-05 定稿）：
                //   下拉卡片：**固定白字**，不跟随深浅色 —— 用户原话
                //   「状态栏的通知字体不变，一直都是白色的」；
                //   悬浮窗：跟随系统（深色白字、浅色黑字）。悬浮窗原来传 0
                //   指望 XML 里 ?android:attr/textColorPrimary 由 SystemUI
                //   按主题解析，真机实测 HyperOS 上无论深浅色都解析出黑色 ——
                //   RemoteViews 的主题 attr 解析在自定义布局上不可靠，只能自己
                //   判定夜间模式、显式传色。
                boolean dark = isNightMode(ctx);
                int cTitle = dark ? 0xFFFFFFFF : 0xDE000000;
                int cText  = dark ? 0xB3FFFFFF : 0x8A000000;

                // 下拉卡片固定白字
                RemoteViews rv = buildRv(ctx, ridLayout, ridIcon, ridIconImg,
                        ridTitle, ridText, ridBtn, text, btnLabel, btnPi,
                        0xFFFFFFFF, 0xFFFFFFFF);
                b.setCustomContentView(rv);
                // 展开态也用同一份：文案本来就单行，没必要为展开态再画一套，
                // 复用可避免「下拉展开后布局又变回系统默认、按钮跑到下面」。
                b.setCustomBigContentView(rv);

                // 悬浮窗（heads-up）用动态颜色。
                // setCustomHeadsUpContentView 从 API 24 起可用，本 App minSdk=24，
                // 不需要版本判断。
                RemoteViews hu = buildRv(ctx, ridLayout, ridIcon, ridIconImg,
                        ridTitle, ridText, ridBtn, text, btnLabel, btnPi,
                        cTitle, cText);
                b.setCustomHeadsUpContentView(hu);
            } catch (Throwable t) {
                // 自定义布局失败不能影响通知本身：退回系统默认布局（按钮在下方）
                Log.w(TAG, "custom layout failed, fallback to default: " + t);
                if (btnPi != null) b.addAction(icon, btnLabel, btnPi);
            }
        } else {
            // 资源没打进包（构建异常）时的兜底，行为等同 v1.8.4 初版
            if (btnPi != null) b.addAction(icon, btnLabel, btnPi);
        }

        nm.notify(NOTI_ID, b.build());
        return true;
    }

    /**
     * 填充一份自定义通知布局。
     *
     * 同一份 layout 出两份 RemoteViews：下拉卡片（固定白字）与悬浮窗（动态色）。
     * 颜色一律由调用方显式传入，这里总是 setTextColor 强制覆盖 —— 不依赖 XML
     * 里的 ?android:attr/textColorPrimary：RemoteViews 的主题 attr 在 SystemUI
     * 侧的解析实测不跟随夜间模式（HyperOS 上恒为黑），attr 只作为 XML 兜底存在。
     *
     * 用"调用方传色"而不是两套 layout 文件：布局结构完全一样，只有颜色不同，
     * 维护两份 XML 迟早会改漏一处。
     */
    private static RemoteViews buildRv(Context ctx, int ridLayout,
                                       int ridIcon, int ridIconImg,
                                       int ridTitle, int ridText, int ridBtn,
                                       String text, String btnLabel, PendingIntent btnPi,
                                       int colorTitle, int colorText) {
        RemoteViews rv = new RemoteViews(ctx.getPackageName(), ridLayout);
        // 图标必须自己画：setCustomContentView 接管整卡后系统不再画左侧小图标
        if (ridIcon != 0 && ridIconImg != 0) {
            rv.setImageViewResource(ridIcon, ridIconImg);
        }
        if (ridTitle != 0) {
            rv.setTextViewText(ridTitle, CHANNEL_NAME);
            if (colorTitle != 0) rv.setTextColor(ridTitle, colorTitle);
        }
        if (ridText != 0) {
            rv.setTextViewText(ridText, text);
            if (colorText != 0) rv.setTextColor(ridText, colorText);
        }
        if (ridBtn != 0) {
            if (btnPi != null && btnLabel != null) {
                rv.setTextViewText(ridBtn, btnLabel);
                rv.setOnClickPendingIntent(ridBtn, btnPi);
                rv.setViewVisibility(ridBtn, android.view.View.VISIBLE);
            } else {
                // 无按钮时整块藏掉，别在右边留一块空蓝条
                rv.setViewVisibility(ridBtn, android.view.View.GONE);
            }
        }
        return rv;
    }

    /**
     * 通知按钮点击：切一次旁路，然后把通知刷成切换后的真实状态。
     *
     * ## 为什么必须先立刻给一次反馈（用户 2026-12-05 反馈「点击按钮没有动画，你不知道点没点」）
     *
     * 这条链路全部是异步的：广播 → 起线程 → su 拉进程（几百 ms）→ flip → 读副本 → 重发通知。
     * 系统对 broadcast 型按钮只会闪一下涟漪，之后整条通知画面**一动不动**，
     * 用户看到的就是"点了像没反应"。所以进线程的第一件事先把正文换成「正在切换…」，
     * 同 id 覆盖、渠道是 LOW，不会响不会弹横幅，纯文字反馈。
     *
     * ## 为什么等 400ms 就能读（原来是 1200ms）
     *
     * bg-ctl 的 flip 分支末尾自己会 write_tile_state()，所以 **su 一返回，
     * App 私有目录里的 state 就是新值**，不用再等守护下一轮。
     * 400ms 只是给 su 收尾和文件落盘留余量（原 1200ms 是按"等守护巡检跑一轮"估的，
     * 那会让点完按钮到文案更新之间空等一秒多 —— 用户说的「消失得有一点点慢」）。
     *
     * ## 为什么必须由 App 自己重发
     *
     * 守护的定稿规则是「手动切换一律不发通知」（MANUAL_TICK），flip 之后守护那轮是静默的。
     * 这里不重发的话，点了「立即旁路」通知还写着「正在充电」。
     */
    private void handleToggle(final Context ctx, Intent intent, final PendingResult pr) {
        final String act = "on".equals(intent.getStringExtra(EXTRA_ACT)) ? "on" : "cancel";
        // 立刻反馈：先把按钮撤掉、正文换成进度，用户马上能看到反应
        try { post(ctx, "正在切换…", BTN_NONE); } catch (Throwable ignored) {}
        new Thread(new Runnable() {
            @Override public void run() {
                try {
                    String out = su(RESOLVE + "sh \"$P\" flip " + act);
                    Log.i(TAG, "toggle " + act + " -> " + out);
                    try { Thread.sleep(400); } catch (InterruptedException ignored) {}
                    boolean byp = isBypassing(readState(ctx));
                    post(ctx, byp ? "正在旁路充电" : "正在充电",
                            byp ? BTN_RESUME : BTN_STOP);
                } catch (Throwable t) {
                    Log.w(TAG, "toggle failed: " + t);
                } finally {
                    if (pr != null) {
                        try { pr.finish(); } catch (Throwable ignored) {}
                    }
                }
            }
        }, "notify-toggle").start();
    }

    // ---------------- 读守护写的状态副本 ----------------

    /**
     * 守护会把一份 KV 复制到本 App 的私有 files 目录（644），内部外部各一份。
     * 这里只读内部那份失败再读外部，和 BypassTile 的取法一致。
     * 读到 null 时按"未旁路"处理 —— 按钮场景下最保守，不会谎报已停充。
     */
    private static String readState(Context ctx) {
        try {
            String st = readOne(new File(ctx.getFilesDir(), "state"));
            if (st != null) return st;
            File ext = ctx.getExternalFilesDir(null);
            if (ext != null) return readOne(new File(ext, "state"));
        } catch (Throwable t) {
            Log.w(TAG, "readState failed: " + t);
        }
        return null;
    }

    private static String readOne(File f) {
        if (f == null || !f.exists() || !f.canRead()) return null;
        FileInputStream in = null;
        try {
            in = new FileInputStream(f);
            ByteArrayOutputStream bo = new ByteArrayOutputStream();
            byte[] buf = new byte[2048];
            int n;
            while ((n = in.read(buf)) > 0) bo.write(buf, 0, n);
            return bo.toString("UTF-8");
        } catch (Exception e) {
            return null;
        } finally {
            if (in != null) try { in.close(); } catch (Exception ignored) {}
        }
    }

    /** 与 BypassTile / WebUI 完全一致的判据：force_on，或 auto 且 BP=1。 */
    private static boolean isBypassing(String st) {
        if (st == null || st.isEmpty()) return false;
        String mode = kv(st, "MODE");
        if ("force_on".equals(mode)) return true;
        return "auto".equals(mode) && "1".equals(kv(st, "BP"));
    }

    private static String kv(String txt, String key) {
        if (txt == null) return null;
        String prefix = key + "=";
        for (String part : txt.split("[|\n]")) {
            String l = part.trim();
            if (l.startsWith(prefix)) return l.substring(prefix.length()).trim();
        }
        return null;
    }

    // ---------------- su（只在按钮点击时用一次） ----------------

    private static String su(String shCmd) {
        Process p = null;
        try {
            p = new ProcessBuilder("su", "-c", shCmd).redirectErrorStream(true).start();
            StringBuilder sb = new StringBuilder();
            BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream(), "UTF-8"));
            String line;
            while ((line = r.readLine()) != null) sb.append(line).append('\n');
            r.close();
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (!p.waitFor(8, TimeUnit.SECONDS)) {
                    p.destroy();
                    return "ERR|su 超时 · root 授权没应答";
                }
            } else {
                p.waitFor();
            }
            return sb.toString();
        } catch (Exception e) {
            Log.w(TAG, "su", e);
            return "ERR|没有 root 权限 · 打开桌面「旁路供电」授权一次";
        } finally {
            if (p != null) p.destroy();
        }
    }

    /** ic_tile 是纯白矢量，正好符合通知小图标的单色要求。 */
    private static int smallIcon(Context ctx) {
        try {
            Resources r = ctx.getResources();
            String pkg = ctx.getPackageName();
            int id = r.getIdentifier("ic_tile", "drawable", pkg);
            if (id == 0) id = r.getIdentifier("ic_launcher_fg", "drawable", pkg);
            return id;
        } catch (Throwable t) {
            return 0;
        }
    }

    /**
     * 夜间模式判定：通知文字颜色要跟随系统深浅色（用户 2026-12-05 要求）。
     *
     * App 进程的 Configuration 跟随系统：本进程由 NotifyProvider 经 content call
     * 拉起，首次取 Resources 就同步当前系统配置；系统深浅色切换时即使进程活着，
     * 配置变化也会推进来。所以直接读 app 端 uiMode 即可，不需要任何系统 API。
     *
     * 读失败按浅色处理：浅色给黑字，在白色卡片上至少可读；深色背景黑字才真的瞎。
     */
    private static boolean isNightMode(Context ctx) {
        try {
            return (ctx.getResources().getConfiguration().uiMode
                    & Configuration.UI_MODE_NIGHT_MASK)
                    == Configuration.UI_MODE_NIGHT_YES;
        } catch (Throwable t) {
            Log.w(TAG, "isNightMode failed, assume light", t);
            return false;
        }
    }
}
