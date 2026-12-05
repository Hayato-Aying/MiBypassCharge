package com.changxyz.mibypasscharge.tile;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.util.Log;

/**
 * 给 root 守护进程（shell）用的触发入口，替代广播和 Service。
 *
 * 为什么必须换掉前两条路（都在 Redmi K70 / Android 16 / HyperOS 3 上实测过）：
 *   1) am broadcast：AMS 会记录 `DELIVERED ... terminal +44ms terminalCount=1`，
 *      进程也确实被冷启动起来（pidof 有值），但 onReceive 根本没执行，
 *      dumpsys notification 里查不到任何 NotificationRecord。连发 6 次、
 *      重启 logd 都无法提高成功率，只有过一次不可复现的偶发成功。
 *   2) am start-service：App 不在前台时必被拒，报
 *      `Error: app is in background uid UidRecord{... CEM ... procs:0}`。
 *   3) content call：provider 调用要同步返回结果，AMS 为了拿到返回值
 *      必须真正把进程拉起来并执行完 call()，不受「后台启动 Service/Activity」
 *      那套限制。这是 shell → App 唯一稳定的一条路。
 *
 * 用法（root 守护进程）：
 *   content call --uri content://com.changxyz.mibypasscharge.tile.notify \
 *                --method notify --arg "已到阈值 65%，转旁路充电"
 *   content call --uri content://com.changxyz.mibypasscharge.tile.notify --method cancel
 *
 * v1.8.4 起多两个 method 用来给通知挂切换按钮（按钮语义见 NotifyReceiver.EXTRA_ACT）：
 *   --method notify_on   通知带「立即旁路」按钮（当前在充电时用）
 *   --method notify_off  通知带「恢复正常充电」按钮（当前已停充时用）
 * 为什么用 method 而不是 --extra 传按钮类型：method 是个裸标识符，不用过一遍
 * shell 引号和 Bundle 类型前缀（`--extra act:s:on` 在本机 toybox 上还得试），
 * 少一层可怀疑的地方；而且老版本 App 不认识新 method 会直接当 notify 处理，
 * 降级行为自然（旧包发的通知就是没按钮，不会报错）。
 *
 * 返回的 Bundle 里带 ok=true/false，守护进程可以据此判断要不要回落 shell 通道。
 */
public class NotifyProvider extends ContentProvider {

    public static final String AUTHORITY = "com.changxyz.mibypasscharge.tile.notify";

    private static final String TAG = "BypassNotify";

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection,
                        String[] selectionArgs, String sortOrder) {
        return null;
    }

    @Override
    public String getType(Uri uri) {
        return null;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        return null;
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        return 0;
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        return 0;
    }

    @Override
    public Bundle call(String method, String arg, Bundle extras) {
        Bundle out = new Bundle();
        Context ctx = getContext();
        if (ctx == null) {
            out.putBoolean("ok", false);
            out.putString("err", "no context");
            return out;
        }
        try {
            Intent i = new Intent();
            if ("cancel".equals(method)) {
                i.putExtra(NotifyReceiver.EXTRA_CANCEL, true);
            } else {
                // 默认按 notify 处理，method 名字不强制；文案优先取 --arg
                String text = arg;
                if (text == null && extras != null) text = extras.getString("text");
                i.putExtra(NotifyReceiver.EXTRA_TEXT, text);
                // 按钮类型只认这两个后缀，其它一律当"不带按钮"
                if ("notify_on".equals(method)) {
                    i.putExtra(NotifyReceiver.EXTRA_ACT, "on");
                } else if ("notify_off".equals(method)) {
                    i.putExtra(NotifyReceiver.EXTRA_ACT, "cancel");
                } else if (extras != null) {
                    // 也给 --extra 留一条口子，方便排障时手动指定
                    String act = extras.getString("act");
                    if (act != null) i.putExtra(NotifyReceiver.EXTRA_ACT, act);
                }
            }
            // 这里无条件回 ok=true —— 和 v1.8.3 发布版 APK 的行为保持一致。
            // 曾经改成「按 NotifyReceiver 的真实结果回 ok」，结果反而更差：
            // notify() 是异步投递的，冷启动 provider（甚至只是首次建 channel）时
            // 立刻回读 getActiveNotifications() 常常读不到刚发出去的那条，
            // 于是误判失败 → 守护回落 shell 通道 → 一次事件两条通知，
            // 其中一条还挂在 com.android.shell 下，本机又撤不掉（见 bg-lib.sh hide_ui）。
            NotifyReceiver.handle(ctx, i);
            out.putBoolean("ok", true);
        } catch (Throwable t) {
            // 通知发不出去绝不能把 provider 进程带崩，调用方据 ok=false 回落壳通道
            Log.w(TAG, "provider call failed: " + t);
            out.putBoolean("ok", false);
            out.putString("err", String.valueOf(t));
        }
        return out;
    }
}
