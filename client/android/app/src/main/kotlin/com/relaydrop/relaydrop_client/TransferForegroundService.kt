package com.relaydrop.relaydrop_client

import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * 传输前台服务（T08 要求 2）：传输期间保活进程，切后台不中断。
 *
 * 设计要点：
 * - type=dataSync（Android 14+ 必须声明类型，Manifest 里同步声明
 *   FOREGROUND_SERVICE_DATA_SYNC 权限）。传输由用户在前台主动发起，
 *   符合 dataSync 的使用场景；系统对 dataSync 前台服务有累计时长
 *   上限（Android 15 起约 6 小时/天），家用传输不会触及；
 * - START_NOT_STICKY：进程被系统杀掉后不自动重启服务——传输队列
 *   的恢复走 Dart 侧持久化的续传凭据（pending upload / .part 残片），
 *   用户下次打开 App 时提示续传，而不是假装还在传；
 * - onTaskRemoved 不停服务：用户划掉最近任务卡片时传输继续，
 *   这正是前台服务存在的意义；
 * - 通知上的「取消」动作经 [cancelListener] 回调 Dart 取消任务，
 *   Dart 侧结束任务后会正常 stop 本服务；Dart 不在（进程只剩
 *   服务）时直接 stopSelf，避免僵尸通知。
 */
class TransferForegroundService : Service() {

    private var foregroundStarted: Boolean = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START, ACTION_UPDATE -> {
                val taskId = intent.getStringExtra(EXTRA_TASK_ID) ?: ""
                val notification = RelayDropNotifications.transferNotification(
                    context = this,
                    taskId = taskId,
                    title = intent.getStringExtra(EXTRA_TITLE) ?: "RelayDrop 正在传输",
                    body = intent.getStringExtra(EXTRA_BODY) ?: "",
                    progress = intent.getIntExtra(EXTRA_PROGRESS, -1),
                    payload = intent.getStringExtra(EXTRA_PAYLOAD),
                )
                currentTaskId = taskId
                isRunning = true
                if (intent.action == ACTION_START || !foregroundStarted) {
                    startForegroundCompat(notification)
                    foregroundStarted = true
                } else {
                    val manager = getSystemService(Context.NOTIFICATION_SERVICE)
                        as NotificationManager
                    manager.notify(
                        RelayDropNotifications.FOREGROUND_NOTIFICATION_ID,
                        notification,
                    )
                }
            }
            ACTION_STOP -> stopTransferService()
            ACTION_CANCEL -> {
                val taskId = intent.getStringExtra(EXTRA_TASK_ID) ?: ""
                val listener = cancelListener
                if (listener != null) {
                    listener(taskId)
                } else {
                    stopTransferService()
                }
            }
            else -> {
                // null intent（系统重启服务）或未知动作：没有 Dart 任务
                // 在跑，停掉自己，不留常驻通知。
                stopTransferService()
            }
        }
        return START_NOT_STICKY
    }

    /**
     * Android 15+ dataSync 前台服务累计时长上限到达时系统回调
     * （API 35）。停掉服务避免被系统强杀记过；传输本身由 Dart
     * 侧续传凭据/.part 残片恢复，用户下次打开可继续。
     * 低版本系统不会调用此方法。
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopTransferService()
    }

    override fun onDestroy() {
        isRunning = false
        foregroundStarted = false
        currentTaskId = null
        super.onDestroy()
    }

    private fun startForegroundCompat(notification: android.app.Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                RelayDropNotifications.FOREGROUND_NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            )
        } else {
            startForeground(
                RelayDropNotifications.FOREGROUND_NOTIFICATION_ID,
                notification,
            )
        }
    }

    private fun stopTransferService() {
        isRunning = false
        foregroundStarted = false
        currentTaskId = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    companion object {
        const val ACTION_START = "com.relaydrop.action.TRANSFER_START"
        const val ACTION_UPDATE = "com.relaydrop.action.TRANSFER_UPDATE"
        const val ACTION_STOP = "com.relaydrop.action.TRANSFER_STOP"
        const val ACTION_CANCEL = "com.relaydrop.action.TRANSFER_CANCEL"
        const val EXTRA_TASK_ID = "task_id"
        const val EXTRA_TITLE = "title"
        const val EXTRA_BODY = "body"
        const val EXTRA_PROGRESS = "progress"
        const val EXTRA_PAYLOAD = "payload"

        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        var currentTaskId: String? = null
            private set

        /** Dart 侧注册的取消回调（通知「取消」动作转发）。 */
        @Volatile
        var cancelListener: ((String) -> Unit)? = null

        /**
         * 启动/更新/停止服务的统一入口。START 必须走
         * startForegroundService（Android 12+ 后台启动前台服务
         * 的合法路径，服务须在约 5 秒内 startForeground）；
         * UPDATE 时服务必已在跑，普通 startService 即可，
         * 万一服务已死则忽略更新，不在后台硬拉起。
         */
        fun dispatch(context: Context, intent: Intent) {
            when (intent.action) {
                ACTION_START -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        context.startForegroundService(intent)
                    } else {
                        context.startService(intent)
                    }
                }
                ACTION_UPDATE -> {
                    if (isRunning) context.startService(intent)
                }
                ACTION_STOP -> {
                    if (isRunning) context.startService(intent)
                }
            }
        }
    }
}
