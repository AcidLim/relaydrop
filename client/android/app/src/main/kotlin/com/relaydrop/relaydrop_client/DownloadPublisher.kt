package com.relaydrop.relaydrop_client

import android.content.ContentValues
import android.content.Context
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import java.io.File
import java.io.IOException

/**
 * 接收文件发布到用户可见目录（T08 要求 3）。
 *
 * 主流程先在应用私有暂存目录完成 .part 续传与哈希校验，成功后
 * 调这里流式发布：
 * - API 29+：MediaStore Downloads 集合，RELATIVE_PATH =
 *   Download/RelayDrop，IS_PENDING 期间对其他 App 不可见，
 *   写完才公开；无需任何存储权限（scoped storage 合规路径）；
 * - API 28 及以下：应用专属外部目录 Download/RelayDrop
 *   （getExternalFilesDir，无需权限，文件管理器可见）。
 *
 * 重名策略：发布前查询同目录同名条目，冲突时自动加
 * 「 (1)」「 (2)」后缀，永不覆盖已有文件。MediaStore 自身
 * 也会去重，但其改名规则不透明，故先自行查名保证展示名可预期。
 * 全程流式拷贝（64 KiB 缓冲），不整文件进内存。
 */
object DownloadPublisher {

    private const val RELATIVE_DIR = "Download/RelayDrop"
    private const val BUFFER_SIZE = 64 * 1024

    data class Published(val name: String, val locationLabel: String) {
        fun toChannelMap(): Map<String, Any?> = mapOf(
            "name" to name,
            "locationLabel" to locationLabel,
        )
    }

    fun publish(
        context: Context,
        sourcePath: String,
        displayName: String,
        mime: String?,
    ): Published {
        val source = File(sourcePath)
        if (!source.isFile) throw IOException("staging file missing")
        val safeName = IncomingFiles.sanitizeFileName(displayName) ?: "download"
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            publishViaMediaStore(context, source, safeName, mime)
        } else {
            publishToExternalFilesDir(context, source, safeName)
        }
    }

    private fun publishViaMediaStore(
        context: Context,
        source: File,
        safeName: String,
        mime: String?,
    ): Published {
        val resolver = context.contentResolver
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val finalName = deduplicateName(safeName) { candidate ->
            resolver.query(
                collection,
                arrayOf(MediaStore.Downloads._ID),
                "${MediaStore.Downloads.DISPLAY_NAME} = ? AND " +
                    "${MediaStore.Downloads.RELATIVE_PATH} = ?",
                arrayOf(candidate, "$RELATIVE_DIR/"),
                null,
            )?.use { it.moveToFirst() } ?: false
        }
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, finalName)
            put(MediaStore.Downloads.RELATIVE_PATH, RELATIVE_DIR)
            if (!mime.isNullOrBlank()) put(MediaStore.Downloads.MIME_TYPE, mime)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values)
            ?: throw IOException("MediaStore insert failed")
        try {
            val output = resolver.openOutputStream(uri)
                ?: throw IOException("cannot open MediaStore output")
            output.use { out ->
                source.inputStream().use { input ->
                    val buffer = ByteArray(BUFFER_SIZE)
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        out.write(buffer, 0, read)
                    }
                    out.flush()
                }
            }
            val done = ContentValues().apply {
                put(MediaStore.Downloads.IS_PENDING, 0)
            }
            resolver.update(uri, done, null, null)
        } catch (e: Exception) {
            // 发布失败删掉 pending 条目，不留半成品在下载目录。
            try {
                resolver.delete(uri, null, null)
            } catch (_: Exception) {
                // 尽力清理，原始异常优先。
            }
            throw if (e is IOException) e else IOException("publish failed", e)
        }
        return Published(finalName, "下载/RelayDrop")
    }

    private fun publishToExternalFilesDir(
        context: Context,
        source: File,
        safeName: String,
    ): Published {
        val base = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: context.filesDir
        val dir = File(base, "RelayDrop")
        if (!dir.mkdirs() && !dir.isDirectory) {
            throw IOException("cannot create download directory")
        }
        val finalName = deduplicateName(safeName) { candidate ->
            File(dir, candidate).exists()
        }
        val target = File(dir, finalName)
        try {
            source.inputStream().use { input ->
                target.outputStream().use { output ->
                    val buffer = ByteArray(BUFFER_SIZE)
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        output.write(buffer, 0, read)
                    }
                    output.flush()
                }
            }
        } catch (e: Exception) {
            target.delete()
            throw if (e is IOException) e else IOException("publish failed", e)
        }
        return Published(finalName, "下载/RelayDrop")
    }

    /** 重名去重：「报告.pdf」→「报告 (1).pdf」→「报告 (2).pdf」。 */
    fun deduplicateName(name: String, exists: (String) -> Boolean): String {
        if (!exists(name)) return name
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        var counter = 1
        while (true) {
            val candidate = "$stem ($counter)$ext"
            if (!exists(candidate)) return candidate
            counter++
        }
    }
}
