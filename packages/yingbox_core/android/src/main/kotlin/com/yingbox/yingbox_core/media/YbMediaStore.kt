package com.yingbox.yingbox_core.media

import android.app.RecoverableSecurityException
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.util.Log
import android.util.Size
import android.content.IntentSender
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Environment
import android.os.Build
import android.media.MediaScannerConnection
import android.provider.DocumentsContract
import android.provider.MediaStore
import com.yingbox.yingbox_core.download.YbDownloadedIndex
import com.yingbox.yingbox_core.download.YbDownloadStorage
import java.io.File

/**
 * MediaStore 视频索引 + 缩略图缓存。
 *
 * 只做系统能力：扫描视频、给出可播放的 content:// 地址、按需生成封面 JPEG。
 * 排序、筛选、分组等业务口径全部在 Dart 侧。
 */
internal object YbMediaStore {

    private const val TAG = "YbMediaStore"

    private const val COLUMN_RELATIVE_PATH = "_relative_path_compat"

    fun listVideos(
        context: Context,
        limit: Int = 800,
        includeDeviceLibrary: Boolean = true,
    ): List<Map<String, Any?>> {
        val downloads = YbDownloadedIndex.validate(context)
        val downloadedPaths = downloads.mapNotNullTo(mutableSetOf()) {
            it.mediaStorePath.takeIf(String::isNotBlank)
        }
        val regular = if (includeDeviceLibrary) {
            try {
                listDeviceVideos(context, limit, downloadedPaths)
            } catch (_: SecurityException) {
                emptyList()
            }
        } else emptyList()
        val downloaded = downloads.map { entry ->
            val folder = entry.mediaStorePath.takeIf(String::isNotBlank)?.let { File(it).parentFile?.name }
                ?: YbDownloadStorage.targetDisplayName(context, Uri.parse(entry.treeUri))
            mapOf(
                "id" to YbDownloadedIndex.videoId(entry.docUri),
                "uri" to entry.docUri,
                "title" to entry.displayName,
                "durationMs" to entry.durationMs,
                "sizeBytes" to entry.sizeBytes,
                "width" to entry.width,
                "height" to entry.height,
                "dateModifiedMs" to entry.registeredAt,
                "mimeType" to YbDownloadStorage.mimeFromName(entry.displayName),
                "folder" to folder,
            )
        }
        return (downloaded + regular)
            .sortedByDescending { it["dateModifiedMs"] as? Long ?: 0L }
            .take(limit)
    }

