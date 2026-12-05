package com.changxyz.mibypasscharge.tile;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.res.Resources;
import android.os.Build;
import android.util.Log;

/**
 * 充电提醒的发射器。
 *
 * 为什么不让 shell 直接 `cmd notification post`：那条路发出的通知归属 com.android.shell，
 * 在部分 ROM（实测 Android 16 / HyperOS 3）上以 root uid 调用会被系统静默丢弃；而且
 * 小图标只能是系统那套灰图，看着不像本模块。改成由本 App 发，通知自动带 App 图标，
 * 点一下还能直接打开面板。
 *
 * 触发方式（守护进程是 root，用显式广播绕过 Android 8+ 的隐式广播限制）：
 *   am broadcast -n com.changxyz.mibypasscharge.tile/.NotifyReceiver \
 *      -a com.changxyz.mibypasscharge.tile.NOTIFY --es text "已开启旁路电量 75%"
 *
 * 只用 getIdentifier 取图标，不引用 R 类 —— build-app.sh 是 aapt2 手工链，没生成 R.java，
 * 这样不用改构建脚本也不会编译失败。
 */
public class NotifyReceiver extends BroadcastReceiver {

    public static final String ACTION = "com.changxyz.mibypasscharge.tile.NOTIFY";
    public static final String EXTRA_TEXT = "text";
    /** 收通知用：`am broadcast ... --ez cancel true`。 */
    public static final String EXTRA_CANCEL = "cancel";

    private static final String TAG = "BypassNotify";
    private static final String CHANNEL_ID = "bypass_charge";
    private static final String CHANNEL_NAME = "旁路供电";
    /** 固定 id：新提醒覆盖旧提醒，和原来 shell 那条共用一个 tag 的行为一致。 */
    private static final int NOTI_ID = 0x4D42;

    @Override
    public void onReceive(Context ctx, Intent intent) {
        handle(ctx, intent);
    }

    /**
     * 广播和前台服务共用这一套逻辑：后台 App 收不到广播时改走 am start-service。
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
            return post(ctx, text.trim());
        } catch (Throwable t) {
            // 通知发不出去绝不能把广播进程带崩
            Log.w(TAG, "post failed: " + t);
            return false;
        }
    }

    /** 返回值只表示"没抛异常"，provider 已不再据此判断成败（见 NotifyProvider.call）。 */
    private static boolean post(Context ctx, String text) {
        NotificationManager nm =
                (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm == null) return false;

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationChannel ch = new NotificationChannel(
                    CHANNEL_ID, CHANNEL_NAME, NotificationManager.IMPORTANCE_LOW);
            // 充电提醒是"看一眼就行"的信息，不响不震不挂角标
            ch.setShowBadge(false);
            ch.enableVibration(false);
            ch.setSound(null, null);
            ch.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
            nm.createNotificationChannel(ch);
        }

        Notification.Builder b = (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                ? new Notification.Builder(ctx, CHANNEL_ID)
                : new Notification.Builder(ctx);
        b.setContentTitle(CHANNEL_NAME)
                .setContentText(text)
                .setStyle(new Notification.BigTextStyle().bigText(text))
                .setAutoCancel(true)
                .setShowWhen(true)
                .setWhen(System.currentTimeMillis());
        int icon = smallIcon(ctx);
        if (icon != 0) b.setSmallIcon(icon);
        // 低版本没有渠道静音，逐个通知关掉声音振动
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            b.setDefaults(0);
        }
        try {
            Intent open = new Intent(ctx, MainActivity.class);
            open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                flags |= PendingIntent.FLAG_IMMUTABLE;
            }
            b.setContentIntent(PendingIntent.getActivity(ctx, 0, open, flags));
        } catch (Throwable ignored) {
            // 没有 PendingIntent 也照样把通知发出去
        }

        nm.notify(NOTI_ID, b.build());
        return true;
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
}
