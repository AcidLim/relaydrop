package com.relaydrop.relaydrop_client

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build

/**
 * 通知渠道与通知构造（T08 要求 2）。
 *
 * 两个渠道：
 * - transfer：前台服务进度通知，低重要性（不响铃、不横幅），
 *   传输期间常驻，用户可在系统设置里单独关掉（关掉不影响传输，
 *   前台服务照常运行，只是通知不展示）；
 * - events：新文件/完成/失败，默认重要性。
 *
 * 点击通知打开 MainActivity 并带 payload（inbox/send/sent），
 * Dart 侧据此定位到对应页面。通知 ID 由字符串 id 稳定哈希，
 * 同 id 重发覆盖旧通知（与 platform_api Notifier 语义一致）。
 */
object RelayDropNotifications {

    const val CHANNEL_TRANSFER = "relaydrop_transfer"
    const val CHANNEL_EVENTS = "relaydrop_events"
    const val FOREGROUND_NOTIFICATION_ID = 0x52440001
    const val ACTION_NOTIFICATION_TAP = "com.relaydrop.action.NOTIFICATION_TAP"
    const val EXTRA_PAYLOAD = "com.relaydrop.extra.PAYLOAD"

    fun ensureChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_TRANSFER) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_TRANSFER,
                    "传输进度",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "发送/接收文件期间的进度通知"
                    setShowBadge(false)
                },
            )
        }
        if (manager.getNotificationChannel(CHANNEL_EVENTS) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_EVENTS,
                    "传输提醒",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply {
                    description = "新文件待接收、传输完成或失败时提醒"
                },
            )
        }
    }

    fun notificationIdFor(id: String): Int =
        // 与前台服务通知 ID 错开，避免事件通知覆盖进度通知；
        // 掩码取 20 位降低不同 id 撞号概率（同 id 仍稳定覆盖）。
        0x52441000 + (id.hashCode() and 0xFFFFF)

    fun tapPendingIntent(context: Context, payload: String?, requestCode: Int): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            action = ACTION_NOTIFICATION_TAP
            putExtra(EXTRA_PAYLOAD, payload)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /** 事件通知（新文件/完成/失败），点开跳 [payload] 对应页面。 */
    fun eventNotification(
        context: Context,
        id: String,
        title: String,
        body: String,
        payload: String?,
    ): Notification {
        ensureChannels(context)
        val builder = builder(context, CHANNEL_EVENTS)
            // 系统图标作小图标：仓库无 mipmap PNG，且小图标本应为单色剪影。
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(
                tapPendingIntent(context, payload, notificationIdFor(id)),
            )
        return builder.build()
    }

    /**
     * 前台服务进度通知。[progress] 0..100，负数表示不确定进度。
     * 带「取消」动作：转发给 TransferForegroundService 再回调 Dart
     * 取消对应任务（Dart 不在时服务自行停止，见 Service 实现）。
     */
    fun transferNotification(
        context: Context,
        taskId: String,
        title: String,
        body: String,
        progress: Int,
        payload: String?,
    ): Notification {
        ensureChannels(context)
        val cancelIntent = Intent(context, TransferForegroundService::class.java).apply {
            action = TransferForegroundService.ACTION_CANCEL
            putExtra(TransferForegroundService.EXTRA_TASK_ID, taskId)
        }
        val cancelPendingIntent = PendingIntent.getService(
            context,
            // 与点开通知的 requestCode 错开，避免 PendingIntent 互相覆盖。
            0x52442000 + (taskId.hashCode() and 0xFFFFF),
            cancelIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = builder(context, CHANNEL_TRANSFER)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(title)
            .setContentText(body)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(
                tapPendingIntent(context, payload, FOREGROUND_NOTIFICATION_ID),
            )
            .addAction(
                Notification.Action.Builder(
                    Icon.createWithResource(
                        context,
                        android.R.drawable.ic_menu_close_clear_cancel,
                    ),
                    "取消",
                    cancelPendingIntent,
                ).build(),
            )
        if (progress in 0..100) {
            builder.setProgress(100, progress, false)
        } else {
            builder.setProgress(0, 0, true)
        }
        return builder.build()
    }

    private fun builder(context: Context, channelId: String): Notification.Builder {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
    }
}