    private fun listDeviceVideos(
        context: Context,
        limit: Int,
        downloadedPaths: Set<String>,
    ): List<Map<String, Any?>> {
        val api29 = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
        val projection = listOf(
            MediaStore.Video.Media._ID,
            MediaStore.Video.Media.DISPLAY_NAME,
            MediaStore.Video.Media.DURATION,
            MediaStore.Video.Media.SIZE,
            MediaStore.Video.Media.WIDTH,
            MediaStore.Video.Media.HEIGHT,
            MediaStore.Video.Media.DATE_MODIFIED,
            MediaStore.Video.Media.MIME_TYPE,
            MediaStore.Video.Media.DATA,
        ) + if (api29) listOf(MediaStore.Video.Media.RELATIVE_PATH) else emptyList()
        val results = mutableListOf<Map<String, Any?>>()
        context.contentResolver.query(
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            projection.toTypedArray(),
            null,
            null,
            "${MediaStore.Video.Media.DATE_MODIFIED} DESC",
        )?.use { cursor ->
            val idColumn = cursor.getColumnIndexOrThrow(MediaStore.Video.Media._ID)
            val nameColumn = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.DISPLAY_NAME)
            val durationColumn = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.DURATION)
            val sizeColumn = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.SIZE)
            val widthColumn = cursor.getColumnIndex(MediaStore.Video.Media.WIDTH)
            val heightColumn = cursor.getColumnIndex(MediaStore.Video.Media.HEIGHT)
            val dateColumn = cursor.getColumnIndex(MediaStore.Video.Media.DATE_MODIFIED)
            val mimeColumn = cursor.getColumnIndex(MediaStore.Video.Media.MIME_TYPE)
            val pathColumn = cursor.getColumnIndex(if (api29) MediaStore.Video.Media.RELATIVE_PATH else MediaStore.Video.Media.DATA)

            val dataColumn = cursor.getColumnIndex(MediaStore.Video.Media.DATA)
            while (results.size < limit && cursor.moveToNext()) {
                if (dataColumn >= 0 && cursor.getString(dataColumn) in downloadedPaths) continue
                val id = cursor.getLong(idColumn)
                val uri = ContentUris.withAppendedId(
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                    id,
                )
                val path = if (pathColumn >= 0) cursor.getString(pathColumn) else null
                results += mapOf(
                    "id" to id.toString(),
                    "uri" to uri.toString(),
                    "title" to (cursor.getString(nameColumn) ?: "未命名视频"),
                    "durationMs" to cursor.getLong(durationColumn),
                    "sizeBytes" to cursor.getLong(sizeColumn),
                    "width" to if (widthColumn >= 0) cursor.getInt(widthColumn) else 0,
                    "height" to if (heightColumn >= 0) cursor.getInt(heightColumn) else 0,
                    "dateModifiedMs" to (if (dateColumn >= 0) cursor.getLong(dateColumn) else 0L) * 1000L,
                    "mimeType" to if (mimeColumn >= 0) cursor.getString(mimeColumn) else null,
                    "folder" to folderOf(path, api29),
                )
            }
        }
        return results
    }

    /** 29+ 是 RELATIVE_PATH（Movies/某目录/），老版本是绝对路径。 */
    private fun folderOf(path: String?, api29: Boolean): String {
        if (path.isNullOrBlank()) return "其他"
        if (api29) {
            val trimmed = path.trim('/')
            if (trimmed.isEmpty()) return "根目录"
            return trimmed.substringAfterLast('/').ifEmpty { "根目录" }
        }
        return File(path).parentFile?.name?.ifEmpty { null } ?: "其他"
    }

    /**
     * 生成封面 JPEG。
     *
     * 29+ 优先用 MediaProvider 的缩略图（系统侧解码，快且不阻塞调用线程），
     * 失败或低版本再退回本地 MediaMetadataRetriever 抽帧；都拿不到返回 null，
     * 交给 Dart 侧画「未冲洗底片」的占位。
     */
    fun thumbnail(context: Context, id: String, sizePx: Int): String? {
        val mediaId = id.toLongOrNull()
        val uri: Uri
        val cacheKey: String
        if (mediaId != null) {
            uri = ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, mediaId)
            cacheKey = mediaId.toString()
        } else {
            val download = YbDownloadedIndex.findVideo(context, id) ?: return null
            uri = Uri.parse(download.docUri)
            cacheKey = "download-${id.hashCode()}-${download.registeredAt}"
        }
        val dir = File(context.cacheDir, "yb_thumbs").apply { mkdirs() }
        // v2 前缀：旧缓存里可能是系统占位图，换名避开
        val file = File(dir, "v2-$cacheKey-$sizePx.jpg")
        if (file.exists() && file.length() > 0) return file.absolutePath

        // 29+ 先让 MediaProvider 出缩略图：解码在系统侧完成，
        // 不会像本地 MediaMetadataRetriever 那样在子线程上卡死。
        val frame = systemThumb(context, uri, sizePx) ?: grabFrame(context, uri) ?: return null
        val bitmap = scaleDown(frame, (sizePx * 1.4f).toInt())
        return try {
            file.outputStream().use { out ->
                bitmap.compress(Bitmap.CompressFormat.JPEG, 86, out)
            }
            file.absolutePath
        } catch (_: Throwable) {
            file.delete()
            null
        } finally {
            if (!bitmap.isRecycled) bitmap.recycle()
        }
    }

    /**
     * 系统缩略图。EMUI 实测：MediaMetadataRetriever 在子线程会卡在 setDataSource，
     * 但 ContentResolver.loadThumbnail 走 MediaProvider，可以安全地在后台线程调用。
     */
    private fun systemThumb(context: Context, uri: Uri, sizePx: Int): Bitmap? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val side = (sizePx * 1.4f).toInt()
        return try {
            context.contentResolver.loadThumbnail(uri, Size(side, side), null)
        } catch (e: Throwable) {
            Log.w(TAG, "systemThumb fail $uri: $e")
            null
        }
    }

    private fun grabFrame(context: Context, uri: Uri): Bitmap? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(context, uri)
            // 先取 1s 处，避开片头黑场；失败退回首帧
            retriever.getFrameAtTime(1_000_000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: retriever.getFrameAtTime()
        } catch (e: Throwable) {
            Log.w(TAG, "grabFrame fail $uri: $e", e)
            null
        } finally {
            try {
                retriever.release()
            } catch (_: Throwable) {
                // ignore
            }
        }
    }

    private fun scaleDown(src: Bitmap, target: Int): Bitmap {
        val longest = maxOf(src.width, src.height)
        if (longest <= target || longest <= 0) return src
        val ratio = target.toFloat() / longest
        val w = (src.width * ratio).toInt().coerceAtLeast(1)
        val h = (src.height * ratio).toInt().coerceAtLeast(1)
        val out = Bitmap.createScaledBitmap(src, w, h, true)
        if (out !== src) src.recycle()
        return out
    }

    // ---------- 文件管理：重命名 / 删除 ----------

    /** 一次编辑的结果；失败但系统可授权时带弹窗入口。 */
    data class EditOutcome(
        val ok: Boolean,
        val finalName: String? = null,
        val consent: IntentSender? = null,
        /** 索引删了但物理文件还在（个别 ROM 的行为），调用方可以此提示用户。 */
        val fileLeft: Boolean = false,
        /** 残留文件需要用户授权所在文件夹后，才能用 SAF 清掉。 */
        val needSaf: Boolean = false,
        val path: String? = null,
    )

    /**
     * 重命名：只改 DISPLAY_NAME，扩展名按原文件保留。
     *
     * 29+ 非本应用创建的文件会抛 RecoverableSecurityException，把系统弹窗的
     * IntentSender 交给插件层去申请；30+ 若拿不到该异常，插件再用
     * createWriteRequest 兜底。
     */
    fun rename(context: Context, id: Long, baseName: String): EditOutcome {
        val uri = videoUri(id)
        val current = displayName(context, uri) ?: return EditOutcome(false)
        val ext = current.substringAfterLast('.', "")
        val trimmed = baseName.trim().trimEnd('.', ' ')
        if (trimmed.isEmpty()) return EditOutcome(false)
        val finalName =
            if (ext.isEmpty() || trimmed.endsWith(".$ext", ignoreCase = true)) {
                trimmed
            } else {
                "$trimmed.$ext"
            }
        if (finalName == current) return EditOutcome(true, current)

        val values = ContentValues().apply {
            put(MediaStore.Video.Media.DISPLAY_NAME, finalName)
            // Android 9 及以下 DATA 可写，不同步改会和真实文件名脱节
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                dataPath(context, uri)?.let { path ->
                    put(MediaStore.Video.Media.DATA, path.substringBeforeLast('/') + "/" + finalName)
                }
            }
        }
        return try {
            if (context.contentResolver.update(uri, values, null, null) > 0) {
                EditOutcome(true, finalName)
            } else {
                EditOutcome(false)
            }
        } catch (e: SecurityException) {
            EditOutcome(false, consent = consentOf(e))
        }
    }

    /**
     * 删除：成功时顺手清掉该视频的封面缓存，避免 id 复用时串图。
     *
     * 部分 ROM（EMUI 10 实测）直接 delete 只摘 MediaStore 索引、留下物理文件，
     * 下次扫描又冒出来。删之前先标 IS_PENDING，逼 MediaProvider 走清理路径。
     */
    fun delete(context: Context, id: Long): EditOutcome {
        val uri = videoUri(id)
        val path = dataPath(context, uri)
        // 已授权目录覆盖该文件时，先经 SAF 真删，绕开只摘索引的 ROM
        val removedBySaf = deletePathWithSaf(context, path)
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !removedBySaf) {
                runCatching {
                    val pending = ContentValues().apply {
                        put(MediaStore.Video.Media.IS_PENDING, 1)
                    }
                    context.contentResolver.update(uri, pending, null, null)
                }
            }
            val rows = context.contentResolver.delete(uri, null, null)
            val indexGone = rows > 0 || !exists(context, uri)
            if (indexGone) dropThumbs(context, id)
            var fileLeft = !path.isNullOrBlank() && File(path).exists()
            // Android 10 及以下：MediaProvider 只摘索引不删文件时，用 legacy 写权限补刀
            if (fileLeft && Build.VERSION.SDK_INT <= Build.VERSION_CODES.Q && path != null) {
                fileLeft = !runCatching { File(path).delete() }.getOrDefault(false)
            }
            if (fileLeft && path != null) fileLeft = File(path).exists()
            EditOutcome(
                ok = indexGone,
                fileLeft = fileLeft,
                needSaf = fileLeft && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q,
                path = path,
            )
        } catch (e: SecurityException) {
            // 文件已经没了、只是索引删不掉：让媒体扫描把残留条目收走
            if (path != null && !File(path).exists()) {
                runCatching {
                    MediaScannerConnection.scanFile(context, arrayOf(path), null, null)
                }
                Log.i(TAG, "index-only delete, scan $path")
                return EditOutcome(ok = true, fileLeft = false, path = path)
            }
            Log.w(TAG, "media delete denied id=$id path=$path", e)
            EditOutcome(
                ok = false,
                consent = consentOf(e),
                needSaf = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && path != null,
                path = path,
            )
        }
    }

    // ---------- SAF 文件夹授权（兜底删除） ----------

    /** 已持久化的目录树；只认带写权限的。 */
    fun manageFolders(context: Context): List<Map<String, Any?>> =
        context.contentResolver.persistedUriPermissions
            .filter { it.isWritePermission }
            .mapNotNull { describeTree(it.uri) }

    fun describeTree(tree: Uri): Map<String, Any?>? {
        val root = treeRootPath(tree) ?: return null
        val docId = runCatching { DocumentsContract.getTreeDocumentId(tree) }.getOrNull()
        val name = docId?.substringAfter(':')?.trim('/')?.substringAfterLast('/')
            ?.ifEmpty { null }
            ?: "内部存储"
        return mapOf("uri" to tree.toString(), "name" to name, "path" to root)
    }

    fun releaseTree(context: Context, uri: String) {
        runCatching {
            context.contentResolver.releasePersistableUriPermission(
                Uri.parse(uri),
                android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    android.content.Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        }
    }

    /** 用已授权的目录树删掉某个绝对路径的文件；没有覆盖它的授权就返回 false。 */
    fun deletePath(context: Context, path: String?): Boolean {
        val removed = deletePathWithSaf(context, path)
        if (removed && path != null) {
            runCatching {
                MediaScannerConnection.scanFile(context, arrayOf(path), null, null)
            }
        }
        return removed
    }

    private fun deletePathWithSaf(context: Context, path: String?): Boolean {
        if (path.isNullOrBlank() || !File(path).exists()) return false
        for (permission in context.contentResolver.persistedUriPermissions) {
            if (!permission.isWritePermission) continue
            val tree = permission.uri
            val docId = docIdInTree(tree, path) ?: continue
            val docUri = DocumentsContract.buildDocumentUriUsingTree(tree, docId)
            val deleted = try {
                DocumentsContract.deleteDocument(context.contentResolver, docUri)
            } catch (t: Throwable) {
                Log.w(TAG, "saf delete failed: $docId", t)
                false
            }
            Log.i(TAG, "saf delete $docId -> $deleted")
            if (deleted || !File(path).exists()) return true
        }
        return false
    }

    private fun treeRootPath(tree: Uri): String? {
        val docId = runCatching { DocumentsContract.getTreeDocumentId(tree) }.getOrNull()
            ?: return null
        val sep = docId.indexOf(':')
        if (sep <= 0) return null
        val volume = docId.substring(0, sep)
        val rel = docId.substring(sep + 1).trim('/')
        val base = if (volume == "primary") {
            Environment.getExternalStorageDirectory()?.absolutePath ?: return null
        } else {
            "/storage/$volume"
        }
        return if (rel.isEmpty()) base else "$base/$rel"
    }

    private fun docIdInTree(tree: Uri, path: String): String? {
        val root = treeRootPath(tree) ?: return null
        if (!path.startsWith("$root/")) return null
        val treeDocId = runCatching { DocumentsContract.getTreeDocumentId(tree) }.getOrNull()
            ?: return null
        val volume = treeDocId.substringBefore(':')
        val treeRel = treeDocId.substringAfter(':').trim('/')
        val rel = path.removePrefix("$root/")
        return if (treeRel.isEmpty()) "$volume:$rel" else "$volume:$treeRel/$rel"
    }

    /** API 30+ 的写授权（重命名兜底）。 */
    fun writeConsent(context: Context, id: Long): IntentSender? =
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            null
        } else {
            runCatching {
                MediaStore.createWriteRequest(context.contentResolver, listOf(videoUri(id)))
                    .intentSender
            }.getOrNull()
        }

    /** API 30+ 的删除确认（删除兜底）。 */
    fun deleteConsent(context: Context, id: Long): IntentSender? =
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            null
        } else {
            runCatching {
                MediaStore.createDeleteRequest(context.contentResolver, listOf(videoUri(id)))
                    .intentSender
            }.getOrNull()
        }

    private fun videoUri(id: Long): Uri =
        ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, id)

    private fun displayName(context: Context, uri: Uri): String? =
        runCatching {
            context.contentResolver
                .query(uri, arrayOf(MediaStore.Video.Media.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull()

    private fun dataPath(context: Context, uri: Uri): String? =
        runCatching {
            context.contentResolver
                .query(uri, arrayOf(MediaStore.Video.Media.DATA), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull()

    private fun exists(context: Context, uri: Uri): Boolean =
        runCatching {
            context.contentResolver
                .query(uri, arrayOf(MediaStore.Video.Media._ID), null, null, null)
                ?.use { it.count > 0 } ?: false
        }.getOrDefault(false)

    private fun dropThumbs(context: Context, id: Long) {
        File(context.cacheDir, "yb_thumbs").listFiles()?.forEach {
            if (it.name.startsWith("v2-$id-")) it.delete()
        }
    }

    @Suppress("NewApi")
    private fun consentOf(e: SecurityException): IntentSender? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        return if (e is RecoverableSecurityException) {
            e.userAction.actionIntent.intentSender
        } else {
            null
        }
    }
}
