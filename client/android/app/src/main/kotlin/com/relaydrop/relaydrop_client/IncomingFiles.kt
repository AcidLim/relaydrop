package com.relaydrop.relaydrop_client

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import java.io.File
import java.io.IOException
import java.util.UUID

/**
 * 分享 Intent / SAF 选中的 content URI 流式落盘（T08 要求 1）。
 *
 * 为什么拷贝一份：现有传输 isolate 只传本地路径、续传凭据也只存
 * 路径，content URI 的临时授权在进程被杀后不保证还在。拷贝全程
 * 流式（64 KiB 缓冲），内存占用与文件大小无关；副本放在应用私有
 * filesDir/relaydrop_incoming/<uuid>/<清洗后的展示名>，发送成功后
 * Dart 删除，过期副本由 [cleanupExpired] 清理。
 */
object IncomingFiles {

    private const val INCOMING_DIR = "relaydrop_incoming"
    private const val BUFFER_SIZE = 64 * 1024

    /** 一份已落盘的 incoming 文件描述（与 Dart 通道契约一致）。 */
    data class IncomingFile(
        val path: String,
        val name: String,
        val size: Long,
        val mime: String?,
    ) {
        fun toChannelMap(): Map<String, Any?> = mapOf(
            "path" to path,
            "name" to name,
            "size" to size,
            "mime" to mime,
        )
    }

    /**
     * 把一个 content URI 流式拷贝到 incoming 目录。
     * 展示名/大小/MIME 优先取 provider 元数据；大小以实际拷贝
     * 字节数为准（provider 报的大小可能不准，协议声明必须真实）。
     * 拷贝失败抛 [IOException] 并清掉半成品。
     */
    fun copyUriToIncoming(context: Context, uri: Uri): IncomingFile {
        val resolver = context.contentResolver
        var displayName: String? = null
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (index >= 0 && !cursor.isNull(index)) {
                        displayName = cursor.getString(index)
                    }
                }
            }
        val mime = resolver.getType(uri)
        val safeName = sanitizeFileName(displayName) ?: "shared-file"
        val dir = File(incomingRoot(context), UUID.randomUUID().toString())
        if (!dir.mkdirs() && !dir.isDirectory) {
            throw IOException("cannot create incoming directory")
        }
        val target = File(dir, safeName)
        var total = 0L
        try {
            val input = resolver.openInputStream(uri)
                ?: throw IOException("cannot open shared content")
            input.use { stream ->
                target.outputStream().use { output ->
                    val buffer = ByteArray(BUFFER_SIZE)
                    while (true) {
                        val read = stream.read(buffer)
                        if (read < 0) break
                        output.write(buffer, 0, read)
                        total += read
                    }
                    output.flush()
                }
            }
        } catch (e: Exception) {
            target.delete()
            dir.delete()
            throw if (e is IOException) e else IOException("copy failed", e)
        }
        return IncomingFile(
            path = target.absolutePath,
            name = safeName,
            size = total,
            mime = mime,
        )
    }

    /** 纯文本分享落成一个文本文件，走同一条发送流程。 */
    fun writeTextToIncoming(context: Context, text: String): IncomingFile {
        val dir = File(incomingRoot(context), UUID.randomUUID().toString())
        if (!dir.mkdirs() && !dir.isDirectory) {
            throw IOException("cannot create incoming directory")
        }
        val target = File(dir, "shared-text.txt")
        val bytes = text.toByteArray(Charsets.UTF_8)
        target.outputStream().use { it.write(bytes) }
        return IncomingFile(
            path = target.absolutePath,
            name = target.name,
            size = bytes.size.toLong(),
            mime = "text/plain",
        )
    }

    /**
     * 删除超过 [maxAgeDays] 天的 incoming 副本目录，返回删除数。
     * 只动本目录下的子目录，不跟随符号链接出界（子目录名由本类
     * 生成的 UUID 构成，用户文件不会落在这里）。
     */
    fun cleanupExpired(context: Context, maxAgeDays: Int): Int {
        val root = incomingRoot(context)
        val children = root.listFiles() ?: return 0
        val cutoff = System.currentTimeMillis() - maxAgeDays.toLong() * 24 * 60 * 60 * 1000
        var deleted = 0
        for (child in children) {
            if (child.lastModified() < cutoff && child.deleteRecursively()) {
                deleted++
            }
        }
        return deleted
    }

    private fun incomingRoot(context: Context): File =
        File(context.filesDir, INCOMING_DIR)

    /**
     * 展示名清洗：只取 basename，去掉路径分隔符与控制字符，
     * 防路径穿越；过长截断但保留扩展名。清洗后为空返回 null。
     */
    fun sanitizeFileName(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        var name = raw.replace('\\', '/').substringAfterLast('/').trim()
        name = name.filter { it.code >= 0x20 && it != '/' }
        name = name.trim('.', ' ')
        if (name.isEmpty()) return null
        if (name.length > 180) {
            val dot = name.lastIndexOf('.')
            name = if (dot > 0 && name.length - dot <= 16) {
                name.substring(0, 180 - (name.length - dot)) + name.substring(dot)
            } else {
                name.substring(0, 180)
            }
        }
        return name
    }
}
