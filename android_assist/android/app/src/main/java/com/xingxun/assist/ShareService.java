package com.xingxun.assist;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;

public final class ShareService extends Service {
    private static final String STOP = "com.xingxun.assist.STOP";
    private static final String CHANNEL = "sharing";
    private AssistSession session;
    private final BroadcastReceiver lockReceiver = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            if (session != null) session.end("手机已锁屏，协助已结束");
        }
    };

    @Override public void onCreate() {
        super.onCreate();
        registerReceiver(lockReceiver, new IntentFilter(Intent.ACTION_SCREEN_OFF));
    }

    @Override public int onStartCommand(Intent intent, int flags, int id) {
        if (intent == null || STOP.equals(intent.getAction())) {
            if (session != null) session.end("你已结束协助");
            stopSelf();
            return START_NOT_STICKY;
        }
        AssistSession target = AssistSession.current;
        if (target == null || target.phase != AssistSession.Phase.STARTING) {
            if (session == null) stopSelf();
            return START_NOT_STICKY;
        }
        session = target;
        try {
            Notification notice = notification();
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(1, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION);
            } else {
                startForeground(1, notice);
            }
            session.start(this);
        } catch (RuntimeException error) {
            session.end("无法启动屏幕共享，请检查通知权限");
            stopSelf();
        }
        return START_NOT_STICKY;
    }

    @Override public void onTaskRemoved(Intent rootIntent) {
        if (session != null) session.end("协助应用已关闭");
    }

    static boolean notificationsVisible(Context context) {
        NotificationManager manager = context.getSystemService(NotificationManager.class);
        NotificationChannel channel = manager.getNotificationChannel(CHANNEL);
        return manager.areNotificationsEnabled()
                && (channel == null || channel.getImportance() != NotificationManager.IMPORTANCE_NONE);
    }

    private Notification notification() {
        getSystemService(NotificationManager.class).createNotificationChannel(
                new NotificationChannel(CHANNEL, "正在共享屏幕", NotificationManager.IMPORTANCE_LOW));
        PendingIntent stop = PendingIntent.getService(this, 1,
                new Intent(this, ShareService.class).setAction(STOP), PendingIntent.FLAG_IMMUTABLE);
        PendingIntent open = PendingIntent.getActivity(this, 2,
                new Intent(this, MainActivity.class), PendingIntent.FLAG_IMMUTABLE);
        Notification.Builder builder = new Notification.Builder(this, CHANNEL)
                .setContentTitle(session.mode == AssistSession.Mode.CONTROL ? "正在允许远程操作" : "正在共享屏幕")
                .setContentText("协助人：" + session.name + "  ·  锁屏也可结束")
                .setSmallIcon(R.drawable.ic_share).setOngoing(true).setContentIntent(open).setDeleteIntent(stop)
                .addAction(new Notification.Action.Builder(null, "结束协助", stop).build());
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE);
        }
        return builder.build();
    }

    @Override public void onDestroy() {
        if (session != null) session.end("屏幕共享已停止");
        unregisterReceiver(lockReceiver);
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }

    @Override public IBinder onBind(Intent intent) { return null; }
}
