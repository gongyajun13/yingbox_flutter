package com.yingbox.yingbox_core.download

import android.content.Context
import android.net.Uri
import android.os.Environment
import android.media.MediaScannerConnection
import android.provider.DocumentsContract
import android.text.format.Formatter
import java.io.File

/**
 * 下载目标目录与文件名处理：
 * - 目标目录用 SAF（ACTION_OPEN_DOCUMENT_TREE 授权，持久化 treeUri）
 * - 扩展名推断：URL 后缀优先，其次 Content-Type，兜底 .mp4（aweme 等直链常无后缀）
 * - 重名由系统文档提供者自动加序号（createDocument 约定）
 */
object YbDownloadStorage {

    internal const val PREFS = "yb_downloads"
    internal const val KEY_TREE = "tree_uri"
    private val knownVideoExtensions = setOf(
        "mp4", "mkv", "webm", "mov", "avi", "flv", "ts", "3gp",
        "wmv", "asf", "mpg", "mpeg", "rm", "rmvb", "m3u8",
    )

    /** 已授权的保存目录（null = 首次使用，需要引导选择） */
    fun savedTreeUri(context: Context): Uri? =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_TREE, null)?.let { Uri.parse(it) }

    /** 授权结果处理：持久化读写权限并记住目录 */
    fun onFolderPicked(context: Context, uri: Uri) = synchronized(this) {
        runCatching {
            context.contentResolver.takePersistableUriPermission(
                uri,
                android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    android.content.Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        }
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY_TREE, uri.toString()).apply()
    }

    /** 清除记忆的保存目录（授权失效时调用，下次下载重新引导选目录） */
    fun clearSavedTreeUri(context: Context, failedDirectory: Uri) = synchronized(this) {
        if (savedTreeUri(context) == failedDirectory) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().remove(KEY_TREE).apply()
        }
    }

    /** 文件名清洗：非法字符替换、控制字符去除、长度截断 */
    fun sanitizeTitle(raw: String): String =
        raw.replace(Regex("[\\\\/:*?\"<>|\\u0000-\\u001f]"), "_")
            .trim()
            .take(80)
            .ifBlank { "视频" }

    /** 自定义文件名只保存基础名，扩展名仍由实际 URL/容器自动补全。 */
    fun normalizeDownloadBaseName(raw: String): String {
        val trimmed = raw.trim()
        val withoutVideoExtension = trimmed.substringBeforeLast('.', trimmed)
            .takeIf {
                trimmed.substringAfterLast('.', "").lowercase() in knownVideoExtensions
            }
            ?: trimmed
        return sanitizeTitle(withoutVideoExtension)
    }

    /** 单任务命名弹窗的默认值；标题里已有的视频扩展名会移除，避免保存成 .mp4.mp4。 */
    fun suggestedDownloadBaseName(title: String): String =
        normalizeDownloadBaseName(title)

    /** 批量下载使用统一前缀时追加稳定序号，并保证总长度不超过 SAF 文件名上限。 */
    fun numberedDownloadBaseName(prefix: String, oneBasedIndex: Int, total: Int): String {
        val width = total.coerceAtLeast(1).toString().length
        val suffix = " ${oneBasedIndex.coerceAtLeast(1).toString().padStart(width, '0')}"
        val base = normalizeDownloadBaseName(prefix)
            .take((80 - suffix.length).coerceAtLeast(1))
            .trimEnd()
            .ifBlank { "视频" }
        return base + suffix
    }

    /** 用探测到的真实容器扩展名修正兜底文件名，例如无后缀直链实际为 MKV。 */
    fun replaceExtension(name: String, extension: String): String {
        val ext = if (extension.startsWith('.')) extension else ".$extension"
        return name.substringBeforeLast('.', name) + ext
    }

    fun extFromUrl(url: String): String? {
        val path = Uri.parse(url).path ?: return null
        val ext = path.substringAfterLast('.', "").lowercase()
        val supported = setOf(
            "mp4", "mkv", "webm", "mov", "avi", "flv", "ts", "3gp",
            "wmv", "asf", "mpg", "mpeg", "rm", "rmvb",
        )
        return if (ext in supported) ".$ext" else null
    }

    /** 按产物名推断 MIME：与扩展名一致的 mime 传给 createDocument，
     *  避免 ExternalStorageProvider 因 mime 与扩展名不符自动追加 .mp4 */
    fun mimeFromName(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
        "ts" -> "video/mp2ts"
        "mkv" -> "video/x-matroska"
        "webm" -> "video/webm"
        "mov" -> "video/quicktime"
        "avi" -> "video/x-msvideo"
        "flv" -> "video/x-flv"
        "3gp" -> "video/3gpp"
        "wmv" -> "video/x-ms-wmv"
        "asf" -> "video/x-ms-asf"
        "mpg", "mpeg" -> "video/mpeg"
        "rm", "rmvb" -> "application/vnd.rn-realmedia"
        else -> "video/mp4"
    }

    fun extFromContentType(contentType: String?): String? = when {
        contentType == null -> null
        contentType.lowercase().contains("mp4") -> ".mp4"
        contentType.lowercase().contains("matroska") -> ".mkv"
        contentType.lowercase().contains("webm") -> ".webm"
        contentType.lowercase().contains("quicktime") -> ".mov"
        contentType.lowercase().contains("flv") ||
            contentType.lowercase().contains("flash") -> ".flv"
        contentType.lowercase().contains("avi") -> ".avi"
        contentType.lowercase().contains("wmv") ||
            contentType.lowercase().contains("asf") -> ".wmv"
        contentType.lowercase().contains("mpeg") -> ".mpg"
        contentType.lowercase().contains("realmedia") -> ".rm"
        // mpegurl/dash 清单已被 isPlaylistUrl 拦截；其余类型兜底 .mp4
        else -> null
    }

    /** 是否 HLS(m3u8) 播放列表：下载走 Transformer 合并为 mp4 的路径 */
    fun isHlsUrl(url: String): Boolean {
        val path = Uri.parse(url).path?.lowercase().orEmpty()
        if (path.endsWith(".m3u8")) return true
        return url.lowercase().contains(".m3u8")
    }

    /** 是否 HLS/DASH 播放列表（流媒体清单，⑥ 阶段不支持下载合成） */
    fun isPlaylistUrl(url: String, contentType: String?): Boolean {
        val path = Uri.parse(url).path?.lowercase().orEmpty()
        if (path.endsWith(".m3u8") || path.endsWith(".mpd")) return true
        val ct = contentType?.lowercase().orEmpty()
        return ct.contains("mpegurl") || ct.contains("dash+xml")
    }

    /**
     * 在目标目录创建文件并返回可写流。
     * 重名时文档提供者自动加序号；目录被删/授权失效抛 YbDownloadAuthException。
     */
    fun createDocument(
        context: Context,
        treeUri: Uri,
        displayName: String,
        mime: String = "video/mp4",
    ): Pair<Uri, java.io.OutputStream> {
        val docUri = try {
            DocumentsContract.createDocument(
                context.contentResolver,
                DocumentsContract.buildDocumentUriUsingTree(
                    treeUri,
                    DocumentsContract.getTreeDocumentId(treeUri),
                ),
                mime,
                displayName,
            )
        } catch (e: Exception) {
            // 目录已被用户删除/授权被系统回收等：统一按授权失效处理
            throw YbDownloadAuthException("保存目录不可用或授权已失效，请重新选择下载目录")
        } ?: throw YbDownloadAuthException("保存目录不可用或授权已失效，请重新选择下载目录")
        val out = try {
            context.contentResolver.openOutputStream(docUri)
        } catch (e: SecurityException) {
            deleteDocument(context, docUri.toString())
            throw YbDownloadAuthException("保存目录授权已失效，请重新选择下载目录")
        } catch (e: Exception) {
            deleteDocument(context, docUri.toString())
            throw e
        } ?: run {
            deleteDocument(context, docUri.toString())
            throw YbDownloadAuthException("无法写入所选目录，请重新选择下载目录")
        }
        return docUri to out
    }

    /** 删除 SAF 文档；返回 false 表示文件仍可能存在或系统拒绝删除。 */
    fun deleteDocument(context: Context, docUri: String): Boolean {
        if (docUri.isBlank()) return true
        return runCatching {
            DocumentsContract.deleteDocument(context.contentResolver, Uri.parse(docUri))
        }.getOrDefault(false)
    }

    /** 区分文件已移除和授权失效，后者须保留记录。 */
    fun deleteTaskDocument(context: Context, task: YbDownloadTask): Boolean {
        if (task.docUri.isBlank()) return true
        val uri = Uri.parse(task.docUri)
        val path = externalDocumentPath(uri)
        val removed = deleteDocument(context, task.docUri) ||
            (YbDownloadedIndex.isTreeReachable(context, task.treeUri) &&
                !documentExists(context, task.docUri))
        if (removed) scanPaths(context, path)
        return removed
    }

    fun externalDocumentPath(
        uri: Uri,
        docId: String = runCatching { DocumentsContract.getDocumentId(uri) }.getOrDefault(""),
    ): String {
        if (uri.authority != "com.android.externalstorage.documents") return ""
        val volume = docId.substringBefore(':')
        val relative = docId.substringAfter(':', "")
        if (relative.isBlank()) return ""
        val root = when {
            volume == "primary" -> Environment.getExternalStorageDirectory().absolutePath
            volume.matches(Regex("[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}")) -> "/storage/$volume"
            else -> return ""
        }
        return "$root/$relative"
    }

    fun scanPaths(context: Context, vararg paths: String) {
        val present = paths.filter { it.isNotBlank() }.distinct()
        if (present.isNotEmpty()) {
            MediaScannerConnection.scanFile(context, present.toTypedArray(), null, null)
        }
    }

    /** DONE 任务再次入队前校验目标文档仍在，避免外部删除后永久阻止重新下载。 */
    fun documentExists(context: Context, docUri: String): Boolean {
        if (docUri.isBlank()) return false
        return runCatching {
            context.contentResolver.query(
                Uri.parse(docUri),
                arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID),
                null,
                null,
                null,
            )?.use { it.moveToFirst() } ?: false
        }.getOrDefault(false)
    }

    /** 下载前的磁盘空间检查：.part 写在应用私有目录 */
    fun hasSpaceFor(context: Context, remainingBytes: Long): Boolean {
        return hasCacheSpaceFor(context, withSpaceHeadroom(remainingBytes))
    }

    /** 已计算好安全余量后的空间判断；位置未知（<=0）时不误报空间不足。 */
    fun hasCacheSpaceFor(context: Context, requiredBytes: Long): Boolean {
        if (requiredBytes <= 0L) return true
        val free = File(context.filesDir, "downloads").usableSpace
        return free <= 0L || free >= requiredBytes
    }

    /** SAF 目录可用空间；提供者不支持该列时返回 null，按“未知但允许继续”处理。 */
    fun targetAvailableBytes(context: Context, treeUri: Uri): Long? = runCatching {
        val root = DocumentsContract.buildRootUri(
            treeUri.authority ?: return@runCatching null,
            DocumentsContract.getRootId(treeUri),
        )
        context.contentResolver.query(
            root,
            arrayOf(
                DocumentsContract.Root.COLUMN_AVAILABLE_BYTES,
            ),
            null,
            null,
            null,
        )?.use { cursor ->
            if (!cursor.moveToFirst()) return@use null
            val column = cursor.getColumnIndex(DocumentsContract.Root.COLUMN_AVAILABLE_BYTES)
            if (column < 0) null else cursor.getLong(column).takeIf { it >= 0L }
        }
    }.getOrNull()

    fun hasSpaceInTarget(context: Context, treeUri: Uri, requiredBytes: Long): Boolean {
        if (requiredBytes <= 0L) return true
        val available = targetAvailableBytes(context, treeUri) ?: return true
        return available >= requiredBytes
    }

    /** SAF 目录展示名；提供者不返回名称时退回文档 ID 的最后一段。 */
    fun targetDisplayName(context: Context, treeUri: Uri): String {
        val fromProvider = runCatching {
            val root = DocumentsContract.buildDocumentUriUsingTree(
                treeUri,
                DocumentsContract.getTreeDocumentId(treeUri),
            )
            context.contentResolver.query(
                root,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        }.getOrNull()
        return fromProvider?.takeIf { it.isNotBlank() }
            ?: runCatching {
                DocumentsContract.getTreeDocumentId(treeUri)
                    .substringAfterLast(':')
                    .substringAfterLast('/')
            }.getOrNull()?.takeIf { it.isNotBlank() }
            ?: "已选择目录"
    }

    /** HLS 分片和最终拼接文件会在同一时刻同时存在，因此按估算量的两倍检查。 */
    fun hlsRequiredBytes(estimatedBytes: Long): Long {
        if (estimatedBytes <= 0L) return 0L
        return if (estimatedBytes > Long.MAX_VALUE / 2L) Long.MAX_VALUE else estimatedBytes * 2L
    }

    internal fun withSpaceHeadroom(requiredBytes: Long): Long =
        if (requiredBytes > Long.MAX_VALUE / 3L * 2L) {
            Long.MAX_VALUE
        } else {
            requiredBytes * 3L / 2L
        }

    fun partFile(context: Context, key: String): File =
        File(File(context.filesDir, "downloads").apply { mkdirs() }, "$key.part")

    fun formatBytes(context: Context, bytes: Long): String =
        Formatter.formatShortFileSize(context, bytes.coerceAtLeast(0))

    /**
     * HLS 合并进度百分比文案：小于 1% 时保留两位小数，否则一位。
     * 合并是整段导出且源站带宽有限，长任务用整数百分比会长时间停在 0%，看起来像"没有进度"。
     */
    fun hlsPercentText(downloaded: Long, total: Long): String {
        if (total <= 0) return "0"
        val p = (downloaded * 100.0 / total).coerceIn(0.0, 100.0)
        return if (p < 1.0) "%.2f".format(p) else "%.1f".format(p)
    }
}

/** 下载通知渠道常量（前台服务与可关闭的任务状态通知分开）。 */
object YbDownloadNotify {
    /** 前台服务保活通知：Android 强制保留，不受下载通知开关影响。 */
    const val CHANNEL_ID = "yb_downloads"
    /** 进度、完成、失败等任务通知：可由下载设置开关控制。 */
    const val STATUS_CHANNEL_ID = "yb_download_status"
    /** 前台服务保活通知（聚合态）；各任务进度/结果用各自独立 ID */
    const val SERVICE_ID = 2000
    const val ACTION_OPEN_DOWNLOADS = "com.yingbox.player.download.OPEN_DOWNLOADS"

    /** 任务独立通知 ID：由任务 key 哈希派生，避开服务保活 ID */
    fun idFor(key: String): Int {
        val id = key.hashCode() and 0x7fffffff
        return if (id == SERVICE_ID) SERVICE_ID + 1 else id
    }
}
