package com.relaydrop.relaydrop_client

import android.Manifest
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Android 平台通道宿主（T08）。通道契约见 Dart 侧
 * client/lib/platform/android/android_channel.dart 的注释，
 * 两侧必须同步修改。
 *
 * 线程模型：文件拷贝/发布/安全存储走单线程 executor（保序、
 * 不堵 UI），MethodChannel 结果一律回主线程交付。
 * 日志不打印 token、文件内容与 URI。
 */
class MainActivity : FlutterActivity() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()

    private var channel: MethodChannel? = null
    private var dartReady = false

    private val secureStore: SecureKeyValueStore by lazy {
        SecureKeyValueStore(applicationContext)
    }

    // 冷启动分享/通知点击：Dart 就绪后经 initial* 方法消费一次。
    private var initialShareData: Map<String, Any?>? = null
    private var initialSharePending = false
    private val initialShareWaiters = mutableListOf<MethodChannel.Result>()
    private var initialNotificationPayload: String? = null

    private var pickFilesResult: MethodChannel.Result? = null
    private var permissionResult: MethodChannel.Result? = null

    private val transferCancelListener: (String) -> Unit = { taskId ->
        mainHandler.post {
            channel?.invokeMethod("onTransferCancel", mapOf("taskId" to taskId))
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        RelayDropNotifications.ensureChannels(applicationContext)
        handleIntent(intent, initial = true)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val methodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL_NAME,
        )
        channel = methodChannel
        TransferForegroundService.cancelListener = transferCancelListener
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ready" -> {
                    dartReady = true
                    result.success(null)
                }
                "secureRead" -> runIo(result, "secure_error") {
                    secureStore.read(call.argument<String>("key") ?: "")
                }
                "secureWrite" -> runIo(result, "secure_error") {
                    secureStore.write(
                        call.argument<String>("key") ?: "",
                        call.argument<String>("value") ?: "",
                    )
                    null
                }
                "secureDelete" -> runIo(result, "secure_error") {
                    secureStore.delete(call.argument<String>("key") ?: "")
                    null
                }
                "requestNotificationPermission" -> requestNotificationPermission(result)
                "showNotification" -> {
                    val id = call.argument<String>("id") ?: "event"
                    val notification = RelayDropNotifications.eventNotification(
                        context = applicationContext,
                        id = id,
                        title = call.argument<String>("title") ?: "RelayDrop",
                        body = call.argument<String>("body") ?: "",
                        payload = call.argument<String>("payload"),
                    )
                    notificationManager().notify(
                        RelayDropNotifications.notificationIdFor(id),
                        notification,
                    )
                    result.success(null)
                }
                "cancelNotification" -> {
                    val id = call.argument<String>("id") ?: ""
                    notificationManager().cancel(
                        RelayDropNotifications.notificationIdFor(id),
                    )
                    result.success(null)
                }
                "startTransferService", "updateTransferService" -> {
                    val action = if (call.method == "startTransferService") {
                        TransferForegroundService.ACTION_START
                    } else {
                        TransferForegroundService.ACTION_UPDATE
                    }
                    val serviceIntent = Intent(
                        applicationContext,
                        TransferForegroundService::class.java,
                    ).apply {
                        this.action = action
                        putExtra(
                            TransferForegroundService.EXTRA_TASK_ID,
                            call.argument<String>("taskId") ?: "",
                        )
                        putExtra(
                            TransferForegroundService.EXTRA_TITLE,
                            call.argument<String>("title") ?: "RelayDrop 正在传输",
                        )
                        putExtra(
                            TransferForegroundService.EXTRA_BODY,
                            call.argument<String>("body") ?: "",
                        )
                        putExtra(
                            TransferForegroundService.EXTRA_PROGRESS,
                            call.argument<Int>("progress") ?: -1,
                        )
                        putExtra(
                            TransferForegroundService.EXTRA_PAYLOAD,
                            call.argument<String>("payload"),
                        )
                    }
                    try {
                        TransferForegroundService.dispatch(
                            applicationContext,
                            serviceIntent,
                        )
                    } catch (_: Exception) {
                        // 后台启动限制等情况下保活降级，传输本身继续。
                    }
                    result.success(null)
                }
                "stopTransferService" -> {
                    val serviceIntent = Intent(
                        applicationContext,
                        TransferForegroundService::class.java,
                    ).apply { action = TransferForegroundService.ACTION_STOP }
                    try {
                        TransferForegroundService.dispatch(
                            applicationContext,
                            serviceIntent,
                        )
                    } catch (_: Exception) {
                        // 服务本就没在跑时忽略。
                    }
                    result.success(null)
                }
                "pickFiles" -> pickFiles(
                    allowMultiple = call.argument<Boolean>("allowMultiple") ?: true,
                    result = result,
                )
                "initialShare" -> {
                    val data = initialShareData
                    when {
                        data != null -> {
                            initialShareData = null
                            result.success(data)
                        }
                        initialSharePending -> initialShareWaiters.add(result)
                        else -> result.success(null)
                    }
                }
                "initialNotificationPayload" -> {
                    val payload = initialNotificationPayload
                    initialNotificationPayload = null
                    result.success(payload)
                }
                "publishDownload" -> runIo(result, "publish_error") {
                    DownloadPublisher.publish(
                        context = applicationContext,
                        sourcePath = call.argument<String>("path") ?: "",
                        displayName = call.argument<String>("name") ?: "download",
                        mime = call.argument<String>("mime"),
                    ).toChannelMap()
                }
                "isIgnoringBatteryOptimizations" -> {
                    val power = getSystemService(Context.POWER_SERVICE) as PowerManager
                    result.success(power.isIgnoringBatteryOptimizations(packageName))
                }
                "requestIgnoreBatteryOptimizations" -> {
                    result.success(requestIgnoreBatteryOptimizations())
                }
                "cleanupIncoming" -> runIo(result, "cleanup_error") {
                    IncomingFiles.cleanupExpired(
                        applicationContext,
                        call.argument<Int>("maxAgeDays") ?: 30,
                    )
                }
                "getSystemAccentColor" -> {
                    // Material You 动态取色：API 31+ 系统色板 accent1。
                    // 旧系统返回 null，Dart 侧回退品牌色。
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        result.success(
                            getColor(android.R.color.system_accent1_500),
                        )
                    } else {
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIntent(intent, initial = false)
    }

    override fun onDestroy() {
        if (TransferForegroundService.cancelListener === transferCancelListener) {
            TransferForegroundService.cancelListener = null
        }
        ioExecutor.shutdown()
        super.onDestroy()
    }

    // ---- Intent 处理：分享入口与通知点击 ----

    private fun handleIntent(intent: Intent?, initial: Boolean) {
        if (intent == null) return
        when (intent.action) {
            RelayDropNotifications.ACTION_NOTIFICATION_TAP -> {
                val payload = intent.getStringExtra(
                    RelayDropNotifications.EXTRA_PAYLOAD,
                )
                if (payload.isNullOrEmpty()) return
                if (!initial && dartReady) {
                    channel?.invokeMethod(
                        "onNotificationTap",
                        mapOf("payload" to payload),
                    )
                } else {
                    initialNotificationPayload = payload
                }
            }
            Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE -> {
                val uris = extractStreamUris(intent)
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (uris.isEmpty() && text.isNullOrEmpty()) return
                if (initial) initialSharePending = true
                ioExecutor.execute {
                    val files = mutableListOf<Map<String, Any?>>()
                    for (uri in uris) {
                        try {
                            files.add(
                                IncomingFiles.copyUriToIncoming(
                                    applicationContext,
                                    uri,
                                ).toChannelMap(),
                            )
                        } catch (_: Exception) {
                            // 单个文件读不到（授权失效等）跳过，
                            // 其余文件照常带入；全失败时载荷为空。
                        }
                    }
                    if (files.isEmpty() && !text.isNullOrEmpty()) {
                        try {
                            files.add(
                                IncomingFiles.writeTextToIncoming(
                                    applicationContext,
                                    text,
                                ).toChannelMap(),
                            )
                        } catch (_: Exception) {
                            // 文本落盘失败则只带文本字段。
                        }
                    }
                    val data = mapOf<String, Any?>(
                        "files" to files,
                        "text" to text,
                    )
                    mainHandler.post {
                        if (!initial && dartReady) {
                            channel?.invokeMethod("onShare", data)
                        } else {
                            initialShareData = data
                            initialSharePending = false
                            val waiters = initialShareWaiters.toList()
                            initialShareWaiters.clear()
                            if (waiters.isNotEmpty()) {
                                initialShareData = null
                                waiters.forEach { it.success(data) }
                            }
                        }
                    }
                }
            }
        }
    }

    private fun extractStreamUris(intent: Intent): List<Uri> {
        val uris = LinkedHashSet<Uri>()
        @Suppress("DEPRECATION")
        when (intent.action) {
            Intent.ACTION_SEND -> {
                (intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
                    ?.let { uris.add(it) }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                    ?.let { uris.addAll(it) }
            }
        }
        val clipData = intent.clipData
        if (clipData != null) {
            for (i in 0 until clipData.itemCount) {
                clipData.getItemAt(i).uri?.let { uris.add(it) }
            }
        }
        return uris.toList()
    }

    // ---- SAF 文件选择 ----

    private fun pickFiles(allowMultiple: Boolean, result: MethodChannel.Result) {
        if (pickFilesResult != null) {
            result.error("pick_busy", "file picker already open", null)
            return
        }
        pickFilesResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, allowMultiple)
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_PICK_FILES)
        } catch (_: Exception) {
            pickFilesResult = null
            result.error("pick_unavailable", "no file picker available", null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_PICK_FILES) return
        val result = pickFilesResult ?: return
        pickFilesResult = null
        if (resultCode != RESULT_OK || data == null) {
            result.success(emptyList<Map<String, Any?>>())
            return
        }
        val uris = LinkedHashSet<Uri>()
        data.data?.let { uris.add(it) }
        val clipData = data.clipData
        if (clipData != null) {
            for (i in 0 until clipData.itemCount) {
                clipData.getItemAt(i).uri?.let { uris.add(it) }
            }
        }
        ioExecutor.execute {
            val files = mutableListOf<Map<String, Any?>>()
            var lastError: Exception? = null
            for (uri in uris) {
                try {
                    files.add(
                        IncomingFiles.copyUriToIncoming(applicationContext, uri)
                            .toChannelMap(),
                    )
                } catch (e: Exception) {
                    lastError = e
                }
            }
            mainHandler.post {
                if (files.isEmpty() && lastError != null) {
                    result.error("pick_error", "cannot read selected file", null)
                } else {
                    result.success(files)
                }
            }
        }
    }

    // ---- 通知权限 ----

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        if (permissionResult != null) {
            result.success(false)
            return
        }
        permissionResult = result
        requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQUEST_NOTIFICATION_PERMISSION,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_NOTIFICATION_PERMISSION) return
        val result = permissionResult ?: return
        permissionResult = null
        result.success(
            grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED,
        )
    }

    // ---- 电池优化 ----

    private fun requestIgnoreBatteryOptimizations(): Boolean {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (power.isIgnoringBatteryOptimizations(packageName)) return true
        return try {
            val intent = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName"),
            )
            startActivity(intent)
            true
        } catch (_: Exception) {
            try {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                true
            } catch (_: Exception) {
                false
            }
        }
    }

    // ---- 工具 ----

    private fun notificationManager(): NotificationManager =
        getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    /** IO 任务在 executor 上跑，结果回主线程；异常转通道错误。 */
    private fun runIo(
        result: MethodChannel.Result,
        errorCode: String,
        block: () -> Any?,
    ) {
        ioExecutor.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (_: Exception) {
                // 错误文案不带键值/路径细节，避免凭证进日志。
                mainHandler.post { result.error(errorCode, "operation failed", null) }
            }
        }
    }

    private companion object {
        const val CHANNEL_NAME = "com.relaydrop/platform"
        const val REQUEST_PICK_FILES = 0x524401
        const val REQUEST_NOTIFICATION_PERMISSION = 0x524402
    }
}
