package com.yingbox.yingbox_core.download

import android.content.Context
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import org.json.JSONArray
import org.json.JSONObject

/**
 * 下载完成文件入库索引（⑨）。
 *
 * 背景：下载目标走 SAF treeUri（可能是主存储 Download/视频，也可能是 SD 卡目录）。
 * - 主存储目标：保存后 MediaScanner 扫描 → MediaStore 自动收录，视频库直接可见；
 * - SD 卡 / MediaStore 未收录目标：MediaStore 查不到，需要本索引表登记，
 *   视频库把索引条目合并展示（uriOverride 指向 SAF 文档，可播放/删除/重命名）。
 *
 * 索引持久化进 SharedPreferences（JSON），启动加载时校验文档仍存在，失效自动清理。
 */
object YbDownloadedIndex {

    private const val PREFS = "yb_downloaded_index"
    private const val KEY_ITEMS = "items"
    private val lock = Any()

    data class Entry(
        val docUri: String,
        val treeUri: String,
        val displayName: String,
        val sizeBytes: Long,
        val durationMs: Long,
        val width: Int,
        val height: Int,
        /** 主存储物理路径（MediaStore 可见的绝对路径）；非主存储为空 */
        val mediaStorePath: String,
        val registeredAt: Long,
    )

    fun register(context: Context, entry: Entry) = synchronized(lock) {
        val items = load(context).filterNot { it.docUri == entry.docUri }
        save(context, items + entry)
    }

    fun remove(context: Context, docUri: String?) {
        if (docUri.isNullOrBlank()) return
        synchronized(lock) {
            save(context, load(context).filterNot { it.docUri == docUri })
        }
    }

    /** 重命名后同步索引（docUri/displayName/mediaStorePath 变化） */
    fun rename(context: Context, oldDocUri: String, newDocUri: String, newDisplayName: String) =
        synchronized(lock) {
            save(
                context,
                load(context).map { e ->
                    if (e.docUri == oldDocUri) {
                        e.copy(
                            docUri = newDocUri,
                            displayName = newDisplayName,
                            mediaStorePath = renamedMediaStorePath(
                                e.mediaStorePath,
                                newDisplayName,
                            ),
                        )
                    } else {
                        e
                    }
                },
            )
        }

    internal fun renamedMediaStorePath(oldPath: String, newDisplayName: String): String =
        if (oldPath.isBlank()) {
            ""
        } else {
            oldPath.substringBeforeLast('/') + "/" + newDisplayName
        }

    /** 全部索引条目（原样，供展示层转换） */
    fun loadAll(context: Context): List<Entry> = synchronized(lock) { load(context) }

    fun videoId(docUri: String): String = "download:$docUri"

    fun isVideoId(id: String): Boolean = id.startsWith("download:")

    fun findVideo(context: Context, id: String): Entry? =
        loadAll(context).firstOrNull { videoId(it.docUri) == id }

    fun edit(context: Context, id: String, newBaseName: String?): Map<String, Any> {
        val entry = findVideo(context, id) ?: throw YbDownloadException("下载文件已移除")
        val uri = Uri.parse(entry.docUri)
        if (newBaseName == null) {
            if (!YbDownloadStorage.deleteDocument(context, entry.docUri)) {
                throw YbDownloadException("文件无法删除，请检查目录授权")
            }
            remove(context, entry.docUri)
            YbDownloadManager.documentDeleted(context, entry.docUri)
            YbDownloadStorage.scanPaths(context, entry.mediaStorePath)
            return mapOf("indexGone" to true, "fileLeft" to false, "needSaf" to false)
        }
        if (newBaseName.any { it == '/' || it == '\\' || it.isISOControl() }) {
            throw YbDownloadException("文件名包含无效字符")
        }
        val ext = entry.displayName.substringAfterLast('.', "")
        val requested = if (ext.isBlank()) newBaseName else "$newBaseName.$ext"
        if (requested == entry.displayName) return mapOf("name" to entry.displayName)
        val renamed = DocumentsContract.renameDocument(context.contentResolver, uri, requested)
            ?: throw YbDownloadException("无法重命名下载文件")
        val actual = runCatching {
            context.contentResolver.query(
                renamed, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null,
            )?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull() ?: requested
        rename(context, entry.docUri, renamed.toString(), actual)
        YbDownloadManager.documentRenamed(context, entry.docUri, renamed.toString(), actual)
        YbDownloadStorage.scanPaths(
            context, entry.mediaStorePath, YbDownloadStorage.externalDocumentPath(renamed),
        )
        return mapOf("name" to actual)
    }

    /**
     * 启动/刷新时校验：文档已不存在的条目自动清理（外部删除场景），返回剩余条目。
     * 须在 IO 线程调用。
     */
    fun validate(context: Context): List<Entry> {
        val dead = mutableListOf<Entry>()
        val reachableTrees = mutableMapOf<String, Boolean>()
        val alive = loadAll(context).filter { e ->
            val exists = runCatching {
                val docUri = Uri.parse(e.docUri)
                context.contentResolver.query(
                    docUri,
                    arrayOf(Document.COLUMN_DOCUMENT_ID),
                    null, null, null,
                )?.use { it.moveToFirst() } ?: false
            }.getOrDefault(false)
            if (!exists) {
                val treeReachable = reachableTrees.getOrPut(e.treeUri) {
                    isTreeReachable(context, e.treeUri)
                }
                // 只有目录可达且文档查询失败时才认定文件已删除；SD 卡暂时不可用会被保留。
                if (treeReachable) dead += e
            }
            exists
        }
        if (dead.isNotEmpty()) {
            synchronized(lock) { save(context, load(context).filterNot { it in dead }) }
        }
        return alive
    }

    internal fun isTreeReachable(context: Context, treeUri: String): Boolean {
        if (treeUri.isBlank()) return false
        return runCatching {
            val tree = Uri.parse(treeUri)
            val rootDocument = DocumentsContract.buildDocumentUriUsingTree(
                tree,
                DocumentsContract.getTreeDocumentId(tree),
            )
            context.contentResolver.query(
                rootDocument,
                arrayOf(Document.COLUMN_DOCUMENT_ID),
                null,
                null,
                null,
            )?.use { it.moveToFirst() } ?: false
        }.getOrDefault(false)
    }

    // ---------- 私有 ----------

    private fun load(context: Context): List<Entry> {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_ITEMS, null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            (0 until arr.length()).mapNotNull { i ->
                val o = arr.getJSONObject(i)
                val docUri = o.optString("docUri").ifBlank { return@mapNotNull null }
                Entry(
                    docUri = docUri,
                    treeUri = o.optString("treeUri"),
                    displayName = o.optString("displayName"),
                    sizeBytes = o.optLong("sizeBytes", 0L),
                    durationMs = o.optLong("durationMs", 0L),
                    width = o.optInt("width", 0),
                    height = o.optInt("height", 0),
                    mediaStorePath = o.optString("mediaStorePath"),
                    registeredAt = o.optLong("registeredAt", 0L),
                )
            }
        }.getOrDefault(emptyList())
    }

    private fun save(context: Context, items: List<Entry>) {
        val arr = JSONArray()
        items.forEach { e ->
            arr.put(
                JSONObject()
                    .put("docUri", e.docUri)
                    .put("treeUri", e.treeUri)
                    .put("displayName", e.displayName)
                    .put("sizeBytes", e.sizeBytes)
                    .put("durationMs", e.durationMs)
                    .put("width", e.width)
                    .put("height", e.height)
                    .put("mediaStorePath", e.mediaStorePath)
                    .put("registeredAt", e.registeredAt),
            )
        }
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY_ITEMS, arr.toString()).apply()
    }
}
